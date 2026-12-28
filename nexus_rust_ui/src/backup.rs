//! Hardened PC backup and restore.
//!
//! A backup is a directory with `manifest.json` and a `files/` tree. Restore
//! checks every file (regular, one link, not sparse, owner, mode 0600, size and
//! sha256), refuses a newer version or schema, refuses missing/extra/duplicate
//! entries, and stages the result beside the live folder before swapping. Any
//! refusal leaves the live install untouched and usable.

use std::collections::HashSet;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};

pub const BACKUP_FORMAT: &str = "nexus-pc-backup";
pub const BACKUP_SCHEMA: u64 = 1;
const MAX_BACKUP_FILES: usize = 4096;
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
const MAX_TOTAL_BYTES: u64 = 16 * 1024 * 1024 * 1024;

type Hook<'a> = Option<&'a dyn Fn(&str, &Path)>;
fn call_hook(hook: Hook<'_>, event: &str, path: &Path) {
    if let Some(h) = hook {
        h(event, path);
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BackupFile {
    pub path: String,
    pub bytes: u64,
    pub sha256: String,
    pub mode: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BackupManifest {
    pub format: String,
    pub schema: u64,
    pub app_version: String,
    pub files: Vec<BackupFile>,
}

fn sha256_reader(mut file: File) -> Result<String, String> {
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).map_err(|_| "file cannot be read".to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

#[cfg(unix)]
fn sha256_path(path: &Path) -> Result<String, String> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .map_err(|_| "file cannot be read".to_string())?;
    sha256_reader(file)
}

#[cfg(not(unix))]
fn sha256_path(path: &Path) -> Result<String, String> {
    let file = File::open(path).map_err(|_| "file cannot be read".to_string())?;
    sha256_reader(file)
}

#[cfg(unix)]
fn euid() -> u32 {
    unsafe { libc::geteuid() }
}

#[cfg(not(unix))]
fn euid() -> u32 {
    0
}

#[cfg(unix)]
#[derive(Clone, Debug, PartialEq, Eq)]
struct MetaStamp {
    dev: u64,
    ino: u64,
    size: u64,
    mtime: i64,
    mtime_ns: i64,
    ctime: i64,
    ctime_ns: i64,
    mode: u32,
    uid: u32,
    nlink: u64,
    blocks: u64,
}

#[cfg(unix)]
fn stamp_of(meta: &Metadata) -> MetaStamp {
    MetaStamp {
        dev: meta.dev(),
        ino: meta.ino(),
        size: meta.len(),
        mtime: meta.mtime(),
        mtime_ns: meta.mtime_nsec(),
        ctime: meta.ctime(),
        ctime_ns: meta.ctime_nsec(),
        mode: meta.mode() & 0o777,
        uid: meta.uid(),
        nlink: meta.nlink(),
        blocks: meta.blocks(),
    }
}

/// Strict regular file check: one link, no symlink, not sparse, right owner,
/// optional exact mode. Returns size and mode.
#[cfg(unix)]
fn strict_meta(meta: &Metadata, want_mode: Option<u32>, check_owner: bool, path: &Path) -> Result<(u64, u32), String> {
    if !meta.file_type().is_file() {
        return Err(format!("not a regular file: {}", path.display()));
    }
    if meta.nlink() != 1 {
        return Err(format!("hard link refused: {}", path.display()));
    }
    if meta.blocks().saturating_mul(512) < meta.len() {
        return Err(format!("sparse file refused: {}", path.display()));
    }
    if check_owner && meta.uid() != euid() {
        return Err(format!("wrong owner: {}", path.display()));
    }
    let mode = meta.mode() & 0o777;
    if let Some(want) = want_mode {
        if mode != want {
            return Err(format!("wrong permissions on {}", path.display()));
        }
    }
    Ok((meta.len(), mode))
}

#[cfg(unix)]
fn strict_file(path: &Path, want_mode: Option<u32>, check_owner: bool) -> Result<(u64, u32), String> {
    let meta = fs::symlink_metadata(path).map_err(|_| format!("missing {}", path.display()))?;
    strict_meta(&meta, want_mode, check_owner, path)
}

#[cfg(not(unix))]
fn strict_file(path: &Path, want_mode: Option<u32>, _check_owner: bool) -> Result<(u64, u32), String> {
    let meta = fs::symlink_metadata(path).map_err(|_| format!("missing {}", path.display()))?;
    if !meta.file_type().is_file() {
        return Err(format!("not a regular file: {}", path.display()));
    }
    let _ = want_mode;
    Ok((meta.len(), 0o600))
}

/// Backup paths are plain ASCII relative names. This rejects traversal,
/// absolute paths, Windows separators/drives, NUL, control, bidi, zero-width
/// and lookalike Unicode separators in one rule.
fn safe_rel(path: &str) -> Result<PathBuf, String> {
    if path.is_empty() || path.len() > 512 || path.starts_with('/') {
        return Err("unsafe backup path".to_string());
    }
    if !path
        .bytes()
        .all(|b| (0x20..=0x7e).contains(&b) && b != b'\\' && b != b':')
    {
        return Err("unsafe backup path character".to_string());
    }
    let mut out = PathBuf::new();
    for part in path.split('/') {
        if part.is_empty()
            || part == "."
            || part == ".."
            || part.starts_with(' ')
            || part.ends_with(' ')
            || part.ends_with('.')
        {
            return Err("unsafe backup path component".to_string());
        }
        out.push(part);
    }
    if out.as_os_str().is_empty() {
        return Err("empty backup path".to_string());
    }
    Ok(out)
}

fn version_valid(v: &str) -> bool {
    let parts: Vec<&str> = v.trim().split('.').collect();
    if parts.len() < 2 || parts.len() > 3 {
        return false;
    }
    parts.iter().all(|p| {
        !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()) && p.len() <= 18
    })
}

fn version_parts(v: &str) -> Vec<u64> {
    let mut out = vec![0u64; 3];
    for (i, p) in v.trim().split('.').enumerate().take(3) {
        out[i] = p.parse().unwrap_or(0);
    }
    out
}

fn version_newer(a: &str, b: &str) -> bool {
    let va = version_parts(a);
    let vb = version_parts(b);
    for i in 0..va.len() {
        if va[i] != vb[i] {
            return va[i] > vb[i];
        }
    }
    false
}

fn walk_files(root: &Path, current: &Path, out: &mut Vec<(String, PathBuf)>) -> Result<(), String> {
    let mut entries: Vec<_> = fs::read_dir(current)
        .map_err(|_| "cannot read folder".to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| "cannot read folder".to_string())?;
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let ft = entry
            .file_type()
            .map_err(|_| "cannot read file type".to_string())?;
        let path = entry.path();
        if ft.is_symlink() {
            return Err(format!("symlink refused: {}", path.display()));
        }
        if ft.is_dir() {
            #[cfg(unix)]
            {
                let md = fs::symlink_metadata(&path).map_err(|_| "cannot stat folder".to_string())?;
                if md.uid() != euid() {
                    return Err(format!("wrong owner: {}", path.display()));
                }
            }
            walk_files(root, &path, out)?;
        } else if ft.is_file() {
            strict_file(&path, None, true)?;
            let rel = path
                .strip_prefix(root)
                .map_err(|_| "path escaped root".to_string())?
                .to_string_lossy()
                .to_string();
            safe_rel(&rel)?;
            out.push((rel, path));
            if out.len() > MAX_BACKUP_FILES {
                return Err("too many files".to_string());
            }
        } else {
            return Err(format!("special file refused: {}", path.display()));
        }
    }
    Ok(())
}

fn unique_stamp() -> String {
    let ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{}-{}-{}", std::process::id(), ns, rand::random::<u32>())
}

fn chmod(path: &Path, mode: u32) -> Result<(), String> {
    #[cfg(unix)]
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .map_err(|_| "cannot set permissions".to_string())?;
    #[cfg(not(unix))]
    let _ = (path, mode);
    Ok(())
}

fn make_dir_700(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(path)
            .map_err(|_| "cannot create folder".to_string())?;
    }
    #[cfg(not(unix))]
    fs::create_dir(path).map_err(|_| "cannot create folder".to_string())?;
    Ok(())
}

fn create_parents_700(root: &Path, parent: &Path) -> Result<(), String> {
    let rel = parent
        .strip_prefix(root)
        .map_err(|_| "folder escaped stage".to_string())?;
    let mut cur = root.to_path_buf();
    for comp in rel.components() {
        cur.push(comp);
        match fs::symlink_metadata(&cur) {
            Ok(md) => {
                if !md.file_type().is_dir() || md.file_type().is_symlink() {
                    return Err("restore folder path is hostile".to_string());
                }
            }
            Err(_) => make_dir_700(&cur)?,
        }
        chmod(&cur, 0o700)?;
    }
    Ok(())
}

fn remove_tree(path: &Path) {
    #[cfg(unix)]
    if let Ok(meta) = fs::symlink_metadata(path) {
        if meta.file_type().is_dir() {
            // Make read-only folders removable after a failed write.
            let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
            if let Ok(entries) = fs::read_dir(path) {
                for e in entries.flatten() {
                    remove_tree(&e.path());
                }
            }
            let _ = fs::remove_dir_all(path);
        } else {
            let _ = fs::remove_file(path);
        }
    }
    #[cfg(not(unix))]
    {
        if path.is_dir() {
            let _ = fs::remove_dir_all(path);
        } else {
            let _ = fs::remove_file(path);
        }
    }
}

fn manifest_json(m: &BackupManifest) -> String {
    let files: Vec<Value> = m
        .files
        .iter()
        .map(|f| {
            json!({
                "path": f.path,
                "bytes": f.bytes,
                "sha256": f.sha256,
                "mode": f.mode,
            })
        })
        .collect();
    let value = json!({
        "format": m.format,
        "schema": m.schema,
        "appVersion": m.app_version,
        "files": files,
    });
    serde_json::to_string_pretty(&value).unwrap_or_default()
}

fn has_duplicate_json_keys(raw: &str) -> bool {
    fn skip_ws(b: &[u8], i: &mut usize) {
        while *i < b.len() && b[*i].is_ascii_whitespace() {
            *i += 1;
        }
    }
    fn parse_string(b: &[u8], i: &mut usize) -> Option<String> {
        if *i >= b.len() || b[*i] != b'"' {
            return None;
        }
        let start = *i;
        *i += 1;
        let mut esc = false;
        while *i < b.len() {
            let c = b[*i];
            *i += 1;
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                let raw = std::str::from_utf8(&b[start..*i]).ok()?;
                return serde_json::from_str::<String>(raw).ok();
            }
        }
        None
    }
    fn parse_value(b: &[u8], i: &mut usize) -> Result<(), String> {
        skip_ws(b, i);
        if *i >= b.len() {
            return Err("bad json".to_string());
        }
        match b[*i] {
            b'{' => {
                *i += 1;
                let mut keys = HashSet::new();
                skip_ws(b, i);
                if *i < b.len() && b[*i] == b'}' {
                    *i += 1;
                    return Ok(());
                }
                loop {
                    skip_ws(b, i);
                    let key = parse_string(b, i).ok_or_else(|| "bad key".to_string())?;
                    if !keys.insert(key) {
                        return Err("duplicate key".to_string());
                    }
                    skip_ws(b, i);
                    if *i >= b.len() || b[*i] != b':' {
                        return Err("bad json".to_string());
                    }
                    *i += 1;
                    parse_value(b, i)?;
                    skip_ws(b, i);
                    if *i >= b.len() {
                        return Err("bad json".to_string());
                    }
                    if b[*i] == b',' {
                        *i += 1;
                        continue;
                    }
                    if b[*i] == b'}' {
                        *i += 1;
                        return Ok(());
                    }
                    return Err("bad json".to_string());
                }
            }
            b'[' => {
                *i += 1;
                skip_ws(b, i);
                if *i < b.len() && b[*i] == b']' {
                    *i += 1;
                    return Ok(());
                }
                loop {
                    parse_value(b, i)?;
                    skip_ws(b, i);
                    if *i >= b.len() {
                        return Err("bad json".to_string());
                    }
                    if b[*i] == b',' {
                        *i += 1;
                        continue;
                    }
                    if b[*i] == b']' {
                        *i += 1;
                        return Ok(());
                    }
                    return Err("bad json".to_string());
                }
            }
            b'"' => {
                parse_string(b, i).ok_or_else(|| "bad string".to_string())?;
                Ok(())
            }
            _ => {
                let start = *i;
                while *i < b.len()
                    && !matches!(b[*i], b',' | b'}' | b']' | b' ' | b'\n' | b'\r' | b'\t')
                {
                    *i += 1;
                }
                if *i == start {
                    return Err("bad json".to_string());
                }
                Ok(())
            }
        }
    }
    let bytes = raw.as_bytes();
    let mut i = 0;
    parse_value(bytes, &mut i).err().map(|e| e == "duplicate key").unwrap_or(false)
}

fn parse_manifest(raw: &str) -> Result<BackupManifest, String> {
    if has_duplicate_json_keys(raw) {
        return Err("backup manifest has duplicate keys".to_string());
    }
    let value: Value = serde_json::from_str(raw).map_err(|_| "bad backup manifest".to_string())?;
    let obj = value.as_object().ok_or_else(|| "bad backup manifest".to_string())?;
    let format = obj
        .get("format")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "backup format missing".to_string())?;
    if format != BACKUP_FORMAT {
        return Err("not a Nexus backup".to_string());
    }
    let schema = obj
        .get("schema")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| "backup schema missing".to_string())?;
    if schema == 0 || schema > BACKUP_SCHEMA {
        return Err("unsupported backup schema".to_string());
    }
    let app_version = obj
        .get("appVersion")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|v| version_valid(v))
        .ok_or_else(|| "backup app version invalid".to_string())?
        .to_string();
    let list = obj
        .get("files")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "backup file list missing".to_string())?;
    if list.len() > MAX_BACKUP_FILES {
        return Err("backup file list is too large".to_string());
    }
    let mut files = Vec::new();
    let mut seen = HashSet::new();
    let mut total: u64 = 0;
    for item in list {
        let path = item
            .get("path")
            .and_then(|v| v.as_str())
            .ok_or_else(|| "backup entry path missing".to_string())?
            .to_string();
        safe_rel(&path)?;
        if !seen.insert(path.clone()) {
            return Err("duplicate backup entry".to_string());
        }
        let bytes = item
            .get("bytes")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| "backup entry size missing".to_string())?;
        let sha = item
            .get("sha256")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .filter(|s| s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit()))
            .ok_or_else(|| "backup entry sha256 malformed".to_string())?
            .to_ascii_lowercase();
        let mode = item
            .get("mode")
            .and_then(|v| v.as_u64())
            .unwrap_or(0o600) as u32;
        if mode != 0o600 {
            return Err("backup entry mode must be 0600".to_string());
        }
        total = total.saturating_add(bytes);
        if total > MAX_TOTAL_BYTES {
            return Err("backup is too large".to_string());
        }
        files.push(BackupFile {
            path,
            bytes,
            sha256: sha,
            mode,
        });
    }
    Ok(BackupManifest {
        format: format.to_string(),
        schema,
        app_version,
        files,
    })
}

/// Creates a verified backup of [source] at [dest]. Refuses hostile source
/// files, detects a source file that changes during the copy, and refuses to
/// report success if any source file was dropped.
pub fn create_backup(source: &Path, dest: &Path, app_version: &str) -> Result<BackupManifest, String> {
    create_backup_inner(source, dest, app_version, None)
}

fn create_backup_inner(
    source: &Path,
    dest: &Path,
    app_version: &str,
    hook: Hook<'_>,
) -> Result<BackupManifest, String> {
    if !version_valid(app_version) {
        return Err("invalid app version".to_string());
    }
    if !source.is_dir() {
        return Err("source folder is missing".to_string());
    }
    if dest.exists() {
        return Err("backup destination already exists".to_string());
    }
    let mut paths = Vec::new();
    walk_files(source, source, &mut paths)?;
    if paths.is_empty() {
        return Err("nothing to back up".to_string());
    }
    let parent = dest.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent).map_err(|_| "cannot create backup parent".to_string())?;
    let stage = parent.join(format!(".backup-stage-{}", unique_stamp()));
    make_dir_700(&stage)?;
    let files_root = stage.join("files");
    if let Err(e) = make_dir_700(&files_root) {
        remove_tree(&stage);
        return Err(e);
    }
    let result = (|| -> Result<BackupManifest, String> {
        let mut manifest_files = Vec::new();
        let mut total: u64 = 0;
        for (rel, src) in &paths {
            let (len, _) = strict_file(src, None, true)?;
            total = total.saturating_add(len);
            if total > MAX_TOTAL_BYTES {
                return Err("source is too large".to_string());
            }
            let rel_path = safe_rel(rel)?;
            let dst = files_root.join(&rel_path);
            if let Some(p) = dst.parent() {
                create_parents_700(&files_root, p)?;
            }
            let mut input = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(src)
                .map_err(|_| "source cannot be read".to_string())?;
            let before_meta = input.metadata().map_err(|_| "source cannot be stat'ed".to_string())?;
            #[cfg(unix)]
            let before_stamp = stamp_of(&before_meta);
            let (open_len, _) = strict_file(src, None, true)?;
            if open_len != before_meta.len() {
                return Err("source changed before copy".to_string());
            }
            let mut out = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&dst)
                .map_err(|_| "backup file cannot be created".to_string())?;
            let mut hasher = Sha256::new();
            let mut copied: u64 = 0;
            let mut buf = [0u8; 64 * 1024];
            let mut hooked = false;
            loop {
                let n = input
                    .read(&mut buf)
                    .map_err(|_| "source cannot be read".to_string())?;
                if n == 0 {
                    break;
                }
                if !hooked {
                    hooked = true;
                    call_hook(hook, "copy_chunk", src);
                }
                out.write_all(&buf[..n])
                    .map_err(|_| "backup write failed".to_string())?;
                hasher.update(&buf[..n]);
                copied += n as u64;
                if copied > before_meta.len() {
                    return Err("source changed while copying".to_string());
                }
            }
            out.sync_all().map_err(|_| "backup write failed".to_string())?;
            drop(out);
            #[cfg(unix)]
            {
                let after_meta = input
                    .metadata()
                    .map_err(|_| "source cannot be stat'ed".to_string())?;
                let after_stamp = stamp_of(&after_meta);
                if after_stamp != before_stamp {
                    return Err("source changed while copying".to_string());
                }
                let path_meta = fs::symlink_metadata(src)
                    .map_err(|_| "source changed while copying".to_string())?;
                if stamp_of(&path_meta) != before_stamp {
                    return Err("source changed while copying".to_string());
                }
            }
            let sha: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
            if copied != before_meta.len() {
                return Err("source changed while copying".to_string());
            }
            let (dst_len, dst_mode) = strict_file(&dst, Some(0o600), true)?;
            if dst_len != copied || sha256_path(&dst)? != sha {
                return Err("backup copy verification failed".to_string());
            }
            manifest_files.push(BackupFile {
                path: rel.clone(),
                bytes: copied,
                sha256: sha,
                mode: dst_mode,
            });
        }
        if manifest_files.len() != paths.len() {
            return Err("backup dropped a file".to_string());
        }
        // Verify every planned relative path is present exactly once.
        let planned: HashSet<String> = paths.iter().map(|(p, _)| p.clone()).collect();
        let recorded: HashSet<String> = manifest_files.iter().map(|f| f.path.clone()).collect();
        if planned != recorded {
            return Err("backup dropped a file".to_string());
        }
        call_hook(hook, "before_manifest", &stage);
        let manifest = BackupManifest {
            format: BACKUP_FORMAT.to_string(),
            schema: BACKUP_SCHEMA,
            app_version: app_version.to_string(),
            files: manifest_files,
        };
        let manifest_path = stage.join("manifest.json");
        let mut mf = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&manifest_path)
            .map_err(|_| "cannot write backup manifest".to_string())?;
        mf.write_all(manifest_json(&manifest).as_bytes())
            .map_err(|_| "cannot write backup manifest".to_string())?;
        mf.sync_all().map_err(|_| "cannot write backup manifest".to_string())?;
        drop(mf);
        chmod(&manifest_path, 0o600)?;
        #[cfg(unix)]
        {
            if let Ok(dir) = File::open(&stage) {
                let _ = dir.sync_all();
            }
        }
        call_hook(hook, "before_rename", &stage);
        fs::rename(&stage, dest).map_err(|_| "cannot finish backup".to_string())?;
        #[cfg(unix)]
        if let Ok(dir) = File::open(parent) {
            let _ = dir.sync_all();
        }
        Ok(manifest)
    })();
    if result.is_err() {
        remove_tree(&stage);
    }
    result
}

#[cfg(unix)]
#[derive(Clone, Debug, PartialEq, Eq)]
struct TreeEntry {
    rel: String,
    is_dir: bool,
    dev: u64,
    ino: u64,
    size: u64,
    mtime: i64,
    mtime_ns: i64,
    ctime: i64,
    ctime_ns: i64,
    mode: u32,
    uid: u32,
}

#[cfg(unix)]
fn live_snapshot(live: &Path) -> Result<Vec<TreeEntry>, String> {
    let root_meta = match fs::symlink_metadata(live) {
        Ok(m) => m,
        Err(_) => return Ok(Vec::new()),
    };
    if !root_meta.file_type().is_dir() || root_meta.file_type().is_symlink() {
        return Err("live path is not a folder".to_string());
    }
    if root_meta.uid() != euid() {
        return Err("live folder has wrong owner".to_string());
    }
    let root_dev = root_meta.dev();
    let mut out = Vec::new();
    fn walk(root: &Path, dev: u64, cur: &Path, out: &mut Vec<TreeEntry>) -> Result<(), String> {
        let md = fs::symlink_metadata(cur).map_err(|_| "live entry vanished".to_string())?;
        if md.dev() != dev {
            return Err("live folder contains a mounted file".to_string());
        }
        if md.file_type().is_symlink() {
            return Err("live folder contains a symlink".to_string());
        }
        if md.uid() != euid() {
            return Err("live folder entry has wrong owner".to_string());
        }
        if md.file_type().is_dir() {
            let rel = cur
                .strip_prefix(root)
                .map_err(|_| "live path escaped".to_string())?
                .to_string_lossy()
                .to_string();
            out.push(TreeEntry {
                rel,
                is_dir: true,
                dev: md.dev(),
                ino: md.ino(),
                size: 0,
                mtime: md.mtime(),
                mtime_ns: md.mtime_nsec(),
                ctime: md.ctime(),
                ctime_ns: md.ctime_nsec(),
                mode: md.mode() & 0o777,
                uid: md.uid(),
            });
            let mut entries: Vec<_> = fs::read_dir(cur)
                .map_err(|_| "live folder cannot be read".to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| "live folder cannot be read".to_string())?;
            entries.sort_by_key(|e| e.file_name());
            for e in entries {
                walk(root, dev, &e.path(), out)?;
            }
        } else if md.file_type().is_file() {
            strict_meta(&md, None, true, cur)?;
            let rel = cur
                .strip_prefix(root)
                .map_err(|_| "live path escaped".to_string())?
                .to_string_lossy()
                .to_string();
            out.push(TreeEntry {
                rel,
                is_dir: false,
                dev: md.dev(),
                ino: md.ino(),
                size: md.len(),
                mtime: md.mtime(),
                mtime_ns: md.mtime_nsec(),
                ctime: md.ctime(),
                ctime_ns: md.ctime_nsec(),
                mode: md.mode() & 0o777,
                uid: md.uid(),
            });
        } else {
            return Err("live folder contains a special file".to_string());
        }
        Ok(())
    }
    walk(live, root_dev, live, &mut out)?;
    Ok(out)
}

#[cfg(unix)]
fn verify_stage_tree(stage: &Path, manifest: &BackupManifest) -> Result<Vec<TreeEntry>, String> {
    let meta = fs::symlink_metadata(stage).map_err(|_| "stage folder missing".to_string())?;
    if !meta.file_type().is_dir() || meta.file_type().is_symlink() {
        return Err("stage folder is not a folder".to_string());
    }
    if meta.mode() & 0o777 != 0o700 || meta.uid() != euid() {
        return Err("stage folder has wrong owner or permissions".to_string());
    }
    let entries = live_snapshot(stage)?;
    let mut files = HashSet::new();
    for e in &entries {
        if e.is_dir {
            if !e.rel.is_empty() && e.mode != 0o700 {
                return Err("stage folder has wrong permissions".to_string());
            }
        } else {
            files.insert(e.rel.clone());
        }
    }
    let listed: HashSet<String> = manifest.files.iter().map(|f| f.path.clone()).collect();
    if files != listed {
        return Err("stage tree does not match manifest".to_string());
    }
    for f in &manifest.files {
        let path = stage.join(safe_rel(&f.path)?);
        let (len, mode) = strict_file(&path, Some(0o600), true)?;
        if mode != 0o600 || len != f.bytes || sha256_path(&path)? != f.sha256 {
            return Err("stage file verification failed".to_string());
        }
    }
    Ok(entries)
}

#[cfg(not(unix))]
fn live_snapshot(_live: &Path) -> Result<Vec<u8>, String> {
    Ok(Vec::new())
}

#[cfg(not(unix))]
fn verify_stage_tree(_stage: &Path, _manifest: &BackupManifest) -> Result<Vec<u8>, String> {
    Ok(Vec::new())
}

#[cfg(unix)]
fn exchange_paths(a: &Path, b: &Path) -> Result<(), String> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let ca = CString::new(a.as_os_str().as_bytes()).map_err(|_| "bad path".to_string())?;
    let cb = CString::new(b.as_os_str().as_bytes()).map_err(|_| "bad path".to_string())?;
    let rc = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            ca.as_ptr(),
            libc::AT_FDCWD,
            cb.as_ptr(),
            2u32, // RENAME_EXCHANGE
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err("atomic folder swap failed".to_string())
    }
}

#[cfg(not(unix))]
fn exchange_paths(_a: &Path, _b: &Path) -> Result<(), String> {
    Err("atomic folder swap unsupported".to_string())
}

/// Restores [backup] into [live] if the backup is valid, not newer than
/// [current_version], and contains no hostile file. On any refusal the live
/// folder is not modified.
pub fn restore_backup(backup: &Path, live: &Path, current_version: &str) -> Result<BackupManifest, String> {
    restore_backup_inner(backup, live, current_version, None)
}

fn restore_backup_inner(
    backup: &Path,
    live: &Path,
    current_version: &str,
    hook: Hook<'_>,
) -> Result<BackupManifest, String> {
    if !version_valid(current_version) {
        return Err("invalid current version".to_string());
    }
    #[cfg(unix)]
    {
        let meta = fs::symlink_metadata(backup).map_err(|_| "backup folder is missing".to_string())?;
        if !meta.file_type().is_dir() || meta.uid() != euid() {
            return Err("backup folder is not owned by this user".to_string());
        }
        if meta.mode() & 0o777 != 0o700 {
            return Err("backup folder has wrong permissions".to_string());
        }
    }
    let manifest_path = backup.join("manifest.json");
    let (manifest_len, _) = strict_file(&manifest_path, Some(0o600), true)?;
    if manifest_len > MAX_MANIFEST_BYTES {
        return Err("backup manifest is too large".to_string());
    }
    let raw = fs::read_to_string(&manifest_path)
        .map_err(|_| "backup manifest cannot be read".to_string())?;
    let manifest = parse_manifest(&raw)?;
    if version_newer(&manifest.app_version, current_version) {
        return Err("backup is from a newer version".to_string());
    }
    let files_root = backup.join("files");
    let root_meta = fs::symlink_metadata(&files_root).map_err(|_| "backup files folder is missing".to_string())?;
    if !root_meta.file_type().is_dir() {
        return Err("backup files folder is hostile".to_string());
    }
    #[cfg(unix)]
    {
        if root_meta.mode() & 0o777 != 0o700 || root_meta.uid() != euid() {
            return Err("backup files folder has wrong owner or permissions".to_string());
        }
    }
    let mut found = Vec::new();
    walk_files_strict_restore(&files_root, &files_root, &mut found)?;
    let found_paths: HashSet<String> = found.iter().map(|(p, _)| p.clone()).collect();
    let listed_paths: HashSet<String> = manifest.files.iter().map(|f| f.path.clone()).collect();
    if found_paths != listed_paths {
        return Err("backup is missing or has extra files".to_string());
    }
    let live_before = live_snapshot(live)?;
    // Stage beside live, then atomically swap.
    let parent = live.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent).map_err(|_| "cannot prepare restore folder".to_string())?;
    let stamp = unique_stamp();
    let stage = parent.join(format!(".restore-stage-{stamp}"));
    let old = parent.join(format!(".restore-old-{stamp}"));
    make_dir_700(&stage)?;
    #[cfg(unix)]
    let stage_stamp = stamp_of(&fs::symlink_metadata(&stage).map_err(|_| "stage missing".to_string())?);
    let stage_result = (|| -> Result<(), String> {
        for f in &manifest.files {
            let rel = safe_rel(&f.path)?;
            let src = files_root.join(&rel);
            let dst = stage.join(&rel);
            if let Some(p) = dst.parent() {
                create_parents_700(&stage, p)?;
            }
            call_hook(hook, "before_copy_file", &src);
            let mut input = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&src)
                .map_err(|_| "backup file cannot be read".to_string())?;
            let src_meta = input.metadata().map_err(|_| "backup file cannot be stat'ed".to_string())?;
            #[cfg(unix)]
            let src_stamp = stamp_of(&src_meta);
            let (src_len, src_mode) = strict_file(&src, Some(0o600), true)?;
            if src_len != f.bytes || src_len != src_meta.len() || src_mode != 0o600 {
                return Err("backup file changed before copy".to_string());
            }
            let mut out = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&dst)
                .map_err(|_| "cannot write restore file".to_string())?;
            let mut hasher = Sha256::new();
            let mut copied: u64 = 0;
            let mut buf = [0u8; 64 * 1024];
            let mut hooked = false;
            loop {
                let n = input.read(&mut buf).map_err(|_| "backup file cannot be read".to_string())?;
                if n == 0 {
                    break;
                }
                if !hooked {
                    hooked = true;
                    call_hook(hook, "copy_chunk", &src);
                }
                out.write_all(&buf[..n]).map_err(|_| "restore copy failed".to_string())?;
                hasher.update(&buf[..n]);
                copied += n as u64;
                if copied > f.bytes {
                    return Err("backup file changed while copying".to_string());
                }
            }
            out.sync_all().map_err(|_| "restore copy failed".to_string())?;
            drop(out);
            #[cfg(unix)]
            {
                let after_meta = input
                    .metadata()
                    .map_err(|_| "backup file cannot be stat'ed".to_string())?;
                let after_stamp = stamp_of(&after_meta);
                if after_stamp != src_stamp {
                    return Err("backup file changed while copying".to_string());
                }
                let path_meta = fs::symlink_metadata(&src)
                    .map_err(|_| "backup file changed while copying".to_string())?;
                if stamp_of(&path_meta) != src_stamp {
                    return Err("backup file changed while copying".to_string());
                }
            }
            let sha: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
            if copied != f.bytes || sha != f.sha256 {
                return Err("restore copy hash mismatch".to_string());
            }
            let (dst_len, dst_mode) = strict_file(&dst, Some(0o600), true)?;
            if dst_len != f.bytes || dst_mode != 0o600 || sha256_path(&dst)? != f.sha256 {
                return Err("restore copy verification failed".to_string());
            }
        }
        // Re-check the backup tree was not expanded while staging.
        let mut found_again = Vec::new();
        walk_files_strict_restore(&files_root, &files_root, &mut found_again)?;
        let again: HashSet<String> = found_again.iter().map(|(p, _)| p.clone()).collect();
        if again != listed_paths {
            return Err("backup changed during restore".to_string());
        }
        let expected_entries = verify_stage_tree(&stage, &manifest)?;
        call_hook(hook, "before_exchange", &stage);
        // Stage identity and contents can be swapped or changed by another
        // process. Check both again right before the swap.
        #[cfg(unix)]
        {
            let now_meta = fs::symlink_metadata(&stage).map_err(|_| "stage vanished".to_string())?;
            if !now_meta.file_type().is_dir()
                || now_meta.file_type().is_symlink()
                || stamp_of(&now_meta).ino != stage_stamp.ino
                || stamp_of(&now_meta).dev != stage_stamp.dev
            {
                return Err("staged folder was replaced".to_string());
            }
            let verify_again = verify_stage_tree(&stage, &manifest)?;
            if verify_again != expected_entries {
                return Err("staged folder changed".to_string());
            }
        }
        Ok(())
    })();
    if let Err(e) = stage_result {
        remove_tree(&stage);
        return Err(e);
    }
    // Re-check live: a running app writing, permission/owner flips, or a new
    // symlink/mount during staging must refuse safely.
    match live_snapshot(live) {
        Ok(after) if after == live_before => {}
        _ => {
            remove_tree(&stage);
            return Err("live install changed during restore".to_string());
        }
    }
    let had_live = !live_before.is_empty();
    let expected_stage_ino = stage_stamp.ino;
    call_hook(hook, "after_check", &stage);
    if had_live {
        if exchange_paths(&stage, live).is_err() {
            remove_tree(&stage);
            return Err("cannot swap in restored install".to_string());
        }
        call_hook(hook, "after_exchange", live);
        // If the staged path was replaced between the check and the swap, the
        // live folder is not the tree we verified. Swap back immediately.
        let good = match verify_stage_tree(live, &manifest) {
            Ok(entries) => {
                #[cfg(unix)]
                {
                    fs::symlink_metadata(live)
                        .map(|m| m.ino() == expected_stage_ino)
                        .unwrap_or(false)
                        && !entries.is_empty()
                }
                #[cfg(not(unix))]
                {
                    let _ = entries;
                    true
                }
            }
            Err(_) => false,
        };
        if !good {
            let _ = exchange_paths(&stage, live);
            remove_tree(&stage);
            return Err("staged folder changed during swap".to_string());
        }
        // stage now holds the old live folder.
        remove_tree(&stage);
        let _ = old;
        let _ = &stage_stamp;
    } else {
        if fs::rename(&stage, live).is_err() {
            remove_tree(&stage);
            return Err("cannot swap in restored install".to_string());
        }
        call_hook(hook, "after_exchange", live);
        let good = match verify_stage_tree(live, &manifest) {
            Ok(_) => {
                #[cfg(unix)]
                {
                    fs::symlink_metadata(live)
                        .map(|m| m.ino() == expected_stage_ino)
                        .unwrap_or(false)
                }
                #[cfg(not(unix))]
                {
                    true
                }
            }
            Err(_) => false,
        };
        if !good {
            let _ = fs::rename(live, &stage);
            remove_tree(&stage);
            return Err("staged folder changed during swap".to_string());
        }
    }
    #[cfg(unix)]
    if let Ok(dir) = File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(manifest)
}

fn walk_files_strict_restore(
    root: &Path,
    current: &Path,
    out: &mut Vec<(String, PathBuf)>,
) -> Result<(), String> {
    let mut entries: Vec<_> = fs::read_dir(current)
        .map_err(|_| "cannot read backup folder".to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| "cannot read backup folder".to_string())?;
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let ft = entry.file_type().map_err(|_| "cannot read backup entry".to_string())?;
        let path = entry.path();
        if ft.is_symlink() {
            return Err("backup contains a symlink".to_string());
        }
        if ft.is_dir() {
            #[cfg(unix)]
            {
                let md = fs::symlink_metadata(&path).map_err(|_| "cannot stat backup folder".to_string())?;
                if md.uid() != euid() || md.mode() & 0o777 != 0o700 {
                    return Err("backup folder has wrong owner or permissions".to_string());
                }
            }
            walk_files_strict_restore(root, &path, out)?;
        } else if ft.is_file() {
            strict_file(&path, Some(0o600), true)?;
            let rel = path
                .strip_prefix(root)
                .map_err(|_| "backup path escaped".to_string())?
                .to_string_lossy()
                .to_string();
            safe_rel(&rel)?;
            out.push((rel, path));
        } else {
            return Err("backup contains a special file".to_string());
        }
    }
    Ok(())
}

#[cfg(not(unix))]
fn walk_files_strict_restore(
    _root: &Path,
    _current: &Path,
    _out: &mut Vec<(String, PathBuf)>,
) -> Result<(), String> {
    Err("unsupported platform".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nexus-backup-test-{name}-{}", unique_stamp()));
        fs::create_dir(&dir).unwrap();
        chmod(&dir, 0o700).unwrap();
        dir
    }

    fn make_live(root: &Path, files: &[(&str, &[u8])]) -> PathBuf {
        let live = root.join("live");
        fs::create_dir(&live).unwrap();
        chmod(&live, 0o700).unwrap();
        for (name, bytes) in files {
            let path = live.join(name);
            if let Some(p) = path.parent() {
                fs::create_dir_all(p).unwrap();
                chmod(p, 0o700).unwrap();
            }
            let mut f = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&path)
                .unwrap();
            f.write_all(bytes).unwrap();
        }
        live
    }

    #[test]
    fn backup_then_restore_roundtrip() {
        let root = temp_root("roundtrip");
        let live = make_live(&root, &[("app.bin", b"hello"), ("data/state.json", b"{}")]);
        let backup = root.join("backup");
        let m = create_backup(&live, &backup, "1.4.0").unwrap();
        assert_eq!(m.files.len(), 2);
        let live2 = root.join("live2");
        restore_backup(&backup, &live2, "1.4.0").unwrap();
        assert_eq!(fs::read(live2.join("app.bin")).unwrap(), b"hello");
        assert_eq!(fs::read(live2.join("data/state.json")).unwrap(), b"{}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn newer_backup_and_dropped_file_refuse_and_leave_live_usable() {
        let root = temp_root("refuse");
        let live = make_live(&root, &[("app.bin", b"live-v1")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "2.0.0").unwrap();
        let err = restore_backup(&backup, &live, "1.4.0").unwrap_err();
        assert!(err.contains("newer"), "{err}");
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"live-v1");

        let manifest = backup.join("manifest.json");
        let mut m = parse_manifest(&fs::read_to_string(&manifest).unwrap()).unwrap();
        m.app_version = "1.4.0".to_string();
        chmod(&manifest, 0o600).unwrap();
        fs::write(&manifest, manifest_json(&m)).unwrap();
        fs::remove_file(backup.join("files/app.bin")).unwrap();
        let err = restore_backup(&backup, &live, "1.5.0").unwrap_err();
        assert!(err.contains("missing") || err.contains("dropped"), "{err}");
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"live-v1");
        let probe = live.join("probe");
        fs::write(&probe, b"ok").unwrap();
        assert_eq!(fs::read(&probe).unwrap(), b"ok");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn restore_refuses_hostile_files_and_preserves_live() {
        let root = temp_root("hostile");
        let live = make_live(&root, &[("app.bin", b"live")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let target = backup.join("files/app.bin");

        chmod(&target, 0o644).unwrap();
        assert!(restore_backup(&backup, &live, "1.5.0").is_err());
        chmod(&target, 0o600).unwrap();
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"live");

        let outside = root.join("outside");
        fs::write(&outside, b"live").unwrap();
        chmod(&outside, 0o600).unwrap();
        fs::remove_file(&target).unwrap();
        std::os::unix::fs::symlink(&outside, &target).unwrap();
        assert!(restore_backup(&backup, &live, "1.5.0").is_err());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"live");

        fs::remove_file(&target).unwrap();
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&target)
            .unwrap();
        use std::io::Seek;
        f.seek(std::io::SeekFrom::Start(1024 * 1024 - 4)).unwrap();
        f.write_all(b"live").unwrap();
        drop(f);
        assert!(restore_backup(&backup, &live, "1.5.0").is_err());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"live");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn create_refuses_hostile_source() {
        let root = temp_root("source");
        let live = make_live(&root, &[("app.bin", b"ok")]);
        let outside = root.join("outside");
        fs::write(&outside, b"ok").unwrap();
        chmod(&outside, 0o600).unwrap();
        std::os::unix::fs::symlink(&outside, live.join("link")).unwrap();
        assert!(create_backup(&live, &root.join("b1"), "1.4.0").is_err());
        fs::remove_file(live.join("link")).unwrap();

        fs::hard_link(live.join("app.bin"), live.join("hard")).unwrap();
        assert!(create_backup(&live, &root.join("b2"), "1.4.0").is_err());
        fs::remove_file(live.join("hard")).unwrap();

        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(live.join("sparse"))
            .unwrap();
        use std::io::Seek;
        f.seek(std::io::SeekFrom::Start(1024 * 1024 - 1)).unwrap();
        f.write_all(b"x").unwrap();
        drop(f);
        assert!(create_backup(&live, &root.join("b3"), "1.4.0").is_err());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn duplicate_and_huge_manifest_lists_are_refused() {
        let base = BackupManifest {
            format: BACKUP_FORMAT.to_string(),
            schema: BACKUP_SCHEMA,
            app_version: "1.4.0".to_string(),
            files: vec![BackupFile {
                path: "a".to_string(),
                bytes: 1,
                sha256: "a".repeat(64),
                mode: 0o600,
            }],
        };
        let mut dup = base.clone();
        dup.files.push(dup.files[0].clone());
        assert!(parse_manifest(&manifest_json(&dup)).is_err());
        let mut huge = base;
        huge.files = (0..=MAX_BACKUP_FILES)
            .map(|i| BackupFile {
                path: format!("f{i}"),
                bytes: 1,
                sha256: "a".repeat(64),
                mode: 0o600,
            })
            .collect();
        assert!(parse_manifest(&manifest_json(&huge)).is_err());
        assert!(parse_manifest(r#"{"format":"nexus-pc-backup","schema":99,"appVersion":"1.0.0","files":[]}"#).is_err());
        assert!(parse_manifest(r#"{"format":"nexus-pc-backup","schema":1,"appVersion":"1.0.0","files":[],"files":[]}"#).is_err());
        assert!(parse_manifest(r#"{"format":"nexus-pc-backup","schema":1,"appVersion":"1.0.0","files":[{"path":"a","path":"b","bytes":1,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}"#).is_err());
    }

    #[test]
    fn unsafe_path_names_are_rejected() {
        for bad in [
            "../x",
            "a/../../x",
            "/etc/passwd",
            "a\\b",
            "C:evil",
            "a\0b",
            "a/\u{202e}exe",
            "a/\u{200b}x",
            "a/\u{2215}x",
            "a\u{ff0f}b",
            "a//b",
            "a/./b",
            "a/ /b",
            "a /b",
            "a./b",
            "x\n",
            "caf\u{e9}",
        ] {
            assert!(safe_rel(bad).is_err(), "accepted {bad:?}");
        }
        for good in ["a", "dir/file.bin", "a-b_c.1"] {
            assert!(safe_rel(good).is_ok(), "rejected {good:?}");
        }
    }

    #[test]
    fn source_mutation_during_copy_is_detected() {
        for mode in ["grow", "shrink", "swap", "delete", "symlink"] {
            let root = temp_root(&format!("mutate-{mode}"));
            let live = make_live(&root, &[("app.bin", &vec![b'A'; 256 * 1024])]);
            let backup = root.join("backup");
            let src = live.join("app.bin");
            let src_clone = src.clone();
            let outside = root.join("outside");
            fs::write(&outside, vec![b'B'; 256 * 1024]).unwrap();
            chmod(&outside, 0o600).unwrap();
            let m = mode.to_string();
            let hook = move |event: &str, path: &Path| {
                if event != "copy_chunk" || path != src_clone.as_path() {
                    return;
                }
                let target = src_clone.as_path();
                match m.as_str() {
                    "grow" => {
                        let mut f = OpenOptions::new().append(true).open(target).unwrap();
                        let _ = f.write_all(b"more");
                    }
                    "shrink" => {
                        let _ = OpenOptions::new().write(true).open(target).unwrap().set_len(10);
                    }
                    "swap" => {
                        let _ = fs::rename(&outside, target);
                    }
                    "delete" => {
                        let _ = fs::remove_file(target);
                    }
                    "symlink" => {
                        let _ = fs::remove_file(target);
                        let _ = std::os::unix::fs::symlink(&outside, target);
                    }
                    _ => {}
                }
            };
            let err = create_backup_inner(&live, &backup, "1.4.0", Some(&hook)).unwrap_err();
            assert!(!err.is_empty(), "{mode}");
            assert!(!backup.exists(), "{mode}: partial backup exists");
            let leftovers: Vec<_> = fs::read_dir(&root)
                .unwrap()
                .flatten()
                .filter(|e| e.file_name().to_string_lossy().starts_with(".backup-stage-"))
                .collect();
            assert!(leftovers.is_empty(), "{mode}: stage left behind");
            let _ = fs::remove_dir_all(&root);
        }
    }

    #[test]
    fn failed_manifest_write_leaves_no_partial_backup() {
        let root = temp_root("disk-full");
        let live = make_live(&root, &[("app.bin", b"ok")]);
        let backup = root.join("backup");
        let hook = |event: &str, stage: &Path| {
            if event == "before_manifest" {
                // Make manifest creation fail, like a full disk.
                let _ = fs::create_dir(stage.join("manifest.json"));
            }
        };
        assert!(create_backup_inner(&live, &backup, "1.4.0", Some(&hook)).is_err());
        assert!(!backup.exists());
        let leftovers: Vec<_> = fs::read_dir(&root)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().starts_with(".backup-stage-"))
            .collect();
        assert!(leftovers.is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn restore_refuses_changed_live_and_hostile_live_folder() {
        let root = temp_root("live-change");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let hook = |event: &str, _: &Path| {
            if event == "before_exchange" {
                fs::write(live.join("app.bin"), b"running-app-wrote-this").unwrap();
            }
        };
        let err = restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).unwrap_err();
        assert!(err.contains("changed"), "{err}");
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"running-app-wrote-this");

        // A live folder with a symlink where a restore entry lands refuses.
        let root2 = temp_root("live-symlink");
        let live2 = make_live(&root2, &[("app.bin", b"old")]);
        let backup2 = root2.join("backup");
        create_backup(&live2, &backup2, "1.4.0").unwrap();
        let outside = root2.join("outside");
        fs::write(&outside, b"keep").unwrap();
        fs::remove_file(live2.join("app.bin")).unwrap();
        std::os::unix::fs::symlink(&outside, live2.join("app.bin")).unwrap();
        assert!(restore_backup(&backup2, &live2, "1.5.0").is_err());
        assert_eq!(fs::read(&outside).unwrap(), b"keep");
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&root2);
    }

    #[test]
    fn restore_refuses_permission_flip_during_staging() {
        let root = temp_root("perm-flip");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let bfile = backup.join("files/app.bin");
        let hook = |event: &str, _: &Path| {
            if event == "copy_chunk" {
                let _ = fs::set_permissions(&bfile, fs::Permissions::from_mode(0o644));
            }
        };
        assert!(restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).is_err());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"old");
        let _ = fs::set_permissions(&bfile, fs::Permissions::from_mode(0o600));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn restore_refuses_stage_swapped_between_check_and_rename() {
        let root = temp_root("stage-swap");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let evil = root.join("evil");
        fs::create_dir(&evil).unwrap();
        chmod(&evil, 0o700).unwrap();
        let evil_file = evil.join("app.bin");
        fs::write(&evil_file, b"evil").unwrap();
        chmod(&evil_file, 0o600).unwrap();
        let hook = |event: &str, stage: &Path| {
            if event == "before_exchange" {
                let _ = fs::rename(stage, stage.with_extension("saved"));
                let _ = fs::rename(&evil, stage);
            }
        };
        let err = restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).unwrap_err();
        assert!(!err.is_empty());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"old");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn restore_rolls_back_if_stage_swapped_after_identity_check() {
        let root = temp_root("stage-swap-after-check");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let evil = root.join("evil");
        fs::create_dir(&evil).unwrap();
        chmod(&evil, 0o700).unwrap();
        let evil_file = evil.join("app.bin");
        fs::write(&evil_file, b"evil").unwrap();
        chmod(&evil_file, 0o600).unwrap();
        let hook = |event: &str, stage: &Path| {
            if event == "after_check" {
                let _ = fs::rename(stage, stage.with_extension("saved"));
                let _ = fs::rename(&evil, stage);
            }
        };
        let err = restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).unwrap_err();
        assert!(!err.is_empty());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"old");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn helper_process_holds_at_hook_for_kill_tests() {
        let Ok(mode) = std::env::var("NEXUS_BACKUP_HELPER") else {
            return;
        };
        let marker = PathBuf::from(std::env::var("NEXUS_BACKUP_MARKER").unwrap());
        let live = PathBuf::from(std::env::var("NEXUS_BACKUP_LIVE").unwrap());
        let backup = PathBuf::from(std::env::var("NEXUS_BACKUP_DIR").unwrap());
        let target_event = if mode == "create" {
            "before_rename"
        } else if mode == "restore_before" {
            "before_exchange"
        } else {
            "after_exchange"
        };
        let hook = |event: &str, path: &Path| {
            if event == target_event {
                let _ = fs::write(&marker, path.to_string_lossy().as_bytes());
                loop {
                    std::thread::sleep(std::time::Duration::from_secs(60));
                }
            }
        };
        let _ = if mode == "create" {
            create_backup_inner(&live, &backup, "1.4.0", Some(&hook))
        } else {
            restore_backup_inner(&backup, &live, "1.5.0", Some(&hook))
        };
    }

    fn spawn_helper(mode: &str, live: &Path, backup: &Path, marker: &Path) -> std::process::Child {
        std::process::Command::new(std::env::current_exe().unwrap())
            .arg("backup::tests::helper_process_holds_at_hook_for_kill_tests")
            .arg("--exact")
            .arg("--nocapture")
            .env("NEXUS_BACKUP_HELPER", mode)
            .env("NEXUS_BACKUP_MARKER", marker)
            .env("NEXUS_BACKUP_LIVE", live)
            .env("NEXUS_BACKUP_DIR", backup)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap()
    }

    fn wait_marker(marker: &Path) {
        for _ in 0..200 {
            if marker.exists() {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        panic!("helper did not reach hook");
    }

    #[test]
    fn kill9_during_backup_leaves_no_valid_partial_and_retry_works() {
        let root = temp_root("kill-backup");
        let live = make_live(&root, &[("app.bin", b"hello")]);
        let backup = root.join("backup");
        let marker = root.join("marker");
        let mut child = spawn_helper("create", &live, &backup, &marker);
        wait_marker(&marker);
        unsafe {
            libc::kill(child.id() as i32, libc::SIGKILL);
        }
        let _ = child.wait();
        assert!(!backup.exists(), "partial backup at final path");
        assert!(restore_backup(&backup, &live, "1.5.0").is_err());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"hello");
        // Retry succeeds; stale stage does not block it.
        create_backup(&live, &backup, "1.4.0").unwrap();
        let live2 = root.join("live2");
        restore_backup(&backup, &live2, "1.5.0").unwrap();
        assert_eq!(fs::read(live2.join("app.bin")).unwrap(), b"hello");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn kill9_during_restore_swap_keeps_live_usable_and_retry_works() {
        for mode in ["restore_before", "restore_after"] {
            let root = temp_root(&format!("kill-restore-{mode}"));
            let live = make_live(&root, &[("app.bin", b"old")]);
            let backup = root.join("backup");
            create_backup(&live, &backup, "1.4.0").unwrap();
            // Make backup content distinguishable.
            let root_new = temp_root(&format!("kill-restore-new-{mode}"));
            let new_live = make_live(&root_new, &[("app.bin", b"new")]);
            let backup2 = root_new.join("backup2");
            create_backup(&new_live, &backup2, "1.4.0").unwrap();
            let marker = root.join("marker");
            let mut child = spawn_helper(mode, &live, &backup2, &marker);
            wait_marker(&marker);
            unsafe {
                libc::kill(child.id() as i32, libc::SIGKILL);
            }
            let _ = child.wait();
            let content = fs::read(live.join("app.bin")).unwrap();
            assert!(
                content == b"old" || content == b"new",
                "live broken after kill: {content:?}"
            );
            // Live is usable either way, and a normal restore still succeeds.
            let probe = live.join("probe");
            fs::write(&probe, b"ok").unwrap();
            assert_eq!(fs::read(&probe).unwrap(), b"ok");
            fs::remove_file(&probe).unwrap();
            restore_backup(&backup2, &live, "1.5.0").unwrap();
            assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"new");
            let _ = fs::remove_dir_all(&root);
            let _ = fs::remove_dir_all(&root_new);
        }
    }

    #[test]
    fn restore_refuses_stage_permission_flip_after_stage_built() {
        let root = temp_root("stage-perm");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let hook = |event: &str, stage: &Path| {
            if event == "before_exchange" {
                let file = stage.join("app.bin");
                let _ = fs::set_permissions(&file, fs::Permissions::from_mode(0o644));
            }
        };
        let err = restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).unwrap_err();
        assert!(err.contains("permissions") || err.contains("changed"), "{err}");
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"old");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn restore_disk_full_style_write_failure_preserves_live() {
        let root = temp_root("restore-fail");
        let live = make_live(&root, &[("app.bin", b"old")]);
        let backup = root.join("backup");
        create_backup(&live, &backup, "1.4.0").unwrap();
        let hook = |event: &str, src: &Path| {
            if event == "before_copy_file" {
                // Simulate the destination path being unusable: make the
                // backup source unreadable mid-flight (chmod 000) so copy fails.
                let _ = fs::set_permissions(src, fs::Permissions::from_mode(0o000));
            }
        };
        assert!(restore_backup_inner(&backup, &live, "1.5.0", Some(&hook)).is_err());
        assert_eq!(fs::read(live.join("app.bin")).unwrap(), b"old");
        let _ = fs::set_permissions(backup.join("files/app.bin"), fs::Permissions::from_mode(0o600));
        let stages: Vec<_> = fs::read_dir(&root)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().starts_with(".restore-stage-"))
            .collect();
        assert!(stages.is_empty());
        let _ = fs::remove_dir_all(&root);
    }
}
