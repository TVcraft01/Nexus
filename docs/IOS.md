# Nexus on an iPhone

The iPhone is a **light device**: it pairs, browses and receives files, and shares the
clipboard. The heavy work — the language model, the vision descriptions, anything that
changes the world — happens on the paired PC.

Target device: **iPhone 6s, iOS 15.0.2, 2 GB RAM, arm64**. No Mac is available, so the
build happens on a GitHub macOS runner and the installing happens on the Linux PC.

---

## What works, and what iOS does not allow

| Feature | On the iPhone | Why |
|---|---|---|
| Pairing by QR code | **works** | `mobile_scanner` (iOS 12+), camera permission |
| Mesh connection to a paired device | **works, while the app is open** | pure-Dart sockets; iOS suspends the process in the background |
| Browse a PC's shared folders | **works** | the PC serves the files; the phone only asks |
| Download a file from the PC | **works** | saved into the app's own Documents |
| Rename / delete a file on the PC | **works** | server-side operations |
| Send this phone's clipboard to the PC | **works** | writing to the pasteboard needs no permission |
| Receive the PC's clipboard here | **works, with a visible cost** | reading the pasteboard makes iOS show "Pasted from Nexus" on 15.x; there is no silent read |
| Read text / name objects in a photo | **works** | Apple's Vision framework, on the device — see [Vision](#vision) |
| Reminders, with the app closed | **works, once notifications are allowed** | iOS schedules it, not a Dart timer — see [Reminders](#reminders) |
| Wake word ("Hey Nexus") | **not available** | this build bundles it for Android only (`supportsWakeWord`) |
| On-device model (llama.cpp) | **not available** | `kOnDeviceAiPlatforms` is android and linux; a 2 GB phone could not hold the weights anyway |
| Remote control of this iPhone | **impossible** | iOS forbids an app injecting input. The screen and input channels are Android-only |
| Background sync | **not possible** | iOS suspends the app; the socket dies with it |
| Notifications pushed from the PC | **not possible** | Android uses a notification listener; iOS has no equivalent |
| Nearby discovery (LAN scan) | **not yet** | this app announces over UDP multicast, which on iOS needs the paid `com.apple.developer.networking.multicast` entitlement. Pairing by QR avoids the need entirely. `NSBonjourServices` declares `_nexus._tcp` for the day this moves to Bonjour, which needs no entitlement |

Settings says all of this in the app, on iOS, under **This phone**.

`Info.plist` also declares `NSMicrophoneUsageDescription` — *"Used for voice input and
wake word when you turn them on"*. Neither feature runs on iOS today, but the key is
there because iOS **terminates** an app that opens the microphone without it: the risk
was a crash on the first mic access, not a missing dialog.

---

## Reminders

A reminder fires with Nexus closed on iOS. The Dart engine's timer only runs while the
app is open, so each pending reminder is also handed to the phone itself, exactly as
AlarmManager receives it on Android.

- The channel is `dev.nexus.nexus/reminders`, answered by `ReminderBridge` in
  `ios/Runner/AppDelegate.swift` and by `ReminderAlarms.kt` on Android.
  `lib/core/reminder_alarms.dart` holds the Dart side for both.
- `scheduleReminder` uses `UNCalendarNotificationTrigger` built from the due time's
  calendar components, with **no time zone attached**. iOS reads those components in the
  phone's current zone when the moment comes, so a reminder set for 08:00 still rings at
  08:00 after a daylight-saving change. No arithmetic in the app decides that.
- Notifications are a permission, so the first reminder made on the iPhone shows iOS's
  own question — that is the moment the person understands why it is asked. Every system
  but iOS answers "granted" from the bridge, so nothing about reminders on Android or the
  PC changes.
- A "no" is never silent: the app then says *"Nexus can ring a reminder while it is closed
  only if notifications are on for it"* and offers **Open settings**, which goes straight to
  the Nexus page in iPhone Settings. The Reminders tile in the home grid repeats the same
  line above the list, with the same button, for as long as notifications are off.
- A reminder survives a restart: it is stored on this device and re-handed to iOS at
  startup, so it still rings and still shows its time in the Reminders list.
- While Nexus is on screen the notification is suppressed by iOS 14 and later; the
  reminder still arrives as a message in the thread and as the banner at the bottom.
- **The bridge needs a re-signed build to test.** It is Swift in the Runner target, so no
  Dart reload can add it: rebuild the unsigned IPA and re-sign it with SideStore, AltStore
  or SideLoadly before a reminder can ring.

## Vision

`lib/core/vision_engine.dart` is the one interface for text recognition and image
labelling. The method channel is `dev.nexus.nexus/vision`, and each platform answers it:

| | Android | iOS |
|---|---|---|
| text | ML Kit, `text-recognition:16.0.1` | `VNRecognizeTextRequest` |
| objects | ML Kit, `image-labeling:17.0.9` | `VNClassifyImageRequest` |
| implementation | `android/app/src/main/kotlin/dev/nexus/nexus/VisionBridge.kt` | `ios/Runner/VisionBridge.swift` |

This split exists for one reason: the `google_mlkit_*` Dart packages declared
`s.ios.deployment_target = '15.5'`, and an iPhone 6s cannot run anything above 15.0.2.
CocoaPods would never have resolved a 15.0 build with those pods. Vision has been in iOS
since 13, so it adds no floor and no download.

Nothing in the pod graph now requires more than **iOS 15.0**. If a dependency ever does,
`pod install` fails with the pod's name instead of the build failing on the phone.

---

## How to build

There is no Mac. `.github/workflows/ios-unsigned.yml` runs on a `macos-latest` runner,
builds with `--no-codesign`, and uploads an unsigned `.ipa`.

### It is manual-only, and that has a consequence

The workflow has a single trigger, `workflow_dispatch`. GitHub will only dispatch a
workflow **that exists on the default branch**, so while this file lives only in an
unmerged pull request, `gh workflow run` answers:

```
HTTP 404: workflow ios-unsigned.yml not found on the default branch
```

Merge it to `main` first, then:

```bash
gh workflow run ios-unsigned.yml --ref main -f deployment_target=15.0
gh run watch
gh run download --name nexus-unsigned-ipa
```

One verified run of this build produced:

- `nexus-unsigned.ipa`, 23 MB
- `Payload/Runner.app` → `Runner`, a `Mach-O 64-bit arm64` executable
- `MinimumOSVersion = 15.0`, `UIDeviceFamily = [1, 2]`, `UIRequiredDeviceCapabilities = [arm64]`
- no ML Kit anywhere in the bundle, and no wake-word `.onnx` models either — see below

### The wake-word models are left out of the iOS bundle

`pubspec.yaml` declares the three openWakeWord models (`assets/wake/*.onnx`) for every
platform, because Flutter has no per-platform `assets:` block. The wake word is
Android-only (`supportsWakeWord`), so `.github/workflows/ios-unsigned.yml` drops those
three declaration lines before `pub get`, then fails the build if any `.onnx` file
survives in `Runner.app`. Android is untouched: the APK job checks out the same commit
and builds the manifest as written.

What stays is the **wake-word plugin's Android half** only. The iOS half is not in the pod
graph at all: the repository vendors the plugin in `third_party/open_wake_word` (upstream
0.3.0, `android/`, `src/` and `lib/` byte for byte) and declares no iOS platform, so
CocoaPods never asks for the `onnxruntime-c` pod that stopped the build. Nothing on iOS
ever reaches the plugin either — `WakeWord.startIfSupported` refuses before it builds a
controller, and the default engine on a platform without the native half is a stub that
says the wake word does not work on this iPhone and does nothing (`lib/mesh/wake_word.dart`),
which is what `test/wake_word_platform_gating_test.dart` asserts.

### What comes out is not installable as-is

It is **unsigned**. A sideloader re-signs it with your own Apple ID. A free Apple ID gives
a **7-day** certificate, **3 apps** per device and **10 App IDs** per week.

---

## Installing on the iPhone

### 1. On the iPhone

1. Plug it into the PC, unlock it, tap **Trust**, enter the passcode.
2. **There is no Developer Mode to enable.** Developer Mode arrived in iOS 16; on 15.0.2
   there is nothing to turn on, and the certificate is trusted after install instead.
3. Join the same **Wi-Fi** as the PC — sideloaders refresh over the local network, and
   cellular is not enough.

### 2. On the PC: the USB daemon

`usbmuxd` is what lets anything talk to an iPhone over USB. It is not installed on this
machine, and installing it needs admin rights. Run this yourself:

```bash
sudo pacman -S --needed usbmuxd
```

Then start it, so it is running now and after a reboot:

```bash
sudo systemctl enable --now usbmuxd
```

Check that the phone is visible:

```bash
idevice_id -l          # prints the device UDID when it works
```

`libimobiledevice` (which provides `idevice_id`, `iproxy` and the rest) is already
installed.

### 3. On the PC: sign and install with xtool

```bash
# once: the Apple ID is typed here, by you, and the password never leaves this terminal
xtool auth login

xtool devices                                  # confirm the phone is seen
xtool install nexus-unsigned.ipa
```

Alternatives that work from a non-Mac PC: SideStore, AltStore (needs AltServer), or
Sideloadly under Wine. All of them re-sign the same unsigned IPA; none of them need a Mac.

### 4. After it installs

Settings → General → VPN & Device Management → your Apple ID → **Trust**, otherwise iOS
refuses to launch the app.

Re-sign before the 7 days run out, or the app stops opening.

---

## Why `llamadart` and `open_wake_word` are still dependencies

`pubspec.yaml` has no per-platform dependency switch, so neither package can be dropped
for iOS alone; removing either would also remove it from Android, where both are used. So
both stay, and the iOS build is arranged around them instead.

- **`llamadart`** ships no pod at all (its native runtimes arrive through a build hook),
  and nothing calls it on iOS — `kOnDeviceAiPlatforms` is `{android, linux}`, so the
  on-device model is never offered and never loaded.
- **`open_wake_word`** is vendored: `pubspec.yaml` keeps the pub.dev version and
  `dependency_overrides` points at `third_party/open_wake_word`, which is upstream 0.3.0
  with the iOS half removed. Its Android half — `android/`, `src/`, `lib/` — is unchanged,
  so the wake word builds and runs exactly as before on the phone that has it.

### Why the copy, and not a Podfile change

The Podfile used to carry two workarounds for this plugin (`:linkage => :static` and a
`post_install` header path for `${PODS_ROOT}/onnxruntime-c/include`). Both were there to
make an unused iOS half compile, and neither could fix the first failure it hit on a clean
machine: `pod install` downloads `onnxruntime-c` 1.17.1 from
`https://onnxruntimepackages.z14.web.core.windows.net/pod-archive-onnxruntime-c-1.17.1.zip`,
and that URL now answers **404**. No Podfile can make a dead download work; only leaving
the pod out of the graph can. `use_frameworks! :linkage => :static` stays, because every
pod left in the graph is a source pod that links either way.

---

## What is not done

- **Nothing has been installed on an iPhone.** The build and the `.ipa` are verified; the
  install path is written down, not walked.
- **No iOS implementation of the `dev.nexus.nexus/*` channels.** There are 14 of them and
  they are answered by 5,096 lines of Kotlin. On iOS the Dart side either checks the
  platform first or catches the failure, so nothing crashes — but features behind them
  (torch, phone actions, reminders, USB serial, screen capture, the wake word, the local
  model) do not exist here.
- **Nearby discovery does not work on iOS**, for the entitlement reason in the table
  above. Pairing is by QR.
- **The app icon is Flutter's default.** `flutter create` generated the icon set and
  `flutter_launcher_icons` has not been run for iOS.
