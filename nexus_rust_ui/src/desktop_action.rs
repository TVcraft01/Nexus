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
    self, norm_text, DesktopBackend, PointerBackend, WindowInfo,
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

pub fn start_scroll(tx: Sender<DesktopEvent>, handle: Arc<Handle>, down: bool) {
    thread::spawn(move || {
        let res = (|| -> Result<String, String> {
            let be = desktop::backend();
            let win = be.target_window()?;
            be.ensure_on_screen(&win)?;
            let (x, y) = uncovered_point(be, &win)?;
            if !travel_to(be.pointer(), x, y, &handle) {
                return Err(STOPPED.to_string());
            }
            let ticks = if down {
                command_router::SCROLL_TICKS
            } else {
                -command_router::SCROLL_TICKS
            };
            be.pointer().scroll_at(x, y, ticks, &handle)?;
            Ok(if down {
                format!("Scrolled down in {}.", win.label())
            } else {
                format!("Scrolled up in {}.", win.label())
            })
        })();
        match res {
            Ok(text) => {
                desktop::backend().pointer().hide_pointer_later(1200);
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

pub fn start_find(tx: Sender<DesktopEvent>, handle: Arc<Handle>, query: String, click: bool) {
    thread::spawn(move || run_find(&tx, &handle, &query, click));
}

// --------------------------------------------------------------------------
// find + OCR + safety on the matched label
// --------------------------------------------------------------------------

fn run_find(tx: &Sender<DesktopEvent>, handle: &Arc<Handle>, query: &str, click: bool) {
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
    let win = match be.target_window() {
        Ok(win) => win,
        Err(error) => return fail(error),
    };
    let target = win.label();
    if let Err(error) = be.ensure_on_screen(&win) {
        return fail(error);
    }
    let path = preview_path();
    let dims = match be.capture(&win, &path) {
        Ok(dims) => dims,
        Err(error) => return fail(error),
    };
    let hit = match ocr_hit(&path, query) {
        Ok(Some(hit)) => hit,
        Ok(None) => {
            let _ = fs::remove_file(&path);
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
    if be.covered_by_nexus(px, py) {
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
        be.pointer().hide_pointer_later(1200);
        let _ = tx.send(DesktopEvent::Done {
            text: format!("Found '{matched}' in {target}. Highlighted."),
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
            be.pointer().hide_pointer_later(1200);
            let _ = tx.send(DesktopEvent::Done {
                text: format!("Clicked '{matched}' in {target}."),
                ok: true,
                keep_card: false,
            });
        }
        Err(error) => {
            let _ = fs::remove_file(&path);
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
        if !be.covered_by_nexus(x, y) {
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
