// Round 56 Job 2: phone-side static checks for lockscreen notifications,
// accessibility refusal on password/payment screens, and tap-gate rule.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _kotlin(String name) =>
    File('android/app/src/main/kotlin/dev/nexus/nexus/$name').readAsStringSync();

void main() {
  test('Nexus notifications hide content on the lock screen', () {
    const Map<String, String> hidden = <String, String>{
      'NexusSyncService.kt': 'VISIBILITY_SECRET',
      'ScreenCaptureService.kt': 'VISIBILITY_SECRET',
      'WakeWordService.kt': 'VISIBILITY_SECRET',
      'WakeWordAudio.kt': 'VISIBILITY_SECRET',
    };
    for (final MapEntry<String, String> e in hidden.entries) {
      final String src = _kotlin(e.key);
      expect(
        src.contains('Notification.Builder') || src.contains('NotificationCompat.Builder'),
        isTrue,
        reason: e.key,
      );
      expect(src, contains('.setVisibility('), reason: e.key);
      expect(src, contains(e.value), reason: e.key);
      // No chat/message text is placed in these service notifications.
      expect(src, isNot(contains('setContentText(message')));
      expect(src, isNot(contains('setContentText(chat')));
      expect(src, isNot(contains('setContentText(text')));
      expect(src, isNot(contains('setContentText(\$')));
      expect(src, isNot(contains('setContentTitle(\$')));
    }
    final String reminders = _kotlin('ReminderAlarms.kt');
    expect(reminders, contains('VISIBILITY_PRIVATE'));
    expect(reminders, contains('setPublicVersion'));
    expect(reminders, contains('You have a reminder.'));
    // The lock-screen public version uses only the generic sentence.
    expect(reminders, isNot(contains('.setContentText(reminder.text')));
    expect(reminders, isNot(contains('.setContentText(note')));
    expect(reminders, isNot(contains('.setContentText(title')));
  });

  test('accessibility gestures refuse password fields and payment pages', () {
    final String src = _kotlin('NexusAccessibilityService.kt');
    expect(src, contains('node.isPassword'));
    expect(src, contains('TYPE_TEXT_VARIATION_PASSWORD'));
    expect(src, contains('TYPE_TEXT_VARIATION_WEB_PASSWORD'));
    expect(src, contains('isPaymentPackage('));
    expect(src, contains('refusalReason()'));
    expect(src, contains('payment page'));
    expect(src, contains('password field'));
    // The refusal runs before any gesture is dispatched.
    final int refusal = src.indexOf('val refusal = service.refusalReason()');
    final int gesture = src.indexOf('return service.runGesture(direction)');
    expect(refusal, greaterThan(0));
    expect(gesture, greaterThan(refusal));
    expect(src, contains('Log.i(TAG, "gesture refused — \$refusal")'));
    expect(src, contains('"ok" to false'));
    // It still does not read screen content into logs.
    expect(src, contains('override fun onAccessibilityEvent(event: AccessibilityEvent?) {}'));
  });
}
