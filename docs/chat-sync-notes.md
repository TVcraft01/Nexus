# Chat sync notes

## What other chat apps do

- **WhatsApp** — your own messages follow your account to other devices. A newly linked device gets recent history; deleting a chat removes it on your other online devices. Locked chats are deliberately left out of linked-device history, and disappearing messages are per-chat controls inside the conversation, not a separate settings maze.
- **Signal** — ordinary chats are synced to linked devices and you can choose whether recent history is copied when linking. Safety-number and disappearing-message controls live inside the chat they affect.
- **Telegram** — cloud chats follow you everywhere, but *Secret Chats* are device-specific and never touch the cloud. The per-chat setting is explicit and visible in the conversation header.
- **iMessage** — conversations follow your Apple account across devices; per-conversation controls (pin, hide alerts, delete) sit on the chat itself, while account-wide sync is one switch in Settings.
- **Element / Matrix** — history visibility is decided by room settings; "local" or unencrypted-only storage is a power-user concept, and the UI keeps the rule close to the room.

Common pattern: **one global switch in Settings, one clear filter on the chat itself, and destructive actions that propagate.** People expect "delete" to mean delete everywhere the chat was synced, and they expect a private chat to look different before they type in it.

## What fits Nexus

Nexus is device-to-device over the existing encrypted mesh, with no account or server. The same shape works with the pieces Nexus already has:

1. **One switch in Settings → Chat sync** (on by default) explains what syncs and what stays local. It sits next to Devices/Permissions, not in a new menu.
2. **The existing Permissions screen gets one more per-device permission, "Sync chats".** Both devices must allow it, matching Nexus's rule that nothing runs or is shared for a peer until the owner grants it. Nothing new is opened on the network — sync rides the existing encrypted mesh and device roster.
3. **Per-chat filter, visible in the chat.** A small pill under the header says `Synced`, `This device only`, `Incognito` or `Sync off`. Tapping it opens a compact "Chat settings" sheet with:
   - **Keep this chat on this device only** — never sent to paired devices; turning it on removes copies already on them.
   - **Incognito chat** — stays local always; available from the drawer as "New incognito chat".
   The drawer marks local/private chats with a small lock or eye-off glyph so the choice remains visible weeks later.
4. **New device gets recent synced chats** once both sides grant the permission, the way WhatsApp/Signal seed a linked device. Snapshot size is capped so a long history trims its oldest lines instead of failing to send.
5. **Delete and pin/rename propagate.** Deletions leave a tombstone so a device that was offline still deletes its copy when it returns. Two offline devices merge by stable line ids and timestamps, so both see the same messages in the same order. A delete wins over a stale offline edit.
6. **Attachments stay where the files are.** Text, answers, answer source labels, titles, pins and deletes sync; local photo/file paths never leave the device that owns them.

## Deliberately not built

- No new network channel, account, or cloud relay.
- No per-device "sync only these categories" matrix or disappearing-message timers (not asked; would add settings soup).
- Photos/files are not transferred by chat sync; that is the existing file-transfer feature.
