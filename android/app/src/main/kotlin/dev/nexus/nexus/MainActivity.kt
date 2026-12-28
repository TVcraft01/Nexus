package dev.nexus.nexus

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.AlarmManager
import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.ContentUris
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.MediaPlayer
import android.media.session.MediaSessionManager
import android.media.projection.MediaProjectionManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.provider.CalendarContract
import android.provider.ContactsContract
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.telephony.TelephonyManager
import android.util.Log
import android.view.KeyEvent
import android.webkit.MimeTypeMap
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale
import kotlin.math.sin

class MainActivity : FlutterActivity() {
    companion object {
        // The live activity, if any — held so the wake-word notification's
        // "Stop listening" button can silence an utterance even though the
        // receiver only gets an application context. Set on engine attach,
        // cleared in onDestroy, never leaked past the activity's life.
        @Volatile private var live: MainActivity? = null

        /// One tap, total silence: ends the utterance in flight (its pending
        /// `listen` answers nothing-heard) as well as the wake loop, which
        /// the receiver already stopped. No-op when Nexus is not on screen.
        fun silenceFromNotification() {
            live?.silenceVoice()
        }
    }

    private val CHANNEL = "dev.nexus.nexus/installer"
    private val TAG = "NexusInstaller"
    private val TAG_SCREEN = "NexusScreen"
    private val REQUEST_INSTALL_PERMISSION = 42601

    // The APK we were about to install when the unknown-sources permission
    // was missing. The install resumes as soon as the user grants it and
    // returns from the system settings screen.
    private var pendingInstallPath: String? = null

    private val STORAGE_CHANNEL = "dev.nexus.nexus/storage"
    private val UPDATE_CHANNEL = "dev.nexus.nexus/update"
    private val SCREEN_CHANNEL = "dev.nexus.nexus/screen"
    private val PHONE_CHANNEL = "dev.nexus.nexus/phone"
    private val DEVICE_CHANNEL = "dev.nexus.nexus/device"

    // Torch state is owned by the platform, not assumed by this app. One
    // flash-capable camera id is remembered and reused for on and off, and the
    // TorchCallback keeps the real state in step with Quick Settings, another
    // app, and the camera becoming unavailable.
    private val torchLock = Object()
    private val torchStates = mutableMapOf<String, Boolean>()
    private val torchUnavailable = mutableSetOf<String>()
    private var torchCameraId: String? = null
    private var torchCallback: CameraManager.TorchCallback? = null

    /// A permission-free hardware/service check used when mesh capabilities
    /// are announced. Each check fails closed independently.
    private fun probeCapabilities(): List<String> {
        val capabilities = mutableListOf<String>()
        val packageManager = packageManager
        try {
            if (packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
                capabilities.add("camera")
            }
        } catch (_: Exception) { }
        try {
            if (packageManager.hasSystemFeature(PackageManager.FEATURE_MICROPHONE)) {
                capabilities.add("mic")
            }
        } catch (_: Exception) { }
        try {
            if (filesDir.isDirectory && filesDir.canRead() && filesDir.canWrite()) {
                capabilities.add("filesystem")
            }
        } catch (_: Exception) { }
        try {
            if (resources.displayMetrics.widthPixels > 0 &&
                resources.displayMetrics.heightPixels > 0) {
                capabilities.add("display")
            }
        } catch (_: Exception) { }
        try {
            if (getSystemService(Context.BATTERY_SERVICE) is BatteryManager) {
                capabilities.add("battery")
            }
        } catch (_: Exception) { }
        try {
            val cameraManager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
            if (cameraManager.cameraIdList.any { id ->
                    cameraManager.getCameraCharacteristics(id)
                        .get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
                }) {
                capabilities.add("torch")
            }
        } catch (_: Exception) { }
        try {
            if (packageManager.resolveContentProvider(ContactsContract.AUTHORITY, 0) != null) {
                capabilities.add("contacts")
            }
        } catch (_: Exception) { }
        try {
            if (packageManager.hasSystemFeature(PackageManager.FEATURE_USB_HOST)) {
                capabilities.add("serial-usb")
            }
        } catch (_: Exception) { }
        try {
            if (SpeechRecognizer.isRecognitionAvailable(this)) {
                capabilities.add("speech-in")
            }
        } catch (_: Exception) { }
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).isNotEmpty()) {
                capabilities.add("speech-out")
            }
        } catch (_: Exception) { }
        try {
            val ttsService = Intent(TextToSpeech.Engine.INTENT_ACTION_TTS_SERVICE)
            if (packageManager.queryIntentServices(ttsService, 0).isNotEmpty()) {
                capabilities.add("tts")
            }
        } catch (_: Exception) { }
        return capabilities
    }
    private val PROVISION_CHANNEL = "dev.nexus.nexus/provisioning"
    private val NETWORK_CHANNEL = "dev.nexus.nexus/network"
    private val NETWORK_EVENTS_CHANNEL = "dev.nexus.nexus/network_events"
    private val APP_EVENTS_CHANNEL = "dev.nexus.nexus/apps_events"

    // The launcher app list behind sound-alike command matching. Cached on the
    // Dart side; the receiver pushes a fresh list when a package is added,
    // removed, changed or replaced.
    private var appsEventSink: EventChannel.EventSink? = null
    private var appsReceiver: BroadcastReceiver? = null

    // The launcher icon is a manifest component, not an image, so switching it
    // means enabling one activity alias and disabling the other. Dart owns the
    // choice and persists it; this channel only performs the switch.
    private val ICON_CHANNEL = "dev.nexus.nexus/app_icon"

    // Tag for the reconnect-observability lines below. Deliberately the same
    // name the Dart side prefixes its supervisor lines with (see
    // lib/mesh/connection_supervisor.dart, `supervisorLogTag`), so one command
    // reads the whole story on one clock:
    //
    //     adb logcat -v epoch | grep NexusSupervisor
    //
    // Before this, nothing on the device recorded when a network transition
    // happened, so whether the connectivity fast path fired could only be
    // inferred from dial timing — see
    // docs/evidence/step7_device_reconnect_20261007.md.
    private val SUPERVISOR_TAG = "NexusSupervisor"

    // The ConnectivityManager callback forwarding network transitions to
    // Dart, held so "cancel" can let it go.
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    // Android's Wi-Fi firmware filters multicast and broadcast frames before
    // they ever reach the app, so Nexus can only *hear* a nearby device while
    // it holds a WifiManager.MulticastLock (CHANGE_WIFI_MULTICAST_STATE in
    // the manifest is the permission to take it). That lock now lives in the
    // mesh's foreground service (NexusSyncService), not the activity: held
    // here it died in onDestroy, so backgrounded discovery went deaf the
    // moment the user left the app. NETWORK_CHANNEL below only starts and
    // stops that service.

    // One screenshot: the system's own MediaProjection dialog first, then the
    // capture service (Android 14 requires the foreground service to exist
    // before a projection may be opened). The MethodChannel result is held
    // across both, so Dart gets the path — or the reason there isn't one.
    private val REQUEST_SCREEN_CAPTURE = 42606
    private var pendingScreenResult: MethodChannel.Result? = null

    // "call mom" from the assistant: resolving a contact needs READ_CONTACTS
    // and placing the call needs CALL_PHONE — both requested at runtime on
    // first use, holding the MethodChannel result across the dialogs so the
    // reply reflects what actually happened.
    private val REQUEST_CALL_PERMISSIONS = 42602
    private var pendingCallName: String? = null
    private var pendingCallResult: MethodChannel.Result? = null
    private var pendingCallRequested: List<String> = emptyList()
    // A fast-path call only ever opens the dialer. It shares the call
    // permission result, but must not be upgraded to ACTION_CALL just because
    // CALL_PHONE happens to be granted.
    private var pendingCallDialerOnly = false

    // "text mom": resolving the recipient needs READ_CONTACTS too, requested
    // on first use with the MethodChannel result held across the dialog.
    private val REQUEST_TEXT_PERMISSIONS = 42603
    private var pendingTextContact: String? = null
    private var pendingTextBody: String? = null
    private var pendingTextResult: MethodChannel.Result? = null

    // "video call mom on whatsapp": same READ_CONTACTS flow as calls/texts.
    private val REQUEST_VIDEO_PERMISSIONS = 42604
    private var pendingVideoContact: String? = null
    private var pendingVideoApp: String? = null
    private var pendingVideoResult: MethodChannel.Result? = null

    // "email mom": resolving the address needs READ_CONTACTS too, requested
    // on first use with the MethodChannel result held across the dialog.
    private val REQUEST_EMAIL_PERMISSIONS = 42605
    private var pendingEmailContact: String? = null
    private var pendingEmailBody: String? = null
    private var pendingEmailSubject: String? = null
    private var pendingEmailResult: MethodChannel.Result? = null

    /// Whether [value] is already a mail address, so the address book (and its
    /// READ_CONTACTS dialog) is not needed to send to it.
    private fun looksLikeEmail(value: String): Boolean =
        Regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$").matches(value.trim())

    /// Whether [value] is already a phone number — three digits or more and
    /// nothing but the punctuation numbers are written with. Like an address,
    /// a number the user said themselves needs no address-book permission.
    private fun looksLikePhone(value: String): Boolean {
        val trimmed = value.trim()
        return trimmed.count { it.isDigit() } >= 3 &&
            Regex("^[+\\d()\\-.\\s]+").matches(trimmed)
    }

    // "what is the weather": a one-time coarse location grant so the
    // forecast can be for where the phone is. The result is held across the
    // dialog; a declined grant answers honestly with null (IP fallback).
    private val REQUEST_LOCATION_PERMISSIONS = 42606
    private var pendingLocationResult: MethodChannel.Result? = null
    private val locationTimeout = Runnable {
        finishLocation(null)
    }

    // Place reminders: arriving must fire while Nexus is closed, so the
    // toggle asks for foreground AND background location together. The
    // result is held across both dialogs; a declined grant answers
    // honestly with {ok: false} and the toggle stays off.
    private val REQUEST_REMINDER_LOCATION_PERMISSIONS = 42609
    private var pendingReminderLocationResult: MethodChannel.Result? = null
    private var pendingReminderLocationBgStage = false

    // Voice input: RECORD_AUDIO is requested at runtime on first use, with
    // the MethodChannel result held across the dialog like the call flow.
    private val SPEECH_CHANNEL = "dev.nexus.nexus/speech"
    private val REQUEST_SPEECH_PERMISSIONS = 42605
    private var pendingSpeechResult: MethodChannel.Result? = null

    // The composer's own ask, made before it ever starts a recognizer. It has
    // to be separate from the speech flow above: `listen` answers "nothing
    // heard" for a refused microphone and for a quiet room alike, so a UI that
    // wants to disable its mic and say why needs an answer the recognizer
    // cannot give. Deliberately its own request code — 42605 is already shared
    // by the email and speech flows, and a third meaning for it would be a
    // trap for whoever reads onRequestPermissionsResult next.
    private val REQUEST_MICROPHONE_PERMISSION = 42612
    private var pendingMicrophoneResult: MethodChannel.Result? = null

    // Wake word: "Nexus" arms the assistant hands-free. RECORD_AUDIO
    // is requested on enable with the MethodChannel result held across the
    // dialog, like the speech flow; a refusal answers false and the toggle
    // stays off. The PCM sink below is the Dart engine's microphone — the
    // loop stops itself if it ever breaks.
    private val WAKE_CHANNEL = "dev.nexus.nexus/wake_word"
    private val WAKE_AUDIO_CHANNEL = "dev.nexus.nexus/wake_word_audio"
    private val WAKE_SERVICE_CHANNEL = "dev.nexus.nexus/wake_background_service"
    private val REQUEST_WAKE_WORD_PERMISSIONS = 42611
    private var pendingWakeResult: MethodChannel.Result? = null

    // "open song name": finding a local audio file reads MediaStore, which
    // asks for READ_MEDIA_AUDIO on Android 13+ (READ_EXTERNAL_STORAGE before).
    // The result is held across the dialog like the contact flows.
    private val REQUEST_AUDIO_PERMISSIONS = 42613
    private var pendingAudioQuery: String? = null
    private var pendingAudioResult: MethodChannel.Result? = null
    private var wakeSink: EventChannel.EventSink? = null

    // Audio route for talking mode: which devices the sound is going to, as
    // plain names. Dart decides what counts as earphones.
    private val EARPHONES_CHANNEL = "dev.nexus.nexus/earphones"
    private val EARPHONES_EVENTS = "dev.nexus.nexus/earphones_events"

    // The recognition session in flight, held so the mic can be ended and
    // finished from Dart. A recognizer that never hears its own end-of-speech
    // would otherwise leave the composer listening with no way out but leaving
    // the screen, and it must also be released when the activity goes away.
    private var activeRecognizer: SpeechRecognizer? = null

    // The speech channel itself, kept because the recognizer now talks back on
    // it: every interim result is forwarded to Dart as `partial`, so the
    // composer can show the sentence while it is still being spoken.
    private var speechChannel: MethodChannel? = null

    // Music ducks smoothly, by a slow stream-volume ramp, while Nexus listens
    // or speaks. It never pauses or stops the player, so the track keeps its
    // position. The focus API is deliberately not used: some players respond
    // to a duck-focus claim by pausing instead. Depth lets listening and
    // speaking overlap; the volume is restored only when both are done.
    private val duckHandler = Handler(Looper.getMainLooper())
    private var duckDepth = 0
    private var duckSavedVolume: Int? = null
    private var duckRamp: Runnable? = null
    private var ttsDucked = false

    /// Lowers the media stream smoothly over about half a second. Idempotent
    /// per layer: every call pairs with one [unduckMusic].
    /// Writes one diagnostic line to logcat and hands it to Dart so it also
    /// lands in the on-phone nexus.log file.
    private fun diag(line: String) {
        Log.i(TAG, line)
        runOnUiThread {
            try {
                diagChannel?.invokeMethod("line", mapOf("line" to line))
            } catch (_: Exception) {
            }
        }
    }

    private fun duckMusic() {
        duckDepth++
        if (duckDepth > 1) return
        try {
            val am = getSystemService(AudioManager::class.java)
            val current = duckSavedVolume ?: am.getStreamVolume(AudioManager.STREAM_MUSIC)
            if (duckSavedVolume == null) duckSavedVolume = current
            val target = (current * 0.2f).toInt().coerceAtLeast(0)
            rampMusicVolume(am, current, target, 500) {
                diag("audio: music ducked $current -> $target")
            }
        } catch (e: Exception) {
            Log.w(TAG, "audio: could not duck music" + " ($e.javaClass.simpleName)")
        }
    }

    /// Restores the saved media volume smoothly over about half a second.
    private fun unduckMusic() {
        if (duckDepth <= 0) return
        duckDepth--
        if (duckDepth > 0) return
        try {
            val am = getSystemService(AudioManager::class.java)
            val saved = duckSavedVolume
            val current = am.getStreamVolume(AudioManager.STREAM_MUSIC)
            if (saved != null) {
                rampMusicVolume(am, current, saved, 500) {
                    diag("audio: music restored $current -> $saved")
                    duckSavedVolume = null
                }
            } else {
                duckSavedVolume = null
            }
        } catch (e: Exception) {
            duckSavedVolume = null
            Log.w(TAG, "audio: could not restore music" + " ($e.javaClass.simpleName)")
        }
    }

    /// Steps the media stream from [from] to [to] across [ms] milliseconds.
    /// The final step is exact, so rounding never leaves the volume off by one.
    private fun rampMusicVolume(
        am: AudioManager,
        from: Int,
        to: Int,
        ms: Long,
        onDone: () -> Unit,
    ) {
        duckRamp?.let { duckHandler.removeCallbacks(it) }
        duckRamp = null
        if (from == to) {
            onDone()
            return
        }
        val steps = 10
        val stepMs = ms / steps
        var step = 0
        val runnable = object : Runnable {
            override fun run() {
                step++
                val value = if (step >= steps) {
                    to
                } else {
                    from + ((to - from) * step) / steps
                }
                try {
                    am.setStreamVolume(AudioManager.STREAM_MUSIC, value, 0)
                } catch (_: Exception) {}
                if (step >= steps) {
                    duckRamp = null
                    onDone()
                } else {
                    duckHandler.postDelayed(this, stepMs)
                }
            }
        }
        duckRamp = runnable
        step = 0
        runnable.run()
    }

    /// Restores the volume at once when the activity goes away, so a closed
    /// app can never leave the phone quiet.
    private fun releaseDuckNow() {
        duckRamp?.let { duckHandler.removeCallbacks(it) }
        duckRamp = null
        val saved = duckSavedVolume
        duckDepth = 0
        ttsDucked = false
        if (saved != null) {
            try {
                val am = getSystemService(AudioManager::class.java)
                am.setStreamVolume(AudioManager.STREAM_MUSIC, saved, 0)
                diag("audio: music restored on exit -> $saved")
            } catch (_: Exception) {}
        }
        duckSavedVolume = null
    }

    private fun beginSpeechDuck() {
        if (ttsDucked) return
        ttsDucked = true
        duckMusic()
    }

    private fun endSpeechDuck() {
        if (!ttsDucked) return
        ttsDucked = false
        unduckMusic()
    }

    // The language the recognizer and the voice use. The Settings dropdown
    // sets both through the same channel; the device's own locale is the
    // starting point, so a phone that has never opened Settings still listens
    // in the language its owner speaks.
    private var speechLocale: String = java.util.Locale.getDefault().toLanguageTag()
    private var ttsLocale: String = java.util.Locale.getDefault().toLanguageTag()

    // Voice output: the system TextToSpeech engine says the assistant's
    // reply aloud. No runtime permission needed.
    private val SPEECH_OUT_CHANNEL = "dev.nexus.nexus/speech_out"

    // Kept so the engine's own completion can be reported back to Dart: live
    // conversation reopens the microphone only after this says the voice has
    // stopped, and a Stop speaking tap has to be honoured on both sides.
    private var speechOutChannel: MethodChannel? = null
    private var diagChannel: MethodChannel? = null

    // On-device tiny model: the phone's everyday brain. Real inference
    // (llama.cpp / MediaPipe LLM) plugs in here; until then both calls
    // answer honestly with null and the distributed brain escalates the
    // question over the mesh to the paired PC's brain.
    private val TINY_BRAIN_CHANNEL = "dev.nexus.nexus/tiny_brain"

    // "what is on my calendar": reading the next events needs READ_CALENDAR,
    // requested on first use with the MethodChannel result held across the
    // dialog, exactly like the contacts flows.
    private val REQUEST_CALENDAR_PERMISSIONS = 42607
    private var pendingCalendarResult: MethodChannel.Result? = null
    private var pendingCalendarWhen: String? = null

    // The mesh's foreground service posts an ongoing notification. Android 13+
    // hides it until POST_NOTIFICATIONS is granted, so the "always connected"
    // notice the service promises is silently missing. This tags that ask;
    // no result is held, because the service runs either way.
    private val REQUEST_NOTIFICATION_PERMISSION = 42608

    // In-app music: "play hotline bling" streams Deezer's 30-second preview
    // right inside Nexus (free API, no key). One player, owned by the
    // assistant; released when the track ends, a new one starts, or the
    // activity is destroyed. previewReady tells buffering apart from paused,
    // so pause during buffering cancels the pending start instead of
    // silently playing a moment later.
    private var previewPlayer: MediaPlayer? = null
    private var previewReady = false

    // Voice output: one system text-to-speech engine for the whole activity,
    // initialized lazily on the first spoken reply. While the engine is
    // being created, the latest utterance is held here and spoken the moment
    // it is ready — a reply in the init window is never silently dropped.
    // Each utterance QUEUE_FLUSHes, so a rapid second reply cuts the first
    // off; the MethodChannel result resolves at queue time, and a
    // missing/broken TTS engine answers false instead of pretending to
    // speak. Releasing in onDestroy stops a pending reply the moment the
    // activity goes away.
    private var tts: TextToSpeech? = null
    private var ttsInitPending = false
    private var pendingTtsText: String? = null
    private var pendingTtsResult: MethodChannel.Result? = null

    // USB attach is accepted only when the device carries one of the four
    // bridge IDs in device_filter.xml and exposes at least one vendor-specific
    // interface (class 0xFF). A composite device with a generic interface alone
    // is refused. Invalid attach intents finish before the app screen opens.
    private fun isAllowedUsbAttach(intent: Intent?): Boolean {
        if (intent?.action != UsbManager.ACTION_USB_DEVICE_ATTACHED) return true
        val device: UsbDevice? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
            }
        } catch (_: Exception) {
            null
        }
        if (device == null) return false
        val interfaceClasses = (0 until device.interfaceCount).map { index ->
            device.getInterface(index).interfaceClass
        }
        return UsbAttachPolicy.isAllowed(
            device.vendorId,
            device.productId,
            interfaceClasses,
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Nothing private in the recent-apps preview or screenshots. Android
        // 16 still showed the live task surface in recents with only
        // setRecentsScreenshotEnabled(false), so use FLAG_SECURE on every
        // version and keep the recents-screenshot opt-out where available.
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setRecentsScreenshotEnabled(false)
        }
        if (!isAllowedUsbAttach(intent)) {
            Log.w(TAG, "usb: ignored attach intent for an unsupported device")
            finish()
            return
        }
        handleWakeIntent()
    }

    /// The background wake service brings Nexus up for an action that needs a
    /// screen. Turn the screen on, but keep the transcript behind the lock
    /// screen: private chat must not appear until TV unlocks. Launch-intent
    /// extras are never trusted here: this activity is exported for USB attach
    /// and the launcher.
    private fun handleWakeIntent() {
        if (WakeScreenHandoff.consume() == null) return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(false)
                setTurnScreenOn(true)
            } else {
                @Suppress("DEPRECATION")
                window.addFlags(
                    android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                        android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                )
            }
            Log.i(TAG, "wake: screen on, app waits for unlock")
        } catch (e: Exception) {
            Log.w(TAG, "wake: could not turn screen on" + " ($e.javaClass.simpleName)")
        }
    }

    override fun onDestroy() {
        unwatchApps()
        // A recognizer in flight dies with the screen: leaving Nexus must not
        // leave the microphone listening in the background.
        releaseRecognizer()
        // The wake loop's engine is Dart: with the activity gone nobody
        // scores, so the loop stops too (the service also stops it in its
        // own onDestroy — whichever comes first, both are idempotent).
        WakeWordAudio.stop(this)
        EarphonesAudio.stop(this)
        if (live === this) live = null
        // The in-app preview must die with the activity — otherwise the
        // audio keeps playing after Nexus is closed, and reopening stacks a
        // second player over the ghost.
        previewPlayer?.release()
        previewPlayer = null
        previewReady = false
        // Release the voice output engine so a pending reply stops the
        // moment the activity goes away.
        if (tts != null) {
            tts?.stop()
            tts?.shutdown()
            tts = null
        }
        releaseDuckNow()
        // Release the ML Kit models. They hold native weights for as long as
        // they are open, and a closed app should not keep them resident.
        vision?.close()
        vision = null
        super.onDestroy()
    }

    private lateinit var usbSerial: UsbSerialBridge

    // The ML Kit recognisers. Late because they are built when the engine
    // attaches, and nullable-checked in onDestroy because that can run first.
    private var vision: VisionBridge? = null

    // Forwards one-time nexus://pair provisioning intents to Dart while the
    // app is already running, so automatic cable pairing completes on warm
    // starts too. Dart validates the payload strictly before pairing.
    private lateinit var provisionChannel: MethodChannel

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        live = this

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "installApk") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        result.success(installApk(path))
                    } else {
                        result.error("NO_PATH", "No APK path provided", null)
                    }
                } else if (call.method == "splitHeadless") {
                    // Debug-only Model split lab runner: Dart checks kDebugMode
                    // and reads these launch extras.
                    result.success(mapOf(
                        "role" to (intent?.getStringExtra("nexus_split_lab_role") ?: ""),
                        "dir" to (intent?.getStringExtra("nexus_split_lab_dir") ?: "")
                    ))
                } else {
                    result.notImplemented()
                }
            }

        // The composer's screen-share button: one frame of this phone, through
        // the platform's own projection dialog. Android 14 refuses to open a
        // projection without a foreground service of type mediaProjection, so
        // the capture itself runs in ScreenCaptureService — this channel only
        // asks for the grant and routes the answer back to Dart.
        // Device model name for the default pairing name (for example
        // "Samsung SM-A256E"). Read-only; falls back to "My phone" in Dart.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.nexus.nexus/device_model"
        ).setMethodCallHandler { call, result ->
            if (call.method == "getDeviceModel") {
                val maker = (Build.MANUFACTURER ?: "").trim()
                val model = (Build.MODEL ?: "").trim()
                val combined = when {
                    model.isEmpty() -> maker
                    maker.isEmpty() -> model
                    model.lowercase().startsWith(maker.lowercase()) -> model
                    else -> maker.replaceFirstChar { it.uppercase() } + " " + model
                }
                result.success(combined)
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SCREEN_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "capture" -> startScreenCapture(result)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "allFilesAccess" -> result.success(hasAllFilesAccess())
                    "openAllFilesAccessSettings" -> {
                        openAllFilesAccessSettings()
                        result.success(true)
                    }
                    "sharedRoot" -> result.success(
                        Environment.getExternalStorageDirectory().absolutePath
                    )
                    else -> result.notImplemented()
                }
            }

        // Self-update from the paired PC: whether this phone is on Wi-Fi now,
        // and how much free space the app's own storage has before downloading
        // a release APK.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isOnWifi" -> result.success(isOnWifiTransport())
                    "freeBytes" -> result.success(freeAppStorageBytes())
                    else -> result.notImplemented()
                }
            }

        // "call mom" from the assistant: resolve the contact and place the
        // call directly (ACTION_CALL), falling back to the prefilled dialer
        // when CALL_PHONE is unavailable.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PHONE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "callContact" -> callContact(
                        call.argument<String>("name") ?: "",
                        call.argument<String>("number"),
                        result,
                    )
                    "videoCall" -> videoCall(
                        call.argument<String>("name") ?: "",
                        call.argument<String>("app"),
                        result,
                    )
                    else -> result.notImplemented()
                }
            }

        // Voice input: one utterance through the system SpeechRecognizer.
        // The recognized words come back as text and run through the same
        // assistant pipeline as typing. Three ways out of a session, and the
        // difference between the last two is the point of hold-to-talk:
        // `finish` asks for the transcript (the finger came up on the button),
        // `stop` cancels it (the finger left, or the screen went away), and
        // the channel itself carries the interim words back to Dart as
        // `partial` while either is still being decided.
        speechChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SPEECH_CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "listen" -> listenSpeech(result)
                    "finish" -> finishSpeech(result)
                    "stop" -> stopSpeech(result)
                    "cue" -> {
                        playCue()
                        result.success(true)
                    }
                    "playClip" -> playClip(call, result)
                    "setLanguage" -> {
                        speechLocale = call.argument<String>("locale")
                            ?.trim()
                            ?.takeIf { it.isNotEmpty() }
                            ?: speechLocale
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // Background wake service: the visible app only syncs the switches and
        // asks for the battery exemption. The headless engine inside
        // WakeWordService owns its own channel (dev.nexus.nexus/wake_runner).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WAKE_SERVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "syncSettings" -> {
                        val wakeWord = call.argument<Boolean>("wakeWord") ?: false
                        val background =
                            call.argument<Boolean>("backgroundListening") ?: true
                        WakeWordPrefs.set(this, wakeWord, background)
                        if (wakeWord && background) {
                            WakeWordService.start(this)
                            result.success(true)
                        } else {
                            WakeWordService.stop(this)
                            result.success(false)
                        }
                    }
                    "isRunning" -> result.success(WakeWordService.running)
                    "stop" -> {
                        WakeWordService.stop(this)
                        result.success(true)
                    }
                    "isIgnoringBatteryOptimizations" ->
                        result.success(isIgnoringBatteryOptimizations())
                    "requestBatteryExemption" ->
                        result.success(requestBatteryExemption())
                    "openBatterySettings" -> {
                        openBatterySettings()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        // Wake word: Dart arms the mic (Settings toggle, assistant startup)
        // and scores the PCM the audio channel streams. `bringToFront`
        // shows the Listening state on detection — best-effort, the mic is
        // armed either way. Everything is released on `stop` or disable.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WAKE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> startWakeLoop(result)
                    "stop" -> {
                        WakeWordAudio.stop(this)
                        result.success(true)
                    }
                    "bringToFront" -> result.success(bringWakeToFront())
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, WAKE_AUDIO_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    wakeSink = events
                }

                override fun onCancel(arguments: Any?) {
                    wakeSink = null
                }
            })

        // Earphones in or out: the audio output route, so the app can switch
        // to talking mode (no wake word) while earphones are connected.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EARPHONES_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "route" -> result.success(EarphonesAudio.route(this))
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EARPHONES_EVENTS)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    EarphonesAudio.start(this@MainActivity) { routes ->
                        events?.success(routes)
                    }
                }

                override fun onCancel(arguments: Any?) {
                    EarphonesAudio.stop(this@MainActivity)
                }
            })

        // Voice output: reads the assistant's reply out loud through the
        // system text-to-speech engine — on-device, offline, no permission.
        // A device whose TTS engine is missing or broken answers false and
        // the assistant just stays on the written card.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.nexus.nexus/diag")
            .also { diagChannel = it }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SPEECH_OUT_CHANNEL)
            .also { speechOutChannel = it }
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "warmUp" -> {
                        warmUpTts()
                        result.success(true)
                    }
                    "setLanguage" -> {
                        ttsLocale = call.argument<String>("locale")
                            ?.trim()
                            ?.takeIf { it.isNotEmpty() }
                            ?: ttsLocale
                        tts?.language = java.util.Locale.forLanguageTag(ttsLocale)
                        result.success(true)
                    }
                    "speak" -> speakText(call.argument<String>("text") ?: "", result)
                    "stop" -> {
                        // Drop a held utterance too: stopping means stopping, not
                        // letting the queued reply start when the engine is ready.
                        pendingTtsText = null
                        pendingTtsResult?.success(true)
                        pendingTtsResult = null
                        tts?.stop()
                        endSpeechDuck()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        // App icon: Light or Dark, which on Android means which launcher alias
        // is enabled (see the two activity-alias entries in
        // AndroidManifest.xml). `setIcon` takes the chosen mode, `currentIcon`
        // answers which alias is actually on, so the settings row shows the
        // truth rather than the stored preference. Auto is decided in Dart.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ICON_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setIcon" -> {
                        val mode = call.argument<String>("mode")?.trim()?.lowercase()
                        if (mode != null && enableLauncherIcon(mode)) {
                            result.success(true)
                        } else {
                            result.error(
                                "ICON_UNKNOWN_MODE",
                                "No launcher alias for icon mode: $mode",
                                null,
                            )
                        }
                    }
                    "currentIcon" -> result.success(currentLauncherIcon())
                    else -> result.notImplemented()
                }
            }

        // The mesh's background life: start/stop NexusSyncService, which keeps
        // the process alive behind a persistent notification and owns the Wi-Fi
        // multicast lock — without it Android silently drops the announcements
        // other Nexus devices broadcast, so the app looks connected and hears
        // nothing. Dart drives this from MeshService.start()/stop().
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startSyncService" -> {
                        NexusSyncService.start(this)
                        // Android 13+ hides the service's ongoing notification
                        // until POST_NOTIFICATIONS is granted; ask so it shows.
                        askToShowSyncNotification()
                        result.success(true)
                    }
                    "stopSyncService" -> {
                        NexusSyncService.stop(this)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        // The network changing underneath the mesh: Wi-Fi coming back after
        // sleep, Wi-Fi handing over to cellular, the radio dropping. Dart's
        // connection supervisor reacts by reconnecting at once instead of
        // waiting out a backoff that was measured against a network which is
        // already back. Push, not poll — "listen" asks once, then every
        // transition is forwarded. No new permission: ACCESS_NETWORK_STATE
        // is already declared for the mesh's own discovery.
        val networkEvents = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            NETWORK_EVENTS_CHANNEL,
        )
        networkEvents.setMethodCallHandler { call, result ->
            when (call.method) {
                "listen" -> {
                    watchNetwork(networkEvents)
                    result.success(true)
                }
                "cancel" -> {
                    unwatchNetwork()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // On-device tiny model: answers everyday questions inside the app,
        // fully offline. Honest null until real inference is integrated —
        // the distributed brain then escalates over the mesh.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TINY_BRAIN_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "modelName" -> result.success(null)
                    "ask" -> result.success(null)
                    else -> result.notImplemented()
                }
            }

        // Small device-local actions: alarms, timers, search, navigation,
        // torch, battery, volume. All fire-and-report — no runtime
        // permissions needed beyond the normal SET_ALARM.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "installedApps") {
                    // Every launchable app on the phone: label + package, from
                    // PackageManager's launcher intent query.
                    result.success(launchableApps())
                } else if (call.method == "sendText") {
                    // Texting resolves the recipient's number first, exactly
                    // like calls — which can ask for READ_CONTACTS, so it is
                    // handled asynchronously rather than fire-and-report.
                    val args = call.arguments as? Map<*, *>
                    sendText(
                        args?.get("contact")?.toString() ?: "",
                        args?.get("number")?.toString(),
                        args?.get("body")?.toString(),
                        result,
                    )
                } else if (call.method == "sendEmail") {
                    // Emailing resolves the recipient's address first, exactly
                    // like texts — same READ_CONTACTS flow. A literal address
                    // skips the address book, so no permission is asked for
                    // something the user already said.
                    val args = call.arguments as? Map<*, *>
                    sendEmail(
                        args?.get("contact")?.toString() ?: "",
                        args?.get("body")?.toString(),
                        args?.get("subject")?.toString(),
                        result,
                    )
                } else if (call.method == "probeCapabilities") {
                    result.success(probeCapabilities())
                } else if (call.method == "location") {
                    requestLocation(result)
                } else if (call.method == "openAppSettings") {
                    // A capability row's "Needs:" line, or a denied
                    // permission's way back: this app's system page, where
                    // the location and microphone toggles live.
                    openAppSettings()
                    result.success(null)
                } else if (call.method == "requestMicrophone") {
                    // The microphone, asked once, before any recognizer runs.
                    requestMicrophone(result)
                } else if (call.method == "calendarRead") {
                    // Reading the next events needs READ_CALENDAR, requested on
                    // first use — the result is held across the dialog.
                    val args = call.arguments as? Map<*, *>
                    requestCalendarEvents(
                        result,
                        args?.get("when")?.toString() ?: "today",
                    )
                } else if (call.method == "callNumber") {
                    // Resolving a name needs READ_CONTACTS, requested on first
                    // use — the result is held across the dialog. A number needs
                    // no permission at all.
                    val args = call.arguments as? Map<*, *>
                    dialNumber(
                        args?.get("number")?.toString()
                            ?: args?.get("contact")?.toString()
                            ?: "",
                        result,
                    )
                } else if (call.method == "openAudioFile") {
                    // Finding a named local audio file reads MediaStore, which
                    // may ask for the audio-read permission first.
                    val args = call.arguments as? Map<*, *>
                    requestAudioFile(
                        args?.get("query")?.toString() ?: "",
                        result,
                    )
                } else if (call.method == "deviceLocked") {
                    result.success(deviceLocked())
                } else if (call.method == "torch") {
                    // Read the real torch state off the main thread: the
                    // callback is delivered on the main looper, so waiting for
                    // it here would deadlock the read it is waiting on.
                    runTorchAction(call.arguments, result)
                } else {
                    result.success(runDeviceAction(call.method, call.arguments))
                }
            }

        // Installed launchable apps: the package-add/remove receiver pushes a
        // fresh list to Dart so the sound-alike matcher's dictionary stays in
        // step without a restart.
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_EVENTS_CHANNEL,
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                if (events == null) return
                watchApps(events)
            }

            override fun onCancel(arguments: Any?) {
                unwatchApps()
            }
        })

        // Cable provisioning: Dart listens on this channel for warm-start
        // nexus://pair intents (cold starts arrive as the launch route).
        provisionChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            PROVISION_CHANNEL,
        )

        // Private clipboard writes: mark the clip sensitive so lock-screen
        // and keyboard previews do not show pairing codes or messages.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.nexus.nexus/clipboard",
        ).setMethodCallHandler { call, result ->
            val manager = try {
                getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            } catch (e: Exception) {
                Log.w(TAG, "clipboard: no clipboard service")
                result.success(false)
                return@setMethodCallHandler
            }
            fun clearClip() {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        manager.clearPrimaryClip()
                    } else {
                        manager.setPrimaryClip(ClipData.newPlainText("", ""))
                    }
                } catch (_: Exception) {}
            }
            try {
                if (call.method == "setSensitiveText") {
                    // Reject a missing, wrong-type or oversized payload: a
                    // null used to become an empty clip and answer true, and
                    // a huge value can fail the binder transaction. Both are
                    // failures, never a plain unmarked fallback. Fail closed:
                    // clear any older clip so a failed copy cannot leave the
                    // previous secret on the clipboard.
                    val raw: Any? = call.argument<Any?>("text")
                    if (raw !is String || raw.length > 200_000) {
                        clearClip()
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    val clip = ClipData.newPlainText("", raw)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        val extras = android.os.PersistableBundle()
                        extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                        clip.description.extras = extras
                    }
                    manager.setPrimaryClip(clip)
                    result.success(true)
                } else if (call.method == "clearClipboard") {
                    // A failed or oversized write may never reach the native
                    // handler; Dart calls this tiny method to clear the old
                    // clipboard without sending a second large payload.
                    clearClip()
                    result.success(true)
                } else {
                    result.notImplemented()
                }
            } catch (e: Exception) {
                clearClip()
                Log.w(TAG, "clipboard: sensitive write failed")
                result.success(false)
            }
        }

        // Reminders: exact alarms plus the notification, for reminders set
        // while the app is open that must ring while it is closed.
        ReminderAlarms(this).registerChannels(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "dev.nexus.nexus/reminders",
            ),
        )

        // Place reminders: the fence behind "remind me at the store" —
        // proximity alerts, the current fix for biasing a lookup, and the
        // permission ask the capability toggle makes.
        LocationReminders(this).registerChannels(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "dev.nexus.nexus/location",
            ),
        )

        // The eyes: ML Kit's text recogniser and image labeler, called here
        // rather than from two Dart packages, because those packages require
        // iOS 15.5 and the iOS side of Nexus now answers the same channel with
        // Apple's Vision framework. See VisionBridge.kt.
        vision = VisionBridge(this).also {
            it.attach(flutterEngine.dartExecutor.binaryMessenger)
        }

        // USB-OTG serial: microcontrollers (ESP32, …) plugged into the phone.
        usbSerial = UsbSerialBridge(this)
        usbSerial.registerChannels(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "dev.nexus.nexus/usb_serial",
            ),
            EventChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "dev.nexus.nexus/usb_serial_events",
            ),
        )
    }

    /// Warm-start cable provisioning: the PC opens Nexus with a one-time
    /// nexus://pair link while the app is already running. singleTop delivers
    /// it here instead of recreating the activity; the raw URI is forwarded
    /// to Dart, which validates it strictly before pairing. Cold starts still
    /// arrive through the launch route (defaultRouteName) and need no code.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (!isAllowedUsbAttach(intent)) {
            Log.w(TAG, "usb: ignored attach intent for an unsupported device")
            return
        }
        setIntent(intent)
        handleWakeIntent()
        // nexus://pair is no longer handled: another app could send an explicit
        // VIEW intent to this exported activity. Pairing starts only from the
        // in-app scanner/QR flow.
    }

    /// Starts forwarding network transitions to Dart. Only transitions are
    /// forwarded — a network that appears or is lost — because that is what
    /// invalidates a reconnect backoff; a capabilities change is not a new
    /// route and would just be chatter on a socket already carrying traffic.
    ///
    /// The callback delivers on a binder thread, so the channel call is posted
    /// to the main looper: a platform channel may only be used from there.
    /// Every launchable app on the phone, as {name, package} maps.
    private fun launchableApps(): List<Map<String, String>> {
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val seen = HashSet<String>()
        val out = mutableListOf<Map<String, String>>()
        try {
            for (ri in packageManager.queryIntentActivities(launcher, 0)) {
                val pkg = ri.activityInfo?.packageName ?: continue
                if (!seen.add(pkg)) continue
                val label = try {
                    ri.loadLabel(packageManager)?.toString()?.trim()
                } catch (_: Exception) {
                    null
                }
                out.add(mapOf(
                    "name" to (label?.takeIf { it.isNotEmpty() } ?: pkg),
                    "package" to pkg,
                ))
            }
        } catch (e: Exception) {
            Log.w(TAG, "installed app query failed: ${e.javaClass.simpleName}")
        }
        return out.sortedBy { it["name"]?.lowercase() ?: "" }
    }

    /// Pushes the app list on package add/remove/change until Dart cancels.
    private fun watchApps(sink: EventChannel.EventSink) {
        appsEventSink = sink
        if (appsReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val list = launchableApps()
                Handler(Looper.getMainLooper()).post {
                    appsEventSink?.success(list)
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_PACKAGE_ADDED)
            addAction(Intent.ACTION_PACKAGE_REMOVED)
            addAction(Intent.ACTION_PACKAGE_CHANGED)
            addAction(Intent.ACTION_PACKAGE_REPLACED)
            addDataScheme("package")
        }
        try {
            registerReceiver(receiver, filter)
            appsReceiver = receiver
        } catch (e: Exception) {
            Log.w(TAG, "app events receiver unavailable: ${e.javaClass.simpleName}")
        }
    }

    private fun unwatchApps() {
        appsEventSink = null
        val receiver = appsReceiver ?: return
        appsReceiver = null
        try {
            unregisterReceiver(receiver)
        } catch (e: Exception) {
            Log.w(TAG, "app events receiver not unregistered: ${e.javaClass.simpleName}")
        }
    }

    private fun watchNetwork(channel: MethodChannel) {
        if (networkCallback != null) return
        val manager = getSystemService(Context.CONNECTIVITY_SERVICE)
            as? ConnectivityManager ?: return
        val main = Handler(Looper.getMainLooper())
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                // The observation the fast-path measurement was missing: the
                // moment the transition was seen, with the network that took
                // over. Logged before the channel call so the line carries the
                // callback's own timing, not the main looper's.
                Log.i(
                    SUPERVISOR_TAG,
                    "networkChanged available $network${activeNetworkDescription(manager)}",
                )
                main.post { channel.invokeMethod("networkChanged", "available") }
            }

            override fun onLost(network: Network) {
                Log.i(
                    SUPERVISOR_TAG,
                    "networkChanged lost $network${activeNetworkDescription(manager)}",
                )
                main.post { channel.invokeMethod("networkChanged", "lost") }
            }
        }
        try {
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (e: Exception) {
            // No callback available (an OEM build without the API, a
            // permission revoked by policy). The mesh keeps running; it just
            // learns about a dead link from the heartbeat's timeout instead.
            Log.w(TAG, "network callback unavailable: ${e.javaClass.simpleName}")
        }
    }

    /// The default network as Android sees it *at the moment of a callback*,
    /// for the log lines above: which network now carries traffic, over which
    /// transports, on which interface.
    ///
    /// It logs each object's own description rather than picking fields out of
    /// it: those descriptions already carry the transports and the interface
    /// name, they need no API-level guard (`LinkProperties.interfaceName` is
    /// API 30 and this app ships to API 24), and a radio transition is not the
    /// place to do real work. Best-effort: a null answer is still useful.
    private fun activeNetworkDescription(manager: ConnectivityManager): String = try {
        val active = manager.activeNetwork
        val caps = active?.let { manager.getNetworkCapabilities(it) }
        val link = active?.let { manager.getLinkProperties(it) }
        " (active=$active caps=$caps link=$link)"
    } catch (e: Exception) {
        " (active=?)"
    }

    /// Stops forwarding network transitions — Dart has stopped listening.
    private fun unwatchNetwork() {
        val callback = networkCallback ?: return
        networkCallback = null
        try {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager)
                ?.unregisterNetworkCallback(callback)
        } catch (e: Exception) {
            Log.w(TAG, "network callback not unregistered: ${e.javaClass.simpleName}")
        }
    }

    /// Whether the app may read the whole shared storage. On Android 11+ that
    /// is the "All files access" toggle (MANAGE_EXTERNAL_STORAGE); on older
    /// versions the READ_EXTERNAL_STORAGE runtime permission suffices.
    private fun hasAllFilesAccess(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    /// Opens the system screen where the user flips the "All files access"
    /// toggle for this app (Android 11+), or the app details page otherwise.
    private fun openAllFilesAccessSettings() {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:$packageName")
            )
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.parse("package:$packageName"))
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
    }

    /// Returns "launched" (installer open), "permission" (routed the user to
    /// the system unknown-sources screen; the install will continue when they
    /// grant it), or "error".
    private fun installApk(path: String): String {
        val source = File(path)
        if (!source.exists()) {
            Log.e(TAG, "APK not found")
            return "error"
        }

        // Android 8+ refuses to install without the "install unknown apps"
        // permission — the session dies instantly with
        // INSTALL_FAILED_VERIFICATION_FAILURE. Open the system settings
        // screen for this app first; the install resumes on return.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
            pendingInstallPath = path
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivityForResult(intent, REQUEST_INSTALL_PERMISSION)
            Log.i(TAG, "unknown-sources permission missing — opening settings")
            return "permission"
        }
        return if (launchInstaller(path)) "launched" else "error"
    }

    /// The foreground sync service runs whether or not notifications are
    /// allowed, but Android 13+ hides its ongoing notification until
    /// POST_NOTIFICATIONS is granted — the one thing the user asked to see.
    /// Ask once when the service starts; a denial simply leaves the notice
    /// hidden and the service running. No-op below Android 13, where the
    /// permission does not exist.
    private fun askToShowSyncNotification() {
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (!needsNotificationPermission(Build.VERSION.SDK_INT, granted)) return
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_NOTIFICATION_PERMISSION,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        val granted = { perm: String ->
            permissions.indexOf(perm).let { it >= 0 && grantResults[it] == PackageManager.PERMISSION_GRANTED }
        }
        if (requestCode == REQUEST_CALL_PERMISSIONS) {
            val name = pendingCallName
            val result = pendingCallResult
            val dialerOnly = pendingCallDialerOnly
            pendingCallName = null
            pendingCallResult = null
            pendingCallDialerOnly = false
            if (result == null) return
            if (!granted(Manifest.permission.READ_CONTACTS)) {
                result.success(mapOf("ok" to false, "placed" to false, "launched" to false, "candidates" to emptyList<String>(),
                    "message" to "Contacts permission was not granted."))
                return
            }
            val (number, matched, ranked) = lookupContacts(name ?: "")
            if (number == null) {
                result.success(noContactResult(name ?: "", ranked, matched).plus("ok" to false))
                return
            }
            if (dialerOnly) {
                val dial = openDialer(name ?: "", number)
                result.success(dial.plus("ok" to (dial["launched"] == true)))
                return
            }
            result.success(
                if (granted(Manifest.permission.CALL_PHONE)) placeCall(name ?: "", number)
                else openDialer(name ?: "", number)
            )
        }
        if (requestCode == REQUEST_TEXT_PERMISSIONS) {
            val name = pendingTextContact
            val body = pendingTextBody
            val result = pendingTextResult
            pendingTextContact = null
            pendingTextBody = null
            pendingTextResult = null
            if (result == null) return
            if (!granted(Manifest.permission.READ_CONTACTS)) {
                result.success(mapOf(
                    "ok" to false,
                    "message" to "Contacts permission was not granted — I can't look up \"${name ?: ""}\".",
                ))
                return
            }
            finishText(name ?: "", body, result)
        }
        if (requestCode == REQUEST_VIDEO_PERMISSIONS) {
            val name = pendingVideoContact
            val app = pendingVideoApp
            val result = pendingVideoResult
            pendingVideoContact = null
            pendingVideoApp = null
            pendingVideoResult = null
            if (result == null) return
            if (!granted(Manifest.permission.READ_CONTACTS)) {
                result.success(mapOf(
                    "ok" to false,
                    "message" to "Contacts permission was not granted — I can't look up \"${name ?: ""}\".",
                ))
                return
            }
            finishVideo(name ?: "", app ?: "", result)
        }
        if (requestCode == REQUEST_EMAIL_PERMISSIONS) {
            val name = pendingEmailContact
            val body = pendingEmailBody
            val subject = pendingEmailSubject
            val result = pendingEmailResult
            pendingEmailContact = null
            pendingEmailBody = null
            pendingEmailSubject = null
            pendingEmailResult = null
            if (result == null) return
            if (!granted(Manifest.permission.READ_CONTACTS)) {
                result.success(mapOf(
                    "ok" to false,
                    "message" to "Contacts permission was not granted — I can't look up \"${name ?: ""}\".",
                ))
                return
            }
            finishEmail(name ?: "", body, subject, result)
        }
        if (requestCode == REQUEST_LOCATION_PERMISSIONS) {
            val result = pendingLocationResult
            if (result == null) return
            if (granted(Manifest.permission.ACCESS_COARSE_LOCATION)) resolveLocation(result)
            else result.success(null) // honest: no location → IP fallback
        }
        if (requestCode == REQUEST_REMINDER_LOCATION_PERMISSIONS) {
            val result = pendingReminderLocationResult
            if (result == null) return
            val fine = Manifest.permission.ACCESS_FINE_LOCATION
            if (!granted(fine) &&
                !granted(Manifest.permission.ACCESS_COARSE_LOCATION)
            ) {
                pendingReminderLocationResult = null
                pendingReminderLocationBgStage = false
                result.success(
                    mapOf(
                        "ok" to false,
                        "permanentlyDenied" to
                            !shouldShowRequestPermissionRationale(fine),
                    ),
                )
                return
            }
            if (!pendingReminderLocationBgStage) {
                // Foreground granted — now the background half, with the
                // same result held across it.
                requestReminderBackground(result)
                return
            }
            pendingReminderLocationResult = null
            pendingReminderLocationBgStage = false
            val bg = Manifest.permission.ACCESS_BACKGROUND_LOCATION
            val bgOk = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                granted(bg)
            result.success(
                mapOf(
                    "ok" to bgOk,
                    "permanentlyDenied" to
                        (!bgOk && !shouldShowRequestPermissionRationale(bg)),
                ),
            )
        }
        if (requestCode == REQUEST_MICROPHONE_PERMISSION) {
            val result = pendingMicrophoneResult
            pendingMicrophoneResult = null
            if (result == null) return
            val mic = Manifest.permission.RECORD_AUDIO
            val ok = granted(mic)
            result.success(
                mapOf(
                    "ok" to ok,
                    "permanentlyDenied" to
                        (!ok && !shouldShowRequestPermissionRationale(mic)),
                ),
            )
        }
        if (requestCode == REQUEST_SPEECH_PERMISSIONS) {
            val result = pendingSpeechResult
            pendingSpeechResult = null
            if (result == null) return
            if (granted(Manifest.permission.RECORD_AUDIO)) startSpeech(result)
            else result.success(null) // honest: nothing was recognized
        }
        if (requestCode == REQUEST_WAKE_WORD_PERMISSIONS) {
            val result = pendingWakeResult
            pendingWakeResult = null
            if (result == null) return
            // A refused mic leaves the toggle off: false, not a hang.
            if (granted(Manifest.permission.RECORD_AUDIO)) beginWakeLoop(result)
            else result.success(false)
        }
        if (requestCode == REQUEST_CALENDAR_PERMISSIONS) {
            val result = pendingCalendarResult
            val whenAsked = pendingCalendarWhen
            pendingCalendarResult = null
            pendingCalendarWhen = null
            if (result == null) return
            if (!granted(Manifest.permission.READ_CALENDAR)) {
                result.success(mapOf(
                    "ok" to false,
                    "message" to "Calendar permission was not granted — I can't read your events.",
                ))
                return
            }
            finishCalendarEvents(result, whenAsked ?: "today")
        }
        if (requestCode == REQUEST_NOTIFICATION_PERMISSION) {
            // The service put its ongoing notice up before this answer, while
            // Android 13+ was still hiding it. Re-post now that it is allowed
            // — and only if the service is actually running, so answering a
            // stale dialog can never start a service the mesh no longer wants.
            if (granted(Manifest.permission.POST_NOTIFICATIONS) &&
                NexusSyncService.running
            ) {
                NexusSyncService.start(this)
            }
        }
        if (requestCode == REQUEST_AUDIO_PERMISSIONS) {
            val query = pendingAudioQuery
            val result = pendingAudioResult
            pendingAudioQuery = null
            pendingAudioResult = null
            if (result == null) return
            val read = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                Manifest.permission.READ_MEDIA_AUDIO
            else Manifest.permission.READ_EXTERNAL_STORAGE
            if (!granted(read) && !hasAllFilesAccess()) {
                result.success(mapOf("ok" to false, "message" to "I didn't get that."))
                return
            }
            result.success(findAndOpenAudio(query ?: ""))
        }
    }

    /// True while the phone is locked or its screen is off. A peer action
    /// that would otherwise auto-run waits for the owner in this state.
    private fun deviceLocked(): Boolean {
        return try {
            val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            val power = getSystemService(PowerManager::class.java)
            (keyguard?.isKeyguardLocked == true) || (power != null && !power.isInteractive)
        } catch (_: Exception) {
            true
        }
    }

    /// Runs a device-local action and returns {ok, message}. Everything is
    /// an intent or a public API — nothing here needs a runtime permission.
    private fun runDeviceAction(method: String, arguments: Any?): Map<String, Any?> {
        val args = arguments as? Map<*, *>
        return try {
            when (method) {
                "setAlarm" -> setAlarm(
                    (args?.get("hour") as Number).toInt(),
                    (args["minute"] as Number).toInt(),
                )
                "setTimer" -> setTimer((args?.get("seconds") as Number).toInt())
                "dismissAlarm" -> dismissAlarm(
                    args?.get("scope")?.toString() ?: "next",
                )
                "dismissTimer" -> dismissTimer()
                "showAlarms" -> showClock(
                    args?.get("what")?.toString() ?: "alarms",
                )
                "webSearch" -> startActionIntent(
                    Intent(Intent.ACTION_WEB_SEARCH).apply {
                        putExtra("query", args?.get("query")?.toString() ?: "")
                    },
                    "searched the web",
                )
                "navigateTo" -> startActionIntentChooser(
                    Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=" +
                        Uri.encode(args?.get("place")?.toString() ?: ""))),
                    "opened directions",
                    "Open with",
                )
                "calendarEvent" -> startActionIntentChooser(
                    Intent(Intent.ACTION_INSERT).apply {
                        data = CalendarContract.Events.CONTENT_URI
                        putExtra(
                            CalendarContract.Events.TITLE,
                            args?.get("title")?.toString() ?: "",
                        )
                    },
                    "opened a new event",
                    "Open with",
                )
                "openChooser" -> startActionIntentChooser(
                    Intent(Intent.ACTION_VIEW, Uri.parse(
                        args?.get("url")?.toString() ?: "")),
                    "opened link",
                    args?.get("title")?.toString() ?: "Open with",
                )
                "openFile" -> openFileOnDevice(
                    args?.get("path")?.toString() ?: "",
                )
                "shareFile" -> shareFileFromDevice(
                    args?.get("path")?.toString() ?: "",
                )
                "battery" -> batteryStatus()
                "alarmsStatus" -> alarmsStatus()
                "volume" -> adjustVolume(
                    args?.get("mode")?.toString() ?: "up",
                    (args?.get("level") as? Number)?.toInt(),
                )
                "openApp" -> openApp(
                    args?.get("query")?.toString() ?: "",
                    args?.get("hint")?.toString(),
                )
                "openMusicFolder" -> openMusicFolder()
                "closeApp" -> closeApp(
                    args?.get("query")?.toString() ?: "",
                    args?.get("hint")?.toString(),
                )
                // sendText is intercepted in the channel handler — it resolves
                // the recipient like calls do, which may request READ_CONTACTS.
                "mediaControl" -> mediaControl(args?.get("mode")?.toString() ?: "play")
                "mediaKey" -> mediaKey(args?.get("mode")?.toString() ?: "play")
                "mediaPreview" -> mediaPreview(
                    args?.get("action")?.toString() ?: "stop",
                    args?.get("url")?.toString(),
                )
                "playMusic" -> playMusic()
                // callNumber is intercepted in the channel handler: a name may
                // need READ_CONTACTS, which holds the result across a dialog.
                // Both radios take `mode` (on/off, as the action vocabulary
                // spells it) and fall back to `state`, which is what the
                // command executor passes for the same two actions.
                "wifi" -> setWifi(
                    args?.get("mode")?.toString()
                        ?: args?.get("state")?.toString()
                        ?: "toggle",
                )
                "bluetooth" -> setBluetooth(
                    args?.get("mode")?.toString()
                        ?: args?.get("state")?.toString()
                        ?: "toggle",
                )
                "brightness" -> setBrightness(
                    args?.get("mode")?.toString() ?: "up",
                    (args?.get("level") as Number?)?.toInt(),
                )
                "phoneSwipe" -> NexusAccessibilityService.perform(
                    this,
                    args?.get("direction")?.toString() ?: "up",
                )
                "lock" -> mapOf(
                    "ok" to false,
                    "message" to "I can't lock the screen from an app — use the power button.",
                )
                else -> mapOf("ok" to false, "message" to "Not available on this device.")
            }
        } catch (e: Exception) {
            Log.e(TAG, "$method failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "That didn't work: ${e.message ?: method}")
        }
    }

    private fun setAlarm(hour: Int, minute: Int): Map<String, Any?> {
        val intent = Intent(android.provider.AlarmClock.ACTION_SET_ALARM).apply {
            putExtra(android.provider.AlarmClock.EXTRA_HOUR, hour)
            putExtra(android.provider.AlarmClock.EXTRA_MINUTES, minute)
            putExtra(android.provider.AlarmClock.EXTRA_SKIP_UI, true)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        return mapOf("ok" to true, "message" to "Alarm set for %02d:%02d.".format(hour, minute))
    }

    /// "stop the alarm" / "cancel all my alarms".
    ///
    /// Android's own dismiss intent, with the extra that says which alarms it
    /// means: `ALARM_SEARCH_MODE_NEXT` is the ringing (or next) alarm, and
    /// `ALARM_SEARCH_MODE_ALL` is every alarm — the difference between "stop
    /// the alarm" and "cancel all my alarms". A device with no clock app that
    /// answers the intent is told so rather than shown a success.
    private fun dismissAlarm(scope: String): Map<String, Any?> {
        val all = scope == "all"
        val intent = Intent(android.provider.AlarmClock.ACTION_DISMISS_ALARM).apply {
            putExtra(
                android.provider.AlarmClock.EXTRA_ALARM_SEARCH_MODE,
                if (all) android.provider.AlarmClock.ALARM_SEARCH_MODE_ALL
                else android.provider.AlarmClock.ALARM_SEARCH_MODE_NEXT,
            )
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (packageManager.queryIntentActivities(intent, 0).isEmpty()) {
            return mapOf(
                "ok" to false,
                "message" to "This phone's clock app doesn't take alarm dismissals from here.",
            )
        }
        return try {
            startActivity(intent)
            mapOf(
                "ok" to true,
                "message" to if (all) "Dismissed every alarm." else "Dismissed the alarm.",
            )
        } catch (e: Exception) {
            Log.e(TAG, "dismissAlarm failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "Could not reach the clock app.")
        }
    }

    /// "cancel the timer".
    ///
    /// Android lets an app dismiss *finished* timers (the intent with no data
    /// URI), but not stop one that is still counting down: the clock app owns
    /// the timer's id and no public API lists it. So this fires the dismiss
    /// (which stops a timer that has just gone off) and says plainly that a
    /// running one has to be tapped in the Clock app. Claiming a cancellation
    /// here would be the one thing this channel must never do.
    private fun dismissTimer(): Map<String, Any?> {
        val intent = Intent(android.provider.AlarmClock.ACTION_DISMISS_TIMER).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (packageManager.queryIntentActivities(intent, 0).isEmpty()) {
            return mapOf(
                "ok" to false,
                "message" to "This phone's clock app doesn't take timer dismissals from here.",
            )
        }
        return try {
            startActivity(intent)
            mapOf(
                "ok" to true,
                "message" to "Dismissed finished timers. A timer that is still running " +
                    "can only be stopped in the Clock app.",
            )
        } catch (e: Exception) {
            Log.e(TAG, "dismissTimer failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "Could not reach the clock app.")
        }
    }

    /// "show my alarms" / "show my timers": the clock app's own pages, not the
    /// app at whatever screen it last showed.
    private fun showClock(what: String): Map<String, Any?> {
        val timers = what == "timers"
        val intent = Intent(
            if (timers) android.provider.AlarmClock.ACTION_SHOW_TIMERS
            else android.provider.AlarmClock.ACTION_SHOW_ALARMS,
        ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
        if (packageManager.queryIntentActivities(intent, 0).isEmpty()) {
            return mapOf(
                "ok" to false,
                "message" to "This phone's clock app doesn't offer that page from here.",
            )
        }
        return try {
            startActivity(intent)
            mapOf(
                "ok" to true,
                "message" to if (timers) "Opened your timers." else "Opened your alarms.",
            )
        } catch (e: Exception) {
            Log.e(TAG, "showClock failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "Could not reach the clock app.")
        }
    }

    private fun setTimer(seconds: Int): Map<String, Any?> {
        val intent = Intent(android.provider.AlarmClock.ACTION_SET_TIMER).apply {
            putExtra(android.provider.AlarmClock.EXTRA_LENGTH, seconds)
            putExtra(android.provider.AlarmClock.EXTRA_SKIP_UI, true)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        val m = seconds / 60
        val s = seconds % 60
        val pretty = if (m > 0) "$m min${if (s > 0) " $s s" else ""}" else "$s s"
        return mapOf("ok" to true, "message" to "Timer running for $pretty.")
    }

    private fun startActionIntent(intent: Intent, done: String): Map<String, Any?> {
        startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return mapOf("ok" to true, "message" to done.replaceFirstChar { it.uppercase() } + ".")
    }

    /// Launches [intent] through the system app chooser, so "navigate to X"
    /// lets the user pick Maps, Waze, … instead of silently defaulting to
    /// one app. Android's resolver offers "Just once" and "Always" — the
    /// "Always" pick is remembered, so the next request goes straight to
    /// the chosen app, just like Siri.
    private fun startActionIntentChooser(
        intent: Intent,
        done: String,
        title: String,
    ): Map<String, Any?> {
        val resolved = intent.resolveActivity(packageManager)
        if (resolved == null) {
            return mapOf(
                "ok" to false,
                "message" to "No app on this device can do that.",
            )
        }
        // An explicit chooser, not the implicit resolver: the implicit one
        // launches straight away when a default is already set, which is the
        // one moment the user cannot change their mind. "Navigate to X" and
        // "open this file" are exactly the requests where which app answers
        // matters, and a picker that always appears is a picker the user can
        // actually use.
        val chooser = Intent.createChooser(intent, title).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(chooser)
        Log.i(TAG, "action chooser opened")
        return mapOf("ok" to true, "message" to done.replaceFirstChar { it.uppercase() } + ".")
    }

    /// "open music file" / "open my music" / "open music folder": the Music
    /// folder if it exists and a file manager can show it, otherwise the
    /// system audio-file picker. Never launches a specific song.
    private fun openMusicFolder(): Map<String, Any?> {
        val music = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC),
            "",
        )
        if (music.isDirectory) {
            try {
                val docUri = DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    "primary:Music",
                )
                val view = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
                    addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_GRANT_READ_URI_PERMISSION,
                    )
                }
                if (view.resolveActivity(packageManager) != null) {
                    startActivity(view)
                    return mapOf("ok" to true, "message" to "Opened your music folder.")
                }
            } catch (e: Exception) {
                Log.w(TAG, "openMusicFolder: folder view failed" + " ($e.javaClass.simpleName)")
            }
        }
        val picker = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/*"
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (packageManager.queryIntentActivities(picker, 0).isEmpty()) {
            return mapOf("ok" to false, "message" to "I couldn't open your music files.")
        }
        return try {
            startActivity(picker)
            mapOf("ok" to true, "message" to "Opened your audio files.")
        } catch (e: Exception) {
            Log.e(TAG, "openMusicFolder: picker failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I couldn't open your music files.")
        }
    }

    /// Asks for the audio-read permission when needed, then matches the name.
    private fun requestAudioFile(query: String, result: MethodChannel.Result) {
        val read = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
            Manifest.permission.READ_MEDIA_AUDIO
        else Manifest.permission.READ_EXTERNAL_STORAGE
        if (hasAllFilesAccess() ||
            ContextCompat.checkSelfPermission(this, read) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(findAndOpenAudio(query))
            return
        }
        pendingAudioQuery = query
        pendingAudioResult = result
        requestPermissions(arrayOf(read), REQUEST_AUDIO_PERMISSIONS)
    }

    /// Finds the best local audio file for [query] and opens it in the default
    /// music player. A miss (or a refused permission) is the same plain line:
    /// "I didn't get that.", never a guessed track.
    private fun findAndOpenAudio(query: String): Map<String, Any?> {
        val q = contactMatchKey(query)
        val notFound = mapOf("ok" to false, "message" to "I didn't get that.")
        if (q.isEmpty()) return notFound
        val uri = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        val projection = arrayOf(
            MediaStore.Audio.Media._ID,
            MediaStore.Audio.Media.DISPLAY_NAME,
            MediaStore.Audio.Media.TITLE,
        )
        var bestId = -1L
        var bestLabel = ""
        var bestScore = 0
        try {
            contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                val idCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
                val nameCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.DISPLAY_NAME)
                val titleCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
                while (cursor.moveToNext()) {
                    val id = cursor.getLong(idCol)
                    val name = cursor.getString(nameCol) ?: ""
                    val title = cursor.getString(titleCol) ?: ""
                    val keys = listOf(
                        contactMatchKey(name),
                        contactMatchKey(name.substringBeforeLast('.', name)),
                        contactMatchKey(title),
                    ).filter { it.isNotEmpty() }
                    var score = 0
                    for (key in keys) {
                        score = maxOf(score, when {
                            key == q -> 4
                            key.startsWith(q) -> 3
                            key.contains(q) -> 2
                            q.length >= 4 && editDistanceAtMostOne(key, q) -> 1
                            else -> 0
                        })
                    }
                    if (score > bestScore) {
                        bestScore = score
                        bestId = id
                        bestLabel = if (title.isNotBlank()) title else name
                    }
                }
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "findAndOpenAudio: permission denied" + " ($e.javaClass.simpleName)")
            return notFound
        } catch (e: Exception) {
            Log.w(TAG, "findAndOpenAudio: query failed" + " ($e.javaClass.simpleName)")
            return notFound
        }
        if (bestId < 0) return notFound
        val contentUri = ContentUris.withAppendedId(uri, bestId)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, "audio/*")
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        }
        return try {
            startActivity(intent)
            mapOf("ok" to true, "message" to "Opening $bestLabel.")
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "findAndOpenAudio: no music player" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I couldn't open a music player.")
        } catch (e: Exception) {
            Log.e(TAG, "findAndOpenAudio: could not open" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I couldn't open that file.")
        }
    }

    /// ACTION_VIEW on a file this device holds, through the FileProvider, so
    /// any viewer can read it without the file being world-readable. The path
    /// must live under a root the provider declares (updater_paths.xml) —
    /// shared storage, the app's own folders, or the updater's cache.
    private fun openFileOnDevice(path: String): Map<String, Any?> {
        val file = File(path)
        if (!file.isFile) {
            return mapOf("ok" to false, "message" to "That file isn't here any more.")
        }
        val uri = localFileUri(file) ?: return mapOf(
            "ok" to false,
            "message" to "Nexus can't hand that file to other apps just now.",
        )
        return startActionIntentChooser(
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mimeTypeOf(file))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            },
            "opened ${file.name}",
            "Open with",
        )
    }

    /// The platform share sheet for a local file: ACTION_SEND with the file
    /// as the stream, readable through the same content:// URI.
    private fun shareFileFromDevice(path: String): Map<String, Any?> {
        val file = File(path)
        if (!file.isFile) {
            return mapOf("ok" to false, "message" to "That file isn't here any more.")
        }
        val uri = localFileUri(file) ?: return mapOf(
            "ok" to false,
            "message" to "Nexus can't hand that file to other apps just now.",
        )
        return startActionIntentChooser(
            Intent(Intent.ACTION_SEND).apply {
                type = mimeTypeOf(file)
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            },
            "shared ${file.name}",
            "Share via",
        )
    }

    /// The content:// URI other apps may read [file] through. Below Android N
    /// a file:// URI needs no provider; from N on, exposing one is refused.
    private fun localFileUri(file: File): Uri? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            FileProvider.getUriForFile(this, "$packageName.updater", file)
        } else {
            Uri.fromFile(file)
        }
    } catch (e: Exception) {
        Log.e(TAG, "localFileUri failed (${e.javaClass.simpleName})")
        null
    }

    /// The MIME type other apps expect for [file], guessed from its extension.
    /// "*/*" when nothing recognizes it — Android then lets the user pick.
    private fun mimeTypeOf(file: File): String =
        MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(file.extension.lowercase()) ?: "*/*"

    /// The flash-capable cameras, with a back-facing one first. The camera id
    /// list order is not guaranteed by Android, and Samsung phones expose more
    /// than one back camera; only a camera with a flash can drive the torch.
    private fun torchCameraIds(cm: CameraManager): List<String> {
        return try {
            cm.cameraIdList.filter { id ->
                cm.getCameraCharacteristics(id)
                    .get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            }.sortedBy { id ->
                val facing = try {
                    cm.getCameraCharacteristics(id)
                        .get(CameraCharacteristics.LENS_FACING)
                } catch (_: Exception) {
                    null
                }
                if (facing == CameraCharacteristics.LENS_FACING_BACK) 0 else 1
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    /// The same camera id is used for on and off whenever it is still present
    /// and has a flash. If it vanished, resolve a replacement once and keep it.
    private fun resolveTorchCameraId(cm: CameraManager): String {
        val ids = try {
            cm.cameraIdList.toList()
        } catch (_: Exception) {
            emptyList()
        }
        val cached = synchronized(torchLock) { torchCameraId }
        if (cached != null && ids.contains(cached)) {
            val hasFlash = try {
                cm.getCameraCharacteristics(cached)
                    .get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            } catch (_: Exception) {
                false
            }
            if (hasFlash) return cached
        }
        val chosen = torchCameraIds(cm).firstOrNull()
            ?: throw IllegalStateException("no flashlight on this phone")
        synchronized(torchLock) { torchCameraId = chosen }
        return chosen
    }

    private fun ensureTorchCallback(cm: CameraManager) {
        if (torchCallback != null) return
        val callback = object : CameraManager.TorchCallback() {
            override fun onTorchModeChanged(cameraId: String, enabled: Boolean) {
                synchronized(torchLock) {
                    torchStates[cameraId] = enabled
                    torchUnavailable.remove(cameraId)
                    // An enabled callback names the camera that is really lit,
                    // even if Quick Settings or another app switched it on.
                    if (enabled) torchCameraId = cameraId
                    torchLock.notifyAll()
                }
            }

            override fun onTorchModeUnavailable(cameraId: String) {
                synchronized(torchLock) {
                    torchStates.remove(cameraId)
                    torchUnavailable.add(cameraId)
                    torchLock.notifyAll()
                }
            }
        }
        torchCallback = callback
        try {
            cm.registerTorchCallback(callback, Handler(Looper.getMainLooper()))
        } catch (e: Exception) {
            torchCallback = null
            Log.w(TAG, "torch callback registration failed: ${e.javaClass.simpleName}")
        }
    }

    /// The platform's last reported torch state, waiting briefly for the
    /// initial TorchCallback snapshot when the command is the first one.
    private fun readTorchState(id: String, waitMs: Long): Boolean? {
        val deadline = System.currentTimeMillis() + waitMs
        synchronized(torchLock) {
            while (!torchStates.containsKey(id) &&
                !torchUnavailable.contains(id)
            ) {
                val left = deadline - System.currentTimeMillis()
                if (left <= 0) break
                try {
                    torchLock.wait(left)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
            return torchStates[id]
        }
    }

    /// Waits for the platform to report [target] and returns the state it
    /// actually reports (not "reached"): the caller compares that state with
    /// what it asked for, so "off" is false and not a failure.
    private fun waitForTorchState(
        id: String,
        target: Boolean,
        waitMs: Long,
    ): Boolean? {
        val deadline = System.currentTimeMillis() + waitMs
        synchronized(torchLock) {
            while (true) {
                val current = torchStates[id]
                if (current == target) return target
                if (target && torchUnavailable.contains(id)) return false
                val left = deadline - System.currentTimeMillis()
                if (left <= 0) return current
                try {
                    torchLock.wait(left)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return current
                }
            }
        }
    }

    private fun isTorchUnavailable(id: String): Boolean =
        synchronized(torchLock) { torchUnavailable.contains(id) }

    private fun runTorchAction(arguments: Any?, result: MethodChannel.Result) {
        val cm = getSystemService(CameraManager::class.java)
        ensureTorchCallback(cm)
        val args = arguments as? Map<*, *>
        val raw = (args?.get("mode") ?: args?.get("state"))
            ?.toString()?.trim()?.lowercase()
        val requested: Boolean? = when (raw) {
            null, "", "toggle", "flip", "switch" -> null
            "off", "false", "0" -> false
            "on", "true", "1" -> true
            else -> {
                result.success(
                    mapOf(
                        "ok" to false,
                        "message" to "I don't know that flashlight setting.",
                    ),
                )
                return
            }
        }
        Thread {
            val reply = try {
                setTorch(cm, requested)
            } catch (e: Exception) {
                Log.e(TAG, "torch failed" + " ($e.javaClass.simpleName)")
                mapOf(
                    "ok" to false,
                    "message" to "That didn't work: ${e.message ?: "torch"}",
                )
            }
            Handler(Looper.getMainLooper()).post { result.success(reply) }
        }.start()
    }

    private fun torchReply(on: Boolean): Map<String, Any?> = mapOf(
        "ok" to true,
        "state" to if (on) "on" else "off",
        "message" to if (on) "Flashlight on." else "Flashlight off.",
    )

    /// Turns the torch on, off, or toggles it from the real platform state.
    /// Off always uses the remembered camera id first, tries the other
    /// flash-capable ids on Samsung multi-camera phones, and handles the
    /// camera being held by another app without claiming a false success.
    private fun setTorch(cm: CameraManager, requested: Boolean?): Map<String, Any?> {
        val preferred = resolveTorchCameraId(cm)
        val current = readTorchState(preferred, 600)
        val target = when {
            requested != null -> requested
            current != null -> !current
            isTorchUnavailable(preferred) -> true
            else -> return mapOf(
                "ok" to false,
                "message" to
                    "I couldn't read the flashlight's current state. " +
                    "Try saying \"flashlight on\" or \"flashlight off\".",
            )
        }

        var activeId = preferred
        var failure: CameraAccessException? = null
        try {
            cm.setTorchMode(activeId, target)
        } catch (e: CameraAccessException) {
            failure = e
            val others = torchCameraIds(cm).filter { it != activeId }
            if (target) {
                // Another app may hold the preferred camera. Try the other
                // flash cameras for on, and remember the one that worked.
                for (other in others) {
                    try {
                        cm.setTorchMode(other, true)
                        activeId = other
                        synchronized(torchLock) { torchCameraId = other }
                        failure = null
                        break
                    } catch (_: Exception) {
                        // Try the remaining flash-capable cameras.
                    }
                }
            } else {
                // The torch may belong to another flash camera id (Samsung
                // exposes several back cameras). Turn all of them off while
                // still preferring the same id used for on.
                var turnedOffOther = false
                for (other in others) {
                    try {
                        cm.setTorchMode(other, false)
                        turnedOffOther = true
                    } catch (_: Exception) {
                        // Keep trying to make sure no torch is left on.
                    }
                }
                if (turnedOffOther) failure = null
            }
        } catch (e: Exception) {
            return mapOf(
                "ok" to false,
                "message" to
                    "Could not change the flashlight: ${e.message ?: "camera unavailable"}.",
            )
        }

        val err = failure
        if (err != null) {
            val actual = readTorchState(activeId, 250)
            if (actual == target) return torchReply(target)
            if (!target && isTorchUnavailable(activeId)) return torchReply(false)
            val busy = err.reason == CameraAccessException.CAMERA_IN_USE ||
                err.reason == CameraAccessException.MAX_CAMERAS_IN_USE
            val action = if (target) "on" else "off"
            val message = if (busy) {
                "Another app is using the camera, so I can't turn the " +
                    "flashlight $action. Close the other app and try again."
            } else {
                "Could not turn the flashlight $action: " +
                    "${err.message ?: "camera unavailable"}."
            }
            return mapOf("ok" to false, "message" to message)
        }

        val confirmed = waitForTorchState(activeId, target, 500)
        if (confirmed != null && confirmed != target) {
            return mapOf(
                "ok" to false,
                "message" to if (target) {
                    "The flashlight did not turn on."
                } else {
                    "The flashlight stayed on — another app may be using the camera."
                },
            )
        }
        return torchReply(confirmed ?: target)
    }

    /// The next alarm the system knows about. Android has no public list of
    /// timers, so timers are answered in Dart with a plain line.
    private fun alarmsStatus(): Map<String, Any?> {
        return try {
            val am = getSystemService(AlarmManager::class.java)
            val next = am.nextAlarmClock
                ?: return mapOf("ok" to true, "message" to "No alarm is set.")
            val cal = Calendar.getInstance().apply { timeInMillis = next.triggerTime }
            val now = Calendar.getInstance()
            val hh = if (cal.get(Calendar.HOUR_OF_DAY) < 10) "0${cal.get(Calendar.HOUR_OF_DAY)}" else "${cal.get(Calendar.HOUR_OF_DAY)}"
            val mm = if (cal.get(Calendar.MINUTE) < 10) "0${cal.get(Calendar.MINUTE)}" else "${cal.get(Calendar.MINUTE)}"
            val tomorrow = (now.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, 1) }
            val day = when {
                cal.get(Calendar.YEAR) == now.get(Calendar.YEAR) &&
                    cal.get(Calendar.DAY_OF_YEAR) == now.get(Calendar.DAY_OF_YEAR) -> "today"
                cal.get(Calendar.YEAR) == tomorrow.get(Calendar.YEAR) &&
                    cal.get(Calendar.DAY_OF_YEAR) == tomorrow.get(Calendar.DAY_OF_YEAR) -> "tomorrow"
                else -> SimpleDateFormat("EEEE", Locale.getDefault()).format(cal.time)
            }
            mapOf(
                "ok" to true,
                "message" to "Your next alarm is at $hh:$mm $day.",
            )
        } catch (e: Exception) {
            Log.w(TAG, "alarmsStatus failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I can't check your alarms right now.")
        }
    }

    private fun batteryStatus(): Map<String, Any?> {
        val bm = getSystemService(BatteryManager::class.java)
        val level = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        val sticky = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        val plugged = sticky?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        val source = when {
            plugged == BatteryManager.BATTERY_PLUGGED_USB -> " (on USB)"
            plugged == BatteryManager.BATTERY_PLUGGED_AC -> " (charging)"
            plugged != 0 -> " (charging)"
            else -> ""
        }
        return mapOf(
            "ok" to true,
            "message" to "Battery at $level%${if (charging) "$source — charging" else ""}.",
            "level" to level,
            "charging" to charging,
        )
    }

    private fun adjustVolume(mode: String, level: Int? = null): Map<String, Any?> {
        val am = getSystemService(AudioManager::class.java)
        when (mode) {
            "mute" -> am.adjustStreamVolume(
                AudioManager.STREAM_MUSIC, AudioManager.ADJUST_MUTE, 0)
            "down" -> am.adjustStreamVolume(
                AudioManager.STREAM_MUSIC, AudioManager.ADJUST_LOWER, 0)
            "set" -> {
                // "volume 50" — scale the 0-100 level onto the stream's real
                // range so it maps to the same loudness on every device.
                val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                val clamped = (level ?: 50).coerceIn(0, 100)
                am.setStreamVolume(
                    AudioManager.STREAM_MUSIC,
                    (clamped * max) / 100,
                    0,
                )
                return mapOf("ok" to true, "message" to "Volume set to $clamped%.")
            }
            else -> am.adjustStreamVolume(
                AudioManager.STREAM_MUSIC, AudioManager.ADJUST_RAISE, 0)
        }
        return mapOf("ok" to true, "message" to "Volume $mode.")
    }

    /// Opens an installed app by name. The Dart side usually knows the exact
    /// package (its alias map), which is tried first; otherwise the display
    /// name of every installed app is fuzzy-matched, so "open deezer" and
    /// "launch the music app" both work. An app process can't run
    /// `/system/bin/am` (Android denies it to non-shell UIDs), so this uses
    /// the real launcher Intent instead.
    private fun openApp(query: String, hint: String?): Map<String, Any?> {
        // 1) Exact package from the alias map, when installed.
        hint?.trim()?.takeIf { it.isNotEmpty() }?.let { pkg ->
            if (tryLaunch(pkg)) return mapOf("ok" to true, "message" to "Opened $query.")
        }
        // The words around an app name are not part of it: "my music app",
        // "the Musify application". Strip them before matching.
        var cleaned = query.trim()
        var previous = ""
        while (cleaned != previous) {
            previous = cleaned
            cleaned = cleaned
                .replace(Regex("^(?:the|my)\\s+", RegexOption.IGNORE_CASE), "")
                .replace(Regex("\\s+(?:app|application)$", RegexOption.IGNORE_CASE), "")
                .trim()
        }
        val q = contactMatchKey(cleaned)
        if (q.isEmpty()) {
            return mapOf("ok" to false, "message" to "What app should I open?")
        }
        // 2) Fuzzy-match display names of every launchable app. A one-letter
        // typo still matches a name of four letters or more ("musify").
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val hits = packageManager
            .queryIntentActivities(launcher, 0)
            .mapNotNull { ri ->
                val label = ri.loadLabel(packageManager)?.toString() ?: return@mapNotNull null
                val labelKey = contactMatchKey(label)
                val pkgKey = contactMatchKey(ri.activityInfo.packageName)
                val score = when {
                    labelKey == q -> 4
                    pkgKey == q -> 3
                    labelKey.startsWith(q) -> 2
                    pkgKey.contains(q) && q.length >= 2 -> 3
                    labelKey.contains(q) && q.length >= 2 -> 1
                    q.length >= 4 && editDistanceAtMostOne(labelKey, q) -> 2
                    else -> return@mapNotNull null
                }
                Triple(ri, label, score)
            }
            .distinctBy { it.first.activityInfo.packageName }
            .sortedByDescending { it.third }
        hits.firstOrNull()?.let { (ri, label, _) ->
            if (tryLaunch(ri.activityInfo.packageName)) {
                return mapOf("ok" to true, "message" to "Opened $label.")
            }
            // Some odd launchers hide the launch intent; open the activity.
            return try {
                val direct = Intent(Intent.ACTION_MAIN)
                    .addCategory(Intent.CATEGORY_LAUNCHER)
                    .setClassName(ri.activityInfo.packageName, ri.activityInfo.name)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
                startActivity(direct)
                mapOf("ok" to true, "message" to "Opened $label.")
            } catch (e: Exception) {
                Log.e(TAG, "direct launch failed" + " ($e.javaClass.simpleName)")
                mapOf("ok" to false, "message" to "Could not open \"$query\".")
            }
        }
        // 3) "open my music app" with no app literally called Music: the
        // user's installed music player is the sensible target.
        if (q == "music" || q == "musify") {
            for (pkg in listOf("com.gokadzev.musify", "com.spotify.music")) {
                if (tryLaunch(pkg)) {
                    val label = try {
                        packageManager.getApplicationLabel(
                            packageManager.getApplicationInfo(pkg, 0),
                        ).toString()
                    } catch (_: Exception) {
                        pkg
                    }
                    return mapOf("ok" to true, "message" to "Opened $label.")
                }
            }
        }
        val suggestions = hits.take(3).joinToString { it.second }
        return mapOf(
            "ok" to false,
            "message" to if (suggestions.isEmpty())
                "I couldn't find an app named \"$query\"."
            else
                "I couldn't find \"$query\" — did you mean $suggestions?",
        )
    }

    /// True when [a] and [b] differ by at most one inserted, deleted or swapped
    /// character. Used only for short app-name typos.
    private fun editDistanceAtMostOne(a: String, b: String): Boolean {
        if (a == b) return true
        if (Math.abs(a.length - b.length) > 1) return false
        var i = 0
        var j = 0
        var edits = 0
        while (i < a.length && j < b.length) {
            if (a[i] == b[j]) {
                i++
                j++
                continue
            }
            edits++
            if (edits > 1) return false
            if (a.length > b.length) {
                i++
            } else if (b.length > a.length) {
                j++
            } else {
                i++
                j++
            }
        }
        if (i < a.length || j < b.length) edits++
        return edits <= 1
    }

    /// Returns true when [pkg] has a launcher entry and the launch succeeded.
    private fun tryLaunch(pkg: String): Boolean {
        val intent = packageManager.getLaunchIntentForPackage(pkg) ?: return false
        return try {
            startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        } catch (e: Exception) {
            Log.e(TAG, "launch failed" + " ($e.javaClass.simpleName)")
            false
        }
    }

    /// Stops a background app by package. Foreground apps can't be killed
    /// from another app without root — Android only allows background ones.
    private fun closeApp(query: String, hint: String?): Map<String, Any?> {
        val pkg = hint?.trim()?.takeIf { it.isNotEmpty() }
        if (pkg == null || packageManager.getLaunchIntentForPackage(pkg) == null) {
            return mapOf("ok" to false, "message" to "I couldn't find \"$query\" to close.")
        }
        getSystemService(ActivityManager::class.java).killBackgroundProcesses(pkg)
        return mapOf("ok" to true, "message" to "Closed $query.")
    }

    /// "text mom": resolves the recipient's number (READ_CONTACTS requested
    /// on first use, result held across the dialog) and opens the SMS
    /// composer prefilled with the number and draft — mirror of the call
    /// path, honest at every step.
    private fun sendText(
        contact: String,
        number: String?,
        body: String?,
        result: MethodChannel.Result,
    ) {
        val name = contact.trim()
        if (name.isEmpty()) {
            result.success(mapOf("ok" to false, "message" to "Who should I text?"))
            return
        }
        // A number the user said outright, or one Nexus was taught earlier,
        // goes straight to the composer: no address book, no permission.
        val known = number?.trim().orEmpty()
        if (known.isEmpty() && looksLikePhone(name)) {
            result.success(
                openSmsComposer(name, e164Number(name, simCountryIso()), body),
            )
            return
        }
        if (known.isNotEmpty()) {
            // Nexus was taught this contact's number — use it directly,
            // skipping the address book (which also works when the name is
            // only in nexus memory, not in the device contacts).
            result.success(
                openSmsComposer(name, e164Number(known, simCountryIso()), body),
            )
            return
        }
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) {
            pendingTextContact = name
            pendingTextBody = body
            pendingTextResult = result
            requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), REQUEST_TEXT_PERMISSIONS)
            return
        }
        finishText(name, body, result)
    }

    /// Resolves [name] and completes [result] with the outcome. When there is
    /// no explicit body and the whole phrase doesn't match a contact, the
    /// trailing words are treated as the message — "text mom love you" or
    /// French "texte papi salut" resolve mom/papi with "love you"/"salut"
    /// as the draft, instead of failing on a contact named "mom love you".
    private fun finishText(name: String, body: String?, result: MethodChannel.Result) {
        var contact = name.trim()
        var msgBody = body
        val (number, matched, ranked) = lookupContacts(contact)
        if (number == null && body == null) {
            val words = contact.split(Regex("\\s+"))
            for (i in words.size - 1 downTo 1) {
                val probe = lookupContacts(words.take(i).joinToString(" "))
                if (probe.first != null) {
                    contact = words.take(i).joinToString(" ")
                    msgBody = words.drop(i).joinToString(" ")
                    openSmsComposer(contact, probe.first!!, msgBody)
                        .also { result.success(it) }
                    return
                }
            }
        }
        result.success(
            when {
                number != null -> openSmsComposer(contact, number, msgBody)
                else -> noContactResult(contact, ranked, matched, verb = "text them")
            }
        )
    }

    /// "what is the weather" without a city: one-time coarse location grant,
    /// then the best fix we can get quickly. The result resolves with a
    /// {lat, lon} map or null — the Dart side falls back to IP detection,
    /// never a dead end.
    private fun requestLocation(result: MethodChannel.Result) {
        if (checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingLocationResult = result
            requestPermissions(
                arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION),
                REQUEST_LOCATION_PERMISSIONS,
            )
            return
        }
        resolveLocation(result)
    }

    /// Best fix within ~6s: the most recent cached fix first (fast, and
    /// usually fresh enough for weather), then a one-shot network fix.
    /// Times out honestly to null rather than blocking the assistant.
    private fun resolveLocation(result: MethodChannel.Result) {
        val lm = getSystemService(LocationManager::class.java)
        try {
            val cached = listOf(
                LocationManager.NETWORK_PROVIDER,
                LocationManager.GPS_PROVIDER,
            ).firstNotNullOfOrNull { provider ->
                try {
                    lm.getLastKnownLocation(provider)
                } catch (e: SecurityException) {
                    null
                }
            }
            if (cached != null) {
                result.success(
                    mapOf("ok" to true, "lat" to cached.latitude, "lon" to cached.longitude),
                )
                return
            }
            // No cache: ask for one quick network fix. A 6s timeout keeps the
            // assistant honest instead of waiting forever indoors.
            pendingLocationResult = result
            Handler(Looper.getMainLooper()).postDelayed(locationTimeout, 6000)
            lm.requestSingleUpdate(
                LocationManager.NETWORK_PROVIDER,
                locationListener,
                Looper.getMainLooper(),
            )
        } catch (e: Exception) {
            Log.e(TAG, "location resolve failed" + " ($e.javaClass.simpleName)")
            result.success(null)
        }
    }

    /// The composer's ask: RECORD_AUDIO, once, before any recognizer starts.
    ///
    /// Answers {ok: true} when the microphone may be used and {ok: false,
    /// permanentlyDenied} when it may not — never a hang, and never a second
    /// dialog: Android shows none after a refusal, so the caller remembers the
    /// answer for the rest of the session instead of asking again.
    fun requestMicrophone(result: MethodChannel.Result) {
        val mic = Manifest.permission.RECORD_AUDIO
        if (ContextCompat.checkSelfPermission(this, mic) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(mapOf("ok" to true))
            return
        }
        pendingMicrophoneResult = result
        requestPermissions(arrayOf(mic), REQUEST_MICROPHONE_PERMISSION)
    }

    /// The location-reminder toggle's ask: foreground first, then the
    /// background half on Android 10+, with one result held across both
    /// dialogs. Resolves {ok} only when Nexus may take a fix with the app
    /// closed; anything less is an honest {ok: false} and the toggle
    /// stays off. Called from the location channel (see LocationReminders).
    fun requestReminderLocation(result: MethodChannel.Result) {
        val fine = Manifest.permission.ACCESS_FINE_LOCATION
        if (checkSelfPermission(fine) != PackageManager.PERMISSION_GRANTED &&
            checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingReminderLocationResult = result
            pendingReminderLocationBgStage = false
            requestPermissions(
                arrayOf(
                    fine,
                    Manifest.permission.ACCESS_COARSE_LOCATION,
                ),
                REQUEST_REMINDER_LOCATION_PERMISSIONS,
            )
            return
        }
        requestReminderBackground(result)
    }

    private fun requestReminderBackground(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val bg = Manifest.permission.ACCESS_BACKGROUND_LOCATION
            if (checkSelfPermission(bg) != PackageManager.PERMISSION_GRANTED) {
                pendingReminderLocationResult = result
                pendingReminderLocationBgStage = true
                requestPermissions(
                    arrayOf(bg),
                    REQUEST_REMINDER_LOCATION_PERMISSIONS,
                )
                return
            }
        }
        result.success(mapOf("ok" to true))
    }

    /// This app's system details page — where the location and microphone
    /// toggles live. The destination of a capability row's "Needs:" line
    /// and of a denied permission's way back.
    fun openAppSettings() {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
            .setData(Uri.parse("package:$packageName"))
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
    }

    private val locationListener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            finishLocation(location)
        }

        @Deprecated("Deprecated in Java")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}

        override fun onProviderEnabled(provider: String) {}
        override fun onProviderDisabled(provider: String) {}
    }

    private fun finishLocation(location: Location?) {
        val result = pendingLocationResult ?: return
        pendingLocationResult = null
        Handler(Looper.getMainLooper()).removeCallbacks(locationTimeout)
        try {
            getSystemService(LocationManager::class.java)
                .removeUpdates(locationListener)
        } catch (e: Exception) {
            // best effort — the listener dies with the activity anyway
        }
        result.success(
            if (location != null)
                mapOf("ok" to true, "lat" to location.latitude, "lon" to location.longitude)
            else null,
        )
    }

    /// "what is on my calendar": reads the next few events. READ_CALENDAR is
    /// requested on first use (held across the dialog like the contacts
    /// flows); a declined grant answers honestly with an error, never a guess.
    private fun requestCalendarEvents(result: MethodChannel.Result, whenAsked: String) {
        if (checkSelfPermission(Manifest.permission.READ_CALENDAR) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingCalendarResult = result
            pendingCalendarWhen = whenAsked
            requestPermissions(
                arrayOf(Manifest.permission.READ_CALENDAR),
                REQUEST_CALENDAR_PERMISSIONS,
            )
            return
        }
        finishCalendarEvents(result, whenAsked)
    }

    /// Queries the user's calendars for the next events from now until the
    /// horizon requested (today / tomorrow / this week), soonest first, at
    /// most 6. The Dart side formats them into the spoken answer.
    private fun finishCalendarEvents(result: MethodChannel.Result, whenAsked: String) {
        try {
            // "today" → end of today, "tomorrow" → end of tomorrow, anything
            // else ("this week") → 7 days out.
            val cal = Calendar.getInstance().apply { timeInMillis = System.currentTimeMillis() }
            val end: Long = when (whenAsked) {
                "tomorrow" -> cal.apply {
                    add(Calendar.DAY_OF_YEAR, 1)
                    set(Calendar.HOUR_OF_DAY, 23)
                    set(Calendar.MINUTE, 59)
                    set(Calendar.SECOND, 59)
                }.timeInMillis
                "week" -> cal.apply { add(Calendar.DAY_OF_YEAR, 7) }.timeInMillis
                else -> cal.apply {
                    set(Calendar.HOUR_OF_DAY, 23)
                    set(Calendar.MINUTE, 59)
                    set(Calendar.SECOND, 59)
                }.timeInMillis
            }
            val start = System.currentTimeMillis()
            // The Instances table materializes every OCCURRENCE of recurring
            // events — the Events table only knows the series' original start,
            // which lies in the past, so "what is on my calendar" would
            // report "Nothing" for any calendar built on repeating meetings.
            val events = mutableListOf<Map<String, Any?>>()
            CalendarContract.Instances.query(
                contentResolver,
                arrayOf(
                    CalendarContract.Instances.TITLE,
                    CalendarContract.Instances.BEGIN,
                    CalendarContract.Instances.EVENT_LOCATION,
                ),
                start,
                end,
            )?.use { cursor ->
                while (cursor.moveToNext() && events.size < 6) {
                    val title = cursor.getString(0) ?: "Untitled"
                    val begin = cursor.getLong(1)
                    val location = cursor.getString(2)
                    // An event already in progress isn't "upcoming" — it
                    // belongs to the past the user didn't ask about.
                    if (begin < start) continue
                    events.add(
                        mapOf(
                            "title" to title,
                            "start" to begin,
                            "location" to (location ?: ""),
                        ),
                    )
                }
                // Instance order is not guaranteed — present soonest first.
                events.sortBy { it["start"] as Long }
            }
            result.success(
                mapOf(
                    "ok" to true,
                    "events" to events,
                    "message" to if (events.isEmpty()) "Nothing on your calendar." else "",
                ),
            )
        } catch (e: Exception) {
            Log.e(TAG, "calendar read failed" + " ($e.javaClass.simpleName)")
            result.success(
                mapOf(
                    "ok" to false,
                    "message" to "I couldn't read your calendar: ${e.message ?: "unknown error"}",
                ),
            )
        }
    }

    /// "email mom": resolves the recipient's address from the address book
    /// (READ_CONTACTS requested on first use, result held across the dialog)
    /// and opens the mail composer with the address and draft — mirror of
    /// the text path, honest at every step.
    private fun sendEmail(
        contact: String,
        body: String?,
        subject: String?,
        result: MethodChannel.Result,
    ) {
        val name = contact.trim()
        if (name.isEmpty()) {
            result.success(mapOf("ok" to false, "message" to "Who should I email?"))
            return
        }
        if (looksLikeEmail(name)) {
            result.success(openMailComposer(name, name, body, subject))
            return
        }
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) {
            pendingEmailContact = name
            pendingEmailBody = body
            pendingEmailSubject = subject
            pendingEmailResult = result
            requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), REQUEST_EMAIL_PERMISSIONS)
            return
        }
        finishEmail(name, body, subject, result)
    }

    /// Resolves [name]'s address and completes [result] with the outcome.
    private fun finishEmail(
        name: String,
        body: String?,
        subject: String?,
        result: MethodChannel.Result,
    ) {
        val (address, matched, ranked) = lookupContactEmail(name)
        result.success(
            when {
                address != null -> openMailComposer(name, address, body, subject)
                else -> noContactResult(name, ranked, matched, verb = "email them")
            }
        )
    }

    /// Opens the mail composer addressed to [address] with [subject] and [body]
    /// drafted.
    ///
    /// The mailto URI carries the subject rather than an intent extra: every
    /// mail app reads the URI, while EXTRA_SUBJECT is honoured by some and
    /// silently dropped by others.
    private fun openMailComposer(
        name: String,
        address: String,
        body: String?,
        subject: String?,
    ): Map<String, Any?> = try {
        // Built as a string, not with buildUpon(): a mailto: URI is *opaque*,
        // and appending to one on an opaque Uri drops the address — measured
        // on the A25, where Gmail opened with an empty To and the draft in the
        // subject line. The query is percent-encoded by hand instead.
        val query = buildList {
            if (!subject.isNullOrBlank()) add("subject=" + Uri.encode(subject))
            if (!body.isNullOrBlank()) add("body=" + Uri.encode(body))
        }.joinToString("&")
        val uri = Uri.parse(
            "mailto:$address" + if (query.isEmpty()) "" else "?$query",
        )
        val intent = Intent(Intent.ACTION_SENDTO, uri).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        mapOf("ok" to true, "message" to "Opened an email to $name — ready to send.")
    } catch (e: Exception) {
        Log.e(TAG, "could not open the mail composer" + " ($e.javaClass.simpleName)")
        mapOf("ok" to false, "message" to "Could not open your mail app.")
    }

    /// Best email address for [name] plus the closest matching display
    /// names. Returns (address-or-null, matched-name-or-null, ranked). Only
    /// an exact or case-insensitive full name match is trusted; looser
    /// matches come back as candidates so the assistant can ask "who did you
    /// mean?" like calls and texts do.
    private fun lookupContactEmail(name: String): Triple<String?, String?, List<String>> {
        return try {
            val uri = ContactsContract.CommonDataKinds.Email.CONTENT_URI
            val projection = arrayOf(
                ContactsContract.CommonDataKinds.Email.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Email.ADDRESS,
            )
            contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                // First non-blank address wins per display name.
                val addressByName = LinkedHashMap<String, String>()
                val allNames = LinkedHashSet<String>()
                while (cursor.moveToNext()) {
                    val displayName = cursor.getString(0) ?: continue
                    allNames.add(displayName)
                    val address = cursor.getString(1)
                    if (!address.isNullOrBlank()) addressByName.putIfAbsent(displayName, address)
                }
                val q = name.trim()
                val lower = contactMatchKey(q)
                if (lower.isEmpty()) return@use Triple(null, null, emptyList())
                val matched = allNames.firstOrNull { contactMatchKey(it) == lower }
                    ?: if (lower.length >= 3) allNames.firstOrNull {
                        Regex("\\b" + Regex.escape(lower)).containsMatchIn(contactMatchKey(it))
                    } else null
                val address = matched?.let { addressByName[it] }
                val ranked = rankedContactMatches(addressByName.keys.toList(), name)
                Triple(address, matched, ranked)
            } ?: Triple(null, null, emptyList())
        } catch (e: Exception) {
            Log.e(TAG, "email lookup failed" + " ($e.javaClass.simpleName)")
            Triple(null, null, emptyList())
        }
    }

    /// Voice input: RECORD_AUDIO is requested on first use, then one
    /// utterance is recognized and its text comes back to the composer.
    private fun listenSpeech(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            pendingSpeechResult = result
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQUEST_SPEECH_PERMISSIONS,
            )
            return
        }
        startSpeech(result)
    }

    /// Wake word: RECORD_AUDIO is requested on enable, then the AudioRecord
    /// loop starts with the service keeping the process alive behind it.
    /// The result is held across the permission dialog; a declined grant
    /// answers false so Dart leaves the toggle off.
    private fun startWakeLoop(result: MethodChannel.Result) {
        if (!WakeWordAudio.hasPermission(this)) {
            pendingWakeResult = result
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQUEST_WAKE_WORD_PERMISSIONS,
            )
            return
        }
        beginWakeLoop(result)
    }

    /// The loop runs behind the mesh's foreground service — no second
    /// service, just process priority while the mic is open. The sink may
    /// be null if Dart never listened; then there is no engine to score,
    /// so starting answers false instead of capturing for nobody.
    private fun beginWakeLoop(result: MethodChannel.Result) {
        // With background listening on, WakeWordService owns the microphone.
        // The visible app only connects to it, so a second AudioRecord must
        // never compete for the same mic.
        if (WakeWordService.running) {
            Log.i(TAG, "wake: background service owns the microphone")
            result.success(false)
            return
        }
        NexusSyncService.start(this)
        val sink = wakeSink
        if (sink == null) {
            Log.w(TAG, "wake: no audio sink, not starting")
            result.success(false)
            return
        }
        result.success(WakeWordAudio.start(this, sink))
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        return try {
            val pm = getSystemService(PowerManager::class.java)
            pm.isIgnoringBatteryOptimizations(packageName)
        } catch (_: Exception) {
            false
        }
    }

    /// One-time Android dialog asking to exempt Nexus from battery optimization
    /// so the microphone foreground service keeps running with the screen off.
    private fun requestBatteryExemption(): Boolean {
        if (isIgnoringBatteryOptimizations()) return true
        return try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                .setData(Uri.parse("package:$packageName"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
            true
        } catch (e: Exception) {
            Log.w(TAG, "wake: battery exemption dialog unavailable" + " ($e.javaClass.simpleName)")
            false
        }
    }

    private fun openBatterySettings() {
        try {
            val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        } catch (e: Exception) {
            Log.w(TAG, "wake: battery settings unavailable" + " ($e.javaClass.simpleName)")
            openAppSettings()
        }
    }

    /// Shows the Listening state on detection. Best-effort: when the app is
    /// already front it is a no-op true; when the system refuses, Dart arms
    /// the mic anyway and the user hears the recognition, not silence.
    private fun bringWakeToFront(): Boolean {
        return try {
            val intent = packageManager
                .getLaunchIntentForPackage(packageName)
                ?.addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                ?: return false
            startActivity(intent)
            true
        } catch (e: Exception) {
            Log.w(TAG, "wake: bringToFront refused" + " ($e.javaClass.simpleName)")
            false
        }
    }

    /// Ends the utterance in flight without answering twice: the pending
    /// `listen` resolves nothing-heard, exactly like the user tapping the
    /// mic to take back its microphone.
    private fun silenceVoice() {
        releaseRecognizer()
        val result = pendingSpeechResult
        pendingSpeechResult = null
        result?.success(null)
    }

    /// Voice output: says [text] through the system text-to-speech engine.
    /// The engine is created once, asynchronously — the first reply may
    /// resolve a few moments late, which is fine (the reply stays on the
    /// card either way). While the engine is still being created, the latest
    /// utterance is held and spoken when it is ready, so a reply in the
    /// init window is never dropped (an older held utterance is superseded
    /// by a newer one, exactly like QUEUE_FLUSH). The result resolves at
    /// queue time, never waiting on an interrupted utterance; a device with
    /// no usable TTS engine answers false honestly.
    private fun speakText(text: String, result: MethodChannel.Result) {
        if (text.isBlank()) {
            result.success(true)
            return
        }
        beginSpeechDuck()
        val engine = tts
        if (engine != null && !ttsInitPending) {
            val queued = engine.speak(
                text,
                TextToSpeech.QUEUE_FLUSH,
                null,
                "nexus-${System.currentTimeMillis()}",
            )
            if (queued == TextToSpeech.ERROR) endSpeechDuck()
            result.success(queued != TextToSpeech.ERROR)
            return
        }
        // Engine missing or still initializing: hold the latest utterance.
        // A newer reply supersedes an older one, matching QUEUE_FLUSH — the
        // superseded result resolves as accepted-then-cut, never a hang.
        pendingTtsText?.let { pendingTtsResult?.success(true) }
        pendingTtsText = text
        pendingTtsResult = result
        if (tts != null) return // init underway — its callback speaks the latest
        ttsInitPending = true
        tts = TextToSpeech(this) { status ->
            val r = pendingTtsResult
            val t = pendingTtsText
            pendingTtsResult = null
            pendingTtsText = null
            ttsInitPending = false
            val e = tts
            if (status == TextToSpeech.SUCCESS && e != null) configureTts(e)
            if (status != TextToSpeech.SUCCESS || e == null || r == null || t == null) {
                endSpeechDuck()
                r?.success(false) // no speech engine — stay on the card
                return@TextToSpeech
            }
            val queued = e.speak(
                t,
                TextToSpeech.QUEUE_FLUSH,
                null,
                "nexus-${System.currentTimeMillis()}",
            )
            if (queued == TextToSpeech.ERROR) {
                endSpeechDuck()
                r.success(false)
            } else {
                r.success(true)
            }
        }
    }

    /// Creates the engine before the first reply needs it, so the first
    /// sentence does not wait on a constructor and a missing voice. Answers
    /// nothing: this is a warm-up, and a device with no engine simply stays on
    /// the card when a reply arrives later.
    private fun warmUpTts() {
        if (tts != null || ttsInitPending) return
        ttsInitPending = true
        tts = TextToSpeech(this) { status ->
            ttsInitPending = false
            val e = tts
            if (status == TextToSpeech.SUCCESS && e != null) {
                configureTts(e)
                Log.i(TAG, "tts: engine warm ($ttsLocale)")
            } else {
                tts = null
                Log.w(TAG, "tts: no engine available")
            }
        }
    }

    /// Gives [engine] the language the Settings dropdown chose and the
    /// completion callback live conversation waits on.
    private fun configureTts(engine: TextToSpeech) {
        engine.language = java.util.Locale.forLanguageTag(ttsLocale)
        // Assistant speech is its own audio usage where the phone has one, so
        // the reply is not mixed into the music stream it just ducked. On
        // older phones the media stream is the one that exists.
        try {
            val attrs = AudioAttributes.Builder()
                .setUsage(
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                        AudioAttributes.USAGE_ASSISTANT
                    else AudioAttributes.USAGE_MEDIA,
                )
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            engine.setAudioAttributes(attrs)
        } catch (e: Exception) {
            Log.w(TAG, "tts: could not set audio attributes" + " ($e.javaClass.simpleName)")
        }
        // `done` is what lets the live page reopen the microphone after the
        // AI has finished speaking. The callbacks arrive on a binder thread,
        // and a MethodChannel is only safe to call from the UI one.
        engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {}

            override fun onDone(utteranceId: String?) {
                runOnUiThread {
                    endSpeechDuck()
                    speechOutChannel?.invokeMethod("done", null)
                }
            }

            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) {
                runOnUiThread {
                    endSpeechDuck()
                    speechOutChannel?.invokeMethod("done", null)
                }
            }
        })
    }

    /// Opens the system dialer with [target] prefilled. A number goes straight
    /// to `tel:`; a name is resolved against the address book first, but the
    /// dial is still ACTION_DIAL, never ACTION_CALL — the user presses the
    /// green button, which is the consent this action promises.
    private fun dialNumber(target: String, result: MethodChannel.Result) {
        val raw = target.trim()
        if (raw.isEmpty()) {
            result.success(mapOf("ok" to false, "message" to "Who should I call?"))
            return
        }
        // A contact name may contain digits ("TVcraft01"); only a string made
        // entirely of dial characters is treated as a number. Otherwise a
        // digit in a name would dial the digit instead of looking the person up.
        val looksLikeNumber =
            raw.any { it.isDigit() } && raw.matches(Regex("^[+0-9()\\-\\s.]+$"))
        if (looksLikeNumber) {
            val number = raw.filter { it.isDigit() || it == '+' }
            if (number.isBlank()) {
                result.success(
                    mapOf("ok" to false, "message" to "That does not look like a phone number."),
                )
                return
            }
            val dial = openDialer(raw, number)
            result.success(dial.plus("ok" to (dial["launched"] == true)))
            return
        }
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            // First use: ask, and keep the Dart side waiting rather than
            // answering "open Settings" for a permission Android will grant
            // right here. The dial is still ACTION_DIAL after the answer.
            pendingCallName = raw
            pendingCallResult = result
            pendingCallRequested = listOf(Manifest.permission.READ_CONTACTS)
            pendingCallDialerOnly = true
            requestPermissions(
                arrayOf(Manifest.permission.READ_CONTACTS),
                REQUEST_CALL_PERMISSIONS,
            )
            return
        }
        val (found, matched, ranked) = lookupContacts(raw)
        if (found == null) {
            result.success(noContactResult(raw, ranked, matched).plus("ok" to false))
            return
        }
        val dial = openDialer(raw, found)
        result.success(dial.plus("ok" to (dial["launched"] == true)))
    }

    /// One utterance, decoded on the phone.
    ///
    /// The on-device recognizer is tried first whenever the ROM reports one:
    /// when its language pack is installed, the words never leave the phone.
    /// A pack that is missing is not a dead end — the engine answers with
    /// ERROR_LANGUAGE_UNAVAILABLE (13) before it ever opens the microphone, and
    /// the same utterance is handed to the system recognizer instead. That
    /// switch happens inside this session: Dart sees one listening call, one
    /// transcript, and no retry to explain.
    ///
    /// Which engine ran is logged, because "it worked in airplane mode" is the
    /// claim, and the log is how that claim is checked.
    /// Plays the short, soft listening cue: a quiet two-note chime about
    /// 180 ms long. Synthesized here so it needs no asset and follows the
    /// phone's own media volume, which is already ducked while listening.
    private fun playCue() {
        WakeCue.play { diag("speech: played listening cue") }
    }

    /// Plays a short 16 kHz mono PCM clip on the media stream. Voice training
    /// records a line, then plays it back while the system recognizer listens,
    /// so the recognizer is the quality gate for the sample.
    private fun playClip(call: MethodCall, result: MethodChannel.Result) {
        val pcm = call.argument<ByteArray>("pcm")
        val sampleRate = call.argument<Int>("sampleRate") ?: 16000
        if (pcm == null || pcm.isEmpty() || sampleRate <= 0 ||
            pcm.size > 32_000_000 || sampleRate > 192_000) {
            result.success(false)
            return
        }
        Thread({
            var track: AudioTrack? = null
            var ok = false
            try {
                val minBuf = AudioTrack.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val builder = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(sampleRate)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(maxOf(minBuf * 2, 8192))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                val t = builder.build()
                track = t
                t.play()
                var offset = 0
                while (offset < pcm.size) {
                    val n = t.write(pcm, offset, minOf(4096, pcm.size - offset))
                    if (n <= 0) break
                    offset += n
                }
                val frames = pcm.size / 2
                val limitMs = frames.toLong() * 1000L / sampleRate + 1000L
                var waited = 0L
                while (t.playbackHeadPosition < frames && waited < limitMs) {
                    Thread.sleep(20)
                    waited += 20
                }
                ok = true
                Log.i(TAG, "speech: played clip (${frames} frames at $sampleRate Hz)")
            } catch (e: Exception) {
                Log.w(TAG, "speech: playClip failed" + " ($e.javaClass.simpleName)")
            } finally {
                runCatching { track?.stop() }
                runCatching { track?.release() }
            }
            Handler(Looper.getMainLooper()).post { result.success(ok) }
        }, "nexus-play-clip").start()
    }

    private fun startSpeech(result: MethodChannel.Result) {
        // One session at a time: a second tap while the first is still
        // listening must not leave two recognizers holding the microphone.
        releaseRecognizer()
        val onDeviceAvailable =
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                SpeechRecognizer.isOnDeviceRecognitionAvailable(this)
        if (onDeviceAvailable && startSpeechAttempt(result, onDevice = true)) {
            return
        }
        if (!startSpeechAttempt(result, onDevice = false)) {
            Log.w(TAG, "speech: no recognizer available")
            result.success(null)
        }
    }

    /// Starts one recognizer and its listener. Returns whether listening
    /// actually began; on false the caller still owns [result] and may try the
    /// other engine (or answer null). The two engines report the same
    /// callbacks, so the only difference is creation and the offline hint.
    private fun startSpeechAttempt(
        result: MethodChannel.Result,
        onDevice: Boolean,
        initialPeakDb: Float = -1f,
    ): Boolean {
        val recognizer = try {
            if (onDevice) {
                SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
            } else {
                SpeechRecognizer.createSpeechRecognizer(this)
            }
        } catch (e: Exception) {
            Log.w(
                TAG,
                "speech: could not create the ${if (onDevice) "on-device" else "system"} recognizer" +
                    " (${e.javaClass.simpleName})",
            )
            return false
        }
        activeRecognizer = recognizer
        Log.i(
            TAG,
            if (onDevice) "speech: listening on-device (no network)"
            else "speech: listening via the system recognizer",
        )
        // The loudest the microphone got during the utterance, logged with
        // the outcome: a device run that hears nothing can then tell a quiet
        // room from a microphone that never opened — from the result alone
        // the two are the same null. It survives the on-device fallback, so a
        // transcript heard by the system engine still reports the level the
        // whole utterance reached.
        var peakDb = initialPeakDb
        recognizer.setRecognitionListener(object : RecognitionListener {
            override fun onResults(results: Bundle?) {
                val text = results
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                Log.i(TAG, "speech: heard ${(text ?: "").length} chars (peak ${peakDb}dB)")
                if (!releaseRecognizerIf(recognizer)) return
                result.success(text)
            }

            override fun onError(error: Int) {
                Log.i(TAG, "speech: nothing recognized (error $error, peak ${peakDb}dB)")
                // The on-device engine reports a missing language pack as
                // ERROR_LANGUAGE_NOT_SUPPORTED (12) or
                // ERROR_LANGUAGE_UNAVAILABLE (13), before any audio is read.
                // The user asked to talk, not to download a model: drop this
                // engine and start the system one in the same session. Nothing
                // is sent back to Dart in between, so the composer keeps its
                // open microphone and the switch is invisible.
                if (onDevice && (error == 12 || error == 13)) {
                    if (!releaseRecognizerIf(recognizer)) return
                    Log.i(
                        TAG,
                        "speech: on-device language unavailable (error $error) — falling back to the system recognizer",
                    )
                    if (!startSpeechAttempt(
                            result,
                            onDevice = false,
                            initialPeakDb = peakDb,
                        )
                    ) {
                        result.success(null)
                    }
                    return
                }
                if (!releaseRecognizerIf(recognizer)) return
                result.success(null) // nothing heard / mic unavailable
            }

            override fun onBeginningOfSpeech() {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onEvent(eventType: Int, params: Bundle?) {}

            override fun onPartialResults(partialResults: Bundle?) {
                // The live transcript: forwarded to Dart so a held button can
                // show the sentence forming, and logged, so a device run can
                // see the engine was hearing words before it was told to stop.
                // The recognition wrapper reports these cumulatively — "hello",
                // then "hello world" — so the receiving side replaces rather
                // than appends.
                val partial = partialResults
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                if (partial.isNullOrBlank()) return
                Log.i(TAG, "speech: partial ${partial.length} chars")
                // Only the session that still owns the microphone may speak for
                // it: a callback arriving after a stop belongs to nobody.
                if (activeRecognizer !== recognizer) return
                speechChannel?.invokeMethod("partial", mapOf("text" to partial))
            }

            override fun onReadyForSpeech(params: Bundle?) {}

            override fun onRmsChanged(rmsdB: Float) {
                if (rmsdB > peakDb) peakDb = rmsdB
                // Every reading, with the clock beside it, on the same stream the
                // session log uses: `adb logcat | grep rms_val` is how the meter
                // is calibrated against real speech, and the timestamps are what
                // say whether the platform is even delivering readings fast
                // enough for a meter to look live. Logged before the ownership
                // check because a stalled meter is a *cadence* question, and a
                // reading from a dead recognizer is still evidence about the
                // recognizer.
                Log.i(
                    TAG,
                    "rms_val: $rmsdB t=${android.os.SystemClock.elapsedRealtime()}",
                )
                // And out to Dart, so the composer's meter can follow the actual
                // voice instead of decorating the screen. The same ownership rule
                // as an interim word: a reading from a recognizer that no longer
                // holds the microphone belongs to nobody, and the last thing a
                // dead session should do is move the next session's bars.
                if (activeRecognizer !== recognizer) return
                speechChannel?.invokeMethod(
                    "rms",
                    mapOf("level" to rmsdB.toDouble()),
                )
            }
        })
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
            )
            // The live transcript is not rendered, but the engine reports it:
            // seeing words arrive before the result is what tells a device run
            // that the recognizer was listening to speech at all.
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            // Be patient: wait about 1.5 s of quiet after speech before the
            // recognizer decides the sentence is over, so a breath mid-sentence
            // does not cut the user off. Dart still caps the whole phrase.
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 1500L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 1300L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 4000L)
            // The on-device engine never leaves the phone whatever this says.
            // The system fallback, by contrast, is allowed to use its default
            // route (which may be the network) — that is the point of having a
            // fallback at all when the offline pack is missing.
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, onDevice)
            // The words this assistant is about. Android's recognizer uses
            // these as a vocabulary bias, which is what makes "Nexus" and
            // "TVCraft" arrive as names rather than as the nearest dictionary
            // word.
            putExtra(
                RecognizerIntent.EXTRA_BIASING_STRINGS,
                arrayListOf("Nexus", "TVCraft", "Qwen", "Llama", "Musify"),
            )
            if (speechLocale.isNotBlank()) {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, speechLocale)
            }
        }
        return try {
            recognizer.startListening(intent)
            // Only once the microphone is really open: a recognizer that would
            // not start has no business quietening the user's music.
            duckMusic()
            true
        } catch (e: Exception) {
            // A recognizer that exists but will not start (busy service, no
            // activity to bind) is the same dead end as a missing one: release
            // it and let the caller try the system engine or answer null.
            Log.e(TAG, "speech: startListening failed" + " ($e.javaClass.simpleName)")
            if (activeRecognizer === recognizer) releaseRecognizerIf(recognizer)
            false
        }
    }

    /// Ends the utterance and keeps its words: the finger came up on the
    /// button, so the sentence is what the user meant to send. `stopListening`
    /// asks the recognizer to report its best transcript now (which answers the
    /// pending `listen` through onResults), where [stopSpeech] throws the
    /// session away instead. The active recognizer is deliberately left in place
    /// so that answer is accepted.
    private fun finishSpeech(result: MethodChannel.Result) {
        val recognizer = activeRecognizer
        Log.i(TAG, "speech: finishing for the transcript")
        if (recognizer == null) {
            // Nothing in flight: no words are coming, and the composer is
            // already idle. Answering null (not a hang) is the honest reply.
            result.success(null)
            return
        }
        runCatching { recognizer.stopListening() }
        result.success(null)
    }

    /// Ends the utterance early and throws it away: the finger left the button,
    /// or the screen is going away. The pending `listen` call answers null,
    /// which is the same answer as hearing nothing — the composer goes back to
    /// idle.
    private fun stopSpeech(result: MethodChannel.Result) {
        val recognizer = activeRecognizer
        activeRecognizer = null
        recognizer?.let {
            Log.i(TAG, "speech: stopped by the user")
            runCatching { it.cancel() }
            runCatching { it.destroy() }
        }
        unduckMusic()
        result.success(null)
    }

    /// Drops the recognizer in flight, if any. Called before a new session
    /// and from onDestroy, so the microphone is never held by a dead screen.
    private fun releaseRecognizer() {
        val recognizer = activeRecognizer
        activeRecognizer = null
        recognizer?.let {
            runCatching { it.cancel() }
            runCatching { it.destroy() }
        }
        unduckMusic()
    }

    /// Releases the session unless it was already replaced (a stop, or a
    /// newer tap) — in which case its late callback is stale and must not
    /// answer a call somebody else owns.
    private fun releaseRecognizerIf(recognizer: SpeechRecognizer): Boolean {
        if (activeRecognizer !== recognizer) {
            runCatching { recognizer.destroy() }
            return false
        }
        activeRecognizer = null
        runCatching { recognizer.destroy() }
        // The session that owned the microphone is over, so its duck goes with
        // it. A replaced session (the branch above) leaves the focus alone: the
        // newer recognizer is listening with it.
        unduckMusic()
        return true
    }

    /// "video call mom on whatsapp": only ever opens a video call in an app
    /// the user named — a bare "video call mom" gets an honest which-app
    /// reply, never a silent default or a phone call.
    private fun videoCall(contact: String, app: String?, result: MethodChannel.Result) {
        val name = contact.trim()
        if (name.isEmpty()) {
            result.success(mapOf("ok" to false, "message" to "Who should I video call?"))
            return
        }
        val appName = app?.trim()?.lowercase()?.replace(" ", "") ?: ""
        if (appName.isEmpty()) {
            result.success(mapOf(
                "ok" to false,
                "message" to "I only start video calls in an app you name — try \"video call " +
                    "$name on whatsapp\" (WhatsApp or Telegram).",
            ))
            return
        }
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) {
            pendingVideoContact = name
            pendingVideoApp = appName
            pendingVideoResult = result
            requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), REQUEST_VIDEO_PERMISSIONS)
            return
        }
        finishVideo(name, appName, result)
    }

    private fun finishVideo(name: String, app: String, result: MethodChannel.Result) {
        val (number, matched, ranked) = lookupContacts(name)
        result.success(
            when {
                number != null -> openVideoApp(name, app, number)
                else -> noContactResult(name, ranked, matched, verb = "video call them")
            }
        )
    }

    /// Opens the named app pointed at [number]. WhatsApp (wa.me) and Telegram
    /// (tg://resolve) have deep links that land on a callable contact;
    /// [number] arrives already E.164-normalized from [lookupContacts].
    /// Everything else — including Skype, whose consumer service was retired
    /// in 2025 — is answered honestly instead of pretending.
    private fun openVideoApp(name: String, app: String, number: String): Map<String, Any?> {
        val digits = number.removePrefix("+") // wa.me / tg:// resolve want no + sign
        val uri = when (app) {
            "whatsapp", "wa" -> "https://wa.me/$digits"
            "telegram", "tg" -> "tg://resolve?phone=$digits"
            else -> null
        }
        if (uri != null) {
            return try {
                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(uri)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                mapOf(
                    "ok" to true,
                    "message" to "Opened ${displayAppName(app)} with $name — tap the video icon to start the call.",
                )
            } catch (e: Exception) {
                Log.e(TAG, "could not open contact app" + " ($e.javaClass.simpleName)")
                mapOf("ok" to false, "message" to "Could not open ${displayAppName(app)}.")
            }
        }
        val label = displayAppName(app)
        val message = when (app) {
            "facetime" -> "FaceTime is Apple-only — on this Android, try \"video call " +
                "$name on whatsapp\" (WhatsApp or Telegram)."
            "skype" -> "Skype was retired in 2025 — try \"video call $name on whatsapp\" " +
                "(WhatsApp or Telegram)."
            "meet", "googlemeet", "zoom", "teams", "discord", "signal" ->
                "I can't start a $label video call to a phone number — open $label " +
                    "and start the call yourself. I can do WhatsApp or Telegram."
            else -> "I don't know how to video call on \"$label\" — I can open " +
                "WhatsApp or Telegram with $name."
        }
        return mapOf("ok" to false, "message" to message)
    }

    /// Normalizes a stored contact number to international form with a
    /// leading "+" and digits only: trims spaces/dashes/parens/dots,
    /// converts a "00" trunk prefix to "+", and prefixes the device's own
    /// country code when the number is national (a French "06 09 33 06 28"
    /// becomes +33609330628). Numbers that are already international or that
    /// carry an unknown country code are passed through as-is.
    private fun e164Number(raw: String, countryIso: String?): String {
        var t = raw.trim()
        if (t.startsWith("00") && t.length > 2) t = "+" + t.substring(2)
        val cleaned = t.filter { it.isDigit() || it == '+' }
        if (cleaned.startsWith("+")) return cleaned
        val code = countryIso?.let { COUNTRY_CALLING_CODES[it] } ?: return cleaned
        // Most countries drop the trunk "0" in international form; Italy
        // keeps it in E.164 mobile numbers, so leave it there.
        val national = if (code == "39") cleaned else cleaned.removePrefix("0")
        return "+$code$national"
    }

    private fun simCountryIso(): String? = try {
        val tm = getSystemService(TelephonyManager::class.java)
        (tm.simCountryIso?.takeIf { it.isNotBlank() }
            ?: tm.networkCountryIso?.takeIf { it.isNotBlank() })?.lowercase()
    } catch (e: Exception) {
        null
    }

    /// Friendly display name for an app key ("wa" -> "WhatsApp").
    private fun displayAppName(app: String): String = when (app) {
        "whatsapp", "wa" -> "WhatsApp"
        "telegram", "tg" -> "Telegram"
        "skype" -> "Skype"
        "facetime" -> "FaceTime"
        "googlemeet" -> "Google Meet"
        else -> app
    }

    /// Opens the SMS composer addressed to [number] (E.164 from
    /// [lookupContacts]) with [body] drafted.
    private fun openSmsComposer(name: String, number: String, body: String?): Map<String, Any?> = try {
        val intent = Intent(Intent.ACTION_SENDTO, Uri.fromParts("smsto", number, null)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (!body.isNullOrBlank()) {
                putExtra("sms_body", body)
                putExtra(Intent.EXTRA_TEXT, body)
            }
        }
        startActivity(intent)
        mapOf("ok" to true, "message" to "Opened a text to $name — ready to send.")
    } catch (e: Exception) {
        Log.e(TAG, "could not open the SMS composer" + " ($e.javaClass.simpleName)")
        mapOf("ok" to false, "message" to "Could not open messaging.")
    }

    /// Play and pause as real media keys, for the fast-path phrases.
    ///
    /// [mediaControl] answers "play" by opening the user's player when nothing
    /// is playing, which is the right thing for "play music" on a quiet phone —
    /// but it is not playback, and a user who said "pause" was watching a
    /// player open over their music instead of it stopping. So this method
    /// dispatches a key through `AudioManager` to whichever player holds the
    /// media session:
    ///
    /// * pause is `KEYCODE_MEDIA_PAUSE` — the dedicated key, not the toggle.
    ///   The review asked for `KEYCODE_MEDIA_PLAY_PAUSE`, and the first version
    ///   of this method used it; on this phone the media stream reports as
    ///   active while a track sits paused, so a toggle *started the music* and
    ///   the app said "Paused." The dedicated key can only ever pause, which is
    ///   what the sentence claims.
    /// * play is `KEYCODE_MEDIA_PLAY`, which resumes a paused track. A
    ///   play/pause key here would pause the music the user asked to play.
    ///
    /// Neither opens an app: a key is playback, a chooser is not. When nothing
    /// is loaded, the key is simply a no-op and the sentence says so.
    private fun mediaKey(mode: String): Map<String, Any?> {
        val am = getSystemService(AudioManager::class.java)
        val wasPlaying = am.isMusicActive
        val key = if (mode == "pause") {
            KeyEvent.KEYCODE_MEDIA_PAUSE
        } else {
            KeyEvent.KEYCODE_MEDIA_PLAY
        }
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))

        if (mode == "pause") {
            // Pausing silence is not a success: the key was sent, but nothing
            // was playing to stop, and a green check would claim otherwise.
            return mapOf(
                "ok" to wasPlaying,
                "message" to if (wasPlaying) {
                    "Paused."
                } else {
                    "Nothing is playing."
                },
            )
        }
        return mapOf(
            "ok" to true,
            "message" to if (wasPlaying) "Already playing." else "Playing.",
        )
    }

    /// Sends the media key events most players honour: play, pause, skip.
    /// A plain "play music" with nothing queued asks WHICH app should play
    /// it (the system music-app chooser) instead of silently picking one;
    /// if music is already playing it just says so, and a paused in-app
    /// preview resumes.
    private fun mediaControl(mode: String): Map<String, Any?> {
        if (mode == "restart") return restartTrack()
        if (mode == "play") {
            val p = previewPlayer
            if (p != null) {
                // A ready, paused preview resumes; one still buffering would
                // throw on start(), so it just gets the same "Playing." and
                // starts itself when prepared.
                if (previewReady && !p.isPlaying) p.start()
                return mapOf("ok" to true, "message" to "Playing.")
            }
            val am = getSystemService(AudioManager::class.java)
            if (am.isMusicActive) {
                return mapOf("ok" to true, "message" to "Music is already playing.")
            }
            return openMusicAppChooser()
        }
        val key = when (mode) {
            "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
            "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
            "previous" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
            else -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
        }
        if (mode == "shuffle" || mode == "repeat") {
            return mapOf(
                "ok" to false,
                "message" to "Shuffle and repeat live inside the music app — I can only play, pause and skip.",
            )
        }
        val am = getSystemService(AudioManager::class.java)
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
        val verb = when (mode) {
            "pause" -> "Paused."
            "next" -> "Next track."
            "previous" -> "Previous track."
            else -> "Playing."
        }
        return mapOf("ok" to true, "message" to verb)
    }

    /// "restart this song": back to the top of the track that is playing.
    ///
    /// There is no restart keycode, and `KEYCODE_MEDIA_PREVIOUS` only restarts
    /// in players that decide to — Spotify and YouTube Music jump to the
    /// previous *track* if the current one has barely started. So the honest
    /// first attempt is the transport control the player publishes: an active
    /// `MediaSession`'s `seekTo(0)`, which is exactly "the top of this song".
    ///
    /// Reading other apps' sessions needs the notification-listener grant, so
    /// that attempt is best-effort inside a try/catch: when the system refuses
    /// (the usual case), the PREVIOUS key is dispatched instead and the
    /// sentence says it asked the player rather than that it happened. What it
    /// must never do is claim a restart it did not perform.
    private fun restartTrack(): Map<String, Any?> {
        val am = getSystemService(AudioManager::class.java)
        if (!am.isMusicActive) {
            // Nothing playing is not a restart, and the same rule as pause
            // applies: a green check over silence is a lie.
            return mapOf("ok" to false, "message" to "Nothing is playing.")
        }
        if (seekActiveSessionToStart()) {
            return mapOf("ok" to true, "message" to "Restarted the song.")
        }
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PREVIOUS))
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PREVIOUS))
        return mapOf("ok" to true, "message" to "Asked your player to restart the track.")
    }

    /// Seeks the playing session back to zero, or answers false when this app
    /// is not allowed to see the sessions at all.
    ///
    /// Wrapped whole: `getActiveSessions` throws `SecurityException` without the
    /// notification-listener component, a player may publish no controller, and
    /// a controller may refuse the seek. All three mean the same thing to the
    /// caller — no seek happened — so all three answer false.
    private fun seekActiveSessionToStart(): Boolean = try {
        val manager = getSystemService(Context.MEDIA_SESSION_SERVICE) as? MediaSessionManager
        // `getActiveSessions` answers controllers, not sessions. The first one
        // that publishes transport controls is the player making sound.
        val controls = manager
            ?.getActiveSessions(null)
            ?.firstOrNull { it.transportControls != null }
            ?.transportControls
        if (controls == null) {
            false
        } else {
            controls.seekTo(0L)
            true
        }
    } catch (e: Exception) {
        Log.i(TAG, "restart: no seekable session (${e.javaClass.simpleName})")
        false
    }

    /// "play music" with nothing playing: launches the music-player intent
    /// so Android opens the user's preferred player, or shows its resolver
    /// with "Just once / Always" when several could play — the picked app
    /// is remembered, exactly like Siri asking once and never again. Falls
    /// back to a plain play key when no music app exists on the device.
    private fun openMusicAppChooser(): Map<String, Any?> {
        val intent = Intent(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_APP_MUSIC)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        // queryIntentActivities, not resolveActivity: the same pattern the
        // app-open path uses, and the handler count tells us directly
        // whether the resolver will ask (no fragile "android" package
        // detection). <queries> in the manifest keeps music apps visible.
        val handlers = packageManager.queryIntentActivities(intent, 0)
        if (handlers.isEmpty()) {
            // No music app installed: fall back to a plain play key.
            val am = getSystemService(AudioManager::class.java)
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PLAY))
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PLAY))
            return mapOf("ok" to true, "message" to "Playing.")
        }
        // A real chooser even when there is one handler — see
        // startActionIntentChooser for why. The button the user pressed said
        // "play music"; which of their players plays it is theirs to say.
        val chooser = Intent.createChooser(intent, "Play music with").apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(chooser)
        return mapOf("ok" to true, "message" to "Which app should play it?")
    }

    /// "play music": opens the phone's own music player through
    /// [MediaStore.INTENT_ACTION_MUSIC_PLAYER].
    ///
    /// The intent is checked before it is started, and the check is the honest
    /// part: an empty handler list means no player is installed, and a refused
    /// startActivity means the device blocked it. Both answer `ok = false` with
    /// the same sentence, because both are the same fact from the user's side —
    /// nothing is playing, and it is not Nexus's place to say otherwise. A
    /// check mark here would be the lie the action exists to prevent.
    private fun playMusic(): Map<String, Any?> {
        val intent = Intent(MediaStore.INTENT_ACTION_MUSIC_PLAYER).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val handlers = packageManager.queryIntentActivities(intent, 0)
        val failure = mapOf(
            "ok" to false,
            "message" to "I couldn't do that. Your device blocked it or the app isn't installed.",
        )
        if (handlers.isEmpty()) {
            Log.w(TAG, "playMusic: no activity handles MUSIC_PLAYER")
            return failure
        }
        return try {
            // An explicit chooser: the user asked to play music, not to open
            // whichever player happens to be first or default. This is the
            // same ask the navigation path makes, in the same shape.
            startActivity(
                Intent.createChooser(intent, "Play music with").apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
            // Deliberately not "Opened <name>": the chooser means the player
            // is not known yet when this line is written.
            mapOf("ok" to true, "message" to "Which app should play it?")
        } catch (e: Exception) {
            Log.e(TAG, "playMusic: the player could not be opened" + " ($e.javaClass.simpleName)")
            failure
        }
    }

    /// In-app music: plays Deezer's 30-second preview stream right inside
    /// Nexus ("play hotline bling" becomes real, immediate sound — the
    /// honest no-key path). Action play/pause/stop. Stops cleanly, and a
    /// new track replaces the old one.
    private fun mediaPreview(action: String, url: String?): Map<String, Any?> {
        return try {
            when (action) {
                "play" -> {
                    if (url.isNullOrEmpty()) {
                        return mapOf("ok" to false, "message" to "No preview to play.")
                    }
                    previewPlayer?.release()
                    previewReady = false
                    val player = MediaPlayer().apply {
                        setAudioAttributes(
                            AudioAttributes.Builder()
                                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .build(),
                        )
                        setDataSource(url)
                        // Listener before prepareAsync — and each callback
                        // only clears the field when it still belongs to
                        // THIS player, so a slow old track can never release
                        // a newer one that replaced it.
                        setOnPreparedListener {
                            // Skip if this player was paused-cancelled or
                            // replaced while buffering.
                            if (previewPlayer === this) {
                                previewReady = true
                                it.start()
                            }
                        }
                        setOnCompletionListener {
                            if (previewPlayer === this) {
                                previewPlayer = null
                                previewReady = false
                            }
                            release()
                        }
                        setOnErrorListener { _, _, _ ->
                            if (previewPlayer === this) {
                                previewPlayer = null
                                previewReady = false
                            }
                            release()
                            true
                        }
                    }
                    previewPlayer = player
                    player.prepareAsync()
                    mapOf("ok" to true, "message" to "Playing.")
                }
                "pause" -> {
                    val p = previewPlayer
                    if (p == null) {
                        return mapOf("ok" to false, "message" to "Nothing is playing here.")
                    }
                    if (p.isPlaying) {
                        p.pause()
                    } else if (!previewReady) {
                        // Still buffering: cancel it, or it would auto-start
                        // right after we answered "Paused.".
                        previewPlayer = null
                        p.release()
                    }
                    mapOf("ok" to true, "message" to "Paused.")
                }
                else -> {
                    previewPlayer?.release()
                    previewPlayer = null
                    previewReady = false
                    mapOf("ok" to true, "message" to "Stopped.")
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "preview playback failed" + " ($e.javaClass.simpleName)")
            previewPlayer?.release()
            previewPlayer = null
            previewReady = false
            mapOf("ok" to false, "message" to "I couldn't play that preview: ${e.message ?: "unknown error"}")
        }
    }

    /// Opens a system settings panel (Wi-Fi, Bluetooth, display…).
    private fun openSettingsPanel(action: String, done: String): Map<String, Any?> = try {
        startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        mapOf("ok" to true, "message" to done)
    } catch (e: Exception) {
        Log.e(TAG, "$action unavailable" + " ($e.javaClass.simpleName)")
        mapOf("ok" to false, "message" to "That setting isn't available on this device.")
    }

    /// Turns Wi-Fi on or off when this build is allowed to, and opens the Wi-Fi
    /// panel when it is not.
    ///
    /// Android 10 (API 29) stopped letting ordinary apps call
    /// `WifiManager.setWifiEnabled`: the method still compiles, still runs, and
    /// returns false on most devices, which is why this attempts it and then
    /// *checks what actually happened* rather than reporting the attempt. Either
    /// way the answer is a true sentence: "Wi-Fi on." when the radio moved, and
    /// the panel with an explanation when it did not. The one thing it must
    /// never do is claim a switch it did not make.
    @Suppress("DEPRECATION")
    private fun setWifi(mode: String): Map<String, Any?> {
        val want = when (mode.lowercase()) {
            "on" -> true
            "off" -> false
            else -> null
        }
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        if (want != null && wifi != null) {
            try {
                wifi.isWifiEnabled = want
            } catch (e: SecurityException) {
                Log.i(TAG, "setWifiEnabled refused: ${e.javaClass.simpleName}")
            }
            if (wifi.isWifiEnabled == want) {
                return mapOf(
                    "ok" to true,
                    "message" to "Wi-Fi ${if (want) "on" else "off"}.",
                )
            }
        }
        val panel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            Settings.Panel.ACTION_WIFI
        } else {
            Settings.ACTION_WIFI_SETTINGS
        }
        return openSettingsPanel(
            panel,
            "Android won't let an app switch Wi-Fi — I opened the Wi-Fi panel, flip it there.",
        )
    }

    /// The same shape as [setWifi], for the other radio.
    ///
    /// Android 12 (API 31) additionally guards enable/disable behind
    /// BLUETOOTH_CONNECT, which Nexus asks for on first use; without it — or on a
    /// build that refuses anyway — the panel is the honest answer. `disable()`
    /// needs BLUETOOTH_CONNECT too, so both directions are gated the same way.
    @Suppress("DEPRECATION")
    private fun setBluetooth(mode: String): Map<String, Any?> {
        val want = when (mode.lowercase()) {
            "on" -> true
            "off" -> false
            else -> null
        }
        val adapter = (applicationContext.getSystemService(Context.BLUETOOTH_SERVICE)
            as? BluetoothManager)?.adapter
        val mayAsk = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED
        if (want != null && adapter != null && mayAsk) {
            try {
                if (want) adapter.enable() else adapter.disable()
            } catch (e: SecurityException) {
                Log.i(TAG, "bluetooth enable($want) refused: ${e.javaClass.simpleName}")
            }
            if (adapter.isEnabled == want) {
                return mapOf(
                    "ok" to true,
                    "message" to "Bluetooth ${if (want) "on" else "off"}.",
                )
            }
        }
        // There is no `Settings.Panel` entry for Bluetooth (ACTION_WIFI and
        // friends exist, ACTION_BLUETOOTH does not), so the settings page is the
        // only destination on every API level.
        return openSettingsPanel(
            Settings.ACTION_BLUETOOTH_SETTINGS,
            "Android won't let an app switch Bluetooth — I opened the Bluetooth settings, flip it there.",
        )
    }

    /// Writes the brightness only when Nexus has the "modify system settings"
    /// access; otherwise it opens the display settings so the user can drag
    /// the slider themselves.
    private fun setBrightness(mode: String, level: Int?): Map<String, Any?> {
        if (!Settings.System.canWrite(this)) {
            // The one switch that makes this action work, rather than a page the
            // user has to hunt through: Android's own "Modify system settings"
            // screen, already scoped to this app. Brightness is the only one of
            // the four the platform *does* let an ordinary app change — Wi-Fi and
            // Bluetooth stopped at Android 10 and 12 — so sending the user to a
            // slider they cannot use would be the wrong sentence as well as the
            // wrong screen.
            return try {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_WRITE_SETTINGS,
                        Uri.parse("package:$packageName"),
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                mapOf(
                    "ok" to true,
                    "message" to "I need the \"modify system settings\" access to change " +
                        "brightness — I opened the switch for Nexus. Turn it on and ask me again.",
                )
            } catch (e: Exception) {
                Log.e(TAG, "write settings unavailable" + " ($e.javaClass.simpleName)")
                openSettingsPanel(
                    Settings.ACTION_DISPLAY_SETTINGS,
                    "I need the \"modify system settings\" access to set brightness — " +
                        "I opened the display settings instead.",
                )
            }
        }
        val value = if (mode == "set" && level != null) {
            (level.coerceIn(0, 100) * 255) / 100
        } else {
            val cur = Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, 128)
            (cur + if (mode == "down") -26 else 26).coerceIn(1, 255)
        }
        // Both writes are checked, and the value is read back: `putInt` answers
        // false — or is silently dropped by a ROM that owns the backlight — and
        // reporting "Brightness set" after that would be the one thing this app
        // must never do, whatever the permissions say. The read-back is what
        // makes the claim true rather than intended.
        var wrote = Settings.System.putInt(
            contentResolver,
            Settings.System.SCREEN_BRIGHTNESS_MODE,
            Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
        )
        wrote = Settings.System.putInt(
            contentResolver,
            Settings.System.SCREEN_BRIGHTNESS,
            value,
        ) && wrote
        val landed = Settings.System.getInt(
            contentResolver,
            Settings.System.SCREEN_BRIGHTNESS,
            -1,
        )
        if (!wrote || landed != value) {
            return openSettingsPanel(
                Settings.ACTION_DISPLAY_SETTINGS,
                "This phone will not let an app set the brightness — I opened " +
                    "the display settings; drag the slider there.",
            )
        }
        val pct = (value * 100) / 255
        return mapOf("ok" to true, "message" to "Brightness set to $pct%.")
    }

    /// Resolves a contact name and places the call directly (ACTION_CALL).
    /// Missing permissions are requested at runtime on first use; without
    /// CALL_PHONE it falls back to the prefilled dialer. When nothing
    /// callable matches, genuinely different closest names travel back so
    /// the assistant can ask "who did you mean?".
    private fun callContact(name: String, number: String?, result: MethodChannel.Result) {
        val contact = name.trim()
        if (contact.isEmpty()) {
            result.success(mapOf("placed" to false, "launched" to false, "candidates" to emptyList<String>(),
                "message" to "No contact name given."))
            return
        }
        if (!number.isNullOrBlank()) {
            // A taught number ("remember that mom is 06…") — no address-book
            // lookup, so no READ_CONTACTS prompt. Dial straight through when
            // CALL_PHONE is granted, otherwise prefill the dialer.
            val direct = if (checkSelfPermission(Manifest.permission.CALL_PHONE) ==
                PackageManager.PERMISSION_GRANTED
            ) placeCall(contact, number) else openDialer(contact, number)
            result.success(direct)
            return
        }
        val missing = listOf(Manifest.permission.READ_CONTACTS, Manifest.permission.CALL_PHONE)
            .filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isNotEmpty()) {
            pendingCallName = contact
            pendingCallResult = result
            pendingCallRequested = missing
            pendingCallDialerOnly = false
            requestPermissions(missing.toTypedArray(), REQUEST_CALL_PERMISSIONS)
            return
        }
        val (foundNumber, matched, ranked) = lookupContacts(contact)
        result.success(
            when {
                foundNumber == null -> noContactResult(contact, ranked, matched)
                else -> placeCall(contact, foundNumber)
            }
        )
    }

    private fun noContactResult(
        name: String,
        ranked: List<String>,
        matched: String? = null,
        verb: String = "call it",
    ): Map<String, Any?> {
        if (matched != null) {
            // The contact exists, just not reachable — never pretend it's missing.
            return mapOf(
                "placed" to false,
                "launched" to false,
                "candidates" to emptyList<String>(),
                "message" to "I found \"$matched\" in your contacts, but it has no phone number saved — " +
                    "add one and I'll $verb."
            )
        }
        // Never offer the query itself back as a suggestion: "No contact named
        // X ... Did you mean X?" (or a case/spacing twin like TVCraft01) is a
        // contradiction, not a choice. Keep one spelling per real contact.
        val q = contactMatchKey(name)
        val suggestions = ranked
            .filter { contactMatchKey(it) != q }
            .distinctBy { contactMatchKey(it) }
            .take(3)
        val message = if (suggestions.isEmpty())
            "No contact named \"$name\" on this device — add them to your contacts and I'll find them."
        else
            "No contact named \"$name\" on this device. Did you mean " +
                suggestions.joinToString(", ") { "\"$it\"" } + "?"
        return mapOf(
            "placed" to false,
            "launched" to false,
            "candidates" to suggestions,
            "message" to message
        )
    }

    /// Starts the call itself — zero taps after the message is sent.
    private fun placeCall(name: String, number: String): Map<String, Any?> = try {
        val intent = Intent(Intent.ACTION_CALL, Uri.fromParts("tel", number, null)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        Log.i(TAG, "calling contact")
        mapOf("placed" to true, "launched" to false, "candidates" to emptyList<String>(),
            "number" to number, "message" to "Calling $name ($number).")
    } catch (e: Exception) {
        Log.e(TAG, "direct call failed — falling back to the dialer" + " ($e.javaClass.simpleName)")
        openDialer(name, number)
    }

    /// Fallback: opens the system dialer with the number prefilled.
    private fun openDialer(name: String, number: String): Map<String, Any?> = try {
        val intent = Intent(Intent.ACTION_DIAL, Uri.fromParts("tel", number, null)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        Log.i(TAG, "opened dialer for contact")
        mapOf("placed" to false, "launched" to true, "candidates" to emptyList<String>(),
            "number" to number, "message" to "Opened the dialer for $name ($number) — press call.")
    } catch (e: Exception) {
        Log.e(TAG, "could not open the dialer" + " ($e.javaClass.simpleName)")
        mapOf("placed" to false, "launched" to false, "candidates" to emptyList<String>(),
            "message" to "Could not open the dialer.")
    }

    /// Best number for [name] plus the closest matching display names.
    /// Returns (E.164-normalized number, matched-name-or-null, ranked).
    /// Only an exact or
    /// case-insensitive-full name match is trusted enough to dial
    /// immediately; looser matches come back as candidates so the assistant
    /// can ask "who did you mean?" and learn the wording.
    private fun lookupContacts(name: String): Triple<String?, String?, List<String>> {
        return try {
            val uri = ContactsContract.CommonDataKinds.Phone.CONTENT_URI
            val projection = arrayOf(
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Phone.NUMBER,
            )
            contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                // First non-blank number wins per display name; rows without
                // a number are tracked separately so we can tell "no contact"
                // apart from "contact with no number".
                val numberByName = LinkedHashMap<String, String>()
                val allNames = LinkedHashSet<String>()
                while (cursor.moveToNext()) {
                    val displayName = cursor.getString(0) ?: continue
                    allNames.add(displayName)
                    val number = cursor.getString(1)
                    if (!number.isNullOrBlank()) numberByName.putIfAbsent(displayName, number)
                }
                val q = name.trim()
                val lower = contactMatchKey(q)
                if (lower.isEmpty()) return@use Triple(null, null, emptyList())
                // Exact (case/accents folded) match dials straight away. When
                // the user's wording is a word inside a longer display name
                // ("call TVcraft01" -> "TVcraft01 Dad"), a strong word-boundary
                // substring match dials too — the full word they said is right
                // there in the contact name. Short queries stay exact-only so
                // "call a" never rings Anna by accident.
                val matched = allNames.firstOrNull { contactMatchKey(it) == lower }
                    ?: if (lower.length >= 3) allNames.firstOrNull {
                        Regex("\\b" + Regex.escape(lower)).containsMatchIn(contactMatchKey(it))
                    } else null
                // Normalize once, here, so calls, the dialer fallback, texts
                // and video all receive the same clean international number.
                val number = matched?.let { numberByName[it] }
                    ?.let { e164Number(it, simCountryIso()) }
                val ranked = rankedContactMatches(numberByName.keys.toList(), name)
                Triple(number, matched, ranked)
            } ?: Triple(null, null, emptyList())
        } catch (e: Exception) {
            Log.e(TAG, "contact lookup failed" + " ($e.javaClass.simpleName)")
            Triple(null, null, emptyList())
        }
    }

    /// Asks for the projection grant and hands the accepted intent to the
    /// capture service. A refusal is answered here rather than left to a
    /// timeout, because it is the most likely outcome and the user already
    /// knows they pressed "Don't allow".
    private fun startScreenCapture(result: MethodChannel.Result) {
        if (pendingScreenResult != null || ScreenCaptureService.running) {
            result.error("BUSY", "A screenshot is already being taken.", null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
            result.error("UNSUPPORTED", "Screen capture needs Android 5 or newer.", null)
            return
        }
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        pendingScreenResult = result
        ScreenCaptureService.onCaptured = captured@{ path, message ->
            val pending = pendingScreenResult
            pendingScreenResult = null
            if (pending == null) return@captured
            if (path != null) {
                pending.success(path)
            } else {
                pending.error("CAPTURE_FAILED", message ?: "The screenshot could not be taken.", null)
            }
        }
        try {
            startActivityForResult(manager.createScreenCaptureIntent(), REQUEST_SCREEN_CAPTURE)
        } catch (e: Exception) {
            Log.e(TAG_SCREEN, "projection dialog failed" + " ($e.javaClass.simpleName)")
            pendingScreenResult = null
            ScreenCaptureService.onCaptured = null
            result.error("UNAVAILABLE", "Screen capture is not available on this device.", null)
        }
    }

    private fun finishScreenCapture(resultCode: Int, data: Intent?) {
        val result = pendingScreenResult
        if (result == null) return
        if (resultCode != Activity.RESULT_OK || data == null) {
            pendingScreenResult = null
            ScreenCaptureService.onCaptured = null
            result.error("DENIED", "Screen capture was not allowed.", null)
            return
        }
        ScreenCaptureService.start(this, resultCode, data)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_SCREEN_CAPTURE) {
            finishScreenCapture(resultCode, data)
            return
        }
        if (requestCode == REQUEST_INSTALL_PERMISSION) {
            val path = pendingInstallPath
            pendingInstallPath = null
            val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                packageManager.canRequestPackageInstalls()
            if (path != null && granted) {
                Log.i(TAG, "permission granted — resuming install")
                launchInstaller(path)
            }
        }
    }

    /// True only when Android's active network has the Wi-Fi transport (not
    /// mobile data, and not airplane mode).
    private fun isOnWifiTransport(): Boolean {
        return try {
            val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val network = manager.activeNetwork ?: return false
            val caps = manager.getNetworkCapabilities(network) ?: return false
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        } catch (_: Exception) {
            false
        }
    }

    /// Free bytes on the app's own storage, or 0 when it cannot be read.
    private fun freeAppStorageBytes(): Long {
        return try {
            val stat = StatFs(filesDir.path)
            stat.availableBytes
        } catch (_: Exception) {
            0L
        }
    }

    /// Hands the checked APK to Android's PackageInstaller screen through an
    /// intent. The same signing key upgrades the app in place, so its data
    /// stays; the user confirms once with "Install".
    private fun launchInstaller(path: String): Boolean {
        return try {
            val source = File(path)
            if (!source.exists()) {
                Log.e(TAG, "APK not found")
                return false
            }

            // Copy into cacheDir so the file lives under the directory the
            // FileProvider declares as its cache-path root. The downloaded
            // APK lives in code_cache, whose canonical path (e.g.
            // /data/data/...) can differ from getCodeCacheDir()'s canonical
            // path (/data/user/0/...) on some devices, which makes
            // FileProvider's startsWith check fail.
            val target = File(cacheDir, "nexus-update.apk")
            source.copyTo(target, overwrite = true)
            Log.i(TAG, "copied helper (${target.length()} bytes)")

            val uri: Uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                FileProvider.getUriForFile(
                    this,
                    "${applicationContext.packageName}.updater",
                    target
                )
            } else {
                Uri.fromFile(target)
            }

            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (e: Exception) {
            Log.e(TAG, "launchInstaller failed" + " ($e.javaClass.simpleName)")
            false
        }
    }

    /// Turns [mode] on: enables that alias first, then disables the other.
    ///
    /// The order matters. Enabling the destination before disabling the current
    /// one means an interruption between the two calls leaves two launcher
    /// icons for a moment — visible, harmless, and fixed by any later switch —
    /// rather than none, which would look like the app had uninstalled itself.
    /// Returns false for a mode this build has no alias for.
    private fun enableLauncherIcon(mode: String): Boolean {
        val target = iconAliasComponent(packageName, mode) ?: return false
        packageManager.setComponentEnabledSetting(
            ComponentName(packageName, target),
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
            PackageManager.DONT_KILL_APP,
        )
        for (other in otherIconAliases(mode)) {
            val alias = iconAliasComponent(packageName, other) ?: continue
            packageManager.setComponentEnabledSetting(
                ComponentName(packageName, alias),
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                PackageManager.DONT_KILL_APP,
            )
        }
        Log.i(TAG, "launcher icon -> $mode")
        return true
    }

    /// Which alias is on right now, or null if the platform reports neither.
    private fun currentLauncherIcon(): String? = LAUNCHER_ICON_ALIASES
        .firstOrNull { launcherAliasEnabled(iconAliasComponent(packageName, it.first)) }
        ?.first

    private fun launcherAliasEnabled(alias: String?): Boolean {
        if (alias == null) return false
        val component = ComponentName(packageName, alias)
        return when (packageManager.getComponentEnabledSetting(component)) {
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
            PackageManager.COMPONENT_ENABLED_STATE_DISABLED -> false
            // Never switched on this install: the manifest decides, and the
            // two aliases ship with opposite android:enabled values. A
            // disabled component can only be described if we ask for it, hence
            // the flag.
            else -> try {
                packageManager.getActivityInfo(
                    component,
                    PackageManager.MATCH_DISABLED_COMPONENTS,
                ).enabled
            } catch (_: PackageManager.NameNotFoundException) {
                false
            }
        }
    }
}

/// ISO-3166 alpha-2 country codes (lowercase) to international calling
/// codes, used to turn national contact numbers ("06 09 33 06 28") into the
/// full international form wa.me and tg:// resolve require.
val COUNTRY_CALLING_CODES: Map<String, String> = mapOf(
    // NANP (+1)
    "us" to "1", "ca" to "1", "ag" to "1", "ai" to "1", "bb" to "1", "bs" to "1",
    "dm" to "1", "do" to "1", "gd" to "1", "jm" to "1", "kn" to "1", "ky" to "1",
    "lc" to "1", "tt" to "1",
    // +7
    "ru" to "7", "kz" to "7",
    // +20 - +39
    "eg" to "20", "za" to "27", "gr" to "30", "nl" to "31", "be" to "32",
    "fr" to "33", "es" to "34", "hu" to "36", "it" to "39",
    // +40 - +58
    "ro" to "40", "ch" to "41", "at" to "43", "gb" to "44", "dk" to "45",
    "se" to "46", "no" to "47", "pl" to "48", "de" to "49", "pe" to "51",
    "mx" to "52", "cu" to "53", "ar" to "54", "br" to "55", "cl" to "56",
    "co" to "57", "ve" to "58",
    // +60 - +98
    "my" to "60", "au" to "61", "id" to "62", "ph" to "63", "nz" to "64",
    "sg" to "65", "th" to "66", "jp" to "81", "kr" to "82", "vn" to "84",
    "cn" to "86", "tr" to "90", "in" to "91", "pk" to "92", "af" to "93",
    "lk" to "94", "mm" to "95", "ir" to "98",
    // +212 - +299
    "ma" to "212", "dz" to "213", "tn" to "216", "ly" to "218", "gm" to "220",
    "sn" to "221", "mr" to "222", "ml" to "223", "gn" to "224", "ci" to "225",
    "bf" to "226", "ne" to "227", "tg" to "228", "bj" to "229", "mu" to "230",
    "lr" to "231", "sl" to "232", "gh" to "233", "ng" to "234", "td" to "235",
    "cf" to "236", "cm" to "237", "cv" to "238", "st" to "239", "gq" to "240",
    "ga" to "241", "cg" to "242", "cd" to "243", "ao" to "244", "gw" to "245",
    "sc" to "248", "sd" to "249", "rw" to "250", "et" to "251", "so" to "252",
    "dj" to "253", "ke" to "254", "tz" to "255", "ug" to "256", "bi" to "257",
    "mz" to "258", "zm" to "260", "mg" to "261", "zw" to "263", "na" to "264",
    "mw" to "265", "ls" to "266", "bw" to "267", "sz" to "268", "km" to "269",
    // +350 - +389
    "gi" to "350", "pt" to "351", "lu" to "352", "ie" to "353", "is" to "354",
    "al" to "355", "mt" to "356", "cy" to "357", "fi" to "358", "bg" to "359",
    "lt" to "370", "lv" to "371", "ee" to "372", "md" to "373", "am" to "374",
    "by" to "375", "ad" to "376", "mc" to "377", "sm" to "378", "va" to "379",
    "ua" to "380", "rs" to "381", "me" to "382", "xk" to "383", "hr" to "385",
    "si" to "386", "ba" to "387", "mk" to "389",
    // +420 - +995
    "cz" to "420", "sk" to "421", "ge" to "995", "az" to "994",
    "tj" to "992", "tm" to "993", "uz" to "998", "kg" to "996", "mn" to "976",
    "kh" to "855", "la" to "856", "bt" to "975", "mv" to "960", "bd" to "880",
    "np" to "977", "il" to "972", "jo" to "962", "lb" to "961", "sa" to "966",
    "ae" to "971", "qa" to "974", "kw" to "965", "bh" to "973", "om" to "968",
    "ye" to "967", "iq" to "964", "sy" to "963",
    // Asia / Oceania
    "hk" to "852", "mo" to "853", "tw" to "886", "fj" to "679", "pg" to "675",
    "sb" to "677", "vu" to "678", "ws" to "685", "to" to "676",
)

/// Lowercased with diacritics folded ("café" -> "cafe") so typed queries
/// without accents still match real contact names.
fun contactMatchKey(s: String): String {
    val folded = java.text.Normalizer.normalize(s.trim(), java.text.Normalizer.Form.NFD)
    return folded.replace(Regex("\\p{Mn}+"), "").lowercase()
}

/// The closest matches for [query], best first (same tiers as above),
/// deduplicated and capped at [limit] — what the assistant offers when the
/// best guess is wrong or missing.
///
/// These are *offers*, not dials. The loose tiers match what the user typed at
/// a word start — "tvcraft" offers "Alicia TVcraft01 work", and "tom" offers
/// the longer name "Tommy" — while a substring buried inside a word never
/// matches: "tom" never offers "Atom". Only [contactMatchKey]-exact wording is
/// dialled without asking (see lookupContacts).
fun rankedContactMatches(candidates: List<String>, query: String, limit: Int = 3): List<String> {
    val q = query.trim()
    if (q.isEmpty() || limit <= 0) return emptyList()
    val lower = contactMatchKey(q)
    return sequenceOf(
        candidates.asSequence().filter { it == q },
        candidates.asSequence().filter { it.lowercase() == lower },
        candidates.asSequence().filter { contactMatchKey(it) == lower },
        // A longer name starting with the whole query ("tom" -> "Tommy"):
        // offered so the user can confirm, never dialled on its own.
        candidates.asSequence().filter { contactMatchKey(it).startsWith(lower) },
        candidates.asSequence().filter {
            // Word-boundary contains: "call tom" must offer Tom, never Atom —
            // but "TVcraft01" inside "TVcraft01 Dad" is a real hit.
            Regex("\\b" + Regex.escape(lower)).containsMatchIn(contactMatchKey(it))
        },
    )
        .flatten()
        .distinct()
        .take(limit)
        .toList()
}

/// Whether Android is hiding our notifications until POST_NOTIFICATIONS is
/// granted: Android 13+ only, and only while it has not been granted yet.
/// Pure, so the boundary is pinned by a JVM test without a device.
fun needsNotificationPermission(sdkInt: Int, alreadyGranted: Boolean): Boolean =
    sdkInt >= Build.VERSION_CODES.TIRAMISU && !alreadyGranted

/// The launcher aliases this build ships, light first, as mode -> manifest
/// name. The names are load-bearing: PackageManager switches between exactly
/// these components, and an alias in here that is not in AndroidManifest.xml
/// is a NameNotFoundException at runtime.
val LAUNCHER_ICON_ALIASES: List<Pair<String, String>> = listOf(
    "light" to ".IconLight",
    "dark" to ".IconDark",
)

/// The component PackageManager wants for one icon mode — the *alias*, fully
/// qualified, never the activity it targets. Null when this build has no such
/// mode, which the caller turns into a channel error rather than a crash.
/// Pure, so the mapping Dart and the manifest both depend on is pinned by a
/// JVM test without a device.
fun iconAliasComponent(packageName: String, mode: String): String? {
    val alias = LAUNCHER_ICON_ALIASES.firstOrNull { it.first == mode }?.second ?: return null
    return packageName + alias
}

/// Every icon mode except [mode] — the aliases that have to go off for the
/// chosen one to be the only launcher entry.
fun otherIconAliases(mode: String): List<String> =
    LAUNCHER_ICON_ALIASES.map { it.first }.filter { it != mode }
