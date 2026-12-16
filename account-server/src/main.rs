//! Airhand Account & Device Directory Sidecar (`airhand-account-server`).
//!
//! Deploys alongside the untouched upstream `airhand-server` Docker container.
//! Never stores host OS unlock passwords (those stay strictly in controller Keychain/DPAPI).

mod admin;
mod api;
mod auth;
mod db;
mod http;

use std::path::PathBuf;
use std::sync::Arc;

use anyhow::Result;
use tokio::net::TcpListener;
use tracing::{info, warn};

use api::AppState;
use auth::load_or_create_secret;
use db::Db;

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info".into()),
        )
        .init();

    let listen = std::env::var("ACCOUNT_LISTEN").unwrap_or_else(|_| "0.0.0.0:4434".into());
    let db_path = PathBuf::from(
        std::env::var("ACCOUNT_DB").unwrap_or_else(|_| "/data/account.db".into()),
    );
    let invite_code = std::env::var("ACCOUNT_INVITE_CODE")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let allow_register = std::env::var("ACCOUNT_ALLOW_REGISTER")
        .map(|v| !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"))
        .unwrap_or(true);
    let admin_enabled = std::env::var("ACCOUNT_ADMIN_ENABLED")
        .map(|v| !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"))
        .unwrap_or(true);
    let admin_user = std::env::var("ACCOUNT_ADMIN_USER")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let default_relay = std::env::var("ACCOUNT_DEFAULT_RELAY").unwrap_or_default();
    let default_relay_fp = std::env::var("ACCOUNT_DEFAULT_RELAY_FP").unwrap_or_default();
    let env_secret = std::env::var("ACCOUNT_JWT_SECRET").ok();

    let jwt_secret = load_or_create_secret(&db_path, env_secret.as_deref())?;
    let db = Db::open(&db_path)?;
    db.seed_default_relay(&default_relay, &default_relay_fp)?;

    let state = Arc::new(AppState {
        db,
        jwt_secret,
        invite_code,
        allow_register,
        admin_enabled,
        admin_user,
    });

    let listener = TcpListener::bind(&listen).await?;
    info!(
        listen = %listener.local_addr()?,
        db = %db_path.display(),
        invite_required = state.invite_code.is_some(),
        allow_register = state.allow_register,
        "airhand-account-server listening"
    );

    serve(listener, state).await
}

async fn serve(listener: TcpListener, state: Arc<AppState>) -> Result<()> {
    loop {
        tokio::select! {
            res = listener.accept() => {
                let (mut stream, peer) = match res {
                    Ok(v) => v,
                    Err(e) => {
                        warn!("accept error: {e}");
                        continue;
                    }
                };
                let state = state.clone();
                tokio::spawn(async move {
                    let _ = stream.set_nodelay(true);
                    match http::read_request(&mut stream).await {
                        Ok(req) => {
                            let resp = api::handle(&state, &req);
                            if let Err(e) = http::write_response(&mut stream, &resp).await {
                                warn!(%peer, "write response failed: {e}");
                            }
                        }
                        Err(e) => {
                            let _ = http::write_response(&mut stream, &http::HttpResponse::error(400, e.to_string())).await;
                        }
                    }
                });
            }
            _ = tokio::signal::ctrl_c() => {
                info!("shutting down");
                return Ok(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use serde_json::{Value, json};

    fn test_state(invite: Option<&str>) -> Arc<AppState> {
        let dir = std::env::temp_dir().join(format!("airhand-acct-test-{}", auth::random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Db::open(&dir.join("account.db")).unwrap();
        Arc::new(AppState {
            db,
            jwt_secret: b"unit-test-jwt-secret-0123456789abcdef".to_vec(),
            invite_code: invite.map(str::to_owned),
            allow_register: true,
            admin_enabled: true,
            admin_user: None,
        })
    }

    fn req(method: &str, path: &str, token: Option<&str>, body: Option<Value>) -> http::HttpRequest {
        let mut headers = HashMap::new();
        if let Some(t) = token {
            headers.insert("authorization".into(), format!("Bearer {t}"));
        }
        let body = body.map(|v| serde_json::to_vec(&v).unwrap()).unwrap_or_default();
        http::HttpRequest {
            method: method.into(),
            path: path.into(),
            headers,
            body,
        }
    }

    fn json_body(resp: &http::HttpResponse) -> Value {
        serde_json::from_slice(&resp.body).unwrap()
    }

    #[test]
    fn full_account_device_wol_and_guest_code_lifecycle() {
        let state = test_state(Some("SECRET-INVITE"));

        // Invite code is enforced on registration.
        let bad = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "username": "leo", "password": "password123", "inviteCode": "WRONG" })),
            ),
        );
        assert_eq!(bad.status, 403);

        // Register succeeds with valid invite code.
        let reg = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "username": "leo", "password": "password123", "inviteCode": "SECRET-INVITE" })),
            ),
        );
        assert_eq!(reg.status, 200);
        let token = json_body(&reg)["token"].as_str().unwrap().to_owned();

        // Host A (Mac Mini) heartbeats with MAC & LAN address.
        let key_a = "aa".repeat(32);
        let hb_a = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/devices/heartbeat",
                Some(&token),
                Some(json!({
                    "hostKey": key_a,
                    "relayServer": "relay.example.com:4433",
                    "controlCode": "106925",
                    "name": "leo's Mac Mini",
                    "os": "macOS 27.2.1",
                    "platform": "mac",
                    "macAddrs": ["AA:BB:CC:DD:EE:01"],
                    "lanAddrs": ["192.168.1.50:4433"],
                    "locked": true
                })),
            ),
        );
        assert_eq!(hb_a.status, 200);
        let dev_a = json_body(&hb_a)["deviceId"].as_str().unwrap().to_owned();

        // Host B (Sibling Windows PC) heartbeats.
        let key_b = "bb".repeat(32);
        let hb_b = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/devices/heartbeat",
                Some(&token),
                Some(json!({
                    "hostKey": key_b,
                    "relayServer": "relay.example.com:4433",
                    "controlCode": "204888",
                    "name": "Office-PC",
                    "os": "Windows 11",
                    "platform": "windows",
                    "macAddrs": ["AA:BB:CC:DD:EE:02"],
                    "lanAddrs": ["192.168.1.60:4433"],
                    "locked": false
                })),
            ),
        );
        assert_eq!(hb_b.status, 200);

        // Patch alias & group on Host A.
        let patch = api::handle(
            &state,
            &req(
                "PATCH",
                &format!("/api/v1/devices/{dev_a}"),
                Some(&token),
                Some(json!({ "alias": "客厅 Mac Mini", "groupName": "家里" })),
            ),
        );
        assert_eq!(patch.status, 200);

        // List devices verifies online, locked, alias, group.
        let list = api::handle(&state, &req("GET", "/api/v1/devices", Some(&token), None));
        assert_eq!(list.status, 200);
        let devices = json_body(&list)["devices"].as_array().unwrap().clone();
        assert_eq!(devices.len(), 2);
        let a = devices.iter().find(|d| d["id"] == dev_a).unwrap();
        assert_eq!(a["alias"], "客厅 Mac Mini");
        assert_eq!(a["groupName"], "家里");
        assert_eq!(a["online"], true);
        assert_eq!(a["locked"], true);

        // Request remote kick on Host A; Host A sees kickRequested=true once.
        let kick = api::handle(
            &state,
            &req("POST", &format!("/api/v1/devices/{dev_a}/kick"), Some(&token), None),
        );
        assert_eq!(kick.status, 200);
        let hb_a2 = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/devices/heartbeat",
                Some(&token),
                Some(json!({
                    "hostKey": key_a,
                    "relayServer": "relay.example.com:4433",
                    "controlCode": "106925",
                    "name": "leo's Mac Mini",
                    "locked": false
                })),
            ),
        );
        assert_eq!(json_body(&hb_a2)["kickRequested"], true);

        // Enqueue cross-subnet WoL for Host A; sibling Host B picks it up and acks it.
        let wol = api::handle(
            &state,
            &req("POST", &format!("/api/v1/devices/{dev_a}/wol"), Some(&token), None),
        );
        assert_eq!(wol.status, 200);
        assert_eq!(json_body(&wol)["onlineHelpers"], 1);
        let hb_b2 = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/devices/heartbeat",
                Some(&token),
                Some(json!({
                    "hostKey": key_b,
                    "relayServer": "relay.example.com:4433",
                    "controlCode": "204888",
                    "name": "Office-PC"
                })),
            ),
        );
        let jobs = json_body(&hb_b2)["pendingWol"].as_array().unwrap().clone();
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0]["targetMac"], "AA:BB:CC:DD:EE:01");
        let job_id = jobs[0]["id"].as_str().unwrap();
        let ack = api::handle(
            &state,
            &req("POST", &format!("/api/v1/wol/{job_id}/ack"), Some(&token), None),
        );
        assert_eq!(ack.status, 200);

        // One-time guest assist code works once, then returns 404.
        let gc = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/guest-codes",
                Some(&token),
                Some(json!({
                    "relayServer": "relay.example.com:4433",
                    "controlCode": "106925",
                    "hostKey": key_a,
                    "pairingCode": "987654",
                    "label": "临时协助"
                })),
            ),
        );
        assert_eq!(gc.status, 201);
        let code = json_body(&gc)["code"].as_str().unwrap().to_owned();
        let redeem1 = api::handle(
            &state,
            &req("POST", "/api/v1/guest-codes/redeem", None, Some(json!({ "code": code }))),
        );
        assert_eq!(redeem1.status, 200);
        assert_eq!(json_body(&redeem1)["controlCode"], "106925");
        let redeem2 = api::handle(
            &state,
            &req("POST", "/api/v1/guest-codes/redeem", None, Some(json!({ "code": code }))),
        );
        assert_eq!(redeem2.status, 404);

        // Logout revokes the token immediately.
        let out = api::handle(&state, &req("POST", "/api/v1/auth/logout", Some(&token), None));
        assert_eq!(out.status, 200);
        let after = api::handle(&state, &req("GET", "/api/v1/auth/me", Some(&token), None));
        assert_eq!(after.status, 401);
    }

    #[test]
    fn admin_relay_config_and_session_kill_switch() {
        let state = test_state(None);
        let reg = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "username": "admin", "password": "password123" })),
            ),
        );
        let token = json_body(&reg)["token"].as_str().unwrap().to_owned();

        // Admin HTML console served.
        let html = api::handle(&state, &req("GET", "/admin", None, None));
        assert_eq!(html.status, 200);
        assert!(String::from_utf8_lossy(&html.body).contains("Airhand Sidecar"));

        // Save primary relay via admin API and read back via client config endpoint.
        let save = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/admin/relays",
                Some(&token),
                Some(json!({
                    "name": "liutian 主中继",
                    "server": "relay.example.com:4433",
                    "fingerprint": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                    "isPrimary": true
                })),
            ),
        );
        assert_eq!(save.status, 200);

        let cfg = api::handle(&state, &req("GET", "/api/v1/config/relays", Some(&token), None));
        assert_eq!(cfg.status, 200);
        let relays = json_body(&cfg)["relays"].as_array().unwrap().clone();
        assert_eq!(relays.len(), 1);
        assert_eq!(relays[0]["server"], "relay.example.com:4433");
        assert_eq!(relays[0]["isPrimary"], true);

        // Overview returns audit trail and active sessions.
        let ov = api::handle(&state, &req("GET", "/api/v1/admin/overview", Some(&token), None));
        assert_eq!(ov.status, 200);
        assert!(!json_body(&ov)["audit"].as_array().unwrap().is_empty());
        assert_eq!(json_body(&ov)["sessions"].as_array().unwrap().len(), 1);
    }
}
