//! Speaking Nexus's short lines on the PC.
//!
//! Speech output is behind [`SpeechBackend`]. On Linux the backend tries, in
//! order: local Piper (model in `~/.local/share/piper`) writing a temp wav and
//! playing it through the existing [`AudioBackend`] player, then `spd-say`,
//! then `espeak-ng`, then `espeak`, then silence. Other systems and systems
//! without a speech tool use [`SilentSpeech`]. The app starts ducking when
//! [`Speech::speak`] returns true and calls [`Speech::poll_finished`] each
//! frame to fade the music back up and let the microphone listen again.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::Arc;

use crate::ducking::AudioBackend;

pub trait SpeechBackend: Send + Sync {
    /// Starts speaking text. Returns true when speech actually started.
    fn start(&self, text: &str, done: Sender<()>) -> bool;
    /// Stops any speech in progress.
    fn stop(&self);
    /// Short name of the engine in use, for the Settings row.
    fn engine_label(&self) -> String {
        "Silent".to_string()
    }
    /// Sets the voice language tag (e.g. `fr-FR`).
    fn set_language(&self, _tag: &str) {}
}

/// Silent backend used by tests and unsupported systems.
pub struct SilentSpeech;
impl SpeechBackend for SilentSpeech {
    fn start(&self, _text: &str, _done: Sender<()>) -> bool {
        false
    }
    fn stop(&self) {}
    fn engine_label(&self) -> String {
        "Silent (no speech tool)".to_string()
    }
}

/// The speech engines, in fallback order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EngineKind {
    Piper,
    SpdSay,
    EspeakNg,
    Espeak,
    Silent,
}

impl EngineKind {
    pub fn name(self) -> &'static str {
        match self {
            EngineKind::Piper => "piper",
            EngineKind::SpdSay => "spd-say",
            EngineKind::EspeakNg => "espeak-ng",
            EngineKind::Espeak => "espeak",
            EngineKind::Silent => "silent",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct EngineAvailability {
    pub piper: bool,
    pub spd_say: bool,
    pub espeak_ng: bool,
    pub espeak: bool,
}

/// Pure fallback order: piper, spd-say, espeak-ng, espeak, then silent.
pub fn engine_fallback_order(available: EngineAvailability) -> Vec<EngineKind> {
    let mut order = Vec::new();
    if available.piper {
        order.push(EngineKind::Piper);
    }
    if available.spd_say {
        order.push(EngineKind::SpdSay);
    }
    if available.espeak_ng {
        order.push(EngineKind::EspeakNg);
    }
    if available.espeak {
        order.push(EngineKind::Espeak);
    }
    if order.is_empty() {
        order.push(EngineKind::Silent);
    }
    order
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PiperPick {
    pub voice: crate::language::PiperVoiceSpec,
    pub fallback: bool,
    pub error: Option<String>,
}

/// Picks the Piper voice for a language. When the matching voice is not on
/// disk (or the language has no voice), it falls back to the English default
/// and returns a clear error string explaining why.
pub fn pick_piper_voice(
    language: &str,
    is_ready: impl Fn(&crate::language::PiperVoiceSpec) -> bool,
) -> Option<PiperPick> {
    let english = crate::language::LANGUAGES[0].piper.unwrap();
    let fallback = |error: String, is_ready: &dyn Fn(&crate::language::PiperVoiceSpec) -> bool| {
        if is_ready(&english) {
            Some(PiperPick {
                voice: english,
                fallback: true,
                error: Some(error),
            })
        } else {
            None
        }
    };
    match crate::language::find_by_tag(language) {
        Some(lang) => match lang.piper {
            Some(spec) if is_ready(&spec) => Some(PiperPick {
                voice: spec,
                fallback: false,
                error: None,
            }),
            Some(_) => fallback(
                format!("No Piper voice for {} ready yet", lang.tag),
                &is_ready,
            ),
            None => fallback(
                format!("No Piper voice for {} yet", lang.tag),
                &is_ready,
            ),
        },
        None => fallback(
            format!("No Piper voice for language \"{}\" yet", language.trim()),
            &is_ready,
        ),
    }
}

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Private per-process folder for Piper's temporary speech wavs. The 0700
/// directory keeps other local users out even if the process dies mid-play.
pub fn temp_audio_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("nexus-speech-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    }
    purge_stale_speech_dirs();
    dir
}

fn private_temp_file(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
}

/// Removes abandoned per-process Piper temp folders older than one day.
pub fn purge_stale_speech_dirs() {
    let current = format!("nexus-speech-{}", std::process::id());
    let cutoff = std::time::SystemTime::now()
        .checked_sub(std::time::Duration::from_secs(24 * 60 * 60))
        .unwrap_or(std::time::UNIX_EPOCH);
    let Ok(entries) = std::fs::read_dir(std::env::temp_dir()) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name == current || !name.starts_with("nexus-speech-") {
            continue;
        }
        let old = entry.metadata().and_then(|m| m.modified()).map(|t| t < cutoff).unwrap_or(false);
        if old {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

/// Temp wav path used by Piper before it is played. Lives in the private temp
/// folder, never in the repo or in `~/.local`.
pub fn temp_wav_path(seq: u64) -> PathBuf {
    temp_audio_dir().join(format!("nexus-speech-{}-{seq}.wav", std::process::id()))
}

fn next_temp_wav() -> PathBuf {
    temp_wav_path(TEMP_SEQ.fetch_add(1, Ordering::Relaxed))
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

/// The Piper voice model. `NEXUS_PIPER_MODEL` can override it.
pub fn piper_model_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("NEXUS_PIPER_MODEL") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Some(path);
        }
    }
    let candidates = [
        data_home()
            .join("piper")
            .join("en_US-lessac-high.onnx"),
        home_dir()
            .join(".local/share/piper/en_US-lessac-high.onnx"),
    ];
    candidates.into_iter().find(|path| path.is_file())
}

/// Piper program: `~/.local/bin/piper`, then `piper` on PATH.
pub fn piper_bin_path() -> Option<PathBuf> {
    let local = home_dir().join(".local/bin/piper");
    if local.is_file() {
        return Some(local);
    }
    find_on_path("piper")
}

fn find_on_path(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .to_string_lossy()
        .split(':')
        .map(|dir| Path::new(dir).join(name))
        .find(|path| path.is_file())
}

fn voice_name(model: &Path) -> String {
    model
        .file_stem()
        .map(|stem| stem.to_string_lossy().to_string())
        .unwrap_or_else(|| "en_US-lessac-high".to_string())
}

#[cfg(target_os = "linux")]
mod platform {
    use super::{
        engine_fallback_order, find_on_path, next_temp_wav, pick_piper_voice, piper_bin_path,
        voice_name, AudioBackend, EngineAvailability, EngineKind, SpeechBackend,
    };
    use crate::language::PiperVoiceSpec;
    use std::fs;
    use std::io::Write;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};
    use std::sync::mpsc::Sender;
    use std::sync::{Arc, Mutex};

    pub struct LinuxSpeech {
        engines: Vec<EngineKind>,
        piper_bin: Option<PathBuf>,
        audio: Arc<dyn AudioBackend>,
        pid: Arc<Mutex<Option<u32>>>,
        wav: Arc<Mutex<Option<PathBuf>>>,
        language: Mutex<String>,
        logged_missing: Mutex<Option<String>>,
    }

    fn voice_ready(spec: &PiperVoiceSpec) -> bool {
        let (onnx, json) = crate::language::piper_voice_paths(spec);
        onnx.is_file() && json.is_file()
    }

    impl LinuxSpeech {
        pub fn new(audio: Arc<dyn AudioBackend>) -> Self {
            let piper_bin = piper_bin_path();
            let initial_language = crate::nexus::read_pref_string(crate::language::PREF_KEY)
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
                .unwrap_or_else(|| crate::language::DEFAULT_TAG.to_string());
            let pick = pick_piper_voice(&initial_language, voice_ready);
            let english_default = crate::language::find_by_tag(&initial_language)
                .map(|lang| lang.tag == "en-US")
                .unwrap_or(true);
            let env_model = if english_default {
                std::env::var_os("NEXUS_PIPER_MODEL")
                    .map(PathBuf::from)
                    .filter(|path| path.is_file())
            } else {
                None
            };
            let model = env_model.clone().or_else(|| {
                pick.as_ref().and_then(|pick| {
                    let (onnx, _) = crate::language::piper_voice_paths(&pick.voice);
                    onnx.is_file().then_some(onnx)
                })
            });
            if let Some(error) = pick.as_ref().and_then(|pick| pick.error.as_deref()) {
                eprintln!("NEXUS speech: {error}; using English voice");
            }
            let voice = if let Some(path) = env_model.as_deref() {
                voice_name(path)
            } else {
                pick.as_ref()
                    .map(|pick| pick.voice.name.to_string())
                    .unwrap_or_else(|| "en_US-lessac-high".to_string())
            };
            let available = EngineAvailability {
                piper: piper_bin.is_some() && model.is_some() && audio.has_playback(),
                spd_say: find_on_path("spd-say").is_some(),
                espeak_ng: find_on_path("espeak-ng").is_some(),
                espeak: find_on_path("espeak").is_some(),
            };
            let engines = engine_fallback_order(available);
            match engines.first().copied().unwrap_or(EngineKind::Silent) {
                EngineKind::Piper => println!(
                    "NEXUS speech: engine=piper voice={voice} language={initial_language}"
                ),
                other => println!("NEXUS speech: engine={}", other.name()),
            }
            Self {
                engines,
                piper_bin,
                audio,
                pid: Arc::new(Mutex::new(None)),
                wav: Arc::new(Mutex::new(None)),
                language: Mutex::new(initial_language),
                logged_missing: Mutex::new(None),
            }
        }

        fn current_language(&self) -> String {
            self.language
                .lock()
                .map(|guard| guard.clone())
                .unwrap_or_else(|_| crate::language::DEFAULT_TAG.to_string())
        }

        /// Model and config paths for the active voice, with English fallback.
        fn active_piper(&self) -> Option<(PathBuf, PathBuf)> {
            let tag = self.current_language();
            let english_default = crate::language::find_by_tag(&tag)
                .map(|lang| lang.tag == "en-US")
                .unwrap_or(true);
            if english_default {
                if let Some(path) = std::env::var_os("NEXUS_PIPER_MODEL")
                    .map(PathBuf::from)
                    .filter(|path| path.is_file())
                {
                    let config = PathBuf::from(format!("{}.json", path.display()));
                    return Some((path, config));
                }
            }
            let pick = pick_piper_voice(&tag, voice_ready)?;
            if let Some(error) = &pick.error {
                if let Ok(mut last) = self.logged_missing.lock() {
                    if last.as_deref() != Some(error.as_str()) {
                        eprintln!("NEXUS speech: {error}; using English voice");
                        *last = Some(error.clone());
                    }
                }
            } else if let Ok(mut last) = self.logged_missing.lock() {
                *last = None;
            }
            let (onnx, json) = crate::language::piper_voice_paths(&pick.voice);
            // The original config stays pinned and verified; Piper loads the
            // sanitised sidecar built from it.
            let config = crate::language::prepare_piper_config(&json).ok()?;
            onnx.is_file().then_some((onnx, config))
        }

        fn clear_pid(&self, old: u32) {
            let mut guard = self.pid.lock().unwrap();
            if *guard == Some(old) {
                *guard = None;
            }
        }

        fn start_piper(&self, text: &str, done: Sender<()>) -> bool {
            let (Some(bin), Some((model, config))) = (self.piper_bin.as_ref(), self.active_piper())
            else {
                return false;
            };
            let wav = next_temp_wav();
            let _ = fs::remove_file(&wav);
            let mut command = Command::new(bin);
            command.arg("--model").arg(&model);
            if config.is_file() {
                command.arg("--config").arg(&config);
            }
            let mut child = match command
                .arg("--output_file")
                .arg(&wav)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(child) => child,
                Err(_) => return false,
            };
            let pid = child.id();
            *self.pid.lock().unwrap() = Some(pid);
            *self.wav.lock().unwrap() = Some(wav.clone());

            let audio = self.audio.clone();
            let pid_shared = self.pid.clone();
            let wav_shared = self.wav.clone();
            let text = text.to_string();
            std::thread::spawn(move || {
                if let Some(mut stdin) = child.stdin.take() {
                    let _ = stdin.write_all(text.as_bytes());
                    let _ = stdin.write_all(b"\n");
                }
                let generated = child.wait().map(|s| s.success()).unwrap_or(false)
                    && fs::metadata(&wav).map(|m| m.len() > 44).unwrap_or(false);
                if generated {
                    super::private_temp_file(&wav);
                    let _ = audio.play_and_wait(&wav);
                }
                let _ = fs::remove_file(&wav);
                {
                    let mut guard = pid_shared.lock().unwrap();
                    if *guard == Some(pid) {
                        *guard = None;
                    }
                }
                {
                    let mut guard = wav_shared.lock().unwrap();
                    if guard.as_deref() == Some(wav.as_path()) {
                        *guard = None;
                    }
                }
                let _ = done.send(());
            });
            true
        }

        fn start_command(
            &self,
            cmd: &str,
            args: &[&str],
            text: &str,
            done: Sender<()>,
        ) -> bool {
            let mut child = match Command::new(cmd)
                .args(args)
                .arg(text)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(child) => child,
                Err(_) => return false,
            };
            let pid = child.id();
            *self.pid.lock().unwrap() = Some(pid);
            let pid_shared = self.pid.clone();
            std::thread::spawn(move || {
                let _ = child.wait();
                let mut guard = pid_shared.lock().unwrap();
                if *guard == Some(pid) {
                    *guard = None;
                }
                let _ = done.send(());
            });
            true
        }

        fn start_kind(&self, kind: EngineKind, text: &str, done: Sender<()>) -> bool {
            let tag = self.current_language();
            let code = crate::language::whisper_code(&tag);
            match kind {
                EngineKind::Piper => self.start_piper(text, done),
                EngineKind::SpdSay => {
                    self.start_command("spd-say", &["-w", "-l", code], text, done)
                }
                EngineKind::EspeakNg => {
                    self.start_command("espeak-ng", &["-s", "165", "-v", code], text, done)
                }
                EngineKind::Espeak => {
                    self.start_command("espeak", &["-s", "165", "-v", code], text, done)
                }
                EngineKind::Silent => false,
            }
        }
    }

    impl SpeechBackend for LinuxSpeech {
        fn start(&self, text: &str, done: Sender<()>) -> bool {
            let text = text.trim();
            if text.is_empty() {
                return false;
            }
            self.stop();
            for kind in self.engines.clone() {
                if self.start_kind(kind, text, done.clone()) {
                    return true;
                }
            }
            false
        }

        fn stop(&self) {
            if let Some(pid) = self.pid.lock().unwrap().take() {
                let _ = Command::new("kill").arg(pid.to_string()).status();
            }
            self.audio.stop_playback();
            if let Some(path) = self.wav.lock().unwrap().take() {
                let _ = fs::remove_file(path);
            }
        }

        fn engine_label(&self) -> String {
            match self.engines.first().copied().unwrap_or(EngineKind::Silent) {
                EngineKind::Piper => {
                    let tag = self.current_language();
                    let voice = pick_piper_voice(&tag, voice_ready)
                        .map(|pick| pick.voice.name.to_string())
                        .unwrap_or_else(|| "en_US-lessac-high".to_string());
                    format!("Piper ({voice})")
                }
                EngineKind::SpdSay => "spd-say".to_string(),
                EngineKind::EspeakNg => "espeak-ng".to_string(),
                EngineKind::Espeak => "espeak".to_string(),
                EngineKind::Silent => "Silent (no speech tool)".to_string(),
            }
        }

        fn set_language(&self, tag: &str) {
            if let Ok(mut guard) = self.language.lock() {
                *guard = tag.trim().to_string();
            }
        }
    }
}

/// Short description of the speech engine this PC would use now.
pub fn current_engine_label() -> String {
    current_engine_label_for(crate::language::DEFAULT_TAG)
}

/// Engine label for a chosen voice language, without starting speech.
pub fn current_engine_label_for(language: &str) -> String {
    #[cfg(target_os = "linux")]
    {
        let audio = crate::ducking::default_backend();
        let ready = |spec: &crate::language::PiperVoiceSpec| {
            let (onnx, json) = crate::language::piper_voice_paths(spec);
            onnx.is_file() && json.is_file()
        };
        let pick = pick_piper_voice(language, ready);
        let available = EngineAvailability {
            piper: piper_bin_path().is_some() && pick.is_some() && audio.has_playback(),
            spd_say: find_on_path("spd-say").is_some(),
            espeak_ng: find_on_path("espeak-ng").is_some(),
            espeak: find_on_path("espeak").is_some(),
        };
        let order = engine_fallback_order(available);
        match order.first().copied().unwrap_or(EngineKind::Silent) {
            EngineKind::Piper => format!(
                "Piper ({})",
                pick.as_ref()
                    .map(|pick| pick.voice.name)
                    .unwrap_or("en_US-lessac-high")
            ),
            EngineKind::SpdSay => "spd-say".to_string(),
            EngineKind::EspeakNg => "espeak-ng".to_string(),
            EngineKind::Espeak => "espeak".to_string(),
            EngineKind::Silent => "Silent (no speech tool)".to_string(),
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = language;
        "Silent (no speech tool)".to_string()
    }
}

pub struct Speech {
    backend: Box<dyn SpeechBackend>,
    rx: Receiver<()>,
    tx: Sender<()>,
    speaking: bool,
}

impl Speech {
    pub fn new() -> Self {
        Self::new_with_audio(crate::ducking::default_backend())
    }

    pub fn new_with_audio(audio: Arc<dyn AudioBackend>) -> Self {
        #[cfg(target_os = "linux")]
        let backend: Box<dyn SpeechBackend> = Box::new(platform::LinuxSpeech::new(audio));
        #[cfg(not(target_os = "linux"))]
        let backend: Box<dyn SpeechBackend> = {
            let _ = audio;
            Box::new(SilentSpeech)
        };
        let (tx, rx) = mpsc::channel();
        Self {
            backend,
            rx,
            tx,
            speaking: false,
        }
    }

    pub fn with_backend(backend: Box<dyn SpeechBackend>) -> Self {
        let (tx, rx) = mpsc::channel();
        Self {
            backend,
            rx,
            tx,
            speaking: false,
        }
    }

    pub fn engine_label(&self) -> String {
        self.backend.engine_label()
    }

    /// Tells the speech engine which language voice to use.
    pub fn set_language(&self, tag: &str) {
        self.backend.set_language(tag);
    }

    /// True while a spoken line is playing.
    pub fn is_speaking(&self) -> bool {
        self.speaking
    }

    /// Starts speaking text. Returns true when speech started.
    pub fn speak(&mut self, text: &str) -> bool {
        if self.speaking {
            self.stop();
        }
        while self.rx.try_recv().is_ok() {}
        let started = self.backend.start(text, self.tx.clone());
        self.speaking = started;
        started
    }

    pub fn stop(&mut self) {
        self.backend.stop();
        self.speaking = false;
    }

    /// True on the frame speech finished (so the caller ends ducking).
    pub fn poll_finished(&mut self) -> bool {
        if !self.speaking {
            return false;
        }
        match self.rx.try_recv() {
            Ok(()) => {
                self.speaking = false;
                true
            }
            Err(_) => false,
        }
    }
}

impl Drop for Speech {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeSpeech;
    impl SpeechBackend for FakeSpeech {
        fn start(&self, _text: &str, done: Sender<()>) -> bool {
            let _ = done.send(());
            true
        }
        fn stop(&self) {}
        fn engine_label(&self) -> String {
            "fake".to_string()
        }
    }

    #[test]
    fn speaking_reports_start_and_finish() {
        let mut speech = Speech::with_backend(Box::new(FakeSpeech));
        assert!(speech.speak("hello"));
        assert!(speech.poll_finished());
        assert!(!speech.poll_finished());
        let mut silent = Speech::with_backend(Box::new(SilentSpeech));
        assert!(!silent.speak("hello"));
        assert!(!silent.poll_finished());
    }

    #[test]
    fn engine_fallback_order_is_piper_then_spd_say_then_espeak_then_silent() {
        let all = EngineAvailability {
            piper: true,
            spd_say: true,
            espeak_ng: true,
            espeak: true,
        };
        assert_eq!(
            engine_fallback_order(all),
            vec![
                EngineKind::Piper,
                EngineKind::SpdSay,
                EngineKind::EspeakNg,
                EngineKind::Espeak
            ]
        );
        assert_eq!(
            engine_fallback_order(EngineAvailability {
                spd_say: true,
                espeak_ng: true,
                ..Default::default()
            }),
            vec![EngineKind::SpdSay, EngineKind::EspeakNg]
        );
        assert_eq!(
            engine_fallback_order(EngineAvailability {
                espeak: true,
                ..Default::default()
            }),
            vec![EngineKind::Espeak]
        );
        assert_eq!(
            engine_fallback_order(EngineAvailability::default()),
            vec![EngineKind::Silent]
        );
    }

    #[test]
    fn piper_voice_pick_uses_language_voice_and_falls_back_when_missing() {
        let english = crate::language::piper_voice_for_tag("en-US").unwrap();
        let french = crate::language::piper_voice_for_tag("fr-FR").unwrap();
        // Ready French voice is used directly.
        let pick = pick_piper_voice("fr-FR", |spec| spec == french).unwrap();
        assert_eq!(pick.voice, *french);
        assert!(!pick.fallback);
        assert!(pick.error.is_none());
        // Missing French voice falls back to the English default with a clear error.
        let pick = pick_piper_voice("fr-FR", |spec| spec == english).unwrap();
        assert_eq!(pick.voice, *english);
        assert!(pick.fallback);
        assert!(pick
            .error
            .as_deref()
            .unwrap_or("")
            .contains("No Piper voice for fr-FR"));
        // Unknown language falls back with a clear error too.
        let pick = pick_piper_voice("xx-XX", |spec| spec == english).unwrap();
        assert_eq!(pick.voice, *english);
        assert!(pick.fallback);
        assert!(pick
            .error
            .as_deref()
            .unwrap_or("")
            .contains("No Piper voice for language"));
        // Nothing on disk means no Piper voice at all.
        assert!(pick_piper_voice("fr-FR", |_| false).is_none());
    }

    #[test]
    fn temp_wav_path_is_a_unique_wav_in_a_private_temp_dir() {
        let a = temp_wav_path(1);
        let b = temp_wav_path(2);
        let dir = temp_audio_dir();
        assert_eq!(a.parent(), Some(dir.as_path()));
        assert_eq!(a.extension().and_then(|e| e.to_str()), Some("wav"));
        assert!(a.file_name().unwrap().to_string_lossy().starts_with("nexus-speech-"));
        assert_ne!(a, b);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700, "speech temp dir must not be world-readable");
        }
    }

    #[cfg(unix)]
    #[test]
    fn r55_piper_wav_is_private_and_stale_speech_dirs_are_removed() {
        use std::os::unix::fs::PermissionsExt;
        let wav = temp_wav_path(77);
        std::fs::write(&wav, b"x").unwrap();
        super::private_temp_file(&wav);
        assert_eq!(std::fs::metadata(&wav).unwrap().permissions().mode() & 0o777, 0o600);
        let _ = std::fs::remove_file(&wav);

        let stale = std::env::temp_dir().join(format!("nexus-speech-r55-stale-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&stale);
        std::fs::create_dir_all(&stale).unwrap();
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 24 * 60 * 60);
        let _ = std::fs::File::open(&stale).unwrap().set_modified(old);
        purge_stale_speech_dirs();
        assert!(!stale.exists(), "stale speech folder must be removed");
    }
}
