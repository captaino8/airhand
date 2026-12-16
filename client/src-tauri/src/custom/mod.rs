//! 私有定制扩展模块目录：与上游源码高度隔离，降低后续 rebase 冲突成本。

pub mod account;
pub mod battery;
pub mod commands;
pub mod file_manager;
pub mod lan_discovery;
pub mod readiness;
pub mod unlock;
pub mod vault;
pub mod wol;

#[cfg(target_os = "macos")]
pub mod mac_clipfiles;

#[cfg(target_os = "macos")]
pub mod mac_shortcuts;

#[cfg(target_os = "macos")]
pub mod mac_unlock_daemon;

#[cfg(windows)]
pub mod win_unlock;

#[cfg(not(target_os = "macos"))]
pub mod mac_shortcuts {
    use tauri::AppHandle;

    pub fn set_capture(_app: &AppHandle, _enabled: bool) -> Result<bool, String> {
        Ok(false)
    }

    pub fn stop() {}
}
