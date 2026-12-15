# Nexus local commands (Jev)

Nexus now reads your sentence with a small local decider called **Jev** first.
If the sentence is a command, Nexus does it on the device in milliseconds and
does not ask the assistant model. If the decider is not sure, the sentence goes
to the assistant the same way it did before.

No cloud account, no API key, no sign-up. Phone and PC each act on their own
device. Add **"on my phone"** or **"on my pc"** to a command to send it to a
paired device; Nexus asks that device to run it and says the answer that device
gives.

A sentence that starts like a command but matches nothing answers in one plain
sentence — "I did not get that. Try 'set a timer for 5 minutes'." — and never
asks the assistant model. Only a real question (or an open-ended request) goes
to the assistant.

## What the fast path does

1. Jev returns an **intent label**, a **confidence**, and the **slots** it got
   (time, item, shop kind, app name, device).
2. Below the confidence threshold (**0.60**) Laya's answer is not trusted. If
   the exact rule reader recognizes the sentence, the rules answer instantly;
   if the rules miss too, the sentence falls through to the assistant model.
3. Every path is timed in the Developer Logs tab:
   - `JEV: rules decider in 0.1 ms — intent=timer.set confidence=1.00 slots={...}`
   - `JEV: fast path handled timer.set in 0.1 ms`
   - `JEV: fast path missed (confidence 0.08 < 0.60) — assistant path`
   - `AI: answer in 2400ms (...) — old path after JEV took 0.1 ms`

### Measured speed on this build machine

- **Rule decider + router:** 2000 mixed sentences in 114–203 ms total, an
  average of **0.06–0.10 ms per sentence** (Dart debug test VM, warmed regex
  cache). One reminder sentence with time/place parsing took 1.6–2.9 ms on the
  first call. This is the path on Android and when `laya-serve` is not running.
- **Laya `multilingual` on CPU via `laya-serve` 0.6.0:** 39-criterion typed
  choice measured **0.42–0.69 s** per sentence including HTTP, on the same
  machine. Of 7 sample sentences, 3 got confident Laya answers (0.79–0.94
  confidence, all correct: `timer.cancel`, `wifi.on`, `brightness.set`), 3 were
  below 0.60 and were answered instantly by the rules, and 1 non-command fell
  through to the assistant. A slow call over 1.5 s falls back to rules.
- **Old assistant path (model):** not measured here because this build machine
  has no local assistant model or Ollama runtime. TV can read the real number
  in Developer Logs: the assistant line now shows both the old path time and
  the JEV decider time before it.

### Where Laya runs

The Laya implementation of the decider talks to the open Laya decision model
(`laya-ai.com`, GitHub `NandhaKishorM/laya`, Apache 2.0, Hugging Face
`convaiinnovations/laya`) over its local HTTP server on the same PC.

- Smallest checkpoint checked: **`laya-multilingual`** (mmBERT-base, about
  322M parameters). A quantised ONNX build fits a phone (about 180 MB int4),
  but there is no usable Flutter/Dart phone runtime for Laya yet — the Node
  runtime is desktop only. So the phone uses the instant rule decider and never
  pretends to run Laya.
- On a Linux, Windows or Mac PC, Nexus probes `http://127.0.0.1:8000/health`.
  If `laya-serve` answers, Nexus posts a typed `choice` question to
  `http://127.0.0.1:8000/v1/systemone` with `model: multilingual`. Nothing
  leaves the machine.
- If the server is missing, slow (over 1.5 s) or returns an error, the instant
  rule decider answers instead and the log says `source=rules`.
- To run Laya on your PC:

  ```bash
  python3 -m venv ~/laya-env
  source ~/laya-env/bin/activate
  pip install "laya[serve]"
  laya-serve
  ```

  Keep `laya-serve` running while you use Nexus. If it is not running, all
  commands below still work through the rule decider.

## Commands

Each row is one command group: what you can say, what Nexus answers, what
permission it needs, and where it works. "Android" means the Nexus phone app.
"Linux PC" means the Nexus desktop app on Linux (X11 desktop).

### Questions Nexus answers locally

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Time | "what time is it", "what's the time", "time now" | "It's 14:24 on Tuesday 15 December 2026." | None | Everywhere |
| Date | "what's the date", "what day is it", "today's date" | "Today is Tuesday 15 December 2026." | None | Everywhere |
| Battery | "battery", "how much battery is left", "what's my battery level" | "Battery at 84%." | None beyond device status | Android, Linux PC (with a battery). Windows and Mac say so in one sentence |
| What is on my list | "what's on my list", "show my reminders", "show my tasks" | "On your list: take out the trash at 20:00; call mom." or "Your list is empty." | None | Everywhere |

### Timers

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Set a timer | "set a timer for 10 minutes", "set a 5min timer", "start a 5 minute timer", "timer 5", "timer for 30 seconds", "half an hour", "an hour and a half", "1h30" (also "ten minutes", "1 hour 30 minutes") | Android: "Timer set for 10 minutes; it will ring in the clock app." If the Clock app refuses: "Timer set for 10 minutes; your clock app refused, so Nexus will ring instead." Linux: "Timer set for 10 minutes." | None on Android (Clock app timer plus Nexus's own fallback alarm). Linux uses desktop notifications while Nexus is open | Android, Linux PC. Windows and Mac say so in one sentence |
| Cancel timers | "cancel my timers", "cancel the timer", "stop my timer", "stop my 5 min timer", "stpo the timer", "clear all timers" | Android: "Timer stopped." or "Timers stopped." (only after the Clock notification disappears); without Notification access Nexus opens the switch and shows an information mark, not a tick. Linux: "Timer cancelled." or "There is no timer running." | Android Notification access (so Nexus can press the Clock timer notification's own Cancel button) | Android, Linux PC. Without Notification access Nexus asks once and never claims a stop |
| How long is left | "how long is left", "how much time is left", "timer status" | "9 min 59 sec left." (or "No timer is running.") | None | Android, Linux PC. Reports timers Nexus set; a timer started in the Clock app is not visible to an app |

### Alarms

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Set an alarm | "set an alarm for 7", "set an alarm for 7am", "set a 7am alarm", "set an alarm for 0730", "set an alarm for 7h30", "wake me up at 6:45", "alarm for 8:30 pm" | "Alarm set for 07:00." | Android alarm permission (SET_ALARM). Linux uses desktop notifications while Nexus is open | Android, Linux PC. Windows and Mac say so in one sentence |
| Cancel alarms | "cancel my alarm", "cancel all my alarms", "turn off my alarm", "dismiss my alarm" | "Alarm cancelled." / "All alarms cancelled." | Android alarm permission (SET_ALARM) | Android, Linux PC. Windows and Mac say so in one sentence |

### Reminders (all three kinds go through the Jev decider)

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Time reminder | "remind me to take out the trash at 8pm", "remind me in 10 minutes to stretch", "remind me at 7:30 to call mom" | "Reminder set for 20:00 — I'll tell you then." | None while Nexus is open; Android notifications for background ringing | Everywhere (background alarm ringing on Android; on a PC it rings while Nexus is open) |
| Place reminder | "remind me to buy milk at the store", "remind me to call mom when I get to work", "remind me at the pharmacy to pick up pills" | "I will remind you to buy milk when you arrive at <place>." | Location reminders switch in Settings › Capabilities, plus Android location permission. The place name is sent to OpenStreetMap once for coordinates | Android only. A PC says place reminders use the phone's location. With the switch off Nexus says it is off and does not look anything up |
| Task reminder | "remind me to call mom", "set a reminder to stretch" (no time or place) | "Added to your list: call mom." | None | Everywhere |

### Flashlight

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Flashlight on | "turn on the flashlight", "torch on", "switch the flashlight on" | "Flashlight on." | Android camera flash | Android only. Other platforms say where it works |
| Flashlight off | "turn off the flashlight", "torch off", "flashlight off" | "Flashlight off." | Android camera flash | Android only. Routes to the existing tool; the off fix is owned by another chat |

### Open apps

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Open an app | "open musify", "open my music", "open pulse", "launch spotify" | "Opened Musify." or "I couldn't find an app named \"x\"." | None on Android (package query lists installed apps). Linux uses `gtk-launch` or PATH | Android, Linux PC. Apps are discovered on the device, not a fixed short list: "open my music" asks Android for installed music apps (Musify, Pulse or any other), and "open <name>" matches installed labels and packages. Windows and Mac say so in one sentence |

### Music

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Play | "play", "resume", "play music", "play some music" | "Playing." | Android media session; Linux `playerctl` | Android, Linux PC. Windows and Mac say so in one sentence |
| Pause | "pause", "pause the music", "stop the music" | "Paused." | Android media session; Linux `playerctl` | Android, Linux PC. Windows and Mac say so in one sentence |
| Next | "next", "next song", "skip", "skip this song" | "Next track." | Android media session; Linux `playerctl` | Android, Linux PC. Windows and Mac say so in one sentence |
| Previous | "previous", "previous song", "go back a song" | "Previous track." | Android media session; Linux `playerctl` | Android, Linux PC. Windows and Mac say so in one sentence |

### Volume and brightness

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Volume up | "volume up", "turn the volume up", "turn it up", "louder" | "Volume up." | Android audio volume access; Linux `pactl` | Android, Linux PC. Windows and Mac say so in one sentence |
| Volume down | "volume down", "turn the volume down", "turn it down", "quieter" | "Volume down." | Android audio volume access; Linux `pactl` | Android, Linux PC. Windows and Mac say so in one sentence |
| Brightness up | "brightness up", "turn the brightness up", "brighter" | "Brightness up." (or "Brightness set to 60%.") | Android screen brightness (writing system settings needs "modify system settings"); Linux `xrandr` (X11) | Android, Linux PC. A refusal or settings fallback (panel opened, switch still off) is shown with an information mark, never a success tick. On Linux the change resets at logout or when the display is unplugged. Windows and Mac say so in one sentence |
| Brightness down | "brightness down", "turn the brightness down", "dimmer" | "Brightness down." | Same as above | Android, Linux PC. Windows and Mac say so in one sentence |
| Set brightness | "set brightness to 60", "brightness 40", "set brightness to 80%" | "Brightness set to 60%." | Same as above | Android, Linux PC. Windows and Mac say so in one sentence |

### Wi-Fi and Bluetooth

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Wi-Fi on | "turn on wifi", "wifi on", "enable the wifi" | "Wi-Fi on." or "Android won't let an app switch Wi-Fi — I opened the Wi-Fi panel, flip it there." | Android 9 and older none; newer Android blocks direct switching. Linux `nmcli` (NetworkManager) | Android, Linux PC. On Android 10 and newer Nexus opens the Wi-Fi panel and says so in one sentence |
| Wi-Fi off | "turn off wifi", "wifi off", "disable the wifi" | "Wi-Fi off." or the same honest panel sentence | Same as above | Android, Linux PC |
| Bluetooth on | "turn on bluetooth", "bluetooth on", "enable bluetooth" | "Bluetooth on." or "Android won't let an app switch Bluetooth — I opened the Bluetooth settings, flip it there." | Android 11 and older Bluetooth permission; Android 12 and newer blocks direct switching. Linux `bluetoothctl` | Android, Linux PC. On Android 12 and newer Nexus opens Bluetooth settings and says so in one sentence |
| Bluetooth off | "turn off bluetooth", "bluetooth off", "disable bluetooth" | "Bluetooth off." or the same honest settings sentence | Same as above | Android, Linux PC |

### Ringer and Do Not Disturb (phone only)

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Silent | "silent", "put the phone on silent", "silence the phone", "turn the ringer off" | "Phone is silent." or "Android won't let an app switch to silent right now — I opened the sound settings, pick Silent there." | Android sound settings | Android only. A PC says: "I can't change the ringer on Linux — Nexus does that on your phone." |
| Ringer on | "turn the ringer on", "ringer on", "unsilence the phone", "normal mode" | "Ringer is on." or the honest sound-settings sentence | Android sound settings | Android only |
| Do Not Disturb on | "do not disturb", "turn on do not disturb", "turn on dnd" | "Do Not Disturb is on." or "Do Not Disturb needs Android's Do Not Disturb access for Nexus — I opened the switch, turn Nexus on and ask me again." | Android Do Not Disturb access (Settings › Notifications › Do Not Disturb access) | Android only. Without the grant Nexus opens the access switch and says so in one sentence |
| Do Not Disturb off | "turn off do not disturb", "turn off dnd", "do not disturb off" | "Do Not Disturb is off." or the honest access sentence | Same as above | Android only |

### Small talk and control words

| Command | Say | Nexus replies | Permission | Platforms and limits |
| --- | --- | --- | --- | --- |
| Hello | "hi", "hello", "hey nexus", "good morning" | "Hello. How can I help?" | None | Everywhere |
| Thanks | "thanks", "thank you", "merci" | "You're welcome." | None | Everywhere |
| How are you | "how are you", "how's it going" | "I'm fine, thanks. How can I help?" | None | Everywhere |
| Goodbye | "bye", "goodbye", "see you later" | "Goodbye." | None | Everywhere |
| Stop | "stop", "stop it", "be quiet", "stop talking" | "Stopped." (also stops the spoken reply) | None | Everywhere |
| Cancel / never mind | "cancel", "never mind", "cancel that", "forget it" | "Okay, cancelled." | None | Everywhere |

## Platform summary

- **Android phone:** timers, alarms, time/place/task reminders, flashlight,
  open apps (any installed app, including music players like Musify and Pulse),
  music, volume, Wi-Fi (panel fallback), Bluetooth (settings fallback), ringer,
  Do Not Disturb (access fallback), brightness, battery, time/date/list, small
  talk. Runs the decider with instant rules because there is no usable Laya
  phone runtime yet.
- **Linux PC:** timers and alarms (desktop notifications while Nexus is open),
  time/task reminders (ring while Nexus is open), battery, Wi-Fi (`nmcli`),
  Bluetooth (`bluetoothctl`), volume (`pactl`), brightness (`xrandr`, X11),
  music (`playerctl`), open apps (`gtk-launch`/PATH), time/date/list, small
  talk. Tries Laya on `127.0.0.1:8000` first when `laya-serve` is running,
  otherwise uses instant rules.
- **Windows and Mac:** local questions, list, reminders and small talk work;
  every device command not yet built there answers with one plain sentence
  that names the gap and where it works (for example "I can't set a timer on
  Windows — Nexus does that on Linux and your phone.").
- **Paired device:** say "on my phone" or "on my pc" at the end of a command.
  Nexus sends the command over the encrypted mesh to the paired device of that
  kind, where it is approved and run through the same SystemActions path, and
  the reply you see is that device's own sentence. With no paired device,
  Nexus says "I don't see a paired phone to send that to."

## Testing

- `test/jev_decider_test.dart`: intent routing for every catalog example,
  slots, confidence threshold fall-through, Laya request/response parsing and
  rule fallback on Laya failure.
- `test/jev_commands_test.dart`: every command's reply, platform gap
  sentences, catalog completeness (pattern group, reply, permission,
  platforms), timer status/cancel tracking and the Linux PC backend command
  set.
- `test/jev_home_test.dart`: the real Home screen answers commands without
  asking the assistant, registers all three reminder kinds through the
  decider, and logs both path timings.
