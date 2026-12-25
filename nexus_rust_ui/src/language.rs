//! Voice language on the PC: mapping to Piper voices and whisper models,
//! on-demand downloads, and small status messages for Settings.
//!
//! The chosen language is saved under the same shared-preferences key the
//! phone uses (`nexus.voice.language`), so one setting covers listening and
//! speaking. Piper voices live in `~/.local/share/piper`, whisper models in
//! `~/.local/share/whisper`; both are downloaded only when needed and reused
//! after the first download.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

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
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VoiceLanguage {
    pub tag: &'static str,
    pub label: &'static str,
    pub english: &'static str,
    pub piper: Option<PiperVoiceSpec>,
    pub whisper_code: &'static str,
}

const fn spec(name: &'static str, remote_path: &'static str) -> Option<PiperVoiceSpec> {
    Some(PiperVoiceSpec { name, remote_path })
}

/// Same list and order as the phone's `kVoiceLanguages`.
pub const LANGUAGES: &[VoiceLanguage] = &[
    VoiceLanguage {
        tag: "en-US",
        label: "English (US)",
        english: "English",
        piper: spec("en_US-lessac-high", "en/en_US/lessac/high/en_US-lessac-high"),
        whisper_code: "en",
    },
    VoiceLanguage {
        tag: "en-GB",
        label: "English (UK)",
        english: "English",
        piper: spec("en_GB-alba-medium", "en/en_GB/alba/medium/en_GB-alba-medium"),
        whisper_code: "en",
    },
    VoiceLanguage {
        tag: "fr-FR",
        label: "Français",
        english: "French",
        piper: spec("fr_FR-siwis-medium", "fr/fr_FR/siwis/medium/fr_FR-siwis-medium"),
        whisper_code: "fr",
    },
    VoiceLanguage {
        tag: "es-ES",
        label: "Español",
        english: "Spanish",
        piper: spec("es_ES-davefx-medium", "es/es_ES/davefx/medium/es_ES-davefx-medium"),
        whisper_code: "es",
    },
    VoiceLanguage {
        tag: "de-DE",
        label: "Deutsch",
        english: "German",
        piper: spec(
            "de_DE-thorsten-medium",
            "de/de_DE/thorsten/medium/de_DE-thorsten-medium",
        ),
        whisper_code: "de",
    },
    VoiceLanguage {
        tag: "it-IT",
        label: "Italiano",
        english: "Italian",
        piper: spec("it_IT-paola-medium", "it/it_IT/paola/medium/it_IT-paola-medium"),
        whisper_code: "it",
    },
    VoiceLanguage {
        tag: "pt-BR",
        label: "Português (Brasil)",
        english: "Portuguese",
        piper: spec("pt_BR-faber-medium", "pt/pt_BR/faber/medium/pt_BR-faber-medium"),
        whisper_code: "pt",
    },
    VoiceLanguage {
        tag: "hi-IN",
        label: "हिन्दी",
        english: "Hindi",
        piper: spec(
            "hi_IN-pratham-medium",
            "hi/hi_IN/pratham/medium/hi_IN-pratham-medium",
        ),
        whisper_code: "hi",
    },
    VoiceLanguage {
        tag: "ar-SA",
        label: "العربية",
        english: "Arabic",
        piper: spec("ar_JO-kareem-medium", "ar/ar_JO/kareem/medium/ar_JO-kareem-medium"),
        whisper_code: "ar",
    },
    VoiceLanguage {
        tag: "zh-CN",
        label: "中文 (简体)",
        english: "Chinese",
        piper: spec("zh_CN-huayan-medium", "zh/zh_CN/huayan/medium/zh_CN-huayan-medium"),
        whisper_code: "zh",
    },
    VoiceLanguage {
        tag: "ja-JP",
        label: "日本語",
        english: "Japanese",
        piper: spec("ja_JP-kokoro-medium", "ja/ja_JP/kokoro/medium/ja_JP-kokoro-medium"),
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

/// Local `.onnx` model and its `.onnx.json` config for a voice.
pub fn piper_voice_paths(spec: &PiperVoiceSpec) -> (PathBuf, PathBuf) {
    let dir = piper_dir();
    (
        dir.join(format!("{}.onnx", spec.name)),
        dir.join(format!("{}.onnx.json", spec.name)),
    )
}

pub fn piper_voice_ready(spec: &PiperVoiceSpec) -> bool {
    let (onnx, json) = piper_voice_paths(spec);
    onnx.is_file()
        && onnx.metadata().map(|m| m.len() > 0).unwrap_or(false)
        && json.is_file()
}

/// The bundled Piper binary requires every phoneme key to be one Unicode
/// codepoint. Newer voice configs include five multi-codepoint diphthong keys
/// (`aɪ`, `aʊ`, ...) that this Piper version rejects at load time. The
/// phonemizer already emits those sounds as single codepoints, so removing
/// the unused multi-codepoint keys makes the voice load cleanly. Writes only
/// when a key is removed.
pub fn sanitize_piper_config(path: &Path) -> Result<(), String> {
    let raw = std::fs::read_to_string(path)
        .map_err(|e| format!("could not read {}: {e}", path.display()))?;
    let mut value: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("could not parse {}: {e}", path.display()))?;
    let Some(map) = value
        .get_mut("phoneme_id_map")
        .and_then(|value| value.as_object_mut())
    else {
        return Ok(());
    };
    let before = map.len();
    map.retain(|key, _| key.chars().count() == 1);
    if map.len() == before {
        return Ok(());
    }
    let text = serde_json::to_string(&value).map_err(|e| e.to_string())?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, text).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())
}

pub fn piper_download_urls(spec: &PiperVoiceSpec) -> (String, String) {
    (
        format!("{PIPER_BASE_URL}/{}.onnx", spec.remote_path),
        format!("{PIPER_BASE_URL}/{}.onnx.json", spec.remote_path),
    )
}

pub fn whisper_model_path(file: &str) -> PathBuf {
    whisper_dir().join(file)
}

pub fn whisper_model_ready(tag: &str) -> bool {
    let path = whisper_model_path(whisper_model_file_for_tag(tag));
    path.is_file() && path.metadata().map(|m| m.len() > 0).unwrap_or(false)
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

fn download_file(url: &str, dest: &Path) -> Result<(), String> {
    if dest.is_file() && dest.metadata().map(|m| m.len() > 0).unwrap_or(false) {
        return Ok(());
    }
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("could not create {}: {e}", parent.display()))?;
    }
    let name = dest
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "download".to_string());
    let part = dest.with_file_name(format!("{name}.part"));
    let _ = std::fs::remove_file(&part);
    let status = std::process::Command::new("curl")
        .args(["-L", "--fail", "--silent", "--show-error", "--retry", "2", "-o"])
        .arg(&part)
        .arg(url)
        .status()
        .map_err(|e| format!("could not start curl: {e}"))?;
    if !status.success() {
        let _ = std::fs::remove_file(&part);
        return Err(format!("download failed for {name}"));
    }
    if !part.metadata().map(|m| m.len() > 0).unwrap_or(false) {
        let _ = std::fs::remove_file(&part);
        return Err(format!("download was empty for {name}"));
    }
    std::fs::rename(&part, dest).map_err(|e| format!("could not save {name}: {e}"))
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
        let (onnx_path, json_path) = piper_voice_paths(spec);
        download_file(&onnx_url, &onnx_path)
            .and_then(|_| download_file(&json_url, &json_path))
            .map_err(|error| {
                let message = format!("Could not get {} voice: {error}", language.english);
                eprintln!("NEXUS language: {message}");
                message
            })?;
    }
    if let Some(spec) = language.piper.as_ref() {
        let (_, json_path) = piper_voice_paths(spec);
        if json_path.is_file() {
            sanitize_piper_config(&json_path).map_err(|error| {
                let message = format!(
                    "Could not prepare {} voice config: {error}",
                    language.english
                );
                eprintln!("NEXUS language: {message}");
                message
            })?;
        }
    }
    if language.whisper_code != "en" && !whisper_model_ready(language.tag) {
        set_status(
            language.tag,
            Some(format!("getting {} Whisper model…", language.english)),
        );
        let file = whisper_model_file_for_tag(language.tag);
        download_file(&whisper_download_url(file), &whisper_model_path(file)).map_err(|error| {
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
        let (onnx, json) = piper_voice_paths(spec);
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
        std::fs::write(&path, serde_json::to_string(&original).unwrap()).unwrap();
        sanitize_piper_config(&path).unwrap();
        let parsed: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let map = parsed["phoneme_id_map"].as_object().unwrap();
        assert!(map.contains_key("a"));
        assert!(map.contains_key("b"));
        assert!(!map.contains_key("aɪ"));
        assert_eq!(parsed["other"], 42);
        // Running again is a no-op.
        sanitize_piper_config(&path).unwrap();
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn whisper_paths_point_into_local_share_whisper() {
        let path = whisper_model_path(WHISPER_MULTILINGUAL_MODEL);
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
}
