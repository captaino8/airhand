//! Linux 控制端：把系统快捷键（Super、Alt+Tab 等）交给有焦点的远程画面。
//!
//! 用 GDK 的键盘抓取，不读按键：按键照常由 WebKit 交给网页，界面那边不用另外处理。
//!
//! * X11：真正抓住键盘，窗口管理器收不到快捷键。抓住期间焦点换到别的窗口时，X 服务器发的是
//!   `NotifyWhileGrabbed`，GDK 不理它，网页也就收不到 blur，在别的程序里打的字会接着发给对方。
//!   所以自己看着焦点，一变就放开；放开之后 GDK 会补上失焦事件。
//! * Wayland：GDK 用 `keyboard-shortcuts-inhibit` 请求桌面不处理快捷键，只在窗口有焦点时有效。
//!   桌面可能先问用户，也可能不答应，GDK 不告诉我们结果，所以只能说“已请求”。
//! * XWayland：抓不住合成器的快捷键，直接说不支持。
//!
//! 所有函数都在 GTK 主线程上调用（Tauri 的同步命令就在主线程上执行）。

use std::cell::{Cell, RefCell};
use std::ptr::{null, null_mut};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use gtk::gdk;
use gtk::glib::translate::ToGlibPtr;
use gtk::prelude::*;
use serde::Serialize;
use tauri::{AppHandle, Manager};
use tracing::{debug, info};
use x11rb::connection::RequestConnection;
use x11rb::protocol::xproto::ConnectionExt;
use x11rb::rust_connection::RustConnection;

/// 多久看一次焦点还在不在
const WATCH: Duration = Duration::from_millis(100);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    /// X11：键盘抓住了
    Captured,
    /// Wayland：向桌面请求了，答不答应不知道
    Requested,
    /// 现在抓不了（窗口还没有焦点、窗口管理器正占着键盘），过一会儿再试
    Busy,
    /// 这个桌面不支持
    Unavailable,
}

struct Lease {
    /// 哪个窗口的
    label: String,
    /// 界面那边哪一次绑定的：旧画面晚到的放开不能影响新画面
    token: u32,
    /// 每次抓取一个，给看焦点的定时器认
    serial: u32,
    outcome: Outcome,
    seat: gdk::Seat,
    window: gdk::Window,
    x11: Option<Focus>,
}

impl Lease {
    fn held(&self) -> bool {
        !self.window.is_destroyed()
            && self.window.is_visible()
            && self
                .seat
                .keyboard()
                .is_some_and(|k| self.window.display().device_is_grabbed(&k))
            && self.x11.as_ref().is_none_or(Focus::unchanged)
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        ungrab(&self.seat);
    }
}

/// 抓住键盘时 X11 的焦点窗口
struct Focus {
    conn: RustConnection,
    window: u32,
}

impl Focus {
    fn connect(display: &str) -> Result<Self> {
        let (conn, _) = x11rb::connect(Some(display))?;
        if conn.extension_information("XWAYLAND")?.is_some() {
            bail!("XWayland can't take the compositor's shortcuts");
        }
        let window = conn.get_input_focus()?.reply()?.focus;
        Ok(Self { conn, window })
    }

    /// 问不到（连接断了）也算变了：宁可放开
    fn unchanged(&self) -> bool {
        self.conn
            .get_input_focus()
            .ok()
            .and_then(|c| c.reply().ok())
            .is_some_and(|r| r.focus == self.window)
    }
}

thread_local! {
    static LEASE: RefCell<Option<Lease>> = const { RefCell::new(None) };
    static SERIAL: Cell<u32> = const { Cell::new(0) };
}

/// 让 `label` 窗口接管系统快捷键。已经接管着就只换上新的 `token`
pub fn acquire(app: &AppHandle, label: &str, token: u32) -> Outcome {
    let Some(window) = app.get_webview_window(label) else {
        return Outcome::Unavailable;
    };
    match window
        .gtk_window()
        .context("no GTK window")
        .and_then(|w| acquire_window(w.upcast_ref(), label, token))
    {
        Ok(outcome) => outcome,
        Err(e) => {
            info!("system shortcuts stay on this computer: {e:#}");
            Outcome::Unavailable
        }
    }
}

/// 放开。`token` 不是现在这一次的就不管
pub fn release(token: u32) {
    drop(LEASE.with_borrow_mut(|l| l.take_if(|l| l.token == token)));
}

fn acquire_window(gtk: &gtk::Window, label: &str, token: u32) -> Result<Outcome> {
    let kept = LEASE.with_borrow_mut(|l| {
        let l = l.as_mut().filter(|l| l.label == label && l.held())?;
        l.token = token;
        Some(l.outcome)
    });
    if let Some(outcome) = kept {
        return Ok(outcome);
    }
    // 别的窗口的，或者已经失效了
    drop(LEASE.take());
    if !gtk.is_active() {
        return Ok(Outcome::Busy);
    }
    let window = gtk.window().context("the window isn't realized")?;
    let display = window.display();
    let seat = display.default_seat().context("no seat")?;
    let (x11, outcome) = match display.backend() {
        gdk::Backend::X11 => {
            if std::env::var_os("WAYLAND_DISPLAY").is_some_and(|s| !s.is_empty()) {
                bail!("running through XWayland");
            }
            (Some(Focus::connect(&display.name())?), Outcome::Captured)
        }
        gdk::Backend::Wayland => {
            if !inhibits_shortcuts(&display) {
                bail!("the compositor has no keyboard-shortcuts-inhibit protocol");
            }
            (None, Outcome::Requested)
        }
        _ => bail!("unsupported display"),
    };
    let status = grab(&seat, &window);
    if status != gdk::ffi::GDK_GRAB_SUCCESS {
        debug!(status, "can't grab the keyboard yet");
        return Ok(Outcome::Busy);
    }
    let serial = SERIAL.get().wrapping_add(1);
    SERIAL.set(serial);
    let lease = Lease {
        label: label.into(),
        token,
        serial,
        outcome,
        seat,
        window,
        x11,
    };
    // 抓的这一下焦点可能刚好换走了
    if !lease.held() {
        return Ok(Outcome::Busy);
    }
    LEASE.set(Some(lease));
    gtk::glib::timeout_add_local(WATCH, move || watch(serial));
    Ok(outcome)
}

fn watch(serial: u32) -> gtk::glib::ControlFlow {
    let (current, lost) = LEASE.with_borrow_mut(|l| match l {
        Some(lease) if lease.serial == serial => {
            let held = lease.held();
            (held, if held { None } else { l.take() })
        }
        _ => (false, None),
    });
    drop(lost);
    if current {
        gtk::glib::ControlFlow::Continue
    } else {
        gtk::glib::ControlFlow::Break
    }
}

/// 只抓键盘：Wayland 上 GDK 只在单独抓键盘时才请求桌面不处理快捷键
fn grab(seat: &gdk::Seat, window: &gdk::Window) -> gdk::ffi::GdkGrabStatus {
    // SAFETY: 两个对象都活着，在 GTK 主线程上；其余参数允许为空
    unsafe {
        gdk::ffi::gdk_seat_grab(
            seat.to_glib_none().0,
            window.to_glib_none().0,
            gdk::ffi::GDK_SEAT_CAPABILITY_KEYBOARD,
            gtk::glib::ffi::GTRUE,
            null_mut(),
            null(),
            None,
            null_mut(),
        )
    }
}

fn ungrab(seat: &gdk::Seat) {
    // SAFETY: seat 活着，在 GTK 主线程上
    unsafe { gdk::ffi::gdk_seat_ungrab(seat.to_glib_none().0) }
}

fn inhibits_shortcuts(display: &gdk::Display) -> bool {
    let raw: *mut gdk::ffi::GdkDisplay = display.to_glib_none().0;
    // SAFETY: 调用的地方确认过是 Wayland 的 GdkDisplay；名字是以 NUL 结尾的常量
    unsafe {
        gdk_wayland_sys::gdk_wayland_display_query_registry(
            raw.cast(),
            c"zwp_keyboard_shortcuts_inhibit_manager_v1".as_ptr(),
        ) != 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;
    use x11rb::CURRENT_TIME;
    use x11rb::protocol::xproto::{GrabMode, GrabStatus, InputFocus};

    fn pump_until(what: &str, done: impl Fn() -> bool) {
        let start = Instant::now();
        while !done() {
            assert!(start.elapsed() < Duration::from_secs(5), "timed out: {what}");
            while gtk::events_pending() {
                gtk::main_iteration();
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// 在 Xvfb 上跑（见 scripts/linux-test.sh）：抓住时别的程序抓不了；焦点换走就放开；旧的 token 放不开新的
    #[test]
    #[ignore = "needs an X11 display of its own"]
    fn x11_shortcuts_are_released_with_the_focus() {
        gtk::init().unwrap();
        let (other, screen) = x11rb::connect(None).unwrap();
        let free = || {
            let root = x11rb::connection::Connection::setup(&other).roots[screen].root;
            let status = other
                .grab_keyboard(false, root, CURRENT_TIME, GrabMode::ASYNC, GrabMode::ASYNC)
                .unwrap()
                .reply()
                .unwrap()
                .status;
            if status == GrabStatus::SUCCESS {
                other.ungrab_keyboard(CURRENT_TIME).unwrap().check().unwrap();
            }
            status == GrabStatus::SUCCESS
        };
        let focus = |xid: u32| {
            other
                .set_input_focus(InputFocus::PARENT, xid, CURRENT_TIME)
                .unwrap()
                .check()
                .unwrap();
        };
        let open = || {
            let w = gtk::Window::new(gtk::WindowType::Toplevel);
            w.show_all();
            pump_until("mapped", || w.window().is_some_and(|w| w.is_viewable()));
            let xid = w
                .window()
                .unwrap()
                .downcast::<gdkx11::X11Window>()
                .unwrap()
                .xid() as u32;
            (w, xid)
        };
        let (a, a_xid) = open();
        let (_b, b_xid) = open();
        focus(a_xid);
        pump_until("focused", || a.is_active());

        assert_eq!(acquire_window(&a, "main", 1).unwrap(), Outcome::Captured);
        assert!(!free());
        assert_eq!(acquire_window(&a, "main", 2).unwrap(), Outcome::Captured);
        release(1);
        assert!(!free());
        release(2);
        pump_until("released", free);

        assert_eq!(acquire_window(&a, "main", 3).unwrap(), Outcome::Captured);
        focus(b_xid);
        pump_until("released with the focus", free);
        pump_until("told about the focus", || !a.is_active());
        assert_eq!(acquire_window(&a, "main", 4).unwrap(), Outcome::Busy);
    }
}
