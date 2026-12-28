// Round-nine attacks: voice challenge bypass/replay/log leak, clipboard
// fallback on a failed sensitive channel, reminder reboot persistence and the
// exported-component surface. Deterministic where randomness is involved.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart'
    show
        EventChannel,
        MethodCall,
        MethodChannel,
        PlatformException,
        SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/nexus_clipboard.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/voice_challenge.dart';
import 'package:nexus/core/wake_background_handler.dart';
import 'package:nexus/mesh/wake_background.dart';
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEngine implements WakeWordEngine {
  @override
  Future<bool> init() async => true;
  @override
  void processAudio(Int16List chunk) {}
  @override
  bool get isActivated => false;
  @override
  void destroy() {}
}

class _FakePlatform extends WakeWordPlatform {
  _FakePlatform()
    : super(
        channel: const MethodChannel('round9_wake'),
        audio: const EventChannel('round9_wake_audio'),
      );
  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  @override
  Stream<dynamic> audioStream() => incoming.stream;
  @override
  Future<bool> start() async => true;
  @override
  Future<void> stop() async {}
}

class _FakeIo implements WakeBackgroundIo {
  final List<String> events = <String>[];
  final List<String?> listenQueue = <String?>[];
  @override
  Future<void> configure(String language) async {}
  @override
  Future<void> playCue() async => events.add('cue');
  @override
  Future<String?> listen() async {
    events.add('listen');
    return listenQueue.isEmpty ? null : listenQueue.removeAt(0);
  }

  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async => true;
  @override
  Future<ActionResult> deviceAction(String action, Map<String, dynamic> a) async {
    events.add('device:$action');
    return const ActionResult(true, 'Done.');
  }
}

class _FakeBackend extends DeviceActionBackend {
  final List<String> calls = <String>[];
  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add(action);
    return const ActionResult(true, 'Done.');
  }
}

class _WakeHarness {
  _WakeHarness._(
    this.coordinator,
    this.controller,
    this.io,
    this.backend,
    this.logs,
    this.platform,
  );

  final BackgroundWakeCoordinator coordinator;
  final WakeWordController controller;
  final _FakeIo io;
  final _FakeBackend backend;
  final List<String> logs;
  final _FakePlatform platform;

  static Future<_WakeHarness> start({
    required List<String?> answers,
    String Function()? challengeGenerator,
  }) async {
    final _FakePlatform platform = _FakePlatform();
    final WakeWordController controller = WakeWordController(
      engine: _FakeEngine(),
      platform: platform,
      cooldown: Duration.zero,
    );
    final _FakeIo io = _FakeIo()..listenQueue.addAll(answers);
    final _FakeBackend backend = _FakeBackend();
    final List<String> logs = <String>[];
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: WakeBackgroundHandler(
        io: io,
        actions: DeviceSystemActions(
          backend: backend,
          clock: () => DateTime(2026, 12, 24, 10),
        ),
      ),
      settle: Duration.zero,
      challengeGenerator: challengeGenerator,
      log: logs.add,
    );
    addTearDown(() async {
      await coordinator.stop();
      await platform.incoming.close();
    });
    expect(await coordinator.start(), isTrue);
    return _WakeHarness._(
      coordinator,
      controller,
      io,
      backend,
      logs,
      platform,
    );
  }
}

Future<void> _nativeClipboardCase(
  Future<Object?> Function(MethodCall call)? handler,
  bool expected,
) async {
  NexusClipboard.debugUseNativeChannel = true;
  int platformCalls = 0;
  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, handler);
  messenger.setMockMethodCallHandler(SystemChannels.platform, (
    MethodCall call,
  ) async {
    if (call.method.startsWith('Clipboard.')) platformCalls++;
    return null;
  });
  addTearDown(() {
    NexusClipboard.debugUseNativeChannel = false;
    messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
  final bool result = await NexusClipboard.setSensitiveText('PRIVATE-1234');
  expect(result, expected);
  expect(
    platformCalls,
    0,
    reason: 'a failed sensitive channel must never write a plain clip',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    NexusClipboard.debugUseNativeChannel = false;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    NexusClipboard.debugUseNativeChannel = false;
  });

  group('1. voice challenge: no skip, no replay, no log or peer answer', () {
    test('wake without any voiceprint still asks for the spoken challenge',
        () async {
      final _WakeHarness h = await _WakeHarness.start(
        answers: <String?>['amber', 'set an alarm for 7am'],
        challengeGenerator: () => 'amber',
      );
      expect(h.controller.requiresVoiceChallenge, isTrue);
      await h.coordinator.handleWakeNow();
      expect(h.logs.join('\n'), contains('background transcript [redacted]'));
      expect(h.logs.join('\n'), isNot(contains('set an alarm')));
      expect(h.backend.calls, <String>['alarm.set']);
      final String prompt = h.io.events.firstWhere(
        (String e) => e.startsWith('speak:To continue'),
      );
      expect(prompt, contains('amber'));
    });

    test('fixed replay command without the challenge is refused', () async {
      final _WakeHarness h = await _WakeHarness.start(
        answers: <String?>['open camera'],
        challengeGenerator: () => 'silver',
      );
      await h.coordinator.handleWakeNow();
      expect(h.logs.join('\n'), contains('challenge not answered'));
      expect(h.logs.join('\n'), isNot(contains('background transcript')));
      expect(h.backend.calls, isEmpty);
      expect(
        h.io.events.any((String e) => e.startsWith('speak:Opened')),
        isFalse,
      );
    });

    test('silence or an empty answer is refused', () async {
      for (final String? answer in <String?>[null, '', '   ']) {
        final _WakeHarness h = await _WakeHarness.start(
          answers: <String?>[answer, 'open camera'],
          challengeGenerator: () => 'silver',
        );
        await h.coordinator.handleWakeNow();
        expect(h.logs.join('\n'), contains('challenge not answered'));
        expect(h.logs.join('\n'), isNot(contains('background transcript')));
        expect(h.backend.calls, isEmpty);
      }
    });

    test('an answer replayed from an earlier wake fails the new challenge',
        () async {
      final Iterator<String> challenges = <String>['silver', 'amber'].iterator;
      final _WakeHarness h = await _WakeHarness.start(
        answers: <String?>[
          'silver',
          'set an alarm for 7am',
          'silver',
          'set an alarm for 8am',
        ],
        challengeGenerator: () {
          challenges.moveNext();
          return challenges.current;
        },
      );
      await h.coordinator.handleWakeNow();
      expect(h.backend.calls, <String>['alarm.set']);
      expect(h.logs.join('\n'), contains('background transcript [redacted]'));
      await h.coordinator.handleWakeNow();
      expect(h.backend.calls, <String>['alarm.set']);
      expect(h.logs.join('\n'), contains('challenge not answered'));
      expect(
        h.logs.where((String l) => l.contains('background transcript')).length,
        1,
      );
    });

    test('a recording containing the whole word list cannot answer', () {
      final String allWords = kVoiceChallengeWords.join(' ');
      for (final String wanted in kVoiceChallengeWords) {
        expect(voiceChallengeMatches(allWords, wanted), isFalse);
        expect(voiceChallengeMatches('$wanted $wanted', wanted), isFalse);
        expect(voiceChallengeMatches(wanted, wanted), isTrue);
        expect(
          voiceChallengeMatches('say $wanted please', wanted),
          isFalse,
        );
      }
      expect(voiceChallengeMatches('amber', 'silver'), isFalse);
      expect(voiceChallengeMatches('silver amber', 'silver'), isFalse);
    });

    test('the challenge deck never asks the same word twice in a row and '
        'uses every word once per round', () {
      final VoiceChallengeDeck deck = VoiceChallengeDeck(Random(9));
      String? previous;
      for (int round = 0; round < 30; round++) {
        final Set<String> thisRound = <String>{};
        for (int i = 0; i < kVoiceChallengeWords.length; i++) {
          final String word = deck.next();
          expect(word, isNot(previous));
          expect(thisRound.add(word), isTrue);
          previous = word;
        }
        expect(thisRound, kVoiceChallengeWords.toSet());
      }
    });

    test('challenge and command words do not reach the diagnostic log', () {
      NexusLog.line('mic:partial silver amber');
      expect(NexusLog.lines.last, 'mic:partial [redacted]');
      NexusLog.line('NEXUS wake: background transcript "open camera"');
      expect(NexusLog.lines.last, isNot(contains('open camera')));
      expect(NexusLog.lines.last, contains('[redacted]'));
    });

    test('peer/handler frames cannot answer the microphone challenge', () async {
      final String source = File(
        'lib/mesh/wake_background.dart',
      ).readAsStringSync();
      expect(source, isNot(contains('mesh/')));
      expect(source, contains('answer = await io.listen()'));
      expect(source, contains('voiceChallengeMatches(answer, challenge)'));
      expect(
        source,
        isNot(contains('onPeer')),
        reason: 'no peer frame path feeds the challenge answer',
      );
      // A silent microphone stays refused even while a command arrives
      // through the local handler directly.
      final _WakeHarness h = await _WakeHarness.start(
        answers: <String?>[null],
        challengeGenerator: () => 'silver',
      );
      await h.coordinator.handleWakeNow();
      expect(h.logs.join('\n'), contains('challenge not answered'));
      expect(h.io.listenQueue, isEmpty);
      expect(h.backend.calls, isEmpty);
    });
  });

  group('2. sensitive clipboard never falls back to a plain copy', () {
    test('missing native channel returns false and writes no plain clip',
        () async {
      await _nativeClipboardCase(null, false);
    });

    test('throwing native channel returns false and writes no plain clip',
        () async {
      await _nativeClipboardCase(
        (MethodCall call) async =>
            throw PlatformException(code: 'failed', message: 'no channel'),
        false,
      );
    });

    test('false, null, wrong-type and string replies count as failure',
        () async {
      for (final Object? reply in <Object?>[
        false,
        null,
        'true',
        1,
        <String, Object?>{},
      ]) {
        await _nativeClipboardCase((MethodCall call) async => reply, false);
      }
    });

    test('true from the native channel is a real copy', () async {
      await _nativeClipboardCase((MethodCall call) async => true, true);
    });

    test('off-Android widget tests still use the immediate Flutter clipboard',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      NexusClipboard.debugUseNativeChannel = false;
      Object? copied;
      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (
        MethodCall call,
      ) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      expect(await NexusClipboard.setSensitiveText('plain'), isTrue);
      expect(copied, isNotNull);
    });
  });

  group('3. reminder alarms survive reboot, stay generic and open the note', () {
    test('native reminder alarms are saved and re-armed on boot', () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, contains('fun rescheduleAll(context: Context)'));
      expect(alarms, contains('const val PREFS = "nexus_reminders"'));
      expect(alarms, contains('remember('));
      expect(alarms, contains('forget('));
      expect(alarms, contains('nexus_reminder_id'));
      expect(alarms, contains('You have a reminder.'));
      expect(alarms, isNot(contains('setContentText(text)')));
      final String service = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt',
      ).readAsStringSync();
      final int bootReschedule =
          service.indexOf('ReminderAlarms.rescheduleAll(context)');
      final int wakeCheck = service.indexOf('shouldStartOnBoot(context)');
      expect(bootReschedule, greaterThan(0));
      expect(
        bootReschedule,
        lessThan(wakeCheck),
        reason: 'reminders re-arm even when wake word is off',
      );
      final String manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('BOOT_COMPLETED'));
      expect(manifest, contains('MY_PACKAGE_REPLACED'));
      expect(manifest, contains('USE_EXACT_ALARM'));
    });

    test('exported surface stays limited to the launcher, USB attach, boot '
        'and accessibility', () {
      final String manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, isNot(contains('android:scheme="nexus"')));
      final RegExp mainActivityBlock = RegExp(
        r'<activity\s+android:name="\.MainActivity".*?</activity>',
        dotAll: true,
      );
      expect(
        mainActivityBlock.firstMatch(manifest)!.group(0),
        isNot(contains('android.intent.action.VIEW')),
      );
      expect(manifest, contains('android.hardware.usb.action.USB_DEVICE_ATTACHED'));
      for (final String service in <String>[
        'NexusSyncService',
        'ScreenCaptureService',
        'WakeWordService',
      ]) {
        final RegExp entry = RegExp(
          '<service\\s+android:name="\\.$service"[^>]*>',
          dotAll: true,
        );
        expect(entry.hasMatch(manifest), isTrue, reason: service);
        expect(entry.firstMatch(manifest)!.group(0), contains('exported="false"'));
      }
      for (final String receiver in <String>[
        'WakeWordSilenceReceiver',
        'ReminderReceiver',
        'LocationFenceReceiver',
      ]) {
        final RegExp entry = RegExp(
          '<receiver\\s+android:name="\\.$receiver"[^>]*>',
          dotAll: true,
        );
        expect(entry.hasMatch(manifest), isTrue, reason: receiver);
        expect(entry.firstMatch(manifest)!.group(0), contains('exported="false"'));
      }
      final RegExp provider = RegExp(
        r'<provider\s+[^>]*android:authorities="\$\{applicationId\}\.updater"'
        r'[^>]*>',
        dotAll: true,
      );
      expect(provider.firstMatch(manifest)!.group(0), contains('exported="false"'));
      final RegExp accessibility = RegExp(
        '<service\\s+android:name="\\.NexusAccessibilityService"[^>]*>',
        dotAll: true,
      );
      expect(
        accessibility.firstMatch(manifest)!.group(0),
        contains('BIND_ACCESSIBILITY_SERVICE'),
      );
      final RegExp mainActivity = RegExp(
        '<activity\\s+android:name="\\.MainActivity"[^>]*>',
        dotAll: true,
      );
      expect(
        mainActivity.firstMatch(manifest)!.group(0),
        contains('exported="true"'),
      );
    });
  });
}
