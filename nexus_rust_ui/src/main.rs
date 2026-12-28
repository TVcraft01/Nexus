//! Nexus PC chat screen in native Rust (egui/eframe), for the UI benchmark.
//!
//!It builds the same screen as the Flutter PC app — sidebar, header with the
//! model picker, message list, composer with send — and uses the same local
//! services: `Documents/nexus/nexus_chats.json`, Ollama's `/api/tags` and
//! `/api/chat` on 127.0.0.1:11434, and the `nexus-core bridge` process.
//!
//! Run `nexus-rust-ui` normally, or `nexus-rust-ui --bench` for the scripted
//! scroll measurement that prints one `NEXUS_BENCH_JSON` line and exits.

mod agent_runner;
mod app;
mod backup;
mod command_router;
mod typed_command;
mod desktop;
mod desktop_action;
mod dot_halo;
mod ducking;
mod file_service;
mod i18n;
mod key_activity;
mod icons;
mod language;
mod link_tls;
mod mesh;
mod nexus;
mod pc_voice;
mod proactive;
mod recognizer;
mod routines;
mod scope;
mod screens;
mod server_agent;
mod speech;
mod splitlab;
mod theme;
mod updater;
mod wav_input;

use eframe::egui;

fn main() -> eframe::Result {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--pc-voice-headless") {
        pc_voice::run_headless(&args);
        return Ok(());
    }
    let bench = std::env::args().any(|arg| arg == "--bench");
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([1280.0, 720.0])
            .with_min_inner_size([640.0, 480.0])
            .with_title("Nexus"),
        ..Default::default()
    };
    eframe::run_native(
        "Nexus",
        options,
        Box::new(move |cc| Ok(Box::new(app::NexusApp::new(cc, bench)))),
    )
}
