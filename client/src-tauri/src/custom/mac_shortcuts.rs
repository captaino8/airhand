//! macOS 原生系统快捷键捕获（`CGEventTap`）。
//!
//! macOS 桌面版 Tauri 使用系统 `WKWebView`（WebKit），不支持 Chromium 的 `navigator.keyboard.lock()`，
//! 因此 `⌘+Tab`、`⌘+Space`、`⌘+Q`、`⌘+W`、`⌘+H`、`Ctrl+←/→` 等系统组合键会被 macOS 提前消费。
//! 本模块在远程画面聚焦且用户开启系统快捷键捕获时，用 `CGEventTap` 拦截这些系统组合键，
//! 吞掉本机响应并经 Tauri 事件 `mac-shortcut-key` 转发给前端 `RemoteInput` 送达远端。
//!
//! 安全边界：
//! * 不在回调里做阻塞/IPC 操作（仅写无锁通道，转发线程异步 emit），防止系统因回调超时摘除钩子；
//! * 放过本机被控端自己注入的键（带有 `INJECTED` 记号），不自锁；
//! * 内置防锁死逃生热键 `Ctrl+Option+Esc`，按下立即停用捕获并通知前端；
//! * 窗口失焦 / 退出时由前端或退出钩子立刻停用。

use std::collections::HashSet;
use std::ffi::c_void;
use std::ptr::{NonNull, null_mut};
use std::sync::atomic::{AtomicBool, AtomicPtr, Ordering};
use std::sync::{Mutex, OnceLock, mpsc};
use std::thread::JoinHandle;
use std::time::Duration;

use objc2_core_foundation::{
    CFMachPort, CFRetained, CFRunLoop, CFRunLoopSource, kCFRunLoopDefaultMode,
};
use objc2_core_graphics::{
    CGEvent, CGEventField, CGEventSourceStateID, CGEventTapLocation, CGEventTapOptions,
    CGEventTapPlacement, CGEventTapProxy, CGEventType,
};
use serde::Serialize;
use tauri::{AppHandle, Emitter};
use tracing::{info, warn};

use crate::host::macos;

/// 与 `host::input::macos::INJECTED` 一致（"AirH"），放过本机被控端自己注入的键鼠事件
const INJECTED: i64 = 0x4169_7248;

const FLAG_SHIFT: u64 = 0x0002_0000;
const FLAG_CONTROL: u64 = 0x0004_0000;
const FLAG_OPTION: u64 = 0x0008_0000;
const FLAG_COMMAND: u64 = 0x0010_0000;

const TICK: Duration = Duration::from_millis(80);
const START_WAIT: Duration = Duration::from_secs(3);

const MASK: u64 =
    (1u64 << CGEventType::KeyDown.0) | (1u64 << CGEventType::KeyUp.0);

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ForwardedKey {
    pub code: &'static str,
    pub down: bool,
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub meta: bool,
}

enum Msg {
    Key(ForwardedKey),
    Escaped,
}

struct TapHandle {
    stop: std::sync::Arc<AtomicBool>,
    tap_thread: Option<JoinHandle<()>>,
    emit_thread: Option<JoinHandle<()>>,
}

impl Drop for TapHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(t) = self.tap_thread.take() {
            let _ = t.join();
        }
        if let Some(t) = self.emit_thread.take() {
            let _ = t.join();
        }
    }
}

static STATE: OnceLock<Mutex<Option<TapHandle>>> = OnceLock::new();

fn state() -> &'static Mutex<Option<TapHandle>> {
    STATE.get_or_init(|| Mutex::new(None))
}

/// 供 Tauri 命令调用：开启/关闭 macOS 原生系统快捷键捕获。
/// 返回 `Ok(true)` 表示当前已生效，`Ok(false)` 表示已关闭或缺少辅助功能权限。
pub fn set_capture(app: &AppHandle, enabled: bool) -> Result<bool, String> {
    let mut guard = state().lock().unwrap();
    if !enabled {
        *guard = None;
        return Ok(false);
    }
    if guard.is_some() {
        return Ok(true);
    }
    if !macos::input_allowed() {
        warn!("macOS shortcut capture requires Accessibility permission");
        return Ok(false);
    }
    match start_tap(app.clone()) {
        Ok(handle) => {
            *guard = Some(handle);
            info!("macOS native system shortcut capture enabled");
            Ok(true)
        }
        Err(e) => {
            warn!("failed to start macOS shortcut capture: {e}");
            Ok(false)
        }
    }
}

pub fn stop() {
    if let Some(m) = STATE.get()
        && let Ok(mut guard) = m.lock()
    {
        *guard = None;
    }
}

/// 窗口失焦或销毁时在原生层同步释放 CGEventTap（防 WKWebView blur 延迟），
/// 并在确实释放时发送 `mac-shortcut-paused`（不标记逃生锁定，重新聚焦后可自动恢复）。
pub fn release_on_unfocus(app: &AppHandle) {
    use tauri::Manager;
    if app
        .webview_windows()
        .values()
        .any(|w| w.is_focused().unwrap_or(false))
    {
        return;
    }
    let stopped = STATE
        .get()
        .and_then(|m| m.lock().ok())
        .is_some_and(|mut guard| guard.take().is_some());
    if stopped {
        let _ = app.emit("mac-shortcut-paused", ());
    }
}

struct CallbackCtx {
    port: AtomicPtr<CFMachPort>,
    stop: std::sync::Arc<AtomicBool>,
    tx: mpsc::Sender<Msg>,
    intercepted: Mutex<HashSet<u16>>,
}

fn start_tap(app: AppHandle) -> Result<TapHandle, String> {
    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let (msg_tx, msg_rx) = mpsc::channel::<Msg>();
    let (ready_tx, ready_rx) = mpsc::channel::<Result<(), String>>();

    let stop_emit = stop.clone();
    let emit_thread = std::thread::Builder::new()
        .name("airhand-mac-shortcuts-emit".into())
        .spawn(move || {
            while let Ok(msg) = msg_rx.recv() {
                match msg {
                    Msg::Key(k) => {
                        let _ = app.emit("mac-shortcut-key", k);
                    }
                    Msg::Escaped => {
                        stop_emit.store(true, Ordering::Release);
                        let _ = app.emit("mac-shortcut-released", ());
                        break;
                    }
                }
            }
        })
        .map_err(|e| format!("spawn emit thread: {e}"))?;

    let stop_tap = stop.clone();
    let tap_thread = std::thread::Builder::new()
        .name("airhand-mac-shortcuts-tap".into())
        .spawn(move || run_tap(stop_tap, msg_tx, ready_tx))
        .map_err(|e| format!("spawn tap thread: {e}"))?;

    match ready_rx.recv_timeout(START_WAIT) {
        Ok(Ok(())) => Ok(TapHandle {
            stop,
            tap_thread: Some(tap_thread),
            emit_thread: Some(emit_thread),
        }),
        Ok(Err(e)) => {
            stop.store(true, Ordering::Release);
            let _ = tap_thread.join();
            let _ = emit_thread.join();
            Err(e)
        }
        Err(_) => {
            stop.store(true, Ordering::Release);
            let _ = tap_thread.join();
            let _ = emit_thread.join();
            Err("timed out starting CGEventTap".into())
        }
    }
}

struct TapGuard {
    port: CFRetained<CFMachPort>,
    source: CFRetained<CFRunLoopSource>,
    run_loop: CFRetained<CFRunLoop>,
    _ctx: Box<CallbackCtx>,
}

impl Drop for TapGuard {
    fn drop(&mut self) {
        CGEvent::tap_enable(&self.port, false);
        self.run_loop
            .remove_source(Some(&self.source), unsafe { kCFRunLoopDefaultMode });
        self.port.invalidate();
    }
}

fn run_tap(
    stop: std::sync::Arc<AtomicBool>,
    tx: mpsc::Sender<Msg>,
    ready: mpsc::Sender<Result<(), String>>,
) {
    let ctx = Box::new(CallbackCtx {
        port: AtomicPtr::new(null_mut()),
        stop: stop.clone(),
        tx,
        intercepted: Mutex::new(HashSet::new()),
    });
    let info = (&*ctx as *const CallbackCtx).cast_mut().cast::<c_void>();
    let create = |at| unsafe {
        CGEvent::tap_create(
            at,
            CGEventTapPlacement::HeadInsertEventTap,
            CGEventTapOptions::Default,
            MASK,
            Some(callback),
            info,
        )
    };
    let Some(port) = create(CGEventTapLocation::HIDEventTap)
        .or_else(|| create(CGEventTapLocation::SessionEventTap))
    else {
        let _ = ready.send(Err("CGEventTapCreate returned null".into()));
        return;
    };
    ctx.port
        .store(CFRetained::as_ptr(&port).as_ptr(), Ordering::Release);
    let Some(source) = CFMachPort::new_run_loop_source(None, Some(&port), 0) else {
        let _ = ready.send(Err("CFMachPortCreateRunLoopSource failed".into()));
        return;
    };
    let Some(run_loop) = CFRunLoop::current() else {
        let _ = ready.send(Err("CFRunLoop::current unavailable".into()));
        return;
    };
    run_loop.add_source(Some(&source), unsafe { kCFRunLoopDefaultMode });
    CGEvent::tap_enable(&port, true);
    let guard = TapGuard {
        port,
        source,
        run_loop,
        _ctx: ctx,
    };
    let _ = ready.send(Ok(()));

    while !stop.load(Ordering::Acquire) {
        unsafe {
            CFRunLoop::run_in_mode(kCFRunLoopDefaultMode, TICK.as_secs_f64(), false);
        }
        if !stop.load(Ordering::Acquire) && !CGEvent::tap_is_enabled(&guard.port) {
            CGEvent::tap_enable(&guard.port, true);
        }
    }
    drop(guard);
    info!("macOS native system shortcut capture disabled");
}

/// 防锁死逃生热键：`Control + Option + Escape`（不含 Command）
pub fn is_escape_chord(keycode: u16, flags: u64) -> bool {
    keycode == 0x35
        && (flags & FLAG_CONTROL != 0)
        && (flags & FLAG_OPTION != 0)
        && (flags & FLAG_COMMAND == 0)
}

/// 判定该硬件按键是否属于 macOS 会提前消费的系统级快捷键。
pub fn should_intercept(keycode: u16, flags: u64) -> bool {
    let cmd = flags & FLAG_COMMAND != 0;
    let ctrl = flags & FLAG_CONTROL != 0;
    let opt = flags & FLAG_OPTION != 0;
    let shift = flags & FLAG_SHIFT != 0;

    if cmd {
        return matches!(
            keycode,
            0x30 // Tab: ⌘+Tab / ⌘+Shift+Tab
            | 0x31 // Space: ⌘+Space (Spotlight / 输入法)
            | 0x0C // Q: ⌘+Q / Ctrl+⌘+Q (退出/锁屏)
            | 0x0D // W: ⌘+W (关闭本机窗口)
            | 0x04 // H: ⌘+H / ⌘+Option+H (隐藏应用)
            | 0x2E // M: ⌘+M (最小化窗口)
            | 0x32 // `: ⌘+` (同应用切窗)
            | 0x35 // Esc: ⌘+Option+Esc (强制退出)
        ) || (shift && matches!(keycode, 0x14 | 0x15 | 0x17)) // ⌘+Shift+3/4/5 (截屏)
          || (opt && keycode == 0x02); // ⌘+Option+D (Dock 开关)
    }

    if ctrl {
        return matches!(
            keycode,
            0x31 // Ctrl+Space (输入法切换)
            | 0x7B // Ctrl+ArrowLeft (切左桌面)
            | 0x7C // Ctrl+ArrowRight (切右桌面)
            | 0x7D // Ctrl+ArrowDown (App Exposé)
            | 0x7E // Ctrl+ArrowUp (Mission Control)
        );
    }

    false
}

/// macOS 虚拟键码 → W3C `KeyboardEvent.code`（覆盖所有可能被拦截的系统键）。
pub fn keycode_to_w3c(keycode: u16) -> Option<&'static str> {
    Some(match keycode {
        0x02 => "KeyD",
        0x04 => "KeyH",
        0x0C => "KeyQ",
        0x0D => "KeyW",
        0x14 => "Digit3",
        0x15 => "Digit4",
        0x17 => "Digit5",
        0x2E => "KeyM",
        0x30 => "Tab",
        0x31 => "Space",
        0x32 => "Backquote",
        0x35 => "Escape",
        0x7B => "ArrowLeft",
        0x7C => "ArrowRight",
        0x7D => "ArrowDown",
        0x7E => "ArrowUp",
        _ => return None,
    })
}

unsafe extern "C-unwind" fn callback(
    _proxy: CGEventTapProxy,
    kind: CGEventType,
    event: NonNull<CGEvent>,
    info: *mut c_void,
) -> *mut CGEvent {
    let pass = event.as_ptr();
    let ctx = unsafe { &*info.cast::<CallbackCtx>() };

    if kind == CGEventType::TapDisabledByTimeout || kind == CGEventType::TapDisabledByUserInput {
        if !ctx.stop.load(Ordering::Acquire) {
            let port = ctx.port.load(Ordering::Acquire);
            if let Some(p) = unsafe { port.as_ref() } {
                CGEvent::tap_enable(p, true);
            }
        }
        return pass;
    }
    if ctx.stop.load(Ordering::Acquire) {
        return pass;
    }

    let ev = unsafe { event.as_ref() };
    let field = |f| CGEvent::integer_value_field(Some(ev), f);
    // 放过本机被控端自己注入的事件 & 非硬件事件
    if field(CGEventField::EventSourceUserData) == INJECTED
        || field(CGEventField::EventSourceStateID) != CGEventSourceStateID::HIDSystemState.0 as i64
    {
        return pass;
    }

    let keycode = field(CGEventField::KeyboardEventKeycode) as u16;
    let flags = CGEvent::flags(Some(ev)).0;
    let down = kind == CGEventType::KeyDown;

    if down && is_escape_chord(keycode, flags) {
        if let Ok(mut set) = ctx.intercepted.lock() {
            set.clear();
        }
        let _ = ctx.tx.send(Msg::Escaped);
        return null_mut();
    }

    if down {
        if !should_intercept(keycode, flags) {
            return pass;
        }
        let Some(code) = keycode_to_w3c(keycode) else {
            return pass;
        };
        if let Ok(mut set) = ctx.intercepted.lock() {
            set.insert(keycode);
        }
        let _ = ctx.tx.send(Msg::Key(ForwardedKey {
            code,
            down: true,
            shift: flags & FLAG_SHIFT != 0,
            ctrl: flags & FLAG_CONTROL != 0,
            alt: flags & FLAG_OPTION != 0,
            meta: flags & FLAG_COMMAND != 0,
        }));
        return null_mut();
    }

    // KeyUp：仅拦截之前被我们吞掉的 KeyDown 对应的抬起
    let was_intercepted = ctx
        .intercepted
        .lock()
        .is_ok_and(|mut set| set.remove(&keycode));
    if !was_intercepted {
        return pass;
    }
    if let Some(code) = keycode_to_w3c(keycode) {
        let _ = ctx.tx.send(Msg::Key(ForwardedKey {
            code,
            down: false,
            shift: flags & FLAG_SHIFT != 0,
            ctrl: flags & FLAG_CONTROL != 0,
            alt: flags & FLAG_OPTION != 0,
            meta: flags & FLAG_COMMAND != 0,
        }));
    }
    null_mut()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn intercepts_system_shortcuts_only() {
        assert!(should_intercept(0x30, FLAG_COMMAND));
        assert!(should_intercept(0x30, FLAG_COMMAND | FLAG_SHIFT));
        assert!(should_intercept(0x31, FLAG_COMMAND));
        assert!(should_intercept(0x0C, FLAG_COMMAND));
        assert!(should_intercept(0x0D, FLAG_COMMAND));
        assert!(should_intercept(0x7B, FLAG_CONTROL));
        assert!(should_intercept(0x7E, FLAG_CONTROL));
        assert!(should_intercept(0x31, FLAG_CONTROL));

        assert!(!should_intercept(0x08, FLAG_COMMAND)); // ⌘+C
        assert!(!should_intercept(0x09, FLAG_COMMAND)); // ⌘+V
        assert!(!should_intercept(0x30, 0));
        assert!(!should_intercept(0x31, 0));
        assert!(!should_intercept(0x7B, 0));
    }

    #[test]
    fn escape_chord_detected() {
        assert!(is_escape_chord(0x35, FLAG_CONTROL | FLAG_OPTION));
        assert!(!is_escape_chord(0x35, FLAG_COMMAND | FLAG_OPTION));
        assert!(!is_escape_chord(0x35, 0));
    }

    #[test]
    fn w3c_mapping_matches_intercepted_keys() {
        for kc in [
            0x02, 0x04, 0x0C, 0x0D, 0x14, 0x15, 0x17, 0x2E, 0x30, 0x31, 0x32, 0x35, 0x7B, 0x7C,
            0x7D, 0x7E,
        ] {
            assert!(keycode_to_w3c(kc).is_some(), "missing code for {kc:#x}");
        }
    }
}
