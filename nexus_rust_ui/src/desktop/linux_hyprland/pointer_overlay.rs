//! Nexus's own pointer: a small cyan arrow drawn on a transparent layer-shell
//! surface above every window. It is separate from the system cursor; the user
//! keeps their own pointer while Nexus points and acts.
//!
//! The overlay thread owns a Wayland connection and a `zwlr_layer_surface_v1`
//! surface on the overlay layer with an empty input region, so clicks and
//! hover pass straight through to the windows below. The arrow is the only
//! thing drawn, and it moves by updating the surface margins.

use std::fs::File;
use std::io::Write;
use std::os::fd::{AsFd, FromRawFd};
use std::process::Command;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use wayland_client::protocol::{
    wl_buffer, wl_compositor, wl_region, wl_registry, wl_shm, wl_shm_pool, wl_surface,
};
use wayland_client::{delegate_noop, Connection, Dispatch, QueueHandle};
use wayland_protocols_wlr::layer_shell::v1::client::{
    zwlr_layer_shell_v1::{self, ZwlrLayerShellV1},
    zwlr_layer_surface_v1::{self, ZwlrLayerSurfaceV1},
};

/// Logical size of the arrow surface.
const ARROW_W: u32 = 28;
const ARROW_H: u32 = 34;
/// Buffer scale: the arrow is drawn at twice the logical size for sharp edges.
const SCALE: i32 = 2;
/// Hot spot (the arrow tip) inside the logical surface.
const TIP: (f32, f32) = (2.0, 1.0);
/// Arrow outline in logical pixels, tip first.
const SHAPE: &[(f32, f32)] = &[
    (2.0, 1.0),
    (2.0, 27.5),
    (9.0, 21.0),
    (13.8, 31.5),
    (19.2, 29.0),
    (14.4, 18.8),
    (24.0, 18.8),
];
const CYAN: (u8, u8, u8) = (0x4f, 0xd6, 0xe0);
const DARK: (u8, u8, u8) = (0x06, 0x2a, 0x2e);

enum Cmd {
    Show {
        x: f32,
        y: f32,
        done: Option<Sender<()>>,
    },
    HideLater {
        ms: u64,
    },
}

static TX: OnceLock<Mutex<Option<Sender<Cmd>>>> = OnceLock::new();

/// Ask Nexus's pointer to travel to (x, y) in logical screen coordinates.
/// Returns a receiver that fires when the arrow reaches the target, or `None`
/// when the overlay could not start (the action still goes on).
pub fn move_to(x: i32, y: i32) -> Option<Receiver<()>> {
    let tx = sender()?;
    let (done_tx, done_rx) = mpsc::channel();
    tx.send(Cmd::Show {
        x: x as f32,
        y: y as f32,
        done: Some(done_tx),
    })
    .ok()?;
    Some(done_rx)
}

/// Hide Nexus's pointer now, or after `ms` milliseconds. A new `move_to`
/// cancels a pending hide.
pub fn hide_later(ms: u64) {
    if let Some(tx) = sender_quiet() {
        let _ = tx.send(Cmd::HideLater { ms });
    }
}

fn sender() -> Option<Sender<Cmd>> {
    let lock = TX.get_or_init(|| Mutex::new(None));
    let mut guard = lock.lock().unwrap();
    if guard.is_none() {
        let (tx, rx) = mpsc::channel();
        let spawned = thread::Builder::new()
            .name("nexus-pointer".to_string())
            .spawn(move || {
                if let Err(error) = run(rx) {
                    eprintln!("NEXUS pointer overlay: {error}");
                }
            });
        match spawned {
            Ok(_) => *guard = Some(tx),
            Err(_) => return None,
        }
    }
    guard.clone()
}

fn sender_quiet() -> Option<Sender<Cmd>> {
    TX.get().and_then(|lock| lock.lock().ok()?.clone())
}

struct State {
    compositor: Option<wl_compositor::WlCompositor>,
    shm: Option<wl_shm::WlShm>,
    shell: Option<ZwlrLayerShellV1>,
    configure_serial: Option<u32>,
    closed: bool,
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
                "wl_compositor" => {
                    state.compositor = Some(registry.bind::<wl_compositor::WlCompositor, _, _>(
                        name, 4, qh, (),
                    ));
                }
                "wl_shm" => {
                    state.shm = Some(registry.bind::<wl_shm::WlShm, _, _>(name, 1, qh, ()));
                }
                "zwlr_layer_shell_v1" => {
                    state.shell = Some(registry.bind::<ZwlrLayerShellV1, _, _>(
                        name, 4, qh, (),
                    ));
                }
                _ => {}
            }
        }
    }
}

impl Dispatch<ZwlrLayerSurfaceV1, ()> for State {
    fn event(
        state: &mut Self,
        _: &ZwlrLayerSurfaceV1,
        event: zwlr_layer_surface_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            zwlr_layer_surface_v1::Event::Configure { serial, .. } => {
                state.configure_serial = Some(serial);
            }
            zwlr_layer_surface_v1::Event::Closed => state.closed = true,
            _ => {}
        }
    }
}

delegate_noop!(State: ignore wl_compositor::WlCompositor);
delegate_noop!(State: ignore wl_surface::WlSurface);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_shm_pool::WlShmPool);
delegate_noop!(State: ignore wl_buffer::WlBuffer);
delegate_noop!(State: ignore wl_region::WlRegion);
delegate_noop!(State: ignore ZwlrLayerShellV1);

struct Anim {
    from: (f32, f32),
    to: (f32, f32),
    start: Instant,
    dur: Duration,
    done: Option<Sender<()>>,
}

fn run(rx: Receiver<Cmd>) -> Result<(), String> {
    let conn = Connection::connect_to_env().map_err(|e| format!("no display ({e})"))?;
    let mut queue = conn.new_event_queue();
    let qh = queue.handle();
    conn.display().get_registry(&qh, ());
    let mut state = State {
        compositor: None,
        shm: None,
        shell: None,
        configure_serial: None,
        closed: false,
    };
    queue
        .roundtrip(&mut state)
        .map_err(|e| format!("no globals ({e})"))?;
    let compositor = state
        .compositor
        .clone()
        .ok_or_else(|| "no compositor".to_string())?;
    let shm = state.shm.clone().ok_or_else(|| "no shm".to_string())?;
    let shell = state
        .shell
        .clone()
        .ok_or_else(|| "no layer shell".to_string())?;

    let surface = compositor.create_surface(&qh, ());
    let region = compositor.create_region(&qh, ());
    surface.set_input_region(Some(&region));
    surface.set_buffer_scale(SCALE);
    let layer = shell.get_layer_surface(
        &surface,
        None,
        zwlr_layer_shell_v1::Layer::Overlay,
        "nexus-pointer".to_string(),
        &qh,
        (),
    );
    layer.set_anchor(
        zwlr_layer_surface_v1::Anchor::Top | zwlr_layer_surface_v1::Anchor::Left,
    );
    layer.set_size(ARROW_W, ARROW_H);
    layer.set_exclusive_zone(-1);
    layer.set_keyboard_interactivity(zwlr_layer_surface_v1::KeyboardInteractivity::None);
    surface.commit();
    for _ in 0..16 {
        queue
            .roundtrip(&mut state)
            .map_err(|e| format!("no configure ({e})"))?;
        if state.configure_serial.is_some() || state.closed {
            break;
        }
    }
    if state.closed {
        return Ok(());
    }
    let serial = state
        .configure_serial
        .ok_or_else(|| "no configure".to_string())?;
    layer.ack_configure(serial);

    let (buf_w, buf_h) = (ARROW_W as i32 * SCALE, ARROW_H as i32 * SCALE);
    let pixels = draw_arrow(buf_w, buf_h);
    let fd = unsafe { libc::memfd_create(c"nexus-pointer".as_ptr(), libc::MFD_CLOEXEC) };
    if fd < 0 {
        return Err("no shared memory".to_string());
    }
    let mut file = unsafe { File::from_raw_fd(fd) };
    file.write_all(&pixels)
        .map_err(|e| format!("no shared memory ({e})"))?;
    let pool = shm.create_pool(file.as_fd(), pixels.len() as i32, &qh, ());
    let buffer = pool.create_buffer(
        0,
        buf_w,
        buf_h,
        buf_w * 4,
        wl_shm::Format::Argb8888,
        &qh,
        (),
    );
    let _keep = (&file, &pool);

    let (mut x, mut y) = home_position();
    let mut attached = false;
    let mut visible = false;
    let mut anim: Option<Anim> = None;
    let mut hide_at: Option<Instant> = None;

    let place = |px: f32, py: f32| {
        let left = (px - TIP.0).round() as i32;
        let top = (py - TIP.1).round() as i32;
        layer.set_margin(top, 0, 0, left);
        surface.commit();
        let _ = conn.flush();
    };
    // A layer surface that unmaps needs a new configure before it can map
    // again. Keep the arrow surface mapped and move it off the monitor edge
    // while it is hidden, so repeated actions can show the arrow at once.
    let hide_surface = |visible: &mut bool| {
        if *visible {
            place(-(ARROW_W as f32) - 8.0, -(ARROW_H as f32) - 8.0);
            *visible = false;
        }
    };

    loop {
        if state.closed {
            return Ok(());
        }
        loop {
            match rx.try_recv() {
                Ok(Cmd::Show { x: tx, y: ty, done }) => {
                    if !attached {
                        let left = (x - TIP.0).round() as i32;
                        let top = (y - TIP.1).round() as i32;
                        layer.set_margin(top, 0, 0, left);
                        surface.attach(Some(&buffer), 0, 0);
                        surface.commit();
                        let _ = conn.flush();
                        attached = true;
                    }
                    visible = true;
                    let dist = ((tx - x).powi(2) + (ty - y).powi(2)).sqrt();
                    let ms = (220.0 + dist * 0.15).clamp(220.0, 420.0) as u64;
                    anim = Some(Anim {
                        from: (x, y),
                        to: (tx, ty),
                        start: Instant::now(),
                        dur: Duration::from_millis(ms),
                        done,
                    });
                    hide_at = None;
                }
                Ok(Cmd::HideLater { ms }) => {
                    if ms == 0 {
                        anim = None;
                        hide_at = None;
                        hide_surface(&mut visible);
                    } else {
                        hide_at = Some(Instant::now() + Duration::from_millis(ms));
                    }
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => return Ok(()),
            }
        }

        if let Some(mut a) = anim.take() {
            let t = (a.start.elapsed().as_secs_f32() / a.dur.as_secs_f32()).min(1.0);
            if t >= 1.0 {
                x = a.to.0;
                y = a.to.1;
                place(x, y);
                if let Some(done) = a.done.take() {
                    let _ = done.send(());
                }
            } else {
                let e = 1.0 - (1.0 - t).powi(3);
                x = a.from.0 + (a.to.0 - a.from.0) * e;
                y = a.from.1 + (a.to.1 - a.from.1) * e;
                place(x, y);
                anim = Some(a);
            }
        }

        if let Some(when) = hide_at {
            if Instant::now() >= when {
                anim = None;
                hide_at = None;
                hide_surface(&mut visible);
            }
        }

        if anim.is_some() {
            thread::sleep(Duration::from_millis(8));
        } else if visible {
            thread::sleep(Duration::from_millis(16));
        } else {
            thread::sleep(Duration::from_millis(24));
        }
    }
}

/// Where the Nexus pointer rests before its first move: the middle of the
/// focused screen.
fn home_position() -> (f32, f32) {
    let fallback = (768.0, 432.0);
    let Ok(out) = Command::new("hyprctl").args(["monitors", "-j"]).output() else {
        return fallback;
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&out.stdout) else {
        return fallback;
    };
    let Some(list) = value.as_array() else {
        return fallback;
    };
    let chosen = list
        .iter()
        .find(|m| m.get("focused").and_then(|v| v.as_bool()) == Some(true))
        .or_else(|| list.first());
    let Some(m) = chosen else {
        return fallback;
    };
    let num = |key: &str, default: f64| m.get(key).and_then(|v| v.as_f64()).unwrap_or(default);
    let scale = num("scale", 1.0).max(0.1);
    let w = num("width", 1920.0) / scale;
    let h = num("height", 1080.0) / scale;
    ((w * 0.5) as f32, (h * 0.5) as f32)
}

fn draw_arrow(w: i32, h: i32) -> Vec<u8> {
    let mut out = Vec::with_capacity((w * h * 4) as usize);
    let sub = 4;
    for py in 0..h {
        for px in 0..w {
            let mut fr = 0.0f32;
            let mut fg = 0.0f32;
            let mut fb = 0.0f32;
            let mut fa = 0.0f32;
            for sy in 0..sub {
                for sx in 0..sub {
                    let lx = (px as f32 + (sx as f32 + 0.5) / sub as f32) / SCALE as f32;
                    let ly = (py as f32 + (sy as f32 + 0.5) / sub as f32) / SCALE as f32;
                    let inside = point_inside(lx, ly);
                    let edge = distance_to_shape(lx, ly) < 1.05;
                    let (color, alpha) = if inside && !edge {
                        (CYAN, 255.0)
                    } else if inside || edge {
                        (DARK, 240.0)
                    } else {
                        continue;
                    };
                    fr += color.0 as f32 * alpha / 255.0;
                    fg += color.1 as f32 * alpha / 255.0;
                    fb += color.2 as f32 * alpha / 255.0;
                    fa += alpha;
                }
            }
            let n = (sub * sub) as f32;
            let a = (fa / n).round().clamp(0.0, 255.0) as u8;
            let r = (fr / n).round().clamp(0.0, 255.0) as u8;
            let g = (fg / n).round().clamp(0.0, 255.0) as u8;
            let b = (fb / n).round().clamp(0.0, 255.0) as u8;
            // wl_shm Argb8888 is native-endian 0xAARRGGBB.
            out.extend_from_slice(&[b, g, r, a]);
        }
    }
    out
}

fn point_inside(x: f32, y: f32) -> bool {
    let mut hit = false;
    let n = SHAPE.len();
    for i in 0..n {
        let (x1, y1) = SHAPE[i];
        let (x2, y2) = SHAPE[(i + 1) % n];
        let crosses = (y1 > y) != (y2 > y);
        if crosses {
            let cx = x1 + (y - y1) * (x2 - x1) / (y2 - y1);
            if x < cx {
                hit = !hit;
            }
        }
    }
    hit
}

fn distance_to_shape(x: f32, y: f32) -> f32 {
    let mut best = f32::MAX;
    let n = SHAPE.len();
    for i in 0..n {
        let (x1, y1) = SHAPE[i];
        let (x2, y2) = SHAPE[(i + 1) % n];
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len2 = dx * dx + dy * dy;
        let t = if len2 > 0.0 {
            (((x - x1) * dx + (y - y1) * dy) / len2).clamp(0.0, 1.0)
        } else {
            0.0
        };
        let px = x1 + t * dx;
        let py = y1 + t * dy;
        best = best.min(((x - px).powi(2) + (y - py).powi(2)).sqrt());
    }
    best
}
