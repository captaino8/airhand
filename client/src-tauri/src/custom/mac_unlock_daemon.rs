//! macOS privileged lock-screen unlock daemon (UU-Remote style `/Library/LaunchDaemons`).
//!
//! Architecture:
//! * Installed directly from the standard `.dmg` app via a single native macOS admin authorization
//!   prompt (`osascript ... with administrator privileges`) — works cleanly on unsigned/ad-hoc builds
//!   without `SMAppService` code-signing rejection or hunting in System Settings → Login Items.
//! * Runs `/Applications/Airhand.app/Contents/MacOS/airhand --unlock-daemon` as `root` in the
//!   `system` LaunchDaemon domain (`/Library/LaunchDaemons/app.airhand.client.unlock-daemon.plist`),
//!   listening on `/var/run/airhand-unlock.sock`.
//! * Authenticates Unix socket clients via `SecCodeCheckValidity` (`identifier "app.airhand.client"`)
//!   with same-executable `proc_pidpath` fallback for ad-hoc bundles.
//! * Injects US-ANSI hardware keycodes + Shift flags (with UTF-16 fallback for non-ASCII) via
//!   `CGEventPost(kCGHIDEventTap)` as `root`, bypassing macOS `loginwindow` Secure Event Input,
//!   and scrubs password buffers immediately.

use std::ffi::c_void;
use std::io::{Read, Write};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use objc2_core_foundation::{CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_graphics::{
    CGEvent, CGEventFlags, CGEventSource, CGEventSourceStateID, CGEventTapLocation,
};
use serde::{Deserialize, Serialize};
use tracing::{info, warn};

use super::unlock::InjectOutcome;
use super::vault::scrub_string;

pub const DAEMON_ARG: &str = "--unlock-daemon";
pub const DAEMON_LABEL: &str = "app.airhand.client.unlock-daemon";
pub const LAUNCH_DAEMON_PLIST: &str =
    "/Library/LaunchDaemons/app.airhand.client.unlock-daemon.plist";
pub const SOCKET_PATH: &str = "/var/run/airhand-unlock.sock";
const MAX_IPC_MSG: usize = 4096;

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum DaemonStatus {
    /// Running outside `/Applications/Airhand.app` and daemon not yet installed.
    NotInstalled,
    Off,
    NeedsApproval,
    /// Plist installed in `/Library/LaunchDaemons`, waiting for socket to come online.
    InstalledNotRunning,
    /// Running as root and answering `Ping` on `/var/run/airhand-unlock.sock`.
    Running,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "camelCase")]
enum DaemonReq {
    Ping,
    Unlock { password: String },
    ForwardKey { keycode: u16, down: bool },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "camelCase")]
enum DaemonResp {
    Pong { version: String },
    Ok,
    Err { message: String },
}

/// Returns whether the privileged unlock daemon socket is live and answering `Ping`.
pub fn is_reachable() -> bool {
    matches!(send_request(&DaemonReq::Ping), Ok(DaemonResp::Pong { .. }))
}

/// Inspect current `/Library/LaunchDaemons` registration & socket liveness state.
pub fn daemon_status() -> DaemonStatus {
    if is_reachable() {
        return DaemonStatus::Running;
    }
    if Path::new(LAUNCH_DAEMON_PLIST).exists() {
        return DaemonStatus::InstalledNotRunning;
    }
    if crate::login_item::bundle().is_none() {
        return DaemonStatus::NotInstalled;
    }
    DaemonStatus::Off
}

fn daemon_executable_path() -> Result<PathBuf, String> {
    let preferred = PathBuf::from("/Applications/Airhand.app/Contents/MacOS/airhand");
    if preferred.exists() {
        return Ok(preferred);
    }
    std::env::current_exe().map_err(|e| format!("locate airhand binary failed: {e}"))
}

fn build_launch_daemon_plist(exe: &Path) -> String {
    let exe_str = exe.to_string_lossy();
    let work_dir = exe
        .parent()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|| "/Applications/Airhand.app/Contents/MacOS".to_owned());
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{DAEMON_LABEL}</string>
    <key>AssociatedBundleIdentifiers</key>
    <array>
        <string>app.airhand.client</string>
    </array>
    <key>ProgramArguments</key>
    <array>
        <string>{exe_str}</string>
        <string>{DAEMON_ARG}</string>
    </array>
    <key>WorkingDirectory</key>
    <string>{work_dir}</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ExitTimeOut</key>
    <integer>5</integer>
    <key>ThrottleInterval</key>
    <integer>5</integer>
</dict>
</plist>
"#
    )
}

fn escape_applescript_str(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"")
}

/// Install or uninstall the UU-Remote–style root LaunchDaemon via a single native macOS admin prompt.
pub fn set_daemon_enabled(on: bool, interactive: bool) -> Result<DaemonStatus, String> {
    if !interactive {
        return Ok(daemon_status());
    }
    if on {
        let exe = daemon_executable_path()?;
        let plist_xml = build_launch_daemon_plist(&exe);
        let tmp_path = std::env::temp_dir().join(format!(
            "airhand-unlock-daemon-{}.plist",
            std::process::id()
        ));
        std::fs::write(&tmp_path, plist_xml)
            .map_err(|e| format!("write temp daemon plist failed: {e}"))?;
        let tmp_str = tmp_path.to_string_lossy().into_owned();
        let sh = format!(
            "/bin/mkdir -p /Library/LaunchDaemons && \
             /bin/cp '{tmp_str}' '{LAUNCH_DAEMON_PLIST}' && \
             /usr/sbin/chown root:wheel '{LAUNCH_DAEMON_PLIST}' && \
             /bin/chmod 644 '{LAUNCH_DAEMON_PLIST}' && \
             (/bin/launchctl bootout system/{DAEMON_LABEL} 2>/dev/null || true) && \
             /bin/launchctl bootstrap system '{LAUNCH_DAEMON_PLIST}' && \
             (/bin/launchctl kickstart -k system/{DAEMON_LABEL} 2>/dev/null || true)"
        );
        let prompt = "Airhand 需要安装系统锁屏解锁服务（一次性授权），安装后即可像 UU 远程一样在锁屏界面自动解锁。";
        let script = format!(
            "do shell script \"{}\" with administrator privileges with prompt \"{}\"",
            escape_applescript_str(&sh),
            escape_applescript_str(prompt),
        );
        let out = Command::new("/usr/bin/osascript")
            .args(["-e", &script])
            .output()
            .map_err(|e| format!("launch admin authorization failed: {e}"))?;
        let _ = std::fs::remove_file(&tmp_path);
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
            if stderr.contains("-128") || stderr.to_lowercase().contains("cancel") {
                return Err("已取消管理员授权".into());
            }
            return Err(format!("安装锁屏解锁服务失败：{stderr}"));
        }

        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            if is_reachable() {
                return Ok(DaemonStatus::Running);
            }
            std::thread::sleep(Duration::from_millis(120));
        }
        Ok(daemon_status())
    } else {
        let sh = format!(
            "(/bin/launchctl bootout system/{DAEMON_LABEL} 2>/dev/null || true) && \
             /bin/rm -f '{LAUNCH_DAEMON_PLIST}' '{SOCKET_PATH}'"
        );
        let prompt = "Airhand 需要管理员权限以停用并移除系统锁屏解锁服务。";
        let script = format!(
            "do shell script \"{}\" with administrator privileges with prompt \"{}\"",
            escape_applescript_str(&sh),
            escape_applescript_str(prompt),
        );
        let out = Command::new("/usr/bin/osascript")
            .args(["-e", &script])
            .output()
            .map_err(|e| format!("launch admin authorization failed: {e}"))?;
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
            if stderr.contains("-128") || stderr.to_lowercase().contains("cancel") {
                return Err("已取消管理员授权".into());
            }
            return Err(format!("停用锁屏解锁服务失败：{stderr}"));
        }
        Ok(daemon_status())
    }
}

/// Attempt to unlock the macOS lock screen.
/// Uses the root `/Library/LaunchDaemons` daemon when running (required to reliably bypass macOS
/// `loginwindow` Secure Event Input); falls back to local `CGEvent` injection when Accessibility is
/// granted, or returns `DaemonRequired` when neither is available.
pub fn unlock_screen(password: &str) -> InjectOutcome {
    if is_reachable() {
        let req = DaemonReq::Unlock {
            password: password.to_owned(),
        };
        let res = send_request(&req);
        return match res {
            Ok(DaemonResp::Ok) => InjectOutcome::Submitted,
            Ok(DaemonResp::Err { message }) => InjectOutcome::Error(message),
            Ok(DaemonResp::Pong { .. }) => InjectOutcome::Error("unexpected daemon reply".into()),
            Err(e) => InjectOutcome::Error(e),
        };
    }

    if unsafe { libc::geteuid() } == 0 || crate::host::macos::input_allowed() {
        return match inject_password_locally(password) {
            Ok(()) => InjectOutcome::Submitted,
            Err(e) => InjectOutcome::Error(e),
        };
    }

    InjectOutcome::DaemonRequired
}

fn send_request(req: &DaemonReq) -> Result<DaemonResp, String> {
    let mut stream =
        UnixStream::connect(SOCKET_PATH).map_err(|e| format!("connect daemon socket: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    let mut payload = serde_json::to_vec(req).map_err(|e| e.to_string())?;
    let len = u32::try_from(payload.len()).map_err(|_| "payload too large".to_owned())?;
    let write_res = stream
        .write_all(&len.to_le_bytes())
        .and_then(|()| stream.write_all(&payload));
    for b in &mut payload {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    write_res.map_err(|e| format!("write daemon socket: {e}"))?;

    let mut len_buf = [0u8; 4];
    stream
        .read_exact(&mut len_buf)
        .map_err(|e| format!("read daemon reply length: {e}"))?;
    let resp_len = u32::from_le_bytes(len_buf) as usize;
    if resp_len == 0 || resp_len > MAX_IPC_MSG {
        return Err("invalid daemon reply size".into());
    }
    let mut resp_buf = vec![0u8; resp_len];
    stream
        .read_exact(&mut resp_buf)
        .map_err(|e| format!("read daemon reply body: {e}"))?;
    serde_json::from_slice(&resp_buf).map_err(|e| format!("decode daemon reply: {e}"))
}

// ───────────────────────── Daemon Server Entry ─────────────────────────

/// Blocking main loop executed when `airhand --unlock-daemon` is launched by `launchd` as root.
pub fn run_daemon() -> ! {
    let sock = Path::new(SOCKET_PATH);
    if sock.exists() {
        let _ = std::fs::remove_file(sock);
    }
    let listener = match UnixListener::bind(sock) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("airhand-unlock-daemon: failed to bind {SOCKET_PATH}: {e}");
            std::process::exit(1);
        }
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(sock, std::fs::Permissions::from_mode(0o666));
    }
    info!(socket = SOCKET_PATH, "airhand root unlock daemon listening");

    for conn in listener.incoming() {
        match conn {
            Ok(mut stream) => {
                if let Err(reason) = verify_peer(&stream) {
                    warn!("rejected unauthorized unlock daemon client: {reason}");
                    let _ = write_resp(&mut stream, &DaemonResp::Err { message: reason });
                    continue;
                }
                handle_client(&mut stream);
            }
            Err(e) => {
                warn!("unlock daemon accept error: {e}");
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    }
    std::process::exit(0);
}

fn handle_client(stream: &mut UnixStream) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(4)));

    let mut len_buf = [0u8; 4];
    if stream.read_exact(&mut len_buf).is_err() {
        return;
    }
    let len = u32::from_le_bytes(len_buf) as usize;
    if len == 0 || len > MAX_IPC_MSG {
        let _ = write_resp(
            stream,
            &DaemonResp::Err {
                message: "invalid frame length".into(),
            },
        );
        return;
    }
    let mut body = vec![0u8; len];
    if stream.read_exact(&mut body).is_err() {
        return;
    }
    let req: Result<DaemonReq, _> = serde_json::from_slice(&body);
    for b in &mut body {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    let resp = match req {
        Ok(DaemonReq::Ping) => DaemonResp::Pong {
            version: crate::config::VERSION.to_owned(),
        },
        Ok(DaemonReq::Unlock { mut password }) => {
            let r = inject_password_locally(&password);
            scrub_string(&mut password);
            match r {
                Ok(()) => DaemonResp::Ok,
                Err(message) => DaemonResp::Err { message },
            }
        }
        Ok(DaemonReq::ForwardKey { keycode, down }) => match inject_key(keycode, down, None) {
            Ok(()) => DaemonResp::Ok,
            Err(message) => DaemonResp::Err { message },
        },
        Err(e) => DaemonResp::Err {
            message: format!("malformed request: {e}"),
        },
    };
    let _ = write_resp(stream, &resp);
}

fn write_resp(stream: &mut UnixStream, resp: &DaemonResp) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(resp).unwrap_or_default();
    let len = bytes.len() as u32;
    stream.write_all(&len.to_le_bytes())?;
    stream.write_all(&bytes)?;
    Ok(())
}

// ───────────────────── Peer Code-Signing Verification ─────────────────────

const SOL_LOCAL: libc::c_int = 0;
const LOCAL_PEERTOKEN: libc::c_int = 0x000a;
const LOCAL_PEERPID: libc::c_int = 0x0002;

#[repr(C)]
#[derive(Clone, Copy)]
struct AuditToken {
    val: [u32; 8],
}

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    static kSecGuestAttributeAudit: *const CFString;
    fn SecCodeCopyGuestWithAttributes(
        host: *const c_void,
        attributes: *const c_void,
        flags: u32,
        guest: *mut *const c_void,
    ) -> i32;
    fn SecRequirementCreateWithString(
        text: *const CFString,
        flags: u32,
        requirement: *mut *const c_void,
    ) -> i32;
    fn SecCodeCheckValidity(code: *const c_void, flags: u32, requirement: *const c_void) -> i32;
    fn CFRelease(cf: *const c_void);
}

unsafe extern "C" {
    fn proc_pidpath(pid: libc::c_int, buffer: *mut c_void, buffersize: u32) -> libc::c_int;
}

/// Verifies the connecting Unix socket peer using `LOCAL_PEERTOKEN` + macOS `SecCodeCheckValidity`,
/// with same-executable path fallback for unsigned / ad-hoc DMG bundles.
fn verify_peer(stream: &UnixStream) -> Result<(), String> {
    if same_executable_peer(stream) {
        return Ok(());
    }
    let mut token = AuditToken { val: [0u32; 8] };
    let mut len = std::mem::size_of::<AuditToken>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            SOL_LOCAL,
            LOCAL_PEERTOKEN,
            (&mut token as *mut AuditToken).cast(),
            &mut len,
        )
    };
    if rc != 0 || len as usize != std::mem::size_of::<AuditToken>() {
        return Err("failed to read LOCAL_PEERTOKEN".into());
    }

    let token_bytes = unsafe {
        std::slice::from_raw_parts(
            (&token as *const AuditToken).cast::<u8>(),
            std::mem::size_of::<AuditToken>(),
        )
    };
    let cf_token = CFData::from_bytes(token_bytes);
    let attrs = unsafe {
        CFDictionary::<CFString, CFType>::from_slices(&[&*kSecGuestAttributeAudit], &[&*cf_token])
    };

    let mut guest: *const c_void = std::ptr::null();
    let status = unsafe {
        SecCodeCopyGuestWithAttributes(
            std::ptr::null(),
            CFRetained::as_ptr(&attrs).as_ptr().cast(),
            0,
            &mut guest,
        )
    };
    if status != 0 || guest.is_null() {
        return Err(format!("SecCodeCopyGuestWithAttributes failed ({status})"));
    }

    let req_str = CFString::from_static_str("identifier \"app.airhand.client\"");
    let mut req: *const c_void = std::ptr::null();
    let req_status = unsafe { SecRequirementCreateWithString(&*req_str, 0, &mut req) };
    if req_status != 0 || req.is_null() {
        unsafe { CFRelease(guest) };
        return Err(format!("SecRequirementCreateWithString failed ({req_status})"));
    }

    let valid = unsafe { SecCodeCheckValidity(guest, 0, req) };
    unsafe {
        CFRelease(req);
        CFRelease(guest);
    }
    if valid != 0 {
        return Err(format!("peer code signature rejected (OSStatus {valid})"));
    }
    Ok(())
}

fn same_executable_peer(stream: &UnixStream) -> bool {
    let mut pid: libc::pid_t = 0;
    let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            SOL_LOCAL,
            LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut len,
        )
    };
    if rc != 0 || pid <= 0 {
        return false;
    }
    let mut buf = [0u8; 4096];
    let n = unsafe { proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 {
        return false;
    }
    let peer_path = PathBuf::from(String::from_utf8_lossy(&buf[..n as usize]).into_owned());
    let Ok(my_path) = std::env::current_exe() else {
        return false;
    };
    peer_path.canonicalize().ok() == my_path.canonicalize().ok()
}

// ───────────────────── Lock-Screen CGEvent Injection ─────────────────────

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOPMAssertionDeclareUserActivity(
        assertion_name: &CFString,
        user_type: u32,
        assertion_id: *mut u32,
    ) -> i32;
}

fn wake_display() {
    let name = CFString::from_static_str("Airhand Remote Unlock");
    let mut id: u32 = 0;
    let _ = unsafe { IOPMAssertionDeclareUserActivity(&name, 0, &mut id) };
}

fn inject_key(keycode: u16, down: bool, flags: Option<CGEventFlags>) -> Result<(), String> {
    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .ok_or_else(|| "CGEventSource::new failed".to_owned())?;
    let event = CGEvent::new_keyboard_event(Some(&source), keycode, down)
        .ok_or_else(|| "CGEvent::new_keyboard_event failed".to_owned())?;
    if let Some(f) = flags {
        CGEvent::set_flags(Some(&event), f);
    }
    CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&event));
    Ok(())
}

/// US-ANSI virtual keycode table for printable ASCII (`(keycode, needs_shift)`).
/// Using real hardware keycodes instead of keycode 0 ensures macOS `loginwindow` Secure Input
/// accepts every character reliably just like a physical USB keyboard.
fn ascii_to_mac_keycode(ch: char) -> Option<(u16, bool)> {
    Some(match ch {
        'a' => (0x00, false), 'A' => (0x00, true),
        's' => (0x01, false), 'S' => (0x01, true),
        'd' => (0x02, false), 'D' => (0x02, true),
        'f' => (0x03, false), 'F' => (0x03, true),
        'h' => (0x04, false), 'H' => (0x04, true),
        'g' => (0x05, false), 'G' => (0x05, true),
        'z' => (0x06, false), 'Z' => (0x06, true),
        'x' => (0x07, false), 'X' => (0x07, true),
        'c' => (0x08, false), 'C' => (0x08, true),
        'v' => (0x09, false), 'V' => (0x09, true),
        'b' => (0x0B, false), 'B' => (0x0B, true),
        'q' => (0x0C, false), 'Q' => (0x0C, true),
        'w' => (0x0D, false), 'W' => (0x0D, true),
        'e' => (0x0E, false), 'E' => (0x0E, true),
        'r' => (0x0F, false), 'R' => (0x0F, true),
        'y' => (0x10, false), 'Y' => (0x10, true),
        't' => (0x11, false), 'T' => (0x11, true),
        '1' => (0x12, false), '!' => (0x12, true),
        '2' => (0x13, false), '@' => (0x13, true),
        '3' => (0x14, false), '#' => (0x14, true),
        '4' => (0x15, false), '$' => (0x15, true),
        '6' => (0x16, false), '^' => (0x16, true),
        '5' => (0x17, false), '%' => (0x17, true),
        '=' => (0x18, false), '+' => (0x18, true),
        '9' => (0x19, false), '(' => (0x19, true),
        '7' => (0x1A, false), '&' => (0x1A, true),
        '-' => (0x1B, false), '_' => (0x1B, true),
        '8' => (0x1C, false), '*' => (0x1C, true),
        '0' => (0x1D, false), ')' => (0x1D, true),
        ']' => (0x1E, false), '}' => (0x1E, true),
        'o' => (0x1F, false), 'O' => (0x1F, true),
        'u' => (0x20, false), 'U' => (0x20, true),
        '[' => (0x21, false), '{' => (0x21, true),
        'i' => (0x22, false), 'I' => (0x22, true),
        'p' => (0x23, false), 'P' => (0x23, true),
        'l' => (0x25, false), 'L' => (0x25, true),
        'j' => (0x26, false), 'J' => (0x26, true),
        '\'' => (0x27, false), '"' => (0x27, true),
        'k' => (0x28, false), 'K' => (0x28, true),
        ';' => (0x29, false), ':' => (0x29, true),
        '\\' => (0x2A, false), '|' => (0x2A, true),
        ',' => (0x2B, false), '<' => (0x2B, true),
        '/' => (0x2C, false), '?' => (0x2C, true),
        'n' => (0x2D, false), 'N' => (0x2D, true),
        'm' => (0x2E, false), 'M' => (0x2E, true),
        '.' => (0x2F, false), '>' => (0x2F, true),
        ' ' => (0x31, false),
        '`' => (0x32, false), '~' => (0x32, true),
        _ => return None,
    })
}

/// Wakes lock screen, clears any stale characters, injects password via HID tap, and presses Return.
fn inject_password_locally(password: &str) -> Result<(), String> {
    wake_display();
    // Benign Shift tap wakes screensaver & focuses the macOS lock screen password field.
    let _ = inject_key(0x38, true, None);
    let _ = inject_key(0x38, false, None);
    std::thread::sleep(Duration::from_millis(380));

    // Clear any stray partial input in the password field (Cmd+A then Delete).
    let _ = inject_key(0x00, true, Some(CGEventFlags::MaskCommand));
    let _ = inject_key(0x00, false, Some(CGEventFlags::MaskCommand));
    std::thread::sleep(Duration::from_millis(30));
    let _ = inject_key(0x33, true, None);
    let _ = inject_key(0x33, false, None);
    std::thread::sleep(Duration::from_millis(70));

    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .ok_or_else(|| "CGEventSource::new failed".to_owned())?;

    for ch in password.chars() {
        if let Some((keycode, shift)) = ascii_to_mac_keycode(ch) {
            let mut unit = ch as u16;
            if shift {
                let _ = inject_key(0x38, true, Some(CGEventFlags::MaskShift));
                std::thread::sleep(Duration::from_millis(6));
            }
            let down = CGEvent::new_keyboard_event(Some(&source), keycode, true)
                .ok_or_else(|| "CGEvent keyboard down failed".to_owned())?;
            let flags = if shift {
                CGEventFlags::MaskShift
            } else {
                CGEventFlags::empty()
            };
            CGEvent::set_flags(Some(&down), flags);
            unsafe {
                CGEvent::keyboard_set_unicode_string(Some(&down), 1, &unit);
            }
            CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&down));
            std::thread::sleep(Duration::from_millis(10));

            let up = CGEvent::new_keyboard_event(Some(&source), keycode, false)
                .ok_or_else(|| "CGEvent keyboard up failed".to_owned())?;
            CGEvent::set_flags(Some(&up), flags);
            CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&up));
            if shift {
                std::thread::sleep(Duration::from_millis(6));
                let _ = inject_key(0x38, false, None);
            }
            unsafe { std::ptr::write_volatile(&mut unit, 0) };
            std::thread::sleep(Duration::from_millis(14));
        } else {
            let mut utf16: Vec<u16> = ch.encode_utf16(&mut [0u16; 2]).to_vec();
            for &u in &utf16 {
                let down = CGEvent::new_keyboard_event(Some(&source), 0, true)
                    .ok_or_else(|| "CGEvent unicode down failed".to_owned())?;
                unsafe {
                    CGEvent::keyboard_set_unicode_string(Some(&down), 1, &u);
                }
                CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&down));
                let up = CGEvent::new_keyboard_event(Some(&source), 0, false)
                    .ok_or_else(|| "CGEvent unicode up failed".to_owned())?;
                CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&up));
                std::thread::sleep(Duration::from_millis(16));
            }
            for u in &mut utf16 {
                unsafe { std::ptr::write_volatile(u, 0) };
            }
        }
    }

    std::thread::sleep(Duration::from_millis(80));
    // Press Return (0x24) to submit password.
    inject_key(0x24, true, None)?;
    std::thread::sleep(Duration::from_millis(25));
    inject_key(0x24, false, None)?;
    Ok(())
}
