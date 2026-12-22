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

/// One top-level window the action can target, in logical screen coordinates.
#[derive(Clone, Debug)]
pub struct WindowInfo {
    pub title: String,
    pub app: String,
    pub at: (i32, i32),
    pub size: (i32, i32),
    pub workspace: String,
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
}

/// Desktop/session operations needed by the shared action layer.
pub trait DesktopBackend: Send + Sync {
    /// The pointer backend for this session.
    fn pointer(&self) -> &dyn PointerBackend;

    /// The most recently focused window of another process on the active
    /// workspace (or visible screen).
    fn target_window(&self) -> Result<WindowInfo, String>;

    /// Check that the target window is visible, not on a hidden workspace.
    fn ensure_on_screen(&self, win: &WindowInfo) -> Result<(), String>;

    /// True when Nexus's own window covers the logical point (x, y).
    fn covered_by_nexus(&self, x: i32, y: i32) -> bool;

    /// Save a PNG of the window at `path` and return its pixel size.
    fn capture(&self, win: &WindowInfo, path: &Path) -> Result<(u32, u32), String>;

    /// Start an app by spoken name; returns the name to show the user.
    fn launch_app(&self, query: &str) -> Result<String, String>;
}

#[cfg(target_os = "linux")]
mod linux_hyprland;
#[cfg(target_os = "linux")]
pub fn backend() -> &'static dyn DesktopBackend {
    linux_hyprland::backend()
}

#[cfg(not(target_os = "linux"))]
mod unsupported;
#[cfg(not(target_os = "linux"))]
pub fn backend() -> &'static dyn DesktopBackend {
    unsupported::backend()
}
