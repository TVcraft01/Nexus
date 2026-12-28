// The battery-optimization exemption Android needs for a microphone service
// that keeps running with the screen off. Samsung and Android 16 will kill a
// backgrounded microphone service unless Nexus is exempt; the first time TV
// turns background listening on, the app asks once with the system dialog and
// then points to the exact setting if it was declined.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;

class BatteryOptimization {
  static const MethodChannel _channel = MethodChannel(
    'dev.nexus.nexus/wake_background_service',
  );

  static bool get _noNativeService =>
      Platform.environment['FLUTTER_TEST'] == 'true';

  @visibleForTesting
  static Future<bool> Function()? requestOverride;
  @visibleForTesting
  static Future<bool> Function()? ignoringOverride;
  @visibleForTesting
  static Future<void> Function()? openSettingsOverride;

  /// True when Android already lets Nexus ignore battery optimization.
  static Future<bool> isIgnoring() async {
    final override = ignoringOverride;
    if (override != null) return override();
    if (_noNativeService) return false;
    try {
      return await _channel
              .invokeMethod<bool>('isIgnoringBatteryOptimizations')
              .timeout(const Duration(milliseconds: 500)) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Shows Android's one-time "allow to run without battery limits" dialog.
  /// Returns true when the request screen opened.
  static Future<bool> requestExemption() async {
    final override = requestOverride;
    if (override != null) return override();
    if (_noNativeService) return false;
    try {
      return await _channel
              .invokeMethod<bool>('requestBatteryExemption')
              .timeout(const Duration(milliseconds: 500)) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Fallback settings page for a phone that hides the direct request dialog.
  static Future<void> openSettings() async {
    final override = openSettingsOverride;
    if (override != null) return override();
    if (_noNativeService) return;
    try {
      await _channel
          .invokeMethod<void>('openBatterySettings')
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {
      // No native page: the app's own settings page is still available.
    }
  }
}
