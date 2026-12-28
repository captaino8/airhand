//! Host-side screen lock detection, zero-knowledge unlock coordinator, and retry circuit breaker.
//!
//! Security properties:
//! * Received passwords are wrapped in [`ZeroizingString`] and scrubbed from memory immediately.
//! * Never logs passwords or password lengths.
//! * Enforces a circuit breaker (max 4 consecutive failures -> 5-minute cooldown) so a stale
//!   saved password can never lock out the OS account.

use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use airhand_proto::session::UnlockResult;
use tracing::{info, warn};

use super::vault::ZeroizingString;

/// How long to poll the OS lock state after injecting credentials before declaring failure.
/// 6s accommodates waking a sleeping macOS display, typing long passwords, and loginwindow unlock.
const VERIFY_TIMEOUT: Duration = Duration::from_secs(6);
const VERIFY_POLL: Duration = Duration::from_millis(100);
/// Consecutive failures before tripping the circuit breaker (leaves room for user typo after stale auto-unlock).
const MAX_CONSECUTIVE_FAILURES: u32 = 4;
/// Cooldown duration after tripping the circuit breaker.
const CIRCUIT_COOLDOWN: Duration = Duration::from_secs(5 * 60);

#[derive(Default)]
struct CircuitBreaker {
    failures: u32,
    open_until: Option<Instant>,
}

impl CircuitBreaker {
    fn is_open(&mut self, now: Instant) -> bool {
        if let Some(until) = self.open_until {
            if now < until {
                return true;
            }
            self.open_until = None;
            self.failures = 0;
        }
        false
    }

    fn record_success(&mut self) {
        self.failures = 0;
        self.open_until = None;
    }

    /// Returns `true` if recording this failure tripped the circuit breaker.
    fn record_failure(&mut self, now: Instant) -> bool {
        self.failures = self.failures.saturating_add(1);
        if self.failures >= MAX_CONSECUTIVE_FAILURES {
            self.open_until = Some(now + CIRCUIT_COOLDOWN);
            return true;
        }
        false
    }
}

static BREAKER: LazyLock<Mutex<CircuitBreaker>> = LazyLock::new(Mutex::default);

/// Whether the host screen is currently locked / on the secure desktop.
pub fn is_screen_locked() -> bool {
    #[cfg(target_os = "macos")]
    {
        crate::host::macos::screen_locked() == Some(true)
    }
    #[cfg(windows)]
    {
        crate::host::desktop::input_is_secure()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        false
    }
}

/// Whether this host currently has a working unlock path.
pub fn can_unlock() -> bool {
    #[cfg(target_os = "macos")]
    {
        super::mac_unlock_daemon::is_reachable() || crate::host::macos::input_allowed()
    }
    #[cfg(windows)]
    {
        true
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        false
    }
}

/// Execute a one-shot E2E screen unlock on a blocking thread.
pub fn perform_unlock(password: String) -> UnlockResult {
    let secret = ZeroizingString::new(password);

    if cfg!(test) {
        return UnlockResult::Unsupported;
    }

    if !is_screen_locked() {
        BREAKER.lock().unwrap().record_success();
        return UnlockResult::NotLocked;
    }

    {
        let mut guard = BREAKER.lock().unwrap();
        if guard.is_open(Instant::now()) {
            warn!("remote unlock blocked by circuit breaker");
            return UnlockResult::CircuitOpen;
        }
    }

    let inject_res = inject_unlock(secret.as_str());
    drop(secret); // Scrub password from RAM immediately before polling.

    match inject_res {
        InjectOutcome::Submitted => {}
        InjectOutcome::DaemonRequired => return UnlockResult::DaemonRequired,
        InjectOutcome::Unsupported => return UnlockResult::Unsupported,
        InjectOutcome::Error(msg) => {
            warn!("remote unlock injection failed: {msg}");
            let tripped = BREAKER.lock().unwrap().record_failure(Instant::now());
            return if tripped {
                UnlockResult::CircuitOpen
            } else {
                UnlockResult::Failed
            };
        }
    }

    let deadline = Instant::now() + VERIFY_TIMEOUT;
    while Instant::now() < deadline {
        std::thread::sleep(VERIFY_POLL);
        if !is_screen_locked() {
            BREAKER.lock().unwrap().record_success();
            info!("remote screen unlock succeeded");
            return UnlockResult::Unlocked;
        }
    }

    warn!("remote screen remained locked after {}s timeout", VERIFY_TIMEOUT.as_secs());
    let tripped = BREAKER.lock().unwrap().record_failure(Instant::now());
    if tripped {
        UnlockResult::CircuitOpen
    } else {
        UnlockResult::Failed
    }
}

pub enum InjectOutcome {
    Submitted,
    DaemonRequired,
    Unsupported,
    Error(String),
}

fn inject_unlock(password: &str) -> InjectOutcome {
    #[cfg(target_os = "macos")]
    {
        super::mac_unlock_daemon::unlock_screen(password)
    }
    #[cfg(windows)]
    {
        super::win_unlock::unlock_screen(password)
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = password;
        InjectOutcome::Unsupported
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn circuit_breaker_trips_and_recovers() {
        let t0 = Instant::now();
        let mut cb = CircuitBreaker::default();
        assert!(!cb.is_open(t0));
        for i in 0..(MAX_CONSECUTIVE_FAILURES - 1) {
            assert!(!cb.record_failure(t0 + Duration::from_secs(i as u64)));
            assert!(!cb.is_open(t0 + Duration::from_secs(i as u64)));
        }
        assert!(cb.record_failure(t0 + Duration::from_secs(MAX_CONSECUTIVE_FAILURES as u64)));
        assert!(cb.is_open(t0 + Duration::from_secs(10)));
        assert!(!cb.is_open(t0 + CIRCUIT_COOLDOWN + Duration::from_secs(10)));
        // Success resets counter.
        assert!(!cb.record_failure(t0 + CIRCUIT_COOLDOWN + Duration::from_secs(12)));
        cb.record_success();
        assert!(!cb.record_failure(t0 + CIRCUIT_COOLDOWN + Duration::from_secs(14)));
    }
}
