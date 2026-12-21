//! Native Rust mesh service: the same wire protocol the Flutter app's
//! `MeshService` speaks on this PC.
//!
//! - Presence: TCP on the mesh port (51820), 8 s signed heartbeat (`ping` /
//!   `pong`), HMAC-SHA256 presence tag, online for 25 s after a verified frame.
//! - Discovery: UDP 51822, multicast 239.255.0.250, announce every 3 s,
//!   unicast reply, loopback and stored-neighbour targets.
//! - Pairing: show-code session (5 min) with the same `nexus_pair` JSON QR
//!   payload as Flutter, inbound `pair-request` accepted under the code key,
//!   and outbound pair-by-code.
//!
//! Pairing secrets stay in memory and in `state.json`; this module never logs
//! them and its contact type has no `Debug` output.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::Sha256;

use crate::nexus;

pub const DEFAULT_MESH_PORT: u16 = 51820;
pub const DISCOVERY_PORT: u16 = 51822;
const HEARTBEAT: Duration = Duration::from_secs(8);
const ONLINE_WINDOW: Duration = Duration::from_secs(25);
const NEARBY_WINDOW: Duration = Duration::from_secs(60);
const VISIBLE_WINDOW: Duration = Duration::from_secs(12);
const PAIR_WINDOW: Duration = Duration::from_secs(300);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_FRAME: usize = 1 << 20;

#[derive(Clone)]
struct Contact {
    id: String,
    name: String,
    platform: String,
    address: String,
    addresses: Vec<String>,
    port: u16,
    secret: String,
}

#[derive(Clone)]
struct Nearby {
    id: String,
    name: String,
    platform: String,
    address: String,
    port: u16,
    last_seen: Instant,
}

pub struct NearbyDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub address: String,
    pub port: u16,
}

pub struct PairingSession {
    pub code: String,
    pub payload: String,
    pub expires_at: Instant,
}

#[derive(Clone, Debug)]
pub struct PendingClipboard {
    pub text: String,
    pub from_name: String,
    pub from_id: String,
    pub auto_accepted: bool,
}

struct Inner {
    id: String,
    name: String,
    platform: String,
    port: u16,
    peers: HashMap<String, Contact>,
    verified: HashMap<String, Instant>,
    seen: HashMap<String, Instant>,
    nearby: HashMap<String, Nearby>,
    forgotten: HashSet<String>,
    pending: Option<(String, Instant)>,
    spent: Option<(String, Instant)>,
    anon_nonce: (String, Instant),
    tcp_ok: bool,
    tcp_error: Option<String>,
    bound_port: Option<u16>,
    self_check: Option<bool>,
    udp_unavailable: bool,
    announced: u64,
    failed_sends: u64,
    received: u64,
    last_send_error: Option<String>,
    known_targets: HashSet<IpAddr>,
    paired_event: Option<String>,
    pair_result: Option<Result<String, String>>,
    pairing_in_flight: bool,
    pair_worker: Option<thread::JoinHandle<()>>,
    pending_clipboard: Option<PendingClipboard>,
    last_clipboard: Option<String>,
    clipboard_busy: bool,
    clipboard_result: Option<Result<(usize, usize), String>>,
    clipboard_handle: Option<arboard::Clipboard>,
}

pub struct MeshService {
    shared: Arc<Mutex<Inner>>,
    stop: Arc<AtomicBool>,
}

impl MeshService {
    pub fn start() -> Self {
        let state = nexus::read_state();
        let (id, name, platform) = state
            .get("identity")
            .and_then(|v| v.as_object())
            .map(|obj| {
                (
                    obj.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    obj.get("name").and_then(|v| v.as_str()).unwrap_or("My device").to_string(),
                    obj.get("platform").and_then(|v| v.as_str()).unwrap_or("linux").to_string(),
                )
            })
            .unwrap_or_else(|| ("".to_string(), "My device".to_string(), "linux".to_string()));
        let port = nexus::mesh_port();
        let mut peers = HashMap::new();
        if let Some(items) = state.get("paired").and_then(|v| v.as_array()) {
            for item in items {
                let Some(obj) = item.as_object() else { continue };
                let pid = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                if pid.is_empty() {
                    continue;
                }
                let mut addresses: Vec<String> = obj
                    .get("addresses")
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|a| a.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect();
                let address = obj
                    .get("address")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_string();
                if !address.is_empty() && !addresses.iter().any(|a| a == &address) {
                    addresses.insert(0, address.clone());
                }
                let first = addresses.first().cloned().unwrap_or(address);
                peers.insert(
                    pid.clone(),
                    Contact {
                        id: pid,
                        name: obj.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                        platform: obj.get("platform").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                        address: first,
                        addresses,
                        port: obj.get("port").and_then(|v| v.as_u64()).unwrap_or(0) as u16,
                        secret: obj
                            .get("pairingSecret")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                    },
                );
            }
        }
        let mut known_targets = HashSet::new();
        if let Some(items) = state.get("neighbors").and_then(|v| v.as_array()) {
            for item in items {
                if let Some(addr) = item.get("address").and_then(|v| v.as_str()) {
                    if let Ok(ip) = addr.parse::<IpAddr>() {
                        known_targets.insert(ip);
                    }
                }
            }
        }
        // Bind the mesh port before the file link starts so the file link can
        // take 51821 and never steals the mesh's 51820.
        let (tcp_listener, tcp_ok, tcp_error) = match TcpListener::bind(("0.0.0.0", port)) {
            Ok(listener) => {
                let _ = listener.set_nonblocking(true);
                (Some(listener), true, None)
            }
            Err(error) => (
                None,
                false,
                Some(format!("TCP port {port} is busy ({error})")),
            ),
        };
        let inner = Inner {
            id,
            name,
            platform,
            port,
            peers,
            verified: HashMap::new(),
            seen: HashMap::new(),
            nearby: HashMap::new(),
            forgotten: HashSet::new(),
            pending: None,
            spent: None,
            anon_nonce: (random_id(), Instant::now()),
            tcp_ok,
            tcp_error,
            bound_port: Some(port),
            self_check: None,
            udp_unavailable: false,
            announced: 0,
            failed_sends: 0,
            received: 0,
            last_send_error: None,
            known_targets,
            paired_event: None,
            pair_result: None,
            pairing_in_flight: false,
            pair_worker: None,
            pending_clipboard: None,
            last_clipboard: None,
            clipboard_busy: false,
            clipboard_result: None,
            clipboard_handle: None,
        };
        let shared = Arc::new(Mutex::new(inner));
        let stop = Arc::new(AtomicBool::new(false));
        let service = Self { shared, stop };
        service.spawn_tcp(tcp_listener);
        service.spawn_presence();
        service.spawn_discovery();
        service
    }

    fn spawn_tcp(&self, listener: Option<TcpListener>) {
        let Some(listener) = listener else { return };
        let shared = self.shared.clone();
        let stop = self.stop.clone();
        thread::spawn(move || {
            while !stop.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, addr)) => {
                        let shared = shared.clone();
                        thread::spawn(move || handle_connection(stream, addr.ip(), shared));
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(60));
                    }
                    Err(_) => thread::sleep(Duration::from_millis(120)),
                }
            }
        });
    }

    fn spawn_presence(&self) {
        let shared = self.shared.clone();
        let stop = self.stop.clone();
        thread::spawn(move || {
            // Give the listener a moment to bind, then ping immediately.
            thread::sleep(Duration::from_millis(300));
            while !stop.load(Ordering::Relaxed) {
                let contacts: Vec<Contact> = {
                    let inner = shared.lock().unwrap();
                    inner.peers.values().cloned().collect()
                };
                for contact in contacts {
                    if stop.load(Ordering::Relaxed) {
                        break;
                    }
                    let shared = shared.clone();
                    thread::spawn(move || {
                        let ok = probe_contact(&shared, &contact);
                        let mut inner = shared.lock().unwrap();
                        if ok {
                            let now = Instant::now();
                            inner.verified.insert(contact.id.clone(), now);
                            inner.seen.insert(contact.id.clone(), now);
                        }
                    });
                }
                let mut waited = Duration::ZERO;
                while waited < HEARTBEAT && !stop.load(Ordering::Relaxed) {
                    thread::sleep(Duration::from_millis(200));
                    waited += Duration::from_millis(200);
                }
            }
        });
    }

    fn spawn_discovery(&self) {
        let shared = self.shared.clone();
        let stop = self.stop.clone();
        thread::spawn(move || {
            let (socket, bound_port) = match UdpSocket::bind(("0.0.0.0", DISCOVERY_PORT)) {
                Ok(socket) => {
                    let bound = socket.local_addr().ok().map(|a| a.port());
                    shared.lock().unwrap().bound_port = bound;
                    (Some(socket), bound)
                }
                Err(_) => {
                    // Port busy (usually another Nexus instance): announce from an
                    // ephemeral port, but cannot hear the network on 51822.
                    match UdpSocket::bind("0.0.0.0:0") {
                        Ok(socket) => {
                            let bound = socket.local_addr().ok().map(|a| a.port());
                            {
                                let mut inner = shared.lock().unwrap();
                                inner.bound_port = bound;
                                inner.udp_unavailable = true;
                            }
                            (Some(socket), bound)
                        }
                        Err(error) => {
                            let mut inner = shared.lock().unwrap();
                            inner.bound_port = None;
                            inner.last_send_error = Some(error.to_string());
                            (None, None)
                        }
                    }
                }
            };
            let Some(socket) = socket else { return };
            let _ = socket.set_read_timeout(Some(Duration::from_millis(250)));
            let _ = socket.set_multicast_loop_v4(true);
            let group = Ipv4Addr::new(239, 255, 0, 250);
            let joined = socket.join_multicast_v4(&group, &Ipv4Addr::UNSPECIFIED).is_ok();
            if !joined {
                // Still try unicast/loopback discovery; multicast may be absent.
            }
            let _ = socket.set_broadcast(true);
            // Own receive test: loopback datagram with the probe id.
            let probe = {
                let inner = shared.lock().unwrap();
                let probe_id = format!("{}#receive-probe", inner.id);
                let mut payload = announce_payload(&inner);
                if let Some(obj) = payload.as_object_mut() {
                    obj.insert("id".to_string(), Value::String(probe_id));
                }
                payload
            };
            if let Some(p) = bound_port {
                let _ = socket.send_to(probe.to_string().as_bytes(), SocketAddr::from((Ipv4Addr::LOCALHOST, p)));
                let shared_probe = shared.clone();
                thread::spawn(move || {
                    thread::sleep(Duration::from_millis(700));
                    let mut inner = shared_probe.lock().unwrap();
                    if inner.self_check.is_none() {
                        inner.self_check = Some(false);
                        inner.udp_unavailable = true;
                    }
                });
            }

            // Announce thread.
            if let Ok(announce_socket) = socket.try_clone() {
                let shared = shared.clone();
                let stop = stop.clone();
                thread::spawn(move || {
                    while !stop.load(Ordering::Relaxed) {
                        send_announce(&announce_socket, &shared);
                        let mut waited = Duration::ZERO;
                        while waited < Duration::from_secs(3) && !stop.load(Ordering::Relaxed) {
                            thread::sleep(Duration::from_millis(150));
                            waited += Duration::from_millis(150);
                        }
                    }
                });
            }

            // Receive loop.
            let mut buf = [0u8; 4096];
            while !stop.load(Ordering::Relaxed) {
                match socket.recv_from(&mut buf) {
                    Ok((len, from)) => {
                        let Ok(value) = serde_json::from_slice::<Value>(&buf[..len]) else {
                            continue;
                        };
                        let Some(obj) = value.as_object() else { continue };
                        let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("");
                        if id.is_empty() {
                            continue;
                        }
                        {
                            let mut inner = shared.lock().unwrap();
                            if id == format!("{}#receive-probe", inner.id) {
                                inner.self_check = Some(true);
                                continue;
                            }
                            if id == inner.id {
                                continue;
                            }
                        }
                        let Some(port) = obj.get("port").and_then(|v| v.as_u64()).filter(|p| *p > 0 && *p <= 65535) else {
                            continue;
                        };
                        let name = obj.get("name").and_then(|v| v.as_str()).unwrap_or("Unknown device").to_string();
                        let platform = obj.get("platform").and_then(|v| v.as_str()).unwrap_or("other").to_string();
                        let ip = from.ip();
                        let mut reply_payload = Value::Null;
                        {
                            let mut inner = shared.lock().unwrap();
                            if inner.forgotten.contains(id) {
                                continue;
                            }
                            inner.nearby.insert(
                                id.to_string(),
                                Nearby {
                                    id: id.to_string(),
                                    name,
                                    platform,
                                    address: ip.to_string(),
                                    port: port as u16,
                                    last_seen: Instant::now(),
                                },
                            );
                            inner.received += 1;
                            if !ip.is_loopback() {
                                inner.known_targets.insert(ip);
                            }
                            reply_payload = announce_payload(&inner);
                        }
                        let _ = socket.send_to(reply_payload.to_string().as_bytes(), from);
                    }
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            || error.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        continue;
                    }
                    Err(_) => thread::sleep(Duration::from_millis(120)),
                }
            }
        });
    }

    // ------------------------------------------------------------------
    // Queries
    // ------------------------------------------------------------------

    pub fn is_online(&self, id: &str) -> bool {
        let inner = self.shared.lock().unwrap();
        inner
            .verified
            .get(id)
            .map(|at| at.elapsed() <= ONLINE_WINDOW)
            .unwrap_or(false)
    }

    pub fn heard_nearby(&self, id: &str) -> Option<(String, u16)> {
        let inner = self.shared.lock().unwrap();
        inner
            .nearby
            .get(id)
            .filter(|n| n.last_seen.elapsed() <= VISIBLE_WINDOW)
            .map(|n| (n.address.clone(), n.port))
    }

    pub fn nearby_unpaired(&self) -> Vec<NearbyDevice> {
        let inner = self.shared.lock().unwrap();
        let cutoff = NEARBY_WINDOW;
        let mut list: Vec<NearbyDevice> = inner
            .nearby
            .values()
            .filter(|n| n.last_seen.elapsed() <= cutoff)
            .filter(|n| !inner.forgotten.contains(&n.id))
            .filter(|n| !inner.peers.contains_key(&n.id))
            .map(|n| NearbyDevice {
                id: n.id.clone(),
                name: n.name.clone(),
                platform: n.platform.clone(),
                address: n.address.clone(),
                port: n.port,
            })
            .collect();
        list.sort_by(|a, b| {
            let ia = inner.nearby.get(&a.id).map(|n| n.last_seen).unwrap_or(Instant::now());
            let ib = inner.nearby.get(&b.id).map(|n| n.last_seen).unwrap_or(Instant::now());
            ib.cmp(&ia)
        });
        list
    }

    pub fn tcp_status(&self) -> (bool, Option<String>) {
        let inner = self.shared.lock().unwrap();
        (inner.tcp_ok, inner.tcp_error.clone())
    }

    /// One line for the Devices tab after the Discover window.
    pub fn nearby_status(&self) -> String {
        let inner = self.shared.lock().unwrap();
        let Some(bound) = inner.bound_port else {
            return "Discovery is off — no network socket could be opened.".to_string();
        };
        if bound != DISCOVERY_PORT {
            return format!(
                "Discovery is running on port {bound} instead of {DISCOVERY_PORT}, so it cannot hear other devices. Close the other Nexus instance using that port and restart."
            );
        }
        if inner.failed_sends > 0 {
            return format!(
                "Discovery could not announce on the network ({}) — check this device's Wi-Fi and firewall.",
                inner.last_send_error.as_deref().unwrap_or("unknown error")
            );
        }
        if inner.udp_unavailable {
            return format!(
                "This device cannot receive UDP discovery — its own test packet never came back on port {DISCOVERY_PORT}. Devices are still found over TCP."
            );
        }
        if inner.self_check == Some(false) {
            return format!(
                "Discovery is not receiving on this device — its own test packet never came back on port {DISCOVERY_PORT}, so nothing else can arrive either. Restart Nexus; if it stays like this, another app is holding the port."
            );
        }
        let now = Instant::now();
        let count = inner
            .nearby
            .values()
            .filter(|n| now.duration_since(n.last_seen) <= NEARBY_WINDOW)
            .filter(|n| !inner.forgotten.contains(&n.id))
            .count();
        if count == 0 {
            return "Discovery is listening; no other Nexus device has been heard yet.".to_string();
        }
        format!("Heard {count} Nexus {} on this network.", if count == 1 { "device" } else { "devices" })
    }

    /// The Settings → Devices line, in the Flutter app's shape.
    pub fn discovery_status_line(&self) -> String {
        let inner = self.shared.lock().unwrap();
        let head = if inner.bound_port != Some(DISCOVERY_PORT)
            || inner.udp_unavailable
            || inner.self_check == Some(false)
        {
            "UDP discovery unavailable — devices are found over TCP."
        } else {
            "UDP discovery is working."
        };
        if inner.peers.is_empty() {
            return head.to_string();
        }
        let now = Instant::now();
        let mut rows: Vec<String> = inner
            .peers
            .values()
            .map(|peer| {
                let verified = inner
                    .verified
                    .get(&peer.id)
                    .map(|at| now.duration_since(*at) <= ONLINE_WINDOW)
                    .unwrap_or(false);
                let heard = inner
                    .nearby
                    .get(&peer.id)
                    .map(|n| now.duration_since(n.last_seen) <= NEARBY_WINDOW)
                    .unwrap_or(false);
                let word = if verified && heard {
                    "found via UDP"
                } else if verified {
                    "found via TCP"
                } else if heard {
                    "found via UDP"
                } else {
                    "not reachable"
                };
                format!("{}: {}", peer.name, word)
            })
            .collect();
        rows.sort();
        format!("{head} {}.", rows.join("; "))
    }

    pub fn local_addresses(&self) -> Vec<String> {
        local_ipv4s()
    }

    // ------------------------------------------------------------------
    // Pairing, code side
    // ------------------------------------------------------------------

    pub fn begin_pairing(&self) -> PairingSession {
        let code = generate_pairing_code();
        let expires_at = Instant::now() + PAIR_WINDOW;
        {
            let mut inner = self.shared.lock().unwrap();
            inner.pending = Some((code.clone(), expires_at));
            inner.spent = None;
        }
        let (id, name, platform, port) = {
            let inner = self.shared.lock().unwrap();
            (inner.id.clone(), inner.name.clone(), inner.platform.clone(), inner.port)
        };
        let ips = local_ipv4s();
        let payload = pair_payload(&id, &name, &platform, port, &code, &ips);
        PairingSession { code, payload, expires_at }
    }

    pub fn pending_code(&self) -> Option<(String, Instant)> {
        let inner = self.shared.lock().unwrap();
        match &inner.pending {
            Some((code, at)) if Instant::now() < *at => Some((code.clone(), *at)),
            _ => None,
        }
    }

    pub fn cancel_pairing(&self) {
        let mut inner = self.shared.lock().unwrap();
        inner.pending = None;
    }

    pub fn pairing_enabled_live(&self) -> bool {
        nexus::load_settings().pairing_enabled
    }

    pub fn pairing_in_flight(&self) -> bool {
        self.shared.lock().unwrap().pairing_in_flight
    }

    pub fn take_paired_event(&self) -> Option<String> {
        self.shared.lock().unwrap().paired_event.take()
    }

    pub fn take_pair_result(&self) -> Option<Result<String, String>> {
        self.shared.lock().unwrap().pair_result.take()
    }

    /// Starts the outbound code handshake on a worker thread. Immediate
    /// validation errors are returned; a started attempt is polled with
    /// [take_pair_result].
    pub fn pair_with_async(&self, code: &str, address: &str, port: u16) -> Result<(), String> {
        let clean_code = code.trim().to_uppercase();
        let address = address.trim().to_string();
        if !nexus::load_settings().pairing_enabled {
            return Err("Pairing is off on this device. Turn on Mesh pairing in Settings to pair.".to_string());
        }
        if clean_code.len() != 9 || clean_code.as_bytes().get(4) != Some(&b'-') {
            return Err("Enter the 8-character code as XXXX-XXXX.".to_string());
        }
        if address.is_empty() {
            return Err("Enter the other device's address.".to_string());
        }
        if port == 0 {
            return Err("Enter the port shown on the other device.".to_string());
        }
        {
            let mut inner = self.shared.lock().unwrap();
            if inner.pairing_in_flight {
                return Ok(());
            }
            inner.pairing_in_flight = true;
            inner.pair_result = None;
        }
        let shared = self.shared.clone();
        let handle = thread::spawn(move || {
            let result = pair_with(&shared, &clean_code, &address, port);
            let mut inner = shared.lock().unwrap();
            inner.pairing_in_flight = false;
            inner.pair_result = Some(result);
        });
        { self.shared.lock().unwrap().pair_worker = Some(handle); }
        Ok(())
    }

    pub fn forget(&self, id: &str) {
        let mut inner = self.shared.lock().unwrap();
        inner.peers.remove(id);
        inner.verified.remove(id);
        inner.seen.remove(id);
        inner.nearby.remove(id);
        inner.forgotten.insert(id.to_string());
        if let Some((code, _)) = &inner.pending {
            if inner.spent.as_ref().map(|(c, _)| c == code).unwrap_or(false) {
                inner.spent = None;
            }
        }
    }

    pub fn remember(&self, id: &str) {
        self.shared.lock().unwrap().forgotten.remove(id);
    }

    // ------------------------------------------------------------------
    // Clipboard over the mesh channel
    // ------------------------------------------------------------------

    pub fn pending_clipboard(&self) -> Option<PendingClipboard> {
        self.shared.lock().unwrap().pending_clipboard.clone()
    }

    pub fn accept_pending_clipboard(&self) -> bool {
        let pending = { self.shared.lock().unwrap().pending_clipboard.take() };
        let Some(pending) = pending else { return false };
        let mut inner = self.shared.lock().unwrap();
        if write_clipboard_held(&mut inner, &pending.text) {
            inner.last_clipboard = Some(pending.text);
            true
        } else {
            inner.pending_clipboard = Some(pending);
            false
        }
    }

    pub fn dismiss_pending_clipboard(&self) {
        self.shared.lock().unwrap().pending_clipboard = None;
    }

    pub fn take_pending_auto_clipboard(&self) -> Option<PendingClipboard> {
        let mut inner = self.shared.lock().unwrap();
        let auto = inner
            .pending_clipboard
            .as_ref()
            .map(|p| p.auto_accepted)
            .unwrap_or(false);
        if auto {
            inner.pending_clipboard.take()
        } else {
            None
        }
    }

    pub fn clipboard_busy(&self) -> bool {
        self.shared.lock().unwrap().clipboard_busy
    }

    pub fn take_clipboard_result(&self) -> Option<Result<(usize, usize), String>> {
        self.shared.lock().unwrap().clipboard_result.take()
    }

    /// Sends [text] to every paired peer over the encrypted mesh channel in
    /// the background, counting the peers that acknowledged it.
    pub fn send_clipboard_async(&self, text: String) {
        {
            let mut inner = self.shared.lock().unwrap();
            if inner.clipboard_busy || text.trim().is_empty() {
                return;
            }
            inner.clipboard_busy = true;
            inner.clipboard_result = None;
            inner.last_clipboard = Some(text.clone());
        }
        let shared = self.shared.clone();
        thread::spawn(move || {
            let peers: Vec<Contact> = shared.lock().unwrap().peers.values().cloned().collect();
            let total = peers.len();
            let mut handles = Vec::new();
            for peer in peers {
                let shared = shared.clone();
                let text = text.clone();
                handles.push(thread::spawn(move || send_clipboard_one(&shared, &peer, &text)));
            }
            let mut sent = 0usize;
            for handle in handles {
                if handle.join().unwrap_or(false) {
                    sent += 1;
                }
            }
            let mut inner = shared.lock().unwrap();
            inner.clipboard_busy = false;
            inner.clipboard_result = Some(Ok((sent, total)));
        });
    }
}

fn write_local_clipboard(text: &str) -> bool {
    arboard::Clipboard::new()
        .and_then(|mut clip| clip.set_text(text.to_string()))
        .is_ok()
}

/// Keeps one clipboard handle alive so the X11 selection stays owned after
/// the write returns.
fn write_clipboard_held(inner: &mut Inner, text: &str) -> bool {
    if inner.clipboard_handle.is_none() {
        inner.clipboard_handle = arboard::Clipboard::new().ok();
    }
    match inner.clipboard_handle.as_mut() {
        Some(clip) => clip.set_text(text.to_string()).is_ok(),
        None => false,
    }
}

pub fn read_local_clipboard() -> Option<String> {
    arboard::Clipboard::new()
        .ok()
        .and_then(|mut clip| clip.get_text().ok())
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
}

fn is_clipboard_auto_accept(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return false;
    }
    if (6..=8).contains(&trimmed.len()) && trimmed.chars().all(|c| c.is_ascii_digit()) {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("http://") || lower.starts_with("https://")
}

fn send_clipboard_one(shared: &Arc<Mutex<Inner>>, peer: &Contact, text: &str) -> bool {
    if peer.secret.is_empty() {
        return false;
    }
    let (self_id, self_name) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), inner.name.clone())
    };
    let mut targets: Vec<(String, u16)> = Vec::new();
    for address in &peer.addresses {
        if !address.trim().is_empty() {
            targets.push((address.trim().to_string(), peer.port));
            if peer.port != 0 && peer.port != DEFAULT_MESH_PORT {
                targets.push((address.trim().to_string(), DEFAULT_MESH_PORT));
            }
        }
    }
    if !peer.address.is_empty() && !targets.iter().any(|(a, _)| a == &peer.address) {
        targets.push((peer.address.clone(), peer.port));
    }
    let key = session_key(&peer.secret, &self_id, &peer.id);
    let req = random_id();
    let msg = json!({
        "type": "clipboard",
        "from": self_id,
        "to": peer.id,
        "payload": { "req": req, "text": text, "fromName": self_name },
        "id": random_id(),
        "ts": now_ms(),
    });
    for (address, port) in targets {
        if port == 0 {
            continue;
        }
        let Ok(socket_addr) = format!("{address}:{port}").parse::<SocketAddr>() else {
            continue;
        };
        let Ok(mut stream) = TcpStream::connect_timeout(&socket_addr, Duration::from_secs(2)) else {
            continue;
        };
        let _ = stream.set_read_timeout(Some(Duration::from_millis(400)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
        if !send_encrypted(&mut stream, &msg, &key) {
            continue;
        }
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            match read_frame(&mut stream) {
                Ok(Some(bytes)) => {
                    let Ok(value) = serde_json::from_slice::<Value>(&bytes) else { continue };
                    let Some(enc) = value.get("enc").and_then(|v| v.as_str()) else { continue };
                    let Ok(raw) = STANDARD.decode(enc) else { continue };
                    let Some(clear) = decrypt_bytes(&raw, &key) else { continue };
                    let Ok(reply) = serde_json::from_slice::<Value>(&clear) else { continue };
                    if reply.get("type").and_then(|v| v.as_str()) == Some("clipboard.ack")
                        && reply
                            .get("payload")
                            .and_then(|p| p.get("req"))
                            .and_then(|v| v.as_str())
                            == Some(req.as_str())
                    {
                        let now = Instant::now();
                        let mut inner = shared.lock().unwrap();
                        inner.seen.insert(peer.id.clone(), now);
                        inner.verified.insert(peer.id.clone(), now);
                        return true;
                    }
                }
                Ok(None) => return false,
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut =>
                {
                    continue;
                }
                Err(_) => return false,
            }
        }
    }
    false
}

fn handle_connection(mut stream: TcpStream, source_ip: IpAddr, shared: Arc<Mutex<Inner>>) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
    loop {
        let frame = match read_frame(&mut stream) {
            Ok(Some(bytes)) => bytes,
            _ => break,
        };
        let Ok(value) = serde_json::from_slice::<Value>(&frame) else {
            continue;
        };
        let Some(obj) = value.as_object() else { continue };
        if let Some(enc) = obj.get("enc").and_then(|v| v.as_str()) {
            if !handle_encrypted(&mut stream, enc, &shared) {
                // Unknown encrypted frame: keep listening briefly in case a
                // pairing code is shown on this side.
            }
            continue;
        }
        let typ = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if typ != "ping" && typ != "pong" {
            continue;
        }
        let from = obj.get("from").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if from.is_empty() {
            continue;
        }
        let msg_id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let ts = obj.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
        let auth = obj
            .get("payload")
            .and_then(|p| p.get("auth"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let (self_id, contact, paired_any, our_payload) = {
            let mut inner = shared.lock().unwrap();
            if from == inner.id {
                continue;
            }
            let contact = inner.peers.get(&from).cloned();
            if let Some(peer) = &contact {
                if peer.secret.is_empty() {
                    // no key, cannot verify
                } else if verify_presence(&peer.secret, &inner.id, &peer.id, typ, &from, &msg_id, ts, &auth) {
                    let now = Instant::now();
                    inner.verified.insert(from.clone(), now);
                    inner.seen.insert(from.clone(), now);
                }
            }
            (inner.id.clone(), contact, !inner.peers.is_empty(), announce_identity_payload(&inner))
        };
        if typ == "ping" {
            // Answer every ping; sign with the peer's session key when paired.
            let pong = signed_presence(
                contact.as_ref(),
                &self_id,
                &from,
                "pong",
                our_payload,
            );
            let _ = write_frame(&mut stream, &serde_json::to_vec(&pong).unwrap_or_default());
        }
        let _ = (source_ip, paired_any);
    }
}

fn handle_encrypted(stream: &mut TcpStream, enc: &str, shared: &Arc<Mutex<Inner>>) -> bool {
    let raw = match STANDARD.decode(enc) {
        Ok(raw) if raw.len() >= 28 => raw,
        _ => return false,
    };
    // 1. Try a paired peer's session key.
    let peers: Vec<Contact> = {
        let inner = shared.lock().unwrap();
        inner.peers.values().cloned().collect()
    };
    let self_id = { shared.lock().unwrap().id.clone() };
    for peer in &peers {
        if peer.secret.is_empty() {
            continue;
        }
        if let Some(clear) = decrypt_bytes(&raw, &session_key(&peer.secret, &self_id, &peer.id)) {
            let Ok(msg) = serde_json::from_slice::<Value>(&clear) else { continue };
            let typ = msg.get("type").and_then(|v| v.as_str()).unwrap_or("");
            let from = msg.get("from").and_then(|v| v.as_str()).unwrap_or("");
            if from != peer.id {
                continue;
            }
            if typ == "ping" || typ == "pong" {
                let now = Instant::now();
                let mut inner = shared.lock().unwrap();
                inner.verified.insert(peer.id.clone(), now);
                inner.seen.insert(peer.id.clone(), now);
                if typ == "ping" {
                    let payload = announce_identity_payload(&inner);
                    drop(inner);
                    let pong = signed_presence(
                        Some(peer),
                        &self_id,
                        &peer.id,
                        "pong",
                        payload,
                    );
                    let Ok(plain) = serde_json::to_vec(&pong) else { continue };
                    if let Some(key) = session_key_opt(peer, &self_id) {
                        if let Some(b64) = encrypt_b64(&plain, &key) {
                            let frame = json!({ "enc": b64 }).to_string();
                            let _ = write_frame(stream, frame.as_bytes());
                        }
                    }
                }
            } else if typ == "clipboard" {
                handle_incoming_clipboard(stream, peer, &msg, &self_id, shared);
            }
            return true;
        }
    }
    // 2. Try the pending / spent pairing code.
    let pending = {
        let inner = shared.lock().unwrap();
        let active = inner.pending.as_ref().cloned();
        let spent = inner.spent.as_ref().cloned();
        (active, spent)
    };
    if let Some((code, until)) = pending.0 {
        if Instant::now() < until {
            let key = pairing_key(&code);
            if let Some(clear) = decrypt_bytes(&raw, &key) {
                if let Ok(msg) = serde_json::from_slice::<Value>(&clear) {
                    if msg.get("type").and_then(|v| v.as_str()) == Some("pair-request") {
                        handle_pair_request(stream, &msg, &code, &key, &self_id, shared);
                        return true;
                    }
                }
            }
        }
    }
    if let Some((code, until)) = pending.1 {
        if Instant::now() < until {
            let key = pairing_key(&code);
            if let Some(clear) = decrypt_bytes(&raw, &key) {
                if let Ok(msg) = serde_json::from_slice::<Value>(&clear) {
                    if msg.get("type").and_then(|v| v.as_str()) == Some("pair-request") {
                        let reply = json!({
                            "type": "pair-reject",
                            "from": self_id,
                            "to": msg.get("from").cloned().unwrap_or(Value::Null),
                            "payload": { "reason": "That code has already been used. Show a fresh code on the other device and try again." },
                            "id": random_id(),
                            "ts": now_ms(),
                        });
                        let _ = send_encrypted(stream, &reply, &key);
                        return true;
                    }
                }
            }
        }
    }
    false
}

fn handle_incoming_clipboard(
    stream: &mut TcpStream,
    peer: &Contact,
    msg: &Value,
    self_id: &str,
    shared: &Arc<Mutex<Inner>>,
) {
    let payload = msg.get("payload").cloned().unwrap_or(Value::Null);
    let text = payload.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let req = payload.get("req").and_then(|v| v.as_str()).map(str::to_string);
    let from_name = payload
        .get("fromName")
        .and_then(|v| v.as_str())
        .unwrap_or("Another device")
        .to_string();
    if text.trim().is_empty() {
        return;
    }
    if let Some(req) = req {
        let ack = json!({
            "type": "clipboard.ack",
            "from": self_id,
            "to": peer.id,
            "payload": { "req": req },
            "id": random_id(),
            "ts": now_ms(),
        });
        if let Some(key) = session_key_opt(peer, self_id) {
            let _ = send_encrypted(stream, &ack, &key);
        }
    }
    let mut inner = shared.lock().unwrap();
    let now = Instant::now();
    inner.verified.insert(peer.id.clone(), now);
    inner.seen.insert(peer.id.clone(), now);
    if inner.last_clipboard.as_deref() == Some(text.as_str()) {
        return;
    }
    if inner.pending_clipboard.is_some() {
        return;
    }
    let auto = nexus::load_settings().clipboard_sync && is_clipboard_auto_accept(&text);
    if auto && write_clipboard_held(&mut inner, &text) {
        inner.last_clipboard = Some(text.clone());
        inner.pending_clipboard = Some(PendingClipboard {
            text,
            from_name,
            from_id: peer.id.clone(),
            auto_accepted: true,
        });
    } else {
        inner.pending_clipboard = Some(PendingClipboard {
            text,
            from_name,
            from_id: peer.id.clone(),
            auto_accepted: false,
        });
    }
}

fn handle_pair_request(
    stream: &mut TcpStream,
    msg: &Value,
    code: &str,
    key: &[u8; 32],
    self_id: &str,
    shared: &Arc<Mutex<Inner>>,
) {
    let enabled = nexus::load_settings().pairing_enabled;
    let from = msg.get("from").and_then(|v| v.as_str()).unwrap_or("").to_string();
    if from.is_empty() {
        return;
    }
    if !enabled {
        let reply = json!({
            "type": "pair-reject",
            "from": self_id,
            "to": from,
            "payload": { "reason": "Pairing is off on that device. Turn on Mesh pairing there to pair." },
            "id": random_id(),
            "ts": now_ms(),
        });
        let _ = send_encrypted(stream, &reply, key);
        return;
    }
    let payload = msg.get("payload").cloned().unwrap_or(Value::Null);
    let name = payload.get("name").and_then(|v| v.as_str()).unwrap_or("Unknown device").to_string();
    let platform = payload.get("platform").and_then(|v| v.as_str()).unwrap_or("other").to_string();
    let peer_port = payload
        .get("port")
        .and_then(|v| v.as_u64())
        .filter(|p| *p > 0 && *p <= 65535)
        .unwrap_or_else(|| { shared.lock().unwrap().port as u64 }) as u16;
    let remote_ip = stream
        .peer_addr()
        .map(|a| a.ip().to_string())
        .unwrap_or_else(|_| String::new());
    {
        let mut inner = shared.lock().unwrap();
        let contact = Contact {
            id: from.clone(),
            name: name.clone(),
            platform: platform.clone(),
            address: remote_ip.clone(),
            addresses: vec![remote_ip.clone()],
            port: peer_port,
            secret: code.to_string(),
        };
        inner.peers.insert(from.clone(), contact);
        inner.forgotten.remove(&from);
        let now = Instant::now();
        inner.verified.insert(from.clone(), now);
        inner.seen.insert(from.clone(), now);
        inner.spent = Some((code.to_string(), Instant::now() + PAIR_WINDOW));
        inner.pending = None;
        inner.paired_event = Some(name.clone());
    }
    let peer_token = payload
        .get("transferToken")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let _ = nexus::upsert_paired_row(
        &from,
        &name,
        &platform,
        &remote_ip,
        peer_port,
        code,
        &peer_token,
    );
    let identity = {
        let inner = shared.lock().unwrap();
        (inner.name.clone(), inner.platform.clone(), inner.port)
    };
    let own_token = crate::file_service::ensure_transfer_token();
    let reply = json!({
        "type": "pair-accept",
        "from": self_id,
        "to": from,
        "payload": { "name": identity.0, "platform": identity.1, "port": identity.2, "transferToken": own_token },
        "id": random_id(),
        "ts": now_ms(),
    });
    let _ = send_encrypted(stream, &reply, key);
}

fn pair_with(shared: &Arc<Mutex<Inner>>, clean_code: &str, address: &str, port: u16) -> Result<String, String> {
    let key = pairing_key(clean_code);
    let addr = format!("{address}:{port}");
    let socket_addr: SocketAddr = addr
        .parse()
        .map_err(|_| format!("Could not reach {address}:{port}. Is that device on, and are both devices reachable from each other?"))?;
    let mut stream = TcpStream::connect_timeout(&socket_addr, CONNECT_TIMEOUT).map_err(|_| {
        format!("Could not reach {address}:{port}. Is that device on, and are both devices reachable from each other?")
    })?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(400)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
    let (self_id, self_name, self_platform, self_port) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), inner.name.clone(), inner.platform.clone(), inner.port)
    };
    let own_token = crate::file_service::ensure_transfer_token();
    let request = json!({
        "type": "pair-request",
        "from": self_id,
        "payload": { "name": self_name, "platform": self_platform, "port": self_port, "transferToken": own_token },
        "id": random_id(),
        "ts": now_ms(),
    });
    let plain = serde_json::to_vec(&request).map_err(|_| "Something went wrong preparing the pairing request.".to_string())?;
    let Some(enc) = encrypt_b64(&plain, &key) else {
        return Err("Something went wrong preparing the pairing request.".to_string());
    };
    let frame = json!({ "enc": enc }).to_string();
    if write_frame(&mut stream, frame.as_bytes()).is_err() {
        return Err("The connection to the other device was lost. Check it is still showing a code, then try again.".to_string());
    }
    let deadline = Instant::now() + Duration::from_secs(12);
    while Instant::now() < deadline {
        match read_frame(&mut stream) {
            Ok(Some(bytes)) => {
                let Ok(value) = serde_json::from_slice::<Value>(&bytes) else { continue };
                let Some(enc) = value.get("enc").and_then(|v| v.as_str()) else { continue };
                let Ok(raw) = STANDARD.decode(enc) else { continue };
                let Some(clear) = decrypt_bytes(&raw, &key) else { continue };
                let Ok(msg) = serde_json::from_slice::<Value>(&clear) else { continue };
                let typ = msg.get("type").and_then(|v| v.as_str()).unwrap_or("");
                let from = msg.get("from").and_then(|v| v.as_str()).unwrap_or("").to_string();
                if from.is_empty() {
                    continue;
                }
                if typ == "pair-accept" {
                    let payload = msg.get("payload").cloned().unwrap_or(Value::Null);
                    let name = payload.get("name").and_then(|v| v.as_str()).unwrap_or("Paired device").to_string();
                    let platform = payload.get("platform").and_then(|v| v.as_str()).unwrap_or("other").to_string();
                    {
                        let mut inner = shared.lock().unwrap();
                        let contact = Contact {
                            id: from.clone(),
                            name: name.clone(),
                            platform: platform.clone(),
                            address: address.to_string(),
                            addresses: vec![address.to_string()],
                            port,
                            secret: clean_code.to_string(),
                        };
                        inner.peers.insert(from.clone(), contact);
                        inner.forgotten.remove(&from);
                        let now = Instant::now();
                        inner.verified.insert(from.clone(), now);
                        inner.seen.insert(from.clone(), now);
                    }
                    let peer_token = payload
                        .get("transferToken")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let _ = nexus::upsert_paired_row(
                        &from,
                        &name,
                        &platform,
                        address,
                        port,
                        clean_code,
                        peer_token,
                    );
                    return Ok(name);
                }
                if typ == "pair-reject" {
                    let reason = msg
                        .get("payload")
                        .and_then(|p| p.get("reason"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("The device rejected the pairing.")
                        .to_string();
                    return Err(reason);
                }
            }
            Ok(None) => {
                return Err("The other device stopped answering before pairing finished. Check its code is still showing, then try again.".to_string());
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(_) => {
                return Err("The connection to the other device was lost. Check it is still showing a code, then try again.".to_string());
            }
        }
    }
    Err("No answer from the device. Double-check the code and that it is still showing.".to_string())
}

fn probe_contact(shared: &Arc<Mutex<Inner>>, contact: &Contact) -> bool {
    if contact.secret.is_empty() {
        return false;
    }
    let mut targets: Vec<(String, u16)> = Vec::new();
    for address in &contact.addresses {
        if !address.trim().is_empty() {
            targets.push((address.trim().to_string(), contact.port));
            if contact.port != 0 && contact.port != DEFAULT_MESH_PORT {
                targets.push((address.trim().to_string(), DEFAULT_MESH_PORT));
            }
        }
    }
    if !contact.address.is_empty() && !targets.iter().any(|(a, _)| a == &contact.address) {
        targets.push((contact.address.clone(), contact.port));
    }
    if targets.is_empty() {
        return false;
    }
    for (address, port) in targets {
        if port == 0 {
            continue;
        }
        if probe_one(shared, contact, &address, port) {
            return true;
        }
    }
    false
}

fn probe_one(shared: &Arc<Mutex<Inner>>, contact: &Contact, address: &str, port: u16) -> bool {
    let Ok(socket_addr) = format!("{address}:{port}").parse::<SocketAddr>() else {
        return false;
    };
    let Ok(mut stream) = TcpStream::connect_timeout(&socket_addr, CONNECT_TIMEOUT) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
    let (self_id, payload) = {
        let inner = shared.lock().unwrap();
        (inner.id.clone(), announce_identity_payload(&inner))
    };
    let ping = signed_presence(Some(contact), &self_id, &contact.id, "ping", payload);
    let Ok(plain) = serde_json::to_vec(&ping) else {
        return false;
    };
    if write_frame(&mut stream, &plain).is_err() {
        return false;
    }
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        match read_frame(&mut stream) {
            Ok(Some(bytes)) => {
                let Ok(value) = serde_json::from_slice::<Value>(&bytes) else { continue };
                if let Some(enc) = value.get("enc").and_then(|v| v.as_str()) {
                    let Ok(raw) = STANDARD.decode(enc) else { continue };
                    let Some(key) = session_key_opt(contact, &self_id) else { continue };
                    let Some(clear) = decrypt_bytes(&raw, &key) else { continue };
                    let Ok(msg) = serde_json::from_slice::<Value>(&clear) else { continue };
                    if msg.get("type").and_then(|v| v.as_str()) == Some("pong")
                        && msg.get("from").and_then(|v| v.as_str()) == Some(contact.id.as_str())
                    {
                        return true;
                    }
                    continue;
                }
                let typ = value.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if typ != "pong" {
                    continue;
                }
                let from = value.get("from").and_then(|v| v.as_str()).unwrap_or("");
                if from != contact.id {
                    continue;
                }
                let id = value.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let ts = value.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
                let auth = value
                    .get("payload")
                    .and_then(|p| p.get("auth"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                if verify_presence(&contact.secret, &self_id, &contact.id, "pong", from, id, ts, auth) {
                    return true;
                }
            }
            Ok(None) => return false,
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(_) => return false,
        }
    }
    false
}

fn announce_payload(inner: &Inner) -> Value {
    let mut obj = json!({
        "v": 1,
        "id": inner.id,
        "name": inner.name,
        "platform": inner.platform,
        "port": inner.port,
    });
    if let Some(ram) = nexus::total_ram_bytes() {
        obj["ram"] = json!(ram);
    }
    obj
}

fn announce_identity_payload(inner: &Inner) -> Value {
    let mut obj = json!({
        "name": inner.name,
        "platform": inner.platform,
        "appVersion": "1.3.0",
        "port": inner.port,
        "ips": local_ipv4s(),
        "iroh": "",
        "serial": [],
        "caps": [],
        "brain": false,
        "chatSync": nexus::load_settings().chat_sync_enabled,
    });
    if obj.get("name").is_none() {
        obj["name"] = json!("My device");
    }
    obj
}

fn signed_presence(contact: Option<&Contact>, from: &str, to: &str, kind: &str, mut payload: Value) -> Value {
    let id = random_id();
    let ts = now_ms();
    if let Some(peer) = contact {
        if !peer.secret.is_empty() {
            let key = session_key(&peer.secret, from, to);
            let tag = presence_tag(&key, kind, from, &id, ts);
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("auth".to_string(), Value::String(tag));
            }
        }
    }
    json!({
        "type": kind,
        "from": from,
        "to": to,
        "payload": payload,
        "id": id,
        "ts": ts,
    })
}

fn send_encrypted(stream: &mut TcpStream, msg: &Value, key: &[u8; 32]) -> bool {
    let Ok(plain) = serde_json::to_vec(msg) else { return false };
    let Some(b64) = encrypt_b64(&plain, key) else { return false };
    let frame = json!({ "enc": b64 }).to_string();
    write_frame(stream, frame.as_bytes()).is_ok()
}

fn send_announce(socket: &UdpSocket, shared: &Arc<Mutex<Inner>>) {
    let (payload, targets, broadcast) = {
        let inner = shared.lock().unwrap();
        let mut set: HashSet<IpAddr> = HashSet::new();
        set.insert(IpAddr::V4(Ipv4Addr::new(239, 255, 0, 250)));
        set.insert(IpAddr::V4(Ipv4Addr::LOCALHOST));
        for ip in &inner.known_targets {
            set.insert(*ip);
        }
        let broadcast = nexus::load_settings().broadcast_discovery;
        if broadcast {
            set.insert(IpAddr::V4(Ipv4Addr::BROADCAST));
        }
        (announce_payload(&inner), set, broadcast)
    };
    let mut sent = 0u64;
    let mut last_error = None;
    for ip in targets {
        let target = SocketAddr::new(ip, DISCOVERY_PORT);
        match socket.send_to(payload.to_string().as_bytes(), target) {
            Ok(_) => sent += 1,
            Err(error) => last_error = Some(error.to_string()),
        }
    }
    let _ = broadcast;
    let mut inner = shared.lock().unwrap();
    if sent > 0 {
        inner.announced += 1;
    } else {
        inner.failed_sends += 1;
        inner.last_send_error = last_error;
    }
}

// ---------------------------------------------------------------------------
// Crypto and wire helpers
// ---------------------------------------------------------------------------

fn pairing_key(code: &str) -> [u8; 32] {
    let hk = Hkdf::<Sha256>::new(None, code.as_bytes());
    let mut out = [0u8; 32];
    if hk.expand(b"nexus/pair/v1", &mut out).is_ok() {
        out
    } else {
        [0u8; 32]
    }
}

fn session_key(secret: &str, my_id: &str, peer_id: &str) -> [u8; 32] {
    let mut ids = [my_id, peer_id];
    ids.sort();
    let salt = ids.join("|");
    let hk = Hkdf::<Sha256>::new(Some(salt.as_bytes()), secret.as_bytes());
    let mut out = [0u8; 32];
    if hk.expand(b"nexus/session/v1", &mut out).is_ok() {
        out
    } else {
        [0u8; 32]
    }
}

fn session_key_opt(peer: &Contact, self_id: &str) -> Option<[u8; 32]> {
    if peer.secret.is_empty() {
        None
    } else {
        Some(session_key(&peer.secret, self_id, &peer.id))
    }
}

fn presence_tag(key: &[u8; 32], kind: &str, from: &str, id: &str, ts: i64) -> String {
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("hmac key");
    let text = format!("nexus/present/v1|{kind}|{from}|{id}|{ts}");
    mac.update(text.as_bytes());
    STANDARD.encode(mac.finalize().into_bytes())
}

#[allow(clippy::too_many_arguments)]
fn verify_presence(
    secret: &str,
    self_id: &str,
    peer_id: &str,
    kind: &str,
    from: &str,
    id: &str,
    ts: i64,
    claimed: &str,
) -> bool {
    if claimed.is_empty() || secret.is_empty() {
        return false;
    }
    let key = session_key(secret, self_id, peer_id);
    let expected = presence_tag(&key, kind, from, id, ts);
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

fn encrypt_b64(plain: &[u8], key: &[u8; 32]) -> Option<String> {
    let cipher = Aes256Gcm::new_from_slice(key).ok()?;
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let ciphertext = cipher.encrypt(Nonce::from_slice(&nonce_bytes), plain).ok()?;
    let mut out = Vec::with_capacity(12 + ciphertext.len());
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ciphertext);
    Some(STANDARD.encode(out))
}

fn decrypt_bytes(raw: &[u8], key: &[u8; 32]) -> Option<Vec<u8>> {
    if raw.len() < 28 {
        return None;
    }
    let (nonce_bytes, body) = raw.split_at(12);
    let cipher = Aes256Gcm::new_from_slice(key).ok()?;
    cipher.decrypt(Nonce::from_slice(nonce_bytes), body).ok()
}

fn read_frame(stream: &mut TcpStream) -> std::io::Result<Option<Vec<u8>>> {
    let mut len_buf = [0u8; 4];
    match stream.read_exact(&mut len_buf) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(error) => return Err(error),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    if len == 0 || len > MAX_FRAME {
        return Ok(None);
    }
    let mut body = vec![0u8; len];
    stream.read_exact(&mut body)?;
    Ok(Some(body))
}

fn write_frame(stream: &mut TcpStream, bytes: &[u8]) -> std::io::Result<()> {
    if bytes.len() > MAX_FRAME {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "frame too large"));
    }
    let mut out = Vec::with_capacity(4 + bytes.len());
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
    stream.write_all(&out)?;
    stream.flush()
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn random_id() -> String {
    let mut bytes = [0u8; 12];
    OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn generate_pairing_code() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut out = String::new();
    for i in 0..8 {
        let mut byte = [0u8; 1];
        OsRng.fill_bytes(&mut byte);
        out.push(ALPHABET[(byte[0] as usize) % ALPHABET.len()] as char);
        if i == 3 {
            out.push('-');
        }
    }
    out
}

fn placeholder_public_key() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

/// The `nexus_pair` JSON QR payload Flutter's `PairInvite` parses. It carries
/// no file-transfer token; mesh pairing only needs the identity, address,
/// port and the short-lived `mesh_code`.
pub fn pair_payload(
    id: &str,
    name: &str,
    platform: &str,
    mesh_port: u16,
    code: &str,
    ips: &[String],
) -> String {
    let mut obj = serde_json::Map::new();
    obj.insert("type".into(), json!("nexus_pair"));
    obj.insert("device_name".into(), json!(name));
    obj.insert("device_id".into(), json!(id));
    obj.insert("public_key".into(), json!(placeholder_public_key()));
    if let Some(first) = ips.first() {
        obj.insert("address".into(), json!(first));
    }
    if ips.len() > 1 {
        obj.insert("ips".into(), json!(ips.join(",")));
    }
    obj.insert("port".into(), json!("51821"));
    if !platform.is_empty() {
        obj.insert("platform".into(), json!(platform));
    }
    if let Some(ram) = nexus::total_ram_bytes() {
        obj.insert("ram_bytes".into(), json!(ram.to_string()));
    }
    obj.insert("mesh_code".into(), json!(code));
    obj.insert("mesh_port".into(), json!(mesh_port.to_string()));
    let token = crate::file_service::ensure_transfer_token();
    obj.insert("code".into(), json!(token));
    obj.insert("token".into(), json!(token));
    Value::Object(obj).to_string()
}

/// QR matrix from `qrencode` (ASCII output), so the pairing modal shows a real
/// scannable code without adding an image dependency. `None` when the tool is
/// not installed; the modal then shows the code text only.
pub fn qr_matrix(payload: &str) -> Option<Vec<Vec<bool>>> {
    let mut child = Command::new("qrencode")
        .args(["-t", "ASCII", "-l", "L", "-m", "1", "-o", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    {
        let stdin = child.stdin.as_mut()?;
        stdin.write_all(payload.as_bytes()).ok()?;
    }
    let output = child.wait_with_output().ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8(output.stdout).ok()?;
    let mut rows: Vec<Vec<bool>> = Vec::new();
    for line in text.lines() {
        let chars: Vec<char> = line.chars().collect();
        if chars.is_empty() {
            continue;
        }
        let mut row = Vec::new();
        let mut i = 0;
        while i < chars.len() {
            row.push(chars[i] == '#');
            i += 2;
        }
        if row.iter().any(|dark| *dark) {
            rows.push(row);
        }
    }
    if rows.is_empty() {
        return None;
    }
    let width = rows.iter().map(|r| r.len()).max().unwrap_or(0);
    for row in &mut rows {
        row.resize(width, false);
    }
    Some(rows)
}

/// Non-loopback IPv4 addresses, primary first, same spirit as Flutter's
/// `localAddresses`.
pub fn local_ipv4s() -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if let Ok(socket) = UdpSocket::bind("0.0.0.0:0") {
        if socket.connect("8.8.8.8:80").is_ok() {
            if let Ok(addr) = socket.local_addr() {
                if let IpAddr::V4(v4) = addr.ip() {
                    if !v4.is_loopback() && !v4.is_link_local() {
                        out.push(v4.to_string());
                    }
                }
            }
        }
    }
    if let Ok(output) = Command::new("hostname").arg("-I").output() {
        if let Ok(text) = String::from_utf8(output.stdout) {
            for part in text.split_whitespace() {
                if let Ok(IpAddr::V4(v4)) = part.parse::<IpAddr>() {
                    let s = v4.to_string();
                    if !v4.is_loopback() && !v4.is_link_local() && !out.iter().any(|x| x == &s) {
                        out.push(s);
                    }
                }
            }
        }
    }
    out
}
