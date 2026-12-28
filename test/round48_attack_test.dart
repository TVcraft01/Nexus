// Round 48: attack the Round 47 code (WAV input, typed offer, fuzzy matcher,
// multilingual commands, bidi display and timer/alarm rules) with hostile
// inputs. All alarm/timer tests use fakes or mocked channels only.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart'
    show AgentActions, ParsedCommand;
import 'package:nexus/core/bidi_text.dart';
import 'package:nexus/core/command_interpreter.dart';
import 'package:nexus/core/multilingual_commands.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/timer_alarm_rules.dart';
import 'package:nexus/core/voice_command_router.dart';
import 'package:nexus/core/voice_matcher.dart';
import 'package:nexus/core/wav_input.dart';

Uint8List makeWav({
  required int rate,
  int channels = 1,
  required List<int> samples,
}) {
  final int dataLen = samples.length * 2;
  final ByteData out = ByteData(44 + dataLen);
  void tag(int at, String s) {
    for (int i = 0; i < 4; i++) {
      out.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  tag(36, 'data');
  out.setUint32(4, 36 + dataLen, Endian.little);
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little);
  out.setUint16(22, channels, Endian.little);
  out.setUint32(24, rate, Endian.little);
  out.setUint32(28, rate * channels * 2, Endian.little);
  out.setUint16(32, channels * 2, Endian.little);
  out.setUint16(34, 16, Endian.little);
  out.setUint32(40, dataLen, Endian.little);
  for (int i = 0; i < samples.length; i++) {
    out.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return out.buffer.asUint8List();
}

List<int> tone(int frames, [int amplitude = 10000]) => <int>[
  for (int i = 0; i < frames; i++) i.isEven ? amplitude : -amplitude,
];

/// A valid 60-second WAV padded with a JUNK chunk to exactly [total] bytes.
Uint8List paddedWav(int total) {
  final Uint8List base = makeWav(rate: 16000, samples: tone(60 * 16000));
  final int pad = total - base.length - 8;
  final Uint8List out = Uint8List(total);
  out.setRange(0, base.length, base);
  const String junk = 'JUNK';
  for (int i = 0; i < 4; i++) {
    out[base.length + i] = junk.codeUnitAt(i);
  }
  ByteData.sublistView(out).setUint32(base.length + 4, pad, Endian.little);
  ByteData.sublistView(out).setUint32(4, total - 8, Endian.little);
  return out;
}

String withoutIsolates(String s) =>
    s.replaceAll('\u2066', '').replaceAll('\u2069', '');

class _FakeAlarmScheduler implements RoutineAlarmScheduler {
  _FakeAlarmScheduler(this.ledger, this.platformIds);
  final TestAlarmLedger ledger;
  final List<String> platformIds;
  final List<String> scheduled = <String>[];

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    final String id = 'test-alarm-$hour-$minute';
    scheduled.add(id);
    platformIds.add(id);
    ledger.created(id);
    return true;
  }

  void removeAll() {
    for (final String id in List<String>.of(scheduled)) {
      platformIds.remove(id);
      ledger.removed(id);
    }
    scheduled.clear();
  }
}

class _FakeTimerScheduler {
  _FakeTimerScheduler(this.ledger, this.platformIds);
  final TestAlarmLedger ledger;
  final List<String> platformIds;
  final List<String> timers = <String>[];

  void schedule(int seconds) {
    final String id = 'test-timer-$seconds';
    timers.add(id);
    platformIds.add(id);
    ledger.created(id);
  }

  void removeAll() {
    for (final String id in List<String>.of(timers)) {
      platformIds.remove(id);
      ledger.removed(id);
    }
    timers.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WAV input attacks (Dart)', () {
    test('huge declared lengths and 16-bit header with 8-bit framing reject',
        () {
      final Uint8List base = makeWav(rate: 16000, samples: tone(800));

      final ByteData hugeRiff = ByteData.sublistView(Uint8List.fromList(base));
      hugeRiff.setUint32(4, 0xffffffff, Endian.little);
      expect(
        () => decodeWavToPcm16kMono(hugeRiff.buffer.asUint8List()),
        throwsA(isA<WavFormatException>()),
      );

      final ByteData hugeData = ByteData.sublistView(Uint8List.fromList(base));
      hugeData.setUint32(40, 0xffffffff, Endian.little);
      expect(
        () => decodeWavToPcm16kMono(hugeData.buffer.asUint8List()),
        throwsA(isA<WavFormatException>()),
      );

      // Header still says 16-bit, but block align and byte rate describe
      // 8-bit framing.
      final ByteData eightFraming =
          ByteData.sublistView(Uint8List.fromList(base));
      eightFraming.setUint16(32, 1, Endian.little);
      eightFraming.setUint32(28, 16000, Endian.little);
      eightFraming.setUint16(34, 16, Endian.little);
      expect(
        () => decodeWavToPcm16kMono(eightFraming.buffer.asUint8List()),
        throwsA(isA<WavFormatException>()),
      );

      final ByteData bits8 = ByteData.sublistView(Uint8List.fromList(base));
      bits8.setUint16(34, 8, Endian.little);
      expect(
        () => decodeWavToPcm16kMono(bits8.buffer.asUint8List()),
        throwsA(isA<WavFormatException>()),
      );
    });

    test('resample cap is checked at the boundary before output is built', () {
      final Int16List exact = decodeWavToPcm16kMono(
        makeWav(rate: 4000, samples: tone(240000)), // exactly 60 s
      );
      expect(exact.length, 960000);

      final Stopwatch watch = Stopwatch()..start();
      expect(
        () => decodeWavToPcm16kMono(
          makeWav(rate: 4000, samples: tone(240001)), // one frame over 60 s
        ),
        throwsA(isA<WavFormatException>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('stereo with one silent channel keeps the live channel level', () {
      final List<int> leftOnly = <int>[
        for (int i = 0; i < 800; i++) ...<int>[10000, 0],
      ];
      final Int16List left = decodeWavToPcm16kMono(
        makeWav(rate: 16000, channels: 2, samples: leftOnly),
      );
      expect(left.length, 800);
      expect(left.every((int s) => s == 10000), isTrue);

      final List<int> rightOnly = <int>[
        for (int i = 0; i < 800; i++) ...<int>[0, -10000],
      ];
      final Int16List right = decodeWavToPcm16kMono(
        makeWav(rate: 16000, channels: 2, samples: rightOnly),
      );
      expect(right.every((int s) => s == -10000), isTrue);

      final List<int> opposite = <int>[
        for (int i = 0; i < 800; i++) ...<int>[10000, -10000],
      ];
      final Int16List both = decodeWavToPcm16kMono(
        makeWav(rate: 16000, channels: 2, samples: opposite),
      );
      expect(both.every((int s) => s == 0), isTrue);
    });

    test('16 MB boundary is accepted as audio and 16 MB + 1 byte rejects',
        () async {
      final Directory dir =
          await Directory.systemTemp.createTemp('r48-wav-boundary-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final Uint8List exact = paddedWav(kMaxWavBytes);
      expect(exact.length, kMaxWavBytes);
      final File exactFile = File('${dir.path}/exact.wav');
      await exactFile.writeAsBytes(exact, flush: true);
      final Int16List out = await decodeWavFileToPcm16kMono(exactFile)
          .timeout(const Duration(seconds: 8));
      expect(out.length, 60 * 16000);

      final File overFile = File('${dir.path}/over.wav');
      final RandomAccessFile raf = await overFile.open(mode: FileMode.write);
      await raf.writeFrom(exact, 0, exact.length);
      await raf.writeByte(0); // total = kMaxWavBytes + 1
      await raf.close();
      expect(await overFile.length(), kMaxWavBytes + 1);
      final Stopwatch watch = Stopwatch()..start();
      await expectLater(
        decodeWavFileToPcm16kMono(overFile)
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<WavFormatException>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));

      final Uint8List overBytes = Uint8List(kMaxWavBytes + 1)
        ..setRange(0, exact.length, exact);
      expect(
        () => decodeWavToPcm16kMono(overBytes),
        throwsA(isA<WavFormatException>()),
      );
    });

    test('symlinks, named pipes and /dev/zero never hang or act as WAV',
        () async {
      final Directory dir =
          await Directory.systemTemp.createTemp('r48-wav-special-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final File good = File('${dir.path}/good.wav');
      await good.writeAsBytes(makeWav(rate: 16000, samples: tone(1600)));
      final Link link = Link('${dir.path}/link.wav');
      await link.create(good.path);
      final Int16List viaLink =
          await decodeWavFileToPcm16kMono(File(link.path));
      expect(viaLink.length, 1600);

      final String fifoPath = '${dir.path}/pipe.wav';
      final ProcessResult mkfifo = await Process.run('mkfifo', <String>[
        fifoPath,
      ]);
      expect(mkfifo.exitCode, 0);
      final Link fifoLink = Link('${dir.path}/link-pipe.wav');
      await fifoLink.create(fifoPath);
      final Link zeroLink = Link('${dir.path}/link-zero.wav');
      if (Platform.isLinux) await zeroLink.create('/dev/zero');

      final Stopwatch watch = Stopwatch()..start();
      await expectLater(
        decodeWavFileToPcm16kMono(File(fifoPath))
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<WavFormatException>()),
      );
      await expectLater(
        decodeWavFileToPcm16kMono(File(fifoLink.path))
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<WavFormatException>()),
      );
      if (Platform.isLinux) {
        await expectLater(
          decodeWavFileToPcm16kMono(File('/dev/zero'))
              .timeout(const Duration(seconds: 2)),
          throwsA(isA<WavFormatException>()),
        );
        await expectLater(
          decodeWavFileToPcm16kMono(File(zeroLink.path))
              .timeout(const Duration(seconds: 2)),
          throwsA(isA<WavFormatException>()),
        );
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('two decoders on the same file both succeed and leave no temp',
        () async {
      final Directory dir =
          await Directory.systemTemp.createTemp('r48-wav-concurrent-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final File file = File('${dir.path}/same.wav');
      await file.writeAsBytes(makeWav(rate: 16000, samples: tone(1600)));

      final List<Int16List> results = await Future.wait(<Future<Int16List>>[
        decodeWavFileToPcm16kMono(file),
        decodeWavFileToPcm16kMono(file),
      ]);
      expect(results[0], results[1]);
      expect(results[0].length, 1600);
      final List<String> names = dir
          .listSync()
          .map((FileSystemEntity e) => e.path.split(Platform.pathSeparator).last)
          .toList();
      expect(names, <String>['same.wav']);
    });
  });

  group('typed and fuzzy attacks (Dart)', () {
    test('hidden, lookalike, homoglyph, newline and long voice never act', () {
      final List<String> attacks = <String>[
        'turn on the l\u200bight', // zero-width space
        'turn on the light\u202e', // right-to-left override
        'turn on\nthe light', // split across two lines
        'turn on the l1ght', // digit lookalike
        'v0lume up',
        '0pen chrome',
        'turn \u043en the light', // Cyrillic o
        '\u043epen chrome', // Cyrillic o
        '\uff56\uff4f\uff4c\uff55\uff4d\uff45 up', // fullwidth letters
        'open\u200bchrome',
        'scroll\ndown',
      ];
      for (final String phrase in attacks) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.phoneCall, isNull, reason: phrase);
        expect(plan.pcText, isNull, reason: phrase);
        expect(
          plan.target == SpokenTarget.phone || plan.target == SpokenTarget.pc,
          isFalse,
          reason: phrase,
        );
      }
      expect(VoiceMatcher.match('turn on the l\u200bight').best, isNull);
      expect(VoiceMatcher.match('turn on the l1ght').best, isNull);

      final String huge = 'volume up ${'x' * 100000}';
      final Stopwatch watch = Stopwatch()..start();
      final SpokenCommandPlan longPlan = planSpokenCommand(huge);
      expect(longPlan.phoneCall, isNull);
      expect(longPlan.pcText, isNull);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));

      // A bare yes with no confirmation waiting never acts.
      final SpokenCommandPlan yesPlan = planSpokenCommand('yes');
      expect(yesPlan.phoneCall, isNull);
      expect(yesPlan.pcText, isNull);

      // Normal commands still work after the hardening.
      expect(
        planSpokenCommand('volume up').phoneCall?.action,
        'set_volume',
      );
      expect(
        planSpokenCommand('turn on the light').phoneCall?.args['state'],
        'on',
      );
    });
  });

  group('multilingual commands and bidi display', () {
    const CommandInterpreter interpreter = CommandInterpreter();

    test('French and German commands keep an English app name', () {
      final List<(String, String)> cases = <(String, String)>[
        ('ouvre WhatsApp', 'whatsapp'),
        ("ouvre l'application WhatsApp", 'whatsapp'),
        ('ouvre mon application Chrome', 'chrome'),
        ('öffne die App Chrome', 'chrome'),
        ('افتح تطبيق WhatsApp', 'whatsapp'),
        ('please ouvre WhatsApp bitte من فضلك', 'whatsapp'),
      ];
      for (final (String said, String app) in cases) {
        final InterpretResult result = interpreter.interpret(said);
        expect(result.outcome, InterpretOutcome.matched, reason: said);
        expect(result.command?.action, AgentActions.appOpen, reason: said);
        expect(result.command?.arguments['query'], app, reason: said);
      }
    });

    test('Arabic digits in a file name survive the action command', () {
      for (final String said in <String>[
        'get تقرير ١٢٣.pdf from my pc',
        'get تقرير ١٢٣.pdf from my pc من فضلك',
      ]) {
        final InterpretResult result = interpreter.interpret(said);
        expect(result.outcome, InterpretOutcome.matched, reason: said);
        expect(result.command?.action, AgentActions.fileFetch, reason: said);
        expect(
          result.command?.arguments['filename'],
          'تقرير ١٢٣.pdf',
          reason: said,
        );
        expect(result.command?.arguments['deviceName'], 'pc', reason: said);
      }
      final String mapped = canonicalMultilingualCommand('افتح ملف ١٢٣.pdf');
      expect(mapped, contains('١٢٣'));
      expect(mapped, isNot(contains('123')));
    });

    test('RTL text keeps file paths, Arabic digits and three languages', () {
      const String pathText =
          'افتح الملف /home/tvcraft/user/report-١٢٣.pdf الآن';
      final String shownPath = formatMixedDirection(pathText);
      expect(
        shownPath,
        contains('\u2066/home/tvcraft/user/report-١٢٣.pdf\u2069'),
      );
      expect(withoutIsolates(shownPath), pathText);

      const String attack = 'افتح /home/tvcraft/report\u202etxt.pdf الآن';
      final String shownAttack = formatMixedDirection(attack);
      expect(shownAttack.contains('\u202e'), isFalse);
      expect(
        shownAttack,
        contains('\u2066/home/tvcraft/reporttxt.pdf\u2069'),
      );
      expect(
        withoutIsolates(shownAttack),
        'افتح /home/tvcraft/reporttxt.pdf الآن',
      );

      const String triple = 'افتح Chrome puis volume up 7 مرات';
      final String shownTriple = formatMixedDirection(triple);
      expect(
        shownTriple,
        contains('\u2066Chrome puis volume up 7\u2069'),
      );
      expect(withoutIsolates(shownTriple), triple);
      // Hidden controls never survive paint-time formatting.
      expect(
        formatMixedDirection('افتح Chrome\u200b\u2066 الساعة 7').contains('\u200b'),
        isFalse,
      );
    });
  });

  group('timer and alarm rules', () {
    Routine wakeRoutine() => Routine(
      id: 'wake-1',
      name: 'sleep alarm',
      occurrences: const <RoutineOccurrence>[],
      steps: const <RoutineStep>[
        RoutineStep(
          action: 'alarm_set',
          params: <String, dynamic>{'hour': 7, 'minute': 0},
        ),
      ],
    );

    test('a faked routine alarm id or test alarm never fires a wake routine',
        () {
      final Routine wake = wakeRoutine();
      final String own = routineAlarmId(wake.id, 7, 0);
      expect(alarmMayTriggerRoutine(wake, alarmId: own, testAlarm: false),
          isTrue);
      for (final String fake in <String>[
        '$own-extra',
        'nexus-routine-wake-1-08-00',
        'nexus-routine-wake-1-7-0',
        'nexus-routine-wake-1-07-00-test',
        'nexus-routine-wake-1-07-60',
        'nexus-routine-wake-10-07-00',
        'nexus-routine-other-07-00',
        'test-alarm-7-0',
        'test_alarm_7',
        'TEST_7',
        'test timer',
      ]) {
        expect(
          alarmMayTriggerRoutine(wake, alarmId: fake, testAlarm: false),
          isFalse,
          reason: fake,
        );
      }
      expect(alarmMayTriggerRoutine(wake, alarmId: own, testAlarm: true),
          isFalse);
      expect(isTestAlarm('test_alarm_7'), isTrue);
      expect(isTestAlarm('test'), isTrue);
      expect(isTestAlarm(own), isFalse);
    });

    test('an alarm with timer fields or a timer with alarm fields is refused',
        () {
      for (final String bad in <String>[
        '{"action":"set_alarm","hour":7,"minute":0,"seconds":300}',
        '{"action":"set_alarm","hour":7,"minute":0,"minutes":5}',
        '{"action":"set_alarm","hour":7,"minute":0,"duration":300}',
        '{"action":"set_alarm","hour":7,"minute":0,"countdown":300}',
        '{"action":"set_timer","seconds":300,"hour":7}',
        '{"action":"set_timer","seconds":300,"minute":0}',
        '{"action":"set_timer","seconds":300,"alarm":true}',
      ]) {
        expect(SystemActionCall.tryParse(bad), isNull, reason: bad);
      }
      expect(
        SystemActionCall.tryParse(
          '{"action":"set_alarm","hour":7,"minute":0}',
        )?.action,
        'set_alarm',
      );
      expect(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":300}')
            ?.action,
        'set_timer',
      );
    });

    test('test-created timer and alarm do not survive a restart; ledger empty',
        () async {
      final Directory dir =
          Directory.systemTemp.createTempSync('r48-restart-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final List<MethodCall> reminderCalls = <MethodCall>[];
      const MethodChannel reminders =
          MethodChannel('dev.nexus.nexus/reminders');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(reminders, (MethodCall call) async {
        reminderCalls.add(call);
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(reminders, null);
      });

      final NexusStore store =
          NexusStore(explicitPath: '${dir.path}/state.json');
      await store.load();
      final TestAlarmLedger ledger = TestAlarmLedger();
      final List<String> platformIds = <String>[];
      final _FakeAlarmScheduler alarms =
          _FakeAlarmScheduler(ledger, platformIds);
      final _FakeTimerScheduler timers =
          _FakeTimerScheduler(ledger, platformIds);
      addTearDown(() {
        alarms.removeAll();
        timers.removeAll();
      });

      // This app instance makes one test alarm and one test timer.
      await alarms.schedule(
        hour: 7,
        minute: 0,
        now: DateTime(2026, 12, 28, 6, 0),
        label: 'test alarm',
      );
      timers.schedule(300);
      expect(ledger.length, 2);
      expect(platformIds, hasLength(2));
      await store.save();

      // Shut down and start again from the same state file.
      await store.save();
      final NexusStore restarted =
          NexusStore(explicitPath: '${dir.path}/state.json');
      await restarted.load();
      expect(restarted.agentReminders, isEmpty);
      final ReminderEngine engine = ReminderEngine()
        ..seed(restarted.agentReminders);
      final ReminderAlarms restartedAlarms = ReminderAlarms();
      await restartedAlarms.sync(engine.reminders);
      expect(
        reminderCalls.where((MethodCall c) => c.method == 'scheduleReminder'),
        isEmpty,
        reason: 'a test timer/alarm must not be re-armed after restart',
      );

      // The test itself removes both test records and proves the desk is clean.
      alarms.removeAll();
      timers.removeAll();
      expect(ledger.isEmpty, isTrue);
      expect(platformIds, isEmpty);
      expect(alarms.scheduled, isEmpty);
      expect(timers.timers, isEmpty);
      engine.dispose();
    });
  });
}
