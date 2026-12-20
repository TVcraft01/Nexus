//! Local bridge between the Flutter PC app and this core.
//!
//! The Flutter app keeps pairing, permissions, the shared iroh endpoint (UDP
//! 51823) and every screen. For each inbound split connection it forwards raw
//! iroh pipe bytes over stdin using the small record format below. The core
//! identifies the paired peer by trying its split keys, owns the sealed
//! protocol, runs the PC layer range and sends sealed reply bytes back on
//! stdout, which Flutter writes to the same iroh pipe. The phone sees exactly
//! the protocol it already speaks.
//!
//! Record: `u32 BE length | u8 type | body`. No key, prompt or tensor is ever
//! written to a log.

use std::cell::Cell;
use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde::Deserialize;

use crate::engine::{ModelCache, ModelError};
use crate::layer::{REAL_LAYER_CUT, REAL_TOTAL_LAYERS};
use crate::protocol::{codes, open, seal_frame, FrameDecoder, SplitMessage, MAX_FRAME_BYTES};
use crate::stage::{ModelLoader, SplitStage, StageDeadlines};

/// Record types from Flutter to the core.
pub const REC_INIT: u8 = 0x10;
pub const REC_OPEN: u8 = 0x11;
pub const REC_DATA: u8 = 0x12;
pub const REC_PERMISSION: u8 = 0x13;
pub const REC_CLOSE: u8 = 0x14;

/// Record types from the core to Flutter.
pub const REC_OUT_DATA: u8 = 0x21;
pub const REC_OUT_CLOSE: u8 = 0x22;

/// The longest legal bridge record (one split frame or a 64 KiB pipe chunk).
pub const MAX_BRIDGE_RECORD: usize = MAX_FRAME_BYTES + 64 * 1024;

/// One outbound event for Flutter.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BridgeEvent {
    /// Sealed, length-prefixed split frames to write to the iroh pipe.
    Data(Vec<u8>),
    /// Close the pipe for this connection.
    Close,
}

/// Initial configuration sent once when the bridge starts.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InitConfig {
    #[serde(default)]
    pub model_path: Option<String>,
    #[serde(default = "default_layer_start")]
    pub layer_start: usize,
    #[serde(default = "default_layer_end")]
    pub layer_end: usize,
    #[serde(default = "default_context")]
    pub context: usize,
    #[serde(default)]
    pub threads: usize,
}

fn default_layer_start() -> usize {
    REAL_LAYER_CUT
}
fn default_layer_end() -> usize {
    REAL_TOTAL_LAYERS
}
fn default_context() -> usize {
    512
}

impl Default for InitConfig {
    fn default() -> Self {
        Self {
            model_path: None,
            layer_start: default_layer_start(),
            layer_end: default_layer_end(),
            context: default_context(),
            threads: 0,
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct OpenConfig {
    candidates: Vec<CandidateConfig>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CandidateConfig {
    peer_id: String,
    key: String,
    allowed: bool,
}

struct Candidate {
    key: [u8; 32],
    allowed: Rc<Cell<bool>>,
}

struct InboundConnection {
    decoder: FrameDecoder,
    candidates: Vec<Candidate>,
    allowed_by_id: HashMap<String, Rc<Cell<bool>>>,
    key: Option<[u8; 32]>,
    stage: Option<SplitStage>,
    loader: Rc<dyn ModelLoader>,
    deadlines: StageDeadlines,
    closed: bool,
}

impl InboundConnection {
    fn new(config: OpenConfig, loader: Rc<dyn ModelLoader>, deadlines: StageDeadlines) -> Self {
        let mut candidates = Vec::new();
        let mut allowed_by_id = HashMap::new();
        for raw in config.candidates {
            let Ok(bytes) = BASE64.decode(raw.key.trim()) else {
                continue;
            };
            if bytes.len() != 32 {
                continue;
            }
            let mut key = [0u8; 32];
            key.copy_from_slice(&bytes);
            let allowed = Rc::new(Cell::new(raw.allowed));
            allowed_by_id.insert(raw.peer_id, Rc::clone(&allowed));
            candidates.push(Candidate { key, allowed });
        }
        Self {
            decoder: FrameDecoder::new(),
            candidates,
            allowed_by_id,
            key: None,
            stage: None,
            loader,
            deadlines,
            closed: false,
        }
    }

    fn set_allowed(&self, peer_id: &str, allowed: bool) {
        if let Some(cell) = self.allowed_by_id.get(peer_id) {
            cell.set(allowed);
        }
    }

    fn feed(&mut self, chunk: &[u8], now: Instant) -> Vec<BridgeEvent> {
        let mut events = Vec::new();
        if self.closed {
            events.push(BridgeEvent::Close);
            return events;
        }
        if self.decoder.add(chunk).is_err() {
            self.closed = true;
            events.push(BridgeEvent::Close);
            return events;
        }
        let mut out = Vec::new();
        loop {
            match self.decoder.take_frame() {
                Ok(Some(body)) => {
                    if self.process_body(&body, now, &mut out) {
                        self.closed = true;
                        break;
                    }
                }
                Ok(None) => break,
                Err(_) => {
                    self.closed = true;
                    events.push(BridgeEvent::Close);
                    return events;
                }
            }
        }
        if !out.is_empty() {
            events.push(BridgeEvent::Data(out));
        }
        if self.closed && !events.contains(&BridgeEvent::Close) {
            events.push(BridgeEvent::Close);
        }
        events
    }

    /// Returns true when the connection must close.
    fn process_body(&mut self, body: &[u8], now: Instant, out: &mut Vec<u8>) -> bool {
        if self.stage.is_none() {
            if self.candidates.is_empty() {
                return true;
            }
            let mut opened: Option<(SplitMessage, [u8; 32], Rc<Cell<bool>>)> = None;
            for candidate in &self.candidates {
                match open(body, &candidate.key) {
                    Ok(message) => {
                        opened = Some((message, candidate.key, Rc::clone(&candidate.allowed)));
                        break;
                    }
                    Err(error) if error.code == codes::AUTH_FAILED => continue,
                    Err(_) => return true,
                }
            }
            let Some((message, key, allowed)) = opened else {
                return true;
            };
            let can_serve = Rc::new(move || allowed.get());
            let on_rejected = Rc::new(|code: &str| {
                // Fixed code only; never a prompt, token or tensor.
                eprintln!("NEXUS core: stage refused {code}");
            });
            let stage = SplitStage::new(
                Rc::clone(&self.loader),
                can_serve,
                self.deadlines,
                Some(on_rejected),
            );
            self.key = Some(key);
            self.stage = Some(stage);
            return self.dispatch(message, now, out);
        }
        let Some(message) = self.take_message(body) else {
            return true;
        };
        self.dispatch(message, now, out)
    }

    fn take_message(&self, body: &[u8]) -> Option<SplitMessage> {
        let key = self.key?;
        open(body, &key).ok()
    }

    fn dispatch(&mut self, message: SplitMessage, now: Instant, out: &mut Vec<u8>) -> bool {
        let Some(stage) = self.stage.as_mut() else {
            return true;
        };
        let outcome = stage.on_message(message, now);
        self.append_frames(&outcome.messages, out)
    }

    fn append_frames(&self, messages: &[SplitMessage], out: &mut Vec<u8>) -> bool {
        let Some(key) = self.key else {
            return true;
        };
        for message in messages {
            match seal_frame(message, &key) {
                Ok(frame) => out.extend_from_slice(&frame),
                Err(_) => return true,
            }
        }
        false
    }

    fn tick(&mut self, now: Instant) -> Vec<BridgeEvent> {
        let mut events = Vec::new();
        if self.closed {
            return events;
        }
        let Some(stage) = self.stage.as_mut() else {
            return events;
        };
        let outcome = stage.tick(now);
        if outcome.messages.is_empty() {
            return events;
        }
        let mut out = Vec::new();
        if !self.append_frames(&outcome.messages, &mut out) {
            self.closed = true;
            events.push(BridgeEvent::Data(out));
            events.push(BridgeEvent::Close);
        } else if !out.is_empty() {
            events.push(BridgeEvent::Data(out));
        }
        events
    }
}

/// The long-lived core-side state for one PC app process.
pub struct Bridge {
    loader: Rc<dyn ModelLoader>,
    deadlines: StageDeadlines,
    connections: HashMap<u32, InboundConnection>,
}

impl Bridge {
    pub fn new(config: InitConfig) -> Result<Self, ModelError> {
        if config.layer_start >= config.layer_end
            || config.layer_end > REAL_TOTAL_LAYERS
            || config.context == 0
            || config.context > 4096
        {
            return Err(ModelError::new(codes::BAD_MESSAGE, "bad init config"));
        }
        let cache = Rc::new(ModelCache::new(
            config.model_path.map(PathBuf::from),
            config.layer_start,
            config.layer_end,
            config.context,
            config.threads,
        ));
        let loader: Rc<dyn ModelLoader> = cache;
        Ok(Self {
            loader,
            deadlines: StageDeadlines::real(),
            connections: HashMap::new(),
        })
    }

    /// Apply one decoded record and return events to write to the app.
    pub fn handle_record(
        &mut self,
        kind: u8,
        body: &[u8],
        now: Instant,
    ) -> Vec<(u32, BridgeEvent)> {
        let mut out = Vec::new();
        match kind {
            REC_OPEN => {
                if body.len() < 4 {
                    return out;
                }
                let conn_id = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                let config: OpenConfig = match serde_json::from_slice(&body[4..]) {
                    Ok(config) => config,
                    Err(_) => {
                        out.push((conn_id, BridgeEvent::Close));
                        return out;
                    }
                };
                let conn = InboundConnection::new(config, Rc::clone(&self.loader), self.deadlines);
                if conn.candidates.is_empty() {
                    out.push((conn_id, BridgeEvent::Close));
                } else {
                    self.connections.insert(conn_id, conn);
                }
            }
            REC_DATA => {
                if body.len() < 4 {
                    return out;
                }
                let conn_id = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                let Some(conn) = self.connections.get_mut(&conn_id) else {
                    out.push((conn_id, BridgeEvent::Close));
                    return out;
                };
                for event in conn.feed(&body[4..], now) {
                    out.push((conn_id, event));
                }
                if conn.closed {
                    self.connections.remove(&conn_id);
                }
            }
            REC_PERMISSION => {
                if body.len() < 6 {
                    return out;
                }
                let conn_id = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                let allowed = body[body.len() - 1] != 0;
                let peer = match std::str::from_utf8(&body[4..body.len() - 1]) {
                    Ok(peer) => peer,
                    Err(_) => return out,
                };
                if let Some(conn) = self.connections.get(&conn_id) {
                    conn.set_allowed(peer, allowed);
                }
            }
            REC_CLOSE => {
                if body.len() < 4 {
                    return out;
                }
                let conn_id = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                self.connections.remove(&conn_id);
            }
            _ => {}
        }
        out
    }

    /// Check stage idle deadlines and return any timeout errors.
    pub fn tick(&mut self, now: Instant) -> Vec<(u32, BridgeEvent)> {
        let mut out = Vec::new();
        let mut closed = Vec::new();
        for (conn_id, conn) in self.connections.iter_mut() {
            for event in conn.tick(now) {
                out.push((*conn_id, event));
            }
            if conn.closed {
                closed.push(*conn_id);
            }
        }
        for conn_id in closed {
            self.connections.remove(&conn_id);
        }
        out
    }
}

/// Encode one bridge record.
pub fn encode_record(kind: u8, body: &[u8]) -> Vec<u8> {
    let len = 1 + body.len();
    let mut out = Vec::with_capacity(4 + len);
    out.extend_from_slice(&(len as u32).to_be_bytes());
    out.push(kind);
    out.extend_from_slice(body);
    out
}

/// Decode one bridge record, returning None on a clean end of stream.
pub fn decode_record(reader: &mut impl Read) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut len_buf = [0u8; 4];
    let mut read = 0usize;
    while read < 4 {
        match reader.read(&mut len_buf[read..]) {
            Ok(0) if read == 0 => return Ok(None),
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "short bridge record length",
                ));
            }
            Ok(n) => read += n,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    let length = u32::from_be_bytes(len_buf) as usize;
    if length == 0 || length > MAX_BRIDGE_RECORD {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "bridge record too large",
        ));
    }
    let mut buf = vec![0u8; length];
    reader.read_exact(&mut buf)?;
    let kind = buf[0];
    Ok(Some((kind, buf[1..].to_vec())))
}

/// Write [kind,payload] records for one connection event.
fn write_event(writer: &mut impl Write, conn_id: u32, event: &BridgeEvent) -> io::Result<()> {
    match event {
        BridgeEvent::Data(bytes) => {
            let mut body = Vec::with_capacity(4 + bytes.len());
            body.extend_from_slice(&conn_id.to_be_bytes());
            body.extend_from_slice(bytes);
            writer.write_all(&encode_record(REC_OUT_DATA, &body))?;
        }
        BridgeEvent::Close => {
            writer.write_all(&encode_record(REC_OUT_CLOSE, &conn_id.to_be_bytes()))?;
        }
    }
    Ok(())
}

/// Run the bridge on standard input/output until the app closes stdin.
///
/// The first record must be [REC_INIT]. Model compute runs on this thread;
/// stdin is read on a helper thread so idle timeouts still fire while the
/// core waits for the next frame.
pub fn serve_stdio() -> io::Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = stdin.lock();
    #[allow(unused_mut)]
    let init = match decode_record(&mut reader)? {
        Some((REC_INIT, body)) => body,
        _ => {
            eprintln!("NEXUS core: missing init record");
            std::process::exit(2);
        }
    };
    let config: InitConfig = match serde_json::from_slice(&init) {
        Ok(config) => config,
        Err(_) => {
            eprintln!("NEXUS core: bad init record");
            std::process::exit(2);
        }
    };
    // Release the stdin lock before the reader thread takes it.
    drop(reader);
    let mut bridge = match Bridge::new(config) {
        Ok(bridge) => bridge,
        Err(_) => {
            eprintln!("NEXUS core: bad init config");
            std::process::exit(2);
        }
    };

    enum Input {
        Record(u8, Vec<u8>),
        End,
    }
    let (tx, rx) = std::sync::mpsc::channel::<Input>();
    let _reader_thread = std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut reader = stdin.lock();
        loop {
            match decode_record(&mut reader) {
                Ok(Some((kind, body))) => {
                    if tx.send(Input::Record(kind, body)).is_err() {
                        break;
                    }
                }
                Ok(None) => {
                    let _ = tx.send(Input::End);
                    break;
                }
                Err(_) => {
                    let _ = tx.send(Input::End);
                    break;
                }
            }
        }
    });

    let mut writer = stdout.lock();
    loop {
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(Input::Record(kind, body)) => {
                let now = Instant::now();
                let events = bridge.handle_record(kind, &body, now);
                if !events.is_empty() {
                    for (conn_id, event) in events {
                        write_event(&mut writer, conn_id, &event)?;
                    }
                    writer.flush()?;
                }
            }
            Ok(Input::End) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                let now = Instant::now();
                let events = bridge.tick(now);
                if !events.is_empty() {
                    for (conn_id, event) in events {
                        write_event(&mut writer, conn_id, &event)?;
                    }
                    writer.flush()?;
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::derive_split_key;
    use crate::protocol::{encode_frame_body, seal_frame, SplitMessageType, SplitTensor};
    use crate::reference::{
        reference_model_hash, reference_tokenizer_hash, REF_DIM, REF_LAYER_CUT, REF_MAX_TOKENS,
        REF_TOTAL_LAYERS,
    };

    struct Harness {
        bridge: Bridge,
        conn_id: u32,
        key: [u8; 32],
        session: String,
        now: Instant,
    }

    impl Harness {
        fn new() -> Self {
            let key = derive_split_key("shared-secret", "phone-1", "pc-1").unwrap();
            let mut bridge = Bridge::new(InitConfig {
                model_path: None,
                layer_start: 8,
                layer_end: 16,
                context: 512,
                threads: 2,
            })
            .unwrap();
            let conn_id: u32 = 1;
            let open = serde_json::json!({
                "candidates": [{
                    "peerId": "phone-1",
                    "key": BASE64.encode(key),
                    "allowed": true,
                }]
            });
            let mut body = conn_id.to_be_bytes().to_vec();
            body.extend_from_slice(&serde_json::to_vec(&open).unwrap());
            let now = Instant::now();
            let out = bridge.handle_record(REC_OPEN, &body, now);
            assert!(out.is_empty());
            Self {
                bridge,
                conn_id,
                key,
                session: "abcdefgh12345678".to_string(),
                now,
            }
        }

        fn send(&mut self, message: &SplitMessage) -> Vec<BridgeEvent> {
            let frame = match seal_frame(message, &self.key) {
                Ok(frame) => frame,
                Err(_) => return vec![BridgeEvent::Close],
            };
            let mut body = self.conn_id.to_be_bytes().to_vec();
            body.extend_from_slice(&frame);
            self.bridge
                .handle_record(REC_DATA, &body, self.now)
                .into_iter()
                .map(|(_, event)| event)
                .collect()
        }
    }

    fn decode_events(key: &[u8], events: &[BridgeEvent]) -> Vec<SplitMessage> {
        let mut out = Vec::new();
        for event in events {
            let BridgeEvent::Data(bytes) = event else {
                continue;
            };
            let mut decoder = FrameDecoder::new();
            decoder.add(bytes).unwrap();
            while let Some(body) = decoder.take_frame().unwrap() {
                out.push(open(&body, key).unwrap());
            }
        }
        out
    }

    fn prepare(session: &str) -> SplitMessage {
        SplitMessage::new(SplitMessageType::Prepare, session, 0)
            .with_model_hash(reference_model_hash())
            .with_tokenizer_hash(reference_tokenizer_hash())
            .with_layer_cut(REF_LAYER_CUT as i64)
            .with_tensor(SplitTensor::zeros(vec![REF_DIM]).unwrap())
            .with_max_tokens(REF_MAX_TOKENS as i64)
    }

    #[test]
    fn reference_flow_over_bridge_records() {
        let mut h = Harness::new();
        let ready_events = h.send(&prepare(&h.session));
        let ready = decode_events(&h.key, &ready_events);
        assert_eq!(ready.len(), 1);
        assert_eq!(ready[0].msg_type, SplitMessageType::Ready);
        assert_eq!(ready[0].total_layers, Some(REF_TOTAL_LAYERS as i64));
        assert_eq!(ready[0].seq, 0);

        let prefill = SplitMessage::new(SplitMessageType::Prefill, h.session.clone(), 1)
            .with_tensor(SplitTensor::new(vec![2, REF_DIM], vec![0.05; 2 * REF_DIM]).unwrap());
        let events = h.send(&prefill);
        let messages = decode_events(&h.key, &events);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0].msg_type, SplitMessageType::Token);
        assert_eq!(messages[0].pos, Some(0));
    }

    #[test]
    fn plaintext_and_wrong_key_close_the_connection() {
        let mut h = Harness::new();
        let plain = serde_json::to_vec(&prepare(&h.session).to_json()).unwrap();
        let frame = encode_frame_body(&plain).unwrap();
        let mut body = h.conn_id.to_be_bytes().to_vec();
        body.extend_from_slice(&frame);
        let events = h.bridge.handle_record(REC_DATA, &body, h.now);
        assert!(events.iter().any(|(_, e)| *e == BridgeEvent::Close));

        let mut h = Harness::new();
        let wrong_key = [9u8; 32];
        let frame = seal_frame(&prepare(&h.session), &wrong_key).unwrap();
        let mut body = h.conn_id.to_be_bytes().to_vec();
        body.extend_from_slice(&frame);
        let events = h.bridge.handle_record(REC_DATA, &body, h.now);
        assert!(events.iter().any(|(_, e)| *e == BridgeEvent::Close));
    }

    #[test]
    fn permission_revoked_before_prepare_is_refused() {
        let mut h = Harness::new();
        let mut body = h.conn_id.to_be_bytes().to_vec();
        body.extend_from_slice(b"phone-1");
        body.push(0);
        h.bridge.handle_record(REC_PERMISSION, &body, h.now);
        let events = h.send(&prepare(&h.session));
        let messages = decode_events(&h.key, &events);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0].msg_type, SplitMessageType::Error);
        assert_eq!(
            messages[0].code.as_deref(),
            Some(codes::PERMISSION_REQUIRED)
        );
    }

    #[test]
    fn record_codec_round_trips_and_refuses_bad_lengths() {
        let encoded = encode_record(REC_DATA, b"hello");
        let mut cursor = io::Cursor::new(encoded.clone());
        let (kind, body) = decode_record(&mut cursor).unwrap().unwrap();
        assert_eq!(kind, REC_DATA);
        assert_eq!(body, b"hello");
        assert!(decode_record(&mut cursor).unwrap().is_none());

        let mut bad = io::Cursor::new(vec![0u8, 0, 0, 0]);
        assert!(decode_record(&mut bad).is_err());
        let mut huge = io::Cursor::new((MAX_BRIDGE_RECORD as u32 + 1).to_be_bytes().to_vec());
        assert!(decode_record(&mut huge).is_err());
    }
}
