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
    pub altstore_dir: std::path::PathBuf,
    pub updates_dir: std::path::PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterBody {
    #[serde(alias = "account", alias = "email", alias = "phone")]
    username: String,
    password: String,
    #[serde(default)]
    invite_code: String,
    #[serde(default)]
    device_label: String,
    #[serde(default)]
    controller_key: Option<String>,
    #[serde(default)]
    platform: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginBody {
    #[serde(alias = "account", alias = "email", alias = "phone")]
    username: String,
    password: String,
    #[serde(default)]
    device_label: String,
    #[serde(default)]
    controller_key: Option<String>,
    #[serde(default)]
    platform: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterControllerBody {
    controller_key: String,
    #[serde(default)]
    device_label: String,
    #[serde(default)]
    platform: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangePasswordBody {
    current_password: String,
    new_password: String,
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
        ("GET" | "HEAD", "/health") => {
            let mut resp = HttpResponse::ok(&json!({
                "status": "ok",
                "service": "airhand-account-server",
                "version": env!("CARGO_PKG_VERSION"),
                "adminEnabled": state.admin_enabled,
            }));
            resp.head_only = req.method == "HEAD";
            resp
        }
        ("GET" | "HEAD", path) if path.starts_with("/altstore/") => {
            serve_static_file(&state.altstore_dir, "/altstore/", req)
        }
        ("GET" | "HEAD", path) if path.starts_with("/updates/") => {
            serve_static_file(&state.updates_dir, "/updates/", req)
        }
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
        ("POST", "/api/v1/auth/password") => with_auth(state, req, |claims| {
            let body: ChangePasswordBody = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid request: {e}")),
            };
            if body.new_password.len() < 6 || body.new_password.len() > 128 {
                return HttpResponse::error(400, "新密码长度须为 6-128 位");
            }
            let user = match state.db.find_user_by_id(claims.sub) {
                Ok(Some(u)) => u,
                _ => return HttpResponse::error(404, "account not found"),
            };
            if !verify_password(&body.current_password, &user.password_hash) {
                return HttpResponse::error(401, "当前密码错误");
            }
            let new_hash = hash_password(&body.new_password);
            if let Err(e) = state.db.update_password(user.id, &new_hash) {
                return HttpResponse::error(500, e.to_string());
            }
            state.db.record_audit(
                Some(user.id),
                &user.username,
                "auth.change_password",
                &user.username,
                "",
            );
            HttpResponse::ok(&json!({ "ok": true }))
        }),
        ("GET", "/api/v1/preferences") => with_auth(state, req, |claims| {
            match state.db.get_user_preferences(claims.sub) {
                Ok(rec) => HttpResponse::ok(&rec),
                Err(e) => HttpResponse::error(500, e.to_string()),
            }
        }),
        ("PUT", "/api/v1/preferences") | ("PATCH", "/api/v1/preferences") => {
            with_auth(state, req, |claims| {
                let raw: serde_json::Value = match req.json() {
                    Ok(v) => v,
                    Err(e) => return HttpResponse::error(400, format!("invalid preferences: {e}")),
                };
                let patch = raw
                    .get("preferences")
                    .filter(|v| v.is_object())
                    .cloned()
                    .unwrap_or(raw);
                match state.db.merge_user_preferences(claims.sub, patch) {
                    Ok(rec) => HttpResponse::ok(&rec),
                    Err(e) => HttpResponse::error(400, e.to_string()),
                }
            })
        }
        ("GET", "/api/v1/devices") => with_auth(state, req, |claims| match state.db.list_devices(claims.sub) {
            Ok(devices) => HttpResponse::ok(&json!({ "devices": devices })),
            Err(e) => HttpResponse::error(500, e.to_string()),
        }),
        ("POST", "/api/v1/controllers/register") => with_auth(state, req, |claims| {
            let body: RegisterControllerBody = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid body: {e}")),
            };
            match state.db.register_controller_key(
                claims.sub,
                &claims.jti,
                &body.controller_key,
                &body.device_label,
                &body.platform,
            ) {
                Ok(keys) => HttpResponse::ok(&json!({
                    "ok": true,
                    "trustedControllerKeys": keys,
                })),
                Err(e) => HttpResponse::error(400, e.to_string()),
            }
        }),
        ("GET", "/api/v1/controllers/trusted") => with_auth(state, req, |claims| {
            match state.db.list_trusted_controller_keys(claims.sub) {
                Ok(keys) => HttpResponse::ok(&json!({ "trustedControllerKeys": keys })),
                Err(e) => HttpResponse::error(500, e.to_string()),
            }
        }),
        ("POST", "/api/v1/devices/heartbeat") => with_auth(state, req, |claims| {
            let body: HeartbeatInput = match req.json() {
                Ok(b) => b,
                Err(e) => return HttpResponse::error(400, format!("invalid heartbeat: {e}")),
            };
            match state.db.heartbeat(claims.sub, &claims.jti, body) {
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

/// Validate and normalize an account identifier: must be a valid email address or phone number.
pub fn normalize_account(raw: &str) -> Result<String, &'static str> {
    const ERR: &str = "请输入有效的邮箱地址或手机号码（如 name@example.com 或 13800138000 / +8613800138000）";
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 128 {
        return Err(ERR);
    }

    if trimmed.contains('@') {
        let lower = trimmed.to_ascii_lowercase();
        let mut parts = lower.split('@');
        let local = parts.next().unwrap_or("");
        let domain = parts.next().unwrap_or("");
        if parts.next().is_some()
            || local.is_empty()
            || local.len() > 64
            || local.starts_with('.')
            || local.ends_with('.')
            || local.contains("..")
            || !local
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '+'))
        {
            return Err(ERR);
        }
        let labels: Vec<&str> = domain.split('.').collect();
        if labels.len() < 2
            || labels.iter().any(|l| {
                l.is_empty()
                    || l.starts_with('-')
                    || l.ends_with('-')
                    || !l.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
            })
        {
            return Err(ERR);
        }
        let tld = labels.last().copied().unwrap_or("");
        if tld.len() < 2 || !tld.chars().all(|c| c.is_ascii_alphabetic()) {
            return Err(ERR);
        }
        return Ok(lower);
    }

    // Phone number: strip common visual separators (` `, `-`, `(`, `)`), allow optional leading `+`,
    // and require 7..=15 ASCII digits (E.164 & local mobile formats).
    let compact: String = trimmed
        .chars()
        .filter(|c| !matches!(c, ' ' | '\t' | '-' | '(' | ')'))
        .collect();
    let (has_plus, digits) = match compact.strip_prefix('+') {
        Some(rest) => (true, rest),
        None => (false, compact.as_str()),
    };
    if digits.len() < 7 || digits.len() > 15 || !digits.chars().all(|c| c.is_ascii_digit()) {
        return Err(ERR);
    }
    if has_plus {
        Ok(format!("+{digits}"))
    } else {
        Ok(digits.to_owned())
    }
}

fn account_lookup_candidates(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut push_unique = |s: String| {
        if !s.is_empty() && !out.contains(&s) {
            out.push(s);
        }
    };
    if let Ok(norm) = normalize_account(raw) {
        if let Some(cn_local) = norm.strip_prefix("+86")
            && cn_local.len() == 11
            && cn_local.starts_with('1')
        {
            push_unique(norm.clone());
            push_unique(cn_local.to_owned());
        } else if norm.len() == 11 && norm.starts_with('1') && norm.chars().all(|c| c.is_ascii_digit()) {
            push_unique(norm.clone());
            push_unique(format!("+86{norm}"));
        } else {
            push_unique(norm);
        }
    }
    push_unique(raw.trim().to_owned());
    out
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
    let username = match normalize_account(&body.username) {
        Ok(u) => u,
        Err(msg) => return HttpResponse::error(400, msg),
    };
    for candidate in account_lookup_candidates(&username) {
        if let Ok(Some(_)) = state.db.find_user(&candidate) {
            return HttpResponse::error(409, "该邮箱或手机号已注册");
        }
    }
    if body.password.len() < 6 || body.password.len() > 128 {
        return HttpResponse::error(400, "密码长度须为 6-128 位");
    }
    let hash = hash_password(&body.password);
    let user = match state.db.create_user(&username, &hash) {
        Ok(u) => u,
        Err(_) => return HttpResponse::error(409, "该邮箱或手机号已注册"),
    };
    state.db.record_audit(Some(user.id), &user.username, "auth.register", &body.device_label, "");
    issue_session(
        state,
        user.id,
        &user.username,
        &body.device_label,
        body.controller_key.as_deref(),
        &body.platform,
    )
}

fn login(state: &Arc<AppState>, req: &HttpRequest) -> HttpResponse {
    let body: LoginBody = match req.json() {
        Ok(b) => b,
        Err(e) => return HttpResponse::error(400, format!("invalid request: {e}")),
    };
    let mut found = None;
    for candidate in account_lookup_candidates(&body.username) {
        if let Ok(Some(u)) = state.db.find_user(&candidate) {
            found = Some(u);
            break;
        }
    }
    let Some(user) = found else {
        return HttpResponse::error(401, "邮箱/手机号或密码错误");
    };
    if !verify_password(&body.password, &user.password_hash) {
        return HttpResponse::error(401, "邮箱/手机号或密码错误");
    }
    state.db.record_audit(Some(user.id), &user.username, "auth.login", &body.device_label, "");
    issue_session(
        state,
        user.id,
        &user.username,
        &body.device_label,
        body.controller_key.as_deref(),
        &body.platform,
    )
}

fn issue_session(
    state: &Arc<AppState>,
    user_id: i64,
    username: &str,
    device_label: &str,
    controller_key: Option<&str>,
    platform: &str,
) -> HttpResponse {
    let now = now_secs();
    let expires_at = now + TOKEN_TTL_SECS;
    let jti = random_hex(16);
    if let Err(e) = state.db.create_session(&jti, user_id, device_label, expires_at) {
        return HttpResponse::error(500, e.to_string());
    }
    if let Some(ck) = controller_key.map(str::trim).filter(|s| !s.is_empty()) {
        let _ = state
            .db
            .register_controller_key(user_id, &jti, ck, device_label, platform);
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
        let db_admin = state
            .db
            .find_user_by_id(claims.sub)
            .ok()
            .flatten()
            .is_some_and(|u| u.is_admin);
        let env_admin = state.admin_user.as_ref().is_some_and(|expected| {
            account_lookup_candidates(expected)
                .iter()
                .any(|c| claims.usr.eq_ignore_ascii_case(c))
        });
        let is_admin = db_admin || env_admin || (state.admin_user.is_none() && claims.sub == 1);
        if !is_admin {
            return HttpResponse::error(403, "admin privileges required");
        }
        f(claims)
    })
}

/// Parse a single HTTP byte-range header (`Range: bytes=start-end`, `bytes=start-`, or `bytes=-suffix`).
fn parse_byte_range(header: &str, total: u64) -> Option<Result<(u64, u64), ()>> {
    let spec = header.trim().strip_prefix("bytes=")?;
    if spec.contains(',') || total == 0 {
        return Some(Err(()));
    }
    let (a, b) = spec.split_once('-')?;
    let (a, b) = (a.trim(), b.trim());
    if a.is_empty() {
        let suffix: u64 = b.parse().ok()?;
        if suffix == 0 {
            return Some(Err(()));
        }
        let start = total.saturating_sub(suffix);
        return Some(Ok((start, total - 1)));
    }
    let start: u64 = a.parse().ok()?;
    if start >= total {
        return Some(Err(()));
    }
    let end = if b.is_empty() {
        total - 1
    } else {
        let parsed: u64 = b.parse().ok()?;
        if parsed < start {
            return Some(Err(()));
        }
        parsed.min(total - 1)
    };
    Some(Ok((start, end)))
}

/// Serve self-hosted AltStore/SideStore (`/altstore/*`) and desktop/iOS update mirror (`/updates/*`)
/// files with HTTP `Range` (resumable 206 downloads) and weak `ETag` (`304 Not Modified`).
fn serve_static_file(dir: &std::path::Path, prefix: &str, req: &HttpRequest) -> HttpResponse {
    let head_only = req.method == "HEAD";
    let Some(name) = req.path.strip_prefix(prefix) else {
        return HttpResponse::error(404, "not found");
    };
    if name.is_empty()
        || name.len() > 160
        || name.starts_with('.')
        || name.contains("..")
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return HttpResponse::error(400, "invalid filename");
    }
    let lower = name.to_ascii_lowercase();
    let (content_type, cache_control) = if lower.ends_with(".json") {
        ("application/json; charset=utf-8", "no-cache")
    } else if lower.ends_with(".ipa") || lower.ends_with(".dmg") || lower.ends_with(".exe") {
        ("application/octet-stream", "public, max-age=31536000, immutable")
    } else if lower.ends_with(".png") {
        ("image/png", "public, max-age=86400")
    } else if lower.ends_with(".txt") {
        ("text/plain; charset=utf-8", "no-cache")
    } else {
        return HttpResponse::error(403, "unsupported file type");
    };
    let full = dir.join(name);
    let Ok(meta) = std::fs::metadata(&full) else {
        return HttpResponse::error(404, "file not found");
    };
    if !meta.is_file() {
        return HttpResponse::error(404, "file not found");
    }
    let len = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let etag = format!("W/\"{len:x}-{mtime:x}\"");
    if let Some(inm) = req.headers.get("if-none-match") {
        if inm.trim() == "*" || inm.split(',').any(|tag| tag.trim() == etag) {
            return HttpResponse::not_modified(cache_control, etag);
        }
    }
    let range = match req.headers.get("range").and_then(|h| parse_byte_range(h, len)) {
        Some(Ok(r)) => Some(r),
        Some(Err(())) => return HttpResponse::range_not_satisfiable(len),
        None => None,
    };
    HttpResponse::file(full, len, content_type, cache_control, Some(etag), range, head_only)
}
