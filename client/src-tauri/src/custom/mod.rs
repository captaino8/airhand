//! 私有定制扩展模块目录：与上游源码高度隔离，降低后续 rebase 冲突成本。

#[cfg(target_os = "macos")]
pub mod mac_shortcuts;

#[cfg(not(target_os = "macos"))]
pub mod mac_shortcuts {
    use tauri::AppHandle;

    pub fn set_capture(_app: &AppHandle, _enabled: bool) -> Result<bool, String> {
        Ok(false)
    }

    pub fn stop() {}
}
