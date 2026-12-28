//! Model split lab: the local reference split runs through the real
//! `nexus-core bridge` process on this PC, and the Llama 3.2 1B download goes
//! to the same Documents file Flutter uses, verified by size and SHA-256.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use rand::rngs::OsRng;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::nexus;

pub const LLAMA_MODEL_FILE: &str = "llama-3.2-1b-instruct-q4_k_m.gguf";
pub const LLAMA_MODEL_BYTES: u64 = 807_694_368;
pub const LLAMA_MODEL_URL: &str = "https://huggingface.co/unsloth/Llama-3.2-1B-Instruct-GGUF/resolve/b69aef112e9f895e6f98d7ae0949f72ff09aa401/Llama-3.2-1B-Instruct-Q4_K_M.gguf";
pub const LLAMA_MODEL_SHA256: &str =
    "3f5a22426976ab26cfe84dba63c1d08391717abb1af893e10f1b2968d862dcc1";

const MODEL_HASH: &str = "c00ae7326eb1e7058478ef45baf8ce48bf3d4ac67f045de0311cddd00805e1ef";
const TOKENIZER_HASH: &str = "5a87fc9a9238a2516f8f6b096e400332ce1bd5d8af9452684891fbe24142e8a4";

const VOCAB: [&str; 24] = [
    "<eos>", "<unk>", "the", "nexus", "split", "lab", "runs", "on", "two", "devices", "a", "tiny",
    "model", "phone", "pc", "hello", "world", "fast", "slow", "test", "one", "token", "at", "time",
];
const DIM: usize = 16;
const VOCAB_SIZE: usize = 24;
const LAYER_CUT: usize = 2;
const TOTAL_LAYERS: usize = 4;
const MAX_TOKENS: usize = 6;
const PROMPT: &str = "the nexus split lab runs on two devices";

#[derive(Clone, Copy)]
enum Policy {
    Ask,
    Auto,
    Deny,
}

impl Policy {
    pub fn from_name(name: &str) -> Policy {
        match name {
            "auto" => Policy::Auto,
            "deny" => Policy::Deny,
            _ => Policy::Ask,
        }
    }
    pub fn wire(self) -> &'static str {
        match self {
            Policy::Ask => "ask",
            Policy::Auto => "auto",
            Policy::Deny => "deny",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Gate {
    pub promote: bool,
    pub reason: String,
    pub split_total_ms: u64,
    pub pc_only_ms: Option<u64>,
    pub failure_rate: f64,
}

impl Gate {
    pub fn encode(&self) -> String {
        json!({
            "promote": self.promote,
            "reason": self.reason,
            "splitTotalMs": self.split_total_ms,
            "pcOnlyMs": self.pc_only_ms,
            "failureRate": self.failure_rate,
        })
        .to_string()
    }
}

#[derive(Clone, Debug)]
pub struct RefRun {
    pub tokens: Vec<i64>,
    pub text: String,
    pub matched: bool,
    pub prepare_ms: u64,
    pub prefill_ms: u64,
    pub step_rtts: Vec<u64>,
    pub total_ms: u64,
    pub pc_ms: u64,
    pub gate: Gate,
}

pub struct RefJob {
    pub active: bool,
    pub result: Option<Result<RefRun, String>>,
}

pub struct DownloadJob {
    pub active: bool,
    pub progress: f32,
    pub result: Option<Result<String, String>>,
}

// ---------------------------------------------------------------------------
// Reference model (the same tiny deterministic model as Flutter)
// ---------------------------------------------------------------------------

struct Lcg {
    state: u32,
}

impl Lcg {
    fn next_f64(&mut self) -> f64 {
        self.state = self.state.wrapping_mul(1664525).wrapping_add(1013904223);
        (self.state as f64 / 0xffff_ffffu32 as f64) * 2.0 - 1.0
    }
    fn vector(&mut self, length: usize, scale: f64) -> Vec<f32> {
        let mut out = Vec::with_capacity(length);
        for _ in 0..length {
            let value = self.next_f64() * scale;
            out.push(value as f32);
        }
        out
    }
}

struct Weights {
    embedding: Vec<f32>,
    prefix_weights: Vec<Vec<f32>>,
    prefix_biases: Vec<Vec<f32>>,
    suffix_weights: Vec<Vec<f32>>,
    suffix_biases: Vec<Vec<f32>>,
    output_weights: Vec<f32>,
    output_bias: Vec<f32>,
}

impl Weights {
    fn build() -> Self {
        let mut rng = Lcg { state: 0x5eed1234 };
        let embedding = rng.vector(VOCAB_SIZE * DIM, 0.6);
        let mut prefix_weights = Vec::new();
        let mut prefix_biases = Vec::new();
        let mut suffix_weights = Vec::new();
        let mut suffix_biases = Vec::new();
        for layer in 0..TOTAL_LAYERS {
            let w = rng.vector(DIM * DIM, 0.28);
            let b = rng.vector(DIM, 0.1);
            if layer < LAYER_CUT {
                prefix_weights.push(w);
                prefix_biases.push(b);
            } else {
                suffix_weights.push(w);
                suffix_biases.push(b);
            }
        }
        let output_weights = rng.vector(VOCAB_SIZE * DIM, 0.5);
        let mut output_bias = rng.vector(VOCAB_SIZE, 0.15);
        output_bias[0] = -2.5;
        Self {
            embedding,
            prefix_weights,
            prefix_biases,
            suffix_weights,
            suffix_biases,
            output_weights,
            output_bias,
        }
    }

    fn canonical_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(
            format!(
                "nexus.refmodel.v1|{VOCAB_SIZE}|{DIM}|{LAYER_CUT}|2|{TOTAL_LAYERS}|"
            )
            .as_bytes(),
        );
        fn take(out: &mut Vec<u8>, values: &[f32]) {
            for value in values {
                out.extend_from_slice(&value.to_le_bytes());
            }
        }
        take(&mut out, &self.embedding);
        for w in &self.prefix_weights {
            take(&mut out, w);
        }
        for b in &self.prefix_biases {
            take(&mut out, b);
        }
        for w in &self.suffix_weights {
            take(&mut out, w);
        }
        for b in &self.suffix_biases {
            take(&mut out, b);
        }
        take(&mut out, &self.output_weights);
        take(&mut out, &self.output_bias);
        out
    }
}

fn det_exp(x: f64) -> f64 {
    let mut term = 1.0;
    let mut sum = 1.0;
    for i in 1..=18 {
        term *= x / i as f64;
        sum += term;
    }
    sum
}

fn affine_tanh(x: &[f32], weights: &[f32], bias: &[f32]) -> Vec<f32> {
    let mut y = vec![0.0f32; DIM];
    for i in 0..DIM {
        let mut sum = bias[i] as f64;
        let row = i * DIM;
        for j in 0..DIM {
            sum += weights[row + j] as f64 * x[j] as f64;
        }
        let e = sum.clamp(-20.0, 20.0);
        let ex = det_exp(e);
        let t = (ex - 1.0) / (ex + 1.0);
        y[i] = t as f32;
    }
    y
}

fn tokenize(prompt: &str) -> Vec<i64> {
    let mut ids = Vec::new();
    for word in prompt
        .to_lowercase()
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
    {
        let index = VOCAB.iter().position(|v| *v == word);
        ids.push(index.map(|i| i as i64).unwrap_or(1));
        if ids.len() >= 64 {
            break;
        }
    }
    if ids.is_empty() {
        ids.push(1);
    }
    ids
}

fn hidden_for_token(weights: &Weights, token: i64) -> Vec<f32> {
    let row = (token as usize % VOCAB_SIZE) * DIM;
    let mut h: Vec<f32> = weights.embedding[row..row + DIM].to_vec();
    for layer in 0..weights.prefix_weights.len() {
        h = affine_tanh(&h, &weights.prefix_weights[layer], &weights.prefix_biases[layer]);
    }
    h
}

fn sample_suffix(weights: &Weights, hidden: &[f32]) -> i64 {
    let mut h = hidden.to_vec();
    for layer in 0..weights.suffix_weights.len() {
        h = affine_tanh(&h, &weights.suffix_weights[layer], &weights.suffix_biases[layer]);
    }
    let mut best = 0usize;
    let mut best_score = f64::NEG_INFINITY;
    for v in 0..VOCAB_SIZE {
        let mut score = weights.output_bias[v] as f64;
        let row = v * DIM;
        for j in 0..DIM {
            score += weights.output_weights[row + j] as f64 * h[j] as f64;
        }
        if score > best_score {
            best_score = score;
            best = v;
        }
    }
    best as i64
}

fn generate_one_device(weights: &Weights, prompt: &str) -> Vec<i64> {
    let tokens = tokenize(prompt);
    let mut current = hidden_for_token(weights, *tokens.last().unwrap());
    let mut out = Vec::new();
    for _ in 0..MAX_TOKENS {
        let token = sample_suffix(weights, &current);
        out.push(token);
        if token == 0 {
            break;
        }
        current = hidden_for_token(weights, token);
    }
    out
}

fn detokenize(tokens: &[i64]) -> String {
    tokens
        .iter()
        .filter(|t| **t > 1)
        .map(|t| VOCAB[*t as usize % VOCAB_SIZE])
        .collect::<Vec<_>>()
        .join(" ")
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

// ---------------------------------------------------------------------------
// Reference split through the local nexus-core bridge
// ---------------------------------------------------------------------------

pub fn start_reference(job: Arc<Mutex<RefJob>>) {
    {
        let mut guard = job.lock().unwrap();
        if guard.active {
            return;
        }
        guard.active = true;
        guard.result = None;
    }
    thread::spawn(move || {
        let result = run_reference_split();
        if let Ok(run) = &result {
            let _ = nexus::set_state_string("splitLabLastGate", &run.gate.encode());
        }
        let mut guard = job.lock().unwrap();
        guard.active = false;
        guard.result = Some(result);
    });
}

fn run_reference_split() -> Result<RefRun, String> {
    let started = Instant::now();
    let weights = Weights::build();
    let model_hash_actual = sha256_hex(&weights.canonical_bytes());
    let tokenizer_hash_actual = sha256_hex(VOCAB.join("\n").as_bytes());
    if model_hash_actual != MODEL_HASH || tokenizer_hash_actual != TOKENIZER_HASH {
        return Err("Failure: model_mismatch. Stopped before the first token — would fall back to Phase A.".to_string());
    }
    let binary = nexus::resolve_nexus_core()
        .ok_or_else(|| "Failure: native_unavailable. Stopped before the first token — would fall back to Phase A.".to_string())?;
    let mut child = Command::new(&binary)
        .arg("bridge")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "Failure: native_unavailable. Stopped before the first token — would fall back to Phase A.".to_string())?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| "Failure: native_unavailable. Stopped before the first token — would fall back to Phase A.".to_string())?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "Failure: native_unavailable. Stopped before the first token — would fall back to Phase A.".to_string())?;
    let (tx, rx) = mpsc::channel::<(u8, Vec<u8>)>();
    thread::spawn(move || {
        let mut stdout = stdout;
        loop {
            let mut len_buf = [0u8; 4];
            if stdout.read_exact(&mut len_buf).is_err() {
                break;
            }
            let len = u32::from_be_bytes(len_buf) as usize;
            if len == 0 || len > 1 << 20 {
                break;
            }
            let mut body = vec![0u8; len];
            if stdout.read_exact(&mut body).is_err() {
                break;
            }
            let kind = body[0];
            let rest = body[1..].to_vec();
            if tx.send((kind, rest)).is_err() {
                break;
            }
        }
    });

    let write_record = |stdin: &mut std::process::ChildStdin, kind: u8, body: &[u8]| -> Result<(), String> {
        let len = (1 + body.len()) as u32;
        let mut out = Vec::with_capacity(5 + body.len());
        out.extend_from_slice(&len.to_be_bytes());
        out.push(kind);
        out.extend_from_slice(body);
        stdin.write_all(&out).and_then(|_| stdin.flush()).map_err(|_| "Failure: disconnected. Stopped before the first token — would fall back to Phase A.".to_string())
    };

    let init = json!({
        "modelPath": Value::Null,
        "layerStart": 8,
        "layerEnd": 16,
        "context": 512,
        "threads": 2,
    });
    write_record(&mut stdin, 0x10, init.to_string().as_bytes())?;

    let mut key = [0u8; 32];
    OsRng.fill_bytes(&mut key);
    let mut open_body = Vec::new();
    open_body.extend_from_slice(&1u32.to_be_bytes());
    open_body.extend_from_slice(
        json!({"candidates": [{"peerId": "local-pc", "key": STANDARD.encode(key), "allowed": true}]})
            .to_string()
            .as_bytes(),
    );
    write_record(&mut stdin, 0x11, &open_body)?;

    let send_split = |stdin: &mut std::process::ChildStdin, msg: &Value| -> Result<(), String> {
        let clear = serde_json::to_vec(msg).map_err(|_| "Failure: bad_message. Stopped before the first token — would fall back to Phase A.".to_string())?;
        let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| "Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string())?;
        let mut nonce_bytes = [0u8; 12];
        OsRng.fill_bytes(&mut nonce_bytes);
        let ciphertext = cipher.encrypt(Nonce::from_slice(&nonce_bytes), clear.as_slice()).map_err(|_| "Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string())?;
        let mut raw = Vec::with_capacity(12 + ciphertext.len());
        raw.extend_from_slice(&nonce_bytes);
        raw.extend_from_slice(&ciphertext);
        let envelope = json!({"split": 1, "enc": STANDARD.encode(raw)}).to_string();
        let mut frame = Vec::with_capacity(4 + envelope.len());
        frame.extend_from_slice(&(envelope.len() as u32).to_be_bytes());
        frame.extend_from_slice(envelope.as_bytes());
        let mut body = Vec::with_capacity(4 + frame.len());
        body.extend_from_slice(&1u32.to_be_bytes());
        body.extend_from_slice(&frame);
        write_record(stdin, 0x12, &body)
    };

    let mut pending: Vec<u8> = Vec::new();
    let mut next_stage_seq: i64 = 0;
    let mut recv_message = |stdin: &mut std::process::ChildStdin, expected: &str, deadline: Duration| -> Result<Value, String> {
        let until = Instant::now() + deadline;
        loop {
            // Try to decode any frame already buffered.
            if pending.len() >= 4 {
                let len = u32::from_be_bytes([pending[0], pending[1], pending[2], pending[3]]) as usize;
                if len > 0 && len <= 1 << 20 && pending.len() >= 4 + len {
                    let body = pending[4..4 + len].to_vec();
                    pending.drain(..4 + len);
                    let Ok(value) = serde_json::from_slice::<Value>(&body) else {
                        return Err("Failure: malformed_frame. Stopped before the first token — would fall back to Phase A.".to_string());
                    };
                    let Some(enc) = value.get("enc").and_then(|v| v.as_str()) else {
                        return Err("Failure: plaintext_rejected. Stopped before the first token — would fall back to Phase A.".to_string());
                    };
                    let Ok(raw) = STANDARD.decode(enc) else {
                        return Err("Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string());
                    };
                    if raw.len() < 28 {
                        return Err("Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string());
                    }
                    let (nonce_bytes, ct) = raw.split_at(12);
                    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| "Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string())?;
                    let Ok(clear) = cipher.decrypt(Nonce::from_slice(nonce_bytes), ct) else {
                        return Err("Failure: auth_failed. Stopped before the first token — would fall back to Phase A.".to_string());
                    };
                    let Ok(msg) = serde_json::from_slice::<Value>(&clear) else {
                        return Err("Failure: malformed_frame. Stopped before the first token — would fall back to Phase A.".to_string());
                    };
                    let typ = msg.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    if typ == "error" {
                        let code = msg.get("code").and_then(|v| v.as_str()).unwrap_or("stage_error");
                        return Err(format!("Failure: {code}. Stopped before the first token — would fall back to Phase A."));
                    }
                    if typ == "abort" {
                        let reason = msg.get("reason").and_then(|v| v.as_str()).unwrap_or("stage_error");
                        return Err(format!("Failure: {reason}. Stopped before the first token — would fall back to Phase A."));
                    }
                    let seq = msg.get("seq").and_then(|v| v.as_i64()).unwrap_or(-1);
                    if seq != next_stage_seq {
                        return Err("Failure: reordered_frame. Stopped before the first token — would fall back to Phase A.".to_string());
                    }
                    if typ != expected {
                        return Err(format!("Failure: reordered_frame. Stopped before the first token — would fall back to Phase A."));
                    }
                    next_stage_seq += 1;
                    return Ok(msg);
                }
            }
            let now = Instant::now();
            if now >= until {
                let _ = stdin.flush();
                return Err("Failure: timeout. Stopped before the first token — would fall back to Phase A.".to_string());
            }
            match rx.recv_timeout(until - now) {
                Ok((kind, body)) => {
                    if kind == 0x21 && body.len() >= 4 {
                        let conn = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                        if conn == 1 {
                            pending.extend_from_slice(&body[4..]);
                        }
                    } else if kind == 0x22 {
                        return Err("Failure: disconnected. Stopped before the first token — would fall back to Phase A.".to_string());
                    }
                }
                Err(_) => return Err("Failure: timeout. Stopped before the first token — would fall back to Phase A.".to_string()),
            }
        }
    };

    let session = {
        let mut bytes = [0u8; 8];
        OsRng.fill_bytes(&mut bytes);
        hex(&bytes)
    };
    let confirm = |child: &mut Child| {
        let _ = child.kill();
        let _ = child.wait();
    };

    // prepare -> ready
    let prepare_started = Instant::now();
    let spec = json!({
        "shape": [DIM],
        "type": "f32",
        "data": STANDARD.encode(vec![0u8; DIM * 4]),
    });
    let prepare = json!({
        "v": 1, "type": "split.prepare", "session": session, "seq": 0,
        "modelHash": MODEL_HASH, "tokenizerHash": TOKENIZER_HASH,
        "layerCut": LAYER_CUT, "tensor": spec, "maxTokens": MAX_TOKENS,
    });
    if let Err(error) = send_split(&mut stdin, &prepare) {
        confirm(&mut child);
        return Err(error);
    }
    let ready = match recv_message(&mut stdin, "split.ready", Duration::from_secs(5)) {
        Ok(v) => v,
        Err(error) => {
            confirm(&mut child);
            return Err(error);
        }
    };
    if ready.get("modelHash").and_then(|v| v.as_str()) != Some(MODEL_HASH)
        || ready.get("tokenizerHash").and_then(|v| v.as_str()) != Some(TOKENIZER_HASH)
        || ready.get("layerCut").and_then(|v| v.as_i64()) != Some(LAYER_CUT as i64)
        || ready.get("totalLayers").and_then(|v| v.as_i64()) != Some(TOTAL_LAYERS as i64)
    {
        confirm(&mut child);
        return Err("Failure: model_mismatch. Stopped before the first token — would fall back to Phase A.".to_string());
    }
    let prepare_ms = prepare_started.elapsed().as_millis() as u64;

    // prefill -> first token
    let prompt_tokens = tokenize(PROMPT);
    let hidden_rows: Vec<Vec<f32>> = prompt_tokens
        .iter()
        .map(|token| hidden_for_token(&weights, *token))
        .collect();
    let mut flat = Vec::with_capacity(hidden_rows.len() * DIM);
    let mut bytes = Vec::with_capacity(hidden_rows.len() * DIM * 4);
    for row in &hidden_rows {
        flat.extend_from_slice(row);
    }
    for value in &flat {
        bytes.extend_from_slice(&value.to_le_bytes());
    }
    let prefill_started = Instant::now();
    let prefill = json!({
        "v": 1, "type": "split.prefill", "session": session, "seq": 1,
        "tensor": {"shape": [hidden_rows.len(), DIM], "type": "f32", "data": STANDARD.encode(bytes)},
    });
    if let Err(error) = send_split(&mut stdin, &prefill) {
        confirm(&mut child);
        return Err(error);
    }
    let first = match recv_message(&mut stdin, "split.token", Duration::from_secs(10)) {
        Ok(v) => v,
        Err(error) => {
            confirm(&mut child);
            return Err(error);
        }
    };
    if first.get("pos").and_then(|v| v.as_i64()) != Some(0) {
        confirm(&mut child);
        return Err("Failure: reordered_frame. Stopped before the first token — would fall back to Phase A.".to_string());
    }
    let prefill_ms = prefill_started.elapsed().as_millis() as u64;
    let mut tokens: Vec<i64> = Vec::new();
    let first_token = first.get("token").and_then(|v| v.as_i64()).unwrap_or(0);
    tokens.push(first_token);
    let mut done = first.get("done").and_then(|v| v.as_bool()).unwrap_or(false);
    let mut step_rtts: Vec<u64> = Vec::new();
    let mut out_seq: i64 = 2;
    while !done && tokens.len() < MAX_TOKENS {
        let pos = (prompt_tokens.len() + tokens.len() - 1) as i64;
        let last = *tokens.last().unwrap();
        let hidden = hidden_for_token(&weights, last);
        let mut bytes = Vec::with_capacity(DIM * 4);
        for value in &hidden {
            bytes.extend_from_slice(&value.to_le_bytes());
        }
        let step_started = Instant::now();
        let step = json!({
            "v": 1, "type": "split.step", "session": session, "seq": out_seq,
            "pos": pos,
            "tensor": {"shape": [DIM], "type": "f32", "data": STANDARD.encode(bytes)},
        });
        out_seq += 1;
        if let Err(error) = send_split(&mut stdin, &step) {
            confirm(&mut child);
            return Err(error);
        }
        let tok = match recv_message(&mut stdin, "split.token", Duration::from_secs(5)) {
            Ok(v) => v,
            Err(error) => {
                confirm(&mut child);
                return Err(error);
            }
        };
        if tok.get("pos").and_then(|v| v.as_i64()) != Some(pos) {
            confirm(&mut child);
            return Err("Failure: reordered_frame. Stopped before the first token — would fall back to Phase A.".to_string());
        }
        step_rtts.push(step_started.elapsed().as_millis() as u64);
        tokens.push(tok.get("token").and_then(|v| v.as_i64()).unwrap_or(0));
        done = tok.get("done").and_then(|v| v.as_bool()).unwrap_or(false);
    }
    drop(stdin);
    let _ = child.kill();
    let _ = child.wait();
    let total_ms = started.elapsed().as_millis() as u64;

    let pc_started = Instant::now();
    let one_tokens = generate_one_device(&weights, PROMPT);
    let pc_ms = pc_started.elapsed().as_millis() as u64;
    let matched = one_tokens == tokens;
    let split_total_ms = prepare_ms + prefill_ms + step_rtts.iter().sum::<u64>();
    let gate = evaluate_gate(split_total_ms, Some(pc_ms), 0, 1);
    Ok(RefRun {
        text: detokenize(&tokens),
        tokens,
        matched,
        prepare_ms,
        prefill_ms,
        step_rtts,
        total_ms,
        pc_ms,
        gate,
    })
}

pub fn evaluate_gate(
    split_total_ms: u64,
    pc_only_ms: Option<u64>,
    failures: u64,
    runs: u64,
) -> Gate {
    let failure_rate = if runs == 0 {
        1.0
    } else {
        failures as f64 / runs as f64
    };
    if runs == 0 {
        return Gate {
            promote: false,
            reason: "No runs yet: keep Phase A.".to_string(),
            split_total_ms,
            pc_only_ms,
            failure_rate: 0.0,
        };
    }
    if failure_rate > 0.05 {
        return Gate {
            promote: false,
            reason: format!(
                "Failure rate {}% is above the 5% limit: keep Phase A.",
                (failure_rate * 100.0).round()
            ),
            split_total_ms,
            pc_only_ms,
            failure_rate,
        };
    }
    if let Some(pc) = pc_only_ms {
        if pc > 0 {
            let improvement = (pc as f64 - split_total_ms as f64) / pc as f64;
            if improvement >= 0.20 {
                return Gate {
                    promote: true,
                    reason: format!(
                        "Full answer is {}% faster than the PC alone: promote candidate.",
                        (improvement * 100.0).round()
                    ),
                    split_total_ms,
                    pc_only_ms,
                    failure_rate,
                };
            }
            return Gate {
                promote: false,
                reason: format!(
                    "Full answer is only {}% faster than the PC alone (need 20%): keep Phase A.",
                    (improvement * 100.0).round()
                ),
                split_total_ms,
                pc_only_ms,
                failure_rate,
            };
        }
    }
    Gate {
        promote: false,
        reason: "No PC-only baseline to compare: keep Phase A.".to_string(),
        split_total_ms,
        pc_only_ms,
        failure_rate,
    }
}

/// The Llama file used by the split lab, with presence based on the same rule
/// as `OnDeviceModel.isPresent` (a non-empty file in Documents).
pub fn llama_model_path() -> std::path::PathBuf {
    nexus::documents_dir().join(LLAMA_MODEL_FILE)
}

/// True only for the pinned Llama 3.2 1B file: exact size, SHA-256 and GGUF
/// header. A truncated or same-size edited file is not the model.
pub fn verify_llama_model(path: &std::path::Path) -> bool {
    crate::language::verify_pinned_file(path, LLAMA_MODEL_BYTES, LLAMA_MODEL_SHA256)
        && has_gguf_header(path)
}

pub fn llama_model_present() -> bool {
    verify_llama_model(&llama_model_path())
}

pub fn start_download(job: Arc<Mutex<DownloadJob>>) {
    {
        let mut guard = job.lock().unwrap();
        if guard.active {
            return;
        }
        guard.active = true;
        guard.progress = 0.0;
        guard.result = None;
    }
    thread::spawn(move || {
        let result = download_worker(&job);
        let mut guard = job.lock().unwrap();
        guard.active = false;
        guard.result = Some(result);
    });
}

fn download_worker(job: &Arc<Mutex<DownloadJob>>) -> Result<String, String> {
    let target = llama_model_path();
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)
            .map_err(|_| "The download did not finish. Check your connection and try again.")?;
    }
    let part = target.with_file_name(format!("{LLAMA_MODEL_FILE}.part"));
    if let Ok(meta) = fs::symlink_metadata(&part) {
        if meta.file_type().is_symlink() {
            return Err("The download did not finish. Check your connection and try again.".to_string());
        }
    }
    let _ = fs::remove_file(&part);
    let max_size = LLAMA_MODEL_BYTES.to_string();
    let mut child = Command::new("curl")
        .args([
            "-fsSL",
            "--retry",
            "3",
            "--connect-timeout",
            "20",
            "--max-filesize",
            &max_size,
            "--output",
        ])
        .arg(&part)
        .arg(LLAMA_MODEL_URL)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "The download did not finish. Check your connection and try again.".to_string())?;
    loop {
        if let Ok(Some(status)) = child.try_wait() {
            if !status.success() {
                let _ = fs::remove_file(&part);
                return Err("The download did not finish. Check your connection and try again.".to_string());
            }
            break;
        }
        if let Ok(meta) = fs::metadata(&part) {
            let progress = (meta.len() as f32 / LLAMA_MODEL_BYTES as f32).clamp(0.0, 1.0);
            job.lock().unwrap().progress = progress;
        }
        thread::sleep(Duration::from_millis(150));
    }
    let size = fs::symlink_metadata(&part).map(|m| m.len()).unwrap_or(0);
    if !crate::language::strict_regular_file(&part, LLAMA_MODEL_BYTES)
        || size != LLAMA_MODEL_BYTES
        || sha256_file(&part).as_deref() != Some(LLAMA_MODEL_SHA256)
    {
        let _ = fs::remove_file(&part);
        return Err("The download did not finish. Check your connection and try again.".to_string());
    }
    if !has_gguf_header(&part) {
        let _ = fs::remove_file(&part);
        return Err("The downloaded model has no GGUF header. Check your connection and try again.".to_string());
    }
    if fs::rename(&part, &target).is_err() {
        let _ = fs::remove_file(&part);
        return Err("The download did not finish. Check your connection and try again.".to_string());
    }
    if !crate::language::strict_regular_file(&target, LLAMA_MODEL_BYTES) {
        let _ = fs::remove_file(&target);
        return Err("The downloaded model is not a regular file. Check your connection and try again.".to_string());
    }
    Ok("Llama 3.2 1B downloaded and verified.".to_string())
}

fn has_gguf_header(path: &std::path::Path) -> bool {
    use std::os::unix::fs::OpenOptionsExt;
    let mut magic = [0u8; 4];
    // O_NOFOLLOW: a symlink swapped in after the pinned check is not opened.
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(0o400000)
        .open(path)
        .and_then(|mut file| file.read_exact(&mut magic))
        .map(|_| &magic == b"GGUF")
        .unwrap_or(false)
}

fn sha256_file(path: &std::path::Path) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Some(hex(&hasher.finalize()))
}
