//! Tauri IPC command handlers for Phase 2 custom extensions.
//!
//! Kept isolated here so `src/lib.rs` only needs a minimal handler registration list.

use serde_json::Value;
use tauri::State;

use crate::AppState;

use super::account::{AccountStatus, CloudDevice, GuestCodeInfo};
use super::lan_discovery::{DirectTargetCheck, LanPeer};
use super::readiness::ReadinessReport;
use super::vault::VaultEntryMeta;

// ───────────────────────── Account Sidecar ─────────────────────────

#[tauri::command]
pub async fn custom_account_status() -> AccountStatus {
    super::account::status()
}

#[tauri::command]
pub async fn custom_account_login(
    server_url: String,
    username: String,
    password: String,
) -> Result<AccountStatus, String> {
    tokio::task::spawn_blocking(move || super::account::login(&server_url, &username, &password))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_register(
    server_url: String,
    username: String,
    password: String,
    invite_code: String,
) -> Result<AccountStatus, String> {
    tokio::task::spawn_blocking(move || {
        super::account::register(&server_url, &username, &password, &invite_code)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_logout() -> Result<AccountStatus, String> {
    tokio::task::spawn_blocking(super::account::logout)
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_devices() -> Result<Vec<CloudDevice>, String> {
    tokio::task::spawn_blocking(super::account::list_devices)
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_patch_device(
    device_id: String,
    alias: Option<String>,
    group_name: Option<String>,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        super::account::patch_device(&device_id, alias, group_name)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_delete_device(device_id: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || super::account::delete_device(&device_id))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_kick_device(device_id: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || super::account::kick_device(&device_id))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_account_wake_device(
    device_id: String,
    mac: Option<String>,
) -> Result<Value, String> {
    tokio::task::spawn_blocking(move || super::account::wake_device(&device_id, mac))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_guest_code_create(
    state: State<'_, AppState>,
    label: Option<String>,
    ttl_secs: Option<i64>,
) -> Result<GuestCodeInfo, String> {
    let host_status = state.hub.borrow().host.clone();
    let code = host_status
        .code
        .map(|c| format!("{c:06}"))
        .ok_or_else(|| "host is not currently online with a control code".to_owned())?;
    let relay_server = crate::config::watch_link().borrow().server.clone();
    let host_key = crate::config::host_security().key.map(|k| {
        let id = airhand_link::secure::Identity::from_private(k);
        airhand_link::secure::hex(id.public())
    });
    let pairing_code = host_status.pairing;
    let ttl = ttl_secs.unwrap_or(900);
    tokio::task::spawn_blocking(move || {
        super::account::create_guest_code(
            &relay_server,
            &code,
            host_key,
            pairing_code,
            label,
            ttl,
        )
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_guest_code_redeem(
    server_url: String,
    code: String,
) -> Result<GuestCodeInfo, String> {
    tokio::task::spawn_blocking(move || super::account::redeem_guest_code(&server_url, &code))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

// ───────────────────── Zero-Knowledge Unlock Vault ─────────────────────

#[tauri::command]
pub async fn custom_vault_list() -> Vec<VaultEntryMeta> {
    super::vault::list_meta()
}

#[tauri::command]
pub async fn custom_vault_save(
    host_key: String,
    password: String,
    auto_unlock: bool,
    require_biometric: bool,
) -> Result<VaultEntryMeta, String> {
    tokio::task::spawn_blocking(move || {
        super::vault::save_password(&host_key, password, auto_unlock, require_biometric)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_vault_update_flags(
    host_key: String,
    auto_unlock: bool,
    require_biometric: bool,
) -> Result<VaultEntryMeta, String> {
    tokio::task::spawn_blocking(move || {
        super::vault::update_flags(&host_key, auto_unlock, require_biometric)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_vault_delete(host_key: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || super::vault::delete_password(&host_key))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_vault_read_for_unlock(
    host_key: String,
    reason: Option<String>,
) -> Result<String, String> {
    let prompt = reason.unwrap_or_else(|| "Airhand 解锁远程电脑".into());
    tokio::task::spawn_blocking(move || {
        let secret = super::vault::read_password_for_unlock(&host_key, &prompt)?;
        Ok::<String, anyhow::Error>(secret.as_str().to_owned())
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

// ───────────────────── Readiness & Unlock Daemon ─────────────────────

#[tauri::command]
pub async fn custom_readiness_check(state: State<'_, AppState>) -> Result<ReadinessReport, String> {
    let hub = state.hub.clone();
    tokio::task::spawn_blocking(move || super::readiness::check(&hub))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_set_unlock_daemon(on: bool) -> Result<String, String> {
    #[cfg(target_os = "macos")]
    {
        tokio::task::spawn_blocking(move || {
            let st = super::mac_unlock_daemon::set_daemon_enabled(on, true)?;
            Ok(format!("{st:?}"))
        })
        .await
        .map_err(|e| e.to_string())?
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = on;
        Err("SMAppService unlock daemon is only used on macOS".into())
    }
}

// ───────────────────── WoL & LAN/Tailscale Discovery ─────────────────────

#[tauri::command]
pub async fn custom_wol_send_local(
    mac: String,
    broadcast_ip: Option<String>,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        super::wol::send_magic_packet(&mac, broadcast_ip.as_deref())
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn custom_lan_peers() -> Vec<LanPeer> {
    super::lan_discovery::list_peers()
}

#[tauri::command]
pub async fn custom_check_direct_target(addr: String) -> Result<DirectTargetCheck, String> {
    tokio::task::spawn_blocking(move || super::lan_discovery::normalize_direct_target(&addr))
        .await
        .map_err(|e| e.to_string())?
}
