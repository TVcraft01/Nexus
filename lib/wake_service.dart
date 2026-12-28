// Entry point for the headless Flutter engine inside WakeWordService.
//
// Android starts this engine from the microphone foreground service, so it
// runs without MainActivity on screen. Keep this file small: all logic lives
// in lib/mesh/wake_background.dart where tests can reach it.
library;

import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart'
    show FlutterError, FlutterErrorDetails, debugPrint;
import 'package:flutter/widgets.dart';

import 'core/log_service.dart';
import 'core/nexus_log.dart';
import 'mesh/wake_background.dart';

@pragma('vm:entry-point')
Future<void> wakeServiceMain() async {
  // This engine is started by Android before MainActivity, so it cannot rely
  // on main.dart having installed the print guard. Install it before any
  // binding, platform callback or first-frame error can produce output.
  LogService.install();
  NexusLog.install();
  FlutterError.onError = (FlutterErrorDetails details) {
    debugPrint('NEXUS error: ${details.exception.runtimeType}');
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('NEXUS error: ${error.runtimeType}');
    return true;
  };
  await runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      await runBackgroundWakeService();
    },
    (Object error, StackTrace stackTrace) {
      // Never log the message or stack: both can carry private text or a path.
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
