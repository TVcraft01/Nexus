# Nexus PC chat screen — Rust (egui) benchmark

A small native Rust PC app that reproduces the Nexus PC window with one screen,
the chat screen: sidebar, header with the model picker, message list, and the
input row with the send button. It uses `eframe`/`egui` 0.38 and sits beside the
Flutter app; neither the Flutter code nor `nexus_core/` is changed.

Same startup path as the PC app:

- starts `nexus-core bridge` (same lookup order as `resolveRustCoreBinary`, or
  `NEXUS_CORE_BIN`) and sends the same INIT record;
- loads `Documents/nexus/nexus_chats.json` (resolved through
  `user-dirs.dirs`);
- fetches the model list from Ollama at `http://127.0.0.1:11434/api/tags`,
  shows it in the picker, and sends with `/api/chat`.

## Build and run

```sh
export PATH=$HOME/nexus-build/ninja:$HOME/nexus-build/cargo/bin:$PATH
export CARGO_HOME=$HOME/nexus-build/cargo RUSTUP_HOME=$HOME/nexus-build/rustup
cd nexus_rust_ui
cargo build --release
./target/release/nexus-rust-ui
```

## Benchmark

Both apps run on this PC under the real X11/XWayland session (`DISPLAY=:0`,
`GDK_BACKEND=x11`), each 5 times, with fresh temporary XDG directories that
carry a copy of the real app support files and a deterministic 80-message
`nexus_chats.json`. The script removes its temporary files when it finishes.

```sh
# Instrumented Flutter entry point (calls the real lib/main_ui.dart main()).
flutter build linux --release -t nexus_rust_ui/bench/flutter_bench.dart

# Run both apps 5 times and print the medians.
python3 nexus_rust_ui/bench/bench.py --runs 5
```

`bench.py` launches `build/linux/x64/release/bundle/nexus` and
`nexus_rust_ui/target/release/nexus-rust-ui --bench` with the same environment.
The Flutter runs set `NEXUS_IDENTITY_SEED_FILE=1` because this PC has no
keyring service (the app otherwise stops at launch with `LibsecretError`).

What is measured, identically for both apps:

- **Startup**: from process spawn to the first painted frame (Rust: after the
  first frame is painted; Flutter: `waitUntilFirstFrameRasterized`).
- **Model list**: time from first frame until the model chip shows the list.
- **RAM**: `/proc/<pid>/status` `VmRSS` at first frame, 500 ms after the model
  list is ready, and 3 s after first frame.
- **Frame timing**: after 1.5 s idle, the message list is scrolled at 600 px/s
  for 4 s; average and worst interval between frame starts.

## Measured results (5 runs, median)

| Metric | Flutter | Rust (egui) |
| --- | --- | --- |
| Bundle/binary size on disk | 133,199,556 B (127.0 MiB) | 11,730,144 B (11.2 MiB, app + `nexus-core`) |
| RAM at first frame | 205.6 MB | 75.6 MB |
| RAM after model list | 244.5 MB | 75.8 MB |
| Startup to first frame | 633.6 ms | 84.9 ms |
| Model list ready | 100.3 ms | 0.0 ms (before first frame) |
| Average frame while scrolling | 16.88 ms | 16.67 ms |
| Worst frame while scrolling | 37.27 ms | 22.36 ms |

Commands for the numbers:

- Size: `du -sb build/linux/x64/release/bundle` and
  `du -sb nexus_rust_ui/target/release/nexus-rust-ui build/nexus_core/nexus-core`
- Everything else: `python3 nexus_rust_ui/bench/bench.py --runs 5`

Both apps are vsync-limited at ~60 Hz (16.67 ms) during most of the scroll.
Flutter's own `FrameTiming` reports a median average build of 2.85 ms and raster
of 6.61 ms per frame.

## Limits

- PC only: the phone app (Android/iOS touch UI, startup, battery, thermal
  limits, platform channels) is not covered here.
- The Rust screen covers the chat screen only; the other tabs, pairing, voice,
  phone mesh and the rest of the Flutter app are not rebuilt.
- The Flutter startup number is on this PC with `NEXUS_IDENTITY_SEED_FILE=1`
  because no keyring service is running.
