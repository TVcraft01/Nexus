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
use std::time::{Duration, SystemTime};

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
    pub image_path: Option<String>,
    pub file_path: Option<String>,
    pub attachment_name: Option<String>,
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
                image_path: entry
                    .get("image")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                file_path: entry
                    .get("file")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                attachment_name: entry
                    .get("attachmentName")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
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

fn append_entry_to_session(
    session_id: &str,
    text: &str,
    mine: bool,
    system: bool,
    failed: bool,
    image_path: Option<&str>,
    file_path: Option<&str>,
    attachment_name: Option<&str>,
) {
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
        let mut row = serde_json::Map::new();
        row.insert("text".to_string(), serde_json::json!(text));
        row.insert("mine".to_string(), serde_json::json!(mine));
        row.insert("failed".to_string(), serde_json::json!(failed));
        if system {
            row.insert("system".to_string(), serde_json::json!(true));
        }
        if let Some(path) = image_path {
            row.insert("image".to_string(), serde_json::json!(path));
        }
        if let Some(path) = file_path {
            row.insert("file".to_string(), serde_json::json!(path));
        }
        if let Some(name) = attachment_name {
            if !name.trim().is_empty() {
                row.insert("attachmentName".to_string(), serde_json::json!(name));
            }
        }
        row.insert(
            "id".to_string(),
            serde_json::json!(format!("e-{now_us}-{}", entries.len())),
        );
        row.insert("at".to_string(), serde_json::json!(now_us));
        entries.push(serde_json::Value::Object(row));
        let _ = write_json_atomic(&path, &data);
        return;
    }
}

/// Saves the user's line as soon as it is sent, like the Flutter chat log.
pub fn append_user_to_session(session_id: &str, user: &str) {
    append_entry_to_session(session_id, user, true, false, false, None, None, None);
}

/// Appends the assistant's reply when it arrives.
pub fn append_reply_to_session(session_id: &str, reply: &str, failed: bool) {
    append_entry_to_session(session_id, reply, false, false, failed, None, None, None);
}

/// Saves a message that carries a kept image or document.
pub fn append_attachment_to_session(
    session_id: &str,
    text: &str,
    image_path: Option<&str>,
    file_path: Option<&str>,
    attachment_name: Option<&str>,
) {
    append_entry_to_session(
        session_id,
        text,
        true,
        false,
        false,
        image_path,
        file_path,
        attachment_name,
    );
}

/// Saves a file that arrived from a paired device into the open conversation.
pub fn append_received_file_to_session(
    session_id: &str,
    text: &str,
    image_path: Option<&str>,
    file_path: Option<&str>,
    attachment_name: &str,
) {
    append_entry_to_session(
        session_id,
        text,
        false,
        true,
        false,
        image_path,
        file_path,
        Some(attachment_name),
    );
}

/// Copies a picked file into Documents/attachments with Flutter's name rule.
pub fn keep_attachment(source: &std::path::Path, kind: &str) -> Option<String> {
    if !source.is_file() {
        return None;
    }
    let folder = documents_dir().join("attachments");
    if fs::create_dir_all(&folder).is_err() {
        return Some(source.to_string_lossy().to_string());
    }
    let keep_original = kind == "document";
    let raw_ext = source
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| format!(".{}", e.to_lowercase()))
        .unwrap_or_default();
    let extension = if keep_original {
        if raw_ext.len() > 12 { String::new() } else { raw_ext }
    } else if raw_ext.is_empty() || raw_ext.len() > 5 {
        ".jpg".to_string()
    } else {
        raw_ext
    };
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let target = folder.join(format!("{kind}-{ms}{extension}"));
    match fs::copy(source, &target) {
        Ok(_) => Some(target.to_string_lossy().to_string()),
        Err(_) => Some(source.to_string_lossy().to_string()),
    }
}

pub fn is_image_path(path: &str) -> bool {
    let lower = path.to_lowercase();
    [".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".heic"]
        .iter()
        .any(|ext| lower.ends_with(ext))
}

/// Remembers which conversation is open across restarts.
pub fn set_active_session(session_id: &str) {
    let path = documents_dir().join("nexus").join("nexus_chats.json");
    let Ok(raw) = fs::read_to_string(&path) else {
        return;
    };
    let Ok(mut data) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return;
    };
    let Some(object) = data.as_object_mut() else {
        return;
    };
    object.insert(
        "active".to_string(),
        serde_json::Value::String(session_id.to_string()),
    );
    let _ = write_json_atomic(&path, &data);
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
    if head.to_ascii_lowercase().contains("transfer-encoding: chunked") {
        return decode_chunked(body).ok_or_else(|| "bad chunked Ollama response".to_string());
    }
    Ok(body.to_string())
}

fn decode_chunked(body: &str) -> Option<String> {
    let bytes = body.as_bytes();
    let mut pos = 0usize;
    let mut out = Vec::new();
    loop {
        let rel = bytes[pos..].windows(2).position(|w| w == b"\r\n")?;
        let line = std::str::from_utf8(&bytes[pos..pos + rel]).ok()?;
        let size = usize::from_str_radix(line.split(';').next()?.trim(), 16).ok()?;
        pos += rel + 2;
        if size == 0 {
            break;
        }
        if pos + size + 2 > bytes.len() {
            return None;
        }
        out.extend_from_slice(&bytes[pos..pos + size]);
        pos += size + 2;
    }
    String::from_utf8(out).ok()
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
    chat_with_language(model, prompt, history, crate::language::DEFAULT_TAG)
}

/// Chat request whose system prompt asks for answers in the chosen language.
pub fn chat_with_language(
    model: &str,
    prompt: &str,
    history: &[(bool, String)],
    language: &str,
) -> Result<String, String> {
    let english = crate::language::english_name(language);
    let system = format!(
        "You are Nexus, a private assistant. Answer in two or three short sentences. Never say you did something yourself — the app does it and tells them. Always reply in {english}."
    );
    let mut messages = vec![serde_json::json!({
        "role": "system",
        "content": system,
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
        // Same budget as Flutter. Do not send "think": false: on the local
        // Qwen3 model it puts the raw reasoning into message.content.
        "options": { "temperature": 0.7, "num_predict": 500, "num_ctx": 2048 },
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


// ---------------------------------------------------------------------------
// Local app data shared with the Flutter PC app: preferences, state, device
// list, the local file folders and machine memory.
// ---------------------------------------------------------------------------

/// The Downloads folder, resolved like xdg-user-dir DOWNLOADS.
pub fn download_dir() -> PathBuf {
    let home = env::var("HOME").unwrap_or_else(|_| ".".to_string());
    let config_home = env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| format!("{home}/.config"));
    let dirs_file = Path::new(&config_home).join("user-dirs.dirs");
    if let Ok(text) = fs::read_to_string(&dirs_file) {
        for line in text.lines() {
            let line = line.trim();
            if let Some(rest) = line.strip_prefix("XDG_DOWNLOAD_DIR=") {
                let raw = rest.trim().trim_matches('"');
                let expanded = raw.replace("$HOME", &home);
                if !expanded.is_empty() {
                    return PathBuf::from(expanded);
                }
            }
        }
    }
    PathBuf::from(&home).join("Downloads")
}

fn prefs_path() -> PathBuf {
    app_support_dir().join("shared_preferences.json")
}

pub(crate) fn state_path() -> PathBuf {
    app_support_dir().join("nexus").join("state.json")
}

/// Removes half-written `*.json.tmp` files left by a crash during a pairing or
/// settings save. Called once at launch, before the app reads or writes state.
/// The directory is already 0700 and the temp files are 0600, so nothing was
/// readable by another user; deleting them keeps no secret copy behind.
pub fn cleanup_stale_temp_files() {
    let dir = app_support_dir();
    cleanup_stale_temp_files_in(&dir);
    cleanup_stale_temp_files_in(&dir.join("nexus"));
}

fn cleanup_stale_temp_files_in(folder: &Path) {
    let Ok(entries) = fs::read_dir(folder) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file()
            && path
                .file_name()
                .map(|n| n.to_string_lossy().ends_with(".json.tmp"))
                .unwrap_or(false)
        {
            let _ = fs::remove_file(path);
        }
    }
}

pub(crate) fn read_json_object(path: &Path) -> serde_json::Map<String, serde_json::Value> {
    fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok())
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default()
}

pub(crate) fn write_json_atomic(path: &Path, value: &serde_json::Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        if parent.file_name().and_then(|n| n.to_str()) == Some("nexus") {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }
    let tmp = path.with_extension("json.tmp");
    let text = serde_json::to_string(value).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| e.to_string())?;
        file.write_all(text.as_bytes()).map_err(|e| e.to_string())?;
        file.sync_all().map_err(|e| e.to_string())?;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    fs::write(&tmp, text).map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

/// Reads a boolean from shared_preferences.json (`flutter.<key>`).
pub fn read_pref_bool(key: &str) -> Option<bool> {
    let map = read_json_object(&prefs_path());
    map.get(&format!("flutter.{key}"))
        .and_then(|v| v.as_bool())
}

/// Reads a string preference from a shared_preferences.json path.
pub fn read_pref_string_at(path: &Path, key: &str) -> Option<String> {
    let map = read_json_object(path);
    map.get(&format!("flutter.{key}"))
        .and_then(|v| v.as_str())
        .map(str::to_string)
}

/// Reads a string from shared_preferences.json (`flutter.<key>`).
pub fn read_pref_string(key: &str) -> Option<String> {
    read_pref_string_at(&prefs_path(), key)
}

/// Writes a string preference into a shared_preferences.json path, keeping
/// every other key.
pub fn write_pref_string_at(path: &Path, key: &str, value: &str) -> Result<(), String> {
    let mut map = read_json_object(path);
    map.insert(
        format!("flutter.{key}"),
        serde_json::Value::String(value.to_string()),
    );
    write_json_atomic(path, &serde_json::Value::Object(map))
}

/// Writes a string to shared_preferences.json, keeping every other key.
pub fn write_pref_string(key: &str, value: &str) -> Result<(), String> {
    write_pref_string_at(&prefs_path(), key, value)
}

/// Writes a boolean to shared_preferences.json, keeping every other key.
pub fn write_pref_bool(key: &str, value: bool) -> Result<(), String> {
    let path = prefs_path();
    let mut map = read_json_object(&path);
    map.insert(
        format!("flutter.{key}"),
        serde_json::Value::Bool(value),
    );
    write_json_atomic(&path, &serde_json::Value::Object(map))
}

/// The whole state map (read-only snapshot for the mesh service).
pub(crate) fn read_state() -> serde_json::Map<String, serde_json::Value> {
    read_json_object(&state_path())
}

/// The mesh TCP port from `state.json` → `settings.port` (default 51820).
pub fn mesh_port() -> u16 {
    read_state()
        .get("settings")
        .and_then(|s| s.get("port"))
        .and_then(|v| v.as_u64())
        .filter(|p| *p > 0 && *p <= 65535)
        .map(|p| p as u16)
        .unwrap_or(51820)
}

/// Adds or replaces one mesh pairing row in `state.json`, keeping every other
/// key intact. The pairing secret is written to state only; callers never log
/// or display it.
pub fn upsert_paired_row(
    id: &str,
    name: &str,
    platform: &str,
    address: &str,
    port: u16,
    secret: &str,
    transfer_token: &str,
    link_cert: &str,
    update_public_key: &str,
) -> Result<(), String> {
    let path = state_path();
    let mut root = read_json_object(&path);
    let list = root
        .entry("paired".to_string())
        .or_insert_with(|| serde_json::Value::Array(Vec::new()));
    if !list.is_array() {
        *list = serde_json::Value::Array(Vec::new());
    }
    let now = chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f").to_string();
    let row = serde_json::json!({
        "id": id,
        "name": name,
        "platform": platform,
        "localName": false,
        "address": address,
        "addresses": [address],
        "port": port,
        "pairingSecret": secret,
        "transferToken": transfer_token,
        "pairingProtocol": 0,
        "lastVerified": now,
        "announcedCaps": [],
        "capabilitiesAnnounced": false,
        "announcedCapsVerified": false,
        "irohTicket": "",
        "linkCert": link_cert,
        "updatePublicKey": update_public_key,
    });
    if let Some(items) = list.as_array_mut() {
        if let Some(existing) = items
            .iter_mut()
            .find(|item| item.get("id").and_then(|v| v.as_str()) == Some(id))
        {
            *existing = row;
        } else {
            items.push(row);
        }
    }
    write_json_atomic(&path, &serde_json::Value::Object(root))
}

/// Local settings read from `state.json` → `settings`.
#[derive(Clone, Debug)]
pub struct AppSettings {
    pub iroh_reach: bool,
    pub clipboard_sync: bool,
    pub chat_sync_enabled: bool,
    pub pairing_enabled: bool,
    pub file_share: bool,
    pub split_lab_enabled: bool,
    pub broadcast_discovery: bool,
    /// PC listening toggle: when on, simple spoken questions need no wake word
    /// and actions are refused with "Say Nexus first for that.".
    pub pc_listening: bool,
    /// PC microphone toggle: when on, the local whisper listener hears voice.
    pub pc_microphone: bool,
    /// Chosen input source name for the PC listener; empty means system default.
    pub pc_microphone_source: String,
    /// Proactive help toggle: off by default until TV turns it on.
    pub proactive_help: bool,
    /// Quiet-hours start hour (local time), default 23:00.
    pub proactive_quiet_start: u8,
    /// Quiet-hours end hour (local time), default 08:00.
    pub proactive_quiet_end: u8,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            iroh_reach: true,
            clipboard_sync: false,
            chat_sync_enabled: true,
            pairing_enabled: false,
            file_share: false,
            split_lab_enabled: false,
            broadcast_discovery: true,
            pc_listening: false,
            pc_microphone: true,
            pc_microphone_source: String::new(),
            proactive_help: false,
            proactive_quiet_start: crate::proactive::DEFAULT_QUIET_START,
            proactive_quiet_end: crate::proactive::DEFAULT_QUIET_END,
        }
    }
}

/// Reads settings from a state.json map (kept separate so tests can check
/// save/load against a temporary file).
pub fn settings_from_state(state: &serde_json::Map<String, serde_json::Value>) -> AppSettings {
    let settings = state
        .get("settings")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let get = |key: &str, fallback: bool| -> bool {
        settings.get(key).and_then(|v| v.as_bool()).unwrap_or(fallback)
    };
    AppSettings {
        iroh_reach: get("irohReach", true),
        clipboard_sync: get("clipboardSync", false),
        chat_sync_enabled: get("chatSyncEnabled", true),
        pairing_enabled: get("pairingEnabled", false),
        file_share: get("fileShare", false),
        split_lab_enabled: get("splitLabEnabled", false),
        broadcast_discovery: get("broadcastDiscovery", true),
        pc_listening: get("pcListening", false),
        pc_microphone: get("pcMicrophone", true),
        pc_microphone_source: settings
            .get("pcMicrophoneSource")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string(),
        proactive_help: get("proactiveHelp", false),
        proactive_quiet_start: settings
            .get("proactiveQuietStart")
            .and_then(|v| v.as_u64())
            .map(|h| h.min(23) as u8)
            .unwrap_or(crate::proactive::DEFAULT_QUIET_START),
        proactive_quiet_end: settings
            .get("proactiveQuietEnd")
            .and_then(|v| v.as_u64())
            .map(|h| h.min(23) as u8)
            .unwrap_or(crate::proactive::DEFAULT_QUIET_END),
    }
}

pub fn load_settings() -> AppSettings {
    settings_from_state(&read_json_object(&state_path()))
}

/// Writes one boolean into `state.json` → `settings`, keeping every other key
/// (including the pairing records) as it was.
pub fn set_state_setting(key: &str, value: bool) -> Result<(), String> {
    set_state_value(key, serde_json::Value::Bool(value))
}

/// Writes one string into `state.json` → `settings`.
pub fn set_state_string(key: &str, value: &str) -> Result<(), String> {
    set_state_value(key, serde_json::Value::String(value.to_string()))
}

/// Writes any JSON value into `state.json` → `settings`.
pub fn set_state_value(key: &str, value: serde_json::Value) -> Result<(), String> {
    set_state_value_at(&state_path(), key, value)
}

/// Writes one JSON value into a specific state.json path.
pub fn set_state_value_at(path: &Path, key: &str, value: serde_json::Value) -> Result<(), String> {
    let mut root = read_json_object(path);
    let settings = root
        .entry("settings".to_string())
        .or_insert_with(|| serde_json::json!({}));
    if !settings.is_object() {
        *settings = serde_json::json!({});
    }
    if let Some(obj) = settings.as_object_mut() {
        obj.insert(key.to_string(), value);
    }
    write_json_atomic(path, &serde_json::Value::Object(root))
}

/// Reads one `settings` object from state.json.
pub fn read_state_setting_object(key: &str) -> serde_json::Map<String, serde_json::Value> {
    read_json_object(&state_path())
        .get("settings")
        .and_then(|s| s.get(key))
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

/// Reads one string setting from state.json.
pub fn read_state_setting_string(key: &str) -> Option<String> {
    read_json_object(&state_path())
        .get("settings")
        .and_then(|s| s.get(key))
        .and_then(|v| v.as_str())
        .map(str::to_string)
}

/// Reads a string list preference (`flutter.<key>`). Accepts both the JSON
/// array shared_preferences writes and a JSON-encoded string.
pub fn read_pref_list(key: &str) -> Vec<String> {
    let map = read_json_object(&prefs_path());
    let Some(value) = map.get(&format!("flutter.{key}")) else {
        return Vec::new();
    };
    let parsed = match value {
        serde_json::Value::Array(items) => serde_json::Value::Array(items.clone()),
        serde_json::Value::String(raw) => match serde_json::from_str(raw) {
            Ok(v) => v,
            Err(_) => return Vec::new(),
        },
        _ => return Vec::new(),
    };
    parsed
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| item.as_str().map(str::to_string))
        .collect()
}

/// Writes a string list preference as the JSON array Flutter reads.
pub fn write_pref_list(key: &str, values: &[String]) -> Result<(), String> {
    let path = prefs_path();
    let mut map = read_json_object(&path);
    map.insert(
        format!("flutter.{key}"),
        serde_json::json!(values),
    );
    write_json_atomic(&path, &serde_json::Value::Object(map))
}

/// The file the Flutter AgentStore writes (`agents.json` in app support).
pub fn agents_path() -> PathBuf {
    app_support_dir().join("agents.json")
}

/// The transfer target for a paired device, if this device knows the peer.
pub fn peer_transfer_target(id: &str) -> Option<crate::file_service::DeviceTarget> {
    let state = read_json_object(&state_path());
    let items = state.get("paired").and_then(|v| v.as_array())?;
    for item in items {
        let Some(obj) = item.as_object() else { continue };
        if obj.get("id").and_then(|v| v.as_str()) != Some(id) {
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
        if let Some(addr) = obj.get("address").and_then(|v| v.as_str()) {
            let addr = addr.trim();
            if !addr.is_empty() && !addresses.iter().any(|a| a == addr) {
                addresses.insert(0, addr.to_string());
            }
        }
        let token = ["transferToken", "token", "code"]
            .iter()
            .find_map(|key| obj.get(*key).and_then(|v| v.as_str()))
            .unwrap_or("")
            .trim()
            .to_string();
        return Some(crate::file_service::DeviceTarget {
            id: id.to_string(),
            name: obj
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("Device")
                .to_string(),
            addresses,
            port: obj.get("port").and_then(|v| v.as_u64()).unwrap_or(0) as u16,
            token,
            pairing_secret: obj
                .get("pairingSecret")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            link_cert_fingerprint: obj
                .get("linkCert")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string(),
            update_public_key: obj
                .get("updatePublicKey")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string(),
        });
    }
    None
}

/// One paired or mesh-known device, with the fields the screens show.
/// The pairing secret in state.json is never read into this struct.
#[derive(Clone, Debug)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub detail: String,
    pub online: bool,
    pub is_this_device: bool,
    pub addresses: Vec<String>,
    pub port: u64,
    pub ram_bytes: Option<u64>,
    pub platform: String,
    pub in_mesh: bool,
    pub from_mesh_only: bool,
}

#[derive(Clone, Debug)]
pub struct MeshPeer {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub address: String,
    pub port: u64,
}

pub struct DeviceSnapshot {
    /// Rows in the order the Devices and Files tabs draw them: the shell's
    /// paired rows (this device first), then mesh-only peers.
    pub rows: Vec<Device>,
    pub mesh_peers: Vec<MeshPeer>,
}

fn this_device() -> Device {
    let raw = fs::read_to_string("/proc/sys/kernel/hostname")
        .ok()
        .or_else(|| env::var("HOSTNAME").ok())
        .unwrap_or_default();
    let host = raw.trim().split('.').next().unwrap_or("").trim().to_string();
    let mut name = if host.is_empty() {
        "My computer".to_string()
    } else {
        host
    };
    if name.chars().count() > 24 {
        name = name.chars().take(24).collect();
    }
    Device {
        id: "this-device".to_string(),
        name,
        detail: "This device".to_string(),
        online: true,
        is_this_device: true,
        addresses: Vec::new(),
        port: 0,
        ram_bytes: None,
        platform: "linux".to_string(),
        in_mesh: false,
        from_mesh_only: false,
    }
}

fn json_string_list(value: Option<&serde_json::Value>) -> Vec<String> {
    value
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(|item| item.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

/// Loads the same device lists the Flutter PC app reads: shell paired rows
/// from `shared_preferences.json` (`flutter.paired_devices`) plus the mesh's
/// paired peers from `state.json`. Online presence needs the running mesh
/// service; mesh peers are drawn offline here, as on a cold Flutter launch.
pub fn load_devices() -> DeviceSnapshot {
    let prefs = read_json_object(&prefs_path());
    let mut shell: Vec<Device> = Vec::new();
    if let Some(raw) = prefs
        .get("flutter.paired_devices")
        .and_then(|v| v.as_str())
    {
        if let Ok(serde_json::Value::Array(items)) = serde_json::from_str::<serde_json::Value>(raw)
        {
            for item in &items {
                let Some(obj) = item.as_object() else { continue };
                let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let name = obj.get("name").and_then(|v| v.as_str()).unwrap_or("");
                if id.is_empty() || name.is_empty() {
                    continue;
                }
                shell.push(Device {
                    id: id.to_string(),
                    name: name.to_string(),
                    detail: obj
                        .get("detail")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    online: obj.get("online").and_then(|v| v.as_bool()).unwrap_or(false),
                    is_this_device: obj
                        .get("is_this_device")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false),
                    addresses: json_string_list(obj.get("addresses")),
                    port: obj.get("port").and_then(|v| v.as_u64()).unwrap_or(0),
                    ram_bytes: obj.get("ram_bytes").and_then(|v| v.as_u64()),
                    platform: obj
                        .get("platform")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    in_mesh: false,
                    from_mesh_only: false,
                });
            }
        }
    }
    if !shell.iter().any(|d| d.is_this_device) {
        shell.insert(0, this_device());
    }

    let state = read_json_object(&state_path());
    let mut mesh_peers: Vec<MeshPeer> = Vec::new();
    let mut mesh_devices: Vec<Device> = Vec::new();
    if let Some(items) = state.get("paired").and_then(|v| v.as_array()) {
        for item in items {
            let Some(obj) = item.as_object() else { continue };
            let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let name = obj.get("name").and_then(|v| v.as_str()).unwrap_or("");
            if id.is_empty() {
                continue;
            }
            let addresses = {
                let mut list = json_string_list(obj.get("addresses"));
                if list.is_empty() {
                    if let Some(addr) = obj.get("address").and_then(|v| v.as_str()) {
                        if !addr.trim().is_empty() {
                            list.push(addr.trim().to_string());
                        }
                    }
                }
                list
            };
            let port = obj.get("port").and_then(|v| v.as_u64()).unwrap_or(0);
            let platform = obj
                .get("platform")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let address = addresses.first().cloned().unwrap_or_default();
            mesh_peers.push(MeshPeer {
                id: id.to_string(),
                name: name.to_string(),
                platform: platform.clone(),
                address,
                port,
            });
            mesh_devices.push(Device {
                id: id.to_string(),
                name: name.to_string(),
                detail: "Paired device".to_string(),
                online: false,
                is_this_device: false,
                addresses,
                port,
                ram_bytes: None,
                platform,
                in_mesh: true,
                from_mesh_only: true,
            });
        }
    }
    let mesh_ids: Vec<String> = mesh_devices.iter().map(|d| d.id.clone()).collect();
    for device in &mut shell {
        if mesh_ids.iter().any(|id| id == &device.id) {
            device.in_mesh = true;
        }
    }
    let mut rows = shell;
    for peer in mesh_devices {
        if !rows.iter().any(|d| d.id == peer.id) {
            rows.push(peer);
        }
    }
    DeviceSnapshot {
        rows,
        mesh_peers,
    }
}

/// Forgets one device: removes the shell row from shared_preferences and the
/// mesh pairing record from state.json (never this device itself).
pub fn unpair_device(id: &str) -> Result<(), String> {
    if id == "this-device" {
        return Ok(());
    }
    let prefs_path = prefs_path();
    let mut prefs = read_json_object(&prefs_path);
    if let Some(raw) = prefs
        .get("flutter.paired_devices")
        .and_then(|v| v.as_str())
        .map(str::to_string)
    {
        if let Ok(mut list) = serde_json::from_str::<Vec<serde_json::Value>>(&raw) {
            let before = list.len();
            list.retain(|item| {
                let is_id = item.get("id").and_then(|v| v.as_str()) == Some(id);
                let is_self = item.get("is_this_device").and_then(|v| v.as_bool()) == Some(true);
                !(is_id && !is_self)
            });
            if list.len() != before {
                prefs.insert(
                    "flutter.paired_devices".to_string(),
                    serde_json::Value::String(serde_json::to_string(&list).unwrap_or_default()),
                );
                write_json_atomic(&prefs_path, &serde_json::Value::Object(prefs))?;
            }
        }
    }
    let state_path = state_path();
    let mut state = read_json_object(&state_path);
    let mut changed = false;
    if let Some(list) = state.get_mut("paired").and_then(|v| v.as_array_mut()) {
        let before = list.len();
        list.retain(|item| item.get("id").and_then(|v| v.as_str()) != Some(id));
        changed |= list.len() != before;
    }
    if let Some(list) = state.get_mut("neighbors").and_then(|v| v.as_array_mut()) {
        let before = list.len();
        list.retain(|item| item.get("id").and_then(|v| v.as_str()) != Some(id));
        changed |= list.len() != before;
    }
    if changed {
        write_json_atomic(&state_path, &serde_json::Value::Object(state))?;
    }
    Ok(())
}

/// Total physical memory from /proc/meminfo, like `totalRamBytes`.
pub fn total_ram_bytes() -> Option<u64> {
    let info = fs::read_to_string("/proc/meminfo").ok()?;
    for line in info.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            let kb: u64 = rest.split_whitespace().next()?.parse().ok()?;
            return Some(kb * 1024);
        }
    }
    None
}

/// `DeviceMemory.label`: "16 GB", "512 MB", or "Could not tell".
pub fn memory_label(bytes: Option<u64>) -> String {
    match bytes {
        None | Some(0) => "Could not tell".to_string(),
        Some(b) if b >= 1024 * 1024 * 1024 => {
            format!("{} GB", ((b as f64) / (1024.0 * 1024.0 * 1024.0)).round() as u64)
        }
        Some(b) => format!("{} MB", ((b as f64) / (1024.0 * 1024.0)).round() as u64),
    }
}

// ---------------------------------------------------------------------------
// Local files: Documents, Received (when present) and Downloads, newest first.
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct LocalFileEntry {
    pub name: String,
    pub path: PathBuf,
    pub bytes: u64,
    pub modified: Option<SystemTime>,
}

#[derive(Clone, Debug)]
pub struct LocalFolder {
    pub label: String,
    pub path: PathBuf,
    pub entries: Vec<LocalFileEntry>,
    pub error: Option<String>,
}

impl LocalFileEntry {
    pub fn extension(&self) -> String {
        self.name
            .rsplit_once('.')
            .filter(|(stem, ext)| !stem.is_empty() && !ext.is_empty())
            .map(|(_, ext)| ext.to_ascii_lowercase())
            .unwrap_or_default()
    }

    pub fn is_image(&self) -> bool {
        matches!(
            self.extension().as_str(),
            "png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "heic" | "heif"
        )
    }
}

pub fn read_local_folder(label: &str, path: &Path) -> LocalFolder {
    const MAX_ENTRIES: usize = 200;
    if path.as_os_str().is_empty() {
        return LocalFolder {
            label: label.to_string(),
            path: path.to_path_buf(),
            entries: Vec::new(),
            error: Some("No folder path.".to_string()),
        };
    }
    if !path.exists() {
        return LocalFolder {
            label: label.to_string(),
            path: path.to_path_buf(),
            entries: Vec::new(),
            error: None,
        };
    }
    let mut entries = Vec::new();
    match fs::read_dir(path) {
        Ok(iter) => {
            for item in iter.flatten() {
                let file_path = item.path();
                let Ok(meta) = fs::metadata(&file_path) else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }
                let name = item.file_name().to_string_lossy().to_string();
                entries.push(LocalFileEntry {
                    name,
                    path: file_path,
                    bytes: meta.len(),
                    modified: meta.modified().ok(),
                });
            }
        }
        Err(error) => {
            return LocalFolder {
                label: label.to_string(),
                path: path.to_path_buf(),
                entries: Vec::new(),
                error: Some(format!("Nexus cannot read this folder ({error}).")),
            };
        }
    }
    entries.sort_by(|a, b| match (&a.modified, &b.modified) {
        (None, None) => a.name.cmp(&b.name),
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (Some(_), None) => std::cmp::Ordering::Less,
        (Some(am), Some(bm)) => bm.cmp(am),
    });
    entries.truncate(MAX_ENTRIES);
    LocalFolder {
        label: label.to_string(),
        path: path.to_path_buf(),
        entries,
        error: None,
    }
}

/// Documents, Received (only when it exists), Downloads — same order as
/// `DeviceLocalLibrary.read`.
pub fn read_local_folders() -> Vec<LocalFolder> {
    let mut folders = Vec::new();
    let documents = documents_dir();
    folders.push(read_local_folder("Documents", &documents));
    let received = documents.join("received");
    if received.is_dir() {
        folders.push(read_local_folder("Received", &received));
    }
    folders.push(read_local_folder("Downloads", &download_dir()));
    folders
}

pub fn local_file_size(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.1} KB", bytes as f64 / 1024.0)
    } else if bytes < 1024 * 1024 * 1024 {
        format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
    } else {
        format!("{:.1} GB", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
    }
}

pub fn local_file_date(at: Option<SystemTime>) -> String {
    use chrono::{Datelike, Timelike};
    let Some(at) = at else {
        return String::new();
    };
    let local: chrono::DateTime<chrono::Local> = at.into();
    let now = chrono::Local::now();
    if local.year() == now.year() && local.month() == now.month() && local.day() == now.day() {
        return format!("Today, {:02}:{:02}", local.hour(), local.minute());
    }
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    format!("{} {}", MONTHS[(local.month() - 1) as usize], local.day())
}

/// The extension fallback groups from `groupFilesByExtension`.
pub fn group_files_by_extension(entries: &[LocalFileEntry]) -> Vec<(String, Vec<LocalFileEntry>)> {
    let documents = [
        "pdf", "doc", "docx", "odt", "rtf", "txt", "md", "markdown", "csv", "xls", "xlsx", "ppt",
        "pptx",
    ];
    let code = [
        "dart", "py", "js", "ts", "kt", "java", "c", "cpp", "h", "html", "css", "xml", "json",
        "yaml", "yml", "sh", "toml", "ini", "log",
    ];
    let audio = ["mp3", "wav", "m4a", "ogg", "flac"];
    let video = ["mp4", "mov", "mkv", "webm", "avi"];
    let archives = ["zip", "gz", "tar", "rar", "7z", "apk"];
    let labels = [
        "Images",
        "Documents",
        "Code",
        "Audio",
        "Video",
        "Archives",
        "Other",
    ];
    let mut buckets: Vec<(String, Vec<LocalFileEntry>)> =
        labels.iter().map(|l| ((*l).to_string(), Vec::new())).collect();
    for entry in entries {
        let ext = entry.extension();
        let label = if entry.is_image() {
            "Images"
        } else if documents.contains(&ext.as_str()) {
            "Documents"
        } else if code.contains(&ext.as_str()) {
            "Code"
        } else if audio.contains(&ext.as_str()) {
            "Audio"
        } else if video.contains(&ext.as_str()) {
            "Video"
        } else if archives.contains(&ext.as_str()) {
            "Archives"
        } else {
            "Other"
        };
        if let Some((_, list)) = buckets.iter_mut().find(|(name, _)| name == label) {
            list.push(entry.clone());
        }
    }
    buckets.into_iter().filter(|(_, list)| !list.is_empty()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pc_microphone_source_saves_and_loads() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "nexus-settings-test-{}-{nanos}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&path);
        write_json_atomic(
            &path,
            &serde_json::json!({
                "settings": { "pcMicrophone": true, "port": 51820 },
                "paired": []
            }),
        )
        .unwrap();
        // Default is Auto (empty string).
        assert_eq!(
            settings_from_state(&read_json_object(&path)).pc_microphone_source,
            ""
        );
        set_state_value_at(
            &path,
            "pcMicrophoneSource",
            serde_json::Value::String("alsa_input.hifi.mic1".to_string()),
        )
        .unwrap();
        let loaded = settings_from_state(&read_json_object(&path));
        assert_eq!(loaded.pc_microphone_source, "alsa_input.hifi.mic1");
        assert!(loaded.pc_microphone);
        // Other settings and state keys stay intact.
        let root = read_json_object(&path);
        assert_eq!(root["settings"]["port"], 51820);
        assert!(root.contains_key("paired"));
        // Choosing Auto clears the saved source.
        set_state_value_at(&path, "pcMicrophoneSource", serde_json::Value::String(String::new())).unwrap();
        assert_eq!(settings_from_state(&read_json_object(&path)).pc_microphone_source, "");
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn missing_state_settings_fall_back_to_defaults() {
        let state = serde_json::Map::new();
        let loaded = settings_from_state(&state);
        assert_eq!(loaded.pc_microphone_source, "");
        assert!(loaded.pc_microphone);
    }

    #[cfg(unix)]
    #[test]
    fn atomic_state_writes_are_private_to_the_user() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("nexus-perm-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let path = root.join("nexus").join("state.json");
        write_json_atomic(&path, &serde_json::json!({"paired": []})).unwrap();
        let file_mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let dir_mode = fs::metadata(path.parent().unwrap()).unwrap().permissions().mode() & 0o777;
        assert_eq!(file_mode, 0o600, "file mode was {file_mode:o}");
        assert_eq!(dir_mode, 0o700, "dir mode was {dir_mode:o}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn app_language_and_voice_language_are_separate_prefs() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "nexus-prefs-test-{}-{nanos}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&path);
        // Choosing an app language does not touch the voice language.
        write_pref_string_at(&path, crate::i18n::APP_LANG_KEY, "fr-FR").unwrap();
        assert_eq!(
            read_pref_string_at(&path, crate::i18n::APP_LANG_KEY).as_deref(),
            Some("fr-FR")
        );
        assert_eq!(
            read_pref_string_at(&path, crate::language::PREF_KEY),
            None
        );
        // Choosing a voice language does not touch the app language.
        write_pref_string_at(&path, crate::language::PREF_KEY, "ja-JP").unwrap();
        assert_eq!(
            read_pref_string_at(&path, crate::i18n::APP_LANG_KEY).as_deref(),
            Some("fr-FR")
        );
        assert_eq!(
            read_pref_string_at(&path, crate::language::PREF_KEY).as_deref(),
            Some("ja-JP")
        );
        // Both survive a fresh read of the same file.
        let root = read_json_object(&path);
        assert_eq!(root["flutter.nexus.app.language"], "fr-FR");
        assert_eq!(root["flutter.nexus.voice.language"], "ja-JP");
        let _ = fs::remove_file(&path);
    }
    #[test]
    fn stale_json_tmps_are_removed_and_real_files_stay() {
        let dir = std::env::temp_dir().join(format!(
            "nexus-stale-tmp-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("state.json.tmp"), b"half written secret").unwrap();
        fs::write(dir.join("state.json"), b"{}").unwrap();
        fs::write(dir.join("keep.txt"), b"keep").unwrap();
        cleanup_stale_temp_files_in(&dir);
        assert!(!dir.join("state.json.tmp").exists());
        assert!(dir.join("state.json").exists());
        assert!(dir.join("keep.txt").exists());
        let _ = fs::remove_dir_all(&dir);
    }

}
