//! Client integration for the standalone `account-server` Docker sidecar.
//!
//! Handles account sign-in/register/logout, live cloud device list, device alias/group sync,
//! remote kick, one-time guest assist codes, and background host heartbeat + WoL relay execution.
//! Never uploads any host OS unlock passwords.

use std::path::PathBuf;
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::time::Duration;

use anyhow::{Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tracing::{debug, info, warn};

use crate::status::StatusHub;

const HEARTBEAT_EVERY: Duration = Duration::from_secs(15);
const HTTP_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountSession {
    pub server_url: String,
    pub token: String,
    pub username: String,
    #[serde(default)]
    pub device_id: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountStatus {
    pub signed_in: bool,
    pub server_url: String,
    pub username: Option<String>,
    pub device_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudDevice {
    pub id: String,
    pub host_key: String,
    pub relay_server: String,
    pub control_code: String,
    pub name: String,
    pub alias: Option<String>,
    pub group_name: Option<String>,
    pub os: String,
    pub platform: String,
    #[serde(default)]
    pub mac_addrs: Vec<String>,
    #[serde(default)]
    pub lan_addrs: Vec<String>,
    #[serde(default)]
    pub config: Option<Value>,
    pub locked: bool,
    pub online: bool,
    pub last_seen_ms: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestCodeInfo {
    pub code: String,
    pub relay_server: String,
    pub control_code: String,
    pub host_key: Option<String>,
    pub pairing_code: Option<String>,
    pub label: Option<String>,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudRelay {
    pub id: i64,
    pub name: String,
    pub server: String,
    pub fingerprint: String,
    pub is_primary: bool,
    pub updated_at: i64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WolJob {
    id: String,
    target_mac: String,
    broadcast_ip: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct HeartbeatReply {
    device_id: String,
    kick_requested: bool,
    #[serde(default)]
    pending_wol: Vec<WolJob>,
}

static SESSION: LazyLock<Mutex<Option<AccountSession>>> = LazyLock::new(|| Mutex::new(load_file()));
static HEARTBEAT_WAKE: LazyLock<(Mutex<bool>, Condvar)> =
    LazyLock::new(|| (Mutex::new(false), Condvar::new()));

fn wake_heartbeat() {
    let (lock, cvar) = &*HEARTBEAT_WAKE;
    if let Ok(mut pending) = lock.lock() {
        *pending = true;
        cvar.notify_all();
    }
}

fn wait_for_heartbeat(timeout: Duration) {
    let (lock, cvar) = &*HEARTBEAT_WAKE;
    if let Ok(mut pending) = lock.lock() {
        if !*pending {
            let (guard, _) = cvar.wait_timeout(pending, timeout).unwrap();
            pending = guard;
        }
        *pending = false;
    } else {
        std::thread::sleep(timeout);
    }
}

fn session_path() -> PathBuf {
    let base = crate::config::path()
        .and_then(|p| p.parent().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."));
    base.join("custom-account.json")
}

fn load_file() -> Option<AccountSession> {
    let text = std::fs::read_to_string(session_path()).ok()?;
    let sess: AccountSession = serde_json::from_str(&text).ok()?;
    (!sess.server_url.is_empty() && !sess.token.is_empty()).then_some(sess)
}

fn save_file(sess: Option<&AccountSession>) -> Result<()> {
    let path = session_path();
    match sess {
        Some(s) => {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(&path, serde_json::to_string_pretty(s)?)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
            }
        }
        None => {
            if path.exists() {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
    Ok(())
}

fn normalize_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        bail!("account server URL is empty");
    }
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        Ok(trimmed.to_owned())
    } else {
        Ok(format!("http://{trimmed}"))
    }
}

fn http_agent() -> ureq::Agent {
    let cfg = ureq::Agent::config_builder()
        .timeout_global(Some(HTTP_TIMEOUT))
        .http_status_as_error(false)
        .build();
    cfg.into()
}

fn api_call(
    method: &str,
    base_url: &str,
    path: &str,
    token: Option<&str>,
    body: Option<&Value>,
) -> Result<Value> {
    let url = format!("{base_url}{path}");
    let agent = http_agent();
    let mut resp = match method {
        "GET" => {
            let mut req = agent.get(&url);
            if let Some(t) = token {
                req = req.header("Authorization", &format!("Bearer {t}"));
            }
            req.call()?
        }
        "DELETE" => {
            let mut req = agent.delete(&url);
            if let Some(t) = token {
                req = req.header("Authorization", &format!("Bearer {t}"));
            }
            req.call()?
        }
        "PATCH" => {
            let mut req = agent
                .patch(&url)
                .header("Content-Type", "application/json");
            if let Some(t) = token {
                req = req.header("Authorization", &format!("Bearer {t}"));
            }
            let bytes = serde_json::to_vec(&body.cloned().unwrap_or_else(|| json!({})))?;
            req.send(&bytes[..])?
        }
        _ => {
            let mut req = agent
                .post(&url)
                .header("Content-Type", "application/json");
            if let Some(t) = token {
                req = req.header("Authorization", &format!("Bearer {t}"));
            }
            let bytes = serde_json::to_vec(&body.cloned().unwrap_or_else(|| json!({})))?;
            req.send(&bytes[..])?
        }
    };

    let status = resp.status().as_u16();
    let text = resp.body_mut().read_to_string().unwrap_or_default();
    let val: Value = serde_json::from_str(&text).unwrap_or_else(|_| json!({ "raw": text }));
    if !(200..300).contains(&status) {
        let msg = val
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("request failed");
        bail!("HTTP {status}: {msg}");
    }
    Ok(val)
}

pub fn status() -> AccountStatus {
    let guard = SESSION.lock().unwrap();
    match guard.as_ref() {
        Some(s) => AccountStatus {
            signed_in: true,
            server_url: s.server_url.clone(),
            username: Some(s.username.clone()),
            device_id: s.device_id.clone(),
        },
        None => AccountStatus {
            signed_in: false,
            server_url: default_account_server_url(),
            username: None,
            device_id: None,
        },
    }
}

/// Derive a sensible default account-server URL:
/// 1) Compile-time `AIRHAND_ACCOUNT_URL` (injected via Actions Secret),
/// 2) Otherwise `<configured-relay-host>:4434`.
pub fn default_account_server_url() -> String {
    if let Some(baked) = option_env!("AIRHAND_ACCOUNT_URL")
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return baked.trim_end_matches('/').to_owned();
    }
    let relay = crate::config::watch_link().borrow().server.clone();
    let host = relay
        .split(':')
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("127.0.0.1");
    format!("http://{host}:4434")
}

pub fn login(server_url: &str, username: &str, password: &str) -> Result<AccountStatus> {
    let base = normalize_url(server_url)?;
    let (device_label, _) = crate::sysinfo::host_identity();
    let res = api_call(
        "POST",
        &base,
        "/api/v1/auth/login",
        None,
        Some(&json!({
            "username": username.trim(),
            "password": password,
            "deviceLabel": device_label,
        })),
    )?;
    save_auth_response(&base, &res)
}

pub fn register(
    server_url: &str,
    username: &str,
    password: &str,
    invite_code: &str,
) -> Result<AccountStatus> {
    let base = normalize_url(server_url)?;
    let (device_label, _) = crate::sysinfo::host_identity();
    let res = api_call(
        "POST",
        &base,
        "/api/v1/auth/register",
        None,
        Some(&json!({
            "username": username.trim(),
            "password": password,
            "inviteCode": invite_code.trim(),
            "deviceLabel": device_label,
        })),
    )?;
    save_auth_response(&base, &res)
}

fn save_auth_response(base: &str, res: &Value) -> Result<AccountStatus> {
    let token = res
        .get("token")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing token in auth response"))?
        .to_owned();
    let username = res
        .get("user")
        .and_then(|u| u.get("username"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let sess = AccountSession {
        server_url: base.to_owned(),
        token,
        username,
        device_id: None,
    };
    save_file(Some(&sess))?;
    *SESSION.lock().unwrap() = Some(sess);
    // Best-effort pull of dynamic relay config managed in `/admin`.
    let _ = sync_cloud_relays_to_local();
    // Wake background heartbeat thread immediately so this machine appears in cloud devices within ~1s.
    wake_heartbeat();
    Ok(status())
}

pub fn fetch_cloud_relays() -> Result<Vec<CloudRelay>> {
    let sess = current_session()?;
    let val = api_call(
        "GET",
        &sess.server_url,
        "/api/v1/config/relays",
        Some(&sess.token),
        None,
    )?;
    let list = val
        .get("relays")
        .cloned()
        .unwrap_or_else(|| Value::Array(Vec::new()));
    Ok(serde_json::from_value(list)?)
}

/// Pull dynamic relay list from `account-server` and apply primary + backup relays to local `config.toml`.
pub fn sync_cloud_relays_to_local() -> Result<Vec<CloudRelay>> {
    let list = fetch_cloud_relays()?;
    if list.is_empty() {
        return Ok(list);
    }
    let primary = list
        .iter()
        .find(|r| r.is_primary)
        .or_else(|| list.first())
        .cloned();
    if let Some(p) = primary {
        let choice = crate::config::ServerChoice::new(&p.server, &p.fingerprint)?;
        let current = crate::config::ServerChoice::of(&crate::config::link());
        // Save backups first (excluding primary) so set_server never hits duplicate check.
        let backups: Vec<crate::config::relays::Relay> = list
            .iter()
            .filter(|r| r.server != choice.server)
            .map(|r| crate::config::relays::Relay {
                name: r.name.clone(),
                server: r.server.clone(),
                fingerprint: r.fingerprint.clone(),
                remembered: None,
            })
            .collect();
        if current.server != choice.server || current.fingerprint != choice.fingerprint {
            let _ = crate::config::relays::save(Vec::new());
            crate::config::set_server(&choice)?;
        }
        if !backups.is_empty() {
            let _ = crate::config::relays::save(backups);
        }
    }
    Ok(list)
}

pub fn logout() -> Result<AccountStatus> {
    let old = SESSION.lock().unwrap().take();
    save_file(None)?;
    if let Some(s) = old {
        let _ = api_call("POST", &s.server_url, "/api/v1/auth/logout", Some(&s.token), None);
    }
    Ok(status())
}

pub fn change_password(current_password: &str, new_password: &str) -> Result<()> {
    let sess = current_session()?;
    api_call(
        "POST",
        &sess.server_url,
        "/api/v1/auth/password",
        Some(&sess.token),
        Some(&json!({
            "currentPassword": current_password,
            "newPassword": new_password,
        })),
    )?;
    Ok(())
}

fn current_session() -> Result<AccountSession> {
    SESSION
        .lock()
        .unwrap()
        .clone()
        .ok_or_else(|| anyhow!("not signed in to account server"))
}

pub fn list_devices() -> Result<Vec<CloudDevice>> {
    let sess = current_session()?;
    let val = api_call("GET", &sess.server_url, "/api/v1/devices", Some(&sess.token), None)?;
    let list = val
        .get("devices")
        .cloned()
        .unwrap_or_else(|| Value::Array(Vec::new()));
    Ok(serde_json::from_value(list)?)
}

pub fn patch_device(
    device_id: &str,
    alias: Option<String>,
    group_name: Option<String>,
) -> Result<()> {
    let sess = current_session()?;
    api_call(
        "PATCH",
        &sess.server_url,
        &format!("/api/v1/devices/{device_id}"),
        Some(&sess.token),
        Some(&json!({ "alias": alias, "groupName": group_name })),
    )?;
    Ok(())
}

pub fn delete_device(device_id: &str) -> Result<()> {
    let sess = current_session()?;
    api_call(
        "DELETE",
        &sess.server_url,
        &format!("/api/v1/devices/{device_id}"),
        Some(&sess.token),
        None,
    )?;
    Ok(())
}

pub fn kick_device(device_id: &str) -> Result<()> {
    let sess = current_session()?;
    api_call(
        "POST",
        &sess.server_url,
        &format!("/api/v1/devices/{device_id}/kick"),
        Some(&sess.token),
        None,
    )?;
    Ok(())
}

/// Request cross-subnet WoL via `account-server` AND fire a local LAN WoL packet if MAC is known.
pub fn wake_device(device_id: &str, mac: Option<String>) -> Result<Value> {
    if let Some(m) = mac.as_deref().filter(|s| !s.trim().is_empty()) {
        let _ = super::wol::send_magic_packet(m, None);
    }
    let sess = current_session()?;
    api_call(
        "POST",
        &sess.server_url,
        &format!("/api/v1/devices/{device_id}/wol"),
        Some(&sess.token),
        Some(&json!({ "mac": mac })),
    )
}

pub fn create_guest_code(
    relay_server: &str,
    control_code: &str,
    host_key: Option<String>,
    pairing_code: Option<String>,
    label: Option<String>,
    ttl_secs: i64,
) -> Result<GuestCodeInfo> {
    let sess = current_session()?;
    let val = api_call(
        "POST",
        &sess.server_url,
        "/api/v1/guest-codes",
        Some(&sess.token),
        Some(&json!({
            "relayServer": relay_server,
            "controlCode": control_code,
            "hostKey": host_key,
            "pairingCode": pairing_code,
            "label": label,
            "ttlSecs": ttl_secs,
        })),
    )?;
    Ok(serde_json::from_value(val)?)
}

pub fn redeem_guest_code(server_url: &str, code: &str) -> Result<GuestCodeInfo> {
    let base = normalize_url(server_url)?;
    let val = api_call(
        "POST",
        &base,
        "/api/v1/guest-codes/redeem",
        None,
        Some(&json!({ "code": code.trim() })),
    )?;
    Ok(serde_json::from_value(val)?)
}

/// Spawn background thread that sends periodic host heartbeats and executes pending WoL/kick jobs.
pub fn start_background_sync(hub: StatusHub, on_kick: Arc<dyn Fn() + Send + Sync>) {
    let _ = std::thread::Builder::new()
        .name("airhand-account-sync".into())
        .spawn(move || {
            let platform = if cfg!(target_os = "macos") {
                "mac"
            } else if cfg!(windows) {
                "windows"
            } else {
                "linux"
            };
            let mut first = true;
            loop {
                wait_for_heartbeat(if first {
                    Duration::from_millis(1200)
                } else {
                    HEARTBEAT_EVERY
                });
                first = false;
                let Some(sess) = SESSION.lock().unwrap().clone() else {
                    continue;
                };
                let Some(host_priv) = crate::config::host_security().key else {
                    continue;
                };
                let host_id = airhand_link::secure::Identity::from_private(host_priv);
                let host_key = airhand_link::secure::hex(host_id.public());
                let host_status = hub.borrow().host.clone();
                let control_code = host_status
                    .code
                    .map(|c| format!("{c:06}"))
                    .unwrap_or_default();
                let relay_server = crate::config::watch_link().borrow().server.clone();
                let (name, os) = crate::sysinfo::host_identity();
                let mac_addrs = super::wol::local_mac_addresses();
                let lan_addrs: Vec<String> = super::wol::local_lan_ips()
                    .into_iter()
                    .map(|ip| format!("{ip}:4433"))
                    .collect();
                let locked = super::unlock::is_screen_locked();

                let body = json!({
                    "deviceId": sess.device_id,
                    "hostKey": host_key,
                    "relayServer": relay_server,
                    "controlCode": control_code,
                    "name": name,
                    "os": os,
                    "platform": platform,
                    "macAddrs": mac_addrs,
                    "lanAddrs": lan_addrs,
                    "locked": locked,
                });

                match api_call(
                    "POST",
                    &sess.server_url,
                    "/api/v1/devices/heartbeat",
                    Some(&sess.token),
                    Some(&body),
                ) {
                    Ok(val) => match serde_json::from_value::<HeartbeatReply>(val) {
                        Ok(reply) => {
                            if sess.device_id.as_deref() != Some(reply.device_id.as_str()) {
                                let mut guard = SESSION.lock().unwrap();
                                if let Some(cur) = guard.as_mut() {
                                    cur.device_id = Some(reply.device_id.clone());
                                    let _ = save_file(Some(cur));
                                }
                            }
                            if reply.kick_requested {
                                info!("remote kick received from account-server");
                                on_kick();
                            }
                            for job in reply.pending_wol {
                                info!(job_id = %job.id, mac = %job.target_mac, "executing cross-subnet WoL relay job");
                                match super::wol::send_magic_packet(
                                    &job.target_mac,
                                    Some(&job.broadcast_ip),
                                ) {
                                    Ok(()) => {
                                        let _ = api_call(
                                            "POST",
                                            &sess.server_url,
                                            &format!("/api/v1/wol/{}/ack", job.id),
                                            Some(&sess.token),
                                            None,
                                        );
                                    }
                                    Err(e) => warn!(job_id = %job.id, "WoL send failed: {e}"),
                                }
                            }
                        }
                        Err(e) => debug!("failed to decode heartbeat reply: {e}"),
                    },
                    Err(e) => debug!("account heartbeat failed: {e}"),
                }
            }
        });
}
