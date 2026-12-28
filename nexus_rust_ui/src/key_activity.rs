//! Watches real keyboard key presses on Linux so a voice wake word that
//! arrives while the person is typing in another app cannot start an action.
//!
//! Reads `/dev/input/event*` directly (no grab) when the user can open it.
//! When no device is readable the watcher stays quiet; the rest of the voice
//! gate still applies.

use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::desktop::SessionState;

/// How long a key press still counts as "the person is typing".
pub const TYPING_WINDOW_MS: u64 = 1500;

const EVENT_SIZE: usize = 24;
const EV_KEY: u16 = 1;
const KEY_MAX: u16 = 0x100;

static LAST_KEY_MS: AtomicU64 = AtomicU64::new(0);
static LAST_ACTIVITY_MS: AtomicU64 = AtomicU64::new(0);

/// A person shown no keyboard or pointer input for this long is idle.
pub const IDLE_LIMIT_MS: u64 = 5 * 60 * 1000;

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// A local voice phrase must be ignored when the person just pressed a key.
/// Phone-forwarded commands are already authorized and are not blocked.
pub fn should_ignore_voice(authorized: bool, typing_recently: bool) -> bool {
    !authorized && typing_recently
}

pub fn recently_typed(now_ms: u64, within_ms: u64) -> bool {
    let last = LAST_KEY_MS.load(Ordering::Relaxed);
    last > 0 && now_ms.saturating_sub(last) <= within_ms
}

pub fn note_key_press(now_ms: u64) {
    LAST_KEY_MS.store(now_ms, Ordering::Relaxed);
}

/// Any real input event (key, mouse button or pointer movement) is activity.
pub fn note_activity(now_ms: u64) {
    LAST_ACTIVITY_MS.store(now_ms, Ordering::Relaxed);
}

pub fn recently_active(now_ms: u64, within_ms: u64) -> bool {
    let last = LAST_ACTIVITY_MS.load(Ordering::Relaxed);
    last > 0 && now_ms.saturating_sub(last) <= within_ms
}

/// What the session-lock probe said. Anything other than a clear, successful
/// "no" is unsafe: a missing, hung, failed or malformed probe locks the gate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LockHint {
    Locked,
    Unlocked,
    Unavailable,
    Malformed,
    TimedOut,
}

/// Longest Nexus waits for the lock probe before treating it as hung/unsafe.
pub const LOCK_PROBE_TIMEOUT: Duration = Duration::from_millis(300);

/// Runs the lock probe command with a hard timeout. A missing binary, a
/// non-zero exit, unreadable/garbage output or a hang all fail closed.
pub fn probe_lock_command(program: &str, args: &[&str], timeout: Duration) -> LockHint {
    let mut child = match Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(_) => return LockHint::Unavailable,
    };
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return LockHint::TimedOut;
                }
                thread::sleep(Duration::from_millis(5));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return LockHint::Unavailable;
            }
        }
    };
    if !status.success() {
        return LockHint::Unavailable;
    }
    let mut stdout = String::new();
    if let Some(mut pipe) = child.stdout.take() {
        if pipe.read_to_string(&mut stdout).is_err() {
            return LockHint::Malformed;
        }
    }
    match stdout.trim().to_ascii_lowercase().as_str() {
        "yes" | "true" | "1" => LockHint::Locked,
        "no" | "false" | "0" => LockHint::Unlocked,
        _ => LockHint::Malformed,
    }
}

#[cfg(not(test))]
fn screen_lock_hint() -> LockHint {
    use std::sync::Mutex;
    static CACHE: OnceLock<Mutex<(u64, LockHint)>> = OnceLock::new();
    let now = now_ms();
    let cache = CACHE.get_or_init(|| Mutex::new((0, LockHint::Unavailable)));
    if let Ok(guard) = cache.lock() {
        if guard.0 > 0 && now.saturating_sub(guard.0) < 1000 {
            return guard.1;
        }
    }
    let hint = probe_lock_command(
        "loginctl",
        &["show-session", "self", "-p", "LockedHint", "--value"],
        LOCK_PROBE_TIMEOUT,
    );
    if let Ok(mut guard) = cache.lock() {
        *guard = (now, hint);
    }
    hint
}

#[cfg(test)]
fn screen_lock_hint() -> LockHint {
    // Unit tests exercise the probe and state rules with injected hints.
    LockHint::Unlocked
}

/// Pure session-state rule used by the real probe and by tests. It fails
/// closed: only a clear unlocked probe with recent real input is awake. No
/// input device/activity data counts as idle, not awake.
pub fn session_state_from(
    lock: LockHint,
    last_activity_ms: Option<u64>,
    now_ms: u64,
) -> SessionState {
    let locked = lock != LockHint::Unlocked;
    let idle = match last_activity_ms {
        Some(last) if last > 0 => now_ms.saturating_sub(last) > IDLE_LIMIT_MS,
        _ => true,
    };
    SessionState { locked, idle }
}

/// A prompt may not be approved while the screen is locked or the session is
/// idle. A missing, hung, failed or malformed loginctl probe counts as locked;
/// missing input activity or no input device counts as idle.
pub fn approval_session_state(now_ms: u64) -> SessionState {
    let last = LAST_ACTIVITY_MS.load(Ordering::Relaxed);
    let last_activity = if last == 0 { None } else { Some(last) };
    session_state_from(screen_lock_hint(), last_activity, now_ms)
}

/// True only for a keyboard key press (not a release, repeat or mouse button).
pub fn key_press_in_event(event: &[u8]) -> bool {
    if event.len() < EVENT_SIZE {
        return false;
    }
    let kind = u16::from_le_bytes([event[16], event[17]]);
    let code = u16::from_le_bytes([event[18], event[19]]);
    let value = i32::from_le_bytes([event[20], event[21], event[22], event[23]]);
    kind == EV_KEY && value == 1 && code > 0 && code < KEY_MAX
}

/// Starts one background watcher for this process.
pub fn start_watcher() {
    static STARTED: OnceLock<()> = OnceLock::new();
    STARTED.get_or_init(|| {
        let _ = thread::Builder::new()
            .name("nexus-key-activity".to_string())
            .spawn(run_watcher);
    });
}

fn open_keyboards() -> Vec<File> {
    let mut files = Vec::new();
    let Ok(entries) = fs::read_dir("/dev/input") else {
        return files;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with("event") {
            continue;
        }
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NONBLOCK);
        }
        if let Ok(file) = options.open(entry.path()) {
            files.push(file);
        }
    }
    files
}

fn run_watcher() {
    let mut files: Vec<File> = Vec::new();
    let mut buf = [0u8; EVENT_SIZE * 64];
    loop {
        if files.is_empty() {
            files = open_keyboards();
        }
        let mut saw_bytes = false;
        for file in files.iter_mut() {
            loop {
                match file.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        saw_bytes = true;
                        note_activity(now_ms());
                        let mut start = 0;
                        while start + EVENT_SIZE <= n {
                            if key_press_in_event(&buf[start..start + EVENT_SIZE]) {
                                note_key_press(now_ms());
                            }
                            start += EVENT_SIZE;
                        }
                        if n < buf.len() {
                            break;
                        }
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(_) => break,
                }
            }
        }
        if !saw_bytes {
            thread::sleep(Duration::from_millis(25));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(kind: u16, code: u16, value: i32) -> [u8; EVENT_SIZE] {
        let mut out = [0u8; EVENT_SIZE];
        out[16..18].copy_from_slice(&kind.to_le_bytes());
        out[18..20].copy_from_slice(&code.to_le_bytes());
        out[20..24].copy_from_slice(&value.to_le_bytes());
        out
    }

    #[test]
    fn r54_only_a_real_keyboard_press_counts_as_typing() {
        assert!(key_press_in_event(&event(EV_KEY, 30, 1))); // KEY_A press
        assert!(!key_press_in_event(&event(EV_KEY, 30, 0))); // release
        assert!(!key_press_in_event(&event(EV_KEY, 30, 2))); // auto-repeat
        assert!(!key_press_in_event(&event(EV_KEY, 272, 1))); // BTN_LEFT mouse
        assert!(!key_press_in_event(&event(2, 30, 1))); // EV_REL, not a key
        assert!(!key_press_in_event(&event(EV_KEY, 30, 1)[..12]));
    }

    #[test]
    fn r54_wake_word_is_ignored_while_person_types_elsewhere() {
        note_key_press(10_000);
        assert!(recently_typed(11_000, TYPING_WINDOW_MS));
        assert!(recently_typed(11_500, TYPING_WINDOW_MS));
        assert!(!recently_typed(11_501, TYPING_WINDOW_MS));
        assert!(should_ignore_voice(false, true));
        assert!(!should_ignore_voice(false, false));
        // Phone-forwarded commands stay authorized.
        assert!(!should_ignore_voice(true, true));
    }
    #[test]
    fn r58_missing_loginctl_fails_closed() {
        let hint = probe_lock_command(
            "/nonexistent/nexus-loginctl-missing",
            &["show-session", "self", "-p", "LockedHint", "--value"],
            Duration::from_millis(200),
        );
        assert_eq!(hint, LockHint::Unavailable);
        let state = session_state_from(hint, Some(10_000), 10_100);
        assert!(state.locked, "missing probe must lock the gate");
        assert!(!state.idle);
    }

    #[test]
    fn r58_hung_loginctl_times_out_fails_closed() {
        let started = Instant::now();
        let hint = probe_lock_command(
            "/bin/sh",
            &["-c", "sleep 5"],
            Duration::from_millis(80),
        );
        let elapsed = started.elapsed();
        assert_eq!(hint, LockHint::TimedOut);
        assert!(elapsed < Duration::from_secs(2), "hung probe blocked too long: {elapsed:?}");
        let state = session_state_from(hint, Some(10_000), 10_100);
        assert!(state.locked, "hung probe must lock the gate");
    }

    #[test]
    fn r58_wrong_or_lying_loginctl_fails_closed() {
        let malformed = probe_lock_command(
            "/bin/sh",
            &["-c", "printf 'active\\n'"],
            Duration::from_millis(500),
        );
        assert_eq!(malformed, LockHint::Malformed);
        assert!(session_state_from(malformed, Some(10_000), 10_100).locked);
        let failed = probe_lock_command(
            "/bin/sh",
            &["-c", "printf 'no\\n'; exit 1"],
            Duration::from_millis(500),
        );
        assert_eq!(failed, LockHint::Unavailable);
        assert!(session_state_from(failed, Some(10_000), 10_100).locked);
        let locked = probe_lock_command(
            "/bin/sh",
            &["-c", "printf 'yes\\n'"],
            Duration::from_millis(500),
        );
        assert_eq!(locked, LockHint::Locked);
        assert!(session_state_from(locked, Some(10_000), 10_100).locked);
        let healthy = probe_lock_command(
            "/bin/sh",
            &["-c", "printf 'no\\n'"],
            Duration::from_millis(500),
        );
        assert_eq!(healthy, LockHint::Unlocked);
        let awake = session_state_from(healthy, Some(10_000), 10_100);
        assert!(!awake.locked && !awake.idle);
    }

    #[test]
    fn r58_idle_session_with_no_input_device_fails_closed() {
        assert!(
            session_state_from(LockHint::Unlocked, None, 10_000).idle,
            "no input device/activity data must count as idle"
        );
        assert!(
            session_state_from(LockHint::Unlocked, Some(0), 10_000).idle,
            "zero activity stamp must count as idle"
        );
        assert!(
            session_state_from(LockHint::Unlocked, Some(1_000), 1_000 + IDLE_LIMIT_MS + 1).idle,
            "old activity must count as idle"
        );
        let recent = session_state_from(LockHint::Unlocked, Some(1_000), 1_000 + IDLE_LIMIT_MS);
        assert!(!recent.locked && !recent.idle, "recent input with clear probe is awake");
    }

}
