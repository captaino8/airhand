//! REST API handlers for account auth, device directory, guest assist codes, and cross-subnet WoL.

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::auth::{
    Claims, TOKEN_TTL_SECS, ct_eq, hash_password, now_secs, random_hex, sign_jwt, verify_jwt,
    verify_password,
};
use crate::db::{Db, DevicePatch, HeartbeatInput};
use crate::http::{HttpRequest, HttpResponse};

pub struct AppState {
    pub db: Db,
    pub jwt_secret: Vec<u8>,
    pub invite_code: Option<String>,
    pub allow_register: bool,
    pub admin_enabled: bool,
    pub admin_user: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterBody {
    username: String,
    password: String,
    #[serde(default)]
    invite_code: String,
    #[serde(default)]
    device_label: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginBody {
    username: String,
    password: String,
    #[serde(default)]
    device_label: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AuthReply {
    token: String,
    user: UserSummary,
    expires_at: i64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UserSummary {
    id: i64,
    username: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WolBody {
    mac: Option<String>,
    broadcast_ip: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GuestCodeCreateBody {
    relay_server: String,
    control_code: String,
    host_key: Option<String>,
    pairing_code: Option<String>,
    label: Option<String>,
    #[serde(default = "default_guest_ttl")]
    ttl_secs: i64,
}

fn default_guest_ttl() -> i64 {
    900 // 15 minutes
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GuestCodeRedeemBody {
    code: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RelayUpsertBody {
    #[serde(default)]
    name: String,
    server: String,
    #[serde(default)]
    fingerprint: String,
    #[serde(default)]
    is_primary: bool,
}

pub fn handle(state: &Arc<AppState>, req: &HttpRequest) -> HttpResponse {
    if req.method == "OPTIONS" {
        return HttpResponse::no_content();
    }

    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => HttpResponse::ok(&json!({
            "status": "ok",
            "service": "airhand-account-server",
            "version": env!("CARGO_PKG_VERSION"),
            "adminEnabled": state.admin_enabled,
        })),
        ("GET", "/admin") | ("GET", "/admin/") => {
            if !state.admin_enabled {
                HttpResponse::error(404, "admin console is disabled")
            } else {
                HttpResponse::html(crate::admin::ADMIN_HTML)
            }
        }
        ("GET", "/api/v1/config/relays") => with_auth(state, req, |_claims| match state.db.list_relays() {
            Ok(relays) => HttpResponse::ok(&json!({ "relays": relays })),
            Err(e) => HttpResponse::error(500, e.to_string()),
        }),
        ("GET", "/api/v1/admin/overview") => with_admin(state, req, |claims| {
            let users = state.db.list_all_users().unwrap_or_default();
            let devices = state.db.list_all_devices().unwrap_or_default();
            let sessions = state.db.list_all_sessions().unwrap_or_default();
            let relays = state.db.list_relays().unwrap_or_default();
            let audit = state.db.list_audit(100).unwrap_or_default();
            HttpResponse::ok(&json!({
                "adminUser": claims.usr,
                "users": users,
                "devices": devices,
                "sessions": sessions,
                "relays": relays,
                "audit": audit,
            }))
        }),
        ("POST", "/api/v1/admin/relays") => with_admin(state, req, |claims| {
            let body: RelayUpsertBody = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid body: {e}")),
            };
            match state.db.upsert_relay(&body.name, &body.server, &body.fingerprint, body.is_primary) {
                Ok(rec) => {
                    state.db.record_audit(Some(claims.sub), &claims.usr, "admin.relay.save", &rec.server, &rec.name);
                    HttpResponse::ok(&rec)
                }
                Err(e) => HttpResponse::error(400, e.to_string()),
            }
        }),
        ("POST", "/api/v1/auth/register") => register(state, req),
        ("POST", "/api/v1/auth/login") => login(state, req),
        ("GET", "/api/v1/auth/me") => with_auth(state, req, |claims| {
            HttpResponse::ok(&json!({
                "id": claims.sub,
                "username": claims.usr,
                "expiresAt": claims.exp,
            }))
        }),
        ("POST", "/api/v1/auth/logout") => with_auth(state, req, |claims| {
            let _ = state.db.revoke_session(&claims.jti, claims.sub);
            state.db.record_audit(Some(claims.sub), &claims.usr, "auth.logout", &claims.jti, "");
            HttpResponse::ok(&json!({ "ok": true }))
        }),
        ("GET", "/api/v1/devices") => with_auth(state, req, |claims| match state.db.list_devices(claims.sub) {
            Ok(devices) => HttpResponse::ok(&json!({ "devices": devices })),
            Err(e) => HttpResponse::error(500, e.to_string()),
        }),
        ("POST", "/api/v1/devices/heartbeat") => with_auth(state, req, |claims| {
            let body: HeartbeatInput = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid heartbeat: {e}")),
            };
            match state.db.heartbeat(claims.sub, body) {
                Ok(reply) => HttpResponse::ok(&reply),
                Err(e) => HttpResponse::error(400, e.to_string()),
            }
        }),
        ("POST", "/api/v1/guest-codes") => with_auth(state, req, |claims| {
            let body: GuestCodeCreateBody = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid body: {e}")),
            };
            if body.control_code.trim().len() != 6 {
                return HttpResponse::error(400, "controlCode must be 6 digits");
            }
            match state.db.create_guest_code(
                claims.sub,
                &body.relay_server,
                &body.control_code,
                body.host_key.as_deref(),
                body.pairing_code.as_deref(),
                body.label.as_deref(),
                body.ttl_secs,
            ) {
                Ok(rec) => HttpResponse::json(201, &rec),
                Err(e) => HttpResponse::error(500, e.to_string()),
            }
        }),
        ("POST", "/api/v1/guest-codes/redeem") => {
            let body: GuestCodeRedeemBody = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid body: {e}")),
            };
            match state.db.redeem_guest_code(&body.code) {
                Ok(Some(rec)) => {
                    state.db.record_audit(None, "guest", "guest_code.redeem", &rec.control_code, &rec.code);
                    HttpResponse::ok(&rec)
                }
                Ok(None) => HttpResponse::error(404, "guest code invalid, expired, or already used"),
                Err(e) => HttpResponse::error(500, e.to_string()),
            }
        }
        _ => route_dynamic(state, req),
    }
}

fn route_dynamic(state: &Arc<AppState>, req: &HttpRequest) -> HttpResponse {
    if let Some(rest) = req.path.strip_prefix("/api/v1/devices/") {
        if let Some(id) = rest.strip_suffix("/kick") {
            if req.method != "POST" {
                return HttpResponse::error(405, "method not allowed");
            }
            return with_auth(state, req, |claims| match state.db.request_kick(claims.sub, id) {
                Ok(true) => HttpResponse::ok(&json!({ "ok": true })),
                Ok(false) => HttpResponse::error(404, "device not found"),
                Err(e) => HttpResponse::error(500, e.to_string()),
            });
        }
        if let Some(id) = rest.strip_suffix("/wol") {
            if req.method != "POST" {
                return HttpResponse::error(405, "method not allowed");
            }
            return with_auth(state, req, |claims| {
                let body: WolBody = if req.body.is_empty() {
                    WolBody {
                        mac: None,
                        broadcast_ip: None,
                    }
                } else {
                    match req.json() {
                        Ok(b) => b,
                        Err(e) => return HttpResponse::error(400, format!("invalid body: {e}")),
                    }
                };
                match state.db.enqueue_wol(
                    claims.sub,
                    id,
                    body.mac.as_deref(),
                    body.broadcast_ip.as_deref(),
                ) {
                    Ok((job_ids, online_helpers)) => HttpResponse::ok(&json!({
                        "ok": true,
                        "jobIds": job_ids,
                        "onlineHelpers": online_helpers,
                    })),
                    Err(e) => HttpResponse::error(400, e.to_string()),
                }
            });
        }
        if !rest.contains('/') && !rest.is_empty() {
            return match req.method.as_str() {
                "PATCH" => with_auth(state, req, |claims| {
                    let patch: DevicePatch = match req.json() {
                        Ok(p) => p,
                        Err(e) => return HttpResponse::error(400, format!("invalid patch: {e}")),
                    };
                    match state.db.patch_device(claims.sub, rest, patch) {
                        Ok(true) => HttpResponse::ok(&json!({ "ok": true })),
                        Ok(false) => HttpResponse::error(404, "device not found"),
                        Err(e) => HttpResponse::error(500, e.to_string()),
                    }
                }),
                "DELETE" => with_auth(state, req, |claims| match state.db.delete_device(claims.sub, rest) {
                    Ok(true) => HttpResponse::ok(&json!({ "ok": true })),
                    Ok(false) => HttpResponse::error(404, "device not found"),
                    Err(e) => HttpResponse::error(500, e.to_string()),
                }),
                _ => HttpResponse::error(405, "method not allowed"),
            };
        }
    }

    if let Some(rest) = req.path.strip_prefix("/api/v1/admin/") {
        if let Some(id_str) = rest.strip_prefix("relays/")
            && req.method == "DELETE"
            && let Ok(id) = id_str.parse::<i64>()
        {
            return with_admin(state, req, |claims| match state.db.delete_relay(id) {
                Ok(true) => {
                    state.db.record_audit(Some(claims.sub), &claims.usr, "admin.relay.delete", id_str, "");
                    HttpResponse::ok(&json!({ "ok": true }))
                }
                Ok(false) => HttpResponse::error(404, "relay not found"),
                Err(e) => HttpResponse::error(500, e.to_string()),
            });
        }
        if let Some(jti) = rest.strip_prefix("sessions/").and_then(|r| r.strip_suffix("/revoke"))
            && req.method == "POST"
        {
            return with_admin(state, req, |claims| match state.db.revoke_session_any(jti) {
                Ok(revoked) => {
                    state.db.record_audit(Some(claims.sub), &claims.usr, "admin.session.revoke", jti, "");
                    HttpResponse::ok(&json!({ "ok": true, "revoked": revoked }))
                }
                Err(e) => HttpResponse::error(500, e.to_string()),
            });
        }
        if let Some(uid_str) = rest.strip_prefix("users/").and_then(|r| r.strip_suffix("/revoke-all"))
            && req.method == "POST"
            && let Ok(uid) = uid_str.parse::<i64>()
        {
            return with_admin(state, req, |claims| match state.db.revoke_all_user_sessions(uid) {
                Ok(count) => {
                    state.db.record_audit(Some(claims.sub), &claims.usr, "admin.user.revoke_all", uid_str, &format!("count={count}"));
                    HttpResponse::ok(&json!({ "ok": true, "revoked": count }))
                }
                Err(e) => HttpResponse::error(500, e.to_string()),
            });
        }
        if let Some(dev_id) = rest.strip_prefix("devices/").and_then(|r| r.strip_suffix("/kick"))
            && req.method == "POST"
        {
            return with_admin(state, req, |claims| match state.db.request_kick_any(dev_id) {
                Ok(true) => {
                    state.db.record_audit(Some(claims.sub), &claims.usr, "admin.device.kick", dev_id, "");
                    HttpResponse::ok(&json!({ "ok": true }))
                }
                Ok(false) => HttpResponse::error(404, "device not found"),
                Err(e) => HttpResponse::error(500, e.to_string()),
            });
        }
    }

    if let Some(rest) = req.path.strip_prefix("/api/v1/wol/")
        && let Some(job_id) = rest.strip_suffix("/ack")
        && req.method == "POST"
    {
        return with_auth(state, req, |claims| match state.db.ack_wol(claims.sub, job_id) {
            Ok(acked) => HttpResponse::ok(&json!({ "ok": true, "acked": acked })),
            Err(e) => HttpResponse::error(500, e.to_string()),
        });
    }

    HttpResponse::error(404, "not found")
}

fn register(state: &Arc<AppState>, req: &HttpRequest) -> HttpResponse {
    if !state.allow_register {
        return HttpResponse::error(403, "registration is disabled on this server");
    }
    let body: RegisterBody = match req.json() {
        Ok(b) => b,
        Err(e) => return HttpResponse::error(400, format!("invalid request: {e}")),
    };
    if let Some(expected) = &state.invite_code
        && !ct_eq(body.invite_code.trim().as_bytes(), expected.as_bytes())
    {
        return HttpResponse::error(403, "invalid invite code");
    }
    let username = body.username.trim();
    if username.len() < 2 || username.len() > 48 || !username.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '@')) {
        return HttpResponse::error(400, "username must be 2-48 ASCII letters/digits/._-@");
    }
    if body.password.len() < 8 || body.password.len() > 128 {
        return HttpResponse::error(400, "password must be 8-128 characters");
    }
    let hash = hash_password(&body.password);
    let user = match state.db.create_user(username, &hash) {
        Ok(u) => u,
        Err(_) => return HttpResponse::error(409, "username already exists"),
    };
    state.db.record_audit(Some(user.id), &user.username, "auth.register", &body.device_label, "");
    issue_session(state, user.id, &user.username, &body.device_label)
}

fn login(state: &Arc<AppState>, req: &HttpRequest) -> HttpResponse {
    let body: LoginBody = match req.json() {
        Ok(b) => b,
        Err(e) => return HttpResponse::error(400, format!("invalid request: {e}")),
    };
    let user = match state.db.find_user(body.username.trim()) {
        Ok(Some(u)) => u,
        _ => return HttpResponse::error(401, "invalid username or password"),
    };
    if !verify_password(&body.password, &user.password_hash) {
        return HttpResponse::error(401, "invalid username or password");
    }
    state.db.record_audit(Some(user.id), &user.username, "auth.login", &body.device_label, "");
    issue_session(state, user.id, &user.username, &body.device_label)
}

fn issue_session(
    state: &Arc<AppState>,
    user_id: i64,
    username: &str,
    device_label: &str,
) -> HttpResponse {
    let now = now_secs();
    let expires_at = now + TOKEN_TTL_SECS;
    let jti = random_hex(16);
    if let Err(e) = state.db.create_session(&jti, user_id, device_label, expires_at) {
        return HttpResponse::error(500, e.to_string());
    }
    let claims = Claims {
        sub: user_id,
        usr: username.to_owned(),
        jti,
        iat: now,
        exp: expires_at,
    };
    let token = match sign_jwt(&claims, &state.jwt_secret) {
        Ok(t) => t,
        Err(e) => return HttpResponse::error(500, e.to_string()),
    };
    HttpResponse::ok(&AuthReply {
        token,
        user: UserSummary {
            id: user_id,
            username: username.to_owned(),
        },
        expires_at,
    })
}

fn with_auth(
    state: &Arc<AppState>,
    req: &HttpRequest,
    f: impl FnOnce(Claims) -> HttpResponse,
) -> HttpResponse {
    let Some(token) = req.bearer_token() else {
        return HttpResponse::error(401, "missing bearer token");
    };
    let claims = match verify_jwt(token, &state.jwt_secret) {
        Ok(c) => c,
        Err(e) => return HttpResponse::error(401, e.to_string()),
    };
    match state.db.session_active(&claims.jti, claims.sub) {
        Ok(true) => f(claims),
        Ok(false) => HttpResponse::error(401, "session revoked or expired"),
        Err(e) => HttpResponse::error(500, e.to_string()),
    }
}

fn with_admin(
    state: &Arc<AppState>,
    req: &HttpRequest,
    f: impl FnOnce(Claims) -> HttpResponse,
) -> HttpResponse {
    if !state.admin_enabled {
        return HttpResponse::error(404, "admin console is disabled");
    }
    with_auth(state, req, |claims| {
        let is_admin = match &state.admin_user {
            Some(expected) => claims.usr.eq_ignore_ascii_case(expected),
            None => claims.sub == 1,
        };
        if !is_admin {
            return HttpResponse::error(403, "admin privileges required");
        }
        f(claims)
    })
}
