// Whether the phone is locked right now. A peer request that would otherwise
// run on its own must wait for the owner while the screen is locked.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;

class DeviceLock {
  const DeviceLock._();

  static const MethodChannel _channel = MethodChannel('dev.nexus.nexus/device');

  /// Test seam: null asks the platform.
  @visibleForTesting
  static Future<bool> Function()? override;

  static Future<bool> isLocked() async {
    final Future<bool> Function()? fake = override;
    if (fake != null) return fake();
    if (!Platform.isAndroid) return false;
    try {
      // Fail closed: if the platform cannot answer, wait for the owner.
      return await _channel.invokeMethod<bool>('deviceLocked') ?? true;
    } catch (_) {
      return true;
    }
  }
}
