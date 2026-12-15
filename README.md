# Nexus: The Local-First AI Assistant

Nexus is an AI assistant that runs on the devices you already own. It pairs your
phone and your PC directly, keeps the answers and the memories on those
machines, and never asks you to make an account.

> **Proprietary software.** Nexus is proprietary software. All rights reserved.
> Copying, redistribution or resale is not allowed. This project is private and
> is not open for reuse. See [LICENSE](LICENSE).

Version **1.0.1**.

## Features

### On-Device AI
Nexus runs Qwen 2.5 0.5B or Llama 3.2 1B on the phone itself, or routes a
question to Ollama on your paired PC when it is reachable and better suited.
Both paths are local; there is no API key and no cloud model.

### Vision
Photos and screenshots are read on the device with ML Kit, and described by a
local vision model when one is installed. Ask what is on the screen, or send a
photo from the camera roll and ask about it.

### Voice
Speech recognition and spoken replies run on the device. Push to talk, dictate
into the composer, or start live conversation — a hands-free loop that listens,
answers, and reads the answer back.

### Location reminders
Say "remind me to buy milk". Nexus finds the nearest supermarkets with
OpenStreetMap, fences the closest three, and says "you need to buy milk" when
you walk into one. Or pick a place yourself: a title, an optional note, and a
circle around it (150 m by default). Either kind rings once or every time you
arrive, and the phone checks your position itself, so it works with Nexus
closed. Reminders stay on the phone; the shop search needs no account and no
key. Add and manage them in **Settings → Place reminders**. See
[docs/LOCATION_REMINDERS.md](docs/LOCATION_REMINDERS.md) for the permission and
battery settings each phone needs, and for how the shop search works offline.

### Mesh
Phone and PC find each other on your own network, pair by scanning a QR code,
and stay connected over a direct socket. Files move between them without an
upload: `get report.pdf from my pc` on the phone is enough. Paired devices can
also share compute — the phone can run a request on the PC's larger model.

#### Discovery

Nearby devices are found by UDP multicast and broadcast on port 51822, with a
unicast hello to every address this device has seen before. That socket is
best-effort: a unicast reply lets two Nexus devices find each other on a router
that drops multicast, and the app says when it cannot receive instead of
claiming to listen.

TCP is the guaranteed path. Every paired device is probed on its last-known
address and port, and — only on this device's own private `/24` — the subnet is
swept when that address is stale. A device counts as found only after the
pairing key is proved, so an open port with the wrong key is never a peer. The
Settings → Devices section says, per device, whether it was found via UDP, found
via TCP, or not reachable, and whether UDP discovery is unavailable at all.

On the Samsung Android 16 test phone the socket bound at launch never receives a
datagram from the network: its own loopback probe does not arrive, the kernel
answers `NoPorts` for packets sent to it, a `nc` listener on the same port does
receive them, and inbound TCP works. Rebinding heals a deaf launch socket on
that phone once, but not the network path itself. That is recorded in
`docs/DECISIONS.md` as an unexplained, device-specific observation.

#### Bridge

Nexus serves a small HTTP API on `127.0.0.1` so the automation you already run
can ask it things and make it act. It speaks three shapes, because those are the
ones already installed:

- **Tailscale's status document.** `GET /status` returns `Self` and `Peer` with
  `Online`, `TailscaleIPs`, `CurAddr` and `LastSeen`, plus a `Nexus` block with
  this device's mesh port, how many peers are online, and whether UDP discovery
  can receive. Every route is direct, so `Relay` is empty and the byte counters
  Tailscale reports are left out rather than invented. (`LastSeen` is the zero
time for a peer that is not answering — the same thing Tailscale writes for a
peer it has never seen.)
- **Home Assistant's REST API.** `GET /api/`, `GET /api/states`,
  `GET /api/states/<entity_id>`, and `POST /api/services/nexus/run_agent` with
  `{"agent": "..."}`. Each paired device is a `device_tracker`: `home` while it
  answers, `not_home` while it does not. `sensor.nexus_udp_discovery` is the same
  "can this socket receive" fact Settings shows. There is no state history, so a
  state's timestamps are the time of the reading.
- **A Shortcut's intent.** `POST /intent` with `{"name": ..., "agent": ...}`,
  or `GET /intent?name=status` for a one-step Shortcut. The intents are `status`
  (a sentence to show or speak) and `run_agent` (the same run the dashboard's
  button does).

Every route needs the bearer token, is answered on loopback only, and refuses a
request that carries a web page's `Origin`. The token is made once at first
launch and kept, so an automation's configuration survives a restart; the URL and
the token are printed to the developer log at launch.

The bridge does not pretend to be the products it borrows from: there is no
WireGuard tunnel, no relay, no App Intents (an Apple-only API) and no Home
Assistant state machine. It is the calling surface over this device's real mesh
and its real agent runs.

### Server Agent
A deliberately narrow SSH client for Linux servers you own. It explores a
machine read-only (CPU, memory, disks, Docker, GPU), has the local model write a
two-sentence summary, and keeps that summary in the memory vault. Changes only
happen through pre-approved playbooks — starting with a Minecraft server — and
every command is shown before anything runs.

## Install

### Android

The release build is an APK signed with the project's own key:

```
build/app/outputs/flutter-apk/app-release.apk
```

Install it over USB with `adb`, or copy it to the phone and open it (allow
installing from unknown sources for your file manager):

```bash
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

A Play Store bundle is built alongside it at
`build/app/outputs/bundle/release/app-release.aab`.

The first launch offers to download a model (469 MB or 771 MB). Nothing else is
required to start using the assistant.

### The Android signing key

The release key is **not** in this repository. It lives outside it, in a folder
only the owner has, and `android/key.properties` (gitignored) tells Gradle where
it is. A release build without that file stops with one sentence saying so;
debug builds need nothing.

In GitHub Actions the key arrives as four repository secrets, never as a file in
the tree: `ANDROID_KEYSTORE_BASE64` (the keystore, base64), 
`ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`. The
Android job writes `android/key.properties` on the runner and deletes it with the
runner. Without them, CI still builds, but signs with a throwaway key, which
Android will not install over an existing Nexus — the job log says so.

The old key was committed here with its password and stayed public for about
108 days. Treat it as burned and never sign with it again. A new key has been
in use since 2026-12-15: it lives only in the four CI secrets, its SHA-256
fingerprint is in `docs/SECURITY.md`, and installing its build over an app
signed with the old key needs one uninstall first. `docs/SECURITY.md`
has the incident, the dates, the keytool command that makes a new key and its
four-line `android/key.properties`, what to do if Nexus is on a store (the Play
Console upload-key reset), and what history cleanup would cost.

In CI the workflow writes `android/key.properties` from four repository secrets:
`ANDROID_KEYSTORE_BASE64` (the `.jks`, base64), `ANDROID_KEYSTORE_PASSWORD`,
`ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`. With none of them set, the
`Android APK` job still builds and signs with a throwaway key made on the runner,
so the release build is proven, and `Publish release` publishes nothing.

`.github/scripts/check-secrets.sh` fails when a tracked file is a key file, a
password or a token. To run it before your own commits:

```bash
git config core.hooksPath .githooks
```

### Linux Desktop

The release build is a self-contained folder — the binary plus its Flutter
assets and libraries:

```
build/linux/x64/release/bundle/
```

Run it in place:

```bash
./build/linux/x64/release/bundle/nexus
```

To share it, copy the whole `bundle` folder (not just the `nexus` binary) to
another x86-64 Linux machine and run `./nexus` from inside it. It needs a
desktop session with GTK 3 and OpenGL.

On the PC, Nexus detects a local Ollama at `127.0.0.1:11434` and advertises it to
the phone during pairing, so the phone can send heavy questions to the desktop.

## Privacy Guarantee

**Nexus is 100% local. No data, audio, or images are ever sent to a cloud
server. No accounts are required. All AI processing happens on-device or via
your own paired local network.**

Nothing leaves a device unless you send it yourself: a file to a device you
paired, a message to your own PC, or a request to a server you added in the
Server Agent. There is no cloud copy, no telemetry, and no training on your
data.

Nexus learns about you using a local memory vault, including the summaries it
writes about servers you connect. That vault never leaves your device, is never
used to train models, and you can view, edit, or delete it at any time in
Settings › Privacy.

The full text is in the app at **Settings › Privacy › Privacy Policy**.
