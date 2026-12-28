//! Local speech input on the PC with whisper.cpp.
//!
//! The microphone is captured in short 16 kHz mono chunks with `pw-record` (or
//! `arecord`), a simple RMS energy gate drops silence, and `whisper-cli` runs
//! with one thread. Recognized text goes back to the app, which feeds it into
//! the same `pc_voice` router as phone-forwarded commands.
//!
//! Capture stops while Nexus speaks and for 300 ms after, so the microphone
//! does not hear Nexus's own voice. Tests can replace the whisper backend
//! through [`RecognizerBackend`].

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Length of one microphone chunk.
pub const CHUNK_DURATION: Duration = Duration::from_secs(4);
/// Capture stays off this long after speech finishes.
pub const SPEECH_TAIL: Duration = Duration::from_millis(300);
/// RMS energy (0.0..=1.0) below which a chunk is treated as silence.
pub const ENERGY_GATE: f32 = 0.012;
/// The model installed under `~/.local/share/whisper`.
pub const WHISPER_MODEL_FILE: &str = "ggml-base.en-q5_1.bin";
/// Label for the default source choice in Settings.
pub const AUTO_SOURCE_LABEL: &str = "Auto (system default)";
/// `state.json` key for the chosen input source (empty means auto).
pub const PC_MIC_SOURCE_KEY: &str = "pcMicrophoneSource";
/// RMS floor and full-scale level for the Settings input meter.
pub const METER_FLOOR_RMS: f32 = 0.006;
pub const METER_FULL_RMS: f32 = 0.20;
/// The Settings meter stops when it is not touched for this long.
pub const METER_IDLE: Duration = Duration::from_millis(1200);

/// One input source from the system audio stack.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AudioSource {
    /// PulseAudio/PipeWire source name, used for `pw-record --target`.
    pub id: String,
    /// Friendly name shown in Settings.
    pub label: String,
}

fn friendly_source_name(id: &str) -> String {
    let tail = id.rsplit('.').next().unwrap_or(id);
    let cleaned = tail.replace("__", " ").replace('_', " ");
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        id.to_string()
    } else {
        cleaned.to_string()
    }
}

fn pretty_source_label(label: &str, id: &str) -> String {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return friendly_source_name(id);
    }
    if trimmed.chars().count() <= 44 {
        return trimmed.to_string();
    }
    // Long hardware descriptions end with the useful part after the last
    // ")": "... (HD Audio) Stereo Microphone" -> "Stereo Microphone".
    if let Some((_, tail)) = trimmed.rsplit_once(") ") {
        let tail = tail.trim();
        if !tail.is_empty() && tail.chars().count() <= 44 {
            return tail.to_string();
        }
    }
    trimmed.to_string()
}

/// Short, readable detail line for a source (the tail of its ALSA/Pulse id).
pub fn source_detail(id: &str) -> String {
    friendly_source_name(id)
}

/// Parses `pactl list sources` into real capture sources. Monitor (loopback)
/// sources are skipped. Keeps the device order from the audio stack.
pub fn parse_pactl_sources(raw: &str) -> Vec<AudioSource> {
    let mut out: Vec<AudioSource> = Vec::new();
    let mut id = String::new();
    let mut label = String::new();
    let mut monitor = false;
    let flush = |id: &mut String, label: &mut String, monitor: &mut bool, out: &mut Vec<AudioSource>| {
        if !id.is_empty() && !*monitor && !id.ends_with(".monitor") {
            let pretty = pretty_source_label(label, id);
            out.push(AudioSource { id: id.clone(), label: pretty });
        }
        id.clear();
        label.clear();
        *monitor = false;
    };
    for line in raw.lines().chain(std::iter::once("")) {
        let text = line.trim();
        if text.is_empty() || text.starts_with("Source #") {
            flush(&mut id, &mut label, &mut monitor, &mut out);
            continue;
        }
        if let Some(value) = text.strip_prefix("Name:") {
            id = value.trim().to_string();
        } else if let Some(value) = text.strip_prefix("Description:") {
            label = value.trim().to_string();
        } else if let Some(value) = text.strip_prefix("Monitor of Sink:") {
            // Real capture sources also carry this line with "n/a"; only a
            // named sink means the source is a loopback monitor.
            let sink = value.trim();
            if !sink.is_empty() && sink != "n/a" {
                monitor = true;
            }
        } else if text.contains("device.class = \"monitor\"") {
            monitor = true;
        }
    }
    out
}

/// Lists real input sources from PipeWire/Pulse via `pactl`.
pub fn list_input_sources() -> Vec<AudioSource> {
    #[cfg(target_os = "linux")]
    {
        if let Ok(output) = std::process::Command::new("pactl")
            .args(["list", "sources"])
            .output()
        {
            if output.status.success() {
                let raw = String::from_utf8_lossy(&output.stdout);
                return parse_pactl_sources(&raw);
            }
        }
        Vec::new()
    }
    #[cfg(not(target_os = "linux"))]
    {
        Vec::new()
    }
}

/// Returns the chosen source when it still exists, otherwise `None` so the
/// caller falls back to the system default microphone.
pub fn resolve_capture_source(
    selected: Option<&str>,
    available: &[AudioSource],
) -> Option<String> {
    let selected = selected.map(str::trim).filter(|s| !s.is_empty())?;
    if available.iter().any(|source| source.id == selected) {
        Some(selected.to_string())
    } else {
        None
    }
}

/// Maps PCM RMS to a 0..=1 meter level on a log scale between the noise floor
/// and a loud speaking voice.
pub fn meter_level_from_rms(rms: f32) -> f32 {
    if !rms.is_finite() || rms <= METER_FLOOR_RMS {
        return 0.0;
    }
    let floor_db = 20.0 * METER_FLOOR_RMS.log10();
    let full_db = 20.0 * METER_FULL_RMS.log10();
    let db = 20.0 * rms.log10();
    ((db - floor_db) / (full_db - floor_db)).clamp(0.0, 1.0)
}

/// Smooths the meter level: fast attack when sound starts, slow release.
pub fn smooth_meter(previous: f32, target: f32) -> f32 {
    let previous = previous.clamp(0.0, 1.0);
    let target = target.clamp(0.0, 1.0);
    if target > previous {
        (previous + (target - previous) * 0.65).clamp(0.0, 1.0)
    } else {
        (previous + (target - previous) * 0.18).clamp(0.0, 1.0)
    }
}

pub trait RecognizerBackend: Send + Sync {
    fn available(&self) -> bool;
    fn model_name(&self) -> String;
    /// Transcribes a 16 kHz mono wav file into clean text.
    fn transcribe_wav(&self, wav: &Path) -> Result<String, String>;
    /// Transcribes with a chosen voice language tag (defaults to English).
    fn transcribe_with(&self, wav: &Path, _language: &str) -> Result<String, String> {
        self.transcribe_wav(wav)
    }
}

/// Stub used by tests and systems without whisper.cpp.
pub struct StubRecognizer;
impl RecognizerBackend for StubRecognizer {
    fn available(&self) -> bool {
        false
    }
    fn model_name(&self) -> String {
        "none".to_string()
    }
    fn transcribe_wav(&self, _wav: &Path) -> Result<String, String> {
        Err("whisper is not available".to_string())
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

fn find_on_path(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .to_string_lossy()
        .split(':')
        .map(|dir| Path::new(dir).join(name))
        .find(|path| path.is_file())
}

pub fn whisper_cli_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("NEXUS_WHISPER_CLI") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Some(path);
        }
    }
    let local = home_dir().join(".local/bin/whisper-cli");
    if local.is_file() {
        return Some(local);
    }
    find_on_path("whisper-cli")
}

pub fn whisper_model_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("NEXUS_WHISPER_MODEL") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Some(path);
        }
    }
    let candidates = [
        data_home().join("whisper").join(WHISPER_MODEL_FILE),
        home_dir().join(".local/share/whisper").join(WHISPER_MODEL_FILE),
    ];
    candidates.into_iter().find(|path| path.is_file())
}

/// Name shown in Settings, including the model file name.
pub fn model_label() -> String {
    model_label_for(crate::language::DEFAULT_TAG)
}

/// Model label for the chosen language: English keeps base.en, other
/// languages use the multilingual model.
pub fn model_label_for(language: &str) -> String {
    if crate::language::is_english(language) {
        return match whisper_model_path() {
            Some(path) => {
                let name = path
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| WHISPER_MODEL_FILE.to_string());
                let pretty = if name.contains("base.en") {
                    "Whisper base.en"
                } else if name.contains("small.en") {
                    "Whisper small.en"
                } else {
                    "Whisper"
                };
                format!("{pretty} ({name})")
            }
            None => "Whisper (model not installed)".to_string(),
        };
    }
    let file = crate::language::whisper_model_file_for_tag(language);
    let installed = crate::language::whisper_model_ready(language);
    if installed {
        format!("Whisper base multilingual ({file})")
    } else {
        format!("Whisper base multilingual ({file}, not downloaded)")
    }
}

/// whisper.cpp CLI backend.
pub struct WhisperRecognizer {
    cli: Option<PathBuf>,
    model: Option<PathBuf>,
    available: bool,
    model_name: String,
}

impl WhisperRecognizer {
    pub fn new() -> Self {
        Self::from_paths(whisper_cli_path(), whisper_model_path())
    }

    pub fn from_paths(cli: Option<PathBuf>, model: Option<PathBuf>) -> Self {
        let available = cli.as_ref().is_some_and(|p| p.is_file())
            && model.as_ref().is_some_and(|p| p.is_file());
        let model_name = model
            .as_ref()
            .and_then(|p| p.file_name())
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| WHISPER_MODEL_FILE.to_string());
        Self {
            cli,
            model,
            available,
            model_name,
        }
    }
}

impl Default for WhisperRecognizer {
    fn default() -> Self {
        Self::new()
    }
}

impl RecognizerBackend for WhisperRecognizer {
    fn available(&self) -> bool {
        self.available
    }

    fn model_name(&self) -> String {
        self.model_name.clone()
    }

    fn transcribe_wav(&self, wav: &Path) -> Result<String, String> {
        self.transcribe_with(wav, crate::language::DEFAULT_TAG)
    }

    fn transcribe_with(&self, wav: &Path, language: &str) -> Result<String, String> {
        if !self.available {
            return Err("whisper-cli or the model is missing".to_string());
        }
        let cli = self.cli.as_ref().unwrap();
        let (model_file, code) = crate::language::whisper_model_choice(language);
        let model = if crate::language::is_english(language) {
            self.model.clone()
        } else {
            Some(crate::language::whisper_model_path(model_file))
        };
        let Some(model) = model.filter(|path| path.is_file()) else {
            return Err(format!(
                "whisper model {model_file} for {language} is not downloaded yet"
            ));
        };
        // Reject malformed or huge input before starting whisper. A valid clip is
        // normalized to 16 kHz mono in a temp file that removes itself.
        let (temp_wav, _samples) = crate::wav_input::prepare_stt_wav(wav)
            .map_err(|error| format!("wav input rejected: {error}"))?;
        let output = std::process::Command::new(cli)
            .arg("-m")
            .arg(&model)
            .arg("-f")
            .arg(temp_wav.path())
            .args(["-l", code, "-t", "1", "-nt", "-np"])
            .output()
            .map_err(|error| format!("could not start whisper-cli: {error}"))?;
        drop(temp_wav);
        if !output.status.success() {
            let err = String::from_utf8_lossy(&output.stderr);
            return Err(format!(
                "whisper-cli exited with {}: {}",
                output.status,
                err.trim()
            ));
        }
        let raw = String::from_utf8_lossy(&output.stdout);
        Ok(parse_whisper_output(&raw))
    }
}

/// Turns whisper-cli output into one clean line. Handles plain `-nt` output
/// and timestamped segments, and drops `[BLANK_AUDIO]`-style markers.
pub fn parse_whisper_output(raw: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    for line in raw.lines() {
        let mut text = line.trim();
        if text.is_empty() {
            continue;
        }
        if text.starts_with('[') {
            if let Some(end) = text.find(']') {
                let head = &text[..=end];
                if head.contains("-->") {
                    text = text[end + 1..].trim();
                }
            }
        }
        let mut cleaned = text.to_string();
        for marker in [
            "[BLANK_AUDIO]",
            "[MUSIC]",
            "[NOISE]",
            "[SILENCE]",
            "(music)",
            "(silence)",
            "(blank audio)",
        ] {
            cleaned = cleaned.replace(marker, "");
        }
        let cleaned = cleaned.trim();
        if !cleaned.is_empty() {
            parts.push(cleaned.to_string());
        }
    }
    parts
        .join(" ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Pure no-listen-while-speaking gate: false while speaking and for
/// [`SPEECH_TAIL`] after speech ends.
#[derive(Clone, Debug, Default)]
pub struct ListenGate {
    speaking: bool,
    ended_at: Option<Instant>,
}

impl ListenGate {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn on_speech_start(&mut self, _now: Instant) {
        self.speaking = true;
        self.ended_at = None;
    }

    pub fn on_speech_end(&mut self, now: Instant) {
        self.speaking = false;
        self.ended_at = Some(now);
    }

    pub fn can_listen_at(&self, now: Instant) -> bool {
        if self.speaking {
            return false;
        }
        match self.ended_at {
            None => true,
            Some(ended) => now.saturating_duration_since(ended) >= SPEECH_TAIL,
        }
    }

    pub fn is_speaking(&self) -> bool {
        self.speaking
    }
}

/// RMS of signed 16-bit little-endian PCM samples, normalized to 0.0..=1.0.
pub fn pcm16_rms(bytes: &[u8]) -> f32 {
    let count = bytes.len() / 2;
    if count == 0 {
        return 0.0;
    }
    let mut sum = 0.0f64;
    for pair in bytes.chunks_exact(2).take(count) {
        let sample = i16::from_le_bytes([pair[0], pair[1]]) as f64 / 32768.0;
        sum += sample * sample;
    }
    (sum / count as f64).sqrt() as f32
}

/// Reads a validated WAV and returns its normalized RMS energy. Invalid input
/// returns None so the caller skips it instead of sending garbage to STT.
pub fn wav_rms(path: &Path) -> Option<f32> {
    let samples = crate::wav_input::read_wav_pcm16(path).ok()?;
    Some(crate::wav_input::rms_i16(&samples))
}

static CAPTURE_SEQ: AtomicU64 = AtomicU64::new(0);

pub fn temp_capture_path(seq: u64) -> PathBuf {
    temp_capture_dir().join(format!("{seq}.wav"))
}

/// Every recording chunk lives in a per-process 0700 directory, so another
/// local user cannot read a leftover WAV if the process dies mid-capture.
pub fn temp_capture_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("nexus-listen-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    }
    purge_stale_capture_dirs();
    dir
}

fn private_temp_file(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
}

/// Removes abandoned per-process recording folders older than one day.
pub fn purge_stale_capture_dirs() {
    let current = format!("nexus-listen-{}", std::process::id());
    let cutoff = std::time::SystemTime::now()
        .checked_sub(std::time::Duration::from_secs(24 * 60 * 60))
        .unwrap_or(std::time::UNIX_EPOCH);
    let Ok(entries) = std::fs::read_dir(std::env::temp_dir()) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name == current || !name.starts_with("nexus-listen-") {
            continue;
        }
        let old = entry.metadata().and_then(|m| m.modified()).map(|t| t < cutoff).unwrap_or(false);
        if old {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RecorderKind {
    PwRecord,
    Arecord,
    None,
}

fn recorder_kind() -> RecorderKind {
    if std::env::var_os("NEXUS_NO_MIC").is_some() {
        return RecorderKind::None;
    }
    if find_on_path("pw-record").is_some() {
        RecorderKind::PwRecord
    } else if find_on_path("arecord").is_some() {
        RecorderKind::Arecord
    } else {
        RecorderKind::None
    }
}

pub fn default_backend() -> Box<dyn RecognizerBackend> {
    #[cfg(target_os = "linux")]
    {
        Box::new(WhisperRecognizer::new())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Box::new(StubRecognizer)
    }
}

/// One recognized chunk, with the speaker check made for proactive help.
#[derive(Clone, Debug)]
pub struct HeardPhrase {
    pub text: String,
    pub speaker: crate::proactive::VoiceMatch,
}

/// Microphone listener state and background worker.
pub struct PcListener {
    rx: Receiver<HeardPhrase>,
    gate: Arc<Mutex<ListenGate>>,
    enabled: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
    source: Arc<Mutex<Option<String>>>,
    language: Arc<Mutex<String>>,
    speaker_check: Arc<AtomicBool>,
    model_label: String,
    available: bool,
}

impl PcListener {
    pub fn new() -> Self {
        Self::with_backend(default_backend())
    }

    pub fn with_backend(backend: Box<dyn RecognizerBackend>) -> Self {
        let (tx, rx) = mpsc::channel();
        let gate = Arc::new(Mutex::new(ListenGate::new()));
        let enabled = Arc::new(AtomicBool::new(false));
        let running = Arc::new(AtomicBool::new(true));
        let source = Arc::new(Mutex::new(None));
        let language = Arc::new(Mutex::new(crate::language::DEFAULT_TAG.to_string()));
        let speaker_check = Arc::new(AtomicBool::new(false));
        let available = backend.available();
        let model_label = if available {
            model_label()
        } else {
            "Whisper (model not installed)".to_string()
        };
        let thread_gate = gate.clone();
        let thread_enabled = enabled.clone();
        let thread_running = running.clone();
        let thread_source = source.clone();
        let thread_language = language.clone();
        let thread_speaker_check = speaker_check.clone();
        std::thread::Builder::new()
            .name("nexus-whisper".to_string())
            .spawn(move || {
                listen_worker(
                    backend,
                    tx,
                    thread_gate,
                    thread_enabled,
                    thread_running,
                    thread_source,
                    thread_language,
                    thread_speaker_check,
                );
            })
            .ok();
        Self {
            rx,
            gate,
            enabled,
            running,
            source,
            language,
            speaker_check,
            model_label,
            available,
        }
    }

    pub fn available(&self) -> bool {
        self.available
    }

    pub fn model_label(&self) -> &str {
        &self.model_label
    }

    pub fn set_enabled(&self, on: bool) {
        self.enabled.store(on, Ordering::Relaxed);
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    /// Sets the chosen input source; `None` means the system default.
    pub fn set_source(&self, source: Option<String>) {
        if let Ok(mut guard) = self.source.lock() {
            *guard = source;
        }
    }

    pub fn source(&self) -> Option<String> {
        self.source.lock().ok().and_then(|guard| guard.clone())
    }

    /// Sets the voice language tag used for whisper transcription.
    pub fn set_language(&self, tag: &str) {
        if let Ok(mut guard) = self.language.lock() {
            *guard = tag.trim().to_string();
        }
    }

    pub fn language(&self) -> String {
        self.language
            .lock()
            .ok()
            .map(|guard| guard.clone())
            .unwrap_or_else(|| crate::language::DEFAULT_TAG.to_string())
    }

    pub fn speech_started(&self, now: Instant) {
        if let Ok(mut gate) = self.gate.lock() {
            gate.on_speech_start(now);
        }
    }

    pub fn speech_ended(&self, now: Instant) {
        if let Ok(mut gate) = self.gate.lock() {
            gate.on_speech_end(now);
        }
    }

    pub fn can_listen_at(&self, now: Instant) -> bool {
        self.gate
            .lock()
            .map(|gate| gate.can_listen_at(now))
            .unwrap_or(false)
    }

    /// Turns the speaker voiceprint check on or off for newly heard chunks.
    pub fn set_speaker_check(&self, on: bool) {
        self.speaker_check.store(on, Ordering::Relaxed);
    }

    /// Drains newly recognized chunks with their speaker check.
    pub fn poll_heard(&self) -> Vec<HeardPhrase> {
        let mut out = Vec::new();
        while let Ok(phrase) = self.rx.try_recv() {
            out.push(phrase);
        }
        out
    }

    /// Drains newly recognized text chunks.
    pub fn poll(&self) -> Vec<String> {
        self.poll_heard().into_iter().map(|p| p.text).collect()
    }
}

impl Default for PcListener {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for PcListener {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Relaxed);
        self.enabled.store(false, Ordering::Relaxed);
    }
}

fn gate_allows(gate: &Arc<Mutex<ListenGate>>) -> bool {
    gate.lock()
        .map(|g| g.can_listen_at(Instant::now()))
        .unwrap_or(false)
}

fn listen_worker(
    backend: Box<dyn RecognizerBackend>,
    tx: Sender<HeardPhrase>,
    gate: Arc<Mutex<ListenGate>>,
    enabled: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
    source: Arc<Mutex<Option<String>>>,
    language: Arc<Mutex<String>>,
    speaker_check: Arc<AtomicBool>,
) {
    if !backend.available() {
        return;
    }
    let mut seq = CAPTURE_SEQ.fetch_add(1, Ordering::Relaxed);
    let mut last_missing: Option<String> = None;
    while running.load(Ordering::Relaxed) {
        if !enabled.load(Ordering::Relaxed) || !gate_allows(&gate) {
            std::thread::sleep(Duration::from_millis(100));
            continue;
        }
        let selected = source.lock().ok().and_then(|guard| guard.clone());
        let resolved = match selected
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(name) => {
                let available = list_input_sources();
                let target = resolve_capture_source(Some(name), &available);
                if target.is_none() && last_missing.as_deref() != Some(name) {
                    eprintln!(
                        "NEXUS pc listen: microphone \"{name}\" not found, using system default"
                    );
                    last_missing = Some(name.to_string());
                } else if target.is_some() {
                    last_missing = None;
                }
                target
            }
            None => {
                last_missing = None;
                None
            }
        };
        let wav = temp_capture_path(seq);
        seq = seq.wrapping_add(1);
        let _ = std::fs::remove_file(&wav);
        if !record_chunk(&wav, &gate, &enabled, &running, resolved.as_deref()) {
            let _ = std::fs::remove_file(&wav);
            continue;
        }
        if !running.load(Ordering::Relaxed)
            || !enabled.load(Ordering::Relaxed)
            || !gate_allows(&gate)
        {
            let _ = std::fs::remove_file(&wav);
            continue;
        }
        let rms = wav_rms(&wav).unwrap_or(0.0);
        if rms < ENERGY_GATE {
            let _ = std::fs::remove_file(&wav);
            continue;
        }
        let language = language
            .lock()
            .ok()
            .map(|guard| guard.clone())
            .unwrap_or_else(|| crate::language::DEFAULT_TAG.to_string());
        let result = backend.transcribe_with(&wav, &language);
        let speaker = if speaker_check.load(Ordering::Relaxed) {
            crate::proactive::check_speaker_wav(&wav)
        } else {
            crate::proactive::VoiceMatch::NotChecked
        };
        let _ = std::fs::remove_file(&wav);
        match result {
            Ok(text) => {
                let text = text.trim().to_string();
                if !text.is_empty()
                    && running.load(Ordering::Relaxed)
                    && enabled.load(Ordering::Relaxed)
                    && gate_allows(&gate)
                {
                    println!(
                        "NEXUS pc listen: heard {} chars speaker={:?}",
                        text.chars().count(),
                        speaker
                    );
                    if tx.send(HeardPhrase { text, speaker }).is_err() {
                        break;
                    }
                }
            }
            Err(error) => {
                eprintln!("NEXUS pc listen: whisper error: {error}");
            }
        }
    }
}

#[cfg(target_os = "linux")]
fn record_chunk(
    path: &Path,
    gate: &Arc<Mutex<ListenGate>>,
    enabled: &Arc<AtomicBool>,
    running: &Arc<AtomicBool>,
    source: Option<&str>,
) -> bool {
    use std::process::{Command, Stdio};
    let kind = recorder_kind();
    let mut command = match kind {
        RecorderKind::PwRecord => {
            let mut command = Command::new("pw-record");
            command.args(["--rate", "16000", "--channels", "1", "--format", "s16"]);
            if let Some(target) = source {
                command.args(["--target", target]);
            }
            command.arg(path);
            command
        }
        RecorderKind::Arecord => {
            let mut command = Command::new("arecord");
            command.args(["-q", "-f", "S16_LE", "-r", "16000", "-c", "1"]);
            if let Some(target) = source {
                command.env("PULSE_SOURCE", target);
            }
            command.arg(path);
            command
        }
        RecorderKind::None => return false,
    };
    let mut child = match command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(_) => return false,
    };
    let start = Instant::now();
    while start.elapsed() < CHUNK_DURATION {
        if !running.load(Ordering::Relaxed)
            || !enabled.load(Ordering::Relaxed)
            || !gate_allows(gate)
        {
            let _ = child.kill();
            let _ = child.wait();
            return false;
        }
        if let Ok(Some(_)) = child.try_wait() {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    // SIGINT asks pw-record/arecord to finish the WAV header and exit.
    unsafe {
        libc::kill(child.id() as i32, libc::SIGINT);
    }
    let deadline = Instant::now() + Duration::from_secs(1);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
        }
    }
    private_temp_file(path);
    true
}

#[cfg(not(target_os = "linux"))]
fn record_chunk(
    _path: &Path,
    _gate: &Arc<Mutex<ListenGate>>,
    _enabled: &Arc<AtomicBool>,
    _running: &Arc<AtomicBool>,
    _source: Option<&str>,
) -> bool {
    false
}

/// Background input-level meter for the Settings microphone row. It records
/// only while the Settings page keeps calling [`MicMeter::touch`], and stops
/// itself when the page is left.
pub struct MicMeter {
    level: Arc<AtomicU32>,
    shared: Arc<Mutex<MeterShared>>,
    handle: Arc<Mutex<Option<std::thread::JoinHandle<()>>>>,
}

struct MeterShared {
    source: Option<String>,
    last_touch: Instant,
    running: bool,
}

impl MicMeter {
    pub fn new() -> Self {
        Self {
            level: Arc::new(AtomicU32::new(0.0f32.to_bits())),
            shared: Arc::new(Mutex::new(MeterShared {
                source: None,
                last_touch: Instant::now(),
                running: false,
            })),
            handle: Arc::new(Mutex::new(None)),
        }
    }

    /// Keeps the meter alive, with the chosen source (`None` = default).
    pub fn touch(&self, source: Option<String>) {
        let mut spawn = false;
        if let Ok(mut shared) = self.shared.lock() {
            if shared.source != source {
                shared.source = source;
            }
            shared.last_touch = Instant::now();
            spawn = !shared.running;
        }
        if spawn {
            if let Ok(mut guard) = self.handle.lock() {
                let finished = guard.as_ref().map(|h| h.is_finished()).unwrap_or(true);
                if finished {
                    let level = self.level.clone();
                    let shared = self.shared.clone();
                    *guard = std::thread::Builder::new()
                        .name("nexus-mic-meter".to_string())
                        .spawn(move || meter_worker(level, shared))
                        .ok();
                }
            }
        }
    }

    /// Stops the meter and clears its level.
    pub fn stop(&self) {
        if let Ok(mut shared) = self.shared.lock() {
            if let Some(past) = Instant::now().checked_sub(METER_IDLE + Duration::from_millis(10)) {
                shared.last_touch = past;
            }
        }
    }

    /// Current smoothed level, 0.0..=1.0.
    pub fn level(&self) -> f32 {
        f32::from_bits(self.level.load(Ordering::Relaxed))
    }
}

impl Default for MicMeter {
    fn default() -> Self {
        Self::new()
    }
}

fn meter_worker(level: Arc<AtomicU32>, shared: Arc<Mutex<MeterShared>>) {
    if let Ok(mut state) = shared.lock() {
        state.running = true;
    }
    let mut smoothed = 0.0f32;
    loop {
        let (source, idle) = match shared.lock() {
            Ok(state) => (
                state.source.clone(),
                state.last_touch.elapsed() >= METER_IDLE,
            ),
            Err(_) => (None, true),
        };
        if idle {
            break;
        }
        #[cfg(target_os = "linux")]
        {
            if !meter_capture(&source, &shared, &level, &mut smoothed) {
                std::thread::sleep(Duration::from_millis(150));
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = (&source, &level, smoothed);
            std::thread::sleep(Duration::from_millis(200));
        }
    }
    level.store(0.0f32.to_bits(), Ordering::Relaxed);
    if let Ok(mut state) = shared.lock() {
        state.running = false;
    }
}

#[cfg(target_os = "linux")]
fn meter_capture(
    source: &Option<String>,
    shared: &Arc<Mutex<MeterShared>>,
    level: &Arc<AtomicU32>,
    smoothed: &mut f32,
) -> bool {
    use std::io::Read;
    use std::process::{Command, Stdio};
    let kind = recorder_kind();
    let resolved = match source.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(name) => {
            let available = list_input_sources();
            resolve_capture_source(Some(name), &available)
        }
        None => None,
    };
    let mut command = match kind {
        RecorderKind::PwRecord => {
            let mut command = Command::new("pw-record");
            command.args(["--rate", "16000", "--channels", "1", "--format", "s16"]);
            if let Some(target) = resolved.as_deref() {
                command.args(["--target", target]);
            }
            command.args(["-a", "-"]);
            command
        }
        RecorderKind::Arecord => {
            let mut command = Command::new("arecord");
            command.args(["-q", "-f", "S16_LE", "-r", "16000", "-c", "1", "-t", "raw"]);
            if let Some(target) = resolved.as_deref() {
                command.env("PULSE_SOURCE", target);
            }
            command
        }
        RecorderKind::None => return true,
    };
    let Ok(mut child) = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    let started_source = source.clone();
    if let Some(stdout) = child.stdout.take() {
        let mut reader = std::io::BufReader::new(stdout);
        let mut buf = [0u8; 1600];
        loop {
            let stop = match shared.lock() {
                Ok(state) => {
                    state.last_touch.elapsed() >= METER_IDLE || state.source != started_source
                }
                Err(_) => true,
            };
            if stop {
                break;
            }
            let mut filled = 0usize;
            while filled < buf.len() {
                match reader.read(&mut buf[filled..]) {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(_) => break,
                }
            }
            if filled == 0 {
                break;
            }
            let rms = pcm16_rms(&buf[..filled]);
            *smoothed = smooth_meter(*smoothed, meter_level_from_rms(rms));
            level.store(smoothed.to_bits(), Ordering::Relaxed);
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_listen_while_speaking_and_for_300ms_after() {
        let mut gate = ListenGate::new();
        let t0 = Instant::now();
        assert!(gate.can_listen_at(t0));
        gate.on_speech_start(t0);
        assert!(!gate.can_listen_at(t0));
        assert!(!gate.can_listen_at(t0 + Duration::from_secs(5)));
        let ended = t0 + Duration::from_secs(6);
        gate.on_speech_end(ended);
        assert!(!gate.can_listen_at(ended));
        assert!(!gate.can_listen_at(ended + Duration::from_millis(299)));
        assert!(gate.can_listen_at(ended + Duration::from_millis(300)));
        assert!(gate.can_listen_at(ended + Duration::from_millis(301)));
    }

    #[test]
    fn whisper_output_parsing_reads_saved_sample_file() {
        let sample = include_str!("../tests/fixtures/whisper_sample.txt");
        assert_eq!(parse_whisper_output(sample), "What time is it?");
        assert_eq!(parse_whisper_output("\n What time is it?"), "What time is it?");
        assert_eq!(
            parse_whisper_output("[00:00:00.000 --> 00:00:02.000]  Hello there\n[BLANK_AUDIO]\n"),
            "Hello there"
        );
        assert_eq!(parse_whisper_output("\n[BLANK_AUDIO]\n"), "");
    }

    #[test]
    fn energy_gate_keeps_silence_and_accepts_speech_level() {
        let silence = vec![0u8; 3200];
        assert!(pcm16_rms(&silence) < ENERGY_GATE);
        let mut loud = Vec::new();
        for i in 0..1600 {
            let sample: i16 = if i % 2 == 0 { 4000 } else { -4000 };
            loud.extend_from_slice(&sample.to_le_bytes());
        }
        let rms = pcm16_rms(&loud);
        assert!(rms > ENERGY_GATE, "rms was {rms}");
    }

    #[test]
    fn stub_recognizer_is_not_available() {
        let stub = StubRecognizer;
        assert!(!stub.available());
        assert!(stub.transcribe_wav(Path::new("/tmp/none.wav")).is_err());
    }

    #[test]
    fn pactl_sources_parse_friendly_names_and_skip_monitors() {
        let raw = "Source #54\n\tState: SUSPENDED\n\tName: alsa_output.hdmi.monitor\n\tDescription: Monitor of HDMI Output\n\tMonitor of Sink: alsa_output.hdmi\n\nSource #58\n\tState: SUSPENDED\n\tName: alsa_input.hifi.mic2\n\tDescription: Stereo Microphone\n\tMonitor of Sink: n/a\n\tdevice.class = \"sound\"\n\nSource #59\n\tState: IDLE\n\tName: alsa_input.hifi.mic1\n\tDescription: Digital Microphone\n\tMonitor of Sink: n/a\n\tdevice.class = \"sound\"\n";
        let parsed = parse_pactl_sources(raw);
        assert_eq!(
            parsed,
            vec![
                AudioSource {
                    id: "alsa_input.hifi.mic2".to_string(),
                    label: "Stereo Microphone".to_string(),
                },
                AudioSource {
                    id: "alsa_input.hifi.mic1".to_string(),
                    label: "Digital Microphone".to_string(),
                },
            ]
        );
        // A nameless description still gives a readable label.
        let fallback = parse_pactl_sources("Source #1\n\tName: alsa_input.usb_headset\n");
        assert_eq!(fallback.len(), 1);
        assert!(!fallback[0].label.is_empty());
        // Long hardware descriptions keep only the microphone name at the end.
        let long = parse_pactl_sources(
            "Source #60\n\tName: alsa_input.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__Mic2__source\n\tDescription: 500 Series Chipset Family On-Package High Definition Audio (HD Audio) Stereo Microphone\n\tMonitor of Sink: n/a\n",
        );
        assert_eq!(long.len(), 1);
        assert_eq!(long[0].label, "Stereo Microphone");
        assert_eq!(source_detail(&long[0].id), "HiFi Mic2 source");
    }

    #[test]
    fn chosen_source_is_used_and_missing_source_falls_back_to_default() {
        let available = vec![AudioSource {
            id: "alsa_input.hifi.mic1".to_string(),
            label: "Digital Microphone".to_string(),
        }];
        assert_eq!(
            resolve_capture_source(Some("alsa_input.hifi.mic1"), &available),
            Some("alsa_input.hifi.mic1".to_string())
        );
        // The chosen device is gone: return None so capture uses the default.
        assert_eq!(
            resolve_capture_source(Some("alsa_input.usb_headset"), &available),
            None
        );
        // Auto or empty choice uses the default.
        assert_eq!(resolve_capture_source(None, &available), None);
        assert_eq!(resolve_capture_source(Some("  "), &available), None);
        assert_eq!(resolve_capture_source(Some("alsa_input.hifi.mic1"), &[]), None);
    }

    #[cfg(unix)]
    #[test]
    fn temp_capture_chunks_live_in_a_private_directory() {
        use std::os::unix::fs::PermissionsExt;
        let path = temp_capture_path(7);
        let parent = path.parent().unwrap();
        let mode = std::fs::metadata(parent).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700, "capture dir mode was {mode:o}");
        assert_eq!(path.file_name().unwrap(), "7.wav");
        let _ = std::fs::remove_dir_all(parent);
    }

    #[cfg(unix)]
    #[test]
    fn r55_capture_wav_is_private_and_stale_dirs_are_removed() {
        use std::os::unix::fs::PermissionsExt;
        let parent = temp_capture_dir();
        let path = parent.join("r55.wav");
        std::fs::write(&path, b"x").unwrap();
        private_temp_file(&path);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);

        let stale = std::env::temp_dir().join(format!("nexus-listen-r55-stale-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&stale);
        std::fs::create_dir_all(&stale).unwrap();
        let marker = stale.join("old.wav");
        std::fs::write(&marker, b"old").unwrap();
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 24 * 60 * 60);
        let f = std::fs::OpenOptions::new().write(true).open(&marker).unwrap();
        let _ = f.set_modified(old);
        drop(f);
        let _ = std::fs::File::open(&stale).unwrap().set_modified(old);
        purge_stale_capture_dirs();
        assert!(!stale.exists(), "stale capture folder must be removed");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn meter_level_math_is_clamped_monotonic_and_smoothed() {
        assert_eq!(meter_level_from_rms(0.0), 0.0);
        assert_eq!(meter_level_from_rms(0.006), 0.0);
        assert!(meter_level_from_rms(f32::NAN).is_nan() == false);
        assert_eq!(meter_level_from_rms(f32::NAN), 0.0);
        let quiet = meter_level_from_rms(0.02);
        let speech = meter_level_from_rms(0.08);
        let loud = meter_level_from_rms(0.5);
        assert!(quiet > 0.0 && quiet < speech);
        assert!(speech < loud);
        assert_eq!(loud, 1.0);
        // Fast attack, slow release, always inside 0..=1.
        let attack = smooth_meter(0.0, 1.0);
        let release = smooth_meter(1.0, 0.0);
        assert!(attack > 0.5, "attack was {attack}");
        assert!(release > 0.5 && release < 1.0, "release was {release}");
        assert!(smooth_meter(0.3, 0.9) > 0.3);
        assert!(smooth_meter(0.9, 0.3) < 0.9);
        assert!((0.0..=1.0).contains(&smooth_meter(2.0, -1.0)));
    }
}
