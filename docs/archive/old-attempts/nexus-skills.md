# nexus-skills — the downloadable command packs

Repo: `TVcraft01/nexus-skills` (deleted). Read on 2026-12-14. Three files:
`README.md` (two lines), `LICENSE` (proprietary, all rights reserved) and
`index.json`, the whole of the attempt.

## What the attempt was

A skill-pack registry for the assistant: one `index.json` holding six packs of
command patterns, meant to be fetched and parsed at runtime so the app's
vocabulary could grow without shipping a new build. The pack ids were
`com.nexus.media`, `com.nexus.timer`, `com.nexus.system`, `com.nexus.info`,
`com.nexus.nav` and `com.nexus.notes`.

## Already in Nexus (why the registry was not carried over)

Current Nexus keeps its vocabulary in `lib/core/capability.dart`: one typed
entry per action with a label and a **verified example that must parse back to
its own action**, enforced by `test/capability_test.dart`. A downloaded
`index.json` would be a second, unchecked owner of the same fact — the exact
five-owner problem `ARCHITECTURE.md` describes as already fixed. Nothing here
is worth re-importing as data.

## Kept: the pack schema

The shape itself is a clean, small format, and worth remembering if skill
packs ever come back as an opt-in extra:

```json
"commands": [{
  "name": "Play On App",
  "actionType": "PLAY_MEDIA_APP",
  "pattern": "^(?:play|listen to) (.+?) (?:on|in|with) (spotify|deezer|…)$",
  "payloadTemplate": "resume",
  "examples": ["play jazz on spotify"]
}],
"grammar": ["play", "pause", "next track", "what's playing", "skip", "my flow"]
```

Three things in it are better than a plain phrase list:

- **`actionType` is a closed name**, not code — the same "name maps to a
  local function, never a snippet to run" rule as `NexusV3`'s manifests.
  Pack files can add phrasings but can never add behaviour.
- **`payloadTemplate`** carries a fixed argument for a whole family of
  phrasings ("volume up" → `ADJUST_VOLUME` + `10`), so one action covers many
  sentences without new code.
- **`grammar`** is a short keyword list per pack, separate from the regexes:
  free vocabulary for a speech recogniser to bias toward, which is what makes
  "what's playing" survive a noisy mic. Nexus has no per-skill speech grammar
  today; `lib/core/speech.dart` only repairs glued verbs after the fact.

## Kept: phrasing families and text

The patterns are dense and worth mining when a phrasing is missing. The best
ones, quoted small:

- media with a target app: `^(?:play|listen to) (.+?) (?:on|in|with) (spotify|deezer|youtube music|…)$`
- sleep timer that is also a media command: `^(?:sleep timer|(?:stop|pause) (?:the )?(?:music|audio|playback)? ?(?:in|after)) (?:for )?(\d+) (minutes?|mins?|hours?|hrs?)$`
- do not disturb, both word orders in one pattern: `^(?:turn|switch) (?:the )?(?:(?:do not disturb|dnd) (?:on|off|enable|disable)|(?:on|off|enable|disable) (?:the )?(?:do not disturb|dnd))$`
- a small set of app ids as an argument: `"payloadTemplate": "com.google.android.calendar"`

The pack descriptions are also good short UI text: "Timers & Alarms — Set
timers, alarms, sleep timers, and countdowns", "Notes, Lists & Communication".

## Left behind

The `LICENSE` says all rights reserved, so there is nothing to copy as code;
these notes are the whole of what is kept. The repo had no versioning story
for a pack (every pack was `"version": "1.0.0"` with no update check) and no
signature or hash check, so a fetched pack was trusted on arrival — a reason
it was never the right design.
