package dev.nexus.nexus

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.provider.AlarmClock
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale

/// In-process handoff from the wake service to MainActivity.
///
/// The activity is exported for USB attach and the launcher, so it must never
/// trust a launch-intent extra for showing above the lock screen. Only code in
/// this app can set this flag, and it is consumed once by the activity.
internal object WakeScreenHandoff {
    @Volatile private var pending: Boolean = false
    @Volatile private var reason: String = ""

    fun request(reason: String) {
        this.reason = reason
        pending = true
    }

    fun consume(): String? {
        if (!pending) return null
        pending = false
        val value = reason
        reason = ""
        return value
    }
}

/// Persisted switches the boot receiver and the service share with the app.
/// Written by MainActivity's wake service channel, never by the UI directly.
object WakeWordPrefs {
    private const val FILE = "nexus_wake"
    private const val KEY_WAKE = "wakeWord"
    private const val KEY_BACKGROUND = "backgroundListening"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    fun wakeWord(context: Context): Boolean =
        prefs(context).getBoolean(KEY_WAKE, false)

    fun backgroundListening(context: Context): Boolean =
        prefs(context).getBoolean(KEY_BACKGROUND, true)

    fun set(context: Context, wakeWord: Boolean, backgroundListening: Boolean) {
        prefs(context).edit()
            .putBoolean(KEY_WAKE, wakeWord)
            .putBoolean(KEY_BACKGROUND, backgroundListening)
            .apply()
    }

    fun setBackgroundListening(context: Context, on: Boolean) {
        prefs(context).edit().putBoolean(KEY_BACKGROUND, on).apply()
    }

    /// Boot starts the service only when TV turned both wake word and
    /// background listening on. Default background is on, wake word is off.
    fun shouldStartOnBoot(context: Context): Boolean =
        wakeWord(context) && backgroundListening(context)
}

/// Microphone foreground service that keeps Nexus's wake word alive with the
/// app closed and the screen off. It owns a headless Flutter engine running
/// `wakeServiceMain` (openWakeWord, cue, speech recognition, router, TTS).
/// The visible app only tells this service whether to run and handles the
/// battery-optimization ask.
class WakeWordService : Service() {
    companion object {
        const val TAG = "NexusWake"
        const val ACTION_START = "dev.nexus.nexus.WAKE_START"
        const val ACTION_STOP = "dev.nexus.nexus.WAKE_STOP"
        const val RUNNER_CHANNEL = "dev.nexus.nexus/wake_runner"
        const val RUNNER_AUDIO_CHANNEL = "dev.nexus.nexus/wake_runner_audio"
        private const val CHANNEL_ID = "nexus-wake-listening"
        private const val NOTIFICATION_ID = 42072

        @Volatile
        var running: Boolean = false
            private set

        /// Starts the microphone foreground service. The caller has already
        /// checked RECORD_AUDIO; a refused start is logged, never thrown.
        fun start(context: Context) {
            if (!WakeWordAudio.hasPermission(context)) {
                Log.w(TAG, "wake: no microphone permission, service not started")
                return
            }
            try {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, WakeWordService::class.java).setAction(ACTION_START),
                )
            } catch (e: Exception) {
                Log.w(TAG, "wake: foreground service start refused: ${e.javaClass.simpleName}")
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, WakeWordService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "wake: foreground service stop failed: ${e.javaClass.simpleName}")
            }
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var wakeSink: EventChannel.EventSink? = null

    private var wakeLock: PowerManager.WakeLock? = null
    private var audioManager: AudioManager? = null
    private var focusRequest: AudioFocusRequest? = null
    private var focusListener: AudioManager.OnAudioFocusChangeListener? = null

    @Volatile private var micWanted = false
    @Volatile private var micPausedByFocus = false
    @Volatile private var micWorker: Thread? = null
    @Volatile private var micRecorder: AudioRecord? = null

    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeakText: String? = null
    private var pendingSpeakResult: MethodChannel.Result? = null
    private var language: String = Locale.getDefault().toLanguageTag()

    private var recognizer: SpeechRecognizer? = null
    private var pendingListen: MethodChannel.Result? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            Log.i(TAG, "wake: stopped from notification")
            WakeWordPrefs.setBackgroundListening(this, false)
            stopSelf()
            return START_NOT_STICKY
        }
        // The notice must be up before anything slow (engine creation).
        // Android 14+ refuses a microphone foreground service started from a
        // background receiver (package update, boot). Log and stop instead of
        // crashing the whole process; the app will start it in the foreground.
        try {
            startInForeground()
        } catch (e: SecurityException) {
            Log.w(TAG, "wake: foreground microphone service refused: ${e.javaClass.simpleName}")
            stopSelf()
            return START_NOT_STICKY
        } catch (e: IllegalStateException) {
            // Android 14+ throws ForegroundServiceStartNotAllowedException (an
            // IllegalStateException) when a background start asks for the
            // microphone type. Stop quietly instead of crashing the process.
            Log.w(TAG, "wake: foreground microphone service not allowed: ${e.javaClass.simpleName}")
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        acquireWakeLock()
        requestAudioFocus()
        if (engine == null) startEngine()
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        micWanted = false
        stopMic()
        finishListen(null)
        releaseRecognizer()
        pendingSpeakResult?.success(false)
        pendingSpeakResult = null
        pendingSpeakText = null
        runCatching { tts?.stop() }
        runCatching { tts?.shutdown() }
        tts = null
        ttsReady = false
        releaseAudioFocus()
        releaseWakeLock()
        runCatching { engine?.destroy() }
        engine = null
        channel = null
        wakeSink = null
        runCatching { stopForeground(true) }
        super.onDestroy()
        Log.i(TAG, "wake: background service stopped")
    }

    private fun startInForeground() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Wake word listening",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shown while Nexus listens for the wake word in the background."
                    setShowBadge(false)
                },
            )
        }
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(): Notification {
        val stopIntent = Intent(this, WakeWordService::class.java).setAction(ACTION_STOP)
        val stopPending = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val openIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
        }
        val openPending = PendingIntent.getActivity(
            this,
            0,
            openIntent ?: Intent(),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("Nexus is listening")
            .setContentText("Say “Nexus” to talk. Audio stays on this phone.")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentIntent(openPending)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "Stop",
                    stopPending,
                ).build()
            )
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_SECRET)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(PowerManager::class.java)
            val lock = pm.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "Nexus:wake-service",
            )
            lock.setReferenceCounted(false)
            lock.acquire()
            wakeLock = lock
            Log.i(TAG, "wake: partial wake lock acquired")
        } catch (e: Exception) {
            Log.w(TAG, "wake: wake lock refused" + " ($e.javaClass.simpleName)")
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
    }

    private fun requestAudioFocus() {
        if (focusListener != null) return
        try {
            val am = getSystemService(AudioManager::class.java)
            audioManager = am
            val listener = AudioManager.OnAudioFocusChangeListener { change ->
                when (change) {
                    AudioManager.AUDIOFOCUS_LOSS,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                        if (!micPausedByFocus) {
                            micPausedByFocus = true
                            stopMic()
                            Log.i(TAG, "NEXUS wake: mic busy, paused")
                            main.post { channel?.invokeMethod("micBusy", null) }
                        }
                    }
                    AudioManager.AUDIOFOCUS_GAIN -> {
                        if (micPausedByFocus) {
                            micPausedByFocus = false
                            Log.i(TAG, "NEXUS wake: mic free, resumed")
                            main.post {
                                channel?.invokeMethod("micFree", null)
                                if (micWanted) startMic()
                            }
                        }
                    }
                }
            }
            focusListener = listener
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(attrs)
                    .setAcceptsDelayedFocusGain(false)
                    .setWillPauseWhenDucked(false)
                    .setOnAudioFocusChangeListener(listener)
                    .build()
                focusRequest = req
                am.requestAudioFocus(req)
            } else {
                @Suppress("DEPRECATION")
                am.requestAudioFocus(
                    listener,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN,
                )
            }
            Log.i(TAG, "wake: audio focus requested")
        } catch (e: Exception) {
            Log.w(TAG, "wake: audio focus request failed" + " ($e.javaClass.simpleName)")
        }
    }

    private fun releaseAudioFocus() {
        try {
            val am = audioManager
            if (am != null) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    focusRequest?.let { am.abandonAudioFocusRequest(it) }
                } else {
                    @Suppress("DEPRECATION")
                    focusListener?.let { am.abandonAudioFocus(it) }
                }
            }
        } catch (_: Exception) {
        }
        focusRequest = null
        focusListener = null
    }

    private fun startEngine() {
        try {
            val e = FlutterEngine(applicationContext)
            engine = e
            GeneratedPluginRegistrant.registerWith(e)
            val runnerChannel = MethodChannel(e.dartExecutor.binaryMessenger, RUNNER_CHANNEL)
            channel = runnerChannel
            runnerChannel.setMethodCallHandler { call, result ->
                handleRunnerCall(call, result)
            }
            EventChannel(e.dartExecutor.binaryMessenger, RUNNER_AUDIO_CHANNEL)
                .setStreamHandler(object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                        wakeSink = events
                    }

                    override fun onCancel(arguments: Any?) {
                        wakeSink = null
                        stopMic()
                    }
                })
            val entrypoint = DartExecutor.DartEntrypoint(
                FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                "wakeServiceMain",
            )
            e.dartExecutor.executeDartEntrypoint(entrypoint)
            Log.i(TAG, "wake: background Flutter engine started")
        } catch (e: Exception) {
            Log.e(TAG, "wake: background engine failed to start" + " ($e.javaClass.simpleName)")
        }
    }

    private fun handleRunnerCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                micWanted = true
                if (micPausedByFocus) {
                    result.success(true)
                } else {
                    result.success(startMic())
                }
            }
            "stop" -> {
                micWanted = false
                stopMic()
                result.success(true)
            }
            "configure" -> {
                val tag = call.argument<String>("language")?.trim()
                if (!tag.isNullOrEmpty()) language = tag
                ensureTts()
                result.success(true)
            }
            "playCue" -> {
                WakeCue.play()
                result.success(true)
            }
            "listen" -> listenForCommand(result)
            "speak" -> speakText(call.argument<String>("text") ?: "", result)
            "bringToFront" -> result.success(
                bringToFront(call.argument<String>("reason") ?: "")
            )
            "deviceAction" -> {
                val action = call.argument<String>("action") ?: ""
                val args = call.argument<Map<String, Any?>>("args") ?: emptyMap()
                result.success(deviceAction(action, args))
            }
            else -> result.notImplemented()
        }
    }

    private fun startMic(): Boolean {
        if (micWorker != null) return true
        if (micPausedByFocus || !WakeWordAudio.hasPermission(this)) return false
        val sink = wakeSink ?: return false
        val sampleRate = 16000
        val chunkShorts = 1280
        val minBuf = AudioRecord.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) {
            Log.e(TAG, "wake: no background microphone buffer")
            return false
        }
        val rec = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minBuf * 2,
            )
        } catch (e: Exception) {
            Log.e(TAG, "wake: cannot open background microphone" + " ($e.javaClass.simpleName)")
            return false
        }
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            Log.e(TAG, "wake: background recorder not initialized (${rec.state})")
            runCatching { rec.release() }
            return false
        }
        try {
            rec.startRecording()
        } catch (e: Exception) {
            Log.e(TAG, "wake: background startRecording refused" + " ($e.javaClass.simpleName)")
            runCatching { rec.release() }
            return false
        }
        micRecorder = rec
        val worker = Thread({ micLoop(rec, sink, chunkShorts, sampleRate) }, "nexus-wake-service-audio")
        worker.isDaemon = true
        micWorker = worker
        worker.start()
        Log.i(TAG, "wake: background audio loop running")
        return true
    }

    private fun stopMic() {
        micWorker = null
        val rec = micRecorder
        micRecorder = null
        runCatching { rec?.stop() }
        runCatching { rec?.release() }
    }

    private fun micLoop(
        rec: AudioRecord,
        sink: EventChannel.EventSink,
        chunkShorts: Int,
        sampleRate: Int,
    ) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        val shorts = ShortArray(chunkShorts)
        val bytes = ByteArray(chunkShorts * 2)
        try {
            while (
                micWorker === Thread.currentThread() &&
                !micPausedByFocus &&
                micWanted
            ) {
                val n = try {
                    rec.read(shorts, 0, shorts.size)
                } catch (e: Exception) {
                    Log.w(TAG, "wake: background mic read failed" + " ($e.javaClass.simpleName)")
                    break
                }
                if (n < 0) break
                if (n == 0) continue
                for (i in 0 until n) {
                    val s = shorts[i].toInt()
                    bytes[i * 2] = (s and 0xff).toByte()
                    bytes[i * 2 + 1] = ((s shr 8) and 0xff).toByte()
                }
                val payload = bytes.copyOf(n * 2)
                main.post {
                    if (!micWanted || micPausedByFocus) return@post
                    try {
                        sink.success(payload)
                    } catch (_: Exception) {
                    }
                }
            }
        } finally {
            if (micWorker === Thread.currentThread()) micWorker = null
            if (micRecorder === rec) micRecorder = null
            runCatching { rec.stop() }
            runCatching { rec.release() }
            Log.i(TAG, "wake: background microphone released (${sampleRate} Hz)")
        }
    }

    private fun listenForCommand(result: MethodChannel.Result) {
        if (!WakeWordAudio.hasPermission(this)) {
            result.success(null)
            return
        }
        if (!SpeechRecognizer.isRecognitionAvailable(this)) {
            result.success(null)
            return
        }
        main.post {
            finishListen(null)
            releaseRecognizer()
            val listener = object : RecognitionListener {
                override fun onReadyForSpeech(params: android.os.Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onError(error: Int) {
                    Log.w(TAG, "wake: background recognizer error $error")
                    finishListen(null)
                }
                override fun onResults(results: android.os.Bundle?) {
                    val heard = results
                        ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull()
                    finishListen(heard)
                }
                override fun onPartialResults(partialResults: android.os.Bundle?) {}
                override fun onEvent(eventType: Int, params: android.os.Bundle?) {}
            }
            pendingListen = result
            val rec = try {
                SpeechRecognizer.createSpeechRecognizer(this)
            } catch (e: Exception) {
                Log.w(TAG, "wake: background recognizer unavailable" + " ($e.javaClass.simpleName)")
                pendingListen = null
                result.success(null)
                return@post
            }
            recognizer = rec
            rec.setRecognitionListener(listener)
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(
                    RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                    RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
                )
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, language)
                putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, false)
            }
            try {
                rec.startListening(intent)
            } catch (e: Exception) {
                Log.w(TAG, "wake: background recognizer start failed" + " ($e.javaClass.simpleName)")
                finishListen(null)
            }
        }
    }

    private fun finishListen(text: String?) {
        val result = pendingListen
        pendingListen = null
        if (result != null) {
            releaseRecognizer()
            result.success(text)
        }
    }

    private fun releaseRecognizer() {
        val rec = recognizer
        recognizer = null
        if (rec != null) {
            runCatching { rec.cancel() }
            runCatching { rec.destroy() }
        }
    }

    private fun ensureTts() {
        if (tts != null) return
        try {
            tts = TextToSpeech(applicationContext) { status ->
                main.post {
                    val e = tts
                    if (status == TextToSpeech.SUCCESS && e != null) {
                        try {
                            e.language = Locale.forLanguageTag(language)
                        } catch (_: Exception) {
                        }
                        try {
                            e.setAudioAttributes(
                                AudioAttributes.Builder()
                                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                    .build()
                            )
                        } catch (_: Exception) {
                        }
                        ttsReady = true
                        val text = pendingSpeakText
                        val result = pendingSpeakResult
                        pendingSpeakText = null
                        pendingSpeakResult = null
                        if (text != null && result != null) {
                            val queued = e.speak(
                                text,
                                TextToSpeech.QUEUE_FLUSH,
                                null,
                                "nexus-bg-${System.currentTimeMillis()}",
                            )
                            result.success(queued != TextToSpeech.ERROR)
                        } else {
                            result?.success(true)
                        }
                    } else {
                        tts = null
                        ttsReady = false
                        pendingSpeakResult?.success(false)
                        pendingSpeakResult = null
                        pendingSpeakText = null
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "wake: background TTS unavailable" + " ($e.javaClass.simpleName)")
            tts = null
        }
    }

    private fun speakText(text: String, result: MethodChannel.Result) {
        if (text.isBlank()) {
            result.success(true)
            return
        }
        val e = tts
        if (e != null && ttsReady) {
            val queued = runCatching {
                e.speak(
                    text,
                    TextToSpeech.QUEUE_FLUSH,
                    null,
                    "nexus-bg-${System.currentTimeMillis()}",
                )
            }.getOrDefault(TextToSpeech.ERROR)
            result.success(queued != TextToSpeech.ERROR)
            return
        }
        pendingSpeakText = text
        pendingSpeakResult = result
        ensureTts()
    }

    private fun bringToFront(reason: String): Boolean {
        return try {
            val pm = getSystemService(PowerManager::class.java)
            @Suppress("DEPRECATION")
            val screen = pm.newWakeLock(
                PowerManager.FULL_WAKE_LOCK or
                    PowerManager.ACQUIRE_CAUSES_WAKEUP or
                    PowerManager.ON_AFTER_RELEASE,
                "Nexus:wake-screen",
            )
            screen.setReferenceCounted(false)
            screen.acquire(5000)
            val intent = packageManager.getLaunchIntentForPackage(packageName)
                ?.apply {
                    addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP
                    )
                }
                ?: return false
            WakeScreenHandoff.request(reason)
            startActivity(intent)
            Log.i(TAG, "wake: screen brought up")
            true
        } catch (e: Exception) {
            Log.w(TAG, "wake: could not bring Nexus forward" + " ($e.javaClass.simpleName)")
            false
        }
    }

    private fun deviceAction(action: String, args: Map<String, Any?>): Map<String, Any?> {
        return try {
            when (action) {
                "open_app" -> {
                    val query = args["query"]?.toString()?.trim().orEmpty()
                    val hint = args["hint"]?.toString()?.trim()
                    openApp(query, hint)
                }
                "set_alarm" -> {
                    val hour = (args["hour"] as? Number)?.toInt()
                    val minute = (args["minute"] as? Number)?.toInt()
                    setAlarm(hour, minute)
                }
                "set_timer" -> {
                    val seconds = (args["seconds"] as? Number)?.toInt()
                    setTimer(seconds)
                }
                "battery" -> batteryStatus()
                "alarmsStatus" -> alarmsStatus()
                else -> mapOf(
                    "ok" to false,
                    "message" to "Nexus needs the screen for that.",
                )
            }
        } catch (e: Exception) {
            Log.w(TAG, "wake: background action failed" + " ($e.javaClass.simpleName)")
            mapOf(
                "ok" to false,
                "message" to "The phone could not do that just now — try again.",
            )
        }
    }

    private fun openApp(query: String, hint: String?): Map<String, Any?> {
        if (query.isBlank()) {
            return mapOf("ok" to false, "message" to "What app should I open?")
        }
        val pm = packageManager
        if (!hint.isNullOrBlank()) {
            val direct = pm.getLaunchIntentForPackage(hint)
            if (direct != null) {
                startActivity(direct.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return mapOf("ok" to true, "message" to "Opened $query.")
            }
        }
        val main = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val matches = pm.queryIntentActivities(main, 0)
        val exact = matches.firstOrNull {
            it.loadLabel(pm).toString().equals(query, ignoreCase = true)
        }
        val partial = exact ?: matches.firstOrNull {
            it.loadLabel(pm).toString().contains(query, ignoreCase = true)
        }
        val match = partial
            ?: return mapOf(
                "ok" to false,
                "message" to "I could not find an app called \"$query\".",
            )
        val launch = Intent(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_LAUNCHER)
            .setClassName(match.activityInfo.packageName, match.activityInfo.name)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(launch)
        return mapOf(
            "ok" to true,
            "message" to "Opened ${match.loadLabel(pm)}.",
        )
    }

    private fun setAlarm(hour: Int?, minute: Int?): Map<String, Any?> {
        if (hour == null || minute == null) {
            return mapOf("ok" to false, "message" to "What time should the alarm be?")
        }
        val intent = Intent(AlarmClock.ACTION_SET_ALARM)
            .putExtra(AlarmClock.EXTRA_HOUR, hour)
            .putExtra(AlarmClock.EXTRA_MINUTES, minute)
            .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
        val hh = if (hour < 10) "0$hour" else hour.toString()
        val mm = if (minute < 10) "0$minute" else minute.toString()
        return mapOf("ok" to true, "message" to "Alarm set for $hh:$mm.")
    }

    private fun batteryStatus(): Map<String, Any?> {
        return try {
            val bm = getSystemService(BatteryManager::class.java)
            val level = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
            val sticky = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
            val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                status == BatteryManager.BATTERY_STATUS_FULL
            mapOf(
                "ok" to true,
                "message" to "Battery at $level%${if (charging) " — charging" else ""}.",
                "level" to level,
                "charging" to charging,
            )
        } catch (e: Exception) {
            Log.w(TAG, "wake: background battery failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I can't read the battery right now.")
        }
    }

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
            mapOf("ok" to true, "message" to "Your next alarm is at $hh:$mm $day.")
        } catch (e: Exception) {
            Log.w(TAG, "wake: background alarms failed" + " ($e.javaClass.simpleName)")
            mapOf("ok" to false, "message" to "I can't check your alarms right now.")
        }
    }

    private fun setTimer(seconds: Int?): Map<String, Any?> {
        if (seconds == null || seconds <= 0) {
            return mapOf("ok" to false, "message" to "How long should the timer be?")
        }
        val intent = Intent(AlarmClock.ACTION_SET_TIMER)
            .putExtra(AlarmClock.EXTRA_LENGTH, seconds)
            .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
        return mapOf("ok" to true, "message" to "Timer set for $seconds seconds.")
    }
}

/// Starts the wake service at boot only when TV turned background listening on.
class WakeWordBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }
        // Reminders are independent of the wake-word setting: re-arm every
        // pending reminder alarm after boot or an update.
        ReminderAlarms.rescheduleAll(context)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            // Android 14+ forbids a microphone foreground service started
            // from BOOT_COMPLETED or MY_PACKAGE_REPLACED. Do not ask: the
            // owner starts wake listening from the app after unlock.
            Log.i(WakeWordService.TAG, "wake: boot start skipped (Android 14+ platform rule)")
            return
        }
        if (!WakeWordPrefs.shouldStartOnBoot(context)) {
            Log.i(WakeWordService.TAG, "wake: boot start skipped (setting off)")
            return
        }
        Log.i(WakeWordService.TAG, "wake: starting after boot (setting on)")
        WakeWordService.start(context)
    }
}
