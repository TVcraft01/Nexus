//! Placeholder backend for Windows and macOS.
//! It keeps the shared action layer compiling cleanly on those systems.

use std::path::Path;
use std::sync::mpsc::Receiver;

use super::{DesktopBackend, Handle, PointerBackend, WindowInfo};

const NO_BACKEND: &str = "Desktop actions are not available on this system yet.";

struct Unsupported;
static UNSUPPORTED: Unsupported = Unsupported;

pub fn backend() -> &'static dyn DesktopBackend {
    &UNSUPPORTED
}

impl DesktopBackend for Unsupported {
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

impl PointerBackend for Unsupported {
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
