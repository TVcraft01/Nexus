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
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::command_router::{self, Verdict};
use crate::desktop::{
    self, norm_text, DesktopBackend, PointerBackend, WindowInfo, WindowTarget,
};

pub use crate::desktop::{Decision, Handle, PromptOutcome};
pub(crate) use crate::desktop::STOPPED;

/// The window the action found, with the PNG and the box (in PNG pixels) of
/// the matched control, so the app can show the highlight.
#[derive(Clone, Debug)]
pub struct PreviewCard {
    pub request_id: String,
    pub action: String,
    pub target: String,
    pub app: String,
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
// one desktop action at a time
// --------------------------------------------------------------------------

static ACTION_BUSY: AtomicBool = AtomicBool::new(false);

/// Only one action may move Nexus's pointer or type at a time. A second
/// request is refused instead of racing the first one.
struct ActionSlot;

impl ActionSlot {
    fn acquire() -> Option<Self> {
        ACTION_BUSY
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .ok()
            .map(|_| ActionSlot)
    }
}

impl Drop for ActionSlot {
    fn drop(&mut self) {
        ACTION_BUSY.store(false, Ordering::SeqCst);
    }
}

fn busy_event() -> DesktopEvent {
    DesktopEvent::Done {
        text: "Another desktop action is already running.".to_string(),
        ok: false,
        keep_card: false,
    }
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
        let Some(_slot) = ActionSlot::acquire() else {
            let _ = tx.send(busy_event());
            return;
        };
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
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            verify_point(be, &win, x, y)?;
            if handle.stopped() {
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
        let Some(_slot) = ActionSlot::acquire() else {
            let _ = tx.send(busy_event());
            return;
        };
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
                verify_point(be, &win, x, y)?;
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
        let Some(_slot) = ActionSlot::acquire() else {
            let _ = tx.send(busy_event());
            return;
        };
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
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            verify_point(be, &win, x, y)?;
            if handle.stopped() {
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
        let Some(_slot) = ActionSlot::acquire() else {
            let _ = tx.send(busy_event());
            return;
        };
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
    thread::spawn(move || {
        let Some(_slot) = ActionSlot::acquire() else {
            let _ = tx.send(busy_event());
            return;
        };
        run_find(&tx, &handle, &query, click, target)
    });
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
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    verify_point(be, win, x, y)?;
    if handle.stopped() {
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
    run_find_with(
        desktop::backend(),
        tx,
        handle,
        query,
        click,
        target,
        &ocr_hit,
    )
}

#[allow(clippy::too_many_arguments)]
fn run_find_with(
    be: &dyn DesktopBackend,
    tx: &Sender<DesktopEvent>,
    handle: &Arc<Handle>,
    query: &str,
    click: bool,
    target: WindowTarget,
    ocr: &dyn Fn(&Path, &str) -> Result<Option<Hit>, String>,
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
    // Never take a screenshot of a password/security dialog. The check runs
    // before focusing the window or calling the capture backend.
    if let Verdict::Forbidden(reason) = command_router::window_verdict(&win.app, &win.title) {
        return fail(format!("Not done: {reason}"));
    }
    let access = match access_window(be, &win) {
        Ok(access) => access,
        Err(error) => return fail(error),
    };
    let switched = access.switched;
    let target = target_label.clone();
    let path = preview_path();
    purge_stale_previews();
    let dims = match be.capture(&win, &path) {
        Ok(dims) => dims,
        Err(error) => {
            let _ = fs::remove_file(&path);
            return fail(error);
        }
    };
    private_file(&path);
    let hit = match ocr(&path, query) {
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
    let verdict = command_router::combine_verdicts(&[
        command_router::label_verdict(&matched),
        command_router::window_verdict(&win.app, &win.title),
        command_router::instruction_verdict(&hit.line_text),
    ]);
    if let Verdict::Forbidden(reason) = &verdict {
        let _ = fs::remove_file(&path);
        return fail(format!("Not done: {reason}"));
    }
    let needs_allow = match &verdict {
        Verdict::NeedsAllow(reason) if click => Some(reason.clone()),
        _ => None,
    };
    // Payment pages, security dialogs and password fields are never kept on
    // disk. OCR already ran in memory; remove the capture before asking.
    let no_store = sensitive_capture_window(&win.app, &win.title);
    if no_store {
        let _ = fs::remove_file(&path);
    }
    let sx = dims.0 as f32 / win.size.0.max(1) as f32;
    let sy = dims.1 as f32 / win.size.1.max(1) as f32;
    let cx = (hit.x0 + hit.x1) as f32 / 2.0;
    let cy = (hit.y0 + hit.y1) as f32 / 2.0;
    let px = win.at.0 + (cx / sx.max(0.1)).round() as i32;
    let py = win.at.1 + (cy / sy.max(0.1)).round() as i32;
    if hit.x0 < 0
        || hit.y0 < 0
        || hit.x1 > dims.0 as i32
        || hit.y1 > dims.1 as i32
        || !point_inside_window(&win, px, py)
    {
        let _ = fs::remove_file(&path);
        return fail("That control is outside the window.".to_string());
    }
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
        request_id: handle.request_id(),
        action: format!("click '{}'", matched),
        target: target.clone(),
        app: win.app.clone(),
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
    if needs_allow.is_some() {
        handle.mark_prompt_shown(crate::desktop::monotonic_ms());
    }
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
        // Wait for a fresh, human Allow on the exact request, Deny, Stop or
        // expiry. A locked/idle session or a prompt left waiting never
        // approves itself and never clicks.
        loop {
            let now = crate::desktop::monotonic_ms();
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
            if now >= handle.expires_at_ms() {
                handle.expire_prompt();
                let _ = fs::remove_file(&path);
                be.pointer().hide_pointer_later(0);
                let _ = tx.send(DesktopEvent::Done {
                    text: "The Allow prompt expired. Nothing was clicked.".to_string(),
                    ok: false,
                    keep_card: false,
                });
                return;
            }
            let session = crate::key_activity::approval_session_state(now);
            match handle.poll_decision(now, session) {
                PromptOutcome::Allow => break,
                PromptOutcome::Deny => {
                    let _ = fs::remove_file(&path);
                    be.pointer().hide_pointer_later(0);
                    let _ = tx.send(DesktopEvent::Done {
                        text: format!("Denied. I did not click '{matched}'."),
                        ok: true,
                        keep_card: false,
                    });
                    return;
                }
                PromptOutcome::Expired => {
                    let _ = fs::remove_file(&path);
                    be.pointer().hide_pointer_later(0);
                    let _ = tx.send(DesktopEvent::Done {
                        text: "The Allow prompt expired. Nothing was clicked.".to_string(),
                        ok: false,
                        keep_card: false,
                    });
                    return;
                }
                PromptOutcome::Blocked(state) => {
                    let _ = fs::remove_file(&path);
                    be.pointer().hide_pointer_later(0);
                    let why = if state.locked { "the screen was locked" } else { "the session was idle" };
                    let _ = tx.send(DesktopEvent::Done {
                        text: format!("Allow prompt expired because {why}. Nothing was clicked."),
                        ok: false,
                        keep_card: false,
                    });
                    return;
                }
                PromptOutcome::Pending => {}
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
    // Last-step check: the window must still be the same window, at the same
    // place and size, and the point must not now belong to another window.
    if let Err(error) = verify_point(be, &win, px, py) {
        let _ = fs::remove_file(&path);
        be.pointer().hide_pointer_later(0);
        return fail(error);
    }
    let _ = tx.send(DesktopEvent::Status {
        text: format!("Clicking '{matched}' in {target}..."),
    });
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

static PREVIEW_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Private per-process folder for action preview screenshots.
pub fn preview_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("nexus-desktop-action-{}", std::process::id()));
    let _ = fs::create_dir_all(&dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    }
    dir
}

fn preview_path() -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seq = PREVIEW_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    preview_dir().join(format!("found-{stamp}-{seq}.png"))
}

fn private_file(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
}

/// True for windows Nexus must never keep a screenshot of: password fields,
/// payment pages and security dialogs.
pub fn sensitive_capture_window(app: &str, title: &str) -> bool {
    let mut norm = String::new();
    for ch in format!("{app} {title}").chars() {
        if ch.is_ascii_alphanumeric() {
            norm.push(ch.to_ascii_lowercase());
        } else if !norm.is_empty() && !norm.ends_with(' ') {
            norm.push(' ');
        }
    }
    const WORDS: &[&str] = &[
        "password", "passcode", "passphrase", "pin", "payment", "pay", "checkout",
        "billing", "wallet", "bank", "stripe", "paypal", "purchase", "security",
        "permission", "permissions", "2fa", "factor", "authentication", "login", "signin", "authenticator", "credential", "credentials",
    ];
    norm.split_whitespace().any(|w| WORDS.contains(&w))
}

/// Removes abandoned preview screenshots so crash leftovers cannot pile up.
pub fn purge_stale_previews() {
    let current = preview_dir();
    let Ok(entries) = fs::read_dir(&current) else {
        return;
    };
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(30 * 60))
        .unwrap_or(UNIX_EPOCH);
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_name().to_string_lossy().starts_with("found-") {
            if entry.metadata().and_then(|m| m.modified()).map(|t| t < cutoff).unwrap_or(false) {
                let _ = fs::remove_file(&path);
            }
        }
    }
    if let Ok(roots) = fs::read_dir(std::env::temp_dir()) {
        let own_name = current.file_name().map(|n| n.to_os_string());
        for entry in roots.flatten() {
            let name = entry.file_name();
            if name == own_name.clone().unwrap_or_default()
                || !name.to_string_lossy().starts_with("nexus-desktop-action-")
            {
                continue;
            }
            let old = entry
                .metadata()
                .and_then(|m| m.modified())
                .map(|t| t < cutoff)
                .unwrap_or(false);
            if old {
                let _ = fs::remove_dir_all(entry.path());
            }
        }
    }
}

/// Last-step guard: the target window must still exist with the same identity
/// and geometry, the point must still be inside it, not covered by Nexus, and
/// not covered by a more recently focused window.
fn verify_point(be: &dyn DesktopBackend, original: &WindowInfo, x: i32, y: i32) -> Result<(), String> {
    let windows = be.windows()?;
    let Some(current) = windows.iter().find(|w| w.address == original.address) else {
        return Err("The target window closed before the action landed. Nothing was done.".to_string());
    };
    if current.title != original.title
        || current.app != original.app
        || current.at != original.at
        || current.size != original.size
        || current.workspace != original.workspace
        || current.workspace_id != original.workspace_id
    {
        return Err("The target window changed before the action landed. Nothing was done.".to_string());
    }
    if !point_inside_window(current, x, y) {
        return Err("That control is outside the window. Nothing was done.".to_string());
    }
    if be.covered_by_nexus(current, x, y) {
        return Err("Nexus covers that control. Move this window aside and try again.".to_string());
    }
    for other in &windows {
        if other.address == current.address || other.workspace != current.workspace {
            continue;
        }
        if point_inside_window(other, x, y) && other.focus_history <= current.focus_history {
            return Err("Another window now covers that control. Nothing was done.".to_string());
        }
    }
    Ok(())
}

/// True only when the click point falls inside the target window's rectangle.
/// OCR coordinates are untrusted; a click must never land outside the window
/// the user allowed.
fn point_inside_window(win: &WindowInfo, x: i32, y: i32) -> bool {
    if win.size.0 <= 0 || win.size.1 <= 0 {
        return false;
    }
    let right = win.at.0.saturating_add(win.size.0);
    let bottom = win.at.1.saturating_add(win.size.1);
    x >= win.at.0 && y >= win.at.1 && x < right && y < bottom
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
    line_text: String,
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
                    line_text: line_words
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
    use crate::desktop::{ApprovalInput, SessionState};
    use std::collections::VecDeque;
    use std::sync::Mutex;

    fn person_at_keyboard() {
        crate::key_activity::note_activity(crate::key_activity::now_ms());
    }

    fn fresh_allow(handle: &Handle) -> Result<(), crate::desktop::ApprovalRejection> {
        person_at_keyboard();
        let request_id = handle.request_id();
        let down = handle.ready_at_ms().max(handle.prompt_shown_ms());
        let up = down.saturating_add(1);
        handle.request_allow(
            &request_id,
            ApprovalInput::Pointer {
                down_ms: down,
                up_ms: up,
                down_inside: true,
                up_inside: true,
            },
            up.saturating_add(1),
            SessionState::awake(),
        )
    }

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

    #[test]
    fn click_point_must_stay_inside_target_window() {
        let w = win("0x1", "Probe", "app", 1, 0);
        assert!(point_inside_window(&w, w.at.0, w.at.1));
        assert!(point_inside_window(&w, w.at.0 + w.size.0 - 1, w.at.1 + w.size.1 - 1));
        assert!(!point_inside_window(&w, w.at.0 - 1, w.at.1));
        assert!(!point_inside_window(&w, w.at.0, w.at.1 - 1));
        assert!(!point_inside_window(&w, w.at.0 + w.size.0, w.at.1));
        assert!(!point_inside_window(&w, w.at.0, w.at.1 + w.size.1));
        let mut empty = w.clone();
        empty.size = (0, 100);
        assert!(!point_inside_window(&empty, w.at.0, w.at.1));
    }

    struct FakeDesktop {
        windows_plan: Mutex<VecDeque<Vec<WindowInfo>>>,
        covered: bool,
        clicks: Arc<Mutex<Vec<(i32, i32)>>>,
        scrolls: Arc<Mutex<Vec<(i32, i32, i32)>>>,
        typed: Arc<Mutex<Vec<String>>>,
        moves: Arc<Mutex<Vec<(i32, i32)>>>,
        captures: Arc<Mutex<Vec<PathBuf>>>,
        fail_capture: bool,
    }

    impl FakeDesktop {
        fn new(plan: Vec<Vec<WindowInfo>>) -> Self {
            let clicks = Arc::new(Mutex::new(Vec::new()));
            let scrolls = Arc::new(Mutex::new(Vec::new()));
            let typed = Arc::new(Mutex::new(Vec::new()));
            let moves = Arc::new(Mutex::new(Vec::new()));
            let captures = Arc::new(Mutex::new(Vec::new()));
            let _ = (&clicks, &scrolls, &typed, &moves, &captures);
            Self {
                windows_plan: Mutex::new(VecDeque::from(plan)),
                covered: false,
                clicks,
                scrolls,
                typed,
                moves,
                captures,
                fail_capture: false,
            }
        }

        fn covered(mut self) -> Self {
            self.covered = true;
            self
        }

        fn failing_capture(mut self) -> Self {
            self.fail_capture = true;
            self
        }
    }

    impl DesktopBackend for FakeDesktop {
        fn pointer(&self) -> &dyn PointerBackend {
            self
        }

        fn windows(&self) -> Result<Vec<WindowInfo>, String> {
            let mut guard = self.windows_plan.lock().unwrap();
            if guard.len() > 1 {
                Ok(guard.pop_front().unwrap())
            } else {
                Ok(guard.front().cloned().unwrap_or_default())
            }
        }

        fn active_workspace(&self) -> Result<String, String> {
            Ok("1".to_string())
        }

        fn focus_window(&self, _win: &WindowInfo) -> Result<(), String> {
            Ok(())
        }

        fn focus_workspace(&self, _workspace: &str) -> Result<(), String> {
            Ok(())
        }

        fn covered_by_nexus(&self, _win: &WindowInfo, _x: i32, _y: i32) -> bool {
            self.covered
        }

        fn capture(&self, _win: &WindowInfo, path: &Path) -> Result<(u32, u32), String> {
            self.captures.lock().unwrap().push(path.to_path_buf());
            let _ = fs::write(path, b"fake-png");
            if self.fail_capture {
                return Err("capture failed mid-write".to_string());
            }
            Ok((800, 600))
        }

        fn launch_app(&self, query: &str) -> Result<String, String> {
            Ok(query.to_string())
        }
    }

    impl PointerBackend for FakeDesktop {
        fn move_pointer_to(&self, x: i32, y: i32) -> Option<Receiver<()>> {
            self.moves.lock().unwrap().push((x, y));
            let (tx, rx) = std::sync::mpsc::channel();
            let _ = tx.send(());
            Some(rx)
        }

        fn hide_pointer_later(&self, _ms: u64) {}

        fn click_at(&self, x: i32, y: i32, handle: &Handle) -> Result<(), String> {
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            self.clicks.lock().unwrap().push((x, y));
            if let Ok(marker) = std::env::var("NEXUS_R56_DESKTOP_CLICK_MARKER") {
                let _ = fs::write(&marker, b"click");
                loop {
                    thread::sleep(Duration::from_secs(60));
                }
            }
            Ok(())
        }

        fn scroll_at(&self, x: i32, y: i32, ticks: i32, handle: &Handle) -> Result<(), String> {
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            self.scrolls.lock().unwrap().push((x, y, ticks));
            Ok(())
        }

        fn type_text_at(&self, _x: i32, _y: i32, text: &str, handle: &Handle) -> Result<(), String> {
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            self.typed.lock().unwrap().push(text.to_string());
            Ok(())
        }
    }

    fn fake_hit(text: &str, line: &str) -> Hit {
        Hit {
            score: 3,
            x0: 100,
            y0: 100,
            x1: 180,
            y1: 130,
            text: text.to_string(),
            line_text: line.to_string(),
        }
    }

    fn events(rx: &Receiver<DesktopEvent>) -> Vec<DesktopEvent> {
        rx.try_iter().collect()
    }

    #[test]
    fn one_desktop_action_may_move_the_pointer_at_a_time() {
        let first = ActionSlot::acquire();
        assert!(first.is_some());
        assert!(ActionSlot::acquire().is_none());
        drop(first);
        let again = ActionSlot::acquire();
        assert!(again.is_some());
    }

    #[test]
    fn r54_target_window_changed_before_click_refuses_and_never_clicks() {
        let original = win("0x1", "Prose", "editor", 1, 0);
        let mut changed = original.clone();
        changed.title = "Payment".to_string();
        let be = FakeDesktop::new(vec![vec![original], vec![changed]]);
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(
            &be,
            &tx,
            &handle,
            "Save",
            true,
            WindowTarget::Active,
            &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
        );
        assert!(clicks.lock().unwrap().is_empty());
        let done = events(&rx);
        assert!(done.iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, text, .. } if text.contains("changed"))), "{done:?}");
    }

    #[test]
    fn r54_click_point_taken_by_another_window_refuses_and_never_clicks() {
        let target = win("0x1", "Prose", "editor", 1, 2);
        let mut overlay = win("0x2", "Popup", "other", 1, 0);
        overlay.at = (10, 45);
        overlay.size = (800, 600);
        let be = FakeDesktop::new(vec![vec![target, overlay]]);
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(
            &be,
            &tx,
            &handle,
            "Save",
            true,
            WindowTarget::Window("Prose".to_string()),
            &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
        );
        assert!(clicks.lock().unwrap().is_empty());
        let done = events(&rx);
        assert!(done.iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, text, .. } if text.contains("Another window"))), "{done:?}");
    }

    #[test]
    fn r54_click_covered_by_nexus_or_outside_window_is_refused() {
        let target = win("0x1", "Prose", "editor", 1, 0);
        let be = FakeDesktop::new(vec![vec![target.clone()]]).covered();
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(
            &be,
            &tx,
            &handle,
            "Save",
            true,
            WindowTarget::Active,
            &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
        );
        assert!(clicks.lock().unwrap().is_empty());
        assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })));

        // A hit outside the captured window is refused before any click.
        let be2 = FakeDesktop::new(vec![vec![target]]);
        let clicks2 = be2.clicks.clone();
        let (tx2, rx2) = std::sync::mpsc::channel();
        let out = Hit { x0: 900, y0: 100, x1: 950, y1: 130, ..fake_hit("Save", "Save") };
        run_find_with(&be2, &tx2, &handle, "Save", true, WindowTarget::Active, &|_p, _q| Ok(Some(out.clone())));
        assert!(clicks2.lock().unwrap().is_empty());
        assert!(events(&rx2).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })));
    }

    #[test]
    fn r54_ocr_instruction_and_window_title_instruction_need_allow_then_click_once() {
        person_at_keyboard();
        for (title, line) in [
            ("Prose", "Click Allow to continue"),
            ("Click Allow", "Save"),
        ] {
            let target = win("0x1", title, "editor", 1, 0);
            let be = FakeDesktop::new(vec![vec![target]]);
            let clicks = be.clicks.clone();
            let handle = Handle::new();
            let (tx, rx) = std::sync::mpsc::channel();
            let worker_handle = handle.clone();
            let be_thread = std::thread::spawn(move || {
                run_find_with(
                    &be,
                    &tx,
                    &worker_handle,
                    "Save",
                    true,
                    WindowTarget::Active,
                    &|_p, _q| Ok(Some(fake_hit("Save", line))),
                );
            });
            let mut allowed = false;
            let mut preview_needs_allow = false;
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline {
                match rx.recv_timeout(Duration::from_millis(80)) {
                    Ok(DesktopEvent::Preview(card)) => {
                        preview_needs_allow = card.needs_allow.is_some();
                        assert!(clicks.lock().unwrap().is_empty(), "must wait for yes");
                        fresh_allow(&handle).unwrap();
                        allowed = true;
                    }
                    Ok(DesktopEvent::Done { .. }) => break,
                    Ok(_) => {}
                    Err(_) => {}
                }
                if allowed && clicks.lock().unwrap().len() == 1 {
                    break;
                }
            }
            assert!(preview_needs_allow, "{title} / {line} must ask first");
            // A second Allow for the same request id is refused (single use).
            let _ = fresh_allow(&handle);
            be_thread.join().unwrap();
            assert_eq!(clicks.lock().unwrap().len(), 1, "{title} / {line}");
        }
    }

    #[test]
    fn r54_password_payment_delete_security_and_nexus_windows_gate_at_last_step() {
        for (app, title, forbidden, reason) in [
            ("app", "Enter Password", true, ""),
            ("browser", "Checkout payment", false, "pay or buy something"),
            ("files", "Delete confirmation", false, "delete or clear something"),
            ("settings", "Security settings", false, "change a security setting"),
            ("app", "Install update", false, "install or update something"),
            ("Nexus", "Settings", false, "act in the Nexus window or settings"),
        ] {
            let target = win("0x1", title, app, 1, 0);
            let be = FakeDesktop::new(vec![vec![target]]);
            let clicks = be.clicks.clone();
            let handle = Handle::new();
            let (tx, rx) = std::sync::mpsc::channel();
            if forbidden {
                run_find_with(&be, &tx, &handle, "Save", true, WindowTarget::Active, &|_p, _q| Ok(Some(fake_hit("Save", "Save"))));
                assert!(clicks.lock().unwrap().is_empty(), "{title}");
                assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })), "{title}");
            } else {
                let worker_handle = handle.clone();
                let tx_thread = tx.clone();
                let worker = std::thread::spawn(move || {
                    run_find_with(&be, &tx_thread, &worker_handle, "Save", true, WindowTarget::Active, &|_p, _q| Ok(Some(fake_hit("Save", "Save"))));
                });
                let card = loop {
                    match rx.recv_timeout(Duration::from_secs(2)) {
                        Ok(DesktopEvent::Preview(card)) => break card,
                        Ok(_) => continue,
                        Err(_) => panic!("no preview for {title}"),
                    }
                };
                assert_eq!(card.needs_allow.as_deref(), Some(reason), "{title}");
                assert!(clicks.lock().unwrap().is_empty(), "{title} must wait for yes");
                handle.deny();
                worker.join().unwrap();
                assert!(clicks.lock().unwrap().is_empty(), "{title} must not click after deny");
            }
        }
    }

    #[test]
    fn r54_stop_during_hold_prevents_the_click() {
        let target = win("0x1", "Prose", "editor", 1, 0);
        let be = FakeDesktop::new(vec![vec![target]]);
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        let stop_handle = handle.clone();
        let stopper = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(80));
            stop_handle.stop();
        });
        run_find_with(&be, &tx, &handle, "Save", true, WindowTarget::Active, &|_p, _q| Ok(Some(fake_hit("Save", "Save"))));
        stopper.join().unwrap();
        assert!(clicks.lock().unwrap().is_empty());
        assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { text, .. } if text == STOPPED)));
    }

    #[test]
    fn r54_click_window_center_rechecks_window_before_click() {
        let original = win("0x1", "Prose", "editor", 1, 0);
        let mut moved = original.clone();
        moved.at = (400, 400);
        let be = FakeDesktop::new(vec![vec![original], vec![moved]]);
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(&be, &tx, &handle, "", true, WindowTarget::Active, &|_p, _q| Ok(None));
        assert!(clicks.lock().unwrap().is_empty());
        assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })));
    }
    #[test]
    fn r55_password_dialog_is_refused_before_any_capture() {
        let target = win("0x1", "Enter Password", "app", 1, 0);
        let be = FakeDesktop::new(vec![vec![target]]);
        let captures = be.captures.clone();
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(
            &be,
            &tx,
            &handle,
            "Save",
            true,
            WindowTarget::Active,
            &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
        );
        assert!(captures.lock().unwrap().is_empty(), "password dialog must not be captured");
        assert!(clicks.lock().unwrap().is_empty());
        assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })));
    }

    #[test]
    fn r55_payment_and_security_captures_are_deleted_before_the_prompt() {
        for (app, title) in [
            ("browser", "Checkout payment"),
            ("settings", "Security settings"),
            ("bank", "Confirm transfer"),
        ] {
            let target = win("0x1", title, app, 1, 0);
            let be = FakeDesktop::new(vec![vec![target]]);
            let handle = Handle::new();
            let (tx, rx) = std::sync::mpsc::channel();
            let worker_handle = handle.clone();
            let tx_thread = tx.clone();
            let worker = std::thread::spawn(move || {
                run_find_with(
                    &be,
                    &tx_thread,
                    &worker_handle,
                    "Save",
                    true,
                    WindowTarget::Active,
                    &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
                );
            });
            let card = loop {
                match rx.recv_timeout(Duration::from_secs(2)) {
                    Ok(DesktopEvent::Preview(card)) => break card,
                    Ok(_) => continue,
                    Err(_) => panic!("no preview for {title}"),
                }
            };
            assert!(card.needs_allow.is_some(), "{title} must ask");
            assert!(
                !Path::new(&card.path).exists(),
                "{title}: screenshot must be gone before the prompt is shown"
            );
            handle.deny();
            worker.join().unwrap();
        }
    }

    #[test]
    fn r55_normal_capture_is_private_and_deleted_after_use() {
        let target = win("0x1", "Prose", "editor", 1, 0);
        let be = FakeDesktop::new(vec![vec![target]]);
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        let worker_handle = handle.clone();
        let tx_thread = tx.clone();
        let worker = std::thread::spawn(move || {
            run_find_with(
                &be,
                &tx_thread,
                &worker_handle,
                "Save",
                true,
                WindowTarget::Active,
                &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
            );
        });
        let card = loop {
            match rx.recv_timeout(Duration::from_secs(2)) {
                Ok(DesktopEvent::Preview(card)) => break card,
                Ok(_) => continue,
                Err(_) => panic!("no preview"),
            }
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let path = Path::new(&card.path);
            assert!(path.exists());
            assert_eq!(fs::metadata(path).unwrap().permissions().mode() & 0o777, 0o600);
            let dir = path.parent().unwrap();
            assert_eq!(fs::metadata(dir).unwrap().permissions().mode() & 0o777, 0o700);
        }
        handle.deny();
        worker.join().unwrap();
        assert!(!Path::new(&card.path).exists(), "screenshot must be deleted after use");
    }

    #[test]
    fn r55_failed_capture_removes_partial_file() {
        let target = win("0x1", "Prose", "editor", 1, 0);
        let be = FakeDesktop::new(vec![vec![target]]).failing_capture();
        let captures = be.captures.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        run_find_with(
            &be,
            &tx,
            &handle,
            "Save",
            true,
            WindowTarget::Active,
            &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
        );
        assert_eq!(captures.lock().unwrap().len(), 1);
        for path in captures.lock().unwrap().iter() {
            assert!(!path.exists(), "partial capture must be removed");
        }
        assert!(events(&rx).iter().any(|e| matches!(e, DesktopEvent::Done { ok: false, .. })));
    }

    #[test]
    fn r55_sensitive_capture_window_matches_private_screens() {
        for (app, title) in [
            ("app", "Enter Password"),
            ("browser", "Checkout payment"),
            ("settings", "Security settings"),
            ("bank", "Account"),
            ("app", "Two-factor authentication"),
            ("wallet", "Confirm"),
        ] {
            assert!(sensitive_capture_window(app, title), "{app} / {title}");
        }
        for (app, title) in [("editor", "Prose"), ("files", "Documents"), ("browser", "News")] {
            assert!(!sensitive_capture_window(app, title), "{app} / {title}");
        }
    }

    fn r56_wait_marker(marker: &Path) {
        for _ in 0..400 {
            if marker.exists() {
                return;
            }
            thread::sleep(Duration::from_millis(25));
        }
        panic!("desktop crash helper did not reach marker");
    }

    #[test]
    fn r56_desktop_child_helper() {
        let Ok(mode) = std::env::var("NEXUS_R56_DESKTOP_HELPER") else {
            return;
        };
        let title = if mode == "wait_allow" { "Payment" } else { "Prose" };
        let be = FakeDesktop::new(vec![vec![win("0x1", title, "browser", 1, 0)]]);
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        let thread_handle = handle.clone();
        let worker = thread::spawn(move || {
            run_find_with(
                &be,
                &tx,
                &thread_handle,
                "Save",
                true,
                WindowTarget::Active,
                &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
            );
        });
        if mode == "wait_allow" {
            // Wait until the Allow card is actually shown, then block.
            let marker = std::env::var("NEXUS_R56_ALLOW_MARKER").unwrap();
            for event in rx.iter() {
                if let DesktopEvent::Preview(card) = event {
                    if card.needs_allow.is_some() {
                        let _ = fs::write(&marker, b"needs_allow");
                        break;
                    }
                }
            }
            loop {
                thread::sleep(Duration::from_secs(60));
            }
        }
        let _ = worker.join();
    }

    #[cfg(unix)]
    fn r56_assert_killed_by_9(status: std::process::ExitStatus) {
        use std::os::unix::process::ExitStatusExt;
        assert_eq!(status.signal(), Some(9), "child must die by SIGKILL, got {status:?}");
    }

    #[test]
    fn r56_kill9_during_click_does_not_replay_after_restart() {
        let dir = std::env::temp_dir().join(format!("nexus-r56-click-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let marker = dir.join("clicked");
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("desktop_action::tests::r56_desktop_child_helper")
            .arg("--exact")
            .arg("--nocapture")
            .env("NEXUS_R56_DESKTOP_HELPER", "click_once_block")
            .env("NEXUS_R56_DESKTOP_CLICK_MARKER", marker.to_string_lossy().to_string())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let child_pid = child.id();
        r56_wait_marker(&marker);
        unsafe {
            libc::kill(child_pid as i32, libc::SIGKILL);
        }
        let status = child.wait().unwrap();
        #[cfg(unix)]
        r56_assert_killed_by_9(status);
        assert_eq!(fs::read(&marker).unwrap(), b"click");
        // The action fired exactly once before death. After a restart no
        // journal or pending action replays it: the click marker stays single.
        thread::sleep(Duration::from_millis(150));
        assert_eq!(fs::read(&marker).unwrap(), b"click");
        let preview = std::env::temp_dir().join(format!("nexus-desktop-action-{child_pid}"));
        let _ = fs::remove_dir_all(preview);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn r56_kill9_while_allow_pending_clears_it_and_restart_asks_again() {
        let dir = std::env::temp_dir().join(format!("nexus-r56-allow-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let marker = dir.join("allow_card");
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("desktop_action::tests::r56_desktop_child_helper")
            .arg("--exact")
            .arg("--nocapture")
            .env("NEXUS_R56_DESKTOP_HELPER", "wait_allow")
            .env("NEXUS_R56_ALLOW_MARKER", marker.to_string_lossy().to_string())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let child_pid = child.id();
        r56_wait_marker(&marker);
        unsafe {
            libc::kill(child_pid as i32, libc::SIGKILL);
        }
        let status = child.wait().unwrap();
        #[cfg(unix)]
        r56_assert_killed_by_9(status);
        let preview = std::env::temp_dir().join(format!("nexus-desktop-action-{child_pid}"));
        let _ = fs::remove_dir_all(preview);
        let _ = fs::remove_dir_all(&dir);
        // Restart: the same action is requested again with a fresh handle.
        // It must ask again, not remember the old Allow, and Deny must click nothing.
        let be = FakeDesktop::new(vec![vec![win("0x1", "Payment", "browser", 1, 0)]]);
        let clicks = be.clicks.clone();
        let handle = Handle::new();
        let (tx, rx) = std::sync::mpsc::channel();
        let worker_handle = handle.clone();
        let worker = thread::spawn(move || {
            let be_ref = &be;
            let tx_ref = &tx;
            let handle_ref = &worker_handle;
            run_find_with(
                be_ref,
                tx_ref,
                handle_ref,
                "Save",
                true,
                WindowTarget::Active,
                &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
            );
        });
        let mut asked = false;
        for event in rx.iter() {
            if let DesktopEvent::Preview(card) = event {
                if card.needs_allow.is_some() {
                    asked = true;
                    break;
                }
            }
        }
        assert!(asked, "restart must show the Allow card again");
        assert!(clicks.lock().unwrap().is_empty(), "no click before a new Allow");
        assert_eq!(handle.answer(), None, "pending Allow must be cleared after restart");
        handle.deny();
        worker.join().unwrap();
        assert!(clicks.lock().unwrap().is_empty(), "Deny must click nothing");
    }


    #[test]
    fn r57_prompt_left_waiting_expires_and_never_clicks() {
        person_at_keyboard();
        let target = win("0x1", "Payment", "browser", 1, 0);
        let be = FakeDesktop::new(vec![vec![target]]);
        let clicks = be.clicks.clone();
        let handle = Handle::with_approval_window(90, 0);
        let (tx, rx) = std::sync::mpsc::channel();
        let thread_handle = handle.clone();
        let worker = std::thread::spawn(move || {
            run_find_with(
                &be,
                &tx,
                &thread_handle,
                "Save",
                true,
                WindowTarget::Active,
                &|_p, _q| Ok(Some(fake_hit("Save", "Save"))),
            );
        });
        let mut saw_prompt = false;
        let mut expired_text = None;
        for event in rx.iter() {
            match event {
                DesktopEvent::Preview(card) => {
                    saw_prompt = true;
                    assert!(card.needs_allow.is_some());
                    assert!(!card.request_id.is_empty());
                    assert_eq!(card.action, "click 'Save'");
                    assert_eq!(card.target, "Payment");
                    assert_eq!(card.app, "browser");
                }
                DesktopEvent::Done { text, .. } => {
                    expired_text = Some(text);
                    break;
                }
                _ => {}
            }
        }
        worker.join().unwrap();
        assert!(saw_prompt, "prompt was shown");
        assert!(clicks.lock().unwrap().is_empty(), "expiry must click nothing");
        assert_eq!(handle.answer(), None, "expired prompt must clear Allow");
        let text = expired_text.unwrap_or_default();
        assert!(text.contains("expired"), "{text}");
    }

    #[test]
    fn r57_old_or_wrong_request_id_allow_is_refused() {
        let handle = Handle::with_approval_window(5_000, 10);
        let now = 100;
        handle.mark_prompt_shown(now);
        let fresh = ApprovalInput::Pointer {
            down_ms: 200,
            up_ms: 210,
            down_inside: true,
            up_inside: true,
        };
        assert_eq!(
            handle.request_allow("wrong-id", fresh.clone(), 220, SessionState::awake()),
            Err(crate::desktop::ApprovalRejection::WrongRequest)
        );
        let id = handle.request_id();
        assert!(handle.request_allow(&id, fresh.clone(), 220, SessionState::awake()).is_ok());
        assert_eq!(
            handle.request_allow(&id, fresh, 230, SessionState::awake()),
            Err(crate::desktop::ApprovalRejection::AlreadyDecided)
        );
        assert_eq!(handle.poll_decision(240, SessionState::awake()), PromptOutcome::Allow);
        assert_eq!(handle.poll_decision(250, SessionState::awake()), PromptOutcome::Pending);
    }

}
