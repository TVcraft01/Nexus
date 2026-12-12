package dev.nexus.nexus

import android.content.Intent

/// The phone's own answers to two questions the app used to guess at.
///
/// 1. Which apps can be opened? Before this, "open <app>" only worked for a
///    fixed list in Dart, so most of a real home screen was invisible to it.
///    The list now comes from the package manager's launcher entries.
/// 2. Which apps can play audio? Before this, "play <track>" only knew a
///    fixed list of streaming services, so a third-party player such as
///    Musify was never offered. The list now comes from the audio intents
///    below, so any player that answers one of them counts.
///
/// Everything here is pure data and pure list work: no PackageManager, no
/// Context, so the rules can be tested off-device with plain JUnit. The thin
/// PackageManager calls live in MainActivity.kt.
object InstalledApps {

    // The four action strings, as literals: `Intent.ACTION_MUSIC_PLAYER` is not
    // in every compile SDK any more, and the value is what the platform reads.
    const val ACTION_MUSIC_PLAYER = "android.intent.action.MUSIC_PLAYER"
    const val ACTION_MAIN = "android.intent.action.MAIN"
    const val ACTION_VIEW = "android.intent.action.VIEW"
    const val ACTION_MEDIA_BUTTON = "android.intent.action.MEDIA_BUTTON"

    /// Since Android 14 an app may only play audio from a foreground service
    /// if it declares this. It is the second half of the media-button test:
    /// a player takes media keys *and* plays, while a chat app that forwards
    /// them, or a video tool that never plays, declares nothing.
    const val PERMISSION_MEDIA_PLAYBACK =
        "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK"
    const val CATEGORY_APP_MUSIC = "android.intent.category.APP_MUSIC"

    /// One openable app. [id] is the package name; it is what gets launched.
    data class AppEntry(val id: String, val label: String)

    /// Sort by label, case-insensitively, then by id so the order is stable on
    /// a phone whose two apps share a label. Duplicate ids keep the first
    /// entry (the package manager can return several activities per package),
    /// and [skip] drops one id — the app itself, which never needs to list
    /// itself as something to open.
    fun sortAndDedupe(entries: List<AppEntry>, skip: String? = null): List<AppEntry> {
        val seen = HashSet<String>()
        val kept = ArrayList<AppEntry>(entries.size)
        for (entry in entries) {
            if (entry.id.isEmpty()) continue
            if (skip != null && entry.id == skip) continue
            if (!seen.add(entry.id)) continue
            kept.add(entry)
        }
        return kept.sortedWith(
            compareBy({ it.label.lowercase() }, { it.id }),
        )
    }

    /// One way to ask Android "who can play audio?".
    ///
    /// [action] is the intent action, [category] an optional category, and
    /// [mimeType] the type for an ACTION_VIEW probe. A player counts when it
    /// answers any one of them, which is how an app with no entry in any list
    /// in this repo — Musify, for instance — still shows up.
    data class AudioProbe(
        val action: String,
        val category: String? = null,
        val mimeType: String? = null,
        /// True when the probe is answered by a broadcast receiver rather than
        /// an activity, so the caller queries receivers.
        val receiver: Boolean = false,
    )

    /// The four probes, in the order the channel asks them.
    ///
    /// * `ACTION_MUSIC_PLAYER` — the old, blunt "music player" intent.
    /// * `ACTION_MAIN` + `CATEGORY_APP_MUSIC` — the launcher's own music-app
    ///   bucket, which is what a modern player registers.
    /// * `ACTION_VIEW` with `audio/*` — anything that opens an audio file.
    /// * `ACTION_MEDIA_BUTTON` as a receiver — the last resort, and the one
    ///   that catches a player which registers no music intent at all. Musify
    ///   10.6.0 on the real phone answers none of the first three and this one,
    ///   because it takes the headset's play/pause button like every player
    ///   does. Apps that only forward media keys (a chat app, a video tool)
    ///   are then dropped by [declaresMediaPlayback].
    fun audioProbes(): List<AudioProbe> = listOf(
        AudioProbe(ACTION_MUSIC_PLAYER),
        AudioProbe(ACTION_MAIN, CATEGORY_APP_MUSIC),
        AudioProbe(ACTION_VIEW, mimeType = "audio/*"),
        AudioProbe(ACTION_MEDIA_BUTTON, receiver = true),
    )

    /// Whether a package that only answered the media-button probe really
    /// plays audio: it must request the media-playback foreground permission.
    /// [requested] is `PackageInfo.requestedPermissions`, which can be null.
    fun declaresMediaPlayback(requested: Array<String>?): Boolean =
        requested?.contains(PERMISSION_MEDIA_PLAYBACK) == true

    /// The intent a probe stands for. Called from MainActivity only.
    fun intentFor(probe: AudioProbe): Intent {
        val intent = Intent(probe.action)
        if (probe.category != null) intent.addCategory(probe.category)
        if (probe.mimeType != null) intent.setType(probe.mimeType)
        return intent
    }
}
