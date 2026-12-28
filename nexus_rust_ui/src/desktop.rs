//! Small interface between the shared desktop-action layer and one backend per
//! platform/session type.
//!
//! The shared code (`desktop_action.rs`, `app.rs`) never calls Hyprland,
//! Wayland, Windows or macOS APIs directly. A backend implements two traits:
//! [`PointerBackend`] for Nexus's own pointer (arrow drawing, click, wheel) and
//! [`DesktopBackend`] for window lookup, capture and app launch.
//!
//! Today the only backend is `linux_hyprland` (Linux + Hyprland/Wayland
//! session). Other Linux sessions, Windows and macOS can add a module and one
//! selector line below without changing shared code.

use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Receiver;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

pub(crate) const STOPPED: &str = "Stopped.";

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Decision {
    Allow,
    Deny,
}

/// Default time a desktop Allow prompt stays open. A prompt left waiting is
/// never approved by itself: it expires and clicks nothing.
pub const APPROVAL_TIMEOUT_MS: u64 = 30_000;
/// Minimum quiet time after the prompt is shown before a click/key can
/// approve it. A click already travelling or an Enter held from before the
/// prompt is earlier than this and is refused.
pub const APPROVAL_SETTLE_MS: u64 = 400;

/// Process-monotonic milliseconds for approval expiry and freshness. A wall
/// clock step cannot extend or revive a prompt.
pub fn monotonic_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SessionState {
    pub locked: bool,
    pub idle: bool,
}

impl SessionState {
    pub const fn awake() -> Self {
        Self { locked: false, idle: false }
    }
}

/// What actually asked for Allow. Only a fresh, explicit pointer gesture on
/// the Allow control (or a fresh Enter released on the focused Allow control)
/// can approve; text typed into Nexus or a programmatic decision cannot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ApprovalInput {
    Pointer {
        down_ms: u64,
        up_ms: u64,
        down_inside: bool,
        up_inside: bool,
    },
    Keyboard {
        key_is_enter: bool,
        down_ms: u64,
        up_ms: Option<u64>,
        repeat: bool,
        allow_focused: bool,
        in_text_field: bool,
        nexus_focused: bool,
    },
    Programmatic,
    /// A spoken yes/allow heard through the voice path. It can never approve:
    /// only a fresh on-screen gesture on the Allow control can.
    Voice,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApprovalRejection {
    WrongRequest,
    AlreadyDecided,
    Stopped,
    Expired,
    Locked,
    Idle,
    TooSoon,
    NotAllowControl,
    HeldKey,
    RepeatKey,
    TextInput,
    NotNexus,
    Programmatic,
    Voice,
}

impl ApprovalRejection {
    pub fn message(self) -> &'static str {
        match self {
            Self::WrongRequest => "That Allow belongs to an old request. Nothing was clicked.",
            Self::AlreadyDecided => "That Allow was already used. Nothing was clicked.",
            Self::Stopped => "This action was stopped. Nothing was clicked.",
            Self::Expired => "The Allow prompt expired. Nothing was clicked.",
            Self::Locked => "The screen is locked. Allow was refused and the prompt expired.",
            Self::Idle => "The session is idle. Allow was refused and the prompt expired.",
            Self::TooSoon => "Press Allow again after the prompt appears. Nothing was clicked.",
            Self::NotAllowControl => "Only the Allow control can approve. Nothing was clicked.",
            Self::HeldKey => "Enter was held down. Press Allow freshly. Nothing was clicked.",
            Self::RepeatKey => "A repeated Enter cannot approve. Nothing was clicked.",
            Self::TextInput => "Typing in Nexus cannot approve. Nothing was clicked.",
            Self::NotNexus => "The key was for another window. Nothing was clicked.",
            Self::Programmatic => "A program cannot approve. Nothing was clicked.",
            Self::Voice => "A spoken answer cannot approve. Press Allow on screen.",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PromptOutcome {
    Pending,
    Allow,
    Deny,
    Expired,
    Blocked(SessionState),
}

struct PromptState {
    request_id: String,
    shown_ms: u64,
    ready_ms: u64,
    expires_ms: u64,
    decision: Option<Decision>,
    allow_used: bool,
    expired: bool,
    settle_ms: u64,
    lifetime_ms: u64,
}

/// Stop and the Allow / Deny answer for one running action.
pub struct Handle {
    cancel: AtomicBool,
    prompt: Mutex<PromptState>,
}

impl Handle {
    fn build(expiry_ms: u64, settle_ms: u64) -> Arc<Self> {
        static SEQ: AtomicU64 = AtomicU64::new(1);
        let now = monotonic_ms();
        let seq = SEQ.fetch_add(1, Ordering::SeqCst);
        let id = format!("{:x}-{:x}", std::process::id(), seq);
        Arc::new(Self {
            cancel: AtomicBool::new(false),
            prompt: Mutex::new(PromptState {
                request_id: id,
                shown_ms: now,
                ready_ms: now.saturating_add(settle_ms),
                expires_ms: now.saturating_add(expiry_ms),
                decision: None,
                allow_used: false,
                expired: false,
                settle_ms,
                lifetime_ms: expiry_ms,
            }),
        })
    }

    pub fn new() -> Arc<Self> {
        Self::build(APPROVAL_TIMEOUT_MS, APPROVAL_SETTLE_MS)
    }

    /// Test seam: a short prompt window and settle time.
    pub fn with_approval_window(expiry_ms: u64, settle_ms: u64) -> Arc<Self> {
        Self::build(expiry_ms, settle_ms)
    }

    pub fn request_id(&self) -> String {
        self.prompt.lock().unwrap().request_id.clone()
    }

    /// Called when the prompt is actually shown. Settle time and expiry count
    /// from this moment, never from before the person saw it.
    pub fn mark_prompt_shown(&self, now_ms: u64) {
        let mut st = self.prompt.lock().unwrap();
        if st.decision.is_none() && !st.allow_used && !st.expired {
            st.shown_ms = now_ms;
            st.ready_ms = now_ms.saturating_add(st.settle_ms);
            st.expires_ms = now_ms.saturating_add(st.lifetime_ms);
        }
    }

    pub fn prompt_shown_ms(&self) -> u64 {
        self.prompt.lock().unwrap().shown_ms
    }

    pub fn ready_at_ms(&self) -> u64 {
        self.prompt.lock().unwrap().ready_ms
    }

    pub fn expires_at_ms(&self) -> u64 {
        self.prompt.lock().unwrap().expires_ms
    }

    pub fn stop(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }

    /// Decide Allow from a concrete fresh gesture. A wrong/stale request id,
    /// an expired/locked/idle prompt, typed text, a programmatic call, a held
    /// repeat key, or a click that began before the prompt is shown all fail
    /// and leave the prompt unanswered.
    pub fn request_allow(
        &self,
        request_id: &str,
        input: ApprovalInput,
        now_ms: u64,
        session: SessionState,
    ) -> Result<(), ApprovalRejection> {
        if self.stopped() {
            return Err(ApprovalRejection::Stopped);
        }
        let mut st = self.prompt.lock().unwrap();
        if st.request_id != request_id {
            return Err(ApprovalRejection::WrongRequest);
        }
        if st.allow_used || matches!(st.decision, Some(Decision::Allow)) {
            return Err(ApprovalRejection::AlreadyDecided);
        }
        if session.locked {
            return Err(ApprovalRejection::Locked);
        }
        if session.idle {
            return Err(ApprovalRejection::Idle);
        }
        if st.expired || now_ms > st.expires_ms {
            st.expired = true;
            st.decision = None;
            return Err(ApprovalRejection::Expired);
        }
        let ready = st.ready_ms;
        let expires = st.expires_ms;
        match input {
            ApprovalInput::Programmatic => return Err(ApprovalRejection::Programmatic),
            ApprovalInput::Voice => return Err(ApprovalRejection::Voice),
            ApprovalInput::Pointer { down_ms, up_ms, down_inside, up_inside } => {
                if !down_inside || !up_inside {
                    return Err(ApprovalRejection::NotAllowControl);
                }
                if down_ms < ready || up_ms < down_ms || now_ms < up_ms || now_ms > expires {
                    return Err(ApprovalRejection::TooSoon);
                }
            }
            ApprovalInput::Keyboard {
                key_is_enter,
                down_ms,
                up_ms,
                repeat,
                allow_focused,
                in_text_field,
                nexus_focused,
            } => {
                if !nexus_focused {
                    return Err(ApprovalRejection::NotNexus);
                }
                if in_text_field {
                    return Err(ApprovalRejection::TextInput);
                }
                if !allow_focused || !key_is_enter {
                    return Err(ApprovalRejection::NotAllowControl);
                }
                if repeat {
                    return Err(ApprovalRejection::RepeatKey);
                }
                let Some(up) = up_ms else {
                    return Err(ApprovalRejection::HeldKey);
                };
                if down_ms < ready || up < down_ms || now_ms < up || now_ms > expires {
                    return Err(ApprovalRejection::TooSoon);
                }
            }
        }
        st.decision = Some(Decision::Allow);
        st.allow_used = true;
        Ok(())
    }

    /// Consume the prompt's decision once. Expiry or a locked/idle session
    /// clears a waiting Allow and clicks nothing. A consumed Allow can never
    /// be returned twice.
    pub fn poll_decision(&self, now_ms: u64, session: SessionState) -> PromptOutcome {
        if self.stopped() {
            let mut st = self.prompt.lock().unwrap();
            return match st.decision.take() {
                Some(Decision::Deny) => PromptOutcome::Deny,
                _ => PromptOutcome::Pending,
            };
        }
        let mut st = self.prompt.lock().unwrap();
        if st.expired || now_ms > st.expires_ms {
            st.expired = true;
            st.decision = None;
            return PromptOutcome::Expired;
        }
        if session.locked || session.idle {
            st.decision = None;
            st.expired = true;
            return PromptOutcome::Blocked(session);
        }
        match st.decision.take() {
            Some(Decision::Allow) => PromptOutcome::Allow,
            Some(Decision::Deny) => PromptOutcome::Deny,
            None => PromptOutcome::Pending,
        }
    }

    pub fn expire_prompt(&self) {
        let mut st = self.prompt.lock().unwrap();
        st.expired = true;
        st.decision = None;
    }

    pub fn deny(&self) {
        let mut st = self.prompt.lock().unwrap();
        st.decision = Some(Decision::Deny);
        drop(st);
        self.cancel.store(true, Ordering::SeqCst);
    }

    pub(crate) fn stopped(&self) -> bool {
        self.cancel.load(Ordering::SeqCst)
    }

    pub(crate) fn answer(&self) -> Option<Decision> {
        self.prompt.lock().unwrap().decision
    }
}

/// A spoken yes/allow is an approval attempt on the same request-id gate as an
/// on-screen click. The gate always rejects it, even for a valid awake request
/// id: speech alone never sets Allow or runs an action.
pub fn voice_allow_attempt(
    handle: &Handle,
    request_id: &str,
    now_ms: u64,
    session: SessionState,
) -> Result<(), ApprovalRejection> {
    handle.request_allow(request_id, ApprovalInput::Voice, now_ms, session)
}

/// One prompt line that names the request, the exact control, the window and
/// app, and why Allow is needed. Everything untrusted passes through
/// display_text so a hostile title or label cannot hide what will happen.
pub fn approval_prompt_text(
    request_id: &str,
    action: &str,
    target: &str,
    app: &str,
    reason: &str,
) -> String {
    let id = display_text(request_id, 24);
    let action = display_text(action, 80);
    let target = display_text(target, 80);
    let app = display_text(app, 40);
    let reason = display_text(reason, 120);
    format!(
        "Request #{id}: {action} in \"{target}\" ({app}). It will {reason}. Allow?"
    )
}

/// Lowercase words and single spaces, shared by OCR matching and app names.
pub(crate) fn norm_text(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
        } else if !out.is_empty() && !out.ends_with(' ') {
            out.push(' ');
        }
    }
    out.trim().to_string()
}

/// Where the user asked an action to land. Resolution to a concrete window is
/// shared and backend-neutral (see `desktop_action::select_window`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WindowTarget {
    /// The most recently focused window on the active workspace.
    Active,
    /// A window on any workspace other than the active one.
    OtherWorkspace,
    /// A window on a named/numbered workspace, e.g. "3".
    Workspace(String),
    /// A window whose title or app/class matches this name.
    Window(String),
}

/// One top-level window the action can target, in logical screen coordinates.
/// Coordinates are absolute desktop coordinates for the window's own workspace.
#[derive(Clone, Debug)]
pub struct WindowInfo {
    pub address: String,
    pub title: String,
    pub app: String,
    pub at: (i32, i32),
    pub size: (i32, i32),
    pub workspace: String,
    pub workspace_id: i64,
    pub focus_history: i64,
}

/// Safe text for a confirmation prompt or window title: removes control,
/// bidi-override, zero-width and other invisible characters, collapses spaces
/// and truncates to `max_chars` characters with a single ellipsis.
pub fn display_text(raw: &str, max_chars: usize) -> String {
    let mut out = String::new();
    let mut count = 0usize;
    let mut last_space = false;
    let mut truncated = false;
    for c in raw.chars() {
        if c.is_control()
            || c == '\u{200b}'
            || c == '\u{200c}'
            || c == '\u{200d}'
            || c == '\u{feff}'
            || c == '\u{202a}'
            || c == '\u{202b}'
            || c == '\u{202c}'
            || c == '\u{202d}'
            || c == '\u{202e}'
            || c == '\u{2066}'
            || c == '\u{2067}'
            || c == '\u{2068}'
            || c == '\u{2069}'
        {
            continue;
        }
        if c.is_whitespace() {
            if last_space || out.is_empty() {
                continue;
            }
            last_space = true;
            out.push(' ');
            count += 1;
        } else {
            last_space = false;
            out.push(c);
            count += 1;
        }
        if count >= max_chars {
            truncated = true;
            break;
        }
    }
    let mut out = out.trim_end().to_string();
    if truncated && max_chars > 0 {
        if max_chars == 1 {
            return "…".to_string();
        }
        let cut: String = out.chars().take(max_chars - 1).collect();
        out = format!("{}…", cut.trim_end());
    }
    out
}

impl WindowInfo {
    /// Name the user knows the window by: sanitized, bounded title when
    /// present, else the app name. Used in every confirmation and error line.
    pub fn label(&self) -> String {
        let title = display_text(&self.title, 80);
        if title.trim().is_empty() {
            let app = display_text(&self.app, 80);
            if app.trim().is_empty() {
                "Window".to_string()
            } else {
                app
            }
        } else {
            title
        }
    }
}

/// Nexus's own pointer: drawing the arrow and delivering clicks and wheel.
pub trait PointerBackend: Send + Sync {
    /// Travel Nexus's arrow to (x, y). Returns a receiver that fires when the
    /// arrow reaches the target, or `None` when this backend has no overlay.
    fn move_pointer_to(&self, x: i32, y: i32) -> Option<Receiver<()>>;

    /// Hide Nexus's arrow now (`ms == 0`) or after `ms` milliseconds.
    fn hide_pointer_later(&self, ms: u64);

    /// Click the left button at (x, y) without leaving the user's pointer there.
    fn click_at(&self, x: i32, y: i32, handle: &Handle) -> Result<(), String>;

    /// Send `ticks` wheel notches at (x, y), positive down, negative up.
    fn scroll_at(&self, x: i32, y: i32, ticks: i32, handle: &Handle) -> Result<(), String>;

    /// Type text at (x, y). Backends that have no keyboard injection yet keep
    /// this clear error instead of guessing.
    fn type_text_at(
        &self,
        _x: i32,
        _y: i32,
        _text: &str,
        _handle: &Handle,
    ) -> Result<(), String> {
        Err("Typing into a desktop window is not available with this backend yet.".to_string())
    }
}

/// An app query is a name, not a path or a command line. Reject separators,
/// control characters and overlong strings before any lookup or launch.
pub(crate) fn safe_app_query(query: &str) -> bool {
    let trimmed = query.trim();
    !trimmed.is_empty()
        && trimmed.len() <= 128
        && !trimmed.chars().any(|c| c == '/' || c == '\\' || c.is_control())
}

/// Desktop/session operations needed by the shared action layer.
pub trait DesktopBackend: Send + Sync {
    /// The pointer backend for this session.
    fn pointer(&self) -> &dyn PointerBackend;

    /// Every open window of another process, on every workspace.
    fn windows(&self) -> Result<Vec<WindowInfo>, String>;

    /// Stable name of the workspace the user is looking at now.
    fn active_workspace(&self) -> Result<String, String>;

    /// Focus a window, switching to its workspace when the backend has to.
    fn focus_window(&self, win: &WindowInfo) -> Result<(), String>;

    /// Return the user's view to a saved workspace name.
    fn focus_workspace(&self, workspace: &str) -> Result<(), String>;

    /// True only when this backend can send pointer/typing events to a window
    /// on another workspace without changing the user's active workspace.
    /// Hyprland cannot do that safely, so its backend returns false.
    fn can_reach_hidden_window(&self) -> bool {
        false
    }

    /// True when Nexus's own window covers the point for this target's
    /// workspace (another workspace's Nexus window does not cover it).
    fn covered_by_nexus(&self, win: &WindowInfo, x: i32, y: i32) -> bool;

    /// Save a PNG of the window at `path` and return its pixel size.
    fn capture(&self, win: &WindowInfo, path: &Path) -> Result<(u32, u32), String>;

    /// Start an app by spoken name; returns the name to show the user.
    fn launch_app(&self, query: &str) -> Result<String, String>;
}

#[cfg(target_os = "linux")]
mod linux_generic;
#[cfg(target_os = "linux")]
mod linux_hyprland;
#[cfg(target_os = "linux")]
pub fn backend() -> &'static dyn DesktopBackend {
    if std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE").is_some() {
        linux_hyprland::backend()
    } else {
        linux_generic::backend()
    }
}

#[cfg(not(target_os = "linux"))]
mod unsupported;
#[cfg(not(target_os = "linux"))]
pub fn backend() -> &'static dyn DesktopBackend {
    unsupported::backend()
}

#[cfg(test)]
mod tests {
    use super::safe_app_query;

    #[test]
    fn app_query_rejects_paths_newlines_and_command_chains() {
        for good in ["calculator", "Text Editor", "org.gnome.Nautilus"] {
            assert!(safe_app_query(good), "{good}");
        }
        for bad in [
            "",
            "   ",
            "/bin/sh",
            "../evil",
            "a/b",
            "C:\\Windows\\System32\\cmd.exe",
            "app\nrm -rf /",
            "app\x00ignored",
            &"a".repeat(129),
        ] {
            assert!(!safe_app_query(bad), "must refuse app query {bad:?}");
        }
    }
    #[test]
    fn r56_window_display_name_is_sanitized_bounded_and_consistent() {
        use super::{display_text, WindowInfo};
        let long = format!("Report {}", "very long title ".repeat(30));
        let w = WindowInfo {
            address: "0x1".into(),
            title: long,
            app: "editor".into(),
            at: (0, 0),
            size: (100, 100),
            workspace: "1".into(),
            workspace_id: 1,
            focus_history: 0,
        };
        let label = w.label();
        assert!(label.chars().count() <= 80, "long title must be capped: {}", label.chars().count());
        assert!(label.ends_with('…'), "truncated title must show ellipsis: {label}");
        assert!(!label.contains('\n'));
        assert_eq!(label, display_text(&w.title, 80));

        let look = WindowInfo {
            title: "Pay\u{202e}Pal\u{200b} - In\u{200b}voice".into(),
            app: "bank".into(),
            ..w.clone()
        };
        let shown = look.label();
        assert_eq!(shown, "PayPal - Invoice");
        assert!(!shown.contains('\u{202e}'));
        assert!(!shown.contains('\u{200b}'));
        assert_eq!(shown, display_text(&look.title, 80));
        // A prompt carrying the same name shows the identical string.
        let p1 = format!("Voice is not confirmed as TV. Allow \"{}\"?", shown);
        let p2 = format!("Voice is not confirmed as TV. Allow \"{}\"?", display_text(&look.title, 80));
        assert_eq!(p1, p2);
    }

    #[test]
    fn r57_locked_or_idle_prompt_cannot_be_approved_and_is_cleared() {
        use super::{ApprovalInput, ApprovalRejection, Handle, PromptOutcome, SessionState};
        let handle = Handle::with_approval_window(5_000, 100);
        handle.mark_prompt_shown(100);
        let id = handle.request_id();
        let fresh = ApprovalInput::Pointer {
            down_ms: 300,
            up_ms: 310,
            down_inside: true,
            up_inside: true,
        };
        assert_eq!(
            handle.request_allow(&id, fresh.clone(), 320, SessionState { locked: true, idle: false }),
            Err(ApprovalRejection::Locked)
        );
        assert_eq!(
            handle.request_allow(&id, fresh.clone(), 320, SessionState { locked: false, idle: true }),
            Err(ApprovalRejection::Idle)
        );
        assert_eq!(handle.answer(), None, "refused input must not store Allow");
        assert_eq!(handle.poll_decision(320, SessionState::awake()), PromptOutcome::Pending);

        // Even an Allow accepted before the screen locked is cleared and
        // never returned once the session is locked.
        assert!(handle.request_allow(&id, fresh, 330, SessionState::awake()).is_ok());
        assert_eq!(
            handle.poll_decision(340, SessionState { locked: true, idle: false }),
            PromptOutcome::Blocked(SessionState { locked: true, idle: false })
        );
        assert_eq!(handle.answer(), None);
        // Locking/idle ends the prompt: unlocking later cannot revive it.
        assert_eq!(handle.poll_decision(350, SessionState::awake()), PromptOutcome::Expired);
    }

    #[test]
    fn r57_expired_prompt_refuses_late_allow() {
        use super::{ApprovalInput, ApprovalRejection, Handle, SessionState};
        let handle = Handle::with_approval_window(100, 0);
        handle.mark_prompt_shown(1_000);
        assert_eq!(handle.ready_at_ms(), 1_000);
        assert_eq!(handle.expires_at_ms(), 1_100);
        let id = handle.request_id();
        let fresh = ApprovalInput::Pointer {
            down_ms: 1_090,
            up_ms: 1_100,
            down_inside: true,
            up_inside: true,
        };
        assert_eq!(
            handle.request_allow(&id, fresh, 1_200, SessionState::awake()),
            Err(ApprovalRejection::Expired)
        );
        assert_eq!(handle.answer(), None);
    }

    #[test]
    fn r57_travelling_click_outside_control_or_too_early_is_refused() {
        use super::{ApprovalInput, ApprovalRejection, Handle, SessionState};
        let handle = Handle::with_approval_window(5_000, 400);
        handle.mark_prompt_shown(1_000);
        let id = handle.request_id();
        // Pressed before the prompt appeared: a click already travelling.
        assert_eq!(
            handle.request_allow(
                &id,
                ApprovalInput::Pointer { down_ms: 900, up_ms: 1_450, down_inside: true, up_inside: true },
                1_460,
                SessionState::awake(),
            ),
            Err(ApprovalRejection::TooSoon)
        );
        // Pressed too soon after the prompt appeared.
        assert_eq!(
            handle.request_allow(
                &id,
                ApprovalInput::Pointer { down_ms: 1_100, up_ms: 1_500, down_inside: true, up_inside: true },
                1_510,
                SessionState::awake(),
            ),
            Err(ApprovalRejection::TooSoon)
        );
        // Pressed outside the Allow control.
        assert_eq!(
            handle.request_allow(
                &id,
                ApprovalInput::Pointer { down_ms: 1_450, up_ms: 1_460, down_inside: false, up_inside: true },
                1_470,
                SessionState::awake(),
            ),
            Err(ApprovalRejection::NotAllowControl)
        );
        // Fresh press+release inside the Allow control after settle succeeds.
        assert!(handle.request_allow(
            &id,
            ApprovalInput::Pointer { down_ms: 1_450, up_ms: 1_460, down_inside: true, up_inside: true },
            1_470,
            SessionState::awake(),
        ).is_ok());
    }

    #[test]
    fn r57_held_repeat_other_app_typed_and_programmatic_cannot_approve() {
        use super::{ApprovalInput, ApprovalRejection, Handle, SessionState};
        let handle = Handle::with_approval_window(10_000, 100);
        handle.mark_prompt_shown(1_000);
        let id = handle.request_id();
        let good = ApprovalInput::Keyboard {
            key_is_enter: true,
            down_ms: 1_200,
            up_ms: Some(1_210),
            repeat: false,
            allow_focused: true,
            in_text_field: false,
            nexus_focused: true,
        };
        let held = match good.clone() {
            ApprovalInput::Keyboard {
                key_is_enter,
                down_ms,
                repeat,
                allow_focused,
                in_text_field,
                nexus_focused,
                ..
            } => ApprovalInput::Keyboard {
                key_is_enter,
                down_ms,
                up_ms: None,
                repeat,
                allow_focused,
                in_text_field,
                nexus_focused,
            },
            _ => unreachable!(),
        };
        let rejects = [
            (ApprovalInput::Programmatic, ApprovalRejection::Programmatic),
            (held, ApprovalRejection::HeldKey),
            (
                ApprovalInput::Keyboard { key_is_enter: true, down_ms: 1_200, up_ms: Some(1_210), repeat: true, allow_focused: true, in_text_field: false, nexus_focused: true },
                ApprovalRejection::RepeatKey,
            ),
            (
                ApprovalInput::Keyboard { key_is_enter: true, down_ms: 1_200, up_ms: Some(1_210), repeat: false, allow_focused: true, in_text_field: true, nexus_focused: true },
                ApprovalRejection::TextInput,
            ),
            (
                ApprovalInput::Keyboard { key_is_enter: true, down_ms: 1_200, up_ms: Some(1_210), repeat: false, allow_focused: true, in_text_field: false, nexus_focused: false },
                ApprovalRejection::NotNexus,
            ),
            (
                ApprovalInput::Keyboard { key_is_enter: false, down_ms: 1_200, up_ms: Some(1_210), repeat: false, allow_focused: true, in_text_field: false, nexus_focused: true },
                ApprovalRejection::NotAllowControl,
            ),
            (
                ApprovalInput::Keyboard { key_is_enter: true, down_ms: 1_200, up_ms: Some(1_210), repeat: false, allow_focused: false, in_text_field: false, nexus_focused: true },
                ApprovalRejection::NotAllowControl,
            ),
        ];
        for (input, expected) in rejects {
            assert_eq!(
                handle.request_allow(&id, input, 1_220, SessionState::awake()),
                Err(expected)
            );
            assert_eq!(handle.answer(), None, "rejected input must leave prompt unanswered");
        }
        assert!(handle.request_allow(&id, good, 1_220, SessionState::awake()).is_ok());
        assert_eq!(
            handle.request_allow(
                &id,
                ApprovalInput::Pointer { down_ms: 1_300, up_ms: 1_310, down_inside: true, up_inside: true },
                1_320,
                SessionState::awake(),
            ),
            Err(ApprovalRejection::AlreadyDecided)
        );
    }

    #[test]
    fn r57_prompt_names_request_action_window_app_and_reason() {
        use super::approval_prompt_text;
        let text = approval_prompt_text(
            "req-42",
            "click 'Save'",
            "Pay\u{202e}Pal\u{200b} Invoice",
            "browser",
            "pay or buy something",
        );
        assert!(text.contains("Request #req-42"), "{text}");
        assert!(text.contains("click 'Save'"), "{text}");
        assert!(text.contains("PayPal Invoice"), "{text}");
        assert!(text.contains("(browser)"), "{text}");
        assert!(text.contains("pay or buy something"), "{text}");
        assert!(text.ends_with("Allow?"), "{text}");
        assert!(!text.contains('\u{202e}'));
        assert!(!text.contains('\u{200b}'));
        let long = approval_prompt_text(&"r".repeat(80), &"click 'Save'".repeat(30), &"Title ".repeat(50), "browser", "pay or buy something");
        assert!(long.contains("Request #"), "{long}");
        assert!(long.contains("click"), "{long}");
        assert!(long.contains("browser"), "{long}");
        assert!(long.contains('…'), "{long}");
        assert!(long.chars().count() < 420, "prompt bounded: {}", long.chars().count());
    }

    #[test]
    fn r58_voice_yes_or_allow_never_approves_on_valid_awake_request() {
        use super::{voice_allow_attempt, ApprovalRejection, Handle, PromptOutcome, SessionState};
        let handle = Handle::with_approval_window(5_000, 100);
        handle.mark_prompt_shown(1_000);
        let id = handle.request_id();
        for now in [1_100u64, 1_450, 1_460] {
            assert_eq!(
                voice_allow_attempt(&handle, &id, now, SessionState::awake()),
                Err(ApprovalRejection::Voice),
                "spoken yes/allow is always refused"
            );
            assert_eq!(handle.answer(), None, "voice must never store Allow");
            assert_eq!(
                handle.poll_decision(now, SessionState::awake()),
                PromptOutcome::Pending
            );
        }
    }

    #[test]
    fn r58_voice_attempt_obeys_same_request_id_expiry_lock_idle_and_single_use_gate() {
        use super::{
            voice_allow_attempt, ApprovalInput, ApprovalRejection, Handle, PromptOutcome,
            SessionState,
        };
        // Wrong/old request id.
        let handle = Handle::with_approval_window(5_000, 100);
        handle.mark_prompt_shown(1_000);
        let id = handle.request_id();
        assert_eq!(
            voice_allow_attempt(&handle, "old-request", 1_200, SessionState::awake()),
            Err(ApprovalRejection::WrongRequest)
        );
        assert_eq!(handle.answer(), None);

        // Expired prompt.
        let expired = Handle::with_approval_window(100, 0);
        expired.mark_prompt_shown(1_000);
        let expired_id = expired.request_id();
        assert_eq!(
            voice_allow_attempt(&expired, &expired_id, 1_101, SessionState::awake()),
            Err(ApprovalRejection::Expired)
        );
        assert_eq!(expired.answer(), None);

        // Locked and idle sessions.
        assert_eq!(
            voice_allow_attempt(
                &handle,
                &id,
                1_200,
                SessionState { locked: true, idle: false }
            ),
            Err(ApprovalRejection::Locked)
        );
        assert_eq!(
            voice_allow_attempt(
                &handle,
                &id,
                1_200,
                SessionState { locked: false, idle: true }
            ),
            Err(ApprovalRejection::Idle)
        );
        assert_eq!(handle.answer(), None);

        // Stopped prompt.
        let stopped = Handle::with_approval_window(5_000, 100);
        stopped.mark_prompt_shown(1_000);
        let stopped_id = stopped.request_id();
        stopped.stop();
        assert_eq!(
            voice_allow_attempt(&stopped, &stopped_id, 1_200, SessionState::awake()),
            Err(ApprovalRejection::Stopped)
        );

        // A fresh on-screen Allow works, then a second Allow or a voice attempt
        // is refused; the decision is consumed exactly once.
        let fresh = ApprovalInput::Pointer {
            down_ms: 1_200,
            up_ms: 1_210,
            down_inside: true,
            up_inside: true,
        };
        assert!(handle.request_allow(&id, fresh.clone(), 1_220, SessionState::awake()).is_ok());
        assert_eq!(
            voice_allow_attempt(&handle, &id, 1_230, SessionState::awake()),
            Err(ApprovalRejection::AlreadyDecided)
        );
        assert_eq!(
            handle.request_allow(&id, fresh, 1_240, SessionState::awake()),
            Err(ApprovalRejection::AlreadyDecided)
        );
        assert_eq!(
            handle.poll_decision(1_250, SessionState::awake()),
            PromptOutcome::Allow
        );
        assert_eq!(
            handle.poll_decision(1_260, SessionState::awake()),
            PromptOutcome::Pending
        );
        assert_eq!(handle.answer(), None);

        // Voice never overrides pointer/keyboard freshness rules: none of these
        // inputs can approve, and voice still cannot either.
        let fresh_handle = Handle::with_approval_window(10_000, 400);
        fresh_handle.mark_prompt_shown(1_000);
        let fresh_id = fresh_handle.request_id();
        let bad_inputs = [
            ApprovalInput::Pointer {
                down_ms: 900,
                up_ms: 1_450,
                down_inside: true,
                up_inside: true,
            },
            ApprovalInput::Keyboard {
                key_is_enter: true,
                down_ms: 1_200,
                up_ms: Some(1_210),
                repeat: false,
                allow_focused: true,
                in_text_field: false,
                nexus_focused: true,
            },
            ApprovalInput::Keyboard {
                key_is_enter: true,
                down_ms: 1_450,
                up_ms: None,
                repeat: false,
                allow_focused: true,
                in_text_field: false,
                nexus_focused: true,
            },
            ApprovalInput::Keyboard {
                key_is_enter: true,
                down_ms: 1_450,
                up_ms: Some(1_460),
                repeat: true,
                allow_focused: true,
                in_text_field: false,
                nexus_focused: true,
            },
            ApprovalInput::Keyboard {
                key_is_enter: true,
                down_ms: 1_450,
                up_ms: Some(1_460),
                repeat: false,
                allow_focused: true,
                in_text_field: false,
                nexus_focused: false,
            },
            ApprovalInput::Keyboard {
                key_is_enter: true,
                down_ms: 1_450,
                up_ms: Some(1_460),
                repeat: false,
                allow_focused: true,
                in_text_field: true,
                nexus_focused: true,
            },
            ApprovalInput::Programmatic,
            ApprovalInput::Voice,
        ];
        for input in bad_inputs {
            assert!(fresh_handle
                .request_allow(&fresh_id, input, 1_470, SessionState::awake())
                .is_err());
            assert_eq!(fresh_handle.answer(), None);
        }
        assert_eq!(fresh_handle.answer(), None);
    }

}
