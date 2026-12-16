// 发布版不显示控制台窗口
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    #[cfg(target_os = "macos")]
    if std::env::args().any(|a| a == "--unlock-daemon") {
        airhand_lib::custom::mac_unlock_daemon::run_daemon();
    }
    airhand_lib::run();
}
