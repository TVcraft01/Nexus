//! The other main screens: Files, Devices, Settings and the Model split lab.
//!
//! Layout, words and colours follow the Flutter PC app (lib/main_ui.dart and
//! lib/ui/settings_tab.dart) with the Dusk theme. Local data comes from the
//! same places the Flutter app reads: shared_preferences.json, nexus/state.json,
//! Documents and Downloads, /proc/meminfo, and the Ollama model list owned by
//! the app's backend thread.

use std::fs;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use eframe::egui::{self, Align2, Color32, CornerRadius, Layout, Margin, Pos2, Rect, Sense, Stroke};

use crate::icons::{draw_icon, Icon};
use crate::nexus::{self, Device, LocalFileEntry, LocalFolder, MeshPeer};
use crate::theme::*;

const NEXUS_VERSION: &str = "1.3.0";
const MESH_NOTE: &str = "Needs the mesh service — not in this Rust build yet.";
const GALLERY_NOTE: &str = "The model list comes from Ollama on this PC (127.0.0.1:11434).";
const SPLIT_NOTE: &str =
    "Split runs need the mesh service, iroh and a paired phone. Not in this Rust build yet.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tab {
    Home,
    Files,
    Devices,
    Settings,
    SplitLab,
}

enum Modal {
    Notice {
        title: String,
        body: String,
    },
    ConfirmUnpair {
        id: String,
        name: String,
    },
    FileActions {
        path: PathBuf,
        name: String,
    },
    ConfirmDelete {
        path: PathBuf,
        name: String,
    },
    Theme,
    Gallery,
}

enum Trailing<'a> {
    None,
    Chevron,
    Switch(bool),
    Text(&'a str),
    Meta(&'a str),
}

struct ThemeSpec {
    name: &'static str,
    background: Color32,
    surface: Color32,
    primary: Color32,
    accent: Color32,
    text: Color32,
}

const BUILT_IN_THEMES: [ThemeSpec; 3] = [
    ThemeSpec {
        name: "Dusk",
        background: BG,
        surface: SURFACE,
        primary: ACCENT,
        accent: HIGHLIGHT,
        text: TEXT_STRONG,
    },
    ThemeSpec {
        name: "Cyan",
        background: Color32::from_rgb(0x0B, 0x0F, 0x14),
        surface: Color32::from_rgb(0x12, 0x18, 0x21),
        primary: Color32::from_rgb(0x0A, 0x84, 0xFF),
        accent: Color32::from_rgb(0x22, 0xD3, 0xEE),
        text: Color32::from_rgb(0xE8, 0xEC, 0xF2),
    },
    ThemeSpec {
        name: "Daylight",
        background: Color32::from_rgb(0xFA, 0xFA, 0xF8),
        surface: Color32::WHITE,
        primary: Color32::from_rgb(0x77, 0x3D, 0xDC),
        accent: Color32::from_rgb(0xB8, 0x2E, 0x7A),
        text: Color32::from_rgb(0x1A, 0x1A, 0x1A),
    },
];

pub struct Screens {
    pub tab: Tab,
    pub advanced: bool,
    devices: Vec<Device>,
    mesh_peers: Vec<MeshPeer>,
    settings: nexus::AppSettings,
    folders: Option<Vec<LocalFolder>>,
    ai_groups: Option<Vec<(String, Vec<LocalFileEntry>)>>,
    modal: Option<Modal>,
    split_peer: Option<String>,
    discovery_status: String,
    prompt: String,
    toast: Option<(String, Instant)>,
    total_ram: Option<u64>,
}

impl Screens {
    pub fn new() -> Self {
        let snapshot = nexus::load_devices();
        let advanced = nexus::read_pref_bool("nexus.advancedMode").unwrap_or(true);
        let prompt = nexus::read_pref_string("nexus.system.prompt").unwrap_or_default();
        let split_peer = snapshot.mesh_peers.first().map(|p| p.id.clone());
        Self {
            tab: Tab::Home,
            advanced,
            devices: snapshot.rows,
            mesh_peers: snapshot.mesh_peers,
            settings: nexus::load_settings(),
            folders: None,
            ai_groups: None,
            modal: None,
            split_peer,
            discovery_status: "Not looking for devices.".to_string(),
            prompt,
            toast: None,
            total_ram: nexus::total_ram_bytes(),
        }
    }

    pub fn visible_tabs(&self) -> Vec<(Tab, &'static str, Icon)> {
        let mut tabs = vec![(Tab::Home, "Home", Icon::Home)];
        if self.advanced {
            tabs.push((Tab::Files, "Files", Icon::Folder));
        }
        tabs.push((Tab::Devices, "Devices", Icon::Devices));
        tabs.push((Tab::Settings, "Settings", Icon::Settings));
        tabs
    }

    fn reload_devices(&mut self) {
        let snapshot = nexus::load_devices();
        self.devices = snapshot.rows;
        self.mesh_peers = snapshot.mesh_peers;
        if let Some(peer) = &self.split_peer {
            if !self.mesh_peers.iter().any(|p| &p.id == peer) {
                self.split_peer = self.mesh_peers.first().map(|p| p.id.clone());
            }
        }
    }

    fn reload_files(&mut self) {
        self.folders = Some(nexus::read_local_folders());
        self.ai_groups = None;
    }

    fn toast(&mut self, text: impl Into<String>) {
        self.toast = Some((text.into(), Instant::now()));
    }

    fn notice(&mut self, title: impl Into<String>, body: impl Into<String>) {
        self.modal = Some(Modal::Notice {
            title: title.into(),
            body: body.into(),
        });
    }

    fn save_state_toggle(&mut self, key: &str, value: bool) {
        if let Err(error) = nexus::set_state_setting(key, value) {
            self.notice(
                "Setting not saved",
                format!("Nexus could not write nexus/state.json ({error})."),
            );
        }
    }

    /// Draws the current tab and its dialogs. Called only when the tab is not
    /// Home (Home is drawn by app.rs).
    pub fn show(
        &mut self,
        ui: &mut egui::Ui,
        fonts: &Fonts,
        models: &[String],
        selected_model: &mut Option<String>,
        models_loaded: bool,
        list_error: Option<&str>,
    ) {
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(BG))
            .show(ui, |ui| match self.tab {
                Tab::Files => self.files_ui(ui, fonts),
                Tab::Devices => self.devices_ui(ui, fonts),
                Tab::Settings => self.settings_ui(ui, fonts, models, selected_model, models_loaded, list_error),
                Tab::SplitLab => self.split_lab_ui(ui, fonts),
                Tab::Home => {}
            });
        let ctx = ui.ctx().clone();
        self.show_toast(&ctx, fonts);
        self.show_modal(&ctx, fonts, models, selected_model, models_loaded, list_error);
    }

    // -----------------------------------------------------------------------
    // Files
    // -----------------------------------------------------------------------

    fn files_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) {
        if self.folders.is_none() {
            self.reload_files();
        }
        let refresh = tab_header(
            ui,
            fonts,
            "Files",
            Some("On this device and the ones paired with it."),
            Some(Icon::Refresh),
            "files-refresh",
        );
        if refresh {
            self.reload_files();
            self.reload_devices();
        }
        tab_body(ui, "nexus-files-scroll", |ui| {
            section_label(ui, fonts, "Paired devices", true);
            let mut browse_notice = false;
            let connected: Vec<Device> = self
                .devices
                .iter()
                .filter(|d| d.is_this_device || !d.id.starts_with("example-") || d.online)
                .cloned()
                .collect();
            for device in &connected {
                let online = device.is_this_device || device.online;
                if files_device_row(ui, fonts, device, online) && !device.is_this_device {
                    browse_notice = true;
                }
            }
            if connected.iter().all(|d| d.is_this_device) {
                padded_paragraph(
                    ui,
                    fonts,
                    "No other device is paired yet. Pair one in Devices to browse it here.",
                    TEXT_MUTED,
                    4.0,
                );
            }
            if browse_notice {
                self.notice(
                    "Paired device",
                    format!("Browsing another device's folders needs the mesh service. {MESH_NOTE}"),
                );
            }

            // Local Files heading with the sort button on its right.
            let sort_clicked = files_sort_header(ui, fonts, self.ai_groups.is_none());
            if sort_clicked {
                if self.ai_groups.is_some() {
                    self.ai_groups = None;
                } else {
                    let all: Vec<LocalFileEntry> = self
                        .folders
                        .as_deref()
                        .unwrap_or(&[])
                        .iter()
                        .filter(|f| f.error.is_none())
                        .flat_map(|f| f.entries.iter().cloned())
                        .collect();
                    self.ai_groups = Some(nexus::group_files_by_extension(&all));
                }
            }
            let mut action: Option<(PathBuf, String)> = None;
            let mut open: Option<PathBuf> = None;
            if let Some(groups) = &self.ai_groups {
                for (label, entries) in groups {
                    folder_header(ui, fonts, label, Some(&format!(
                        "{} {}",
                        entries.len(),
                        if entries.len() == 1 { "file" } else { "files" }
                    )));
                    for entry in entries {
                        match file_row_with(ui, fonts, entry) {
                            Some(FileRowAction::Menu) => {
                                action = Some((entry.path.clone(), entry.name.clone()))
                            }
                            Some(FileRowAction::Open) => open = Some(entry.path.clone()),
                            None => {}
                        }
                    }
                }
            } else if let Some(folders) = &self.folders {
                for folder in folders {
                    let count = if folder.error.is_some() {
                        "Unavailable".to_string()
                    } else {
                        format!(
                            "{} {}",
                            folder.entries.len(),
                            if folder.entries.len() == 1 { "file" } else { "files" }
                        )
                    };
                    folder_header(ui, fonts, &folder.label, Some(&count));
                    if let Some(error) = &folder.error {
                        padded_paragraph(ui, fonts, error, TEXT_MUTED, 4.0);
                    } else if folder.entries.is_empty() {
                        padded_paragraph(
                            ui,
                            fonts,
                            &format!("Nothing in {} yet.", folder.label),
                            TEXT_MUTED,
                            2.0,
                        );
                    } else {
                        for entry in &folder.entries {
                            let outcome = file_row_with(ui, fonts, entry);
                            match outcome {
                                Some(FileRowAction::Menu) => {
                                    action = Some((entry.path.clone(), entry.name.clone()))
                                }
                                Some(FileRowAction::Open) => open = Some(entry.path.clone()),
                                None => {}
                            }
                        }
                    }
                }
            }
            ui.add_space(14.0);
            padded_paragraph(
                ui,
                fonts,
                "These folders stay on this device. Nothing is uploaded, and a paired device sees a file only when you send it one.",
                TEXT_MUTED,
                4.0,
            );
            ui.add_space(12.0);
            if let Some((path, name)) = action {
                self.modal = Some(Modal::FileActions { path, name });
            }
            if let Some(path) = open {
                open_local_file(&path, self);
            }
        });
    }

    // -----------------------------------------------------------------------
    // Devices
    // -----------------------------------------------------------------------

    fn devices_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) {
        let add = tab_header(
            ui,
            fonts,
            "Devices",
            Some("Paired directly, over your own network."),
            Some(Icon::Plus),
            "devices-add",
        );
        if add {
            self.notice(
                "Pair a device",
                format!("Pairing shows a code on this device or scans one from another device. {MESH_NOTE}"),
            );
        }
        let mut forget: Option<(String, String)> = None;
        let mut pair_again = false;
        let mut action_clicked: Option<usize> = None;
        let mut toggle_pairing: Option<bool> = None;
        let mut toggle_share: Option<bool> = None;
        let devices = self.devices.clone();
        let total_ram = self.total_ram;
        let pairing = self.settings.pairing_enabled;
        let file_share = self.settings.file_share;
        let discovery_status = self.discovery_status.clone();

        tab_body(ui, "nexus-devices-scroll", |ui| {
            section_label(ui, fonts, "Paired devices", true);
            for device in &devices {
                let online = device.is_this_device || device.online;
                match device_card(ui, fonts, device, online, total_ram) {
                    CardEvent::None => {}
                    CardEvent::Unpair => forget = Some((device.id.clone(), device.name.clone())),
                    CardEvent::PairAgain => pair_again = true,
                    CardEvent::Action(index) => action_clicked = Some(index),
                }
                ui.add_space(10.0);
            }

            section_label(ui, fonts, "Sharing", false);
            if row_ui(
                ui,
                fonts,
                "Mesh pairing",
                Some(if pairing {
                    "Other devices can pair with this one from its code."
                } else {
                    "Off — no device can pair with this one until you turn this on."
                }),
                Some(Icon::Hub),
                Trailing::Switch(pairing),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_pairing = Some(!pairing);
            }
            if row_ui(
                ui,
                fonts,
                "File sharing",
                Some(if file_share {
                    "Paired devices can browse this device’s folders and download from them."
                } else {
                    "Off — a paired device sees no folders on this one until you turn this on."
                }),
                Some(Icon::FolderShared),
                Trailing::Switch(file_share),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_share = Some(!file_share);
            }
            let ram_text = nexus::memory_label(total_ram);
            let ram_sub = if total_ram.is_some() {
                "This computer"
            } else {
                "No device has shared its memory yet"
            };
            let _ = row_ui(
                ui,
                fonts,
                "Shared memory",
                Some(ram_sub),
                Some(Icon::Memory),
                Trailing::Text(&ram_text),
                false,
                false,
                false,
            );
            if row_ui(
                ui,
                fonts,
                "Pair a device",
                Some("Show your code, or scan one from another device"),
                Some(Icon::Plus),
                Trailing::None,
                true,
                false,
                true,
            )
            .clicked
            {
                pair_again = true;
            }
            padded_paragraph(ui, fonts, MESH_NOTE, TEXT_MUTED, 4.0);

            ui.add_space(10.0);
            if outlined_button(ui, fonts, "Discover nearby devices", Some(Icon::Radar), false) {
                self.notice(
                    "Discover nearby devices",
                    format!("Nearby discovery listens on this network for other Nexus devices. {MESH_NOTE}"),
                );
            }
            ui.add_space(8.0);
            padded_paragraph(ui, fonts, &discovery_status, TEXT_MUTED, 4.0);
            ui.add_space(20.0);
            padded_paragraph(
                ui,
                fonts,
                "Nothing about these devices is uploaded anywhere. Access between them stops the moment they are out of range.",
                TEXT_MUTED,
                4.0,
            );
            ui.add_space(12.0);
        });

        if let Some(value) = toggle_pairing {
            self.settings.pairing_enabled = value;
            self.save_state_toggle("pairingEnabled", value);
        }
        if let Some(value) = toggle_share {
            self.settings.file_share = value;
            self.save_state_toggle("fileShare", value);
        }
        if let Some((id, name)) = forget {
            self.modal = Some(Modal::ConfirmUnpair { id, name });
        }
        if pair_again {
            self.notice(
                "Pair a device",
                format!("Pairing shows a code on this device or scans one from another device. {MESH_NOTE}"),
            );
        }
        if let Some(index) = action_clicked {
            let label = ["Send file", "Check connection", "Remote control"]
                .get(index)
                .copied()
                .unwrap_or("This action");
            self.notice(
                label,
                format!("{label} talks to the paired device over the mesh. {MESH_NOTE}"),
            );
        }
    }

    // -----------------------------------------------------------------------
    // Settings
    // -----------------------------------------------------------------------

    fn settings_ui(
        &mut self,
        ui: &mut egui::Ui,
        fonts: &Fonts,
        models: &[String],
        selected_model: &mut Option<String>,
        models_loaded: bool,
        list_error: Option<&str>,
    ) {
        let _ = tab_header(ui, fonts, "Settings", None, None, "settings-header");
        let mut clicked_row: Option<&'static str> = None;
        let mut theme_open = false;
        let mut toggle_iroh: Option<bool> = None;
        let mut toggle_clip: Option<bool> = None;
        let mut toggle_advanced: Option<bool> = None;
        let mut toggle_chat_sync: Option<bool> = None;
        let mut gallery_open = false;
        let iroh = self.settings.iroh_reach;
        let clip = self.settings.clipboard_sync;
        let advanced = self.advanced;
        let chat_sync = self.settings.chat_sync_enabled;
        let split_on = self.settings.split_lab_enabled;
        let discovery_status = self.discovery_status.clone();

        tab_body(ui, "nexus-settings-scroll", |ui| {
            section_label(ui, fonts, "Theme", true);
            if theme_row(ui, fonts, "Dusk", "built-in") {
                theme_open = true;
            }
            if row_ui(
                ui,
                fonts,
                "Customization",
                Some("App icon — and what else you can change"),
                Some(Icon::Widgets),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Customization");
            }

            section_label(ui, fonts, "Network", false);
            if row_ui(
                ui,
                fonts,
                "Reach this device from anywhere (iroh)",
                Some(if iroh {
                    "On. Encrypted, direct on your local network. Relays and hosted discovery are off."
                } else {
                    "Off. Paired devices can reach this one only on your local network."
                }),
                Some(Icon::Public),
                Trailing::Switch(iroh),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_iroh = Some(!iroh);
            }

            section_label(ui, fonts, "Privacy", false);
            if row_ui(
                ui,
                fonts,
                "Privacy",
                Some("Voice, memory, and what stays on this device"),
                Some(Icon::Shield),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Privacy");
            }

            section_label(ui, fonts, "Clipboard", false);
            if row_ui(
                ui,
                fonts,
                "Clipboard sync",
                Some("Send what you copy to paired devices — off until you turn it on"),
                Some(Icon::Sync),
                Trailing::Switch(clip),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_clip = Some(!clip);
            }
            if row_ui(
                ui,
                fonts,
                "Send this clipboard",
                Some("Copy text first, then send it to your paired devices"),
                Some(Icon::Send),
                Trailing::None,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Send this clipboard");
            }

            section_label(ui, fonts, "Advanced", false);
            if row_ui(
                ui,
                fonts,
                "File manager",
                Some(if advanced {
                    "On — Files is in the sidebar"
                } else {
                    "Off — send files from the chat instead"
                }),
                Some(Icon::Folder),
                Trailing::Switch(advanced),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_advanced = Some(!advanced);
            }

            section_label(ui, fonts, "Connections", false);
            if row_ui(
                ui,
                fonts,
                "Connections",
                Some("What Nexus can do, and what it did lately"),
                Some(Icon::Hub),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Connections");
            }

            section_label(ui, fonts, "Devices", false);
            padded_paragraph(ui, fonts, &discovery_status, TEXT_MUTED, 4.0);
            ui.add_space(4.0);
            if row_ui(
                ui,
                fonts,
                "Peer requests",
                Some("What a paired device may ask this one to do"),
                Some(Icon::Bell),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Peer requests");
            }
            if row_ui(
                ui,
                fonts,
                "Permissions",
                Some("What each paired device is allowed to do here"),
                Some(Icon::Lock),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Permissions");
            }

            section_label(ui, fonts, "Chat sync", false);
            if row_ui(
                ui,
                fonts,
                "Chat sync",
                Some(if chat_sync {
                    "Normal chats appear on your paired devices that allow chats."
                } else {
                    "Off — every chat stays on this device."
                }),
                Some(Icon::Chat),
                Trailing::Switch(chat_sync),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_chat_sync = Some(!chat_sync);
            }
            padded_paragraph(
                ui,
                fonts,
                "Messages, answers, titles, pins and deletes sync. Photos and files stay on the device that has them. Incognito chats and chats set to “Keep this chat on this device only” never sync. Allow each device in Permissions.",
                TEXT_MUTED,
                4.0,
            );

            section_label(ui, fonts, "Automations", false);
            if row_ui(
                ui,
                fonts,
                "Automations",
                Some("Give one a job and the hours to do it in"),
                Some(Icon::Robot),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Automations");
            }
            if row_ui(
                ui,
                fonts,
                "Server Agent (Advanced)",
                Some("Set up software on a Linux server over SSH"),
                Some(Icon::Dns),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Server Agent (Advanced)");
            }

            section_label(ui, fonts, "This PC", false);
            if row_ui(
                ui,
                fonts,
                "Pair Phone",
                Some("Show a code your phone scans — no address to type"),
                Some(Icon::Phone),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Pair Phone");
            }

            section_label(ui, fonts, "AI", false);
            if !models_loaded {
                padded_paragraph(ui, fonts, "Checking this device’s model…", TEXT_MUTED, 8.0);
            } else {
                let status = if let Some(error) = list_error {
                    if models.is_empty() {
                        format!("Ollama is not answering ({error})")
                    } else {
                        format!("Ollama on this PC · {} installed", models.len())
                    }
                } else if models.is_empty() {
                    "No model installed on Ollama".to_string()
                } else {
                    format!(
                        "Ollama on this PC · {} {}",
                        models.len(),
                        if models.len() == 1 { "model" } else { "models" }
                    )
                };
                ai_status_row(ui, fonts, &status);
                let current = selected_model.as_deref().unwrap_or("None");
                let _ = row_ui(
                    ui,
                    fonts,
                    "Current chat model",
                    None,
                    Some(Icon::Chat),
                    Trailing::Text(current),
                    false,
                    false,
                    false,
                );
                ui.add_space(8.0);
                if filled_button(ui, fonts, "Model gallery", Some(Icon::Widgets), 52.0, true) {
                    gallery_open = true;
                }
            }

            section_label(ui, fonts, "Model split lab", false);
            if row_ui(
                ui,
                fonts,
                "Model split lab",
                Some(if split_on {
                    "On — opt-in test of split AI across your devices"
                } else {
                    "Off — opt-in test; normal chat stays on Phase A"
                }),
                Some(Icon::Science),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Model split lab");
            }

            // System prompt field.
            ui.add_space(6.0);
            system_prompt_block(ui, fonts, &mut self.prompt, &mut self.toast);
            ui.add_space(8.0);

            section_label(ui, fonts, "About", false);
            if row_ui(
                ui,
                fonts,
                "Check for Updates",
                Some("Download the newest version from GitHub"),
                Some(Icon::Upload),
                Trailing::None,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Check for Updates");
            }
            let version_sub =
                format!("Nexus {NEXUS_VERSION} — on-device answers, no account, no cloud");
            let _ = row_ui(
                ui,
                fonts,
                "Version",
                Some(&version_sub),
                Some(Icon::Info),
                Trailing::Meta(NEXUS_VERSION),
                false,
                false,
                false,
            );
            ui.add_space(12.0);
        });

        if theme_open {
            self.modal = Some(Modal::Theme);
        }
        if let Some(value) = toggle_iroh {
            self.settings.iroh_reach = value;
            self.save_state_toggle("irohReach", value);
        }
        if let Some(value) = toggle_clip {
            self.settings.clipboard_sync = value;
            self.save_state_toggle("clipboardSync", value);
        }
        if let Some(value) = toggle_chat_sync {
            self.settings.chat_sync_enabled = value;
            self.save_state_toggle("chatSyncEnabled", value);
        }
        if let Some(value) = toggle_advanced {
            self.advanced = value;
            if let Err(error) = nexus::write_pref_bool("nexus.advancedMode", value) {
                self.notice(
                    "Setting not saved",
                    format!("Nexus could not write shared_preferences.json ({error})."),
                );
            }
            if !value && self.tab == Tab::Files {
                self.tab = Tab::Home;
            }
        }
        if gallery_open {
            self.modal = Some(Modal::Gallery);
        }
        if let Some(row) = clicked_row {
            match row {
                "Model split lab" => self.tab = Tab::SplitLab,
                "Send this clipboard" => self.notice(
                    "Send this clipboard",
                    format!("Clipboard sending goes to paired devices over the mesh. {MESH_NOTE}"),
                ),
                "Check for Updates" => self.notice(
                    "Check for Updates",
                    format!("This Rust build does not download updates. The Flutter app checks GitHub for the newest release.\n\nInstalled version: Nexus {NEXUS_VERSION}"),
                ),
                "Pair Phone" => self.notice(
                    "Pair Phone",
                    format!("Pairing a phone shows a code on this PC for the phone to scan. {MESH_NOTE}"),
                ),
                other => self.notice(other, format!("The {other} page is not in this Rust build yet.")),
            }
        }
    }

    // -----------------------------------------------------------------------
    // Model split lab
    // -----------------------------------------------------------------------

    fn split_lab_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) {
        let back = back_header(ui, fonts, "Model split lab", "View-split-back");
        if back {
            self.tab = Tab::Settings;
        }
        let enabled = self.settings.split_lab_enabled;
        let peers = self.mesh_peers.clone();
        let selected = self.split_peer.clone();
        let mut toggle: Option<bool> = None;
        let mut select_peer: Option<String> = None;
        let mut run_clicked = false;

        tab_body(ui, "nexus-split-scroll", |ui| {
            ui.add_space(8.0);
            if row_ui(
                ui,
                fonts,
                "Enable Model split lab",
                Some(if enabled {
                    "On. Lab only — the fast path and Phase A are untouched."
                } else {
                    "Off. The lab is an opt-in test and normal chat never uses it."
                }),
                Some(Icon::Science),
                Trailing::Switch(enabled),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle = Some(!enabled);
            }
            padded_paragraph(
                ui,
                fonts,
                "Direct iroh link: unavailable in this build. The lab needs the shared iroh endpoint with relays and hosted discovery off.",
                TEXT_MUTED,
                8.0,
            );

            section_label(ui, fonts, "Paired device (PC stage)", false);
            if peers.is_empty() {
                padded_paragraph(ui, fonts, "No paired devices yet. Pair the PC first.", TEXT_MUTED, 8.0);
            } else {
                for peer in &peers {
                    let is_selected = selected.as_deref() == Some(peer.id.as_str());
                    let subtitle = format!(
                        "{} · {}{}",
                        platform_word(&peer.platform),
                        if peer.address.is_empty() { "Address not shared" } else { &peer.address },
                        if peer.port > 0 { format!(":{}", peer.port) } else { String::new() }
                    );
                    if row_ui(
                        ui,
                        fonts,
                        &peer.name,
                        Some(&subtitle),
                        Some(if peer.platform == "android" || peer.platform == "ios" {
                            Icon::Phone
                        } else {
                            Icon::Dns
                        }),
                        if is_selected { Trailing::Text("Selected") } else { Trailing::None },
                        is_selected,
                        false,
                        true,
                    )
                    .clicked
                    {
                        select_peer = Some(peer.id.clone());
                    }
                }
            }
            ui.add_space(12.0);
            let can_run = enabled && selected.is_some();
            if filled_button(ui, fonts, "Run reference split", Some(Icon::Play), 44.0, can_run) {
                run_clicked = true;
            }
            if !can_run {
                padded_paragraph(ui, fonts, SPLIT_NOTE, TEXT_MUTED, 8.0);
            }

            section_label(ui, fonts, "Local measurements", false);
            padded_paragraph(
                ui,
                fonts,
                "No local measurements yet — the reference split has not run on this PC.",
                TEXT_MUTED,
                4.0,
            );

            section_label(ui, fonts, "Gate before real chat", false);
            padded_paragraph(
                ui,
                fonts,
                "No gate result yet. Phase A stays the only chat path.",
                TEXT_MUTED,
                4.0,
            );

            section_label(ui, fonts, "Llama 3.2 1B split", false);
            padded_paragraph(
                ui,
                fonts,
                "Phone: embedding + layers 0–7 · PC: layers 8–15, output + sampling.",
                TEXT_MUTED,
                4.0,
            );
            ui.add_space(8.0);
            let _ = outlined_button(ui, fonts, "Download Llama 3.2 1B", Some(Icon::Upload), false);
            padded_paragraph(ui, fonts, SPLIT_NOTE, TEXT_MUTED, 8.0);
            ui.add_space(12.0);
        });

        if let Some(value) = toggle {
            self.settings.split_lab_enabled = value;
            self.save_state_toggle("splitLabEnabled", value);
        }
        if let Some(peer) = select_peer {
            self.split_peer = Some(peer);
        }
        if run_clicked {
            self.notice("Run reference split", SPLIT_NOTE);
        }
    }

    // -----------------------------------------------------------------------
    // Modals and toast
    // -----------------------------------------------------------------------

    fn show_modal(
        &mut self,
        ctx: &egui::Context,
        fonts: &Fonts,
        models: &[String],
        selected_model: &mut Option<String>,
        models_loaded: bool,
        list_error: Option<&str>,
    ) {
        let Some(modal) = self.modal.take() else {
            return;
        };
        let mut replaced = false;
        let mut closed = false;
        let frame = egui::Frame::new()
            .fill(SURFACE)
            .corner_radius(CornerRadius::same(20))
            .stroke(Stroke::new(1.0, HAIRLINE))
            .inner_margin(Margin::symmetric(22, 18));
        let modal_response = egui::Modal::new(egui::Id::new("nexus-modal"))
            .frame(frame)
            .backdrop_color(Color32::from_black_alpha(120))
            .show(ctx, |ui| {
                ui.set_width(400.0);
                match &modal {
                    Modal::Notice { title, body } => {
                        ui.label(
                            egui::RichText::new(title)
                                .font(font(fonts, true, 18.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(8.0);
                        for part in body.split("\n\n") {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(part)
                                        .font(font(fonts, false, 13.0))
                                        .color(TEXT_MUTED),
                                )
                                .wrap(),
                            );
                            ui.add_space(8.0);
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "OK", false, None) {
                            closed = true;
                        }
                    }
                    Modal::ConfirmUnpair { id, name } => {
                        ui.label(
                            egui::RichText::new("Unpair this device?")
                                .font(font(fonts, true, 18.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(8.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(format!(
                                    "{name} will have to pair with this device again before it can send or receive anything."
                                ))
                                .font(font(fonts, false, 13.0))
                                .color(TEXT_MUTED),
                            )
                            .wrap(),
                        );
                        ui.add_space(16.0);
                        if modal_buttons(ui, fonts, "Unpair", true, Some("Cancel")) {
                            match nexus::unpair_device(id) {
                                Ok(()) => {
                                    self.reload_devices();
                                    self.toast(format!("Forgot {name}."));
                                }
                                Err(error) => {
                                    self.modal = Some(Modal::Notice {
                                        title: "Could not unpair".to_string(),
                                        body: format!("Nexus could not update its pairing records ({error})."),
                                    });
                                    replaced = true;
                                    closed = true;
                                }
                            }
                            closed = true;
                        }
                    }
                    Modal::FileActions { path, name } => {
                        ui.label(
                            egui::RichText::new(name.as_str())
                                .font(font(fonts, true, 17.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new("File actions")
                                .font(font(fonts, false, 12.5))
                                .color(TEXT_MUTED),
                        );
                        ui.add_space(12.0);
                        if modal_action_row(ui, fonts, "Open", Icon::Upload, TEXT_STRONG) {
                            open_local_file(path, self);
                            closed = true;
                        }
                        if modal_action_row(ui, fonts, "Delete", Icon::LinkOff, DANGER) {
                            self.modal = Some(Modal::ConfirmDelete {
                                path: path.clone(),
                                name: name.clone(),
                            });
                            replaced = true;
                            closed = true;
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) {
                            closed = true;
                        }
                    }
                    Modal::ConfirmDelete { path, name } => {
                        ui.label(
                            egui::RichText::new(format!("Delete {name}?"))
                                .font(font(fonts, true, 18.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(8.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(
                                    "This removes the file from this device. It is not sent anywhere, and it cannot be recovered.",
                                )
                                .font(font(fonts, false, 13.0))
                                .color(TEXT_MUTED),
                            )
                            .wrap(),
                        );
                        ui.add_space(16.0);
                        if modal_buttons(ui, fonts, "Delete", true, Some("Cancel")) {
                            match fs::remove_file(path) {
                                Ok(()) => {
                                    self.reload_files();
                                    self.toast(format!("Deleted {name}."));
                                }
                                Err(error) => {
                                    self.modal = Some(Modal::Notice {
                                        title: "Could not delete".to_string(),
                                        body: format!("Nexus could not delete this file ({error})."),
                                    });
                                    replaced = true;
                                }
                            }
                            closed = true;
                        }
                    }
                    Modal::Theme => {
                        ui.label(
                            egui::RichText::new("Theme")
                                .font(font(fonts, true, 18.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new("Choose theme")
                                .font(font(fonts, false, 12.5))
                                .color(TEXT_MUTED),
                        );
                        ui.add_space(10.0);
                        for (index, theme) in BUILT_IN_THEMES.iter().enumerate() {
                            if theme_picker_row(ui, fonts, theme, index == 0) {
                                if index == 0 {
                                    closed = true;
                                } else {
                                    self.modal = Some(Modal::Notice {
                                        title: "Theme".to_string(),
                                        body: "Only the Dusk theme is built into this Rust build. The theme was not changed.".to_string(),
                                    });
                                    replaced = true;
                                    closed = true;
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) {
                            closed = true;
                        }
                    }
                    Modal::Gallery => {
                        ui.label(
                            egui::RichText::new("Model gallery")
                                .font(font(fonts, true, 18.0))
                                .color(TEXT_STRONG),
                        );
                        ui.add_space(4.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(GALLERY_NOTE)
                                    .font(font(fonts, false, 12.0))
                                    .color(TEXT_MUTED),
                            )
                            .wrap(),
                        );
                        ui.add_space(10.0);
                        if !models_loaded {
                            ui.label(
                                egui::RichText::new("Checking…")
                                    .font(font(fonts, false, 13.0))
                                    .color(TEXT_MUTED),
                            );
                        } else if models.is_empty() {
                            let message = list_error.unwrap_or("No models from Ollama on this PC.");
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(message)
                                        .font(font(fonts, false, 13.0))
                                        .color(TEXT_MUTED),
                                )
                                .wrap(),
                            );
                        } else {
                            for model in models {
                                let is_current = selected_model.as_deref() == Some(model.as_str());
                                if gallery_model_row(ui, fonts, model, is_current) {
                                    *selected_model = Some(model.clone());
                                    closed = true;
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) {
                            closed = true;
                        }
                    }
                }
            });
        if modal_response.should_close() {
            self.modal = None;
        } else if replaced {
            // A new modal was set inside the closure; keep it.
        } else if closed {
            self.modal = None;
        } else {
            self.modal = Some(modal);
        }
    }

    fn show_toast(&mut self, ctx: &egui::Context, fonts: &Fonts) {
        let Some((text, at)) = &self.toast else {
            return;
        };
        if at.elapsed() > Duration::from_millis(2600) {
            self.toast = None;
            return;
        }
        ctx.request_repaint_after(Duration::from_millis(200));
        let galley = ctx.fonts_mut(|f| f.layout_no_wrap(text.clone(), font(fonts, false, 13.0), TEXT_STRONG));
        let width = galley.size().x + 32.0;
        egui::Area::new(egui::Id::new("nexus-toast"))
            .order(egui::Order::Foreground)
            .anchor(Align2::CENTER_BOTTOM, [0.0, -22.0])
            .interactable(false)
            .show(ctx, |ui| {
                let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 38.0), Sense::hover());
                ui.painter().rect_filled(rect, CornerRadius::same(19), RAISED);
                ui.painter().rect_stroke(
                    rect,
                    CornerRadius::same(19),
                    Stroke::new(1.0, HAIRLINE),
                    egui::StrokeKind::Inside,
                );
                ui.painter().galley(
                    Pos2::new(rect.center().x - galley.size().x / 2.0, rect.center().y - galley.size().y / 2.0),
                    galley.clone(),
                    TEXT_STRONG,
                );
            });
    }
}

// ---------------------------------------------------------------------------
// Painting helpers
// ---------------------------------------------------------------------------

fn tab_header(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    title: &str,
    subtitle: Option<&str>,
    trailing: Option<Icon>,
    salt: &str,
) -> bool {
    let width = ui.available_width();
    let height = if subtitle.is_some() { 76.0 } else { 64.0 };
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), Sense::hover());
    let painter = ui.painter().clone();
    painter.text(
        Pos2::new(rect.left() + 20.0, rect.top() + 18.0),
        Align2::LEFT_TOP,
        title,
        font(fonts, true, 22.0),
        TEXT_STRONG,
    );
    if let Some(sub) = subtitle {
        painter.text(
            Pos2::new(rect.left() + 20.0, rect.top() + 49.0),
            Align2::LEFT_TOP,
            sub,
            font(fonts, false, 12.5),
            TEXT_MUTED,
        );
    }
    let mut clicked = false;
    if let Some(icon) = trailing {
        let button = Rect::from_min_size(
            Pos2::new(rect.right() - 20.0 - 40.0, rect.top() + 8.0),
            egui::vec2(40.0, 40.0),
        );
        let response = ui.interact(button, ui.id().with(salt), Sense::click());
        if response.hovered() {
            painter.circle_filled(button.center(), 20.0, RAISED.gamma_multiply(0.6));
        }
        draw_icon(
            &painter,
            Rect::from_center_size(button.center(), egui::vec2(20.0, 20.0)),
            icon,
            ACCENT,
        );
        clicked = response.clicked();
    }
    clicked
}

fn back_header(ui: &mut egui::Ui, fonts: &Fonts, title: &str, salt: &str) -> bool {
    let width = ui.available_width();
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 64.0), Sense::hover());
    let painter = ui.painter().clone();
    let button = Rect::from_min_size(Pos2::new(rect.left() + 12.0, rect.top() + 12.0), egui::vec2(40.0, 40.0));
    let response = ui.interact(button, ui.id().with(salt), Sense::click());
    if response.hovered() {
        painter.circle_filled(button.center(), 20.0, RAISED.gamma_multiply(0.6));
    }
    draw_icon(
        &painter,
        Rect::from_center_size(button.center(), egui::vec2(20.0, 20.0)),
        Icon::ArrowBack,
        TEXT_MUTED,
    );
    painter.text(
        Pos2::new(rect.left() + 60.0, rect.top() + 18.0),
        Align2::LEFT_TOP,
        title,
        font(fonts, true, 22.0),
        TEXT_STRONG,
    );
    response.clicked()
}

fn tab_body(ui: &mut egui::Ui, salt: &str, add_contents: impl FnOnce(&mut egui::Ui)) {
    egui::ScrollArea::vertical()
        .id_salt(salt)
        .auto_shrink([false, false])
        .show(ui, |ui| {
            let available = ui.available_width();
            let width = available.min(CONTENT_WIDTH);
            let gap = ((available - width) / 2.0).max(0.0);
            let inner = (width - 2.0 * TAB_GUTTER).max(120.0);
            ui.with_layout(Layout::left_to_right(egui::Align::Min), |ui| {
                ui.add_space(gap + TAB_GUTTER);
                ui.allocate_ui_with_layout(
                    egui::vec2(inner, 0.0),
                    Layout::top_down(egui::Align::Min),
                    |ui| {
                        ui.set_width(inner);
                        add_contents(ui);
                    },
                );
            });
        });
}

fn section_label(ui: &mut egui::Ui, fonts: &Fonts, text: &str, first: bool) {
    if !first {
        ui.add_space(18.0);
    }
    let width = ui.available_width().max(10.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 22.0), Sense::hover());
    ui.painter().text(
        Pos2::new(rect.left() + 4.0, rect.center().y),
        Align2::LEFT_CENTER,
        text.to_uppercase(),
        font(fonts, true, 11.5),
        TEXT_MUTED,
    );
    ui.add_space(2.0);
}

fn padded_paragraph(ui: &mut egui::Ui, fonts: &Fonts, text: &str, color: Color32, horizontal: f32) {
    let width = (ui.available_width() - 2.0 * horizontal).max(40.0);
    let galley = ui
        .painter()
        .layout(text.to_string(), font(fonts, false, 12.5), color, width);
    let height = galley.size().y;
    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), height), Sense::hover());
    ui.painter()
        .galley(Pos2::new(rect.left() + horizontal, rect.top()), galley, color);
}

fn paint_switch(painter: &egui::Painter, rect: Rect, on: bool) {
    let track = Rect::from_center_size(rect.center(), egui::vec2(42.0, 24.0));
    painter.rect_filled(
        track,
        CornerRadius::same(12),
        if on { ACCENT } else { HAIRLINE },
    );
    let knob_x = if on { track.right() - 12.0 } else { track.left() + 12.0 };
    painter.circle_filled(
        Pos2::new(knob_x, track.center().y),
        9.0,
        if on { ON_ACCENT } else { TEXT_MUTED },
    );
}

fn paint_status_dot(painter: &egui::Painter, center: Pos2, online: bool) {
    painter.circle_filled(center, 4.0, if online { ONLINE } else { OFFLINE });
}

fn paint_tile(painter: &egui::Painter, rect: Rect, icon: Icon, size: f32) {
    painter.rect_filled(rect, CornerRadius::same(12), RAISED);
    draw_icon(
        painter,
        Rect::from_center_size(rect.center(), egui::vec2(size, size)),
        icon,
        TEXT_MUTED,
    );
}

fn fit_text(painter: &egui::Painter, fonts: &Fonts, text: &str, size: f32, max_width: f32) -> String {
    let font_id = font(fonts, true, size);
    if painter.layout_no_wrap(text.to_string(), font_id.clone(), TEXT_STRONG).size().x <= max_width {
        return text.to_string();
    }
    let chars: Vec<char> = text.chars().collect();
    let mut keep = chars.len().saturating_sub(1);
    while keep > 1 {
        let candidate: String = format!("{}…", chars[..keep].iter().collect::<String>());
        if painter.layout_no_wrap(candidate, font_id.clone(), TEXT_STRONG).size().x <= max_width {
            return format!("{}…", chars[..keep].iter().collect::<String>());
        }
        keep -= 1;
    }
    "…".to_string()
}

fn truncate_chars(text: &str, max: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= max {
        text.to_string()
    } else {
        format!("{}…", chars[..max.saturating_sub(1)].iter().collect::<String>())
    }
}

struct RowOut {
    clicked: bool,
}

fn row_ui(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    title: &str,
    subtitle: Option<&str>,
    leading: Option<Icon>,
    trailing: Trailing,
    accent: bool,
    danger: bool,
    enabled: bool,
) -> RowOut {
    let width = ui.available_width().max(40.0);
    let painter = ui.painter().clone();
    let title_color = if danger {
        DANGER
    } else if accent {
        if enabled { ACCENT } else { TEXT_MUTED }
    } else if enabled {
        TEXT_STRONG
    } else {
        TEXT_MUTED
    };
    let meta_color = TEXT_MUTED;
    let right_pad = 4.0;
    let left_pad = 4.0;
    let tile_span = if leading.is_some() { 40.0 + 12.0 } else { 0.0 };
    let trailing_reserve = match &trailing {
        Trailing::None => 0.0,
        Trailing::Chevron => 28.0,
        Trailing::Switch(_) => 54.0,
        Trailing::Text(text) => {
            painter
                .layout_no_wrap((*text).to_string(), font(fonts, true, 14.0), TEXT_STRONG)
                .size()
                .x
                + 12.0
        }
        Trailing::Meta(text) => {
            painter
                .layout_no_wrap((*text).to_string(), font(fonts, false, 12.5), TEXT_MUTED)
                .size()
                .x
                + 12.0
        }
    };
    let text_width = (width - left_pad - right_pad - tile_span - trailing_reserve - 6.0).max(40.0);
    let title_galley =
        painter.layout(title.to_string(), font(fonts, true, 15.0), title_color, text_width);
    let title_height = title_galley.size().y;
    let subtitle_galley = subtitle.map(|text| {
        painter.layout(
            text.to_string(),
            font(fonts, false, 12.5),
            if enabled { meta_color } else { meta_color.gamma_multiply(0.7) },
            text_width,
        )
    });
    let sub_height = subtitle_galley
        .as_ref()
        .map(|g| g.size().y + 3.0)
        .unwrap_or(0.0);
    let text_height = title_height + sub_height;
    let height = (text_height + 24.0).max(if leading.is_some() { 64.0 } else { 44.0 });
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    if enabled && response.hovered() {
        painter.rect_filled(
            rect.shrink2(egui::vec2(0.0, 1.0)),
            CornerRadius::same(12),
            RAISED.gamma_multiply(0.35),
        );
    }
    let content_left = rect.left() + left_pad;
    let text_x = if let Some(icon) = leading {
        let tile = Rect::from_min_size(
            Pos2::new(content_left, rect.center().y - 20.0),
            egui::vec2(40.0, 40.0),
        );
        paint_tile(&painter, tile, icon, 20.0);
        content_left + 52.0
    } else {
        content_left
    };
    let text_top = rect.center().y - text_height / 2.0;
    painter.galley(Pos2::new(text_x, text_top), title_galley, title_color);
    if let Some(galley) = subtitle_galley {
        painter.galley(
            Pos2::new(text_x, text_top + title_height + 3.0),
            galley,
            meta_color,
        );
    }
    let right = rect.right() - right_pad;
    match trailing {
        Trailing::None => {}
        Trailing::Chevron => {
            let icon_rect = Rect::from_center_size(
                Pos2::new(right - 10.0, rect.center().y),
                egui::vec2(20.0, 20.0),
            );
            draw_icon(&painter, icon_rect, Icon::ChevronRight, TEXT_MUTED);
        }
        Trailing::Switch(on) => {
            let switch_rect = Rect::from_center_size(
                Pos2::new(right - 21.0, rect.center().y),
                egui::vec2(42.0, 24.0),
            );
            paint_switch(&painter, switch_rect, on);
        }
        Trailing::Text(text) => {
            let galley = painter.layout_no_wrap(
                text.to_string(),
                font(fonts, true, 14.0),
                if enabled { TEXT_STRONG } else { TEXT_MUTED },
            );
            let w = galley.size().x;
            painter.galley(
                Pos2::new(right - 8.0 - w, rect.center().y - galley.size().y / 2.0),
                galley,
                TEXT_STRONG,
            );
        }
        Trailing::Meta(text) => {
            let galley = painter.layout_no_wrap(
                text.to_string(),
                font(fonts, false, 12.5),
                TEXT_MUTED,
            );
            let w = galley.size().x;
            painter.galley(
                Pos2::new(right - 8.0 - w, rect.center().y - galley.size().y / 2.0),
                galley,
                TEXT_MUTED,
            );
        }
    }
    RowOut {
        clicked: response.clicked() && enabled,
    }
}

fn filled_button(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    label: &str,
    icon: Option<Icon>,
    height: f32,
    enabled: bool,
) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let fill = if !enabled {
        RAISED
    } else if response.hovered() {
        ACCENT.gamma_multiply(0.9)
    } else {
        ACCENT
    };
    let painter = ui.painter().clone();
    painter.rect_filled(rect, CornerRadius::same((height / 2.0) as u8), fill);
    let ink = if enabled { ON_ACCENT } else { TEXT_MUTED.gamma_multiply(0.55) };
    let size = if height > 48.0 { 17.0 } else { 14.5 };
    let text_galley = painter.layout_no_wrap(label.to_string(), font(fonts, true, size), ink);
    let text_w = text_galley.size().x;
    let icon_w = if icon.is_some() { 20.0 + 8.0 } else { 0.0 };
    let total = text_w + icon_w;
    let start_x = rect.center().x - total / 2.0;
    if let Some(icon) = icon {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(start_x + 10.0, rect.center().y), egui::vec2(20.0, 20.0)),
            icon,
            ink,
        );
    }
    painter.galley(
        Pos2::new(start_x + icon_w, rect.center().y - text_galley.size().y / 2.0),
        text_galley,
        ink,
    );
    response.clicked() && enabled
}

fn outlined_button(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    label: &str,
    icon: Option<Icon>,
    enabled: bool,
) -> bool {
    let width = ui.available_width().max(40.0);
    let height = 44.0;
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let painter = ui.painter().clone();
    if enabled && response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(22), RAISED.gamma_multiply(0.45));
    }
    painter.rect_stroke(
        rect,
        CornerRadius::same(22),
        Stroke::new(1.0, if enabled { HAIRLINE } else { HAIRLINE.gamma_multiply(0.6) }),
        egui::StrokeKind::Inside,
    );
    let ink = if enabled { TEXT_STRONG } else { TEXT_MUTED.gamma_multiply(0.55) };
    let text_galley = painter.layout_no_wrap(label.to_string(), font(fonts, true, 14.5), ink);
    let text_w = text_galley.size().x;
    let total = text_w + if icon.is_some() { 28.0 } else { 0.0 };
    let start_x = rect.center().x - total / 2.0;
    if let Some(icon) = icon {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(start_x + 10.0, rect.center().y), egui::vec2(20.0, 20.0)),
            icon,
            ink,
        );
    }
    painter.galley(
        Pos2::new(start_x + if icon.is_some() { 28.0 } else { 0.0 }, rect.center().y - text_galley.size().y / 2.0),
        text_galley,
        ink,
    );
    response.clicked() && enabled
}

// ---------------------------------------------------------------------------
// Files widgets
// ---------------------------------------------------------------------------

fn files_device_row(ui: &mut egui::Ui, fonts: &Fonts, device: &Device, online: bool) -> bool {
    let width = ui.available_width().max(40.0);
    let painter = ui.painter().clone();
    let icon = if device.is_this_device {
        Icon::Phone
    } else if device.name.to_lowercase().contains("mac") {
        Icon::Dns
    } else {
        Icon::Dns
    };
    let mut parts = vec![if device.is_this_device {
        "This device".to_string()
    } else if device.detail.is_empty() {
        "Paired device".to_string()
    } else {
        device.detail.clone()
    }];
    if let Some(ram) = device.ram_bytes {
        parts.push(format!("{} RAM", nexus::memory_label(Some(ram))));
    }
    let status_word = if device.is_this_device {
        "This phone"
    } else if online {
        "Online"
    } else {
        "Offline"
    };
    let status_galley = painter.layout_no_wrap(status_word.to_string(), font(fonts, false, 12.5), TEXT_MUTED);
    let status_w = status_galley.size().x + 6.0 + 8.0;
    let text_x = 4.0 + 52.0;
    let text_w = (width - text_x - status_w - 12.0).max(40.0);
    let name_galley = painter.layout(
        truncate_chars(&device.name, 48),
        font(fonts, true, 15.0),
        TEXT_STRONG,
        text_w,
    );
    let meta_galley = painter.layout(
        parts.join(" · "),
        font(fonts, false, 12.5),
        TEXT_MUTED,
        text_w,
    );
    let total_h = name_galley.size().y + 3.0 + meta_galley.size().y;
    let height = (total_h + 16.0).max(56.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let painter = ui.painter().clone();
    let tile = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_tile(&painter, tile, icon, 20.0);
    let top = rect.center().y - total_h / 2.0;
    let name_h = name_galley.size().y;
    painter.galley(Pos2::new(rect.left() + text_x, top), name_galley, TEXT_STRONG);
    painter.galley(
        Pos2::new(rect.left() + text_x, top + name_h + 3.0),
        meta_galley,
        TEXT_MUTED,
    );
    let dot_center = Pos2::new(rect.right() - 4.0 - status_galley.size().x - 6.0 - 4.0, top + 9.0);
    paint_status_dot(&painter, dot_center, device.is_this_device || online);
    painter.galley(
        Pos2::new(rect.right() - 4.0 - status_galley.size().x, top + 9.0 - status_galley.size().y / 2.0),
        status_galley,
        TEXT_MUTED,
    );
    response.clicked() && !device.is_this_device
}

fn files_sort_header(ui: &mut egui::Ui, fonts: &Fonts, newest_first: bool) -> bool {
    if ui.ctx().input(|i| i.time) < 0.0 {
        return false;
    }
    let width = ui.available_width().max(40.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 40.0), Sense::hover());
    let painter = ui.painter().clone();
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.center().y),
        Align2::LEFT_CENTER,
        "LOCAL FILES",
        font(fonts, true, 11.5),
        TEXT_MUTED,
    );
    let label = if newest_first { "Sort with AI" } else { "Newest first" };
    let label_galley = painter.layout_no_wrap(label.to_string(), font(fonts, true, 12.0), ACCENT);
    let label_w = label_galley.size().x;
    let button_w = label_w + 15.0 + 6.0 + 16.0;
    let button = Rect::from_min_size(
        Pos2::new(rect.right() - button_w - 2.0, rect.center().y - 15.0),
        egui::vec2(button_w, 30.0),
    );
    let response = ui
        .interact(button, ui.id().with("files-sort-ai"), Sense::click())
        .on_hover_text("Groups by file type on this Rust build.");
    if response.hovered() {
        painter.rect_filled(button, CornerRadius::same(10), ACCENT.gamma_multiply(0.10));
    }
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(button.left() + 8.0 + 7.5, button.center().y), egui::vec2(15.0, 15.0)),
        Icon::Science,
        ACCENT,
    );
    painter.galley(
        Pos2::new(button.left() + 8.0 + 15.0 + 6.0, button.center().y - label_galley.size().y / 2.0),
        label_galley,
        ACCENT,
    );
    response.clicked()
}

fn folder_header(ui: &mut egui::Ui, fonts: &Fonts, label: &str, trailing: Option<&str>) {
    ui.add_space(12.0);
    let width = ui.available_width().max(40.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 24.0), Sense::hover());
    let painter = ui.painter().clone();
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.center().y),
        Align2::LEFT_CENTER,
        label.to_uppercase(),
        font(fonts, true, 11.5),
        TEXT_MUTED,
    );
    if let Some(text) = trailing {
        painter.text(
            Pos2::new(rect.right() - 4.0, rect.center().y),
            Align2::RIGHT_CENTER,
            text,
            font(fonts, false, 12.5),
            TEXT_MUTED,
        );
    }
    ui.add_space(2.0);
}

enum FileRowAction {
    Open,
    Menu,
}

fn file_row_with(ui: &mut egui::Ui, fonts: &Fonts, entry: &LocalFileEntry) -> Option<FileRowAction> {
    let width = ui.available_width().max(40.0);
    let painter = ui.painter().clone();
    let when = nexus::local_file_date(entry.modified);
    let mut meta = vec![nexus::local_file_size(entry.bytes)];
    if !when.is_empty() {
        meta.push(when);
    }
    let text_x_off = 4.0 + 38.0 + 12.0;
    let text_w = (width - text_x_off - 44.0 - 8.0).max(40.0);
    let name_galley = painter.layout(
        entry.name.clone(),
        font(fonts, true, 15.0),
        TEXT_STRONG,
        text_w,
    );
    let meta_galley = painter.layout(meta.join(" · "), font(fonts, false, 12.5), TEXT_MUTED, text_w);
    let total_h = name_galley.size().y + 3.0 + meta_galley.size().y;
    let height = (total_h + 18.0).max(58.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect.shrink2(egui::vec2(0.0, 1.0)), CornerRadius::same(12), RAISED.gamma_multiply(0.3));
    }
    let ext = entry.extension();
    let icon = if entry.is_image() {
        Icon::Image
    } else {
        match ext.as_str() {
            "pdf" | "doc" | "docx" => Icon::Doc,
            "xls" | "xlsx" | "csv" => Icon::Sheet,
            "zip" | "gz" | "tar" => Icon::Archive,
            "mp3" | "wav" | "m4a" | "ogg" | "flac" => Icon::Audio,
            "mp4" | "mov" | "mkv" | "webm" => Icon::Video,
            "md" | "txt" | "log" => Icon::Doc,
            _ => Icon::File,
        }
    };
    let tile = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 19.0), egui::vec2(38.0, 38.0));
    paint_tile(&painter, tile, icon, 20.0);
    let more = Rect::from_center_size(Pos2::new(rect.right() - 20.0, rect.center().y), egui::vec2(34.0, 34.0));
    let more_response = ui.interact(more, ui.id().with(("file-more", entry.path.to_string_lossy().to_string())), Sense::click());
    if more_response.hovered() {
        painter.circle_filled(more.center(), 16.0, RAISED.gamma_multiply(0.5));
    }
    for dx in [-5.0_f32, 0.0, 5.0] {
        painter.circle_filled(Pos2::new(more.center().x + dx, more.center().y), 1.6, TEXT_MUTED);
    }
    let text_x = rect.left() + text_x_off;
    let top = rect.center().y - total_h / 2.0;
    painter.galley(Pos2::new(text_x, top), name_galley.clone(), TEXT_STRONG);
    painter.galley(
        Pos2::new(text_x, top + name_galley.size().y + 3.0),
        meta_galley,
        TEXT_MUTED,
    );
    if more_response.clicked() {
        return Some(FileRowAction::Menu);
    }
    if response.clicked() {
        return Some(FileRowAction::Open);
    }
    None
}

fn open_local_file(path: &PathBuf, screens: &mut Screens) {
    let spawned = Command::new("xdg-open")
        .arg(path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    if let Err(error) = spawned {
        screens.notice(
            "Could not open the file",
            format!("Nexus could not start xdg-open ({error})."),
        );
    }
}

// ---------------------------------------------------------------------------
// Devices widgets
// ---------------------------------------------------------------------------

enum CardEvent {
    None,
    Unpair,
    PairAgain,
    Action(usize),
}

fn platform_word(platform: &str) -> &'static str {
    match platform {
        "android" => "Phone",
        "ios" => "iPhone",
        "macos" => "Mac",
        "windows" => "Windows PC",
        "linux" => "Linux PC",
        _ => "Device",
    }
}

fn device_card(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    device: &Device,
    online: bool,
    total_ram: Option<u64>,
) -> CardEvent {
    let _ = total_ram;
    let mut event = CardEvent::None;
    let self_device = device.is_this_device;
    let desktop = matches!(device.platform.as_str(), "linux" | "windows" | "macos")
        || device.id == "example-pc"
        || device.id == "example-mac";
    let frame = egui::Frame::new()
        .fill(SURFACE)
        .corner_radius(CornerRadius::same(16))
        .stroke(Stroke::new(1.0, HAIRLINE))
        .inner_margin(Margin {
            left: 16,
            right: 12,
            top: 14,
            bottom: 12,
        });
    frame.show(ui, |ui| {
        ui.set_width(ui.available_width());
        let width = ui.available_width().max(40.0);
        let painter = ui.painter().clone();
        let detail = if device.detail.is_empty() {
            "Device".to_string()
        } else {
            device.detail.clone()
        };
        let address = if device.addresses.is_empty() {
            "Address not shared".to_string()
        } else {
            device.addresses.join(", ")
        };
        let status_galley = painter.layout_no_wrap(
            if online { "Online".to_string() } else { "Offline".to_string() },
            font(fonts, false, 11.5),
            TEXT_MUTED,
        );
        let right_col_w = if self_device {
            status_galley.size().x + 6.0 + 8.0
        } else {
            (status_galley.size().x + 6.0 + 8.0).max(66.0)
        };
        let tile_size = 46.0;
        let text_x = tile_size + 12.0;
        let text_w = (width - right_col_w - 6.0 - text_x).max(40.0);
        let name_galley = painter.layout_no_wrap(
            truncate_chars(&device.name, 42),
            font(fonts, true, 16.5),
            TEXT_STRONG,
        );
        let meta_galley = painter.layout(detail.clone(), font(fonts, false, 12.0), TEXT_MUTED, text_w);
        let meta_h = meta_galley.size().y;
        let addr_galley = if self_device {
            None
        } else {
            Some(painter.layout(
                address.clone(),
                font(fonts, false, 11.5),
                if device.addresses.is_empty() {
                    TEXT_MUTED.gamma_multiply(0.7)
                } else {
                    TEXT_MUTED
                },
                text_w,
            ))
        };
        let mut text_bottom = 24.0 + meta_h;
        if let Some(galley) = &addr_galley {
            text_bottom += 2.0 + galley.size().y;
        }
        let top_height = text_bottom.max(if self_device { 50.0 } else { 58.0 });
        let (top, _) = ui.allocate_exact_size(egui::vec2(width, top_height), Sense::hover());
        let painter = ui.painter().clone();
        let tile = Rect::from_min_size(Pos2::new(top.left(), top.top() + 2.0), egui::vec2(tile_size, tile_size));
        painter.rect_filled(
            tile,
            CornerRadius::same(14),
            if online { ONLINE.gamma_multiply(0.12) } else { RAISED },
        );
        let icon = if self_device {
            Icon::Phone
        } else if matches!(device.platform.as_str(), "android" | "ios") {
            Icon::Phone
        } else if device.platform == "macos" {
            Icon::Dns
        } else {
            Icon::Dns
        };
        draw_icon(
            &painter,
            Rect::from_center_size(tile.center(), egui::vec2(24.0, 24.0)),
            icon,
            if online { ONLINE } else { TEXT_MUTED },
        );
        let tx = top.left() + text_x;
        painter.galley(Pos2::new(tx, top.top()), name_galley, TEXT_STRONG);
        let meta_top = top.top() + 24.0;
        painter.galley(Pos2::new(tx, meta_top), meta_galley, TEXT_MUTED);
        if let Some(galley) = addr_galley {
            let addr_top = meta_top + meta_h + 2.0;
            painter.galley(Pos2::new(tx, addr_top), galley, TEXT_MUTED);
        }
        let status_x = top.right() - status_galley.size().x;
        let dot_center = Pos2::new(status_x - 6.0 - 4.0, top.top() + 9.0);
        paint_status_dot(&painter, dot_center, online);
        painter.galley(
            Pos2::new(status_x, top.top() + 9.0 - status_galley.size().y / 2.0),
            status_galley,
            TEXT_MUTED,
        );
        if !self_device {
            let button = Rect::from_min_size(
                Pos2::new(top.right() - 76.0, top.top() + 26.0),
                egui::vec2(76.0, 28.0),
            );
            let response = ui.interact(button, ui.id().with(("unpair", device.id.as_str())), Sense::click());
            if response.hovered() {
                painter.rect_filled(button, CornerRadius::same(8), DANGER.gamma_multiply(0.12));
            }
            draw_icon(
                &painter,
                Rect::from_center_size(Pos2::new(button.left() + 8.0 + 8.0, button.center().y), egui::vec2(16.0, 16.0)),
                Icon::LinkOff,
                DANGER,
            );
            painter.text(
                Pos2::new(button.left() + 8.0 + 16.0 + 4.0, button.center().y),
                Align2::LEFT_CENTER,
                "Unpair",
                font(fonts, false, 12.5),
                DANGER,
            );
            if response.clicked() {
                event = CardEvent::Unpair;
            }
            ui.add_space(8.0);
            // Capability / connection line.
            let not_connected = !device.in_mesh && !device.from_mesh_only;
            if not_connected {
                let width = ui.available_width().max(40.0);
                let (line, response) = ui.allocate_exact_size(egui::vec2(width, 20.0), Sense::click());
                let painter = ui.painter().clone();
                if response.hovered() {
                    painter.rect_filled(line, CornerRadius::same(8), RAISED.gamma_multiply(0.3));
                }
                draw_icon(
                    &painter,
                    Rect::from_center_size(Pos2::new(line.left() + 7.0, line.center().y), egui::vec2(14.0, 14.0)),
                    Icon::LinkOff,
                    ACCENT,
                );
                painter.text(
                    Pos2::new(line.left() + 6.0 + 14.0, line.center().y),
                    Align2::LEFT_CENTER,
                    "Not connected · pair again",
                    font(fonts, true, 11.5),
                    ACCENT,
                );
                if response.clicked() {
                    event = CardEvent::PairAgain;
                }
            } else {
                let (line, _) = ui.allocate_exact_size(egui::vec2(ui.available_width().max(40.0), 20.0), Sense::hover());
                ui.painter().text(
                    Pos2::new(line.left(), line.center().y),
                    Align2::LEFT_CENTER,
                    "Offline",
                    font(fonts, false, 11.5),
                    TEXT_MUTED,
                );
            }
            ui.add_space(8.0);
            // Action buttons.
            let actions: Vec<(Icon, &str)> = if desktop {
                vec![
                    (Icon::Upload, "Send file"),
                    (Icon::Radar, "Check connection"),
                    (Icon::Mouse, "Remote control"),
                ]
            } else {
                vec![(Icon::Upload, "Send file"), (Icon::Radar, "Check connection")]
            };
            let row_width = ui.available_width().max(40.0);
            let (row_rect, _) = ui.allocate_exact_size(egui::vec2(row_width, 44.0), Sense::hover());
            let gap = 8.0;
            let count = actions.len() as f32;
            let button_w = ((row_width - gap * (count - 1.0)) / count).max(40.0);
            let painter = ui.painter().clone();
            for (index, (action_icon, label)) in actions.iter().enumerate() {
                let rect = Rect::from_min_size(
                    Pos2::new(row_rect.left() + index as f32 * (button_w + gap), row_rect.top()),
                    egui::vec2(button_w, 44.0),
                );
                let enabled = online;
                let id = ui.id().with(("device-action", device.id.as_str(), index));
                let response = ui
                    .interact(rect, id, Sense::click())
                    .on_hover_text(if enabled { "" } else { MESH_NOTE });
                painter.rect_filled(
                    rect,
                    CornerRadius::same(12),
                    if enabled && response.hovered() {
                        HAIRLINE
                    } else {
                        RAISED
                    },
                );
                let ink = if enabled {
                    TEXT_STRONG
                } else {
                    TEXT_MUTED.gamma_multiply(0.45)
                };
                let max_label_w = (button_w - 26.0 - 16.0).max(24.0);
                let fitted = fit_text(&painter, fonts, label, 11.5, max_label_w);
                let label_galley = painter.layout_no_wrap(fitted, font(fonts, true, 11.5), ink);
                let label_w = label_galley.size().x;
                let total = 20.0 + 6.0 + label_w;
                let start = rect.center().x - total / 2.0;
                draw_icon(
                    &painter,
                    Rect::from_center_size(Pos2::new(start + 10.0, rect.center().y), egui::vec2(20.0, 20.0)),
                    *action_icon,
                    ink,
                );
                painter.galley(
                    Pos2::new(start + 26.0, rect.center().y - label_galley.size().y / 2.0),
                    label_galley,
                    ink,
                );
                if enabled && response.clicked() {
                    event = CardEvent::Action(index);
                }
            }
        }
    });
    event
}

// ---------------------------------------------------------------------------
// Settings widgets
// ---------------------------------------------------------------------------

fn paint_theme_swatch(painter: &egui::Painter, rect: Rect, theme: &ThemeSpec) {
    let outer = Rect::from_min_size(rect.min, egui::vec2(40.0, 40.0));
    painter.rect_filled(outer, CornerRadius::same(12), theme.background);
    painter.rect_stroke(
        outer,
        CornerRadius::same(12),
        Stroke::new(1.0, theme.primary.gamma_multiply(0.6)),
        egui::StrokeKind::Inside,
    );
    let inner = outer.shrink(6.0);
    let top_box = Rect::from_min_size(inner.min, egui::vec2(inner.width(), inner.height() - 7.0));
    painter.rect_filled(top_box, CornerRadius::same(4), theme.surface);
    let line = Rect::from_min_size(Pos2::new(top_box.left() + 4.0, top_box.center().y - 1.5), egui::vec2(top_box.width() - 18.0, 3.0));
    painter.rect_filled(line, CornerRadius::same(2), theme.text);
    painter.circle_filled(Pos2::new(top_box.right() - 6.0, top_box.center().y), 3.0, theme.accent);
    let bar = Rect::from_min_size(Pos2::new(inner.left(), inner.bottom() - 4.0), egui::vec2(inner.width(), 4.0));
    painter.rect_filled(bar, CornerRadius::same(2), theme.primary);
}

fn theme_row(ui: &mut egui::Ui, fonts: &Fonts, name: &str, kind: &str) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 64.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect.shrink2(egui::vec2(0.0, 1.0)), CornerRadius::same(12), RAISED.gamma_multiply(0.35));
    }
    let swatch = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_theme_swatch(&painter, swatch, &BUILT_IN_THEMES[0]);
    let text_x = swatch.right() + 12.0;
    painter.text(
        Pos2::new(text_x, rect.center().y - 11.0),
        Align2::LEFT_CENTER,
        "Theme",
        font(fonts, true, 15.0),
        TEXT_STRONG,
    );
    painter.text(
        Pos2::new(text_x, rect.center().y + 10.0),
        Align2::LEFT_CENTER,
        format!("{name} · {kind} · choose theme"),
        font(fonts, false, 12.5),
        TEXT_MUTED,
    );
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(rect.right() - 14.0, rect.center().y), egui::vec2(20.0, 20.0)),
        Icon::ChevronRight,
        TEXT_MUTED,
    );
    response.clicked()
}

fn ai_status_row(ui: &mut egui::Ui, fonts: &Fonts, status: &str) {
    let width = ui.available_width().max(40.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 56.0), Sense::hover());
    let painter = ui.painter().clone();
    let tile = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_tile(&painter, tile, Icon::Memory, 20.0);
    let text_x = tile.right() + 12.0;
    let galley = painter.layout(
        status.to_string(),
        font(fonts, true, 17.0),
        TEXT_STRONG,
        (rect.right() - text_x).max(40.0),
    );
    painter.galley(
        Pos2::new(text_x, rect.center().y - galley.size().y / 2.0),
        galley,
        TEXT_STRONG,
    );
}

fn system_prompt_block(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    prompt: &mut String,
    toast: &mut Option<(String, Instant)>,
) {
    let width = ui.available_width().max(40.0);
    let (header, _) = ui.allocate_exact_size(egui::vec2(width, 56.0), Sense::hover());
    let painter = ui.painter().clone();
    let tile = Rect::from_min_size(Pos2::new(header.left() + 4.0, header.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_tile(&painter, tile, Icon::Doc, 20.0);
    let text_x = tile.right() + 12.0;
    let title_galley = painter.layout_no_wrap("System prompt".to_string(), font(fonts, true, 15.0), TEXT_STRONG);
    let title_h = title_galley.size().y;
    let desc = painter.layout(
        "Applies to every chat. Example: “The user’s name is TVCraft. Always answer in French.”".to_string(),
        font(fonts, false, 12.5),
        TEXT_MUTED,
        (width - 4.0 - 52.0).max(40.0),
    );
    let total_h = title_h + 3.0 + desc.size().y;
    let top = header.center().y - total_h / 2.0;
    painter.galley(Pos2::new(text_x, top), title_galley, TEXT_STRONG);
    painter.galley(Pos2::new(text_x, top + title_h + 3.0), desc, TEXT_MUTED);
    ui.add_space(4.0);
    let frame = egui::Frame::new()
        .fill(SURFACE)
        .corner_radius(CornerRadius::same(12))
        .stroke(Stroke::new(1.0, HAIRLINE))
        .inner_margin(Margin::symmetric(10, 8));
    let mut changed = false;
    frame.show(ui, |ui| {
        let response = ui.add(
            egui::TextEdit::multiline(prompt)
                .hint_text("Custom instructions for Nexus")
                .font(font(fonts, false, 14.0))
                .text_color(TEXT_STRONG)
                .frame(egui::Frame::NONE)
                .desired_width(f32::INFINITY)
                .desired_rows(2)
                .char_limit(1200),
        );
        changed = response.changed();
    });
    if changed {
        let value = prompt.trim().to_string();
        let limited: String = value.chars().take(1200).collect();
        match nexus::write_pref_string("nexus.system.prompt", &limited) {
            Ok(()) => {}
            Err(error) => {
                *toast = Some((
                    format!("System prompt not saved ({error})."),
                    Instant::now(),
                ));
            }
        }
    }
    ui.add_space(6.0);
    padded_paragraph(
        ui,
        fonts,
        "Note: Small on-device models may ignore complex instructions. For best results, keep it brief (e.g., 'My name is TVCraft').",
        TEXT_MUTED,
        4.0,
    );
}

// ---------------------------------------------------------------------------
// Modal widgets
// ---------------------------------------------------------------------------

fn modal_buttons(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    confirm_label: &str,
    danger: bool,
    cancel_label: Option<&str>,
) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 44.0), Sense::hover());
    let painter = ui.painter().clone();
    let count = if cancel_label.is_some() { 2.0 } else { 1.0 };
    let gap = 10.0;
    let button_w = if cancel_label.is_some() {
        (width - gap) / 2.0
    } else {
        width
    };
    let mut clicked = false;
    let mut x = rect.left();
    if let Some(cancel) = cancel_label {
        let cancel_rect = Rect::from_min_size(Pos2::new(x, rect.top()), egui::vec2(button_w, 44.0));
        let response = ui.interact(cancel_rect, ui.id().with("modal-cancel"), Sense::click());
        if response.hovered() {
            painter.rect_filled(cancel_rect, CornerRadius::same(22), RAISED.gamma_multiply(0.45));
        }
        painter.rect_stroke(
            cancel_rect,
            CornerRadius::same(22),
            Stroke::new(1.0, HAIRLINE),
            egui::StrokeKind::Inside,
        );
        painter.text(
            cancel_rect.center(),
            Align2::CENTER_CENTER,
            cancel,
            font(fonts, true, 14.5),
            TEXT_STRONG,
        );
        x += button_w + gap;
    }
    let confirm_rect = Rect::from_min_size(Pos2::new(x, rect.top()), egui::vec2(if count > 1.0 { button_w } else { width }, 44.0));
    let response = ui.interact(confirm_rect, ui.id().with("modal-confirm"), Sense::click());
    let fill = if danger {
        if response.hovered() { DANGER.gamma_multiply(0.9) } else { DANGER }
    } else if response.hovered() {
        ACCENT.gamma_multiply(0.9)
    } else {
        ACCENT
    };
    painter.rect_filled(confirm_rect, CornerRadius::same(22), fill);
    painter.text(
        confirm_rect.center(),
        Align2::CENTER_CENTER,
        confirm_label,
        font(fonts, true, 14.5),
        ON_ACCENT,
    );
    if response.clicked() {
        clicked = true;
    }
    clicked
}

fn modal_action_row(ui: &mut egui::Ui, fonts: &Fonts, label: &str, icon: Icon, color: Color32) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 44.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), RAISED.gamma_multiply(0.4));
    }
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(rect.left() + 4.0 + 10.0, rect.center().y), egui::vec2(20.0, 20.0)),
        icon,
        color,
    );
    painter.text(
        Pos2::new(rect.left() + 4.0 + 20.0 + 12.0, rect.center().y),
        Align2::LEFT_CENTER,
        label,
        font(fonts, true, 14.5),
        color,
    );
    response.clicked()
}

fn theme_picker_row(ui: &mut egui::Ui, fonts: &Fonts, theme: &ThemeSpec, selected: bool) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 58.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), RAISED.gamma_multiply(0.4));
    }
    let swatch = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_theme_swatch(&painter, swatch, theme);
    painter.text(
        Pos2::new(swatch.right() + 12.0, rect.center().y - 9.0),
        Align2::LEFT_CENTER,
        theme.name,
        font(fonts, true, 15.0),
        TEXT_STRONG,
    );
    painter.text(
        Pos2::new(swatch.right() + 12.0, rect.center().y + 10.0),
        Align2::LEFT_CENTER,
        "Built-in",
        font(fonts, false, 12.0),
        TEXT_MUTED,
    );
    if selected {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(rect.right() - 16.0, rect.center().y), egui::vec2(20.0, 20.0)),
            Icon::Check,
            ACCENT,
        );
    }
    response.clicked()
}

fn gallery_model_row(ui: &mut egui::Ui, fonts: &Fonts, model: &str, current: bool) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 52.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), RAISED.gamma_multiply(0.4));
    }
    let tile = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 18.0), egui::vec2(36.0, 36.0));
    paint_tile(&painter, tile, Icon::Robot, 20.0);
    painter.text(
        Pos2::new(tile.right() + 12.0, rect.center().y),
        Align2::LEFT_CENTER,
        truncate_chars(model, 36),
        font(fonts, true, 14.5),
        if current { ACCENT } else { TEXT_STRONG },
    );
    if current {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(rect.right() - 16.0, rect.center().y), egui::vec2(20.0, 20.0)),
            Icon::Check,
            ACCENT,
        );
    }
    response.clicked()
}
