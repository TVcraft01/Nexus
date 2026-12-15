// The location permission, asked once and answered honestly.
//
// A location reminder must fire with Nexus closed, which on both phones
// needs the strongest location grant the system offers ("Always" on iOS,
// "Allow all the time" on Android). The ask happens only when the user saves
// their first reminder, and the reason is said in one plain sentence before
// the system dialog. A denial is never retried in a loop and never silently
// worked around: the form shows why, and offers the system settings page.
import 'package:flutter/services.dart' show MethodChannel;

/// What came back from the one permission ask.
class LocationPermissionResult {
  const LocationPermissionResult({required this.granted, this.message});

  /// True only when Nexus may check the user's position with the app closed.
  final bool granted;

  /// The honest reason, set exactly when [granted] is false.
  final String? message;
}

class ReminderLocation {
  // Both methods are answered on the location channel by both phones (see
  // LocationReminders.kt and LocationReminders.swift). This used to point at
  // the device channel, where Android does not answer them, so the ask fell
  // through to silence and every grant read as a denial.
  static const _channel = MethodChannel('dev.nexus.nexus/location');

  /// The one sentence shown with the first reminder, before the system
  /// dialog: why the phone is about to ask.
  static const String reason =
      'Nexus uses your location to tell you when you arrive at a place you '
      'saved. It stays on this phone.';

  /// A test seam: widget tests set this to fake the system dialog.
  static Future<LocationPermissionResult> Function()? debugRequestOverride;

  /// Asks for location so it works with the app closed. Off a platform with
  /// no bridge this is silence, never a throw — the caller treats it as
  /// denied and says so.
  static Future<LocationPermissionResult> requestAlways() async {
    final override = debugRequestOverride;
    if (override != null) return override();
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'requestReminderLocation',
      );
      if (raw?['ok'] == true) {
        return const LocationPermissionResult(granted: true);
      }
      final permanently = raw?['permanentlyDenied'] == true;
      return LocationPermissionResult(
        granted: false,
        message: permanently
            ? 'Location is off for Nexus. Open Settings and set Location to '
                  '“Always” so it can tell when you arrive.'
            : 'Nexus needs “Always” location to tell when you arrive. '
                  'Turn it on in Settings; until then this reminder cannot '
                  'fire.',
      );
    } catch (_) {
      return const LocationPermissionResult(
        granted: false,
        message:
            'This device has no location service for Nexus to use, so '
            'location reminders cannot fire here.',
      );
    }
  }

  /// Opens this app's system settings page, where a denied permission is
  /// changed by hand. Best-effort and silent on failure.
  static Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod<void>('openAppSettings');
    } catch (_) {
      // No bridge — nothing to open.
    }
  }
}
