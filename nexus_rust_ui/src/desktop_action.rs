//! Desktop actions on the real screen: the previous window is read with grim
//! and tesseract, and the pointer and wheel are driven through `/dev/uinput`,
//! the same input device `tool/ui_driver.py` uses on this PC. Hyprland's
//! `hyprctl` moves the cursor and reports window rectangles.
//!
//! Every action runs off the UI thread and reports through a channel. A
//! [`Handle`] carries Stop (`cancel`) and the Allow / Deny decision, so Stop
//! works at every stage: while OCR runs, while the highlight shows, while the
//! Allow card waits, and between wheel ticks.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command as Proc, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::command_router::{self, Verdict};

const UINPUT: &str = "/dev/uinput";
const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_REL: u16 = 0x02;
const BTN_LEFT: u16 = 0x110;
const REL_X: u16 = 0x00;
const REL_Y: u16 = 0x01;
const REL_WHEEL: u16 = 0x08;
const UI_SET_EVBIT: u64 = 0x4004_5564;
const UI_SET_KEYBIT: u64 = 0x4004_5565;
const UI_SET_RELBIT: u64 = 0x4004_5566;
const UI_DEV_CREATE: u64 = 0x5501;
const UI_DEV_DESTROY: u64 = 0x5502;
const UI_DEV_SETUP: u64 = 0x405C_5503;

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

    fn stopped(&self) -> bool {
        self.cancel.load(Ordering::SeqCst)
    }

    fn answer(&self) -> Option<Decision> {
        *self.decision.lock().unwrap()
    }
}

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
            let win = target_window()?;
            ensure_on_screen(&win)?;
            let (x, y) = uncovered_point(&win)?;
            if handle.stopped() {
                return Err(STOPPED.to_string());
            }
            move_cursor(x, y);
            thread::sleep(Duration::from_millis(250));
            let dir = if down { -1 } else { 1 };
            scroll_wheel(dir, command_router::SCROLL_TICKS, &handle)?;
            Ok(if down {
                format!("Scrolled down in {}.", window_name(&win))
            } else {
                format!("Scrolled up in {}.", window_name(&win))
            })
        })();
        match res {
            Ok(text) => {
                let _ = tx.send(DesktopEvent::Done { text, ok: true, keep_card: false });
            }
            Err(text) => {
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
        let (text, ok) = match launch_app(&app) {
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

const STOPPED: &str = "Stopped.";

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
    let win = match target_window() {
        Ok(win) => win,
        Err(error) => return fail(error),
    };
    let target = window_name(&win);
    if let Err(error) = ensure_on_screen(&win) {
        return fail(error);
    }
    let path = preview_path();
    let dims = match capture(&win, &path) {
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
    if covered_by_nexus(px, py) {
        let _ = fs::remove_file(&path);
        return fail("Nexus covers that control. Move this window aside and try again.".to_string());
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
        return;
    }
    if !click {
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
    match click_at(px, py, handle) {
        Ok(()) => {
            let _ = fs::remove_file(&path);
            let _ = tx.send(DesktopEvent::Done {
                text: format!("Clicked '{matched}' in {target}."),
                ok: true,
                keep_card: false,
            });
        }
        Err(error) => {
            let _ = fs::remove_file(&path);
            let ok = error == STOPPED;
            let _ = tx.send(DesktopEvent::Done { text: error, ok, keep_card: false });
        }
    }
}

// --------------------------------------------------------------------------
// Hyprland windows
// --------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Win {
    pid: i32,
    class: String,
    title: String,
    at: (i32, i32),
    size: (i32, i32),
    workspace: String,
    focus: i64,
}

fn window_name(win: &Win) -> String {
    if win.title.trim().is_empty() {
        win.class.clone()
    } else {
        win.title.clone()
    }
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
            Win {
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
                workspace: item
                    .get("workspace")
                    .and_then(|w| {
                        w.get("name")
                            .and_then(|v| v.as_str())
                            .or_else(|| w.get("address").and_then(|v| v.as_str()))
                    })
                    .unwrap_or("")
                    .to_string(),
                focus: item
                    .get("focusHistoryID")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(i64::MAX),
            }
        })
        .collect()
}

/// The window the user was in before Nexus: the most recently focused window
/// that belongs to another process.
fn target_window() -> Result<Win, String> {
    let me = std::process::id() as i32;
    let mut list: Vec<Win> = clients()
        .into_iter()
        .filter(|w| w.pid > 0 && w.pid != me && w.size.0 > 0 && w.size.1 > 0)
        .collect();
    list.sort_by_key(|w| w.focus);
    list.into_iter()
        .next()
        .ok_or_else(|| "I found no other open window to act on.".to_string())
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

fn ensure_on_screen(win: &Win) -> Result<(), String> {
    let active = active_workspace_name()?;
    if win.workspace != active {
        return Err(format!(
            "'{}' is on another workspace. Show that window first.",
            window_name(win)
        ));
    }
    Ok(())
}

fn own_rect() -> Option<(i32, i32, i32, i32)> {
    let me = std::process::id() as i32;
    clients()
        .into_iter()
        .find(|w| w.pid == me)
        .map(|w| (w.at.0, w.at.1, w.size.0, w.size.1))
}

fn covered_by_nexus(x: i32, y: i32) -> bool {
    own_rect()
        .map(|(rx, ry, rw, rh)| x >= rx && x < rx + rw && y >= ry && y < ry + rh)
        .unwrap_or(false)
}

/// A point inside the window that Nexus does not cover, for scrolling.
fn uncovered_point(win: &Win) -> Result<(i32, i32), String> {
    for (fx, fy) in [(0.5, 0.5), (0.25, 0.5), (0.75, 0.5), (0.5, 0.25), (0.5, 0.75)] {
        let x = win.at.0 + (win.size.0 as f32 * fx) as i32;
        let y = win.at.1 + (win.size.1 as f32 * fy) as i32;
        if !covered_by_nexus(x, y) {
            return Ok((x, y));
        }
    }
    Err("Nexus covers that window. Move this window aside and try again.".to_string())
}

// --------------------------------------------------------------------------
// capture + OCR (same sparse mode and word-run matching as tool/ui_driver.py)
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

fn capture(win: &Win, path: &Path) -> Result<(u32, u32), String> {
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

fn norm_text(text: &str) -> String {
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
// pointer + wheel through /dev/uinput
// --------------------------------------------------------------------------

#[repr(C)]
struct UinputSetup {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
    name: [u8; 80],
    ff_effects_max: u32,
}

#[repr(C)]
struct TimeVal {
    tv_sec: libc::time_t,
    tv_usec: libc::suseconds_t,
}

#[repr(C)]
struct InputEvent {
    time: TimeVal,
    kind: u16,
    code: u16,
    value: i32,
}

struct MouseDev {
    file: fs::File,
}

impl MouseDev {
    fn open() -> Result<Self, String> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(UINPUT)
            .map_err(|e| format!("No input device ({e})."))?;
        let fd = file.as_raw_fd();
        unsafe {
            for (req, val) in [
                (UI_SET_EVBIT, EV_KEY as i32),
                (UI_SET_EVBIT, EV_REL as i32),
                (UI_SET_KEYBIT, BTN_LEFT as i32),
                (UI_SET_RELBIT, REL_X as i32),
                (UI_SET_RELBIT, REL_Y as i32),
                (UI_SET_RELBIT, REL_WHEEL as i32),
            ] {
                if libc::ioctl(fd, req as libc::c_ulong, val) < 0 {
                    return Err("Could not set up the virtual pointer.".to_string());
                }
            }
            let mut setup = UinputSetup {
                bustype: 0x03,
                vendor: 0x1,
                product: 0x1,
                version: 1,
                name: [0; 80],
                ff_effects_max: 0,
            };
            let name = b"nexus-desktop-action";
            setup.name[..name.len()].copy_from_slice(name);
            if libc::ioctl(fd, UI_DEV_SETUP as libc::c_ulong, &setup as *const UinputSetup) < 0 {
                return Err("Could not set up the virtual pointer.".to_string());
            }
            if libc::ioctl(fd, UI_DEV_CREATE as libc::c_ulong) < 0 {
                return Err("Could not create the virtual pointer.".to_string());
            }
        }
        thread::sleep(Duration::from_millis(900));
        Ok(Self { file })
    }

    fn emit(&mut self, kind: u16, code: u16, value: i32) {
        let event = InputEvent {
            time: TimeVal {
                tv_sec: 0,
                tv_usec: 0,
            },
            kind,
            code,
            value,
        };
        let bytes = unsafe {
            std::slice::from_raw_parts(
                &event as *const InputEvent as *const u8,
                std::mem::size_of::<InputEvent>(),
            )
        };
        let _ = self.file.write_all(bytes);
    }

    fn sync(&mut self) {
        self.emit(EV_SYN, 0, 0);
    }

    fn click(&mut self) {
        self.emit(EV_KEY, BTN_LEFT, 1);
        self.sync();
        thread::sleep(Duration::from_millis(110));
        self.emit(EV_KEY, BTN_LEFT, 0);
        self.sync();
    }

    fn wheel(&mut self, dir: i32) {
        self.emit(EV_REL, REL_WHEEL, dir);
        self.sync();
    }
}

impl Drop for MouseDev {
    fn drop(&mut self) {
        thread::sleep(Duration::from_millis(150));
        unsafe {
            libc::ioctl(self.file.as_raw_fd(), UI_DEV_DESTROY as libc::c_ulong);
        }
    }
}

fn move_cursor(x: i32, y: i32) {
    let _ = Proc::new("hyprctl")
        .args([
            "dispatch",
            &format!("hl.dsp.cursor.move({{x={x}, y={y}}})"),
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn click_at(x: i32, y: i32, handle: &Handle) -> Result<(), String> {
    let mut dev = MouseDev::open()?;
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    move_cursor(x, y);
    thread::sleep(Duration::from_millis(250));
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    dev.click();
    Ok(())
}

fn scroll_wheel(dir: i32, ticks: i32, handle: &Handle) -> Result<(), String> {
    let mut dev = MouseDev::open()?;
    for _ in 0..ticks {
        if handle.stopped() {
            return Err(STOPPED.to_string());
        }
        dev.wheel(dir);
        thread::sleep(Duration::from_millis(70));
    }
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    Ok(())
}

// --------------------------------------------------------------------------
// open an app by name (desktop entries, then PATH)
// --------------------------------------------------------------------------

fn launch_app(query: &str) -> Result<String, String> {
    let query = query.trim();
    if query.is_empty() {
        return Err("Name an app to open.".to_string());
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
