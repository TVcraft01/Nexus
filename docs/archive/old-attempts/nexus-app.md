# nexus-app — the Flutter phone + PC attempt

Repo: `TVcraft01/nexus-app` (deleted). Read on 2026-12-14. 156 files, one
Flutter app (`pubspec.yaml` name `nexus_app`, version 0.1.0) that ran on Android
and Linux from one codebase, plus a separate Node tool in `vaultsync/`.

## What the attempt was

One local-first app that paired two devices by QR code, sent files between them
with AES-GCM, ran a small local model and offline voice, and could hand a
coding prompt from the phone to a paired PC. It had more surface than the
current Nexus had at the time: a password vault, an accessibility-driven
"math notes" overlay, a maintenance pass, and opt-in internet access between
paired devices.

That last part is the one real design win. The rest either landed in current
Nexus in better form, or never got past a screen.

## Already in Nexus (left behind, on purpose)

- QR pairing, the HKDF-SHA256 + AES-GCM scheme and the HMAC pairing proof —
  current `lib/core/crypto.dart` and `lib/mesh/offline_pairing.dart` do this,
  with per-pair session keys and a clearer "not forward-secret" note.
- File transfer over the LAN, stale-IP re-discovery, progress, received-file
  log — `lib/mesh/file_transfer_service.dart`.
- On-device model tiers, offline speech, service binding, reminders — the
  whole `lib/core` stack.
- The 6 command packs in `nexus-skills` are now one typed registry
  (`lib/core/capability.dart`), not regex JSON.
- `math_notes` is close to `evaluateMath` in `lib/core/answers.dart`, so its
  evaluator was not copied. Only its privacy rules are kept (below).

## Kept: 1. Internet access with no relay

Current Nexus is LAN-only. This attempt is the only worked-out design we have
for "reach my own device from another network, still device to device". The
value is in the shape and in the honest limits, not in the code:

- discover the public IP with STUN (`stun.l.google.com:19302`);
- ask the router for a mapping: **UPnP IGD first, then NAT-PMP**, over
  `dart:io` and plain HTTP — no plugin, no cloud;
- hold a **NAT keep-alive**: a UDP socket probed on a timer so the router does
  not evict the mapping, and a callback when the endpoint changes;
- always try the LAN path first, then the stored public endpoint;
- say what failed. The failure copy is the part worth copying:

> "Can't reach … remotely right now — you'll need to be on the same network"

and, for the router paths, from `lib/remote/port_mapper.dart`:

```dart
/// Opens (and removes) a public TCP port mapping so a paired device on another
/// network can reach our local receive server. Tries UPnP IGD first (most
/// consumer routers), then NAT-PMP (Apple routers and others).
```

The design's two honest notes, worth keeping with it: a symmetric NAT or a
router with UPnP off **cannot** be reached this way, and there is no relay
fallback — a relay would have to be self-hosted, and that is a separate
decision. `lib/remote/remote_access_service.dart` also held a per-device
status enum (`local`, `remote`, `remoteUdp`, `unreachable`) which is a good
model for what Settings should say per peer.

## Kept: 2. Splitting one batch job across devices

Nexus can route one request to a peer's bigger model, but it cannot split a
list of items across several devices. This attempt did, with a pure function
worth restoring as-is (`lib/tasks/split_plan.dart`):

```dart
double tierWeight(String? tierId) {
  switch (tierId) {
    case 'tiny': return 0.5;
    case 'balanced': return 2.0;
    case 'large': return 3.0;
    case 'compact':
    default: return 1.0;
  }
}
```

`splitItemIndices(itemCount, weights)` then uses the **largest-remainder
method**: exact share per worker, floor each, and give the leftover items to
the workers with the largest fractional part, ties broken by worker order, so
every item goes to exactly one worker. Its protocol rule is also worth keeping:
only the text of each item travels, never a file path, "so a peer can't ask
another device to read arbitrary files off its disk."

## Kept: 3. Memory retention policy with tombstones

Nexus prunes spent reminders after 7 days but has no policy for the memory
it keeps. This attempt wrote one down (`lib/sync/knowledge_store.dart`, and
the README section "Knowledge-log retention policy (v1)"):

- facts and preferences: keep every event newer than **90 days**, plus the
  **most recent 200** of that type, whichever keeps more;
- an unfired reminder is **never** pruned; a fired one is kept **30 days**
  plus the most recent 20;
- the **latest event per preference key** is always kept, because it defines
  current behaviour;
- every pruned id goes into a bounded **tombstone set kept 180 days** (longer
  than any window), and a merge ignores tombstoned ids — so a peer that has
  not pruned yet cannot resurrect a pruned reminder and re-schedule it.

That last rule is the one that stops a boring retention feature from becoming
a bug. Pruning is local only: it never changes what a peer stores, and never
changes when a pending reminder fires.

## Kept: 4. A dev-task protocol for a paired PC

Nexus has the loopback Bridge and the mesh relay, but no "send this prompt to
my PC and bring back the build" path. The wire shape here is small and clear:

- POST an AES-GCM box (`nonce || ciphertext || tag`) of `{"prompt": …}` to
  `/devtask` on the peer, authenticated by the pairing-derived token in
  `x-nexus-key`, reusing the file-transfer key;
- **errors are plain JSON, not encrypted**, so a peer that refuses (toggle
  off, already busy) still gets a readable reason;
- the success body is encrypted and carries `report` plus the artifact's
  name, and the artifact itself comes back on the **existing** encrypted
  `/receive` path instead of inventing a second one;
- one task at a time, a kill after 30 minutes, and the prompt is fed to a
  **user-configured command**, never executed directly.

The note on why the command is configurable is a good record of a real
limitation: Freebuff's CLI has no non-interactive mode (`--continue`, `--cwd`
and `login` only; stdin is ignored and there is no `-p`/`--headless`), so the
bridge runs whatever command the user sets, and `{promptFile}` is preferred
over `{prompt}` to avoid shell quoting.

## Kept: 5. `vaultsync`, the conflict-file convention

`nexus-app/vaultsync/` was a separate ~570-line Node tool: git-based sync for
an Obsidian vault, auto-commit after 30 quiet seconds, `git pull --rebase`
every 5 minutes, and it **never overwrites a note**. On conflict it keeps the
local file and writes the incoming one beside it:

```
original-note.md                       ← your version (safe, unchanged)
original-note.conflict-2026-08-22.md   ← their version (from the other machine)
```

`.conflict-*` is gitignored so conflicts do not ping-pong between machines,
and each one is appended to `~/.vaultsync/conflict.log`. The `.gitignore` it
installed excluded device-local state only: `.obsidian/workspace*`,
`.obsidian/cache*`, `.obsidian/plugins/`, `.obsidian/themes/`, `.trash/`.
The code was not carried over — if vault sync comes back, this convention is
the thing to rebuild around.

## Kept: 6. Two small ideas

**Math notes, with its privacy rules.** An accessibility service read the
text in the focused field, matched a strict arithmetic grammar, and showed the
result in a floating overlay over the other app. The evaluator is not needed
(results already exist in `answers.dart`), but the rules are:

- the grammar is enforced by a character allowlist, and anything that does not
  match is "immediately discarded — no parsing, no evaluation, no side
  effects";
- password and secure fields are **never** processed, and financial apps are
  refused on both the Kotlin and the Dart side;
- the toggle is off by default, and "Display over other apps" must be granted
  by the user — the app cannot grant it itself.

**A password vault.** `lib/vault/` stored entries only in hardware-backed
Keystore storage (`flutter_secure_storage`, its own `vault` namespace so it
could not corrupt `SharedPreferences`), behind a biometric/PIN gate, with no
sync. Its stated invariants are worth keeping if Nexus ever holds passwords:
never log a password, never store outside secure storage, clear the in-memory
cache on lock.
