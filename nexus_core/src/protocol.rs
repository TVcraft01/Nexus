//! Version 1 of the split wire protocol.
//!
//! This is a direct port of `lib/split/split_protocol.dart`: the same JSON
//! message shapes, the same 32-bit float tensors, the same hard caps and the
//! same sealed envelope. Nothing here logs a prompt, a token or a tensor.

use std::fmt;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde_json::{json, Map, Value};

pub mod codes {
    pub const PLAINTEXT_REJECTED: &str = "plaintext_rejected";
    pub const OVERSIZED_FRAME: &str = "oversized_frame";
    pub const MALFORMED_FRAME: &str = "malformed_frame";
    pub const AUTH_FAILED: &str = "auth_failed";
    pub const UNPAIRED: &str = "unpaired";
    pub const UNSUPPORTED_VERSION: &str = "unsupported_version";
    pub const UNKNOWN_TYPE: &str = "unknown_type";
    pub const BAD_MESSAGE: &str = "bad_message";
    pub const PERMISSION_REQUIRED: &str = "permission_required";
    pub const PERMISSION_REVOKED: &str = "permission_revoked";
    pub const MODEL_MISMATCH: &str = "model_mismatch";
    pub const TOKENIZER_MISMATCH: &str = "tokenizer_mismatch";
    pub const LAYER_CUT_MISMATCH: &str = "layer_cut_mismatch";
    pub const TENSOR_MISMATCH: &str = "tensor_mismatch";
    pub const DUPLICATE_FRAME: &str = "duplicate_frame";
    pub const REORDERED_FRAME: &str = "reordered_frame";
    pub const UNKNOWN_SESSION: &str = "unknown_session";
    pub const SESSION_BUSY: &str = "session_busy";
    pub const TIMEOUT: &str = "timeout";
    pub const DISCONNECTED: &str = "disconnected";
    pub const NO_DIRECT_ROUTE: &str = "no_direct_route";
    pub const STAGE_ERROR: &str = "stage_error";
    pub const DISABLED: &str = "disabled";
    pub const MODEL_MISSING: &str = "model_missing";
    pub const MODEL_LOAD_FAILED: &str = "model_load_failed";
    pub const NOT_ENOUGH_MEMORY: &str = "not_enough_memory";
    pub const NATIVE_UNAVAILABLE: &str = "native_unavailable";
}

pub const SPLIT_PROTOCOL_VERSION: u64 = 1;
pub const SPLIT_ENVELOPE_VERSION: u64 = 1;
pub const SPLIT_ALPN: &str = "nexus/split/1";

pub const MAX_FRAME_BYTES: usize = 1024 * 1024;
pub const MAX_TENSOR_BYTES: usize = 512 * 1024;
pub const MAX_TENSOR_ELEMENTS: usize = 131_072;
pub const MAX_TENSOR_RANK: usize = 4;
pub const MAX_PROMPT_TOKENS: usize = 64;
pub const MAX_TOKENS: usize = 64;
pub const MAX_POS: usize = 1024;
pub const MAX_SESSION_LENGTH: usize = 128;

/// A protocol refusal, with a fixed code and no payload values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SplitProtocolError {
    pub code: &'static str,
    pub detail: String,
}

impl SplitProtocolError {
    pub fn new(code: &'static str, detail: impl Into<String>) -> Self {
        Self {
            code,
            detail: detail.into(),
        }
    }
}

impl fmt::Display for SplitProtocolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.detail.is_empty() {
            write!(f, "SplitProtocolError({})", self.code)
        } else {
            write!(f, "SplitProtocolError({}: {})", self.code, self.detail)
        }
    }
}

impl std::error::Error for SplitProtocolError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitMessageType {
    Prepare,
    Ready,
    Prefill,
    Step,
    Token,
    Abort,
    Error,
    Health,
}

impl SplitMessageType {
    pub fn wire_name(self) -> &'static str {
        match self {
            Self::Prepare => "split.prepare",
            Self::Ready => "split.ready",
            Self::Prefill => "split.prefill",
            Self::Step => "split.step",
            Self::Token => "split.token",
            Self::Abort => "split.abort",
            Self::Error => "split.error",
            Self::Health => "split.health",
        }
    }

    pub fn from_wire(raw: &str) -> Option<Self> {
        match raw {
            "split.prepare" => Some(Self::Prepare),
            "split.ready" => Some(Self::Ready),
            "split.prefill" => Some(Self::Prefill),
            "split.step" => Some(Self::Step),
            "split.token" => Some(Self::Token),
            "split.abort" => Some(Self::Abort),
            "split.error" => Some(Self::Error),
            "split.health" => Some(Self::Health),
            _ => None,
        }
    }
}

/// A 32-bit float tensor: shape plus values. Only `f32` exists in version 1.
#[derive(Debug, Clone, PartialEq)]
pub struct SplitTensor {
    pub shape: Vec<usize>,
    pub values: Vec<f32>,
}

impl SplitTensor {
    pub fn new(shape: Vec<usize>, values: Vec<f32>) -> Result<Self, SplitProtocolError> {
        validate_tensor(&shape, values.len())?;
        Ok(Self { shape, values })
    }

    pub fn zeros(shape: Vec<usize>) -> Result<Self, SplitProtocolError> {
        let elements = tensor_elements(&shape)?;
        Ok(Self {
            shape,
            values: vec![0.0; elements],
        })
    }

    pub fn to_json(&self) -> Value {
        let mut bytes = Vec::with_capacity(self.values.len() * 4);
        for value in &self.values {
            bytes.extend_from_slice(&value.to_le_bytes());
        }
        json!({
            "shape": self.shape,
            "type": "f32",
            "data": BASE64.encode(bytes),
        })
    }

    pub fn from_json(raw: &Value) -> Result<Self, SplitProtocolError> {
        let map = raw
            .as_object()
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor is not a map"))?;
        let raw_shape = map
            .get("shape")
            .and_then(Value::as_array)
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor shape"))?;
        if raw_shape.is_empty() {
            return Err(SplitProtocolError::new(codes::BAD_MESSAGE, "tensor shape"));
        }
        let mut shape = Vec::with_capacity(raw_shape.len());
        for item in raw_shape {
            let dim = integer_value(item)
                .filter(|v| *v > 0)
                .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor shape"))?;
            if dim > usize::MAX as u128 || dim > MAX_TENSOR_ELEMENTS as u128 {
                return Err(SplitProtocolError::new(codes::BAD_MESSAGE, "tensor shape"));
            }
            shape.push(dim as usize);
        }
        if map.get("type").and_then(Value::as_str) != Some("f32") {
            return Err(SplitProtocolError::new(
                codes::TENSOR_MISMATCH,
                "only f32 is supported",
            ));
        }
        let raw_data = map
            .get("data")
            .and_then(Value::as_str)
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor data"))?;
        let bytes = BASE64
            .decode(raw_data)
            .map_err(|_| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor data"))?;
        let expected = tensor_elements(&shape)?;
        if bytes.len() != expected * 4 {
            return Err(SplitProtocolError::new(
                codes::TENSOR_MISMATCH,
                "tensor byte length",
            ));
        }
        if bytes.len() > MAX_TENSOR_BYTES {
            return Err(SplitProtocolError::new(
                codes::BAD_MESSAGE,
                "tensor too large",
            ));
        }
        let mut values = Vec::with_capacity(expected);
        for chunk in bytes.chunks_exact(4) {
            values.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
        SplitTensor::new(shape, values)
    }
}

fn tensor_elements(shape: &[usize]) -> Result<usize, SplitProtocolError> {
    if shape.is_empty() || shape.len() > MAX_TENSOR_RANK {
        return Err(SplitProtocolError::new(codes::BAD_MESSAGE, "tensor rank"));
    }
    let mut expected: usize = 1;
    for dim in shape {
        if *dim == 0 {
            return Err(SplitProtocolError::new(codes::BAD_MESSAGE, "tensor dim"));
        }
        expected = expected
            .checked_mul(*dim)
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor too large"))?;
        if expected > MAX_TENSOR_ELEMENTS {
            return Err(SplitProtocolError::new(
                codes::BAD_MESSAGE,
                "tensor too large",
            ));
        }
    }
    Ok(expected)
}

fn validate_tensor(shape: &[usize], values_len: usize) -> Result<(), SplitProtocolError> {
    let expected = tensor_elements(shape)?;
    if expected != values_len {
        return Err(SplitProtocolError::new(
            codes::BAD_MESSAGE,
            "tensor shape mismatch",
        ));
    }
    if values_len.saturating_mul(4) > MAX_TENSOR_BYTES {
        return Err(SplitProtocolError::new(
            codes::BAD_MESSAGE,
            "tensor too large",
        ));
    }
    Ok(())
}

/// One versioned message. Optional fields carry all eight types; `from_json`
/// enforces exactly which fields each type needs.
#[derive(Debug, Clone, PartialEq)]
pub struct SplitMessage {
    pub msg_type: SplitMessageType,
    pub session_id: String,
    pub seq: i64,
    pub pos: Option<i64>,
    pub token: Option<i64>,
    pub done: Option<bool>,
    pub model_hash: Option<String>,
    pub tokenizer_hash: Option<String>,
    pub layer_cut: Option<i64>,
    pub total_layers: Option<i64>,
    pub tensor: Option<SplitTensor>,
    pub max_tokens: Option<i64>,
    pub reason: Option<String>,
    pub code: Option<String>,
    pub message: Option<String>,
    pub nonce: Option<String>,
    pub reply: Option<bool>,
}

impl SplitMessage {
    pub fn new(msg_type: SplitMessageType, session_id: impl Into<String>, seq: i64) -> Self {
        Self {
            msg_type,
            session_id: session_id.into(),
            seq,
            pos: None,
            token: None,
            done: None,
            model_hash: None,
            tokenizer_hash: None,
            layer_cut: None,
            total_layers: None,
            tensor: None,
            max_tokens: None,
            reason: None,
            code: None,
            message: None,
            nonce: None,
            reply: None,
        }
    }

    pub fn health_reply(session_id: impl Into<String>, nonce: impl Into<String>) -> Self {
        Self::new(SplitMessageType::Health, session_id, 0)
            .with_nonce(nonce)
            .with_reply(true)
    }

    pub fn error(
        session_id: impl Into<String>,
        seq: i64,
        code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self::new(SplitMessageType::Error, session_id, seq)
            .with_code(code)
            .with_message(message)
    }

    pub fn token(
        session_id: impl Into<String>,
        seq: i64,
        token: i64,
        pos: i64,
        done: bool,
    ) -> Self {
        Self::new(SplitMessageType::Token, session_id, seq)
            .with_token(token)
            .with_pos(pos)
            .with_done(done)
    }

    pub fn with_pos(mut self, pos: i64) -> Self {
        self.pos = Some(pos);
        self
    }

    pub fn with_token(mut self, token: i64) -> Self {
        self.token = Some(token);
        self
    }

    pub fn with_done(mut self, done: bool) -> Self {
        self.done = Some(done);
        self
    }

    pub fn with_model_hash(mut self, hash: impl Into<String>) -> Self {
        self.model_hash = Some(hash.into());
        self
    }

    pub fn with_tokenizer_hash(mut self, hash: impl Into<String>) -> Self {
        self.tokenizer_hash = Some(hash.into());
        self
    }

    pub fn with_layer_cut(mut self, cut: i64) -> Self {
        self.layer_cut = Some(cut);
        self
    }

    pub fn with_total_layers(mut self, total: i64) -> Self {
        self.total_layers = Some(total);
        self
    }

    pub fn with_tensor(mut self, tensor: SplitTensor) -> Self {
        self.tensor = Some(tensor);
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: i64) -> Self {
        self.max_tokens = Some(max_tokens);
        self
    }

    pub fn with_reason(mut self, reason: impl Into<String>) -> Self {
        self.reason = Some(reason.into());
        self
    }

    pub fn with_code(mut self, code: impl Into<String>) -> Self {
        self.code = Some(code.into());
        self
    }

    pub fn with_message(mut self, message: impl Into<String>) -> Self {
        self.message = Some(message.into());
        self
    }

    pub fn with_nonce(mut self, nonce: impl Into<String>) -> Self {
        self.nonce = Some(nonce.into());
        self
    }

    pub fn with_reply(mut self, reply: bool) -> Self {
        self.reply = Some(reply);
        self
    }

    pub fn to_json(&self) -> Value {
        let mut obj = Map::new();
        obj.insert("v".into(), json!(SPLIT_PROTOCOL_VERSION));
        obj.insert("type".into(), json!(self.msg_type.wire_name()));
        obj.insert("session".into(), json!(self.session_id));
        obj.insert("seq".into(), json!(self.seq));
        if let Some(v) = self.pos {
            obj.insert("pos".into(), json!(v));
        }
        if let Some(v) = self.token {
            obj.insert("token".into(), json!(v));
        }
        if let Some(v) = self.done {
            obj.insert("done".into(), json!(v));
        }
        if let Some(v) = &self.model_hash {
            obj.insert("modelHash".into(), json!(v));
        }
        if let Some(v) = &self.tokenizer_hash {
            obj.insert("tokenizerHash".into(), json!(v));
        }
        if let Some(v) = self.layer_cut {
            obj.insert("layerCut".into(), json!(v));
        }
        if let Some(v) = self.total_layers {
            obj.insert("totalLayers".into(), json!(v));
        }
        if let Some(v) = &self.tensor {
            obj.insert("tensor".into(), v.to_json());
        }
        if let Some(v) = self.max_tokens {
            obj.insert("maxTokens".into(), json!(v));
        }
        if let Some(v) = &self.reason {
            obj.insert("reason".into(), json!(v));
        }
        if let Some(v) = &self.code {
            obj.insert("code".into(), json!(v));
        }
        if let Some(v) = &self.message {
            obj.insert("message".into(), json!(v));
        }
        if let Some(v) = &self.nonce {
            obj.insert("nonce".into(), json!(v));
        }
        if let Some(v) = self.reply {
            obj.insert("reply".into(), json!(v));
        }
        Value::Object(obj)
    }

    pub fn from_json(value: &Value) -> Result<Self, SplitProtocolError> {
        let map = value
            .as_object()
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "message"))?;
        let version = map
            .get("v")
            .and_then(integer_value)
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "version"))?;
        if version != SPLIT_PROTOCOL_VERSION as u128 {
            return Err(SplitProtocolError::new(codes::UNSUPPORTED_VERSION, ""));
        }
        let msg_type = map
            .get("type")
            .and_then(Value::as_str)
            .and_then(SplitMessageType::from_wire)
            .ok_or_else(|| SplitProtocolError::new(codes::UNKNOWN_TYPE, ""))?;
        let session_id = map
            .get("session")
            .and_then(Value::as_str)
            .filter(|s| valid_session_id(s))
            .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "session"))?
            .to_string();
        let seq = int_field(map, "seq", 0, 1_000_000_000)?;
        let mut msg = SplitMessage::new(msg_type, session_id, seq);
        match msg_type {
            SplitMessageType::Prepare => {
                msg.model_hash = Some(string_field(map, "modelHash", 128)?);
                msg.tokenizer_hash = Some(string_field(map, "tokenizerHash", 128)?);
                msg.layer_cut = Some(int_field(map, "layerCut", 0, 100_000)?);
                msg.tensor = Some(SplitTensor::from_json(
                    map.get("tensor")
                        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor"))?,
                )?);
                msg.max_tokens = Some(int_field(map, "maxTokens", 1, MAX_TOKENS as i64)?);
            }
            SplitMessageType::Ready => {
                let cut = int_field(map, "layerCut", 0, 100_000)?;
                let total = int_field(map, "totalLayers", 0, 100_000)?;
                if total < cut {
                    return Err(SplitProtocolError::new(codes::BAD_MESSAGE, "totalLayers"));
                }
                msg.model_hash = Some(string_field(map, "modelHash", 128)?);
                msg.tokenizer_hash = Some(string_field(map, "tokenizerHash", 128)?);
                msg.layer_cut = Some(cut);
                msg.total_layers = Some(total);
                msg.tensor = Some(SplitTensor::from_json(
                    map.get("tensor")
                        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor"))?,
                )?);
            }
            SplitMessageType::Prefill => {
                let tensor = SplitTensor::from_json(
                    map.get("tensor")
                        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor"))?,
                )?;
                if tensor.shape.len() != 2
                    || tensor.shape[0] < 1
                    || tensor.shape[0] > MAX_PROMPT_TOKENS
                {
                    return Err(SplitProtocolError::new(
                        codes::TENSOR_MISMATCH,
                        "prefill shape",
                    ));
                }
                msg.tensor = Some(tensor);
            }
            SplitMessageType::Step => {
                let tensor = SplitTensor::from_json(
                    map.get("tensor")
                        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, "tensor"))?,
                )?;
                if tensor.shape.len() != 1 {
                    return Err(SplitProtocolError::new(
                        codes::TENSOR_MISMATCH,
                        "step shape",
                    ));
                }
                msg.pos = Some(int_field(map, "pos", 1, MAX_POS as i64)?);
                msg.tensor = Some(tensor);
            }
            SplitMessageType::Token => {
                msg.token = Some(int_field(map, "token", 0, 1_000_000)?);
                msg.pos = Some(int_field(map, "pos", 0, MAX_POS as i64)?);
                msg.done = Some(map.get("done").and_then(Value::as_bool).unwrap_or(false));
            }
            SplitMessageType::Abort => {
                msg.reason = Some(string_field(map, "reason", 64)?);
            }
            SplitMessageType::Error => {
                msg.code = Some(string_field(map, "code", 64)?);
                msg.message = Some(
                    map.get("message")
                        .and_then(Value::as_str)
                        .map(|s| truncate_utf16(s, 300))
                        .unwrap_or_default(),
                );
            }
            SplitMessageType::Health => {
                msg.nonce = Some(string_field(map, "nonce", 64)?);
                msg.reply = Some(map.get("reply").and_then(Value::as_bool).unwrap_or(false));
            }
        }
        Ok(msg)
    }
}

fn integer_value(v: &Value) -> Option<u128> {
    if let Some(n) = v.as_u64() {
        return Some(n as u128);
    }
    if let Some(n) = v.as_i64() {
        if n >= 0 {
            return Some(n as u128);
        }
    }
    None
}

fn int_field(
    map: &Map<String, Value>,
    name: &str,
    min: i64,
    max: i64,
) -> Result<i64, SplitProtocolError> {
    let raw = map
        .get(name)
        .and_then(Value::as_i64)
        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, name))?;
    if raw < min || raw > max {
        return Err(SplitProtocolError::new(codes::BAD_MESSAGE, name));
    }
    Ok(raw)
}

fn string_field(
    map: &Map<String, Value>,
    name: &str,
    max: usize,
) -> Result<String, SplitProtocolError> {
    let raw = map
        .get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| SplitProtocolError::new(codes::BAD_MESSAGE, name))?;
    if raw.is_empty() || raw.encode_utf16().count() > max {
        return Err(SplitProtocolError::new(codes::BAD_MESSAGE, name));
    }
    Ok(raw.to_string())
}

fn valid_session_id(raw: &str) -> bool {
    let len = raw.len();
    (8..=MAX_SESSION_LENGTH).contains(&len)
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn truncate_utf16(raw: &str, max_units: usize) -> String {
    if raw.encode_utf16().count() <= max_units {
        return raw.to_string();
    }
    let mut out = String::new();
    let mut units = 0usize;
    for ch in raw.chars() {
        let w = ch.len_utf16();
        if units + w > max_units {
            break;
        }
        out.push(ch);
        units += w;
    }
    out
}

/// The encrypted envelope. Every split frame is `{"split":1,"enc":"..."}`;
/// a frame that carries message fields in the clear is refused as plaintext.
pub fn encode_frame_body(body: &[u8]) -> Result<Vec<u8>, SplitProtocolError> {
    if body.len() > MAX_FRAME_BYTES {
        return Err(SplitProtocolError::new(codes::OVERSIZED_FRAME, ""));
    }
    let mut out = Vec::with_capacity(4 + body.len());
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(body);
    Ok(out)
}

/// Seals `message` with the pair's split key and returns the frame body.
pub fn seal(message: &SplitMessage, key: &[u8]) -> Result<Vec<u8>, SplitProtocolError> {
    let clear = serde_json::to_vec(&message.to_json())
        .map_err(|_| SplitProtocolError::new(codes::BAD_MESSAGE, "json"))?;
    if clear.len() > MAX_FRAME_BYTES {
        return Err(SplitProtocolError::new(codes::OVERSIZED_FRAME, ""));
    }
    let enc = crate::crypto::encrypt_to_b64(&clear, key)?;
    let envelope = json!({
        "split": SPLIT_ENVELOPE_VERSION,
        "enc": enc,
    });
    serde_json::to_vec(&envelope)
        .map_err(|_| SplitProtocolError::new(codes::BAD_MESSAGE, "envelope"))
}

/// Seals and length-prefixes one message for a stream.
pub fn seal_frame(message: &SplitMessage, key: &[u8]) -> Result<Vec<u8>, SplitProtocolError> {
    let body = seal(message, key)?;
    encode_frame_body(&body)
}

/// Opens a frame body. Refuses plaintext, wrong keys, wrong versions and
/// oversized frames with a [SplitProtocolError].
pub fn open(body: &[u8], key: &[u8]) -> Result<SplitMessage, SplitProtocolError> {
    if body.len() > MAX_FRAME_BYTES {
        return Err(SplitProtocolError::new(codes::OVERSIZED_FRAME, ""));
    }
    let decoded: Value = serde_json::from_slice(body)
        .map_err(|_| SplitProtocolError::new(codes::MALFORMED_FRAME, ""))?;
    let map = decoded
        .as_object()
        .ok_or_else(|| SplitProtocolError::new(codes::MALFORMED_FRAME, ""))?;
    if !map.get("enc").map(Value::is_string).unwrap_or(false) {
        return Err(SplitProtocolError::new(codes::PLAINTEXT_REJECTED, ""));
    }
    if map.get("split").and_then(Value::as_u64) != Some(SPLIT_ENVELOPE_VERSION) {
        return Err(SplitProtocolError::new(codes::UNSUPPORTED_VERSION, ""));
    }
    let enc = map.get("enc").and_then(Value::as_str).unwrap_or("");
    let clear = crate::crypto::decrypt_from_b64(enc, key)
        .map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, ""))?;
    let value: Value = serde_json::from_slice(&clear)
        .map_err(|_| SplitProtocolError::new(codes::MALFORMED_FRAME, ""))?;
    if !value.is_object() {
        return Err(SplitProtocolError::new(codes::MALFORMED_FRAME, ""));
    }
    SplitMessage::from_json(&value)
}

/// Splits a byte stream into frame bodies, enforcing [MAX_FRAME_BYTES] before
/// a length is ever trusted. One decoder per connection.
#[derive(Debug, Default)]
pub struct FrameDecoder {
    buffer: Vec<u8>,
    failed: bool,
}

impl FrameDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, chunk: &[u8]) -> Result<(), SplitProtocolError> {
        if self.failed {
            return Ok(());
        }
        if self.buffer.len() + chunk.len() > MAX_FRAME_BYTES + 4 {
            self.failed = true;
            self.buffer.clear();
            return Err(SplitProtocolError::new(codes::OVERSIZED_FRAME, ""));
        }
        self.buffer.extend_from_slice(chunk);
        Ok(())
    }

    pub fn take_frame(&mut self) -> Result<Option<Vec<u8>>, SplitProtocolError> {
        if self.failed || self.buffer.len() < 4 {
            return Ok(None);
        }
        let length = u32::from_be_bytes([
            self.buffer[0],
            self.buffer[1],
            self.buffer[2],
            self.buffer[3],
        ]) as usize;
        if length > MAX_FRAME_BYTES {
            self.failed = true;
            self.buffer.clear();
            return Err(SplitProtocolError::new(codes::OVERSIZED_FRAME, ""));
        }
        if self.buffer.len() < 4 + length {
            return Ok(None);
        }
        let body = self.buffer[4..4 + length].to_vec();
        self.buffer.drain(..4 + length);
        Ok(Some(body))
    }

    pub fn failed(&self) -> bool {
        self.failed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session() -> String {
        "abcdefgh12345678".to_string()
    }

    #[test]
    fn every_message_round_trips() {
        let spec = SplitTensor::new(vec![16], vec![0.0; 16]).unwrap();
        let prefill = SplitTensor::new(vec![2, 16], vec![0.5; 32]).unwrap();
        let messages = vec![
            SplitMessage::new(SplitMessageType::Prepare, session(), 0)
                .with_model_hash("m")
                .with_tokenizer_hash("t")
                .with_layer_cut(2)
                .with_tensor(spec.clone())
                .with_max_tokens(4),
            SplitMessage::new(SplitMessageType::Ready, session(), 0)
                .with_model_hash("m")
                .with_tokenizer_hash("t")
                .with_layer_cut(2)
                .with_total_layers(4)
                .with_tensor(spec.clone()),
            SplitMessage::new(SplitMessageType::Prefill, session(), 1).with_tensor(prefill),
            SplitMessage::new(SplitMessageType::Step, session(), 2)
                .with_pos(1)
                .with_tensor(SplitTensor::zeros(vec![16]).unwrap()),
            SplitMessage::token(session(), 1, 3, 0, false),
            SplitMessage::new(SplitMessageType::Abort, session(), 3).with_reason("timeout"),
            SplitMessage::error(session(), 2, codes::MODEL_MISMATCH, ""),
            SplitMessage::health_reply(session(), "n1"),
        ];
        for msg in messages {
            let back = SplitMessage::from_json(&msg.to_json()).unwrap();
            assert_eq!(back.msg_type, msg.msg_type);
            assert_eq!(back.session_id, msg.session_id);
            assert_eq!(back.seq, msg.seq);
            assert_eq!(back.pos, msg.pos);
            assert_eq!(back.token, msg.token);
            assert_eq!(back.code, msg.code);
            assert_eq!(back.nonce, msg.nonce);
        }
    }

    #[test]
    fn floats_round_trip_and_only_f32_is_accepted() {
        let tensor = SplitTensor::new(vec![3], vec![0.1, -2.5, 3.25]).unwrap();
        let back = SplitTensor::from_json(&tensor.to_json()).unwrap();
        assert_eq!(back.shape, vec![3]);
        assert!((back.values[0] - 0.1).abs() < 1e-6);
        assert_eq!(back.values[1], -2.5);
        assert_eq!(back.values[2], 3.25);

        let bad_type = json!({
            "shape": [3],
            "type": "f64",
            "data": BASE64.encode(vec![0u8; 24]),
        });
        assert_eq!(
            SplitTensor::from_json(&bad_type).unwrap_err().code,
            codes::TENSOR_MISMATCH
        );
        let short = json!({
            "shape": [3],
            "type": "f32",
            "data": BASE64.encode(vec![0u8; 4]),
        });
        assert_eq!(
            SplitTensor::from_json(&short).unwrap_err().code,
            codes::TENSOR_MISMATCH
        );
    }

    #[test]
    fn tensor_caps_refuse_oversized_shapes_and_values() {
        let too_big = json!({
            "shape": [MAX_TENSOR_ELEMENTS + 1],
            "type": "f32",
            "data": "",
        });
        assert_eq!(
            SplitTensor::from_json(&too_big).unwrap_err().code,
            codes::BAD_MESSAGE
        );
        assert!(SplitTensor::new(
            vec![2, MAX_TENSOR_ELEMENTS],
            vec![0.0; 2 * MAX_TENSOR_ELEMENTS]
        )
        .is_err());
        let mut shape = too_big;
        shape["shape"] = json!([1, 1, 1, 1, 1]);
        shape["data"] = json!(BASE64.encode(vec![0u8; 4]));
        assert_eq!(
            SplitTensor::from_json(&shape).unwrap_err().code,
            codes::BAD_MESSAGE
        );
    }

    #[test]
    fn bad_version_type_session_and_seq_are_refused() {
        let base = SplitMessage::new(SplitMessageType::Health, session(), 0)
            .with_nonce("x")
            .to_json();
        let mut v2 = base.clone();
        v2["v"] = json!(2);
        assert_eq!(
            SplitMessage::from_json(&v2).unwrap_err().code,
            codes::UNSUPPORTED_VERSION
        );
        let mut unknown = base.clone();
        unknown["type"] = json!("split.nope");
        assert_eq!(
            SplitMessage::from_json(&unknown).unwrap_err().code,
            codes::UNKNOWN_TYPE
        );
        let mut short = base.clone();
        short["session"] = json!("short");
        assert!(SplitMessage::from_json(&short).is_err());
        let mut negative = base.clone();
        negative["seq"] = json!(-1);
        assert!(SplitMessage::from_json(&negative).is_err());
        let mut bad_token_done = SplitMessage::token(session(), 0, 1, 0, false).to_json();
        bad_token_done["pos"] = json!(MAX_POS as i64 + 1);
        assert!(SplitMessage::from_json(&bad_token_done).is_err());
    }

    #[test]
    fn opens_a_frame_sealed_by_the_dart_engine() {
        // Produced by `SplitWire.seal` in Dart for SplitMessage.health with
        // session abcdefgh12345678, seq 0, nonce "cross-check", key = 01..20.
        let body = br#"{"split":1,"enc":"Pkb7ScX8tTNEflJ5vjf1HLHQojpMI4ib+dKr/Y6nqvvFLlxsdbOV/z5XZ/VQgGZyg7JqzavImlD4jtNZt+YjpMZctj5a8c+nEiNoWk/jidyNGDr8ABAfe7BdXERJ0r33HRMdSN9BUupnWo3eWR0d5dZ6JDlyGI9O+IbjbkClk6nK6A=="}"#;
        let key: Vec<u8> = (1u8..=32).collect();
        let message = open(body, &key).unwrap();
        assert_eq!(message.msg_type, SplitMessageType::Health);
        assert_eq!(message.session_id, "abcdefgh12345678");
        assert_eq!(message.nonce.as_deref(), Some("cross-check"));
        assert_eq!(message.reply, Some(false));
    }

    #[test]
    fn sealed_envelope_refuses_plaintext_wrong_key_and_bad_frames() {
        let key = [3u8; 32];
        let msg = SplitMessage::new(SplitMessageType::Health, session(), 0).with_nonce("nonce");
        let body = seal(&msg, &key).unwrap();
        let text = String::from_utf8(body.clone()).unwrap();
        assert!(text.contains("\"enc\""));
        assert!(!text.contains("split.health"));
        let opened = open(&body, &key).unwrap();
        assert_eq!(opened.msg_type, SplitMessageType::Health);
        assert_eq!(opened.nonce.as_deref(), Some("nonce"));

        let plain = serde_json::to_vec(&msg.to_json()).unwrap();
        assert_eq!(
            open(&plain, &key).unwrap_err().code,
            codes::PLAINTEXT_REJECTED
        );
        let wrong_key = [9u8; 32];
        assert_eq!(
            open(&body, &wrong_key).unwrap_err().code,
            codes::AUTH_FAILED
        );
        let mut envelope: Value = serde_json::from_slice(&body).unwrap();
        envelope["split"] = json!(2);
        let bytes = serde_json::to_vec(&envelope).unwrap();
        assert_eq!(
            open(&bytes, &key).unwrap_err().code,
            codes::UNSUPPORTED_VERSION
        );
        assert_eq!(open(b"{", &key).unwrap_err().code, codes::MALFORMED_FRAME);
        assert_eq!(
            open(&vec![0u8; MAX_FRAME_BYTES + 1], &key)
                .unwrap_err()
                .code,
            codes::OVERSIZED_FRAME
        );
    }

    #[test]
    fn frame_decoder_enforces_the_cap_and_splits_partial_frames() {
        let mut decoder = FrameDecoder::new();
        let mut header = vec![0u8; 4];
        header.copy_from_slice(&(MAX_FRAME_BYTES as u32 + 1).to_be_bytes());
        decoder.add(&header).unwrap();
        assert_eq!(
            decoder.take_frame().unwrap_err().code,
            codes::OVERSIZED_FRAME
        );

        let mut flood = FrameDecoder::new();
        assert_eq!(
            flood.add(&vec![1u8; MAX_FRAME_BYTES + 5]).unwrap_err().code,
            codes::OVERSIZED_FRAME
        );

        let mut decoder = FrameDecoder::new();
        let frame = encode_frame_body(b"hello").unwrap();
        decoder.add(&frame[..3]).unwrap();
        assert!(decoder.take_frame().unwrap().is_none());
        decoder.add(&frame[3..]).unwrap();
        decoder.add(&frame).unwrap();
        assert_eq!(decoder.take_frame().unwrap().unwrap(), b"hello");
        assert_eq!(decoder.take_frame().unwrap().unwrap(), b"hello");
        assert!(decoder.take_frame().unwrap().is_none());
    }

    #[test]
    fn real_shape_prefill_crosses_the_frame_cap() {
        let key = [5u8; 32];
        let mut values = vec![0.0f32; MAX_PROMPT_TOKENS * 2048];
        values[0] = 1.5;
        let last = values.len() - 1;
        values[last] = -2.25;
        let msg = SplitMessage::new(SplitMessageType::Prefill, session(), 1)
            .with_tensor(SplitTensor::new(vec![MAX_PROMPT_TOKENS, 2048], values).unwrap());
        let body = seal(&msg, &key).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        let back = open(&body, &key).unwrap();
        let tensor = back.tensor.unwrap();
        assert_eq!(tensor.shape, vec![MAX_PROMPT_TOKENS, 2048]);
        assert_eq!(tensor.values[0], 1.5);
        assert_eq!(tensor.values[last], -2.25);
    }

    #[test]
    fn oversized_message_body_is_refused_before_sealing() {
        let key = [1u8; 32];
        let msg = SplitMessage::error(session(), 0, "x", "m".repeat(MAX_FRAME_BYTES + 10));
        assert_eq!(seal(&msg, &key).unwrap_err().code, codes::OVERSIZED_FRAME);
    }
}
