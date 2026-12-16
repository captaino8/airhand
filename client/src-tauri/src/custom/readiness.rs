//! One-click Unattended Readiness Self-Check for host devices.
//!
//! Aggregates OS permissions, auto-start, lock-screen unlock daemon, privacy screen,
//! lock-on-end, prevent-sleep, account sign-in, and WoL MAC detection into a single status payload.

use serde::Serialize;

use crate::status::StatusHub;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadinessItem {
    pub id: String,
    pub ok: bool,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadinessReport {
    pub platform: String,
    pub screen_locked: bool,
    pub can_unlock: bool,
    pub daemon_status: String,
    pub mac_addrs: Vec<String>,
    pub lan_ips: Vec<String>,
    pub items: Vec<ReadinessItem>,
}

pub fn check(hub: &StatusHub) -> ReadinessReport {
    let app_status = hub.borrow().clone();
    let host = &app_status.host;
    let mac_addrs = super::wol::local_mac_addresses();
    let lan_ips = super::wol::local_lan_ips();
    let screen_locked = super::unlock::is_screen_locked();
    let can_unlock = super::unlock::can_unlock();
    let mut items = Vec::new();

    #[cfg(target_os = "macos")]
    let daemon_status = {
        let perms = crate::host::macos::permissions();
        items.push(ReadinessItem {
            id: "screenPermission".into(),
            ok: perms.screen,
            detail: if perms.screen { "granted" } else { "missing" }.into(),
        });
        items.push(ReadinessItem {
            id: "inputPermission".into(),
            ok: perms.input,
            detail: if perms.input { "granted" } else { "missing" }.into(),
        });
        let login_ok = matches!(app_status.login_item, Some(crate::login_item::State::On));
        items.push(ReadinessItem {
            id: "autoStart".into(),
            ok: login_ok,
            detail: format!("{:?}", app_status.login_item),
        });
        let ds = super::mac_unlock_daemon::daemon_status();
        let ds_str = format!("{ds:?}");
        items.push(ReadinessItem {
            id: "unlockDaemon".into(),
            ok: ds == super::mac_unlock_daemon::DaemonStatus::Running,
            detail: ds_str.clone(),
        });
        ds_str
    };

    #[cfg(windows)]
    let daemon_status = {
        let svc_ok = app_status.service.is_some_and(|s| s.connected);
        items.push(ReadinessItem {
            id: "unlockDaemon".into(),
            ok: svc_ok,
            detail: if svc_ok { "serviceRunning" } else { "userMode" }.into(),
        });
        items.push(ReadinessItem {
            id: "autoStart".into(),
            ok: svc_ok || app_status.user_autostart == Some(true),
            detail: if svc_ok { "service" } else { "user" }.into(),
        });
        if svc_ok { "Running" } else { "UserMode" }.into()
    };

    #[cfg(not(any(target_os = "macos", windows)))]
    let daemon_status = String::from("Unsupported");

    items.push(ReadinessItem {
        id: "lockOnEnd".into(),
        ok: host.lock_on_end == Some(true),
        detail: if host.lock_on_end == Some(true) {
            "enabled"
        } else {
            "disabled"
        }
        .into(),
    });
    let auto_privacy = host
        .privacy_settings
        .and_then(|p| p.policy)
        == Some(crate::config::PrivacyPolicy::Automatic);
    items.push(ReadinessItem {
        id: "autoPrivacy".into(),
        ok: auto_privacy,
        detail: if auto_privacy { "automatic" } else { "manual" }.into(),
    });
    items.push(ReadinessItem {
        id: "accountSync".into(),
        ok: super::account::status().signed_in,
        detail: super::account::status()
            .username
            .unwrap_or_else(|| "signedOut".into()),
    });
    items.push(ReadinessItem {
        id: "wolReady".into(),
        ok: !mac_addrs.is_empty(),
        detail: mac_addrs.first().cloned().unwrap_or_else(|| "noMac".into()),
    });

    ReadinessReport {
        platform: if cfg!(target_os = "macos") {
            "mac"
        } else if cfg!(windows) {
            "windows"
        } else {
            "linux"
        }
        .into(),
        screen_locked,
        can_unlock,
        daemon_status,
        mac_addrs,
        lan_ips,
        items,
    }
}
