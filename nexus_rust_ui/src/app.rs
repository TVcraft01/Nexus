//! The chat screen: sidebar, header with model picker, message list, composer.
//!
//! Colours and type follow the Flutter shell's default Dusk theme and its
//! `NexusUiColors::fromTheme` derivation, so the two windows show the same
//! design. In `--bench` mode the app scrolls the message list by itself for
//! four seconds, records frame intervals and RSS, prints one JSON line and
//! closes.

use std::fs;
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use eframe::egui::{self, Align, Color32, CornerRadius, FontFamily, FontId, Layout, Margin, RichText, Stroke};

use crate::nexus::{self, ChatMessage, ChatSessionInfo, SplitBridge};

use crate::icons::draw_icon;
use crate::screens::{Screens, Tab};
use crate::theme::*;

const BUBBLE_WIDTH: f32 = (CONTENT_WIDTH - 40.0) * 0.82;
const SCROLL_SPEED_PX_S: f32 = 600.0;
const BENCH_IDLE_BEFORE_SCROLL: Duration = Duration::from_millis(1500);
const BENCH_SCROLL_DURATION: Duration = Duration::from_secs(4);
const LIST_SAMPLE_DELAY: Duration = Duration::from_millis(500);

enum BackendMsg {
    Models(Result<Vec<String>, String>),
    Reply(Result<String, String>),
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
    attach_notice: bool,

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

        Self {
            screens: Screens::new(),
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
            attach_notice: false,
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
                    });
                    if let Some(id) = self.active_chat.clone() {
                        nexus::append_reply_to_session(&id, &text, failed);
                    }
                    let _ = prompt;
                    ctx.request_repaint();
                }
            }
        }
    }

    fn send(&mut self, ctx: &egui::Context) {
        let prompt = self.input.trim().to_string();
        if prompt.is_empty() || self.thinking {
            return;
        }
        self.input.clear();
        self.thread.push(ChatMessage {
            text: prompt.clone(),
            mine: true,
            system: false,
            failed: false,
        });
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
        std::thread::spawn(move || {
            let result = nexus::chat(&model, &prompt, &all_history);
            let _ = tx.send(BackendMsg::Reply(result));
        });
        ctx.request_repaint();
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
                                RichText::new("Nexus")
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
                            let ink = if selected { p_accent() } else { p_text_muted() };
                            let icon_rect = egui::Rect::from_min_size(
                                egui::pos2(row_rect.left() + 12.0, row_rect.center().y - 10.0),
                                egui::vec2(20.0, 20.0),
                            );
                            draw_icon(ui.painter(), icon_rect, icon, ink);
                            ui.painter().text(
                                egui::pos2(row_rect.left() + 43.0, row_rect.center().y),
                                egui::Align2::LEFT_CENTER,
                                label,
                                FontId::new(
                                    14.0,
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
                                RichText::new("CHATS")
                                    .font(FontId::new(
                                        11.5,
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
                                    13.5,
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
                                ui.label(
                                    RichText::new("Chats stay here unless synced.")
                                        .font(FontId::new(11.0, FontFamily::Name(self.fonts.regular.clone().into())))
                                        .color(p_text_muted()),
                                );
                            });
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                ui.add_space(20.0);
                                let core_label = if self.bridge_ok {
                                    "Split core: connected"
                                } else {
                                    "Split core: off"
                                };
                                ui.label(
                                    RichText::new(core_label)
                                        .font(FontId::new(10.5, FontFamily::Name(self.fonts.regular.clone().into())))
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
                ui.horizontal(|ui| {
                    ui.add_space(8.0);
                    ui.label(
                        RichText::new("Nexus")
                            .font(FontId::new(
                                16.0,
                                FontFamily::Name(self.fonts.semibold.clone().into()),
                            ))
                            .color(p_text_strong()),
                    );
                    ui.add_space(8.0);
                    let chip_text = if !self.models_loaded {
                        "Checking…".to_string()
                    } else if let Some(model) = &self.selected_model {
                        format!("PC Compute · {model}")
                    } else if self.list_error.is_some() {
                        "No model installed".to_string()
                    } else {
                        "No model installed".to_string()
                    };
                    let chip = egui::Frame::new()
                        .fill(if self.selected_model.is_some() {
                            p_accent().gamma_multiply(0.12)
                        } else {
                            p_raised()
                        })
                        .corner_radius(CornerRadius::same(20))
                        .stroke(if self.selected_model.is_some() {
                            Stroke::new(1.0, p_accent().gamma_multiply(0.30))
                        } else {
                            Stroke::NONE
                        })
                        .inner_margin(Margin::symmetric(8, 4));
                    chip.show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(
                                RichText::new(chip_text)
                                    .font(FontId::new(
                                        11.5,
                                        FontFamily::Name(if self.selected_model.is_some() {
                                            self.fonts.semibold.clone().into()
                                        } else {
                                            self.fonts.regular.clone().into()
                                        }),
                                    ))
                                    .color(if self.selected_model.is_some() {
                                        p_accent()
                                    } else {
                                        p_text_muted()
                                    }),
                            );
                            let picker_ui = ui.scope(|ui| {
                                ui.visuals_mut().widgets.inactive.bg_fill = Color32::TRANSPARENT;
                                ui.visuals_mut().widgets.inactive.weak_bg_fill = Color32::TRANSPARENT;
                                ui.visuals_mut().widgets.inactive.bg_stroke = Stroke::NONE;
                                ui.visuals_mut().widgets.hovered.bg_fill = p_raised();
                                ui.visuals_mut().widgets.hovered.weak_bg_fill = p_raised();
                                ui.visuals_mut().widgets.hovered.bg_stroke = Stroke::new(1.0, p_hairline());
                                egui::ComboBox::from_id_salt("model-picker")
                                    .selected_text(
                                        RichText::new(if self.models.is_empty() { "Model" } else { " " })
                                            .size(12.0)
                                            .color(p_text_muted()),
                                    )
                                    .width(220.0)
                                    .show_ui(ui, |ui| {
                                        if self.models.is_empty() {
                                            ui.label(
                                                RichText::new(
                                                    self.list_error
                                                        .as_deref()
                                                        .unwrap_or("No models from Ollama"),
                                                )
                                                .size(12.5)
                                                .color(p_text_muted()),
                                            );
                                        }
                                        for model in &self.models {
                                            let selected =
                                                self.selected_model.as_deref() == Some(model.as_str());
                                            if ui.selectable_label(selected, model).clicked() {
                                                self.selected_model = Some(model.clone());
                                                let _ = nexus::write_pref_string("ollama_model_name", model);
                                            }
                                        }
                                    });
                            });
                            let _ = picker_ui;
                        });
                    })
                    .response
                    .on_hover_text("Model list from local Ollama (127.0.0.1:11434)");
                    if let Some(error) = &self.list_error {
                        ui.add_space(8.0);
                        ui.label(
                            RichText::new(error)
                                .font(FontId::new(11.5, FontFamily::Name(self.fonts.regular.clone().into())))
                                .color(p_danger()),
                        );
                    }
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
                let gap = ((width - CONTENT_WIDTH) / 2.0).max(0.0);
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
                        ui.set_width(CONTENT_WIDTH);
                        ui.horizontal(|ui| {
                            // The "+" button, same quiet circle as the shell.
                            let (plus_rect, plus_response) = ui.allocate_exact_size(
                                egui::vec2(36.0, 44.0),
                                egui::Sense::click(),
                            );
                            if plus_response.clicked() {
                                self.attach_notice = true;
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
                                    .hint_text("Message Nexus")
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
                            } else if self.input.trim().is_empty() {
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
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(p_bg()))
            .show(ui, |ui| {
                let mut scroll = egui::ScrollArea::vertical()
                    .id_salt("nexus-thread")
                    .auto_shrink([false, false]);
                if self.bench {
                    scroll = scroll.scroll_offset(egui::vec2(0.0, self.scroll_y));
                } else {
                    scroll = scroll.stick_to_bottom(false);
                }
                let output = scroll.show(ui, |ui| {
                    let width = ui.available_width();
                    let gap = ((width - CONTENT_WIDTH) / 2.0).max(0.0);
                    ui.horizontal(|ui| {
                        ui.add_space(gap);
                        ui.allocate_ui_with_layout(
                            egui::vec2(CONTENT_WIDTH, 0.0),
                            Layout::top_down(Align::Min),
                            |ui| {
                                ui.set_width(CONTENT_WIDTH);
                                ui.add_space(20.0);
                                for message in &self.thread {
                                    draw_message(ui, message, &self.fonts);
                                    ui.add_space(10.0);
                                }
                                if self.thinking {
                                    draw_assistant(
                                        ui,
                                        "Nexus is thinking…",
                                        &self.fonts,
                                        p_highlight(),
                                        true,
                                    );
                                    ui.add_space(10.0);
                                }
                                if self.thread.is_empty() && !self.thinking {
                                    ui.add_space(40.0);
                                    ui.vertical_centered(|ui| {
                                        ui.label(
                                            RichText::new("Hey, what do you need?")
                                                .font(FontId::new(
                                                    27.0,
                                                    FontFamily::Name(self.fonts.semibold.clone().into()),
                                                ))
                                                .color(p_text_strong()),
                                        );
                                        ui.add_space(8.0);
                                        ui.label(
                                            RichText::new(
                                                "Ask me anything. Your devices answer directly — no account, no cloud.",
                                            )
                                            .font(FontId::new(
                                                14.5,
                                                FontFamily::Name(self.fonts.regular.clone().into()),
                                            ))
                                            .color(p_text_muted()),
                                        );
                                    });
                                }
                                ui.add_space(20.0);
                            },
                        );
                    });
                });
                self.scroll_y = output.state.offset().y;
            });
    }
}

impl eframe::App for NexusApp {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        apply_egui_visuals(&ctx);
        let now = Instant::now();
        self.poll_backend(&ctx);
        self.bench_frame(&ctx, now);
        self.screens.poll_mesh(&ctx);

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
        if self.attach_notice {
            let mut open = true;
            let mut close_clicked = false;
            egui::Window::new("Attach a photo or file")
                .open(&mut open)
                .collapsible(false)
                .resizable(false)
                .anchor(egui::Align2::CENTER_CENTER, egui::vec2(0.0, 0.0))
                .show(&ctx, |ui| {
                    ui.set_max_width(360.0);
                    ui.label(
                        "Photos, files, and the camera are not in this Rust build yet. Send messages here; use the Flutter app to attach photos and files.",
                    );
                    ui.add_space(10.0);
                    if ui.button("Close").clicked() {
                        close_clicked = true;
                    }
                });
            if !open || close_clicked {
                self.attach_notice = false;
            }
        }
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        // Dropping SplitBridge closes stdin, which ends the core cleanly.
        self.bridge.take();
    }
}

fn draw_message(ui: &mut egui::Ui, message: &ChatMessage, fonts: &Fonts) {
    if message.system {
        ui.vertical_centered(|ui| {
            egui::Frame::new()
                .fill(p_surface())
                .corner_radius(CornerRadius::same(18))
                .inner_margin(Margin::symmetric(14, 8))
                .show(ui, |ui| {
                    ui.set_max_width(BUBBLE_WIDTH);
                    ui.label(
                        RichText::new(strip_control_tags(&message.text))
                            .font(FontId::new(12.5, FontFamily::Name(fonts.regular.clone().into())))
                            .color(if message.failed { p_danger() } else { p_text_muted() }),
                    );
                });
        });
        return;
    }
    if message.mine {
        ui.with_layout(Layout::right_to_left(Align::TOP), |ui| {
            egui::Frame::new()
                .fill(p_bubble_mine())
                .corner_radius(CornerRadius::same(22))
                .inner_margin(Margin::symmetric(16, 11))
                .show(ui, |ui| {
                    ui.set_max_width(BUBBLE_WIDTH - 32.0);
                    ui.add(
                        egui::Label::new(
                            RichText::new(&message.text)
                                .font(FontId::new(14.5, FontFamily::Name(fonts.regular.clone().into())))
                                .color(p_text_strong()),
                        )
                        .wrap(),
                    );
                });
        });
        return;
    }
    draw_assistant(
        ui,
        &strip_control_tags(&message.text),
        fonts,
        if message.failed { p_danger() } else { p_text_strong() },
        false,
    );
}

fn draw_assistant(ui: &mut egui::Ui, text: &str, fonts: &Fonts, color: Color32, italic: bool) {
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
            egui::vec2(BUBBLE_WIDTH - 34.0, 0.0),
            Layout::top_down(Align::Min),
            |ui| {
                ui.set_max_width(BUBBLE_WIDTH - 34.0);
                let mut rich = RichText::new(text)
                    .font(FontId::new(14.5, FontFamily::Name(fonts.regular.clone().into())))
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
    let fallbacks: Vec<String> = ["Ubuntu-Light", "egui-icons"]
    .iter()
    .map(|name| (*name).to_string())
    .collect();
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
