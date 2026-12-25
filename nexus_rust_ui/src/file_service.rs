//! The device-to-device file link: the same HTTP service Flutter runs on
//! port 51821 (hello, signed file upload, signed control ping).
//!
//! The transfer token lives in `shared_preferences.json` under
//! `flutter.pair_transfer_token`; it is created once if missing and never
//! logged or shown.

use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use ed25519_dalek::SigningKey;
use rand::rngs::OsRng;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::link_tls::{self, LinkStream};
use crate::mesh::MeshService;
use crate::nexus;

const TRANSFER_NONCE_VALIDITY: Duration = Duration::from_secs(45);
const PROBE_TIMEOUT: Duration = Duration::from_millis(1400);
const CLOCK_WINDOW_MS: i64 = 120_000;
const MAX_CONTROL_NONCES: usize = 256;
const MAX_TRANSFER_NONCES: usize = 256;
const MAX_HELLO_PER_IP: usize = 30;
const HELLO_RATE_WINDOW: Duration = Duration::from_secs(60);
const MAX_HELLO_SOURCES: usize = 1024;
const MAX_HEADER: usize = 64 * 1024;
/// Largest file the PC will accept from a paired phone.
pub const MAX_UPLOAD_BYTES: u64 = 512 * 1024 * 1024;
/// Most TLS connections the file listener handles at once. A flood past this
/// is closed at accept instead of spawning unbounded threads.
pub const MAX_FILE_CONNECTIONS: usize = 32;
/// How long a TLS handshake may take before the slot is released.
pub const FILE_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const FILE_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_PEER_FIELD_CHARS: usize = 128;

/// Where the PC app keeps the newest phone release for the auto-update link.
/// The folder holds `nexus-update.apk` and `manifest.json` (version code,
/// version name, byte size and sha256). See `tool/publish_update.sh`.
pub const UPDATE_MANIFEST_FILE: &str = "manifest.json";
pub const UPDATE_APK_FILE: &str = "nexus-update.apk";
pub const UPDATE_MANIFEST_PATH: &str = "/nexus/update/manifest";
pub const UPDATE_APK_PATH: &str = "/nexus/update/apk";
/// Update transfers mirror the phone's limits: 30 seconds idle and 15 minutes
/// total. A stalled reader cannot hold an update thread forever.
pub const UPDATE_IDLE_TIMEOUT: Duration = Duration::from_secs(30);
pub const UPDATE_TOTAL_TIMEOUT: Duration = Duration::from_secs(15 * 60);
/// One whole request header must arrive in this window. The socket idle
/// timeout alone can be reset byte by byte, so a slow drip must hit a total cap.
const FILE_HEADER_TIMEOUT: Duration = Duration::from_secs(15);

/// The folder the PC app serves phone updates from.
pub fn update_folder() -> PathBuf {
    if let Ok(raw) = std::env::var("NEXUS_UPDATE_DIR") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    nexus::app_support_dir().join("updates")
}

/// The small manifest kept beside the release APK.
#[derive(Clone, Debug, PartialEq)]
pub struct UpdateManifest {
    pub version_code: u64,
    pub version_name: String,
    pub size: u64,
    pub sha256: String,
}

/// The exact bytes a manifest signature covers. One function for the PC and
/// its tests; Flutter mirrors it in `lib/core/pc_update.dart`.
pub fn update_signature_payload(m: &UpdateManifest) -> String {
    format!(
        "nexus/update/v1|{}|{}|{}|{}",
        m.version_code, m.version_name, m.size, m.sha256
    )
}

fn sha256_file(path: &Path) -> Result<String, String> {
    let mut file = File::open(path).map_err(|_| "APK cannot be read".to_string())?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).map_err(|_| "APK cannot be read".to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

/// Reads and checks the PC's update folder. The APK must exist, have the
/// manifest's size and match its sha256, so a cut or damaged copy is never
/// offered to the phone.
pub fn load_update_manifest(folder: &Path) -> Result<(UpdateManifest, PathBuf), String> {
    let raw = fs::read_to_string(folder.join(UPDATE_MANIFEST_FILE))
        .map_err(|_| "no update manifest".to_string())?;
    let value: Value = serde_json::from_str(&raw).map_err(|_| "bad update manifest".to_string())?;
    let version_code = value
        .get("versionCode")
        .and_then(|v| v.as_u64())
        .filter(|v| *v > 0)
        .ok_or_else(|| "manifest versionCode is missing".to_string())?;
    let version_name = value
        .get("versionName")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| "manifest versionName is missing".to_string())?
        .to_string();
    let size = value
        .get("size")
        .and_then(|v| v.as_u64())
        .filter(|v| *v > 0)
        .ok_or_else(|| "manifest size is missing".to_string())?;
    let sha256 = value
        .get("sha256")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit()))
        .ok_or_else(|| "manifest sha256 is missing or malformed".to_string())?;
    let apk = folder.join(UPDATE_APK_FILE);
    let actual_size = fs::metadata(&apk).map_err(|_| "update APK is missing".to_string())?.len();
    if actual_size != size {
        return Err(format!(
            "update APK size {actual_size} does not match manifest {size}"
        ));
    }
    let actual_sha = sha256_file(&apk)?;
    if actual_sha != sha256 {
        return Err("update APK sha256 does not match manifest".to_string());
    }
    Ok((
        UpdateManifest {
            version_code,
            version_name,
            size,
            sha256,
        },
        apk,
    ))
}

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
    pub link_cert_fingerprint: String,
    pub update_public_key: String,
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
    hello_attempts: HashMap<IpAddr, Vec<Instant>>,
    transfer: TransferState,
    check: Option<Result<String, String>>,
    mesh: Option<MeshService>,
    mouse_send: MouseSendState,
    mouse_port_cache: HashMap<String, u16>,
    received_mice: u64,
    last_mouse: Option<(f64, f64, bool, String)>,
    received_files: Vec<(String, String, String)>,
    received_actions: Vec<String>,
    update_dir: PathBuf,
    tls_config: Option<Arc<rustls::ServerConfig>>,
    update_signing_key: SigningKey,
    /// Test only: a paired peer list instead of reading state.json.
    peer_lookup_override: Option<Vec<DeviceTarget>>,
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
        link_tls::init_provider();
        let tls_config = match link_tls::load_or_create_identity() {
            Ok(identity) => Some(link_tls::server_config(&identity)),
            Err(error) => {
                eprintln!("FILE LINK: TLS identity unavailable: {error}");
                None
            }
        };
        let update_signing_key = link_tls::load_or_create_update_signing_key();
        let shared = Arc::new(Mutex::new(Shared {
            id,
            name,
            platform,
            token,
            nonces: HashMap::new(),
            control_nonces: HashMap::new(),
            hello_attempts: HashMap::new(),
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
            update_dir: update_folder(),
            tls_config,
            update_signing_key,
            peer_lookup_override: None,
        }));
        let tls_ready = shared.lock().unwrap().tls_config.is_some();
        let listener = if tls_ready { bind_file_port() } else { None };
        cleanup_partial_uploads(&nexus::documents_dir().join("received"));
        if let Some(listener) = listener {
            let _ = listener.set_nonblocking(true);
            let shared_clone = shared.clone();
            let active = Arc::new(AtomicUsize::new(0));
            thread::spawn(move || {
                loop {
                    match listener.accept() {
                        Ok((stream, _addr)) => {
                            let shared = shared_clone.clone();
                            let active = active.clone();
                            // Over the cap: drop this TCP socket at once. The
                            // accept loop keeps running for real requests.
                            if active.fetch_add(1, Ordering::AcqRel) >= MAX_FILE_CONNECTIONS {
                                active.fetch_sub(1, Ordering::AcqRel);
                                drop(stream);
                                continue;
                            }
                            thread::spawn(move || {
                                struct Slot(Arc<AtomicUsize>);
                                impl Drop for Slot {
                                    fn drop(&mut self) {
                                        self.0.fetch_sub(1, Ordering::AcqRel);
                                    }
                                }
                                let _slot = Slot(active);
                                let config = shared.lock().unwrap().tls_config.clone();
                                let Some(config) = config else { return };
                                if let Ok(tls_stream) = link_tls::accept_tls(
                                    stream,
                                    config,
                                    FILE_HANDSHAKE_TIMEOUT,
                                    FILE_WRITE_TIMEOUT,
                                ) {
                                    serve(tls_stream, shared);
                                }
                            });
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

/// Removes hidden `.part` upload files left by a crash. Called once at
/// startup, before the listener accepts anything, so no upload is live.
fn cleanup_partial_uploads(folder: &Path) {
    let Ok(entries) = fs::read_dir(folder) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if name.ends_with(".part") {
            let _ = fs::remove_file(path);
        }
    }
}

fn serve(stream: LinkStream, shared: Arc<Mutex<Shared>>) {
    serve_with_limits(
        stream,
        shared,
        FILE_HEADER_TIMEOUT,
        UPDATE_IDLE_TIMEOUT,
        UPDATE_TOTAL_TIMEOUT,
    );
}

fn serve_with_limits(
    mut stream: LinkStream,
    shared: Arc<Mutex<Shared>>,
    header_timeout: Duration,
    update_idle: Duration,
    update_total: Duration,
) {
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 8192];
    let header_end;
    let header_started = Instant::now();
    loop {
        let remaining = header_timeout.saturating_sub(header_started.elapsed());
        if remaining.is_zero() {
            let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
            let _ = write_json(&mut stream, 408, json!({"ok":false,"error":"request timeout"}));
            // Send the response, then drain any late bytes briefly so a client
            // that writes once more after the deadline cannot turn the close
            // into an RST that discards the 408 it was just sent.
            let _ = stream.shutdown_write();
            let _ = stream.set_read_timeout(Some(Duration::from_millis(50)));
            let drain_until = Instant::now() + Duration::from_millis(250);
            let mut drain = [0u8; 1024];
            while Instant::now() < drain_until {
                match stream.read(&mut drain) {
                    Ok(0) => break,
                    Ok(_) => {}
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            || error.kind() == std::io::ErrorKind::TimedOut => {}
                    Err(_) => break,
                }
            }
            return;
        }
        let _ = stream.set_read_timeout(Some(remaining.min(FILE_HANDSHAKE_TIMEOUT)));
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
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                // The read timeout is capped by the handshake limit; keep
                // waiting until the whole-header deadline decides the request.
                continue;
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
    for field in ["x-nexus-device", "x-nexus-name", "x-nexus-filename", "x-nexus-nonce"] {
        if headers
            .get(field)
            .map(|v| v.chars().count() > MAX_PEER_FIELD_CHARS * 8)
            .unwrap_or(false)
        {
            let _ = write_json(&mut stream, 400, json!({"ok": false, "error": "field too long"}));
            return;
        }
    }
    let header = |name: &str| -> String {
        headers.get(name).cloned().unwrap_or_default()
    };
    let leftover = buf[header_end..].to_vec();

    if method == "GET" && path == "/nexus/hello" {
        let peer_ip = stream
            .peer_addr()
            .map(|addr| addr.ip())
            .unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
        let allowed = {
            let mut inner = shared.lock().unwrap();
            hello_attempt_allowed(&mut inner, peer_ip)
        };
        if !allowed {
            let _ = write_json(
                &mut stream,
                429,
                json!({"ok": false, "error": "too many hello requests"}),
            );
            return;
        }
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

    if method == "GET" && (path == UPDATE_MANIFEST_PATH || path == UPDATE_APK_PATH) {
        // No partial/range replies: any range request fails closed instead of
        // slicing the signed APK or manifest.
        if headers.contains_key("range") || headers.contains_key("if-range") {
            let _ = write_json(
                &mut stream,
                416,
                json!({"ok": false, "error": "range requests are not supported"}),
            );
            return;
        }
        if path == UPDATE_MANIFEST_PATH {
            serve_update_manifest(stream, &header, shared, update_idle, update_total);
        } else {
            serve_update_apk(stream, &header, shared, update_idle, update_total);
        }
        return;
    }

    let _ = write_json(&mut stream, 404, json!({"ok": false, "error": "not found"}));
}

/// Looks up a paired device, using the test list when one is supplied.
fn paired_peer(shared: &Arc<Mutex<Shared>>, peer_id: &str) -> Option<DeviceTarget> {
    let override_list = shared.lock().unwrap().peer_lookup_override.clone();
    match override_list {
        Some(list) => list.into_iter().find(|d| d.id == peer_id),
        None => nexus::peer_transfer_target(peer_id),
    }
}

/// Checks a signed control request for an update endpoint. Only a paired,
/// verified device may ask: an unknown device is refused, and a known device
/// must prove it holds the pairing key or this PC's transfer token.
fn accept_update_request(
    shared: &Arc<Mutex<Shared>>,
    header: &dyn Fn(&str) -> String,
    action: &str,
) -> Result<(String, String), (u16, &'static str)> {
    let sender_id = header("x-nexus-device");
    let sender_name = header("x-nexus-name");
    if sender_id.trim().is_empty() {
        return Err((401, "update needs a paired device"));
    }
    let Some(peer) = paired_peer(shared, &sender_id) else {
        return Err((403, "update is only for a paired device"));
    };
    let nonce = header("x-nexus-nonce");
    let signature = header("x-nexus-signature");
    let ts_raw = header("x-nexus-ts");
    let Ok(ts) = ts_raw.parse::<i64>() else {
        return Err((401, "update needs a verified device"));
    };
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    if (now_ms - ts).abs() > CLOCK_WINDOW_MS || nonce.is_empty() || signature.is_empty() {
        return Err((401, "update needs a verified device"));
    }
    let canonical = format!("nexus/control/v1|{sender_id}|{nonce}|{ts}|{action}");
    let own_token = shared.lock().unwrap().token.clone();
    let derived = control_key_string(&peer, &sender_id);
    let mut verified = false;
    if !own_token.is_empty() && verify_hmac(&own_token, &canonical, &signature) {
        verified = true;
    }
    if !verified {
        if let Some(key) = derived {
            verified = verify_hmac(&key, &canonical, &signature);
        }
    }
    if !verified {
        return Err((401, "update needs a verified device"));
    }
    let mut inner = shared.lock().unwrap();
    prune_control_nonces(&mut inner);
    let key = format!("{sender_id}|{nonce}");
    if inner.control_nonces.contains_key(&key) {
        return Err((401, "update request was already used"));
    }
    inner
        .control_nonces
        .insert(key, Instant::now() + Duration::from_secs(120));
    drop(inner);
    Ok((sender_id, sender_name))
}

fn serve_update_manifest(
    mut stream: LinkStream,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
    idle: Duration,
    total: Duration,
) {
    let _ = stream.set_read_timeout(Some(idle));
    let _ = stream.set_write_timeout(Some(idle));
    let started = Instant::now();
    if let Err((status, error)) = accept_update_request(&shared, header, "update_manifest") {
        let _ = write_json(&mut stream, status, json!({"ok": false, "error": error}));
        return;
    }
    let folder = shared.lock().unwrap().update_dir.clone();
    let (manifest, _apk) = match load_update_manifest(&folder) {
        Ok(found) => found,
        Err(_) => {
            let _ = write_json(
                &mut stream,
                404,
                json!({"ok": false, "error": "no update ready on this PC"}),
            );
            return;
        }
    };
    let signature = {
        let inner = shared.lock().unwrap();
        link_tls::sign_update_payload(&inner.update_signing_key, &update_signature_payload(&manifest))
    };
    let body = json!({
        "ok": true,
        "versionCode": manifest.version_code,
        "versionName": manifest.version_name,
        "size": manifest.size,
        "sha256": manifest.sha256,
        "signature": signature,
    });
    if started.elapsed() >= total {
        let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
        return;
    }
    let _ = write_json(&mut stream, 200, body);
}

fn serve_update_apk(
    mut stream: LinkStream,
    header: &dyn Fn(&str) -> String,
    shared: Arc<Mutex<Shared>>,
    idle: Duration,
    total: Duration,
) {
    let _ = stream.set_read_timeout(Some(idle));
    let _ = stream.set_write_timeout(Some(idle));
    let started = Instant::now();
    let deadline = started + total;
    if let Err((status, error)) = accept_update_request(&shared, header, "update_apk") {
        let _ = write_json(&mut stream, status, json!({"ok": false, "error": error}));
        return;
    }
    let folder = shared.lock().unwrap().update_dir.clone();
    let (manifest, apk) = match load_update_manifest(&folder) {
        Ok(found) => found,
        Err(_) => {
            let _ = write_json(
                &mut stream,
                404,
                json!({"ok": false, "error": "no update ready on this PC"}),
            );
            return;
        }
    };
    let mut file = match File::open(&apk) {
        Ok(file) => file,
        Err(_) => {
            let _ = write_json(
                &mut stream,
                404,
                json!({"ok": false, "error": "no update ready on this PC"}),
            );
            return;
        }
    };
    let headers = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.android.package-archive\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        manifest.size
    );
    if stream.write_all(headers.as_bytes()).is_err() {
        return;
    }
    let mut buf = [0u8; 64 * 1024];
    loop {
        let remaining = total.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
            return;
        }
        // Each blocking write also waits at most the idle limit, and never
        // past the total deadline.
        let _ = stream.set_write_timeout(Some(remaining.min(idle)));
        match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if stream.write_all_bounded(&buf[..n], idle, deadline).is_err() {
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
                    return;
                }
            }
            Err(_) => {
                let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
                return;
            }
        }
    }
    let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
}

fn accept_ping(
    mut stream: LinkStream,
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
    mut stream: LinkStream,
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
    eprintln!("NEXUS mouse: received path={path}");
    let _ = write_json(&mut stream, 200, json!({"ok": true}));
}

/// The received spoken desktop command endpoint: `/nexus/action`, signed with
/// the same per-pair control key or transfer token as Flutter, and refused
/// unless the sender is verified and this PC's owner allowed it to control the
/// PC. The command line is queued for the desktop-action router in the app.
fn accept_action(
    mut stream: LinkStream,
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
    eprintln!("NEXUS action: received path={path}");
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
    mut stream: LinkStream,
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
        let expiry = shared.lock().unwrap().nonces.get(&nonce).copied();
        if expiry.map(|e| e > Instant::now()).unwrap_or(false) {
            if let Some(size) = size {
                let name = safe_name(&raw_name);
                let canonical = format!("nexus/transfer/v1|{sender_id}|{nonce}|{name}|{size}");
                authorised = verify_hmac(&expected, &canonical, &signature);
            }
            // Consume the nonce only after a valid signature, so a forged
            // request cannot burn a nonce for the real sender.
            if authorised {
                shared.lock().unwrap().nonces.remove(&nonce);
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
    if length > MAX_UPLOAD_BYTES {
        let _ = write_json(
            &mut stream,
            413,
            json!({"ok": false, "error": "file too large"}),
        );
        return;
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
    let target_name = format!("{}-{}", timestamp_stamp(), name);
    let target = folder.join(&target_name);
    let (temp_path, mut file) = match create_upload_temp(&folder, &target_name) {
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

/// Creates a new, unpredictable, non-symlink temporary file in `folder`.
/// `create_new` fails on any existing path (including a symlink), so a
/// planted link cannot redirect the upload to another file.
fn create_upload_temp(folder: &Path, target_name: &str) -> std::io::Result<(PathBuf, File)> {
    for _ in 0..8 {
        let mut bytes = [0u8; 8];
        OsRng.fill_bytes(&mut bytes);
        let suffix = URL_SAFE_NO_PAD.encode(bytes);
        let path = folder.join(format!(".{target_name}.{suffix}.part"));
        match create_new_temp_at(&path) {
            Ok(file) => return Ok((path, file)),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "could not create upload temp file",
    ))
}

fn create_new_temp_at(path: &Path) -> std::io::Result<File> {
    OpenOptions::new().write(true).create_new(true).open(path)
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
    let Some((hello, used_port)) = hello_dial(&address, target.port, &target.id, &target.link_cert_fingerprint) else {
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
    let Ok(mut stream) = connect_peer(&address, used_port, Duration::from_secs(3), &target.link_cert_fingerprint) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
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
    let Some((_hello, port)) = hello_dial(&address, target.port, &target.id, &target.link_cert_fingerprint) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
    let Ok(mut stream) = connect_peer(&address, port, PROBE_TIMEOUT, &target.link_cert_fingerprint) else {
        return Err(format!(
            "{} isn't reachable — check it is on this network and Nexus is open there.",
            target.name
        ));
    };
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
        None => match hello_dial(&address, target.port, &target.id, &target.link_cert_fingerprint) {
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
    let Ok(mut stream) = connect_peer(&address, port, PROBE_TIMEOUT, &target.link_cert_fingerprint) else {
        shared.lock().unwrap().mouse_port_cache.remove(&cache_key);
        return fail(None);
    };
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

fn hello_dial(address: &str, stored_port: u16, expected_id: &str, pin: &str) -> Option<(Hello, u16)> {
    let mut ports = vec![stored_port, 51821, 51820];
    let mut seen = Vec::new();
    ports.retain(|p| *p > 0 && !seen.contains(p) && { seen.push(*p); true });
    for port in ports {
        if let Some(hello) = hello_at(address, port, pin) {
            if !hello.device_id.is_empty() && hello.device_id != expected_id {
                continue;
            }
            return Some((hello, port));
        }
    }
    None
}

fn hello_at(address: &str, port: u16, pin: &str) -> Option<Hello> {
    let mut stream = connect_peer(address, port, PROBE_TIMEOUT, pin).ok()?;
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

/// TCP + pinned TLS to a paired peer. A wrong, unknown or empty pin fails the
/// handshake and is reported like an unreachable peer.
fn connect_peer(address: &str, port: u16, timeout: Duration, pin: &str) -> Result<LinkStream, String> {
    let tcp = connect_addr(address, port, timeout).map_err(|_| "connect failed".to_string())?;
    link_tls::connect_tls(tcp, pin, "nexus-peer", timeout, timeout)
}

fn write_json(stream: &mut LinkStream, status: u16, body: Value) -> std::io::Result<()> {
    let text = body.to_string();
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        413 => "Payload Too Large",
        408 => "Request Timeout",
        416 => "Range Not Satisfiable",
        429 => "Too Many Requests",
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

fn hello_attempt_allowed(inner: &mut Shared, ip: IpAddr) -> bool {
    let now = Instant::now();
    inner.hello_attempts.retain(|_, times| {
        times.retain(|at| now.duration_since(*at) < HELLO_RATE_WINDOW);
        !times.is_empty()
    });
    if !inner.hello_attempts.contains_key(&ip)
        && inner.hello_attempts.len() >= MAX_HELLO_SOURCES
    {
        return false;
    }
    let attempts = inner.hello_attempts.entry(ip).or_default();
    if attempts.len() >= MAX_HELLO_PER_IP {
        return false;
    }
    attempts.push(now);
    true
}

fn prune_nonces(inner: &mut Shared) {
    let now = Instant::now();
    inner.nonces.retain(|_, expiry| *expiry > now);
    // An unauthenticated /nexus/hello mints a nonce. Keep the table bounded
    // so a LAN flood cannot grow memory without limit; evict the oldest
    // pending nonce when full.
    while inner.nonces.len() >= MAX_TRANSFER_NONCES {
        let Some(oldest) = inner
            .nonces
            .iter()
            .min_by_key(|(_, expiry)| **expiry)
            .map(|(key, _)| key.clone())
        else {
            break;
        };
        inner.nonces.remove(&oldest);
    }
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

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_update_dir(bytes: &[u8], version_code: u64) -> PathBuf {
        let unique = format!(
            "nexus-update-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        );
        let dir = std::env::temp_dir().join(unique);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(UPDATE_APK_FILE), bytes).unwrap();
        let sha = sha256_file(&dir.join(UPDATE_APK_FILE)).unwrap();
        let manifest = json!({
            "versionCode": version_code,
            "versionName": "1.3.0",
            "size": bytes.len(),
            "sha256": sha,
        });
        fs::write(dir.join(UPDATE_MANIFEST_FILE), manifest.to_string()).unwrap();
        // The PC keeps the update manifest and APK owner-only; all update
        // endpoint tests therefore prove serving works with 0600 files.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in [UPDATE_MANIFEST_FILE, UPDATE_APK_FILE] {
                let path = dir.join(name);
                let mut perms = fs::metadata(&path).unwrap().permissions();
                perms.set_mode(0o600);
                fs::set_permissions(&path, perms).unwrap();
            }
        }
        dir
    }

    fn test_identity() -> link_tls::LinkIdentity {
        use std::sync::OnceLock;
        static ONCE: OnceLock<link_tls::LinkIdentity> = OnceLock::new();
        ONCE.get_or_init(|| {
            let dir = std::env::temp_dir().join(format!("nexus-test-tls-{}", std::process::id()));
            link_tls::load_or_create_identity_at(&dir).expect("test TLS identity")
        })
        .clone()
    }

    fn test_signing_key(dir: &Path) -> SigningKey {
        link_tls::load_or_create_update_signing_key_at(&dir.join("update_signing.key"))
    }

    fn test_shared(dir: &Path) -> Arc<Mutex<Shared>> {
        let identity = test_identity();
        let peer = DeviceTarget {
            id: "phone-1".to_string(),
            name: "TV phone".to_string(),
            addresses: vec!["127.0.0.1".to_string()],
            port: 0,
            token: "pc-token-for-test".to_string(),
            pairing_secret: "test-key".to_string(),
            link_cert_fingerprint: String::new(),
            update_public_key: String::new(),
        };
        Arc::new(Mutex::new(Shared {
            id: "pc-1".to_string(),
            name: "TV PC".to_string(),
            platform: "linux".to_string(),
            token: "pc-token-for-test".to_string(),
            nonces: HashMap::new(),
            control_nonces: HashMap::new(),
            hello_attempts: HashMap::new(),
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
            mesh: None,
            mouse_send: MouseSendState {
                busy: false,
                result: None,
            },
            mouse_port_cache: HashMap::new(),
            received_mice: 0,
            last_mouse: None,
            received_files: Vec::new(),
            received_actions: Vec::new(),
            update_dir: dir.to_path_buf(),
            tls_config: Some(link_tls::server_config(&identity)),
            update_signing_key: test_signing_key(dir),
            peer_lookup_override: Some(vec![peer]),
        }))
    }

    fn spawn_server(shared: Arc<Mutex<Shared>>) -> u16 {
        spawn_server_with_limits(
            shared,
            FILE_HEADER_TIMEOUT,
            UPDATE_IDLE_TIMEOUT,
            UPDATE_TOTAL_TIMEOUT,
        )
    }

    fn spawn_server_with_limits(
        shared: Arc<Mutex<Shared>>,
        header_timeout: Duration,
        update_idle: Duration,
        update_total: Duration,
    ) -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let active = Arc::new(AtomicUsize::new(0));
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let shared = shared.clone();
                let active = active.clone();
                if active.fetch_add(1, Ordering::AcqRel) >= MAX_FILE_CONNECTIONS {
                    active.fetch_sub(1, Ordering::AcqRel);
                    drop(stream);
                    continue;
                }
                thread::spawn(move || {
                    struct Slot(Arc<AtomicUsize>);
                    impl Drop for Slot {
                        fn drop(&mut self) {
                            self.0.fetch_sub(1, Ordering::AcqRel);
                        }
                    }
                    let _slot = Slot(active);
                    let config = shared.lock().unwrap().tls_config.clone().unwrap();
                    if let Ok(tls) = link_tls::accept_tls(
                        stream,
                        config,
                        FILE_HANDSHAKE_TIMEOUT,
                        FILE_WRITE_TIMEOUT,
                    ) {
                        serve_with_limits(tls, shared, header_timeout, update_idle, update_total);
                    }
                });
            }
        });
        port
    }

    /// Opens a TLS connection pinned to the test server's certificate.
    fn test_tls(port: u16) -> LinkStream {
        let tcp = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let identity = test_identity();
        link_tls::connect_tls(
            tcp,
            &identity.fingerprint,
            "nexus-pc",
            Duration::from_secs(5),
            Duration::from_secs(5),
        )
        .expect("pinned TLS connection")
    }

    fn send_raw_tls(port: u16, request: &str) -> Vec<u8> {
        let mut stream = test_tls(port);
        stream.write_all(request.as_bytes()).unwrap();
        let mut out = Vec::new();
        stream.read_to_end(&mut out).unwrap();
        out
    }

    fn request_extra(
        port: u16,
        path: &str,
        peer_id: &str,
        token: &str,
        nonce: &str,
        action: &str,
        signed: bool,
        extra_headers: &str,
    ) -> (u16, Vec<u8>) {
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let mut headers = format!(
            "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: {peer_id}\r\nx-nexus-name: Phone\r\n{extra_headers}"
        );
        if signed {
            let canonical = format!("nexus/control/v1|{peer_id}|{nonce}|{ts}|{action}");
            let signature = hmac_b64(token, &canonical);
            headers.push_str(&format!(
                "x-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {signature}\r\n"
            ));
        }
        headers.push_str("\r\n");
        let mut stream = test_tls(port);
        stream.write_all(headers.as_bytes()).unwrap();
        let mut out = Vec::new();
        stream.read_to_end(&mut out).unwrap();
        let split = find_subslice(&out, b"\r\n\r\n").unwrap_or(out.len());
        let status = String::from_utf8_lossy(&out[..split])
            .lines()
            .next()
            .unwrap_or("")
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        (status, out[split + 4..].to_vec())
    }

    fn request(
        port: u16,
        path: &str,
        peer_id: &str,
        token: &str,
        nonce: &str,
        action: &str,
        signed: bool,
    ) -> (u16, Vec<u8>) {
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let mut headers = format!(
            "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: {peer_id}\r\nx-nexus-name: Phone\r\n"
        );
        if signed {
            let canonical = format!("nexus/control/v1|{peer_id}|{nonce}|{ts}|{action}");
            let signature = hmac_b64(token, &canonical);
            headers.push_str(&format!(
                "x-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {signature}\r\n"
            ));
        }
        headers.push_str("\r\n");
        let mut stream = test_tls(port);
        stream.write_all(headers.as_bytes()).unwrap();
        let mut out = Vec::new();
        stream.read_to_end(&mut out).unwrap();
        let split = find_subslice(&out, b"\r\n\r\n").unwrap_or(out.len());
        let status = String::from_utf8_lossy(&out[..split])
            .lines()
            .next()
            .unwrap_or("")
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        let body = if split < out.len() {
            out[split + 4..].to_vec()
        } else {
            Vec::new()
        };
        (status, body)
    }

    #[test]
    fn plain_http_to_tls_port_gets_nothing_useful() {
        let dir = temp_update_dir(b"x", 200);
        let port = spawn_server(test_shared(&dir));
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_millis(600)))
            .unwrap();
        let _ = stream.write_all(
            b"GET /nexus/hello HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        );
        let mut out = Vec::new();
        let _ = stream.read_to_end(&mut out);
        let text = String::from_utf8_lossy(&out);
        assert!(!text.contains("200 OK"), "plain HTTP must not reach a handler");
        assert!(!text.contains("\"nonce\""), "plain HTTP must get no hello body");
        let mut manifest = TcpStream::connect(("127.0.0.1", port)).unwrap();
        manifest
            .set_read_timeout(Some(Duration::from_millis(600)))
            .unwrap();
        let _ = manifest.write_all(
            b"GET /nexus/update/manifest HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        );
        let mut mout = Vec::new();
        let _ = manifest.read_to_end(&mut mout);
        assert!(!String::from_utf8_lossy(&mout).contains("versionCode"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wrong_or_unknown_certificate_pin_is_rejected() {
        let dir = temp_update_dir(b"x", 200);
        let port = spawn_server(test_shared(&dir));
        let tcp = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let bad_pin = "0".repeat(64);
        assert!(
            link_tls::connect_tls(
                tcp,
                &bad_pin,
                "nexus-pc",
                Duration::from_secs(2),
                Duration::from_secs(2),
            )
            .is_err(),
            "a wrong pinned certificate must be refused"
        );
        // A valid certificate for a different device (different identity) is
        // also refused even when it is a well-formed self-signed cert.
        let other_dir = std::env::temp_dir().join(format!(
            "nexus-test-other-tls-{}",
            std::process::id()
        ));
        let other = link_tls::load_or_create_identity_at(&other_dir).unwrap();
        assert_ne!(other.fingerprint, test_identity().fingerprint);
        let tcp2 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        // Pin the other device's fingerprint against this server: mismatch.
        assert!(link_tls::connect_tls(
            tcp2,
            &other.fingerprint,
            "nexus-pc",
            Duration::from_secs(2),
            Duration::from_secs(2),
        )
        .is_err());
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&other_dir);
    }

    #[test]
    fn update_signing_key_is_separate_0600_and_signature_verifies() {
        use ed25519_dalek::{Signature, Verifier, VerifyingKey};
        let dir = temp_update_dir(b"x", 200);
        let key_path = dir.join("update_signing.key");
        let key = link_tls::load_or_create_update_signing_key_at(&key_path);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&key_path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "update signing key must be 0600");
        }
        let pubkey = link_tls::update_public_key_b64(&key);
        assert_eq!(pubkey.len(), 44, "raw Ed25519 public key is 32 bytes base64");
        let payload = "nexus/update/v1|199|1.3.0|14|abc";
        let sig_b64 = link_tls::sign_update_payload(&key, payload);
        let sig_bytes = STANDARD.decode(sig_b64).unwrap();
        let sig = Signature::from_slice(&sig_bytes).unwrap();
        let pub_bytes = STANDARD.decode(&pubkey).unwrap();
        let mut raw = [0u8; 32];
        raw.copy_from_slice(&pub_bytes);
        let verifying = VerifyingKey::from_bytes(&raw).unwrap();
        assert!(verifying.verify(payload.as_bytes(), &sig).is_ok());
        assert!(verifying.verify(b"other payload", &sig).is_err());
        assert_ne!(pubkey, "pc-token-for-test");
        // Reloading the same file gives the same key.
        let again = link_tls::load_or_create_update_signing_key_at(&key_path);
        assert_eq!(link_tls::update_public_key_b64(&again), pubkey);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn manifest_accepts_matching_apk_and_rejects_mismatch() {
        let dir = temp_update_dir(b"real-apk-bytes", 199);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in [UPDATE_MANIFEST_FILE, UPDATE_APK_FILE] {
                let mode = fs::metadata(dir.join(name)).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{name} must be 0600");
            }
        }
        let (manifest, apk) = load_update_manifest(&dir).unwrap();
        assert_eq!(manifest.version_code, 199);
        assert_eq!(manifest.version_name, "1.3.0");
        assert_eq!(manifest.size, 14);
        assert_eq!(apk, dir.join(UPDATE_APK_FILE));
        // A different byte in the APK must fail the hash check.
        fs::write(dir.join(UPDATE_APK_FILE), b"real-apk-byteX").unwrap();
        assert!(load_update_manifest(&dir).is_err());
        // A cut file must fail the size check.
        fs::write(dir.join(UPDATE_APK_FILE), b"short").unwrap();
        assert!(load_update_manifest(&dir).is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_endpoints_serve_only_signed_paired_devices() {
        let bytes = b"fake-apk-payload-0123456789";
        let dir = temp_update_dir(bytes, 199);
        let port = spawn_server(test_shared(&dir));

        // Normal request: manifest is signed by the PC's transfer token.
        let (status, body) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "phone-1",
            "pc-token-for-test",
            "nonce-manifest-1",
            "update_manifest",
            true,
        );
        assert_eq!(status, 200);
        let value: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(value["versionCode"], 199);
        assert_eq!(value["versionName"], "1.3.0");
        let manifest = UpdateManifest {
            version_code: 199,
            version_name: "1.3.0".to_string(),
            size: bytes.len() as u64,
            sha256: sha256_file(&dir.join(UPDATE_APK_FILE)).unwrap(),
        };
        let signing_key = test_signing_key(&dir);
        let expected_sig = link_tls::sign_update_payload(&signing_key, &update_signature_payload(&manifest));
        assert_eq!(value["signature"], expected_sig);
        // The manifest must NOT verify with the shared transfer token HMAC.
        assert_ne!(value["signature"], hmac_b64("pc-token-for-test", &update_signature_payload(&manifest)));
        assert_ne!(link_tls::update_public_key_b64(&signing_key), "pc-token-for-test");

        // The APK request returns the exact bytes.
        let (status, apk) = request(
            port,
            UPDATE_APK_PATH,
            "phone-1",
            "pc-token-for-test",
            "nonce-apk-1",
            "update_apk",
            true,
        );
        assert_eq!(status, 200);
        assert_eq!(apk, bytes);

        // Unknown sender: refused as not paired.
        let (status, _) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "stranger",
            "pc-token-for-test",
            "nonce-stranger",
            "update_manifest",
            true,
        );
        assert_eq!(status, 403);

        // Known sender without proof: refused.
        let (status, _) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "phone-1",
            "pc-token-for-test",
            "nonce-unsigned",
            "update_manifest",
            false,
        );
        assert_eq!(status, 401);

        // A replayed nonce is refused.
        let (status, _) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "phone-1",
            "pc-token-for-test",
            "nonce-manifest-1",
            "update_manifest",
            true,
        );
        assert_eq!(status, 401);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn forged_file_upload_does_not_burn_nonce() {
        let dir = temp_update_dir(b"x", 199);
        let shared = test_shared(&dir);
        let nonce = "nonce-not-burned";
        shared
            .lock()
            .unwrap()
            .nonces
            .insert(nonce.to_string(), Instant::now() + TRANSFER_NONCE_VALIDITY);
        let port = spawn_server(shared.clone());
        let body = b"hello";
        let request = format!(
            "POST /nexus/file HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: {}\r\nx-nexus-device: phone-1\r\nx-nexus-name: Phone\r\nx-nexus-nonce: {nonce}\r\nx-nexus-signature: forged\r\nx-nexus-filename: a.txt\r\nx-nexus-size: {}\r\n\r\n",
            body.len(),
            body.len()
        );
        let mut stream = test_tls(port);
        stream.write_all(request.as_bytes()).unwrap();
        stream.write_all(body).unwrap();
        let mut out = Vec::new();
        stream.read_to_end(&mut out).unwrap();
        let status: u16 = String::from_utf8_lossy(&out)
            .lines()
            .next()
            .and_then(|line| line.split_whitespace().nth(1))
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        assert_eq!(status, 401);
        assert!(
            shared.lock().unwrap().nonces.contains_key(nonce),
            "a forged upload must not consume the sender's nonce"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_replay_and_clock_skew_are_rejected() {
        let bytes = b"fake-apk-payload-0123456789";
        let dir = temp_update_dir(bytes, 199);
        let port = spawn_server(test_shared(&dir));
        let send_at = |nonce: &str, ts: i64, action: &str, sign_nonce: &str| -> u16 {
            let canonical =
                format!("nexus/control/v1|phone-1|{sign_nonce}|{ts}|{action}");
            let signature = hmac_b64("pc-token-for-test", &canonical);
            let path = if action == "update_apk" {
                UPDATE_APK_PATH
            } else {
                UPDATE_MANIFEST_PATH
            };
            let request = format!(
                "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: phone-1\r\nx-nexus-name: Phone\r\nx-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {signature}\r\n\r\n"
            );
            let out = send_raw_tls(port, &request);
            String::from_utf8_lossy(&out)
                .lines()
                .next()
                .unwrap_or("")
                .split_whitespace()
                .nth(1)
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(0)
        };
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        // A clock jump more than two minutes is refused cleanly, both ways.
        assert_eq!(send_at("clock-old", now_ms - CLOCK_WINDOW_MS - 1000, "update_manifest", "clock-old"), 401);
        assert_eq!(send_at("clock-new", now_ms + CLOCK_WINDOW_MS + 1000, "update_manifest", "clock-new"), 401);
        // Captured request replay: exact replay and same signature with a
        // fresh nonce are both refused.
        assert_eq!(send_at("captured-1", now_ms, "update_manifest", "captured-1"), 200);
        assert_eq!(send_at("captured-1", now_ms, "update_manifest", "captured-1"), 401);
        assert_eq!(send_at("captured-2", now_ms, "update_manifest", "captured-1"), 401);
        // A different action with the captured nonce is also refused.
        assert_eq!(send_at("captured-1", now_ms, "update_apk", "captured-1"), 401);
        // A fresh nonce with its own signature works.
        assert_eq!(send_at("fresh-1", now_ms, "update_manifest", "fresh-1"), 200);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_endpoint_reports_no_update_when_folder_is_empty() {
        let unique = format!("nexus-update-empty-{}", std::process::id());
        let dir = std::env::temp_dir().join(unique);
        fs::create_dir_all(&dir).unwrap();
        let port = spawn_server(test_shared(&dir));
        let (status, body) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "phone-1",
            "pc-token-for-test",
            "nonce-empty",
            "update_manifest",
            true,
        );
        assert_eq!(status, 404);
        let value: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(value["error"], "no update ready on this PC");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn hello_nonces_are_bounded_under_a_flood() {
        let dir = temp_update_dir(b"x", 200);
        let shared = test_shared(&dir);
        let port = spawn_server(shared.clone());
        let mut ok = 0;
        let mut limited = 0;
        for _ in 0..(MAX_TRANSFER_NONCES * 2 + 16) {
            let response = String::from_utf8_lossy(&send_raw_tls(
                port,
                "GET /nexus/hello HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            ))
            .to_string();
            if response.contains("200 OK") {
                ok += 1;
            } else if response.contains("429 Too Many Requests") {
                limited += 1;
            } else {
                panic!("unexpected hello response: {response}");
            }
        }
        assert_eq!(ok, MAX_HELLO_PER_IP, "one address should get only its burst");
        assert!(limited > 0, "a burst from one address must be rate limited");
        let count = shared.lock().unwrap().nonces.len();
        assert!(count <= MAX_TRANSFER_NONCES, "nonce table grew to {count}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn hello_rate_limit_is_per_ip_and_keeps_the_table_bounded() {
        let dir = temp_update_dir(b"x", 200);
        let shared = test_shared(&dir);
        {
            let mut inner = shared.lock().unwrap();
            let one = IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1));
            for _ in 0..MAX_HELLO_PER_IP {
                assert!(hello_attempt_allowed(&mut inner, one));
            }
            assert!(!hello_attempt_allowed(&mut inner, one), "one address stayed allowed");
            // The same burst spread over several addresses: each gets its own
            // allowance, then is limited without affecting the others.
            for i in 2..=6u8 {
                let ip = IpAddr::V4(Ipv4Addr::new(10, 0, 0, i));
                for _ in 0..MAX_HELLO_PER_IP {
                    assert!(hello_attempt_allowed(&mut inner, ip), "address {i} was limited early");
                }
                assert!(!hello_attempt_allowed(&mut inner, ip), "address {i} was not limited");
            }
            assert!(inner.hello_attempts.len() <= MAX_HELLO_SOURCES);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn upload_over_limit_is_rejected_before_writing() {
        let dir = temp_update_dir(b"x", 200);
        let shared = test_shared(&dir);
        let token = "pc-token-for-test";
        let nonce = "huge-upload-nonce";
        shared
            .lock()
            .unwrap()
            .nonces
            .insert(nonce.to_string(), Instant::now() + TRANSFER_NONCE_VALIDITY);
        let size = MAX_UPLOAD_BYTES + 1;
        let canonical = format!("nexus/transfer/v1|phone-1|{nonce}|huge.bin|{size}");
        let signature = hmac_b64(token, &canonical);
        let headers: HashMap<&str, String> = HashMap::from([
            ("x-nexus-device", "phone-1".to_string()),
            ("x-nexus-name", "Phone".to_string()),
            ("x-nexus-nonce", nonce.to_string()),
            ("x-nexus-signature", signature),
            ("x-nexus-filename", "huge.bin".to_string()),
            ("x-nexus-size", size.to_string()),
            ("content-length", size.to_string()),
        ]);
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let mut client = TcpStream::connect(addr).unwrap();
        let (server, _) = listener.accept().unwrap();
        accept_file(
            LinkStream::plain(server.try_clone().unwrap()).unwrap(),
            Vec::new(),
            &|name: &str| headers.get(name).cloned().unwrap_or_default(),
            shared.clone(),
        );
        let _ = server.shutdown(std::net::Shutdown::Both);
        let mut out = Vec::new();
        client.read_to_end(&mut out).unwrap();
        let status: u16 = String::from_utf8_lossy(&out)
            .lines()
            .next()
            .and_then(|line| line.split_whitespace().nth(1))
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        assert_eq!(status, 413);
        assert!(shared.lock().unwrap().received_files.is_empty());
        let _ = server.shutdown(std::net::Shutdown::Both);
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn upload_temp_never_follows_a_symlink() {
        let root = std::env::temp_dir().join(format!("nexus-symlink-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let outside = root.join("outside.txt");
        fs::write(&outside, b"ORIGINAL").unwrap();
        let link = root.join("symlink.part");
        std::os::unix::fs::symlink(&outside, &link).unwrap();
        assert!(create_new_temp_at(&link).is_err());
        assert_eq!(fs::read(&outside).unwrap(), b"ORIGINAL");
        let folder = root.join("received");
        fs::create_dir_all(&folder).unwrap();
        let (temp, file) = create_upload_temp(&folder, "name.txt").unwrap();
        assert!(temp.file_name().unwrap().to_string_lossy().starts_with(".name.txt."));
        drop(file);
        fs::remove_file(&temp).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn safe_name_keeps_traversal_and_device_paths_inside_received() {
        for raw in [
            "../evil.txt",
            "..%2f..%2fevil.txt",
            "%2e%2e%2fevil.txt",
            "..\\..\\evil.txt",
            "....//evil.txt",
            "/dev/zero",
            "../../../../dev/zero",
            "..／..／evil.txt",
        ] {
            let name = safe_name(raw);
            assert!(!name.is_empty(), "{raw}");
            assert!(!name.contains('/') && !name.contains('\\'), "{raw} -> {name}");
            assert!(!name.starts_with('.'), "{raw} -> {name}");
            assert_ne!(name, ".");
        }
    }
    #[test]
    fn stale_part_uploads_are_removed_on_startup_cleanup() {
        let dir = std::env::temp_dir().join(format!(
            "nexus-part-cleanup-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(".name.abc.part"), b"half").unwrap();
        fs::write(dir.join("keep.txt"), b"keep").unwrap();
        cleanup_partial_uploads(&dir);
        assert!(!dir.join(".name.abc.part").exists());
        assert!(dir.join("keep.txt").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn slow_handshakes_are_capped_and_server_answers_after_timeout() {
        let bytes = b"fake-apk-payload-0123456789";
        let dir = temp_update_dir(bytes, 199);
        let port = spawn_server(test_shared(&dir));
        let mut slow: Vec<TcpStream> = Vec::new();
        // Fill all but one slot with sockets that never send ClientHello.
        for _ in 0..(MAX_FILE_CONNECTIONS - 1) {
            slow.push(TcpStream::connect(("127.0.0.1", port)).unwrap());
        }
        thread::sleep(Duration::from_millis(80));
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let canonical = format!("nexus/control/v1|phone-1|slow-ok|{ts}|update_manifest");
        let sig = hmac_b64("pc-token-for-test", &canonical);
        let req = format!(
            "GET {UPDATE_MANIFEST_PATH} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: phone-1\r\nx-nexus-name: Phone\r\nx-nexus-nonce: slow-ok\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {sig}\r\n\r\n"
        );
        let out = send_raw_tls(port, &req);
        assert!(String::from_utf8_lossy(&out).starts_with("HTTP/1.1 200"));
        // Push the listener past its cap; it must close the overflow sockets,
        // time out the stalled handshakes, and answer a real request again.
        for _ in 0..6 {
            slow.push(TcpStream::connect(("127.0.0.1", port)).unwrap());
        }
        thread::sleep(FILE_HANDSHAKE_TIMEOUT + Duration::from_secs(1));
        drop(slow);
        let ts2 = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let canonical2 = format!("nexus/control/v1|phone-1|slow-after|{ts2}|update_manifest");
        let sig2 = hmac_b64("pc-token-for-test", &canonical2);
        let req2 = format!(
            "GET {UPDATE_MANIFEST_PATH} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: phone-1\r\nx-nexus-name: Phone\r\nx-nexus-nonce: slow-after\r\nx-nexus-ts: {ts2}\r\nx-nexus-signature: {sig2}\r\n\r\n"
        );
        let out2 = send_raw_tls(port, &req2);
        assert!(
            String::from_utf8_lossy(&out2).starts_with("HTTP/1.1 200"),
            "server did not recover after slow handshakes: {}",
            String::from_utf8_lossy(&out2)
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_range_requests_fail_closed() {
        let bytes = b"fake-apk-payload-0123456789";
        let dir = temp_update_dir(bytes, 199);
        let port = spawn_server(test_shared(&dir));
        for (path, action, nonce) in [
            (UPDATE_MANIFEST_PATH, "update_manifest", "range-manifest"),
            (UPDATE_APK_PATH, "update_apk", "range-apk"),
        ] {
            let (status, body) = request_extra(
                port,
                path,
                "phone-1",
                "pc-token-for-test",
                nonce,
                action,
                true,
                "Range: bytes=0-3\r\n",
            );
            assert_eq!(status, 416, "a range request must fail closed: {path}");
            let value: Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(value["ok"], false);
            assert!(value["error"].as_str().unwrap_or("").contains("range"));
        }
        // An ordinary request still serves the whole APK.
        let (status, apk) = request(
            port,
            UPDATE_APK_PATH,
            "phone-1",
            "pc-token-for-test",
            "range-free-apk",
            "update_apk",
            true,
        );
        assert_eq!(status, 200);
        assert_eq!(apk, bytes);
        let _ = fs::remove_dir_all(&dir);
    }

    fn signed_update_request(port: u16, nonce: &str, path: &str, action: &str) -> LinkStream {
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let canonical = format!("nexus/control/v1|phone-1|{nonce}|{ts}|{action}");
        let sig = hmac_b64("pc-token-for-test", &canonical);
        let req = format!(
            "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nx-nexus-device: phone-1\r\nx-nexus-name: Phone\r\nx-nexus-nonce: {nonce}\r\nx-nexus-ts: {ts}\r\nx-nexus-signature: {sig}\r\n\r\n"
        );
        let mut stream = test_tls(port);
        stream.write_all(req.as_bytes()).unwrap();
        stream
    }

    fn read_header_until_headers_end(stream: &mut LinkStream) -> String {
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut out = Vec::new();
        let mut b = [0u8; 1];
        while !out.ends_with(b"\r\n\r\n") {
            let n = stream.read(&mut b).expect("header read");
            if n == 0 {
                panic!("closed before end of headers: {}", String::from_utf8_lossy(&out));
            }
            out.push(b[0]);
        }
        String::from_utf8_lossy(&out).to_string()
    }

    fn drain_until_closed(mut stream: LinkStream, wait: Duration, limit: Duration) -> (usize, Duration) {
        let started = Instant::now();
        thread::sleep(wait);
        stream.set_read_timeout(Some(Duration::from_millis(250))).unwrap();
        let mut total = 0usize;
        let mut buf = [0u8; 4096];
        loop {
            if started.elapsed() > limit {
                panic!("stalled download stayed open past {:?}", limit);
            }
            match stream.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => total += n,
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut =>
                {
                    continue;
                }
                Err(_) => break,
            }
        }
        (total, started.elapsed())
    }

    #[test]
    fn slow_header_drip_is_capped_and_server_answers_again() {
        let dir = temp_update_dir(b"fake-apk-payload-0123456789", 200);
        let port = spawn_server_with_limits(
            test_shared(&dir),
            Duration::from_millis(500),
            Duration::from_secs(2),
            Duration::from_secs(5),
        );
        let mut stream = test_tls(port);
        stream.set_read_timeout(Some(Duration::from_millis(80))).unwrap();
        let payload = b"GET /nexus/update/apk HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        let started = Instant::now();
        let mut sent = 0usize;
        let mut reply: Vec<u8> = Vec::new();
        for byte in payload.iter() {
            if stream.write_all(&[*byte]).is_err() {
                break;
            }
            sent += 1;
            thread::sleep(Duration::from_millis(120));
            let mut b = [0u8; 128];
            match stream.read(&mut b) {
                Ok(0) => break,
                Ok(n) => {
                    reply.extend_from_slice(&b[..n]);
                    if reply.windows(4).any(|w| w == b"\r\n\r\n") {
                        break;
                    }
                }
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut =>
                {
                    continue;
                }
                Err(_) => break,
            }
        }
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "slow header drip held the slot for {:?}",
            started.elapsed()
        );
        assert!(
            sent < payload.len(),
            "server accepted the whole slow-dripped header"
        );
        if !reply.is_empty() {
            assert!(
                String::from_utf8_lossy(&reply).starts_with("HTTP/1.1 408"),
                "slow header should end with 408: {}",
                String::from_utf8_lossy(&reply)
            );
        }
        let (status, body) = request(
            port,
            UPDATE_MANIFEST_PATH,
            "phone-1",
            "pc-token-for-test",
            "after-slow-header",
            "update_manifest",
            true,
        );
        assert_eq!(status, 200);
        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap()["versionCode"], 200);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stalled_update_downloads_hit_idle_and_total_timeouts() {
        let bytes = vec![0x5Au8; 64 * 1024 * 1024];
        let dir = temp_update_dir(&bytes, 201);

        // Idle guard: stop reading after the headers; the server write blocks
        // and must give up after the idle limit, not hold the connection.
        let idle_port = spawn_server_with_limits(
            test_shared(&dir),
            Duration::from_secs(2),
            Duration::from_millis(300),
            Duration::from_secs(5),
        );
        let mut idle_stream = signed_update_request(
            idle_port,
            "idle-test",
            UPDATE_APK_PATH,
            "update_apk",
        );
        let header = read_header_until_headers_end(&mut idle_stream);
        assert!(header.starts_with("HTTP/1.1 200"), "{header}");
        let (idle_bytes, idle_elapsed) =
            drain_until_closed(idle_stream, Duration::from_millis(900), Duration::from_secs(3));
        assert!(
            idle_elapsed < Duration::from_secs(2),
            "idle-timeout download stayed open {:?}",
            idle_elapsed
        );
        assert!(
            idle_bytes < bytes.len(),
            "stalled reader received {idle_bytes} of {} in {:?} despite idle timeout",
            bytes.len(),
            idle_elapsed
        );

        // Total guard: with a shorter total deadline than idle, a stalled
        // write must be capped by the remaining total time.
        let total_port = spawn_server_with_limits(
            test_shared(&dir),
            Duration::from_secs(2),
            Duration::from_secs(10),
            Duration::from_millis(500),
        );
        let mut total_stream = signed_update_request(
            total_port,
            "total-test",
            UPDATE_APK_PATH,
            "update_apk",
        );
        let header = read_header_until_headers_end(&mut total_stream);
        assert!(header.starts_with("HTTP/1.1 200"), "{header}");
        let (total_bytes, total_elapsed) =
            drain_until_closed(total_stream, Duration::from_millis(900), Duration::from_secs(3));
        assert!(
            total_elapsed < Duration::from_secs(2),
            "total-timeout download stayed open {:?}",
            total_elapsed
        );
        assert!(
            total_bytes < bytes.len(),
            "stalled reader received {total_bytes} of {} in {:?} despite total timeout",
            bytes.len(),
            total_elapsed
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn round21_deadline_edges_free_slots_and_service_stays_up() {
        let bytes = vec![0x5Au8; 64 * 1024 * 1024];
        let dir = temp_update_dir(&bytes, 202);
        let header_timeout = Duration::from_millis(600);
        let update_idle = Duration::from_secs(2);
        let update_total = Duration::from_millis(700);
        let port = spawn_server_with_limits(
            test_shared(&dir),
            header_timeout,
            update_idle,
            update_total,
        );

        // Drip that starts fast then stalls: the whole-header deadline closes
        // the connection and frees its slot.
        {
            let mut drip = test_tls(port);
            drip.write_all(
                b"GET /nexus/update/apk HTTP/1.1\r\nHost: 127.0.0.1\r\n",
            )
            .unwrap();
            let started = Instant::now();
            thread::sleep(header_timeout + Duration::from_millis(350));
            let mut buf = [0u8; 256];
            match drip.read(&mut buf) {
                Ok(0) => {}
                Ok(n) => assert!(
                    String::from_utf8_lossy(&buf[..n]).starts_with("HTTP/1.1 408"),
                    "unexpected slow-header reply: {}",
                    String::from_utf8_lossy(&buf[..n])
                ),
                Err(_) => {}
            }
            assert!(started.elapsed() < Duration::from_secs(3));
        }

        // Reader stops mid-body; just after the exact total deadline a fresh
        // client reconnects and is served without waiting for the stalled one.
        {
            let mut stalled = signed_update_request(
                port,
                "r21-stalled-mid-body",
                UPDATE_APK_PATH,
                "update_apk",
            );
            let header = read_header_until_headers_end(&mut stalled);
            assert!(header.starts_with("HTTP/1.1 200"), "{header}");
            let started = Instant::now();
            thread::sleep(update_total + Duration::from_millis(90));
            let (status, body) = request(
                port,
                UPDATE_MANIFEST_PATH,
                "phone-1",
                "pc-token-for-test",
                "r21-reconnect-deadline",
                "update_manifest",
                true,
            );
            assert_eq!(status, 200);
            assert_eq!(serde_json::from_slice::<Value>(&body).unwrap()["versionCode"], 202);
            assert!(
                started.elapsed() < Duration::from_secs(3),
                "reconnect at deadline waited {:?}",
                started.elapsed()
            );
            drop(stalled);
        }

        // Half-closed client: it sends the signed request then shuts down its
        // write half and does not read. The server must still let go at the
        // deadline and answer the next client.
        {
            let mut half = signed_update_request(
                port,
                "r21-half-close",
                UPDATE_APK_PATH,
                "update_apk",
            );
            let header = read_header_until_headers_end(&mut half);
            assert!(header.starts_with("HTTP/1.1 200"), "{header}");
            half.shutdown_write().unwrap();
            thread::sleep(update_total + Duration::from_millis(250));
            let (status, _) = request(
                port,
                UPDATE_MANIFEST_PATH,
                "phone-1",
                "pc-token-for-test",
                "r21-after-half-close",
                "update_manifest",
                true,
            );
            assert_eq!(status, 200);
            drop(half);
        }

        // Fill every slot with half-sent headers that then stall, wait past
        // the header deadline, and prove the listener still answers.
        {
            let mut idle = Vec::new();
            for _ in 0..(MAX_FILE_CONNECTIONS - 1) {
                let mut stream = test_tls(port);
                stream
                    .write_all(b"GET /nexus/update/apk HTTP/1.1\r\n")
                    .unwrap();
                idle.push(stream);
            }
            thread::sleep(header_timeout + Duration::from_millis(700));
            let (status, body) = request(
                port,
                UPDATE_MANIFEST_PATH,
                "phone-1",
                "pc-token-for-test",
                "r21-after-slot-fill",
                "update_manifest",
                true,
            );
            assert_eq!(status, 200, "listener did not recover after slot fill");
            assert_eq!(serde_json::from_slice::<Value>(&body).unwrap()["versionCode"], 202);
            drop(idle);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn round22_one_byte_drip_and_empty_connections_free_slots() {
        let bytes = vec![0x5Au8; 64 * 1024 * 1024];
        let dir = temp_update_dir(&bytes, 202);
        let header_timeout = Duration::from_millis(600);
        let update_idle = Duration::from_secs(2);
        let update_total = Duration::from_millis(700);
        let port = spawn_server_with_limits(
            test_shared(&dir),
            header_timeout,
            update_idle,
            update_total,
        );

        // One byte at a time, each gap shorter than the handshake read cap but
        // longer than the whole-header budget when repeated. The deadline must
        // still fire and answer 408 instead of letting the dripper hold on.
        {
            let mut drip = test_tls(port);
            let started = Instant::now();
            for byte in b"GET /nexus/update/apk HTTP/1.1\r\n" {
                if drip.write_all(&[*byte]).is_err() {
                    break;
                }
                if started.elapsed() >= header_timeout + Duration::from_millis(150) {
                    break;
                }
                thread::sleep(Duration::from_millis(140));
            }
            let _ = drip.set_read_timeout(Some(Duration::from_secs(2)));
            let mut buf = [0u8; 256];
            let mut reply = Vec::new();
            loop {
                match drip.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => reply.extend_from_slice(&buf[..n]),
                    Err(_) => break,
                }
                if reply.windows(4).any(|w| w == b"\r\n\r\n") || reply.len() > 200 {
                    break;
                }
            }
            assert!(
                String::from_utf8_lossy(&reply).starts_with("HTTP/1.1 408"),
                "one-byte drip should end with 408: {}",
                String::from_utf8_lossy(&reply)
            );
            assert!(
                started.elapsed() < Duration::from_secs(3),
                "one-byte drip held the slot for {:?}",
                started.elapsed()
            );
            drop(drip);
        }

        // More connections than slots, all silent. They must time out and the
        // listener must answer a real request again.
        {
            let mut silent = Vec::new();
            for _ in 0..(MAX_FILE_CONNECTIONS + 8) {
                match TcpStream::connect(("127.0.0.1", port)) {
                    Ok(stream) => silent.push(stream),
                    Err(_) => break,
                }
            }
            assert!(silent.len() > MAX_FILE_CONNECTIONS);
            thread::sleep(FILE_HANDSHAKE_TIMEOUT + header_timeout + Duration::from_millis(600));
            let (status, body) = request(
                port,
                UPDATE_MANIFEST_PATH,
                "phone-1",
                "pc-token-for-test",
                "r22-after-silent-fill",
                "update_manifest",
                true,
            );
            assert_eq!(status, 200, "listener did not recover after silent connections");
            assert_eq!(serde_json::from_slice::<Value>(&body).unwrap()["versionCode"], 202);
            drop(silent);
        }
        let _ = fs::remove_dir_all(&dir);
    }

}
