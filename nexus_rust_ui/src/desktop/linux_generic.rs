//! Stub for a generic Linux X11/Wayland session (not Hyprland yet).
//!
//! The shared action layer only sees `DesktopBackend` and `PointerBackend`, so
//! adding a real generic backend later needs no changes in `desktop_action.rs`
//! or speech routing. Until then every action gives a clear message.

use std::path::Path;
use std::sync::mpsc::Receiver;

use super::{DesktopBackend, Handle, PointerBackend, WindowInfo};

const NO_BACKEND: &str =
    "Off-workspace desktop actions need a supported desktop backend. This Linux session is not Hyprland yet.";

struct LinuxGeneric;
static LINUX_GENERIC: LinuxGeneric = LinuxGeneric;

pub fn backend() -> &'static dyn DesktopBackend {
    &LINUX_GENERIC
}

impl DesktopBackend for LinuxGeneric {
    fn pointer(&self) -> &dyn PointerBackend {
        self
    }

    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        Err(NO_BACKEND.to_string())
    }

    fn active_workspace(&self) -> Result<String, String> {
        Err(NO_BACKEND.to_string())
    }

    fn focus_window(&self, _win: &WindowInfo) -> Result<(), String> {
        Err(NO_BACKEND.to_string())
    }

    fn focus_workspace(&self, _workspace: &str) -> Result<(), String> {
        Err(NO_BACKEND.to_string())
    }

    fn covered_by_nexus(&self, _win: &WindowInfo, _x: i32, _y: i32) -> bool {
        false
    }

    fn capture(&self, _win: &WindowInfo, _path: &Path) -> Result<(u32, u32), String> {
        Err(NO_BACKEND.to_string())
    }

    fn launch_app(&self, _query: &str) -> Result<String, String> {
        Err(NO_BACKEND.to_string())
    }
}

impl PointerBackend for LinuxGeneric {
    fn move_pointer_to(&self, _x: i32, _y: i32) -> Option<Receiver<()>> {
        None
    }

    fn hide_pointer_later(&self, _ms: u64) {}

    fn click_at(&self, _x: i32, _y: i32, _handle: &Handle) -> Result<(), String> {
        Err(NO_BACKEND.to_string())
    }

    fn scroll_at(&self, _x: i32, _y: i32, _ticks: i32, _handle: &Handle) -> Result<(), String> {
        Err(NO_BACKEND.to_string())
    }
}
