//! Pointer input through Hyprland's `zwlr_virtual_pointer_manager_v1`.
//!
//! A click or a burst of wheel notches is sent to a point `(x, y)` without
//! leaving the user's pointer there. Hyprland has one compositor cursor, so
//! the batch saves its current position, warps to the target, sends the click
//! or wheel events, and warps back, all in one Wayland flush. The compositor
//! handles the whole batch before the next frame, so the real cursor is never
//! seen at the target and never ends up moved. The user's physical mouse,
//! touchpad and wheel devices are not touched.

use std::process::Command;
use std::sync::OnceLock;
use std::time::Instant;

use wayland_client::protocol::{wl_pointer, wl_registry, wl_seat};
use wayland_client::{delegate_noop, Connection, Dispatch, QueueHandle};
use wayland_protocols_wlr::virtual_pointer::v1::client::zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1;
use wayland_protocols_wlr::virtual_pointer::v1::client::zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1;

use crate::desktop::{Handle, STOPPED};

/// Fraction scale used for absolute motion, so fractional monitor scales still
/// land on the wanted logical pixel.
const EXTENT: u32 = 100_000;

struct State {
    seat: Option<wl_seat::WlSeat>,
    manager: Option<ZwlrVirtualPointerManagerV1>,
}

impl Dispatch<wl_registry::WlRegistry, ()> for State {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::Global {
            name, interface, ..
        } = event
        {
            match interface.as_str() {
                "wl_seat" => {
                    state.seat = Some(registry.bind::<wl_seat::WlSeat, _, _>(name, 1, qh, ()));
                }
                "zwlr_virtual_pointer_manager_v1" => {
                    state.manager = Some(registry.bind::<ZwlrVirtualPointerManagerV1, _, _>(
                        name, 2, qh, (),
                    ));
                }
                _ => {}
            }
        }
    }
}

delegate_noop!(State: ignore wl_seat::WlSeat);
delegate_noop!(State: ignore ZwlrVirtualPointerManagerV1);
delegate_noop!(State: ignore ZwlrVirtualPointerV1);

struct Layout {
    min_x: f64,
    min_y: f64,
    w: f64,
    h: f64,
}

struct Vp {
    conn: Connection,
    queue: wayland_client::EventQueue<State>,
    state: State,
    pointer: ZwlrVirtualPointerV1,
    layout: Layout,
}

impl Vp {
    fn open() -> Result<Self, String> {
        let layout = layout()?;
        let conn = Connection::connect_to_env().map_err(|_| "No Wayland link.".to_string())?;
        let mut queue = conn.new_event_queue();
        let qh = queue.handle();
        conn.display().get_registry(&qh, ());
        let mut state = State {
            seat: None,
            manager: None,
        };
        queue
            .roundtrip(&mut state)
            .map_err(|_| "No compositor reply.".to_string())?;
        let manager = state
            .manager
            .as_ref()
            .ok_or_else(|| "No virtual pointer in this compositor.".to_string())?;
        let seat = state
            .seat
            .as_ref()
            .ok_or_else(|| "No seat in this compositor.".to_string())?;
        let pointer = manager.create_virtual_pointer(Some(seat), &qh, ());
        queue
            .roundtrip(&mut state)
            .map_err(|_| "No virtual pointer reply.".to_string())?;
        Ok(Self {
            conn,
            queue,
            state,
            pointer,
            layout,
        })
    }

    // Hyprland floors the mapped position. Ceil the fixed-point fraction so an
    // integer pixel maps back to exactly the same pixel, including the saved
    // position restored at the end of a batch.
    fn fx(&self, x: f64) -> u32 {
        let f = ((x - self.layout.min_x) / self.layout.w.max(1.0)).clamp(0.0, 1.0);
        (f * EXTENT as f64).ceil() as u32
    }

    fn fy(&self, y: f64) -> u32 {
        let f = ((y - self.layout.min_y) / self.layout.h.max(1.0)).clamp(0.0, 1.0);
        (f * EXTENT as f64).ceil() as u32
    }

    fn warp(&self, t: u32, x: f64, y: f64) {
        self.pointer
            .motion_absolute(t, self.fx(x), self.fy(y), EXTENT, EXTENT);
        self.pointer.frame();
    }

    fn finish(&mut self) -> Result<(), String> {
        self.queue
            .roundtrip(&mut self.state)
            .map_err(|_| "The compositor did not take the input.".to_string())?;
        let _ = self.conn.flush();
        Ok(())
    }
}

/// Click the left button at logical screen point `(x, y)`, putting the real
/// pointer back where it was in the same batch.
pub fn click_at(x: i32, y: i32, handle: &Handle) -> Result<(), String> {
    let original = cursor_pos()?;
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    let mut vp = Vp::open()?;
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    let _quiet = QuietFocus::new();
    let t = now_ms();
    vp.warp(t, x as f64, y as f64);
    vp.pointer.button(t, 272, wl_pointer::ButtonState::Pressed);
    vp.pointer.frame();
    vp.pointer.button(t + 1, 272, wl_pointer::ButtonState::Released);
    vp.pointer.frame();
    vp.warp(t + 2, original.0, original.1);
    vp.finish()
}

/// Send `ticks` wheel notches at `(x, y)` (positive scrolls down, negative
/// scrolls up), putting the real pointer back where it was in the same batch.
pub fn scroll_at(x: i32, y: i32, ticks: i32, handle: &Handle) -> Result<(), String> {
    let original = cursor_pos()?;
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    let mut vp = Vp::open()?;
    if handle.stopped() {
        return Err(STOPPED.to_string());
    }
    let _quiet = QuietFocus::new();
    let n = ticks.abs().clamp(1, 20);
    let (value, discrete) = if ticks >= 0 {
        (15.0, 1)
    } else {
        (-15.0, -1)
    };
    let t = now_ms();
    vp.warp(t, x as f64, y as f64);
    for i in 0..n {
        let ti = t + i as u32;
        vp.pointer.axis_source(wl_pointer::AxisSource::Wheel);
        vp.pointer.axis_discrete(
            ti,
            wl_pointer::Axis::VerticalScroll,
            value,
            discrete,
        );
        vp.pointer.frame();
    }
    vp.warp(t + n as u32 + 1, original.0, original.1);
    vp.finish()
}

/// Hyprland refocuses the window under the pointer on motion and on click.
/// With `input:follow_mouse = 3` pointer focus still reaches the target, but
/// keyboard focus stays on the window the user was in. Set it for the one
/// instant of the pointer batch, then put the user's value back.
struct QuietFocus {
    original: i64,
}

impl QuietFocus {
    fn new() -> Self {
        let original = get_follow_mouse().unwrap_or(1);
        let _ = Command::new("hyprctl")
            .args(["eval", "hl.config({ input = { follow_mouse = 3 } })"])
            .output();
        Self { original }
    }
}

impl Drop for QuietFocus {
    fn drop(&mut self) {
        let code = format!(
            "hl.config({{ input = {{ follow_mouse = {} }} }})",
            self.original
        );
        let _ = Command::new("hyprctl").args(["eval", &code]).output();
    }
}

fn get_follow_mouse() -> Option<i64> {
    let output = Command::new("hyprctl")
        .args(["getoption", "input:follow_mouse", "-j"])
        .output()
        .ok()?;
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).ok()?;
    value.get("int")?.as_i64()
}

fn now_ms() -> u32 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u32
}

fn cursor_pos() -> Result<(f64, f64), String> {
    let output = Command::new("hyprctl")
        .args(["cursorpos"])
        .output()
        .map_err(|_| "Could not read the pointer position.".to_string())?;
    let text = String::from_utf8_lossy(&output.stdout);
    let (x, y) = text
        .trim()
        .split_once(',')
        .ok_or_else(|| "Could not read the pointer position.".to_string())?;
    let x = x
        .trim()
        .parse::<f64>()
        .map_err(|_| "Could not read the pointer position.".to_string())?;
    let y = y
        .trim()
        .parse::<f64>()
        .map_err(|_| "Could not read the pointer position.".to_string())?;
    Ok((x, y))
}

/// Logical bounds of the whole monitor layout, the frame Hyprland maps
/// absolute pointer motion onto.
fn layout() -> Result<Layout, String> {
    let output = Command::new("hyprctl")
        .args(["monitors", "-j"])
        .output()
        .map_err(|_| "No compositor reply.".to_string())?;
    let value: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|_| "No compositor reply.".to_string())?;
    let list = value
        .as_array()
        .ok_or_else(|| "No compositor reply.".to_string())?;
    let mut min_x = f64::MAX;
    let mut min_y = f64::MAX;
    let mut max_x = f64::MIN;
    let mut max_y = f64::MIN;
    for m in list {
        let num = |key: &str, default: f64| m.get(key).and_then(|v| v.as_f64()).unwrap_or(default);
        let scale = num("scale", 1.0).max(0.1);
        let x = num("x", 0.0);
        let y = num("y", 0.0);
        let w = num("width", 0.0) / scale;
        let h = num("height", 0.0) / scale;
        if w <= 0.0 || h <= 0.0 {
            continue;
        }
        min_x = min_x.min(x);
        min_y = min_y.min(y);
        max_x = max_x.max(x + w);
        max_y = max_y.max(y + h);
    }
    if min_x == f64::MAX {
        return Err("No monitor to act on.".to_string());
    }
    Ok(Layout {
        min_x,
        min_y,
        w: (max_x - min_x).max(1.0),
        h: (max_y - min_y).max(1.0),
    })
}
