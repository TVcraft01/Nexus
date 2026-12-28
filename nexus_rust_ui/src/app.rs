//! The chat screen: sidebar, header with model picker, message list, composer.
//!
//! Colours and type follow the Flutter shell's default Dusk theme and its
//! `NexusUiColors::fromTheme` derivation, so the two windows show the same
//! design. In `--bench` mode the app scrolls the message list by itself for
//! four seconds, records frame intervals and RSS, prints one JSON line and
//! closes.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use eframe::egui::{self, Align, Color32, CornerRadius, FontFamily, FontId, Layout, Margin, Pos2, Rect, RichText, Stroke};

use crate::nexus::{self, ChatMessage, ChatSessionInfo, SplitBridge};

use crate::command_router::{self, Command, Verdict};
use crate::desktop::{approval_prompt_text, monotonic_ms, ApprovalInput};
use crate::desktop_action::{self, DesktopEvent, Handle};
use crate::icons::{draw_icon, Icon};
use crate::screens::{compact_button, Screens, Tab};
use crate::theme::*;

const SCROLL_SPEED_PX_S: f32 = 600.0;
const BENCH_IDLE_BEFORE_SCROLL: Duration = Duration::from_millis(1500);
const BENCH_SCROLL_DURATION: Duration = Duration::from_secs(4);
const LIST_SAMPLE_DELAY: Duration = Duration::from_millis(500);

enum BackendMsg {
    Models(Result<Vec<String>, String>),
    Reply(Result<String, String>),
}

#[derive(Clone)]
enum VoiceConfirmAction {
    Command(Command),
    Routine(crate::routines::Routine),
    SpeakLine(String),
}

#[derive(Clone)]
struct VoiceConfirm {
    action: VoiceConfirmAction,
    prompt: String,
    handle: Arc<Handle>,
    request_id: String,
    action_label: String,
    target: String,
    app: String,
    reason: String,
}

/// The exact line the confirmation dialog shows. Every untrusted title or
/// spoken phrase passes through one sanitizer so the card and any follow-up
/// line always name the same target.
fn voice_confirm_question(prompt: &str) -> String {
    format!(
        "Voice is not confirmed as TV. Allow \"{}\"?",
        crate::desktop::display_text(prompt, 200)
    )
}

/// Gate prompt for the voice confirmation card: names the request id, action,
/// sanitized target, app and reason, using the same sanitizer as every Allow.
fn voice_confirm_prompt_text(
    request_id: &str,
    action: &str,
    target: &str,
    app: &str,
    reason: &str,
) -> String {
    format!(
        "Voice is not confirmed as TV. {}",
        approval_prompt_text(request_id, action, target, app, reason)
    )
}

/// Spoken phrases that attempt to approve a pending voice confirmation. They
/// still go through the request-id gate as a Voice input, which always refuses.
fn is_spoken_approval_phrase(heard: &str) -> bool {
    let n = heard
        .trim()
        .to_ascii_lowercase()
        .replace(|c: char| !c.is_ascii_alphanumeric() && !c.is_whitespace(), " ");
    let words: Vec<&str> = n.split_whitespace().collect();
    if words.is_empty() || words.len() > 6 {
        return false;
    }
    words.iter().any(|w| {
        matches!(
            *w,
            "yes" | "yeah" | "yep" | "yup" | "ok" | "okay" | "allow" | "confirm"
                | "confirmed" | "proceed" | "sure" | "accept"
        )
    })
}

fn is_spoken_deny_phrase(heard: &str) -> bool {
    let n = heard
        .trim()
        .to_ascii_lowercase()
        .replace(|c: char| !c.is_ascii_alphanumeric() && !c.is_whitespace(), " ");
    let words: Vec<&str> = n.split_whitespace().collect();
    words.len() <= 4
        && words.iter().any(|w| {
            matches!(*w, "no" | "nope" | "deny" | "cancel" | "stop" | "reject" | "refuse")
        })
}

#[derive(Clone)]
struct DesktopCard {
    request_id: String,
    action: String,
    target: String,
    app: String,
    path: String,
    image_size: (u32, u32),
    hit: [f32; 4],
    needs_allow: Option<String>,
    status: String,
    close_only: bool,
}

pub struct NexusApp {
    screens: Screens,
    chats: Vec<ChatSessionInfo>,
    active_chat: Option<String>,
    thread: Vec<ChatMessage>,
    input: String,
    selected_model: Option<String>,
    models: Vec<String>,
    models_loaded: bool,
    list_error: Option<String>,
    thinking: bool,
    bridge_ok: bool,
    bridge_note: String,
    fonts: Fonts,
    backend_tx: Sender<BackendMsg>,
    backend_rx: Receiver<BackendMsg>,
    pending_prompt: Option<String>,
    attach_sheet: bool,
    attach_picker: Option<&'static str>,
    attach_entries: Vec<(String, PathBuf)>,
    pending_attach: Option<(String, String, String)>,
    attach_send_path: Option<String>,
    attach_send_peers: Vec<(String, String)>,
    home_status: Option<(String, Instant)>,
    image_cache: HashMap<String, Option<egui::TextureHandle>>,
    composer_web: bool,
    composer_memory: bool,

    // PC voice: open window, sound-alike dictionary, ducking and speech.
    voice: crate::pc_voice::PcVoice,
    clarify_mic: crate::pc_voice::ClarifyListen,
    voice_dict: Option<crate::pc_voice::PcDictionary>,
    duck: crate::ducking::VoiceDuck,
    speech: crate::speech::Speech,
    listener: crate::recognizer::PcListener,
    routine_pending: Option<String>,
    routine_queue: std::collections::VecDeque<String>,
    routine_parts: Vec<String>,
    routine_ok: bool,
    routine_active: bool,
    last_routine_check: Instant,

    // Local desktop actions: typed commands that act on this PC.
    desktop_tx: Sender<DesktopEvent>,
    desktop_rx: Receiver<DesktopEvent>,
    desktop_handle: Option<Arc<Handle>>,
    desktop_card: Option<DesktopCard>,
    desktop_texture: Option<(String, egui::TextureHandle)>,
    desktop_prompt: Option<String>,
    desktop_stopping: bool,
    last_pointer_press: Option<(Pos2, u64)>,
    local_command_owner: bool,
    voice_confirm: Option<VoiceConfirm>,
    typed_command: crate::typed_command::TypedCommandGate,
    proactive: crate::proactive::ProactiveEngine,

    // Bench-only state.
    bench: bool,
    first_frame: Option<Instant>,
    first_frame_epoch_ms: Option<u64>,
    list_ready_ms: Option<f64>,
    list_sample_at: Option<Instant>,
    rss_first_kb: u64,
    rss_list_kb: u64,
    rss_steady_kb: u64,
    steady_at: Option<Instant>,
    scroll_y: f32,
    last_update: Option<Instant>,
    frame_starts: Vec<Instant>,
    finished: bool,
    passes: u32,
    bridge: Option<SplitBridge>,
}

impl NexusApp {
    pub fn new(cc: &eframe::CreationContext<'_>, bench: bool) -> Self {
        crate::key_activity::start_watcher();
        nexus::cleanup_stale_temp_files();
        nexus::harden_documents_storage();
        load_saved_theme();
        let fonts = install_fonts(&cc.egui_ctx);
        apply_style(&cc.egui_ctx);

        let (active, chats) = nexus::load_chats();
        let thread = chats
            .iter()
            .find(|session| Some(&session.id) == active.as_ref())
            .map(|session| session.entries.clone())
            .unwrap_or_default();

        let (tx, rx) = mpsc::channel::<BackendMsg>();

        // Same startup path as the PC app: start the local split core and ask
        // the local Ollama for its model list.
        let bridge = match SplitBridge::start() {
            Ok(bridge) => {
                let note = format!(
                    "core started: {} (model: {})",
                    bridge.binary.display(),
                    bridge
                        .model_path
                        .as_ref()
                        .map(|p| p.display().to_string())
                        .unwrap_or_else(|| "none".to_string())
                );
                eprintln!("NEXUS rust ui: {note}");
                (Some(bridge), true, note)
            }
            Err(error) => {
                eprintln!("NEXUS rust ui: split core not started ({error})");
                (None, false, error)
            }
        };
        let (bridge, bridge_ok, bridge_note) = bridge;

        let models_tx = tx.clone();
        std::thread::spawn(move || {
            let result = nexus::fetch_models();
            if let Ok(models) = &result {
                eprintln!("NEXUS rust ui: model list from 127.0.0.1:11434: {models:?}");
            }
            let _ = models_tx.send(BackendMsg::Models(result));
        });

        let (desktop_tx, desktop_rx) = mpsc::channel::<DesktopEvent>();
        let audio = crate::ducking::default_backend();
        let screens = Screens::new();
        let mic_on = screens.pc_microphone();
        let mic_source = screens
            .pc_microphone_source()
            .unwrap_or_else(|| "auto".to_string());
        crate::i18n::set_current(&screens.app_language());
        let voice_language = screens.voice_language();
        let mic_model = crate::recognizer::model_label_for(&voice_language);
        let speech = crate::speech::Speech::new_with_audio(audio.clone());
        speech.set_language(&voice_language);
        crate::language::ensure_assets_async(&voice_language);
        println!(
            "NEXUS voice: microphone row \"Voice microphone on this PC\" state={} source={mic_source} language={voice_language} model={mic_model}",
            if mic_on { "on" } else { "off" }
        );

        Self {
            screens,
            chats,
            active_chat: active,
            thread,
            input: String::new(),
            selected_model: None,
            models: Vec::new(),
            models_loaded: false,
            list_error: None,
            thinking: false,
            bridge_ok,
            bridge_note,
            fonts,
            backend_tx: tx,
            backend_rx: rx,
            pending_prompt: None,
            attach_sheet: false,
            attach_picker: None,
            attach_entries: Vec::new(),
            pending_attach: None,
            attach_send_path: None,
            attach_send_peers: Vec::new(),
            home_status: None,
            image_cache: HashMap::new(),
            composer_web: nexus::read_pref_bool("composer_web_search_enabled").unwrap_or(false),
            composer_memory: nexus::read_pref_bool("composer_memory_enabled").unwrap_or(true),
            voice: crate::pc_voice::PcVoice::new(),
            clarify_mic: crate::pc_voice::ClarifyListen::new(),
            voice_dict: None,
            duck: crate::ducking::VoiceDuck::new(audio),
            speech,
            listener: crate::recognizer::PcListener::new(),
            routine_pending: None,
            routine_queue: std::collections::VecDeque::new(),
            routine_parts: Vec::new(),
            routine_ok: true,
            routine_active: false,
            last_routine_check: Instant::now(),
            desktop_tx,
            desktop_rx,
            desktop_handle: None,
            desktop_card: None,
            desktop_texture: None,
            desktop_prompt: None,
            desktop_stopping: false,
            last_pointer_press: None,
            local_command_owner: false,
            voice_confirm: None,
            typed_command: crate::typed_command::TypedCommandGate::default(),
            proactive: crate::proactive::ProactiveEngine::new(
                crate::proactive::ProactiveEngine::default_log_path(),
            ),
            bench,
            first_frame: None,
            first_frame_epoch_ms: None,
            list_ready_ms: None,
            list_sample_at: None,
            rss_first_kb: 0,
            rss_list_kb: 0,
            rss_steady_kb: 0,
            steady_at: None,
            scroll_y: 0.0,
            last_update: None,
            frame_starts: Vec::new(),
            finished: false,
            passes: 0,
            bridge,
        }
    }

    fn poll_backend(&mut self, ctx: &egui::Context) {
        while let Ok(message) = self.backend_rx.try_recv() {
            match message {
                BackendMsg::Models(result) => {
                    self.models_loaded = true;
                    match result {
                        Ok(models) => {
                            let saved = nexus::read_pref_string("ollama_model_name")
                                .filter(|name| models.iter().any(|m| m == name));
                            self.selected_model = saved.or_else(|| nexus::pick_model(&models));
                            self.models = models;
                        }
                        Err(error) => {
                            self.list_error = Some(error);
                        }
                    }
                    let now = Instant::now();
                    if let Some(first) = self.first_frame {
                        self.list_ready_ms = Some(now.duration_since(first).as_secs_f64() * 1000.0);
                    }
                    self.list_sample_at = Some(now + LIST_SAMPLE_DELAY);
                    ctx.request_repaint();
                }
                BackendMsg::Reply(result) => {
                    self.thinking = false;
                    let prompt = self.pending_prompt.take().unwrap_or_default();
                    let (text, failed) = match result {
                        Ok(text) => (text, false),
                        Err(error) => (format!("No AI available. {error}"), true),
                    };
                    self.thread.push(ChatMessage {
                        text: text.clone(),
                        mine: false,
                        system: false,
                        failed,
                        image_path: None,
                        file_path: None,
                        attachment_name: None,
                    });
                    if let Some(id) = self.active_chat.clone() {
                        nexus::append_reply_to_session(&id, &text, failed);
                    }
                    let spoke_at = Instant::now();
                    self.voice.note_spoke(spoke_at);
                    let may_speak = nexus::read_pref_bool("nexus.voice.speakReplies").unwrap_or(true);
                    if may_speak && !failed && self.speech.speak(&text) {
                        self.duck.begin(spoke_at);
                        self.listener.speech_started(spoke_at);
                    }
                    let _ = prompt;
                    ctx.request_repaint();
                }
            }
        }
    }

    fn status(&mut self, text: impl Into<String>) {
        let text = text.into();
        let text = crate::i18n::tr(&text).into_owned();
        self.home_status = Some((text, Instant::now()));
    }

    fn open_attach_sheet(&mut self) {
        self.attach_sheet = true;
        self.attach_picker = None;
    }

    fn open_attach_picker(&mut self, kind: &'static str) {
        self.attach_sheet = false;
        self.attach_picker = Some(kind);
        self.attach_entries.clear();
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
        let root = PathBuf::from(&home);
        let mut dirs = vec![
            nexus::documents_dir().join("received"),
            nexus::documents_dir(),
            nexus::download_dir(),
            root.join("Pictures"),
            root.join("Desktop"),
        ];
        let mut seen: Vec<PathBuf> = Vec::new();
        for dir in dirs.drain(..) {
            collect_pick_files(&dir, 0, kind == "gallery", &mut self.attach_entries, &mut seen);
        }
        self.attach_entries
            .sort_by(|a, b| a.0.to_lowercase().cmp(&b.0.to_lowercase()));
        self.attach_entries.truncate(120);
    }

    fn choose_attachment(&mut self, path: PathBuf, kind: &'static str) {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| kind.to_string());
        let stored = nexus::keep_attachment(&path, kind);
        self.attach_picker = None;
        self.attach_entries.clear();
        let Some(stored) = stored else {
            self.status(if kind == "gallery" {
                "That photo could not be read."
            } else {
                "That file could not be read."
            });
            return;
        };
        let media = if kind == "gallery" { "image" } else { "document" };
        self.pending_attach = Some((stored, name, media.to_string()));
    }

    fn speak_line(&mut self, text: &str) -> bool {
        self.speak_line_opens_window(text, true)
    }

    fn speak_line_opens_window(&mut self, text: &str, opens_window: bool) -> bool {
        let now = Instant::now();
        if opens_window {
            self.voice.note_spoke(now);
        }
        let spoke = self.speech.speak(text);
        if spoke {
            self.duck.begin(now);
            self.listener.speech_started(now);
        }
        spoke
    }

    /// Handles one spoken phrase (from the PC voice path or a paired phone).
    fn handle_voice_phrase(&mut self, ctx: &egui::Context, heard: &str, authorized: bool) {
        self.handle_voice_phrase_with_speaker(ctx, heard, authorized, None);
    }

    /// Handles one spoken phrase, with the speaker check for a local PC
    /// microphone chunk (None for phone-forwarded commands).
    fn handle_voice_phrase_with_speaker(
        &mut self,
        ctx: &egui::Context,
        heard: &str,
        authorized: bool,
        speaker: Option<crate::proactive::VoiceMatch>,
    ) {
        let heard = heard.trim();
        if heard.is_empty() {
            return;
        }
        if self.handle_voice_while_confirming(ctx, heard) {
            return;
        }
        // A wake word or command heard while the person is typing in another
        // app is ignored, so Nexus never steals focus or types over them.
        let typing = crate::key_activity::recently_typed(
            crate::key_activity::now_ms(),
            crate::key_activity::TYPING_WINDOW_MS,
        );
        if crate::key_activity::should_ignore_voice(authorized, typing) {
            self.status("Ignored voice command while typing.".to_string());
            ctx.request_repaint();
            return;
        }
        // An enrolled voiceprint that says this is another speaker (or cannot
        // check at all) refuses every local spoken command. A paired phone
        // command arrives already authorized and has speaker None.
        if !authorized {
            if let Some(sp) = speaker.as_ref() {
                if matches!(
                    sp,
                    crate::proactive::VoiceMatch::Other { .. }
                        | crate::proactive::VoiceMatch::ModelUnavailable
                ) {
                    let line = "Voice not recognised. Not done.".to_string();
                    self.push_local_line(line.clone(), true);
                    self.status(line);
                    ctx.request_repaint();
                    return;
                }
            }
        }
        let local_now = chrono::Local::now();
        if let Some(sp) = speaker.as_ref() {
            match self.proactive.handle_reply(heard, sp, local_now) {
                crate::proactive::ReplyResult::NotPending
                | crate::proactive::ReplyResult::Ignored => {}
                crate::proactive::ReplyResult::Yes { action } => {
                    self.run_proactive_action(ctx, action, heard);
                    return;
                }
                crate::proactive::ReplyResult::Declined { .. }
                | crate::proactive::ReplyResult::Dropped { .. } => {
                    println!("NEXUS proactive: offer dropped, staying quiet");
                    ctx.request_repaint();
                    return;
                }
            }
        }
        if let Some(sp) = speaker.as_ref() {
            let (pre_wake, pre_core) = crate::pc_voice::split_wake_word(heard);
            if !authorized
                && !pre_wake
                && self.proactive.settings().enabled
                && crate::pc_voice::classify_open_question(&pre_core).is_none()
                && crate::proactive::looks_like_loud_question(heard)
            {
                // A question said out loud for no one: offer once and stop
                // before the normal command router can answer or refuse it.
                let result = self.proactive.trigger_question(heard, sp, local_now);
                self.handle_proactive_trigger(ctx, result);
                return;
            }
        }
        let now = Instant::now();
        let (has_wake, core) = crate::pc_voice::split_wake_word(heard);
        let open = self.voice.open_for_questions(now);
        if authorized || has_wake || open || self.routine_pending.is_some() {
            let mut pending = self.routine_pending.take();
            let handling = crate::routines::handle_utterance(
                &mut pending,
                &core,
                chrono::Local::now(),
            );
            self.routine_pending = pending;
            if let Some(handling) = handling {
                match handling {
                    crate::routines::RoutineHandling::Reply(text) => {
                        self.push_local_line(text.clone(), false);
                        self.status(text.clone());
                        self.speak_line(&text);
                        ctx.request_repaint();
                    }
                    crate::routines::RoutineHandling::Run(routine) => {
                        let gate = if authorized {
                            crate::proactive::PcVoiceGate::Allow
                        } else {
                            crate::proactive::pc_voice_gate(speaker.as_ref(), true)
                        };
                        match gate {
                            crate::proactive::PcVoiceGate::Allow => {
                                self.start_routine(ctx, routine);
                            }
                            crate::proactive::PcVoiceGate::ConfirmOnScreen => {
                                self.ask_voice_confirm(
                                    ctx,
                                    VoiceConfirmAction::Routine(routine),
                                    "run that routine".to_string(),
                                );
                            }
                            crate::proactive::PcVoiceGate::Refuse => {
                                let line = "Voice not recognised. Not done.".to_string();
                                self.push_local_line(line.clone(), true);
                                self.status(line);
                                ctx.request_repaint();
                            }
                        }
                    }
                }
                return;
            }
        }
        if self.voice_dict.is_none() {
            self.voice_dict = Some(crate::pc_voice::PcDictionary::load());
        }
        let reply = {
            let dict = self.voice_dict.as_ref().unwrap();
            self.voice.handle(heard, now, dict, authorized)
        };
        for line in &reply.log_lines {
            println!("{}", crate::pc_voice::redact_spoken_text(line));
        }
        match reply.kind {
            crate::pc_voice::ReplyKind::Answer => {
                self.clarify_mic.close();
                let line = reply.spoken.unwrap_or_default();
                self.push_local_line(line.clone(), false);
                self.status(line.clone());
                self.speak_line(&line);
                ctx.request_repaint();
            }
            crate::pc_voice::ReplyKind::Blocked => {
                self.clarify_mic.close();
                let line = reply.spoken.unwrap_or_else(|| crate::pc_voice::BLOCKED_LINE.to_string());
                self.push_local_line(line.clone(), true);
                self.status(line.clone());
                // A refusal is not an answer: do not reopen the follow-up window
                // on every noisy sound the microphone hears.
                self.speak_line_opens_window(&line, false);
                ctx.request_repaint();
            }
            crate::pc_voice::ReplyKind::Ask => {
                if let Some(question) = reply.spoken.or(reply.question) {
                    self.push_local_line(question.clone(), false);
                    self.status(question.clone());
                    if self.voice.is_pending() {
                        // Listen only after Nexus finishes reading the question,
                        // or at once when there is no speech engine to wait for.
                        let spoke = self.speak_line(&question);
                        if spoke {
                            self.clarify_mic.wait_for_speech_end();
                        } else {
                            self.clarify_mic.start_now(Instant::now());
                        }
                        println!(
                            "NEXUS clarify: question \"[redacted]\" listening={}",
                            if spoke { "after-speech" } else { "now" }
                        );
                    } else {
                        self.clarify_mic.close();
                        self.speak_line(&question);
                    }
                    ctx.request_repaint();
                }
            }
            crate::pc_voice::ReplyKind::Action => {
                self.clarify_mic.close();
                if let (Some(command), Some(line)) = (reply.command, reply.command_line) {
                    let gate = if authorized {
                        crate::proactive::PcVoiceGate::Allow
                    } else {
                        crate::proactive::pc_voice_gate(speaker.as_ref(), true)
                    };
                    match gate {
                        crate::proactive::PcVoiceGate::Allow => {
                            let owner = speaker.as_ref().map(|s| s.is_owner()).unwrap_or(false);
                            self.run_local_command(ctx, command, line, owner);
                        }
                        crate::proactive::PcVoiceGate::ConfirmOnScreen => {
                            self.ask_voice_confirm(
                                ctx,
                                VoiceConfirmAction::Command(command),
                                line,
                            );
                        }
                        crate::proactive::PcVoiceGate::Refuse => {
                            let msg = "Voice not recognised. Not done.".to_string();
                            self.push_local_line(msg.clone(), true);
                            self.status(msg);
                            ctx.request_repaint();
                        }
                    }
                }
            }
            crate::pc_voice::ReplyKind::VoiceAction => {
                self.clarify_mic.close();
                if let Some(line) = reply.spoken {
                    let gate = if authorized {
                        crate::proactive::PcVoiceGate::Allow
                    } else {
                        crate::proactive::pc_voice_gate(speaker.as_ref(), true)
                    };
                    match gate {
                        crate::proactive::PcVoiceGate::Allow => {
                            self.push_local_line(line.clone(), false);
                            self.status(line.clone());
                            self.speak_line(&line);
                            ctx.request_repaint();
                        }
                        crate::proactive::PcVoiceGate::ConfirmOnScreen => {
                            self.ask_voice_confirm(
                                ctx,
                                VoiceConfirmAction::SpeakLine(line.clone()),
                                line,
                            );
                        }
                        crate::proactive::PcVoiceGate::Refuse => {
                            let msg = "Voice not recognised. Not done.".to_string();
                            self.push_local_line(msg.clone(), true);
                            self.status(msg);
                            ctx.request_repaint();
                        }
                    }
                }
            }
            crate::pc_voice::ReplyKind::Chat => {
                self.clarify_mic.close();
                if has_wake {
                    self.push_user_line(&core);
                    self.send_to_model(ctx, core.clone());
                } else {
                    self.status(format!("Ignored voice command: {heard}"));
                }
            }
            crate::pc_voice::ReplyKind::Routine | crate::pc_voice::ReplyKind::Ignored => {
                // A dropped answer keeps the pending buttons and closes the mic;
                // a plain ignored phrase has no clarification either way.
                self.clarify_mic.close();
                self.status(format!("Ignored voice command: {heard}"));
                ctx.request_repaint();
            }
        }
    }

    fn handle_proactive_trigger(
        &mut self,
        ctx: &egui::Context,
        result: crate::proactive::TriggerResult,
    ) {
        if let crate::proactive::TriggerResult::Offer { line, .. } = result {
            println!("NEXUS proactive: offer \"[redacted]\"");
            let spoke = self.speak_line_opens_window(&line, false);
            if spoke {
                self.proactive.hold_silence_until_spoken();
            } else {
                self.proactive
                    .on_speech_finished(chrono::Local::now());
            }
            ctx.request_repaint();
        }
    }

    fn run_proactive_action(
        &mut self,
        ctx: &egui::Context,
        action: crate::proactive::ProactiveAction,
        heard: &str,
    ) {
        println!(
            "NEXUS proactive: yes heard {} chars -> {action:?}",
            heard.chars().count()
        );
        match action {
            crate::proactive::ProactiveAction::AnswerQuestion { question } => {
                self.push_user_line(&question);
                self.send_to_model(ctx, question);
            }
            crate::proactive::ProactiveAction::TryAnotherWay { command } => {
                let prompt = format!(
                    "My command \"{command}\" failed twice. Help me do it another way."
                );
                self.push_user_line(&prompt);
                self.send_to_model(ctx, prompt);
            }
        }
        ctx.request_repaint();
    }

    fn note_proactive_command_result(
        &mut self,
        ctx: &egui::Context,
        command: &str,
        ok: bool,
        owner: bool,
    ) {
        let speaker = if owner {
            crate::proactive::VoiceMatch::Owner { score: 1.0 }
        } else {
            crate::proactive::VoiceMatch::NotChecked
        };
        let result = self
            .proactive
            .note_command_result(command, ok, &speaker, chrono::Local::now());
        self.handle_proactive_trigger(ctx, result);
    }

    fn start_routine(&mut self, ctx: &egui::Context, routine: crate::routines::Routine) {
        if self.routine_active || self.desktop_handle.is_some() {
            return;
        }
        println!(
            "NEXUS routine: run \"[redacted]\" steps={}",
            routine.steps.len()
        );
        self.routine_queue.clear();
        for step in &routine.steps {
            if let Some(command) = step.params.get("command").and_then(|v| v.as_str()) {
                let command = command.trim();
                if !command.is_empty() {
                    self.routine_queue.push_back(command.to_string());
                }
            }
        }
        self.routine_parts.clear();
        self.routine_ok = true;
        self.routine_active = true;
        self.advance_routine(ctx);
    }

    fn advance_routine(&mut self, ctx: &egui::Context) {
        if self.desktop_handle.is_some() {
            return;
        }
        loop {
            let Some(command) = self.routine_queue.pop_front() else {
                if self.routine_active {
                    self.routine_active = false;
                    let summary = if self.routine_ok {
                        format!("Done: {}.", self.routine_parts.join(", "))
                    } else {
                        format!("Partly done: {}.", self.routine_parts.join(", "))
                    };
                    self.push_local_line(summary.clone(), !self.routine_ok);
                    self.status(summary.clone());
                    self.speak_line(&summary);
                    ctx.request_repaint();
                }
                return;
            };
            let Some(parsed) = command_router::route(&command) else {
                self.routine_ok = false;
                continue;
            };
            self.run_local_command(ctx, parsed, command, false);
            return;
        }
    }

    fn poll_home_files(&mut self, ctx: &egui::Context) {
        // Spoken commands from the phone: the phone already required its wake
        // word, so these are authorized, but they still use the same PC voice
        // router, safety checks and Allow card.
        let actions = self.screens.take_received_actions();
        for action in actions {
            self.handle_voice_phrase(ctx, &action.command, true);
        }
        for message in self.screens.take_home_toasts() {
            self.status(message);
        }
        let received = self.screens.take_received_files();
        for (name, from_name, path) in received {
            let is_image = nexus::is_image_path(&path);
            let text = format!("Received {name} from {from_name}");
            self.thread.push(ChatMessage {
                text: text.clone(),
                mine: false,
                system: true,
                failed: false,
                image_path: if is_image { Some(path.clone()) } else { None },
                file_path: if is_image { None } else { Some(path.clone()) },
                attachment_name: Some(name.clone()),
            });
            if let Some(id) = self.active_chat.clone() {
                nexus::append_received_file_to_session(
                    &id,
                    &text,
                    if is_image { Some(path.as_str()) } else { None },
                    if is_image { None } else { Some(path.as_str()) },
                    &name,
                );
            }
            self.status(format!("Received {name} from {from_name}."));
        }
        if let Some((_, when)) = &self.home_status {
            if when.elapsed() > Duration::from_secs(5) {
                self.home_status = None;
            }
        }
    }

    fn send(&mut self, ctx: &egui::Context) {
        let prompt = self.input.trim().to_string();
        // Local commands act on the desktop before any model is asked. A
        // near-match asks the same "Did you mean" question as the phone, and
        // runs only after a typed yes.
        if self.pending_attach.is_none() && !prompt.is_empty() {
            match self.typed_command.handle(&prompt) {
                crate::typed_command::TypedAction::Run { command, line } => {
                    self.run_local_command(ctx, command, line, false);
                    return;
                }
                crate::typed_command::TypedAction::Ask { question } => {
                    self.input.clear();
                    self.push_user_line(&prompt);
                    self.push_local_line(question, false);
                    ctx.request_repaint();
                    return;
                }
                crate::typed_command::TypedAction::Cancel { reply } => {
                    self.input.clear();
                    self.push_user_line(&prompt);
                    self.push_local_line(reply, false);
                    ctx.request_repaint();
                    return;
                }
                crate::typed_command::TypedAction::None => {}
            }
        }
        if self.thinking {
            return;
        }
        if let Some((stored, name, media)) = self.pending_attach.take() {
            let is_image = media == "image";
            let caption = if !prompt.is_empty() {
                prompt.clone()
            } else if is_image {
                "Photo attached".to_string()
            } else {
                format!("File attached: {name}")
            };
            self.input.clear();
            self.thread.push(ChatMessage {
                text: caption.clone(),
                mine: true,
                system: false,
                failed: false,
                image_path: if is_image { Some(stored.clone()) } else { None },
                file_path: if is_image { None } else { Some(stored.clone()) },
                attachment_name: if is_image { Some(name) } else { Some(name) },
            });
            if let Some(id) = self.active_chat.clone() {
                nexus::append_attachment_to_session(
                    &id,
                    &caption,
                    if is_image { Some(stored.as_str()) } else { None },
                    if is_image { None } else { Some(stored.as_str()) },
                    self.thread
                        .last()
                        .and_then(|m| m.attachment_name.as_deref()),
                );
            }
            ctx.request_repaint();
            return;
        }
        if prompt.is_empty() {
            return;
        }
        self.input.clear();
        self.push_user_line(&prompt);
        self.send_to_model(ctx, prompt);
    }

    fn push_user_line(&mut self, prompt: &str) {
        self.thread.push(ChatMessage {
            text: prompt.to_string(),
            mine: true,
            system: false,
            failed: false,
            image_path: None,
            file_path: None,
            attachment_name: None,
        });
    }

    /// Send a prompt to the local model. The user line is already in the thread.
    fn send_to_model(&mut self, ctx: &egui::Context, prompt: String) {
        // A conversation keeps the title from its first user line, like Flutter.
        if let Some(session) = self
            .chats
            .iter_mut()
            .find(|session| Some(&session.id) == self.active_chat.as_ref())
        {
            if !session.entries.iter().any(|e| e.mine && !e.system) {
                session.title = nexus_title(&prompt);
            }
        }
        if let Some(id) = self.active_chat.clone() {
            nexus::append_user_to_session(&id, &prompt);
        }
        let Some(model) = self.selected_model.clone() else {
            self.thread.push(ChatMessage {
                text: "No model installed. Start Ollama on this PC or pick a model."
                    .to_string(),
                mine: false,
                system: false,
                failed: true,
                image_path: None,
                file_path: None,
                attachment_name: None,
            });
            return;
        };
        let history: Vec<(bool, String)> = self
            .thread
            .iter()
            .rev()
            .skip(1)
            .filter(|m| !m.system && !m.failed && !m.mine)
            .take(0)
            .map(|m| (m.mine, m.text.clone()))
            .collect();
        let all_history: Vec<(bool, String)> = self
            .thread
            .iter()
            .take(self.thread.len().saturating_sub(1))
            .filter(|m| !m.system && !m.failed)
            .map(|m| (m.mine, m.text.clone()))
            .collect();
        let _ = history;
        self.thinking = true;
        self.pending_prompt = Some(prompt.clone());
        let tx = self.backend_tx.clone();
        let voice_language = self.screens.voice_language();
        std::thread::spawn(move || {
            let result =
                nexus::chat_with_language(&model, &prompt, &all_history, &voice_language);
            let _ = tx.send(BackendMsg::Reply(result));
        });
        ctx.request_repaint();
    }

    fn push_local_line(&mut self, text: String, failed: bool) {
        self.thread.push(ChatMessage {
            text,
            mine: false,
            system: false,
            failed,
            image_path: None,
            file_path: None,
            attachment_name: None,
        });
    }

    fn close_desktop_card(&mut self) {
        if let Some(card) = self.desktop_card.take() {
            let _ = fs::remove_file(&card.path);
        }
        self.desktop_texture = None;
    }

    /// Handles any spoken phrase while a voice Allow prompt is open. A spoken
    /// yes/allow is sent to the same request-id gate as ApprovalInput::Voice,
    /// which always refuses; no spoken phrase can run the action or start a
    /// desktop click that could press the on-screen Allow for the person.
    fn handle_voice_while_confirming(&mut self, ctx: &egui::Context, heard: &str) -> bool {
        let Some(pending) = self.voice_confirm.clone() else {
            return false;
        };
        let now = monotonic_ms();
        let session = crate::key_activity::approval_session_state(now);
        if is_spoken_approval_phrase(heard) {
            let message = match crate::desktop::voice_allow_attempt(
                &pending.handle,
                &pending.request_id,
                now,
                session,
            ) {
                Ok(()) => {
                    // Defensive: if anything ever set Allow from speech, clear it
                    // and do not run the action.
                    pending.handle.expire_prompt();
                    "A spoken answer cannot approve. Press Allow on screen.".to_string()
                }
                Err(rejection) => rejection.message().to_string(),
            };
            self.push_local_line(message.clone(), true);
            self.status(message);
            ctx.request_repaint();
            return true;
        }
        if is_spoken_deny_phrase(heard) {
            pending.handle.deny();
            self.voice_confirm = None;
            self.push_local_line("Not done.".to_string(), true);
            self.status("Not done.".to_string());
            ctx.request_repaint();
            return true;
        }
        let message = "Answer the Allow prompt on screen first.".to_string();
        self.status(message.clone());
        self.push_local_line(message, true);
        ctx.request_repaint();
        true
    }

    fn ask_voice_confirm(
        &mut self,
        ctx: &egui::Context,
        action: VoiceConfirmAction,
        prompt: String,
    ) {
        // One confirmation at a time. A second request is refused instead of
        // overwriting or merging with the prompt the person is reading.
        if self.voice_confirm.is_some() {
            self.status("Another confirmation is already open.".to_string());
            ctx.request_repaint();
            return;
        }
        let handle = Handle::new();
        let request_id = handle.request_id();
        let now = monotonic_ms();
        handle.mark_prompt_shown(now);
        let action_label = match &action {
            VoiceConfirmAction::Command(_) => "perform a PC action",
            VoiceConfirmAction::Routine(_) => "run a saved routine",
            VoiceConfirmAction::SpeakLine(_) => "speak a line",
        };
        let target = prompt.clone();
        let app = "Nexus PC voice";
        let reason = "confirm this spoken request";
        let gate_prompt = voice_confirm_prompt_text(
            &request_id,
            action_label,
            &target,
            app,
            reason,
        );
        self.voice_confirm = Some(VoiceConfirm {
            action,
            prompt,
            handle,
            request_id,
            action_label: action_label.to_string(),
            target,
            app: app.to_string(),
            reason: reason.to_string(),
        });
        self.push_local_line(gate_prompt.clone(), false);
        self.status(gate_prompt);
        ctx.request_repaint();
    }

    fn show_voice_confirm(&mut self, ctx: &egui::Context) {
        let Some(pending) = self.voice_confirm.clone() else {
            return;
        };
        let now = monotonic_ms();
        let session = crate::key_activity::approval_session_state(now);
        match pending.handle.poll_decision(now, session) {
            crate::desktop::PromptOutcome::Pending => {}
            crate::desktop::PromptOutcome::Expired => {
                self.voice_confirm = None;
                let message = "The Allow prompt expired. Nothing was done.".to_string();
                self.push_local_line(message.clone(), true);
                self.status(message);
                ctx.request_repaint();
                return;
            }
            crate::desktop::PromptOutcome::Blocked(state) => {
                self.voice_confirm = None;
                let message = if state.locked {
                    "The screen is locked. Allow was refused and the prompt expired."
                } else {
                    "The session is idle. Allow was refused and the prompt expired."
                }
                .to_string();
                self.push_local_line(message.clone(), true);
                self.status(message);
                ctx.request_repaint();
                return;
            }
            crate::desktop::PromptOutcome::Deny => {
                self.voice_confirm = None;
                return;
            }
            crate::desktop::PromptOutcome::Allow => {
                // Only the fresh on-screen click below may approve and run.
                pending.handle.expire_prompt();
                self.voice_confirm = None;
                let message = "Press Allow on screen to approve.".to_string();
                self.push_local_line(message.clone(), true);
                self.status(message);
                ctx.request_repaint();
                return;
            }
        }
        let mut allow = false;
        let mut allow_rect: Option<Rect> = None;
        let mut deny = false;
        egui::Window::new("Confirm voice action")
            .collapsible(false)
            .resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0])
            .show(ctx, |ui| {
                ui.label(voice_confirm_prompt_text(
                    &pending.request_id,
                    &pending.action_label,
                    &pending.target,
                    &pending.app,
                    &pending.reason,
                ));
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    let response = ui.button("Allow");
                    if response.clicked() {
                        allow = true;
                        allow_rect = Some(response.rect);
                    }
                    if ui.button("Deny").clicked() {
                        deny = true;
                    }
                });
            });
        if allow {
            let now = monotonic_ms();
            let pointer_released = ctx.input(|i| i.pointer.primary_released());
            let input = match (pointer_released, allow_rect, self.last_pointer_press) {
                (true, Some(rect), Some((pos, down_ms))) => ApprovalInput::Pointer {
                    down_ms,
                    up_ms: now,
                    down_inside: rect.contains(pos),
                    up_inside: true,
                },
                _ => ApprovalInput::Programmatic,
            };
            let session = crate::key_activity::approval_session_state(now);
            match pending
                .handle
                .request_allow(&pending.request_id, input, now, session)
            {
                Ok(()) => {
                    self.voice_confirm = None;
                    match pending.action {
                        VoiceConfirmAction::Command(command) => {
                            self.run_local_command(ctx, command, pending.prompt, false);
                        }
                        VoiceConfirmAction::Routine(routine) => {
                            self.start_routine(ctx, routine);
                        }
                        VoiceConfirmAction::SpeakLine(line) => {
                            self.push_local_line(line.clone(), false);
                            self.status(line.clone());
                            self.speak_line(&line);
                        }
                    }
                    ctx.request_repaint();
                }
                Err(rejection) => {
                    let message = rejection.message().to_string();
                    self.push_local_line(message.clone(), true);
                    self.status(message);
                    if matches!(
                        rejection,
                        crate::desktop::ApprovalRejection::Expired
                            | crate::desktop::ApprovalRejection::Locked
                            | crate::desktop::ApprovalRejection::Idle
                            | crate::desktop::ApprovalRejection::WrongRequest
                            | crate::desktop::ApprovalRejection::AlreadyDecided
                            | crate::desktop::ApprovalRejection::Stopped
                    ) {
                        self.voice_confirm = None;
                    }
                    ctx.request_repaint();
                }
            }
        } else if deny {
            pending.handle.deny();
            self.voice_confirm = None;
            self.push_local_line("Not done.".to_string(), true);
            self.status("Not done.".to_string());
            ctx.request_repaint();
        }
    }

    fn run_local_command(
        &mut self,
        ctx: &egui::Context,
        command: Command,
        prompt: String,
        owner: bool,
    ) {
        if matches!(command, Command::Stop) {
            self.input.clear();
            if let Some(handle) = self.desktop_handle.as_ref() {
                handle.stop();
                self.push_local_line(crate::i18n::tr("Stopping.").to_string(), false);
            } else if self.desktop_card.is_some() {
                self.close_desktop_card();
            } else {
                self.push_local_line("Nothing is running.".to_string(), false);
            }
            ctx.request_repaint();
            return;
        }
        if self.voice_confirm.is_some() {
            self.status("Answer the Allow prompt on screen first.".to_string());
            ctx.request_repaint();
            return;
        }
        if self.desktop_handle.is_some() {
            return;
        }
        self.input.clear();
        self.push_user_line(&prompt);
        if let Verdict::Forbidden(reason) = command_router::check(&command) {
            self.push_local_line(format!("Not done: {reason}"), true);
            self.note_proactive_command_result(ctx, &prompt, false, owner);
            return;
        }
        self.close_desktop_card();
        self.local_command_owner = owner;
        self.desktop_prompt = Some(prompt);
        self.desktop_stopping = false;
        let handle = Handle::new();
        self.desktop_handle = Some(handle.clone());
        let tx = self.desktop_tx.clone();
        match command {
            Command::Scroll { ticks, target } => {
                desktop_action::start_scroll(tx, handle, ticks, target)
            }
            Command::ScrollTop { target } => {
                desktop_action::start_scroll_edge(tx, handle, true, target)
            }
            Command::ScrollBottom { target } => {
                desktop_action::start_scroll_edge(tx, handle, false, target)
            }
            Command::Open { app } => desktop_action::start_open(tx, handle, app),
            Command::Click { text, target } => {
                desktop_action::start_find(tx, handle, text, true, target)
            }
            Command::Find { text, target } => {
                desktop_action::start_find(tx, handle, text, false, target)
            }
            Command::Type { text, target } => {
                desktop_action::start_type(tx, handle, text, target)
            }
            Command::Stop => {}
        }
        ctx.request_repaint();
    }

    fn poll_desktop(&mut self, ctx: &egui::Context) {
        while let Ok(event) = self.desktop_rx.try_recv() {
            match event {
                DesktopEvent::Preview(card) => {
                    self.desktop_card = Some(DesktopCard {
                        request_id: card.request_id,
                        action: card.action,
                        target: card.target,
                        app: card.app,
                        path: card.path,
                        image_size: card.image_size,
                        hit: card.hit,
                        needs_allow: card.needs_allow,
                        status: String::new(),
                        close_only: false,
                    });
                    self.desktop_texture = None;
                }
                DesktopEvent::Status { text } => {
                    if let Some(card) = self.desktop_card.as_mut() {
                        card.status = text;
                    }
                }
                DesktopEvent::Done { text, ok, keep_card } => {
                    self.desktop_handle = None;
                    self.desktop_stopping = false;
                    let proactive_prompt = self.desktop_prompt.clone().unwrap_or_default();
                    let proactive_owner = self.local_command_owner;
                    self.local_command_owner = false;
                    if ok {
                        if let Some(prompt) = self.desktop_prompt.as_deref() {
                            crate::routines::record_action(prompt);
                        }
                    }
                    if self.routine_active {
                        if ok {
                            self.routine_parts.push(
                                text.trim().trim_end_matches('.').to_string(),
                            );
                        } else {
                            self.routine_ok = false;
                        }
                    }
                    if keep_card {
                        if let Some(card) = self.desktop_card.as_mut() {
                            card.status = text.clone();
                            card.needs_allow = None;
                            card.close_only = true;
                        }
                    } else {
                        self.close_desktop_card();
                    }
                    self.push_local_line(text, !ok);
                    if !proactive_prompt.is_empty() {
                        self.note_proactive_command_result(
                            ctx,
                            &proactive_prompt,
                            ok,
                            proactive_owner,
                        );
                    }
                    self.advance_routine(ctx);
                }
                DesktopEvent::NoMatch { query, window } => {
                    self.desktop_handle = None;
                    self.desktop_stopping = false;
                    self.close_desktop_card();
                    let prompt = self.desktop_prompt.take().unwrap_or_default();
                    let proactive_owner = self.local_command_owner;
                    self.local_command_owner = false;
                    self.push_local_line(
                        format!("No control with '{query}' in {window}. Asking the model."),
                        false,
                    );
                    if !prompt.is_empty() {
                        self.note_proactive_command_result(ctx, &prompt, false, proactive_owner);
                    }
                    if !self.thinking && !prompt.is_empty() {
                        self.send_to_model(ctx, prompt);
                    }
                }
            }
            ctx.request_repaint();
        }
    }

    fn show_desktop_card(&mut self, ctx: &egui::Context) {
        let Some(card) = self.desktop_card.clone() else {
            return;
        };
        let needs_new = self
            .desktop_texture
            .as_ref()
            .map(|(path, _)| path != &card.path)
            .unwrap_or(true);
        if needs_new {
            self.desktop_texture = load_action_preview(ctx, &card.path)
                .map(|tex| (card.path.clone(), tex));
        }
        let texture = self.desktop_texture.as_ref().map(|(_, tex)| tex.clone());
        let busy = self.desktop_handle.is_some();
        let mut do_allow = false;
        let mut allow_click_rect: Option<Rect> = None;
        let mut do_deny = false;
        let mut do_stop = false;
        let mut do_close = false;
        let screen_w = ctx.content_rect().width();
        let card_w = 400.0_f32.min((screen_w - 40.0).max(260.0));
        egui::Area::new(egui::Id::new("nexus-desktop-card"))
            .order(egui::Order::Foreground)
            .anchor(egui::Align2::CENTER_BOTTOM, egui::vec2(0.0, -96.0))
            .show(ctx, |ui| {
                egui::Frame::new()
                    .fill(p_surface())
                    .corner_radius(CornerRadius::same(18))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(14, 12))
                    .show(ui, |ui| {
                        ui.set_width(card_w);
                        ui.horizontal(|ui| {
                            ui.label(
                                RichText::new(format!("Desktop: {}", crate::desktop::display_text(&card.target, 80)))
                                    .font(FontId::new(
                                        13.5,
                                        FontFamily::Name(self.fonts.semibold.clone().into()),
                                    ))
                                    .color(p_text_strong()),
                            );
                            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                                if busy {
                                    if compact_button(ui, &self.fonts, "Stop", false, 72.0, true) {
                                        do_stop = true;
                                    }
                                } else if compact_button(ui, &self.fonts, "Close", false, 72.0, true)
                                {
                                    do_close = true;
                                }
                            });
                        });
                        if let Some(tex) = &texture {
                            let (iw, ih) = card.image_size;
                            let disp_w = card_w;
                            let disp_h = (disp_w * ih as f32 / iw.max(1) as f32).min(220.0);
                            let (rect, _) = ui.allocate_exact_size(
                                egui::vec2(disp_w, disp_h),
                                egui::Sense::hover(),
                            );
                            let painter = ui.painter().clone();
                            painter.image(
                                tex.id(),
                                rect,
                                egui::Rect::from_min_max(
                                    egui::pos2(0.0, 0.0),
                                    egui::pos2(1.0, 1.0),
                                ),
                                Color32::WHITE,
                            );
                            let sx = disp_w / iw.max(1) as f32;
                            let sy = disp_h / ih.max(1) as f32;
                            let hit = Rect::from_min_max(
                                egui::pos2(
                                    rect.left() + card.hit[0] * sx,
                                    rect.top() + card.hit[1] * sy,
                                ),
                                egui::pos2(
                                    rect.left() + card.hit[2] * sx,
                                    rect.top() + card.hit[3] * sy,
                                ),
                            )
                            .expand(4.0);
                            painter.rect_filled(
                                hit,
                                CornerRadius::same(4),
                                p_accent().gamma_multiply(0.22),
                            );
                            painter.rect_stroke(
                                hit,
                                CornerRadius::same(4),
                                Stroke::new(2.0, p_accent()),
                                egui::StrokeKind::Outside,
                            );
                        }
                        ui.add_space(6.0);
                        if busy && !card.close_only {
                            if let Some(reason) = card.needs_allow.as_ref() {
                                let prompt = approval_prompt_text(
                                    &card.request_id,
                                    &card.action,
                                    &card.target,
                                    &card.app,
                                    reason,
                                );
                                ui.label(
                                    RichText::new(prompt)
                                        .font(FontId::new(
                                            13.0,
                                            FontFamily::Name(self.fonts.regular.clone().into()),
                                        ))
                                        .color(p_text_strong()),
                                );
                                ui.add_space(4.0);
                                ui.horizontal(|ui| {
                                    let response = ui.add(
                                        egui::Button::new(
                                            RichText::new(crate::i18n::tr("Allow"))
                                                .font(FontId::new(
                                                    14.0,
                                                    FontFamily::Name(self.fonts.semibold.clone().into()),
                                                ))
                                                .color(p_on_accent()),
                                        )
                                        .fill(p_accent())
                                        .min_size(egui::vec2(96.0, 36.0)),
                                    );
                                    if response.clicked() {
                                        do_allow = true;
                                        allow_click_rect = Some(response.rect);
                                    }
                                    ui.add_space(6.0);
                                    if compact_button(ui, &self.fonts, "Deny", false, 96.0, true) {
                                        do_deny = true;
                                    }
                                });
                            }
                        }
                        if !card.status.is_empty() {
                            ui.label(
                                RichText::new(&card.status)
                                    .font(FontId::new(
                                        12.5,
                                        FontFamily::Name(self.fonts.regular.clone().into()),
                                    ))
                                    .color(p_text_muted()),
                            );
                        }
                    });
            });
        if do_allow {
            if let Some(handle) = self.desktop_handle.as_ref() {
                let now = monotonic_ms();
                let pointer_released = ctx.input(|i| i.pointer.primary_released());
                let input = match (pointer_released, allow_click_rect, self.last_pointer_press) {
                    (true, Some(rect), Some((pos, down_ms))) => ApprovalInput::Pointer {
                        down_ms,
                        up_ms: now,
                        down_inside: rect.contains(pos),
                        up_inside: true,
                    },
                    _ => ApprovalInput::Programmatic,
                };
                let session = crate::key_activity::approval_session_state(now);
                if let Err(rejection) =
                    handle.request_allow(&handle.request_id(), input, now, session)
                {
                    self.status(rejection.message().to_string());
                }
            }
        }
        if do_deny {
            if let Some(handle) = self.desktop_handle.as_ref() {
                handle.deny();
            }
        }
        if do_stop {
            if let Some(handle) = self.desktop_handle.as_ref() {
                handle.stop();
            }
        }
        if do_close {
            self.close_desktop_card();
        }
    }

    fn bench_frame(&mut self, ctx: &egui::Context, now: Instant) -> bool {
        if !self.bench {
            return false;
        }
        if !self.finished {
            // Keep the pass loop running so the timed scroll starts on time.
            ctx.request_repaint();
        }
        let pass = self.passes;
        self.passes = self.passes.saturating_add(1);
        if pass == 0 {
            // The first pass only draws; measure from when that frame is on screen.
            return true;
        }
        if self.first_frame.is_none() {
            self.first_frame = Some(now);
            self.first_frame_epoch_ms = Some(epoch_ms());
            self.rss_first_kb = nexus::rss_kb();
            self.steady_at = Some(now + Duration::from_secs(3));
            self.last_update = Some(now);
            if self.models_loaded && self.list_ready_ms.is_none() {
                // The model list arrived before the first frame was shown.
                self.list_ready_ms = Some(0.0);
                self.list_sample_at = Some(now + LIST_SAMPLE_DELAY);
                self.rss_list_kb = 0;
            }
        }
        let first = self.first_frame.unwrap();
        if let Some(sample_at) = self.list_sample_at {
            if self.rss_list_kb == 0 && now >= sample_at {
                self.rss_list_kb = nexus::rss_kb();
            }
        }
        if let Some(steady_at) = self.steady_at {
            if self.rss_steady_kb == 0 && now >= steady_at {
                self.rss_steady_kb = nexus::rss_kb();
            }
        }
        let scroll_start = first + BENCH_IDLE_BEFORE_SCROLL;
        let scroll_end = scroll_start + BENCH_SCROLL_DURATION;
        if now >= scroll_start && now < scroll_end {
            let dt = self
                .last_update
                .map(|last| now.duration_since(last).as_secs_f32())
                .unwrap_or(0.0);
            if self.scroll_y == 0.0 {
                self.scroll_y = 1.0; // start just below the top
            }
            self.scroll_y += SCROLL_SPEED_PX_S * dt.min(0.05);
            self.frame_starts.push(now);
            ctx.request_repaint();
        } else if now >= scroll_end && !self.finished {
            self.finished = true;
            self.finish_bench(ctx);
        }
        self.last_update = Some(now);
        true
    }

    fn finish_bench(&mut self, ctx: &egui::Context) {
        let mut intervals: Vec<f64> = self
            .frame_starts
            .windows(2)
            .map(|pair| pair[1].duration_since(pair[0]).as_secs_f64() * 1000.0)
            .collect();
        let frames = intervals.len() + if self.frame_starts.is_empty() { 0 } else { 1 };
        let avg = if intervals.is_empty() {
            0.0
        } else {
            intervals.iter().sum::<f64>() / intervals.len() as f64
        };
        let worst = intervals.iter().cloned().fold(0.0_f64, f64::max);
        let mut sorted = intervals.clone();
        sorted.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let p95 = if sorted.is_empty() {
            0.0
        } else {
            sorted[((sorted.len() as f64) * 0.95) as usize % sorted.len()]
        };
        intervals.clear();
        let json = serde_json::json!({
            "app": "rust",
            "first_frame_epoch_ms": self.first_frame_epoch_ms.unwrap_or(0),
            "list_ready_ms": self.list_ready_ms,
            "rss_first_kb": self.rss_first_kb,
            "rss_list_kb": self.rss_list_kb,
            "rss_steady_kb": self.rss_steady_kb,
            "frames": frames,
            "avg_frame_ms": avg,
            "worst_frame_ms": worst,
            "p95_frame_ms": p95,
            "scroll_px": self.scroll_y,
            "models": self.models.len(),
            "bridge_ok": self.bridge_ok,
        });
        println!("NEXUS_BENCH_JSON {}", json);
        ctx.send_viewport_cmd(egui::ViewportCommand::Close);
    }

    fn sidebar(&mut self, ui: &mut egui::Ui) {
        egui::Panel::left("nexus-sidebar")
            .exact_size(SIDEBAR_WIDTH + 1.0)
            .resizable(false)
            .frame(
                egui::Frame::new()
                    .fill(p_bg())
                    .inner_margin(Margin::same(0)),
            )
            .show(ui, |ui| {
                let painter = ui.painter();
                let line_x = ui.max_rect().right() - 0.5;
                painter.vline(
                    line_x,
                    ui.max_rect().y_range(),
                    Stroke::new(1.0, p_hairline()),
                );

                ui.allocate_ui_with_layout(
                    egui::vec2(SIDEBAR_WIDTH, ui.available_height()),
                    Layout::top_down(Align::Min),
                    |ui| {
                        ui.set_width(SIDEBAR_WIDTH);
                        ui.add_space(18.0);
                        ui.horizontal(|ui| {
                            ui.add_space(20.0);
                            let (rect, _) =
                                ui.allocate_exact_size(egui::vec2(28.0, 28.0), egui::Sense::hover());
                            ui.painter().rect_filled(rect, CornerRadius::same(8), p_accent());
                            ui.painter().text(
                                rect.center(),
                                egui::Align2::CENTER_CENTER,
                                "N",
                                FontId::new(16.0, FontFamily::Name(self.fonts.semibold.clone().into())),
                                p_on_accent(),
                            );
                            ui.add_space(10.0);
                            ui.label(
                                RichText::new(crate::i18n::tr("Nexus"))
                                    .font(FontId::new(
                                        16.0,
                                        FontFamily::Name(self.fonts.semibold.clone().into()),
                                    ))
                                    .color(p_text_strong()),
                            );
                        });
                        ui.add_space(14.0);
                        let nav_tabs = self.screens.visible_tabs();
                        for (tab, label, icon) in nav_tabs {
                            let selected = self.screens.tab == tab;
                            let (rect, response) = ui.allocate_exact_size(
                                egui::vec2(SIDEBAR_WIDTH, 44.0),
                                egui::Sense::click(),
                            );
                            let row_rect = rect.shrink2(egui::vec2(10.0, 1.0));
                            if selected {
                                ui.painter().rect_filled(
                                    row_rect,
                                    CornerRadius::same(12),
                                    p_accent().gamma_multiply(0.13),
                                );
                            } else if response.hovered() {
                                ui.painter().rect_filled(
                                    row_rect,
                                    CornerRadius::same(12),
                                    p_raised().gamma_multiply(0.5),
                                );
                            }
                            let icon_rect = egui::Rect::from_min_size(
                                egui::pos2(row_rect.left() + 12.0, row_rect.center().y - 10.0),
                                egui::vec2(20.0, 20.0),
                            );
                            let lit = crate::dot_halo::paint_burst(
                                ui.ctx(),
                                ui.painter(),
                                ui.id().with(("nav-icon", label)),
                                icon_rect.center(),
                                icon_rect.width(),
                                selected,
                                response.hovered(),
                                response.clicked(),
                            );
                            if lit {
                                crate::icons::draw_icon_filled(
                                    ui.painter(),
                                    icon_rect,
                                    icon,
                                    crate::dot_halo::halo_color(),
                                );
                            } else {
                                let ink = if selected { p_accent() } else { p_text_muted() };
                                draw_icon(ui.painter(), icon_rect, icon, ink);
                            }
                            ui.painter().text(
                                egui::pos2(row_rect.left() + 43.0, row_rect.center().y),
                                egui::Align2::LEFT_CENTER,
                                crate::i18n::tr(label),
                                FontId::new(
                                    14.5,
                                    FontFamily::Name(if selected {
                                        self.fonts.semibold.clone().into()
                                    } else {
                                        self.fonts.regular.clone().into()
                                    }),
                                ),
                                if selected { p_text_strong() } else { p_text_muted() },
                            );
                            if response.clicked() && !selected {
                                self.screens.tab = tab;
                            }
                        }
                        ui.add_space(10.0);
                        let (sep, _) = ui.allocate_exact_size(
                            egui::vec2(SIDEBAR_WIDTH, 1.0),
                            egui::Sense::hover(),
                        );
                        ui.painter().hline(sep.x_range(), sep.center().y, Stroke::new(1.0, p_hairline()));
                        ui.add_space(8.0);
                        ui.horizontal(|ui| {
                            ui.add_space(20.0);
                            ui.label(
                                RichText::new(crate::i18n::tr("CHATS"))
                                    .font(FontId::new(
                                        12.0,
                                        FontFamily::Name(self.fonts.semibold.clone().into()),
                                    ))
                                    .color(p_text_muted()),
                            );
                        });
                        ui.add_space(6.0);

                        // The same conversation list the Flutter wide sidebar shows.
                        let mut ordered: Vec<ChatSessionInfo> = self.chats.clone();
                        ordered.sort_by(|a, b| {
                            b.pinned
                                .cmp(&a.pinned)
                                .then_with(|| b.updated_at.cmp(&a.updated_at))
                        });
                        let mut switch_to: Option<String> = None;
                        let list_height = (ui.available_height() - 76.0).max(24.0);
                        egui::ScrollArea::vertical()
                            .id_salt("nexus-sidebar-chats")
                            .max_height(list_height)
                            .auto_shrink([false, false])
                            .show(ui, |ui| {
                        for session in ordered.iter().filter(|s| !s.entries.is_empty() || Some(&s.id) == self.active_chat.as_ref()) {
                            let active = Some(&session.id) == self.active_chat.as_ref();
                            let (rect, response) = ui.allocate_exact_size(
                                egui::vec2(SIDEBAR_WIDTH, 36.0),
                                egui::Sense::click(),
                            );
                            let row_rect = rect.shrink2(egui::vec2(10.0, 1.0));
                            if active {
                                ui.painter().rect_filled(
                                    row_rect,
                                    CornerRadius::same(12),
                                    p_accent().gamma_multiply(0.13),
                                );
                            } else if response.hovered() {
                                ui.painter().rect_filled(
                                    row_rect,
                                    CornerRadius::same(12),
                                    p_raised().gamma_multiply(0.5),
                                );
                            }
                            let ink = if active { p_accent() } else { p_text_strong() };
                            ui.painter().text(
                                egui::pos2(row_rect.left() + 12.0, row_rect.center().y),
                                egui::Align2::LEFT_CENTER,
                                truncate_for_row(&session.title, 30),
                                FontId::new(
                                    14.0,
                                    FontFamily::Name(if active {
                                        self.fonts.semibold.clone().into()
                                    } else {
                                        self.fonts.regular.clone().into()
                                    }),
                                ),
                                ink,
                            );
                            if response.clicked() {
                                self.screens.tab = Tab::Home;
                                if !active {
                                    switch_to = Some(session.id.clone());
                                }
                            }
                        }
                            });
                        if let Some(id) = switch_to {
                            self.active_chat = Some(id.clone());
                            nexus::set_active_session(&id);
                            if let Some(session) = self.chats.iter().find(|s| s.id == id) {
                                self.thread = session.entries.clone();
                            }
                            self.scroll_y = 0.0;
                        }

                        ui.with_layout(Layout::bottom_up(Align::Min), |ui| {
                            ui.add_space(14.0);
                            ui.horizontal(|ui| {
                                ui.add_space(20.0);
                                ui.scope(|ui| {
                                    ui.set_max_width((SIDEBAR_WIDTH - 40.0).max(80.0));
                                    ui.add(
                                        egui::Label::new(
                                            RichText::new(crate::i18n::tr("Chats stay here unless synced."))
                                                .font(FontId::new(11.5, FontFamily::Name(self.fonts.regular.clone().into())))
                                                .color(p_text_muted()),
                                        )
                                        .wrap(),
                                    );
                                });
                            });
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                ui.add_space(20.0);
                                let core_label = if self.bridge_ok {
                                    crate::i18n::tr("Split core: connected")
                                } else {
                                    crate::i18n::tr("Split core: off")
                                };
                                ui.label(
                                    RichText::new(core_label)
                                        .font(FontId::new(11.5, FontFamily::Name(self.fonts.regular.clone().into())))
                                        .color(p_text_muted()),
                                )
                                .on_hover_text(self.bridge_note.as_str());
                            });
                        });
                    },
                );
            });
    }

    fn header(&mut self, ui: &mut egui::Ui) {
        egui::Panel::top("nexus-header")
            .resizable(false)
            .show_separator_line(false)
            .frame(
                egui::Frame::new()
                    .fill(p_bg())
                    .inner_margin(Margin::symmetric(12, 0)),
            )
            .show(ui, |ui| {
                ui.add_space(14.0);
                let width = ui.available_width();
                let column = width.min(CONTENT_WIDTH);
                let gap = ((width - column) / 2.0).max(0.0);
                ui.horizontal(|ui| {
                    ui.add_space(gap);
                    ui.allocate_ui_with_layout(
                        egui::vec2(column, 32.0),
                        Layout::left_to_right(Align::Center),
                        |ui| {
                            ui.set_width(column);
                            let title = self
                                .chats
                                .iter()
                                .find(|s| Some(&s.id) == self.active_chat.as_ref())
                                .map(|s| s.title.trim().to_string())
                                .filter(|t| !t.is_empty())
                                .unwrap_or_else(|| crate::i18n::tr("New chat").into_owned());
                            ui.label(
                                RichText::new(truncate_for_row(&title, 36))
                                    .font(FontId::new(
                                        15.5,
                                        FontFamily::Name(self.fonts.semibold.clone().into()),
                                    ))
                                    .color(p_text_strong()),
                            );
                            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                                let chip_text = if !self.models_loaded {
                                    "Checking…".to_string()
                                } else if let Some(model) = &self.selected_model {
                                    format!("This PC · {model}")
                                } else {
                                    crate::i18n::tr("No model installed").into_owned()
                                };
                                let has_model = self.selected_model.is_some();
                                let chip = egui::Frame::new()
                                    .fill(if has_model {
                                        p_accent().gamma_multiply(0.12)
                                    } else {
                                        p_raised()
                                    })
                                    .corner_radius(CornerRadius::same(18))
                                    .stroke(if has_model {
                                        Stroke::new(1.0, p_accent().gamma_multiply(0.30))
                                    } else {
                                        Stroke::NONE
                                    })
                                    .inner_margin(Margin::symmetric(10, 3));
                                let _ = chip
                                    .show(ui, |ui| {
                                        let picker_ui = ui.scope(|ui| {
                                            ui.visuals_mut().widgets.inactive.bg_fill = Color32::TRANSPARENT;
                                            ui.visuals_mut().widgets.inactive.weak_bg_fill = Color32::TRANSPARENT;
                                            ui.visuals_mut().widgets.inactive.bg_stroke = Stroke::NONE;
                                            ui.visuals_mut().widgets.hovered.bg_fill = Color32::TRANSPARENT;
                                            ui.visuals_mut().widgets.hovered.weak_bg_fill = Color32::TRANSPARENT;
                                            ui.visuals_mut().widgets.hovered.bg_stroke = Stroke::NONE;
                                            ui.visuals_mut().widgets.active.bg_fill = Color32::TRANSPARENT;
                                            ui.visuals_mut().widgets.active.weak_bg_fill = Color32::TRANSPARENT;
                                            ui.spacing_mut().button_padding = egui::vec2(2.0, 4.0);
                                            egui::ComboBox::from_id_salt("model-picker")
                                                .selected_text(
                                                    RichText::new(chip_text)
                                                        .font(FontId::new(
                                                            12.5,
                                                            FontFamily::Name(if has_model {
                                                                self.fonts.semibold.clone().into()
                                                            } else {
                                                                self.fonts.regular.clone().into()
                                                            }),
                                                        ))
                                                        .color(if has_model { p_accent() } else { p_text_muted() }),
                                                )
                                                .width(0.0)
                                                .show_ui(ui, |ui| {
                                                    ui.set_min_width(200.0);
                                                    if self.models.is_empty() {
                                                        ui.label(
                                                            RichText::new(
                                                                self.list_error
                                                                    .as_deref()
                                                                    .unwrap_or(&crate::i18n::tr("No models from Ollama")),
                                                            )
                                                            .size(12.5)
                                                            .color(p_text_muted()),
                                                        );
                                                    }
                                                    for model in &self.models {
                                                        let selected = self.selected_model.as_deref() == Some(model.as_str());
                                                        if ui.selectable_label(selected, model).clicked() {
                                                            self.selected_model = Some(model.clone());
                                                            let _ = nexus::write_pref_string("ollama_model_name", model);
                                                        }
                                                    }
                                                });
                                        });
                                        let _ = picker_ui;
                                    })
                                    .response
                                    .on_hover_text("Model list from local Ollama (127.0.0.1:11434)");
                                if let Some(error) = &self.list_error {
                                    ui.add_space(8.0);
                                    ui.label(
                                        RichText::new(truncate_for_row(error, 26))
                                            .font(FontId::new(11.5, FontFamily::Name(self.fonts.regular.clone().into())))
                                            .color(p_danger()),
                                    )
                                    .on_hover_text(error);
                                }
                            });
                        },
                    );
                });
                ui.add_space(12.0);
            });
    }

    fn composer(&mut self, ui: &mut egui::Ui) {
        egui::Panel::bottom("nexus-composer")
            .resizable(false)
            .show_separator_line(false)
            .frame(
                egui::Frame::new()
                    .fill(p_bg())
                    .inner_margin(Margin::symmetric(16, 12)),
            )
            .show(ui, |ui| {
                let width = ui.available_width();
                let column = width.min(CONTENT_WIDTH);
                let gap = ((width - column) / 2.0).max(0.0);
                if self.voice.is_pending() {
                    let options = self.voice.pending_options();
                    let listening = self.clarify_mic.is_listening(Instant::now());
                    let mut picked: Option<String> = None;
                    ui.horizontal(|ui| {
                        ui.add_space(gap);
                        if listening {
                            ui.label(
                                RichText::new("Listening…")
                                    .font(FontId::new(12.0, FontFamily::Name(self.fonts.semibold.clone().into())))
                                    .color(p_accent()),
                            );
                            ui.add_space(8.0);
                        }
                        for option in &options {
                            let w = ((option.chars().count() as f32) * 8.0 + 32.0).max(84.0);
                            if compact_button(ui, &self.fonts, option, false, w, true) {
                                picked = Some(option.clone());
                            }
                            ui.add_space(6.0);
                        }
                        if compact_button(ui, &self.fonts, "Cancel", false, 84.0, true) {
                            picked = Some("cancel".to_string());
                        }
                    });
                    if let Some(answer) = picked {
                        self.handle_voice_phrase(ui.ctx(), &answer, false);
                    }
                    ui.add_space(4.0);
                }
                if let Some((_, name, media)) = &self.pending_attach {
                    let label = if media == "image" {
                        format!("Photo: {name}")
                    } else {
                        format!("File: {name}")
                    };
                    ui.horizontal(|ui| {
                        ui.add_space(gap);
                        ui.label(
                            RichText::new(label)
                                .font(FontId::new(12.5, FontFamily::Name(self.fonts.semibold.clone().into())))
                                .color(p_accent()),
                        );
                        if compact_button(ui, &self.fonts, "Remove", false, 84.0, true) {
                            self.pending_attach = None;
                        }
                    });
                    ui.add_space(4.0);
                }
                ui.horizontal(|ui| {
                    ui.add_space(gap);
                    let pill = egui::Frame::new()
                        .fill(p_surface())
                        .corner_radius(CornerRadius::same(26))
                        .stroke(Stroke::new(1.0, p_hairline()))
                        .inner_margin(Margin {
                            left: 14,
                            right: 6,
                            top: 6,
                            bottom: 6,
                        });
                    pill.show(ui, |ui| {
                        ui.set_width(column - 20.0);
                        ui.horizontal(|ui| {
                            // The "+" button, same quiet circle as the shell.
                            let (plus_rect, plus_response) = ui.allocate_exact_size(
                                egui::vec2(36.0, 44.0),
                                egui::Sense::click(),
                            );
                            if plus_response.clicked() {
                                self.open_attach_sheet();
                            }
                            ui.painter().text(
                                plus_rect.center(),
                                egui::Align2::CENTER_CENTER,
                                "+",
                                FontId::new(20.0, FontFamily::Name(self.fonts.regular.clone().into())),
                                if plus_response.hovered() { p_text_strong() } else { p_text_muted() },
                            );
                            ui.add_space(8.0);
                            let send_width = 44.0;
                            let field_width = ui.available_width() - send_width - 8.0;
                            let field = ui.add_sized(
                                egui::vec2(field_width, 44.0),
                                egui::TextEdit::singleline(&mut self.input)
                                    .hint_text(crate::i18n::tr("Message Nexus"))
                                    .frame(egui::Frame::NONE)
                                    .font(FontId::new(
                                        15.0,
                                        FontFamily::Name(self.fonts.regular.clone().into()),
                                    ))
                                    .text_color(p_text_strong())
                                    .lock_focus(true),
                            );
                            let submitted = field.lost_focus()
                                && ui.input(|input| input.key_pressed(egui::Key::Enter));
                            if submitted {
                                self.send(ui.ctx());
                            }
                            ui.add_space(8.0);
                            let (button_rect, button_response) = ui.allocate_exact_size(
                                egui::vec2(44.0, 44.0),
                                egui::Sense::click(),
                            );
                            let fill = if button_response.hovered() {
                                p_accent()
                            } else if self.input.trim().is_empty() && self.pending_attach.is_none() {
                                p_highlight().gamma_multiply(0.55)
                            } else {
                                p_highlight()
                            };
                            ui.painter().circle_filled(button_rect.center(), 22.0, fill);
                            let center = button_rect.center();
                            let arrow_stroke = Stroke::new(2.0, p_on_accent());
                            let tip = center + egui::vec2(0.0, -7.5);
                            ui.painter().line_segment([center + egui::vec2(0.0, 7.5), tip], arrow_stroke);
                            ui.painter().line_segment(
                                [tip, tip + egui::vec2(-5.0, 5.0)],
                                arrow_stroke,
                            );
                            ui.painter().line_segment(
                                [tip, tip + egui::vec2(5.0, 5.0)],
                                arrow_stroke,
                            );
                            if button_response.clicked() {
                                self.send(ui.ctx());
                            }
                        });
                    });
                });
            });
    }

    fn thread_panel(&mut self, ui: &mut egui::Ui) {
        let ctx = ui.ctx().clone();
        let fonts = &self.fonts;
        let thread = &self.thread;
        let bench = self.bench;
        let scroll_y = self.scroll_y;
        let thinking = self.thinking;
        let cache = &mut self.image_cache;
        let mut send_click: Option<String> = None;
        let output = egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(p_bg()))
            .show(ui, |ui| {
                let mut scroll = egui::ScrollArea::vertical()
                    .id_salt("nexus-thread")
                    .auto_shrink([false, false]);
                if bench {
                    scroll = scroll.scroll_offset(egui::vec2(0.0, scroll_y));
                } else {
                    scroll = scroll.stick_to_bottom(false);
                }
                let output = scroll.show(ui, |ui| {
                    let width = ui.available_width();
                    let column = width.min(CONTENT_WIDTH);
                    let gap = ((width - column) / 2.0).max(0.0);
                    ui.horizontal(|ui| {
                        ui.add_space(gap);
                        ui.allocate_ui_with_layout(
                            egui::vec2(column, 0.0),
                            Layout::top_down(Align::Min),
                            |ui| {
                                ui.set_width(column);
                                ui.add_space(20.0);
                                for message in thread.iter() {
                                    if let Some(path) = draw_message(ui, message, fonts, &ctx, cache, column) {
                                        send_click = Some(path);
                                    }
                                    ui.add_space(10.0);
                                }
                                if thinking {
                                    draw_assistant(
                                        ui,
                                        &crate::i18n::tr("Nexus is thinking…"),
                                        fonts,
                                        p_highlight(),
                                        true,
                                        column,
                                    );
                                    ui.add_space(10.0);
                                }
                                if thread.is_empty() && !thinking {
                                    ui.add_space(40.0);
                                    ui.vertical_centered(|ui| {
                                        ui.label(
                                            RichText::new(crate::i18n::tr("Hey, what do you need?"))
                                                .font(FontId::new(
                                                    27.0,
                                                    FontFamily::Name(fonts.semibold.clone().into()),
                                                ))
                                                .color(p_text_strong()),
                                        );
                                        ui.add_space(8.0);
                                        ui.add(
                                            egui::Label::new(
                                                RichText::new(crate::i18n::tr(
                                                    "Ask me anything. Your devices answer directly — no account, no cloud.",
                                                ))
                                                .font(FontId::new(
                                                    15.0,
                                                    FontFamily::Name(fonts.regular.clone().into()),
                                                ))
                                                .color(p_text_muted()),
                                            )
                                            .wrap(),
                                        );
                                    });
                                }
                                ui.add_space(20.0);
                            },
                        );
                    });
                });
                output.state.offset().y
            });
        self.scroll_y = output.inner;
        if let Some(path) = send_click {
            self.attach_send_path = Some(path);
            self.attach_send_peers = self.screens.paired_targets();
        }
    }

    fn show_home_overlays(&mut self, ctx: &egui::Context) {
        let mut do_camera = false;
        let mut do_photos = false;
        let mut do_files = false;
        let screen_w = ctx.content_rect().width();
        if self.attach_sheet {
            let mut open = self.attach_sheet;
            let mut web = self.composer_web;
            let mut memory = self.composer_memory;
            egui::Area::new(egui::Id::new("nexus-attach-sheet"))
                .order(egui::Order::Foreground)
                .anchor(egui::Align2::CENTER_BOTTOM, egui::vec2(0.0, -96.0))
                .show(ctx, |ui| {
                    let sheet_w = 430.0_f32.min((screen_w - 40.0).max(260.0));
                    let tile_w = ((sheet_w - 16.0) / 3.0).max(60.0);
                    egui::Frame::new()
                        .fill(p_surface())
                        .corner_radius(CornerRadius::same(20))
                        .stroke(Stroke::new(1.0, p_hairline()))
                        .inner_margin(Margin::symmetric(16, 14))
                        .show(ui, |ui| {
                            ui.set_width(sheet_w);
                            ui.horizontal(|ui| {
                                ui.label(
                                    RichText::new(crate::i18n::tr("Add to chat"))
                                        .font(FontId::new(16.0, FontFamily::Name(self.fonts.semibold.clone().into())))
                                        .color(p_text_strong()),
                                );
                                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                                    if sheet_close_button(ui) {
                                        open = false;
                                    }
                                });
                            });
                            ui.add_space(8.0);
                            ui.horizontal(|ui| {
                                if attach_tile(ui, &self.fonts, "Camera", Icon::Video, tile_w) {
                                    do_camera = true;
                                }
                                if attach_tile(ui, &self.fonts, "Photos", Icon::Image, tile_w) {
                                    do_photos = true;
                                }
                                if attach_tile(ui, &self.fonts, "Files", Icon::Folder, tile_w) {
                                    do_files = true;
                                }
                            });
                            ui.add_space(8.0);
                            let web_note = if web {
                                "On — each question is sent to DuckDuckGo"
                            } else {
                                "Off — answers stay on this device"
                            };
                            attach_toggle_row(ui, &self.fonts, "Web search", web_note, &mut web);
                            ui.add_space(2.0);
                            let memory_note = if memory {
                                "On — remembered facts can be used in answers"
                            } else {
                                "Off — remembered facts are left out of answers"
                            };
                            attach_toggle_row(ui, &self.fonts, "Memory", memory_note, &mut memory);
                        });
                });
            self.attach_sheet = open && !do_camera && !do_photos && !do_files;
            if web != self.composer_web {
                self.composer_web = web;
                let _ = nexus::write_pref_bool("composer_web_search_enabled", web);
            }
            if memory != self.composer_memory {
                self.composer_memory = memory;
                let _ = nexus::write_pref_bool("composer_memory_enabled", memory);
            }
        }
        if do_camera {
            self.status("The camera could not be opened on this PC. Choose a photo instead.");
        }
        if do_photos {
            self.open_attach_picker("gallery");
        }
        if do_files {
            self.open_attach_picker("document");
        }

        if let Some(kind) = self.attach_picker {
            let title = if kind == "gallery" {
                crate::i18n::tr("Choose a photo")
            } else {
                crate::i18n::tr("Choose a file")
            };
            let mut picked: Option<PathBuf> = None;
            let mut cancel = false;
            let entries = &self.attach_entries;
            let panel_w = 460.0_f32.min((screen_w - 80.0).max(260.0));
            let modal = egui::Modal::new(egui::Id::new("nexus-attach-picker"))
                .frame(sheet_frame())
                .backdrop_color(Color32::from_black_alpha(120))
                .show(ctx, |ui| {
                    ui.set_width(panel_w);
                    ui.horizontal(|ui| {
                        ui.label(
                            RichText::new(title)
                                .font(FontId::new(18.0, FontFamily::Name(self.fonts.semibold.clone().into())))
                                .color(p_text_strong()),
                        );
                        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                            if sheet_close_button(ui) {
                                cancel = true;
                            }
                        });
                    });
                    ui.add_space(6.0);
                    if entries.is_empty() {
                        ui.add(
                            egui::Label::new(
                                RichText::new(crate::i18n::tr("No matching files in Documents, Downloads, Pictures or Desktop."))
                                    .font(FontId::new(13.0, FontFamily::Name(self.fonts.regular.clone().into())))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                    } else {
                        egui::ScrollArea::vertical()
                            .id_salt("attach-picker-scroll")
                            .max_height(320.0)
                            .auto_shrink([false, true])
                            .show(ui, |ui| {
                                for (label, path) in entries {
                                    let (name_part, size_part) = label.split_once(" · ").unwrap_or((label.as_str(), ""));
                                    let (parent, file_name) = name_part.split_once('/').unwrap_or(("", name_part));
                                    let (rect, response) = ui.allocate_exact_size(
                                        egui::vec2(ui.available_width(), 46.0),
                                        egui::Sense::click(),
                                    );
                                    let painter = ui.painter().clone();
                                    if response.hovered() {
                                        painter.rect_filled(rect.shrink2(egui::vec2(0.0, 1.0)), CornerRadius::same(10), p_raised().gamma_multiply(0.55));
                                    }
                                    let icon = if kind == "gallery" {
                                        Icon::Image
                                    } else {
                                        crate::screens::file_icon_for(file_name)
                                    };
                                    draw_icon(
                                        &painter,
                                        Rect::from_center_size(Pos2::new(rect.left() + 18.0, rect.center().y), egui::vec2(18.0, 18.0)),
                                        icon,
                                        p_accent(),
                                    );
                                    painter.text(
                                        Pos2::new(rect.left() + 42.0, rect.top() + 8.0),
                                        egui::Align2::LEFT_TOP,
                                        truncate_for_row(file_name, 40),
                                        FontId::new(13.5, FontFamily::Name(self.fonts.semibold.clone().into())),
                                        p_text_strong(),
                                    );
                                    let sub = if parent.is_empty() {
                                        size_part.to_string()
                                    } else {
                                        format!("{parent} · {size_part}")
                                    };
                                    painter.text(
                                        Pos2::new(rect.left() + 42.0, rect.top() + 25.0),
                                        egui::Align2::LEFT_TOP,
                                        sub,
                                        FontId::new(11.5, FontFamily::Name(self.fonts.regular.clone().into())),
                                        p_text_muted(),
                                    );
                                    if response.clicked() {
                                        picked = Some(path.clone());
                                    }
                                }
                            });
                    }
                    ui.add_space(10.0);
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        if compact_button(ui, &self.fonts, "Cancel", false, 92.0, true) {
                            cancel = true;
                        }
                    });
                });
            if let Some(path) = picked {
                self.choose_attachment(path, kind);
            } else if cancel || modal.should_close() {
                self.attach_picker = None;
            }
        }

        if let Some(display_path) = self.attach_send_path.clone() {
            let mut chosen: Option<String> = None;
            let mut cancel = false;
            let peers = self.attach_send_peers.clone();
            let panel_w = 360.0_f32.min((screen_w - 80.0).max(260.0));
            let modal = egui::Modal::new(egui::Id::new("nexus-send-to"))
                .frame(sheet_frame())
                .backdrop_color(Color32::from_black_alpha(120))
                .show(ctx, |ui| {
                    ui.set_width(panel_w);
                    ui.horizontal(|ui| {
                        ui.label(
                            RichText::new(crate::i18n::tr("Send to another device"))
                                .font(FontId::new(18.0, FontFamily::Name(self.fonts.semibold.clone().into())))
                                .color(p_text_strong()),
                        );
                        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                            if sheet_close_button(ui) {
                                cancel = true;
                            }
                        });
                    });
                    ui.add_space(4.0);
                    ui.label(
                        RichText::new(crate::i18n::tr("Pick a device to send this file to."))
                            .font(FontId::new(13.0, FontFamily::Name(self.fonts.regular.clone().into())))
                            .color(p_text_muted()),
                    );
                    ui.add_space(10.0);
                    if peers.is_empty() {
                        ui.add(
                            egui::Label::new(
                                RichText::new(crate::i18n::tr("No paired device yet. Pair a device in Devices first."))
                                    .font(FontId::new(13.0, FontFamily::Name(self.fonts.regular.clone().into())))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                    }
                    for (id, name) in &peers {
                        let (rect, response) = ui.allocate_exact_size(
                            egui::vec2(ui.available_width(), 46.0),
                            egui::Sense::click(),
                        );
                        let painter = ui.painter().clone();
                        if response.hovered() {
                            painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.55));
                        }
                        painter.rect_filled(
                            Rect::from_center_size(Pos2::new(rect.left() + 20.0, rect.center().y), egui::vec2(32.0, 32.0)),
                            CornerRadius::same(10),
                            p_raised(),
                        );
                        draw_icon(
                            &painter,
                            Rect::from_center_size(Pos2::new(rect.left() + 20.0, rect.center().y), egui::vec2(18.0, 18.0)),
                            Icon::Devices,
                            p_text_muted(),
                        );
                        painter.text(
                            Pos2::new(rect.left() + 44.0, rect.center().y),
                            egui::Align2::LEFT_CENTER,
                            truncate_for_row(name, 30),
                            FontId::new(14.0, FontFamily::Name(self.fonts.semibold.clone().into())),
                            p_text_strong(),
                        );
                        if response.clicked() {
                            chosen = Some(id.clone());
                        }
                    }
                    ui.add_space(10.0);
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        if compact_button(ui, &self.fonts, "Cancel", false, 92.0, true) {
                            cancel = true;
                        }
                    });
                });
            if let Some(id) = chosen {
                match self.screens.send_chat_file(PathBuf::from(display_path), &id) {
                    Ok(message) => self.status(message),
                    Err(error) => self.status(error),
                }
                self.attach_send_path = None;
            } else if cancel || modal.should_close() {
                self.attach_send_path = None;
            }
        }

        if let Some((text, _)) = self.home_status.clone() {
            egui::Area::new(egui::Id::new("nexus-home-status"))
                .anchor(egui::Align2::CENTER_BOTTOM, egui::vec2(0.0, -96.0))
                .show(ctx, |ui| {
                    egui::Frame::new()
                        .fill(p_text_strong())
                        .corner_radius(CornerRadius::same(14))
                        .inner_margin(Margin::symmetric(14, 8))
                        .show(ui, |ui| {
                            ui.set_min_width((text.chars().count() as f32 * 7.2).clamp(140.0, 520.0));
                            ui.set_max_width(520.0);
                            ui.label(
                                RichText::new(&text)
                                    .font(FontId::new(13.0, FontFamily::Name(self.fonts.semibold.clone().into())))
                                    .color(p_bg()),
                            );
                        });
                });
        }
    }
}

fn sheet_frame() -> egui::Frame {
    egui::Frame::new()
        .fill(p_surface())
        .corner_radius(CornerRadius::same(20))
        .stroke(Stroke::new(1.0, p_hairline()))
        .inner_margin(Margin::symmetric(18, 16))
}

fn sheet_close_button(ui: &mut egui::Ui) -> bool {
    let (rect, response) = ui.allocate_exact_size(egui::vec2(28.0, 28.0), egui::Sense::click());
    if response.hovered() {
        ui.painter().circle_filled(rect.center(), 14.0, p_raised().gamma_multiply(0.75));
    }
    let lit = crate::dot_halo::paint_burst(
        ui.ctx(),
        ui.painter(),
        ui.id().with("sheet-close-burst"),
        rect.center(),
        16.0,
        false,
        response.hovered(),
        response.clicked(),
    );
    let center = rect.center();
    let color = if lit { crate::dot_halo::halo_color() } else { p_text_muted() };
    let stroke = Stroke::new(if lit { 2.5 } else { 1.8 }, color);
    ui.painter().line_segment([center + egui::vec2(-5.0, -5.0), center + egui::vec2(5.0, 5.0)], stroke);
    ui.painter().line_segment([center + egui::vec2(5.0, -5.0), center + egui::vec2(-5.0, 5.0)], stroke);
    response.clicked()
}

fn attach_tile(ui: &mut egui::Ui, fonts: &Fonts, label: &str, icon: Icon, width: f32) -> bool {
    let label = crate::i18n::tr(label);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 68.0), egui::Sense::click());
    let painter = ui.painter().clone();
    let hovered = response.hovered();
    painter.rect_filled(
        rect,
        CornerRadius::same(14),
        if hovered { p_accent().gamma_multiply(0.14) } else { p_raised().gamma_multiply(0.5) },
    );
    painter.rect_stroke(
        rect,
        CornerRadius::same(14),
        Stroke::new(1.0, if hovered { p_accent().gamma_multiply(0.55) } else { p_hairline() }),
        egui::StrokeKind::Inside,
    );
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(rect.center().x, rect.top() + 24.0), egui::vec2(22.0, 22.0)),
        icon,
        if hovered { p_accent() } else { p_text_muted() },
    );
    painter.text(
        Pos2::new(rect.center().x, rect.bottom() - 13.0),
        egui::Align2::CENTER_CENTER,
        label,
        FontId::new(13.0, FontFamily::Name(fonts.semibold.clone().into())),
        p_text_strong(),
    );
    response.clicked()
}

fn attach_toggle_row(ui: &mut egui::Ui, fonts: &Fonts, title: &str, subtitle: &str, on: &mut bool) {
    let title = crate::i18n::tr(title);
    let subtitle = crate::i18n::tr(subtitle);
    let width = ui.available_width().max(80.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 52.0), egui::Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.4));
    }
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.top() + 8.0),
        egui::Align2::LEFT_TOP,
        title,
        FontId::new(14.0, FontFamily::Name(fonts.semibold.clone().into())),
        p_text_strong(),
    );
    let sub = painter.layout(
        subtitle.to_string(),
        FontId::new(11.5, FontFamily::Name(fonts.regular.clone().into())),
        p_text_muted(),
        (width - 64.0).max(60.0),
    );
    painter.galley(Pos2::new(rect.left() + 4.0, rect.top() + 28.0), sub, p_text_muted());
    let switch_center = Pos2::new(rect.right() - 25.0, rect.top() + 24.0);
    crate::screens::paint_switch(
        &painter,
        Rect::from_center_size(switch_center, egui::vec2(42.0, 24.0)),
        *on,
    );
    if response.clicked() {
        *on = !*on;
    }
}

impl eframe::App for NexusApp {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        apply_egui_visuals(&ctx);
        crate::i18n::set_current(&self.screens.app_language());
        if ctx.input(|i| i.pointer.any_pressed()) {
            let pos = ctx.input(|i| i.pointer.press_origin().or_else(|| i.pointer.interact_pos()));
            self.last_pointer_press = pos.map(|p| (p, monotonic_ms()));
        }
        let now = Instant::now();
        if self.speech.poll_finished() {
            let now = Instant::now();
            self.duck.end(now);
            self.listener.speech_ended(now);
            self.voice.note_speech_ended(now);
            self.proactive.on_speech_finished(chrono::Local::now());
            if self.clarify_mic.on_speech_end(now) {
                if self.voice.is_pending() {
                    println!("NEXUS clarify: speech ended — listening");
                } else {
                    self.clarify_mic.close();
                }
                ctx.request_repaint();
            }
        }
        if self.clarify_mic.tick(now) {
            println!("NEXUS clarify: silence — buttons stay");
            ctx.request_repaint();
        }
        if self.duck.tick(Instant::now()) {
            ctx.request_repaint_after(Duration::from_millis(16));
        }
        if self.speech.is_speaking() {
            ctx.request_repaint_after(Duration::from_millis(50));
        }
        self.voice.listening = self.screens.pc_listening();
        let voice_language = self.screens.voice_language();
        self.voice.language = voice_language.clone();
        self.speech.set_language(&voice_language);
        self.listener.set_language(&voice_language);
        let clarify_listening =
            self.voice.is_pending() && self.clarify_mic.is_listening(now);
        let mic_on = self.screens.pc_microphone() || clarify_listening;
        self.listener.set_source(self.screens.pc_microphone_source());
        self.listener.set_enabled(mic_on);
        let proactive_settings = self.screens.proactive_settings();
        self.proactive.set_settings(proactive_settings);
        // Speaker check is always on for local mic input: no voiceprint is a
        // cheap NoVoiceprint result, and an enrolled voiceprint must guard the
        // command path even when proactive help is off.
        self.listener.set_speaker_check(true);
        if self.proactive.tick(chrono::Local::now()).is_some() {
            println!("NEXUS proactive: offer dropped after 6s silence");
            ctx.request_repaint();
        }
        if mic_on || self.voice.is_pending() || self.proactive.has_pending() {
            ctx.request_repaint_after(Duration::from_millis(200));
        }
        for heard in self.listener.poll_heard() {
            if self.listener.can_listen_at(Instant::now()) && !self.speech.is_speaking() {
                self.handle_voice_phrase_with_speaker(
                    &ctx,
                    &heard.text,
                    false,
                    Some(heard.speaker),
                );
            }
        }
        self.poll_backend(&ctx);
        self.bench_frame(&ctx, now);
        self.screens.poll_mesh(&ctx);
        if self.routine_pending.is_none()
            && !self.routine_active
            && self.last_routine_check.elapsed() > Duration::from_secs(15)
        {
            self.last_routine_check = Instant::now();
            if let Some(offer) = crate::routines::offer_due(chrono::Local::now()) {
                println!("NEXUS routine: offer \"[redacted]\"");
                self.routine_pending = Some(offer.id);
                self.push_local_line(offer.line.clone(), false);
                self.status(offer.line.clone());
                self.speak_line(&offer.line);
            }
        }
        self.poll_home_files(&ctx);
        // Typing on the keyboard cancels a running action, like Stop.
        // Moving the mouse never does.
        if self.desktop_handle.is_some() {
            let typed = ctx.input(|input| {
                input.events.iter().any(|event| match event {
                    egui::Event::Key { pressed: true, .. } => true,
                    egui::Event::Text(text) => !text.is_empty(),
                    _ => false,
                })
            });
            if typed {
                if let Some(handle) = self.desktop_handle.as_ref() {
                    handle.stop();
                }
                if !self.desktop_stopping {
                    self.desktop_stopping = true;
                    self.push_local_line(crate::i18n::tr("Stopping.").to_string(), false);
                }
            }
        }
        self.poll_desktop(&ctx);

        if self.screens.remote_control_active() {
            self.screens.show_remote_control(ui, &self.fonts);
            return;
        }
        self.sidebar(ui);
        if self.screens.tab == Tab::Home {
            self.header(ui);
            self.composer(ui);
            self.thread_panel(ui);
        } else {
            let NexusApp {
                screens,
                fonts,
                models,
                selected_model,
                models_loaded,
                list_error,
                ..
            } = self;
            screens.show(
                ui,
                fonts,
                models,
                selected_model,
                *models_loaded,
                list_error.as_deref(),
            );
        }
        self.screens.show_clipboard_overlay(&ctx, &self.fonts);
        self.screens.show_sync_notice_overlay(&ctx, &self.fonts);
        self.show_home_overlays(&ctx);
        self.show_desktop_card(&ctx);
        self.show_voice_confirm(&ctx);
        if self.desktop_handle.is_some() {
            ctx.request_repaint_after(Duration::from_millis(100));
        }
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        // Dropping SplitBridge closes stdin, which ends the core cleanly.
        self.bridge.take();
    }
}

fn image_dims(path: &Path) -> Option<(u32, u32)> {
    image::image_dimensions(path).ok()
}

fn load_action_preview(ctx: &egui::Context, path: &str) -> Option<egui::TextureHandle> {
    let img = image::open(path).ok()?;
    let (w, h) = (img.width().max(1), img.height().max(1));
    let scale = (400.0 / w as f32).min(1.0);
    let tw = ((w as f32 * scale).round() as u32).max(1);
    let th = ((h as f32 * scale).round() as u32).max(1);
    let rgba = img
        .resize_exact(tw, th, image::imageops::FilterType::Triangle)
        .to_rgba8();
    Some(ctx.load_texture(
        format!("nexus-desktop-{path}"),
        egui::ColorImage::from_rgba_unmultiplied([tw as usize, th as usize], rgba.as_raw()),
        egui::TextureOptions::LINEAR,
    ))
}

fn load_image_texture(
    ctx: &egui::Context,
    path: &str,
    cache: &mut HashMap<String, Option<egui::TextureHandle>>,
) -> Option<egui::TextureHandle> {
    if !cache.contains_key(path) {
        let loaded = image::open(path).ok().map(|img| {
            let thumb = img.thumbnail(320, 240).to_rgba8();
            let (w, h) = thumb.dimensions();
            ctx.load_texture(
                format!("nexus-attach-{path}"),
                egui::ColorImage::from_rgba_unmultiplied(
                    [w as usize, h as usize],
                    thumb.as_raw(),
                ),
                egui::TextureOptions::LINEAR,
            )
        });
        cache.insert(path.to_string(), loaded);
    }
    cache.get(path).and_then(|tex| tex.clone())
}

fn draw_attachment_card(
    ui: &mut egui::Ui,
    message: &ChatMessage,
    fonts: &Fonts,
    ctx: &egui::Context,
    cache: &mut HashMap<String, Option<egui::TextureHandle>>,
    mine: bool,
    max_width: f32,
) -> bool {
    let mut send_inner = false;
    let path = message
        .file_path
        .clone()
        .or_else(|| message.image_path.clone())
        .unwrap_or_default();
    let is_image = message.image_path.is_some();
    let name = message
        .attachment_name
        .clone()
        .or_else(|| {
            Path::new(&path)
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
        })
        .unwrap_or_else(|| if is_image { "Photo".to_string() } else { "File".to_string() });
    let card_limit = max_width.clamp(180.0, 340.0);
    let content_limit = (card_limit - 24.0).max(96.0);
    let texture = if is_image {
        load_image_texture(ctx, &path, cache)
    } else {
        None
    };
    let dims = image_dims(Path::new(&path));
    let bytes = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
    let shown = texture.as_ref().map(|tex| {
        let size = tex.size_vec2();
        let scale = (content_limit / size.x.max(1.0))
            .min(190.0 / size.y.max(1.0))
            .min(1.0);
        size * scale
    });
    let meta = if is_image {
        match dims {
            Some((w, h)) => format!("{w} × {h} · {}", nexus::local_file_size(bytes)),
            None => format!("{name} · {}", nexus::local_file_size(bytes)),
        }
    } else {
        nexus::local_file_size(bytes)
    };
    let painter = ui.painter().clone();
    let meta_w = painter
        .layout_no_wrap(
            meta.clone(),
            FontId::new(11.5, FontFamily::Name(fonts.regular.clone().into())),
            p_text_muted(),
        )
        .size()
        .x;
    let caption = message.text.trim();
    let caption_w = if caption.is_empty() {
        0.0
    } else {
        let galley = painter.layout(
            caption.to_string(),
            FontId::new(13.0, FontFamily::Name(fonts.regular.clone().into())),
            p_text_strong(),
            content_limit,
        );
        galley.size().x.clamp(0.0, content_limit)
    };
    let file_name_w = if is_image {
        0.0
    } else {
        painter
            .layout_no_wrap(
                truncate_for_row(&name, 28),
                FontId::new(13.5, FontFamily::Name(fonts.semibold.clone().into())),
                p_text_strong(),
            )
            .size()
            .x
            + 34.0
    };
    let image_w = shown.map(|size| size.x).unwrap_or(0.0);
    let content_w = image_w
        .max(meta_w)
        .max(file_name_w)
        .max(caption_w)
        .max(86.0)
        .clamp(96.0, content_limit);
    egui::Frame::new()
        .fill(if mine { p_bubble_mine() } else { p_surface() })
        .corner_radius(CornerRadius::same(16))
        .stroke(Stroke::new(1.0, p_hairline()))
        .inner_margin(Margin::symmetric(12, 10))
        .show(ui, |ui| {
            ui.set_width(content_w);
            ui.set_max_width(content_w);
            ui.with_layout(Layout::top_down(Align::Min), |ui| {
                ui.set_width(content_w);
                ui.set_max_width(content_w);
                if is_image {
                    if let Some(tex) = texture {
                        let size = shown.unwrap_or_else(|| tex.size_vec2());
                        ui.add(
                            egui::Image::new(egui::load::SizedTexture::new(tex.id(), size))
                                .corner_radius(CornerRadius::same(10)),
                        );
                    } else {
                        ui.horizontal(|ui| {
                            let (icon_rect, _) = ui.allocate_exact_size(egui::vec2(20.0, 20.0), egui::Sense::hover());
                            crate::icons::draw_icon(ui.painter(), icon_rect, Icon::Image, p_accent());
                            ui.add_space(6.0);
                            ui.label(
                                RichText::new(truncate_for_row(&name, 24))
                                    .font(FontId::new(13.0, FontFamily::Name(fonts.semibold.clone().into())))
                                    .color(p_text_strong()),
                            );
                        });
                    }
                    ui.label(
                        RichText::new(meta)
                            .font(FontId::new(11.5, FontFamily::Name(fonts.regular.clone().into())))
                            .color(p_text_muted()),
                    );
                } else {
                    ui.horizontal(|ui| {
                        let (icon_rect, _) = ui.allocate_exact_size(egui::vec2(24.0, 24.0), egui::Sense::hover());
                        crate::icons::draw_icon(ui.painter(), icon_rect, Icon::Doc, p_accent());
                        ui.vertical(|ui| {
                            ui.label(
                                RichText::new(truncate_for_row(&name, 28))
                                    .font(FontId::new(13.5, FontFamily::Name(fonts.semibold.clone().into())))
                                    .color(p_text_strong()),
                            );
                            ui.label(
                                RichText::new(meta)
                                    .font(FontId::new(11.5, FontFamily::Name(fonts.regular.clone().into())))
                                    .color(p_text_muted()),
                            );
                        });
                    });
                }
                if !caption.is_empty() {
                    ui.add_space(4.0);
                    ui.add(
                        egui::Label::new(
                            RichText::new(caption)
                                .font(FontId::new(13.0, FontFamily::Name(fonts.regular.clone().into())))
                                .color(if mine { p_text_strong() } else { p_text_muted() }),
                        )
                        .wrap(),
                    );
                }
                ui.add_space(6.0);
                if compact_button(ui, fonts, "Send to…", false, 86.0, true) {
                    send_inner = true;
                }
            });
        });
    send_inner
}

fn draw_message(
    ui: &mut egui::Ui,
    message: &ChatMessage,
    fonts: &Fonts,
    ctx: &egui::Context,
    cache: &mut HashMap<String, Option<egui::TextureHandle>>,
    column_w: f32,
) -> Option<String> {
    let has_attachment = message.image_path.is_some() || message.file_path.is_some();
    let bubble_width = ((column_w - 40.0).max(200.0) * 0.82).max(180.0);
    let card_max = (bubble_width - 40.0).max(160.0);
    if message.system && has_attachment {
        ui.vertical_centered(|ui| {
            draw_attachment_card(ui, message, fonts, ctx, cache, false, card_max);
        });
        return None;
    }
    if message.system {
        ui.vertical_centered(|ui| {
            egui::Frame::new()
                .fill(p_surface())
                .corner_radius(CornerRadius::same(18))
                .inner_margin(Margin::symmetric(14, 8))
                .show(ui, |ui| {
                    ui.set_max_width(bubble_width);
                    ui.label(
                        RichText::new(strip_control_tags(&message.text))
                            .font(FontId::new(13.0, FontFamily::Name(fonts.regular.clone().into())))
                            .color(if message.failed { p_danger() } else { p_text_muted() }),
                    );
                });
        });
        return None;
    }
    if message.mine && has_attachment {
        let mut send = false;
        ui.with_layout(Layout::right_to_left(Align::TOP), |ui| {
            if draw_attachment_card(ui, message, fonts, ctx, cache, true, card_max) {
                send = true;
            }
        });
        if send {
            return message.file_path.clone().or_else(|| message.image_path.clone());
        }
        return None;
    }
    if message.mine {
        ui.with_layout(Layout::right_to_left(Align::TOP), |ui| {
            egui::Frame::new()
                .fill(p_bubble_mine())
                .corner_radius(CornerRadius::same(22))
                .inner_margin(Margin::symmetric(16, 11))
                .show(ui, |ui| {
                    ui.set_max_width(bubble_width - 32.0);
                    ui.add(
                        egui::Label::new(
                            RichText::new(&message.text)
                                .font(FontId::new(15.0, FontFamily::Name(fonts.regular.clone().into())))
                                .color(p_text_strong()),
                        )
                        .wrap(),
                    );
                });
        });
        return None;
    }
    draw_assistant(
        ui,
        &strip_control_tags(&message.text),
        fonts,
        if message.failed { p_danger() } else { p_text_strong() },
        false,
        column_w,
    );
    None
}

fn collect_pick_files(
    dir: &Path,
    depth: usize,
    images_only: bool,
    out: &mut Vec<(String, PathBuf)>,
    seen: &mut Vec<PathBuf>,
) {
    if depth > 2 || out.len() >= 300 || !dir.is_dir() {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        let Ok(meta) = entry.metadata() else { continue };
        if meta.is_dir() {
            if matches!(name.as_str(), "nexus" | "attachments" | "received" | "node_modules" | "target") {
                continue;
            }
            collect_pick_files(&path, depth + 1, images_only, out, seen);
        } else if meta.is_file() && meta.len() > 0 {
            if images_only && !nexus::is_image_path(&name) {
                continue;
            }
            if seen.contains(&path) {
                continue;
            }
            seen.push(path.clone());
            let parent = dir
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            let label = format!("{parent}/{name} · {}", nexus::local_file_size(meta.len()));
            out.push((label, path));
        }
    }
}

fn draw_assistant(ui: &mut egui::Ui, text: &str, fonts: &Fonts, color: Color32, italic: bool, column_w: f32) {
    let body_w = (((column_w - 40.0).max(200.0) * 0.82) - 34.0).max(160.0);
    ui.horizontal(|ui| {
        let (rect, _) = ui.allocate_exact_size(egui::vec2(24.0, 24.0), egui::Sense::hover());
        ui.painter().circle_filled(rect.center(), 12.0, p_raised());
        ui.painter().text(
            rect.center(),
            egui::Align2::CENTER_CENTER,
            "N",
            FontId::new(
                11.5,
                FontFamily::Name(fonts.semibold.clone().into()),
            ),
            p_accent(),
        );
        ui.add_space(10.0);
        ui.allocate_ui_with_layout(
            egui::vec2(body_w, 0.0),
            Layout::top_down(Align::Min),
            |ui| {
                ui.set_max_width(body_w);
                let mut rich = RichText::new(text)
                    .font(FontId::new(15.0, FontFamily::Name(fonts.regular.clone().into())))
                    .color(color);
                if italic {
                    rich = rich.italics();
                }
                ui.add(egui::Label::new(rich).wrap());
            },
        );
    });
}

fn nexus_title(text: &str) -> String {
    let clean = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let chars: Vec<char> = clean.chars().collect();
    if chars.len() <= 42 {
        clean
    } else {
        format!("{}…", chars[..41].iter().collect::<String>())
    }
}

fn truncate_for_row(text: &str, max: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= max {
        text.to_string()
    } else {
        format!("{}…", chars[..max.saturating_sub(1)].iter().collect::<String>())
    }
}

fn strip_control_tags(text: &str) -> String {
    // The same visible prose rule the shell applies before a bubble is drawn.
    let mut out = String::new();
    let mut rest = text;
    while let Some(start) = rest.find('<') {
        if let Some(end) = rest[start..].find('>') {
            let tag = &rest[start + 1..start + end];
            if tag == "thought" || tag == "/thought" || tag == "think" || tag == "/think" {
                out.push_str(&rest[..start]);
                rest = &rest[start + end + 1..];
                continue;
            }
        }
        out.push_str(&rest[..start + 1]);
        rest = &rest[start + 1..];
    }
    out.push_str(rest);
    out
}

fn epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn install_fonts(ctx: &egui::Context) -> Fonts {
    let mut fonts = egui::FontDefinitions::default();
    let dir = nexus::app_support_dir();
    let regular_path = find_font(&dir, "Inter_regular_");
    let semibold_path =
        find_font(&dir, "Inter_600_").or_else(|| find_font(&dir, "Inter_700_"));
    let regular_name = "Inter".to_string();
    let semibold_name = "InterSemibold".to_string();
    if let Some(path) = regular_path {
        if let Ok(bytes) = fs::read(path) {
            fonts.font_data.insert(
                regular_name.clone(),
                std::sync::Arc::new(egui::FontData::from_owned(bytes)),
            );
            if let Some(family) = fonts.families.get_mut(&FontFamily::Proportional) {
                family.insert(0, regular_name.clone());
            }
        }
    }
    if let Some(path) = semibold_path {
        if let Ok(bytes) = fs::read(path) {
            fonts.font_data.insert(
                semibold_name.clone(),
                std::sync::Arc::new(egui::FontData::from_owned(bytes)),
            );
        }
    }
    // Script fallbacks for language names and translated UI text. Loaded from
    // the system font folders when present; other systems keep the built-ins.
    let mut fallbacks: Vec<String> = vec!["Ubuntu-Light".to_string()];
    for (name, path, index) in [
        ("NotoDevanagari", "/usr/share/fonts/noto/NotoSansDevanagari-Regular.ttf", 0),
        ("NotoArabic", "/usr/share/fonts/noto/NotoSansArabic-Regular.ttf", 0),
        ("NotoCJKJP", "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", 0),
        ("NotoCJKSC", "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", 2),
    ] {
        if let Ok(bytes) = fs::read(path) {
            fonts.font_data.insert(
                name.to_string(),
                std::sync::Arc::new(egui::FontData::from_blob(std::sync::Arc::new(bytes), index)),
            );
            fallbacks.push(name.to_string());
        }
    }
    fallbacks.push("egui-icons".to_string());
    let mut regular_family = Vec::new();
    if fonts.font_data.contains_key(&regular_name) {
        regular_family.push(regular_name.clone());
    }
    regular_family.extend(fallbacks.iter().cloned());
    fonts
        .families
        .insert(FontFamily::Name(regular_name.clone().into()), regular_family);
    let mut semibold_family = Vec::new();
    if fonts.font_data.contains_key(&semibold_name) {
        semibold_family.push(semibold_name.clone());
    } else if fonts.font_data.contains_key(&regular_name) {
        semibold_family.push(regular_name.clone());
    }
    semibold_family.extend(fallbacks.iter().cloned());
    fonts.families.insert(
        FontFamily::Name(semibold_name.clone().into()),
        semibold_family,
    );
    ctx.set_fonts(fonts);
    Fonts {
        regular: regular_name,
        semibold: semibold_name,
    }
}

fn find_font(dir: &PathBuf, prefix: &str) -> Option<PathBuf> {
    let entries = fs::read_dir(dir).ok()?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with(prefix) && name.ends_with(".ttf") {
            return Some(entry.path());
        }
    }
    None
}

fn apply_style(ctx: &egui::Context) {
    apply_egui_visuals(ctx);
    ctx.all_styles_mut(|style| {
        style.spacing.item_spacing = egui::vec2(8.0, 8.0);
        style.spacing.button_padding = egui::vec2(10.0, 6.0);
        style.text_styles.insert(
            egui::TextStyle::Body,
            FontId::new(14.5, FontFamily::Proportional),
        );
        style.text_styles.insert(
            egui::TextStyle::Button,
            FontId::new(13.5, FontFamily::Proportional),
        );
        style.text_styles.insert(
            egui::TextStyle::Small,
            FontId::new(12.0, FontFamily::Proportional),
        );
        style.animation_time = 0.0;
    });
}

#[cfg(test)]
mod r56_confirmation_tests {
    use super::voice_confirm_question;
    use crate::desktop::display_text;

    #[test]
    fn r56_voice_confirmation_shows_same_sanitized_target_name() {
        let long = format!("Very long window title {}", "x".repeat(300));
        let shown = voice_confirm_question(&long);
        assert!(shown.starts_with("Voice is not confirmed as TV. Allow \""));
        assert!(shown.ends_with("\"?"));
        assert!(shown.contains('…'));
        assert!(!shown.contains('\n'));
        assert_eq!(shown, voice_confirm_question(&long));
        let look = "Pay\u{202e}Pal\u{200b} Settings";
        assert_eq!(
            voice_confirm_question(look),
            "Voice is not confirmed as TV. Allow \"PayPal Settings\"?"
        );
        let target = display_text(look, 80);
        assert_eq!(voice_confirm_question(&target), voice_confirm_question(look));
        let a = voice_confirm_question("click Save in Files");
        let b = voice_confirm_question("click Delete in Files");
        assert_ne!(a, b);
        assert!(!a.contains("Delete"));
        assert!(!b.contains("Save"));
    }
    #[test]
    #[ignore = "takes a real screenshot of the active desktop window"]
    fn r56_live_desktop_screenshot_is_private_and_deleted_after_stop() {
        use crate::desktop::WindowTarget;
        use crate::desktop_action::{self, DesktopEvent};
        use std::sync::mpsc;
        use std::time::Duration;
        #[cfg(unix)]
        use std::os::unix::fs::PermissionsExt;

        let (tx, rx) = mpsc::channel();
        let handle = crate::desktop::Handle::new();
        desktop_action::start_find(
            tx,
            handle.clone(),
            "Files".to_string(),
            true,
            WindowTarget::Active,
        );
        let mut preview_path = None;
        let deadline = std::time::Instant::now() + Duration::from_secs(25);
        loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            assert!(!left.is_zero(), "timed out waiting for the real preview");
            match rx.recv_timeout(left).expect("desktop action event") {
                DesktopEvent::Preview(card) => {
                    let path = std::path::PathBuf::from(&card.path);
                    let meta = std::fs::metadata(&path).expect("preview file exists");
                    #[cfg(unix)]
                    {
                        assert_eq!(meta.permissions().mode() & 0o777, 0o600, "file mode");
                        let dir = std::fs::metadata(path.parent().unwrap()).expect("dir");
                        assert_eq!(dir.permissions().mode() & 0o777, 0o700, "folder mode");
                    }
                    assert!(meta.len() > 1000, "real PNG has bytes");
                    preview_path = Some(path);
                    handle.stop();
                }
                DesktopEvent::Done { .. } => break,
                DesktopEvent::Status { .. } | DesktopEvent::NoMatch { .. } => {}
            }
        }
        let path = preview_path.expect("a real preview was created through the action path");
        assert!(!path.exists(), "preview must be removed after Stop/use: {}", path.display());
    }

    #[test]
    fn r57_desktop_prompt_tells_person_request_action_window_app_and_reason() {
        let shown = crate::desktop::approval_prompt_text(
            "req-9",
            "click 'Save'",
            "Invoice - Editor",
            "code",
            "change a security setting",
        );
        assert!(shown.contains("Request #req-9"), "{shown}");
        assert!(shown.contains("click 'Save'"), "{shown}");
        assert!(shown.contains("Invoice - Editor"), "{shown}");
        assert!(shown.contains("(code)"), "{shown}");
        assert!(shown.contains("change a security setting"), "{shown}");
        assert!(shown.ends_with("Allow?"), "{shown}");
    }

    #[test]
    fn r58_voice_confirm_prompt_names_request_action_window_app_and_reason() {
        use super::voice_confirm_prompt_text;
        let shown = voice_confirm_prompt_text(
            "req-58",
            "click 'Save'",
            "Pay\u{202e}Pal\u{200b} Invoice",
            "browser",
            "confirm a payment",
        );
        assert!(shown.starts_with("Voice is not confirmed as TV. "), "{shown}");
        assert!(shown.contains("Request #req-58"), "{shown}");
        assert!(shown.contains("click 'Save'"), "{shown}");
        assert!(shown.contains("PayPal Invoice"), "{shown}");
        assert!(!shown.contains('\u{202e}') && !shown.contains('\u{200b}'), "{shown}");
        assert!(shown.contains("(browser)"), "{shown}");
        assert!(shown.contains("confirm a payment"), "{shown}");
        assert!(shown.ends_with("Allow?"), "{shown}");
    }

    #[test]
    fn r58_spoken_yes_and_allow_go_to_voice_gate_and_never_set_allow() {
        use super::{is_spoken_approval_phrase, is_spoken_deny_phrase};
        use crate::desktop::{
            voice_allow_attempt, ApprovalInput, ApprovalRejection, Handle, PromptOutcome,
            SessionState,
        };
        for phrase in [
            "yes",
            "Yes!",
            "allow",
            "Nexus allow",
            "click Allow",
            "press yes",
            "confirm",
            "okay do it",
        ] {
            assert!(is_spoken_approval_phrase(phrase), "{phrase:?}");
            let handle = Handle::with_approval_window(5_000, 100);
            handle.mark_prompt_shown(1_000);
            let id = handle.request_id();
            assert_eq!(
                voice_allow_attempt(&handle, &id, 1_200, SessionState::awake()),
                Err(ApprovalRejection::Voice),
                "{phrase:?} must not approve"
            );
            assert_eq!(handle.answer(), None, "{phrase:?} must not set Allow");
            assert_eq!(
                handle.poll_decision(1_210, SessionState::awake()),
                PromptOutcome::Pending
            );
        }
        assert!(is_spoken_deny_phrase("no"));
        assert!(is_spoken_deny_phrase("stop"));
        assert!(!is_spoken_approval_phrase("open calculator"));
        // The only approval input is a fresh on-screen pointer gesture.
        let handle = Handle::with_approval_window(5_000, 100);
        handle.mark_prompt_shown(1_000);
        let id = handle.request_id();
        assert!(handle
            .request_allow(
                &id,
                ApprovalInput::Pointer {
                    down_ms: 1_200,
                    up_ms: 1_210,
                    down_inside: true,
                    up_inside: true,
                },
                1_220,
                SessionState::awake(),
            )
            .is_ok());
        assert_eq!(
            handle.poll_decision(1_230, SessionState::awake()),
            PromptOutcome::Allow
        );
    }

}
