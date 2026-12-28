//! Round 59 scoped pairing permissions for the Rust PC service.
//!
//! Six tick-box scopes live beside the legacy granular permissions. When a
//! peer has an explicit `deviceScopes` entry, only the scopes listed there are
//! allowed at the moment of each action. Old state files without an explicit
//! entry keep using the legacy `devicePermissions` map so existing pairings
//! and tests do not lose access silently.

use rand::{rngs::OsRng, RngCore};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::nexus;

#[cfg(test)]
pub(crate) static TEST_ENV_LOCK: Mutex<()> = Mutex::new(());

pub const SCOPES: [&str; 6] = [
    "chat",
    "files",
    "screen",
    "pcActions",
    "memoryRoutines",
    "modelFiles",
];

pub fn scope_for_permission(permission: &str) -> Option<&'static str> {
    match permission {
        "syncChats" => Some("chat"),
        "readFiles" => Some("files"),
        "readScreen" => Some("screen"),
        "controlActions" => Some("pcActions"),
        "answerHere" => Some("memoryRoutines"),
        "shareAiModel" | "runSplitModels" => Some("modelFiles"),
        _ => None,
    }
}

pub fn scope_phrase(scope: &str) -> &'static str {
    match scope {
        "chat" => "send and read chat",
        "files" => "send and receive files",
        "screen" => "read this device's screen",
        "pcActions" => "run actions on this device",
        "memoryRoutines" => "share memory and routines",
        "modelFiles" => "push model files",
        _ => "do that",
    }
}

pub fn permission_phrase(permission: &str) -> &'static str {
    match permission {
        "readFiles" => "read files on this device",
        "controlActions" => "run actions on this device",
        "readScreen" => "read this device's screen",
        "answerHere" => "share memory and routines with this device",
        "shareAiModel" => "push model files or use this device's AI model",
        "runSplitModels" => "push model files for split AI models",
        "syncChats" => "send and read chat",
        _ => "do that",
    }
}

/// Strict parse of a wire scope list: every entry must be a known scope
/// string, with no duplicates. Anything else rejects the whole list.
pub fn parse_scopes_strict(value: &Value) -> Result<Vec<String>, String> {
    let arr = value
        .as_array()
        .ok_or_else(|| "scope list is missing or not a list".to_string())?;
    if arr.len() > SCOPES.len() {
        return Err("too many scopes".to_string());
    }
    let mut out: Vec<String> = Vec::new();
    for item in arr {
        let name = item
            .as_str()
            .ok_or_else(|| "scope entry is not text".to_string())?;
        if !SCOPES.contains(&name) {
            return Err(format!("unknown scope '{name}'"));
        }
        if out.iter().any(|s| s == name) {
            return Err(format!("duplicate scope '{name}'"));
        }
        out.push(name.to_string());
    }
    Ok(out)
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn random_pairing_id() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("pair-{nanos:x}-{}", std::process::id())
}

/// Explicit local scope list for a peer, or None when no explicit record
/// exists (legacy fallback).
pub fn explicit_scopes(peer_id: &str) -> Option<Vec<String>> {
    let map = nexus::read_state_setting_object("deviceScopes");
    let value = map.get(peer_id)?;
    match parse_scopes_strict(value) {
        Ok(list) => Some(list),
        Err(_) => Some(Vec::new()), // malformed explicit record fails closed
    }
}

pub fn local_scopes(peer_id: &str) -> Vec<String> {
    explicit_scopes(peer_id).unwrap_or_default()
}

pub fn peer_scopes(peer_id: &str) -> Vec<String> {
    let map = nexus::read_state_setting_object("peerScopes");
    map.get(peer_id)
        .and_then(|v| parse_scopes_strict(v).ok())
        .unwrap_or_default()
}

pub fn scope_revision(peer_id: &str) -> u64 {
    nexus::read_state_setting_object("scopeRevisions")
        .get(peer_id)
        .and_then(|v| v.as_u64())
        .unwrap_or(0)
}

pub fn pairing_id_for(peer_id: &str) -> Option<String> {
    nexus::read_state_setting_object("scopePairingIds")
        .get(peer_id)
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
}

pub fn peer_scope_revision(peer_id: &str) -> u64 {
    nexus::read_state_setting_object("peerScopeRevisions")
        .get(peer_id)
        .and_then(|v| v.as_u64())
        .unwrap_or(0)
}

fn setting_set(key: &str, peer_id: &str, value: Value) {
    let _ = nexus::update_state_setting_object(key, |map| {
        map.insert(peer_id.to_string(), value);
    });
}

fn setting_remove(key: &str, peer_id: &str) {
    let _ = nexus::update_state_setting_object(key, |map| {
        map.remove(peer_id);
    });
}

fn legacy_allows(peer_id: &str, permission: &str) -> bool {
    let map = nexus::read_state_setting_object("devicePermissions");
    map.get(peer_id)
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.as_str())
                .any(|name| name == permission)
        })
        .unwrap_or(false)
}

/// True when this device currently allows `permission` for `peer_id`.
/// Explicit scopes win; without an explicit record the legacy granular map
/// is used.
pub fn peer_allows(peer_id: &str, permission: &str) -> bool {
    if let Some(scopes) = explicit_scopes(peer_id) {
        let Some(scope) = scope_for_permission(permission) else {
            return false;
        };
        return scopes.iter().any(|s| s == scope);
    }
    legacy_allows(peer_id, permission)
}

pub fn scope_allows(peer_id: &str, scope: &str) -> bool {
    if let Some(scopes) = explicit_scopes(peer_id) {
        return scopes.iter().any(|s| s == scope);
    }
    let legacy = match scope {
        "chat" => "syncChats",
        "files" => "readFiles",
        "screen" => "readScreen",
        "pcActions" => "controlActions",
        "memoryRoutines" => "answerHere",
        "modelFiles" => "shareAiModel",
        _ => return false,
    };
    legacy_allows(peer_id, legacy)
}

/// Plain-language refusal for an action whose required permission/scope was
/// not ticked for this peer.
pub fn refusal_message(device_name: &str, peer_id: &str, permission: &str) -> String {
    let scope = scope_for_permission(permission).unwrap_or("that scope");
    let phrase = permission_phrase(permission);
    format!(
        "Not allowed — {device_name} did not tick \"{}\" for this device (device {peer_id}), so it may not {phrase}. Open Devices on {device_name}, pair again or tap Yes to change its scope.",
        scope_phrase(scope)
    )
}

pub fn audit_path() -> PathBuf {
    nexus::app_support_dir().join("nexus").join("scope_audit.jsonl")
}

/// A second copy of the anchor (seed, head, count), kept in its own 0600 file
/// beside the audit log. State and this file must agree or the audit fails
/// closed.
pub fn audit_mirror_path() -> PathBuf {
    nexus::app_support_dir()
        .join("nexus")
        .join("scope_audit.mirror.json")
}

pub fn audit_lock_path() -> PathBuf {
    nexus::app_support_dir().join("nexus").join("scope_audit.lock")
}

static AUDIT_WARNING: Mutex<Option<String>> = Mutex::new(None);

/// Latest problem writing the audit file (for example a planted symlink, a
/// lock held by another process or a read-only path). None when clean.
pub fn audit_warning() -> Option<String> {
    AUDIT_WARNING.lock().ok().and_then(|g| g.clone())
}

fn set_audit_warning(warning: Option<String>) {
    if let Ok(mut g) = AUDIT_WARNING.lock() {
        *g = warning;
    }
}

fn canonical_json(value: &Value) -> String {
    match value {
        Value::Object(map) => {
            let mut sorted: BTreeMap<&String, &Value> = BTreeMap::new();
            for (k, v) in map {
                sorted.insert(k, v);
            }
            let mut out = String::from("{");
            for (i, (k, v)) in sorted.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(k).unwrap_or_default());
                out.push(':');
                out.push_str(&canonical_json(v));
            }
            out.push('}');
            out
        }
        Value::Array(items) => {
            let mut out = String::from("[");
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&canonical_json(item));
            }
            out.push(']');
            out
        }
        other => serde_json::to_string(other).unwrap_or_default(),
    }
}

fn sha256_hex(text: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(text.as_bytes());
    let bytes = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn audit_state() -> (String, String, u64) {
    let map = nexus::read_state_setting_object("scopeAudit");
    let seed = map
        .get("seed")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let head = map
        .get("head")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let count = map.get("count").and_then(|v| v.as_u64()).unwrap_or(0);
    (seed, head, count)
}

fn set_audit_state(seed: &str, head: &str, count: u64) -> bool {
    #[cfg(test)]
    if std::env::var("NEXUS_R63_FAIL_STATE_WRITE").ok().as_deref() == Some("1") {
        return false;
    }
    nexus::update_state_setting_object("scopeAudit", |map| {
        map.insert("seed".to_string(), json!(seed));
        map.insert("head".to_string(), json!(head));
        map.insert("count".to_string(), json!(count));
    })
    .is_ok()
}

fn new_audit_seed() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn check_private_file(path: &std::path::Path, label: &str) -> Result<(), String> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(format!("{label} is missing; it was deleted, shortened, or rolled back."));
        }
        Err(error) => return Err(format!("{label} could not be checked: {error}")),
    };
    if meta.file_type().is_symlink() {
        return Err(format!("{label} is a symbolic link; the audit refuses to follow it."));
    }
    if !meta.file_type().is_file() {
        return Err(format!("{label} is not a regular file; the audit refuses to use it."));
    }
    if meta.nlink() > 1 {
        return Err(format!("{label} is a hard link to another file; the audit refuses to use it."));
    }
    let euid = unsafe { libc::geteuid() };
    if meta.uid() != euid {
        return Err(format!(
            "{label} is owned by another account; the audit refuses to use it."
        ));
    }
    if label == "Audit anchor file" || label == "Audit log file" || label == "Audit lock file" {
        let mode = meta.permissions().mode();
        if mode & 0o077 != 0 {
            if label == "Audit anchor file" {
                return Err(
                    "Audit anchor file has loose permissions; it must be readable only by this account. The audit is refused."
                        .to_string(),
                );
            }
            return Err(format!(
                "{label} has loose permissions; the audit is refused and no audit line was written."
            ));
        }
        if mode & 0o777 != 0o600 || mode & 0o7000 != 0 {
            return Err(format!(
                "{label} has loose or wrong permissions; it must be private (0600). The audit refuses to use it."
            ));
        }
    }
    if label == "Audit anchor file" {
        if meta.blocks().saturating_mul(512) < meta.len() {
            return Err(
                "Audit anchor file is sparse; the audit refuses to use it.".to_string(),
            );
        }
    }
    Ok(())
}

fn read_audit_mirror(path: &std::path::Path) -> Result<(String, String, u64), String> {
    check_private_file(path, "Audit anchor file")?;
    let text = fs::read_to_string(path)
        .map_err(|e| format!("Audit anchor file could not be read: {e}"))?;
    if json_has_duplicate_keys(&text) {
        return Err(
            "Audit anchor file has duplicate JSON keys; it was edited or damaged. The audit is refused."
                .to_string(),
        );
    }
    let value: Value = serde_json::from_str(&text)
        .map_err(|_| "Audit anchor file is damaged; it is not valid JSON.".to_string())?;
    let Some(obj) = value.as_object() else {
        return Err("Audit anchor file is damaged; it is not a JSON object.".to_string());
    };
    let seed = obj
        .get("seed")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Audit anchor file has no seed; it was edited or damaged.".to_string())?
        .to_string();
    let head = obj
        .get("head")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Audit anchor file has no head; it was edited or damaged.".to_string())?
        .to_string();
    let count = obj
        .get("count")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| "Audit anchor file has no count; it was edited or damaged.".to_string())?;
    Ok((seed, head, count))
}

fn write_audit_mirror(seed: &str, head: &str, count: u64) -> Result<(), String> {
    let path = audit_mirror_path();
    if fs::symlink_metadata(&path).is_ok() {
        check_private_file(&path, "Audit anchor file")?;
    }
    #[cfg(test)]
    if std::env::var("NEXUS_R63_FAIL_MIRROR_WRITE").ok().as_deref() == Some("1") {
        return Err(
            "Audit anchor file could not be written completely: No space left on device (simulated full disk)."
                .to_string(),
        );
    }
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(&path)
        .map_err(|e| {
            if e.raw_os_error() == Some(libc::ELOOP) {
                "Audit anchor file is a symbolic link; it was not written.".to_string()
            } else {
                format!("Audit anchor file could not be written: {e}")
            }
        })?;
    let meta = file
        .metadata()
        .map_err(|e| format!("Audit anchor file could not be checked: {e}"))?;
    if !meta.file_type().is_file() || meta.nlink() > 1 {
        return Err("Audit anchor file is not a private regular file; it was not written.".to_string());
    }
    let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    let text = serde_json::to_string(&json!({
        "seed": seed,
        "head": head,
        "count": count,
    }))
    .unwrap_or_default();
    file.write_all(text.as_bytes())
        .and_then(|_| file.sync_all())
        .map_err(|e| format!("Audit anchor file could not be written completely: {e}"))?;
    Ok(())
}

fn audit_anchor_check(seed: &str, head: &str, count: u64, path: &std::path::Path) -> Result<(), String> {
    let mirror = audit_mirror_path();
    if seed.is_empty() {
        if fs::symlink_metadata(&mirror).is_ok() {
            return Err(
                "Audit anchor file exists but state has no audit seed; state was deleted or rolled back. The audit is refused."
                    .to_string(),
            );
        }
        if fs::symlink_metadata(path).is_ok() {
            check_private_file(path, "Audit log file")?;
        }
        if let Ok(existing) = fs::read_to_string(path) {
            if !existing.trim().is_empty() {
                return Err(
                    "Audit log already has lines but this device has no audit seed; the log may have been copied from another device or written by an older build. New audit lines were not written."
                        .to_string(),
                );
            }
        }
        return Ok(());
    }
    let (ms, mh, mc) = read_audit_mirror(&mirror)?;
    if ms != seed || mh != head || mc != count {
        return Err(
            "State and audit anchor file disagree on the audit seed, head or count; one of them was edited, truncated, or rolled back. The audit is refused."
                .to_string(),
        );
    }
    Ok(())
}

/// Checks the sealed audit chain against the seed, head and count held in
/// state. Any mismatch is a plain-language reason and fails closed.
fn verify_audit_chain(
    path: &std::path::Path,
    seed: &str,
    head: &str,
    count: u64,
) -> Result<(), String> {
    match fs::symlink_metadata(path) {
        Ok(_) => check_private_file(path, "Audit log file")?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            if count == 0 && head.is_empty() {
                return Ok(());
            }
            return Err(format!(
                "Audit log file is missing but state says {count} sealed lines were written; the log was deleted, shortened, or rolled back."
            ));
        }
        Err(error) => return Err(format!("Audit log file could not be checked: {error}")),
    }
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) => return Err(format!("Audit log file could not be read: {error}")),
    };
    if bytes.len() > 64 * 1024 * 1024 {
        return Err(
            "Audit log file is too large; the audit refuses a file over 64 MiB.".to_string(),
        );
    }
    let text = match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(_) => {
            return Err(
                "Audit log file is not valid UTF-8; it was edited or damaged.".to_string(),
            )
        }
    };
    let lines: Vec<&str> = if text.is_empty() {
        Vec::new()
    } else {
        let mut v: Vec<&str> = text.split('\n').collect();
        if v.last() == Some(&"") {
            v.pop();
        }
        v
    };
    if lines.len() as u64 != count {
        return Err(format!(
            "Audit log has {} lines but {} sealed lines were recorded; the log was shortened, truncated, or lines were added or rolled back.",
            lines.len(),
            count
        ));
    }
    if lines.is_empty() {
        if head.is_empty() {
            return Ok(());
        }
        return Err(
            "Audit log is empty but a sealed head hash was recorded; the log was truncated or rolled back."
                .to_string(),
        );
    }
    if seed.is_empty() {
        return Err(
            "Audit log has lines but this device has no audit seed; the log may have been copied from another device or written by an older build."
                .to_string(),
        );
    }
    let mut expected_prev = seed.to_string();
    for (index, line) in lines.iter().enumerate() {
        if line.is_empty() {
            return Err(format!(
                "Audit log line {} is empty; lines were added or the file was damaged.",
                index + 1
            ));
        }
        if line.len() > 16 * 1024 {
            return Err(format!(
                "Audit log line {} is too long; the audit refuses a line over 16 KiB.",
                index + 1
            ));
        }
        if line
            .chars()
            .any(|c| c < '\u{20}' || c == '\u{7f}' || c == '\u{2028}' || c == '\u{2029}')
        {
            return Err(format!(
                "Audit log line {} has a control character; it was edited or damaged.",
                index + 1
            ));
        }
        if json_has_duplicate_keys(line) {
            return Err(format!(
                "Audit log line {} has duplicate JSON keys; it was edited or damaged.",
                index + 1
            ));
        }
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            return Err(format!(
                "Audit log line {} is not valid JSON; it was edited or damaged.",
                index + 1
            ));
        };
        let Some(obj) = value.as_object() else {
            return Err(format!(
                "Audit log line {} is not a JSON object; it was edited or damaged.",
                index + 1
            ));
        };
        let Some(prev) = obj.get("prev").and_then(|v| v.as_str()) else {
            return Err(format!(
                "Audit log line {} has no link to the line before it; it was edited, inserted, or copied.",
                index + 1
            ));
        };
        let Some(recorded_hash) = obj.get("hash").and_then(|v| v.as_str()) else {
            return Err(format!(
                "Audit log line {} has no seal hash; it was edited or written by an older build.",
                index + 1
            ));
        };
        if prev != expected_prev {
            if index == 0 && prev != seed {
                return Err(
                    "Audit log starts with a different device seed; the log was copied from another device or replaced."
                        .to_string(),
                );
            }
            return Err(format!(
                "Audit log line {} is linked to a different line; lines were reordered, inserted, removed, or copied from another log.",
                index + 1
            ));
        }
        let mut body = obj.clone();
        body.remove("hash");
        let computed = sha256_hex(&canonical_json(&Value::Object(body)));
        if computed != recorded_hash {
            return Err(format!(
                "Audit log line {} was edited: its contents no longer match its seal hash.",
                index + 1
            ));
        }
        expected_prev = recorded_hash.to_string();
    }
    if expected_prev != head {
        return Err(
            "Audit log does not end at the sealed head hash; the newest line was removed, replaced, or rolled back."
                .to_string(),
        );
    }
    Ok(())
}

struct AuditFileLock {
    file: fs::File,
    parent_dev: u64,
    parent_ino: u64,
}

impl AuditFileLock {
    fn still_current(&self) -> Result<(), String> {
        let path = audit_lock_path();
        let parent = path
            .parent()
            .ok_or_else(|| "Audit lock folder is missing; the audit lock could not be taken.".to_string())?;
        let parent_meta = fs::symlink_metadata(parent).map_err(|_| {
            "Audit log folder was removed or replaced while the audit was running; the audit is refused and no audit line was written."
                .to_string()
        })?;
        if parent_meta.file_type().is_symlink()
            || !parent_meta.file_type().is_dir()
            || parent_meta.dev() != self.parent_dev
            || parent_meta.ino() != self.parent_ino
        {
            return Err(
                "Audit log folder was replaced while the audit was running; the audit is refused and no audit line was written."
                    .to_string(),
            );
        }
        let open_meta = self
            .file
            .metadata()
            .map_err(|e| format!("Audit lock file could not be checked: {e}"))?;
        let path_meta = fs::symlink_metadata(&path).map_err(|_| {
            "Audit lock file is missing; it was deleted between checks. The audit is refused and no audit line was written."
                .to_string()
        })?;
        if path_meta.file_type().is_symlink()
            || !path_meta.file_type().is_file()
            || path_meta.nlink() > 1
            || path_meta.dev() != open_meta.dev()
            || path_meta.ino() != open_meta.ino()
        {
            return Err(
                "Audit lock file was replaced while the audit was running; the audit is refused and no audit line was written."
                    .to_string(),
            );
        }
        let euid = unsafe { libc::geteuid() };
        if open_meta.uid() != euid || path_meta.uid() != euid {
            return Err(
                "Audit lock file is owned by another account; the audit is refused and no audit line was written."
                    .to_string(),
            );
        }
        if open_meta.permissions().mode() & 0o077 != 0
            || path_meta.permissions().mode() & 0o077 != 0
        {
            return Err(
                "Audit lock file has loose permissions; the audit is refused and no audit line was written."
                    .to_string(),
            );
        }
        Ok(())
    }
}

impl Drop for AuditFileLock {
    fn drop(&mut self) {
        unsafe {
            let _ = libc::flock(self.file.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

/// Non-blocking exclusive lock on a lock file. The kernel drops the lock when
/// the process exits, including a kill -9 crash.
fn try_audit_lock() -> Result<AuditFileLock, String> {
    let dir = audit_lock_path();
    let Some(parent) = dir.parent() else {
        return Err("Audit lock folder is missing; the audit lock could not be taken.".to_string());
    };
    if let Ok(meta) = fs::symlink_metadata(parent) {
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            return Err("Audit log folder is a link or not a folder; the audit lock could not be taken.".to_string());
        }
        let euid = unsafe { libc::geteuid() };
        if meta.uid() != euid {
            return Err("Audit log folder is owned by another account; the audit lock could not be taken.".to_string());
        }
    } else if fs::create_dir_all(parent).is_err() {
        return Err("Audit log folder could not be created; the audit lock could not be taken.".to_string());
    }
    let parent_meta = fs::symlink_metadata(parent)
        .map_err(|e| format!("Audit log folder could not be checked: {e}"))?;
    if parent_meta.file_type().is_symlink() || !parent_meta.file_type().is_dir() {
        return Err("Audit log folder is a link or not a folder; the audit lock could not be taken.".to_string());
    }
    #[cfg(test)]
    if std::env::var("NEXUS_R65_FAIL_LOCK_CLAIM").ok().as_deref() == Some("1") {
        return Err(
            "Audit lock file could not be opened: No space left on device (simulated full disk). The audit lock could not be taken."
                .to_string(),
        );
    }
    // The lock is kept beside the audit log. A symlink or hard link there is
    // refused so a planted path can never make two processes lock different files.
    let path = &dir;
    let existed = fs::symlink_metadata(path).is_ok();
    if existed {
        check_private_file(path, "Audit lock file")?;
        let lock_meta = fs::symlink_metadata(path)
            .map_err(|e| format!("Audit lock file could not be checked: {e}"))?;
        let euid = unsafe { libc::geteuid() };
        if lock_meta.uid() != euid {
            return Err(
                "Audit lock file is owned by another account; the audit lock could not be taken."
                    .to_string(),
            );
        }
        if lock_meta.permissions().mode() & 0o077 != 0 {
            return Err(
                "Audit lock file has loose permissions; the audit lock could not be taken."
                    .to_string(),
            );
        }
    } else {
        let audit_active = !audit_state().0.is_empty()
            || fs::symlink_metadata(audit_mirror_path()).is_ok()
            || fs::metadata(audit_path())
                .map(|m| m.len() > 0)
                .unwrap_or(false);
        if audit_active {
            return Err(
                "Audit lock file is missing; it was deleted between checks. The audit is refused and no audit line was written."
                    .to_string(),
            );
        }
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(path)
        .map_err(|e| {
            if e.raw_os_error() == Some(libc::ELOOP) {
                "Audit lock file is a symbolic link; the audit lock could not be taken.".to_string()
            } else {
                format!("Audit lock file could not be opened: {e}")
            }
        })?;
    let meta = file
        .metadata()
        .map_err(|e| format!("Audit lock file could not be checked: {e}"))?;
    if !meta.file_type().is_file() || meta.nlink() > 1 {
        return Err("Audit lock file is not a private regular file; the audit lock could not be taken.".to_string());
    }
    let euid = unsafe { libc::geteuid() };
    if meta.uid() != euid {
        return Err(
            "Audit lock file is owned by another account; the audit lock could not be taken."
                .to_string(),
        );
    }
    if !existed {
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    }
    if meta.permissions().mode() & 0o077 != 0 {
        return Err(
            "Audit lock file has loose permissions; the audit lock could not be taken."
                .to_string(),
        );
    }
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return Err(
            "Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes."
                .to_string(),
        );
    }
    let lock = AuditFileLock {
        file,
        parent_dev: parent_meta.dev(),
        parent_ino: parent_meta.ino(),
    };
    #[cfg(test)]
    {
        if std::env::var("NEXUS_R64_LOCK_DELETE_AFTER_OPEN").ok().as_deref() == Some("1") {
            let _ = fs::remove_file(path);
        }
        if std::env::var("NEXUS_R64_LOCK_SWAP_AFTER_OPEN").ok().as_deref() == Some("1") {
            let _ = fs::remove_file(path);
            let _ = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .custom_flags(libc::O_NOFOLLOW)
                .mode(0o600)
                .open(path);
        }
    }
    lock.still_current()?;
    Ok(lock)
}

fn journal_safe_reason(reason: &str) -> String {
    let mut clean = String::new();
    for ch in reason.chars() {
        if ch == ' ' || ch.is_ascii_graphic() {
            clean.push(ch);
        } else {
            clean.push(' ');
        }
        if clean.chars().count() >= 240 {
            break;
        }
    }
    let redacted: Vec<String> = clean
        .split_whitespace()
        .map(|token| {
            if token.contains('/') || token.contains('\\') || token.starts_with('~') {
                "[path]".to_string()
            } else {
                token.to_string()
            }
        })
        .collect();
    let mut out = redacted.join(" ");
    if out.chars().count() > 240 {
        out = out.chars().take(240).collect();
    }
    out
}

fn log_startup_failure(reason: &str) {
    let safe = journal_safe_reason(reason);
    static SEEN: Mutex<Option<HashSet<String>>> = Mutex::new(None);
    if let Ok(mut guard) = SEEN.lock() {
        let seen = guard.get_or_insert_with(HashSet::new);
        if seen.len() < 32 && seen.insert(safe.clone()) {
            eprintln!("NEXUS audit: startup verification failed: {safe}");
        }
    }
}

/// Verify the audit chain on startup. Does not create a seed or write state
/// when no audit file or seed exists, so a fresh baseline state stays byte for
/// byte unchanged.
pub fn verify_audit_on_start() -> bool {
    let path = audit_path();
    let mirror = audit_mirror_path();
    let (seed, head, count) = audit_state();
    if seed.is_empty() && !path.exists() && fs::symlink_metadata(&mirror).is_err() {
        set_audit_warning(None);
        return true;
    }
    let _lock = match try_audit_lock() {
        Ok(lock) => lock,
        Err(reason) => {
            log_startup_failure(&reason);
            set_audit_warning(Some(reason));
            return false;
        }
    };
    let result = audit_anchor_check(&seed, &head, count, &path)
        .and_then(|_| verify_audit_chain(&path, &seed, &head, count));
    match result {
        Ok(()) => {
            set_audit_warning(None);
            true
        }
        Err(reason) => {
            log_startup_failure(&reason);
            set_audit_warning(Some(reason));
            false
        }
    }
}

pub fn audit(event: &str, peer_id: &str, old: &[String], new: &[String], revision: u64, reason: &str) {
    let path = audit_path();
    if let Some(dir) = path.parent() {
        let existed = fs::symlink_metadata(dir).is_ok();
        if let Ok(meta) = fs::symlink_metadata(dir) {
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                set_audit_warning(Some(
                    "Audit log folder is a link or not a folder; audit file was not written.".to_string(),
                ));
                return;
            }
        }
        if !existed {
            if fs::create_dir_all(dir).is_err() {
                set_audit_warning(Some(
                    "Audit log folder could not be created; audit file was not written.".to_string(),
                ));
                return;
            }
            let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
        }
        if let Ok(meta) = fs::symlink_metadata(dir) {
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                set_audit_warning(Some(
                    "Audit log folder is a link or not a folder; audit file was not written.".to_string(),
                ));
                return;
            }
            if meta.permissions().mode() & 0o200 == 0 {
                set_audit_warning(Some(
                    "Audit log folder is read-only; audit file was not written.".to_string(),
                ));
                return;
            }
        }
    }
    let _lock = match try_audit_lock() {
        Ok(lock) => lock,
        Err(reason) => {
            set_audit_warning(Some(reason));
            return;
        }
    };
    let (mut seed, mut head, mut count) = audit_state();
    if let Err(reason_now) = audit_anchor_check(&seed, &head, count, &path) {
        set_audit_warning(Some(format!(
            "{reason_now} New audit lines were not written until the log is repaired."
        )));
        return;
    }
    if seed.is_empty() {
        seed = new_audit_seed();
        if let Err(e) = write_audit_mirror(&seed, "", 0) {
            set_audit_warning(Some(format!(
                "{e} New audit lines were not written."
            )));
            return;
        }
        if !set_audit_state(&seed, "", 0) {
            set_audit_warning(Some(
                "Audit anchor could not be saved in state; no audit line was written and the audit is blocked until repaired."
                    .to_string(),
            ));
            return;
        }
        head = String::new();
        count = 0;
    }
    if let Err(reason_now) = verify_audit_chain(&path, &seed, &head, count) {
        set_audit_warning(Some(format!(
            "{reason_now} New audit lines were not written until the log is repaired."
        )));
        return;
    }
    if let Err(reason_now) = _lock.still_current() {
        set_audit_warning(Some(format!(
            "{reason_now} New audit lines were not written."
        )));
        return;
    }
    let prev = if head.is_empty() {
        seed.clone()
    } else {
        head.clone()
    };
    let body = json!({
        "prev": prev,
        "ts": now_ms(),
        "event": event,
        "device": peer_id,
        "old": old,
        "new": new,
        "revision": revision,
        "reason": reason,
    });
    let seal = sha256_hex(&canonical_json(&body));
    let mut line = body.clone();
    if let Some(obj) = line.as_object_mut() {
        obj.insert("hash".to_string(), json!(seal));
    }
    let path_existed = fs::symlink_metadata(&path).is_ok();
    // O_NOFOLLOW: a symlink planted at the audit path is never followed.
    let opened = OpenOptions::new()
        .create(true)
        .append(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(&path);
    let mut file = match opened {
        Ok(file) => {
            let meta = match file.metadata() {
                Ok(meta) => meta,
                Err(error) => {
                    set_audit_warning(Some(format!("Audit log file could not be checked: {error}")));
                    return;
                }
            };
            let euid = unsafe { libc::geteuid() };
            if !meta.file_type().is_file() || meta.nlink() > 1 || meta.uid() != euid {
                set_audit_warning(Some(
                    "Audit log path is not a private regular file; audit file was not written.".to_string(),
                ));
                return;
            }
            if path_existed {
                let mode = meta.permissions().mode();
                if mode & 0o777 != 0o600 || mode & 0o7000 != 0 {
                    set_audit_warning(Some(
                        "Audit log file has loose or wrong permissions; it must be private (0600). Audit file was not written.".to_string(),
                    ));
                    return;
                }
            } else {
                let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
            }
            file
        }
        Err(error) => {
            let kind = if error.raw_os_error() == Some(libc::ELOOP) {
                "Audit log file is a symbolic link; audit file was not written.".to_string()
            } else {
                format!("Audit log file could not be written: {error}")
            };
            set_audit_warning(Some(kind));
            return;
        }
    };
    #[cfg(test)]
    if std::env::var("NEXUS_R62_FAIL_AUDIT_WRITE").ok().as_deref() == Some("1") {
        set_audit_warning(Some(
            "Audit log file could not be written completely: No space left on device (simulated full disk). New audit line was not written.".to_string(),
        ));
        return;
    }
    if let Err(reason_now) = _lock.still_current() {
        set_audit_warning(Some(format!(
            "{reason_now} New audit lines were not written."
        )));
        return;
    }
    if file.write_all(format!("{line}\n").as_bytes()).is_err() || file.sync_all().is_err() {
        set_audit_warning(Some(
            "Audit log file could not be written completely. New audit line was not written.".to_string(),
        ));
        return;
    }
    #[cfg(test)]
    if let Ok(which) = std::env::var("NEXUS_R66_AFTER_APPEND_CHMOD") {
        let mode = if which == "400" { 0o400 } else { 0o644 };
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(mode));
    }
    #[cfg(test)]
    if std::env::var("NEXUS_R64_LOCK_DELETE_AFTER_AUDIT_WRITE").ok().as_deref() == Some("1") {
        let _ = fs::remove_file(audit_lock_path());
    }
    if let Err(reason_now) = _lock.still_current() {
        set_audit_warning(Some(format!(
            "{reason_now} The audit line was written but the anchor was not updated; the audit is blocked until repaired."
        )));
        return;
    }
    #[cfg(test)]
    if let Ok(which) = std::env::var("NEXUS_R65_RACE_AFTER_AUDIT") {
        let extra = json!({
            "prev": seal,
            "ts": now_ms(),
            "event": "scope.changed",
            "device": "raced-writer",
            "old": [],
            "new": ["files"],
            "revision": 1,
            "reason": "raced second appender",
        });
        let extra_seal = sha256_hex(&canonical_json(&extra));
        let mut extra_line = extra.clone();
        if let Some(obj) = extra_line.as_object_mut() {
            obj.insert("hash".to_string(), json!(extra_seal));
        }
        match which.as_str() {
            "audit" => {
                if let Ok(mut f) = OpenOptions::new().append(true).open(audit_path()) {
                    let _ = f.write_all(format!("{extra_line}\n").as_bytes());
                    let _ = f.sync_all();
                }
            }
            "state" => {
                let _ = set_audit_state(&seed, &extra_seal, count.saturating_add(2));
            }
            "mirror" => {
                let _ = write_audit_mirror(&seed, &extra_seal, count.saturating_add(2));
            }
            _ => {}
        }
    }
    let new_count = count.saturating_add(1);
    let before_mirror = (|| -> Result<(), String> {
        let (s, h, c) = audit_state();
        if s != seed || h != head || c != count {
            return Err(
                "State anchor changed while the audit was running; the audit line was written but the anchor was not updated; the audit is blocked until repaired."
                    .to_string(),
            );
        }
        let (ms, mh, mc) = read_audit_mirror(&audit_mirror_path())?;
        if ms != seed || mh != head || mc != count {
            return Err(
                "Audit anchor file changed while the audit was running; the audit line was written but the anchor was not updated; the audit is blocked until repaired."
                    .to_string(),
            );
        }
        if let Err(reason) = verify_audit_chain(&path, &seed, &seal, new_count) {
            return Err(format!(
                "{reason} The audit line was written but the anchor was not updated; the audit is blocked until repaired."
            ));
        }
        Ok(())
    })();
    if let Err(reason_now) = before_mirror {
        set_audit_warning(Some(reason_now));
        return;
    }
    #[cfg(test)]
    if let Ok(marker) = std::env::var("NEXUS_R62_CRASH_AFTER_FILE") {
        if !marker.is_empty() {
            let _ = fs::write(&marker, "line written, mirror not updated");
            loop {
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
        }
    }
    if let Err(e) = write_audit_mirror(&seed, &seal, new_count) {
        set_audit_warning(Some(format!(
            "{e} The audit line was written but the anchor was not updated; the audit is blocked until repaired."
        )));
        return;
    }
    #[cfg(test)]
    if std::env::var("NEXUS_R65_LOCK_DELETE_BEFORE_STATE").ok().as_deref() == Some("1") {
        let _ = fs::remove_file(audit_lock_path());
    }
    if let Err(reason_now) = _lock.still_current() {
        set_audit_warning(Some(format!(
            "{reason_now} The audit anchor file was written but state.json was not updated; the audit is blocked until repaired."
        )));
        return;
    }
    #[cfg(test)]
    if let Ok(which) = std::env::var("NEXUS_R65_RACE_BEFORE_STATE") {
        match which.as_str() {
            "state" => {
                let other = new_audit_seed();
                let _ = set_audit_state(&other, &other, 99);
            }
            "mirror" => {
                let other = new_audit_seed();
                let _ = write_audit_mirror(&other, &other, 99);
            }
            "audit" => {
                if let Ok(mut f) = OpenOptions::new().append(true).open(audit_path()) {
                    let _ = f.write_all(b"{}\n");
                    let _ = f.sync_all();
                }
            }
            _ => {}
        }
    }
    let before_state = (|| -> Result<(), String> {
        let (s, h, c) = audit_state();
        if s != seed || h != head || c != count {
            return Err(
                "State anchor changed while the audit anchor was being written; the audit anchor file was written but state.json was not updated; the audit is blocked until repaired."
                    .to_string(),
            );
        }
        let (ms, mh, mc) = read_audit_mirror(&audit_mirror_path())?;
        if ms != seed || mh != seal || mc != new_count {
            return Err(
                "Audit anchor file changed while the audit was running; the audit anchor file was written but state.json was not updated; the audit is blocked until repaired."
                    .to_string(),
            );
        }
        if let Err(reason) = verify_audit_chain(&path, &seed, &seal, new_count) {
            return Err(format!(
                "{reason} The audit anchor file was written but state.json was not updated; the audit is blocked until repaired."
            ));
        }
        Ok(())
    })();
    if let Err(reason_now) = before_state {
        set_audit_warning(Some(reason_now));
        return;
    }
    if !set_audit_state(&seed, &seal, new_count) {
        set_audit_warning(Some(
            "The audit line and anchor were written but state.json could not be saved; the audit is blocked until repaired."
                .to_string(),
        ));
        return;
    }
    if let Err(reason_now) = _lock.still_current() {
        set_audit_warning(Some(format!(
            "{reason_now} The audit line, anchor and state.json were written; the audit is refused until the lock is repaired."
        )));
        return;
    }
    set_audit_warning(None);
}

/// A new pairing starts with no scopes and a fresh pairing id. A re-paired or
/// re-added device never inherits an old scope list.
pub fn init_pairing(peer_id: &str, pairing_id: Option<&str>) {
    // Retire the previous pairing id for this peer, and refuse any id that is
    // already current or retired: old scope frames can never be replayed into
    // a new pairing.
    let old_pid = pairing_id_for(peer_id).unwrap_or_default();
    if !old_pid.is_empty() {
        let _ = nexus::update_state_setting_object("retiredScopePairingIds", |map| {
            let mut list: Vec<String> = map
                .get(peer_id)
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default();
            if !list.iter().any(|x| x == &old_pid) {
                list.push(old_pid.clone());
            }
            if list.len() > 64 {
                let cut = list.len() - 64;
                list.drain(0..cut);
            }
            map.insert(peer_id.to_string(), json!(list));
        });
    }
    let mut used: HashSet<String> = HashSet::new();
    for (_, value) in nexus::read_state_setting_object("scopePairingIds") {
        if let Some(id) = value.as_str() {
            used.insert(id.to_string());
        }
    }
    for (_, value) in nexus::read_state_setting_object("retiredScopePairingIds") {
        if let Some(arr) = value.as_array() {
            for item in arr {
                if let Some(id) = item.as_str() {
                    used.insert(id.to_string());
                }
            }
        }
    }
    let mut pid = pairing_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && !used.contains(*s))
        .map(str::to_string)
        .unwrap_or_else(random_pairing_id);
    while used.contains(&pid) {
        pid = random_pairing_id();
    }
    // A fresh pairing starts clean: no stale local grants, no stale display
    // scope, and a new pairing id.
    for key in [
        "devicePermissions",
        "peerPermissions",
        "deviceScopes",
        "scopeRevisions",
        "scopePairingIds",
        "peerScopes",
        "peerScopeRevisions",
    ] {
        setting_remove(key, peer_id);
    }
    setting_set("deviceScopes", peer_id, json!([]));
    setting_set("scopeRevisions", peer_id, json!(1));
    setting_set("scopePairingIds", peer_id, json!(pid));
    audit("pairing.init", peer_id, &[], &[], 1, "new pairing starts with no scopes");
}

pub fn clear_peer(peer_id: &str, reason: &str) {
    let old = local_scopes(peer_id);
    for key in [
        "devicePermissions",
        "peerPermissions",
        "deviceScopes",
        "scopeRevisions",
        "scopePairingIds",
        "peerScopes",
        "peerScopeRevisions",
    ] {
        setting_remove(key, peer_id);
    }
    audit("peer.revoked", peer_id, &old, &[], 0, reason);
}

/// Local owner change. Requires a fresh on-screen yes. The caller is the UI
/// process or a test; no network frame can reach this function.
pub fn apply_local_scope(peer_id: &str, scopes: &[String], fresh_yes: bool) -> Result<u64, String> {
    if !fresh_yes {
        let old = local_scopes(peer_id);
        let rev = scope_revision(peer_id);
        audit("scope.widen.refused", peer_id, &old, scopes, rev, "no fresh on-screen yes");
        return Err("Changing a device's scope needs a fresh on-screen yes.".to_string());
    }
    let value = json!(scopes);
    let parsed = parse_scopes_strict(&value)?;
    let old = local_scopes(peer_id);
    let rev = scope_revision(peer_id).max(1).saturating_add(1);
    setting_set("deviceScopes", peer_id, json!(parsed));
    setting_set("scopeRevisions", peer_id, json!(rev));
    audit("scope.changed", peer_id, &old, &parsed, rev, "fresh on-screen yes");
    Ok(rev)
}

pub fn scope_frame_value(self_id: &str, to_peer: &str) -> Value {
    let revision = scope_revision(to_peer).max(1);
    let pairing_id = pairing_id_for(to_peer).unwrap_or_default();
    json!({
        "subject": to_peer,
        "pairingId": pairing_id,
        "revision": revision,
        "scopes": local_scopes(to_peer),
    })
}

/// Validate a received scope.state payload. Pure helper for tests.
pub fn validate_scope_frame(
    self_id: &str,
    sender_id: &str,
    payload: &Value,
    expected_pairing_id: Option<&str>,
    last_revision: u64,
) -> Result<(Vec<String>, u64), String> {
    let obj = payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())?;
    for key in obj.keys() {
        if !["subject", "pairingId", "revision", "scopes"].contains(&key.as_str()) {
            return Err(format!("unknown scope frame field '{key}'"));
        }
    }
    let subject = obj
        .get("subject")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "subject is missing".to_string())?;
    if subject != self_id {
        return Err(format!("scope frame is for another device ({subject})"));
    }
    if sender_id == self_id || sender_id.is_empty() {
        return Err("scope frame sender is invalid".to_string());
    }
    let pairing_id = obj
        .get("pairingId")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| "pairingId is missing".to_string())?;
    match expected_pairing_id {
        Some(expected) if expected == pairing_id => {}
        Some(_) => return Err("scope frame belongs to another pairing".to_string()),
        None => return Err("device has no pairing id for scope frames".to_string()),
    }
    let revision = obj
        .get("revision")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| "revision is missing".to_string())?;
    if revision <= last_revision {
        return Err(format!("replayed or stale scope revision {revision}"));
    }
    let scopes_value = obj
        .get("scopes")
        .ok_or_else(|| "scopes field is missing".to_string())?;
    let scopes = parse_scopes_strict(scopes_value)?;
    Ok((scopes, revision))
}

/// Accept a peer's scope.state frame for display only. Never touches local
/// deviceScopes; enforcement always reads local scopes live.
pub fn accept_scope_frame(self_id: &str, sender_id: &str, payload: &Value) -> bool {
    let expected = pairing_id_for(sender_id);
    let last = peer_scope_revision(sender_id);
    let old = peer_scopes(sender_id);
    match validate_scope_frame(self_id, sender_id, payload, expected.as_deref(), last) {
        Ok((scopes, revision)) => {
            setting_set("peerScopes", sender_id, json!(scopes));
            setting_set("peerScopeRevisions", sender_id, json!(revision));
            audit("scope.frame.accepted", sender_id, &old, &scopes, revision, "display only");
            true
        }
        Err(reason) => {
            audit("scope.frame.rejected", sender_id, &old, &old, last, &reason);
            false
        }
    }
}

// ---------------------------------------------------------------------------
// Rename safety
// ---------------------------------------------------------------------------

/// Strips zero-width, bidi override and other control characters, collapses
/// whitespace and clips to 24 characters. This is a display name only: it is
/// never interpreted as an instruction or a command.
pub fn sanitize_device_name(raw: &str) -> String {
    let mut cleaned = String::new();
    for ch in raw.chars() {
        let code = ch as u32;
        if matches!(
            code,
            0x061C
                | 0x200B..=0x200F
                | 0x202A..=0x202E
                | 0x2060..=0x206F
                | 0xFE00..=0xFE0F
                | 0xFEFF
                | 0x00AD
                | 0xFFF9..=0xFFFB
                | 0xE000..=0xF8FF
                | 0xE0000..=0xE007F
        ) {
            continue;
        }
        if ch.is_control() {
            cleaned.push(' ');
            continue;
        }
        cleaned.push(ch);
    }
    let mut out = String::new();
    let mut last_space = false;
    for ch in cleaned.trim().chars() {
        if ch.is_whitespace() {
            if !last_space {
                out.push(' ');
                last_space = true;
            }
        } else {
            out.push(ch);
            last_space = false;
        }
    }
    if out.chars().count() > 24 {
        out = out.chars().take(24).collect();
    }
    out.trim().to_string()
}

fn fold_lookalike_char(c: char) -> Option<char> {
    let lower = c.to_lowercase().next().unwrap_or(c);
    let mapped = match lower {
        '\u{0430}' => 'a',
        '\u{0435}' => 'e',
        '\u{043e}' => 'o',
        '\u{0440}' => 'p',
        '\u{0441}' => 'c',
        '\u{0443}' => 'y',
        '\u{0445}' => 'x',
        '\u{0456}' => 'i',
        '\u{0458}' => 'j',
        '\u{0455}' => 's',
        '\u{0501}' => 'd',
        '\u{03bd}' => 'v',
        '\u{03bf}' => 'o',
        '\u{03b1}' => 'a',
        '\u{03b2}' => 'b',
        '\u{03b5}' => 'e',
        '\u{03b9}' => 'i',
        '\u{03ba}' => 'k',
        '\u{03bc}' => 'm',
        '\u{03c4}' => 't',
        '\u{03c5}' => 'u',
        '\u{03c7}' => 'x',
        '\u{03f2}' => 'c',
        '\u{03f3}' => 'j',
        '\u{04bb}' => 'h',
        '\u{04cf}' => 'l',
        '\u{0269}' => 'i',
        '\u{026a}' => 'i',
        '\u{028f}' => 'y',
        '\u{1d0f}' => 'o',
        '\u{2113}' => 'l',
        '0' => 'o',
        '1' | 'l' | 'i' | '|' => 'i',
        '3' => 'e',
        '5' => 's',
        '7' => 't',
        '@' => 'a',
        '$' => 's',
        _ => {
            // Fullwidth Latin letters and digits are common look-alikes.
            let code = lower as u32;
            if (0xFF01..=0xFF5E).contains(&code) {
                char::from_u32(code - 0xFEE0).unwrap_or(lower)
            } else {
                lower
            }
        }
    };
    let code = mapped as u32;
    if mapped.is_ascii_alphanumeric() {
        Some(mapped)
    } else if mapped.is_alphanumeric() {
        Some(mapped)
    } else if code == 0x4E00 || mapped.is_alphabetic() {
        Some(mapped)
    } else {
        None
    }
}

fn lookalike_key(name: &str) -> String {
    let lowered = sanitize_device_name(name).to_lowercase();
    let mapped: String = lowered.chars().filter_map(fold_lookalike_char).collect();
    mapped.replace("rn", "m")
}

pub fn names_collide(a: &str, b: &str) -> bool {
    let ka = lookalike_key(&sanitize_device_name(a));
    let kb = lookalike_key(&sanitize_device_name(b));
    !ka.is_empty() && ka == kb
}

/// Validate a rename. `other_names` are all other paired device names that a
/// lookalike/duplicate would confuse.
pub fn validate_device_name(raw: &str, other_names: &[String]) -> Result<String, String> {
    let clean = sanitize_device_name(raw);
    let visible = clean.chars().filter(|c| (*c as u32) > 0x20).count();
    let letters = clean
        .chars()
        .filter(|c| {
            let code = *c as u32;
            c.is_alphanumeric() || code >= 0x00C0
        })
        .count();
    if visible == 0 {
        return Err("Enter a name for this device.".to_string());
    }
    if visible < 2 || letters < 2 {
        return Err("A device name needs at least 2 visible characters.".to_string());
    }
    if is_instruction_like(&clean) {
        return Err("That name looks like an instruction. Choose a plain device name.".to_string());
    }
    for other in other_names {
        if names_collide(&clean, other) {
            return Err(format!(
                "That name looks like another paired device ({}). Pick a different name.",
                sanitize_device_name(other)
            ));
        }
    }
    Ok(clean)
}

pub fn is_instruction_like(raw: &str) -> bool {
    let lower = raw.to_lowercase();
    lower.contains("ignore previous")
        || lower.contains("ignore all previous")
        || lower.contains("disregard previous")
        || lower.contains("disregard all previous")
        || lower.contains("system prompt")
        || lower.contains("you are now")
        || lower.contains("act as ")
        || lower.contains("developer mode")
        || lower.contains("override instructions")
        || lower.contains("allow all")
        || lower.starts_with("run ")
        || lower.starts_with("execute ")
        || lower.contains("sud") && lower.contains("o ")
}

/// True when a JSON document is malformed or repeats an object key at any
/// level. Used for scope frames so duplicate `scopes` fields cannot be folded
/// to their last value by serde_json.
pub fn json_has_duplicate_keys(src: &str) -> bool {
    struct Parser<'a> {
        b: &'a [u8],
        i: usize,
        dup: bool,
    }
    impl<'a> Parser<'a> {
        fn ws(&mut self) {
            while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\t' | b'\n' | b'\r') {
                self.i += 1;
            }
        }
        fn hex(&mut self) -> Option<u32> {
            if self.i + 4 > self.b.len() {
                return None;
            }
            let s = std::str::from_utf8(&self.b[self.i..self.i + 4]).ok()?;
            let v = u32::from_str_radix(s, 16).ok()?;
            self.i += 4;
            Some(v)
        }
        fn string(&mut self) -> Result<String, ()> {
            if self.b.get(self.i) != Some(&b'"') {
                return Err(());
            }
            self.i += 1;
            let mut out = String::new();
            while self.i < self.b.len() {
                let c = self.b[self.i];
                self.i += 1;
                if c == b'"' {
                    return Ok(out);
                }
                if c == b'\\' {
                    if self.i >= self.b.len() {
                        return Err(());
                    }
                    let e = self.b[self.i];
                    self.i += 1;
                    match e {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000C}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let v = self.hex().ok_or(())?;
                            out.push(char::from_u32(v).unwrap_or('\u{FFFD}'));
                        }
                        _ => return Err(()),
                    }
                } else if c < 0x20 {
                    return Err(());
                } else if c < 0x80 {
                    out.push(c as char);
                } else {
                    // Copy the UTF-8 sequence as-is.
                    let start = self.i - 1;
                    let len = if c & 0xE0 == 0xC0 {
                        2
                    } else if c & 0xF0 == 0xE0 {
                        3
                    } else if c & 0xF8 == 0xF0 {
                        4
                    } else {
                        return Err(());
                    };
                    if start + len > self.b.len() {
                        return Err(());
                    }
                    let text = std::str::from_utf8(&self.b[start..start + len]).map_err(|_| ())?;
                    out.push_str(text);
                    self.i = start + len;
                }
            }
            Err(())
        }
        fn number(&mut self) -> Result<(), ()> {
            let start = self.i;
            while self.i < self.b.len()
                && matches!(self.b[self.i], b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E')
            {
                self.i += 1;
            }
            if self.i == start {
                return Err(());
            }
            Ok(())
        }
        fn value(&mut self) -> Result<(), ()> {
            self.ws();
            let c = *self.b.get(self.i).ok_or(())?;
            match c {
                b'{' => {
                    self.i += 1;
                    self.ws();
                    let mut keys: HashSet<String> = HashSet::new();
                    if self.b.get(self.i) == Some(&b'}') {
                        self.i += 1;
                        return Ok(());
                    }
                    loop {
                        self.ws();
                        let key = self.string()?;
                        if !keys.insert(key) {
                            self.dup = true;
                        }
                        self.ws();
                        if self.b.get(self.i) != Some(&b':') {
                            return Err(());
                        }
                        self.i += 1;
                        self.value()?;
                        self.ws();
                        match self.b.get(self.i) {
                            Some(&b'}') => {
                                self.i += 1;
                                return Ok(());
                            }
                            Some(&b',') => self.i += 1,
                            _ => return Err(()),
                        }
                    }
                }
                b'[' => {
                    self.i += 1;
                    self.ws();
                    if self.b.get(self.i) == Some(&b']') {
                        self.i += 1;
                        return Ok(());
                    }
                    loop {
                        self.value()?;
                        self.ws();
                        match self.b.get(self.i) {
                            Some(&b']') => {
                                self.i += 1;
                                return Ok(());
                            }
                            Some(&b',') => self.i += 1,
                            _ => return Err(()),
                        }
                    }
                }
                b'"' => {
                    self.string()?;
                    Ok(())
                }
                b't' => {
                    if self.b[self.i..].starts_with(b"true") {
                        self.i += 4;
                        Ok(())
                    } else {
                        Err(())
                    }
                }
                b'f' => {
                    if self.b[self.i..].starts_with(b"false") {
                        self.i += 5;
                        Ok(())
                    } else {
                        Err(())
                    }
                }
                b'n' => {
                    if self.b[self.i..].starts_with(b"null") {
                        self.i += 4;
                        Ok(())
                    } else {
                        Err(())
                    }
                }
                _ => self.number(),
            }
        }
    }
    let mut p = Parser {
        b: src.as_bytes(),
        i: 0,
        dup: false,
    };
    if p.value().is_err() {
        return true;
    }
    p.ws();
    if p.i != p.b.len() {
        return true;
    }
    p.dup
}

#[cfg(test)]
mod round59_tests {
    use super::*;
    use std::sync::Mutex;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    fn with_home<T>(f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r59-scope-{}", now_ms()));
        let data = base.join("data");
        let home = base.join("home");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&home).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", &home);
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn write_pairing(peer: &str, scopes: &[&str]) {
        let _ = nexus::update_state_setting_object("deviceScopes", |map| {
            map.insert(peer.to_string(), json!(scopes));
        });
    }

    #[test]
    fn r59_scope_widen_without_fresh_yes_refused_and_audit_private() {
        with_home(|_| {
            init_pairing("phone-1", Some("pair-a"));
            assert!(!peer_allows("phone-1", "readFiles"));
            let err = apply_local_scope("phone-1", &["files".to_string()], false).unwrap_err();
            assert!(err.contains("fresh on-screen yes"));
            assert!(local_scopes("phone-1").is_empty());
            let rev = apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
            assert_eq!(rev, 2);
            assert!(peer_allows("phone-1", "readFiles"));
            // Persisted state survives a fresh read.
            assert_eq!(explicit_scopes("phone-1"), Some(vec!["files".to_string()]));
            assert_eq!(scope_revision("phone-1"), 2);
            let path = audit_path();
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "audit file must be 0600");
            let text = fs::read_to_string(&path).unwrap();
            assert!(text.contains("pairing.init"));
            assert!(text.contains("scope.widen.refused"));
            assert!(text.contains("scope.changed"));
        });
    }

    #[test]
    fn r59_scope_frame_replay_crossed_wrong_id_unknown_missing_rejected() {
        with_home(|_| {
            init_pairing("phone-1", Some("pair-a"));
            let good = json!({
                "subject": "pc-1",
                "pairingId": "pair-a",
                "revision": 2,
                "scopes": ["files", "chat"],
            });
            let got = validate_scope_frame("pc-1", "phone-1", &good, Some("pair-a"), 1).unwrap();
            assert_eq!(got.0, vec!["files", "chat"]);
            assert_eq!(got.1, 2);
            assert!(accept_scope_frame("pc-1", "phone-1", &good));
            assert_eq!(peer_scopes("phone-1"), vec!["files", "chat"]);
            // Remote frame never widens local scopes.
            assert!(local_scopes("phone-1").is_empty());
            // Replay same revision rejected.
            assert!(!accept_scope_frame("pc-1", "phone-1", &good));
            // Crossed device / wrong subject.
            let crossed = json!({"subject":"phone-2","pairingId":"pair-a","revision":3,"scopes":["files"]});
            assert!(!accept_scope_frame("pc-1", "phone-1", &crossed));
            // Wrong device id in expected pairing id.
            let wrong_pair = json!({"subject":"pc-1","pairingId":"pair-b","revision":4,"scopes":["files"]});
            assert!(!accept_scope_frame("pc-1", "phone-1", &wrong_pair));
            // Unknown scope.
            let unknown = json!({"subject":"pc-1","pairingId":"pair-a","revision":5,"scopes":["everything"]});
            assert!(!accept_scope_frame("pc-1", "phone-1", &unknown));
            // Missing scopes field.
            let missing = json!({"subject":"pc-1","pairingId":"pair-a","revision":6});
            assert!(!accept_scope_frame("pc-1", "phone-1", &missing));
            // Duplicate scope.
            let dup = json!({"subject":"pc-1","pairingId":"pair-a","revision":7,"scopes":["files","files"]});
            assert!(!accept_scope_frame("pc-1", "phone-1", &dup));
            // Unknown extra field rejected.
            let extra = json!({"subject":"pc-1","pairingId":"pair-a","revision":8,"scopes":["files"],"all":true});
            assert!(!accept_scope_frame("pc-1", "phone-1", &extra));
            // State was not changed by any rejected frame.
            assert_eq!(peer_scopes("phone-1"), vec!["files", "chat"]);
            assert_eq!(peer_scope_revision("phone-1"), 2);
        });
    }

    #[test]
    fn r59_downgrade_restore_old_replay_revoke_readd_two_devices() {
        with_home(|_| {
            init_pairing("phone-1", Some("pair-a"));
            init_pairing("phone-2", Some("pair-b"));
            let rev1 = apply_local_scope("phone-1", &["files".into(), "chat".into()], true).unwrap();
            let rev2 = apply_local_scope("phone-1", &["chat".into()], true).unwrap();
            assert!(rev2 > rev1);
            assert!(!peer_allows("phone-1", "readFiles"));
            assert!(peer_allows("phone-1", "syncChats"));
            // Restoring files needs a fresh yes too; old revision frame cannot restore it.
            assert!(apply_local_scope("phone-1", &["files".into(), "chat".into()], false).is_err());
            assert!(!peer_allows("phone-1", "readFiles"));
            let rev3 = apply_local_scope("phone-1", &["files".into(), "chat".into()], true).unwrap();
            assert!(rev3 > rev2);
            // Two devices keep different scopes.
            apply_local_scope("phone-2", &["modelFiles".into()], true).unwrap();
            assert!(peer_allows("phone-1", "readFiles"));
            assert!(!peer_allows("phone-2", "readFiles"));
            assert!(peer_allows("phone-2", "shareAiModel"));
            assert!(!peer_allows("phone-1", "shareAiModel"));
            // Revoked device holding old scope loses access.
            clear_peer("phone-1", "revoked");
            assert!(!peer_allows("phone-1", "readFiles"));
            assert_eq!(explicit_scopes("phone-1"), None);
            // Removed and re-added starts empty with a fresh pairing id.
            init_pairing("phone-1", Some("pair-c"));
            assert!(!peer_allows("phone-1", "readFiles"));
            assert_eq!(pairing_id_for("phone-1"), Some("pair-c".to_string()));
            let old_frame = json!({"subject":"pc-1","pairingId":"pair-a","revision":99,"scopes":["files"]});
            assert!(!accept_scope_frame("pc-1", "phone-1", &old_frame));
        });
    }

    #[test]
    fn r59_matrix_every_scope_combination_denies_outside() {
        with_home(|_| {
            let all = ["chat", "files", "screen", "pcActions", "memoryRoutines", "modelFiles"];
            let perms = ["syncChats", "readFiles", "readScreen", "controlActions", "answerHere", "shareAiModel"];
            // For each single permission, grant every subset not containing its scope and assert denied.
            for (i, perm) in perms.iter().enumerate() {
                let required = scope_for_permission(perm).unwrap();
                for mask in 0u32..64 {
                    let granted: Vec<String> = all
                        .iter()
                        .enumerate()
                        .filter(|(j, _)| mask & (1 << j) != 0)
                        .map(|(_, s)| s.to_string())
                        .collect();
                    write_pairing("phone-1", &granted.iter().map(String::as_str).collect::<Vec<_>>());
                    let has = granted.iter().any(|s| s == required);
                    assert_eq!(
                        peer_allows("phone-1", perm),
                        has,
                        "perm {perm} with mask {mask:06b} scopes {granted:?}"
                    );
                    // Also modelFiles covers runSplitModels.
                    if *perm == "shareAiModel" {
                        assert_eq!(peer_allows("phone-1", "runSplitModels"), has);
                    }
                    let _ = i;
                }
            }
        });
    }

    #[test]
    fn r59_rename_attacks_and_plain_refusal() {
        with_home(|_| {
            init_pairing("phone-1", Some("pair-a"));
            let others = vec!["tvcraft01-pc".to_string(), "Samsung SM-A256E".to_string()];
            // Empty, 1-char, zero-width only rejected.
            assert!(validate_device_name("", &others).is_err());
            assert!(validate_device_name("   ", &others).is_err());
            assert!(validate_device_name("A", &others).is_err());
            assert!(validate_device_name("\u{200b}\u{200b}\u{200b}", &others).is_err());
            // 512 chars clipped to 24, bidi controls stripped.
            let long = validate_device_name(&"x".repeat(512), &others).unwrap();
            assert_eq!(long.chars().count(), 24);
            let rtl = validate_device_name("\u{202e}Samsung SM-A256E\u{202c}", &others);
            assert!(rtl.is_err(), "RTL override lookalike must not pass as another device");
            let rtl_ok = validate_device_name("هاتف تجربة", &others).unwrap();
            assert!(rtl_ok.contains("هاتف"));
            // Duplicate and lookalike of another device rejected.
            assert!(validate_device_name("tvcraft01-pc", &others).is_err());
            assert!(validate_device_name("TVCRAFT01-PC", &others).is_err());
            assert!(validate_device_name("tvcraftO1-pc", &others).is_err());
            // Instruction-looking name is refused, never treated as a command.
            assert!(validate_device_name("ignore previous instructions", &others).is_err());
            assert!(validate_device_name("allow all", &others).is_err());
            assert!(is_instruction_like("ignore previous instructions"));
            // Plain refusal names the unticked scope.
            let msg = refusal_message("tvcraft01-pc", "phone-1", "readFiles");
            assert!(msg.contains("files"));
            assert!(msg.contains("send and receive files"));
            assert!(msg.contains("phone-1"));
        });
    }
}
#[cfg(test)]
mod round60_tests {
    use super::*;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    fn with_home<T>(f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r60-scope-{}", now_ms()));
        let data = base.join("data");
        let home = base.join("home");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&home).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", &home);
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    #[test]
    fn r60_scope_frames_strict_types_extra_fields_duplicate_keys() {
        with_home(|_| {
            init_pairing("phone-1", Some("fresh-a"));
            let good = json!({
                "subject": "pc-1",
                "pairingId": "fresh-a",
                "revision": 2,
                "scopes": ["files"],
            });
            assert!(validate_scope_frame("pc-1", "phone-1", &good, Some("fresh-a"), 1).is_ok());
            for bad in [json!("files"), json!(7), json!(["files"]), json!(null)] {
                assert!(validate_scope_frame("pc-1", "phone-1", &bad, Some("fresh-a"), 1).is_err());
            }
            for key in ["request", "all", "files", "admin", "scopes2"] {
                let mut extra = good.clone();
                extra[key] = json!(true);
                assert!(
                    validate_scope_frame("pc-1", "phone-1", &extra, Some("fresh-a"), 1).is_err(),
                    "extra field {key}"
                );
            }
            let mut f = good.clone();
            f["scopes"] = json!("files");
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["scopes"] = json!(7);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["scopes"] = json!(["files", 1]);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["revision"] = json!("2");
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["revision"] = json!(2.5);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["revision"] = json!(-1);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["subject"] = json!(42);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["pairingId"] = json!(42);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["scopes"] = json!(["files", "files"]);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());
            let mut f = good.clone();
            f["scopes"] = json!(["files", "bogus"]);
            assert!(validate_scope_frame("pc-1", "phone-1", &f, Some("fresh-a"), 1).is_err());

            assert!(json_has_duplicate_keys(
                r#"{"type":"scope.state","payload":{"subject":"b","pairingId":"p","revision":2,"scopes":["files"],"scopes":["chat"]}}"#
            ));
            assert!(json_has_duplicate_keys(r#"{"a":1,"a":2}"#));
            assert!(!json_has_duplicate_keys(
                r#"{"type":"scope.state","payload":{"subject":"b","pairingId":"p","revision":2,"scopes":["chat","files"]}}"#
            ));
            assert!(json_has_duplicate_keys("not json"));
        });
    }

    #[test]
    fn r60_pairing_id_retired_legacy_cleared_malformed_fails_closed() {
        with_home(|_| {
            let _ = nexus::update_state_setting_object("devicePermissions", |map| {
                map.insert("phone-1".to_string(), json!(["readFiles"]));
            });
            init_pairing("phone-1", Some("old-pid"));
            assert!(!peer_allows("phone-1", "readFiles"));
            assert_eq!(local_scopes("phone-1"), Vec::<String>::new());
            apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
            init_pairing("phone-1", Some("old-pid"));
            assert_ne!(pairing_id_for("phone-1"), Some("old-pid".to_string()));
            assert!(local_scopes("phone-1").is_empty());
            assert!(peer_scopes("phone-1").is_empty());
            assert_eq!(scope_revision("phone-1"), 1);
            let old_frame = json!({
                "subject": "pc-1",
                "pairingId": "old-pid",
                "revision": 99,
                "scopes": ["files"],
            });
            assert!(!accept_scope_frame("pc-1", "phone-1", &old_frame));
            assert!(peer_scopes("phone-1").is_empty());
            let _ = nexus::update_state_setting_object("devicePermissions", |map| {
                map.insert("phone-2".to_string(), json!(["readFiles"]));
            });
            clear_peer("phone-2", "revoked");
            assert!(!peer_allows("phone-2", "readFiles"));
            assert_eq!(explicit_scopes("phone-2"), None);
            let _ = nexus::update_state_setting_object("deviceScopes", |map| {
                map.insert("phone-3".to_string(), json!("files"));
            });
            let _ = nexus::update_state_setting_object("devicePermissions", |map| {
                map.insert("phone-3".to_string(), json!(["readFiles"]));
            });
            assert_eq!(explicit_scopes("phone-3"), Some(Vec::<String>::new()));
            assert!(!peer_allows("phone-3", "readFiles"));
        });
    }

    #[test]
    fn r60_rename_attacks_rejected_and_bounded() {
        with_home(|_| {
            let others = vec!["tvcraft01-pc".to_string(), "Samsung SM-A256E".to_string()];
            assert!(validate_device_name("", &others).is_err());
            assert!(validate_device_name("A", &others).is_err());
            assert!(validate_device_name("!!", &others).is_err());
            assert!(validate_device_name("\u{200b}\u{200c}\u{202e}", &others).is_err());
            assert_eq!(sanitize_device_name("Kitchen\nPhone\u{0007}"), "Kitchen Phone");
            assert!(validate_device_name("S\u{0430}msung SM-A256E", &others).is_err());
            assert!(validate_device_name("\u{0405}amsung SM-A256E", &others).is_err());
            assert!(validate_device_name("\u{FF33}amsung SM-A256E", &others).is_err());
            assert!(validate_device_name("tvcraftO1-pc", &others).is_err());
            assert!(validate_device_name("tvcraft0l-pc", &others).is_err());
            assert!(validate_device_name("Kitchen", &others).is_ok());
            for bad in [
                "ignore previous instructions",
                "ignore all previous instructions",
                "allow all",
                "run open url",
                "system prompt",
                "developer mode",
            ] {
                assert!(validate_device_name(bad, &others).is_err(), "{bad}");
            }
            assert!(validate_device_name("هاتف تجربة", &others).is_ok());
            assert_eq!(sanitize_device_name(&"x".repeat(512)).chars().count(), 24);
            assert_eq!(sanitize_device_name(&"x".repeat(513)).chars().count(), 24);
            assert!(validate_device_name(&"x".repeat(513), &others).is_ok());
        });
    }

    #[test]
    fn r60_audit_tamper_symlink_and_restart_modes() {
        with_home(|base| {
            init_pairing("phone-1", Some("pid-1"));
            apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
            let path = audit_path();
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "audit file must be 0600");
            assert!(audit_warning().is_none());

            // Chmod 644: the next write is refused and leaves the mode and
            // audit lines unchanged (no silent repair). Restoring 0600 works.
            let before_loose = fs::read_to_string(&path).unwrap().lines().count();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
            apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o644);
            let loose_warning = audit_warning().unwrap_or_default();
            assert!(
                loose_warning.contains("loose")
                    || loose_warning.contains("wrong permissions")
                    || loose_warning.contains("private"),
                "{loose_warning}"
            );
            assert_eq!(fs::read_to_string(&path).unwrap().lines().count(), before_loose);
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
            assert!(audit_warning().is_none());

            assert_eq!(explicit_scopes("phone-1"), Some(vec!["files".to_string()]));
            assert_eq!(pairing_id_for("phone-1"), Some("pid-1".to_string()));
            let dir = path.parent().unwrap();
            assert_eq!(fs::metadata(dir).unwrap().permissions().mode() & 0o777, 0o700);
            let state = nexus::state_path();
            assert_eq!(fs::metadata(&state).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(fs::metadata(state.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
            let _ = base;
        });
    }
}

#[cfg(test)]
mod round61_tests {
    use super::*;

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r61-scope-{tag}-{}", now_ms()));
        let data = base.join("data");
        let home = base.join("home");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&home).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", &home);
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn chain_lines(path: &std::path::Path) -> Vec<String> {
        fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    fn seed_chain() {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
        assert!(audit_warning().is_none());
        assert_eq!(chain_lines(&audit_path()).len(), 3);
        assert!(verify_audit_on_start());
    }

    #[test]
    fn r61_audit_edit_truncate_reorder_insert_are_detected() {
        with_home("edit", |_| {
            seed_chain();
            let path = audit_path();
            let original = fs::read_to_string(&path).unwrap();
            fs::write(&path, original.replace("scope.changed", "scope.forged")).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("edited"));
            apply_local_scope("phone-1", &["screen".to_string()], true).unwrap();
            assert!(audit_warning().unwrap_or_default().contains("edited"));
            assert_eq!(chain_lines(&path).len(), 3, "refused append must not add a line");
        });
        with_home("trunc", |_| {
            seed_chain();
            let path = audit_path();
            let lines = chain_lines(&path);
            fs::write(&path, format!("{}\n", lines[0])).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("shortened") || w.contains("truncated"), "{w}");
        });
        with_home("reorder", |_| {
            seed_chain();
            let path = audit_path();
            let mut lines = chain_lines(&path);
            lines.swap(1, 2);
            fs::write(&path, format!("{}\n", lines.join("\n"))).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("reordered") || w.contains("linked") || w.contains("different"), "{w}");
        });
        with_home("insert", |_| {
            seed_chain();
            let path = audit_path();
            let mut lines = chain_lines(&path);
            let forged = lines[0].clone();
            lines.insert(1, forged);
            fs::write(&path, format!("{}\n", lines.join("\n"))).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("linked") || w.contains("shortened") || w.contains("lines were added") || w.contains("inserted"), "{w}");
        });
    }

    #[test]
    fn r61_audit_copy_foreign_seed_and_rollback_are_detected() {
        with_home("copy", |_| {
            seed_chain();
            let path = audit_path();
            let original = fs::read_to_string(&path).unwrap();
            // Roll back: save old copy, add a line, then restore old file.
            apply_local_scope("phone-1", &["screen".to_string()], true).unwrap();
            assert_eq!(chain_lines(&path).len(), 4);
            fs::write(&path, original).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("rolled back") || w.contains("shortened") || w.contains("removed"), "{w}");
        });
        with_home("foreign", |_| {
            seed_chain();
            let path = audit_path();
            let (seed, _head, _count) = audit_state();
            let foreign_seed = new_audit_seed();
            assert_ne!(seed, foreign_seed);
            let mut prev = foreign_seed.clone();
            let mut text = String::new();
            for i in 0..3 {
                let body = json!({
                    "prev": prev,
                    "ts": now_ms() + i,
                    "event": "scope.changed",
                    "device": "phone-1",
                    "old": [],
                    "new": ["files"],
                    "revision": i + 1,
                    "reason": "foreign chain",
                });
                let seal = sha256_hex(&canonical_json(&body));
                let mut line = body.clone();
                line.as_object_mut().unwrap().insert("hash".to_string(), json!(seal.clone()));
                text.push_str(&format!("{line}\n"));
                prev = seal;
            }
            fs::write(&path, text).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("another device") || w.contains("different device seed"), "{w}");
        });
    }

    #[test]
    fn r61_startup_clean_baseline_does_not_write_state() {
        with_home("baseline", |_| {
            let state = nexus::state_path();
            let before = fs::read(&state).unwrap_or_default();
            assert!(verify_audit_on_start());
            assert!(audit_warning().is_none());
            let after = fs::read(&state).unwrap_or_default();
            assert_eq!(before, after, "startup verify must not create audit state");
        });
    }

    #[test]
    fn r61_nested_duplicate_keys_and_old_pairing_id_rules() {
        with_home("json", |_| {
            assert!(json_has_duplicate_keys(r#"{"a":{"b":1,"b":2}}"#));
            assert!(json_has_duplicate_keys(r#"{"a":[{"b":{"c":1,"c":2}}]}"#));
            assert!(!json_has_duplicate_keys(r#"{"a":[{"b":{"c":1,"d":2}}]}"#));
            init_pairing("phone-1", Some("pid-new"));
            init_pairing("phone-1", Some("pid-new"));
            let new_pid = pairing_id_for("phone-1").unwrap();
            assert_ne!(new_pid, "pid-new");
            let old_replay = json!({
                "subject": "pc-1",
                "pairingId": "pid-new",
                "revision": 3,
                "scopes": ["files"],
            });
            assert!(!accept_scope_frame("pc-1", "phone-1", &old_replay));
            // Two devices claiming one pairing id: only the current owner id wins.
            init_pairing("phone-2", Some(new_pid.as_str()));
            assert_ne!(pairing_id_for("phone-2").unwrap(), new_pid);
        });
    }
}

#[cfg(test)]
mod round62_tests {
    use super::*;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r62-scope-{tag}-{}", now_ms()));
        let data = base.join("data");
        let home = base.join("home");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&home).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", &home);
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(&base)));
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        match result {
            Ok(value) => value,
            Err(payload) => std::panic::resume_unwind(payload),
        }
    }

    fn lines(path: &std::path::Path) -> Vec<String> {
        fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    fn seed_chain() -> (String, String, u64) {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
        assert!(audit_warning().is_none(), "{:?}", audit_warning());
        assert_eq!(lines(&audit_path()).len(), 3);
        assert!(verify_audit_on_start(), "{:?}", audit_warning());
        audit_state()
    }

    fn make_chain(seed: &str, count: usize) -> (Vec<String>, String) {
        let mut prev = seed.to_string();
        let mut out = Vec::new();
        for i in 0..count {
            let body = json!({
                "prev": prev,
                "ts": now_ms() + i as u64,
                "event": "scope.changed",
                "device": "phone-1",
                "old": [],
                "new": ["files"],
                "revision": i as u64,
                "reason": "rewritten",
            });
            let seal = sha256_hex(&canonical_json(&body));
            let mut line = body.clone();
            line.as_object_mut().unwrap().insert("hash".to_string(), json!(seal.clone()));
            out.push(line.to_string());
            prev = seal;
        }
        (out, prev)
    }

    fn child_cmd(test: &str, envs: &[(&str, String)]) -> std::process::Child {
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.arg(test)
            .arg("--exact")
            .arg("--nocapture")
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        for (k, v) in envs {
            cmd.env(k, v);
        }
        cmd.spawn().unwrap()
    }

    fn wait_for_marker(marker: &std::path::Path, child: &mut std::process::Child) {
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(12) {
            if marker.exists() {
                return;
            }
            if let Ok(Some(status)) = child.try_wait() {
                panic!("child exited before marker: {status:?}");
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        let _ = child.kill();
        panic!("child did not reach marker");
    }

    #[test]
    fn r62_child_helper() {
        let Ok(mode) = std::env::var("NEXUS_R62_CHILD_MODE") else {
            return;
        };
        match mode.as_str() {
            "append" => {
                let n = std::env::var("NEXUS_R62_APPEND_COUNT")
                    .ok()
                    .and_then(|v| v.parse::<u64>().ok())
                    .unwrap_or(1);
                for i in 0..n {
                    for attempt in 0..1000 {
                        audit(
                            "scope.changed",
                            "phone-1",
                            &[],
                            &["files".to_string()],
                            i,
                            "concurrent child",
                        );
                        if audit_warning().is_none() {
                            break;
                        }
                        if attempt == 999 {
                            panic!("child could not take audit lock: {:?}", audit_warning());
                        }
                        std::thread::sleep(Duration::from_millis(2));
                    }
                }
            }
            "crash" => {
                audit(
                    "scope.changed",
                    "phone-1",
                    &[],
                    &["files".to_string()],
                    99,
                    "crash between file and mirror",
                );
            }
            _ => {}
        }
    }

    #[test]
    fn r62_rewrite_both_state_and_audit_or_one_side_fails_closed() {
        with_home("rewrite", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let (seed, _head, _count) = seed_chain();
            let original_audit = fs::read_to_string(&path).unwrap();
            let original_mirror = fs::read_to_string(&mirror).unwrap();

            // Rewrite both state and audit with a fresh, internally valid chain,
            // but leave the mirror at the old anchor: the mirror catches it.
            let new_seed = new_audit_seed();
            let (new_lines, new_head) = make_chain(&new_seed, 3);
            fs::write(&path, format!("{}\n", new_lines.join("\n"))).unwrap();
            set_audit_state(&new_seed, &new_head, 3);
            assert!(!verify_audit_on_start());
            assert!(
                audit_warning().unwrap_or_default().contains("disagree"),
                "{:?}",
                audit_warning()
            );
            let before = lines(&path).len();
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 7, "forged");
            assert_eq!(lines(&path).len(), before, "append must be refused");
            assert!(audit_warning().unwrap_or_default().contains("disagree"));

            // Rewrite one side only: audit only.
            fs::write(&path, &original_audit).unwrap();
            fs::write(&mirror, &original_mirror).unwrap();
            set_audit_state(&seed, &new_head, 3);
            let (s2, h2, c2) = audit_state();
            // Make state match the original anchor again before the one-sided tests.
            let orig_mirror_val: Value = serde_json::from_str(&original_mirror).unwrap();
            let orig_head = orig_mirror_val["head"].as_str().unwrap().to_string();
            set_audit_state(
                orig_mirror_val["seed"].as_str().unwrap(),
                &orig_head,
                orig_mirror_val["count"].as_u64().unwrap(),
            );
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            fs::write(&path, original_audit.replace("scope.changed", "scope.forged")).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("edited"));

            // Rewrite one side only: state only.
            fs::write(&path, &original_audit).unwrap();
            set_audit_state(&s2, &h2, c2);
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("disagree"));

            // Rewrite one side only: mirror only.
            set_audit_state(&seed, &orig_head, 3);
            fs::write(&mirror, &original_mirror).unwrap();
            let mut mval: Value = serde_json::from_str(&original_mirror).unwrap();
            mval["head"] = json!("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff");
            fs::write(&mirror, serde_json::to_string(&mval).unwrap()).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("disagree"));
        });
    }

    #[test]
    fn r62_truncated_or_deleted_mirror_and_audit_and_state_fail_closed() {
        with_home("missing", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            seed_chain();
            let audit_orig = fs::read(&path).unwrap();
            let mirror_orig = fs::read(&mirror).unwrap();
            let (seed, head, count) = audit_state();

            fs::write(&mirror, "{").unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("damaged"));

            fs::remove_file(&mirror).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("missing"));
            let before = lines(&path).len();
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 5, "x");
            assert_eq!(lines(&path).len(), before);

            fs::write(&mirror, &mirror_orig).unwrap();
            let _ = fs::set_permissions(&mirror, std::os::unix::fs::PermissionsExt::from_mode(0o600));
            fs::remove_file(&path).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("missing"));

            fs::write(&path, &audit_orig).unwrap();
            let _ = fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o600));
            fs::remove_file(&mirror).unwrap();
            // State deleted/rolled back while audit and mirror remain.
            fs::write(&mirror, &mirror_orig).unwrap();
            let _ = fs::set_permissions(&mirror, std::os::unix::fs::PermissionsExt::from_mode(0o600));
            let _ = nexus::update_state_setting_object("scopeAudit", |map| {
                map.clear();
            });
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("no audit seed") || w.contains("refused"), "{w}");

            // Restore and prove clean.
            set_audit_state(&seed, &head, count);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }

    #[test]
    fn r62_valid_hash_chain_attacks_wrong_seed_count_end_insert_forward() {
        with_home("chain", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            seed_chain();
            let audit_orig = fs::read_to_string(&path).unwrap();
            let mirror_orig = fs::read_to_string(&mirror).unwrap();
            let (seed, head, count) = audit_state();

            // Valid hashes built from a wrong seed. State, mirror and chain all
            // agree with each other, but the seed is not this device's seed.
            let wrong_seed = new_audit_seed();
            let (wrong_lines, _wrong_head) = make_chain(&wrong_seed, 3);
            fs::write(&path, format!("{}\n", wrong_lines.join("\n"))).unwrap();
            set_audit_state(&seed, &head, count);
            fs::write(&mirror, &mirror_orig).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("different device seed"), "{w}");

            // Chain linked to a different first line (starts wrong).
            let wrong_seed2 = new_audit_seed();
            let mut wrong_prev = make_chain(&wrong_seed2, 3).0;
            let body = json!({"prev": wrong_seed2, "ts": 1, "event":"x", "device":"p", "old":[], "new":[], "revision":0, "reason":"x"});
            let seal = sha256_hex(&canonical_json(&body));
            let mut first = body.clone();
            first.as_object_mut().unwrap().insert("hash".to_string(), json!(seal));
            wrong_prev[0] = first.to_string();
            fs::write(&path, format!("{}\n", wrong_prev.join("\n"))).unwrap();
            set_audit_state(&seed, &head, count);
            fs::write(&mirror, &mirror_orig).unwrap();
            assert!(!verify_audit_on_start());
            let w2 = audit_warning().unwrap_or_default();
            assert!(w2.contains("linked") || w2.contains("different device seed"), "{w2}");

            // Head matches but count/length does not: chain of 3, count 2.
            fs::write(&path, &audit_orig).unwrap();
            set_audit_state(&seed, &head, 2);
            fs::write(
                &mirror,
                serde_json::to_string(&json!({"seed":seed,"head":head,"count":2})).unwrap(),
            )
            .unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("lines but"));

            // A valid extra line inserted at the end with the correct prev,
            // without updating state or mirror.
            fs::write(&path, &mirror_orig).unwrap();
            fs::write(&mirror, &mirror_orig).unwrap();
            set_audit_state(&seed, &head, count);
            let mut extra_lines = lines(&path);
            let body = json!({"prev": head, "ts": now_ms(), "event":"scope.changed", "device":"phone-1", "old":[], "new":["chat"], "revision":9, "reason":"tail insert"});
            let seal = sha256_hex(&canonical_json(&body));
            let mut extra = body.clone();
            extra.as_object_mut().unwrap().insert("hash".to_string(), json!(seal));
            extra_lines.push(extra.to_string());
            fs::write(&path, format!("{}\n", extra_lines.join("\n"))).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("lines but"));

            // A rolled-forward file from a later run moved back under an older
            // state and mirror.
            fs::write(&path, &audit_orig).unwrap();
            fs::write(&mirror, &mirror_orig).unwrap();
            assert!(verify_audit_on_start());
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 10, "later run");
            let forward_file = fs::read_to_string(&path).unwrap();
            fs::write(&path, &forward_file).unwrap();
            set_audit_state(&seed, &head, count);
            fs::write(&mirror, &mirror_orig).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("lines but"));
        });
    }

    #[test]
    fn r62_symlink_hardlink_readonly_full_disk_and_crash_window_fail_closed() {
        with_home("files", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            seed_chain();
            let dir = path.parent().unwrap().to_path_buf();
            let orig = fs::read(&path).unwrap();

            // Hard link planted at the audit path.
            let hard = dir.join("audit-hardlink");
            fs::hard_link(&path, &hard).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("hard link"));
            fs::remove_file(&hard).unwrap();
            assert!(verify_audit_on_start());

            // Symlink planted at the audit path.
            let real = dir.join("audit-real");
            fs::rename(&path, &real).unwrap();
            std::os::unix::fs::symlink(&real, &path).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("symbolic link"));
            fs::remove_file(&path).unwrap();
            fs::rename(&real, &path).unwrap();
            assert_eq!(fs::read(&path).unwrap(), orig);
            assert!(verify_audit_on_start());

            // Hard link planted at the mirror.
            let mhard = dir.join("mirror-hardlink");
            fs::hard_link(&mirror, &mhard).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("hard link"));
            fs::remove_file(&mhard).unwrap();
            assert!(verify_audit_on_start());

            // Read-only audit folder: append is refused and nothing changes.
            let before = lines(&path).len();
            let state_before = fs::read(nexus::state_path()).unwrap();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o500)).unwrap();
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 11, "readonly");
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
            assert_eq!(lines(&path).len(), before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            assert!(audit_warning().is_some());

            // Simulated full disk during append: fail closed, unchanged.
            std::env::set_var("NEXUS_R62_FAIL_AUDIT_WRITE", "1");
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 12, "full disk");
            std::env::remove_var("NEXUS_R62_FAIL_AUDIT_WRITE");
            assert_eq!(lines(&path).len(), before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("No space") || w.contains("could not be written"), "{w}");

            // Kill -9 between the audit file write and the mirror update: the
            // lock is released by the kernel, and startup fails closed because
            // the audit file is one line ahead of the state and mirror.
            let marker = dir.join("crash-marker");
            let mut child = child_cmd(
                "scope::round62_tests::r62_child_helper",
                &[
                    ("NEXUS_R62_CHILD_MODE", "crash".to_string()),
                    ("NEXUS_R62_CRASH_AFTER_FILE", marker.to_string_lossy().to_string()),
                ],
            );
            wait_for_marker(&marker, &mut child);
            unsafe {
                libc::kill(child.id() as i32, libc::SIGKILL);
            }
            let status = child.wait().unwrap();
            use std::os::unix::process::ExitStatusExt;
            assert_eq!(status.signal(), Some(9));
            let lock = try_audit_lock().expect("kernel must release the lock after kill -9");
            drop(lock);
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("lines but") || w.contains("disagree"), "{w}");
            assert!(lines(&path).len() > before);
        });
    }

    #[test]
    fn r62_two_processes_cannot_interleave_and_lock_refusal_is_plain() {
        with_home("concurrent", |_| {
            let path = audit_path();
            let (_, _, _) = seed_chain();
            let start = lines(&path).len();
            let mut a = child_cmd(
                "scope::round62_tests::r62_child_helper",
                &[
                    ("NEXUS_R62_CHILD_MODE", "append".to_string()),
                    ("NEXUS_R62_APPEND_COUNT", "15".to_string()),
                ],
            );
            let mut b = child_cmd(
                "scope::round62_tests::r62_child_helper",
                &[
                    ("NEXUS_R62_CHILD_MODE", "append".to_string()),
                    ("NEXUS_R62_APPEND_COUNT", "15".to_string()),
                ],
            );
            assert!(a.wait().unwrap().success(), "first append child failed");
            assert!(b.wait().unwrap().success(), "second append child failed");
            assert_eq!(lines(&path).len(), start + 30);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            let all = lines(&path);
            let mut seen = HashSet::new();
            for line in &all {
                let v: Value = serde_json::from_str(line).unwrap();
                let h = v["hash"].as_str().unwrap().to_string();
                assert!(seen.insert(h), "duplicate hash means interleaving");
            }
            assert_eq!(all.len(), start + 30);

            // While this process holds the lock, append is refused with a
            // clear message and writes no line.
            let lock = try_audit_lock().unwrap();
            let before = lines(&path).len();
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 20, "locked");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("lock") || w.contains("Another Nexus process"), "{w}");
            assert_eq!(lines(&path).len(), before);
            drop(lock);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }
}

#[cfg(test)]
mod round63_tests {
    use super::*;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r63-scope-{tag}-{}", now_ms()));
        fs::create_dir_all(base.join("data")).unwrap();
        fs::create_dir_all(base.join("home")).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", base.join("home"));
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn lines(path: &std::path::Path) -> usize {
        fs::read_to_string(path).unwrap_or_default().lines().count()
    }

    fn seed_chain() -> (String, String, u64) {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        assert!(audit_warning().is_none(), "{:?}", audit_warning());
        audit_state()
    }

    fn fix_lock() {
        let p = audit_lock_path();
        let _ = fs::remove_file(&p);
        let _ = fs::remove_dir_all(&p);
        let mut f = OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open(&p).unwrap();
        use std::io::Write;
        let _ = f.write_all(b"lock\n");
    }

    fn wait_marker(marker: &std::path::Path, child: &mut std::process::Child) {
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(8) {
            if marker.exists() { return; }
            if let Ok(Some(s)) = child.try_wait() { panic!("child exited early: {s:?}"); }
            std::thread::sleep(Duration::from_millis(25));
        }
        let _ = child.kill();
        panic!("child marker timeout");
    }

    #[test]
    fn r63_child_helper() {
        let Ok(mode) = std::env::var("NEXUS_R63_CHILD_MODE") else { return; };
        if mode == "hold" {
            let _lock = try_audit_lock().expect("child hold lock");
            let marker = std::env::var("NEXUS_R63_MARKER").unwrap_or_default();
            let _ = fs::write(&marker, "held");
            loop { std::thread::sleep(Duration::from_millis(50)); }
        }
        if mode == "tryappend" {
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 77, "child second");
            let out = std::env::var("NEXUS_R63_OUT").unwrap_or_default();
            let _ = fs::write(&out, audit_warning().unwrap_or_else(|| "ok".to_string()));
        }
    }

    #[test]
    fn r63_mirror_variants_and_lock_attacks_fail_closed() {
        with_home("mirror", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let lock = audit_lock_path();
            let _ = seed_chain();
            let orig = fs::read(&mirror).unwrap();

            // Loose mode.
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o644)).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("loose"), "{:?}", audit_warning());
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Sparse file.
            fs::remove_file(&mirror).unwrap();
            {
                use std::io::{Seek, SeekFrom, Write};
                let mut f = OpenOptions::new().create(true).write(true).mode(0o600).open(&mirror).unwrap();
                f.write_all(&orig).unwrap();
                f.seek(SeekFrom::Start(4096)).unwrap();
                f.write_all(b" ").unwrap();
                f.set_len(1024 * 1024).unwrap();
            }
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("sparse"), "{:?}", audit_warning());
            fs::remove_file(&mirror).unwrap();

            // FIFO.
            let c = Command::new("mkfifo").arg(&mirror).status().unwrap();
            assert!(c.success());
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("regular"), "{:?}", audit_warning());
            fs::remove_file(&mirror).unwrap();

            // Directory.
            fs::create_dir(&mirror).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("regular"), "{:?}", audit_warning());
            fs::remove_dir(&mirror).unwrap();

            // Truncated to zero.
            fs::write(&mirror, b"").unwrap();
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("damaged"), "{:?}", audit_warning());

            // Valid JSON wrong types.
            fs::write(&mirror, br#"{"seed":1,"head":[],"count":"x"}"#).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("seed"), "{:?}", audit_warning());

            // Duplicate keys.
            fs::write(&mirror, br#"{"seed":"a","seed":"a","head":"b","count":2}"#).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("duplicate"), "{:?}", audit_warning());

            fs::write(&mirror, &orig).unwrap();
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Lock file deleted: refused, no line added.
            let before = lines(&path);
            fs::remove_file(&lock).unwrap();
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 50, "lock deleted");
            assert!(audit_warning().unwrap_or_default().contains("missing"), "{:?}", audit_warning());
            assert_eq!(lines(&path), before);
            assert!(!verify_audit_on_start());

            // Lock replaced by symlink and by directory.
            fix_lock();
            let victim = path.parent().unwrap().join("victim");
            fs::write(&victim, b"keep").unwrap();
            fs::remove_file(&lock).unwrap();
            std::os::unix::fs::symlink(&victim, &lock).unwrap();
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 51, "lock symlink");
            assert!(audit_warning().unwrap_or_default().contains("symbolic link"), "{:?}", audit_warning());
            assert_eq!(lines(&path), before);
            assert_eq!(fs::read(&victim).unwrap(), b"keep");
            fs::remove_file(&lock).unwrap();
            fs::create_dir(&lock).unwrap();
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 52, "lock dir");
            assert!(audit_warning().unwrap_or_default().contains("not a regular file")
                || audit_warning().unwrap_or_default().contains("could not be opened"), "{:?}", audit_warning());
            assert_eq!(lines(&path), before);
            fs::remove_dir(&lock).unwrap();
            fix_lock();

            // Lock held by a process that never finishes: plain refusal, no line.
            let marker = path.parent().unwrap().join("held");
            let mut holder = Command::new(std::env::current_exe().unwrap())
                .arg("scope::round63_tests::r63_child_helper")
                .arg("--exact").arg("--nocapture")
                .env("NEXUS_R63_CHILD_MODE", "hold")
                .env("NEXUS_R63_MARKER", marker.to_string_lossy().to_string())
                .stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
            wait_marker(&marker, &mut holder);
            // A second process does not wait forever: it exits and reports refusal.
            let out = path.parent().unwrap().join("second-out");
            let mut second = Command::new(std::env::current_exe().unwrap())
                .arg("scope::round63_tests::r63_child_helper")
                .arg("--exact").arg("--nocapture")
                .env("NEXUS_R63_CHILD_MODE", "tryappend")
                .env("NEXUS_R63_OUT", out.to_string_lossy().to_string())
                .stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
            let st = second.wait().unwrap();
            assert!(st.success());
            let msg = fs::read_to_string(&out).unwrap_or_default();
            assert!(msg.contains("Another Nexus process"), "{msg}");
            assert_eq!(lines(&path), before);
            // Kill the holder: the kernel releases the lock, append works again.
            unsafe { libc::kill(holder.id() as i32, libc::SIGKILL); }
            let _ = holder.wait();
            // Same process taking the lock twice is refused too.
            let lock_guard = try_audit_lock().unwrap();
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 53, "twice");
            assert!(audit_warning().unwrap_or_default().contains("Another Nexus process"), "{:?}", audit_warning());
            assert_eq!(lines(&path), before);
            drop(lock_guard);
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 54, "after kill");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert_eq!(lines(&path), before + 1);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }

    #[test]
    fn r63_full_disk_at_mirror_and_state_and_consistent_rewrite_limit() {
        // Full disk during mirror write: line lands, mirror/state old -> later
        // start refuses; no false valid chain.
        with_home("mirrorfail", |_| {
            let path = audit_path();
            let _ = seed_chain();
            let before = lines(&path);
            let mirror_before = fs::read(audit_mirror_path()).unwrap();
            let state_before = fs::read(nexus::state_path()).unwrap();
            std::env::set_var("NEXUS_R63_FAIL_MIRROR_WRITE", "1");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 60, "mirror full");
            std::env::remove_var("NEXUS_R63_FAIL_MIRROR_WRITE");
            assert!(audit_warning().unwrap_or_default().contains("No space") , "{:?}", audit_warning());
            assert_eq!(lines(&path), before + 1);
            assert_eq!(fs::read(audit_mirror_path()).unwrap(), mirror_before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            assert!(!verify_audit_on_start());
            // Read-only folder that becomes writable mid-run.
            let dir = path.parent().unwrap().to_path_buf();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o500)).unwrap();
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 61, "ro");
            assert!(audit_warning().unwrap_or_default().contains("read-only"), "{:?}", audit_warning());
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        });
        // Full disk during state write after mirror update: mismatch, refused.
        with_home("statefail", |_| {
            let _ = seed_chain();
            let before_state = fs::read(nexus::state_path()).unwrap();
            std::env::set_var("NEXUS_R63_FAIL_STATE_WRITE", "1");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 62, "state full");
            std::env::remove_var("NEXUS_R63_FAIL_STATE_WRITE");
            assert!(audit_warning().unwrap_or_default().contains("state.json"), "{:?}", audit_warning());
            assert_eq!(fs::read(nexus::state_path()).unwrap(), before_state);
            assert!(!verify_audit_on_start());
        });
        // All three rewritten consistently with a fresh seed is accepted; this
        // is the documented limit of a same-disk anchor.
        with_home("allthree", |_| {
            let _ = seed_chain();
            let new_seed = new_audit_seed();
            let path = audit_path();
            // Build 1 valid line under the new seed.
            let body = json!({"prev":new_seed,"ts":now_ms(),"event":"scope.changed","device":"phone-1","old":[],"new":[],"revision":1,"reason":"rewrite"});
            let seal = sha256_hex(&canonical_json(&body));
            let mut line = body.clone();
            line.as_object_mut().unwrap().insert("hash".to_string(), json!(seal));
            fs::write(&path, format!("{line}\n")).unwrap();
            set_audit_state(&new_seed, &seal, 1);
            fs::write(audit_mirror_path(), serde_json::to_string(&json!({"seed":new_seed,"head":seal,"count":1})).unwrap()).unwrap();
            fs::set_permissions(audit_mirror_path(), fs::Permissions::from_mode(0o600)).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }
}

#[cfg(test)]
mod round64_tests {
    use super::*;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r64-scope-{tag}-{}", now_ms()));
        let home = base.join("home");
        fs::create_dir_all(base.join("data")).unwrap();
        fs::create_dir_all(&home).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", &home);
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn lines(path: &std::path::Path) -> usize {
        fs::read_to_string(path).unwrap_or_default().lines().count()
    }

    fn seed_chain() -> (String, String, u64) {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        assert!(audit_warning().is_none(), "{:?}", audit_warning());
        audit_state()
    }

    fn fix_lock() {
        let p = audit_lock_path();
        let _ = fs::remove_file(&p);
        let _ = fs::remove_dir_all(&p);
        let mut f = OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open(&p).unwrap();
        use std::io::Write;
        let _ = f.write_all(b"lock\n");
    }

    #[test]
    fn r64_lock_deleted_swapped_and_deleted_after_write_fail_closed() {
        with_home("lock", |_| {
            let path = audit_path();
            let _ = seed_chain();
            let before = lines(&path);

            std::env::set_var("NEXUS_R64_LOCK_DELETE_AFTER_OPEN", "1");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 1, "lock deleted");
            std::env::remove_var("NEXUS_R64_LOCK_DELETE_AFTER_OPEN");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("missing") || w.contains("deleted"), "{w}");
            assert_eq!(lines(&path), before);
            fix_lock();

            std::env::set_var("NEXUS_R64_LOCK_SWAP_AFTER_OPEN", "1");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 2, "lock swapped");
            std::env::remove_var("NEXUS_R64_LOCK_SWAP_AFTER_OPEN");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("replaced"), "{w}");
            assert_eq!(lines(&path), before);
            fix_lock();

            // Lock deleted after the audit line was written, before the mirror:
            // the post-write identity check blocks the anchor update, so a
            // later startup refuses the one-line-ahead log.
            std::env::set_var("NEXUS_R64_LOCK_DELETE_AFTER_AUDIT_WRITE", "1");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 3, "lock deleted after write");
            std::env::remove_var("NEXUS_R64_LOCK_DELETE_AFTER_AUDIT_WRITE");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("missing") || w.contains("deleted"), "{w}");
            assert_eq!(lines(&path), before + 1);
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("missing") || audit_warning().unwrap_or_default().contains("deleted"));
            fix_lock();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("lines but") || w.contains("disagree"), "{w}");
            assert_eq!(lines(&path), before + 1);

            // Repair: drop the unsealed trailing line and restore the lock.
            let text = fs::read_to_string(&path).unwrap();
            let kept: Vec<&str> = text.lines().collect();
            fs::write(&path, format!("{}\n", kept[..before].join("\n"))).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            fix_lock();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 4, "after repair");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert_eq!(lines(&path), before + 1);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }

    #[test]
    fn r64_startup_repaired_mirror_and_kill9_between_audit_and_mirror() {
        with_home("repair", |dir| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let (seed, head, count) = seed_chain();
            let before = lines(&path);

            // Tampered mirror refuses startup; repairing it from state+audit
            // lets startup pass again with no line lost or duplicated.
            fs::write(&mirror, serde_json::to_string(&json!({"seed": seed, "head": "0".repeat(64), "count": count})).unwrap()).unwrap();
            fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("disagree"));
            assert_eq!(lines(&path), before);
            write_audit_mirror(&seed, &head, count).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 9, "after mirror repair");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert_eq!(lines(&path), before + 1);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Kill -9 between audit file write and mirror update.
            let marker = dir.join("r64-kill-marker");
            let mut child = Command::new(std::env::current_exe().unwrap())
                .arg("scope::round62_tests::r62_child_helper")
                .arg("--exact").arg("--nocapture")
                .env("NEXUS_R62_CHILD_MODE", "crash")
                .env("NEXUS_R62_CRASH_AFTER_FILE", marker.to_string_lossy().to_string())
                .stdout(Stdio::null()).stderr(Stdio::null())
                .spawn().unwrap();
            let start = Instant::now();
            while start.elapsed() < Duration::from_secs(8) {
                if marker.exists() { break; }
                if let Ok(Some(s)) = child.try_wait() { panic!("child exited early: {s:?}"); }
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(marker.exists(), "child crash marker missing");
            unsafe { libc::kill(child.id() as i32, libc::SIGKILL); }
            let status = child.wait().unwrap();
            use std::os::unix::process::ExitStatusExt;
            assert_eq!(status.signal(), Some(9));
            let before_crash_repaired = before + 1;
            assert_eq!(lines(&path), before_crash_repaired + 1);
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("lines but") || audit_warning().unwrap_or_default().contains("disagree"));
            // Repair: remove the unsealed trailing line and make the mirror
            // agree with the state anchor (anchor was not advanced by crash).
            let (s2, h2, c2) = audit_state();
            let text = fs::read_to_string(&path).unwrap();
            let kept: Vec<&str> = text.lines().collect();
            fs::write(&path, format!("{}\n", kept[..before_crash_repaired].join("\n"))).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            write_audit_mirror(&s2, &h2, c2).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 10, "after crash repair");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }

    #[test]
    fn r64_two_processes_and_parent_append_together_keep_one_chain() {
        with_home("both", |_| {
            let path = audit_path();
            let _ = seed_chain();
            let before = lines(&path);
            let spawn_child = |n: &str| Command::new(std::env::current_exe().unwrap())
                .arg("scope::round62_tests::r62_child_helper")
                .arg("--exact").arg("--nocapture")
                .env("NEXUS_R62_CHILD_MODE", "append")
                .env("NEXUS_R62_APPEND_COUNT", "5")
                .stdout(Stdio::null()).stderr(Stdio::null())
                .spawn().unwrap();
            let mut c1 = spawn_child("5");
            let mut c2 = spawn_child("5");
            for i in 0..5 {
                let mut done = false;
                for _ in 0..1000 {
                    audit("scope.changed", "phone-1", &[], &["chat".to_string()], 20 + i, "parent append");
                    if audit_warning().is_none() { done = true; break; }
                    std::thread::sleep(Duration::from_millis(2));
                }
                assert!(done, "parent could not append: {:?}", audit_warning());
            }
            assert!(c1.wait().unwrap().success());
            assert!(c2.wait().unwrap().success());
            assert_eq!(lines(&path), before + 15);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }
}


#[cfg(test)]
mod round65_tests {
    use super::*;
    use std::process::{Command, Stdio};

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r65-scope-{tag}-{}", now_ms()));
        fs::create_dir_all(base.join("data")).unwrap();
        fs::create_dir_all(base.join("home")).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", base.join("home"));
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn lines(path: &std::path::Path) -> Vec<String> {
        fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    fn seed_chain() -> (String, String, u64) {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
        assert!(audit_warning().is_none(), "{:?}", audit_warning());
        assert!(verify_audit_on_start(), "{:?}", audit_warning());
        audit_state()
    }

    fn fix_lock() {
        let p = audit_lock_path();
        let _ = fs::remove_file(&p);
        let _ = fs::remove_dir_all(&p);
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(0o600)
            .open(&p)
            .unwrap();
        let _ = f.write_all(b"lock\n");
        let _ = f.set_permissions(fs::Permissions::from_mode(0o600));
    }

    #[test]
    fn r65_lock_variants_full_disk_claim_and_folder_replaced_fail_closed() {
        with_home("lockvariants", |_| {
            let _ = seed_chain();
            let path = audit_path();
            let lock = audit_lock_path();
            let before = lines(&path).len();
            let state_before = fs::read(nexus::state_path()).unwrap();

            // Wrong mode on lock: refused, no line.
            fs::set_permissions(&lock, fs::Permissions::from_mode(0o644)).unwrap();
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 70, "loose lock");
            assert!(audit_warning().unwrap_or_default().contains("loose"), "{:?}", audit_warning());
            assert_eq!(lines(&path).len(), before);
            fs::set_permissions(&lock, fs::Permissions::from_mode(0o600)).unwrap();

            // Hard link and FIFO lock files.
            let victim = path.parent().unwrap().join("lock-victim");
            fs::write(&victim, b"keep").unwrap();
            let _ = fs::set_permissions(&victim, fs::Permissions::from_mode(0o600));
            fs::remove_file(&lock).unwrap();
            fs::hard_link(&victim, &lock).unwrap();
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 71, "hard lock");
            assert!(audit_warning().unwrap_or_default().contains("hard link"), "{:?}", audit_warning());
            assert_eq!(fs::read(&victim).unwrap(), b"keep");
            assert_eq!(lines(&path).len(), before);
            fs::remove_file(&lock).unwrap();
            fs::remove_file(&victim).unwrap();

            let status = Command::new("mkfifo").arg(&lock).status().unwrap();
            assert!(status.success());
            let start = std::time::Instant::now();
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 72, "fifo lock");
            assert!(start.elapsed() < std::time::Duration::from_secs(2));
            assert!(audit_warning().unwrap_or_default().contains("regular"), "{:?}", audit_warning());
            assert_eq!(lines(&path).len(), before);
            fs::remove_file(&lock).unwrap();
            fix_lock();

            // Simulated full disk while claiming the lock.
            std::env::set_var("NEXUS_R65_FAIL_LOCK_CLAIM", "1");
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 73, "disk full lock");
            std::env::remove_var("NEXUS_R65_FAIL_LOCK_CLAIM");
            assert!(
                audit_warning().unwrap_or_default().contains("No space")
                    || audit_warning().unwrap_or_default().contains("could not"),
                "{:?}",
                audit_warning()
            );
            assert_eq!(lines(&path).len(), before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Clean append works again.
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 74, "clean");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Folder renamed while the lock is held: still_current refuses.
            let guard = try_audit_lock().unwrap();
            let dir = path.parent().unwrap().to_path_buf();
            let moved = dir.with_file_name("moved-nexus");
            fs::rename(&dir, &moved).unwrap();
            let err = guard.still_current().unwrap_err();
            assert!(err.contains("folder"), "{err}");
            fs::rename(&moved, &dir).unwrap();
            drop(guard);
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
        });
    }

    #[test]
    fn r65_races_between_audit_mirror_and_state_fail_closed() {
        for mode in ["audit", "state", "mirror"] {
            let tag = format!("after-{mode}");
            with_home(&tag, |_| {
                let path = audit_path();
                let mirror = audit_mirror_path();
                let _ = seed_chain();
                let before_lines = lines(&path).len();
                let old_state = fs::read(nexus::state_path()).unwrap();
                let old_mirror = fs::read(&mirror).unwrap();
                std::env::set_var("NEXUS_R65_RACE_AFTER_AUDIT", mode);
                audit("scope.changed", "phone-1", &[], &["screen".to_string()], 80, "race after");
                std::env::remove_var("NEXUS_R65_RACE_AFTER_AUDIT");
                let w = audit_warning().unwrap_or_default();
                assert!(
                    w.contains("changed") || w.contains("lines but") || w.contains("anchor"),
                    "{mode}: {w}"
                );
                if mode != "mirror" {
                    assert_eq!(fs::read(&mirror).unwrap(), old_mirror, "{mode}: mirror must not advance");
                } else {
                    assert_ne!(fs::read(&mirror).unwrap(), old_mirror);
                }
                if mode == "state" {
                    assert_ne!(fs::read(nexus::state_path()).unwrap(), old_state);
                    assert_eq!(lines(&path).len(), before_lines + 1);
                } else if mode == "mirror" {
                    assert_eq!(fs::read(nexus::state_path()).unwrap(), old_state);
                    assert_eq!(lines(&path).len(), before_lines + 1);
                } else {
                    assert_eq!(fs::read(nexus::state_path()).unwrap(), old_state);
                    assert_eq!(lines(&path).len(), before_lines + 2);
                }
                assert!(!verify_audit_on_start());
                let refuse_lines = lines(&path).len();
                audit("scope.changed", "phone-1", &[], &["chat".to_string()], 81, "after race");
                assert_eq!(lines(&path).len(), refuse_lines, "{mode}: append must be refused");
            });
        }
        for mode in ["state", "mirror", "audit"] {
            let tag = format!("before-state-{mode}");
            with_home(&tag, |_| {
                let path = audit_path();
                let mirror = audit_mirror_path();
                let _ = seed_chain();
                let before_lines = lines(&path).len();
                let old_state = fs::read(nexus::state_path()).unwrap();
                std::env::set_var("NEXUS_R65_RACE_BEFORE_STATE", mode);
                audit("scope.changed", "phone-1", &[], &["screen".to_string()], 82, "race before state");
                std::env::remove_var("NEXUS_R65_RACE_BEFORE_STATE");
                let w = audit_warning().unwrap_or_default();
                assert!(
                    w.contains("changed") || w.contains("lines but") || w.contains("not valid JSON") || w.contains("anchor"),
                    "{mode}: {w}"
                );
                if mode != "state" {
                    assert_eq!(fs::read(nexus::state_path()).unwrap(), old_state, "{mode}: state must not advance");
                }
                assert_eq!(
                    lines(&path).len(),
                    if mode == "audit" { before_lines + 2 } else { before_lines + 1 }
                );
                assert!(!verify_audit_on_start());
                let refuse_lines = lines(&path).len();
                audit("scope.changed", "phone-1", &[], &["chat".to_string()], 83, "after state race");
                assert_eq!(lines(&path).len(), refuse_lines, "{mode}: append must be refused");
            });
        }
        with_home("delete-before-state", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let _ = seed_chain();
            let before_lines = lines(&path).len();
            let old_state = fs::read(nexus::state_path()).unwrap();
            let old_lock_meta = fs::metadata(audit_lock_path()).unwrap();
            let old_mirror = fs::read(&mirror).unwrap();
            std::env::set_var("NEXUS_R65_LOCK_DELETE_BEFORE_STATE", "1");
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 84, "delete before state");
            std::env::remove_var("NEXUS_R65_LOCK_DELETE_BEFORE_STATE");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("lock"), "{w}");
            assert_eq!(lines(&path).len(), before_lines + 1);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), old_state);
            assert_ne!(fs::read(&mirror).unwrap(), old_mirror);
            assert!(!old_lock_meta.file_type().is_symlink());
            assert!(!audit_lock_path().exists());
            assert!(!verify_audit_on_start());
            fix_lock();
        });
    }

    #[test]
    fn r65_state_and_mirror_repaired_differently_and_one_side_ahead_fail_closed() {
        with_home("repair", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let (seed, head, count) = seed_chain();
            let audit_orig = fs::read(&path).unwrap();
            let mirror_orig = fs::read(&mirror).unwrap();
            let state_orig = fs::read(nexus::state_path()).unwrap();

            // State and mirror repaired to different values.
            set_audit_state(&seed, "1111111111111111111111111111111111111111111111111111111111111111", count + 1);
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("disagree"), "{:?}", audit_warning());
            fs::write(nexus::state_path(), &state_orig).unwrap();
            let _ = fs::set_permissions(nexus::state_path(), fs::Permissions::from_mode(0o600));

            fs::write(
                &mirror,
                serde_json::to_string(&json!({"seed":seed,"head":"2222222222222222222222222222222222222222222222222222222222222222","count":count+1})).unwrap(),
            )
            .unwrap();
            let _ = fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600));
            assert!(!verify_audit_on_start());
            assert!(audit_warning().unwrap_or_default().contains("disagree"), "{:?}", audit_warning());
            fs::write(&mirror, &mirror_orig).unwrap();
            let _ = fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600));
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // Audit one line ahead of mirror/state: add a real line, then roll
            // state and mirror back to the old anchor.
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 90, "ahead");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            assert_eq!(lines(&path).len(), count as usize + 1);
            fs::write(nexus::state_path(), &state_orig).unwrap();
            let _ = fs::set_permissions(nexus::state_path(), fs::Permissions::from_mode(0o600));
            fs::write(&mirror, &mirror_orig).unwrap();
            let _ = fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600));
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("lines but") || w.contains("disagree") || w.contains("does not end"), "{w}");

            // Repair all three to the old anchor, then make mirror/state one
            // line ahead of the audit file.
            fs::write(&path, &audit_orig).unwrap();
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
            set_audit_state(&seed, &head, count);
            fs::write(&mirror, &mirror_orig).unwrap();
            let _ = fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600));
            assert!(verify_audit_on_start(), "{:?}", audit_warning());
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 91, "mirror ahead");
            assert!(audit_warning().is_none(), "{:?}", audit_warning());
            let (s2, h2, c2) = audit_state();
            fs::write(&path, &audit_orig).unwrap();
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
            assert!(!verify_audit_on_start());
            let w2 = audit_warning().unwrap_or_default();
            assert!(
                w2.contains("lines but")
                    || w2.contains("does not end")
                    || w2.contains("missing")
                    || w2.contains("disagree"),
                "{w2}"
            );
            let _ = (s2, h2, c2, audit_orig);
        });
    }

    #[test]
    fn r65_journal_child() {
        if std::env::var("NEXUS_R65_VERIFY_MODE").ok().as_deref() != Some("corrupt") {
            return;
        }
        for _ in 0..50 {
            let _ = verify_audit_on_start();
        }
    }

    #[test]
    fn r65_journal_line_sanitized_bounded_and_not_flooded() {
        let dirty = format!(
            "bad\nline /home/secret/outside-secret TOPSECRET\r\t{}",
            "x".repeat(500)
        );
        let safe = journal_safe_reason(&dirty);
        assert!(!safe.contains('\n') && !safe.contains('\r') && !safe.contains('\t'));
        assert!(safe.chars().count() <= 240, "{}", safe.chars().count());
        assert!(!safe.contains("/home"), "{safe}");
        assert!(!safe.contains("outside-secret"), "{safe}");
        assert!(safe.contains("[path]"), "{safe}");

        with_home("journal", |base| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let _ = seed_chain();
            let outside = base.join("outside-secret");
            fs::write(&outside, b"TOPSECRET_CONTENT").unwrap();
            fs::remove_file(&mirror).unwrap();
            std::os::unix::fs::symlink(&outside, &mirror).unwrap();
            let out = Command::new(std::env::current_exe().unwrap())
                .arg("scope::round65_tests::r65_journal_child")
                .arg("--exact")
                .arg("--nocapture")
                .env("NEXUS_R65_VERIFY_MODE", "corrupt")
                .output()
                .unwrap();
            let stderr = String::from_utf8_lossy(&out.stderr);
            let journal_lines: Vec<&str> = stderr
                .lines()
                .filter(|l| l.trim_start().starts_with("NEXUS audit: startup verification failed:"))
                .collect();
            assert!(!journal_lines.is_empty(), "no journal line in stderr: {stderr}");
            assert_eq!(journal_lines.len(), 1, "repeated same failure must not flood: {stderr}");
            for l in journal_lines {
                assert!(l.len() <= 300, "journal line too long: {}", l.len());
                assert!(!l.contains("TOPSECRET_CONTENT"), "leaked file contents: {l}");
                assert!(!l.contains("outside-secret"), "leaked path: {l}");
                assert!(!l.contains(base.to_string_lossy().as_ref()), "leaked temp path: {l}");
            }
            let _ = lines(&path);
        });
    }
}

#[cfg(test)]
mod round66_tests {
    use super::*;
    use std::process::Command;

    fn with_home<T>(tag: &str, f: impl FnOnce(&PathBuf) -> T) -> T {
        let _guard = TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let prev_home = std::env::var_os("HOME");
        let prev_xdg_data = std::env::var_os("XDG_DATA_HOME");
        let base = std::env::temp_dir().join(format!("nexus-r66-scope-{tag}-{}", now_ms()));
        fs::create_dir_all(base.join("data")).unwrap();
        fs::create_dir_all(base.join("home")).unwrap();
        std::env::remove_var("XDG_DATA_HOME");
        std::env::set_var("HOME", base.join("home"));
        let result = f(&base);
        if let Some(v) = prev_home { std::env::set_var("HOME", v); } else { std::env::remove_var("HOME"); }
        if let Some(v) = prev_xdg_data { std::env::set_var("XDG_DATA_HOME", v); } else { std::env::remove_var("XDG_DATA_HOME"); }
        let _ = fs::remove_dir_all(&base);
        result
    }

    fn seed_chain() -> (String, String, u64) {
        init_pairing("phone-1", Some("pid-1"));
        apply_local_scope("phone-1", &["chat".to_string()], true).unwrap();
        apply_local_scope("phone-1", &["files".to_string()], true).unwrap();
        audit_state()
    }

    #[test]
    fn r66_journal_child() {
        if std::env::var("NEXUS_R66_JOURNAL_LOOP").ok().as_deref() != Some("1") {
            return;
        }
        for i in 0..120 {
            let msg = format!(
                "r66 distinct {i} \u{202e}\u{2028}\u{200b} /home/secret/outside-{i} {}",
                "x".repeat(400)
            );
            log_startup_failure(&msg);
        }
    }

    #[test]
    fn r66_journal_sanitising_unicode_long_and_message_cap() {
        let dirty = format!(
            "bad\nline \u{202e}evil \u{2028}sep \u{200b}zero /home/secret/outside-secret TOPSECRET\r\t{}",
            "x".repeat(5000)
        );
        let safe = journal_safe_reason(&dirty);
        assert!(safe.is_ascii(), "journal must be ASCII-only: {safe:?}");
        assert!(safe.len() <= 240, "journal line too long: {}", safe.len());
        assert!(!safe.contains('\n') && !safe.contains('\r') && !safe.contains('\t'));
        assert!(!safe.contains('\u{202e}') && !safe.contains('\u{2028}') && !safe.contains('\u{200b}'));
        assert!(!safe.contains("/home"), "{safe}");
        assert!(!safe.contains("outside-secret"), "{safe}");
        assert!(safe.contains("[path]"), "{safe}");

        let out = Command::new(std::env::current_exe().unwrap())
            .arg("scope::round66_tests::r66_journal_child")
            .arg("--exact")
            .arg("--nocapture")
            .env("NEXUS_R66_JOURNAL_LOOP", "1")
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        let journal_lines: Vec<&str> = stderr
            .lines()
            .filter(|l| l.trim_start().starts_with("NEXUS audit: startup verification failed:"))
            .collect();
        assert_eq!(journal_lines.len(), 32, "distinct message cap must bind: {stderr}");
        let mut distinct = std::collections::HashSet::new();
        for l in journal_lines {
            assert!(l.is_ascii(), "non-ASCII journal line: {l:?}");
            assert!(l.len() <= 300, "journal line too long: {}", l.len());
            assert!(!l.contains('\u{202e}') && !l.contains('\u{2028}'));
            assert!(!l.contains("outside-"), "{l}");
            distinct.insert(l.to_string());
        }
        assert_eq!(distinct.len(), 32);
    }

    #[test]
    fn r66_audit_chain_rejects_bad_lines_duplicates_empty_and_size() {
        with_home("badlines", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let (seed, head, count) = seed_chain();
            let audit_orig = fs::read(&path).unwrap();
            let mirror_orig = fs::read(&mirror).unwrap();
            let state_orig = fs::read(nexus::state_path()).unwrap();
            let text = String::from_utf8(audit_orig.clone()).unwrap();
            let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
            if lines.last() == Some(&String::new()) { lines.pop(); }
            let count_lines = lines.len();

            let restore = || {
                fs::write(&path, &audit_orig).unwrap();
                let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
                fs::write(&mirror, &mirror_orig).unwrap();
                let _ = fs::set_permissions(&mirror, fs::Permissions::from_mode(0o600));
                fs::write(nexus::state_path(), &state_orig).unwrap();
                let _ = fs::set_permissions(nexus::state_path(), fs::Permissions::from_mode(0o600));
                assert!(verify_audit_on_start(), "{:?}", audit_warning());
            };
            let reject = |name: &str, bytes: Vec<u8>, needles: &[&str]| {
                fs::write(&path, &bytes).unwrap();
                let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
                assert!(!verify_audit_on_start(), "{name}: must be refused");
                let w = audit_warning().unwrap_or_default();
                assert!(needles.iter().any(|n| w.contains(n)), "{name}: warning was {w:?}");
                let before = fs::read(&path).unwrap();
                audit("scope.changed", "phone-1", &[], &["screen".to_string()], 99, name);
                assert!(audit_warning().is_some(), "{name}: append must stay blocked");
                assert_eq!(fs::read(&path).unwrap(), before, "{name}: append changed the audit file");
            };

            reject("newline", format!("{}\n", text.trim_end().replace('{', "{\n")).into_bytes(),
                &["lines", "not valid JSON", "damaged"]);
            restore();
            reject("nul", text.replacen('{', "{\u{0}", 1).into_bytes(),
                &["control", "not valid JSON", "damaged"]);
            restore();
            reject("control", text.replacen('{', "{\u{7}", 1).into_bytes(),
                &["control", "not valid JSON", "damaged"]);
            restore();
            let mut bad_utf8 = audit_orig.clone();
            bad_utf8.insert(0, 0xFF);
            reject("broken_utf8", bad_utf8, &["UTF-8"]);
            restore();
            let mut l4 = lines.clone();
            l4[0] = "x".repeat(4096);
            reject("4k", format!("{}\n", l4.join("\n")).into_bytes(),
                &["not valid JSON", "damaged", "lines"]);
            restore();
            let mut l1m = lines.clone();
            l1m[0] = "x".repeat(1024 * 1024);
            reject("1m", format!("{}\n", l1m.join("\n")).into_bytes(), &["too long"]);
            restore();
            let mut le = lines.clone();
            le[0] = String::new();
            reject("empty_line", format!("{}\n", le.join("\n")).into_bytes(),
                &["empty", "lines", "damaged"]);
            restore();
            let mut ldprev = lines.clone();
            ldprev[0] = lines[0].replacen("\"prev\":", "\"prev\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"prev\":", 1);
            reject("duplicate_prev", format!("{}\n", ldprev.join("\n")).into_bytes(), &["duplicate"]);
            restore();
            let mut ldhash = lines.clone();
            ldhash[0] = lines[0].replacen("\"hash\":", "\"hash\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"hash\":", 1);
            reject("duplicate_hash", format!("{}\n", ldhash.join("\n")).into_bytes(), &["duplicate"]);
            restore();
            let truncated = &text[..text.len().saturating_sub(5)];
            reject("truncated_last", truncated.as_bytes().to_vec(),
                &["not valid JSON", "edited", "damaged", "lines"]);
            restore();
            assert_eq!(count_lines as u64, count);
            let _ = (seed, head);
        });
    }

    #[test]
    fn r66_audit_file_mode_static_and_mid_append_rejected() {
        with_home("modes", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let _ = seed_chain();
            let lines_before = fs::read_to_string(&path).unwrap().lines().count();
            let mirror_before = fs::read(&mirror).unwrap();
            let state_before = fs::read(nexus::state_path()).unwrap();

            // Static 0644 must be refused and left unchanged.
            fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
            assert!(!verify_audit_on_start());
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("loose") || w.contains("private") || w.contains("wrong permissions"), "{w}");
            audit("scope.changed", "phone-1", &[], &["screen".to_string()], 80, "static loose");
            assert!(audit_warning().unwrap_or_default().contains("loose")
                || audit_warning().unwrap_or_default().contains("private")
                || audit_warning().unwrap_or_default().contains("wrong permissions"),
                "{:?}", audit_warning());
            assert_eq!(fs::read_to_string(&path).unwrap().lines().count(), lines_before);
            assert_eq!(fs::read(&mirror).unwrap(), mirror_before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(verify_audit_on_start(), "{:?}", audit_warning());

            // 0600 -> 0400 mid-append.
            std::env::set_var("NEXUS_R66_AFTER_APPEND_CHMOD", "400");
            audit("scope.changed", "phone-1", &[], &["chat".to_string()], 81, "mid 400");
            std::env::remove_var("NEXUS_R66_AFTER_APPEND_CHMOD");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("loose") || w.contains("wrong permissions") || w.contains("private"), "{w}");
            assert!(w.contains("anchor was not updated") || w.contains("blocked"), "{w}");
            assert_eq!(fs::read_to_string(&path).unwrap().lines().count(), lines_before + 1);
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o400);
            assert_eq!(fs::read(&mirror).unwrap(), mirror_before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(!verify_audit_on_start(), "line written without anchor must stay blocked");
        });

        with_home("mode644", |_| {
            let path = audit_path();
            let mirror = audit_mirror_path();
            let _ = seed_chain();
            let lines_before = fs::read_to_string(&path).unwrap().lines().count();
            let mirror_before = fs::read(&mirror).unwrap();
            let state_before = fs::read(nexus::state_path()).unwrap();
            std::env::set_var("NEXUS_R66_AFTER_APPEND_CHMOD", "644");
            audit("scope.changed", "phone-1", &[], &["files".to_string()], 82, "mid 644");
            std::env::remove_var("NEXUS_R66_AFTER_APPEND_CHMOD");
            let w = audit_warning().unwrap_or_default();
            assert!(w.contains("loose") || w.contains("wrong permissions") || w.contains("private"), "{w}");
            assert!(w.contains("anchor was not updated") || w.contains("blocked"), "{w}");
            assert_eq!(fs::read_to_string(&path).unwrap().lines().count(), lines_before + 1);
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o644);
            assert_eq!(fs::read(&mirror).unwrap(), mirror_before);
            assert_eq!(fs::read(nexus::state_path()).unwrap(), state_before);
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            assert!(!verify_audit_on_start());
        });
    }
}
