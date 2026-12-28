// Round-fourteen attacks: strict diagnostic shapes (leaks and hidden faults),
// root/early error handlers and isolate print bypasses, reminder duplicate
// newest-wins/cleanup, native log privacy outside the Dart zone, and the
// shared-storage assistant query log.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, TestDefaultBinaryMessengerBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/log_service.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    NexusLog.resetForTest();
    LogService.debugReset();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(LogService.debugReset);

  group('1. strict diagnostic shapes: real faults stay visible, speech does not',
      () {
    test('previously-too-tight real diagnostics are preserved', () {
      for (final String line in <String>[
        'NEXUS wake: threshold 0.65 (default)',
        'NEXUS wake: threshold 0.70 (trained)',
        'NEXUS voice: model failed (-1)',
        'NEXUS voice: model failed (-42)',
        'NEXUS voice: voiceprint ready (192 numbers, bar 0.47)',
        'NEXUS training: noise 0.34 rms=120 room=1.5s',
        'NEXUS training: line 2 "[redacted]" score=0.66 audio=1.23s '
            'voiceprint=192 numbers noisy=yes',
        'NEXUS training: line 3 "[redacted]" score=1.00 audio=1.50s '
            'voiceprint=192 numbers noisy=skipped',
        'NEXUS training: saved mean=0.65 lowest=0.55 threshold=0.65 '
            'voiceprint=192 numbers from 5 clean + 3 noisy vectors',
        'NEXUS voice: old-style voiceprint ignored — retrain to turn the '
            'voice check back on',
      ]) {
        expect(
          NexusLog.sanitizeForDisplay(line),
          line,
          reason: 'visible fault: $line',
        );
      }
      expect(
        NexusLog.sanitizeForDisplay('FAST: set_flashlight ok in 0ms'),
        'FAST: set_flashlight ok in 0ms',
      );
    });

    test('key=value, JSON, base64, numeric-word and quote-cut speech is redacted',
        () {
      const String secret = 'privatephrase';
      final List<String> attacks = <String>[
        'NEXUS chat: reply model=x chars=1 ms=2 secret=$secret',
        'NEXUS chat: reply model=llama3.2 chars=12 ms=34 $secret=private',
        'NEXUS chat: reply model=llama3.2 chars=12 ms=34 {"text":"$secret"}',
        'NEXUS chat: reply model=llama3.2 chars=12 ms=34 cHJpdmF0ZXBocmFzZQ==',
        'NEXUS chat: reply model=privateword chars=12 ms=34',
        'NEXUS chat: reply model=llama3.2 chars=twelve ms=34',
        'NEXUS chat: request "[redacted]" model=$secret endpoint=pc surface=chat',
        'NEXUS chat: request "[redacted]" model=llama3.2 endpoint=$secret surface=chat',
        'NEXUS chat: request "[redacted]" model=llama3.2 endpoint=pc surface=$secret',
        'NEXUS chat: request "[redacted]" model={$secret} endpoint=pc surface=chat',
        'NEXUS chat: request "safe $secret model=m endpoint=pc surface=chat',
        'NEXUS command: ambiguous "[redacted]" options=$secret',
        'NEXUS command: ambiguous "[redacted]" options=Musify|$secret',
        'NEXUS command: guess "[redacted]" -> $secret',
        'NEXUS command: answer "[redacted]" picked=$secret',
        'NEXUS command: answer "[redacted]" picked=none $secret',
        'NEXUS command: "[redacted]" -> phone action privateword',
        'NEXUS command: "[redacted]" -> phone action open_app state=privateword',
        'NEXUS command: result privateword failed — [redacted]',
        'NEXUS listen: open window answer [redacted] kind=privateword',
        'NEXUS chat: error kind=privateword detail=[redacted]',
        'NEXUS wake: background listen failed (privateword)',
        'NEXUS voice: could not read prompt flag (privateword)',
        'NEXUS swipe: $secret requested',
        'NEXUS swipe: swipe_left $secret',
        'NEXUS clarify: $secret again — buttons stay',
        'NEXUS clarify: guard again — $secret',
        'NEXUS voice: old-style voiceprint ignored — retrain to turn the $secret',
        'NEXUS training: line 2 "[redacted]" score=0.66 audio=1.23s '
            'voiceprint=192 numbers noisy=yes $secret',
        'NEXUS training: saved mean=0.65 lowest=0.55 threshold=0.65 '
            'voiceprint=192 numbers from 5 clean + 3 noisy vectors $secret',
        'mic:start $secret mode=wake',
        'mic:start 2026-12-25T01:02:03.000Z mode=$secret',
        'mic:start 2026-12-25T01:02:03.000Z mode=wake attempt=$secret',
        'mic:release $secret',
        'mic:settle $secret',
        'mic:stop 2026-12-25T01:02:03.000Z reason=$secret',
        'mic:stop 2026-12-25T01:02:03.000Z reason=final $secret',
        'speech: heard $secret chars (peak -42dB)',
        'speech: nothing recognized (error $secret, peak -42dB)',
        'audio: music ducked $secret -> 2',
        'ACTION: call_contact ok — Opened the dialer for $secret (+15551234567)',
        'ACTION: send_message failed — could not reach $secret',
      ];
      for (final String line in attacks) {
        final String safe = NexusLog.sanitizeForDisplay(line);
        expect(safe, isNot(contains(secret)), reason: line);
        expect(safe, isNot(contains('15551234567')), reason: line);
        expect(safe, contains('[redacted]'), reason: line);
      }
    });

    test('valid structured shapes still pass, including test model names', () {
      for (final String line in <String>[
        'NEXUS chat: request "[redacted]" model=llama3.2 endpoint=pc surface=chat',
        'NEXUS chat: request "[redacted]" model=llama3.2:3b endpoint=pc surface=chat',
        'NEXUS chat: request "[redacted]" model=llama-3.2-1b endpoint=phone surface=voice',
        'NEXUS chat: request "[redacted]" model=dolphin3.0-qwen2.5-0.5b endpoint=phone surface=chat',
        'NEXUS chat: request "[redacted]" model=m endpoint=local surface=chat',
        'NEXUS chat: reply model=qwen2.5-0.5b chars=42 ms=120 '
            'local-small:qwen2.5-0.5b fallback=phone',
        'NEXUS chat: reply model=llama3.2 chars=12 ms=34 peer=mesh',
        'NEXUS command: ambiguous "[redacted]" options=Musify|Musicify',
        'NEXUS command: ambiguous "[redacted]" options=your music folder|Music',
        'NEXUS command: guess "[redacted]" -> open Musify',
        'NEXUS command: guess "[redacted]" -> set an alarm for seven',
        'NEXUS command: answer "[redacted]" picked=Chrome',
        'NEXUS command: answer "[redacted]" picked=Musicify',
        'NEXUS command: answer "[redacted]" picked=none',
        'NEXUS command: "[redacted]" -> phone action open_app',
        'NEXUS command: "[redacted]" -> phone action set_volume mode=up',
        'NEXUS command: result open_audio_file failed — [redacted]',
        'NEXUS listen: open window answer [redacted] kind=time',
        'NEXUS chat: error kind=timeout detail=[redacted]',
        'NEXUS wake: background listen failed (StateError)',
        'NEXUS voice: could not read prompt flag (PlatformException)',
        'NEXUS swipe: swipe_left requested',
        'NEXUS swipe: go_home ok',
        'NEXUS clarify: guard again — buttons stay',
        'NEXUS clarify: unmatched — asking once more',
        'mic:start 2026-12-25T01:02:03.000Z mode=wake',
        'mic:stop 2026-12-25T01:02:03.000Z reason=final',
        'mic:stop 2026-12-25T01:02:03.000Z reason=closed',
        'mic:stop 2026-12-25T01:02:03.000Z reason=background',
        'mic:stop 2026-12-25T01:02:03.000Z reason=cancelled',
        'mic:release 2026-12-25T01:02:03.000123',
        'mic:settle 2026-12-25T01:02:03.000Z',
        'ACTION: call_contact ok — [redacted]',
      ]) {
        expect(NexusLog.sanitizeForDisplay(line), line, reason: line);
      }
    });

    test('quote placement cannot make the parser accept only the safe span', () {
      const String secret = 'innermost-secret';
      final List<String> attacks = <String>[
        'NEXUS chat: reply model=llama3.2 chars=1 ms=2 " $secret "',
        'NEXUS chat: reply model=llama3.2 chars=1 ms=2 "safe" $secret',
        'NEXUS wake: detected "Nexus" $secret',
        'NEXUS training: line 2 "[redacted]" score=0.66 audio=1.23s '
            'voiceprint=192 numbers noisy=yes " $secret',
        'NEXUS command: transcript "safe" -> phone action open_app $secret',
      ];
      for (final String line in attacks) {
        final String safe = NexusLog.sanitizeForDisplay(line);
        expect(safe, isNot(contains(secret)), reason: line);
      }
    });

    test('Developer Logs ring receives the sanitized action outcome, not text',
        () {
      LogService.instance.log(
        'ACTION: call_contact ok — Opened the dialer for Private Name (+15551234567)',
      );
      final String all = LogService.instance.lines
          .map((LogLine l) => l.text)
          .join('\n');
      expect(all, contains('ACTION: call_contact ok — [redacted]'));
      expect(all, isNot(contains('Private Name')));
      expect(all, isNot(contains('15551234567')));
    });
  });

  group('2. root/early error handling and isolate print bypass', () {
    test('main installs redaction early and handles Flutter/root-zone errors',
        () {
      final String main = File('lib/main.dart').readAsStringSync();
      expect(main.indexOf('LogService.install();'),
          lessThan(main.indexOf('shell.main()')));
      expect(main, contains('FlutterError.onError'));
      expect(main, contains('PlatformDispatcher.instance.onError'));
      expect(main, contains(r'NEXUS error: ${error.runtimeType}'));
      expect(main, contains(r'NEXUS error: ${details.exception.runtimeType}'));
      expect(main, isNot(contains('stackTrace.toString')));
      expect(main, isNot(contains('error.toString')));
    });

    test('the split worker isolate has a guarded entry and suppresses print',
        () {
      final String engine =
          File('lib/split/llama_split_engine.dart').readAsStringSync();
      expect(engine, contains('void _workerMain(List<Object?> args)'));
      expect(engine, contains('void _workerMainBody(List<Object?> args)'));
      expect(engine, contains('Isolate.spawn<List<Object?>>(\n      _workerMain'));
      expect(engine, contains('print: (Zone self, ZoneDelegate parent, Zone zone, String line) {}'));
      expect(engine, isNot(contains('print(')));
      // Only one Isolate.spawn exists in app code, and its entry is guarded.
      int spawns = 0;
      for (final FileSystemEntity entity in Directory('lib').listSync(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          spawns += RegExp(r'Isolate\.spawn\b')
              .allMatches(entity.readAsStringSync())
              .length;
        }
      }
      expect(spawns, 1);
    });

    test('remaining Dart log calls do not interpolate raw error messages', () {
      final RegExp logCall = RegExp(
        r'(?:debugPrint|LogService\.instance\.log)\((?:[^()]|\([^()]*\))*\)',
        dotAll: true,
      );
      for (final FileSystemEntity entity
          in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final String source = entity.readAsStringSync();
        for (final Match call in logCall.allMatches(source)) {
          final String text = call.group(0)!;
          expect(text, isNot(matches(RegExp(r'\$error\b'))), reason: entity.path);
          expect(text, isNot(matches(RegExp(r'\$e\b'))), reason: entity.path);
        }
      }
    });
  });

  group('3. reminder duplicate newest-wins and native pref cleanup', () {
    test('a newer fired duplicate cancels the older unfired one', () async {
      final List<MethodCall> calls = <MethodCall>[];
      const MethodChannel channel = MethodChannel('dev.nexus.nexus/reminders');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final ReminderAlarms alarms = ReminderAlarms();
      final DateTime due = DateTime(2026, 12, 26, 9);
      await alarms.sync(<Reminder>[
        Reminder(id: 'dup', text: 'old pending', dueAt: due),
      ]);
      expect(calls.first.method, 'scheduleReminder');

      calls.clear();
      await alarms.sync(<Reminder>[
        Reminder(id: 'dup', text: 'old pending', dueAt: due),
        Reminder(id: 'dup', text: 'new fired', dueAt: due, fired: true),
      ]);
      expect(calls.map((MethodCall c) => c.method), <String>['cancelReminder']);
      expect(calls.single.arguments['id'], 'dup');
      expect(calls.single.arguments['notificationId'],
          ReminderAlarms.notificationId('dup'));
    });

    test('two fired reminders and a long breaking id both cancel cleanly',
        () async {
      final List<MethodCall> calls = <MethodCall>[];
      const MethodChannel channel = MethodChannel('dev.nexus.nexus/reminders');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final ReminderAlarms alarms = ReminderAlarms();
      final DateTime due = DateTime(2026, 12, 26, 9);
      final String longId = 'id-${'x' * 600}-../?query#hash%20 空';
      await alarms.sync(<Reminder>[
        Reminder(id: longId, text: 'one', dueAt: due),
        Reminder(id: 'other', text: 'two', dueAt: due),
      ]);
      expect(calls.length, 2);
      calls.clear();
      await alarms.sync(<Reminder>[
        Reminder(id: longId, text: 'one', dueAt: due, fired: true),
        Reminder(id: longId, text: 'dup fired', dueAt: due, fired: true),
        Reminder(id: 'other', text: 'two', dueAt: due, fired: true),
      ]);
      expect(
        calls.where((MethodCall c) => c.method == 'cancelReminder').length,
        2,
      );
      final Set<dynamic> cancelledIds = calls
          .where((MethodCall c) => c.method == 'cancelReminder')
          .map((MethodCall c) => c.arguments['id'])
          .toSet();
      expect(cancelledIds, <dynamic>{longId, 'other'});
    });

    test('native reschedule cleanup clears old entries and shown keys', () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, contains('clearShown(context, savedId, savedNotificationId)'));
      expect(alarms, contains('triggerAtMillis <= System.currentTimeMillis() + 500L'));
      expect(alarms, contains('cancelOtherIds(activity, id, notificationId)'));
      expect(alarms, contains('clearShown(activity, id, notificationId)'));
      expect(alarms, contains('targets.add(savedId to savedNotificationId)'));
      expect(alarms, contains('forget(activity, targetId, targetNotificationId)'));
    });
  });

  group('4. native logs outside the Dart zone and private query log', () {
    test('native privacy leaks are removed and exception logs use type names',
        () {
      final Directory dir =
          Directory('android/app/src/main/kotlin/dev/nexus/nexus');
      for (final FileSystemEntity entity in dir.listSync()) {
        if (entity is! File || !entity.path.endsWith('.kt')) continue;
        final String source = entity.readAsStringSync();
        expect(source, isNot(contains(r'${e.message}')), reason: entity.path);
        expect(source, isNot(contains(r'${error.message}')), reason: entity.path);
        expect(
          source,
          isNot(matches(RegExp(r'Log\.[dviwe]\([^;]*?,\s*(?:e|error)\s*,?\s*\)',
              dotAll: true))),
          reason: entity.path,
        );
      }
      final String main = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(main, isNot(contains(r'calling $name ($number)')));
      expect(main, isNot(contains(r'opened dialer for $name ($number)')));
      expect(main, isNot(contains(r'APK not found at $path')));
      expect(main, isNot(contains(r'could not open $app for $name')));
      expect(main, isNot(contains(r'canonicalPath')));
      expect(main, contains('Log.i(TAG, "calling contact")'));
      expect(main, contains('Log.e(TAG, "APK not found")'));
      expect(main, contains(r'Log.i(TAG, "copied helper (${target.length()} bytes)")'));

      final String access = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/NexusAccessibilityService.kt',
      ).readAsStringSync();
      expect(access, isNot(contains(r'Log.$')));
      expect(access, isNot(contains('event.text')));
      expect(access, isNot(matches(RegExp(r'Log\.[dviwe]\([^)]*\\\$direction'))));
      final String wake = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt',
      ).readAsStringSync();
      expect(wake, isNot(contains(r'background action $action')));
      expect(wake, contains('wake: background action failed'));
    });

    test('assistant query log is app-private and never on shared storage', () {
      final String query = File('lib/core/query_log.dart').readAsStringSync();
      expect(query, isNot(contains('MeshService')));
      expect(query, isNot(contains('androidSharedRoot')));
      expect(query, isNot(contains('sharedStorageRoot')));
      expect(query, contains('getApplicationDocumentsDirectory'));
      expect(query, isNot(contains('shared storage')));
      final String backup = File(
        'android/app/src/main/res/xml/backup_rules.xml',
      ).readAsStringSync();
      expect(backup, contains('<exclude domain="file" path="." />'));
    });
  });
}
