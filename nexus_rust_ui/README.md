# Nexus PC screens — Rust (egui)

A native Rust PC app that reproduces the Nexus PC window in the Dusk, Cyan and
Daylight themes. It uses `eframe`/`egui` 0.38 and sits beside the Flutter app;
neither the Flutter code nor `nexus_core/` is changed.

Screens:

- **Home**: chat screen — sidebar, header with the model picker, message list,
  input row with send, and the `+` attachment sheet (Camera, Photos, Files,
  Web search, Memory). Photos and files are copied into
  `Documents/attachments` like Flutter, shown in the chat as image/file cards,
  and each card has “Send to…” to transfer it to a paired device over
  `/nexus/file`. Received files land in `Documents/received` and add a
  `Received <name> from <sender>` card. The switches save to
  `flutter.composer_web_search_enabled` and `flutter.composer_memory_enabled`.
  Camera shows an honest toast because Flutter Linux `image_picker` has no
  camera delegate on desktop.
- **Files**: paired devices (browse another device’s folders and download files
  over the encrypted mesh, with progress and errors), then local files from
  Documents, Received (when it exists) and Downloads, newest first, with
  open/delete and a file-type grouping button. Shown in the sidebar when
  Settings → File manager is on.
- **Devices**: incoming permission request cards (Allow / Not now), device
  cards for this PC and paired devices (online state, address, Remote control,
  Send file, Check connection, Unpair), Sharing switches (mesh pairing, file
  sharing), shared memory, pair/discover actions. Remote control opens the
  full-screen input view: drag to move, tap to click, Back to close.
- **Settings**: Theme, Customization, Network (iroh), Privacy, Clipboard,
  Advanced (file manager), Connections, Devices, Chat sync, Automations,
  Server Agent, This PC (Pair Phone), AI (Ollama models, Model gallery),
  Model split lab, System prompt and About.
- **Model split lab**: enable switch, paired-device picker, reference split run
  through `nexus-core bridge`, saved gate result, and the 771 MB Llama 3.2 1B
  download with size, SHA-256 and GGUF check.

Local wiring, same sources as the Flutter PC app:

- starts `nexus-core bridge` (same lookup order as `resolveRustCoreBinary`, or
  `NEXUS_CORE_BIN`) and sends the same INIT record;
- loads `Documents/nexus/nexus_chats.json` (resolved through
  `user-dirs.dirs`);
- fetches the model list from Ollama at `http://127.0.0.1:11434/api/tags`,
  shows it in the picker and in Settings → AI / Model gallery, and sends with
  `/api/chat`;
- reads devices from `shared_preferences.json` (`flutter.paired_devices`) and
  `nexus/state.json` (`paired`), merged like the Flutter `meshOnlyRows`;
- reads and writes shared settings in `nexus/state.json` (`settings.*`),
  `shared_preferences.json` (`flutter.nexus.advancedMode`,
  `flutter.nexus.system.prompt`, `flutter.ollama_model_name`,
  `flutter.nexus.splitPeer`, `flutter.nexus_theme_id`), and reads RAM from
  `/proc/meminfo`;
- runs the same native mesh protocol as the Flutter app on this PC: TCP mesh
  port (default 51820) presence with signed heartbeat and AES-256-GCM,
  UDP 51822 discovery (multicast, broadcast and loopback), the `nexus_pair`
  QR payload and 5-minute pairing code, inbound `pair-request` acceptance and
  outbound pair-by-code. Pairing secrets stay in `state.json` and memory and
  are never logged.
- runs the same HTTP file service as the Flutter app on TCP 51820, then 51821
  (or a free port): `/nexus/hello`, `/nexus/file` with the
  `nexus/transfer/v1` HMAC token, and `POST /nexus/mouse` for Remote control.
  Send file and Check connection use it for real; a cancelled or broken upload
  removes its `.part` file. Remote control sends signed `nexus/control/v1`
  mouse movements with the per-peer control key (the transfer token when
  present, otherwise the HKDF key from the pairing secret), accepts only fresh
  timestamps and unused nonces, and checks the receiver’s `controlActions`
  permission before accepting movement. Without that permission the receiver
  answers HTTP 403, shows the notification text to the sender and queues the
  permission card on its own Devices screen.
- shares the clipboard over the mesh when Clipboard sync is on: pending text
  shows a banner with Accept and Dismiss, and OTP codes or links are accepted
  automatically. No pairing secret is logged.
- Customization, Privacy, Connections, Peer requests, Permissions, Automations,
  Server Agent, Theme, Model gallery and About dialogs read and write the same
  files as Flutter; Server Agent runs real `ssh` and cleans its temporary key
  directory.

## Launch

The installed app lives in `~/.local/opt/nexus-rust/`: `nexus-rust-ui` (the
release binary), `nexus-core` (the bridge the app starts) and `nexus` (the
launcher script that sets `NEXUS_CORE_BIN`, uses X11 and starts the app).

The desktop entry `~/.local/share/applications/nexus.desktop` is named
**Nexus**. It runs `~/.local/opt/nexus-rust/nexus`. Start it from the
applications menu, or from a shell with:

```sh
gtk-launch nexus
# or the launcher directly:
~/.local/opt/nexus-rust/nexus
```

The launcher sets the needed environment: `NEXUS_CORE_BIN` points to the
installed `nexus-core`, `GDK_BACKEND=x11` and `WINIT_X11_SCALE_FACTOR=1` keep
the window on X11, and `WAYLAND_DISPLAY` is unset. The Flutter install in
`~/.local/opt/nexus/` is left untouched.

## Build and run from source

```sh
export PATH=$HOME/nexus-build/ninja:$HOME/nexus-build/cargo/bin:$PATH
export CARGO_HOME=$HOME/nexus-build/cargo RUSTUP_HOME=$HOME/nexus-build/rustup
cd nexus_rust_ui
cargo build --release
NEXUS_CORE_BIN=$HOME/nexus-rust-core/build/nexus_core/nexus-core ./target/release/nexus-rust-ui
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

## Measured results (5 runs, median, chat-screen build `8853927`)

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

## What is real and what needs a phone

Real on this PC: Home chat and attachments (photo, file, “Send to…”),
Files, Devices, Settings, Themes, Model gallery, Permissions, Automations,
Server Agent, Clipboard, Remote control, Send file, Check connection,
Pair and Discover (two PC instances), Ollama chat, the Model split lab
reference run and the verified 771 MB Llama 3.2 1B download.

Needs a phone: the direct iroh link for a phone split, pairing with a real
phone, the Android/iOS touch UI, and a real camera image (desktop camera
shows an honest toast because Flutter Linux has no camera delegate).

## Limits

- PC only: the phone app (Android/iOS touch UI, startup, battery, thermal
  limits, platform channels) is not covered here.
- Devices shows real mesh state: paired peers are Online only after a verified
  presence frame or a fresh discovery announce, otherwise Offline. Pair a
  device (and Settings → Pair Phone) opens the real Pair dialog: Show my code
  draws the QR and code with its reachable address/port, and Enter a code pairs
  with another Nexus device. Discover nearby runs for 7 seconds and lists
  unpaired devices heard on UDP 51822; clicking one opens Enter a code with its
  address and port filled in. This needs another Nexus device on the network
  to see a successful online peer or pair; a phone or real LAN peer was not
  available here.
- Real without another device: Send file, Check connection, Send clipboard,
  Customization, Privacy, Connections, Peer requests, Permissions,
  Automations (save, start, pause, halt, resume, delete), Server Agent (`ssh`
  explore and playbook execute, which need a reachable server), and the split
  lab reference run plus Llama download. The 771 MB Llama 3.2 1B Q4_K_M
  download was run once and verified by size, SHA-256 and `GGUF` header; the
  split lab then showed it ready. File send, clipboard receive and mesh
  presence were checked between two instances of this app on one PC, with
  synthetic test data.
- Now real and checked with two synthetic instances on one PC: browsing a
  paired device’s folders and downloading files over the mesh protocol Flutter
  uses (`file.list`, `file.get`, `file.chunk`, `file.error`), including the
  permission prompt, progress and error paths; Permissions Ask / Allow / Not
  now and state sync between peers; Automations Run now through the fast path,
  Ollama `/api/tags` + `/api/generate` and the real Wi-Fi tools; Check for
  Updates against GitHub’s latest release endpoint; and all three built-in
  themes with the choice saved to `flutter.nexus_theme_id` across restart.
- Remote control is real and was checked between two instances of this app on
  one PC with synthetic pairing data: allow, deny (HTTP 403 and permission
  card), peer offline, peer drops mid-view and recovery, and restart of either
  side. The input view appears with the drag/tap pad, sends to the peer, and
  clears the red unreachable state after the peer returns.
- Attachments are real and were checked between two instances of this app on
  one PC: a real PNG photo and a real text file picked from Home `+`, stored
  in `Documents/attachments`, added to `nexus_chats.json`, sent with “Send
  to…”, received in `Documents/received` and shown on the peer as a photo or
  file card plus the `Received …` chat entry, including restart persistence.
- Still not in this Rust build: the direct iroh link for a phone split (it
  needs a phone to test the phone side). A phone-only permission prompt is
  shown on the PC as an incoming request card in the same way as Flutter, but
  no physical phone was available to test one here.
- Unpair edits the local pairing records (`shared_preferences.json` and
  `state.json`); deleting and opening a local file use the filesystem and
  `xdg-open`. Sort with AI groups by file type (no model call).
- Theme, Customization, Privacy, Connections, Server Agent, Pair Phone,
  Automations and Model gallery are simpler than their Flutter pages. Dusk,
  Cyan and Daylight are painted everywhere and selected in Settings → Theme;
  the saved custom theme id is read for painting too, though the picker lists
  the built-in themes. The Voice section is hidden on Linux, as in Flutter.
- The Flutter startup number is on this PC with `NEXUS_IDENTITY_SEED_FILE=1`
  because no keyring service is running.
