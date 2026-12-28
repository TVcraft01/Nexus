/// The app's entry point: the UI shell in `main_ui.dart`, with no `-t` flag.
///
/// `flutter run`, `flutter run -d <device>` and `flutter build apk --release`
/// all start the app the way `flutter run -t lib/main_ui.dart` does, because
/// they all run this file, and this file only guards the shell and hands off.
library;

import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart'
    show FlutterError, FlutterErrorDetails, debugPrint;

import 'core/log_service.dart';
import 'core/nexus_log.dart';
import 'main_ui.dart' as shell;

void main() {
  // Install the debugPrint wrapper before the first frame so an early fault
  // cannot reach the platform log or the ring before redaction is active.
  LogService.install();
  // Framework and root-zone errors can arrive outside the guarded zone (for
  // example from a platform callback or early startup). Report only the type:
  // messages and stacks can carry private text or a file path.
  FlutterError.onError = (FlutterErrorDetails details) {
    debugPrint('NEXUS error: ${details.exception.runtimeType}');
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('NEXUS error: ${error.runtimeType}');
    return true;
  };
  runZonedGuarded(
    () => shell.main(),
    (Object error, StackTrace stackTrace) {
      // Never print the message or stack: both can carry private text or a
      // file path. The type is enough to line up with a crash report.
      debugPrint('NEXUS error: ${error.runtimeType}');
    },
    zoneSpecification: ZoneSpecification(
      print: (Zone self, ZoneDelegate parent, Zone zone, String line) {
        LogService.instance.log(line);
        parent.print(zone, NexusLog.sanitizeForDisplay(line));
      },
    ),
  );
}
