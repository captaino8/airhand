//! Windows Session 0 secure-desktop unlock backend.
//!
//! Uses a clean [`UnlockBackend`] trait so a future `ICredentialProvider` COM DLL can drop in
//! without changing the protocol or circuit-breaker layer.

use std::time::Duration;

use windows::Win32::Foundation::GENERIC_ALL;
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, DESKTOP_ACCESS_FLAGS, DESKTOP_CONTROL_FLAGS, OpenInputDesktop, SetThreadDesktop,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP,
    KEYEVENTF_UNICODE, SendInput, VIRTUAL_KEY, VK_RETURN, VK_SPACE,
};

use super::unlock::InjectOutcome;

/// Matches `host::input::windows::INJECTED` ("AirH") so privacy-screen input blocking permits
/// our unlock keystrokes without exposing the private `host::input` module.
const INJECTED: usize = 0x4169_7248;

pub trait UnlockBackend {
    fn submit(&self, password: &str) -> Result<(), String>;
}

pub struct SecureDesktopSendInput;

impl UnlockBackend for SecureDesktopSendInput {
    fn submit(&self, password: &str) -> Result<(), String> {
        let mut utf16: Vec<u16> = password.encode_utf16().collect();
        // Run on a dedicated short-lived thread so SetThreadDesktop never alters a tokio worker thread.
        let handle = std::thread::Builder::new()
            .name("airhand-win-unlock".into())
            .spawn(move || {
                let res = submit_on_input_desktop(&utf16);
                for u in &mut utf16 {
                    unsafe { std::ptr::write_volatile(u, 0) };
                }
                res
            })
            .map_err(|e| format!("spawn unlock thread: {e}"))?;
        handle
            .join()
            .map_err(|_| "unlock thread panicked".to_owned())?
    }
}

fn submit_on_input_desktop(utf16: &[u16]) -> Result<(), String> {
    let desk = unsafe {
        OpenInputDesktop(
            DESKTOP_CONTROL_FLAGS(0),
            false,
            DESKTOP_ACCESS_FLAGS(GENERIC_ALL.0),
        )
    }
    .map_err(|e| format!("OpenInputDesktop failed (requires Session 0 service): {e}"))?;

    let set_res = unsafe { SetThreadDesktop(desk) };
    if let Err(e) = set_res {
        let _ = unsafe { CloseDesktop(desk) };
        return Err(format!("SetThreadDesktop failed: {e}"));
    }

    // Dismiss lock curtain to reveal the password/PIN box.
    send_vk(VK_SPACE);
    std::thread::sleep(Duration::from_millis(350));

    // Type Unicode password characters.
    let mut inputs = Vec::with_capacity(utf16.len() * 2);
    for &unit in utf16 {
        inputs.push(unicode_input(unit, false));
        inputs.push(unicode_input(unit, true));
    }
    if !inputs.is_empty() {
        let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
        if sent == 0 {
            let _ = unsafe { CloseDesktop(desk) };
            return Err("SendInput rejected password events on secure desktop".into());
        }
    }

    std::thread::sleep(Duration::from_millis(40));
    send_vk(VK_RETURN);
    let _ = unsafe { CloseDesktop(desk) };
    Ok(())
}

fn unicode_input(unit: u16, up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(0),
                wScan: unit,
                dwFlags: if up {
                    KEYEVENTF_UNICODE | KEYEVENTF_KEYUP
                } else {
                    KEYEVENTF_UNICODE
                },
                time: 0,
                dwExtraInfo: INJECTED,
            },
        },
    }
}

fn send_vk(vk: VIRTUAL_KEY) {
    let pair = [
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: 0,
                    dwFlags: KEYBD_EVENT_FLAGS(0),
                    time: 0,
                    dwExtraInfo: INJECTED,
                },
            },
        },
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: 0,
                    dwFlags: KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: INJECTED,
                },
            },
        },
    ];
    let _ = unsafe { SendInput(&pair, std::mem::size_of::<INPUT>() as i32) };
}

pub fn unlock_screen(password: &str) -> InjectOutcome {
    match SecureDesktopSendInput.submit(password) {
        Ok(()) => InjectOutcome::Submitted,
        Err(e) => InjectOutcome::Error(e),
    }
}
