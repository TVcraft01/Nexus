// The reminder's second half: firing when the app is not looking.
//
// The engine's own timer covers the app-open case (a 15-second tick). This
// bridge covers the rest on both phones: every pending reminder is also handed
// to the phone's own scheduler — AlarmManager on Android, the notification
// centre on the iPhone — so a reminder set at noon still rings at 6pm when
// Nexus spent the afternoon closed. The phone posts that notification itself;
// by the time Dart runs again the moment has passed, and the engine's startup
// check then only marks the reminder spent and says it in the thread.
//
// Both halves answer one channel, `dev.nexus.nexus/reminders`:
// - `scheduleReminder {id, notificationId, text, triggerAtMillis}`
// - `cancelReminder {id, notificationId}`
// - `showReminderNotification {id, notificationId, text}`
//
// The iPhone adds three more, because iOS shows no notification until the
// person says yes:
// - `reminderPermission` → the notification status as a word
// - `requestReminderPermission` → shows the system question, answers a bool
// - `openNotificationSettings` → the Nexus page in the iPhone's Settings
//
// Every call is best-effort and silent when there is no bridge: no channel, no
// permission, no alarm, and the engine's timer is the whole story.
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;

import 'reminders.dart';

/// What this phone says about showing notifications for Nexus.
enum ReminderPermission {
  /// Notifications are allowed: a reminder rings with the app closed.
  granted,

  /// The person said no. Only the phone's own Settings can change it now.
  denied,

  /// Never asked. Asking shows the system question once.
  notAsked,

  /// The phone did not answer — a build without the bridge, or a test with no
  /// channel mock.
  unknown;

  /// Whether a reminder is known to ring with Nexus closed.
  bool get canRing => this == ReminderPermission.granted;
}

/// Schedules reminders on the phone's own clock and posts the notifications
/// they ring, through the `dev.nexus.nexus/reminders` channel (see
/// `ReminderAlarms.kt` on Android and `ReminderBridge` in
/// `ios/Runner/AppDelegate.swift`).
class ReminderAlarms {
  ReminderAlarms({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('dev.nexus.nexus/reminders');

  final MethodChannel _channel;

  /// The user's own switch, set by the shell from the store. Null is a build
  /// with no store, where the answer is "on".
  static bool Function()? gate;

  /// Whether reminders may ring here at all.
  static bool get enabled => gate?.call() ?? true;

  /// Whether this system asks before it shows a notification. Only the iPhone
  /// does: Android asks for the permission through the OS when the alarm rings,
  /// so nothing on Android changes here.
  static bool get asksForPermission =>
      defaultTargetPlatform == TargetPlatform.iOS;

  /// Reminder ids synced to the phone's scheduler. Sync is idempotent:
  /// scheduling the same id replaces its alarm, and ids that left the pending
  /// set are cancelled so a deleted reminder cannot ring.
  final Set<String> _synced = {};

  /// One stable notification id per reminder, shared by the alarm receiver
  /// and the in-app post — computed in Dart so both sides agree without a
  /// round trip. Android posts under this number; iOS posts under the id.
  static int notificationId(String id) => id.hashCode & 0x7fffffff;

  /// Hands every pending reminder to the phone's scheduler and cancels alarms
  /// whose reminders are gone or spent. Called on every engine change and at
  /// startup; each schedule replaces the previous one for that id.
  Future<void> sync(Iterable<Reminder> reminders) async {
    // Switched off: the phone's own alarms are cleared, and nothing new is
    // scheduled. A reminder that still rang after the switch was turned off
    // would be the switch lying about what it does.
    if (!enabled) {
      for (final String id in _synced.toList()) {
        _synced.remove(id);
        await _call('cancelReminder', {
          'id': id,
          'notificationId': notificationId(id),
        });
      }
      return;
    }
    final pending = <String, Reminder>{};
    for (final reminder in reminders) {
      if (!reminder.fired) pending[reminder.id] = reminder;
    }
    for (final id in _synced.toList()) {
      if (!pending.containsKey(id)) {
        _synced.remove(id);
        await _call('cancelReminder', {
          'id': id,
          'notificationId': notificationId(id),
        });
      }
    }
    for (final reminder in pending.values) {
      _synced.add(reminder.id);
      await _call('scheduleReminder', {
        'id': reminder.id,
        'notificationId': notificationId(reminder.id),
        'text': reminder.text,
        'triggerAtMillis': reminder.dueAt.millisecondsSinceEpoch,
      });
    }
  }

  /// Posts the reminder notification now — the in-app half of the fire,
  /// beside the thread message. Same id the alarm would post under.
  Future<void> notifyNow(Reminder reminder) async {
    await _call('showReminderNotification', {
      'id': reminder.id,
      'notificationId': notificationId(reminder.id),
      'text': reminder.text,
    });
  }

  /// Whether a reminder can ring with Nexus closed. Every system except the
  /// iPhone answers [ReminderPermission.granted] without touching the channel,
  /// so a reminder there behaves exactly as it did before.
  Future<ReminderPermission> permission() async {
    if (!asksForPermission) return ReminderPermission.granted;
    try {
      final answer = await _channel.invokeMethod<String>('reminderPermission');
      return switch (answer) {
        'granted' => ReminderPermission.granted,
        'denied' => ReminderPermission.denied,
        'notDetermined' => ReminderPermission.notAsked,
        _ => ReminderPermission.unknown,
      };
    } catch (_) {
      return ReminderPermission.unknown;
    }
  }

  /// Shows the iPhone's own question, once. True when notifications are on
  /// after it; true everywhere else, where there is nothing to ask.
  Future<bool> requestPermission() async {
    if (!asksForPermission) return true;
    try {
      final answer = await _channel.invokeMethod<bool>(
        'requestReminderPermission',
      );
      return answer ?? false;
    } catch (_) {
      return false;
    }
  }

  /// The Nexus page in the iPhone's Settings, where the switch lives after a
  /// "no". Silent on every other system.
  Future<void> openNotificationSettings() async {
    if (!asksForPermission) return;
    await _call('openNotificationSettings', const <String, dynamic>{});
  }

  /// Forgets everything without touching the platform: the engine was
  /// disposed (tests, logout) and no alarm state may linger past it.
  void reset() => _synced.clear();

  /// One guarded channel call. A missing channel (desktop, tests without a
  /// mock) or a denied permission is silence, never a throw — the engine's
  /// timer still fires while the app is open.
  Future<void> _call(String method, Map<String, dynamic> args) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {
      // No bridge, no alarm — the in-app timer is the fallback.
    }
  }
}
