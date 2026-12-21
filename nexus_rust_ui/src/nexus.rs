//! The local Nexus services the Rust chat screen talks to.
//!
//! The Flutter PC app reads its thread from `Documents/nexus/nexus_chats.json`,
//! reads its model list from Ollama on `127.0.0.1:11434/api/tags`, and starts
//! the same `nexus-core bridge` process for the split stage. This module does
//! those three things with the same lookup rules as the Dart side, so the chat
//! screen is comparing the UI stack and not a mock model list.

use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::Duration;

/// Where Ollama listens on this PC (same default as `LocalBrain`).
pub const OLLAMA_ADDR: &str = "127.0.0.1:11434";

/// The model preference order in `lib/core/brain.dart`.
const PREFERRED_MODELS: &[&str] = &[
    "llama3.2:3b",
    "llama3.2",
    "qwen2.5:3b",
    "llama3.1:8b",
    "phi3:mini",
    "gemma2:2b",
    "mistral:7b",
];

/// The Llama 3.2 1B file the split lab expects, with its exact byte size.
const LLAMA_MODEL_FILE: &str = "llama-3.2-1b-instruct-q4_k_m.gguf";
const LLAMA_MODEL_BYTES: u64 = 807_694_368;

#[derive(Clone, Debug)]
pub struct ChatMessage {
    pub text: String,
    pub mine: bool,
    pub system: bool,
    pub failed: bool,
}

#[derive(Clone, Debug)]
pub struct ChatSessionInfo {
    pub id: String,
    pub title: String,
    pub updated_at: String,
    pub pinned: bool,
    pub incognito: bool,
    pub local_only: bool,
    pub entries: Vec<ChatMessage>,
}

/// The app's documents directory, resolved like `xdg-user-dir DOCUMENTS`.
pub fn documents_dir() -> PathBuf {
    let home = env::var("HOME").unwrap_or_else(|_| ".".to_string());
    let config_home = env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| format!("{home}/.config"));
    let dirs_file = Path::new(&config_home).join("user-dirs.dirs");
    if let Ok(text) = fs::read_to_string(&dirs_file) {
        for line in text.lines() {
            let line = line.trim();
            if let Some(rest) = line.strip_prefix("XDG_DOCUMENTS_DIR=") {
                let raw = rest.trim().trim_matches('"');
                let expanded = raw.replace("$HOME", &home);
                if !expanded.is_empty() {
                    return PathBuf::from(expanded);
                }
            }
        }
    }
    PathBuf::from(&home).join("Documents")
}

/// The app's support directory: `$XDG_DATA_HOME/dev.nexus.nexus`.
pub fn app_support_dir() -> PathBuf {
    let home = env::var("HOME").unwrap_or_else(|_| ".".to_string());
    let data_home = env::var("XDG_DATA_HOME").unwrap_or_else(|_| format!("{home}/.local/share"));
    PathBuf::from(data_home).join("dev.nexus.nexus")
}

/// Reads the same conversation file `DocumentsChatLogStore` writes.
pub fn load_chats() -> (Option<String>, Vec<ChatSessionInfo>) {
    let path = documents_dir().join("nexus").join("nexus_chats.json");
    let Ok(raw) = fs::read_to_string(&path) else {
        return (None, Vec::new());
    };
    let Ok(data) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return (None, Vec::new());
    };
    let active = data
        .get("active")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let mut sessions = Vec::new();
    for session in data
        .get("sessions")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
    {
        let id = session
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let mut entries = Vec::new();
        for entry in session
            .get("entries")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
        {
            let text = entry
                .get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            entries.push(ChatMessage {
                text,
                mine: entry.get("mine").and_then(|v| v.as_bool()).unwrap_or(false),
                system: entry
                    .get("system")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
                failed: entry
                    .get("failed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            });
        }
        let custom = session
            .get("customTitle")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let title = match custom {
            Some(name) => truncate_title(name),
            None => entries
                .iter()
                .find(|e| e.mine && !e.system && !e.text.trim().is_empty())
                .map(|e| truncate_title(&e.text.split_whitespace().collect::<Vec<_>>().join(" ")))
                .unwrap_or_else(|| "New chat".to_string()),
        };
        sessions.push(ChatSessionInfo {
            id,
            title,
            updated_at: session
                .get("updatedAt")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            pinned: session
                .get("pinned")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
            incognito: session
                .get("incognito")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
            local_only: session
                .get("localOnly")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
            entries,
        });
    }
    (active, sessions)
}

fn truncate_title(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= 42 {
        text.to_string()
    } else {
        format!("{}…", chars[..41].iter().collect::<String>())
    }
}

/// Appends two lines to the active conversation, in the same file format.
pub fn append_to_active_session(session_id: &str, user: &str, reply: &str, failed: bool) {
    let path = documents_dir().join("nexus").join("nexus_chats.json");
    let Ok(raw) = fs::read_to_string(&path) else {
        return;
    };
    let Ok(mut data) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return;
    };
    let now_us = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0);
    let Some(sessions) = data.get_mut("sessions").and_then(|v| v.as_array_mut()) else {
        return;
    };
    for session in sessions {
        if session.get("id").and_then(|v| v.as_str()) != Some(session_id) {
            continue;
        }
        let Some(entries) = session.get_mut("entries").and_then(|v| v.as_array_mut()) else {
            return;
        };
        entries.push(serde_json::json!({
            "text": user,
            "mine": true,
            "failed": false,
            "id": format!("e-{now_us}-0"),
            "at": now_us,
        }));
        entries.push(serde_json::json!({
            "text": reply,
            "mine": false,
            "failed": failed,
            "id": format!("e-{}-1", now_us + 1),
            "at": now_us + 1,
        }));
        let tmp = path.with_extension("json.tmp");
        if let Ok(text) = serde_json::to_string(&data) {
            if fs::write(&tmp, text).is_ok() {
                let _ = fs::rename(&tmp, &path);
            }
        }
        return;
    }
}

/// Finds `nexus-core` with the same lookup order as `resolveRustCoreBinary`.
pub fn resolve_nexus_core() -> Option<PathBuf> {
    if let Ok(explicit) = env::var("NEXUS_CORE_BIN") {
        let path = PathBuf::from(explicit.trim());
        if path.is_file() {
            return Some(path);
        }
    }
    let exe = env::current_exe().ok()?;
    let exe_dir = exe.parent()?.to_path_buf();
    let cwd = env::current_dir().ok()?;
    let candidates = [
        exe_dir.join("nexus-core"),
        exe_dir.join("lib").join("nexus-core"),
        exe_dir.join("build").join("nexus_core").join("nexus-core"),
        cwd.join("build").join("nexus_core").join("nexus-core"),
        cwd.join("nexus_core")
            .join("target")
            .join("release")
            .join("nexus-core"),
        cwd.join("nexus_core")
            .join("target")
            .join("debug")
            .join("nexus-core"),
    ];
    candidates.into_iter().find(|path| path.is_file())
}

/// The model file the split lab would hand to the core, or null.
pub fn split_model_path() -> Option<PathBuf> {
    if let Ok(explicit) = env::var("NEXUS_SPLIT_MODEL_PATH") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }
    let candidate = documents_dir().join(LLAMA_MODEL_FILE);
    match fs::metadata(&candidate) {
        Ok(meta) if meta.len() == LLAMA_MODEL_BYTES => Some(candidate),
        _ => None,
    }
}

/// The long-lived `nexus-core bridge` process, started at launch.
pub struct SplitBridge {
    pub binary: PathBuf,
    pub model_path: Option<PathBuf>,
    _child: Child,
    _stdin: std::process::ChildStdin,
}

impl SplitBridge {
    /// Starts the core and sends the same INIT record the Dart bridge sends.
    pub fn start() -> Result<Self, String> {
        let binary = resolve_nexus_core().ok_or_else(|| "nexus-core binary not found".to_string())?;
        let model_path = split_model_path();
        let mut child = Command::new(&binary)
            .arg("bridge")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("could not start nexus-core: {e}"))?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| "nexus-core stdin unavailable".to_string())?;
        if let Some(mut stdout) = child.stdout.take() {
            thread::spawn(move || {
                let mut sink = [0u8; 4096];
                while let Ok(n) = stdout.read(&mut sink) {
                    if n == 0 {
                        break;
                    }
                }
            });
        }
        // Record: u32 BE length | u8 type | body. Init type is 0x10.
        let body = serde_json::json!({
            "modelPath": model_path.as_ref().map(|p| p.to_string_lossy().to_string()),
            "layerStart": 8,
            "layerEnd": 16,
            "context": 512,
            "threads": std::thread::available_parallelism().map(|n| n.get().min(4)).unwrap_or(2),
        });
        let json = body.to_string();
        let length = (json.len() + 1) as u32;
        let mut record = Vec::with_capacity(5 + json.len());
        record.extend_from_slice(&length.to_be_bytes());
        record.push(0x10);
        record.extend_from_slice(json.as_bytes());
        stdin
            .write_all(&record)
            .and_then(|_| stdin.flush())
            .map_err(|e| format!("could not send core init: {e}"))?;
        Ok(Self {
            binary,
            model_path,
            _child: child,
            _stdin: stdin,
        })
    }
}

fn http_request(method: &str, path: &str, body: Option<&str>) -> Result<String, String> {
    let addr: SocketAddr = OLLAMA_ADDR
        .parse()
        .map_err(|_| "bad Ollama address".to_string())?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|_| "no local Ollama on 127.0.0.1:11434".to_string())?;
    stream
        .set_read_timeout(Some(Duration::from_secs(180)))
        .map_err(|e| e.to_string())?;
    let body = body.unwrap_or("");
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: {OLLAMA_ADDR}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|e| e.to_string())?;
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .map_err(|e| e.to_string())?;
    let (head, body) = response
        .split_once("\r\n\r\n")
        .ok_or_else(|| "bad Ollama response".to_string())?;
    let status = head
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("");
    if status != "200" {
        return Err(format!("Ollama HTTP {status}"));
    }
    Ok(body.to_string())
}

/// Reads the installed model names from Ollama, like `/api/tags` on the PC.
pub fn fetch_models() -> Result<Vec<String>, String> {
    let body = http_request("GET", "/api/tags", None)?;
    let data: serde_json::Value =
        serde_json::from_str(&body).map_err(|_| "bad Ollama model list".to_string())?;
    let models = data
        .get("models")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(|model| {
            model
                .get("name")
                .and_then(|v| v.as_str())
                .map(str::to_string)
        })
        .collect();
    Ok(models)
}

/// Picks the active model the way `LocalBrain._pickModel` does.
pub fn pick_model(installed: &[String]) -> Option<String> {
    for preferred in PREFERRED_MODELS {
        if installed.iter().any(|name| name == preferred) {
            return Some((*preferred).to_string());
        }
        if let Some(family) = installed.iter().find(|name| name.starts_with(&format!("{preferred}:"))) {
            return Some(family.clone());
        }
    }
    installed.first().cloned()
}

/// Sends the conversation to Ollama's `/api/chat`, like the PC brain does.
pub fn chat(model: &str, prompt: &str, history: &[(bool, String)]) -> Result<String, String> {
    let mut messages = vec![serde_json::json!({
        "role": "system",
        "content": "You are Nexus, a private assistant. Answer in two or three short sentences. Never say you did something yourself — the app does it and tells them.",
    })];
    for (mine, text) in history {
        messages.push(serde_json::json!({
            "role": if *mine { "user" } else { "assistant" },
            "content": text,
        }));
    }
    messages.push(serde_json::json!({ "role": "user", "content": prompt }));
    let payload = serde_json::json!({
        "model": model,
        "messages": messages,
        "stream": false,
        "options": { "temperature": 0.7, "num_predict": 300, "num_ctx": 2048 },
    });
    let body = http_request("POST", "/api/chat", Some(&payload.to_string()))?;
    let data: serde_json::Value =
        serde_json::from_str(&body).map_err(|_| "bad Ollama reply".to_string())?;
    data.get("message")
        .and_then(|m| m.get("content"))
        .and_then(|c| c.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Ollama answered with nothing".to_string())
}

/// Resident set size of this process in KiB, straight from the kernel.
pub fn rss_kb() -> u64 {
    if let Ok(status) = fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("VmRSS:") {
                if let Some(num) = rest.split_whitespace().next() {
                    if let Ok(value) = num.parse::<u64>() {
                        return value;
                    }
                }
            }
        }
    }
    0
}
