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
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Receiver;
use std::sync::{Arc, Mutex};

pub(crate) const STOPPED: &str = "Stopped.";

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Decision {
    Allow,
    Deny,
}

/// Stop and the Allow / Deny answer for one running action.
pub struct Handle {
    cancel: AtomicBool,
    decision: Mutex<Option<Decision>>,
}

impl Handle {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancel: AtomicBool::new(false),
            decision: Mutex::new(None),
        })
    }

    pub fn stop(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }

    pub fn allow(&self) {
        *self.decision.lock().unwrap() = Some(Decision::Allow);
    }

    pub fn deny(&self) {
        *self.decision.lock().unwrap() = Some(Decision::Deny);
        self.cancel.store(true, Ordering::SeqCst);
    }

    pub(crate) fn stopped(&self) -> bool {
        self.cancel.load(Ordering::SeqCst)
    }

    pub(crate) fn answer(&self) -> Option<Decision> {
        *self.decision.lock().unwrap()
    }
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

impl WindowInfo {
    /// Name the user knows the window by: title when present, else app name.
    pub fn label(&self) -> String {
        if self.title.trim().is_empty() {
            self.app.clone()
        } else {
            self.title.clone()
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
