//! Linux：桌面到底有没有显示托盘图标。
//!
//! AppIndicator 库在不代表有地方显示（GNOME 默认就没有）。只在托盘里运行（登录时自动启动）又没有托盘的话，用户看不到
//! Airhand 在运行，也没法停止共享，所以这时打开主窗口。面板常常比自动启动的程序晚出来，重启时也会消失一会儿，都先等一等。
//! 图标本身的重新登记由 AppIndicator 自己做。

use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

/// 登录时等面板出来
const LOGIN: Duration = Duration::from_secs(12);
/// 面板重启时等它回来
const RESTART: Duration = Duration::from_secs(8);

/// `changed`：托盘可能有变化时收到一个。每次没了托盘（等过之后）调用一次 `missing`。`changed` 的发送端没了就结束
fn supervise(
    changed: &Receiver<()>,
    present: impl Fn() -> bool,
    missing: impl Fn(),
    (login, restart, step): (Duration, Duration, Duration),
) {
    let mut grace = login;
    loop {
        let deadline = Instant::now() + grace;
        let mut reported = false;
        while !present() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() && !reported {
                missing();
                reported = true;
            }
            let ended = if reported {
                changed.recv().is_err()
            } else {
                changed.recv_timeout(step.min(left)) == Err(RecvTimeoutError::Disconnected)
            };
            if ended {
                return;
            }
        }
        while present() {
            if changed.recv().is_err() {
                return;
            }
        }
        grace = restart;
    }
}

#[cfg(target_os = "linux")]
pub use desktop::start;

#[cfg(target_os = "linux")]
mod desktop {
    use gio::prelude::*;
    use gio::{BusType, Cancellable, DBusCallFlags, DBusConnection, DBusSignalFlags};
    use tracing::{info, warn};
    use x11rb::protocol::xproto::ConnectionExt as _;

    use super::*;

    const WATCHER: &str = "org.kde.StatusNotifierWatcher";

    /// 有显示图标的面板（只有 watcher、没有 host 时图标不会出现）
    fn notifier_host(bus: &DBusConnection) -> bool {
        bus.call_sync(
            Some(WATCHER),
            "/StatusNotifierWatcher",
            "org.freedesktop.DBus.Properties",
            "Get",
            Some(&(WATCHER, "IsStatusNotifierHostRegistered").to_variant()),
            None,
            DBusCallFlags::NO_AUTO_START,
            2000,
            Cancellable::NONE,
        )
        .ok()
        .and_then(|v| v.get::<(glib::Variant,)>())
        .and_then(|(v,)| v.get::<bool>())
        .unwrap_or(false)
    }

    /// 老式的 X11 托盘：没有 StatusNotifierWatcher 时 AppIndicator 退回到它
    fn x11_tray() -> bool {
        let find = || -> anyhow::Result<bool> {
            let (conn, screen) = x11rb::connect(None)?;
            let name = format!("_NET_SYSTEM_TRAY_S{screen}");
            let atom = conn.intern_atom(false, name.as_bytes())?.reply()?.atom;
            Ok(conn.get_selection_owner(atom)?.reply()?.owner != x11rb::NONE)
        };
        find().unwrap_or(false)
    }

    /// 在主线程上调用：D-Bus 的信号交给它的 GLib 主循环。`missing` 在单独的线程上调用。
    /// 返回 `false`：没能开始看着，调用方要当作没有托盘
    pub fn start(missing: impl Fn() + Send + 'static) -> bool {
        let (tx, rx) = std::sync::mpsc::channel();
        let bus = gio::bus_get_sync(BusType::Session, Cancellable::NONE)
            .inspect_err(|e| warn!("no session bus for the tray: {e}"))
            .ok();
        if let Some(bus) = &bus {
            let owner = tx.clone();
            bus.signal_subscribe(
                Some("org.freedesktop.DBus"),
                Some("org.freedesktop.DBus"),
                Some("NameOwnerChanged"),
                Some("/org/freedesktop/DBus"),
                Some(WATCHER),
                DBusSignalFlags::NONE,
                move |_, _, _, _, _, _| {
                    let _ = owner.send(());
                },
            );
            for signal in ["StatusNotifierHostRegistered", "StatusNotifierHostUnregistered"] {
                let host = tx.clone();
                bus.signal_subscribe(
                    Some(WATCHER),
                    Some(WATCHER),
                    Some(signal),
                    None,
                    None,
                    DBusSignalFlags::NONE,
                    move |_, _, _, _, _, _| {
                        let _ = host.send(());
                    },
                );
            }
        }
        let spawned = std::thread::Builder::new()
            .name("airhand-tray".into())
            .spawn(move || {
                // 没有会话总线时也要等到登录的宽限期过去
                let _keep = tx;
                supervise(
                    &rx,
                    || bus.as_ref().is_some_and(notifier_host) || x11_tray(),
                    || {
                        info!("the desktop shows no tray icons");
                        missing();
                    },
                    (LOGIN, RESTART, Duration::from_secs(1)),
                );
            });
        if let Err(e) = &spawned {
            warn!("can't watch the tray: {e}");
        }
        spawned.is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    #[test]
    fn a_missing_tray_is_reported_once_after_the_grace_period() {
        let (tx, rx) = std::sync::mpsc::channel();
        let present = Arc::new(AtomicBool::new(false));
        let missing = Arc::new(AtomicUsize::new(0));
        let (p, m) = (present.clone(), missing.clone());
        let ms = Duration::from_millis;
        let thread = std::thread::spawn(move || {
            supervise(
                &rx,
                || p.load(Ordering::SeqCst),
                || {
                    m.fetch_add(1, Ordering::SeqCst);
                },
                (ms(300), ms(300), ms(10)),
            );
        });
        let set = |on| {
            present.store(on, Ordering::SeqCst);
            tx.send(()).unwrap();
        };
        let count = || missing.load(Ordering::SeqCst);
        // 面板比我们晚一点出来：不算没有
        std::thread::sleep(ms(50));
        set(true);
        std::thread::sleep(ms(500));
        assert_eq!(count(), 0);
        // 面板重启
        set(false);
        std::thread::sleep(ms(50));
        set(true);
        std::thread::sleep(ms(500));
        assert_eq!(count(), 0);
        // 一直没回来：只报告一次，之后的变化不再打扰
        set(false);
        std::thread::sleep(ms(600));
        assert_eq!(count(), 1);
        tx.send(()).unwrap();
        std::thread::sleep(ms(100));
        assert_eq!(count(), 1);
        drop(tx);
        thread.join().unwrap();
    }
}
