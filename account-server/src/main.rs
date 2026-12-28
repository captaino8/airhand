//! Airhand Account & Device Directory Sidecar (`airhand-account-server`).
//!
//! Deploys alongside the untouched upstream `airhand-server` Docker container.
//! Never stores host OS unlock passwords (those stay strictly in controller Keychain/DPAPI).

mod admin;
mod api;
mod auth;
mod db;
mod http;

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, bail};
use rustls::ServerConfig;
use rustls_pki_types::pem::PemObject;
use rustls_pki_types::{CertificateDer, PrivateKeyDer};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;
use tracing::{info, warn};

use api::AppState;
use auth::load_or_create_secret;
use db::Db;

const TLS_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const TLS_RELOAD_INTERVAL: Duration = Duration::from_secs(3600);

fn file_mtime(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).ok()?.modified().ok()
}

fn env_non_empty(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

fn load_tls_acceptor(cert_path: Option<&Path>, key_path: Option<&Path>) -> Result<Option<TlsAcceptor>> {
    let (cert_path, key_path) = match (cert_path, key_path) {
        (Some(c), Some(k)) => (c, k),
        (None, None) => return Ok(None),
        _ => bail!("set both ACCOUNT_TLS_CERT and ACCOUNT_TLS_KEY, or neither"),
    };

    let certs: Vec<CertificateDer<'static>> = CertificateDer::pem_file_iter(cert_path)
        .with_context(|| format!("failed to open TLS certificate {}", cert_path.display()))?
        .collect::<std::result::Result<Vec<_>, _>>()
        .with_context(|| format!("failed to parse TLS certificate {}", cert_path.display()))?;
    if certs.is_empty() {
        bail!("no PEM certificates found in {}", cert_path.display());
    }
    let key = PrivateKeyDer::from_pem_file(key_path)
        .with_context(|| format!("failed to load TLS private key {}", key_path.display()))?;

    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut cfg = ServerConfig::builder_with_provider(provider)
    .with_safe_default_protocol_versions()
    .context("failed to configure TLS protocol versions")?
    .with_no_client_auth()
    .with_single_cert(certs, key)
    .context("TLS certificate and private key do not match")?;
    cfg.alpn_protocols = vec![b"http/1.1".to_vec()];

    Ok(Some(TlsAcceptor::from(Arc::new(cfg))))
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info".into()),
        )
        .init();

    let tls_cert = env_non_empty("ACCOUNT_TLS_CERT").map(PathBuf::from);
    let tls_key = env_non_empty("ACCOUNT_TLS_KEY").map(PathBuf::from);
    let tls = load_tls_acceptor(tls_cert.as_deref(), tls_key.as_deref())?;

    let default_listen = if tls.is_some() {
        "0.0.0.0:443"
    } else {
        "0.0.0.0:4434"
    };
    let listen = env_non_empty("ACCOUNT_LISTEN").unwrap_or_else(|| default_listen.into());
    let db_path = PathBuf::from(
        env_non_empty("ACCOUNT_DB").unwrap_or_else(|| "/data/account.db".into()),
    );
    let altstore_dir = env_non_empty("ACCOUNT_ALTSTORE_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            db_path
                .parent()
                .map(|p| p.join("altstore"))
                .unwrap_or_else(|| PathBuf::from("/data/altstore"))
        });
    let updates_dir = env_non_empty("ACCOUNT_UPDATES_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            db_path
                .parent()
                .map(|p| p.join("updates"))
                .unwrap_or_else(|| PathBuf::from("/data/updates"))
        });
    let invite_code = env_non_empty("ACCOUNT_INVITE_CODE");
    let allow_register = std::env::var("ACCOUNT_ALLOW_REGISTER")
        .map(|v| !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"))
        .unwrap_or(true);
    let admin_enabled = std::env::var("ACCOUNT_ADMIN_ENABLED")
        .map(|v| !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"))
        .unwrap_or(true);
    let admin_user = env_non_empty("ACCOUNT_ADMIN_USER");
    let admin_password = env_non_empty("ACCOUNT_ADMIN_PASSWORD");
    let default_relay = std::env::var("ACCOUNT_DEFAULT_RELAY").unwrap_or_default();
    let default_relay_fp = std::env::var("ACCOUNT_DEFAULT_RELAY_FP").unwrap_or_default();
    let env_secret = std::env::var("ACCOUNT_JWT_SECRET").ok();

    let jwt_secret = load_or_create_secret(&db_path, env_secret.as_deref())?;
    let db = Db::open(&db_path)?;
    db.seed_default_relay(&default_relay, &default_relay_fp)?;
    bootstrap_default_super_admin(&db, admin_user.as_deref(), admin_password.as_deref())?;

    let state = Arc::new(AppState {
        db,
        jwt_secret,
        invite_code,
        allow_register,
        admin_enabled,
        admin_user,
        altstore_dir,
        updates_dir,
    });

    let tls_enabled = tls.is_some();
    let tls_holder = Arc::new(RwLock::new(tls));
    if let (Some(cert_path), Some(key_path)) = (tls_cert.clone(), tls_key.clone()) {
        let holder = tls_holder.clone();
        tokio::spawn(async move {
            let mut last = (file_mtime(&cert_path), file_mtime(&key_path));
            let mut ticker = tokio::time::interval(TLS_RELOAD_INTERVAL);
            ticker.tick().await;
            loop {
                ticker.tick().await;
                let cur = (file_mtime(&cert_path), file_mtime(&key_path));
                if cur != last {
                    match load_tls_acceptor(Some(&cert_path), Some(&key_path)) {
                        Ok(Some(next)) => {
                            if let Ok(mut w) = holder.write() {
                                *w = Some(next);
                            }
                            last = cur;
                            info!("reloaded renewed TLS certificate and private key");
                        }
                        Ok(None) => {}
                        Err(e) => warn!("failed to reload TLS certificate (keeping current): {e:#}"),
                    }
                }
            }
        });
    }

    let listener = TcpListener::bind(&listen).await?;
    info!(
        listen = %listener.local_addr()?,
        tls = tls_enabled,
        db = %db_path.display(),
        invite_required = state.invite_code.is_some(),
        allow_register = state.allow_register,
        "airhand-account-server listening"
    );

    serve(listener, state, tls_holder).await
}

const DEFAULT_SUPER_ADMIN_EMAIL: &str = "admin@airhand.local";

/// Ensure a default super-admin account exists on startup (idempotent; never overwrites an existing password).
fn bootstrap_default_super_admin(
    db: &Db,
    admin_user_env: Option<&str>,
    admin_password_env: Option<&str>,
) -> Result<()> {
    let raw_account = match admin_user_env {
        Some(u) => u,
        None if db.user_count()? == 0 => DEFAULT_SUPER_ADMIN_EMAIL,
        None => return Ok(()),
    };
    let account = api::normalize_account(raw_account).unwrap_or_else(|_| raw_account.trim().to_owned());
    let (password, generated) = match admin_password_env {
        Some(p) if p.len() >= 6 && p.len() <= 128 => (p.to_owned(), false),
        Some(_) => bail!("ACCOUNT_ADMIN_PASSWORD must be 6-128 characters"),
        None if db.user_count()? == 0 => (auth::random_hex(8), true),
        None => {
            // Admin account may already exist; promote if present, otherwise skip without password.
            if let Some(u) = db.find_user(&account)?
                && !u.is_admin
            {
                let _ = db.bootstrap_super_admin(&account, &u.password_hash)?;
            }
            return Ok(());
        }
    };

    let hash = auth::hash_password(&password);
    if let Some(created) = db.bootstrap_super_admin(&account, &hash)? {
        db.record_audit(
            Some(created.id),
            &created.username,
            "system.bootstrap_super_admin",
            &created.username,
            if generated { "auto-generated password" } else { "configured via env" },
        );
        if generated {
            warn!(
                account = %created.username,
                password = %password,
                "bootstrapped default super-admin account (please change password in /admin or set ACCOUNT_ADMIN_PASSWORD)"
            );
        } else {
            info!(
                account = %created.username,
                "bootstrapped default super-admin account from ACCOUNT_ADMIN_PASSWORD"
            );
        }
    }
    Ok(())
}

async fn handle_connection<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    peer: SocketAddr,
    state: Arc<AppState>,
) {
    match http::read_request(&mut stream).await {
        Ok(req) => {
            let resp = api::handle(&state, &req);
            if let Err(e) = http::write_response(&mut stream, &resp).await {
                warn!(%peer, "write response failed: {e}");
            }
        }
        Err(e) => {
            let _ = http::write_response(
                &mut stream,
                &http::HttpResponse::error(400, e.to_string()),
            )
            .await;
        }
    }
    let _ = stream.shutdown().await;
}

async fn serve(
    listener: TcpListener,
    state: Arc<AppState>,
    tls: Arc<RwLock<Option<TlsAcceptor>>>,
) -> Result<()> {
    loop {
        tokio::select! {
            res = listener.accept() => {
                let (stream, peer) = match res {
                    Ok(v) => v,
                    Err(e) => {
                        warn!("accept error: {e}");
                        continue;
                    }
                };
                let state = state.clone();
                let acceptor = tls.read().ok().and_then(|g| g.clone());
                tokio::spawn(async move {
                    let _ = stream.set_nodelay(true);
                    match acceptor {
                        Some(acceptor) => {
                            match tokio::time::timeout(TLS_HANDSHAKE_TIMEOUT, acceptor.accept(stream)).await {
                                Ok(Ok(tls_stream)) => handle_connection(tls_stream, peer, state).await,
                                Ok(Err(e)) => warn!(%peer, "TLS handshake failed: {e}"),
                                Err(_) => warn!(%peer, "TLS handshake timed out"),
                            }
                        }
                        None => handle_connection(stream, peer, state).await,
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
            altstore_dir: dir.join("altstore"),
            updates_dir: dir.join("updates"),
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
                Some(json!({ "username": "leo@example.com", "password": "password123", "inviteCode": "WRONG" })),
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
                Some(json!({ "username": "leo@example.com", "password": "password123", "inviteCode": "SECRET-INVITE" })),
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
                    "relayServer": "relay.example.com:443",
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
                    "relayServer": "relay.example.com:443",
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
                    "relayServer": "relay.example.com:443",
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
                    "relayServer": "relay.example.com:443",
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
                    "relayServer": "relay.example.com:443",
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
                Some(json!({ "username": "admin@example.com", "password": "password123" })),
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
                    "name": "主中继",
                    "server": "relay.example.com:443",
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
        assert_eq!(relays[0]["server"], "relay.example.com:443");
        assert_eq!(relays[0]["isPrimary"], true);

        // Overview returns audit trail and active sessions.
        let ov = api::handle(&state, &req("GET", "/api/v1/admin/overview", Some(&token), None));
        assert_eq!(ov.status, 200);
        assert!(!json_body(&ov)["audit"].as_array().unwrap().is_empty());
        assert_eq!(json_body(&ov)["sessions"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn tls_config_requires_both_cert_and_key() {
        assert!(load_tls_acceptor(None, None).unwrap().is_none());
        assert!(load_tls_acceptor(Some(Path::new("/nonexistent/fullchain.pem")), None).is_err());
        assert!(load_tls_acceptor(None, Some(Path::new("/nonexistent/privkey.pem"))).is_err());
    }

    #[tokio::test]
    async fn generic_http_roundtrip_over_duplex_stream() {
        let (mut client, mut server) = tokio::io::duplex(4096);
        let req_bytes = b"GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n";
        let state = test_state(None);
        let srv = tokio::spawn(async move {
            let req = http::read_request(&mut server).await.unwrap();
            let resp = api::handle(&state, &req);
            http::write_response(&mut server, &resp).await.unwrap();
            server.shutdown().await.unwrap();
        });
        client.write_all(req_bytes).await.unwrap();
        let mut out = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut client, &mut out).await.unwrap();
        srv.await.unwrap();
        let text = String::from_utf8_lossy(&out);
        assert!(text.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(text.contains("\"status\":\"ok\""));
    }

    #[test]
    fn email_and_phone_auth_normalization() {
        let state = test_state(None);

        // Reject non-email / non-phone identifiers.
        for bad_id in ["abc", "12345", "bad@", "@example.com", "foo@bar", "a..b@example.com"] {
            let r = api::handle(
                &state,
                &req(
                    "POST",
                    "/api/v1/auth/register",
                    None,
                    Some(json!({ "username": bad_id, "password": "password123" })),
                ),
            );
            assert_eq!(r.status, 400, "should reject {bad_id}");
        }

        // Email normalizes to lowercase and supports case-insensitive login.
        let r_email = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "email": "Leo+Airhand@Example.COM", "password": "password123" })),
            ),
        );
        assert_eq!(r_email.status, 200);
        assert_eq!(json_body(&r_email)["user"]["username"], "leo+airhand@example.com");

        let l_email = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/login",
                None,
                Some(json!({ "username": "LEO+airhand@example.com", "password": "password123" })),
            ),
        );
        assert_eq!(l_email.status, 200);

        // Phone supports spaces/dashes and CN +86 equivalence for login & duplicate check.
        let r_phone = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "phone": "+86 138-0013-8000", "password": "password123" })),
            ),
        );
        assert_eq!(r_phone.status, 200);
        assert_eq!(json_body(&r_phone)["user"]["username"], "+8613800138000");

        let dup_phone = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/register",
                None,
                Some(json!({ "username": "13800138000", "password": "password123" })),
            ),
        );
        assert_eq!(dup_phone.status, 409);

        let l_phone_local = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/login",
                None,
                Some(json!({ "username": "138 0013 8000", "password": "password123" })),
            ),
        );
        assert_eq!(l_phone_local.status, 200);
        assert_eq!(json_body(&l_phone_local)["user"]["username"], "+8613800138000");
    }

    #[test]
    fn default_super_admin_bootstrap_and_password_change() {
        let state = test_state(Some("INVITE-ONLY"));
        bootstrap_default_super_admin(&state.db, None, Some("SuperSecret99!")).unwrap();
        // Idempotent second call must not fail or overwrite later password changes.
        bootstrap_default_super_admin(&state.db, None, Some("AnotherPass99!")).unwrap();

        let login = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/login",
                None,
                Some(json!({ "username": DEFAULT_SUPER_ADMIN_EMAIL, "password": "SuperSecret99!" })),
            ),
        );
        assert_eq!(login.status, 200);
        let token = json_body(&login)["token"].as_str().unwrap().to_owned();

        // Super-admin has immediate access to /api/v1/admin/overview.
        let ov = api::handle(&state, &req("GET", "/api/v1/admin/overview", Some(&token), None));
        assert_eq!(ov.status, 200);

        // Change password via /api/v1/auth/password.
        let chg = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/password",
                Some(&token),
                Some(json!({
                    "currentPassword": "SuperSecret99!",
                    "newPassword": "NewStrongPassword2026!"
                })),
            ),
        );
        assert_eq!(chg.status, 200);

        // Old password fails, new password succeeds.
        let old_login = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/login",
                None,
                Some(json!({ "username": DEFAULT_SUPER_ADMIN_EMAIL, "password": "SuperSecret99!" })),
            ),
        );
        assert_eq!(old_login.status, 401);

        let new_login = api::handle(
            &state,
            &req(
                "POST",
                "/api/v1/auth/login",
                None,
                Some(json!({ "username": DEFAULT_SUPER_ADMIN_EMAIL, "password": "NewStrongPassword2026!" })),
            ),
        );
        assert_eq!(new_login.status, 200);
    }
}
