//! The other main screens: Files, Devices, Settings and the Model split lab.
//!
//! Layout, words and colours follow the Flutter PC app (lib/main_ui.dart and
//! lib/ui/settings_tab.dart) with the Dusk theme. Local data comes from the
//! same places the Flutter app reads: shared_preferences.json, nexus/state.json,
//! Documents and Downloads, /proc/meminfo, and the Ollama model list owned by
//! the app's backend thread.

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::Datelike;
use eframe::egui::{self, Align2, Color32, CornerRadius, Layout, Margin, Pos2, Rect, Sense, Stroke};

use crate::agent_runner;
use crate::file_service::FileService;
use crate::icons::{draw_icon, draw_icon_filled, Icon};
use crate::mesh::{self, MeshService, NearbyDevice, PendingPermissionRequest, RemoteEntry};
use crate::updater;
use crate::nexus::{self, Device, LocalFileEntry, LocalFolder, MeshPeer};
use crate::server_agent::{self, ServerJob, SshTarget};
use crate::splitlab::{self, DownloadJob, Gate, RefJob, RefRun};
use crate::theme::*;

const NEXUS_VERSION: &str = "1.3.0";
const GALLERY_NOTE: &str = "The model list comes from Ollama on this PC (127.0.0.1:11434).";
const AGENT_NAME_MAX: usize = 80;
const AGENT_GOAL_MAX: usize = 1000;
const AGENT_SCHEDULE_MAX: usize = 80;
const SERVER_ADDRESS_MAX: usize = 320;
const SERVER_USER_MAX: usize = 64;
const SERVER_PASSWORD_MAX: usize = 1024;
const SERVER_COMPOSER_MAX: usize = 200;
const PAIR_CODE_MAX: usize = 64;
const PAIR_ADDRESS_MAX: usize = 255;
const PAIR_PORT_MAX: usize = 5;
const PRIVACY_POLICY: &str = "Nexus is 100% local. No data, audio, or images are ever sent to a cloud server. No accounts are required. All AI processing happens on-device or via your own paired local network.\n\nNothing leaves this device unless you send it yourself: a file to a device you paired, a message to another device you own, or a request to a server you added in the Server Agent. There is no cloud copy, no telemetry, and no training on your data.\n\nNexus learns about you using a local memory vault, including the summaries it writes about servers you connect. That vault never leaves your device, is never used to train models, and you can view, edit, or delete it at any time.";
const PEER_REQUESTS_EXPLAINER: &str = "What a paired device may ask this one to do. Nothing is pre-approved until you choose it here. \"Auto-approve\" runs a request without asking, but only when the other device is paired and the request is verified.";

const CAPABILITIES: [(&str, &str); 21] = [
    ("ledBlink", "Blink"),
    ("fileFetch", "Fetch file"),
    ("webSearch", "Search"),
    ("noteCreate", "Notes"),
    ("timerSet", "Timers"),
    ("openUrl", "Open"),
    ("systemInfo", "System info"),
    ("volumeSet", "Volume"),
    ("appOpen", "Apps"),
    ("screenshot", "Screenshot"),
    ("batteryGet", "Battery"),
    ("emailSend", "Email"),
    ("mediaPlay", "Music"),
    ("mediaPause", "Pause"),
    ("mediaNext", "Next track"),
    ("mediaPrev", "Previous track"),
    ("timerStatus", "Timer status"),
    ("timerCancel", "Cancel timer"),
    ("weatherGet", "Weather"),
    ("navOpen", "Navigate"),
    ("darkModeSet", "Dark mode"),
];

const PERMISSIONS: [&str; 7] = [
    "controlActions",
    "readScreen",
    "readFiles",
    "answerHere",
    "shareAiModel",
    "syncChats",
    "runSplitModels",
];

struct ConnectorSpec {
    id: &'static str,
    name: &'static str,
    summary: &'static str,
    permissions: &'static [&'static str],
}

const CONNECTORS: [ConnectorSpec; 3] = [
    ConnectorSpec {
        id: "music_player",
        name: "Music Player",
        summary: "The playback keys, sent to whatever is playing",
        permissions: &["Play and pause media", "Skip tracks", "Restart the current song"],
    },
    ConnectorSpec {
        id: "phone_system",
        name: "Phone System",
        summary: "The torch, the clock, the radios and the dialer",
        permissions: &[
            "Torch and brightness",
            "Set alarms and timers",
            "Read battery, switch radios",
            "Volume",
            "Calls, texts and email",
            "Open apps and settings",
        ],
    },
    ConnectorSpec {
        id: "ai_model",
        name: "AI Model",
        summary: "What the on-device model is shown of your phone",
        permissions: &["Read the screen"],
    },
];

struct ToolSpec {
    name: &'static str,
    description: &'static str,
    level: &'static str,
    default_on: bool,
}

const AGENT_TOOLS: [ToolSpec; 6] = [
    ToolSpec {
        name: "wifi_status",
        description: "Read the Wi-Fi connection, band, signal and link rate. Changes nothing.",
        level: "low",
        default_on: true,
    },
    ToolSpec {
        name: "wifi_signal",
        description: "Read the signal strength of the Wi-Fi this PC is on. Changes nothing.",
        level: "low",
        default_on: true,
    },
    ToolSpec {
        name: "wifi_speed",
        description: "Read the Wi-Fi link rate and measure the latency to the gateway. Changes nothing.",
        level: "low",
        default_on: true,
    },
    ToolSpec {
        name: "wifi_band_set",
        description: "Set the Wi-Fi band a connection uses: auto, bg (2.4 GHz only) or a (5 GHz only). Arms a revert timer before changing anything.",
        level: "medium",
        default_on: false,
    },
    ToolSpec {
        name: "wifi_powersave_set",
        description: "Set Wi-Fi power saving on a connection: 0 default, 1 off (fastest), 2 on, 3 aggressive. Arms a revert timer before changing anything.",
        level: "medium",
        default_on: false,
    },
    ToolSpec {
        name: "wifi_dns_set",
        description: "Set the DNS servers on a connection, comma separated, or empty to go back to automatic. Arms a revert timer before changing anything.",
        level: "medium",
        default_on: false,
    },
];

const APPROVAL_POLICIES: [(&str, &str); 4] = [
    ("askEveryChange", "ask me before every change"),
    ("askDestructive", "ask me only for destructive steps"),
    ("readOnly", "read only, never change anything"),
    ("askEverything", "ask me before every step, reading included"),
];

#[derive(Clone, Default)]
struct AgentDef {
    name: String,
    goal: String,
    tools: Vec<String>,
    schedule: Option<String>,
    approval: String,
    status: String,
    last_run_at: Option<String>,
    last_result: String,
}

struct AgentForm {
    name: String,
    goal: String,
    schedule: String,
    approval: String,
    tools: Vec<String>,
    error: Option<String>,
}

impl AgentForm {
    fn new() -> Self {
        Self {
            name: String::new(),
            goal: String::new(),
            schedule: String::new(),
            approval: "askEveryChange".to_string(),
            tools: AGENT_TOOLS
                .iter()
                .filter(|t| t.default_on)
                .map(|t| t.name.to_string())
                .collect(),
            error: None,
        }
    }
}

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
    Microphone,
    ProactiveQuiet,
    ProactiveLog,
    VoiceLanguage,
    AppLanguage,
    Gallery,
    Pair,
    Customization,
    IconPicker,
    Privacy,
    Connections,
    PeerRequests,
    Permissions,
    Automations,
    NewAutomation,
    ConfirmDeleteAgent {
        name: String,
    },
    ConfirmHaltAll,
    ServerAgent,
    ConfirmServerPlaybook,
    SendPick {
        device_id: String,
        device_name: String,
    },
    Transfer,
    RemoteFiles,
    UpdateAvailable {
        info: updater::UpdateInfo,
    },
}

struct UpdateJob {
    active: bool,
    result: Option<Result<Option<updater::UpdateInfo>, String>>,
}

struct AgentJob {
    active: Option<String>,
    result: Option<(String, bool, String)>,
}

struct RemoteListJob {
    active: bool,
    result: Option<Result<Vec<RemoteEntry>, String>>,
}

struct RemoteTransferJob {
    active: bool,
    file_name: String,
    save_path: Option<PathBuf>,
    received: u64,
    total: u64,
    result: Option<Result<PathBuf, String>>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PairView {
    Show,
    Enter,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ModalChoice {
    None,
    Confirm,
    Cancel,
}

enum Trailing<'a> {
    None,
    Chevron,
    Switch(bool),
    Text(&'a str),
    Meta(&'a str),
}

struct RemoteControlState {
    device_id: String,
    device_name: String,
    dx: f64,
    dy: f64,
    click: bool,
    in_flight: bool,
    touching: bool,
    unreachable: bool,
    last_tick: Instant,
}

pub struct Screens {
    pub tab: Tab,
    pub advanced: bool,
    devices: Vec<Device>,
    mesh_peers: Vec<MeshPeer>,
    settings: nexus::AppSettings,
    voice_language: String,
    app_language: String,
    mic_sources: Vec<crate::recognizer::AudioSource>,
    mic_sources_at: Option<Instant>,
    mic_meter: crate::recognizer::MicMeter,
    folders: Option<Vec<LocalFolder>>,
    ai_groups: Option<Vec<(String, Vec<LocalFileEntry>)>>,
    modal: Option<Modal>,
    split_peer: Option<String>,
    prompt: String,
    toast: Option<(String, Instant)>,
    total_ram: Option<u64>,
    mesh: MeshService,
    device_bases: HashMap<String, String>,
    pair_view: PairView,
    pair_waiting: bool,
    pair_error: Option<String>,
    pair_code: String,
    pair_input: String,
    pair_addr: String,
    pair_port: String,
    pair_qr: Option<(String, Vec<Vec<bool>>)>,
    discover_until: Option<Instant>,
    discover_started: bool,
    file_svc: FileService,
    split_job: Arc<Mutex<RefJob>>,
    download_job: Arc<Mutex<DownloadJob>>,
    last_split_line: Option<String>,
    last_split_run: Option<RefRun>,
    last_gate: Option<Gate>,
    download_result: Option<Result<String, String>>,
    connections_revoked: Vec<String>,
    icon_mode: String,
    agents: Vec<AgentDef>,
    agents_halted: bool,
    agent_form: AgentForm,
    server_addr: String,
    server_user: String,
    server_password: String,
    server_composer: String,
    server_job: Arc<Mutex<ServerJob>>,
    server_target: Option<SshTarget>,
    update_job: Arc<Mutex<UpdateJob>>,
    agent_job: Arc<Mutex<AgentJob>>,
    permissions_synced: bool,
    remote_peer: String,
    remote_name: String,
    remote_path: String,
    remote_list: Arc<Mutex<RemoteListJob>>,
    remote_transfer: Arc<Mutex<RemoteTransferJob>>,
    remote_last_saved: Option<(String, PathBuf)>,
    remote_home_abs: Option<String>,
    remote_control: Option<RemoteControlState>,
    home_toasts: Vec<String>,
}

impl Screens {
    pub fn new() -> Self {
        let snapshot = nexus::load_devices();
        let advanced = nexus::read_pref_bool("nexus.advancedMode").unwrap_or(true);
        let prompt = nexus::read_pref_string("nexus.system.prompt").unwrap_or_default();
        let saved_peer = nexus::read_pref_string("nexus.splitPeer");
        let split_peer = saved_peer
            .filter(|id| snapshot.mesh_peers.iter().any(|p| &p.id == id))
            .or_else(|| snapshot.mesh_peers.first().map(|p| p.id.clone()));
        let mesh = MeshService::start();
        let file_svc = FileService::start(Some(mesh.clone()));
        let voice_language = nexus::read_pref_string(crate::language::PREF_KEY)
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| crate::language::DEFAULT_TAG.to_string());
        let app_language = nexus::read_pref_string(crate::i18n::APP_LANG_KEY)
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| crate::i18n::DEFAULT_APP_LANG.to_string());
        let device_bases = snapshot
            .rows
            .iter()
            .map(|d| (d.id.clone(), d.detail.clone()))
            .collect();
        Self {
            tab: Tab::Home,
            advanced,
            devices: snapshot.rows,
            mesh_peers: snapshot.mesh_peers,
            settings: nexus::load_settings(),
            voice_language,
            app_language,
            mic_sources: Vec::new(),
            mic_sources_at: None,
            mic_meter: crate::recognizer::MicMeter::new(),
            folders: None,
            ai_groups: None,
            modal: None,
            split_peer,
            prompt,
            toast: None,
            total_ram: nexus::total_ram_bytes(),
            mesh,
            device_bases,
            pair_view: PairView::Show,
            pair_waiting: false,
            pair_error: None,
            pair_code: String::new(),
            pair_input: String::new(),
            pair_addr: String::new(),
            pair_port: String::new(),
            pair_qr: None,
            discover_until: None,
            discover_started: false,
            file_svc,
            split_job: Arc::new(Mutex::new(RefJob {
                active: false,
                result: None,
            })),
            download_job: Arc::new(Mutex::new(DownloadJob {
                active: false,
                progress: 0.0,
                result: None,
            })),
            last_split_line: None,
            last_split_run: None,
            last_gate: nexus::read_state_setting_string("splitLabLastGate")
                .and_then(|raw| parse_gate(&raw)),
            download_result: None,
            connections_revoked: nexus::read_pref_list("connections_revoked"),
            icon_mode: nexus::read_pref_string("icon_mode").unwrap_or_else(|| "auto".to_string()),
            agents: load_agents(),
            agents_halted: false,
            agent_form: AgentForm::new(),
            server_addr: String::new(),
            server_user: String::new(),
            server_password: String::new(),
            server_composer: String::new(),
            server_job: ServerJob::new(),
            server_target: None,
            update_job: Arc::new(Mutex::new(UpdateJob {
                active: false,
                result: None,
            })),
            agent_job: Arc::new(Mutex::new(AgentJob {
                active: None,
                result: None,
            })),
            permissions_synced: false,
            remote_peer: String::new(),
            remote_name: String::new(),
            remote_path: String::new(),
            remote_list: Arc::new(Mutex::new(RemoteListJob {
                active: false,
                result: None,
            })),
            remote_transfer: Arc::new(Mutex::new(RemoteTransferJob {
                active: false,
                file_name: String::new(),
                save_path: None,
                received: 0,
                total: 0,
                result: None,
            })),
            remote_last_saved: None,
            remote_home_abs: None,
            remote_control: None,
            home_toasts: Vec::new(),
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
        self.device_bases = snapshot
            .rows
            .iter()
            .map(|d| (d.id.clone(), d.detail.clone()))
            .collect();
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

    fn my_platform(&self) -> String {
        self.devices
            .iter()
            .find(|d| d.is_this_device)
            .map(|d| d.platform.clone())
            .filter(|p| !p.is_empty())
            .unwrap_or_else(|| "linux".to_string())
    }
    /// Messages from a Home attachment transfer, shown by the chat screen.
    pub fn take_home_toasts(&mut self) -> Vec<String> {
        std::mem::take(&mut self.home_toasts)
    }

    /// Files received over the file link since the last call.
    pub fn take_received_files(&self) -> Vec<(String, String, String)> {
        self.file_svc.take_received_files()
    }

    /// Spoken desktop commands received over the signed control path.
    pub fn take_received_actions(&self) -> Vec<crate::file_service::ReceivedAction> {
        self.file_svc.take_received_actions()
    }

    /// Whether the PC listening toggle is on.
    pub fn pc_listening(&self) -> bool {
        self.settings.pc_listening
    }

    /// Whether the PC microphone listener is on.
    pub fn pc_microphone(&self) -> bool {
        self.settings.pc_microphone
    }

    /// Chosen input source name for the PC listener; `None` means system default.
    pub fn pc_microphone_source(&self) -> Option<String> {
        let value = self.settings.pc_microphone_source.trim();
        if value.is_empty() {
            None
        } else {
            Some(value.to_string())
        }
    }

    /// Proactive help settings read by the app loop.
    pub fn proactive_settings(&self) -> crate::proactive::ProactiveSettings {
        crate::proactive::ProactiveSettings {
            enabled: self.settings.proactive_help,
            quiet_start: self.settings.proactive_quiet_start,
            quiet_end: self.settings.proactive_quiet_end,
        }
    }

    /// Chosen voice language tag, shared with the Flutter settings key.
    pub fn voice_language(&self) -> String {
        let value = self.voice_language.trim();
        if value.is_empty() {
            crate::language::DEFAULT_TAG.to_string()
        } else {
            value.to_string()
        }
    }

    /// Chosen app language tag, separate from the voice language.
    pub fn app_language(&self) -> String {
        let value = self.app_language.trim();
        if value.is_empty() {
            crate::i18n::DEFAULT_APP_LANG.to_string()
        } else {
            value.to_string()
        }
    }

    /// Paired devices that can receive a file from the chat.
    pub fn paired_targets(&self) -> Vec<(String, String)> {
        self.devices
            .iter()
            .filter(|d| !d.is_this_device)
            .map(|d| (d.id.clone(), d.name.clone()))
            .collect()
    }

    /// Sends one chat attachment to a paired device over the real file link.
    pub fn send_chat_file(&self, path: PathBuf, peer_id: &str) -> Result<String, String> {
        let Some(target) = nexus::peer_transfer_target(peer_id) else {
            return Err("That device is not paired over the mesh yet.".to_string());
        };
        let name = target.name.clone();
        self.file_svc.start_send(path, target)?;
        Ok(format!("Sending to {name}…"))
    }

    pub fn poll_mesh(&mut self, ctx: &egui::Context) {
        let update_done = {
            let mut job = self.update_job.lock().unwrap();
            if !job.active && job.result.is_some() {
                job.result.take()
            } else {
                None
            }
        };
        if let Some(result) = update_done {
            match result {
                Ok(Some(info)) => self.modal = Some(Modal::UpdateAvailable { info }),
                Ok(None) => self.toast("Nexus is up to date!"),
                Err(failure) => self.toast(format!("Could not check for updates — {failure}")),
            }
        }
        let agent_done = {
            let mut job = self.agent_job.lock().unwrap();
            if job.result.is_some() {
                let result = job.result.take();
                job.active = None;
                result
            } else {
                None
            }
        };
        if let Some((name, _ok, said)) = agent_done {
            if let Some(agent) = self.agents.iter_mut().find(|a| a.name == name) {
                let now = chrono::Local::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, false);
                agent.last_run_at = Some(now);
                agent.last_result = said.clone();
            }
            let saved = save_agents(&self.agents);
            match saved {
                Ok(()) => self.toast(format!("{name} — {said}")),
                Err(error) => self.toast(format!("{name} — {said} (not saved: {error})")),
            }
        }
        let transfer_done = {
            let mut job = self.remote_transfer.lock().unwrap();
            if !job.active && job.result.is_some() {
                let result = job.result.take();
                let name = job.file_name.clone();
                Some((name, result.unwrap_or(Err("unknown error".to_string()))))
            } else {
                None
            }
        };
        if let Some((name, result)) = transfer_done {
            match result {
                Ok(path) => {
                    self.remote_last_saved = Some((name.clone(), path.clone()));
                    self.toast(format!("Saved {name} to {}", path.display()));
                }
                Err(error) => {
                    self.toast(format!("Could not download {name}: {error}"));
                }
            }
        }
        if self.pair_waiting && !self.mesh.pairing_in_flight() {
            if let Some(result) = self.mesh.take_pair_result() {
                self.pair_waiting = false;
                match result {
                    Ok(name) => {
                        self.reload_devices();
                        self.close_pair_state();
                        self.modal = None;
                        self.toast(format!("Paired with {name}."));
                    }
                    Err(error) => {
                        self.pair_error = Some(error);
                    }
                }
            }
        }
        if let Some(name) = self.mesh.take_paired_event() {
            self.reload_devices();
            if matches!(self.modal, Some(Modal::Pair)) {
                self.close_pair_state();
                self.modal = None;
                self.toast(format!("Paired with {name}."));
            }
        }
        if let Some(result) = self.mesh.take_clipboard_result() {
            match result {
                Ok((sent, _total)) => {
                    if sent == 0 {
                        self.toast("No paired device took it. Check that one is online.");
                    } else {
                        self.toast(format!(
                            "Sent to {sent} {}.",
                            if sent == 1 { "device" } else { "devices" }
                        ));
                    }
                }
                Err(error) => self.toast(error),
            }
        }
        if let Some(auto) = self.mesh.take_pending_auto_clipboard() {
            self.toast(format!("Clipboard received from {}.", auto.from_name));
        }
        if let Some(result) = self.file_svc.take_check_result() {
            match result {
                Ok(message) | Err(message) => self.notice("Check connection", message),
            }
        }
        if let Some(result) = self.file_svc.take_transfer_result() {
            match result {
                Ok(message) | Err(message) => {
                    if self.tab == Tab::Home {
                        self.home_toasts.push(message);
                    } else {
                        self.notice("Send file", message);
                    }
                }
            }
        }
        if let Some(result) = self.file_svc.take_mouse_result() {
            let mut toast_msg: Option<String> = None;
            if let Some(rc) = &mut self.remote_control {
                rc.in_flight = false;
                if result.ok {
                    rc.unreachable = false;
                } else if !rc.unreachable {
                    rc.unreachable = true;
                    let name = rc.device_name.clone();
                    toast_msg = Some(result.message.unwrap_or_else(|| {
                        format!("Can't reach {name}. Check it is on this network.")
                    }));
                }
            }
            if let Some(message) = toast_msg {
                self.toast(message);
            }
        }
        let split_done = {
            let mut job = self.split_job.lock().unwrap();
            if job.active {
                None
            } else {
                job.result.take()
            }
        };
        if let Some(result) = split_done {
            match result {
                Ok(run) => {
                    let text = run.text.clone();
                    let line = format!(
                        "Split ran on {} tokens. One-device match: {}.{}",
                        run.tokens.len(),
                        if run.matched { "yes" } else { "no" },
                        if text.is_empty() {
                            String::new()
                        } else {
                            format!("\nText: {text}")
                        }
                    );
                    self.last_split_line = Some(line);
                    self.last_gate = Some(run.gate.clone());
                    self.last_split_run = Some(run);
                }
                Err(error) => {
                    self.last_split_line = Some(error);
                }
            }
        }
        let download_done = {
            let mut job = self.download_job.lock().unwrap();
            if job.active {
                None
            } else {
                job.result.take()
            }
        };
        if let Some(result) = download_done {
            self.download_result = Some(result);
        }
        // Presence is live: overlay verified online state and fresh discovery
        // addresses on the rows loaded from state.json.
        let bases = &self.device_bases;
        for device in &mut self.devices {
            if device.is_this_device {
                device.online = true;
                continue;
            }
            let base = bases
                .get(&device.id)
                .cloned()
                .unwrap_or_else(|| device.detail.clone());
            if let Some((address, _port)) = self.mesh.heard_nearby(&device.id) {
                device.online = true;
                device.detail = format!("Seen just now at {address}");
            } else {
                device.online = self.mesh.is_online(&device.id);
                device.detail = base;
            }
        }
        let discovering = self
            .discover_until
            .map(|until| until > Instant::now())
            .unwrap_or(false);
        let transfer_busy = self.file_svc.transfer_snapshot().active;
        let split_busy = self.split_job.lock().unwrap().active;
        let download_busy = self.download_job.lock().unwrap().active;
        let server_busy = {
            let job = self.server_job.lock().unwrap();
            job.active || job.exploring
        };
        let update_busy = self.update_job.lock().unwrap().active;
        let agent_busy = self.agent_job.lock().unwrap().active.is_some();
        let remote_busy = self.remote_list.lock().unwrap().active
            || self.remote_transfer.lock().unwrap().active;
        if self.pair_waiting
            || discovering
            || transfer_busy
            || split_busy
            || download_busy
            || server_busy
            || update_busy
            || agent_busy
            || remote_busy
        {
            ctx.request_repaint_after(Duration::from_millis(100));
        } else {
            ctx.request_repaint_after(Duration::from_millis(500));
        }
    }

    fn close_pair_state(&mut self) {
        self.mesh.cancel_pairing();
        self.pair_view = PairView::Show;
        self.pair_error = None;
        self.pair_waiting = false;
        self.pair_code.clear();
        self.pair_input.clear();
        self.pair_addr.clear();
        self.pair_port.clear();
        self.pair_qr = None;
    }

    fn open_pair(&mut self, enter_code: bool, prefill: Option<(String, u64)>) {
        self.close_pair_state();
        if enter_code {
            self.pair_view = PairView::Enter;
            if let Some((address, port)) = prefill {
                self.pair_addr = address;
                if port > 0 {
                    self.pair_port = port.to_string();
                }
            }
            if self.pair_port.is_empty() {
                self.pair_port = nexus::mesh_port().to_string();
            }
        } else {
            self.pair_view = PairView::Show;
            self.refresh_pair_session();
        }
        self.modal = Some(Modal::Pair);
    }

    fn refresh_pair_session(&mut self) {
        if let Some((code, _)) = self.mesh.pending_code() {
            if self.pair_qr.as_ref().map(|(c, _)| c == &code).unwrap_or(false) {
                self.pair_code = code;
                return;
            }
        }
        let session = self.mesh.begin_pairing();
        let qr = mesh::qr_matrix(&session.payload);
        self.pair_code = session.code;
        self.pair_qr = qr.map(|m| (self.pair_code.clone(), m));
    }

    fn toast(&mut self, text: impl Into<String>) {
        let text = text.into();
        let text = crate::i18n::tr(&text).into_owned();
        self.toast = Some((text, Instant::now()));
    }

    fn notice(&mut self, title: impl Into<String>, body: impl Into<String>) {
        let title = title.into();
        let body = body.into();
        self.modal = Some(Modal::Notice {
            title: crate::i18n::tr(&title).into_owned(),
            body: crate::i18n::tr(&body).into_owned(),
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

    fn save_state_int(&mut self, key: &str, value: u64) {
        if let Err(error) = nexus::set_state_value(key, serde_json::json!(value)) {
            self.notice(
                "Setting not saved",
                format!("Nexus could not write nexus/state.json ({error})."),
            );
        }
    }

    fn save_state_string(&mut self, key: &str, value: &str) {
        if let Err(error) = nexus::set_state_string(key, value) {
            self.notice(
                "Setting not saved",
                format!("Nexus could not write nexus/state.json ({error})."),
            );
        }
    }

    fn save_voice_language(&mut self, tag: &str) {
        let tag = tag.trim();
        self.voice_language = tag.to_string();
        if let Err(error) = nexus::write_pref_string(crate::language::PREF_KEY, tag) {
            self.notice(
                "Setting not saved",
                format!("Nexus could not write shared_preferences.json ({error})."),
            );
        }
        let voice = crate::language::piper_voice_for_tag(tag)
            .map(|spec| spec.name)
            .unwrap_or("none");
        println!(
            "NEXUS voice language: selected tag={tag} voice={voice} whisper={}",
            crate::language::whisper_model_file_for_tag(tag)
        );
        crate::language::ensure_assets_async(tag);
    }

    fn save_app_language(&mut self, tag: &str) {
        let tag = tag.trim();
        self.app_language = tag.to_string();
        crate::i18n::set_current(tag);
        if let Err(error) = nexus::write_pref_string(crate::i18n::APP_LANG_KEY, tag) {
            self.notice(
                "Setting not saved",
                format!("Nexus could not write shared_preferences.json ({error})."),
            );
        }
        println!("NEXUS app language: selected tag={tag}");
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
        let ctx = ui.ctx().clone();
        self.poll_mesh(&ctx);
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(p_bg()))
            .show(ui, |ui| match self.tab {
                Tab::Files => self.files_ui(ui, fonts),
                Tab::Devices => self.devices_ui(ui, fonts),
                Tab::Settings => self.settings_ui(ui, fonts, models, selected_model, models_loaded, list_error),
                Tab::SplitLab => self.split_lab_ui(ui, fonts),
                Tab::Home => {}
            });
        if self.tab != Tab::Settings {
            self.mic_meter.stop();
        }
        self.show_toast(&ctx, fonts);
        self.show_modal(&ctx, fonts, models, selected_model, models_loaded, list_error);
    }

    // -----------------------------------------------------------------------
    // Files
    // -----------------------------------------------------------------------

    fn open_remote_files(&mut self, peer_id: &str, peer_name: &str) {
        self.remote_peer = peer_id.to_string();
        self.remote_name = peer_name.to_string();
        self.remote_path.clear();
        self.remote_last_saved = None;
        self.remote_home_abs = None;
        {
            let mut job = self.remote_transfer.lock().unwrap();
            *job = RemoteTransferJob {
                active: false,
                file_name: String::new(),
                save_path: None,
                received: 0,
                total: 0,
                result: None,
            };
        }
        self.start_remote_list();
        self.modal = Some(Modal::RemoteFiles);
    }

    fn start_remote_list(&mut self) {
        let peer = self.remote_peer.clone();
        let path = self.remote_path.clone();
        {
            let mut job = self.remote_list.lock().unwrap();
            *job = RemoteListJob {
                active: true,
                result: None,
            };
        }
        let job = self.remote_list.clone();
        let mesh = self.mesh.clone();
        std::thread::spawn(move || {
            let result = mesh.list_remote_files(&peer, &path);
            let mut guard = job.lock().unwrap();
            guard.active = false;
            guard.result = Some(result);
        });
    }

    fn start_remote_download(&mut self, entry: &RemoteEntry) {
        if entry.dir || entry.name.trim().is_empty() {
            return;
        }
        let save_path = remote_download_path(&entry.name);
        if let Some(parent) = save_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        {
            let mut job = self.remote_transfer.lock().unwrap();
            *job = RemoteTransferJob {
                active: true,
                file_name: entry.name.clone(),
                save_path: Some(save_path.clone()),
                received: 0,
                total: entry.size,
                result: None,
            };
        }
        let peer = self.remote_peer.clone();
        let remote_path = entry.path.clone();
        let name = entry.name.clone();
        let mesh = self.mesh.clone();
        let job = self.remote_transfer.clone();
        std::thread::spawn(move || {
            let progress_job = job.clone();
            let progress_name = name.clone();
            let result = mesh.pull_remote_file(&peer, &remote_path, &save_path, move |received, total| {
                let mut guard = progress_job.lock().unwrap();
                if guard.file_name == progress_name {
                    guard.received = received;
                    if total > 0 {
                        guard.total = total;
                    }
                }
            });
            let mut guard = job.lock().unwrap();
            if guard.file_name == name {
                guard.active = false;
                guard.result = Some(result.map(|_| save_path.clone()));
            }
        });
    }

    fn remote_files_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Browse devices", None);
        let (list_active, list_result) = {
            let job = self.remote_list.lock().unwrap();
            (job.active, job.result.clone())
        };
        if self.remote_path.is_empty() && self.remote_home_abs.is_none() {
            if let Some(Ok(entries)) = &list_result {
                if let Some(first) = entries.iter().find(|entry| !entry.path.is_empty()) {
                    self.remote_home_abs = PathBuf::from(&first.path)
                        .parent()
                        .map(|parent| parent.to_string_lossy().to_string());
                }
            }
        }
        let home_abs = self.remote_home_abs.clone().unwrap_or_default();
        let at_home = self.remote_path.is_empty()
            || (!home_abs.is_empty() && self.remote_path == home_abs);
        let crumb = if at_home {
            format!("{} · Home", self.remote_name)
        } else {
            format!("{} · {}", self.remote_name, self.remote_path)
        };
        padded_paragraph(ui, fonts, &crumb, p_text_muted(), 2.0);
        ui.add_space(6.0);
        let mut navigate: Option<String> = None;
        let mut download: Option<RemoteEntry> = None;
        let mut retry = false;
        let mut open_path: Option<PathBuf> = None;
        egui::ScrollArea::vertical()
            .id_salt("remote-files-scroll")
            .max_height(320.0)
            .min_scrolled_height(320.0)
            .show(ui, |ui| {
                if !at_home {
                    if outlined_button(ui, fonts, "Up one folder", Some(Icon::ArrowBack), true) {
                        let parent = PathBuf::from(&self.remote_path)
                            .parent()
                            .map(|p| p.to_string_lossy().to_string())
                            .unwrap_or_default();
                        let target = if parent == "/" || (!home_abs.is_empty() && parent == home_abs) {
                            if home_abs.is_empty() { String::new() } else { home_abs.clone() }
                        } else {
                            parent
                        };
                        navigate = Some(target);
                    }
                    ui.add_space(4.0);
                }
                if list_active {
                    ui.add(egui::ProgressBar::new(0.35).animate(true).show_percentage());
                    padded_paragraph(ui, fonts, "Reading the folder…", p_text_muted(), 4.0);
                } else {
                    match list_result {
                        Some(Ok(entries)) => {
                            if entries.is_empty() {
                                padded_paragraph(ui, fonts, "This folder is empty.", p_text_muted(), 6.0);
                            }
                            for entry in entries {
                                let subtitle = if entry.dir {
                                    "Folder".to_string()
                                } else if entry.size > 0 {
                                    format!(
                                        "{} · {}",
                                        nexus::local_file_size(entry.size),
                                        entry.modified.get(0..10).unwrap_or("")
                                    )
                                } else {
                                    "File".to_string()
                                };
                                let clicked = row_ui(
                                    ui,
                                    fonts,
                                    &entry.name,
                                    Some(&subtitle),
                                    Some(if entry.dir { Icon::Folder } else { file_icon_for(&entry.name) }),
                                    if entry.dir { Trailing::Chevron } else { Trailing::Text("Save") },
                                    false,
                                    false,
                                    true,
                                )
                                .clicked;
                                if clicked {
                                    if entry.dir {
                                        navigate = Some(entry.path.clone());
                                    } else {
                                        download = Some(entry.clone());
                                    }
                                }
                            }
                        }
                        Some(Err(error)) => {
                            padded_paragraph(ui, fonts, &error, p_danger(), 6.0);
                            if outlined_button(ui, fonts, "Try again", Some(Icon::Refresh), true) {
                                retry = true;
                            }
                        }
                        None => {
                            padded_paragraph(ui, fonts, "Reading the folder…", p_text_muted(), 4.0);
                        }
                    }
                }
            });
        let transfer = {
            let job = self.remote_transfer.lock().unwrap();
            (
                job.active,
                job.file_name.clone(),
                job.received,
                job.total,
            )
        };
        if transfer.0 {
            ui.add_space(8.0);
            let ratio = if transfer.3 > 0 {
                (transfer.2 as f32 / transfer.3 as f32).clamp(0.0, 1.0)
            } else {
                0.0
            };
            ui.add(egui::ProgressBar::new(ratio).show_percentage());
            let line = if transfer.3 > 0 {
                format!(
                    "Downloading {} — {} of {} ({:.0}%)",
                    transfer.1,
                    nexus::local_file_size(transfer.2),
                    nexus::local_file_size(transfer.3),
                    ratio * 100.0
                )
            } else {
                format!(
                    "Downloading {} — {}",
                    transfer.1,
                    nexus::local_file_size(transfer.2)
                )
            };
            padded_paragraph(ui, fonts, &line, p_text_muted(), 4.0);
        }
        if let Some((name, path)) = self.remote_last_saved.clone() {
            ui.add_space(4.0);
            padded_paragraph(
                ui,
                fonts,
                &format!("Saved {name} to {}", path.display()),
                p_text_muted(),
                2.0,
            );
            if compact_button(ui, fonts, &format!("Open {name}"), false, 220.0, true) {
                open_path = Some(path);
            }
        }
        ui.add_space(8.0);
        let close = modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm;
        if let Some(path) = navigate {
            self.remote_path = path;
            self.remote_last_saved = None;
            self.start_remote_list();
            return false;
        }
        if retry {
            self.start_remote_list();
            return false;
        }
        if let Some(entry) = download {
            self.start_remote_download(&entry);
            return false;
        }
        if let Some(path) = open_path {
            open_local_file(&path, self);
            return false;
        }
        close
    }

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
            let mut browse_device: Option<(String, String)> = None;
            let connected: Vec<Device> = self
                .devices
                .iter()
                .filter(|d| d.is_this_device || !d.id.starts_with("example-") || d.online)
                .cloned()
                .collect();
            for device in &connected {
                let online = device.is_this_device || device.online;
                if files_device_row(ui, fonts, device, online) && !device.is_this_device {
                    browse_device = Some((device.id.clone(), device.name.clone()));
                }
            }
            if connected.iter().all(|d| d.is_this_device) {
                padded_paragraph(
                    ui,
                    fonts,
                    "No other device is paired yet. Pair one in Devices to browse it here.",
                    p_text_muted(),
                    4.0,
                );
            }
            if let Some((peer_id, peer_name)) = browse_device {
                self.open_remote_files(&peer_id, &peer_name);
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
                        padded_paragraph(ui, fonts, error, p_text_muted(), 4.0);
                    } else if folder.entries.is_empty() {
                        padded_paragraph(
                            ui,
                            fonts,
                            &format!("Nothing in {} yet.", folder.label),
                            p_text_muted(),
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
                p_text_muted(),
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

    fn open_remote_control(&mut self, device: &Device) {
        self.remote_control = Some(RemoteControlState {
            device_id: device.id.clone(),
            device_name: device.name.clone(),
            dx: 0.0,
            dy: 0.0,
            click: false,
            in_flight: false,
            touching: false,
            unreachable: false,
            last_tick: Instant::now(),
        });
        self.modal = None;
    }

    pub fn remote_control_active(&self) -> bool {
        self.remote_control.is_some()
    }

    /// The Remote trackpad page Flutter opens from a desktop device card.
    /// Hard colours match `lib/ui/trackpad_page.dart` in every theme.
    pub fn show_remote_control(&mut self, ui: &mut egui::Ui, fonts: &Fonts) {
        let Some(mut state) = self.remote_control.take() else {
            return;
        };
        let ctx = ui.ctx().clone();
        let ground = Color32::from_rgb(0x07, 0x08, 0x0A);
        let pad_color = Color32::from_rgb(0x10, 0x12, 0x16);
        let pad_border = Color32::from_rgb(0x25, 0x2A, 0x33);
        let ink = Color32::from_rgb(0xF4, 0xF6, 0xFA);
        let ink_muted = Color32::from_rgb(0x7D, 0x87, 0x98);
        let online = Color32::from_rgb(0x34, 0xD3, 0x99);
        let offline = Color32::from_rgb(0xF8, 0x71, 0x71);
        let mut close = false;
        let mut toast_message: Option<String> = None;
        let file_svc = &self.file_svc;
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(ground))
            .show(ui, |ui| {
                let rect = ui.max_rect();
                let painter = ui.painter().clone();
                let back_rect = Rect::from_min_size(
                    Pos2::new(rect.left() + 8.0, rect.top() + 8.0),
                    egui::vec2(48.0, 48.0),
                );
                let back = ui.interact(back_rect, ui.id().with("remote-back"), Sense::click());
                if back.hovered() {
                    painter.circle_filled(back_rect.center(), 20.0, Color32::from_rgb(0x1B, 0x1E, 0x25));
                }
                let back_lit = crate::dot_halo::paint_burst(
                    &ctx,
                    &painter,
                    back.id,
                    back_rect.center(),
                    24.0,
                    false,
                    back.hovered(),
                    back.clicked(),
                );
                let back_icon_rect = Rect::from_center_size(back_rect.center(), egui::vec2(24.0, 24.0));
                if back_lit {
                    draw_icon_filled(&painter, back_icon_rect, Icon::ArrowBack, crate::dot_halo::halo_color());
                } else {
                    draw_icon(&painter, back_icon_rect, Icon::ArrowBack, ink);
                }
                if back.clicked() {
                    close = true;
                }
                let text_x = rect.left() + 60.0;
                painter.text(
                    Pos2::new(text_x, rect.top() + 9.0),
                    Align2::LEFT_TOP,
                    crate::i18n::tr("Remote"),
                    font(fonts, true, 22.0),
                    ink,
                );
                let status = if state.unreachable {
                    format!("Can't reach {}", state.device_name)
                } else {
                    format!("Sending to {}", state.device_name)
                };
                let status_y = rect.top() + 44.0;
                painter.circle_filled(
                    Pos2::new(text_x + 3.5, status_y),
                    3.5,
                    if state.unreachable { offline } else { online },
                );
                painter.text(
                    Pos2::new(text_x + 14.0, status_y),
                    Align2::LEFT_CENTER,
                    status,
                    font(fonts, false, 12.0),
                    ink_muted,
                );
                let pad = Rect::from_min_max(
                    Pos2::new(rect.left() + 16.0, rect.top() + 68.0),
                    Pos2::new(rect.right() - 16.0, (rect.bottom() - 51.0).max(rect.top() + 88.0)),
                );
                let pad_resp = ui.interact(pad, ui.id().with("remote-pad"), Sense::click_and_drag());
                state.touching = pad_resp.is_pointer_button_down_on() || pad_resp.dragged();
                if pad_resp.dragged() {
                    let delta = pad_resp.drag_delta();
                    state.dx += delta.x as f64;
                    state.dy += delta.y as f64;
                }
                if pad_resp.clicked() {
                    state.click = true;
                }
                painter.rect_filled(pad, CornerRadius::same(28), pad_color);
                painter.rect_stroke(
                    pad,
                    CornerRadius::same(28),
                    Stroke::new(
                        if state.touching { 1.4 } else { 1.0 },
                        if state.touching {
                            Color32::from_rgba_unmultiplied(0x34, 0xD3, 0x99, 140)
                        } else {
                            pad_border
                        },
                    ),
                    egui::StrokeKind::Inside,
                );
                draw_icon(
                    &painter,
                    Rect::from_center_size(
                        Pos2::new(pad.center().x, pad.center().y - 24.0),
                        egui::vec2(34.0, 34.0),
                    ),
                    Icon::TouchApp,
                    Color32::from_rgba_unmultiplied(0x7D, 0x87, 0x98, 140),
                );
                painter.text(
                    Pos2::new(pad.center().x, pad.center().y + 4.0),
                    Align2::CENTER_CENTER,
                    crate::i18n::tr("Drag to move"),
                    font(fonts, true, 15.0),
                    Color32::from_rgba_unmultiplied(0xF4, 0xF6, 0xFA, 184),
                );
                painter.text(
                    Pos2::new(pad.center().x, pad.center().y + 25.0),
                    Align2::CENTER_CENTER,
                    crate::i18n::tr("Tap to click"),
                    font(fonts, false, 12.0),
                    ink_muted,
                );
                painter.text(
                    Pos2::new(rect.center().x, rect.bottom() - 26.0),
                    Align2::CENTER_CENTER,
                    crate::i18n::tr("One finger on the pad moves the pointer. A tap clicks."),
                    font(fonts, false, 12.0),
                    ink_muted,
                );
                let now = Instant::now();
                if now.duration_since(state.last_tick) >= Duration::from_millis(33) {
                    state.last_tick = now;
                    if !state.in_flight {
                        let rdx = state.dx.round();
                        let rdy = state.dy.round();
                        let click = state.click;
                        if click || rdx != 0.0 || rdy != 0.0 {
                            if rdx != 0.0 {
                                state.dx -= rdx;
                            }
                            if rdy != 0.0 {
                                state.dy -= rdy;
                            }
                            state.click = false;
                            if let Some(target) = nexus::peer_transfer_target(&state.device_id) {
                                if file_svc.send_mouse_async(target, rdx, rdy, click) {
                                    state.in_flight = true;
                                }
                            } else {
                                state.unreachable = true;
                                toast_message = Some(format!(
                                    "Can't reach {}. Check it is on this network.",
                                    state.device_name
                                ));
                            }
                        }
                    }
                }
            });
        self.remote_control = if close { None } else { Some(state) };
        if let Some(message) = toast_message {
            self.toast(message);
        }
        self.show_toast(&ctx, fonts);
        ctx.request_repaint_after(Duration::from_millis(33));
    }

    fn devices_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) {
        let add = tab_header(
            ui,
            fonts,
            "Devices",
            Some("Paired directly, over your own network."),
            Some(Icon::Plus),
            "devices-add",
        );
        let mut open_pair_show = add;
        let open_pair_enter: Option<(String, u64)> = None;
        let mut forget: Option<(String, String)> = None;
        let mut pair_again_for: Option<(String, u64)> = None;
        let mut action_clicked: Option<(usize, Device)> = None;
        let mut toggle_pairing: Option<bool> = None;
        let mut toggle_share: Option<bool> = None;
        let mut discover_clicked = false;
        let mut nearby_clicked: Option<(String, u64)> = None;
        let devices = self.devices.clone();
        let total_ram = self.total_ram;
        let pairing = self.settings.pairing_enabled;
        let file_share = self.settings.file_share;
        let discovering = self
            .discover_until
            .map(|until| until > Instant::now())
            .unwrap_or(false);
        let discovery_status = if discovering {
            "Listening on this network for other Nexus devices…".to_string()
        } else {
            self.mesh.nearby_status()
        };
        let nearby: Vec<NearbyDevice> = if self.discover_started {
            self.mesh.nearby_unpaired()
        } else {
            Vec::new()
        };
        let my_platform = self.my_platform();
        let pending_request = self.mesh.pending_permission_request();
        let mut allow_request: Option<PendingPermissionRequest> = None;
        let mut deny_request: Option<PendingPermissionRequest> = None;

        tab_body(ui, "nexus-devices-scroll", |ui| {
            if let Some(request) = &pending_request {
                egui::Frame::new()
                    .fill(p_surface())
                    .corner_radius(CornerRadius::same(14))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(12, 10))
                    .show(ui, |ui| {
                        let title = if request.permissions.len() == 1 {
                            format!(
                                "Allow {} to {}?",
                                request.from_name,
                                permission_phrase(&request.permissions[0], &my_platform)
                            )
                        } else {
                            format!("{} is asking for permissions", request.from_name)
                        };
                        ui.label(
                            egui::RichText::new(title)
                                .font(font(fonts, true, 14.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        for permission in &request.permissions {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(format!(
                                        "{} — {}",
                                        permission_label(permission, &my_platform),
                                        permission_description(permission, &my_platform)
                                    ))
                                    .font(font(fonts, false, 12.5))
                                    .color(p_text_strong()),
                                )
                                .wrap(),
                            );
                        }
                        if !request.reason.trim().is_empty() {
                            padded_paragraph(
                                ui,
                                fonts,
                                &format!("{} asked {}.", request.from_name, request.reason.trim()),
                                p_text_muted(),
                                4.0,
                            );
                        }
                        padded_paragraph(ui, fonts, "Nothing happens until you allow it.", p_text_muted(), 4.0);
                        ui.horizontal(|ui| {
                            if compact_button(ui, fonts, "Allow", true, 120.0, true) {
                                allow_request = Some(request.clone());
                            }
                            ui.add_space(6.0);
                            if compact_button(ui, fonts, "Not now", false, 110.0, true) {
                                deny_request = Some(request.clone());
                            }
                        });
                    });
                ui.add_space(10.0);
            }
            section_label(ui, fonts, "Paired devices", true);
            for device in &devices {
                let online = device.is_this_device || device.online;
                match device_card(ui, fonts, device, online, total_ram) {
                    CardEvent::None => {}
                    CardEvent::Unpair => forget = Some((device.id.clone(), device.name.clone())),
                    CardEvent::PairAgain => {
                        let address = device.addresses.first().cloned().unwrap_or_default();
                        pair_again_for = Some((address, device.port));
                    }
                    CardEvent::Action(index) => {
                        action_clicked = Some((index, device.clone()))
                    }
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
                open_pair_show = true;
            }

            ui.add_space(10.0);
            if outlined_button(
                ui,
                fonts,
                if discovering {
                    "Looking for devices…"
                } else {
                    "Discover nearby devices"
                },
                Some(Icon::Radar),
                !discovering,
            ) {
                discover_clicked = true;
            }
            ui.add_space(8.0);
            padded_paragraph(ui, fonts, &discovery_status, p_text_muted(), 4.0);
            if !nearby.is_empty() {
                section_label(ui, fonts, "Nearby", false);
                for device in &nearby {
                    let subtitle = format!(
                        "{} · {}:{}",
                        platform_word(&device.platform),
                        device.address,
                        device.port
                    );
                    if row_ui(
                        ui,
                        fonts,
                        &device.name,
                        Some(&subtitle),
                        Some(Icon::Radar),
                        Trailing::Chevron,
                        true,
                        false,
                        true,
                    )
                    .clicked
                    {
                        nearby_clicked = Some((device.address.clone(), device.port as u64));
                    }
                    ui.add_space(4.0);
                }
            }
            ui.add_space(20.0);
            padded_paragraph(
                ui,
                fonts,
                "Nothing about these devices is uploaded anywhere. Access between them stops the moment they are out of range.",
                p_text_muted(),
                4.0,
            );
            ui.add_space(12.0);
        });

        if let Some(request) = allow_request {
            let labels = request
                .permissions
                .iter()
                .map(|p| permission_label(p, &my_platform))
                .collect::<Vec<_>>()
                .join(", ");
            match self.mesh.answer_permission_request(&request, true) {
                Ok(()) => self.toast(format!("{} — allowed {labels}", request.from_name)),
                Err(error) => self.notice(
                    "Permissions not saved",
                    format!("Nexus could not write nexus/state.json ({error})."),
                ),
            }
        }
        if let Some(request) = deny_request {
            match self.mesh.answer_permission_request(&request, false) {
                Ok(()) => self.toast(format!("{} — not now", request.from_name)),
                Err(error) => self.notice(
                    "Permissions not saved",
                    format!("Nexus could not write nexus/state.json ({error})."),
                ),
            }
        }
        if discover_clicked {
            self.discover_started = true;
            self.discover_until = Some(Instant::now() + Duration::from_secs(7));
        }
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
        if open_pair_show {
            self.open_pair(false, None);
        }
        if let Some(prefill) = open_pair_enter.or(pair_again_for).or(nearby_clicked) {
            self.open_pair(true, Some(prefill));
        }
        if let Some((index, clicked_device)) = action_clicked {
            let clicked = Some(clicked_device);
            match index {
                0 => {
                    if let Some(device) = clicked {
                        self.modal = Some(Modal::SendPick {
                            device_id: device.id,
                            device_name: device.name,
                        });
                    }
                }
                1 => {
                    if let Some(device) = clicked {
                        match nexus::peer_transfer_target(&device.id) {
                            Some(target) => self.file_svc.ping_async(target),
                            None => self.notice(
                                "Check connection",
                                format!("{} is not paired over the mesh yet.", device.name),
                            ),
                        }
                    }
                }
                _ => {
                    if let Some(device) = clicked {
                        self.open_remote_control(&device);
                    }
                }
            }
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
        // Proactive help lives on this PC and the paired phone can change it
        // over the mesh; re-read those three keys so both screens agree.
        let fresh_proactive = nexus::load_settings();
        self.settings.proactive_help = fresh_proactive.proactive_help;
        self.settings.proactive_quiet_start = fresh_proactive.proactive_quiet_start;
        self.settings.proactive_quiet_end = fresh_proactive.proactive_quiet_end;
        let mut clicked_row: Option<&'static str> = None;
        let mut theme_open = false;
        let mut toggle_iroh: Option<bool> = None;
        let mut toggle_clip: Option<bool> = None;
        let mut toggle_advanced: Option<bool> = None;
        let mut toggle_chat_sync: Option<bool> = None;
        let mut toggle_pc_listen: Option<bool> = None;
        let mut toggle_pc_mic: Option<bool> = None;
        let mut toggle_proactive: Option<bool> = None;
        let mut open_quiet_hours = false;
        let mut open_proactive_log = false;
        let mut open_mic_picker = false;
        let mut open_language_picker = false;
        let mut open_app_language_picker = false;
        let mut gallery_open = false;
        let pc_listen = self.settings.pc_listening;
        let pc_mic = self.settings.pc_microphone;
        let proactive_on = self.settings.proactive_help;
        let proactive_quiet_note = format!(
            "{} — no offers in this time",
            self.proactive_settings().quiet_hours_text()
        );
        let voice_language = self.voice_language.clone();
        let mic_model = crate::recognizer::model_label_for(&voice_language);
        let speech_engine = format!(
            "In use: {}",
            crate::speech::current_engine_label_for(&voice_language)
        );
        let language_label = crate::language::display_label(&voice_language);
        let language_status = crate::language::status_for(&voice_language);
        let language_voice = crate::language::piper_voice_for_tag(&voice_language)
            .map(|spec| {
                if crate::language::piper_voice_ready(spec) {
                    spec.name.to_string()
                } else {
                    format!("{} (not downloaded)", spec.name)
                }
            })
            .unwrap_or_else(|| "no voice yet".to_string());
        let language_note = match &language_status {
            Some(status) => format!("{language_label} — {status}"),
            None => format!("{language_label} — voice {language_voice} · {mic_model}"),
        };
        let app_language = self.app_language.clone();
        let app_language_note = format!(
            "{} — {}",
            crate::language::display_label(&app_language),
            crate::i18n::tr("Used for the text on this PC's screens.")
        );
        let now = Instant::now();
        if self
            .mic_sources_at
            .map(|at| now.duration_since(at) > Duration::from_secs(5))
            .unwrap_or(true)
        {
            self.mic_sources = crate::recognizer::list_input_sources();
            self.mic_sources_at = Some(now);
        }
        let mic_source_id = self.settings.pc_microphone_source.trim().to_string();
        let mic_source_label = if mic_source_id.is_empty() {
            crate::recognizer::AUTO_SOURCE_LABEL.to_string()
        } else {
            self.mic_sources
                .iter()
                .find(|source| source.id == mic_source_id)
                .map(|source| source.label.clone())
                .unwrap_or_else(|| format!("{mic_source_id} (not found — using default)"))
        };
        let iroh = self.settings.iroh_reach;
        let clip = self.settings.clipboard_sync;
        let advanced = self.advanced;
        let chat_sync = self.settings.chat_sync_enabled;
        let split_on = self.settings.split_lab_enabled;
        let discovery_status = self.mesh.discovery_status_line();
        let update_checking = self.update_job.lock().unwrap().active;

        tab_body(ui, "nexus-settings-scroll", |ui| {
            section_label(ui, fonts, "Theme", true);
            let current_theme = active_theme();
            let theme_kind = if BUILT_IN_THEMES.iter().any(|t| t.id == current_theme.id) {
                "built-in"
            } else {
                "custom"
            };
            if theme_row(ui, fonts, current_theme, theme_kind) {
                theme_open = true;
            }
            if row_ui(
                ui,
                fonts,
                "Customization",
                Some("Choose the app icon"),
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
                "Reach this device from anywhere",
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

            section_label(ui, fonts, "Voice", false);
            if row_ui(
                ui,
                fonts,
                "App language",
                Some(&app_language_note),
                Some(Icon::Public),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                open_app_language_picker = true;
            }
            if row_ui(
                ui,
                fonts,
                "Language",
                Some(&language_note),
                Some(Icon::Public),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                open_language_picker = true;
            }
            if row_ui(
                ui,
                fonts,
                "Listen on this PC",
                Some(if pc_listen {
                    "On — simple questions need no wake word. Actions still need Nexus."
                } else {
                    "Off — say Nexus first. Simple questions work for two minutes after a reply."
                }),
                Some(Icon::Audio),
                Trailing::Switch(pc_listen),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_pc_listen = Some(!pc_listen);
            }
            let mic_note = if pc_mic {
                format!("On — {mic_source_label} · tap to choose · {mic_model}")
            } else {
                format!("Off — {mic_source_label} · tap to choose · {mic_model}")
            };
            let mic_row = row_ui(
                ui,
                fonts,
                "Voice microphone on this PC",
                Some(&mic_note),
                Some(Icon::Audio),
                Trailing::Switch(pc_mic),
                false,
                false,
                true,
            );
            if mic_row.clicked {
                if mic_row.switch_clicked {
                    toggle_pc_mic = Some(!pc_mic);
                } else {
                    open_mic_picker = true;
                }
            }
            self.mic_meter.touch(if mic_source_id.is_empty() {
                None
            } else {
                Some(mic_source_id.clone())
            });
            mic_level_row(ui, fonts, self.mic_meter.level(), pc_mic);
            let _ = row_ui(
                ui,
                fonts,
                "Speech engine",
                Some(&speech_engine),
                Some(Icon::Audio),
                Trailing::None,
                false,
                false,
                false,
            );

            section_label(ui, fonts, "Proactive help", false);
            if row_ui(
                ui,
                fonts,
                "Proactive help",
                Some(if proactive_on {
                    "On — offers one short line when you ask a question out loud or a command fails twice. It waits for your yes."
                } else {
                    "Off — Nexus never offers help on its own."
                }),
                Some(Icon::Audio),
                Trailing::Switch(proactive_on),
                false,
                false,
                true,
            )
            .clicked
            {
                toggle_proactive = Some(!proactive_on);
            }
            if row_ui(
                ui,
                fonts,
                "Quiet hours",
                Some(&proactive_quiet_note),
                Some(Icon::Bell),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                open_quiet_hours = true;
            }
            if row_ui(
                ui,
                fonts,
                "Help log",
                Some("See why Nexus spoke"),
                Some(Icon::Doc),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                open_proactive_log = true;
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
            padded_paragraph(ui, fonts, &discovery_status, p_text_muted(), 4.0);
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
                p_text_muted(),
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
                "Server Agent",
                Some("Set up software on a Linux server over SSH"),
                Some(Icon::Dns),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Server Agent");
            }

            section_label(ui, fonts, "This PC", false);
            if row_ui(
                ui,
                fonts,
                "Pair phone",
                Some("Show a code your phone scans — no address to type"),
                Some(Icon::Phone),
                Trailing::Chevron,
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Pair phone");
            }

            section_label(ui, fonts, "AI", false);
            if !models_loaded {
                padded_paragraph(ui, fonts, "Checking this device’s model…", p_text_muted(), 8.0);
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
                ui.add_space(4.0);
                if row_ui(
                    ui,
                    fonts,
                    "Model gallery",
                    Some("See and choose the models installed on this PC"),
                    Some(Icon::Widgets),
                    Trailing::Chevron,
                    false,
                    false,
                    true,
                )
                .clicked
                {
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
            let update_sub = if update_checking {
                "Checking GitHub for the latest release…"
            } else {
                "Download the newest version from GitHub"
            };
            if row_ui(
                ui,
                fonts,
                "Check for updates",
                Some(update_sub),
                Some(Icon::Upload),
                if update_checking { Trailing::Text("Checking…") } else { Trailing::None },
                false,
                false,
                true,
            )
            .clicked
            {
                clicked_row = Some("Check for updates");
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
        if open_mic_picker {
            self.mic_sources = crate::recognizer::list_input_sources();
            self.mic_sources_at = Some(Instant::now());
            self.modal = Some(Modal::Microphone);
        }
        if open_language_picker {
            self.modal = Some(Modal::VoiceLanguage);
        }
        if open_app_language_picker {
            self.modal = Some(Modal::AppLanguage);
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
        if let Some(value) = toggle_pc_listen {
            self.settings.pc_listening = value;
            self.save_state_toggle("pcListening", value);
        }
        if let Some(value) = toggle_pc_mic {
            self.settings.pc_microphone = value;
            self.save_state_toggle("pcMicrophone", value);
        }
        if let Some(value) = toggle_proactive {
            self.settings.proactive_help = value;
            self.save_state_toggle("proactiveHelp", value);
        }
        if open_quiet_hours {
            self.modal = Some(Modal::ProactiveQuiet);
        }
        if open_proactive_log {
            self.modal = Some(Modal::ProactiveLog);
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
                "Customization" => self.modal = Some(Modal::Customization),
                "Privacy" => self.modal = Some(Modal::Privacy),
                "Connections" => {
                    self.connections_revoked = nexus::read_pref_list("connections_revoked");
                    self.modal = Some(Modal::Connections);
                }
                "Peer requests" => self.modal = Some(Modal::PeerRequests),
                "Permissions" => {
                    self.permissions_synced = false;
                    self.modal = Some(Modal::Permissions);
                }
                "Automations" => {
                    self.reload_agents();
                    self.modal = Some(Modal::Automations);
                }
                "Server Agent" => self.modal = Some(Modal::ServerAgent),
                "Send this clipboard" => {
                    if !self.mesh.clipboard_busy() {
                        match mesh::read_local_clipboard() {
                            Some(text) if !text.trim().is_empty() => {
                                self.mesh.send_clipboard_async(text);
                            }
                            _ => {
                                self.toast("Nothing to send — copy some text first.");
                            }
                        }
                    }
                }
                "Check for updates" => {
                    let start = {
                        let mut job = self.update_job.lock().unwrap();
                        if job.active {
                            false
                        } else {
                            job.active = true;
                            job.result = None;
                            true
                        }
                    };
                    if start {
                        let job = self.update_job.clone();
                        std::thread::spawn(move || {
                            let result = updater::check_for_update(NEXUS_VERSION);
                            let mut guard = job.lock().unwrap();
                            guard.active = false;
                            guard.result = Some(result);
                        });
                    }
                }
                "Pair phone" => self.open_pair(false, None),
                _ => {}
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
        let mut download_clicked = false;
        let run_busy = self.split_job.lock().unwrap().active;
        let (dl_active, dl_progress) = {
            let job = self.download_job.lock().unwrap();
            (job.active, job.progress)
        };
        let core_line = match nexus::resolve_nexus_core() {
            Some(_) => "Local bridge found. The reference split runs through the real core process on this PC.".to_string(),
            None => "Local bridge not found. Set NEXUS_CORE_BIN to the nexus-core binary.".to_string(),
        };
        let present = splitlab::llama_model_present();
        let last_line = self.last_split_line.clone();
        let last_run = self.last_split_run.clone();
        let last_gate = self.last_gate.clone();
        let download_result = self.download_result.clone();

        tab_body(ui, "nexus-split-scroll", |ui| {
            ui.add_space(8.0);
            if row_ui(
                ui,
                fonts,
                "Enable model split lab",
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
            padded_paragraph(ui, fonts, &core_line, p_text_muted(), 8.0);

            section_label(ui, fonts, "Paired device (PC stage)", false);
            if peers.is_empty() {
                padded_paragraph(ui, fonts, "No paired devices yet. Pair a device first.", p_text_muted(), 8.0);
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
            let can_run = enabled && !run_busy;
            let run_label = if run_busy { "Running reference split…" } else { "Run reference split" };
            if filled_button(ui, fonts, run_label, Some(Icon::Play), 44.0, can_run) {
                run_clicked = true;
            }
            if !enabled {
                padded_paragraph(ui, fonts, "Turn on the lab above to run the reference split.", p_text_muted(), 8.0);
            }

            section_label(ui, fonts, "Local measurements", false);
            if let Some(run) = &last_run {
                padded_paragraph(
                    ui,
                    fonts,
                    &format!(
                        "Prepare {} ms · prefill {} ms · steps {} ms · total {} ms · PC alone {} ms",
                        run.prepare_ms,
                        run.prefill_ms,
                        run.step_rtts.iter().sum::<u64>(),
                        run.total_ms,
                        run.pc_ms
                    ),
                    p_text_muted(),
                    4.0,
                );
            }
            match &last_line {
                Some(line) => padded_paragraph(ui, fonts, line, p_text_strong(), 4.0),
                None => padded_paragraph(
                    ui,
                    fonts,
                    "No local measurements yet — the reference split has not run on this PC.",
                    p_text_muted(),
                    4.0,
                ),
            }

            section_label(ui, fonts, "Gate before real chat", false);
            match &last_gate {
                Some(gate) => padded_paragraph(
                    ui,
                    fonts,
                    &format!(
                        "{} — {} · split {} ms · PC alone {} ms · failure rate {:.0}%",
                        if gate.promote { "Promote candidate" } else { "Keep Phase A" },
                        gate.reason,
                        gate.split_total_ms,
                        gate.pc_only_ms
                            .map(|ms| format!("{ms} ms"))
                            .unwrap_or_else(|| "not set".to_string()),
                        gate.failure_rate * 100.0
                    ),
                    p_text_muted(),
                    4.0,
                ),
                None => padded_paragraph(
                    ui,
                    fonts,
                    "No gate result yet. Phase A stays the only chat path.",
                    p_text_muted(),
                    4.0,
                ),
            }

            section_label(ui, fonts, "Llama 3.2 1B split", false);
            padded_paragraph(
                ui,
                fonts,
                "Paired device: embedding + layers 0–7 · This PC: layers 8–15, output + sampling.",
                p_text_muted(),
                4.0,
            );
            padded_paragraph(
                ui,
                fonts,
                if present {
                    "Llama 3.2 1B Q4_K_M is ready on this device (771 MB)."
                } else {
                    "Llama 3.2 1B Q4_K_M is not on this device yet (771 MB)."
                },
                p_text_muted(),
                4.0,
            );
            if dl_active {
                ui.add(egui::ProgressBar::new(dl_progress).show_percentage());
                padded_paragraph(
                    ui,
                    fonts,
                    &format!("Downloading… {}%", (dl_progress * 100.0).floor()),
                    p_text_muted(),
                    4.0,
                );
            }
            if !present {
                if let Some(Err(error)) = &download_result {
                    padded_paragraph(ui, fonts, error, p_danger(), 4.0);
                }
                if let Some(Ok(message)) = &download_result {
                    padded_paragraph(ui, fonts, message, p_online(), 4.0);
                }
                ui.add_space(8.0);
                if outlined_button(
                    ui,
                    fonts,
                    "Download Llama 3.2 1B",
                    Some(Icon::Upload),
                    !dl_active,
                ) {
                    download_clicked = true;
                }
            }
            ui.add_space(12.0);
        });

        if let Some(value) = toggle {
            self.settings.split_lab_enabled = value;
            self.save_state_toggle("splitLabEnabled", value);
        }
        if let Some(peer) = select_peer {
            let _ = nexus::write_pref_string("nexus.splitPeer", &peer);
            self.split_peer = Some(peer);
        }
        if run_clicked {
            splitlab::start_reference(self.split_job.clone());
        }
        if download_clicked {
            self.download_result = None;
            splitlab::start_download(self.download_job.clone());
        }
    }

    // -----------------------------------------------------------------------
    // Real settings dialogs
    // -----------------------------------------------------------------------

    fn modal_title(ui: &mut egui::Ui, fonts: &Fonts, title: &str, subtitle: Option<&str>) {
        ui.label(
            egui::RichText::new(title)
                .font(font(fonts, true, 18.0))
                .color(p_text_strong()),
        );
        if let Some(sub) = subtitle {
            ui.add_space(2.0);
            ui.add(
                egui::Label::new(
                    egui::RichText::new(sub)
                        .font(font(fonts, false, 12.5))
                        .color(p_text_muted()),
                )
                .wrap(),
            );
        }
        ui.add_space(10.0);
    }

    fn customization_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Customization", None);
        section_label(ui, fonts, "Launcher icon", true);
        let label = mode_label(&self.icon_mode);
        if row_ui(
            ui,
            fonts,
            "App icon",
            Some("Light, Dark or Auto — the launcher mark switches on Android."),
            Some(Icon::Widgets),
            Trailing::Text(label),
            false,
            false,
            true,
        )
        .clicked
        {
            self.modal = Some(Modal::IconPicker);
            return false;
        }
        ui.add_space(12.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn icon_picker_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "App icon", None);
        for (token, label, meaning) in [
            ("light", "Light", "Always the light mark."),
            ("dark", "Dark", "Always the dark mark."),
            ("auto", "Auto", "Follows the system theme."),
        ] {
            let selected = self.icon_mode == token;
            if row_ui(
                ui,
                fonts,
                label,
                Some(meaning),
                None,
                if selected { Trailing::Text("Selected") } else { Trailing::None },
                selected,
                false,
                true,
            )
            .clicked
            {
                match nexus::write_pref_string("icon_mode", token) {
                    Ok(()) => {
                        self.icon_mode = token.to_string();
                        self.toast("Saved — the launcher mark switches on Android");
                    }
                    Err(error) => {
                        self.modal = Some(Modal::Notice {
                            title: "Icon not switched".to_string(),
                            body: format!("Icon not switched: {error}"),
                        });
                        return false;
                    }
                }
                self.modal = Some(Modal::Customization);
                return false;
            }
        }
        ui.add_space(12.0);
        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
            self.modal = Some(Modal::Customization);
            return false;
        }
        false
    }

    fn privacy_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Privacy policy", Some("What happens to your data."));
        for part in PRIVACY_POLICY.split("\n\n") {
            ui.add(
                egui::Label::new(
                    egui::RichText::new(part)
                        .font(font(fonts, false, 13.0))
                        .color(p_text_strong()),
                )
                .wrap(),
            );
            ui.add_space(10.0);
        }
        ui.add_space(10.0);
        if ui.button("Delete local data").clicked() {
            match crate::proactive::erase_local_storage() {
                Ok(()) => self.toast("Local chats, memory, attachments, logs and temporary files deleted.".to_string()),
                Err(error) => self.toast(error),
            }
        }
        ui.add_space(6.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn connections_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Connections", None);
        padded_paragraph(
            ui,
            fonts,
            "Nexus can reach three systems. Revoke one and every action it covers stops — the instant ones included.",
            p_text_muted(),
            0.0,
        );
        ui.add_space(8.0);
        let mut toggle: Option<&'static str> = None;
        egui::ScrollArea::vertical()
            .id_salt("connections-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 430.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 430.0))
            .show(ui, |ui| {
                section_label(ui, fonts, "Connectors", true);
                for connector in &CONNECTORS {
                    let revoked = self.connections_revoked.iter().any(|id| id == connector.id);
                    let frame = egui::Frame::new()
                        .fill(p_raised().gamma_multiply(0.35))
                        .corner_radius(CornerRadius::same(12))
                        .inner_margin(Margin::symmetric(10, 8));
                    frame.show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.label(
                            egui::RichText::new(connector.name)
                                .font(font(fonts, true, 14.5))
                                .color(p_text_strong()),
                        );
                        ui.label(
                            egui::RichText::new(connector.summary)
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                        );
                        for permission in connector.permissions {
                            ui.label(
                                egui::RichText::new(format!("• {permission}"))
                                    .font(font(fonts, false, 12.0))
                                    .color(if revoked { p_danger() } else { p_text_muted() }),
                            );
                        }
                        ui.add_space(4.0);
                        let label = if revoked { "Restore" } else { "Revoke" };
                        if modal_action_row(
                            ui,
                            fonts,
                            label,
                            if revoked { Icon::Check } else { Icon::LinkOff },
                            if revoked { p_accent() } else { p_danger() },
                        ) {
                            toggle = Some(connector.id);
                        }
                    });
                    ui.add_space(8.0);
                }
                section_label(ui, fonts, "Recent activity", false);
                padded_paragraph(
                    ui,
                    fonts,
                    "The last 10 things Nexus did to this phone, newest first. Kept in memory, gone when the app closes.",
                    p_text_muted(),
                    0.0,
                );
                ui.add_space(8.0);
                let _ = row_ui(
                    ui,
                    fonts,
                    "No actions yet",
                    Some("Ask for the torch, a timer or the next track — whatever Nexus runs is listed here."),
                                                Some(Icon::Info),
                    Trailing::None,
                    false,
                    false,
                    false,
                );
            });
        if let Some(id) = toggle {
            if let Some(connector) = CONNECTORS.iter().find(|c| c.id == id) {
                let was_revoked = self.connections_revoked.iter().any(|r| r == id);
                let mut updated = self.connections_revoked.clone();
                if was_revoked {
                    updated.retain(|r| r != id);
                } else if !updated.iter().any(|r| r == id) {
                    updated.push(id.to_string());
                }
                match nexus::write_pref_list("connections_revoked", &updated) {
                    Ok(()) => {
                        self.connections_revoked = updated;
                        if was_revoked {
                            self.toast(format!("{} restored.", connector.name));
                        } else {
                            self.toast(format!(
                                "{} revoked. Nexus cannot use it until you restore it.",
                                connector.name
                            ));
                        }
                    }
                    Err(error) => {
                        self.modal = Some(Modal::Notice {
                            title: "Setting not saved".to_string(),
                            body: format!("Nexus could not write shared_preferences.json ({error})."),
                        });
                        return false;
                    }
                }
            }
        }
        ui.add_space(10.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn peer_requests_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Peer requests", Some(PEER_REQUESTS_EXPLAINER));
        let map = nexus::read_state_setting_object("agentPolicy");
        let mut change: Option<(&str, &str)> = None;
        egui::ScrollArea::vertical()
            .id_salt("peer-requests-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 470.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 470.0))
            .show(ui, |ui| {
                for (action, title) in CAPABILITIES {
                    let stored = map
                        .get(action)
                        .and_then(|v| v.as_str())
                        .unwrap_or("ask");
                    let (label, explain) = policy_text(stored);
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.allocate_ui_with_layout(
                            egui::vec2((ui.available_width() - 150.0).max(120.0), 0.0),
                            Layout::top_down(egui::Align::Min),
                            |ui| {
                                ui.label(
                                    egui::RichText::new(title)
                                        .font(font(fonts, true, 14.0))
                                        .color(p_text_strong()),
                                );
                                ui.add(
                                    egui::Label::new(
                                        egui::RichText::new(explain)
                                            .font(font(fonts, false, 11.5))
                                            .color(p_text_muted()),
                                    )
                                    .wrap(),
                                );
                            },
                        );
                        egui::ComboBox::from_id_salt(("peer-policy", action))
                            .selected_text(label)
                            .width(130.0)
                            .show_ui(ui, |ui| {
                                for choice in ["ask", "auto", "deny"] {
                                    let (choice_label, _) = policy_text(choice);
                                    if ui.selectable_label(stored == choice, choice_label).clicked() {
                                        change = Some((action, choice));
                                    }
                                }
                            });
                    });
                    ui.separator();
                }
            });
        if let Some((action, policy)) = change {
            if let Err(error) = nexus::update_state_setting_object("agentPolicy", |updated| {
                updated.insert(
                    action.to_string(),
                    serde_json::Value::String(policy.to_string()),
                );
            }) {
                self.modal = Some(Modal::Notice {
                    title: "Setting not saved".to_string(),
                    body: format!("Nexus could not write nexus/state.json ({error})."),
                });
                return false;
            }
        }
        ui.add_space(10.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn permissions_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Permissions", None);
        let peers: Vec<(String, String, String)> = self
            .devices
            .iter()
            .filter(|d| !d.is_this_device)
            .map(|d| (d.id.clone(), d.name.clone(), d.platform.clone()))
            .collect();
        if !self.permissions_synced {
            for (id, _, _) in &peers {
                self.mesh.request_permission_state(id);
            }
            self.permissions_synced = true;
        }
        let my_platform = self.my_platform();
        let device_map = nexus::read_state_setting_object("devicePermissions");
        let peer_map = nexus::read_state_setting_object("peerPermissions");
        let mut toggle: Option<(String, &str)> = None;
        let mut ask: Option<(String, String, String)> = None;
        egui::ScrollArea::vertical()
            .id_salt("permissions-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 480.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 480.0))
            .show(ui, |ui| {
                if peers.is_empty() {
                    padded_paragraph(ui, fonts, "No paired devices yet.", p_text_muted(), 0.0);
                }
                for (id, name, peer_platform) in &peers {
                    let granted = string_set(device_map.get(id));
                    let peer_grants = string_set(peer_map.get(id));
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(name)
                            .font(font(fonts, true, 15.0))
                            .color(p_text_strong()),
                    );
                    ui.label(
                        egui::RichText::new(format!("What {name} may do here"))
                            .font(font(fonts, false, 12.0))
                            .color(p_text_muted()),
                    );
                    ui.add_space(4.0);
                    for permission in PERMISSIONS {
                        let is_on = granted.iter().any(|p| p == permission);
                        if row_ui(
                            ui,
                            fonts,
                            permission_label(permission, &my_platform),
                            Some(permission_description(permission, &my_platform)),
                            None,
                            Trailing::Switch(is_on),
                            false,
                            false,
                            true,
                        )
                        .clicked
                        {
                            toggle = Some((id.clone(), permission));
                        }
                    }
                    ui.add_space(6.0);
                    ui.separator();
                    ui.label(
                        egui::RichText::new(format!("What {name} lets you do there"))
                            .font(font(fonts, true, 12.0))
                            .color(p_text_muted()),
                    );
                    let ordered: Vec<&str> = PERMISSIONS
                        .iter()
                        .copied()
                        .filter(|p| peer_grants.iter().any(|g| g == p))
                        .collect();
                    if ordered.is_empty() {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Nothing granted yet."))
                                .font(font(fonts, false, 12.0))
                                .color(p_text_muted()),
                        );
                    } else {
                        for permission in ordered {
                            ui.horizontal(|ui| {
                                let (icon_rect, _) = ui.allocate_exact_size(
                                    egui::vec2(14.0, 14.0),
                                    egui::Sense::hover(),
                                );
                                draw_icon(ui.painter(), icon_rect, Icon::Check, p_online());
                                ui.label(
                                    egui::RichText::new(permission_label(permission, peer_platform))
                                        .font(font(fonts, false, 12.0))
                                        .color(p_online()),
                                );
                            });
                        }
                    }
                    ui.add_space(4.0);
                    for permission in PERMISSIONS {
                        if !peer_grants.iter().any(|g| g == permission) {
                            let label = format!(
                                "Ask for {}",
                                permission_label(permission, peer_platform).to_lowercase()
                            );
                            if outlined_button(ui, fonts, &label, None, true) {
                                ask = Some((id.clone(), permission.to_string(), name.clone()));
                            }
                        }
                    }
                    ui.add_space(10.0);
                }
            });
        if let Some((peer_id, permission)) = toggle {
            let peer_key = peer_id.clone();
            let result = nexus::update_state_setting_object("devicePermissions", |all| {
                let mut set: BTreeSet<String> = string_set(all.get(&peer_key)).into_iter().collect();
                if !set.remove(permission) {
                    set.insert(permission.to_string());
                }
                let names: Vec<String> = set.into_iter().collect();
                all.insert(peer_key.clone(), serde_json::json!(names));
            });
            if let Err(error) = result {
                self.modal = Some(Modal::Notice {
                    title: "Setting not saved".to_string(),
                    body: format!("Nexus could not write nexus/state.json ({error})."),
                });
                return false;
            }
            self.mesh.notify_permission_state(&peer_id);
        }
        if let Some((peer_id, permission, peer_name)) = ask {
            let sent = self
                .mesh
                .request_permission(&peer_id, &permission, "you asked again from Permissions");
            if sent {
                self.toast(format!(
                    "Asked {peer_name} to allow {}.",
                    permission_label(&permission, &my_platform)
                ));
            } else {
                self.toast(format!("Could not reach {peer_name} to ask."));
            }
        }
        ui.add_space(10.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn reload_agents(&mut self) {
        self.agents = load_agents();
    }

    fn automations_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        let count = self.agents.len();
        let running = self
            .agents
            .iter()
            .filter(|a| a.status == "running")
            .count();
        let subtitle = if count == 0 {
            "Give one a job and the hours to do it in".to_string()
        } else {
            format!(
                "{} {} · {}",
                count,
                if count == 1 { "automation" } else { "automations" },
                if running == 0 {
                    "none running".to_string()
                } else {
                    format!("{running} running")
                }
            )
        };
        Self::modal_title(ui, fonts, "Automations", Some(&subtitle));
        let mut open_new = false;
        let mut close = false;
        let mut halt_clicked = false;
        let mut resume_clicked = false;
        let mut toggle_status: Option<String> = None;
        let mut delete_agent: Option<String> = None;
        let mut run_now: Option<String> = None;
        let agents = self.agents.clone();
        let halted = self.agents_halted;
        let active_run = self.agent_job.lock().unwrap().active.clone();
        egui::ScrollArea::vertical()
            .id_salt("automations-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 440.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 440.0))
            .show(ui, |ui| {
                if halted {
                    let frame = egui::Frame::new()
                        .fill(p_raised().gamma_multiply(0.45))
                        .corner_radius(CornerRadius::same(12))
                        .inner_margin(Margin::symmetric(10, 8));
                    frame.show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Everything is halted"))
                                .font(font(fonts, true, 14.5))
                                .color(p_text_strong()),
                        );
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(
                                    "No automation will start, on a schedule or by hand, until you resume them.",
                                )
                                .font(font(fonts, false, 12.0))
                                .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(6.0);
                        if outlined_button(ui, fonts, "Resume", None, true) {
                            resume_clicked = true;
                        }
                    });
                    ui.add_space(8.0);
                }
                if agents.is_empty() {
                    padded_paragraph(
                        ui,
                        fonts,
                        "No automations yet. Give one a job, the hours to run it, and the tools it may use.",
                        p_text_muted(),
                        0.0,
                    );
                }
                for agent in &agents {
                    let frame = egui::Frame::new()
                        .fill(p_raised().gamma_multiply(0.32))
                        .corner_radius(CornerRadius::same(12))
                        .inner_margin(Margin::symmetric(10, 8));
                    frame.show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.label(
                            egui::RichText::new(&agent.name)
                                .font(font(fonts, true, 15.0))
                                .color(p_text_strong()),
                        );
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(&agent.goal)
                                    .font(font(fonts, false, 12.5))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(format!(
                                "Stands: {}",
                                status_label(&agent.status)
                            ))
                            .font(font(fonts, false, 12.0))
                            .color(p_text_muted()),
                        );
                        ui.label(
                            egui::RichText::new(format!(
                                "Runs: {}",
                                match &agent.schedule {
                                    Some(schedule) if schedule_valid(schedule) => schedule.clone(),
                                    _ => "Only when you run it".to_string(),
                                }
                            ))
                            .font(font(fonts, false, 12.0))
                            .color(p_text_muted()),
                        );
                        ui.label(
                            egui::RichText::new(format!(
                                "May do on its own: {}",
                                approval_label(&agent.approval)
                            ))
                            .font(font(fonts, false, 12.0))
                            .color(p_text_muted()),
                        );
                        ui.label(
                            egui::RichText::new(format!(
                                "Last run: {}",
                                when_line(agent.last_run_at.as_deref())
                            ))
                            .font(font(fonts, false, 12.0))
                            .color(p_text_muted()),
                        );
                        if !agent.last_result.trim().is_empty() {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(&agent.last_result)
                                        .font(font(fonts, false, 12.0))
                                        .color(p_text_muted()),
                                )
                                .wrap(),
                            );
                        }
                        if halted {
                            ui.label(
                                egui::RichText::new(
                                    "Everything is halted, so nothing will run until you resume.",
                                )
                                .font(font(fonts, false, 12.0))
                                .color(p_danger()),
                            );
                        }
                        ui.add_space(6.0);
                        let running_now = agent.status == "running";
                        if active_run.as_deref() == Some(agent.name.as_str()) {
                            ui.horizontal(|ui| {
                                ui.add(egui::Spinner::new().size(16.0));
                                ui.label(
                                    egui::RichText::new(crate::i18n::tr("Running…"))
                                        .font(font(fonts, true, 13.0))
                                        .color(p_text_muted()),
                                );
                            });
                        } else if filled_button(
                            ui,
                            fonts,
                            "Run now",
                            Some(Icon::Play),
                            38.0,
                            !halted && active_run.is_none(),
                        ) {
                            run_now = Some(agent.name.clone());
                        }
                        ui.add_space(4.0);
                        let label = if running_now {
                            "Pause it"
                        } else {
                            "Start on its schedule"
                        };
                        if outlined_button(ui, fonts, label, None, true) {
                            toggle_status = Some(agent.name.clone());
                        }
                        ui.add_space(2.0);
                        if modal_action_row(
                            ui,
                            fonts,
                            "Delete automation",
                            Icon::LinkOff,
                            p_danger(),
                        ) {
                            delete_agent = Some(agent.name.clone());
                        }
                    });
                    ui.add_space(8.0);
                }
                ui.add_space(4.0);
                if outlined_button(ui, fonts, "New automation", Some(Icon::Plus), true) {
                    open_new = true;
                }
                if !halted && !agents.is_empty() {
                    ui.add_space(6.0);
                    if modal_action_row(ui, fonts, "Halt all", Icon::Lock, p_danger()) {
                        halt_clicked = true;
                    }
                }
            });
        if open_new {
            self.agent_form = AgentForm::new();
            self.modal = Some(Modal::NewAutomation);
            return false;
        }
        if resume_clicked {
            self.agents_halted = false;
        }
        if halt_clicked {
            self.modal = Some(Modal::ConfirmHaltAll);
            return false;
        }
        if let Some(name) = run_now {
            if let Some(agent) = self.agents.iter().find(|a| a.name == name).cloned() {
                let start = {
                    let mut job = self.agent_job.lock().unwrap();
                    if job.active.is_some() {
                        false
                    } else {
                        job.active = Some(name.clone());
                        job.result = None;
                        true
                    }
                };
                if start {
                    let job = self.agent_job.clone();
                    std::thread::spawn(move || {
                        let outcome = agent_runner::run_agent(&agent.goal, &agent.tools, &agent.approval);
                        let mut guard = job.lock().unwrap();
                        guard.result = Some((name, outcome.ok, outcome.said));
                    });
                }
            }
            return false;
        }
        if let Some(name) = toggle_status {
            if let Some(agent) = self.agents.iter_mut().find(|a| a.name == name) {
                agent.status = if agent.status == "running" {
                    "paused".to_string()
                } else {
                    "running".to_string()
                };
            }
            if let Err(error) = save_agents(&self.agents) {
                self.notice(
                    "Automation not saved",
                    format!("Nexus could not write agents.json ({error})."),
                );
                return false;
            }
        }
        if let Some(name) = delete_agent {
            self.modal = Some(Modal::ConfirmDeleteAgent { name });
            return false;
        }
        ui.add_space(10.0);
        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
            close = true;
        }
        close
    }

    fn new_automation_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(
            ui,
            fonts,
            "New automation",
            Some("Name it, say what it does, and choose the tools it may use."),
        );
        egui::ScrollArea::vertical()
            .id_salt("new-automation-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 400.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(180.0, 400.0))
            .show(ui, |ui| {
                pair_field(ui, fonts, "Name", "Wi-Fi check", &mut self.agent_form.name, AGENT_NAME_MAX);
                ui.label(
                    egui::RichText::new(crate::i18n::tr("What should it do?"))
                        .font(font(fonts, true, 12.0))
                        .color(p_text_muted()),
                );
                egui::Frame::new()
                    .fill(p_raised().gamma_multiply(0.45))
                    .corner_radius(CornerRadius::same(10))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(10, 7))
                    .show(ui, |ui| {
                        ui.add(
                            egui::TextEdit::multiline(&mut self.agent_form.goal)
                                .hint_text(crate::i18n::tr("Check my Wi-Fi signal and speed"))
                                .font(font(fonts, false, 13.0))
                                .text_color(p_text_strong())
                                .frame(egui::Frame::NONE)
                                .desired_width(f32::INFINITY)
                                .desired_rows(2)
                                .char_limit(AGENT_GOAL_MAX),
                        );
                    });
                ui.add_space(4.0);
                pair_field(
                    ui,
                    fonts,
                    "When may it run?",
                    "9:00-18:00 on weekdays",
                    &mut self.agent_form.schedule,
                    AGENT_SCHEDULE_MAX,
                );
                section_label(ui, fonts, "May do on its own", false);
                let approval_label = approval_label(&self.agent_form.approval);
                egui::ComboBox::from_id_salt("agent-approval")
                    .selected_text(approval_label)
                    .width(ui.available_width())
                    .show_ui(ui, |ui| {
                        for (name, label) in APPROVAL_POLICIES {
                            if ui
                                .selectable_label(self.agent_form.approval == name, label)
                                .clicked()
                            {
                                self.agent_form.approval = name.to_string();
                            }
                        }
                    });
                section_label(ui, fonts, "Tools it may use", false);
                for tool in &AGENT_TOOLS {
                    let on = self.agent_form.tools.iter().any(|t| t == tool.name);
                    let title = tool.name.replace('_', " ");
                    let subtitle = format!("{} · {} risk", tool.description, tool.level);
                    if row_ui(
                        ui,
                        fonts,
                        &title,
                        Some(&subtitle),
                        None,
                        Trailing::Switch(on),
                        false,
                        false,
                        true,
                    )
                    .clicked
                    {
                        if on {
                            self.agent_form.tools.retain(|t| t != tool.name);
                        } else {
                            self.agent_form.tools.push(tool.name.to_string());
                        }
                    }
                }
            });
        if let Some(error) = &self.agent_form.error {
            ui.add_space(6.0);
            ui.add(
                egui::Label::new(
                    egui::RichText::new(error)
                        .font(font(fonts, false, 12.5))
                        .color(p_danger()),
                )
                .wrap(),
            );
        }
        ui.add_space(6.0);
        match modal_buttons(ui, fonts, "Create automation", false, Some("Cancel")) {
            ModalChoice::Cancel => {
                self.modal = Some(Modal::Automations);
                return false;
            }
            ModalChoice::Confirm => {
                let form = &mut self.agent_form;
                let name = form.name.trim().to_string();
                let goal = form.goal.trim().to_string();
                let schedule = form.schedule.trim().to_string();
                let problem = if name.is_empty() {
                    Some("Give the automation a name.".to_string())
                } else if name.chars().count() > AGENT_NAME_MAX {
                    Some(format!("Keep the automation name under {AGENT_NAME_MAX} characters."))
                } else if self.agents.iter().any(|a| a.name == name) {
                    Some(format!("There is already an automation called “{name}”."))
                } else if goal.is_empty() {
                    Some("Say what it should do.".to_string())
                } else if goal.chars().count() > AGENT_GOAL_MAX {
                    Some(format!("Keep the goal under {AGENT_GOAL_MAX} characters."))
                } else if schedule.chars().count() > AGENT_SCHEDULE_MAX {
                    Some(format!("Keep the hours under {AGENT_SCHEDULE_MAX} characters."))
                } else if !schedule.is_empty() && !schedule_valid(&schedule) {
                    Some("Write the hours as 9:00-18:00, or leave the field empty.".to_string())
                } else if form.tools.is_empty() {
                    Some("Choose at least one tool it may use.".to_string())
                } else {
                    None
                };
                if let Some(problem) = problem {
                    form.error = Some(problem);
                    return false;
                }
                form.error = None;
                let mut tools = form.tools.clone();
                tools.sort();
                let agent = AgentDef {
                    name,
                    goal,
                    tools,
                    schedule: if schedule.is_empty() {
                        None
                    } else {
                        Some(schedule)
                    },
                    approval: form.approval.clone(),
                    status: "stopped".to_string(),
                    last_run_at: None,
                    last_result: String::new(),
                };
                self.agents.push(agent);
                if let Err(error) = save_agents(&self.agents) {
                    self.notice(
                        "Automation not saved",
                        format!("Nexus could not write agents.json ({error})."),
                    );
                    return false;
                }
                self.modal = Some(Modal::Automations);
                return false;
            }
            ModalChoice::None => {}
        }
        false
    }

    fn confirm_delete_agent_ui(
        &mut self,
        ui: &mut egui::Ui,
        fonts: &Fonts,
        name: &str,
    ) -> bool {
        Self::modal_title(ui, fonts, &format!("Delete {name}?"), None);
        padded_paragraph(
            ui,
            fonts,
            "Its definition and schedule are removed from this PC. Its log lines stay.",
            p_text_muted(),
            0.0,
        );
        ui.add_space(10.0);
        match modal_buttons(ui, fonts, "Delete automation", true, Some("Cancel")) {
            ModalChoice::Confirm => {
                self.agents.retain(|a| a.name != name);
                if let Err(error) = save_agents(&self.agents) {
                    self.notice(
                        "Automation not deleted",
                        format!("Nexus could not write agents.json ({error})."),
                    );
                } else {
                    self.modal = Some(Modal::Automations);
                }
                false
            }
            ModalChoice::Cancel => {
                self.modal = Some(Modal::Automations);
                false
            }
            ModalChoice::None => false,
        }
    }

    fn confirm_halt_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        Self::modal_title(ui, fonts, "Halt all automations?", None);
        padded_paragraph(
            ui,
            fonts,
            "Nothing new will start, and a run already working stops before its next step. Nothing already done is undone.",
            p_text_muted(),
            0.0,
        );
        ui.add_space(10.0);
        match modal_buttons(ui, fonts, "Halt all", true, Some("Cancel")) {
            ModalChoice::Confirm => {
                self.agents_halted = true;
                self.modal = Some(Modal::Automations);
                false
            }
            ModalChoice::Cancel => {
                self.modal = Some(Modal::Automations);
                false
            }
            ModalChoice::None => false,
        }
    }

    fn server_agent_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        let (active, exploring, lines, status, show_terminal, report) = {
            let job = self.server_job.lock().unwrap();
            (
                job.active,
                job.exploring,
                job.lines.clone(),
                job.status.clone(),
                job.show_terminal,
                job.report.as_ref().map(|r| {
                    (
                        r.label.clone(),
                        r.summary.clone(),
                        r.summary_error.clone(),
                    )
                }),
            )
        };
        Self::modal_title(
            ui,
            fonts,
            "Server Agent",
            Some("Nexus can set up software on a Linux server you already own, over SSH."),
        );
        let mut explore_clicked = false;
        let mut playbook_clicked = false;
        let mut submit_composer = false;
        let mut set_terminal: Option<bool> = None;
        egui::ScrollArea::vertical()
            .id_salt("server-agent-scroll")
            .max_height((ui.ctx().content_rect().height() - 260.0).clamp(200.0, 500.0))
            .min_scrolled_height((ui.ctx().content_rect().height() - 260.0).clamp(200.0, 500.0))
            .show(ui, |ui| {
                pair_field(
                    ui,
                    fonts,
                    "Address",
                    "192.168.1.20 or host:22",
                    &mut self.server_addr,
                    SERVER_ADDRESS_MAX,
                );
                pair_field(ui, fonts, "Username", "ubuntu", &mut self.server_user, SERVER_USER_MAX);
                ui.label(
                    egui::RichText::new(crate::i18n::tr("Password"))
                        .font(font(fonts, true, 12.0))
                        .color(p_text_muted()),
                );
                egui::Frame::new()
                    .fill(p_raised().gamma_multiply(0.45))
                    .corner_radius(CornerRadius::same(10))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(10, 7))
                    .show(ui, |ui| {
                        ui.add(
                            egui::TextEdit::singleline(&mut self.server_password)
                                .password(true)
                                .hint_text(crate::i18n::tr("Kept in memory only"))
                                .font(font(fonts, false, 14.0))
                                .text_color(p_text_strong())
                                .frame(egui::Frame::NONE)
                                .desired_width(f32::INFINITY)
                                .char_limit(SERVER_PASSWORD_MAX),
                        );
                    });
                ui.add_space(8.0);
                if outlined_button(
                    ui,
                    fonts,
                    if exploring { "Exploring…" } else { "Explore server" },
                    Some(Icon::Radar),
                    !active && !exploring,
                ) {
                    explore_clicked = true;
                }
                padded_paragraph(
                    ui,
                    fonts,
                    "Explore is read-only: it asks the server about its CPU, memory, disks, USB, Docker and GPU, and changes nothing.",
                    p_text_muted(),
                    4.0,
                );
                section_label(ui, fonts, "Playbooks", false);
                if row_ui(
                    ui,
                    fonts,
                    server_agent::PLAYBOOK_TITLE,
                    Some(server_agent::PLAYBOOK_DESCRIPTION),
                    Some(Icon::Dns),
                    Trailing::Chevron,
                    false,
                    false,
                    !active && !exploring,
                )
                .clicked
                {
                    playbook_clicked = true;
                }
                section_label(ui, fonts, "Output", false);
                ui.horizontal(|ui| {
                    if pair_tab(ui, fonts, "Summary", !show_terminal) {
                        set_terminal = Some(false);
                    }
                    if pair_tab(ui, fonts, "Terminal", show_terminal) {
                        set_terminal = Some(true);
                    }
                });
                ui.add_space(6.0);
                if show_terminal {
                    let frame = egui::Frame::new()
                        .fill(Color32::BLACK)
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0, p_hairline()))
                        .inner_margin(Margin::same(8));
                    frame.show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        let text = if lines.is_empty() {
                            "Output appears here.".to_string()
                        } else {
                            lines.join("\n")
                        };
                        let color = if lines.is_empty() {
                            Color32::from_rgb(0x5C, 0x7A, 0x61)
                        } else {
                            Color32::from_rgb(0x7C, 0xE3, 0x8B)
                        };
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(text)
                                    .font(egui::FontId::monospace(11.0))
                                    .color(color),
                            )
                            .wrap(),
                        );
                    });
                } else {
                    let frame = egui::Frame::new()
                        .fill(p_raised().gamma_multiply(0.3))
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0, p_hairline()))
                        .inner_margin(Margin::same(8));
                    frame.show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.label(
                            egui::RichText::new(match &report {
                                Some((label, _, _)) => label.as_str(),
                                None => "Not explored yet",
                            })
                            .font(font(fonts, true, 11.0))
                            .color(p_text_muted()),
                        );
                        if exploring {
                            ui.label(
                                egui::RichText::new(
                                    "Reading the server, then asking the local model to describe it…",
                                )
                                .font(font(fonts, false, 12.0))
                                .color(p_text_muted()),
                            );
                        } else if let Some((_, Some(summary), _)) = &report {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(summary)
                                        .font(font(fonts, false, 12.5))
                                        .color(p_text_strong()),
                                )
                                .wrap(),
                            );
                        } else if let Some((_, None, Some(error))) = &report {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(error)
                                        .font(font(fonts, false, 12.0))
                                        .color(p_text_muted()),
                                )
                                .wrap(),
                            );
                        } else {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(
                                        "Explore reads the server's hardware, disks and tools without changing anything, and writes a short summary the assistant will remember.",
                                    )
                                    .font(font(fonts, false, 12.0))
                                    .color(p_text_muted()),
                                )
                                .wrap(),
                            );
                        }
                    });
                }
            });
        if let Some(status) = &status {
            ui.add_space(6.0);
            ui.add(
                egui::Label::new(
                    egui::RichText::new(status)
                        .font(font(fonts, false, 12.0))
                        .color(p_text_muted()),
                )
                .wrap(),
            );
        }
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let field_width = (ui.available_width() - 74.0).max(80.0);
            let response = ui.add_sized(
                egui::vec2(field_width, 40.0),
                egui::TextEdit::singleline(&mut self.server_composer)
                    .hint_text(crate::i18n::tr("What do you want to build?"))
                    .font(font(fonts, false, 13.5))
                    .text_color(p_text_strong())
                    .char_limit(SERVER_COMPOSER_MAX),
            );
            if response.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                submit_composer = true;
            }
            ui.add_space(8.0);
            if compact_button(ui, fonts, "Send", true, 72.0, true) || submit_composer {
                submit_composer = true;
            }
        });
        if let Some(value) = set_terminal {
            self.server_job.lock().unwrap().show_terminal = value;
        }
        if explore_clicked {
            match SshTarget::from_fields(&self.server_addr, &self.server_user, &self.server_password) {
                Some(target) => {
                    server_agent::start_explore(self.server_job.clone(), target);
                }
                None => {
                    self.server_job.lock().unwrap().status =
                        Some("Fill in the server address and the username first.".to_string());
                }
            }
        }
        if playbook_clicked {
            self.start_server_playbook_flow();
            return false;
        }
        if submit_composer {
            let sentence = self.server_composer.trim().to_string();
            if !sentence.is_empty() && !active && !exploring {
                if !server_agent::playbook_for_intent(&sentence) {
                    self.server_job.lock().unwrap().status =
                        Some(server_agent::NO_PLAYBOOK_TEXT.to_string());
                } else {
                    self.server_composer.clear();
                    self.start_server_playbook_flow();
                    return false;
                }
            }
        }
        ui.add_space(8.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn start_server_playbook_flow(&mut self) {
        match SshTarget::from_fields(&self.server_addr, &self.server_user, &self.server_password) {
            Some(target) => {
                self.server_target = Some(target);
                self.modal = Some(Modal::ConfirmServerPlaybook);
            }
            None => {
                self.server_job.lock().unwrap().status =
                    Some("Fill in the server address and the username first.".to_string());
            }
        }
    }

    fn confirm_server_playbook_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        let Some(target) = self.server_target.clone() else {
            self.modal = Some(Modal::ServerAgent);
            return false;
        };
        Self::modal_title(ui, fonts, &format!("Run {}?", server_agent::PLAYBOOK_TITLE), None);
        padded_paragraph(
            ui,
            fonts,
            &format!(
                "On {}. These are the exact commands, in order. Nothing else will run.",
                target.label()
            ),
            p_text_muted(),
            0.0,
        );
        ui.add_space(8.0);
        let commands = server_agent::PLAYBOOK_COMMANDS.join("\n\n");
        egui::Frame::new()
            .fill(p_bg())
            .corner_radius(CornerRadius::same(10))
            .stroke(Stroke::new(1.0, p_hairline()))
            .inner_margin(Margin::same(8))
            .show(ui, |ui| {
                ui.set_width(ui.available_width());
                egui::ScrollArea::vertical()
                    .id_salt("playbook-commands")
                    .max_height(180.0)
                    .show(ui, |ui| {
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(commands)
                                    .font(egui::FontId::monospace(11.0))
                                    .color(p_text_strong()),
                            )
                            .wrap(),
                        );
                    });
            });
        ui.add_space(8.0);
        padded_paragraph(ui, fonts, server_agent::PLAYBOOK_DESCRIPTION, p_text_muted(), 0.0);
        ui.add_space(12.0);
        match modal_buttons(ui, fonts, "Execute on Server", true, Some("Cancel")) {
            ModalChoice::Confirm => {
                server_agent::start_playbook(self.server_job.clone(), target);
                self.modal = Some(Modal::ServerAgent);
                false
            }
            ModalChoice::Cancel => {
                self.modal = Some(Modal::ServerAgent);
                false
            }
            ModalChoice::None => false,
        }
    }

    fn send_pick_ui(
        &mut self,
        ui: &mut egui::Ui,
        fonts: &Fonts,
        device_id: &str,
        device_name: &str,
    ) -> bool {
        Self::modal_title(
            ui,
            fonts,
            "Send file",
            Some(&format!("Pick a file to send to {device_name}.")),
        );
        let folders = nexus::read_local_folders();
        let mut chosen: Option<PathBuf> = None;
        let mut any = false;
        egui::ScrollArea::vertical()
            .id_salt("send-pick-scroll")
            .max_height(400.0)
            .show(ui, |ui| {
                for folder in &folders {
                    if folder.entries.is_empty() {
                        continue;
                    }
                    any = true;
                    section_label(ui, fonts, &folder.label, false);
                    for entry in &folder.entries {
                        let subtitle = format!(
                            "{} · {}",
                            folder.label,
                            nexus::local_file_size(entry.bytes)
                        );
                        if row_ui(
                            ui,
                            fonts,
                            &entry.name,
                            Some(&subtitle),
                            Some(file_icon_for(&entry.name)),
                            Trailing::Chevron,
                            false,
                            false,
                            true,
                        )
                        .clicked
                        {
                            chosen = Some(entry.path.clone());
                        }
                    }
                }
                if !any {
                    padded_paragraph(
                        ui,
                        fonts,
                        "No files in Documents, Downloads or Received yet.",
                        p_text_muted(),
                        0.0,
                    );
                }
            });
        if let Some(path) = chosen {
            match nexus::peer_transfer_target(device_id) {
                Some(target) => match self.file_svc.start_send(path, target) {
                    Ok(()) => {
                        self.modal = Some(Modal::Transfer);
                        return false;
                    }
                    Err(error) => {
                        self.modal = Some(Modal::Notice {
                            title: "Send file".to_string(),
                            body: error,
                        });
                        return false;
                    }
                },
                None => {
                    self.modal = Some(Modal::Notice {
                        title: "Send file".to_string(),
                        body: format!("{device_name} is not paired over the mesh yet."),
                    });
                    return false;
                }
            }
        }
        ui.add_space(10.0);
        modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm
    }

    fn transfer_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        let snapshot = self.file_svc.transfer_snapshot();
        Self::modal_title(
            ui,
            fonts,
            &format!("Sending {}", snapshot.file_name),
            Some(&format!("To {}", snapshot.device_name)),
        );
        ui.add(egui::ProgressBar::new(snapshot.progress).show_percentage());
        ui.add_space(6.0);
        padded_paragraph(
            ui,
            fonts,
            &format!(
                "{} of {} ({:.0}%)",
                nexus::local_file_size(snapshot.sent),
                nexus::local_file_size(snapshot.total),
                snapshot.progress * 100.0
            ),
            p_text_muted(),
            0.0,
        );
        ui.add_space(12.0);
        if modal_buttons(ui, fonts, "Cancel", false, None) == ModalChoice::Confirm {
            self.file_svc.cancel_send();
        }
        false
    }

    /// Notice for a phone-shared item (fact, reminder, routine, phrase,
    /// answer, rename). The PC never adopts it here: the owner only sees the
    /// clean preview and dismisses it, one item at a time.
    pub fn show_sync_notice_overlay(&mut self, ctx: &egui::Context, fonts: &Fonts) {
        let Some(notice) = self.mesh.pending_sync_notice() else {
            return;
        };
        let mut dismiss = false;
        egui::Area::new(egui::Id::new("nexus-sync-notice-banner"))
            .order(egui::Order::Foreground)
            .anchor(Align2::CENTER_TOP, [0.0, 148.0])
            .show(ctx, |ui| {
                egui::Frame::new()
                    .fill(p_surface())
                    .corner_radius(CornerRadius::same(14))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(14, 10))
                    .show(ui, |ui| {
                        ui.set_max_width(460.0);
                        ui.label(
                            egui::RichText::new(format!(
                                "{} from {}",
                                notice.kind, notice.peer_name
                            ))
                            .font(font(fonts, true, 13.0))
                            .color(p_text_strong()),
                        );
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(truncate_chars(&notice.preview, 180))
                                    .font(font(fonts, false, 12.5))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new("Shared from your phone. Review it on the phone; this PC never adds it silently.")
                                .font(font(fonts, false, 11.0))
                                .color(p_text_muted()),
                        );
                        ui.add_space(6.0);
                        if compact_button(ui, fonts, "Dismiss", false, 88.0, true) {
                            dismiss = true;
                        }
                    });
            });
        if dismiss {
            self.mesh.dismiss_pending_sync_notice(&notice.id);
        }
    }

    /// Clipboard paste pill, shown over every tab when a peer pushes text.
    pub fn show_clipboard_overlay(&mut self, ctx: &egui::Context, fonts: &Fonts) {
        let Some(pending) = self.mesh.pending_clipboard() else {
            return;
        };
        if pending.auto_accepted {
            return;
        }
        let mut accept = false;
        let mut dismiss = false;
        let preview = truncate_chars(&pending.text.replace('\n', " "), 72);
        egui::Area::new(egui::Id::new("nexus-clipboard-banner"))
            .order(egui::Order::Foreground)
            .anchor(Align2::CENTER_TOP, [0.0, 86.0])
            .show(ctx, |ui| {
                egui::Frame::new()
                    .fill(p_surface())
                    .corner_radius(CornerRadius::same(14))
                    .stroke(Stroke::new(1.0, p_hairline()))
                    .inner_margin(Margin::symmetric(14, 10))
                    .show(ui, |ui| {
                        ui.set_max_width(460.0);
                        ui.label(
                            egui::RichText::new(format!(
                                "Clipboard from {}",
                                pending.from_name
                            ))
                            .font(font(fonts, true, 13.0))
                            .color(p_text_strong()),
                        );
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(preview)
                                    .font(font(fonts, false, 12.5))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(6.0);
                        ui.horizontal(|ui| {
                            if compact_button(ui, fonts, "Accept", true, 84.0, true) {
                                accept = true;
                            }
                            ui.add_space(6.0);
                            if compact_button(ui, fonts, "Dismiss", false, 84.0, true) {
                                dismiss = true;
                            }
                        });
                    });
            });
        if accept {
            if self.mesh.accept_pending_clipboard() {
                self.toast("Clipboard accepted.");
            } else {
                self.toast("Could not write the clipboard.");
            }
        }
        if dismiss {
            self.mesh.dismiss_pending_clipboard();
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
        let modal_width = match &modal {
            Modal::Automations
            | Modal::NewAutomation
            | Modal::ServerAgent
            | Modal::ConfirmServerPlaybook
            | Modal::Permissions
            | Modal::PeerRequests
            | Modal::Connections => 500.0,
            Modal::RemoteFiles => 560.0,
            Modal::SendPick { .. } | Modal::Transfer => 460.0,
            _ => 400.0,
        };
        // Each modal keeps its own scroll position so opening one never
        // inherits the scroll offset of the modal shown before it.
        let modal_salt = match &modal {
            Modal::Notice { .. } => "notice",
            Modal::ConfirmUnpair { .. } => "confirm-unpair",
            Modal::FileActions { .. } => "file-actions",
            Modal::ConfirmDelete { .. } => "confirm-delete",
            Modal::Theme => "theme",
            Modal::Microphone => "microphone",
            Modal::ProactiveQuiet => "proactive-quiet",
            Modal::ProactiveLog => "proactive-log",
            Modal::VoiceLanguage => "voice-language",
            Modal::AppLanguage => "app-language",
            Modal::Gallery => "gallery",
            Modal::Pair => "pair",
            Modal::Customization => "customization",
            Modal::IconPicker => "icon-picker",
            Modal::Privacy => "privacy",
            Modal::Connections => "connections",
            Modal::PeerRequests => "peer-requests",
            Modal::Permissions => "permissions",
            Modal::Automations => "automations",
            Modal::NewAutomation => "new-automation",
            Modal::ConfirmDeleteAgent { .. } => "confirm-delete-agent",
            Modal::ConfirmHaltAll => "confirm-halt-all",
            Modal::ServerAgent => "server-agent",
            Modal::ConfirmServerPlaybook => "confirm-server-playbook",
            Modal::SendPick { .. } => "send-pick",
            Modal::Transfer => "transfer",
            Modal::RemoteFiles => "remote-files",
            Modal::UpdateAvailable { .. } => "update-available",
        };
        let frame = egui::Frame::new()
            .fill(p_surface())
            .corner_radius(CornerRadius::same(20))
            .stroke(Stroke::new(1.0, p_hairline()))
            .inner_margin(Margin::symmetric(22, 18));
        let modal_response = egui::Modal::new(egui::Id::new("nexus-modal"))
            .frame(frame)
            .backdrop_color(Color32::from_black_alpha(120))
            .show(ctx, |ui| {
                let max_modal_h = (ui.ctx().content_rect().height() - 120.0).max(180.0);
                egui::ScrollArea::vertical()
                    .id_salt(("nexus-modal-body", modal_salt))
                    .max_height(max_modal_h)
                    .auto_shrink([false, true])
                    .show(ui, |ui| {
                        ui.set_width(modal_width);
                        match &modal {
                    Modal::Pair => {
                        if self.pair_modal_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::Notice { title, body } => {
                        ui.label(
                            egui::RichText::new(title)
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(8.0);
                        for part in body.split("\n\n") {
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(part)
                                        .font(font(fonts, false, 13.0))
                                        .color(p_text_muted()),
                                )
                                .wrap(),
                            );
                            ui.add_space(8.0);
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "OK", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::ConfirmUnpair { id, name } => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Unpair this device?"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(8.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(format!(
                                    "{name} will have to pair with this device again before it can send or receive anything."
                                ))
                                .font(font(fonts, false, 13.0))
                                .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(16.0);
                        match modal_buttons(ui, fonts, "Unpair", true, Some("Cancel")) {
                            ModalChoice::Confirm => {
                                match nexus::unpair_device(id) {
                                    Ok(()) => {
                                        self.mesh.forget(id);
                                        self.reload_devices();
                                        self.toast(format!("Forgot {name}."));
                                    }
                                    Err(error) => {
                                        self.modal = Some(Modal::Notice {
                                            title: "Could not unpair".to_string(),
                                            body: format!("Nexus could not update its pairing records ({error})."),
                                        });
                                        replaced = true;
                                    }
                                }
                                closed = true;
                            }
                            ModalChoice::Cancel => {
                                closed = true;
                            }
                            ModalChoice::None => {}
                        }
                    }
                    Modal::FileActions { path, name } => {
                        ui.label(
                            egui::RichText::new(name.as_str())
                                .font(font(fonts, true, 17.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("File actions"))
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                        );
                        ui.add_space(12.0);
                        if modal_action_row(ui, fonts, "Open", Icon::Upload, p_text_strong()) {
                            open_local_file(path, self);
                            closed = true;
                        }
                        if modal_action_row(ui, fonts, "Delete", Icon::LinkOff, p_danger()) {
                            self.modal = Some(Modal::ConfirmDelete {
                                path: path.clone(),
                                name: name.clone(),
                            });
                            replaced = true;
                            closed = true;
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::ConfirmDelete { path, name } => {
                        ui.label(
                            egui::RichText::new(format!("Delete {name}?"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(8.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(
                                    "This removes the file from this device. It is not sent anywhere, and it cannot be recovered.",
                                )
                                .font(font(fonts, false, 13.0))
                                .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(16.0);
                        match modal_buttons(ui, fonts, "Delete", true, Some("Cancel")) {
                            ModalChoice::Confirm => {
                                let result = if crate::nexus::is_allowed_local_delete(&path) {
                                    fs::remove_file(&path)
                                } else {
                                    Err(std::io::Error::new(
                                        std::io::ErrorKind::PermissionDenied,
                                        "outside the allowed folders",
                                    ))
                                };
                                match result {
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
                            ModalChoice::Cancel => {
                                closed = true;
                            }
                            ModalChoice::None => {}
                        }
                    }
                    Modal::Theme => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Theme"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Choose theme"))
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                        );
                        ui.add_space(10.0);
                        let current_id = active_theme().id;
                        for theme in BUILT_IN_THEMES.iter() {
                            if theme_picker_row(ui, fonts, theme, theme.id == current_id) {
                                match crate::theme::set_active_theme(theme.id) {
                                    Ok(_) => closed = true,
                                    Err(error) => {
                                        self.modal = Some(Modal::Notice {
                                            title: "Setting not saved".to_string(),
                                            body: format!("Nexus could not write shared_preferences.json ({error})."),
                                        });
                                        replaced = true;
                                        closed = true;
                                    }
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::VoiceLanguage => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Language"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Used for both listening and speaking on this PC."))
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                        );
                        ui.add_space(10.0);
                        let current = crate::language::find_by_tag(&self.voice_language)
                            .map(|language| language.tag)
                            .unwrap_or("");
                        for language in crate::language::LANGUAGES {
                            let detail = format!("{} · {}", language.tag, language.english);
                            if microphone_picker_row(
                                ui,
                                fonts,
                                language.label,
                                &detail,
                                language.tag == current,
                            ) {
                                self.save_voice_language(language.tag);
                                if self.modal.is_none() {
                                    closed = true;
                                } else {
                                    replaced = true;
                                    closed = true;
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::AppLanguage => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("App language"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr(
                                "Used for the text on this PC's screens.",
                            ))
                            .font(font(fonts, false, 12.5))
                            .color(p_text_muted()),
                        );
                        ui.add_space(10.0);
                        let current = crate::language::find_by_tag(&self.app_language)
                            .map(|language| language.tag)
                            .unwrap_or("");
                        for language in crate::language::LANGUAGES {
                            let detail = format!("{} · {}", language.tag, language.english);
                            if microphone_picker_row(
                                ui,
                                fonts,
                                language.label,
                                &detail,
                                language.tag == current,
                            ) {
                                self.save_app_language(language.tag);
                                if self.modal.is_none() {
                                    closed = true;
                                } else {
                                    replaced = true;
                                    closed = true;
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::ProactiveQuiet => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Quiet hours"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr(
                                "No proactive offers in this time. Local time on this PC.",
                            ))
                            .font(font(fonts, false, 12.5))
                            .color(p_text_muted()),
                        );
                        ui.add_space(12.0);
                        let mut start = self.settings.proactive_quiet_start;
                        let mut end = self.settings.proactive_quiet_end;
                        ui.horizontal(|ui| {
                            ui.label(
                                egui::RichText::new(crate::i18n::tr("Start"))
                                    .font(font(fonts, true, 13.5))
                                    .color(p_text_strong()),
                            );
                            ui.add_space(8.0);
                            if ui.button("−").clicked() {
                                let next = (start + 23) % 24;
                                if next != end {
                                    start = next;
                                }
                            }
                            ui.label(
                                egui::RichText::new(format!("{start:02}:00"))
                                    .font(font(fonts, true, 14.0))
                                    .color(p_text_strong()),
                            );
                            if ui.button("+").clicked() {
                                let next = (start + 1) % 24;
                                if next != end {
                                    start = next;
                                }
                            }
                        });
                        ui.add_space(8.0);
                        ui.horizontal(|ui| {
                            ui.label(
                                egui::RichText::new(crate::i18n::tr("End"))
                                    .font(font(fonts, true, 13.5))
                                    .color(p_text_strong()),
                            );
                            ui.add_space(8.0);
                            if ui.button("−").clicked() {
                                let next = (end + 23) % 24;
                                if next != start {
                                    end = next;
                                }
                            }
                            ui.label(
                                egui::RichText::new(format!("{end:02}:00"))
                                    .font(font(fonts, true, 14.0))
                                    .color(p_text_strong()),
                            );
                            if ui.button("+").clicked() {
                                let next = (end + 1) % 24;
                                if next != start {
                                    end = next;
                                }
                            }
                        });
                        if start != self.settings.proactive_quiet_start {
                            self.settings.proactive_quiet_start = start;
                            self.save_state_int("proactiveQuietStart", start as u64);
                        }
                        if end != self.settings.proactive_quiet_end {
                            self.settings.proactive_quiet_end = end;
                            self.save_state_int("proactiveQuietEnd", end as u64);
                        }
                        ui.add_space(14.0);
                        ui.label(
                            egui::RichText::new(format!(
                                "{}: {start:02}:00 to {end:02}:00",
                                crate::i18n::tr("Quiet hours now")
                            ))
                            .font(font(fonts, false, 12.5))
                            .color(p_text_muted()),
                        );
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::ProactiveLog => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Proactive help log"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr(
                                "Each offer, yes and no is saved with its reason.",
                            ))
                            .font(font(fonts, false, 12.5))
                            .color(p_text_muted()),
                        );
                        ui.add_space(12.0);
                        let engine = crate::proactive::ProactiveEngine::new(
                            crate::proactive::ProactiveEngine::default_log_path(),
                        );
                        let lines = engine.recent_log_lines(40);
                        if lines.is_empty() {
                            ui.label(
                                egui::RichText::new(crate::i18n::tr(
                                    "No proactive help events yet.",
                                ))
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                            );
                        } else {
                            for line in lines {
                                ui.add(
                                    egui::Label::new(
                                        egui::RichText::new(line)
                                            .font(font(fonts, false, 11.5))
                                            .color(p_text_muted()),
                                    )
                                    .wrap(),
                                );
                                ui.add_space(4.0);
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::Microphone => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Voice microphone on this PC"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Choose the input source for the voice listener on this PC."))
                                .font(font(fonts, false, 12.5))
                                .color(p_text_muted()),
                        );
                        ui.add_space(10.0);
                        let current = self.settings.pc_microphone_source.trim().to_string();
                        if microphone_picker_row(
                            ui,
                            fonts,
                            crate::recognizer::AUTO_SOURCE_LABEL,
                            "Use whatever microphone the system picks",
                            current.is_empty(),
                        ) {
                            self.settings.pc_microphone_source.clear();
                            self.save_state_string(
                                crate::recognizer::PC_MIC_SOURCE_KEY,
                                "",
                            );
                            if self.modal.is_none() {
                                closed = true;
                            } else {
                                replaced = true;
                                closed = true;
                            }
                        }
                        let sources = self.mic_sources.clone();
                        for source in &sources {
                            if microphone_picker_row(
                                ui,
                                fonts,
                                &source.label,
                                &crate::recognizer::source_detail(&source.id),
                                current == source.id,
                            ) {
                                self.settings.pc_microphone_source = source.id.clone();
                                self.save_state_string(
                                    crate::recognizer::PC_MIC_SOURCE_KEY,
                                    &source.id,
                                );
                                if self.modal.is_none() {
                                    closed = true;
                                } else {
                                    replaced = true;
                                    closed = true;
                                }
                            }
                        }
                        if sources.is_empty() {
                            ui.label(
                                egui::RichText::new(crate::i18n::tr("No microphone sources found on the system audio stack."))
                                    .font(font(fonts, false, 12.5))
                                    .color(p_text_muted()),
                            );
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::Gallery => {
                        ui.label(
                            egui::RichText::new(crate::i18n::tr("Model gallery"))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(4.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(GALLERY_NOTE)
                                    .font(font(fonts, false, 12.0))
                                    .color(p_text_muted()),
                            )
                            .wrap(),
                        );
                        ui.add_space(10.0);
                        if !models_loaded {
                            ui.label(
                                egui::RichText::new(crate::i18n::tr("Checking…"))
                                    .font(font(fonts, false, 13.0))
                                    .color(p_text_muted()),
                            );
                        } else if models.is_empty() {
                            let message = list_error.unwrap_or("No models from Ollama on this PC.");
                            ui.add(
                                egui::Label::new(
                                    egui::RichText::new(message)
                                        .font(font(fonts, false, 13.0))
                                        .color(p_text_muted()),
                                )
                                .wrap(),
                            );
                        } else {
                            for model in models {
                                let is_current = selected_model.as_deref() == Some(model.as_str());
                                if gallery_model_row(ui, fonts, model, is_current) {
                                    *selected_model = Some(model.clone());
                                    let _ = nexus::write_pref_string("ollama_model_name", model);
                                    closed = true;
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
                            closed = true;
                        }
                    }
                    Modal::Customization => {
                        if self.customization_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::IconPicker => {
                        if self.icon_picker_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::Privacy => {
                        if self.privacy_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::Connections => {
                        if self.connections_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::PeerRequests => {
                        if self.peer_requests_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::Permissions => {
                        if self.permissions_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::Automations => {
                        if self.automations_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::NewAutomation => {
                        if self.new_automation_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::ConfirmDeleteAgent { name } => {
                        if self.confirm_delete_agent_ui(ui, fonts, name) {
                            closed = true;
                        }
                    }
                    Modal::ConfirmHaltAll => {
                        if self.confirm_halt_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::ServerAgent => {
                        if self.server_agent_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::ConfirmServerPlaybook => {
                        if self.confirm_server_playbook_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::RemoteFiles => {
                        if self.remote_files_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                    Modal::UpdateAvailable { info } => {
                        ui.label(
                            egui::RichText::new(format!("Update Available (v{})", info.version))
                                .font(font(fonts, true, 18.0))
                                .color(p_text_strong()),
                        );
                        ui.add_space(8.0);
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(crate::i18n::tr("Install now?"))
                                    .font(font(fonts, false, 13.5))
                                    .color(p_text_strong()),
                            )
                            .wrap(),
                        );
                        ui.add_space(14.0);
                        let mut install = false;
                        let mut not_now = false;
                        ui.horizontal(|ui| {
                            if compact_button(ui, fonts, "Not now", false, 110.0, true) {
                                not_now = true;
                            }
                            ui.add_space(8.0);
                            if compact_button(ui, fonts, "Install now", true, 150.0, true) {
                                install = true;
                            }
                        });
                        if not_now {
                            closed = true;
                        }
                        if install {
                            let url = info
                                .download_url
                                .clone()
                                .or_else(|| info.release_url.clone())
                                .unwrap_or_default();
                            if !url.is_empty() && updater::open_url(&url) {
                                closed = true;
                            } else {
                                self.modal = Some(Modal::Notice {
                                    title: "Could not open the download".to_string(),
                                    body: "Nexus could not start a browser for the release download."
                                        .to_string(),
                                });
                                replaced = true;
                                closed = true;
                            }
                        }
                    }
                    Modal::SendPick {
                        device_id,
                        device_name,
                    } => {
                        if self.send_pick_ui(ui, fonts, device_id, device_name) {
                            closed = true;
                        }
                    }
                    Modal::Transfer => {
                        if self.transfer_ui(ui, fonts) {
                            closed = true;
                        }
                    }
                }
                    });
            });
        let is_pair = matches!(modal, Modal::Pair);
        if modal_response.should_close() {
            if is_pair {
                self.close_pair_state();
            }
            self.modal = None;
        } else if replaced || self.modal.is_some() {
            // A new modal was set inside the closure; keep it.
        } else if closed {
            if is_pair {
                self.close_pair_state();
            }
            self.modal = None;
        } else {
            self.modal = Some(modal);
        }
    }

    /// Draws the Pair a device modal. Returns true when its Close button was
    /// clicked.
    fn pair_modal_ui(&mut self, ui: &mut egui::Ui, fonts: &Fonts) -> bool {
        let mut closed = false;
        ui.label(
            egui::RichText::new(crate::i18n::tr("Pair a device"))
                .font(font(fonts, true, 18.0))
                .color(p_text_strong()),
        );
        ui.add_space(2.0);
        ui.label(
            egui::RichText::new(crate::i18n::tr("Two devices, one code. Nothing leaves the room."))
                .font(font(fonts, false, 12.5))
                .color(p_text_muted()),
        );
        ui.add_space(10.0);
        let show_selected = self.pair_view == PairView::Show;
        let enter_selected = self.pair_view == PairView::Enter;
        let mut switch_to_show = false;
        let mut switch_to_enter = false;
        ui.horizontal(|ui| {
            if pair_tab(ui, fonts, "Show my code", show_selected) && !show_selected {
                switch_to_show = true;
            }
            if pair_tab(ui, fonts, "Enter a code", enter_selected) && !enter_selected {
                switch_to_enter = true;
            }
        });
        if switch_to_show {
            self.pair_view = PairView::Show;
            self.pair_error = None;
            self.refresh_pair_session();
        }
        if switch_to_enter {
            self.pair_view = PairView::Enter;
            self.pair_error = None;
            self.pair_waiting = false;
            if self.pair_port.is_empty() {
                self.pair_port = nexus::mesh_port().to_string();
            }
        }
        ui.add_space(12.0);

        if self.pair_view == PairView::Show {
            let pairing_on = self.mesh.pairing_enabled_live();
            if !pairing_on {
                ui.add(
                    egui::Label::new(
                        egui::RichText::new(
                            "Mesh pairing is off. Turn it on before another device can pair.",
                        )
                        .font(font(fonts, false, 13.0))
                        .color(p_text_muted()),
                    )
                    .wrap(),
                );
                ui.add_space(10.0);
                if filled_button(ui, fonts, "Turn on Mesh pairing", None, 44.0, true) {
                    self.settings.pairing_enabled = true;
                    self.save_state_toggle("pairingEnabled", true);
                    self.refresh_pair_session();
                }
            } else {
                if let Some((code, expires)) = self.mesh.pending_code() {
                    if self.pair_code != code || Instant::now() >= expires {
                        self.refresh_pair_session();
                    }
                } else {
                    self.refresh_pair_session();
                }
                let qr = self.pair_qr.clone();
                if let Some((_, matrix)) = qr {
                    if let Some(first) = matrix.first() {
                        let cols = first.len().max(1);
                        let rows = matrix.len();
                        let target = 206.0_f32.min(ui.available_width());
                        let cell = ((target - 16.0) / cols as f32).max(1.0);
                        let size = cell * cols as f32 + 16.0 + ((rows as f32 - cols as f32) * cell).max(0.0);
                        let box_size = size.max(cell * rows as f32 + 16.0);
                        let (rect, _) = ui.allocate_exact_size(
                            egui::vec2(ui.available_width(), box_size + 4.0),
                            Sense::hover(),
                        );
                        let card = Rect::from_center_size(rect.center(), egui::vec2(box_size, box_size));
                        let painter = ui.painter();
                        painter.rect_filled(card, CornerRadius::same(14), Color32::WHITE);
                        let origin = card.min + egui::vec2(8.0, 8.0);
                        for (r, row) in matrix.iter().enumerate() {
                            for (c, dark) in row.iter().enumerate() {
                                if !*dark {
                                    continue;
                                }
                                let cell_rect = Rect::from_min_size(
                                    Pos2::new(
                                        origin.x + c as f32 * cell,
                                        origin.y + r as f32 * cell,
                                    ),
                                    egui::vec2(cell.ceil(), cell.ceil()),
                                );
                                painter.rect_filled(cell_rect, 0.0, Color32::from_rgb(12, 12, 18));
                            }
                        }
                    }
                } else {
                    padded_paragraph(
                        ui,
                        fonts,
                        "QR code is not available here (qrencode is missing). Use the code below.",
                        p_text_muted(),
                        0.0,
                    );
                }
                ui.add_space(8.0);
                let width = ui.available_width().max(40.0);
                let (code_rect, _) = ui.allocate_exact_size(egui::vec2(width, 42.0), Sense::hover());
                ui.painter().text(
                    code_rect.center(),
                    Align2::CENTER_CENTER,
                    self.pair_code.clone(),
                    font(fonts, true, 28.0),
                    p_text_strong(),
                );
                ui.add_space(2.0);
                ui.label(
                    egui::RichText::new(crate::i18n::tr("This code pairs this device for five minutes."))
                        .font(font(fonts, false, 12.0))
                        .color(p_text_muted()),
                );
                ui.add_space(6.0);
                let ips = self.mesh.local_addresses();
                let reachable = if let Some(ip) = ips.first() {
                    format!("Reachable at {ip}:{}", nexus::mesh_port())
                } else {
                    let id = self.mesh_identity_short();
                    format!("This device · {id}…")
                };
                ui.label(
                    egui::RichText::new(reachable)
                        .font(font(fonts, false, 12.0))
                        .color(p_text_muted()),
                );
                ui.add_space(8.0);
                ui.add(
                    egui::Label::new(
                        egui::RichText::new(
                            "On the other device, open Nexus > Devices > Pair a device and scan this code. Without a camera, choose Enter a code there and type this code.",
                        )
                        .font(font(fonts, false, 12.0))
                        .color(p_text_muted()),
                    )
                    .wrap(),
                );
            }
        } else {
            ui.add(
                egui::Label::new(
                    egui::RichText::new(
                        "Type the code shown on the other device, with its address and port.",
                    )
                    .font(font(fonts, false, 12.5))
                    .color(p_text_muted()),
                )
                .wrap(),
            );
            ui.add_space(6.0);
            pair_field(ui, fonts, "Code", "ABCD-2345", &mut self.pair_input, PAIR_CODE_MAX);
            pair_field(ui, fonts, "Address", "127.0.0.1", &mut self.pair_addr, PAIR_ADDRESS_MAX);
            pair_field(ui, fonts, "Port", "51820", &mut self.pair_port, PAIR_PORT_MAX);
            if let Some(error) = &self.pair_error {
                ui.add(
                    egui::Label::new(
                        egui::RichText::new(error.as_str())
                            .font(font(fonts, false, 12.5))
                            .color(p_danger()),
                    )
                    .wrap(),
                );
                ui.add_space(2.0);
            }
            ui.add_space(6.0);
            let label = if self.pair_waiting { "Pairing…" } else { "Pair" };
            if filled_button(ui, fonts, label, None, 44.0, !self.pair_waiting) {
                let port: u16 = self.pair_port.trim().parse().unwrap_or(0);
                self.pair_error = None;
                match self.mesh.pair_with_async(&self.pair_input, &self.pair_addr, port) {
                    Ok(()) => {
                        self.pair_waiting = true;
                    }
                    Err(error) => {
                        self.pair_error = Some(error);
                    }
                }
            }
        }
        ui.add_space(10.0);
        if modal_buttons(ui, fonts, "Close", false, None) == ModalChoice::Confirm {
            closed = true;
        }
        closed
    }

    fn mesh_identity_short(&self) -> String {
        let state = nexus::read_state();
        state
            .get("identity")
            .and_then(|i| i.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .chars()
            .take(6)
            .collect()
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
        let galley = ctx.fonts_mut(|f| f.layout_no_wrap(text.clone(), font(fonts, false, 13.0), p_text_strong()));
        let width = galley.size().x + 32.0;
        egui::Area::new(egui::Id::new("nexus-toast"))
            .order(egui::Order::Foreground)
            .anchor(Align2::CENTER_BOTTOM, [0.0, -22.0])
            .interactable(false)
            .show(ctx, |ui| {
                let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 38.0), Sense::hover());
                ui.painter().rect_filled(rect, CornerRadius::same(19), p_raised());
                ui.painter().rect_stroke(
                    rect,
                    CornerRadius::same(19),
                    Stroke::new(1.0, p_hairline()),
                    egui::StrokeKind::Inside,
                );
                ui.painter().galley(
                    Pos2::new(rect.center().x - galley.size().x / 2.0, rect.center().y - galley.size().y / 2.0),
                    galley.clone(),
                    p_text_strong(),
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
    let title = crate::i18n::tr(title);
    let subtitle = subtitle.map(|text| crate::i18n::tr(text));
    let width = ui.available_width();
    let height = if subtitle.is_some() { 76.0 } else { 64.0 };
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), Sense::hover());
    let painter = ui.painter().clone();
    let column = width.min(CONTENT_WIDTH);
    let gap = ((width - column) / 2.0).max(0.0);
    let column_left = rect.left() + gap + TAB_GUTTER;
    let column_right = column_left + column - 2.0 * TAB_GUTTER;
    painter.text(
        Pos2::new(column_left + 4.0, rect.top() + 18.0),
        Align2::LEFT_TOP,
        title,
        font(fonts, true, 22.0),
        p_text_strong(),
    );
    if let Some(sub) = subtitle {
        painter.text(
            Pos2::new(column_left + 4.0, rect.top() + 49.0),
            Align2::LEFT_TOP,
            sub,
            font(fonts, false, 13.0),
            p_text_muted(),
        );
    }
    let mut clicked = false;
    if let Some(icon) = trailing {
        let button = Rect::from_min_size(
            Pos2::new(column_right - 8.0 - 40.0, rect.top() + 8.0),
            egui::vec2(40.0, 40.0),
        );
        let response = ui.interact(button, ui.id().with(salt), Sense::click());
        if response.hovered() {
            painter.circle_filled(button.center(), 20.0, p_raised().gamma_multiply(0.6));
        }
        let lit = crate::dot_halo::paint_burst(
            ui.ctx(),
            &painter,
            response.id,
            button.center(),
            20.0,
            false,
            response.hovered(),
            response.clicked(),
        );
        let icon_rect = Rect::from_center_size(button.center(), egui::vec2(20.0, 20.0));
        if lit {
            draw_icon_filled(&painter, icon_rect, icon, crate::dot_halo::halo_color());
        } else {
            draw_icon(&painter, icon_rect, icon, p_accent());
        }
        clicked = response.clicked();
    }
    clicked
}

fn back_header(ui: &mut egui::Ui, fonts: &Fonts, title: &str, salt: &str) -> bool {
    let title = crate::i18n::tr(title);
    let width = ui.available_width();
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 64.0), Sense::hover());
    let painter = ui.painter().clone();
    let column = width.min(CONTENT_WIDTH);
    let gap = ((width - column) / 2.0).max(0.0);
    let column_left = rect.left() + gap + TAB_GUTTER;
    let button = Rect::from_min_size(Pos2::new(column_left - 4.0, rect.top() + 12.0), egui::vec2(40.0, 40.0));
    let response = ui.interact(button, ui.id().with(salt), Sense::click());
    if response.hovered() {
        painter.circle_filled(button.center(), 20.0, p_raised().gamma_multiply(0.6));
    }
    let lit = crate::dot_halo::paint_burst(
        ui.ctx(),
        &painter,
        response.id,
        button.center(),
        20.0,
        false,
        response.hovered(),
        response.clicked(),
    );
    let icon_rect = Rect::from_center_size(button.center(), egui::vec2(20.0, 20.0));
    if lit {
        draw_icon_filled(&painter, icon_rect, Icon::ArrowBack, crate::dot_halo::halo_color());
    } else {
        draw_icon(&painter, icon_rect, Icon::ArrowBack, p_text_muted());
    }
    painter.text(
        Pos2::new(column_left + 48.0, rect.top() + 18.0),
        Align2::LEFT_TOP,
        title,
        font(fonts, true, 22.0),
        p_text_strong(),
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
    let text = crate::i18n::tr(text).to_uppercase();
    if !first {
        ui.add_space(18.0);
    }
    let width = ui.available_width().max(10.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, 22.0), Sense::hover());
    ui.painter().text(
        Pos2::new(rect.left() + 4.0, rect.center().y),
        Align2::LEFT_CENTER,
        text,
        font(fonts, true, 12.0),
        p_text_muted(),
    );
    ui.add_space(2.0);
}

fn padded_paragraph(ui: &mut egui::Ui, fonts: &Fonts, text: &str, color: Color32, horizontal: f32) {
    let text = crate::i18n::tr(text);
    let width = (ui.available_width() - 2.0 * horizontal).max(40.0);
    let galley = ui
        .painter()
        .layout(text.to_string(), font(fonts, false, 13.0), color, width);
    let height = galley.size().y;
    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), height), Sense::hover());
    ui.painter()
        .galley(Pos2::new(rect.left() + horizontal, rect.top()), galley, color);
}

pub(crate) fn paint_switch(painter: &egui::Painter, rect: Rect, on: bool) {
    let track = Rect::from_center_size(rect.center(), egui::vec2(42.0, 24.0));
    painter.rect_filled(
        track,
        CornerRadius::same(12),
        if on { p_accent() } else { p_text_muted().gamma_multiply(0.55) },
    );
    let knob_x = if on { track.right() - 12.0 } else { track.left() + 12.0 };
    painter.circle_filled(
        Pos2::new(knob_x, track.center().y),
        9.0,
        if on { p_on_accent() } else { p_text_muted() },
    );
}

fn paint_status_dot(painter: &egui::Painter, center: Pos2, online: bool) {
    painter.circle_filled(center, 4.0, if online { p_online() } else { p_offline() });
}

fn paint_tile(painter: &egui::Painter, rect: Rect, icon: Icon, size: f32) {
    painter.rect_filled(rect, CornerRadius::same(12), p_raised());
    draw_icon(
        painter,
        Rect::from_center_size(rect.center(), egui::vec2(size, size)),
        icon,
        p_text_muted(),
    );
}

fn fit_text(painter: &egui::Painter, fonts: &Fonts, text: &str, size: f32, max_width: f32) -> String {
    let font_id = font(fonts, true, size);
    if painter.layout_no_wrap(text.to_string(), font_id.clone(), p_text_strong()).size().x <= max_width {
        return text.to_string();
    }
    let chars: Vec<char> = text.chars().collect();
    let mut keep = chars.len().saturating_sub(1);
    while keep > 1 {
        let candidate: String = format!("{}…", chars[..keep].iter().collect::<String>());
        if painter.layout_no_wrap(candidate, font_id.clone(), p_text_strong()).size().x <= max_width {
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
    switch_clicked: bool,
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
    let title = crate::i18n::tr(title);
    let subtitle = subtitle.map(|text| crate::i18n::tr(text));
    let width = ui.available_width().max(40.0);
    let is_switch = matches!(&trailing, Trailing::Switch(_));
    let painter = ui.painter().clone();
    let title_color = if danger {
        p_danger()
    } else if accent {
        if enabled { p_accent() } else { p_text_muted() }
    } else if enabled {
        p_text_strong()
    } else {
        p_text_muted()
    };
    let meta_color = p_text_muted();
    let right_pad = 4.0;
    let left_pad = 4.0;
    let tile_span = if leading.is_some() { 40.0 + 12.0 } else { 0.0 };
    let trailing_reserve = match &trailing {
        Trailing::None => 0.0,
        Trailing::Chevron => 28.0,
        Trailing::Switch(_) => 54.0,
        Trailing::Text(text) => {
            painter
                .layout_no_wrap((*text).to_string(), font(fonts, true, 14.0), p_text_strong())
                .size()
                .x
                + 12.0
        }
        Trailing::Meta(text) => {
            painter
                .layout_no_wrap((*text).to_string(), font(fonts, false, 12.5), p_text_muted())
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
            font(fonts, false, 13.0),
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
            p_raised().gamma_multiply(0.35),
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
            draw_icon(&painter, icon_rect, Icon::ChevronRight, p_text_muted());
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
                if enabled { p_text_strong() } else { p_text_muted() },
            );
            let w = galley.size().x;
            painter.galley(
                Pos2::new(right - 8.0 - w, rect.center().y - galley.size().y / 2.0),
                galley,
                p_text_strong(),
            );
        }
        Trailing::Meta(text) => {
            let galley = painter.layout_no_wrap(
                text.to_string(),
                font(fonts, false, 12.5),
                p_text_muted(),
            );
            let w = galley.size().x;
            painter.galley(
                Pos2::new(right - 8.0 - w, rect.center().y - galley.size().y / 2.0),
                galley,
                p_text_muted(),
            );
        }
    }
    let clicked = response.clicked() && enabled;
    let switch_clicked = clicked
        && is_switch
        && response
            .interact_pointer_pos()
            .map(|pos| pos.x >= rect.right() - 60.0)
            .unwrap_or(false);
    RowOut {
        clicked,
        switch_clicked,
    }
}

fn microphone_picker_row(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    title: &str,
    detail: &str,
    selected: bool,
) -> bool {
    let title = crate::i18n::tr(title);
    let detail = crate::i18n::tr(detail);
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 54.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.4));
    }
    let title = truncate_chars(&title, 38);
    let detail = truncate_chars(&detail, 58);
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.top() + 8.0),
        Align2::LEFT_TOP,
        title,
        font(fonts, true, 14.5),
        p_text_strong(),
    );
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.top() + 28.0),
        Align2::LEFT_TOP,
        detail,
        font(fonts, false, 11.5),
        p_text_muted(),
    );
    if selected {
        draw_icon(
            &painter,
            Rect::from_center_size(
                Pos2::new(rect.right() - 16.0, rect.center().y),
                egui::vec2(20.0, 20.0),
            ),
            Icon::Check,
            p_accent(),
        );
    }
    response.clicked()
}

/// Small live input-level bar under the microphone row in Settings.
fn mic_level_row(ui: &mut egui::Ui, fonts: &Fonts, level: f32, listener_on: bool) {
    ui.ctx().request_repaint_after(Duration::from_millis(50));
    let width = ui.available_width().max(40.0);
    let height = 30.0;
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), Sense::hover());
    let painter = ui.painter().clone();
    let label = if listener_on {
        "Input check — speak to test"
    } else {
        "Input check — mic is off"
    };
    painter.text(
        Pos2::new(rect.left() + 4.0, rect.center().y),
        Align2::LEFT_CENTER,
        label,
        font(fonts, false, 11.5),
        p_text_muted(),
    );
    let bar_left = rect.left() + (width * 0.45).max(150.0).min(width - 120.0);
    let bar_rect = Rect::from_min_max(
        Pos2::new(bar_left, rect.center().y - 5.0),
        Pos2::new(rect.right() - 4.0, rect.center().y + 5.0),
    );
    if bar_rect.width() > 20.0 {
        painter.rect_filled(bar_rect, CornerRadius::same(5), p_raised());
        let clamped = if level.is_finite() { level.clamp(0.0, 1.0) } else { 0.0 };
        if clamped > 0.01 {
            let fill_w = (bar_rect.width() * clamped).max(4.0);
            let fill = Rect::from_min_size(bar_rect.min, egui::vec2(fill_w, bar_rect.height()));
            painter.rect_filled(fill, CornerRadius::same(5), p_accent());
        }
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
    let label = crate::i18n::tr(label);
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let fill = if !enabled {
        p_raised()
    } else if response.hovered() {
        p_accent().gamma_multiply(0.9)
    } else {
        p_accent()
    };
    let painter = ui.painter().clone();
    painter.rect_filled(rect, CornerRadius::same((height / 2.0) as u8), fill);
    let ink = if enabled { p_on_accent() } else { p_text_muted().gamma_multiply(0.55) };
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

pub(crate) fn compact_button(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    label: &str,
    filled: bool,
    width: f32,
    enabled: bool,
) -> bool {
    let label = crate::i18n::tr(label);
    let height = 36.0;
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let painter = ui.painter().clone();
    if filled {
        let fill = if !enabled {
            p_raised()
        } else if response.hovered() {
            p_accent().gamma_multiply(0.9)
        } else {
            p_accent()
        };
        painter.rect_filled(rect, CornerRadius::same(18), fill);
    } else {
        if enabled && response.hovered() {
            painter.rect_filled(rect, CornerRadius::same(18), p_raised().gamma_multiply(0.45));
        }
        painter.rect_stroke(
            rect,
            CornerRadius::same(18),
            Stroke::new(1.0, p_hairline()),
            egui::StrokeKind::Inside,
        );
    }
    let ink = if !enabled {
        p_text_muted().gamma_multiply(0.55)
    } else if filled {
        p_on_accent()
    } else {
        p_text_strong()
    };
    let galley = painter.layout_no_wrap(label.to_string(), font(fonts, true, 14.0), ink);
    painter.galley(
        Pos2::new(rect.center().x - galley.size().x / 2.0, rect.center().y - galley.size().y / 2.0),
        galley,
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
    let label = crate::i18n::tr(label);
    let width = ui.available_width().max(40.0);
    let height = 44.0;
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, height), Sense::click());
    let painter = ui.painter().clone();
    if enabled && response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(22), p_raised().gamma_multiply(0.45));
    }
    painter.rect_stroke(
        rect,
        CornerRadius::same(22),
        Stroke::new(1.0, if enabled { p_hairline() } else { p_hairline().gamma_multiply(0.6) }),
        egui::StrokeKind::Inside,
    );
    let ink = if enabled { p_text_strong() } else { p_text_muted().gamma_multiply(0.55) };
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
    let icon = if device.is_this_device && device_is_desktop(device) {
        Icon::Dns
    } else if device.is_this_device {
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
        "This PC"
    } else if online {
        "Online"
    } else {
        "Offline"
    };
    let status_galley = painter.layout_no_wrap(status_word.to_string(), font(fonts, false, 12.5), p_text_muted());
    let status_w = status_galley.size().x + 6.0 + 8.0;
    let text_x = 4.0 + 52.0;
    let text_w = (width - text_x - status_w - 12.0).max(40.0);
    let name_galley = painter.layout(
        truncate_chars(&device.name, 48),
        font(fonts, true, 15.0),
        p_text_strong(),
        text_w,
    );
    let meta_galley = painter.layout(
        parts.join(" · "),
        font(fonts, false, 12.5),
        p_text_muted(),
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
    painter.galley(Pos2::new(rect.left() + text_x, top), name_galley, p_text_strong());
    painter.galley(
        Pos2::new(rect.left() + text_x, top + name_h + 3.0),
        meta_galley,
        p_text_muted(),
    );
    let dot_center = Pos2::new(rect.right() - 4.0 - status_galley.size().x - 6.0 - 4.0, top + 9.0);
    paint_status_dot(&painter, dot_center, device.is_this_device || online);
    painter.galley(
        Pos2::new(rect.right() - 4.0 - status_galley.size().x, top + 9.0 - status_galley.size().y / 2.0),
        status_galley,
        p_text_muted(),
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
        crate::i18n::tr("LOCAL FILES"),
        font(fonts, true, 11.5),
        p_text_muted(),
    );
    let label = if newest_first { "Group by type" } else { "Newest first" };
    let label_galley = painter.layout_no_wrap(label.to_string(), font(fonts, true, 12.0), p_accent());
    let label_w = label_galley.size().x;
    let button_w = label_w + 15.0 + 6.0 + 16.0;
    let button = Rect::from_min_size(
        Pos2::new(rect.right() - button_w - 2.0, rect.center().y - 15.0),
        egui::vec2(button_w, 30.0),
    );
    let response = ui
        .interact(button, ui.id().with("files-sort-ai"), Sense::click())
        .on_hover_text("Group files by type.");
    if response.hovered() {
        painter.rect_filled(button, CornerRadius::same(10), p_accent().gamma_multiply(0.10));
    }
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(button.left() + 8.0 + 7.5, button.center().y), egui::vec2(15.0, 15.0)),
        Icon::Widgets,
        p_accent(),
    );
    painter.galley(
        Pos2::new(button.left() + 8.0 + 15.0 + 6.0, button.center().y - label_galley.size().y / 2.0),
        label_galley,
        p_accent(),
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
        p_text_muted(),
    );
    if let Some(text) = trailing {
        painter.text(
            Pos2::new(rect.right() - 4.0, rect.center().y),
            Align2::RIGHT_CENTER,
            text,
            font(fonts, false, 12.5),
            p_text_muted(),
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
        p_text_strong(),
        text_w,
    );
    let meta_galley = painter.layout(meta.join(" · "), font(fonts, false, 12.5), p_text_muted(), text_w);
    let total_h = name_galley.size().y + 3.0 + meta_galley.size().y;
    let height = (total_h + 18.0).max(58.0);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), Sense::hover());
    let painter = ui.painter().clone();
    let more = Rect::from_center_size(Pos2::new(rect.right() - 20.0, rect.center().y), egui::vec2(34.0, 34.0));
    let more_response = ui.interact(more, ui.id().with(("file-more", entry.path.to_string_lossy().to_string())), Sense::click());
    let row_hit = Rect::from_min_max(rect.min, Pos2::new(rect.right() - 44.0, rect.bottom()));
    let response = ui.interact(
        row_hit,
        ui.id().with(("file-row", entry.path.to_string_lossy().to_string())),
        Sense::click(),
    );
    if response.hovered() || more_response.hovered() {
        painter.rect_filled(rect.shrink2(egui::vec2(0.0, 1.0)), CornerRadius::same(12), p_raised().gamma_multiply(0.3));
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
    if more_response.hovered() {
        painter.circle_filled(more.center(), 16.0, p_raised().gamma_multiply(0.5));
    }
    let more_lit = crate::dot_halo::paint_burst(
        ui.ctx(),
        &painter,
        more_response.id,
        more.center(),
        16.0,
        false,
        more_response.hovered(),
        more_response.clicked(),
    );
    let more_color = if more_lit { crate::dot_halo::halo_color() } else { p_text_muted() };
    let more_dot = if more_lit { 2.0 } else { 1.6 };
    for dx in [-5.0_f32, 0.0, 5.0] {
        painter.circle_filled(Pos2::new(more.center().x + dx, more.center().y), more_dot, more_color);
    }
    let text_x = rect.left() + text_x_off;
    let top = rect.center().y - total_h / 2.0;
    painter.galley(Pos2::new(text_x, top), name_galley.clone(), p_text_strong());
    painter.galley(
        Pos2::new(text_x, top + name_galley.size().y + 3.0),
        meta_galley,
        p_text_muted(),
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

fn device_is_desktop(device: &Device) -> bool {
    match device.platform.as_str() {
        "linux" | "windows" | "macos" => true,
        "android" | "ios" => false,
        _ => {
            if device.id == "example-pc" || device.id == "example-mac" {
                return true;
            }
            let words = format!("{} {}", device.name, device.detail).to_lowercase();
            words.contains("desktop")
                || words.contains("laptop")
                || words.contains("pc")
                || words.contains("linux")
                || words.contains("windows")
                || words.contains("mac")
        }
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
    let desktop = device_is_desktop(device);
    let frame = egui::Frame::new()
        .fill(p_surface())
        .corner_radius(CornerRadius::same(16))
        .stroke(Stroke::new(1.0, p_hairline()))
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
            p_text_muted(),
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
            p_text_strong(),
        );
        let meta_galley = painter.layout(detail.clone(), font(fonts, false, 12.0), p_text_muted(), text_w);
        let meta_h = meta_galley.size().y;
        let addr_galley = if self_device {
            None
        } else {
            Some(painter.layout(
                address.clone(),
                font(fonts, false, 11.5),
                if device.addresses.is_empty() {
                    p_text_muted().gamma_multiply(0.7)
                } else {
                    p_text_muted()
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
            if online { p_online().gamma_multiply(0.12) } else { p_raised() },
        );
        let icon = if self_device && desktop {
            Icon::Dns
        } else if self_device {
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
            if online { p_online() } else { p_text_muted() },
        );
        let tx = top.left() + text_x;
        painter.galley(Pos2::new(tx, top.top()), name_galley, p_text_strong());
        let meta_top = top.top() + 24.0;
        painter.galley(Pos2::new(tx, meta_top), meta_galley, p_text_muted());
        if let Some(galley) = addr_galley {
            let addr_top = meta_top + meta_h + 2.0;
            painter.galley(Pos2::new(tx, addr_top), galley, p_text_muted());
        }
        let status_x = top.right() - status_galley.size().x;
        let dot_center = Pos2::new(status_x - 6.0 - 4.0, top.top() + 9.0);
        paint_status_dot(&painter, dot_center, online);
        painter.galley(
            Pos2::new(status_x, top.top() + 9.0 - status_galley.size().y / 2.0),
            status_galley,
            p_text_muted(),
        );
        if !self_device {
            let button = Rect::from_min_size(
                Pos2::new(top.right() - 76.0, top.top() + 26.0),
                egui::vec2(76.0, 28.0),
            );
            let response = ui.interact(button, ui.id().with(("unpair", device.id.as_str())), Sense::click());
            if response.hovered() {
                painter.rect_filled(button, CornerRadius::same(8), p_danger().gamma_multiply(0.12));
            }
            draw_icon(
                &painter,
                Rect::from_center_size(Pos2::new(button.left() + 8.0 + 8.0, button.center().y), egui::vec2(16.0, 16.0)),
                Icon::LinkOff,
                p_danger(),
            );
            painter.text(
                Pos2::new(button.left() + 8.0 + 16.0 + 4.0, button.center().y),
                Align2::LEFT_CENTER,
                crate::i18n::tr("Unpair"),
                font(fonts, false, 12.5),
                p_danger(),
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
                    painter.rect_filled(line, CornerRadius::same(8), p_raised().gamma_multiply(0.3));
                }
                draw_icon(
                    &painter,
                    Rect::from_center_size(Pos2::new(line.left() + 7.0, line.center().y), egui::vec2(14.0, 14.0)),
                    Icon::LinkOff,
                    p_accent(),
                );
                painter.text(
                    Pos2::new(line.left() + 6.0 + 14.0, line.center().y),
                    Align2::LEFT_CENTER,
                    crate::i18n::tr("Not connected · pair again"),
                    font(fonts, true, 11.5),
                    p_accent(),
                );
                if response.clicked() {
                    event = CardEvent::PairAgain;
                }
            } else if online {
                let (line, _) = ui.allocate_exact_size(egui::vec2(ui.available_width().max(40.0), 20.0), Sense::hover());
                ui.painter().text(
                    Pos2::new(line.left(), line.center().y),
                    Align2::LEFT_CENTER,
                    "No capabilities announced yet",
                    font(fonts, false, 12.0),
                    p_text_muted(),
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
                let can_link = device.in_mesh || device.from_mesh_only || !device.addresses.is_empty();
                let enabled = if index <= 1 { can_link } else { online };
                let id = ui.id().with(("device-action", device.id.as_str(), index));
                let response = ui
                    .interact(rect, id, Sense::click())
                    .on_hover_text(if enabled {
                        ""
                    } else if index <= 1 {
                        "Pair this device first."
                    } else {
                        "This device is offline."
                    });
                painter.rect_filled(
                    rect,
                    CornerRadius::same(12),
                    if enabled && response.hovered() {
                        p_hairline()
                    } else {
                        p_raised()
                    },
                );
                let ink = if enabled {
                    p_text_strong()
                } else {
                    p_text_muted().gamma_multiply(0.45)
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

fn theme_row(ui: &mut egui::Ui, fonts: &Fonts, theme: &ThemeSpec, kind: &str) -> bool {
    let name = theme.name;
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 64.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect.shrink2(egui::vec2(0.0, 1.0)), CornerRadius::same(12), p_raised().gamma_multiply(0.35));
    }
    let swatch = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_theme_swatch(&painter, swatch, theme);
    let text_x = swatch.right() + 12.0;
    painter.text(
        Pos2::new(text_x, rect.center().y - 11.0),
        Align2::LEFT_CENTER,
        crate::i18n::tr("Theme"),
        font(fonts, true, 15.0),
        p_text_strong(),
    );
    painter.text(
        Pos2::new(text_x, rect.center().y + 10.0),
        Align2::LEFT_CENTER,
        format!("{name} · {kind}"),
        font(fonts, false, 13.0),
        p_text_muted(),
    );
    draw_icon(
        &painter,
        Rect::from_center_size(Pos2::new(rect.right() - 14.0, rect.center().y), egui::vec2(20.0, 20.0)),
        Icon::ChevronRight,
        p_text_muted(),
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
        font(fonts, true, 15.5),
        p_text_strong(),
        (rect.right() - text_x).max(40.0),
    );
    painter.galley(
        Pos2::new(text_x, rect.center().y - galley.size().y / 2.0),
        galley,
        p_text_strong(),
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
    let title_galley = painter.layout_no_wrap(crate::i18n::tr("System prompt").to_string(), font(fonts, true, 15.0), p_text_strong());
    let title_h = title_galley.size().y;
    let desc = painter.layout(
        crate::i18n::tr("Applies to every chat. Example: “The user’s name is TVCraft. Always answer in French.”").to_string(),
        font(fonts, false, 12.5),
        p_text_muted(),
        (width - 4.0 - 52.0).max(40.0),
    );
    let total_h = title_h + 3.0 + desc.size().y;
    let top = header.center().y - total_h / 2.0;
    painter.galley(Pos2::new(text_x, top), title_galley, p_text_strong());
    painter.galley(Pos2::new(text_x, top + title_h + 3.0), desc, p_text_muted());
    ui.add_space(4.0);
    let frame = egui::Frame::new()
        .fill(p_surface())
        .corner_radius(CornerRadius::same(12))
        .stroke(Stroke::new(1.0, p_hairline()))
        .inner_margin(Margin::symmetric(10, 8));
    let mut changed = false;
    frame.show(ui, |ui| {
        let response = ui.add(
            egui::TextEdit::multiline(prompt)
                .hint_text(crate::i18n::tr("Custom instructions for Nexus"))
                .font(font(fonts, false, 14.0))
                .text_color(p_text_strong())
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
        p_text_muted(),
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
) -> ModalChoice {
    let confirm_label = crate::i18n::tr(confirm_label).into_owned();
    let cancel_label = cancel_label.map(|label| crate::i18n::tr(label).into_owned());
    let width = ui.available_width().max(40.0);
    let height = 38.0;
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), Sense::hover());
    let painter = ui.painter().clone();
    let gap = 8.0;
    let confirm_w = (painter
        .layout_no_wrap(confirm_label.to_string(), font(fonts, true, 14.0), p_text_strong())
        .size()
        .x
        + 40.0)
        .max(96.0);
    let cancel_w = cancel_label
        .as_deref()
        .map(|label| {
            (painter
                .layout_no_wrap(label.to_string(), font(fonts, true, 14.0), p_text_strong())
                .size()
                .x
                + 40.0)
                .max(88.0)
        })
        .unwrap_or(0.0);
    let mut cancel_clicked = false;
    let confirm_filled = cancel_label.is_some() || danger;
    let confirm_x = rect.right() - confirm_w;
    let confirm_rect = Rect::from_min_size(Pos2::new(confirm_x, rect.top()), egui::vec2(confirm_w, height));
    if let Some(cancel) = cancel_label.as_deref() {
        let cancel_rect = Rect::from_min_size(
            Pos2::new(confirm_x - gap - cancel_w, rect.top()),
            egui::vec2(cancel_w, height),
        );
        let response = ui.interact(cancel_rect, ui.id().with("modal-cancel"), Sense::click());
        if response.clicked() {
            cancel_clicked = true;
        }
        if response.hovered() {
            painter.rect_filled(cancel_rect, CornerRadius::same(19), p_raised().gamma_multiply(0.55));
        }
        painter.rect_stroke(
            cancel_rect,
            CornerRadius::same(19),
            Stroke::new(1.0, p_hairline()),
            egui::StrokeKind::Inside,
        );
        painter.text(
            cancel_rect.center(),
            Align2::CENTER_CENTER,
            cancel,
            font(fonts, true, 14.0),
            p_text_strong(),
        );
    }
    let response = ui.interact(confirm_rect, ui.id().with("modal-confirm"), Sense::click());
    if confirm_filled {
        let fill = if danger {
            if response.hovered() { p_danger().gamma_multiply(0.9) } else { p_danger() }
        } else if response.hovered() {
            p_accent().gamma_multiply(0.9)
        } else {
            p_accent()
        };
        painter.rect_filled(confirm_rect, CornerRadius::same(19), fill);
        painter.text(
            confirm_rect.center(),
            Align2::CENTER_CENTER,
            confirm_label,
            font(fonts, true, 14.0),
            if danger { p_on_accent() } else { p_on_accent() },
        );
    } else {
        if response.hovered() {
            painter.rect_filled(confirm_rect, CornerRadius::same(19), p_raised().gamma_multiply(0.55));
        }
        painter.rect_stroke(
            confirm_rect,
            CornerRadius::same(19),
            Stroke::new(1.0, p_hairline()),
            egui::StrokeKind::Inside,
        );
        painter.text(
            confirm_rect.center(),
            Align2::CENTER_CENTER,
            confirm_label,
            font(fonts, true, 14.0),
            p_text_strong(),
        );
    }
    if response.clicked() {
        return ModalChoice::Confirm;
    }
    if cancel_clicked {
        return ModalChoice::Cancel;
    }
    ModalChoice::None
}

/// Small two-way tab button in the Pair modal.
fn pair_tab(ui: &mut egui::Ui, fonts: &Fonts, label: &str, selected: bool) -> bool {
    let width = ((ui.available_width() - 8.0) / 2.0).max(60.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 36.0), Sense::click());
    let painter = ui.painter().clone();
    painter.rect_filled(
        rect,
        CornerRadius::same(10),
        if selected {
            p_accent().gamma_multiply(0.22)
        } else {
            p_raised().gamma_multiply(0.35)
        },
    );
    if selected {
        painter.rect_stroke(
            rect,
            CornerRadius::same(10),
            Stroke::new(1.0, p_accent().gamma_multiply(0.6)),
            egui::StrokeKind::Inside,
        );
    }
    painter.text(
        rect.center(),
        Align2::CENTER_CENTER,
        label,
        font(fonts, true, 13.0),
        if selected { p_accent() } else { p_text_muted() },
    );
    response.clicked()
}

/// One labelled text field in the Pair modal.
fn pair_field(
    ui: &mut egui::Ui,
    fonts: &Fonts,
    label: &str,
    hint: &str,
    value: &mut String,
    max_chars: usize,
) {
    ui.label(
        egui::RichText::new(label)
            .font(font(fonts, true, 12.0))
            .color(p_text_muted()),
    );
    egui::Frame::new()
        .fill(p_raised().gamma_multiply(0.45))
        .corner_radius(CornerRadius::same(10))
        .stroke(Stroke::new(1.0, p_hairline()))
        .inner_margin(Margin::symmetric(10, 7))
        .show(ui, |ui| {
            ui.add(
                egui::TextEdit::singleline(value)
                    .hint_text(hint)
                    .font(font(fonts, false, 14.0))
                    .text_color(p_text_strong())
                    .frame(egui::Frame::NONE)
                    .desired_width(f32::INFINITY)
                    .char_limit(max_chars),
            );
        });
    ui.add_space(4.0);
}

fn modal_action_row(ui: &mut egui::Ui, fonts: &Fonts, label: &str, icon: Icon, color: Color32) -> bool {
    let label = crate::i18n::tr(label);
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 44.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.4));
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
        painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.4));
    }
    let swatch = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    paint_theme_swatch(&painter, swatch, theme);
    painter.text(
        Pos2::new(swatch.right() + 12.0, rect.center().y - 9.0),
        Align2::LEFT_CENTER,
        theme.name,
        font(fonts, true, 15.0),
        p_text_strong(),
    );
    painter.text(
        Pos2::new(swatch.right() + 12.0, rect.center().y + 10.0),
        Align2::LEFT_CENTER,
        crate::i18n::tr("Built-in"),
        font(fonts, false, 12.0),
        p_text_muted(),
    );
    if selected {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(rect.right() - 16.0, rect.center().y), egui::vec2(20.0, 20.0)),
            Icon::Check,
            p_accent(),
        );
    }
    response.clicked()
}

fn mode_label(mode: &str) -> &'static str {
    match mode {
        "light" => "Light",
        "dark" => "Dark",
        _ => "Auto",
    }
}

fn policy_text(policy: &str) -> (&'static str, &'static str) {
    match policy {
        "auto" => (
            "Auto-approve",
            "Runs without asking when the other device is paired and the request is verified.",
        ),
        "deny" => ("Never", "Refused, and the other device is told why."),
        _ => (
            "Ask first",
            "Shows the request on this screen and waits for you.",
        ),
    }
}

fn string_set(value: Option<&serde_json::Value>) -> Vec<String> {
    value
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|item| item.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

fn permission_phrase(permission: &str, platform: &str) -> &'static str {
    let phone = platform == "android" || platform == "ios";
    match permission {
        "controlActions" if phone => "control phone actions",
        "controlActions" => "control the PC",
        "readScreen" => "read the screen",
        "readFiles" => "read files on this device",
        "answerHere" => "let Nexus answer here",
        "shareAiModel" => "share this device's AI model",
        "syncChats" => "sync chats",
        "runSplitModels" => "help run split AI models",
        _ => "use this device",
    }
}

fn remote_download_path(name: &str) -> PathBuf {
    let dir = nexus::download_dir();
    let clean = std::path::Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("download");
    let first = dir.join(clean);
    if !first.exists() {
        return first;
    }
    let stem = std::path::Path::new(clean)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(clean);
    let ext = std::path::Path::new(clean)
        .extension()
        .and_then(|s| s.to_str());
    for index in 1..10_000u32 {
        let file = match ext {
            Some(ext) if !ext.is_empty() => format!("{stem} ({index}).{ext}"),
            _ => format!("{stem} ({index})"),
        };
        let candidate = dir.join(file);
        if !candidate.exists() {
            return candidate;
        }
    }
    dir.join(format!("{clean}.{}", chrono::Local::now().timestamp()))
}

fn permission_label(permission: &str, platform: &str) -> &'static str {
    let phone = platform == "android" || platform == "ios";
    let desktop = platform == "linux" || platform == "windows" || platform == "macos";
    match permission {
        "controlActions" if phone => "Control phone actions",
        "controlActions" if desktop => "Control the PC",
        "controlActions" => "Control this device",
        "readScreen" => "Read the screen",
        "readFiles" => "Read files",
        "answerHere" => "Let Nexus answer here",
        "shareAiModel" => "Share this device's AI model",
        "syncChats" => "Sync chats",
        "runSplitModels" => "Help run split AI models",
        _ => "Permission",
    }
}

fn permission_description(permission: &str, platform: &str) -> &'static str {
    let phone = platform == "android" || platform == "ios";
    let desktop = platform == "linux" || platform == "windows" || platform == "macos";
    match permission {
        "controlActions" if phone => {
            "Open apps, use the flashlight, set timers and alarms, make calls, play music, and change volume or brightness."
        }
        "controlActions" if desktop => {
            "Open apps, play or pause media, change the volume, lock the screen, and take screenshots."
        }
        "controlActions" => {
            "Run actions like opening apps, setting timers, and changing device settings."
        }
        "readScreen" => "Take screenshots and read what is on this device’s screen.",
        "readFiles" => "Browse, fetch, and manage files in this device’s shared folders.",
        "answerHere" => {
            "Let this device’s Nexus answer questions from a paired device, like searches, weather, notes and look-ups."
        }
        "shareAiModel" => {
            "Let paired devices send questions to this device’s AI model and get the answer back."
        }
        "syncChats" => {
            "See and update your normal chats on this device. Chats marked “Keep this chat on this device only” and incognito chats are never shared."
        }
        "runSplitModels" => {
            "Let a paired device use this device as the last stage of a split model in the Model split lab. Normal chat never uses it."
        }
        _ => "",
    }
}

fn status_label(status: &str) -> &'static str {
    match status {
        "running" => "Running",
        "paused" => "Paused",
        _ => "Stopped",
    }
}

fn approval_label(policy: &str) -> &'static str {
    APPROVAL_POLICIES
        .iter()
        .find(|(name, _)| *name == policy)
        .map(|(_, label)| *label)
        .unwrap_or("ask me before every change")
}

fn when_line(last: Option<&str>) -> String {
    let Some(raw) = last.map(str::trim).filter(|s| !s.is_empty()) else {
        return "it has not run yet".to_string();
    };
    let Ok(at) = chrono::DateTime::parse_from_rfc3339(raw) else {
        return "it has not run yet".to_string();
    };
    let local = at.with_timezone(&chrono::Local);
    let ago = chrono::Local::now().signed_duration_since(local);
    let minutes = ago.num_minutes();
    if minutes < 1 {
        "just now".to_string()
    } else if minutes < 60 {
        format!("{minutes} min ago")
    } else if ago.num_hours() < 24 {
        format!("{} h ago", ago.num_hours())
    } else {
        format!("on {}/{}/{}", local.day(), local.month(), local.year())
    }
}

fn parse_hhmm(text: &str) -> Option<(u32, u32)> {
    let (h, m) = text.trim().split_once(':')?;
    if h.is_empty() || h.len() > 2 || m.len() != 2 {
        return None;
    }
    let hour: u32 = h.parse().ok()?;
    let minute: u32 = m.parse().ok()?;
    if hour > 23 || minute > 59 {
        return None;
    }
    Some((hour, minute))
}

fn schedule_valid(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_lowercase().replace('\u{2013}', "-");
    let core = if let Some(rest) = lower.strip_suffix(" on weekdays") {
        rest.trim()
    } else if let Some(rest) = lower.strip_suffix(" on weekends") {
        rest.trim()
    } else {
        lower.as_str()
    };
    let Some((start, end)) = core.split_once('-') else {
        return false;
    };
    let (Some((sh, sm)), Some((eh, em))) = (parse_hhmm(start), parse_hhmm(end)) else {
        return false;
    };
    (eh, em) > (sh, sm)
}

fn parse_gate(raw: &str) -> Option<Gate> {
    let value: serde_json::Value = serde_json::from_str(raw).ok()?;
    let promote = value.get("promote")?.as_bool()?;
    let reason = value
        .get("reason")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let split_total_ms = value
        .get("splitTotalMs")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let pc_only_ms = value.get("pcOnlyMs").and_then(|v| v.as_u64());
    let failure_rate = value
        .get("failureRate")
        .and_then(|v| v.as_f64())
        .unwrap_or(0.0);
    Some(Gate {
        promote,
        reason,
        split_total_ms,
        pc_only_ms,
        failure_rate,
    })
}

fn agents_path() -> PathBuf {
    nexus::agents_path()
}

fn load_agents() -> Vec<AgentDef> {
    let Ok(raw) = fs::read_to_string(agents_path()) else {
        return Vec::new();
    };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return Vec::new();
    };
    value
        .get("agents")
        .and_then(|v| v.as_array())
        .map(|items| {
            items
                .iter()
                .map(|item| AgentDef {
                    name: item
                        .get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    goal: item
                        .get("goal")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    tools: item
                        .get("tools")
                        .and_then(|v| v.as_array())
                        .map(|a| {
                            a.iter()
                                .filter_map(|t| t.as_str().map(str::to_string))
                                .collect()
                        })
                        .unwrap_or_default(),
                    schedule: item
                        .get("schedule")
                        .and_then(|v| v.as_str())
                        .map(str::to_string),
                    approval: item
                        .get("approval")
                        .and_then(|v| v.as_str())
                        .unwrap_or("askEveryChange")
                        .to_string(),
                    status: item
                        .get("status")
                        .and_then(|v| v.as_str())
                        .unwrap_or("stopped")
                        .to_string(),
                    last_run_at: item
                        .get("lastRunAt")
                        .and_then(|v| v.as_str())
                        .map(str::to_string),
                    last_result: item
                        .get("lastResult")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                })
                .collect()
        })
        .unwrap_or_default()
}

fn save_agents(agents: &[AgentDef]) -> Result<(), String> {
    let existing = fs::read_to_string(agents_path())
        .ok()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok());
    let version = existing
        .as_ref()
        .and_then(|v| v.get("version"))
        .and_then(|v| v.as_u64())
        .unwrap_or(1);
    let opt_in = existing
        .as_ref()
        .and_then(|v| v.get("usageOptIn"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let usage = existing
        .as_ref()
        .and_then(|v| v.get("usage"))
        .filter(|v| v.is_array())
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));
    let items: Vec<serde_json::Value> = agents
        .iter()
        .map(|agent| {
            serde_json::json!({
                "name": agent.name,
                "goal": agent.goal,
                "tools": agent.tools,
                "schedule": agent.schedule,
                "approval": agent.approval,
                "status": agent.status,
                "lastRunAt": agent.last_run_at,
                "lastResult": agent.last_result,
            })
        })
        .collect();
    let payload = serde_json::json!({
        "version": version,
        "usageOptIn": opt_in,
        "usage": usage,
        "agents": items,
    });
    let path = agents_path();
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let text = serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?;
    fs::write(path, format!("{text}\n")).map_err(|e| e.to_string())
}

pub(crate) fn file_icon_for(name: &str) -> Icon {
    let lower = name.to_lowercase();
    if lower.ends_with(".png") || lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        Icon::Image
    } else if lower.ends_with(".pdf") || lower.ends_with(".txt") || lower.ends_with(".md") {
        Icon::Doc
    } else if lower.ends_with(".zip") || lower.ends_with(".tar") || lower.ends_with(".gz") {
        Icon::Archive
    } else if lower.ends_with(".mp3") || lower.ends_with(".wav") || lower.ends_with(".ogg") {
        Icon::Audio
    } else if lower.ends_with(".mp4") || lower.ends_with(".mov") || lower.ends_with(".mkv") {
        Icon::Video
    } else {
        Icon::File
    }
}

fn gallery_model_row(ui: &mut egui::Ui, fonts: &Fonts, model: &str, current: bool) -> bool {
    let width = ui.available_width().max(40.0);
    let (rect, response) = ui.allocate_exact_size(egui::vec2(width, 52.0), Sense::click());
    let painter = ui.painter().clone();
    if response.hovered() {
        painter.rect_filled(rect, CornerRadius::same(12), p_raised().gamma_multiply(0.4));
    }
    let tile = Rect::from_min_size(Pos2::new(rect.left() + 4.0, rect.center().y - 18.0), egui::vec2(36.0, 36.0));
    paint_tile(&painter, tile, Icon::Robot, 20.0);
    painter.text(
        Pos2::new(tile.right() + 12.0, rect.center().y),
        Align2::LEFT_CENTER,
        truncate_chars(model, 36),
        font(fonts, true, 14.5),
        if current { p_accent() } else { p_text_strong() },
    );
    if current {
        draw_icon(
            &painter,
            Rect::from_center_size(Pos2::new(rect.right() - 16.0, rect.center().y), egui::vec2(20.0, 20.0)),
            Icon::Check,
            p_accent(),
        );
    }
    response.clicked()
}
