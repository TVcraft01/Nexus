//! Voice language on the PC: mapping to Piper voices and whisper models,
//! on-demand downloads, and small status messages for Settings.
//!
//! The chosen language is saved under the same shared-preferences key the
//! phone uses (`nexus.voice.language`), so one setting covers listening and
//! speaking. Piper voices live in `~/.local/share/piper`, whisper models in
//! `~/.local/share/whisper`; both are downloaded only when needed and reused
//! after the first download.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::process::Stdio;
use std::time::Duration;

use sha2::{Digest, Sha256};

/// shared_preferences key, same as the Flutter app's VoiceSettings.key.
pub const PREF_KEY: &str = "nexus.voice.language";
pub const DEFAULT_TAG: &str = "en-US";
pub const WHISPER_ENGLISH_MODEL: &str = "ggml-base.en-q5_1.bin";
pub const WHISPER_MULTILINGUAL_MODEL: &str = "ggml-base-q5_1.bin";

const PIPER_BASE_URL: &str = "https://huggingface.co/rhasspy/piper-voices/resolve/main";
const WHISPER_BASE_URL: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PiperVoiceSpec {
    /// File stem, e.g. `fr_FR-siwis-medium`.
    pub name: &'static str,
    /// Path under the Piper voices repository, without extension.
    pub remote_path: &'static str,
    /// Exact ONNX bytes and SHA-256 from the pinned repository revision.
    pub onnx_bytes: u64,
    pub onnx_sha256: &'static str,
    /// Exact config bytes and SHA-256 before any local sanitising.
    pub json_bytes: u64,
    pub json_sha256: &'static str,
}

const WHISPER_ENGLISH_BYTES: u64 = 59_721_011;
const WHISPER_ENGLISH_SHA256: &str =
    "4baf70dd0d7c4247ba2b81fafd9c01005ac77c2f9ef064e00dcf195d0e2fdd2f";
const WHISPER_MULTILINGUAL_BYTES: u64 = 59_707_625;
const WHISPER_MULTILINGUAL_SHA256: &str =
    "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VoiceLanguage {
    pub tag: &'static str,
    pub label: &'static str,
    pub english: &'static str,
    pub piper: Option<PiperVoiceSpec>,
    pub whisper_code: &'static str,
}

const fn spec(
    name: &'static str,
    remote_path: &'static str,
    onnx_bytes: u64,
    onnx_sha256: &'static str,
    json_bytes: u64,
    json_sha256: &'static str,
) -> Option<PiperVoiceSpec> {
    Some(PiperVoiceSpec {
        name,
        remote_path,
        onnx_bytes,
        onnx_sha256,
        json_bytes,
        json_sha256,
    })
}

/// Same list and order as the phone's `kVoiceLanguages`.
pub const LANGUAGES: &[VoiceLanguage] = &[
    VoiceLanguage {
        tag: "en-US",
        label: "English (US)",
        english: "English",
        piper: spec(
            "en_US-lessac-high",
            "en/en_US/lessac/high/en_US-lessac-high",
            113_895_201,
            "4cabf7c3a638017137f34a1516522032d4fe3f38228a843cc9b764ddcbcd9e09",
            4_883,
            "db42b97d9859f257bc1561b8ed980e7fb2398402050a74ddd6cbec931a92412f",
        ),
        whisper_code: "en",
    },
    VoiceLanguage {
        tag: "en-GB",
        label: "English (UK)",
        english: "English",
        piper: spec(
            "en_GB-alba-medium",
            "en/en_GB/alba/medium/en_GB-alba-medium",
            63_221_984,
            "1f9da809b6da1ef4190bb5dd6cce4f4af803274539e9cf9e0693085150bac3d7",
            6_295,
            "ed4b1f015a8aae5eb26d4bdeed7b712c660f5698a0dd954aa6df9c8be60b900b",
        ),
        whisper_code: "en",
    },
    VoiceLanguage {
        tag: "fr-FR",
        label: "Français",
        english: "French",
        piper: spec(
            "fr_FR-siwis-medium",
            "fr/fr_FR/siwis/medium/fr_FR-siwis-medium",
            63_221_984,
            "b1d946fd68d0347155fa59bce0a018924abbef3c1561181db45ca463d83963ef",
            6_369,
            "3b3efdbcdcae930c40d8255527170ec5c87bf05e510b67f53d75fd028df40f43",
        ),
        whisper_code: "fr",
    },
    VoiceLanguage {
        tag: "es-ES",
        label: "Español",
        english: "Spanish",
        piper: spec(
            "es_ES-davefx-medium",
            "es/es_ES/davefx/medium/es_ES-davefx-medium",
            63_221_984,
            "d2c9224e122321aac3c33343957fff4d0f465226cb74c66b0f520ca3f8c0dd07",
            6_175,
            "7d82d069eccca0f87963bd23c33166fe1ef6d24a6b231543931bfe692397f256",
        ),
        whisper_code: "es",
    },
    VoiceLanguage {
        tag: "de-DE",
        label: "Deutsch",
        english: "German",
        piper: spec(
            "de_DE-thorsten-medium",
            "de/de_DE/thorsten/medium/de_DE-thorsten-medium",
            63_221_984,
            "fd270eb3d1ebf91d763f8a0f949b1b1bebdfefaea18c3aaf8577dd34536e064f",
            6_455,
            "e5bb7410dcbbcc0be6f4544f6bc66612b315ab5cb3099ec44bb46d860bc7cca9",
        ),
        whisper_code: "de",
    },
    VoiceLanguage {
        tag: "it-IT",
        label: "Italiano",
        english: "Italian",
        piper: spec(
            "it_IT-paola-medium",
            "it/it_IT/paola/medium/it_IT-paola-medium",
            63_221_984,
            "f9b8658aa8c01f8280aa88488f6e7643a639b6225a81514c40440a01f6364a20",
            6_114,
            "10e46e8534dd2d4051f1534ba6542f189f854454acea44a6d45ff464a83260fa",
        ),
        whisper_code: "it",
    },
    VoiceLanguage {
        tag: "pt-BR",
        label: "Português (Brasil)",
        english: "Portuguese",
        piper: spec(
            "pt_BR-faber-medium",
            "pt/pt_BR/faber/medium/pt_BR-faber-medium",
            63_221_984,
            "75e913eb463db0b6ac7ddf68d3e4c9ac19ace36dc3b710a81039b448352b8ffc",
            6_257,
            "6b6801319e5a70aa4d75c63343515f55d1cd671ecd1ac511586bc16216812261",
        ),
        whisper_code: "pt",
    },
    VoiceLanguage {
        tag: "hi-IN",
        label: "हिन्दी",
        english: "Hindi",
        piper: spec(
            "hi_IN-pratham-medium",
            "hi/hi_IN/pratham/medium/hi_IN-pratham-medium",
            63_516_050,
            "169964b0871667f6793416d4b35e97357a68ba1ad01df8580c28048989ee7693",
            4_970,
            "b68edd2cd7950dd436314013b7cd12e9699e5a3f6fe5af5af94294cf6aa7b9fd",
        ),
        whisper_code: "hi",
    },
    VoiceLanguage {
        tag: "ar-SA",
        label: "العربية",
        english: "Arabic",
        piper: spec(
            "ar_JO-kareem-medium",
            "ar/ar_JO/kareem/medium/ar_JO-kareem-medium",
            63_221_984,
            "4b8adef5312e5fce20abb2b10a2426f423b83a662e1dbb32aa12127a4af38bca",
            6_084,
            "09f4f2134f392f7bd006708252bead7e0b836c51d368df0133dbd0f8efce3f22",
        ),
        whisper_code: "ar",
    },
    VoiceLanguage {
        tag: "zh-CN",
        label: "中文 (简体)",
        english: "Chinese",
        piper: spec(
            "zh_CN-huayan-medium",
            "zh/zh_CN/huayan/medium/zh_CN-huayan-medium",
            63_201_294,
            "9929917bf8cabb26fd528ea44d3a6699c11e87317a14765312420be230be0f3d",
            4_822,
            "d521dc45504a8ccc99e325822b35946dd701840bfb07e3dbb31a40929ed6a82b",
        ),
        whisper_code: "zh",
    },
    VoiceLanguage {
        tag: "ja-JP",
        label: "日本語",
        english: "Japanese",
        piper: spec(
            "ja_JP-kokoro-medium",
            "ja/ja_JP/kokoro/medium/ja_JP-kokoro-medium",
            63_221_984,
            "7212b8a3da662970fe3780f76b9c7a3e385a329914140a5c7102eee6a1c35742",
            5_994,
            "c4ba02362ef8b2dd13ce5b61faefa8c944a9a7fa9eef0d0f0302b242ee836e11",
        ),
        whisper_code: "ja",
    },
];

/// Finds a language by full tag or by primary language code.
pub fn find_by_tag(tag: &str) -> Option<&'static VoiceLanguage> {
    let trimmed = tag.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(exact) = LANGUAGES
        .iter()
        .find(|language| language.tag.eq_ignore_ascii_case(trimmed))
    {
        return Some(exact);
    }
    let primary = trimmed
        .split(['-', '_'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if primary.is_empty() {
        return None;
    }
    LANGUAGES.iter().find(|language| {
        language
            .tag
            .split('-')
            .next()
            .unwrap_or("")
            .eq_ignore_ascii_case(&primary)
    })
}

/// Resolves a tag to a supported language, falling back to English.
pub fn resolve_tag(tag: &str) -> &'static VoiceLanguage {
    find_by_tag(tag).unwrap_or(&LANGUAGES[0])
}

pub fn display_label(tag: &str) -> String {
    match find_by_tag(tag) {
        Some(language) => language.label.to_string(),
        None => format!("Unknown ({})", tag.trim()),
    }
}

pub fn english_name(tag: &str) -> &'static str {
    find_by_tag(tag).map(|l| l.english).unwrap_or("English")
}

pub fn piper_voice_for_tag(tag: &str) -> Option<&'static PiperVoiceSpec> {
    find_by_tag(tag).and_then(|language| language.piper.as_ref())
}

/// Clear error for a language without a mapped Piper voice.
pub fn piper_voice_for_tag_or_error(tag: &str) -> Result<&'static PiperVoiceSpec, String> {
    if let Some(language) = find_by_tag(tag) {
        return language.piper.as_ref().ok_or_else(|| {
            format!("No Piper voice for language {} yet", language.tag)
        });
    }
    Err(format!("No Piper voice for language \"{}\" yet", tag.trim()))
}

pub fn whisper_code(tag: &str) -> &'static str {
    match find_by_tag(tag) {
        Some(language) => language.whisper_code,
        None => "en",
    }
}

pub fn is_english(tag: &str) -> bool {
    whisper_code(tag) == "en"
}

/// English keeps base.en; every other language uses the multilingual model.
pub fn whisper_model_file_for_tag(tag: &str) -> &'static str {
    if is_english(tag) {
        WHISPER_ENGLISH_MODEL
    } else {
        WHISPER_MULTILINGUAL_MODEL
    }
}

fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn data_home() -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".local").join("share"))
}

pub fn piper_dir() -> PathBuf {
    data_home().join("piper")
}

pub fn whisper_dir() -> PathBuf {
    data_home().join("whisper")
}

fn piper_cache_paths(spec: &PiperVoiceSpec) -> (PathBuf, PathBuf) {
    let dir = piper_dir();
    (
        dir.join(format!("{}.onnx", spec.name)),
        dir.join(format!("{}.onnx.json", spec.name)),
    )
}

/// Local `.onnx` model and its `.onnx.json` config for a voice. When the
/// writable cache holds a verified copy, this returns the read-only snapshot
/// that the engine must load. A missing or bad cache returns a path that is
/// not a file, so no caller can fall back to loading the writable cache.
pub fn piper_voice_paths(spec: &PiperVoiceSpec) -> (PathBuf, PathBuf) {
    let (onnx, json) = piper_cache_paths(spec);
    (
        verified_load_path(&onnx, spec.onnx_bytes, spec.onnx_sha256),
        verified_load_path(&json, spec.json_bytes, spec.json_sha256),
    )
}

fn sha256_file(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Some(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

type VerifyStamp = (u64, u128, u128, u64, String);

fn verified_cache() -> &'static Mutex<HashMap<PathBuf, VerifyStamp>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, VerifyStamp>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// True only for a regular, non-symlink, non-sparse file of exactly
/// [expected_bytes]. A sparse file with the right apparent size is not a real
/// downloaded model.
pub fn strict_regular_file(path: &Path, expected_bytes: u64) -> bool {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return false;
    };
    let path_str = path.to_string_lossy();
    if path_str.starts_with("/proc") || path_str.starts_with("/sys") {
        return false;
    }
    if expected_bytes == 0 || !meta.file_type().is_file() || meta.len() != expected_bytes {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        // Hard links let another path pretend to be this file; refuse them too.
        if meta.nlink() != 1 {
            return false;
        }
        if meta.blocks().saturating_mul(512) < meta.len() {
            return false;
        }
    }
    true
}

/// True when [path] is a regular non-symlink non-sparse file of [expected_bytes]
/// whose SHA-256 is [expected_sha256]. Successful checks are cached by path,
/// size, mtime, ctime, blocks and expected hash so a status row stays cheap;
/// editing or replacing the file (even with the mtime put back) changes ctime
/// and forces a full re-hash, and a different expected hash never reuses a
/// cached yes.
pub fn verify_pinned_file(path: &Path, expected_bytes: u64, expected_sha256: &str) -> bool {
    if !strict_regular_file(path, expected_bytes) {
        return false;
    }
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return false;
    };
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    #[cfg(unix)]
    let (ctime, blocks) = {
        use std::os::unix::fs::MetadataExt;
        (
            (meta.ctime() as u128) * 1_000_000_000 + meta.ctime_nsec() as u128,
            meta.blocks(),
        )
    };
    #[cfg(not(unix))]
    let (ctime, blocks) = (0u128, 0u64);
    let stamp = (
        expected_bytes,
        mtime,
        ctime,
        blocks,
        expected_sha256.to_string(),
    );
    if let Ok(cache) = verified_cache().lock() {
        if cache.get(path) == Some(&stamp) {
            return true;
        }
    }
    if sha256_file(path).as_deref() != Some(expected_sha256) {
        return false;
    }
    // Only cache when the file is still a strict regular file and did not
    // change during the hash read (sparse, symlink, hardlink or swap).
    if !strict_regular_file(path, expected_bytes) {
        return false;
    }
    let Ok(after) = std::fs::symlink_metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    let after_ctime = {
        use std::os::unix::fs::MetadataExt;
        (after.ctime() as u128) * 1_000_000_000 + after.ctime_nsec() as u128
    };
    #[cfg(not(unix))]
    let after_ctime = 0u128;
    if after.len() != expected_bytes || after_ctime != ctime {
        return false;
    }
    if let Ok(mut cache) = verified_cache().lock() {
        cache.insert(path.to_path_buf(), stamp);
    }
    true
}

pub fn piper_voice_ready(spec: &PiperVoiceSpec) -> bool {
    let (onnx, json) = piper_cache_paths(spec);
    verify_pinned_file(&onnx, spec.onnx_bytes, spec.onnx_sha256)
        && verify_pinned_file(&json, spec.json_bytes, spec.json_sha256)
}

/// The bundled Piper binary requires every phoneme key to be one Unicode
/// codepoint. Newer voice configs include five multi-codepoint diphthong keys
/// (`aɪ`, `aʊ`, ...) that this Piper version rejects at load time. The
/// phonemizer already emits those sounds as single codepoints, so removing
/// the unused multi-codepoint keys makes the voice load cleanly. Writes only
/// when a key is removed.
pub fn sanitized_piper_config_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "voice.json".to_string());
    path.with_file_name(format!("{name}.sanitized"))
}

/// Builds the sanitised copy Piper loads, leaving the verified original file
/// untouched. Its pinned hash is checked before every run; mutating the
/// original would make a valid download look tampered on the next check.
pub fn prepare_piper_config(path: &Path) -> Result<PathBuf, String> {
    let raw = std::fs::read_to_string(path)
        .map_err(|e| format!("could not read {}: {e}", path.display()))?;
    if raw.len() > 128 * 1024 {
        return Err("voice config is too large".to_string());
    }
    let mut value: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("could not parse {}: {e}", path.display()))?;
    if let Some(map) = value
        .get_mut("phoneme_id_map")
        .and_then(|value| value.as_object_mut())
    {
        map.retain(|key, _| key.chars().count() == 1);
    }
    let text = serde_json::to_string(&value).map_err(|e| e.to_string())?;
    let sidecar = sanitized_piper_config_path(path);
    let tmp = sidecar.with_extension("sanitized.tmp");
    // A pre-existing symlink or special file at the temp path must never be
    // followed or overwritten; only a stale regular file is removed.
    if let Ok(meta) = std::fs::symlink_metadata(&tmp) {
        if !meta.file_type().is_file() || meta.file_type().is_symlink() {
            return Err("voice config temp path is not a regular file".to_string());
        }
        let _ = std::fs::remove_file(&tmp);
    }
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| e.to_string())?;
        if let Err(e) = file.write_all(text.as_bytes()) {
            let _ = std::fs::remove_file(&tmp);
            return Err(e.to_string());
        }
        let _ = file.sync_all();
    }
    crate::nexus::tighten_file(&tmp);
    std::fs::rename(&tmp, &sidecar).map_err(|e| e.to_string())?;
    crate::nexus::tighten_file(&sidecar);
    Ok(sidecar)
}

pub fn sanitize_piper_config(path: &Path) -> Result<(), String> {
    prepare_piper_config(path).map(|_| ())
}

pub fn piper_download_urls(spec: &PiperVoiceSpec) -> (String, String) {
    (
        format!("{PIPER_BASE_URL}/{}.onnx", spec.remote_path),
        format!("{PIPER_BASE_URL}/{}.onnx.json", spec.remote_path),
    )
}

fn whisper_cache_path(file: &str) -> PathBuf {
    whisper_dir().join(file)
}

/// Cache path for a Whisper model. Loading uses the verified read-only
/// snapshot ([`verified_load_path`]) when the cache verifies; otherwise this
/// is the cache path and callers must not load it.
pub fn whisper_model_path(file: &str) -> PathBuf {
    let cache = whisper_cache_path(file);
    match whisper_pin(file) {
        Some((bytes, sha)) => verified_load_path(&cache, bytes, sha),
        None => cache,
    }
}

fn whisper_pin(file: &str) -> Option<(u64, &'static str)> {
    match file {
        WHISPER_ENGLISH_MODEL => Some((WHISPER_ENGLISH_BYTES, WHISPER_ENGLISH_SHA256)),
        WHISPER_MULTILINGUAL_MODEL => {
            Some((WHISPER_MULTILINGUAL_BYTES, WHISPER_MULTILINGUAL_SHA256))
        }
        _ => None,
    }
}

pub fn whisper_model_ready(tag: &str) -> bool {
    let file = whisper_model_file_for_tag(tag);
    let Some((bytes, sha)) = whisper_pin(file) else {
        return false;
    };
    verify_pinned_file(&whisper_cache_path(file), bytes, sha)
}

pub fn whisper_download_url(file: &str) -> String {
    format!("{WHISPER_BASE_URL}/{file}")
}

/// Which model file and language code whisper-cli should use for a tag.
pub fn whisper_model_choice(tag: &str) -> (&'static str, &'static str) {
    (
        whisper_model_file_for_tag(tag),
        whisper_code(tag),
    )
}

fn status_map() -> &'static Mutex<HashMap<String, String>> {
    static MAP: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(HashMap::new()))
}

fn inflight() -> &'static Mutex<HashSet<String>> {
    static SET: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    SET.get_or_init(|| Mutex::new(HashSet::new()))
}

fn set_status(tag: &str, value: Option<String>) {
    if let Ok(mut map) = status_map().lock() {
        match value {
            Some(text) => {
                map.insert(tag.trim().to_string(), text);
            }
            None => {
                map.remove(tag.trim());
            }
        }
    }
}

/// Current download or error message for a language, if any.
pub fn status_for(tag: &str) -> Option<String> {
    status_map()
        .lock()
        .ok()
        .and_then(|map| map.get(tag.trim()).cloned())
}

pub fn any_in_progress() -> bool {
    inflight()
        .lock()
        .map(|set| !set.is_empty())
        .unwrap_or(false)
}

/// True when the Piper voice and whisper model this tag needs are on disk.
pub fn assets_ready(tag: &str) -> bool {
    let Some(language) = find_by_tag(tag) else {
        return false;
    };
    let voice_ready = language
        .piper
        .as_ref()
        .map(piper_voice_ready)
        .unwrap_or(false);
    let model_ready = language.whisper_code == "en" || whisper_model_ready(language.tag);
    voice_ready && model_ready
}

/// Extra free space required besides the asset itself, for filesystem
/// metadata and the rest of the app while a large voice/model downloads.
const DOWNLOAD_HEADROOM_BYTES: u64 = 16 * 1024 * 1024;

type FreeSpaceProbe = fn(&Path) -> Option<u64>;

thread_local! {
    static FREE_SPACE_PROBE: RefCell<Option<FreeSpaceProbe>> = const { RefCell::new(None) };
}

/// Test seam: replace the `df` probe used before a download on this test
/// thread only, so parallel tests cannot leak a fake disk into each other.
#[cfg(test)]
pub fn debug_set_free_space_probe(probe: Option<FreeSpaceProbe>) {
    FREE_SPACE_PROBE.with(|slot| {
        *slot.borrow_mut() = probe;
    });
}

/// Free bytes on the filesystem holding `directory`. A probe error is `None`,
/// which the downloader treats as unsafe on Unix rather than guessing.
pub fn available_space_bytes(directory: &Path) -> Option<u64> {
    let override_probe = FREE_SPACE_PROBE.with(|slot| *slot.borrow());
    if let Some(probe) = override_probe {
        return probe(directory);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        let output = std::process::Command::new("df")
            .args(["-Pk", "--"])
            .arg(directory)
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        let text = String::from_utf8(output.stdout).ok()?;
        let line = text
            .lines()
            .rev()
            .find(|line| !line.trim().is_empty())?;
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 4 {
            return None;
        }
        let kb: u64 = parts[3].parse().ok()?;
        kb.checked_mul(1024)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = directory;
        None
    }
}

fn remove_regular_file(path: &Path, what: &str) -> Result<(), String> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_file() => std::fs::remove_file(path)
            .map_err(|_| format!("could not clear the old {what}")),
        Ok(meta) if meta.file_type().is_symlink() => Err(format!(
            "refused {what}: path is a symlink"
        )),
        Ok(_) => Err(format!("refused {what}: path is not a regular file")),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(format!("could not inspect the old {what}")),
    }
}

fn snapshot_path_for(cache: &Path) -> PathBuf {
    let name = cache
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "asset".to_string());
    cache.with_file_name(format!("{name}.verified"))
}

fn remove_snapshot(snapshot: &Path) {
    if let Ok(meta) = std::fs::symlink_metadata(snapshot) {
        if meta.file_type().is_file() || meta.file_type().is_symlink() {
            let _ = std::fs::remove_file(snapshot);
        }
    }
}

fn snapshot_is_valid(snapshot: &Path, expected_bytes: u64, expected_sha256: &str) -> bool {
    if !strict_regular_file(snapshot, expected_bytes)
        || !verify_pinned_file(snapshot, expected_bytes, expected_sha256)
    {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let Ok(meta) = std::fs::symlink_metadata(snapshot) else {
            return false;
        };
        if meta.permissions().mode() & 0o777 != 0o400 {
            return false;
        }
    }
    true
}

fn copy_verified_snapshot(
    cache: &Path,
    expected_bytes: u64,
    expected_sha256: &str,
) -> Result<PathBuf, String> {
    if !strict_regular_file(cache, expected_bytes)
        || !verify_pinned_file(cache, expected_bytes, expected_sha256)
    {
        return Err("cached file did not match the pinned file".to_string());
    }
    let snapshot = snapshot_path_for(cache);
    if snapshot_is_valid(&snapshot, expected_bytes, expected_sha256)
        && strict_regular_file(cache, expected_bytes)
        && verify_pinned_file(cache, expected_bytes, expected_sha256)
    {
        return Ok(snapshot);
    }
    if let Ok(meta) = std::fs::symlink_metadata(&snapshot) {
        if meta.file_type().is_file() || meta.file_type().is_symlink() {
            let _ = std::fs::remove_file(&snapshot);
        } else {
            return Err("snapshot path is not a regular file".to_string());
        }
    }
    let mut src_options = std::fs::OpenOptions::new();
    src_options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        src_options.custom_flags(libc::O_NOFOLLOW);
    }
    let mut source = src_options
        .open(cache)
        .map_err(|_| "could not open the verified cache file".to_string())?;
    let source_meta = source
        .metadata()
        .map_err(|_| "could not read the verified cache metadata".to_string())?;
    if !source_meta.file_type().is_file() || source_meta.len() != expected_bytes {
        return Err("cache changed while opening it".to_string());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if source_meta.nlink() != 1 || source_meta.blocks().saturating_mul(512) < expected_bytes {
            return Err("cache is linked or sparse".to_string());
        }
    }
    let mut out_options = std::fs::OpenOptions::new();
    out_options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        out_options.mode(0o600);
    }
    let mut out = out_options
        .open(&snapshot)
        .map_err(|_| "could not create the read-only snapshot".to_string())?;
    let mut ok = false;
    let result = (|| -> Result<(), String> {
        let mut hasher = Sha256::new();
        let mut buf = [0u8; 64 * 1024];
        let mut copied: u64 = 0;
        loop {
            let n = source
                .read(&mut buf)
                .map_err(|_| "could not read the cache file".to_string())?;
            if n == 0 {
                break;
            }
            copied = copied.saturating_add(n as u64);
            if copied > expected_bytes {
                return Err("cache file grew while copying".to_string());
            }
            out.write_all(&buf[..n])
                .map_err(|_| "could not write the snapshot".to_string())?;
            hasher.update(&buf[..n]);
        }
        out.flush()
            .map_err(|_| "could not flush the snapshot".to_string())?;
        if copied != expected_bytes {
            return Err("cache file changed size while copying".to_string());
        }
        let digest: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
        if digest != expected_sha256 {
            return Err("cache hash changed while copying".to_string());
        }
        if !strict_regular_file(cache, expected_bytes)
            || !verify_pinned_file(cache, expected_bytes, expected_sha256)
        {
            return Err("cache changed during snapshot".to_string());
        }
        if !strict_regular_file(&snapshot, expected_bytes)
            || sha256_file(&snapshot).as_deref() != Some(expected_sha256)
        {
            return Err("snapshot did not match the pinned file".to_string());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&snapshot, std::fs::Permissions::from_mode(0o400))
                .map_err(|_| "could not make the snapshot read-only".to_string())?;
        }
        if !snapshot_is_valid(&snapshot, expected_bytes, expected_sha256) {
            return Err("snapshot is not a private read-only copy".to_string());
        }
        ok = true;
        Ok(())
    })();
    drop(out);
    if result.is_err() || !ok {
        remove_snapshot(&snapshot);
    }
    result.map(|_| snapshot)
}

/// Returns a read-only (0400) snapshot of a verified cache file. The cache is
/// checked again on every call; if it was swapped after an earlier check or
/// snapshot, the old snapshot is removed and this returns an error. Callers
/// load the returned path, never the writable cache path.
pub fn verified_snapshot(
    cache: &Path,
    expected_bytes: u64,
    expected_sha256: &str,
) -> Result<PathBuf, String> {
    let snapshot = snapshot_path_for(cache);
    match copy_verified_snapshot(cache, expected_bytes, expected_sha256) {
        Ok(path) => Ok(path),
        Err(error) => {
            remove_snapshot(&snapshot);
            Err(error)
        }
    }
}

/// The path a loader should use: the verified read-only snapshot when the
/// cache verifies, the cache path when there is no cache yet, and a missing
/// snapshot path when a cache exists but fails verification.
fn verified_load_path(cache: &Path, expected_bytes: u64, expected_sha256: &str) -> PathBuf {
    let snapshot = snapshot_path_for(cache);
    match std::fs::symlink_metadata(cache) {
        Ok(_) => match verified_snapshot(cache, expected_bytes, expected_sha256) {
            Ok(path) => path,
            Err(_) => snapshot,
        },
        Err(_) => cache.to_path_buf(),
    }
}

fn download_file(
    url: &str,
    dest: &Path,
    expected_bytes: u64,
    expected_sha256: &str,
) -> Result<(), String> {
    match std::fs::symlink_metadata(dest) {
        Ok(meta) if meta.file_type().is_file() => {
            if verify_pinned_file(dest, expected_bytes, expected_sha256) {
                return Ok(());
            }
            let _ = std::fs::remove_file(dest);
        }
        Ok(_) => return Err("download target is not a regular file".to_string()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err("could not inspect the download target".to_string()),
    }
    let parent = dest.parent().unwrap_or_else(|| Path::new("."));
    crate::nexus::ensure_private_dir(parent)
        .map_err(|e| format!("could not create {}: {e}", parent.display()))?;
    let name = dest
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "download".to_string());
    let part = dest.with_file_name(format!("{name}.part"));
    remove_regular_file(&part, "download part")?;
    let needed = expected_bytes.saturating_add(DOWNLOAD_HEADROOM_BYTES);
    let free = available_space_bytes(parent);
    let space_reported = cfg!(any(target_os = "linux", target_os = "macos"));
    if (space_reported && free.is_none()) || free.is_some_and(|bytes| bytes < needed) {
        return Err(format!("not enough free space for {name}"));
    }
    let max_size = expected_bytes.to_string();
    let mut child = std::process::Command::new("curl")
        .args([
            "-L",
            "--fail",
            "--silent",
            "--show-error",
            "--retry",
            "2",
            "--max-filesize",
            &max_size,
            url,
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("could not start curl: {e}"))?;
    let mut out_options = std::fs::OpenOptions::new();
    out_options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        out_options.mode(0o600);
    }
    let mut file = match out_options.open(&part) {
        Ok(file) => file,
        Err(_) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("could not create the download part for {name}"));
        }
    };
    let mut hasher = Sha256::new();
    let mut written: u64 = 0;
    let mut too_big = false;
    let result = (|| -> Result<(), String> {
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| format!("download failed for {name}"))?;
        let mut buf = [0u8; 64 * 1024];
        loop {
            let n = stdout
                .read(&mut buf)
                .map_err(|_| format!("download failed for {name}"))?;
            if n == 0 {
                break;
            }
            written = written.saturating_add(n as u64);
            if written > expected_bytes {
                too_big = true;
                break;
            }
            file.write_all(&buf[..n])
                .map_err(|_| format!("could not save {name}"))?;
            hasher.update(&buf[..n]);
        }
        file.flush()
            .map_err(|_| format!("could not save {name}"))?;
        Ok(())
    })();
    drop(file);
    if too_big {
        let _ = child.kill();
    }
    let status = child.wait();
    if result.is_err() || too_big || !matches!(status, Ok(s) if s.success()) {
        let _ = std::fs::remove_file(&part);
        return Err(format!("download failed for {name}"));
    }
    if written != expected_bytes {
        let _ = std::fs::remove_file(&part);
        return Err(format!("download did not match the pinned file for {name}"));
    }
    let digest: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if !strict_regular_file(&part, expected_bytes)
        || sha256_file(&part).as_deref() != Some(expected_sha256)
        || digest != expected_sha256
    {
        let _ = std::fs::remove_file(&part);
        return Err(format!("download did not match the pinned file for {name}"));
    }
    crate::nexus::tighten_file(&part);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if std::fs::set_permissions(&part, std::fs::Permissions::from_mode(0o600)).is_err()
            || std::fs::symlink_metadata(&part)
                .map(|m| m.permissions().mode() & 0o777 != 0o600)
                .unwrap_or(true)
        {
            let _ = std::fs::remove_file(&part);
            return Err(format!("could not make the download private for {name}"));
        }
    }
    if std::fs::rename(&part, dest).is_err() {
        let _ = std::fs::remove_file(&part);
        return Err(format!("could not save {name}"));
    }
    if !strict_regular_file(dest, expected_bytes)
        || !verify_pinned_file(dest, expected_bytes, expected_sha256)
    {
        let _ = std::fs::remove_file(dest);
        remove_snapshot(&snapshot_path_for(dest));
        return Err(format!("saved file did not match the pinned file for {name}"));
    }
    Ok(())
}

/// Downloads the Piper voice and whisper model for a language, reporting
/// progress through [`status_for`]. Returns a clear error when a language has
/// no voice mapping.
pub fn ensure_assets_blocking(tag: &str) -> Result<(), String> {
    let Some(language) = find_by_tag(tag) else {
        let message = format!("No voice for language \"{}\" yet", tag.trim());
        set_status(tag, Some(message.clone()));
        return Err(message);
    };
    if language.piper.is_none() {
        let message = format!("No {} voice yet", language.english);
        set_status(language.tag, Some(message.clone()));
        return Err(message);
    }
    if language.piper.as_ref().is_some_and(|spec| !piper_voice_ready(spec)) {
        let spec = language.piper.as_ref().unwrap();
        set_status(
            language.tag,
            Some(format!("getting {} voice…", language.english)),
        );
        let (onnx_url, json_url) = piper_download_urls(spec);
        let (onnx_path, json_path) = piper_cache_paths(spec);
        download_file(
            &onnx_url,
            &onnx_path,
            spec.onnx_bytes,
            spec.onnx_sha256,
        )
        .and_then(|_| {
            download_file(&json_url, &json_path, spec.json_bytes, spec.json_sha256)
        })
        .map_err(|error| {
            let message = format!("Could not get {} voice: {error}", language.english);
            eprintln!("NEXUS language: {message}");
            message
        })?;
        if let Err(error) = prepare_piper_config(&json_path) {
            eprintln!("NEXUS language: could not prepare voice config: {error}");
        }
    }
    if language.whisper_code != "en" && !whisper_model_ready(language.tag) {
        set_status(
            language.tag,
            Some(format!("getting {} Whisper model…", language.english)),
        );
        let file = whisper_model_file_for_tag(language.tag);
        let (bytes, sha) = whisper_pin(file)
            .ok_or_else(|| format!("No pinned Whisper model for {file}"))?;
        download_file(
            &whisper_download_url(file),
            &whisper_cache_path(file),
            bytes,
            sha,
        )
        .map_err(|error| {
            let message = format!(
                "Could not get {} Whisper model: {error}",
                language.english
            );
            eprintln!("NEXUS language: {message}");
            message
        })?;
    }
    Ok(())
}

/// Starts a background download when the chosen language needs a voice or
/// model. Ready assets are cached on disk and never downloaded twice.
pub fn ensure_assets_async(tag: &str) {
    let trimmed = tag.trim();
    let Some(language) = find_by_tag(trimmed) else {
        let message = format!("No voice for language \"{trimmed}\" yet");
        set_status(trimmed, Some(message));
        return;
    };
    if assets_ready(language.tag) {
        set_status(language.tag, None);
        return;
    }
    if language.piper.is_none() {
        set_status(
            language.tag,
            Some(format!("No {} voice yet", language.english)),
        );
        return;
    }
    {
        let Ok(mut set) = inflight().lock() else {
            return;
        };
        if !set.insert(language.tag.to_string()) {
            return;
        }
    }
    set_status(
        language.tag,
        Some(format!("getting {} voice…", language.english)),
    );
    let tag_owned = language.tag.to_string();
    std::thread::Builder::new()
        .name("nexus-language".to_string())
        .spawn(move || {
            let result = ensure_assets_blocking(language.tag);
            match result {
                Ok(()) => {
                    set_status(&tag_owned, None);
                    let voice = language
                        .piper
                        .map(|spec| spec.name)
                        .unwrap_or("none");
                    println!(
                        "NEXUS language: ready tag={} voice={} whisper={}",
                        language.tag,
                        voice,
                        whisper_model_file_for_tag(language.tag)
                    );
                }
                Err(error) => {
                    set_status(&tag_owned, Some(error));
                }
            }
            if let Ok(mut set) = inflight().lock() {
                set.remove(&tag_owned);
            }
        })
        .ok();
}

/// Short status string for a language without starting a download.
pub fn refresh_status(tag: &str) -> Option<String> {
    if let Some(status) = status_for(tag) {
        return Some(status);
    }
    let language = find_by_tag(tag)?;
    if assets_ready(language.tag) {
        return None;
    }
    if language.piper.is_none() {
        return Some(format!("No {} voice yet", language.english));
    }
    if language.piper.as_ref().is_some_and(|spec| !piper_voice_ready(spec)) {
        return Some(format!("getting {} voice…", language.english));
    }
    if language.whisper_code != "en" && !whisper_model_ready(language.tag) {
        return Some(format!("getting {} Whisper model…", language.english));
    }
    None
}

/// Sleep helper used by the background downloader when retrying.
#[allow(dead_code)]
pub fn retry_pause() {
    std::thread::sleep(Duration::from_millis(150));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn language_list_matches_phone_and_maps_voices() {
        assert_eq!(LANGUAGES.len(), 11);
        assert_eq!(LANGUAGES[0].tag, "en-US");
        assert_eq!(
            piper_voice_for_tag("en-US").map(|s| s.name),
            Some("en_US-lessac-high")
        );
        assert_eq!(
            piper_voice_for_tag("fr-FR").map(|s| s.name),
            Some("fr_FR-siwis-medium")
        );
        assert_eq!(
            piper_voice_for_tag("en-GB").map(|s| s.name),
            Some("en_GB-alba-medium")
        );
        // Primary-code lookup accepts a bare tag too.
        assert_eq!(find_by_tag("fr").map(|l| l.tag), Some("fr-FR"));
        assert_eq!(find_by_tag("ja_JP").map(|l| l.tag), Some("ja-JP"));
        // Every offered language has a voice mapping.
        for language in LANGUAGES {
            assert!(language.piper.is_some(), "{} has no voice", language.tag);
        }
    }

    #[test]
    fn language_without_voice_has_clear_error() {
        assert!(find_by_tag("xx-XX").is_none());
        let error = piper_voice_for_tag_or_error("xx-XX").unwrap_err();
        assert!(error.contains("No Piper voice"), "error was {error}");
        assert!(piper_voice_for_tag("xx-XX").is_none());
    }

    #[test]
    fn whisper_model_selection_keeps_english_and_uses_multilingual_elsewhere() {
        assert_eq!(
            whisper_model_choice("en-US"),
            (WHISPER_ENGLISH_MODEL, "en")
        );
        assert_eq!(
            whisper_model_choice("en-GB"),
            (WHISPER_ENGLISH_MODEL, "en")
        );
        assert_eq!(
            whisper_model_choice("fr-FR"),
            (WHISPER_MULTILINGUAL_MODEL, "fr")
        );
        assert_eq!(
            whisper_model_choice("de-DE"),
            (WHISPER_MULTILINGUAL_MODEL, "de")
        );
        assert_eq!(
            whisper_model_choice("ja-JP"),
            (WHISPER_MULTILINGUAL_MODEL, "ja")
        );
        assert!(is_english("en-US"));
        assert!(!is_english("fr-FR"));
    }

    #[test]
    fn piper_paths_point_into_local_share_piper() {
        let spec = piper_voice_for_tag("fr-FR").unwrap();
        let (onnx, json) = piper_cache_paths(spec);
        assert_eq!(
            onnx.file_name().and_then(|n| n.to_str()),
            Some("fr_FR-siwis-medium.onnx")
        );
        assert_eq!(
            json.file_name().and_then(|n| n.to_str()),
            Some("fr_FR-siwis-medium.onnx.json")
        );
        assert_eq!(onnx.parent().and_then(|p| p.file_name()).and_then(|n| n.to_str()), Some("piper"));
        assert!(onnx.to_string_lossy().ends_with(".local/share/piper/fr_FR-siwis-medium.onnx"));
        let (_, _) = piper_download_urls(spec);
        let (onnx_url, json_url) = piper_download_urls(spec);
        assert!(onnx_url.ends_with("/fr/fr_FR/siwis/medium/fr_FR-siwis-medium.onnx"));
        assert!(json_url.ends_with(".onnx.json"));
    }

    #[test]
    fn piper_config_sanitizer_removes_only_multi_codepoint_keys() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "nexus-piper-config-test-{}-{nanos}.json",
            std::process::id()
        ));
        let original = serde_json::json!({
            "phoneme_id_map": {"a": [1], "aɪ": [161], "b": [2]},
            "other": 42
        });
        let original_text = serde_json::to_string(&original).unwrap();
        std::fs::write(&path, &original_text).unwrap();
        let sidecar = prepare_piper_config(&path).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original_text);
        let parsed: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&sidecar).unwrap()).unwrap();
        let map = parsed["phoneme_id_map"].as_object().unwrap();
        assert!(map.contains_key("a"));
        assert!(map.contains_key("b"));
        assert!(!map.contains_key("aɪ"));
        assert_eq!(parsed["other"], 42);
        // Running again leaves the verified original alone.
        prepare_piper_config(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(&sidecar);
    }

    #[test]
    fn pinned_file_requires_exact_size_and_hash() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "nexus-pinned-test-{}-{nanos}.bin",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&path);
        let payload = b"pinned-model-bytes";
        std::fs::write(&path, payload).unwrap();
        let sha = sha256_file(&path).unwrap();
        assert!(verify_pinned_file(&path, payload.len() as u64, &sha));

        // Same length, one byte changed.
        let mut changed = payload.to_vec();
        changed[0] = b'X';
        std::fs::write(&path, &changed).unwrap();
        assert!(!verify_pinned_file(&path, payload.len() as u64, &sha));

        // Truncated.
        std::fs::write(&path, &payload[..4]).unwrap();
        assert!(!verify_pinned_file(&path, payload.len() as u64, &sha));
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn r49_pinned_file_refuses_symlink_sparse_and_swap_after_check() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let base = std::env::temp_dir().join(format!(
            "nexus-r49-pinned-{}-{nanos}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&base).unwrap();
        let real = base.join("real.bin");
        let payload = b"pinned-model-bytes";
        std::fs::write(&real, payload).unwrap();
        let sha = sha256_file(&real).unwrap();
        assert!(verify_pinned_file(&real, payload.len() as u64, &sha));

        // Symlink to a valid file must be refused.
        let link = base.join("link.bin");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert!(!verify_pinned_file(&link, payload.len() as u64, &sha));

        // Swap same size after the check: the cached yes must not stick.
        let swapped = base.join("swap.bin");
        std::fs::write(&swapped, payload).unwrap();
        assert!(verify_pinned_file(&swapped, payload.len() as u64, &sha));
        let mut other = payload.to_vec();
        other[0] = b'X';
        std::fs::write(&swapped, &other).unwrap();
        assert!(!verify_pinned_file(&swapped, payload.len() as u64, &sha));

        // Sparse file with the right size is not accepted even with its hash.
        let sparse = base.join("sparse.bin");
        let f = std::fs::File::create(&sparse).unwrap();
        f.set_len(1024 * 1024).unwrap();
        drop(f);
        let sparse_sha = sha256_file(&sparse).unwrap();
        assert!(!verify_pinned_file(&sparse, 1024 * 1024, &sparse_sha));
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn whisper_paths_point_into_local_share_whisper() {
        let path = whisper_cache_path(WHISPER_MULTILINGUAL_MODEL);
        assert_eq!(
            path.file_name().and_then(|n| n.to_str()),
            Some("ggml-base-q5_1.bin")
        );
        assert!(path.to_string_lossy().ends_with(".local/share/whisper/ggml-base-q5_1.bin"));
        assert!(whisper_download_url(WHISPER_MULTILINGUAL_MODEL)
            .ends_with("/ggerganov/whisper.cpp/resolve/main/ggml-base-q5_1.bin")
            || whisper_download_url(WHISPER_MULTILINGUAL_MODEL)
                .ends_with("/ggml-base-q5_1.bin"));
    }
    fn r58_temp(name: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "nexus-r58-language-{name}-{}-{nanos}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn low_space(_: &Path) -> Option<u64> {
        Some(1024)
    }

    fn no_space(_: &Path) -> Option<u64> {
        None
    }

    fn huge_space(_: &Path) -> Option<u64> {
        Some(u64::MAX / 2)
    }

    #[test]
    fn r58_free_space_probe_reports_override_and_full_disk_leaves_nothing() {
        let base = r58_temp("space");
        let source = base.join("source.bin");
        let payload = b"language-download-payload-for-space";
        std::fs::write(&source, payload).unwrap();
        let sha = sha256_file(&source).unwrap();
        let dest = base.join("cache").join("voice.onnx");
        let url = format!("file://{}", source.display());
        debug_set_free_space_probe(Some(low_space));
        assert_eq!(available_space_bytes(&base), Some(1024));
        let err = download_file(&url, &dest, payload.len() as u64, &sha).unwrap_err();
        assert!(err.contains("free space"), "{err}");
        assert!(!dest.exists());
        assert!(!dest.with_file_name("voice.onnx.part").exists());
        debug_set_free_space_probe(Some(no_space));
        assert_eq!(available_space_bytes(&base), None);
        assert!(download_file(&url, &dest, payload.len() as u64, &sha).is_err());
        assert!(!dest.exists());
        assert!(!dest.with_file_name("voice.onnx.part").exists());
        debug_set_free_space_probe(None);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn r58_bad_hash_saves_nothing_and_never_returns_a_load_path() {
        let base = r58_temp("hash");
        let source = base.join("source.bin");
        let payload = b"the-right-payload";
        let wrong = b"the-wrong-payload";
        std::fs::write(&source, wrong).unwrap();
        let expected_sha = {
            let good = base.join("good.bin");
            std::fs::write(&good, payload).unwrap();
            sha256_file(&good).unwrap()
        };
        let dest = base.join("cache").join("voice.onnx");
        let url = format!("file://{}", source.display());
        debug_set_free_space_probe(Some(huge_space));
        let err = download_file(&url, &dest, payload.len() as u64, &expected_sha).unwrap_err();
        assert!(err.contains("pinned file"), "{err}");
        assert!(!dest.exists());
        assert!(!dest.with_file_name("voice.onnx.part").exists());
        let load = verified_load_path(&dest, payload.len() as u64, &expected_sha);
        assert!(!load.is_file());
        assert!(!snapshot_path_for(&dest).exists());
        debug_set_free_space_probe(None);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn r58_swapped_cache_is_refused_and_read_only_snapshot_is_not_loaded() {
        let base = r58_temp("swap");
        let cache = base.join("model.bin");
        let payload = b"verified-snapshot-payload-v1";
        let swapped = b"verified-snapshot-payload-v2";
        std::fs::write(&cache, payload).unwrap();
        let sha = sha256_file(&cache).unwrap();
        let snapshot = verified_snapshot(&cache, payload.len() as u64, &sha).unwrap();
        assert_eq!(snapshot, snapshot_path_for(&cache));
        assert_eq!(std::fs::read(&snapshot).unwrap(), payload);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::symlink_metadata(&snapshot)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o400);
            assert!(std::fs::OpenOptions::new()
                .write(true)
                .open(&snapshot)
                .is_err());
        }
        assert_eq!(
            verified_load_path(&cache, payload.len() as u64, &sha),
            snapshot
        );
        std::fs::write(&cache, swapped).unwrap();
        assert!(verified_snapshot(&cache, payload.len() as u64, &sha).is_err());
        let load = verified_load_path(&cache, payload.len() as u64, &sha);
        assert!(!load.is_file(), "swapped cache must not be loaded");
        assert!(!snapshot.exists(), "stale snapshot must not survive a swap");
        let _ = std::fs::remove_dir_all(&base);
    }

}
