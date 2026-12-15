package dev.nexus.nexus

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.provider.AlarmClock
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import java.util.Locale

/**
 * Stops a running Clock app timer through the Clock's own notification action.
 *
 * Android's public AlarmClock intents can start a timer and dismiss finished
 * ones, but no API lists or cancels a timer that is still counting down. The
 * Clock app's ongoing notification carries its own Cancel button, so with the
 * user's Notification access Nexus presses that button and waits for the timer
 * notification to disappear. Only that disappearance counts as stopped; a
 * PendingIntent that was merely accepted does not.
 */
class ClockTimerListener : NotificationListenerService() {
    companion object {
        private const val TAG = "NexusClockTimer"
        private const val VERIFY_MS = 3_000L

        // OEM clock packages whose timers Nexus may stop. The package that
        // answers SHOW_TIMERS is added at call time too, so other OEMs work.
        private val CLOCK_PACKAGES = setOf(
            "com.sec.android.app.clockpackage",
            "com.google.android.deskclock",
            "com.android.deskclock",
            "com.oneplus.deskclock",
            "com.oplus.alarmclock",
            "com.coloros.alarmclock",
            "com.miui.clock",
        )

        @Volatile
        private var instance: ClockTimerListener? = null

        fun component(context: Context): ComponentName =
            ComponentName(context, ClockTimerListener::class.java)

        /// True when the user turned on Notification access for Nexus.
        fun hasAccess(context: Context): Boolean {
            val enabled = try {
                Settings.Secure.getString(
                    context.contentResolver,
                    "enabled_notification_listeners",
                )
            } catch (_: Exception) {
                null
            }
            if (enabled.isNullOrBlank()) return false
            val expected = component(context)
            return enabled.split(':').any { entry ->
                ComponentName.unflattenFromString(entry) == expected
            }
        }

        data class StopResult(
            val stopped: Int,
            val hadTimer: Boolean,
            val error: String?,
        )

        /// Presses the Clock timer's Cancel action and checks that it went.
        /// Call from a background thread: the verification waits up to 3 s.
        fun stopClockTimers(context: Context, scope: String = "all"): StopResult {
            if (!hasAccess(context)) return StopResult(0, false, "permission")
            var service = instance
            if (service == null) {
                try {
                    NotificationListenerService.requestRebind(component(context))
                    val until = SystemClock.elapsedRealtime() + 1_200L
                    while (service == null && SystemClock.elapsedRealtime() < until) {
                        Thread.sleep(50)
                        service = instance
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "rebind failed: ${e.message}")
                }
            }
            val listener = service ?: return StopResult(0, false, "not_ready")
            return try {
                listener.stopTimers(context, scope)
            } catch (e: Exception) {
                Log.w(TAG, "timer stop failed: ${e.message}")
                StopResult(0, false, "unavailable")
            }
        }
    }

    override fun onListenerConnected() {
        instance = this
    }

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun stopTimers(context: Context, scope: String): StopResult {
        val active = try {
            activeNotifications ?: emptyArray()
        } catch (e: Exception) {
            Log.w(TAG, "active notifications unavailable: ${e.message}")
            return StopResult(0, false, "unavailable")
        }
        val clockPackages = clockPackages(context)
        val timers = active.filter { sbn -> isTimerNotification(context, sbn, clockPackages) }
        val cancellable = timers.mapNotNull { sbn ->
            cancelActionIndex(sbn.notification)?.let { index -> sbn to index }
        }
        if (cancellable.isEmpty()) {
            return StopResult(0, timers.isNotEmpty(), null)
        }
        val targets = if (scope == "next") {
            listOf(cancellable.minByOrNull { it.first.postTime }!!)
        } else {
            cancellable
        }
        var stopped = 0
        for ((sbn, index) in targets) {
            val action = sbn.notification.actions?.getOrNull(index) ?: continue
            val key = sbn.key
            try {
                action.actionIntent.send()
            } catch (e: Exception) {
                Log.w(TAG, "timer Cancel action failed: ${e.message}")
                continue
            }
            // The press is only a request. The timer has really stopped when
            // the Clock's notification for it is gone.
            val until = SystemClock.elapsedRealtime() + VERIFY_MS
            while (SystemClock.elapsedRealtime() < until) {
                val stillThere = try {
                    activeNotifications?.any { it.key == key } == true
                } catch (_: Exception) {
                    true
                }
                if (!stillThere) {
                    stopped++
                    break
                }
                Thread.sleep(100)
            }
        }
        return StopResult(stopped, timers.isNotEmpty(), null)
    }

    private fun clockPackages(context: Context): Set<String> {
        val resolved = try {
            context.packageManager.resolveActivity(
                Intent(AlarmClock.ACTION_SHOW_TIMERS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                0,
            )?.activityInfo?.packageName
        } catch (_: Exception) {
            null
        }
        return if (resolved == null) CLOCK_PACKAGES else CLOCK_PACKAGES + resolved
    }

    private fun isTimerNotification(
        context: Context,
        sbn: StatusBarNotification,
        clockPackages: Set<String>,
    ): Boolean {
        if (sbn.packageName == context.packageName) return false
        if (sbn.packageName !in clockPackages) return false
        val notification = sbn.notification
        if (notification.flags and Notification.FLAG_GROUP_SUMMARY != 0) return false
        val extras = notification.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        val channel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            notification.channelId.orEmpty()
        } else {
            ""
        }
        return channel.contains("timer", ignoreCase = true) ||
            title.contains("timer", ignoreCase = true) ||
            text.contains("timer", ignoreCase = true)
    }

    /// The Clock notification's own Cancel/Stop/Dismiss button. Pause and
    /// +1 min are never selected.
    private fun cancelActionIndex(notification: Notification): Int? {
        val actions = notification.actions ?: return null
        for ((index, action) in actions.withIndex()) {
            val title = action.title?.toString()?.trim()?.lowercase(Locale.ROOT).orEmpty()
            if (
                title == "cancel" ||
                title == "stop" ||
                title == "dismiss" ||
                title == "delete" ||
                title == "clear" ||
                title == "end" ||
                title.startsWith("cancel ") ||
                title.startsWith("stop ") ||
                title.startsWith("dismiss ")
            ) {
                return index
            }
        }
        return null
    }
}
