// Round-thirteen attacks: quote redaction variants, unquoted tails on allowed
// prefixes, multi-write continuations, LogService bypasses, remaining raw
// error/path debugPrints, reminder URI/id validation, open-window punctuation
// and backup coverage for app-support files.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show DebugPrintCallback, debugPrint;
import 'package:flutter/services.dart'
    show
        EventChannel,
        MethodCall,
        MethodChannel,
        StandardMethodCodec;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/log_service.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/open_listen_window.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/system_actions.dart';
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
        channel: MethodChannel('round13_wake'),
        audio: const EventChannel('round13_wake_audio'),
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
  String? phrase;
  @override
  Future<void> configure(String language) async {}
  @override
  Future<void> playCue() async => events.add('cue');
  @override
  Future<String?> listen() async {
    events.add('listen');
    return phrase;
  }

  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async => true;
  @override
  Future<ActionResult> deviceAction(
    String action,
    Map<String, dynamic> args,
  ) async {
    events.add('device:$action');
    return const ActionResult(true, 'Battery at 82%.');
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    NexusLog.resetForTest();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogService.debugReset();
  });

  tearDown(LogService.debugReset);

  group('1. quote redaction variants and unquoted tails', () {
    test('single, backtick, curly, nested, JSON and newline quotes redact',
        () {
      for (final String line in <String>[
        "NEXUS command: transcript 'private single'",
        'NEXUS command: transcript `private backtick`',
        'NEXUS command: transcript "outer "inner double secret" end"',
        "NEXUS command: transcript 'outer 'inner single secret' end'",
        'NEXUS command: transcript “curly double secret”',
        'NEXUS command: transcript ‘curly single secret’',
        'NEXUS command: transcript ’right curly secret’',
        'NEXUS command: {"text":"json private words"}',
        'NEXUS command: transcript "first line\nsecond private line"',
        'NEXUS command: transcript "json \\"escaped secret\\" tail"',
        "NEXUS command: transcript 'unclosed single private tail",
        'NEXUS command: transcript `unclosed backtick private tail',
        'NEXUS command: transcript "unclosed double private tail',
      ]) {
        NexusLog.line(line);
      }
      NexusLog.platformLine(
        "NEXUS ROUTINE: offer 'platform single private'",
      );
      NexusLog.platformLine(
        'NEXUS LISTEN: window action blocked `platform backtick private`',
      );
      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'private single',
        'private backtick',
        'inner double secret',
        'inner single secret',
        'curly double secret',
        'curly single secret',
        'right curly secret',
        'json private words',
        'second private line',
        'escaped secret',
        'unclosed single private tail',
        'unclosed backtick private tail',
        'unclosed double private tail',
        'platform single private',
        'platform backtick private',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }
      expect(NexusLog.lines.where((String l) => l.contains('[redacted]')),
          isNotEmpty);
    });

    test('an unquoted private tail after every allowed prefix is redacted', () {
      const List<String> prefixes = <String>[
        'NEXUS chat:',
        'NEXUS command:',
        'NEXUS listen:',
        'NEXUS wake:',
        'NEXUS routine:',
        'NEXUS voice:',
        'NEXUS clarify:',
        'NEXUS training:',
        'NEXUS swipe:',
        'mic:',
        'speech:',
        'audio:',
      ];
      for (final String prefix in prefixes) {
        NexusLog.line('$prefix private tail words');
        NexusLog.platformLine('${prefix.toUpperCase()} private tail words');
      }
      final String all = NexusLog.lines.join('\n');
      expect(all, isNot(contains('private tail words')));
      expect(all, isNot(contains('PRIVATE TAIL WORDS')));
      expect(
        NexusLog.lines.where((String l) => l.endsWith('[redacted]')).length,
        prefixes.length * 2,
      );
    });

    test('normal safe structured lines still keep their diagnostic shape', () {
      NexusLog.line('NEXUS chat: error kind=http detail=secret path');
      NexusLog.line('NEXUS listen: open window answer [redacted] kind=time');
      NexusLog.line('NEXUS routine: run "[redacted]" steps=2');
      NexusLog.line('NEXUS wake: mic busy, paused');
      NexusLog.line('NEXUS swipe: swipe_left requested');
      NexusLog.line('mic:start 2026-12-25T01:02:03.000Z mode=wake');
      NexusLog.line('mic:stop 2026-12-25T01:02:03.000Z reason=final');
      NexusLog.line('speech: heard 12 chars (peak -42dB)');
      NexusLog.line('audio: music ducked 10 -> 2');
      expect(NexusLog.lines, contains('NEXUS chat: error kind=http detail=[redacted]'));
      expect(NexusLog.lines, contains('NEXUS listen: open window answer [redacted] kind=time'));
      expect(NexusLog.lines, contains('NEXUS routine: run "[redacted]" steps=2'));
      expect(NexusLog.lines, contains('NEXUS wake: mic busy, paused'));
      expect(NexusLog.lines, contains('NEXUS swipe: swipe_left requested'));
      expect(NexusLog.lines, contains('speech: heard 12 chars (peak -42dB)'));
      expect(NexusLog.lines, contains('audio: music ducked 10 -> 2'));
    });

    test('three writes and multi-line quotes never leak a continuation', () {
      NexusLog.line('NEXUS command: transcript "first');
      NexusLog.line('private second');
      NexusLog.line('private third"');
      NexusLog.platformLine('private fourth');
      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'private second',
        'private third',
        'private fourth',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }

      final LogService log = LogService();
      log.log('NEXUS command: transcript "first');
      log.log('private LogService second');
      log.log('private LogService third"');
      log.log('safe line after the closing quote');
      final String ring = log.exportText();
      expect(ring, isNot(contains('private LogService second')));
      expect(ring, isNot(contains('private LogService third')));
      expect(ring, contains('safe line after the closing quote'));
    });
  });

  group('2. LogService sanitizes output and bypass paths are closed', () {
    test('installed wrapper sanitizes both Developer Logs and original output',
        () {
      final List<String> printed = <String>[];
      final DebugPrintCallback original = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) printed.add(message);
      };
      addTearDown(() => debugPrint = original);
      LogService.install();
      debugPrint('debug said "private double speech" and \'private single\'');
      debugPrint('open "private continuation begins');
      debugPrint('private continuation ends"');
      final String out = printed.join('\n');
      final String ring = LogService.instance.exportText();
      for (final String secret in <String>[
        'private double speech',
        'private single',
        'private continuation begins',
        'private continuation ends',
      ]) {
        expect(out, isNot(contains(secret)), reason: 'logcat: $secret');
        expect(ring, isNot(contains(secret)), reason: 'ring: $secret');
      }
      expect(out, contains('[redacted]'));
      expect(ring, contains('[redacted]'));
    });

    test('main guards print and zone errors; no production print bypass remains',
        () {
      final String mainFile = File('lib/main.dart').readAsStringSync();
      expect(mainFile, contains('runZonedGuarded'));
      expect(mainFile, contains('ZoneSpecification'));
      expect(mainFile, contains('LogService.instance.log(line)'));
      expect(mainFile, contains('NexusLog.sanitizeForDisplay(line)'));
      expect(mainFile, contains('NEXUS error: \${error.runtimeType}'));

      final List<String> bad = <String>[];
      for (final FileSystemEntity entity
          in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        for (final String line in entity.readAsLinesSync()) {
          final String trimmed = line.trim();
          if (trimmed.startsWith('//')) continue;
          if (RegExp(r'(?<![A-Za-z0-9_.])print\s*\(').hasMatch(trimmed)) {
            bad.add('${entity.path}: $trimmed');
          }
          if (trimmed.contains('debugPrintThrottled')) {
            bad.add('${entity.path}: $trimmed');
          }
          if (RegExp(r'\bstderr\.(write|writeln)\b').hasMatch(trimmed)) {
            bad.add('${entity.path}: $trimmed');
          }
        }
      }
      expect(bad, isEmpty, reason: bad.join('\n'));

      final String openWake =
          File('third_party/open_wake_word/lib/open_wake_word.dart')
              .readAsStringSync();
      expect(openWake, isNot(contains("print('Failed")));
      expect(openWake, isNot(contains("print('Speaker")));
      expect(openWake, contains(r'${e.runtimeType}'));
    });

    test('platform-channel diagnostic handler redacts quote variants',
        () async {
      NexusLog.install();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        'dev.nexus.nexus/diag',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('line', <String, Object?>{
            'line': 'NEXUS voice: heard `platform channel secret`',
          }),
        ),
        (ByteData? data) {},
      );
      await Future<void>.delayed(Duration.zero);
      final String all = NexusLog.lines.join('\n');
      expect(all, isNot(contains('platform channel secret')));
      expect(all, isNot(contains('platform channel')));
    });
  });

  group('3. remaining debugPrint and native log paths use no raw errors/paths',
      () {
    test('round-twelve files and native reminder logs no longer print raw text',
        () {
      final String transfer =
          File('lib/mesh/file_transfer_service.dart').readAsStringSync();
      expect(transfer, isNot(contains(r'NEXUS mouse: $error')));
      expect(transfer, isNot(contains(r'NEXUS mouse: $event')));
      expect(transfer, isNot(contains(r'control: ${path.name} from $name')));
      expect(transfer, contains(r'control: accepted path=${path.name}'));

      final String ai = File('lib/core/local_ai_service.dart').readAsStringSync();
      expect(ai, isNot(contains(r'AI: ${error.message}')));
      expect(ai, contains('on-device model missing'));

      final String main = File('lib/main_ui.dart').readAsStringSync();
      expect(main, isNot(contains(r'PING: no native notification ($error)')));
      expect(main, isNot(contains(r'WELCOME: could not look for a model ($error)')));
      expect(main, isNot(contains(r'CONNECT: retry failed ($error)')));

      final String wake = File('lib/mesh/wake_background.dart').readAsStringSync();
      expect(wake, isNot(contains(r'background listen failed ($error)')));
      expect(wake, isNot(contains(r'background handling failed ($error)')));
      expect(wake, contains('background listen failed (\${error.runtimeType})'));

      for (final String path in <String>[
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
        'android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt',
      ]) {
        final String source = File(path).readAsStringSync();
        expect(source, isNot(contains(r'Log.w("${')), reason: path);
        expect(source, isNot(contains(r'${e.message}')), reason: path);
        expect(source, contains(r'e.javaClass.simpleName'), reason: path);
      }
    });

    test('weakest remaining debugPrint paths no longer emit facts, stderr or '
        'paths', () {
      final String memory =
          File('lib/core/memory_service.dart').readAsStringSync();
      expect(memory, isNot(contains(r'ignored a tag the user did not say ($fact)')));
      expect(memory, contains(r'(${fact.length} chars)'));
      expect(memory, isNot(contains(r'($error)')));
      final String tls = File('lib/core/link_tls.dart').readAsStringSync();
      expect(tls, isNot(contains(r'using temp: $error')));
      final String cable =
          File('lib/core/cable_pairing.dart').readAsStringSync();
      expect(cable, isNot(contains(r'${result.stderr}')));
      final String updater = File('lib/mesh/updater.dart').readAsStringSync();
      expect(updater, isNot(contains(r'${extract.stderr}')));
      expect(updater, isNot(contains(r'Android install failed: $e')));
      final String serial =
          File('lib/mesh/serial_bridge.dart').readAsStringSync();
      expect(serial, isNot(contains(r'could not open ${info.port}')));
      final String voice = File('lib/core/voiceprint.dart').readAsStringSync();
      expect(voice, isNot(contains(r'prompt flag ($error)')));
    });
  });

  group('4. reminder ids, URI data and stale cancel', () {
    test('URI-breaking and very long ids sync without crashing; duplicates '
        'collapse to the newest', () async {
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
      final String weird = 'r-../?query#hash%20 space 空';
      final String longId = 'r-${'x' * 600}';
      await alarms.sync(<Reminder>[
        Reminder(id: weird, text: 'first', dueAt: due),
        Reminder(id: longId, text: 'long one', dueAt: due),
        Reminder(id: 'r-dup', text: 'old duplicate', dueAt: due),
        Reminder(id: 'r-dup', text: 'new duplicate', dueAt: due),
      ]);
      expect(calls.length, 3);
      final Map<dynamic, dynamic> weirdArgs =
          calls[0].arguments as Map<dynamic, dynamic>;
      expect(weirdArgs['id'], weird);
      expect(weirdArgs['notificationId'], ReminderAlarms.notificationId(weird));
      final Map<dynamic, dynamic> longArgs =
          calls[1].arguments as Map<dynamic, dynamic>;
      expect(longArgs['id'], longId);
      final Map<dynamic, dynamic> dupArgs =
          calls[2].arguments as Map<dynamic, dynamic>;
      expect(dupArgs['id'], 'r-dup');
      expect(dupArgs['text'], 'new duplicate');

      calls.clear();
      await alarms.sync(<Reminder>[
        Reminder(id: weird, text: 'first', dueAt: due),
        Reminder(id: 'r-dup', text: 'new duplicate', dueAt: due, fired: true),
      ]);
      expect(
        calls.where((MethodCall c) => c.method == 'cancelReminder').length,
        2,
      );
    });

    test('native URI uses encoded id and receivers reject mismatched data URI',
        () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, contains('Uri.encode(id)'));
      expect(alarms, contains('nexus://reminder-alarm/'));
      expect(alarms, contains('internal fun dataMatches('));
      expect(alarms, contains('uriNotificationId != notificationId'));
      expect(alarms, contains('uriId == id'));
      expect(alarms, contains('if (!ReminderAlarms.dataMatches(intent, intentId, notificationId)) return'));
      expect(alarms, contains('targets.add(savedId to savedNotificationId)'));
      expect(alarms, contains('storageKey(id, notificationId)'));

      final String location = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt',
      ).readAsStringSync();
      expect(location, contains('internal fun fenceDataMatches('));
      expect(location, contains('if (!LocationReminders.fenceDataMatches(intent, id)) return'));
      expect(location, contains('data.pathSegments.joinToString("/") == id'));
    });
  });

  group('5. open-window punctuation and repeated wake word', () {
    test('fences, bullets, numbering, ellipsis, CJK, RTL and repeated word close',
        () async {
      for (final String phrase in <String>[
        '```\nNexus open camera\n```',
        '```text\nNexus open camera\n```',
        '```json Nexus open camera```',
        '1. Nexus open camera',
        '1) Nexus open camera',
        '- Nexus open camera',
        '• Nexus open camera',
        '· Nexus open camera',
        '…Nexus open camera',
        '...Nexus: open camera',
        '。Nexus open camera',
        '、「Nexus」 open camera',
        '\u200FNexus open camera',
        '\u202ENexus open camera',
        '\uFEFF**Nexus** open camera',
        'Please Nexus open camera. Nexus open camera.',
        'Nexus, Nexus open camera',
      ]) {
        final _FakePlatform platform = _FakePlatform();
        final WakeWordController controller = WakeWordController(
          engine: _FakeEngine(),
          platform: platform,
          cooldown: Duration.zero,
        );
        final _FakeIo io = _FakeIo()..phrase = phrase;
        final _FakeBackend backend = _FakeBackend();
        final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
          controller: controller,
          io: io,
          handler: WakeBackgroundHandler(
            io: io,
            actions: DeviceSystemActions(backend: backend),
          ),
        );
        addTearDown(() async {
          await platform.incoming.close();
        });
        final OpenListenReply? reply = await coordinator.handleFollowUpNow();
        expect(reply?.blocked, isTrue, reason: phrase);
        expect(backend.calls, isEmpty, reason: phrase);
        expect(coordinator.openWindow.isOpen, isFalse, reason: phrase);
      }
    });
  });

  group('6. backup rules cover app-support private files', () {
    test('both rule files exclude the whole app-support file domain', () {
      for (final String path in <String>[
        'android/app/src/main/res/xml/backup_rules.xml',
        'android/app/src/main/res/xml/data_extraction_rules.xml',
      ]) {
        final String rules = File(path).readAsStringSync();
        expect(
          rules,
          contains('<exclude domain="file" path="." />'),
          reason: path,
        );
        for (final String tag in <String>[
          '<exclude domain="root" path="app_flutter" />',
          '<exclude domain="sharedpref" path="nexus_reminders.xml" />',
          '<exclude domain="sharedpref" path="nexus_location_reminders.xml" />',
          '<exclude domain="sharedpref" path="nexus_reminders_shown.xml" />',
        ]) {
          expect(rules, contains(tag), reason: '$path missing $tag');
        }
      }
      // Private support files that used to be missed: agents, run log,
      // revert scripts and models all live under the file domain.
      for (final String path in <String>[
        'lib/core/agent/agent_store.dart',
        'lib/core/agent/run_log.dart',
        'lib/core/agent/agent_tools.dart',
        'lib/core/llm.dart',
      ]) {
        expect(
          File(path).readAsStringSync(),
          contains('getApplicationSupportDirectory'),
          reason: path,
        );
      }
    });
  });
}
