# Nexus, reshaped

Plan, not code. Branch: `plan/reshape`. Written on 2026-12-09.

## Baseline: what the 454 tests already prove

The suite is the starting point, not a rewrite target. This is what it already
covers, per phase, and what it does not.

| Phase | Already proven | Files | Not proven yet |
|---|---|---|---|
| 1. No model | The app is complete with no peer paired; the brain seam answers honestly; speech says "not on this device" instead of crashing; files, reminders and clipboard work through real services | `phone_only_test`, `speech_test`, `brain_test`, `brain_status_line_test`, `file_fetch_test`, `file_transfer_service_test`, `reminder_engine_test`, `clipboard_sync_test` | A run with the model **absent**. First run still offers a 469 MB / 771 MB download |
| 2. The jobs | Every action id has one capability entry and every example parses; the executor runs phone actions; chips and send-to-device work | `capability_test`, `device_executor_test`, `device_actions_test`, `send_to_device_test`, `agents_page_test`, `command_surface_test` | A jobs grid. A screenshot a peer can ask for. PC control. One-tap buttons the owner makes |
| 3. Voice | The wake word fires once and not on cooldown; the gate never builds the engine off Android; one language setting reaches both speech seams | `wake_word_test`, `wake_word_platform_gating_test`, `voice_settings_test`, `speech_test` | A wake word on the PC. Speech that is offline: both seams are the platform's today |
| 4. Sleep | The dream pass mines failed phrases and proposes only the owner's own teaching; every memory entry has an origin; recall and the vault work | `dream_test`, `memory_provenance_test`, `memory_service_test`, `memory_recall_test`, `command_service_memory_test` | The journal, the proposal queue, trash, the morning review card, the replay harness |
| 5. BLE | Discovery says what it really heard, TCP fallback proves a peer with its key, a dead socket is reported | `discovery_test`, `nearby_test`, `tcp_discovery_test`, `discovery_repair_test`, `mesh_socket_lifecycle_test` | Any Bluetooth path. No BLE code exists |
| 6. NFC | Pairing completes with no socket at all; X25519 keys, ephemeral keys, six digits, AES-GCM | `offline_pairing_test`, `offline_pairing_socket_transfer_test`, `crypto_test`, `pair_payload_test`, `qr_pairing_test` | Any NFC path. No NFC code exists |

**Known conflict to settle in phase 1.** `test/onboarding_test.dart` asserts that
first run shows "Download Recommended AI" and the two model sizes. The owner's
decision moves the download to Settings, so that test is **updated** to assert
the new rule (the model row is in Settings, first run never offers a download).
It is not deleted, and its other claims stay: the welcome screen appears once,
skipping is not asked again, a model already on disk is not downloaded twice.

## The move

The centre of the app moves from "the assistant answers" to "the app does the
job". Today the model is the default path: first run offers a 469 MB or 771 MB
model, the model stays on because "without it the app does nothing", and the
composer is the home. That order is the thing to flip.

## The owner's decisions

These are fixed. Where a question is still open, the default below is used.

1. Wake word stays "Hey Jarvis". It is a setting, so a trained `nexus.onnx` can
   replace it later. No model is trained now.
2. The home is a grid of jobs: files, send, reminders, actions, screen, voice.
   Chat is one tile among them. The app never opens on a composer. The model
   download lives in Settings only; first run does not push it.
3. Sleep review is one short card each morning: what it proposes, accept or
   reject. Nothing changes without that yes.
4. PC control, first three verbs in this order: open a file or folder, focus a
   window, run a saved command.
5. The sleep device is whichever paired device is on mains power and idle. If
   several are, the PC wins over the phone.
6. Model download: Settings only, as in 2.
7. Assume the PC's Bluetooth adapter works and Linux uses BlueZ. Phase 5 detects
   it and says "no Bluetooth" plainly when it is missing. It never pretends.

## 1. The task helper, with no AI

"Has" means the code is on `main` today.

| Job | State |
|---|---|
| Files between paired devices, both ways | **Has**: `file.get/push/list/delete/operation`, Files tab, SHA-256 checked on both ends |
| Clipboard sharing | **Has**: `clipboard` / `clipboard.notify` / `clipboard.pull`, off by default |
| Reminders, at a time or on arrival | **Has**: `core/reminders.dart`, `core/location_reminders.dart`, fires on every paired device |
| Open and control things on the phone | **Has**: `ui/device_executor.dart`: apps, calls, texts, media, timers |
| Phone as a mouse for the PC | **Has**: `ui/trackpad_page.dart`, move and tap only |
| See a peer's files and open them | **Has**: remote files page, text and image viewers, Downloads landing |
| Screenshot | **Partly**: one frame on Android only (`core/screen_capture.dart`); no peer can ask for it, no PC path |
| Live screen share to a peer | **Missing** |
| Control the PC: open a project, focus a window, run a saved command | **Missing** |
| User-made one-tap actions that run with no model | **Partly**: chips exist, Automations exist, but Automations need a model to plan and there is no "my buttons" surface |
| A plugin format | **Missing**: `core/agent/tools/*` are internal tools, not a plugin API |
| Works with no model installed | **Not proven**: first run and the shell assume a brain |

Phase 1 makes the last row true. The missing rows follow in that order. "No
model" becomes a mode with a name, not a failure path.

## 2. The voice helper

Engine: **sherpa-onnx** for speech in and out, **openWakeWord** (already in the
tree) for the wake word. ONNX Runtime on the device, no network, no cloud.

- `sherpa_onnx` 2.x ships Android arm64, Linux x64 and Windows x64. One
  dependency covers his three platforms.
- Wake word: keep the mel + embedding + keyword chain that
  `lib/mesh/wake_word.dart` already runs. A trained `nexus.onnx` is a one-line
  swap, as the file says. The keyword is a setting, so the swap does not change
  any other code.
- Speech in: streaming Zipformer int8, about 40-70 MB on disk, 120-180 MB RAM
  while a phrase decodes. It runs only after the wake word.
- Speech out: Piper (VITS) voice, about 60 MB on disk, 40 MB RAM, faster than
  real time on an i5.
- Battery: the wake word is the only always-on part. A ~2 MB keyword model at
  16 kHz is about 1-3 % of a phone's battery per hour. Speech in and out are
  short bursts. On the PC it is a fraction of one core.
- It is one way in, never the only way: the tabs, the composer and the buttons
  never need the mic, and the speech seam (`core/speech.dart`) already answers
  "not on this device" honestly.

Switch off: the Capability row already exists and starts off. Split it into
three: wake word, speech in, speech out. The wake word switch stops the native
audio loop and releases the engine, as it does now. No model, no mic, no
service.

Today's gap: speech in and out are the platform's. Android's `SpeechRecognizer`
and the system TTS can use the network and the vendor's engine. That is not
local. Phase 3 replaces both and keeps the platform ones as an option he picks.

## 3. The sleep cycle

Runs on the paired device on mains power and idle. The PC wins over the phone
when several qualify. Never a phone on battery. No server: it reads only files
this device already has, plus what peers sent it today.

**Reads** (all written already): `core/query_log.dart` JSONL,
`core/agent/action_log.dart`, the reminder and transfer records in
`core/store.dart`, the memory vault (`core/memory.dart`,
`core/memory_service.dart`), and the day's facts from peers.

**Writes** (three places, never the vault directly): `sleep/<date>.jsonl` (the
journal: what it read, what it proposes, what it skipped), `proposals.json` (the
review queue), `vault/trash/` (anything replaced or dropped, restorable for 30
days).

**Merge**: normalize the key, then bucket by token set. Two entries merge when
the normalized keys match, or when token overlap is at least 0.8 and neither is
`ownerSet`. The newer wording wins; the older stays as a pointer in the journal.

**Prune**: unread for 90 days and not `ownerSet` goes to trash. Nothing is
deleted outright.

**Lessons**: a day of events becomes a rule only if it repeats. `DreamPass.learnable`
already does this for phrases and is the model to copy. Add the same shape for
actions: "fetched report.pdf from My PC 3 times this week" proposes a one-tap
action; "asked for the weather at 7:00 every day" proposes a reminder. The
meaning always comes from what he did.

**Accept or reject**: one short card each morning. Accept, Edit, Reject, and
"reject and never ask again". Accept goes through the normal funnels
(`CommandService.learn`, the store write). It is not a second writer.

**Proof without retraining**: a replay harness. Keep a corpus of real sessions
as JSONL, run it before and after, and report matched vs unknown rate, taps per
job, bytes and RAM. A proposal that moves no number is not shown.
`tool/rehearsal.sh` is the pattern.

**Never**: invent a memory, change a fact he set, delete without trash, act
without an accept, run on battery, or send anything off the device.

## 4. Bluetooth and NFC pairing

Both are ways to reach the handshake that exists. Neither is a new trust model.

- Keep as is: X25519 identity, a fresh ephemeral key per pairing, six digits
  compared by both people, AES-GCM, nothing stored before both confirm.
  `lib/mesh/offline_pairing.dart` and `mesh_pairing.dart` own that.
- **BLE is a second discovery path.** The SM-A256E in `docs/DECISIONS.md`
  receives no UDP datagrams while inbound TCP works. So BLE must never be the
  only way to find a device. It advertises a rotating tag derived from the
  pairing key, which only a paired peer can match, plus the TCP port, so the
  link is still the TCP socket. Advertise only while the Devices tab or the
  pairing sheet is open.
- **NFC is tapping the code**, not a new handshake. The tag carries the payload
  the offline code already carries: version, pairing id, ephemeral public key,
  expiry, nonce. Tap equals copy. Both screens still show six digits, both still
  confirm.
- New dependencies: `flutter_blue_plus` and `nfc_manager` (Android only; no NFC
  reader is expected on his PC). Permissions: `BLUETOOTH_SCAN`,
  `BLUETOOTH_CONNECT`, `NFC`.
- No MAC address and no device name in the advertisement. A tag that matches no
  pairing is ignored. When the adapter or BlueZ is absent the screen says "no
  Bluetooth" and the other discovery paths stay.

## 5. Order

Every phase can be tried on his phone and his PC. Size is my estimate.

1. **No-model mode.** (M) The app boots into the jobs grid, the tiles work,
   files move, reminders fire, clipboard syncs, with no model and voice off.
   The model row moves to Settings and first run stops offering it. Test: a new
   `test/no_model_test.dart` drives the shell with a null brain through a file
   fetch and a reminder; `onboarding_test` is updated to the new rule; then one
   real run on the phone with the model removed.
2. **The missing jobs, one at a time.** (M each) A screenshot a peer can ask
   for; PC control in the owner's order (open a path, focus a window, run a
   saved command); his own one-tap buttons stored as phrase to action, runnable
   with no model. Test: one executor test per action; `capability_test` keeps
   its two invariants.
3. **Voice, offline and switchable.** (L) sherpa-onnx in, platform speech kept
   as an option. Wake word on the PC too. Test: the existing wake contract
   tests, plus faked-engine tests on the new seams; one real phrase on the phone
   and one on the PC.
4. **Sleep, offline, reviewable.** (L) Journal, proposals, trash, the morning
   card, the replay harness. Test: a synthetic day of JSONL gives the expected
   proposals; a property test that `ownerSet` facts never change; a replay
   report.
5. **BLE discovery.** (M) Tag advertise and scan, paired-only match, TCP
   untouched, "no Bluetooth" when the adapter is missing. Test: two services on
   loopback with a fake BLE transport; then his Samsung phone finding the PC
   with UDP blocked.
6. **NFC tap.** (S) Read and write the existing code over NDEF. Test: the
   offline pairing tests driven from a fake tag.

Speed is a constraint on every phase, not a phase of its own. The PC is an i5
with 8 GB: no new always-on process, no model load at boot, and the wake word is
the only resident audio path.

## 6. What must not break

- The 454 tests. Phases add tests. The only test that changes on purpose is
  `onboarding_test` in phase 1, for the reason given at the top.
- The pairing paths that exist: QR, typed code, no-network code, cable. BLE and
  NFC go next to them.
- The app with no model at all. That becomes a tested mode in phase 1 and stays
  tested.
- The rules in `ARCHITECTURE.md`: `core` never imports `ui` or `mesh`; one
  writer per event; a setting that cannot work is not drawn.

## 7. Still open

1. Live screen share: is it in scope at all, or is a screenshot enough?
2. The plugin format: a folder of scripts with a manifest, or a Dart interface?
3. Sleep review on which device: the one that ran the sleep, or every paired
   device?

## 8. To start phase 1

Needed from the owner: a green `flutter test` baseline from his own machine.
His PC stays untouched by me. In his existing checkout he runs:

```
flutter pub get && flutter test
```

The last line gives the pass count. If it does not say 454, we use his number as
the baseline and note the difference in the new `PLAN.md` history.
