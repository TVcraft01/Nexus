//! The device-to-device file link: the same HTTP service Flutter runs on
//! port 51821 (hello, signed file upload, signed control ping).
//!
//! The transfer token lives in `shared_preferences.json` under
//! `flutter.pair_transfer_token`; it is created once if missing and never
//! logged or shown.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::Sha256;

use crate::mesh::MeshService;
use crate::nexus;

const TRANSFER_NONCE_VALIDITY: Duration = Duration::from_secs(45);
const PROBE_TIMEOUT: Duration = Duration::from_millis(1400);
const CLOCK_WINDOW_MS: i64 = 120_000;
const MAX_CONTROL_NONCES: usize = 256;
const MAX_HEADER: usize = 64 * 1024;

/// A paired device as the file link needs it. No Debug output: it holds the
/// pairing secret used to derive a control key.
#[derive(Clone)]
pub struct DeviceTarget {
    pub id: String,
    pub name: String,
    pub addresses: Vec<String>,
    pub port: u16,
    pub token: String,
    pub(crate) pairing_secret: String,
}

impl DeviceTarget {
    pub fn from_device(id: &str) -> Option<Self> {
        nexus::peer_transfer_target(id)
    }
    fn first_address(&self) -> Option<&str> {
        self.addresses
            .iter()
            .map(|a| a.trim())
            .find(|a| !a.is_empty())
    }
}

#[derive(Clone, Debug)]
pub struct TransferSnapshot {
    pub active: bool,
    pub file_name: String,
    pub device_name: String,
    pub sent: u64,
    pub total: u64,
    pub progress: f32,
    pub result: Option<Result<String, String>>,
}

struct TransferState {
    active: bool,
    file_name: String,
    device_name: String,
    sent: u64,
    total: u64,
    result: Option<Result<String, String>>,
    cancel: Arc<AtomicBool>,
}

/// The answer to one trackpad movement sent to a peer.
pub struct MouseSendResult {
    pub ok: bool,
    pub status: Option<u16>,
    /// The peer's own sentence, e.g. the permission refusal.
    pub message: Option<String>,
}

struct MouseSendState {
    busy: bool,
    result: Option<MouseSendResult>,
}

struct Shared {
    id: String,
    name: String,
    platform: String,
    token: String,
    nonces: HashMap<String, Instant>,
    control_nonces: HashMap<String, Instant>,
    transfer: TransferState,
    check: Option<Result<String, String>>,
    mesh: Option<MeshService>,
    mouse_send: MouseSendState,
    mouse_port_cache: HashMap<String, u16>,
    received_mice: u64,
    last_mouse: Option<(f64, f64, bool, String)>,
    received_files: Vec<(String, String, String)>,
    received_actions: Vec<String>,
}

pub struct FileService {
    shared: Arc<Mutex<Shared>>,
}

impl FileService {
    pub fn start(mesh: Option<MeshService>) -> Self {
        let state = nexus::read_state();
        let (id, name, platform) = state
            .get("identity")
            .and_then(|v| v.as_object())
            .map(|obj| {
                (
                    obj.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    obj.get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("My device")
                        .to_string(),
                    obj.get("platform")
                        .and_then(|v| v.as_str())
                        .unwrap_or("linux")
                        .to_string(),
                )
            })
            .unwrap_or_else(|| ("".to_string(), "My device".to_string(), "linux".to_string()));
        let token = ensure_transfer_token();
        let shared = Arc::new(Mutex::new(Shared {
            id,
            name,
            platform,
            token,
            nonces: HashMap::new(),
            control_nonces: HashMap::new(),
            transfer: TransferState {
                active: false,
                file_name: String::new(),
                device_name: String::new(),
                sent: 0,
                total: 0,
                result: None,
                cancel: Arc::new(AtomicBool::new(false)),
            },
            check: None,
            mesh,
            mouse_send: MouseSendState {
                busy: false,
                result: None,
            },
            mouse_port_cache: HashMap::new(),
            received_mice: 0,
            last_mouse: None,
            received_files: Vec::new(),
            received_actions: Vec::new(),
        }));
        let listener = bind_file_port();
        if let Some(listener) = listener {
            let _ = listener.set_nonblocking(true);
            let shared_clone = shared.clone();
            thread::spawn(move || {
                loop {
                    match listener.accept() {
                        Ok((stream, _addr)) => {
                            let shared = shared_clone.clone();
                            thread::spawn(move || serve(stream, shared));
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(50));
                        }
                        Err(_) => thread::sleep(Duration::from_millis(100)),
                    }
                }
            });
        }
        Self { shared }
    }

    pub fn transfer_snapshot(&self) -> TransferSnapshot {
        let inner = self.shared.lock().unwrap();
        let t = &inner.transfer;
        TransferSnapshot {
            active: t.active,
            file_name: t.file_name.clone(),
            device_name: t.device_name.clone(),
            sent: t.sent,
            total: t.total,
            progress: if t.total == 0 {
                0.0
            } else {
                (t.sent as f32 / t.total as f32).clamp(0.0, 1.0)
            },
            result: t.result.clone(),
        }
    }

    /// Removes a finished result after the UI has shown it.
    pub fn take_transfer_result(&self) -> Option<Result<String, String>> {
        let mut inner = self.shared.lock().unwrap();
        inner.transfer.result.take()
    }

    pub fn cancel_send(&self) {
        let inner = self.shared.lock().unwrap();
        inner.transfer.cancel.store(true, Ordering::Relaxed);
    }

    pub fn start_send(&self, path: PathBuf, target: DeviceTarget) -> Result<(), String> {
        {
            let mut inner = self.shared.lock().unwrap();
            if inner.transfer.active {
                return Err("A file transfer is already running.".to_string());
            }
            let name = safe_name(
                path.file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_default()
                    .as_str(),
            );
            let total = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
            inner.transfer = TransferState {
                active: true,
                file_name: name,
                device_name: target.name.clone(),
                sent: 0,
                total,
                result: None,
                cancel: Arc::new(AtomicBool::new(false)),
            };
        }
        let shared = self.shared.clone();
        thread::spawn(move || {
            let result = send_worker(&shared, &path, target);
            let mut inner = shared.lock().unwrap();
            inner.transfer.active = false;
            inner.transfer.result = Some(result);
        });
        Ok(())
    }

    /// Sends a signed ping in the background and stores the sentence the UI
    /// shows on the device card's notice.
    pub fn ping_async(&self, target: DeviceTarget) {
        {
            let mut inner = self.shared.lock().unwrap();
            inner.check = None;
        }
        let shared = self.shared.clone();
        thread::spawn(move || {
            let result = ping_worker(&shared, &target);
            shared.lock().unwrap().check = Some(result);
        });
    }

    pub fn take_check_result(&self) -> Option<Result<String, String>> {
        self.shared.lock().unwrap().check.take()
    }

    /// Sends one trackpad movement in the background. Returns false when a
    /// movement is already in flight; the caller keeps the delta until the
    /// previous one finishes, exactly as Flutter's 33 ms ticker does.
    pub fn send_mouse_async(&self, target: DeviceTarget, dx: f64, dy: f64, click: bool) -> bool {
        {
            let mut inner = self.shared.lock().unwrap();
            if inner.mouse_send.busy {
                return false;
            }
            inner.mouse_send.busy = true;
            inner.mouse_send.result = None;
        }
        let shared = self.shared.clone();
        thread::spawn(move || {
            let result = send_mouse_worker(&shared, &target, dx, dy, click);
            let mut inner = shared.lock().unwrap();
            inner.mouse_send.busy = false;
            inner.mouse_send.result = Some(result);
        });
        true
    }

    pub fn take_mouse_result(&self) -> Option<MouseSendResult> {
        self.shared.lock().unwrap().mouse_send.result.take()
    }

    /// Counts of trackpad movements accepted here and the last one, for
    /// checking that a remote action really arrived.
    pub fn received_mouse_count(&self) -> u64 {
        self.shared.lock().unwrap().received_mice
    }

    pub fn last_received_mouse(&self) -> Option<(f64, f64, bool, String)> {
        self.shared.lock().unwrap().last_mouse.clone()
    }

    /// Files that arrived here since the last call: (name, sender name, path).
    pub fn take_received_files(&self) -> Vec<(String, String, String)> {
        let mut inner = self.shared.lock().unwrap();
        std::mem::take(&mut inner.received_files)
    }

    /// Spoken desktop commands received since the last call, in arrival order.
    pub fn take_received_actions(&self) -> Vec<String> {
        let mut inner = self.shared.lock().unwrap();
        std::mem::take(&mut inner.received_actions)
    }
}

/// The device token kept in the same preference key Flutter reads.
pub fn ensure_transfer_token() -> String {
    if let Some(existing) = nexus::read_pref_string("pair_transfer_token") {
        let trimmed = existing.trim().to_string();
        if !trimmed.is_empty() {
            return trimmed;
        }
    }
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    let token = URL_SAFE_NO_PAD.encode(bytes);
    let _ = nexus::write_pref_string("pair_transfer_token", &token);
    token
}

fn bind_file_port() -> Option<TcpListener> {
    for port in [51820u16, 51821u16, 0u16] {
        if let Ok(listener) = TcpListener::bind(("0.0.0.0", port)) {
            return Some(listener);
        }
    }
    None
}

fn serve(mut stream: TcpStream, shared: Arc<Mutex<Shared>>) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 8192];
    let header_end;
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => return,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if buf.len() > MAX_HEADER {
                    let _ = write_json(&mut stream, 431, json!({"ok":false,"error":"headers too large"}));
                    return;
                }
                if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
                    header_end = pos + 4;
                    break;
                }
            }
            Err(_) => return,
        }
    }
    let head = String::from_utf8_lossy(&buf[..header_end - 4]).to_string();
    let mut lines = head.lines();
    let request_line = lines.next().unwrap_or("");
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_path = parts.next().unwrap_or("");
    let path = raw_path.split('?').next().unwrap_or("");
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((key, value)) = line.split_once(':') {
            headers.insert(key.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }
    let header = |name: &str| -> String {
        headers.get(name).cloned().unwrap_or_default()
    };
    let leftover = buf[header_end..].to_vec();

    if method == "GET" && path == "/nexus/hello" {
        let nonce = {
            let mut inner = shared.lock().unwrap();
            prune_nonces(&mut inner);
            let nonce = random_nonce();
            inner.nonces.insert(nonce.clone(), Instant::now() + TRANSFER_NONCE_VALIDITY);
            let id = inner.id.clone();
            let name = inner.name.clone();
            (id, name, nonce)
        };
        let body = json!({
            "ok": true,
            "app": "nexus",
            "version": 1,
            "id": nonce.0,
            "name": nonce.1,
            "nonce": nonce.2,
        });
        let _ = write_json(&mut stream, 200, body);
        return;
    }

    if method == "POST" && path == "/nexus/file" {
        accept_file(stream, leftover, &header, shared);
        return;
    }

    if method == "POST" && path == "/nexus/ping" {
        accept_ping(stream, &header, shared);
        return;
    }

    if method == "POST" && path == "/nexus/mouse" {
        accept_mouse(stream, leftover, &header, shared);
        return;
    }

    if method == "POST" && path == "/nexus/action" {
        accept_action(stream, leftover, &header, shared);
        return;
    }

    let _ = write_json(&mut stream, 404, json!({"ok": false, "error": "not found"}));
}

fn accept_ping(
    mut stream: TcpStream,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
) {
    let sender_id = header("x-nexus-device");
    let sender_name = header("x-nexus-name");
    if sender_id.trim().is_empty() {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing device"}));
        return;
    }
    let nonce = header("x-nexus-nonce");
    let signature = header("x-nexus-signature");
    let ts_raw = header("x-nexus-ts");
    let signed = !nonce.is_empty() || !signature.is_empty() || !ts_raw.is_empty();
    let known = nexus::peer_transfer_target(&sender_id).is_some();
    if !signed {
        if known {
            let _ = write_json(&mut stream, 200, json!({"ok": true}));
        } else {
            let _ = write_json(
                &mut stream,
                401,
                json!({"ok": false, "error": "control request not verified"}),
            );
        }
        return;
    }
    let Ok(ts) = ts_raw.parse::<i64>() else {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "control request not verified"}),
        );
        return;
    };
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    if (now_ms - ts).abs() > CLOCK_WINDOW_MS || nonce.is_empty() || signature.is_empty() {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "control request not verified"}),
        );
        return;
    }
    let canonical = format!("nexus/control/v1|{sender_id}|{nonce}|{ts}|ping");
    let mut keys: Vec<String> = Vec::new();
    {
        let inner = shared.lock().unwrap();
        keys.push(inner.token.clone());
    }
    let _ = sender_name;
    if let Some(target) = nexus::peer_transfer_target(&sender_id) {
        if let Some(derived) = control_key_string(&target, &sender_id) {
            keys.push(derived);
        }
    }
    let verified = keys
        .iter()
        .any(|key| verify_hmac(key, &canonical, &signature));
    if !verified {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "control request not verified"}),
        );
        return;
    }
    let mut inner = shared.lock().unwrap();
    prune_control_nonces(&mut inner);
    let key = format!("{sender_id}|{nonce}");
    if inner.control_nonces.contains_key(&key) {
        drop(inner);
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "control request not verified"}),
        );
        return;
    }
    inner.control_nonces.insert(key, Instant::now() + Duration::from_secs(120));
    drop(inner);
    let _ = write_json(&mut stream, 200, json!({"ok": true}));
}

/// The received trackpad movement endpoint: `/nexus/mouse`, signed with the
/// same per-pair control key or transfer token as Flutter, and refused unless
/// the sender is verified and this PC's owner allowed it to control the PC.
fn accept_mouse(
    mut stream: TcpStream,
    leftover: Vec<u8>,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
) {
    let sender_id = header("x-nexus-device").trim().to_string();
    let sender_name = header("x-nexus-name").trim().to_string();
    if sender_id.is_empty() {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing device"}));
        return;
    }
    let content_length = header("content-length").parse::<usize>().ok();
    let mut body = leftover;
    let mut buf = [0u8; 1024];
    loop {
        if let Some(len) = content_length {
            if body.len() >= len {
                body.truncate(len);
                break;
            }
        }
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                body.extend_from_slice(&buf[..n]);
                if body.len() > 4096 {
                    let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "body too large"}));
                    return;
                }
                if content_length.is_none() && n < buf.len() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    if body.len() > 4096 {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "body too large"}));
        return;
    }
    if body.is_empty() {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing movement"}));
        return;
    }
    let Ok(decoded) = serde_json::from_slice::<Value>(&body) else {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "not json"}));
        return;
    };
    let Some(obj) = decoded.as_object() else {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "not json"}));
        return;
    };
    let dx = obj.get("x").and_then(|v| v.as_f64());
    let dy = obj.get("y").and_then(|v| v.as_f64());
    let (Some(dx), Some(dy)) = (dx, dy) else {
        let _ = write_json(
            &mut stream,
            400,
            json!({"ok": false, "error": "x and y must be numbers"}),
        );
        return;
    };
    if !dx.is_finite() || !dy.is_finite() {
        let _ = write_json(
            &mut stream,
            400,
            json!({"ok": false, "error": "x and y must be numbers"}),
        );
        return;
    }
    let click = obj.get("click").and_then(|v| v.as_bool()).unwrap_or(false);
    let nonce = header("x-nexus-nonce");
    let signature = header("x-nexus-signature");
    let ts_raw = header("x-nexus-ts");
    let Ok(ts) = ts_raw.parse::<i64>() else {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "mouse needs a verified peer"}),
        );
        return;
    };
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    if (now_ms - ts).abs() > CLOCK_WINDOW_MS || nonce.is_empty() || signature.is_empty() {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "mouse needs a verified peer"}),
        );
        return;
    }
    let canonical = format!(
        "nexus/control/v1|{sender_id}|{nonce}|{ts}|mouse|{dx:.4}|{dy:.4}|{}",
        if click { 1 } else { 0 }
    );
    let own_token = shared.lock().unwrap().token.clone();
    let peer_target = nexus::peer_transfer_target(&sender_id);
    let derived = peer_target
        .as_ref()
        .and_then(|target| control_key_string(target, &sender_id));
    let mut path: Option<&'static str> = None;
    if let Some(derived) = &derived {
        if verify_hmac(derived, &canonical, &signature) {
            path = Some("derived");
        }
    }
    if path.is_none() && !own_token.is_empty() && verify_hmac(&own_token, &canonical, &signature) {
        path = Some("token");
    }
    let Some(path) = path else {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "mouse needs a verified peer"}),
        );
        return;
    };
    {
        let mut inner = shared.lock().unwrap();
        prune_control_nonces(&mut inner);
        let key = format!("{sender_id}|{nonce}");
        if inner.control_nonces.contains_key(&key) {
            drop(inner);
            let _ = write_json(
                &mut stream,
                401,
                json!({"ok": false, "error": "mouse needs a verified peer"}),
            );
            return;
        }
        inner
            .control_nonces
            .insert(key, Instant::now() + Duration::from_secs(120));
    }
    let stored_name = peer_target
        .as_ref()
        .map(|target| target.name.clone())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or_else(|| {
            if sender_name.is_empty() {
                "a paired device".to_string()
            } else {
                sender_name.clone()
            }
        });
    if !has_control_permission(&sender_id) {
        let (mesh, platform) = {
            let inner = shared.lock().unwrap();
            (inner.mesh.clone(), inner.platform.clone())
        };
        if let Some(mesh) = mesh {
            let reason = if platform == "android" || platform == "ios" {
                "to control this device"
            } else {
                "to control the PC"
            };
            mesh.queue_external_permission_request(
                &sender_id,
                &stored_name,
                "controlActions",
                reason,
            );
        }
        let message = not_allowed_control_message(&shared);
        let _ = write_json(
            &mut stream,
            403,
            json!({
                "ok": false,
                "error": "not allowed yet",
                "permission": "controlActions",
                "message": message,
            }),
        );
        return;
    }
    {
        let mut inner = shared.lock().unwrap();
        inner.received_mice = inner.received_mice.saturating_add(1);
        inner.last_mouse = Some((dx, dy, click, sender_id.clone()));
    }
    note_control_path(path, &sender_id, &stored_name, "unknown");
    eprintln!(
        "NEXUS mouse: dx={dx} dy={dy} click={click} path={path} from={stored_name} ({sender_id})"
    );
    let _ = write_json(&mut stream, 200, json!({"ok": true}));
}

/// The received spoken desktop command endpoint: `/nexus/action`, signed with
/// the same per-pair control key or transfer token as Flutter, and refused
/// unless the sender is verified and this PC's owner allowed it to control the
/// PC. The command line is queued for the desktop-action router in the app.
fn accept_action(
    mut stream: TcpStream,
    leftover: Vec<u8>,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
) {
    let sender_id = header("x-nexus-device").trim().to_string();
    let sender_name = header("x-nexus-name").trim().to_string();
    if sender_id.is_empty() {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing device"}));
        return;
    }
    let content_length = header("content-length").parse::<usize>().ok();
    let mut body = leftover;
    let mut buf = [0u8; 1024];
    loop {
        if let Some(len) = content_length {
            if body.len() >= len {
                body.truncate(len);
                break;
            }
        }
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                body.extend_from_slice(&buf[..n]);
                if body.len() > 4096 {
                    let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "body too large"}));
                    return;
                }
                if content_length.is_none() && n < buf.len() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    if body.len() > 4096 {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "body too large"}));
        return;
    }
    if body.is_empty() {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing command"}));
        return;
    }
    let Ok(decoded) = serde_json::from_slice::<Value>(&body) else {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "not json"}));
        return;
    };
    let Some(command) = decoded
        .get("command")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
    else {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing command"}));
        return;
    };
    if command.is_empty() || command.len() > 512 || command.contains('\n') {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "missing command"}));
        return;
    }
    let nonce = header("x-nexus-nonce");
    let signature = header("x-nexus-signature");
    let ts_raw = header("x-nexus-ts");
    let Ok(ts) = ts_raw.parse::<i64>() else {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "action needs a verified peer"}),
        );
        return;
    };
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    if (now_ms - ts).abs() > CLOCK_WINDOW_MS || nonce.is_empty() || signature.is_empty() {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "action needs a verified peer"}),
        );
        return;
    }
    let canonical = format!(
        "nexus/control/v1|{sender_id}|{nonce}|{ts}|action|{command}"
    );
    let own_token = shared.lock().unwrap().token.clone();
    let peer_target = nexus::peer_transfer_target(&sender_id);
    let derived = peer_target
        .as_ref()
        .and_then(|target| control_key_string(target, &sender_id));
    let mut path: Option<&'static str> = None;
    if let Some(derived) = &derived {
        if verify_hmac(derived, &canonical, &signature) {
            path = Some("derived");
        }
    }
    if path.is_none() && !own_token.is_empty() && verify_hmac(&own_token, &canonical, &signature) {
        path = Some("token");
    }
    let Some(path) = path else {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "action needs a verified peer"}),
        );
        return;
    };
    {
        let mut inner = shared.lock().unwrap();
        prune_control_nonces(&mut inner);
        let key = format!("{sender_id}|{nonce}");
        if inner.control_nonces.contains_key(&key) {
            drop(inner);
            let _ = write_json(
                &mut stream,
                401,
                json!({"ok": false, "error": "action needs a verified peer"}),
            );
            return;
        }
        inner
            .control_nonces
            .insert(key, Instant::now() + Duration::from_secs(120));
    }
    let stored_name = peer_target
        .as_ref()
        .map(|target| target.name.clone())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or_else(|| {
            if sender_name.is_empty() {
                "a paired device".to_string()
            } else {
                sender_name.clone()
            }
        });
    if !has_control_permission(&sender_id) {
        let (mesh, platform) = {
            let inner = shared.lock().unwrap();
            (inner.mesh.clone(), inner.platform.clone())
        };
        if let Some(mesh) = mesh {
            let reason = if platform == "android" || platform == "ios" {
                "to control this device"
            } else {
                "to control the PC"
            };
            mesh.queue_external_permission_request(
                &sender_id,
                &stored_name,
                "controlActions",
                reason,
            );
        }
        let message = not_allowed_control_message(&shared);
        let _ = write_json(
            &mut stream,
            403,
            json!({
                "ok": false,
                "error": "not allowed yet",
                "permission": "controlActions",
                "message": message,
            }),
        );
        return;
    }
    {
        let mut inner = shared.lock().unwrap();
        inner.received_actions.push(command.clone());
    }
    note_control_path(path, &sender_id, &stored_name, "unknown");
    eprintln!(
        "NEXUS action: {command} path={path} from={stored_name} ({sender_id})"
    );
    let _ = write_json(&mut stream, 200, json!({"ok": true}));
}

fn has_control_permission(peer_id: &str) -> bool {
    let state = nexus::read_state();
    let grants = state
        .get("settings")
        .and_then(|s| s.get("devicePermissions"))
        .and_then(|p| p.get(peer_id))
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    grants
        .iter()
        .filter_map(|item| item.as_str())
        .any(|name| name == "controlActions")
}

fn not_allowed_control_message(shared: &Arc<Mutex<Shared>>) -> String {
    let (name, platform) = {
        let inner = shared.lock().unwrap();
        (inner.name.clone(), inner.platform.clone())
    };
    let phrase = if platform == "android" || platform == "ios" {
        "control this device"
    } else {
        "control the PC"
    };
    format!(
        "Not allowed yet — {name} has not allowed Nexus to {phrase}. Ask {name} in Settings > Permissions, then try again."
    )
}

fn note_control_path(path: &str, peer_id: &str, name: &str, version: &str) {
    let state = nexus::read_state();
    let mut paths = state
        .get("settings")
        .and_then(|s| s.get("controlPaths"))
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let mut entry = paths
        .get(path)
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let seen = entry.get("seen").and_then(|v| v.as_u64()).unwrap_or(0) + 1;
    entry.insert("seen".to_string(), json!(seen));
    entry.insert(
        "last".to_string(),
        json!(format!("{name} {version} ({peer_id})")),
    );
    paths.insert(path.to_string(), Value::Object(entry));
    let _ = nexus::set_state_value("controlPaths", Value::Object(paths));
}

fn accept_file(
    mut stream: TcpStream,
    leftover: Vec<u8>,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
) {
    let sender_id = header("x-nexus-device");
    let sender_name = header("x-nexus-name");
    let nonce = header("x-nexus-nonce");
    let signature = header("x-nexus-signature");
    let raw_name = header("x-nexus-filename");
    let size = header("x-nexus-size").parse::<u64>().ok();
    let content_length = header("content-length").parse::<u64>().ok();
    let expected = shared.lock().unwrap().token.clone();
    let mut authorised = false;
    if !sender_id.is_empty()
        && !nonce.is_empty()
        && !signature.is_empty()
        && !raw_name.is_empty()
        && expected_nonempty(&expected)
    {
        let expiry = shared.lock().unwrap().nonces.remove(&nonce);
        if expiry.map(|e| e > Instant::now()).unwrap_or(false) {
            if let Some(size) = size {
                let name = safe_name(&raw_name);
                let canonical = format!("nexus/transfer/v1|{sender_id}|{nonce}|{name}|{size}");
                authorised = verify_hmac(&expected, &canonical, &signature);
            }
        }
    }
    if !authorised {
        let _ = write_json(
            &mut stream,
            401,
            json!({"ok": false, "error": "pairing token not verified"}),
        );
        return;
    }
    let Some(length) = size else {
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "bad size"}));
        return;
    };
    if let Some(cl) = content_length {
        if cl != length {
            let _ = write_json(
                &mut stream,
                400,
                json!({"ok": false, "error": "size does not match"}),
            );
            return;
        }
    }
    let name = safe_name(&raw_name);
    let folder = nexus::documents_dir().join("received");
    if fs::create_dir_all(&folder).is_err() {
        let _ = write_json(
            &mut stream,
            500,
            json!({"ok": false, "error": "nowhere to save"}),
        );
        return;
    }
    let target = folder.join(format!("{}-{}", timestamp_stamp(), name));
    let temp_path = target.with_file_name(format!(
        "{}.part",
        target
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| name.clone())
    ));
    let mut file = match File::create(&temp_path) {
        Ok(file) => file,
        Err(_) => {
            let _ = write_json(
                &mut stream,
                500,
                json!({"ok": false, "error": "could not save"}),
            );
            return;
        }
    };
    let mut written: u64 = 0;
    let mut failed = false;
    let feed = |bytes: &[u8], file: &mut File, written: &mut u64| -> bool {
        if bytes.is_empty() {
            return true;
        }
        *written += bytes.len() as u64;
        if *written > length {
            return false;
        }
        file.write_all(bytes).is_ok()
    };
    if !leftover.is_empty() && !feed(&leftover, &mut file, &mut written) {
        failed = true;
    }
    let mut buf = [0u8; 64 * 1024];
    while !failed && written < length {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if !feed(&buf[..n], &mut file, &mut written) {
                    failed = true;
                }
            }
            Err(_) => {
                failed = true;
            }
        }
    }
    let _ = file.flush();
    drop(file);
    if failed || written != length {
        let _ = fs::remove_file(&temp_path);
        let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "truncated"}));
        return;
    }
    if fs::rename(&temp_path, &target).is_err() {
        let _ = fs::remove_file(&temp_path);
        let _ = write_json(
            &mut stream,
            500,
            json!({"ok": false, "error": "could not save"}),
        );
        return;
    }
    let saved_path = target.to_string_lossy().to_string();
    {
        let mut inner = shared.lock().unwrap();
        inner.received_files.push((
            name.clone(),
            if sender_name.trim().is_empty() {
                "a paired device".to_string()
            } else {
                sender_name.trim().to_string()
            },
            saved_path,
        ));
    }
    let _ = write_json(&mut stream, 200, json!({"ok": true, "saved": name}));
}

fn expected_nonempty(value: &str) -> bool {
    !value.trim().is_empty()
}

fn send_worker(
    shared: &Arc<Mutex<Shared>>,
    path: &Path,
    target: DeviceTarget,
) -> Result<String, String> {
    let key = target.token.trim().to_string();
    if key.is_empty() {
        return Err(format!(
            "This pairing has no transfer token yet — scan {}'s QR code again to enable file transfer.",
            target.name
        ));
    }
    let Some(address) = target.first_address().map(str::to_string) else {
        return Err(format!(
            "{} hasn't said where it is — pair it again by scanning its QR code.",
            target.name
        ));
    };
    let Ok(meta) = fs::metadata(path) else {
        return Err("That file is no longer on this device.".to_string());
    };
    let size = meta.len();
    let name = safe_name(
        path.file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default()
            .as_str(),
    );
    let Some((hello, used_port)) = hello_dial(&address, target.port, &target.id) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
    let (self_id, self_name) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), inner.name.clone())
    };
    let canonical = format!(
        "nexus/transfer/v1|{self_id}|{}|{name}|{size}",
        hello.nonce
    );
    let signature = hmac_b64(&key, &canonical);
    let Ok(mut stream) = connect_addr(&address, used_port, Duration::from_secs(3)) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let head = format!(
        "POST /nexus/file HTTP/1.1\r\nHost: {address}:{used_port}\r\nConnection: close\r\nContent-Type: application/octet-stream\r\nContent-Length: {size}\r\nx-nexus-device: {self_id}\r\nx-nexus-name: {self_name}\r\nx-nexus-nonce: {}\r\nx-nexus-signature: {signature}\r\nx-nexus-filename: {name}\r\nx-nexus-size: {size}\r\n\r\n",
        hello.nonce
    );
    if stream.write_all(head.as_bytes()).is_err() {
        return Err(format!(
            "The file stopped partway to {} — check the connection and try again.",
            target.name
        ));
    }
    let cancel = shared.lock().unwrap().transfer.cancel.clone();
    let Ok(mut file) = File::open(path) else {
        return Err("That file is no longer on this device.".to_string());
    };
    let mut sent: u64 = 0;
    let mut buf = [0u8; 64 * 1024];
    let mut last_reported = -1.0_f64;
    loop {
        if cancel.load(Ordering::Relaxed) {
            drop(stream);
            return Err("Transfer cancelled.".to_string());
        }
        let n = match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => {
                return Err(format!(
                    "The file stopped partway to {} — check the connection and try again.",
                    target.name
                ))
            }
        };
        if cancel.load(Ordering::Relaxed) {
            drop(stream);
            return Err("Transfer cancelled.".to_string());
        }
        if stream.write_all(&buf[..n]).is_err() || stream.flush().is_err() {
            if cancel.load(Ordering::Relaxed) {
                return Err("Transfer cancelled.".to_string());
            }
            return Err(format!(
                "The file stopped partway to {} — check the connection and try again.",
                target.name
            ));
        }
        sent += n as u64;
        let progress = if size == 0 {
            1.0
        } else {
            sent as f64 / size as f64
        };
        if progress - last_reported >= 0.01 || progress >= 1.0 {
            last_reported = progress;
            let mut inner = shared.lock().unwrap();
            inner.transfer.sent = sent;
        }
    }
    if cancel.load(Ordering::Relaxed) {
        drop(stream);
        return Err("Transfer cancelled.".to_string());
    }
    let mut response = String::new();
    let _ = stream.read_to_string(&mut response);
    let status = response
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("")
        .to_string();
    if status == "200" {
        return Ok(format!(
            "Sent {name} to {} ({}).",
            target.name,
            format_size(sent)
        ));
    }
    if status == "401" {
        return Err(format!(
            "{} refused the file — its pairing token no longer matches. Scan its QR code again to re-pair.",
            target.name
        ));
    }
    if !status.is_empty() {
        return Err(format!(
            "{} refused the file (HTTP {status})",
            target.name
        ));
    }
    Err(format!(
        "The file stopped partway to {} — check the connection and try again.",
        target.name
    ))
}

fn ping_worker(shared: &Arc<Mutex<Shared>>, target: &DeviceTarget) -> Result<String, String> {
    let Some(address) = target.first_address().map(str::to_string) else {
        return Err(format!("{} hasn't shared an address yet.", target.name));
    };
    let (self_id, self_name) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), inner.name.clone())
    };
    let nonce = random_nonce();
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let key = if !target.token.trim().is_empty() {
        target.token.trim().to_string()
    } else {
        control_key_string(target, &target.id).unwrap_or_default()
    };
    let canonical = format!("nexus/control/v1|{self_id}|{nonce}|{ts}|ping");
    let signature = hmac_b64(&key, &canonical);
    let Some((_hello, port)) = hello_dial(&address, target.port, &target.id) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
    let Ok(mut stream) = connect_addr(&address, port, PROBE_TIMEOUT) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
    let _ = stream.set_read_timeout(Some(PROBE_TIMEOUT));
    let request = format!(
        "POST /nexus/ping HTTP/1.1\r\nHost: {address}:{port}\r\nConnection: close\r\nContent-Length: 0\r\nx-nexus-device: {self_id}\r\nx-nexus-name: {self_name}\r\nx-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {signature}\r\n\r\n"
    );
    if stream.write_all(request.as_bytes()).is_err() {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    }
    let mut response = String::new();
    let _ = stream.read_to_string(&mut response);
    let status = response
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok());
    match status {
        Some(200) => Ok(format!("Ping sent to {}.", target.name)),
        Some(code) => Err(format!("{} refused the ping (HTTP {code}).", target.name)),
        None => Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        )),
    }
}

fn send_mouse_worker(
    shared: &Arc<Mutex<Shared>>,
    target: &DeviceTarget,
    dx: f64,
    dy: f64,
    click: bool,
) -> MouseSendResult {
    let fail = |message: Option<String>| MouseSendResult {
        ok: false,
        status: None,
        message,
    };
    let Some(address) = target.first_address().map(str::to_string) else {
        return fail(None);
    };
    let (self_id, self_name) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), inner.name.clone())
    };
    let key = if !target.token.trim().is_empty() {
        target.token.trim().to_string()
    } else {
        control_key_string(target, &target.id).unwrap_or_default()
    };
    if key.is_empty() {
        return fail(None);
    }
    let nonce = random_nonce();
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let canonical = format!(
        "nexus/control/v1|{self_id}|{nonce}|{ts}|mouse|{dx:.4}|{dy:.4}|{}",
        if click { 1 } else { 0 }
    );
    let signature = hmac_b64(&key, &canonical);
    let cache_key = format!("{}@{address}", target.id);
    let cached = shared.lock().unwrap().mouse_port_cache.get(&cache_key).copied();
    let port = match cached {
        Some(port) => port,
        None => match hello_dial(&address, target.port, &target.id) {
            Some((_hello, port)) => {
                shared
                    .lock()
                    .unwrap()
                    .mouse_port_cache
                    .insert(cache_key.clone(), port);
                port
            }
            None => return fail(None),
        },
    };
    let body = if click {
        json!({"x": dx, "y": dy, "click": true}).to_string()
    } else {
        json!({"x": dx, "y": dy}).to_string()
    };
    let request = format!(
        "POST /nexus/mouse HTTP/1.1\r\nHost: {address}:{port}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\nx-nexus-device: {self_id}\r\nx-nexus-name: {self_name}\r\nx-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {signature}\r\n\r\n{body}",
        body.len()
    );
    let Ok(mut stream) = connect_addr(&address, port, PROBE_TIMEOUT) else {
        shared.lock().unwrap().mouse_port_cache.remove(&cache_key);
        return fail(None);
    };
    let _ = stream.set_read_timeout(Some(PROBE_TIMEOUT));
    let _ = stream.set_write_timeout(Some(PROBE_TIMEOUT));
    if stream.write_all(request.as_bytes()).is_err() {
        shared.lock().unwrap().mouse_port_cache.remove(&cache_key);
        return fail(None);
    }
    let mut response = String::new();
    let _ = stream.read_to_string(&mut response);
    let (head, body) = response.split_once("\r\n\r\n").unwrap_or((response.as_str(), ""));
    let status = head
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok());
    match status {
        Some(200) => MouseSendResult {
            ok: true,
            status: Some(200),
            message: None,
        },
        Some(code) => {
            let message = serde_json::from_str::<Value>(body)
                .ok()
                .and_then(|v| v.get("message").and_then(|m| m.as_str()).map(str::to_string));
            MouseSendResult {
                ok: false,
                status: Some(code),
                message,
            }
        }
        None => {
            shared.lock().unwrap().mouse_port_cache.remove(&cache_key);
            fail(None)
        }
    }
}

fn control_key_string(target: &DeviceTarget, peer_id: &str) -> Option<String> {
    if target.pairing_secret.is_empty() {
        return None;
    }
    let self_id = nexus::read_state()
        .get("identity")
        .and_then(|i| i.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let mut ids = [self_id.as_str(), peer_id];
    ids.sort();
    let salt = ids.join("|");
    let hk = Hkdf::<Sha256>::new(Some(salt.as_bytes()), target.pairing_secret.as_bytes());
    let mut out = [0u8; 32];
    hk.expand(b"nexus/control/v1", &mut out).ok()?;
    Some(URL_SAFE_NO_PAD.encode(out))
}

#[derive(Clone, Debug)]
struct Hello {
    #[allow(dead_code)]
    device_id: String,
    #[allow(dead_code)]
    device_name: String,
    nonce: String,
}

fn hello_dial(address: &str, stored_port: u16, expected_id: &str) -> Option<(Hello, u16)> {
    let mut ports = vec![stored_port, 51821, 51820];
    let mut seen = Vec::new();
    ports.retain(|p| *p > 0 && !seen.contains(p) && { seen.push(*p); true });
    for port in ports {
        if let Some(hello) = hello_at(address, port) {
            if !hello.device_id.is_empty() && hello.device_id != expected_id {
                continue;
            }
            return Some((hello, port));
        }
    }
    None
}

fn hello_at(address: &str, port: u16) -> Option<Hello> {
    let mut stream = connect_addr(address, port, PROBE_TIMEOUT).ok()?;
    let _ = stream.set_read_timeout(Some(PROBE_TIMEOUT));
    let request = format!(
        "GET /nexus/hello HTTP/1.1\r\nHost: {address}:{port}\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(request.as_bytes()).ok()?;
    let mut response = String::new();
    stream.read_to_string(&mut response).ok()?;
    let (head, body) = response.split_once("\r\n\r\n")?;
    let status = head.lines().next()?.split_whitespace().nth(1)?;
    if status != "200" {
        return None;
    }
    let value: Value = serde_json::from_str(body).ok()?;
    let nonce = value.get("nonce").and_then(|v| v.as_str())?.to_string();
    if nonce.is_empty() {
        return None;
    }
    Some(Hello {
        device_id: value.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        device_name: value.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        nonce,
    })
}

fn connect_addr(address: &str, port: u16, timeout: Duration) -> std::io::Result<TcpStream> {
    let socket: SocketAddr = format!("{address}:{port}")
        .parse()
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "bad address"))?;
    TcpStream::connect_timeout(&socket, timeout)
}

fn write_json(stream: &mut TcpStream, status: u16, body: Value) -> std::io::Result<()> {
    let text = body.to_string();
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        _ => "Error",
    };
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",
        text.len()
    );
    stream.write_all(response.as_bytes())?;
    stream.flush()
}

fn prune_nonces(inner: &mut Shared) {
    let now = Instant::now();
    inner.nonces.retain(|_, expiry| *expiry > now);
}

fn prune_control_nonces(inner: &mut Shared) {
    let now = Instant::now();
    inner.control_nonces.retain(|_, expiry| *expiry > now);
    if inner.control_nonces.len() >= MAX_CONTROL_NONCES {
        if let Some(key) = inner
            .control_nonces
            .iter()
            .min_by_key(|(_, expiry)| **expiry)
            .map(|(k, _)| k.clone())
        {
            inner.control_nonces.remove(&key);
        }
    }
}

fn random_nonce() -> String {
    let mut bytes = [0u8; 18];
    OsRng.fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

fn hmac_b64(key: &str, message: &str) -> String {
    let mut mac = match <Hmac<Sha256> as Mac>::new_from_slice(key.as_bytes()) {
        Ok(mac) => mac,
        Err(_) => return String::new(),
    };
    mac.update(message.as_bytes());
    STANDARD.encode(mac.finalize().into_bytes())
}

fn verify_hmac(key: &str, message: &str, claimed: &str) -> bool {
    if claimed.is_empty() || key.is_empty() {
        return false;
    }
    let expected = hmac_b64(key, message);
    constant_time_eq(expected.as_bytes(), claimed.as_bytes())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn safe_name(raw: &str) -> String {
    let last = raw
        .rsplit(|c| c == '/' || c == '\\')
        .next()
        .unwrap_or("")
        .trim();
    let mut name: String = last
        .chars()
        .map(|c| {
            if (c as u32) < 0x20 || matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*') {
                '_'
            } else {
                c
            }
        })
        .collect();
    if name.starts_with('.') {
        name = format!("_{name}");
    }
    if name.is_empty() {
        name = "file".to_string();
    }
    let chars: Vec<char> = name.chars().collect();
    if chars.len() > 120 {
        name = chars[chars.len() - 120..].iter().collect();
    }
    name
}

fn timestamp_stamp() -> String {
    let now = chrono::Local::now();
    now.format("%Y%m%d-%H%M%S").to_string()
}

fn format_size(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.0} KB", bytes as f64 / 1024.0)
    } else {
        format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}
