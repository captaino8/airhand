//! macOS privileged lock-screen unlock daemon (`SMAppService.daemon` + Unix socket + SecCode).
//!
//! Architecture (inspired by TailRemote's `PrivilegedInputDaemon`):
//! * Registered via `SMAppService::daemonServiceWithPlistName("app.airhand.client.unlock-daemon.plist")`.
//! * Runs the same binary with `--unlock-daemon` as `root`, listening on `/var/run/airhand-unlock.sock`.
//! * Every Unix-socket client is authenticated with `LOCAL_PEERTOKEN` (`audit_token_t`) +
//!   `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` against `identifier "app.airhand.client"`.
//! * Injects Unicode password keystrokes & Return via `CGEventPost(kCGHIDEventTap)` as root so
//!   macOS lock screen (`loginwindow` / `ScreenSaverEngine`) accepts the input, then scrubs memory.
//! * Note: FileVault pre-boot login screen (before macOS boots) cannot be unlocked remotely.

use std::ffi::c_void;
use std::io::{Read, Write};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::time::Duration;

use objc2_core_foundation::{CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_graphics::{
    CGEvent, CGEventSource, CGEventSourceStateID, CGEventTapLocation,
};
use objc2_foundation::NSString;
use objc2_service_management::{SMAppService, SMAppServiceStatus};
use serde::{Deserialize, Serialize};
use tracing::{info, warn};

use super::unlock::InjectOutcome;
use super::vault::scrub_string;

pub const DAEMON_ARG: &str = "--unlock-daemon";
pub const DAEMON_PLIST_NAME: &str = "app.airhand.client.unlock-daemon.plist";
pub const SOCKET_PATH: &str = "/var/run/airhand-unlock.sock";
const MAX_IPC_MSG: usize = 4096;

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum DaemonStatus {
    /// Running outside `/Applications/Airhand.app` (dev binary).
    NotInstalled,
    Off,
    NeedsApproval,
    /// Registered and enabled, but socket not reachable yet.
    InstalledNotRunning,
    /// Registered, enabled, and responding on `/var/run/airhand-unlock.sock`.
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

/// Inspect current `SMAppService.daemon` registration & liveness state.
pub fn daemon_status() -> DaemonStatus {
    if crate::login_item::bundle().is_none() {
        return if is_reachable() {
            DaemonStatus::Running
        } else {
            DaemonStatus::NotInstalled
        };
    }
    let plist = NSString::from_str(DAEMON_PLIST_NAME);
    let svc = unsafe { SMAppService::daemonServiceWithPlistName(&plist) };
    let st = unsafe { svc.status() };
    match st {
        SMAppServiceStatus::Enabled => {
            if is_reachable() {
                DaemonStatus::Running
            } else {
                DaemonStatus::InstalledNotRunning
            }
        }
        SMAppServiceStatus::RequiresApproval => DaemonStatus::NeedsApproval,
        _ => DaemonStatus::Off,
    }
}

/// Register or unregister the root unlock daemon via `SMAppService`.
pub fn set_daemon_enabled(on: bool, interactive: bool) -> Result<DaemonStatus, String> {
    if crate::login_item::bundle().is_none() {
        return Err("Airhand must be installed in /Applications/Airhand.app to register the lock-screen daemon".into());
    }
    let plist = NSString::from_str(DAEMON_PLIST_NAME);
    let svc = unsafe { SMAppService::daemonServiceWithPlistName(&plist) };
    let before = unsafe { svc.status() };
    if on {
        if before == SMAppServiceStatus::RequiresApproval {
            if interactive {
                unsafe { SMAppService::openSystemSettingsLoginItems() };
            }
            return Ok(DaemonStatus::NeedsApproval);
        }
        if before != SMAppServiceStatus::Enabled {
            unsafe { svc.registerAndReturnError() }
                .map_err(|e| format!("SMAppService daemon register failed: {} ({})", e.code(), e.localizedDescription()))?;
        }
    } else if matches!(
        before,
        SMAppServiceStatus::Enabled | SMAppServiceStatus::RequiresApproval
    ) {
        unsafe { svc.unregisterAndReturnError() }
            .map_err(|e| format!("SMAppService daemon unregister failed: {} ({})", e.code(), e.localizedDescription()))?;
    }
    let after = daemon_status();
    if interactive && on && after == DaemonStatus::NeedsApproval {
        unsafe { SMAppService::openSystemSettingsLoginItems() };
    }
    Ok(after)
}

/// Attempt to unlock the macOS lock screen.
/// Prefers the root `SMAppService` daemon; falls back to in-process `CGEvent` if running as root
/// or if user only needs screen-saver dismissal.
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

    // Without the root daemon, macOS blocks non-root CGEvent injection into loginwindow's
    // secure password field on macOS 13+. Still allow if already running as root (e.g. LaunchDaemon).
    if unsafe { libc::geteuid() } == 0 {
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
    let _ = stream.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    let mut payload = serde_json::to_vec(req).map_err(|e| e.to_string())?;
    let len = u32::try_from(payload.len()).map_err(|_| "payload too large".to_owned())?;
    let write_res = stream
        .write_all(&len.to_le_bytes())
        .and_then(|()| stream.write_all(&payload));
    // Scrub serialized JSON bytes immediately (may contain unlock password).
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
    // Allow local logged-in Airhand user process to connect; real auth is enforced via SecCode/audit token.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(sock, std::fs::Permissions::from_mode(0o666));
    }
    info!(socket = SOCKET_PATH, "airhand unlock daemon listening");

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
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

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
        Ok(DaemonReq::ForwardKey { keycode, down }) => match inject_key(keycode, down) {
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

/// Verifies the connecting Unix socket peer using `LOCAL_PEERTOKEN` + macOS `SecCodeCheckValidity`.
fn verify_peer(stream: &UnixStream) -> Result<(), String> {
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
        return Err(format!(
            "peer code signature rejected (OSStatus {valid})"
        ));
    }
    Ok(())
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
    // kIOPMUserActiveLocal = 0
    let _ = unsafe { IOPMAssertionDeclareUserActivity(&name, 0, &mut id) };
}

fn inject_key(keycode: u16, down: bool) -> Result<(), String> {
    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .ok_or_else(|| "CGEventSource::new failed".to_owned())?;
    let event = CGEvent::new_keyboard_event(Some(&source), keycode, down)
        .ok_or_else(|| "CGEvent::new_keyboard_event failed".to_owned())?;
    CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&event));
    Ok(())
}

/// Wakes lock screen, types Unicode password chunks via HID tap, and presses Return.
fn inject_password_locally(password: &str) -> Result<(), String> {
    wake_display();
    // Send a benign Shift tap to wake screensaver / focus password box without inserting a char.
    let _ = inject_key(0x38, true);
    let _ = inject_key(0x38, false);
    std::thread::sleep(Duration::from_millis(250));

    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .ok_or_else(|| "CGEventSource::new failed".to_owned())?;
    let mut utf16: Vec<u16> = password.encode_utf16().collect();
    for chunk in utf16.chunks(20) {
        let down = CGEvent::new_keyboard_event(Some(&source), 0, true)
            .ok_or_else(|| "CGEvent keyboard down failed".to_owned())?;
        unsafe {
            CGEvent::keyboard_set_unicode_string(Some(&down), chunk.len() as _, chunk.as_ptr());
        }
        CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&down));

        let up = CGEvent::new_keyboard_event(Some(&source), 0, false)
            .ok_or_else(|| "CGEvent keyboard up failed".to_owned())?;
        CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&up));
        std::thread::sleep(Duration::from_millis(8));
    }
    for u in &mut utf16 {
        unsafe { std::ptr::write_volatile(u, 0) };
    }

    std::thread::sleep(Duration::from_millis(30));
    // Press Return (0x24) to submit password.
    inject_key(0x24, true)?;
    std::thread::sleep(Duration::from_millis(15));
    inject_key(0x24, false)?;
    Ok(())
}
