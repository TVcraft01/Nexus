//! Linux + Hyprland (Wayland session) backend.
//!
//! Everything Hyprland-specific lives here: window listing and workspace
//! checks (`hyprctl`), screenshots (`grim`), app launch (`.desktop` +
//! `gtk-launch`), the cyan arrow layer-shell overlay and clicks/wheel through
//! the Wayland virtual pointer. Shared code only sees `PointerBackend` and
//! `DesktopBackend` from `crate::desktop`.

use std::fs;
use std::path::Path;
use std::process::{Command as Proc, Stdio};

use super::{norm_text, DesktopBackend, Handle, PointerBackend, WindowInfo};

mod pointer_overlay;
mod virtual_pointer;

struct Hyprland;
static HYPRLAND: Hyprland = Hyprland;

pub fn backend() -> &'static dyn DesktopBackend {
    &HYPRLAND
}

impl DesktopBackend for Hyprland {
    fn pointer(&self) -> &dyn PointerBackend {
        self
    }

    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        let me = std::process::id() as i32;
        Ok(clients()
            .into_iter()
            .filter(|w| {
                w.pid > 0
                    && w.pid != me
                    && w.size.0 > 0
                    && w.size.1 > 0
                    && !w.address.is_empty()
            })
            .map(|w| WindowInfo {
                address: w.address,
                title: w.title,
                app: w.class,
                at: w.at,
                size: w.size,
                workspace: w.workspace,
                workspace_id: w.workspace_id,
                focus_history: w.focus,
            })
            .collect())
    }

    fn active_workspace(&self) -> Result<String, String> {
        active_workspace_name()
    }

    fn focus_window(&self, win: &WindowInfo) -> Result<(), String> {
        if win.address.is_empty() {
            return Err("That window has no compositor address.".to_string());
        }
        let target = format!("address:{}", win.address);
        let lua = format!(
            "hl.dsp.focus({{ window = \"{}\" }})",
            escape_lua(&target)
        );
        hypr_dispatch(&["focuswindow", &target], &lua)
    }

    fn focus_workspace(&self, workspace: &str) -> Result<(), String> {
        if workspace.trim().is_empty() {
            return Err("No workspace to restore.".to_string());
        }
        let lua = format!(
            "hl.dsp.focus({{ workspace = \"{}\" }})",
            escape_lua(workspace)
        );
        hypr_dispatch(&["workspace", workspace], &lua)
    }

    fn covered_by_nexus(&self, win: &WindowInfo, x: i32, y: i32) -> bool {
        let me = std::process::id() as i32;
        let Some((rx, ry, rw, rh, ws)) = own_rect() else {
            return false;
        };
        // Nexus on another workspace does not cover this target's coordinates.
        if ws != win.workspace {
            return false;
        }
        let _ = me;
        x >= rx && x < rx + rw && y >= ry && y < ry + rh
    }

    fn capture(&self, win: &WindowInfo, path: &Path) -> Result<(u32, u32), String> {
        let geometry = format!("{},{} {}x{}", win.at.0, win.at.1, win.size.0, win.size.1);
        let output = Proc::new("grim")
            .args(["-g", &geometry, "-t", "png"])
            .arg(path)
            .output()
            .map_err(|e| format!("Could not take a screenshot ({e})."))?;
        if !output.status.success() {
            return Err("Could not take a screenshot of that window.".to_string());
        }
        image::image_dimensions(path).map_err(|_| "The screenshot could not be read.".to_string())
    }

    fn launch_app(&self, query: &str) -> Result<String, String> {
        let query = query.trim();
        if query.is_empty() {
            return Err("Name an app to open.".to_string());
        }
        if !super::safe_app_query(query) {
            return Err("I can't open a path or command as an app.".to_string());
        }
        let want = norm_text(query);
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
        let dirs = [
            "/usr/share/applications".to_string(),
            "/usr/local/share/applications".to_string(),
            format!("{home}/.local/share/applications"),
            "/var/lib/flatpak/exports/share/applications".to_string(),
        ];
        let mut best: Option<(u8, String, String)> = None;
        for dir in &dirs {
            let Ok(entries) = fs::read_dir(dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                if path.extension().and_then(|e| e.to_str()) != Some("desktop") {
                    continue;
                }
                let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                    continue;
                };
                let Ok(content) = fs::read_to_string(&path) else {
                    continue;
                };
                let mut name = String::new();
                let mut no_display = false;
                let mut hidden = false;
                let mut is_application = false;
                for line in content.lines() {
                    if let Some(v) = line.strip_prefix("Name=") {
                        name = v.trim().to_string();
                    } else if line.trim() == "NoDisplay=true" {
                        no_display = true;
                    } else if line.trim() == "Hidden=true" {
                        hidden = true;
                    } else if line.trim() == "Type=Application" {
                        is_application = true;
                    }
                }
                if no_display || hidden || !is_application || name.is_empty() {
                    continue;
                }
                let name_norm = norm_text(&name);
                let stem_lower = stem.to_ascii_lowercase();
                let score = if name_norm == want || stem_lower == want {
                    3
                } else if want.len() >= 3
                    && (name_norm.starts_with(&want) || want.starts_with(&name_norm))
                {
                    2
                } else {
                    0
                };
                if score > 0 && best.as_ref().map(|b| score > b.0).unwrap_or(true) {
                    best = Some((score, stem.to_string(), name));
                }
            }
        }
        if let Some((_, stem, name)) = best {
            let launched = Proc::new("gtk-launch")
                .arg(&stem)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .is_ok();
            if launched {
                return Ok(name);
            }
            return Err(format!("Could not start {name}."));
        }
        // Fall back to an executable of that name on PATH.
        if let Ok(path_var) = std::env::var("PATH") {
            for dir in path_var.split(':') {
                let candidate = Path::new(dir).join(query);
                if candidate.is_file() {
                    let spawned = Proc::new(&candidate)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .spawn()
                        .is_ok();
                    if spawned {
                        return Ok(query.to_string());
                    }
                }
            }
        }
        Err(format!("I found no app named '{query}'."))
    }
}

impl PointerBackend for Hyprland {
    fn move_pointer_to(&self, x: i32, y: i32) -> Option<std::sync::mpsc::Receiver<()>> {
        pointer_overlay::move_to(x, y)
    }

    fn hide_pointer_later(&self, ms: u64) {
        pointer_overlay::hide_later(ms);
    }

    fn click_at(&self, x: i32, y: i32, handle: &Handle) -> Result<(), String> {
        virtual_pointer::click_at(x, y, handle)
    }

    fn scroll_at(&self, x: i32, y: i32, ticks: i32, handle: &Handle) -> Result<(), String> {
        virtual_pointer::scroll_at(x, y, ticks, handle)
    }
}

// --------------------------------------------------------------------------
// Hyprland windows
// --------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Win {
    address: String,
    pid: i32,
    class: String,
    title: String,
    at: (i32, i32),
    size: (i32, i32),
    workspace: String,
    workspace_id: i64,
    focus: i64,
}

fn clients() -> Vec<Win> {
    let Ok(output) = Proc::new("hyprctl").args(["clients", "-j"]).output() else {
        return Vec::new();
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&output.stdout) else {
        return Vec::new();
    };
    let Some(list) = value.as_array() else {
        return Vec::new();
    };
    list.iter()
        .map(|item| {
            let at = item.get("at").and_then(|v| v.as_array());
            let size = item.get("size").and_then(|v| v.as_array());
            let num = |arr: Option<&Vec<serde_json::Value>>, i: usize| -> i32 {
                arr.and_then(|a| a.get(i))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0) as i32
            };
            let ws = item.get("workspace");
            Win {
                address: item
                    .get("address")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                pid: item.get("pid").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
                class: item
                    .get("class")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                title: item
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                at: (num(at, 0), num(at, 1)),
                size: (num(size, 0), num(size, 1)),
                workspace: ws
                    .and_then(|w| {
                        w.get("name")
                            .and_then(|v| v.as_str())
                            .or_else(|| w.get("address").and_then(|v| v.as_str()))
                    })
                    .unwrap_or("")
                    .to_string(),
                workspace_id: ws.and_then(|w| w.get("id")).and_then(|v| v.as_i64()).unwrap_or(-1),
                focus: item
                    .get("focusHistoryID")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(i64::MAX),
            }
        })
        .collect()
}

/// Hyprland 0.57 replaced the classic dispatcher command language with Lua
/// (`hl.dsp.*`). Older Hyprland still accepts `workspace`/`focuswindow`.
/// Try the classic form first, then the Lua form, and report a real error if
/// both fail.
fn hypr_dispatch(classic: &[&str], lua: &str) -> Result<(), String> {
    if !classic.is_empty() {
        if let Ok(output) = Proc::new("hyprctl").arg("dispatch").args(classic).output() {
            let text = format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            let lower = text.to_lowercase();
            if output.status.success()
                && !lower.contains("error")
                && !lower.contains("invalid")
                && !lower.contains("expected")
            {
                return Ok(());
            }
        }
    }
    let output = Proc::new("hyprctl")
        .arg("dispatch")
        .arg(lua)
        .output()
        .map_err(|e| format!("No compositor reply ({e})."))?;
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let lower = text.to_lowercase();
    if output.status.success()
        && !lower.contains("error")
        && !lower.contains("invalid")
        && !lower.contains("expected")
    {
        return Ok(());
    }
    Err(format!("Hyprland did not accept the command: {}", text.trim()))
}

fn escape_lua(text: &str) -> String {
    text.replace('\\', "\\\\").replace('"', "\\\"")
}

fn active_workspace_name() -> Result<String, String> {
    let output = Proc::new("hyprctl")
        .args(["activeworkspace", "-j"])
        .output()
        .map_err(|e| format!("No compositor reply ({e})."))?;
    let value: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|_| "No compositor reply.".to_string())?;
    value
        .get("name")
        .and_then(|v| v.as_str())
        .or_else(|| value.get("address").and_then(|v| v.as_str()))
        .map(str::to_string)
        .ok_or_else(|| "No compositor reply.".to_string())
}

fn own_rect() -> Option<(i32, i32, i32, i32, String)> {
    let me = std::process::id() as i32;
    clients()
        .into_iter()
        .find(|w| w.pid == me)
        .map(|w| (w.at.0, w.at.1, w.size.0, w.size.1, w.workspace))
}
