// Clipboard writes that mark private text as sensitive for Android.
//
// Android hides a clip marked with ClipDescription.EXTRA_IS_SENSITIVE from
// keyboard suggestions and clipboard previews. Flutter's Clipboard.setData
// does not set that flag. On Android a failed sensitive write is refused: it
// must never fall back to a plain clip, because that would silently drop the
// privacy mark. Off Android (desktop, widget tests) the standard Flutter call
// is the fallback.
import 'dart:io' show Platform;

import 'package:flutter/services.dart' show Clipboard, ClipboardData, MethodChannel;

class NexusClipboard {
  const NexusClipboard._();

  static const MethodChannel _channel = MethodChannel(
    'dev.nexus.nexus/clipboard',
  );

  /// Test seam: the same channel the app uses.
  static MethodChannel get debugChannel => _channel;

  /// Test seam: exercise the Android channel on a desktop test host.
  static bool debugUseNativeChannel = false;

  /// Copies [text], asking Android to mark it sensitive. Returns true only
  /// when the copy was written; never throws. A false on Android means no
  /// clipboard write happened (no plain fallback).
  static Future<bool> setSensitiveText(String text) async {
    if (Platform.isAndroid || debugUseNativeChannel) {
      try {
        final Object? done = await _channel.invokeMethod<Object?>(
          'setSensitiveText',
          <String, Object?>{'text': text},
        );
        if (done == true) return true;
        await _clearClipboard();
        return false;
      } catch (_) {
        // No native channel, an older build, or a failed write (including a
        // binder failure on a huge payload): refuse the copy and clear any
        // older clip. A plain, unmarked fallback would break the promise;
        // a stale secret left behind is not fail-closed either.
        await _clearClipboard();
        return false;
      }
    }
    try {
      await Clipboard.setData(ClipboardData(text: text));
      return true;
    } catch (_) {
      // A clipboard that refuses the write is not a reason to crash a screen.
      return false;
    }
  }

  /// Clears the old clip through a separate tiny native call, so a payload
  /// that was too large for the first channel call can still be refused safely.
  static Future<void> _clearClipboard() async {
    try {
      await _channel.invokeMethod<Object?>('clearClipboard');
    } catch (_) {
      // No bridge: nothing more can be cleared from Dart.
    }
  }
}
