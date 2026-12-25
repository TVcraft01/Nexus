//! Shared desktop-action layer, independent of the OS and desktop session.
//!
//! Everything platform-specific goes through [`crate::desktop`]: Nexus's own
//! arrow pointer and clicks/wheel through [`PointerBackend`], and window
//! lookup, screenshots, coverage and app launch through [`DesktopBackend`].
//! The shared code here only does OCR, safety checks, the Allow flow, Stop,
//! typing cancel and pointer travel timing.
//!
//! Every action runs off the UI thread and reports through a channel. A
//! [`Handle`] carries Stop (`cancel`) and the Allow / Deny decision, so Stop
//! works at every stage: while OCR runs, while the pointer travels, while the
//! highlight shows, and while the Allow card waits.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command as Proc;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::command_router::{self, Verdict};
use crate::desktop::{
    self, norm_text, DesktopBackend, PointerBackend, WindowInfo, WindowTarget,
};

pub use crate::desktop::{Decision, Handle};
pub(crate) use crate::desktop::STOPPED;

/// The window the action found, with the PNG and the box (in PNG pixels) of
/// the matched control, so the app can show the highlight.
#[derive(Clone, Debug)]
pub struct PreviewCard {
    pub target: String,
    pub path: String,
    pub image_size: (u32, u32),
    pub hit: [f32; 4],
    pub needs_allow: Option<String>,
}

#[derive(Clone, Debug)]
pub enum DesktopEvent {
    Preview(PreviewCard),
    Status { text: String },
    Done { text: String, ok: bool, keep_card: bool },
    NoMatch { query: String, window: String },
}

// --------------------------------------------------------------------------
// public entry points
// --------------------------------------------------------------------------

pub fn start_scroll(
    tx: Sender<DesktopEvent>,
    handle: Arc<Handle>,
    ticks: i32,
    target: WindowTarget,
) {
    thread::spawn(move || {
        let outcome = (|| -> Result<(String, bool), String> {
            let be = desktop::backend();
            let windows = be.windows()?;
            let active = be.active_workspace()?;
            let win = select_window(&windows, &target, &active)?;
            let access = access_window(be, &win)?;
            let switched = access.switched;
            let (x, y) = uncovered_point(be, &win)?;
            if !travel_to(be.pointer(), x, y, &handle) {
                return Err(STOPPED.to_string());
            }
            be.pointer().scroll_at(x, y, ticks, &handle)?;
            let direction = if ticks >= 0 { "down" } else { "up" };
            let text = format!(
                "Scrolled {} in {}{}.",
                direction,
                win.label(),
                access.report()
            );
            drop(access);
            Ok((text, switched))
        })();
        match outcome {
            Ok((text, switched)) => {
                desktop::backend()
                    .pointer()
                    .hide_pointer_later(if switched { 0 } else { 1200 });
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
            }
            Err(text) => {
                desktop::backend().pointer().hide_pointer_later(0);
                let ok = text == STOPPED;
                let _ = tx.send(DesktopEvent::Done { text, ok, keep_card: false });
            }
        }
    });
}

/// Scroll the target window all the way to its top or bottom edge. The
/// existing pointer backend clamps one call to 20 notches, so this sends
/// several batches until the edge is reached or Stop is pressed.
pub fn start_scroll_edge(
    tx: Sender<DesktopEvent>,
    handle: Arc<Handle>,
    top: bool,
    target: WindowTarget,
) {
    thread::spawn(move || {
        let outcome = (|| -> Result<(String, bool), String> {
            let be = desktop::backend();
            let windows = be.windows()?;
            let active = be.active_workspace()?;
            let win = select_window(&windows, &target, &active)?;
            let access = access_window(be, &win)?;
            let switched = access.switched;
            let (x, y) = uncovered_point(be, &win)?;
            if !travel_to(be.pointer(), x, y, &handle) {
                return Err(STOPPED.to_string());
            }
            // Positive ticks scroll down in the Wayland backend, so top is
            // sent as negative ticks and bottom as positive ticks.
            let batch = if top { -20 } else { 20 };
            for _ in 0..10 {
                if handle.stopped() {
                    return Err(STOPPED.to_string());
                }
                be.pointer().scroll_at(x, y, batch, &handle)?;
            }
            let where_to = if top { "top" } else { "bottom" };
            let text = format!(
                "Scrolled to the {} in {}{}.",
                where_to,
                win.label(),
                access.report()
            );
            drop(access);
            Ok((text, switched))
        })();
        match outcome {
            Ok((text, switched)) => {
                desktop::backend()
                    .pointer()
                    .hide_pointer_later(if switched { 0 } else { 1200 });
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
            }
            Err(text) => {
                desktop::backend().pointer().hide_pointer_later(0);
                let ok = text == STOPPED;
                let _ = tx.send(DesktopEvent::Done { text, ok, keep_card: false });
            }
        }
    });
}

pub fn start_type(
    tx: Sender<DesktopEvent>,
    handle: Arc<Handle>,
    text: String,
    target: WindowTarget,
) {
    thread::spawn(move || {
        let outcome = (|| -> Result<String, String> {
            let be = desktop::backend();
            let windows = be.windows()?;
            let active = be.active_workspace()?;
            let win = select_window(&windows, &target, &active)?;
            let access = access_window(be, &win)?;
            let (x, y) = uncovered_point(be, &win)?;
            if !travel_to(be.pointer(), x, y, &handle) {
                return Err(STOPPED.to_string());
            }
            be.pointer().type_text_at(x, y, &text, &handle)?;
            let line = format!("Typed in {}{}.", win.label(), access.report());
            drop(access);
            Ok(line)
        })();
        match outcome {
            Ok(text) => {
                desktop::backend().pointer().hide_pointer_later(0);
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
            }
            Err(text) => {
                desktop::backend().pointer().hide_pointer_later(0);
                let ok = text == STOPPED;
                let _ = tx.send(DesktopEvent::Done { text, ok, keep_card: false });
            }
        }
    });
}

pub fn start_open(tx: Sender<DesktopEvent>, handle: Arc<Handle>, app: String) {
    thread::spawn(move || {
        if handle.stopped() {
            let _ = tx.send(DesktopEvent::Done {
                text: STOPPED.to_string(),
                ok: true,
                keep_card: false,
            });
            return;
        }
        let (text, ok) = match desktop::backend().launch_app(&app) {
            Ok(name) => (format!("Opened {name}."), true),
            Err(error) => (error, false),
        };
        let _ = tx.send(DesktopEvent::Done { text, ok, keep_card: false });
    });
}

pub fn start_find(
    tx: Sender<DesktopEvent>,
    handle: Arc<Handle>,
    query: String,
    click: bool,
    target: WindowTarget,
) {
    thread::spawn(move || run_find(&tx, &handle, &query, click, target));
}

// --------------------------------------------------------------------------
// shared window selection and temporary workspace focusing
// --------------------------------------------------------------------------

/// Resolves a spoken target against the backend's full window list. Works even
/// when the window is on another workspace. Ambiguous or missing targets ask
/// which window instead of guessing.
pub fn select_window(
    windows: &[WindowInfo],
    target: &WindowTarget,
    active: &str,
) -> Result<WindowInfo, String> {
    match target {
        WindowTarget::Active => {
            let mut list: Vec<&WindowInfo> = windows
                .iter()
                .filter(|w| w.workspace == active)
                .collect();
            if list.is_empty() {
                return Err(
                    "I found no other open window on this workspace. Which window did you mean?"
                        .to_string(),
                );
            }
            list.sort_by_key(|w| w.focus_history);
            Ok(list[0].clone())
        }
        WindowTarget::OtherWorkspace => {
            let list: Vec<&WindowInfo> = windows
                .iter()
                .filter(|w| w.workspace != active)
                .collect();
            pick_one(
                list,
                "another workspace",
                "Which window on another workspace do you mean?",
            )
        }
        WindowTarget::Workspace(ws) => {
            let want = ws.trim().to_ascii_lowercase();
            let list: Vec<&WindowInfo> = windows
                .iter()
                .filter(|w| {
                    w.workspace.to_ascii_lowercase() == want
                        || w.workspace_id.to_string() == want
                })
                .collect();
            pick_one(
                list,
                &format!("workspace {ws}"),
                &format!("Which window on workspace {ws} do you mean?"),
            )
        }
        WindowTarget::Window(name) => {
            let want = norm_text(name);
            if want.is_empty() {
                return Err("Which window do you mean?".to_string());
            }
            let mut best = 0u8;
            let mut matches: Vec<&WindowInfo> = Vec::new();
            for w in windows {
                let title = norm_text(&w.title);
                let app = norm_text(&w.app);
                let score = if title == want || app == want {
                    3
                } else if title.starts_with(&want) || app.starts_with(&want) {
                    2
                } else if want.len() >= 3 && (title.contains(&want) || app.contains(&want)) {
                    2
                } else {
                    0
                };
                if score > best {
                    best = score;
                    matches = vec![w];
                } else if score > 0 && score == best {
                    matches.push(w);
                }
            }
            if best == 0 {
                return Err(format!(
                    "I found no window named '{name}'. Which window did you mean?"
                ));
            }
            if matches.len() == 1 {
                return Ok(matches[0].clone());
            }
            Err(format!(
                "I found several windows matching '{name}': {}. Which one do you mean?",
                window_names(&matches)
            ))
        }
    }
}

fn pick_one(list: Vec<&WindowInfo>, place: &str, question: &str) -> Result<WindowInfo, String> {
    match list.len() {
        0 => Err(format!("I found no window on {place}. {question}")),
        1 => Ok(list[0].clone()),
        _ => Err(format!(
            "I found several windows on {place}: {}. {question}",
            window_names(&list)
        )),
    }
}

fn window_names(list: &[&WindowInfo]) -> String {
    list.iter()
        .take(5)
        .map(|w| w.label())
        .collect::<Vec<_>>()
        .join(", ")
}

/// Keeps the user's workspace restored even when an action errors or Stop is
/// pressed. Dropping this guard re-focuses the workspace that was active when
/// the action began.
struct WorkspaceAccess<'a> {
    be: &'a dyn DesktopBackend,
    previous: Option<String>,
    target: String,
    switched: bool,
}

impl WorkspaceAccess<'_> {
    fn report(&self) -> String {
        if self.switched {
            format!(
                " Focused workspace {} for the action, then restored workspace {}.",
                self.target,
                self.previous.as_deref().unwrap_or("?")
            )
        } else {
            " No workspace switch was needed.".to_string()
        }
    }
}

impl Drop for WorkspaceAccess<'_> {
    fn drop(&mut self) {
        if self.switched {
            if let Some(previous) = self.previous.as_deref() {
                if let Err(error) = self.be.focus_workspace(previous) {
                    eprintln!("NEXUS desktop: could not restore workspace {previous}: {error}");
                }
            }
        }
    }
}

fn access_window<'a>(
    be: &'a dyn DesktopBackend,
    win: &WindowInfo,
) -> Result<WorkspaceAccess<'a>, String> {
    let active = be.active_workspace()?;
    if win.workspace == active || be.can_reach_hidden_window() {
        return Ok(WorkspaceAccess {
            be,
            previous: None,
            target: win.workspace.clone(),
            switched: false,
        });
    }
        let guard = WorkspaceAccess {
        be,
        previous: Some(active),
        target: win.workspace.clone(),
        switched: true,
    };
    be.focus_window(win)?;
    let mut reached = false;
    for _ in 0..15 {
        if be.active_workspace().ok().as_deref() == Some(win.workspace.as_str()) {
            reached = true;
            break;
        }
        thread::sleep(Duration::from_millis(20));
    }
    if !reached {
        be.focus_workspace(&win.workspace)?;
        for _ in 0..15 {
            if be.active_workspace().ok().as_deref() == Some(win.workspace.as_str()) {
                reached = true;
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
    }
    if !reached {
        return Err(format!(
            "Could not focus workspace {} for '{}'.",
            win.workspace,
            win.label()
        ));
    }
    // Let the compositor draw the target workspace before capture/travel.
    // Hyprland 0.57 still shows the previous workspace for a moment after the
    // focus dispatch returns, so a shorter wait makes grim capture the wrong
    // screen.
    thread::sleep(Duration::from_millis(320));
    Ok(guard)
}

fn click_window_center(
    be: &dyn DesktopBackend,
    win: &WindowInfo,
    label: &str,
    handle: &Handle,
) -> Result<(String, bool), String> {
    let access = access_window(be, win)?;
    let switched = access.switched;
    let (x, y) = uncovered_point(be, win)?;
    if !travel_to(be.pointer(), x, y, handle) {
        return Err(STOPPED.to_string());
    }
    be.pointer().click_at(x, y, handle)?;
    let text = format!("Clicked {}{}.", label, access.report());
    drop(access);
    Ok((text, switched))
}

// --------------------------------------------------------------------------
// find + OCR + safety on the matched label
// --------------------------------------------------------------------------

fn run_find(
    tx: &Sender<DesktopEvent>,
    handle: &Arc<Handle>,
    query: &str,
    click: bool,
    target: WindowTarget,
) {
    let fail = |text: String| {
        let _ = tx.send(DesktopEvent::Done { text, ok: false, keep_card: false });
    };
    if handle.stopped() {
        let _ = tx.send(DesktopEvent::Done {
            text: STOPPED.to_string(),
            ok: true,
            keep_card: false,
        });
        return;
    }
    let be = desktop::backend();
    let windows = match be.windows() {
        Ok(windows) => windows,
        Err(error) => return fail(error),
    };
    let active = match be.active_workspace() {
        Ok(active) => active,
        Err(error) => return fail(error),
    };
    let win = match select_window(&windows, &target, &active) {
        Ok(win) => win,
        Err(error) => return fail(error),
    };
    let target_label = win.label();
    if click && query.trim().is_empty() {
        match click_window_center(be, &win, &target_label, handle) {
            Ok((text, switched)) => {
                be.pointer()
                    .hide_pointer_later(if switched { 0 } else { 1200 });
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
            }
            Err(error) => {
                be.pointer().hide_pointer_later(0);
                let ok = error == STOPPED;
                let _ = tx.send(DesktopEvent::Done { text: error, ok, keep_card: false });
            }
        }
        return;
    }
    let access = match access_window(be, &win) {
        Ok(access) => access,
        Err(error) => return fail(error),
    };
    let switched = access.switched;
    let target = target_label.clone();
    let path = preview_path();
    let dims = match be.capture(&win, &path) {
        Ok(dims) => dims,
        Err(error) => return fail(error),
    };
    let hit = match ocr_hit(&path, query) {
        Ok(Some(hit)) => hit,
        Ok(None) => {
            let _ = fs::remove_file(&path);
            if click {
                // "click <window name>": if no control has that label in the
                // first window, a unique window with that name is clicked in
                // its safe uncovered centre. Missing/ambiguous names ask.
                let active_now = be.active_workspace().unwrap_or_else(|_| active.clone());
                if let Ok(named) = select_window(
                    &windows,
                    &WindowTarget::Window(query.to_string()),
                    &active_now,
                ) {
                    drop(access);
                    let label = format!("'{}' in {}", query, named.label());
                    match click_window_center(be, &named, &label, handle) {
                        Ok((text, did_switch)) => {
                            be.pointer()
                                .hide_pointer_later(if did_switch { 0 } else { 1200 });
                            let _ = tx.send(DesktopEvent::Done {
                                text,
                                ok: true,
                                keep_card: false,
                            });
                        }
                        Err(error) => {
                            be.pointer().hide_pointer_later(0);
                            let ok = error == STOPPED;
                            let _ = tx.send(DesktopEvent::Done {
                                text: error,
                                ok,
                                keep_card: false,
                            });
                        }
                    }
                    return;
                }
            }
            let _ = tx.send(DesktopEvent::NoMatch {
                query: query.to_string(),
                window: target,
            });
            return;
        }
        Err(error) => {
            let _ = fs::remove_file(&path);
            return fail(error);
        }
    };
    let matched = hit.text.clone();
    let verdict = command_router::label_verdict(&matched);
    if let Verdict::Forbidden(reason) = &verdict {
        let _ = fs::remove_file(&path);
        return fail(format!("Not done: {reason}"));
    }
    let needs_allow = match &verdict {
        Verdict::NeedsAllow(reason) if click => Some(reason.clone()),
        _ => None,
    };
    let sx = dims.0 as f32 / win.size.0.max(1) as f32;
    let sy = dims.1 as f32 / win.size.1.max(1) as f32;
    let cx = (hit.x0 + hit.x1) as f32 / 2.0;
    let cy = (hit.y0 + hit.y1) as f32 / 2.0;
    let px = win.at.0 + (cx / sx.max(0.1)).round() as i32;
    let py = win.at.1 + (cy / sy.max(0.1)).round() as i32;
    if be.covered_by_nexus(&win, px, py) {
        let _ = fs::remove_file(&path);
        return fail("Nexus covers that control. Move this window aside and try again.".to_string());
    }
    // Nexus's own pointer travels to the control before anything is clicked.
    if !travel_to(be.pointer(), px, py, handle) {
        let _ = fs::remove_file(&path);
        be.pointer().hide_pointer_later(0);
        let _ = tx.send(DesktopEvent::Done {
            text: STOPPED.to_string(),
            ok: true,
            keep_card: false,
        });
        return;
    }
    let card = PreviewCard {
        target: target.clone(),
        path: path.to_string_lossy().to_string(),
        image_size: dims,
        hit: [
            hit.x0 as f32,
            hit.y0 as f32,
            hit.x1 as f32,
            hit.y1 as f32,
        ],
        needs_allow: needs_allow.clone(),
    };
    if tx.send(DesktopEvent::Preview(card)).is_err() {
        let _ = fs::remove_file(&path);
        be.pointer().hide_pointer_later(0);
        return;
    }
    if !click {
        let text = format!(
            "Found '{}' in {}{}. Highlighted.",
            matched,
            target,
            access.report()
        );
        drop(access);
        be.pointer().hide_pointer_later(if switched { 0 } else { 1200 });
        let _ = tx.send(DesktopEvent::Done {
            text,
            ok: true,
            keep_card: true,
        });
        return;
    }
    if let Some(_reason) = &needs_allow {
        // Wait for Allow, Deny or Stop.
        loop {
            if handle.stopped() {
                let _ = fs::remove_file(&path);
                be.pointer().hide_pointer_later(0);
                let text = if handle.answer() == Some(Decision::Deny) {
                    format!("Denied. I did not click '{matched}'.")
                } else {
                    STOPPED.to_string()
                };
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
                return;
            }
            if handle.answer() == Some(Decision::Allow) {
                break;
            }
            thread::sleep(Duration::from_millis(40));
        }
    } else {
        // Hold the highlight for a moment so the user sees what will be
        // clicked; Stop works during the hold.
        for _ in 0..9 {
            if handle.stopped() {
                let _ = fs::remove_file(&path);
                be.pointer().hide_pointer_later(0);
                let _ = tx.send(DesktopEvent::Done {
                    text: STOPPED.to_string(),
                    ok: true,
                    keep_card: false,
                });
                return;
            }
            thread::sleep(Duration::from_millis(50));
        }
    }
    let _ = tx.send(DesktopEvent::Status {
        text: format!("Clicking '{matched}' in {target}..."),
    });
    match be.pointer().click_at(px, py, handle) {
        Ok(()) => {
            let _ = fs::remove_file(&path);
            let text = format!(
                "Clicked '{}' in {}{}.",
                matched,
                target,
                access.report()
            );
            drop(access);
            be.pointer().hide_pointer_later(if switched { 0 } else { 1200 });
            let _ = tx.send(DesktopEvent::Done {
                text,
                ok: true,
                keep_card: false,
            });
        }
        Err(error) => {
            let _ = fs::remove_file(&path);
            drop(access);
            be.pointer().hide_pointer_later(0);
            let ok = error == STOPPED;
            let _ = tx.send(DesktopEvent::Done { text: error, ok, keep_card: false });
        }
    }
}

// --------------------------------------------------------------------------
// shared geometry: point inside the target window not covered by Nexus
// --------------------------------------------------------------------------

/// A point inside the window that Nexus does not cover, for scrolling.
fn uncovered_point(be: &dyn DesktopBackend, win: &WindowInfo) -> Result<(i32, i32), String> {
    for (fx, fy) in [(0.5, 0.5), (0.25, 0.5), (0.75, 0.5), (0.5, 0.25), (0.5, 0.75)] {
        let x = win.at.0 + (win.size.0 as f32 * fx) as i32;
        let y = win.at.1 + (win.size.1 as f32 * fy) as i32;
        if !be.covered_by_nexus(win, x, y) {
            return Ok((x, y));
        }
    }
    Err("Nexus covers that window. Move this window aside and try again.".to_string())
}

// --------------------------------------------------------------------------
// capture path + OCR (same sparse mode and word-run matching as tool/ui_driver.py)
// --------------------------------------------------------------------------

fn preview_path() -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join("nexus-desktop-action");
    let _ = fs::create_dir_all(&dir);
    dir.join(format!("found-{stamp}.png"))
}

#[derive(Clone, Debug)]
struct Word {
    text: String,
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    line: (String, String, String),
}

#[derive(Clone, Debug)]
struct Hit {
    score: u8,
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    text: String,
}

fn ocr_words(png: &Path) -> Result<Vec<Word>, String> {
    let output = Proc::new("tesseract")
        .arg(png)
        .args(["stdout", "--psm", "11", "tsv"])
        .output()
        .map_err(|e| format!("Could not read the screen ({e})."))?;
    let text = String::from_utf8_lossy(&output.stdout);
    let mut words = Vec::new();
    for row in text.lines().skip(1) {
        let cols: Vec<&str> = row.split('\t').collect();
        if cols.len() != 12 {
            continue;
        }
        let Ok(conf) = cols[10].parse::<f32>() else {
            continue;
        };
        let (Ok(left), Ok(top), Ok(w), Ok(h)) = (
            cols[6].parse::<i32>(),
            cols[7].parse::<i32>(),
            cols[8].parse::<i32>(),
            cols[9].parse::<i32>(),
        ) else {
            continue;
        };
        let word = cols[11].trim();
        if conf < 0.0 || word.is_empty() {
            continue;
        }
        words.push(Word {
            text: word.to_string(),
            x0: left,
            y0: top,
            x1: left + w,
            y1: top + h,
            line: (
                cols[2].to_string(),
                cols[3].to_string(),
                cols[4].to_string(),
            ),
        });
    }
    Ok(words)
}

fn word_score(got: &str, want: &str) -> u8 {
    let g = norm_text(got);
    let w = norm_text(want);
    if g == w {
        return 3;
    }
    let (short, long) = if g.len() <= w.len() { (g, w) } else { (w, g) };
    if short.len() >= 3 && long.starts_with(&short) {
        return 2;
    }
    0
}

/// Every place `phrase` appears as consecutive words on one OCR line.
fn runs(words: &[Word], phrase: &str) -> Vec<Hit> {
    let want: Vec<String> = norm_text(phrase)
        .split_whitespace()
        .map(str::to_string)
        .collect();
    if want.is_empty() {
        return Vec::new();
    }
    let mut lines: Vec<((String, String, String), Vec<&Word>)> = Vec::new();
    for word in words {
        match lines.iter_mut().find(|(line, _)| line == &word.line) {
            Some((_, list)) => list.push(word),
            None => lines.push((word.line.clone(), vec![word])),
        }
    }
    let mut found = Vec::new();
    for (_, mut line_words) in lines {
        line_words.sort_by_key(|w| w.x0);
        if line_words.len() < want.len() {
            continue;
        }
        for start in 0..=line_words.len() - want.len() {
            let scores: Vec<u8> = (0..want.len())
                .map(|k| word_score(&line_words[start + k].text, &want[k]))
                .collect();
            if scores.iter().all(|s| *s > 0) {
                let run = &line_words[start..start + want.len()];
                found.push(Hit {
                    score: *scores.iter().min().unwrap_or(&0),
                    x0: run.iter().map(|w| w.x0).min().unwrap_or(0),
                    y0: run.iter().map(|w| w.y0).min().unwrap_or(0),
                    x1: run.iter().map(|w| w.x1).max().unwrap_or(0),
                    y1: run.iter().map(|w| w.y1).max().unwrap_or(0),
                    text: run
                        .iter()
                        .map(|w| w.text.as_str())
                        .collect::<Vec<_>>()
                        .join(" "),
                });
            }
        }
    }
    found
}

fn ocr_hit(png: &Path, query: &str) -> Result<Option<Hit>, String> {
    let words = ocr_words(png)?;
    let found = runs(&words, query);
    let Some(best) = found.iter().map(|h| h.score).max() else {
        return Ok(None);
    };
    Ok(found
        .into_iter()
        .filter(|h| h.score == best)
        .min_by_key(|h| (h.y0, h.x0)))
}

// --------------------------------------------------------------------------
// Nexus pointer travel
// --------------------------------------------------------------------------

fn travel_to(pointer: &dyn PointerBackend, x: i32, y: i32, handle: &Handle) -> bool {
    let Some(rx) = pointer.move_pointer_to(x, y) else {
        return !handle.stopped();
    };
    wait_arrive(&rx, handle)
}

/// Wait until Nexus's pointer reaches its target, unless Stop was pressed.
fn wait_arrive(rx: &Receiver<()>, handle: &Handle) -> bool {
    let deadline = Instant::now() + Duration::from_millis(1200);
    loop {
        if handle.stopped() {
            return false;
        }
        match rx.recv_timeout(Duration::from_millis(30)) {
            Ok(()) => return true,
            Err(RecvTimeoutError::Timeout) => {
                if Instant::now() >= deadline {
                    return !handle.stopped();
                }
            }
            Err(RecvTimeoutError::Disconnected) => return !handle.stopped(),
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    fn win(address: &str, title: &str, app: &str, ws: i64, focus: i64) -> WindowInfo {
        WindowInfo {
            address: address.to_string(),
            title: title.to_string(),
            app: app.to_string(),
            at: (10, 45),
            size: (800, 600),
            workspace: ws.to_string(),
            workspace_id: ws,
            focus_history: focus,
        }
    }

    #[test]
    fn active_target_picks_most_recent_window_on_active_workspace() {
        let list = vec![
            win("0x1", "Older", "app", 1, 3),
            win("0x2", "Newer", "app", 1, 0),
            win("0x3", "Other desktop", "app", 3, 1),
        ];
        let got = select_window(&list, &WindowTarget::Active, "1").unwrap();
        assert_eq!(got.address, "0x2");
    }

    #[test]
    fn target_window_can_be_on_an_inactive_workspace() {
        let list = vec![
            win("0x1", "Current", "app", 1, 0),
            win("0x3", "NexusWS Probe", "Tk", 3, 1),
        ];
        let got = select_window(
            &list,
            &WindowTarget::Workspace("3".to_string()),
            "1",
        )
        .unwrap();
        assert_eq!(got.address, "0x3");
        assert_eq!(got.workspace, "3");

        let other = select_window(&list, &WindowTarget::OtherWorkspace, "1").unwrap();
        assert_eq!(other.address, "0x3");
    }

    #[test]
    fn named_target_matches_title_or_app_and_asks_when_ambiguous_or_missing() {
        let list = vec![
            win("0x1", "Firefox - News", "firefox", 2, 0),
            win("0x2", "Files", "org.gnome.Nautilus", 3, 1),
        ];
        assert_eq!(
            select_window(&list, &WindowTarget::Window("Firefox".into()), "1")
                .unwrap()
                .address,
            "0x1"
        );
        assert_eq!(
            select_window(&list, &WindowTarget::Window("Nautilus".into()), "1")
                .unwrap()
                .address,
            "0x2"
        );
        let missing = select_window(&list, &WindowTarget::Window("Slack".into()), "1")
            .unwrap_err();
        assert!(missing.contains("no window named 'Slack'"), "{missing}");
        assert!(missing.contains("Which window"), "{missing}");

        let ambiguous = vec![
            win("0x1", "Firefox - News", "firefox", 2, 0),
            win("0x2", "Firefox - Mail", "firefox", 3, 1),
        ];
        let err = select_window(
            &ambiguous,
            &WindowTarget::Window("Firefox".into()),
            "1",
        )
        .unwrap_err();
        assert!(err.contains("several windows"), "{err}");
        assert!(err.contains("Which one"), "{err}");
    }

    #[test]
    fn other_workspace_or_workspace_without_a_window_asks_which_one() {
        let list = vec![win("0x1", "Current", "app", 1, 0)];
        let err = select_window(&list, &WindowTarget::OtherWorkspace, "1").unwrap_err();
        assert!(err.contains("no window on another workspace"), "{err}");
        assert!(err.contains("Which window"), "{err}");

        let err = select_window(
            &list,
            &WindowTarget::Workspace("9".to_string()),
            "1",
        )
        .unwrap_err();
        assert!(err.contains("no window on workspace 9"), "{err}");
        assert!(err.contains("Which window"), "{err}");
    }

    #[test]
    fn several_windows_on_other_workspace_ask_which_one_instead_of_guessing() {
        let list = vec![
            win("0x1", "Current", "app", 1, 0),
            win("0x2", "Probe", "Tk", 3, 1),
            win("0x3", "Editor", "code", 4, 2),
        ];
        let err = select_window(&list, &WindowTarget::OtherWorkspace, "1").unwrap_err();
        assert!(err.contains("several windows on another workspace"), "{err}");
        assert!(err.contains("Probe"), "{err}");
        assert!(err.contains("Editor"), "{err}");
        assert!(err.contains("Which window"), "{err}");
    }
}
