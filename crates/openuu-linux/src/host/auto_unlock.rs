use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use zbus::blocking::Connection;
use zbus::zvariant::OwnedObjectPath;

use crate::models::AutoUnlockMethod;

const COOLDOWN_SECS: u64 = 10;
const MAX_CONSECUTIVE_FAILURES: u32 = 2;
const SECRET_TOOL_TIMEOUT_MS: u64 = 3_000;

#[derive(Debug, Clone)]
pub struct AutoUnlockOutcome {
    pub succeeded: bool,
    pub status_hint: &'static str,
    pub unlocked_by_openuu: bool,
}

/// Manages Linux on-host lock-screen detection, credential verification (`unix_chkpwd`),
/// Secret Service storage (`secret-tool` / `org.freedesktop.secrets`), and unlocking
/// via `systemd-logind` `Session.Unlock()` or keyboard-injection fallback.
pub struct LinuxAutoUnlocker {
    in_progress: AtomicBool,
    consecutive_failures: AtomicU32,
    last_attempt: Mutex<Option<Instant>>,
    has_secret_cached: AtomicBool,
}

impl Default for LinuxAutoUnlocker {
    fn default() -> Self {
        Self::new()
    }
}

impl LinuxAutoUnlocker {
    pub fn new() -> Self {
        Self {
            in_progress: AtomicBool::new(false),
            consecutive_failures: AtomicU32::new(0),
            last_attempt: Mutex::new(None),
            has_secret_cached: AtomicBool::new(false),
        }
    }

    /// Refreshes the cached `has_secret` flag off the control-event path (bounded by timeout).
    pub fn refresh_secret_cache(&self) {
        let exists = lookup_secret_service_exists();
        self.has_secret_cached.store(exists, Ordering::Relaxed);
    }

    pub fn is_in_progress(&self) -> bool {
        self.in_progress.load(Ordering::SeqCst)
    }

    pub fn is_circuit_tripped(&self) -> bool {
        self.consecutive_failures.load(Ordering::SeqCst) >= MAX_CONSECUTIVE_FAILURES
    }

    pub fn reset_failure_counter(&self) {
        self.consecutive_failures.store(0, Ordering::SeqCst);
        if let Ok(mut g) = self.last_attempt.lock() {
            *g = None;
        }
    }

    /// Queries current desktop lock state via `org.freedesktop.login1.Session.LockedHint`,
    /// falling back to session-bus `org.freedesktop.ScreenSaver.GetActive`.
    pub fn is_session_locked(&self) -> bool {
        if let Some(locked) = query_logind_locked_hint() {
            return locked;
        }
        query_screensaver_active().unwrap_or(false)
    }

    pub fn has_secret(&self) -> bool {
        self.has_secret_cached.load(Ordering::Relaxed)
    }

    /// Verifies the calling user's password via PAM's `unix_chkpwd` setuid helper,
    /// then stores it in the session Secret Service (`org.freedesktop.secrets`).
    pub fn verify_and_save_secret(&self, password: &str) -> Result<(), String> {
        if password.is_empty() {
            return Err("empty_secret".to_string());
        }
        verify_password_via_unix_chkpwd(password)?;
        store_secret_service(password)?;
        self.has_secret_cached.store(true, Ordering::Relaxed);
        self.reset_failure_counter();
        Ok(())
    }

    pub fn clear_secret(&self) {
        clear_secret_service();
        self.has_secret_cached.store(false, Ordering::Relaxed);
        self.reset_failure_counter();
    }

    pub fn evaluate_eligibility(
        &self,
        enabled_on_host: bool,
        method: AutoUnlockMethod,
        peer_allowed: bool,
        peer_trusted: bool,
    ) -> (bool, &'static str) {
        if !enabled_on_host || self.is_circuit_tripped() {
            return (false, "disabled_on_host");
        }
        if method == AutoUnlockMethod::KeyInject && !self.has_secret() {
            return (false, "no_secret");
        }
        if !peer_allowed {
            return (false, "peer_not_allowed");
        }
        if !peer_trusted {
            return (false, "untrusted_peer");
        }
        (true, "ok")
    }

    /// Synchronously reserves the single-flight unlock slot BEFORE spawning the worker thread
    /// so back-to-back `start_session` events cannot start concurrent unlocks.
    pub fn try_begin_unlock(&self) -> Result<(), &'static str> {
        if self.is_circuit_tripped() {
            return Err("disabled_on_host");
        }
        if let Ok(g) = self.last_attempt.lock() {
            if let Some(last) = *g {
                if last.elapsed() < Duration::from_secs(COOLDOWN_SECS) {
                    return Err("rate_limited");
                }
            }
        }
        if self
            .in_progress
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return Err("rate_limited");
        }
        if let Ok(mut g) = self.last_attempt.lock() {
            *g = Some(Instant::now());
        }
        Ok(())
    }

    pub fn abort_reserved_unlock(&self) {
        self.in_progress.store(false, Ordering::SeqCst);
    }

    /// Executes the unlock after `try_begin_unlock()` succeeded, always releasing `in_progress`.
    pub fn execute_reserved_unlock<F>(
        &self,
        method: AutoUnlockMethod,
        on_circuit_tripped: F,
    ) -> AutoUnlockOutcome
    where
        F: FnOnce(),
    {
        if !self.is_session_locked() {
            self.in_progress.store(false, Ordering::SeqCst);
            if let Ok(mut g) = self.last_attempt.lock() {
                *g = None;
            }
            return AutoUnlockOutcome {
                succeeded: true,
                status_hint: "ok",
                unlocked_by_openuu: false,
            };
        }

        let outcome = match method {
            AutoUnlockMethod::Logind => self.try_logind_unlock(),
            AutoUnlockMethod::KeyInject => self.try_key_inject_unlock(),
        };

        self.in_progress.store(false, Ordering::SeqCst);

        if outcome.succeeded {
            self.consecutive_failures.store(0, Ordering::SeqCst);
            // Clear cooldown on success so disconnect -> relock -> immediate reconnect is not rate-limited.
            if let Ok(mut g) = self.last_attempt.lock() {
                *g = None;
            }
        } else if matches!(outcome.status_hint, "wrong_secret" | "timeout") {
            let fails = self.consecutive_failures.fetch_add(1, Ordering::SeqCst) + 1;
            if fails >= MAX_CONSECUTIVE_FAILURES {
                send_local_circuit_breaker_notification();
                on_circuit_tripped();
            }
        }
        outcome
    }

    fn try_logind_unlock(&self) -> AutoUnlockOutcome {
        let called = call_logind_session_unlock();
        if !called {
            return AutoUnlockOutcome {
                succeeded: false,
                status_hint: "unsupported",
                unlocked_by_openuu: false,
            };
        }
        // Confirm LockedHint clears within 1.5s.
        for _ in 0..6 {
            std::thread::sleep(Duration::from_millis(250));
            if !self.is_session_locked() {
                return AutoUnlockOutcome {
                    succeeded: true,
                    status_hint: "ok",
                    unlocked_by_openuu: true,
                };
            }
        }
        AutoUnlockOutcome {
            succeeded: false,
            status_hint: "timeout",
            unlocked_by_openuu: false,
        }
    }

    fn try_key_inject_unlock(&self) -> AutoUnlockOutcome {
        // On pure Wayland, xdotool only hits XWayland and never reaches the native lock screen.
        // Fail fast as unsupported rather than tripping the 2-failure circuit breaker.
        if is_wayland_session() {
            return AutoUnlockOutcome {
                succeeded: false,
                status_hint: "unsupported",
                unlocked_by_openuu: false,
            };
        }
        let Some(mut secret) = load_secret_service() else {
            return AutoUnlockOutcome {
                succeeded: false,
                status_hint: "no_secret",
                unlocked_by_openuu: false,
            };
        };
        let typed = type_secret_x11(&secret);
        // Zero secret bytes in memory immediately after typing.
        unsafe {
            for b in secret.as_bytes_mut() {
                std::ptr::write_volatile(b, 0);
            }
        }
        drop(secret);

        if !typed {
            return AutoUnlockOutcome {
                succeeded: false,
                status_hint: "unsupported",
                unlocked_by_openuu: false,
            };
        }
        for _ in 0..24 {
            std::thread::sleep(Duration::from_millis(250));
            if !self.is_session_locked() {
                return AutoUnlockOutcome {
                    succeeded: true,
                    status_hint: "ok",
                    unlocked_by_openuu: true,
                };
            }
        }
        AutoUnlockOutcome {
            succeeded: false,
            status_hint: "wrong_secret",
            unlocked_by_openuu: false,
        }
    }
}

fn current_logind_session_path(conn: &Connection) -> Option<OwnedObjectPath> {
    let pid = std::process::id();
    let msg = conn
        .call_method(
            Some("org.freedesktop.login1"),
            "/org/freedesktop/login1",
            Some("org.freedesktop.login1.Manager"),
            "GetSessionByPID",
            &(pid,),
        )
        .ok()?;
    msg.body().deserialize::<OwnedObjectPath>().ok()
}

fn query_logind_locked_hint() -> Option<bool> {
    let conn = Connection::system().ok()?;
    let path = current_logind_session_path(&conn)?;
    let msg = conn
        .call_method(
            Some("org.freedesktop.login1"),
            path.as_str(),
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.freedesktop.login1.Session", "LockedHint"),
        )
        .ok()?;
    let val: zbus::zvariant::OwnedValue = msg.body().deserialize().ok()?;
    bool::try_from(val).ok()
}

fn call_logind_session_unlock() -> bool {
    if let Ok(conn) = Connection::system() {
        if let Some(path) = current_logind_session_path(&conn) {
            if conn
                .call_method(
                    Some("org.freedesktop.login1"),
                    path.as_str(),
                    Some("org.freedesktop.login1.Session"),
                    "Unlock",
                    &(),
                )
                .is_ok()
            {
                return true;
            }
        }
    }
    // Fallback to CLI `loginctl unlock-session`
    Command::new("loginctl")
        .arg("unlock-session")
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn query_screensaver_active() -> Option<bool> {
    let conn = Connection::session().ok()?;
    for (dest, path, iface) in [
        (
            "org.freedesktop.ScreenSaver",
            "/ScreenSaver",
            "org.freedesktop.ScreenSaver",
        ),
        (
            "org.gnome.ScreenSaver",
            "/org/gnome/ScreenSaver",
            "org.gnome.ScreenSaver",
        ),
    ] {
        if let Ok(msg) = conn.call_method(Some(dest), path, Some(iface), "GetActive", &()) {
            if let Ok(active) = msg.body().deserialize::<bool>() {
                return Some(active);
            }
        }
    }
    None
}

fn verify_password_via_unix_chkpwd(password: &str) -> Result<(), String> {
    let user = std::env::var("USER").unwrap_or_default();
    if user.is_empty() {
        return Err("no_user".to_string());
    }
    let candidates = [
        "/sbin/unix_chkpwd",
        "/usr/sbin/unix_chkpwd",
        "/usr/lib/unix_chkpwd",
        "unix_chkpwd",
    ];
    for bin in candidates {
        let Ok(mut child) = Command::new(bin)
            .args([&user, "nullok"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            continue;
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(password.as_bytes());
            let _ = stdin.write_all(b"\0");
        }
        return match child.wait() {
            Ok(st) if st.success() => Ok(()),
            _ => Err("wrong_secret".to_string()),
        };
    }
    Err("unix_chkpwd_missing".to_string())
}

fn is_wayland_session() -> bool {
    if let Ok(st) = std::env::var("XDG_SESSION_TYPE") {
        if st.eq_ignore_ascii_case("wayland") {
            return true;
        }
    }
    std::env::var("WAYLAND_DISPLAY")
        .map(|v| !v.trim().is_empty())
        .unwrap_or(false)
}

fn run_command_with_timeout(
    program: &str,
    args: &[&str],
    stdin_bytes: Option<&[u8]>,
    timeout_ms: u64,
) -> Option<std::process::Output> {
    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(bytes) = stdin_bytes {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(bytes);
        }
    }
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return child.wait_with_output().ok(),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

fn lookup_secret_service_exists() -> bool {
    run_command_with_timeout(
        "secret-tool",
        &["lookup", "service", "openuu-autounlock", "account", "host-lock"],
        None,
        SECRET_TOOL_TIMEOUT_MS,
    )
    .map(|o| o.status.success())
    .unwrap_or(false)
}

fn store_secret_service(password: &str) -> Result<(), String> {
    let out = run_command_with_timeout(
        "secret-tool",
        &[
            "store",
            "--label=SoloPane Lock-Screen Auto-Unlock",
            "service",
            "openuu-autounlock",
            "account",
            "host-lock",
        ],
        Some(password.as_bytes()),
        SECRET_TOOL_TIMEOUT_MS,
    )
    .ok_or_else(|| "secret_tool_timeout_or_missing".to_string())?;
    if out.status.success() {
        Ok(())
    } else {
        Err("secret_store_failed".to_string())
    }
}

fn load_secret_service() -> Option<String> {
    let out = run_command_with_timeout(
        "secret-tool",
        &["lookup", "service", "openuu-autounlock", "account", "host-lock"],
        None,
        SECRET_TOOL_TIMEOUT_MS,
    )?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8(out.stdout).ok()?;
    let trimmed = s.trim_end_matches(&['\r', '\n'][..]).to_string();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

fn clear_secret_service() {
    let _ = run_command_with_timeout(
        "secret-tool",
        &["clear", "service", "openuu-autounlock", "account", "host-lock"],
        None,
        SECRET_TOOL_TIMEOUT_MS,
    );
}

/// Best-effort X11 fallback for third-party lockers (i3lock / xscreensaver) using `xdotool`.
fn type_secret_x11(password: &str) -> bool {
    // Clear any stray characters in the locker password field first.
    let _ = Command::new("xdotool")
        .args(["key", "--clearmodifiers", "ctrl+a", "BackSpace"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let Ok(mut child) = Command::new("xdotool")
        .args(["type", "--clearmodifiers", "--delay", "20", "--file", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(password.as_bytes());
    }
    let ok = child.wait().map(|s| s.success()).unwrap_or(false);
    if !ok {
        return false;
    }
    Command::new("xdotool")
        .args(["key", "Return"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn send_local_circuit_breaker_notification() {
    let _ = Command::new("notify-send")
        .args([
            "SoloPane",
            "Auto-unlock was disabled after 2 consecutive failures.",
        ])
        .status();
}
