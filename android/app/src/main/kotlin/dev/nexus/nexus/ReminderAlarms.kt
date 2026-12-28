package dev.nexus.nexus

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

/**
 * The reminder's second half on Android: exact alarms plus the notification
 * they ring.
 *
 * Dart's engine timer only runs while the app is open. Every pending
 * reminder is therefore also handed here as an exact AlarmManager alarm, so
 * a reminder set at noon still rings at 6pm when Nexus spent the afternoon
 * closed. The pending list is saved in SharedPreferences so a reboot can arm
 * every unspent alarm again — the alarm receiver posts the notification and
 * forgets the saved entry. The Dart engine marks the reminder spent on its
 * next run and says it in the thread.
 *
 * Channel: `dev.nexus.nexus/reminders` (see `lib/core/reminder_alarms.dart`):
 * - `scheduleReminder {id, notificationId, text, triggerAtMillis}`
 * - `cancelReminder {id, notificationId}`
 * - `showReminderNotification {id, notificationId, text}`
 *
 * Saved entries, alarms and notifications are keyed by the reminder **id**
 * as well as the pinned DJB2 notification id. Two different ids can collide
 * in 31 bits; the id keeps their prefs entries, PendingIntents and
 * notifications separate so one reminder can never overwrite the other.
 * Everything here is best-effort: a denied exact-alarm permission falls back
 * to an inexact window, and every failure is a log line — the in-app timer is
 * always the fallback.
 */
class ReminderAlarms(private val activity: MainActivity) {
    private val TAG = "NexusReminders"

    companion object {
        const val ACTION_REMIND = "dev.nexus.nexus.REMINDER_FIRED"
        const val CHANNEL_ID = "nexus-reminders"
        const val PREFS = "nexus_reminders"
        const val SHOWN_PREFS = "nexus_reminders_shown"
        const val ID_KEY_PREFIX = "id:"

        /// Storage key for a reminder. Older builds stored entries under the
        /// numeric notification id; `loadReminder` and `rescheduleAll` still
        /// read and migrate those.
        private fun storageKey(id: String, notificationId: Int): String =
            if (id.isNotEmpty()) ID_KEY_PREFIX + id else notificationId.toString()

        private fun shownKey(id: String, notificationId: Int): String =
            if (id.isNotEmpty()) ID_KEY_PREFIX + id else notificationId.toString()

        /// A new alarm carries a data URI that names the reminder id and the
        /// notification id. Check both against the extras so a crafted intent
        /// cannot fire another reminder by borrowing its data URI. Legacy
        /// alarms with no data URI are still allowed for migration.
        internal fun dataMatches(
            intent: Intent,
            id: String,
            notificationId: Int,
        ): Boolean {
            val data = intent.data ?: return true
            if (data.scheme != "nexus" || data.host != "reminder-alarm") {
                return false
            }
            val segments = data.pathSegments
            val uriNotificationId = segments.lastOrNull()?.toIntOrNull()
                ?: return false
            if (uriNotificationId != notificationId) return false
            val uriId = if (segments.size >= 2) {
                segments.dropLast(1).joinToString("/")
            } else {
                ""
            }
            return uriId == id
        }

        internal fun markShown(
            context: Context,
            id: String,
            notificationId: Int,
        ) {
            try {
                context.getSharedPreferences(SHOWN_PREFS, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(shownKey(id, notificationId), true)
                    .apply()
            } catch (_: Exception) {}
        }

        private fun isShown(
            context: Context,
            id: String,
            notificationId: Int,
        ): Boolean {
            return try {
                context.getSharedPreferences(SHOWN_PREFS, Context.MODE_PRIVATE)
                    .getBoolean(shownKey(id, notificationId), false)
            } catch (_: Exception) {
                false
            }
        }

        private fun clearShown(
            context: Context,
            id: String,
            notificationId: Int,
        ) {
            try {
                context.getSharedPreferences(SHOWN_PREFS, Context.MODE_PRIVATE)
                    .edit()
                    .remove(shownKey(id, notificationId))
                    .apply()
            } catch (_: Exception) {}
        }

        private fun remember(
            context: Context,
            notificationId: Int,
            id: String,
            text: String,
            triggerAtMillis: Long,
        ) {
            try {
                val obj = JSONObject()
                    .put("id", id)
                    .put("text", text)
                    .put("trigger", triggerAtMillis)
                    .put("notificationId", notificationId)
                context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                    .edit()
                    .putString(storageKey(id, notificationId), obj.toString())
                    .apply()
            } catch (e: Exception) {
                Log.w("NexusReminders", "remember failed: ${e.javaClass.simpleName}")
            }
        }

        /// Removes the saved entry for a reminder. Also removes a legacy
        /// numeric-key entry for the same notification id.
        fun forget(context: Context, id: String, notificationId: Int) {
            try {
                val prefs =
                    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                val edit = prefs.edit()
                if (id.isNotEmpty()) edit.remove(ID_KEY_PREFIX + id)
                val legacyKey = notificationId.toString()
                val legacy = prefs.getString(legacyKey, null)
                if (legacy != null) {
                    val savedId = try {
                        JSONObject(legacy).optString("id", "")
                    } catch (_: Exception) {
                        ""
                    }
                    if (id.isEmpty() || savedId.isEmpty() || savedId == id) {
                        edit.remove(legacyKey)
                    }
                }
                edit.apply()
            } catch (_: Exception) {}
        }

        /// The saved id and private text for one alarm. The alarm intent
        /// carries no private text: it is read here when the alarm fires, so
        /// nothing private appears in the system alarm dump.
        fun loadReminder(
            context: Context,
            id: String,
            notificationId: Int,
        ): Pair<String, String>? {
            return try {
                val prefs =
                    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                val direct =
                    if (id.isNotEmpty()) prefs.getString(ID_KEY_PREFIX + id, null)
                    else null
                val raw = direct ?: prefs.getString(notificationId.toString(), null)
                    ?: return null
                val obj = JSONObject(raw)
                val savedId = obj.optString("id", "")
                val text = obj.optString("text", "")
                if (text.isEmpty()) return null
                if (id.isNotEmpty() && savedId.isNotEmpty() && savedId != id) {
                    return null
                }
                savedId to text
            } catch (_: Exception) {
                null
            }
        }

        private fun alarmIntent(
            context: Context,
            notificationId: Int,
            id: String,
        ): PendingIntent {
            val intent = Intent(context, ReminderReceiver::class.java).apply {
                action = ACTION_REMIND
                // Data makes the PendingIntent unique by reminder id even
                // when two ids collide in the 31-bit notification id.
                data = Uri.parse(
                    "nexus://reminder-alarm/${Uri.encode(id)}/$notificationId",
                )
                putExtra("id", id)
                putExtra("notificationId", notificationId)
            }
            return PendingIntent.getBroadcast(
                context,
                notificationId,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun legacyAlarmIntent(
            context: Context,
            notificationId: Int,
        ): PendingIntent {
            val intent = Intent(context, ReminderReceiver::class.java).apply {
                action = ACTION_REMIND
                putExtra("notificationId", notificationId)
            }
            return PendingIntent.getBroadcast(
                context,
                notificationId,
                intent,
                PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun cancelAlarm(
            context: Context,
            notificationId: Int,
            id: String,
        ) {
            try {
                val manager =
                    context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
                manager.cancel(alarmIntent(context, notificationId, id))
                // Also drop an alarm armed by a build that had no data URI.
                legacyAlarmIntent(context, notificationId)?.let {
                    manager.cancel(it)
                    it.cancel()
                }
            } catch (_: Exception) {}
        }

        /// Removes saved entries for the same reminder id (including under an
        /// older notification id) and cancels their alarms, so two alarms can
        /// never fire for one reminder. Different ids that collide in the
        /// notification hash are left alone.
        private fun cancelOtherIds(
            context: Context,
            id: String,
            keepNotificationId: Int,
        ) {
            if (id.isEmpty()) return
            try {
                val prefs =
                    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                for ((key, raw) in prefs.all.toMap()) {
                    val obj = try {
                        JSONObject(raw as? String ?: continue)
                    } catch (_: Exception) {
                        continue
                    }
                    val savedId = obj.optString("id", "")
                    if (savedId != id) continue
                    val savedNotificationId =
                        obj.optInt("notificationId", key.toIntOrNull() ?: 0)
                    prefs.edit().remove(key).apply()
                    if (savedNotificationId != 0) {
                        cancelAlarm(context, savedNotificationId, id)
                    }
                    clearShown(context, savedId, savedNotificationId)
                }
                // The caller is replacing keepNotificationId with this id too.
                cancelAlarm(context, keepNotificationId, id)
            } catch (_: Exception) {}
        }

        private fun scheduleAlarm(
            context: Context,
            notificationId: Int,
            id: String,
            triggerAtMillis: Long,
        ) {
            val manager =
                context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val pending = alarmIntent(context, notificationId, id)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    !manager.canScheduleExactAlarms()
                ) {
                    // No exact-alarm permission: an inexact window still
                    // rings, just not guaranteed to the minute.
                    manager.setAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        triggerAtMillis,
                        pending,
                    )
                } else {
                    manager.setExactAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        triggerAtMillis,
                        pending,
                    )
                }
            } else {
                @Suppress("DEPRECATION")
                manager.setExact(
                    AlarmManager.RTC_WAKEUP,
                    triggerAtMillis,
                    pending,
                )
            }
        }

        /// Re-arms every saved reminder after boot or an app update. A
        /// reminder whose minute passed while the phone was off rings once
        /// now and is forgotten, instead of being lost or ringing twice.
        fun rescheduleAll(context: Context) {
            try {
                val prefs =
                    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                val now = System.currentTimeMillis()
                for ((key, raw) in prefs.all.toMap()) {
                    val obj = try {
                        JSONObject(raw as? String ?: continue)
                    } catch (_: Exception) {
                        prefs.edit().remove(key).apply()
                        continue
                    }
                    val id = obj.optString("id", "")
                    val notificationId =
                        obj.optInt("notificationId", key.toIntOrNull() ?: 0)
                    val text = obj.optString("text", "")
                    val trigger = obj.optLong("trigger", 0L)
                    if (text.isEmpty() || trigger <= 0L || notificationId == 0) {
                        prefs.edit().remove(key).apply()
                        continue
                    }
                    val targetKey = storageKey(id, notificationId)
                    try {
                        if (trigger <= now + 500L) {
                            ReminderReceiver.showNotification(
                                context,
                                notificationId,
                                text,
                                reminderId = id,
                            )
                            prefs.edit().remove(key).apply()
                        } else {
                            // Drop any older intent (which may still carry a
                            // text extra from an earlier build) before arming
                            // the clean one.
                            cancelAlarm(context, notificationId, id)
                            scheduleAlarm(
                                context,
                                notificationId,
                                id,
                                trigger,
                            )
                            if (key != targetKey) {
                                obj.put("notificationId", notificationId)
                                prefs.edit()
                                    .putString(targetKey, obj.toString())
                                    .remove(key)
                                    .apply()
                            }
                        }
                    } catch (e: Exception) {
                        Log.w("NexusReminders", "reschedule failed: ${e.javaClass.simpleName}")
                    }
                }
            } catch (e: Exception) {
                Log.w("NexusReminders", "rescheduleAll failed: ${e.javaClass.simpleName}")
            }
        }
    }

    fun registerChannels(method: MethodChannel) {
        method.setMethodCallHandler { call, result ->
            when (call.method) {
                "scheduleReminder" -> {
                    schedule(
                        id = call.argument<String>("id") ?: "",
                        notificationId = call.argument<Int>("notificationId") ?: 0,
                        text = call.argument<String>("text") ?: "",
                        triggerAtMillis = call.argument<Long>("triggerAtMillis")
                            ?: call.argument<Int>("triggerAtMillis")?.toLong()
                            ?: 0L,
                    )
                    result.success(null)
                }
                "cancelReminder" -> {
                    cancel(
                        call.argument<String>("id") ?: "",
                        call.argument<Int>("notificationId"),
                    )
                    result.success(null)
                }
                "showReminderNotification" -> {
                    val notificationId = call.argument<Int>("notificationId") ?: 0
                    val id = call.argument<String>("id") ?: ""
                    // Dart marks this reminder spent; its pending alarm entry
                    // must not ring again after a later reboot.
                    forget(activity, id, notificationId)
                    cancelAlarm(activity, notificationId, id)
                    // The exact alarm already posted this reminder (and the
                    // user may have tapped it): never post it a second time.
                    if (!isShown(activity, id, notificationId)) {
                        ReminderReceiver.showNotification(
                            activity,
                            notificationId,
                            call.argument<String>("text") ?: "",
                            reminderId = id,
                        )
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun schedule(
        id: String,
        notificationId: Int,
        text: String,
        triggerAtMillis: Long,
    ) {
        // A reminder already due is fired by Dart's engine now; never write
        // native state or arm a past alarm that would ring a second time.
        // Drop any older saved entry/alarm for this id so a moved-up reminder
        // cannot leave the previous text or time behind in prefs.
        if (text.isEmpty() || triggerAtMillis <= 0L ||
            triggerAtMillis <= System.currentTimeMillis() + 500L
        ) {
            cancelOtherIds(activity, id, notificationId)
            clearShown(activity, id, notificationId)
            return
        }
        try {
            cancelOtherIds(activity, id, notificationId)
            remember(activity, notificationId, id, text, triggerAtMillis)
            clearShown(activity, id, notificationId)
            scheduleAlarm(activity, notificationId, id, triggerAtMillis)
        } catch (e: Exception) {
            Log.w(TAG, "schedule failed: ${e.javaClass.simpleName}")
        }
    }

    /// Cancels every alarm and saved entry for the notification id and for
    /// any entry whose saved reminder id matches. Both are checked because an
    /// older caller may send only the id; the exact alarm must still go.
    private fun cancel(id: String, notificationId: Int?) {
        try {
            val targets = mutableSetOf<Pair<String, Int>>()
            if (notificationId != null) targets.add(id to notificationId)
            if (id.isNotEmpty()) {
                val prefs =
                    activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                for ((key, raw) in prefs.all.toMap()) {
                    val obj = try {
                        JSONObject(raw as? String ?: continue)
                    } catch (_: Exception) {
                        continue
                    }
                    val savedId = obj.optString("id", "")
                    if (savedId == id) {
                        val savedNotificationId =
                            obj.optInt("notificationId", key.toIntOrNull() ?: 0)
                        if (savedNotificationId != 0) {
                            targets.add(savedId to savedNotificationId)
                        }
                    }
                }
            }
            for (target in targets) {
                val targetId = target.first
                val targetNotificationId = target.second
                forget(activity, targetId, targetNotificationId)
                clearShown(activity, targetId, targetNotificationId)
                cancelAlarm(activity, targetNotificationId, targetId)
                // Do not dismiss the notification here: cancel is also sent
                // right after an in-app fire, and the notification must stay.
            }
        } catch (e: Exception) {
            Log.w(TAG, "cancel failed: ${e.javaClass.simpleName}")
        }
    }
}

/**
 * Fires when a reminder alarm goes off — including while the app is
 * closed — and posts the notification. The Dart engine marks the reminder
 * spent on its next run; this side never touches the store.
 */
class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ReminderAlarms.ACTION_REMIND) return
        val notificationId = intent.getIntExtra("notificationId", 0)
        val intentId = intent.getStringExtra("id").orEmpty()
        if (!ReminderAlarms.dataMatches(intent, intentId, notificationId)) return
        // Private text lives only in app storage, never in the alarm intent.
        val saved =
            ReminderAlarms.loadReminder(context, intentId, notificationId)
                ?: return
        val savedId = saved.first
        val text = saved.second
        if (intentId.isNotEmpty() && savedId.isNotEmpty() && intentId != savedId) {
            return
        }
        val reminderId = intentId.ifEmpty { savedId }
        ReminderAlarms.forget(context, reminderId, notificationId)
        showNotification(
            context,
            notificationId,
            text,
            reminderId = reminderId,
        )
    }

    companion object {
        private const val TAG = "NexusReminders"

        fun showNotification(
            context: Context,
            notificationId: Int,
            text: String,
            reminderId: String = "",
        ) {
            if (text.isEmpty()) return
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val manager =
                        context.getSystemService(NotificationManager::class.java)
                    manager.createNotificationChannel(
                        NotificationChannel(
                            ReminderAlarms.CHANNEL_ID,
                            "Reminders",
                            NotificationManager.IMPORTANCE_HIGH,
                        ).apply {
                            description = "Reminders you asked Nexus to ring."
                        },
                    )
                }
                val tag = reminderId.ifEmpty { notificationId.toString() }
                val openIntent = Intent(context, MainActivity::class.java).apply {
                    flags =
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP
                    data = Uri.parse("nexus://reminder-tap/${Uri.encode(tag)}")
                    if (reminderId.isNotEmpty()) {
                        putExtra("nexus_reminder_id", reminderId)
                    }
                }
                val open = PendingIntent.getActivity(
                    context,
                    notificationId,
                    openIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or
                        PendingIntent.FLAG_IMMUTABLE,
                )
                // Devices that allow private notification content on the
                // lock screen showed the reminder text even with
                // VISIBILITY_PRIVATE plus a public version. Keep the
                // notification itself generic on every screen; tapping opens
                // Nexus where the reminder note lives.
                val generic = "You have a reminder."
                val builder =
                    Notification.Builder(context, ReminderAlarms.CHANNEL_ID)
                        .setContentTitle("Reminder")
                        .setContentText(generic)
                        .setSmallIcon(android.R.drawable.ic_popup_reminder)
                        .setContentIntent(open)
                        .setAutoCancel(true)
                        .setVisibility(Notification.VISIBILITY_PRIVATE)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                    builder.setPublicVersion(
                        Notification.Builder(context, ReminderAlarms.CHANNEL_ID)
                            .setContentTitle("Reminder")
                            .setContentText(generic)
                            .setSmallIcon(android.R.drawable.ic_popup_reminder)
                            .setContentIntent(open)
                            .setAutoCancel(true)
                            .setVisibility(Notification.VISIBILITY_PUBLIC)
                            .build(),
                    )
                }
                val notification: Notification = builder.build()
                val manager =
                    context.getSystemService(Context.NOTIFICATION_SERVICE) as
                        NotificationManager
                // The tag keeps two reminders with colliding hash ids from
                // replacing each other in the shade.
                manager.notify(tag, notificationId, notification)
                ReminderAlarms.markShown(
                    context,
                    reminderId,
                    notificationId,
                )
            } catch (e: Exception) {
                Log.w(TAG, "notify failed: ${e.javaClass.simpleName}")
            }
        }

        fun dismiss(
            context: Context,
            notificationId: Int,
            reminderId: String = "",
        ) {
            try {
                val manager =
                    context.getSystemService(Context.NOTIFICATION_SERVICE) as
                        NotificationManager
                val tag = reminderId.ifEmpty { notificationId.toString() }
                manager.cancel(tag, notificationId)
            } catch (e: Exception) {
                Log.w(TAG, "dismiss failed: ${e.javaClass.simpleName}")
            }
        }
    }
}
