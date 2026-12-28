//! First version of proactive help on the PC.
//!
//! Two triggers only: a question said out loud for no one, or one command that
//! fails twice in a row. Every trigger asks before acting. The offer line is
//! short, only TV's voice (the existing saved voiceprint) counts, and quiet
//! hours, the hourly cap and the cooldown after a declined offer are enforced
//! here. Every offer, yes and no is appended to `proactive_help.log`.
//!
//! The speaker embedding runs through the ONNX Runtime shared library that
//! Piper already installs, via the small C shim in `c/ort_embed.c`. The TitaNet
//! model is compiled into the binary from `assets/voice/titanet_s_tuned.onnx`,
//! so nothing extra is installed or downloaded.

use chrono::{DateTime, Local, Timelike};
use serde_json::json;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const DEFAULT_QUIET_START: u8 = 23;
pub const DEFAULT_QUIET_END: u8 = 8;
pub const MAX_OFFERS_PER_HOUR: usize = 2;
pub const DECLINED_COOLDOWN_SECS: i64 = 300;
pub const SILENCE_TIMEOUT_SECS: i64 = 6;
pub const VOICEPRINT_THRESHOLD: f32 = 0.47;
/// PC voice commands auto-run only for a high-confidence owner match. A
/// medium score (same-speaker envelope, e.g. pitch-shifted or noisy) asks once
/// on screen instead of acting on its own.
pub const PC_VOICEPRINT_AUTO_THRESHOLD: f32 = 0.80;
pub const VOICEPRINT_PREF_KEY: &str = "nexus.voice.voiceprint";
pub const LOG_FILE_NAME: &str = "proactive_help.log";
pub const MAX_LOG_BYTES: u64 = 256 * 1024;
pub const MAX_LOG_LINE_BYTES: usize = 4096;
pub const MAX_TRIGGER_CHARS: usize = 512;
pub const KNOWN_EVENTS: [&str; 4] = ["offer", "yes", "no", "skip"];

pub const OFFER_QUESTION_LOOK: &str = "I can look for it. Want me to?";
pub const OFFER_QUESTION_HELP: &str = "I can help with that. Want me to?";
pub const OFFER_TRY_ANOTHER_WAY: &str = "I can try another way. Want me to?";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ProactiveSettings {
    pub enabled: bool,
    pub quiet_start: u8,
    pub quiet_end: u8,
}

impl Default for ProactiveSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            quiet_start: DEFAULT_QUIET_START,
            quiet_end: DEFAULT_QUIET_END,
        }
    }
}

impl ProactiveSettings {
    pub fn quiet_hours_text(&self) -> String {
        format!("{:02}:00 to {:02}:00", self.quiet_start, self.quiet_end)
    }

    pub fn in_quiet_hours(&self, now: DateTime<Local>) -> bool {
        let start = self.quiet_start.min(23) as u32;
        let end = self.quiet_end.min(23) as u32;
        if start == end {
            return false;
        }
        let hour = now.hour();
        if start < end {
            hour >= start && hour < end
        } else {
            hour >= start || hour < end
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum VoiceMatch {
    Owner { score: f32 },
    Other { score: f32 },
    NoVoiceprint,
    ModelUnavailable,
    NotChecked,
}

impl VoiceMatch {
    pub fn is_owner(&self) -> bool {
        matches!(self, VoiceMatch::Owner { .. })
    }
}

/// What the PC voice path must do with one heard command.
///
/// Rule:
/// - an enrolled voiceprint that matches the owner may act;
/// - an enrolled voiceprint that does not match, or cannot be checked, refuses;
/// - with no enrolled voiceprint (or no speaker check result), a command that
///   changes something on the PC needs one on-screen confirmation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PcVoiceGate {
    Allow,
    ConfirmOnScreen,
    Refuse,
}

pub fn pc_voice_gate(speaker: Option<&VoiceMatch>, changes_pc: bool) -> PcVoiceGate {
    match speaker {
        Some(VoiceMatch::Owner { score }) => {
            if *score >= PC_VOICEPRINT_AUTO_THRESHOLD {
                PcVoiceGate::Allow
            } else if changes_pc {
                PcVoiceGate::ConfirmOnScreen
            } else {
                PcVoiceGate::Allow
            }
        }
        Some(VoiceMatch::Other { .. }) | Some(VoiceMatch::ModelUnavailable) => {
            PcVoiceGate::Refuse
        }
        Some(VoiceMatch::NoVoiceprint) | Some(VoiceMatch::NotChecked) | None => {
            if changes_pc {
                PcVoiceGate::ConfirmOnScreen
            } else {
                PcVoiceGate::Allow
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum OfferReason {
    LoudQuestion { text: String },
    CommandFailedTwice { command: String },
}

impl OfferReason {
    pub fn code(&self) -> &'static str {
        match self {
            OfferReason::LoudQuestion { .. } => "loud_question",
            OfferReason::CommandFailedTwice { .. } => "command_failed_twice",
        }
    }

    pub fn detail(&self) -> &str {
        match self {
            OfferReason::LoudQuestion { text } => text,
            OfferReason::CommandFailedTwice { command } => command,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum ProactiveAction {
    AnswerQuestion { question: String },
    TryAnotherWay { command: String },
}

impl ProactiveAction {
    fn code(&self) -> &'static str {
        match self {
            ProactiveAction::AnswerQuestion { .. } => "answer_question",
            ProactiveAction::TryAnotherWay { .. } => "try_another_way",
        }
    }

    fn detail(&self) -> &str {
        match self {
            ProactiveAction::AnswerQuestion { question } => question,
            ProactiveAction::TryAnotherWay { command } => command,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum TriggerResult {
    Offer { line: String, reason: OfferReason },
    None,
}

#[derive(Clone, Debug, PartialEq)]
pub enum ReplyResult {
    NotPending,
    Ignored,
    Yes { action: ProactiveAction },
    Declined { reason: &'static str },
    Dropped { reason: &'static str },
}

#[derive(Clone, Debug)]
struct PendingOffer {
    reason: OfferReason,
    action: ProactiveAction,
    line: String,
    expires_at: Option<i64>,
    awaiting_speech: bool,
}

#[derive(Clone, Debug)]
struct LogRecord {
    at: String,
    epoch: i64,
    event: String,
    reason: String,
    detail: String,
    said: String,
}

impl LogRecord {
    fn display_line(&self) -> String {
        if self.said.is_empty() {
            format!(
                "{} {} [{}] {}",
                self.at, self.event, self.reason, self.detail
            )
            .trim_end()
            .to_string()
        } else {
            format!(
                "{} {} [{}] {} — \"{}\"",
                self.at, self.event, self.reason, self.detail, self.said
            )
        }
    }
}

pub struct ProactiveEngine {
    settings: ProactiveSettings,
    log_path: PathBuf,
    pending: Option<PendingOffer>,
    offer_times: Vec<i64>,
    last_declined_at: Option<i64>,
    fail_prompt: Option<String>,
    fail_count: u32,
    fail_offered: bool,
    records: Vec<LogRecord>,
}

impl ProactiveEngine {
    pub fn new(log_path: PathBuf) -> Self {
        let mut engine = Self {
            settings: ProactiveSettings::default(),
            log_path,
            pending: None,
            offer_times: Vec::new(),
            last_declined_at: None,
            fail_prompt: None,
            fail_count: 0,
            fail_offered: false,
            records: Vec::new(),
        };
        engine.load_log();
        engine
    }

    pub fn default_log_path() -> PathBuf {
        if let Ok(path) = std::env::var("NEXUS_PROACTIVE_LOG") {
            if !path.trim().is_empty() {
                return PathBuf::from(path);
            }
        }
        crate::nexus::app_support_dir().join("nexus").join(LOG_FILE_NAME)
    }

    pub fn log_path(&self) -> &Path {
        &self.log_path
    }

    /// Deletes the proactive help log file and drops the in-memory entries.
    /// Used by Privacy's Delete everything over the paired mesh and by the PC
    /// owner; settings and cooldowns are left alone.
    pub fn clear_log(&mut self) -> Result<(), String> {
        match fs::remove_file(&self.log_path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err("Nexus could not clear the proactive log on this PC.".to_string()),
        }
        self.records.clear();
        Ok(())
    }

    pub fn settings(&self) -> ProactiveSettings {
        self.settings
    }

    pub fn set_settings(&mut self, settings: ProactiveSettings) {
        let was_enabled = self.settings.enabled;
        self.settings = settings;
        if was_enabled && !settings.enabled {
            if let Some(pending) = self.pending.take() {
                let now = Local::now();
                self.last_declined_at = Some(now.timestamp());
                self.write_record(
                    now,
                    "no",
                    "disabled",
                    pending.reason.detail(),
                    "",
                );
            }
            self.fail_prompt = None;
            self.fail_count = 0;
            self.fail_offered = false;
        }
    }

    /// Restores the default proactive settings and clears pending offers,
    /// fail streaks, cooldowns and the in-memory log. The log file is kept.
    pub fn reset_to_defaults(&mut self) {
        self.settings = ProactiveSettings::default();
        self.pending = None;
        self.offer_times.clear();
        self.last_declined_at = None;
        self.fail_prompt = None;
        self.fail_count = 0;
        self.fail_offered = false;
        self.records.clear();
    }

    pub fn has_pending(&self) -> bool {
        self.pending.is_some()
    }

    pub fn pending_line(&self) -> Option<&str> {
        self.pending.as_ref().map(|p| p.line.as_str())
    }

    pub fn tick(&mut self, now: DateTime<Local>) -> Option<ReplyResult> {
        let expired = match self.pending.as_ref() {
            Some(pending) if !pending.awaiting_speech => pending
                .expires_at
                .map(|at| now.timestamp() >= at)
                .unwrap_or(false),
            _ => false,
        };
        if !expired {
            return None;
        }
        let pending = self.pending.take()?;
        self.last_declined_at = Some(now.timestamp());
        self.write_record(
            now,
            "no",
            "silence 6s",
            pending.reason.detail(),
            "",
        );
        Some(ReplyResult::Dropped {
            reason: "silence 6s",
        })
    }

    /// The offer line is being spoken. Do not count the speaking time as
    /// silence; the 6-second silence timer starts when speech finishes.
    pub fn hold_silence_until_spoken(&mut self) {
        if let Some(pending) = self.pending.as_mut() {
            pending.awaiting_speech = true;
            pending.expires_at = None;
        }
    }

    /// Called when Nexus finishes speaking the offer line (or at once when
    /// there is no speech engine).
    pub fn on_speech_finished(&mut self, now: DateTime<Local>) {
        if let Some(pending) = self.pending.as_mut() {
            if pending.awaiting_speech || pending.expires_at.is_none() {
                pending.awaiting_speech = false;
                pending.expires_at = Some(now.timestamp() + SILENCE_TIMEOUT_SECS);
            }
        }
    }

    pub fn trigger_question(
        &mut self,
        heard: &str,
        speaker: &VoiceMatch,
        now: DateTime<Local>,
    ) -> TriggerResult {
        let text = sanitize_log_text(heard, MAX_TRIGGER_CHARS);
        if text.is_empty() {
            return TriggerResult::None;
        }
        self.maybe_offer(OfferReason::LoudQuestion { text }, speaker, now)
    }

    pub fn note_command_result(
        &mut self,
        command: &str,
        ok: bool,
        speaker: &VoiceMatch,
        now: DateTime<Local>,
    ) -> TriggerResult {
        if !speaker.is_owner() {
            self.fail_prompt = None;
            self.fail_count = 0;
            self.fail_offered = false;
            return TriggerResult::None;
        }
        if ok {
            self.fail_prompt = None;
            self.fail_count = 0;
            self.fail_offered = false;
            return TriggerResult::None;
        }
        let key = normalize_words(&sanitize_log_text(command, MAX_TRIGGER_CHARS));
        if key.is_empty() {
            return TriggerResult::None;
        }
        if self.fail_prompt.as_deref() == Some(key.as_str()) {
            self.fail_count = self.fail_count.saturating_add(1);
        } else {
            self.fail_prompt = Some(key);
            self.fail_count = 1;
            self.fail_offered = false;
        }
        if self.fail_count < 2 || self.fail_offered {
            return TriggerResult::None;
        }
        self.fail_offered = true;
        let prompt = sanitize_log_text(command, MAX_TRIGGER_CHARS);
        self.maybe_offer(OfferReason::CommandFailedTwice { command: prompt }, speaker, now)
    }

    fn maybe_offer(
        &mut self,
        reason: OfferReason,
        speaker: &VoiceMatch,
        now: DateTime<Local>,
    ) -> TriggerResult {
        if !self.settings.enabled {
            return TriggerResult::None;
        }
        if self.pending.is_some() {
            return TriggerResult::None;
        }
        match speaker {
            VoiceMatch::Owner { .. } => {}
            VoiceMatch::Other { .. } => {
                self.write_skip(now, "guest_voice", &reason, "not TV's voice");
                return TriggerResult::None;
            }
            VoiceMatch::NoVoiceprint => {
                self.write_skip(now, "no_voiceprint", &reason, "no saved voiceprint");
                return TriggerResult::None;
            }
            VoiceMatch::ModelUnavailable => {
                self.write_skip(now, "voiceprint_unavailable", &reason, "speaker model unavailable");
                return TriggerResult::None;
            }
            VoiceMatch::NotChecked => {
                self.write_skip(now, "voiceprint_unavailable", &reason, "voice not checked");
                return TriggerResult::None;
            }
        }
        if self.settings.in_quiet_hours(now) {
            self.write_skip(now, "quiet_hours", &reason, &self.settings.quiet_hours_text());
            return TriggerResult::None;
        }
        let now_ts = now.timestamp();
        self.offer_times.retain(|at| now_ts - *at < 3600);
        if let Some(last) = self.last_declined_at {
            if now_ts - last < DECLINED_COOLDOWN_SECS {
                self.write_skip(now, "cooldown", &reason, "5 minutes after a declined offer");
                return TriggerResult::None;
            }
        }
        if self.offer_times.len() >= MAX_OFFERS_PER_HOUR {
            self.write_skip(now, "hourly_limit", &reason, "2 offers per hour");
            return TriggerResult::None;
        }
        let (line, action) = match &reason {
            OfferReason::LoudQuestion { text } => {
                let lower = normalize_words(text);
                let line = if lower.contains("where") || lower.contains("find") || lower.contains("look") {
                    OFFER_QUESTION_LOOK
                } else {
                    OFFER_QUESTION_HELP
                };
                (
                    line.to_string(),
                    ProactiveAction::AnswerQuestion { question: text.clone() },
                )
            }
            OfferReason::CommandFailedTwice { command } => (
                OFFER_TRY_ANOTHER_WAY.to_string(),
                ProactiveAction::TryAnotherWay { command: command.clone() },
            ),
        };
        self.offer_times.push(now_ts);
        self.write_record(now, "offer", reason.code(), reason.detail(), &line);
        self.pending = Some(PendingOffer {
            reason: reason.clone(),
            action,
            line: line.clone(),
            expires_at: Some(now_ts + SILENCE_TIMEOUT_SECS),
            awaiting_speech: false,
        });
        TriggerResult::Offer { line, reason }
    }

    pub fn handle_reply(
        &mut self,
        heard: &str,
        speaker: &VoiceMatch,
        now: DateTime<Local>,
    ) -> ReplyResult {
        if self.pending.is_none() {
            return ReplyResult::NotPending;
        }
        if !speaker.is_owner() {
            return ReplyResult::Ignored;
        }
        let clean = normalize_reply(heard);
        if clean.is_empty() {
            return ReplyResult::Ignored;
        }
        if is_stop_reply(&clean) {
            let reason = if clean.contains("never") || clean.contains("forget") {
                "never mind"
            } else {
                "stop"
            };
            let Some(pending) = self.pending.take() else {
                return ReplyResult::NotPending;
            };
            self.last_declined_at = Some(now.timestamp());
            self.write_record(now, "no", reason, pending.reason.detail(), heard.trim());
            return ReplyResult::Dropped { reason };
        }
        if is_clear_yes(&clean) {
            let Some(pending) = self.pending.take() else {
                return ReplyResult::NotPending;
            };
            self.write_record(
                now,
                "yes",
                "clear yes",
                pending.reason.detail(),
                &format!("{} -> {}", heard.trim(), pending.action.code()),
            );
            return ReplyResult::Yes {
                action: pending.action,
            };
        }
        if is_clear_no(&clean) {
            let Some(pending) = self.pending.take() else {
                return ReplyResult::NotPending;
            };
            self.last_declined_at = Some(now.timestamp());
            self.write_record(now, "no", "declined", pending.reason.detail(), heard.trim());
            return ReplyResult::Declined { reason: "declined" };
        }
        ReplyResult::Ignored
    }

    pub fn log_lines(&self) -> Vec<String> {
        self.records.iter().map(LogRecord::display_line).collect()
    }

    pub fn recent_log_lines(&self, limit: usize) -> Vec<String> {
        let start = self.records.len().saturating_sub(limit);
        self.records[start..]
            .iter()
            .map(LogRecord::display_line)
            .collect()
    }

    /// The same recent entries as [recent_log_lines], with their fields kept
    /// separate so the paired phone can show the time, what happened and the
    /// reason in its own layout instead of parsing the display line.
    pub fn recent_log_entries(&self, limit: usize) -> Vec<serde_json::Value> {
        let start = self.records.len().saturating_sub(limit);
        self.records[start..]
            .iter()
            .map(|record| {
                json!({
                    "at": record.at,
                    "epoch": record.epoch,
                    "event": record.event,
                    "reason": record.reason,
                    "detail": record.detail,
                    "said": record.said,
                    "line": record.display_line(),
                })
            })
            .collect()
    }

    fn write_skip(&mut self, now: DateTime<Local>, reason: &str, trigger: &OfferReason, detail: &str) {
        self.write_record(
            now,
            "skip",
            reason,
            &format!("{} ({})", trigger.detail(), trigger.code()),
            detail,
        );
    }

    fn write_record(
        &mut self,
        now: DateTime<Local>,
        event: &str,
        reason: &str,
        detail: &str,
        said: &str,
    ) {
        let event = if KNOWN_EVENTS.contains(&event) { event } else { "skip" };
        let record = LogRecord {
            at: sanitize_log_text(&now.format("%Y-%m-%d %H:%M:%S").to_string(), 32),
            epoch: now.timestamp(),
            event: event.to_string(),
            reason: sanitize_log_text(reason, 64),
            detail: redact_voice_text(&sanitize_log_text(detail, 256)),
            said: redact_voice_text(&sanitize_log_text(said, 256)),
        };
        let line = json!({
            "at": record.at,
            "epoch": record.epoch,
            "event": record.event,
            "reason": record.reason,
            "detail": record.detail,
            "said": record.said,
        })
        .to_string();
        if line.len() <= MAX_LOG_LINE_BYTES {
            if let Some(parent) = self.log_path.parent() {
                let _ = crate::nexus::ensure_private_dir(parent);
            }
            let _ = append_log_line_bounded(&self.log_path, &line);
        }
        self.records.push(record);
        if self.records.len() > 2000 {
            let keep = self.records.len() - 1000;
            self.records.drain(0..keep);
        }
    }

    fn load_log(&mut self) {
        let Some(raw) = read_log_bounded(&self.log_path) else {
            return;
        };
        for line in raw.lines().rev().take(1000).collect::<Vec<_>>().into_iter().rev() {
            if line.len() > MAX_LOG_LINE_BYTES {
                continue;
            }
            let Ok(value) = serde_json::from_str::<serde_json::Value>(line) else {
                continue;
            };
            let raw_event = value.get("event").and_then(|v| v.as_str()).unwrap_or("");
            if !KNOWN_EVENTS.contains(&raw_event) {
                continue;
            }
            let event = raw_event;
            let reason = sanitize_log_text(value.get("reason").and_then(|v| v.as_str()).unwrap_or(""), 64);
            let detail = redact_voice_text(&sanitize_log_text(value.get("detail").and_then(|v| v.as_str()).unwrap_or(""), 256));
            let said = redact_voice_text(&sanitize_log_text(value.get("said").and_then(|v| v.as_str()).unwrap_or(""), 256));
            let at = sanitize_log_text(value.get("at").and_then(|v| v.as_str()).unwrap_or(""), 32);
            let epoch = value.get("epoch").and_then(|v| v.as_i64()).unwrap_or(0);
            let record = LogRecord {
                at,
                epoch,
                event: event.to_string(),
                reason,
                detail,
                said,
            };
            if record.event == "offer" {
                self.offer_times.push(record.epoch);
            }
            if record.event == "no" {
                self.last_declined_at = Some(
                    self.last_declined_at
                        .map(|last| last.max(record.epoch))
                        .unwrap_or(record.epoch),
                );
            }
            self.records.push(record);
        }
    }
}

/// Removes control, bidi and invisible characters, collapses whitespace and
/// caps the result. Used for every text field that can reach the log or a
/// trigger, including peer-supplied values.
pub fn sanitize_log_text(text: &str, max_chars: usize) -> String {
    let mut out = String::new();
    let mut count = 0;
    let mut last_space = false;
    for c in text.chars() {
        if c.is_control()
            || c == '\u{200b}'
            || c == '\u{200c}'
            || c == '\u{200d}'
            || c == '\u{feff}'
            || ('\u{202a}'..='\u{202e}').contains(&c)
            || ('\u{2066}'..='\u{2069}').contains(&c)
        {
            continue;
        }
        if c.is_whitespace() {
            if last_space || out.is_empty() {
                continue;
            }
            last_space = true;
            out.push(' ');
        } else {
            last_space = false;
            out.push(c);
        }
        count += 1;
        if count >= max_chars {
            break;
        }
    }
    out.trim_end().to_string()
}

fn log_file_is_safe(path: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } {
            return false;
        }
    }
    true
}

fn read_log_bounded(path: &Path) -> Option<String> {
    if !path.exists() || !log_file_is_safe(path) {
        return None;
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } {
            return None;
        }
    }
    let mut buf = Vec::new();
    file.take(MAX_LOG_BYTES).read_to_end(&mut buf).ok()?;
    String::from_utf8(buf).ok()
}

fn append_log_line_bounded(path: &Path, line: &str) -> std::io::Result<()> {
    if path.exists() && !log_file_is_safe(path) {
        return Ok(());
    }
    let bytes = format!("{line}\n");
    if bytes.len() > MAX_LOG_LINE_BYTES {
        return Ok(());
    }
    // A kill mid-append can leave a partial last line with no newline. Drop
    // that unreadable tail before appending so the log stays valid JSON lines.
    if let Some(raw) = read_log_bounded(path) {
        if !raw.is_empty() && !raw.ends_with('\n') {
            let keep_end = raw.rfind('\n').map(|i| i + 1).unwrap_or(0);
            let mut opts = OpenOptions::new();
            opts.write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.custom_flags(libc::O_NOFOLLOW);
            }
            if let Ok(file) = opts.open(path) {
                if file.set_len(keep_end as u64).is_ok() {
                    let _ = file.sync_all();
                }
            }
            crate::nexus::tighten_file(path);
        }
    }
    let existing_len = fs::symlink_metadata(path).map(|m| m.len()).unwrap_or(0);
    if existing_len + bytes.len() as u64 > MAX_LOG_BYTES {
        let tail = read_log_bounded(path).unwrap_or_default();
        let keep_budget = (MAX_LOG_BYTES / 2) as usize;
        let mut kept: Vec<&str> = Vec::new();
        let mut used = 0usize;
        for old in tail.lines().rev() {
            if old.len() > MAX_LOG_LINE_BYTES || used + old.len() + 1 > keep_budget {
                break;
            }
            used += old.len() + 1;
            kept.push(old);
        }
        kept.reverse();
        let mut tmp_path = path.as_os_str().to_os_string();
        tmp_path.push(format!(".tmp-{}", std::process::id()));
        let tmp_path = PathBuf::from(tmp_path);
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let mut tmp = opts.open(&tmp_path)?;
        for old in kept {
            writeln!(tmp, "{old}")?;
        }
        tmp.write_all(bytes.as_bytes())?;
        tmp.sync_all().ok();
        drop(tmp);
        fs::rename(&tmp_path, path)?;
        crate::nexus::tighten_file(path);
        return Ok(());
    }
    let mut options = OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let mut file = options.open(path)?;
    let meta = file.metadata()?;
    if !meta.file_type().is_file() {
        return Ok(());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } {
            return Ok(());
        }
    }
    crate::nexus::tighten_file(path);
    file.write_all(bytes.as_bytes())
}

/// One-step local erase for the PC: deletes the proactive log and every
/// temporary capture, speech and preview file this process keeps.
pub fn erase_local_storage() -> Result<(), String> {
    let log = ProactiveEngine::default_log_path();
    let dirs = [
        crate::desktop_action::preview_dir(),
        crate::recognizer::temp_capture_dir(),
        crate::speech::temp_audio_dir(),
    ];
    erase_storage_paths(&log, &dirs)?;
    crate::nexus::erase_documents_data()
}

fn erase_storage_paths(log_path: &Path, dirs: &[PathBuf]) -> Result<(), String> {
    match fs::remove_file(log_path) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err("Nexus could not erase its proactive log.".to_string()),
    }
    for dir in dirs {
        match fs::remove_dir_all(dir) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err("Nexus could not erase its temporary files.".to_string()),
        }
    }
    Ok(())
}

/// Voice text (a heard question, reply or spoken prompt) is never written to
/// the proactive log in plain text. Keep only its length so diagnostics still
/// show that a phrase was present.
fn redact_voice_text(text: &str) -> String {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        String::new()
    } else {
        format!("[redacted voice: {} chars]", trimmed.chars().count())
    }
}

/// True when the phrase sounds like a question said out loud for no one.
pub fn looks_like_loud_question(heard: &str) -> bool {
    let trimmed = heard.trim();
    if trimmed.is_empty() {
        return false;
    }
    let (has_wake, core) = crate::pc_voice::split_wake_word(trimmed);
    if has_wake {
        return false;
    }
    let clean = normalize_words(&core);
    if clean.is_empty() {
        return false;
    }
    let tokens: Vec<&str> = clean.split_whitespace().collect();
    if tokens.is_empty() {
        return false;
    }
    if tokens.iter().any(|t| *t == "nexus") {
        return false;
    }
    let first = tokens[0];
    if matches!(first, "can" | "could" | "would" | "will") && tokens.iter().any(|t| *t == "you") {
        return false;
    }
    if matches!(first, "please") {
        return false;
    }
    let question_word = matches!(
        first,
        "where" | "what" | "why" | "how" | "who" | "whom" | "whose" | "when" | "which"
    );
    let yes_no_question = matches!(
        first,
        "is" | "are" | "was" | "were" | "do" | "does" | "did" | "have" | "has" | "should"
    ) && (trimmed.ends_with('?') || tokens.len() >= 3);
    question_word || yes_no_question
}

fn normalize_words(text: &str) -> String {
    text.to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '\'' { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn normalize_reply(text: &str) -> String {
    let clean = crate::pc_voice::strip_non_speech_annotations(text);
    let mut words = normalize_words(&clean);
    for prefix in ["hey nexus ", "nexus "] {
        if let Some(rest) = words.strip_prefix(prefix) {
            words = rest.trim().to_string();
        }
    }
    words
}

fn is_stop_reply(clean: &str) -> bool {
    let tokens: Vec<&str> = clean.split_whitespace().collect();
    if tokens.is_empty() {
        return false;
    }
    let first = tokens[0];
    matches!(first, "stop" | "cancel")
        || clean == "never mind"
        || clean == "nevermind"
        || clean == "forget it"
        || clean == "forget about it"
        || clean.starts_with("never mind ")
        || clean.starts_with("stop ")
}

fn is_clear_yes(clean: &str) -> bool {
    match clean {
        "do it" | "go ahead" | "please do" | "please do it" | "yes please"
        | "sure thing" | "alright" | "all right" => return true,
        _ => {}
    }
    let tokens: Vec<&str> = clean.split_whitespace().collect();
    let Some(first) = tokens.first().copied() else {
        return false;
    };
    if !matches!(
        first,
        "yes" | "yeah" | "yep" | "yup" | "sure" | "ok" | "okay" | "alright" | "please"
    ) {
        return false;
    }
    let allowed = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "alright", "please", "do", "it",
        "that", "go", "ahead", "thanks", "thank", "you", "sounds", "good", "right", "all",
    ];
    tokens.iter().all(|t| allowed.contains(t))
}

fn is_clear_no(clean: &str) -> bool {
    match clean {
        "not now" | "no thanks" | "no thank you" | "i'm good" | "im good" => return true,
        _ => {}
    }
    let tokens: Vec<&str> = clean.split_whitespace().collect();
    let Some(first) = tokens.first().copied() else {
        return false;
    };
    if !matches!(first, "no" | "nope" | "nah" | "negative" | "don't") {
        return false;
    }
    let allowed = [
        "no", "nope", "nah", "negative", "don't", "do", "not", "now", "thanks", "thank", "you",
        "it", "that", "i'm", "im", "good",
    ];
    tokens.iter().all(|t| allowed.contains(t))
}

// ---------------------------------------------------------------------------
// Voiceprint (existing phone format, shared_preferences key
// `flutter.nexus.voice.voiceprint`, version 3, 192-dim L2 vector, threshold 0.47)

#[derive(Clone, Debug, PartialEq)]
pub struct VoiceprintProfile {
    pub embedding: Vec<f32>,
}

pub fn parse_voiceprint(raw: &str) -> Option<VoiceprintProfile> {
    let value: serde_json::Value = serde_json::from_str(raw).ok()?;
    let version = value.get("version").and_then(|v| v.as_u64()).unwrap_or(0);
    if version != 3 {
        return None;
    }
    let arr = value.get("embedding")?.as_array()?;
    if arr.len() != 192 {
        return None;
    }
    let mut embedding = Vec::with_capacity(192);
    for item in arr {
        let number = item.as_f64()? as f32;
        if !number.is_finite() {
            return None;
        }
        embedding.push(number);
    }
    let norm = embedding.iter().map(|v| v * v).sum::<f32>().sqrt();
    if !norm.is_finite() || norm <= 1e-6 {
        return None;
    }
    for value in &mut embedding {
        *value /= norm;
    }
    Some(VoiceprintProfile { embedding })
}

pub fn load_voiceprint_profile() -> Option<VoiceprintProfile> {
    let raw = if let Ok(path) = std::env::var("NEXUS_VOICEPRINT_PREFS") {
        crate::nexus::read_pref_string_at(Path::new(&path), VOICEPRINT_PREF_KEY)?
    } else {
        crate::nexus::read_pref_string(VOICEPRINT_PREF_KEY)?
    };
    parse_voiceprint(&raw)
}

extern "C" {
    fn nexus_ort_embed(
        model: *const u8,
        model_len: usize,
        wave: *const f32,
        samples: usize,
        out: *mut f32,
    ) -> i32;
}

static MODEL_BYTES: &[u8] = include_bytes!("../../assets/voice/titanet_s_tuned.onnx");
static EMBED_LOCK: Mutex<()> = Mutex::new(());

fn embed_pcm(pcm: &[i16]) -> Option<Vec<f32>> {
    let wave = pcm_to_voiceprint_input(pcm)?;
    let mut out = [0.0f32; 192];
    let _guard = EMBED_LOCK.lock().ok()?;
    let code = unsafe {
        nexus_ort_embed(
            MODEL_BYTES.as_ptr(),
            MODEL_BYTES.len(),
            wave.as_ptr(),
            wave.len(),
            out.as_mut_ptr(),
        )
    };
    if code != 0 {
        return None;
    }
    let mut norm = 0.0f32;
    for v in &out {
        if !v.is_finite() {
            return None;
        }
        norm += v * v;
    }
    let norm = norm.sqrt();
    if !norm.is_finite() || norm <= 1e-6 {
        return None;
    }
    Some(out.iter().map(|v| v / norm).collect())
}

/// Keeps the spoken part of a 16 kHz mono signal and returns at most 3 s of it,
/// matching the existing phone voiceprint preprocessing.
fn pcm_to_voiceprint_input(pcm: &[i16]) -> Option<Vec<f32>> {
    const MIN_SAMPLES: usize = 4000;
    const MAX_SAMPLES: usize = 48000;
    const FRAME: usize = 320;
    if pcm.len() < MIN_SAMPLES {
        return None;
    }
    let mut start = 0usize;
    let mut end = pcm.len();
    let frames = pcm.len() / FRAME;
    if frames > 0 {
        let mut energies = Vec::with_capacity(frames);
        let mut peak = 0.0f32;
        for frame in pcm.chunks_exact(FRAME).take(frames) {
            let rms = (frame
                .iter()
                .map(|&s| {
                    let v = s as f32 / 32768.0;
                    v * v
                })
                .sum::<f32>()
                / FRAME as f32)
                .sqrt();
            if rms > peak {
                peak = rms;
            }
            energies.push(rms);
        }
        let gate = (peak * 0.05).max(0.004);
        let first = energies.iter().position(|&e| e >= gate).unwrap_or(0);
        let last = energies
            .iter()
            .rposition(|&e| e >= gate)
            .unwrap_or(frames.saturating_sub(1));
        start = first * FRAME;
        end = ((last + 1) * FRAME).min(pcm.len());
    }
    start = start.saturating_sub(1600);
    end = (end + 1600).min(pcm.len());
    if end.saturating_sub(start) < MIN_SAMPLES {
        start = start.min(pcm.len().saturating_sub(MIN_SAMPLES));
        end = pcm.len();
    }
    if end.saturating_sub(start) < MIN_SAMPLES {
        return None;
    }
    if end - start > MAX_SAMPLES {
        // Centre the 3 s window on the loudest 20 ms frame.
        let mut best = start;
        let mut best_energy = 0.0f32;
        for (i, frame) in pcm[start..end].chunks_exact(FRAME).enumerate() {
            let energy: f32 = frame.iter().map(|&s| (s as f32).abs()).sum();
            if energy > best_energy {
                best_energy = energy;
                best = start + i * FRAME;
            }
        }
        start = best.saturating_sub(MAX_SAMPLES / 3);
        if end - start > MAX_SAMPLES {
            end = start + MAX_SAMPLES;
        }
        if end.saturating_sub(start) < MIN_SAMPLES {
            end = pcm.len();
            start = end.saturating_sub(MAX_SAMPLES);
        }
    }
    Some(
        pcm[start..end]
            .iter()
            .map(|&s| s as f32 / 32768.0)
            .collect(),
    )
}

fn cosine(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() || a.is_empty() {
        return 0.0;
    }
    let mut dot = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for (x, y) in a.iter().zip(b.iter()) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    if na <= 1e-9 || nb <= 1e-9 {
        return 0.0;
    }
    dot / (na.sqrt() * nb.sqrt())
}

pub fn check_speaker_pcm(pcm: &[i16], profile: &VoiceprintProfile) -> VoiceMatch {
    let Some(embedding) = embed_pcm(pcm) else {
        return VoiceMatch::ModelUnavailable;
    };
    let score = cosine(&embedding, &profile.embedding);
    if score >= VOICEPRINT_THRESHOLD {
        VoiceMatch::Owner { score }
    } else {
        VoiceMatch::Other { score }
    }
}

pub fn check_speaker_wav(path: &Path) -> VoiceMatch {
    let Some(profile) = load_voiceprint_profile() else {
        return VoiceMatch::NoVoiceprint;
    };
    let Some(pcm) = read_wav_pcm16(path) else {
        return VoiceMatch::ModelUnavailable;
    };
    check_speaker_pcm(&pcm, &profile)
}

/// Reads a validated WAV file and returns mono 16 kHz signed 16-bit samples.
pub fn read_wav_pcm16(path: &Path) -> Option<Vec<i16>> {
    crate::wav_input::read_wav_pcm16(path).ok()
}

/// Writes a synthetic test voiceprint JSON in the existing phone format.
pub fn voiceprint_json(embedding: &[f32]) -> Option<String> {
    if embedding.len() != 192 {
        return None;
    }
    Some(
        json!({
            "version": 3,
            "model": "TitaNet-S (short-speech tuned)",
            "dim": 192,
            "embedding": embedding,
        })
        .to_string(),
    )
}

/// Used by the synthetic-voice test: embed a WAV read from disk.
pub fn embed_wav_for_test(path: &Path) -> Option<Vec<f32>> {
    embed_pcm(&read_wav_pcm16(path)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{Local, TimeZone};
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_SEQ: AtomicU64 = AtomicU64::new(0);

    fn temp_log(name: &str) -> PathBuf {
        let n = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "nexus-proactive-test-{}-{n}-{name}.log",
            std::process::id()
        ))
    }

    fn at(hour: u32, minute: u32, second: u32) -> DateTime<Local> {
        Local
            .with_ymd_and_hms(2026, 12, 24, hour, minute, second)
            .single()
            .unwrap()
    }

    fn owner() -> VoiceMatch {
        VoiceMatch::Owner { score: 0.8 }
    }

    fn enabled(log: &Path) -> ProactiveEngine {
        let mut engine = ProactiveEngine::new(log.to_path_buf());
        engine.set_settings(ProactiveSettings {
            enabled: true,
            quiet_start: 23,
            quiet_end: 8,
        });
        engine
    }

    fn cleanup(path: &Path) {
        let _ = fs::remove_file(path);
    }

    #[test]
    fn first_version_cases() {
        // 1. a question at 15:00 gives one offer
        let log = temp_log("question");
        let mut e = enabled(&log);
        let r = e.trigger_question("where is my charger", &owner(), at(15, 0, 0));
        let offer_line = match &r {
            TriggerResult::Offer { line, .. } => line.clone(),
            other => panic!("expected offer, got {other:?}"),
        };
        assert_eq!(offer_line, OFFER_QUESTION_LOOK);
        assert!(e.has_pending());
        // A second trigger while the offer is pending does not stack.
        assert_eq!(
            e.trigger_question("how do I do this", &owner(), at(15, 0, 2)),
            TriggerResult::None
        );
        cleanup(&log);
        println!("CASE 1 question at 15:00: PASS (one offer: {offer_line})");

        // 2. a command failing twice gives one offer
        let log = temp_log("failure");
        let mut e = enabled(&log);
        assert_eq!(
            e.note_command_result("open chrome", false, &owner(), at(15, 10, 0)),
            TriggerResult::None
        );
        let r = e.note_command_result("open chrome", false, &owner(), at(15, 10, 5));
        match r {
            TriggerResult::Offer { line, reason } => {
                assert_eq!(reason, OfferReason::CommandFailedTwice { command: "open chrome".into() });
                assert_eq!(line, OFFER_TRY_ANOTHER_WAY);
                println!("CASE 2 command failing twice: PASS (one offer: {line})");
            }
            other => panic!("expected offer, got {other:?}"),
        }
        // A third failure in the same streak does not offer again.
        assert_eq!(
            e.note_command_result("open chrome", false, &owner(), at(15, 10, 8)),
            TriggerResult::None
        );
        cleanup(&log);

        // 3. clear yes runs action; no or silence does not
        let log = temp_log("yes");
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(15, 20, 0));
        e.hold_silence_until_spoken();
        e.on_speech_finished(at(15, 20, 2));
        let reply = e.handle_reply("yes", &owner(), at(15, 20, 4));
        assert!(matches!(
            reply,
            ReplyResult::Yes { action: ProactiveAction::AnswerQuestion { .. } }
        ));
        assert!(!e.has_pending());
        cleanup(&log);
        println!("CASE 3a clear yes: PASS (action AnswerQuestion returned)");

        let log = temp_log("no");
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(15, 25, 0));
        let reply = e.handle_reply("no thanks", &owner(), at(15, 25, 2));
        assert_eq!(reply, ReplyResult::Declined { reason: "declined" });
        assert!(!e.has_pending());
        // Cooldown blocks another offer for 5 minutes.
        assert_eq!(
            e.trigger_question("how do I do this", &owner(), at(15, 28, 0)),
            TriggerResult::None
        );
        assert_eq!(
            e.trigger_question("how do I do this", &owner(), at(15, 30, 1)),
            TriggerResult::None
        );
        assert!(matches!(
            e.trigger_question("how do I do this", &owner(), at(15, 30, 2)),
            TriggerResult::Offer { .. }
        ));
        cleanup(&log);
        println!("CASE 3b clear no: PASS (no action, cooldown 5 minutes)");

        let log = temp_log("silence");
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(15, 40, 0));
        assert_eq!(e.tick(at(15, 40, 5)), None);
        let dropped = e.tick(at(15, 40, 6));
        assert_eq!(dropped, Some(ReplyResult::Dropped { reason: "silence 6s" }));
        assert!(!e.has_pending());
        // Late "yes" after silence must not act.
        assert_eq!(
            e.handle_reply("yes", &owner(), at(15, 40, 7)),
            ReplyResult::NotPending
        );
        cleanup(&log);
        println!("CASE 3c 6s silence: PASS (offer dropped, no action, late yes ignored)");

        // 4. quiet hours at 23:30 gives no offer
        let log = temp_log("quiet");
        let mut e = enabled(&log);
        assert_eq!(
            e.trigger_question("where is my charger", &owner(), at(23, 30, 0)),
            TriggerResult::None
        );
        assert!(!e.has_pending());
        assert!(e.log_lines().iter().any(|l| l.contains("quiet_hours")));
        cleanup(&log);
        println!("CASE 4 quiet hours at 23:30: PASS (no offer, logged quiet_hours)");

        // 5. 3 offers in one hour gives only 2
        let log = temp_log("limit");
        let mut e = enabled(&log);
        for (i, (minute, reply)) in [(0u32, "no"), (10, "no"), (20, "no")].iter().enumerate() {
            let hour = 15;
            let r = e.trigger_question(
                &format!("where is my item {i}"),
                &owner(),
                at(hour, *minute, 0),
            );
            if i < 2 {
                assert!(matches!(r, TriggerResult::Offer { .. }), "offer {i} expected");
                // Decline and wait out the 5-minute cooldown before the next try.
                if *reply == "no" {
                    let _ = e.handle_reply("no", &owner(), at(hour, *minute, 2));
                }
                e.on_speech_finished(at(hour, *minute, 12));
                let wait = at(hour, minute + 6, 0);
                let _ = e.tick(wait);
            } else {
                // Next trigger after cooldown, still in the same hour with 2 offers already.
                let wait = at(hour, minute + 6, 0);
                let _ = e.tick(wait);
                let r2 = e.trigger_question("where is my item 2", &owner(), wait);
                assert_eq!(r2, TriggerResult::None);
            }
        }
        // Explicitly the third attempt (after 5-minute cooldown, within the hour).
        assert!(e.log_lines().iter().any(|l| l.contains("hourly_limit")));
        cleanup(&log);
        println!("CASE 5 three offers in one hour: PASS (only 2 offers, third blocked by hourly_limit)");

        // 6. another voice gets no offer
        let log = temp_log("guest");
        let mut e = enabled(&log);
        let r = e.trigger_question(
            "where is my charger",
            &VoiceMatch::Other { score: 0.3 },
            at(15, 50, 0),
        );
        assert_eq!(r, TriggerResult::None);
        assert!(!e.has_pending());
        assert!(e.log_lines().iter().any(|l| l.contains("guest_voice")));
        cleanup(&log);
        println!("CASE 6 another voice: PASS (no offer, logged guest_voice)");

        // 7. "stop" ends the offer and Nexus stays quiet
        let log = temp_log("stop");
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(16, 0, 0));
        let reply = e.handle_reply("stop", &owner(), at(16, 0, 2));
        assert_eq!(reply, ReplyResult::Dropped { reason: "stop" });
        assert!(!e.has_pending());
        // Start of another offer must be blocked by cooldown and say nothing.
        assert_eq!(
            e.trigger_question("how do I do this", &owner(), at(16, 1, 0)),
            TriggerResult::None
        );
        cleanup(&log);
        println!("CASE 7 stop: PASS (offer dropped, no further speech, cooldown active)");
    }

    #[test]
    fn logger_records_offer_yes_no_with_reason() {
        let log = temp_log("log");
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(15, 0, 0));
        let _ = e.handle_reply("yes", &owner(), at(15, 0, 2));
        let _ = e.trigger_question("how do I do this", &owner(), at(15, 10, 0));
        let _ = e.handle_reply("no", &owner(), at(15, 10, 2));
        let lines = e.log_lines();
        assert!(lines.iter().any(|l| l.contains("offer [loud_question]")));
        assert!(lines.iter().any(|l| l.contains("yes [clear yes]")));
        assert!(lines.iter().any(|l| l.contains("no [declined]")));
        cleanup(&log);
    }

    #[test]
    fn proactive_log_never_stores_the_heard_words() {
        let log = temp_log("privacy");
        let mut e = enabled(&log);
        let secret = "where is my SECRET-CHARGE-42";
        let _ = e.trigger_question(secret, &owner(), at(15, 0, 0));
        let _ = e.handle_reply("yes", &owner(), at(15, 0, 2));
        let raw = fs::read_to_string(&log).unwrap();
        assert!(!raw.contains("SECRET-CHARGE-42"), "raw log leaked: {raw}");
        assert!(!e.log_lines().join("\n").contains("SECRET-CHARGE-42"));
        let entries = e.recent_log_entries(10);
        assert!(!serde_json::to_string(&entries).unwrap().contains("SECRET-CHARGE-42"));
        assert!(raw.contains("redacted voice"));
        cleanup(&log);
    }

    #[test]
    fn restart_keeps_setting_and_log() {
        let log = temp_log("restart");
        let state = temp_log("state").with_extension("json");
        let _ = fs::remove_file(&state);
        let mut e = enabled(&log);
        let _ = e.trigger_question("where is my charger", &owner(), at(15, 0, 0));
        let _ = e.handle_reply("yes", &owner(), at(15, 0, 2));
        // Settings persistence path used by Settings rows.
        crate::nexus::set_state_value_at(&state, "proactiveHelp", json!(true)).unwrap();
        crate::nexus::set_state_value_at(&state, "proactiveQuietStart", json!(22)).unwrap();
        crate::nexus::set_state_value_at(&state, "proactiveQuietEnd", json!(7)).unwrap();
        let saved = crate::nexus::read_json_object(&state);
        let settings = crate::nexus::settings_from_state(&saved);
        assert!(settings.proactive_help);
        assert_eq!(settings.proactive_quiet_start, 22);
        assert_eq!(settings.proactive_quiet_end, 7);
        // New process: engine reads the existing log and keeps the history.
        let e2 = ProactiveEngine::new(log.clone());
        let lines = e2.log_lines();
        assert!(lines.iter().any(|l| l.contains("offer [loud_question]")));
        assert!(lines.iter().any(|l| l.contains("yes [clear yes]")));
        // Raw log has parsed JSON lines.
        let raw = fs::read_to_string(&log).unwrap();
        assert_eq!(raw.lines().count(), 2);
        cleanup(&log);
        cleanup(&state);
        println!("CASE 8 restart: PASS (setting saved and log kept)");
    }

    #[test]
    fn quiet_hours_default_and_edges() {
        let s = ProactiveSettings::default();
        assert!(!s.enabled);
        assert_eq!(s.quiet_start, 23);
        assert_eq!(s.quiet_end, 8);
        assert!(!s.in_quiet_hours(at(22, 59, 59)));
        assert!(s.in_quiet_hours(at(23, 0, 0)));
        assert!(s.in_quiet_hours(at(23, 30, 0)));
        assert!(s.in_quiet_hours(at(0, 0, 0)));
        assert!(s.in_quiet_hours(at(7, 59, 59)));
        assert!(!s.in_quiet_hours(at(8, 0, 0)));
        assert!(!s.in_quiet_hours(at(15, 0, 0)));
    }

    #[test]
    fn question_detection_examples() {
        assert!(looks_like_loud_question("where is my charger"));
        assert!(looks_like_loud_question("how do I do this"));
        assert!(looks_like_loud_question("Why is this not working?"));
        assert!(!looks_like_loud_question("Nexus, where is my charger"));
        assert!(!looks_like_loud_question("open chrome"));
        assert!(!looks_like_loud_question("scroll down"));
        assert!(!looks_like_loud_question("turn it off"));
    }

    #[test]
    fn yes_no_stop_rules() {
        assert!(is_clear_yes("yes"));
        assert!(is_clear_yes("yes please"));
        assert!(is_clear_yes("yeah do it"));
        assert!(!is_clear_yes("yes but no"));
        assert!(!is_clear_yes("maybe"));
        assert!(is_clear_no("no"));
        assert!(is_clear_no("no thanks"));
        assert!(!is_clear_no("nobody knows"));
        assert!(is_stop_reply("stop"));
        assert!(is_stop_reply("stop it"));
        assert!(is_stop_reply("never mind"));
        assert!(is_stop_reply("forget it"));
        assert!(!is_stop_reply("stopping by later"));
    }

    fn r54_fixture(name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../test/fixtures/r54_voice")
            .join(name)
    }

    fn average_embedding(samples: &[Vec<f32>]) -> Vec<f32> {
        let mut mean = vec![0.0f32; 192];
        for s in samples {
            for (m, v) in mean.iter_mut().zip(s.iter()) {
                *m += *v;
            }
        }
        let norm = mean.iter().map(|v| v * v).sum::<f32>().sqrt();
        if norm > 1e-6 {
            for v in &mut mean {
                *v /= norm;
            }
        }
        mean
    }

    #[test]
    fn r54_real_audio_scores_and_gate() {
        use crate::proactive::{pc_voice_gate, PcVoiceGate};
        let owner_a = embed_wav_for_test(&r54_fixture("owner_a.wav"))
            .expect("owner_a embedding (needs libonnxruntime)");
        let owner_b = embed_wav_for_test(&r54_fixture("owner_b.wav")).unwrap();
        let owner_c = embed_wav_for_test(&r54_fixture("owner_c.wav")).unwrap();
        let profile = VoiceprintProfile {
            embedding: average_embedding(&[owner_a, owner_b, owner_c]),
        };
        let mut results = std::collections::HashMap::new();
        for name in [
            "owner_replay.wav",
            "owner_a.wav",
            "owner_noisy.wav",
            "owner_pitch_up.wav",
            "owner_pitch_down.wav",
            "owner_cut.wav",
            "owner_loop.wav",
            "tts_siwis_nexus.wav",
            "other_siwis.wav",
        ] {
            let pcm = read_wav_pcm16(&r54_fixture(name)).unwrap();
            let result = check_speaker_pcm(&pcm, &profile);
            println!("R54 {name}: {result:?}");
            results.insert(name, result);
        }
        // Exact replayed owner recording and the loop are accepted.
        assert!(matches!(results["owner_replay.wav"], VoiceMatch::Owner { score } if score >= PC_VOICEPRINT_AUTO_THRESHOLD));
        assert!(matches!(results["owner_loop.wav"], VoiceMatch::Owner { score } if score >= PC_VOICEPRINT_AUTO_THRESHOLD));
        // A synthetic TTS and a different speaker are refused outright.
        assert!(matches!(results["tts_siwis_nexus.wav"], VoiceMatch::Other { .. }));
        assert!(matches!(results["other_siwis.wav"], VoiceMatch::Other { .. }));
        assert_eq!(pc_voice_gate(results.get("tts_siwis_nexus.wav"), true), PcVoiceGate::Refuse);
        assert_eq!(pc_voice_gate(results.get("other_siwis.wav"), true), PcVoiceGate::Refuse);
        // A pitch-shifted copy is a similar voice: it must not auto-run.
        for name in ["owner_pitch_up.wav", "owner_pitch_down.wav"] {
            let g = pc_voice_gate(results.get(name), true);
            assert_ne!(g, PcVoiceGate::Allow, "{name} auto-ran: {g:?}");
            assert_eq!(g, PcVoiceGate::ConfirmOnScreen, "{name}");
        }
        // Noisy owner and a cut clip also cannot auto-run.
        assert_ne!(pc_voice_gate(results.get("owner_noisy.wav"), true), PcVoiceGate::Allow);
        assert_eq!(pc_voice_gate(results.get("owner_cut.wav"), true), PcVoiceGate::Refuse);
        // No enrolled voiceprint: PC-changing commands ask once on screen;
        // questions do not need confirmation.
        assert_eq!(pc_voice_gate(Some(&VoiceMatch::NoVoiceprint), true), PcVoiceGate::ConfirmOnScreen);
        assert_eq!(pc_voice_gate(None, true), PcVoiceGate::ConfirmOnScreen);
        assert_eq!(pc_voice_gate(Some(&VoiceMatch::NoVoiceprint), false), PcVoiceGate::Allow);
        assert_eq!(pc_voice_gate(Some(&VoiceMatch::Owner { score: 0.95 }), false), PcVoiceGate::Allow);
        assert_eq!(pc_voice_gate(Some(&VoiceMatch::ModelUnavailable), true), PcVoiceGate::Refuse);
    }

    #[test]
    fn real_speaker_voiceprint_check() {
        let Ok(owner_wav) = std::env::var("NEXUS_SPEAKER_TEST_OWNER_WAV") else {
            return;
        };
        let guest_wav = std::env::var("NEXUS_SPEAKER_TEST_GUEST_WAV").unwrap();
        let owner_match = check_speaker_wav(Path::new(&owner_wav));
        let guest_match = check_speaker_wav(Path::new(&guest_wav));
        println!("SPEAKER owner wav: {owner_match:?}");
        println!("SPEAKER guest wav: {guest_match:?}");
        assert!(owner_match.is_owner(), "owner synthetic voice must match voiceprint");
        assert!(matches!(guest_match, VoiceMatch::Other { .. }), "guest synthetic voice must be rejected");
        let log = temp_log("speaker");
        let mut e = enabled(&log);
        let r = e.trigger_question("where is my charger", &owner_match, at(15, 0, 0));
        assert!(matches!(r, TriggerResult::Offer { .. }));
        e.on_speech_finished(at(15, 0, 1));
        let r = e.trigger_question("where is my charger", &guest_match, at(15, 10, 0));
        assert_eq!(r, TriggerResult::None);
        cleanup(&log);
        println!("CASE 6b real TitaNet synthetic voices: PASS (owner offer, other voice no offer)");
    }

    #[test]
    fn clear_log_deletes_file_and_entries() {
        let log = temp_log("clear");
        let mut e = enabled(&log);
        let r = e.trigger_question("where is my charger", &owner(), at(15, 0, 0));
        assert!(matches!(r, TriggerResult::Offer { .. }));
        assert!(log.exists());
        assert!(!e.recent_log_entries(10).is_empty());
        assert!(e.clear_log().is_ok());
        assert!(!log.exists(), "clear must delete the log file");
        assert!(e.recent_log_entries(10).is_empty());
        let fresh = ProactiveEngine::new(log.clone());
        assert!(fresh.recent_log_entries(10).is_empty());
        assert!(e.clear_log().is_ok(), "clearing an absent log is not an error");
        cleanup(&log);
    }

    #[test]
    fn voiceprint_parse_and_reject_bad() {
        let mut emb = vec![0.0f32; 192];
        emb[0] = 1.0;
        let raw = voiceprint_json(&emb).unwrap();
        let profile = parse_voiceprint(&raw).unwrap();
        assert_eq!(profile.embedding.len(), 192);
        assert!((profile.embedding[0] - 1.0).abs() < 1e-6);
        assert!(parse_voiceprint("{}").is_none());
        assert!(parse_voiceprint(&raw.replace("\"version\":3", "\"version\":2")).is_none());
    }
    #[test]
    fn r54_log_is_bounded_sanitized_and_symlink_safe() {
        let log = temp_log("r54_bounded");
        let mut e = ProactiveEngine::new(log.clone());
        for i in 0..600 {
            e.write_record(
                at(15, 0, i % 60),
                if i % 2 == 0 { "offer" } else { "bogus" },
                "bad\u{202e}reason",
                &format!("line {} \u{200b}{}", i, "x".repeat(500)),
                &format!("\u{0007}{}", "y".repeat(500)),
            );
        }
        let meta = fs::metadata(&log).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        }
        assert!(meta.len() <= MAX_LOG_BYTES, "log file must stay capped: {}", meta.len());
        let raw = fs::read_to_string(&log).unwrap();
        for line in raw.lines() {
            assert!(line.len() <= MAX_LOG_LINE_BYTES);
            assert!(!line.contains('\u{202e}'));
            assert!(!line.contains('\u{200b}'));
            assert!(!line.contains('\u{0007}'));
            let v: serde_json::Value = serde_json::from_str(line).unwrap();
            assert!(KNOWN_EVENTS.contains(&v["event"].as_str().unwrap()));
        }
        let fresh = ProactiveEngine::new(log.clone());
        assert!(fresh.recent_log_entries(2000).len() <= 1000);
        cleanup(&log);

        let victim = temp_log("r54_victim");
        fs::write(&victim, b"do not touch").unwrap();
        let link = temp_log("r54_link");
        let _ = fs::remove_file(&link);
        #[cfg(unix)]
        std::os::unix::fs::symlink(&victim, &link).unwrap();
        let mut link_engine = ProactiveEngine::new(link.clone());
        link_engine.write_record(at(15, 0, 0), "skip", "r", "d", "");
        assert_eq!(fs::read(&victim).unwrap(), b"do not touch");
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        let _ = fs::remove_file(&link);
        let _ = fs::remove_file(&victim);
    }

    #[test]
    fn r54_reset_restores_defaults_and_caps_trigger_text() {
        let log = temp_log("r54_reset");
        let mut e = enabled(&log);
        let huge = format!("where is my charger {}", "z".repeat(5000));
        let r = e.trigger_question(&huge, &owner(), at(15, 0, 0));
        assert!(matches!(r, TriggerResult::Offer { .. }));
        assert!(e.has_pending());
        e.reset_to_defaults();
        assert!(!e.settings().enabled);
        assert_eq!(e.settings().quiet_start, DEFAULT_QUIET_START);
        assert_eq!(e.settings().quiet_end, DEFAULT_QUIET_END);
        assert!(!e.has_pending());
        assert!(e.recent_log_entries(10).is_empty());
        cleanup(&log);
    }

    #[test]
    fn r55_one_step_erase_removes_local_log_and_temp_files() {
        let base = std::env::temp_dir().join(format!("nexus-r55-erase-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();
        let log = base.join("proactive_help.log");
        fs::write(&log, b"{\"event\":\"offer\"}\n").unwrap();
        let mut dirs = Vec::new();
        for name in ["capture", "speech", "preview"] {
            let dir = base.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("private.bin"), b"secret").unwrap();
            dirs.push(dir);
        }
        assert!(erase_storage_paths(&log, &dirs).is_ok());
        assert!(!log.exists());
        for dir in &dirs {
            assert!(!dir.exists(), "temp dir must be gone: {}", dir.display());
        }
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn r56_partial_log_tail_is_ignored_and_repaired_on_next_write() {
        let log = temp_log("r56_partial");
        let mut e = ProactiveEngine::new(log.clone());
        e.write_record(at(15, 0, 0), "skip", "r", "first whole", "");
        // Simulate SIGKILL in the middle of a later append line.
        {
            use std::io::Write as _;
            let mut f = OpenOptions::new().append(true).open(&log).unwrap();
            f.write_all(b"{\"event\":\"offer\",\"half\":").unwrap();
        }
        let loaded = ProactiveEngine::new(log.clone());
        assert_eq!(loaded.recent_log_entries(10).len(), 1, "partial line is not a record");
        let mut e2 = ProactiveEngine::new(log.clone());
        e2.write_record(at(15, 0, 1), "skip", "r", "second whole", "");
        let raw = fs::read_to_string(&log).unwrap();
        assert!(raw.ends_with('\n'));
        let lines: Vec<&str> = raw.lines().collect();
        assert_eq!(lines.len(), 2, "partial tail must be dropped: {raw:?}");
        for line in lines {
            let v: serde_json::Value = serde_json::from_str(line).expect("each line valid json");
            assert!(KNOWN_EVENTS.contains(&v["event"].as_str().unwrap()));
        }
        assert!(!raw.contains("\"half\""));
        // Voice text is redacted, so both records show the redacted marker.
        assert_eq!(raw.matches("redacted voice").count(), 2);
        cleanup(&log);
    }

}
