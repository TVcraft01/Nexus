# Nexus: how good is it, and what is missing

Written 2026-12-10 from the code on `fix/chat-focus-and-cards` (`25cc6a2`).
No app code was changed to write this. Every claim below names the file and line
that decides it.

---

## 1. What a good assistant app must do

Taken from Opera (`MaestroAI-Company/opera`, README + DESIGN.md), Jan, and the
patterns the two share. A finished assistant app does these twelve things:

1. **Answers on the first minute.** A first run ends with something the user
   did, not something the user read.
2. **Says what it can do here.** The same app on two devices is two different
   apps; the screen says which one you have.
3. **Works with no model.** The model is an upgrade, never a gate.
4. **Is one tap from talking.** Voice is a front door, not a button in a menu.
5. **Gets better while you sleep.** Learning is visible, and it never needs a
   retrain.
6. **Never loses your words.** History is saved, exportable, and can be turned
   off per conversation.
7. **Asks once, honestly.** A permission is asked with a reason, and a refusal
   is remembered and explained.
8. **Fails in a sentence.** Every failure names what happened and the way out.
9. **Opens instantly.** The first frame does not wait for the network or a disk.
10. **Lets you switch things off.** Each capability has a switch, not a promise.
11. **Can be read by everyone.** Every control has a name and a 44 dp target;
    text survives 200 % scaling.
12. **Tells you which build you have.** A version that never moves is a version
    you cannot talk about.

---

## 2. Where Nexus stands

| Must do | State | What decides it |
| --- | --- | --- |
| Answers in the first minute | **Partly** | The welcome page offers a model download or Skip and nothing else (`lib/main_ui.dart:1914-1930`, Skip at `:2326`). No demo, no pairing offer, no "try this". |
| Says what it can do here | **Missing** | The truth lives in `docs/IOS.md` (the table of what iOS cannot do), not in the app. `lib/core/device_capabilities.dart:169` knows (`supportsWakeWord => isAndroid`), but no screen shows it. |
| Works with no model | **Present** | The Home grid is the app's front page and needs no model (`lib/ui/home_grid.dart:67-170`); Chat says so in plain words (`lib/ui/home_tab.dart:4626-4633`) with a Settings button (`:4550-4564`), and a no-model turn is a grey line, not a red fault (`:1902-1926`). |
| One tap from talking | **Partly** | The microphone is in the composer (`lib/ui/composer.dart:263`), and live mode exists (`lib/ui/live_mode_page.dart`), but there is no way in from Home. The wake word is Android-only (`lib/core/device_capabilities.dart:169`), so on the iPhone there is no hands-free path at all. |
| Gets better while you sleep | **Partly** | The dream pass exists and is real (`lib/core/dream.dart:36`), but it only runs when a person opens it (`lib/ui/assistant_view.dart:1982-1998`). Nothing schedules it. |
| Never loses your words | **Partly** | Chats are saved to the app's own folder, and the code says plainly there is no backup copy (`lib/core/chat_log.dart:614`). No export, no incognito. |
| Asks once, honestly | **Present** | Microphone and location ask once, remember a permanent refusal, and explain it (`lib/core/mic_access.dart:1-10,70-90`, `lib/core/location_access.dart:1-8,40-60`). iOS declares its three reasons in `ios/Runner/Info.plist`. |
| Fails in a sentence | **Present** | Red notice with the reason and a copy button (`lib/ui/home_tab.dart:4621-4660`), retry on the status line (`lib/ui/assistant_view.dart:2595`), "Try again" on files (`lib/ui/files_view.dart:1095`). |
| Opens instantly | **Missing** | `main()` awaits the mesh, the store, the paired list and the accent before `runApp` (`lib/main_ui.dart:1014,1066,1071,1107-1108`). The first frame waits for all of it. |
| Lets you switch things off | **Partly** | Three connectors can be revoked, with an audit of the last ten actions (`lib/ui/connections_view.dart:1-15`). Individual actions (alarms, contacts, SMS, apps) have no switch. |
| Can be read by everyone | **Partly** | A real test enforces 44 dp targets and names on every control (`test/accessibility_test.dart:1-20`), but only for the assistant and the pair sheet. 200 % text is covered for the tab bar (`test/narrow_360_test.dart`) and the cards (`test/home_card_fit_test.dart`). Settings, the sheets and the grid are not covered. |
| Tells you which build you have | **Missing** | `pubspec.yaml:5` still says `1.0.1+160` after two different builds. The phone cannot tell them apart. |

Also present, and worth keeping: 2,331 passing tests, French/English strings
(only 9 `french` branches in `lib/`, so English in practice), a self-hosted
mesh with no server, and no rented infrastructure anywhere.

---

## 3. The ten gaps that hurt most

**1. Voice is not the front door.**
*Why it hurts:* the owner asked for an Alexa-style helper. Today talking means
opening Chat and finding the microphone; on the iPhone the wake word does not
exist (`lib/core/device_capabilities.dart:169`).
*Smallest real fix:* a "Talk" card at the top of Home that opens the existing
live mode page. One tile, one route, no new engine.

**2. The nightly improvement never runs by itself.**
*Why it hurts:* the best idea in the app (learn from what failed, no retraining)
is invisible unless the owner remembers a menu item. He loses interest when a
project shows no gain.
*Smallest real fix:* run `DreamPass` once at launch, and when it finds
something, put one card on Home: "3 things I could learn — tap to teach me".
`lib/core/dream.dart` already returns exactly that list.

**3. The first run teaches nothing.**
*Why it hurts:* the first minute is a model download or Skip
(`lib/main_ui.dart:1914-1930`). Nothing shows what the app does, and pairing —
the whole point of Nexus — is never offered.
*Smallest real fix:* after the welcome, show three tappable examples on Home
("what time is it", "set a timer for 10 minutes", "pair my PC") that run the
real path.

**4. The iPhone's limits are not in the app.**
*Why it hurts:* `docs/IOS.md` says the iPhone has no wake word, no local model,
no screen capture, no phone actions. The app never says it, so every missing
feature looks like a bug.
*Smallest real fix:* a "What works on this phone" row in Settings → This phone,
built from the capability probes that already exist
(`lib/core/device_capabilities.dart`).

**5. No incognito, no export.**
*Why it hurts:* a private assistant that cannot forget a conversation, and
cannot hand you your own history, is asking for trust it has not earned.
`lib/core/chat_log.dart:614` states there is no backup copy.
*Smallest real fix:* an incognito switch in the chat header that skips the log
write, and one "Export chats" button that writes the existing JSON file to a
share sheet.

**6. No per-tool switches.**
*Why it hurts:* Opera lets every tool be turned off. Nexus can revoke three
connectors (`lib/ui/connections_view.dart:1-15`) but not "send an SMS" or
"read my contacts".
*Smallest real fix:* a Tools list in Settings with one switch per action group,
stored as a set that `DeviceExecutor` consults before it runs anything.

**7. Cold start waits for the world.**
*Why it hurts:* `runApp` comes after the mesh binds and the store is read
(`lib/main_ui.dart:1066-1108`). On a 2 GB iPhone that is a visible wait on every
launch, and it is the first thing the owner sees.
*Smallest real fix:* call `runApp` first with the splash, and attach the
services behind it; the pages already tolerate a mesh that arrives late.

**8. Accessibility is proven on two screens.**
*Why it hurts:* the test that enforces names and 44 dp targets covers the
assistant and the pair sheet only (`test/accessibility_test.dart`). The Home
grid, Settings and the sheets are unchecked, and a card is read as loose text
rather than one labelled button.
*Smallest real fix:* reuse `expectControlsAreUsable` on Home, Settings and each
sheet, and give each grid card one semantic label ("Files. This device, or a
paired one.").

**9. There is no single place to see what went wrong.**
*Why it hurts:* failures are sentences on the screen where they happened, and
the log is behind seven taps (`lib/core/log_service.dart:63-84`). The owner
cannot answer "why did that not work" an hour later.
*Smallest real fix:* a "What went wrong" row in Settings that opens the last
twenty failures from `LogService`.

**10. The build number never moves.**
*Why it hurts:* two different builds both say 1.0.1 (160) (`pubspec.yaml:5`),
and iOS has no update path — the IPA is re-signed by hand
(`docs/IOS.md`, "Re-sign before the 7 days run out"). The owner cannot tell
which build is on the phone.
*Smallest real fix:* bump `+N` on every build and show "build N" in
Settings → About.

---

## 4. Suggested order, and the gain the owner sees

| Order | Gap | What he sees, and when |
| --- | --- | --- |
| 1 | **Voice front door** (gap 1) | A "Talk" card on Home. One tap, he is talking. First screen, first minute. |
| 2 | **Nightly improvement card** (gap 2) | A card that says what the app learned from his own failures, and teaches it in one tap. Visible gain without a retrain. |
| 3 | **First-run examples** (gap 3) | Three taps that work on the first run, before any model is downloaded. |
| 4 | iPhone limits row (gap 4) | Stops him guessing why a feature is absent. |
| 5 | Incognito + export (gap 5) | Trust, and his words are his. |
| 6 | Per-tool switches (gap 6) | A screen that shows what the app can do, and lets him say no. |
| 7 | Instant start (gap 7) | The app opens at once. |
| 8 | Accessibility everywhere (gap 8) | Works with VoiceOver; easier to read. |
| 9 | What went wrong (gap 9) | He can report a failure without a debugger. |
| 10 | Build number (gap 10) | He knows which build he is running. |

**Why the first three, in that order:** all three are on the Home screen, all
three are small (a tile, a card, a strip of examples), and all three answer the
one question he keeps asking — "is this a good app?" — in the first minute,
before any model, any pairing and any settings screen. Gap 1 is his own
headline want; gap 2 is the idea that makes Nexus different from a chat box;
gap 3 is what stops a first run from being a download prompt.

**What is not on this list, on purpose:** MCP, cloud sync, sharing links,
standby mode and desktop apps. Each is a month, not a day, and none of them
makes the first minute better. They belong after the ten above.
