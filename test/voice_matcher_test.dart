// Sound-alike command matching over the whole phrase and the installed apps.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show EventChannel, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart' show AgentActions;
import 'package:nexus/core/app_dictionary.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/mic_access.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/voice_matcher.dart';
import 'package:nexus/mesh/file_transfer_service.dart'
    show NexusRequestResult;
import 'package:nexus/mesh/mesh_service.dart' show MeshService;
import 'package:nexus/mesh/wake_word.dart';
import 'package:nexus/main_ui.dart'
    show HomeTab, NexusTheme;

const List<String> kTestApps = <String>[
  'Musify',
  'Pulsify',
  'YouTube',
  'Spotify',
  'Chrome',
  'Firefox',
  'Files',
  'Settings',
  'Camera',
  'Clock',
  'Messages',
  'Phone',
  'Calculator',
  'Instagram',
  'Discord',
  'Telegram',
];

List<InstalledApp> appsFrom(List<String> names, {String source = 'phone'}) =>
    <InstalledApp>[
      for (final String name in names)
        InstalledApp(name: name, package: 'com.test.${name.toLowerCase()}', source: source),
    ];

void main() {
  group('whole-phrase sound-alike matching', () {
    final List<InstalledApp> apps = appsFrom(kTestApps);

    test('at least twelve wrong transcripts map to the right action or app', () {
      final Map<String, (String, Map<String, Object?>)> cases =
          <String, (String, Map<String, Object?>)>{
            'open music fille': ('open_music_folder', <String, Object?>{}),
            'opne musify': ('open_app', <String, Object?>{'app_name': 'Musify'}),
            'open you tube': ('open_app', <String, Object?>{'app_name': 'YouTube'}),
            'set an alarm for seven': (
              'set_alarm',
              <String, Object?>{'hour': 7, 'minute': 0},
            ),
            'open music if i': ('open_app', <String, Object?>{'app_name': 'Musify'}),
            'open spotfy': ('open_app', <String, Object?>{'app_name': 'Spotify'}),
            'open youtub': ('open_app', <String, Object?>{'app_name': 'YouTube'}),
            'open chrom': ('open_app', <String, Object?>{'app_name': 'Chrome'}),
            'open telgram': ('open_app', <String, Object?>{'app_name': 'Telegram'}),
            'open instagrm': (
              'open_app',
              <String, Object?>{'app_name': 'Instagram'},
            ),
            'open calculater': (
              'open_app',
              <String, Object?>{'app_name': 'Calculator'},
            ),
            'open setings': ('open_app', <String, Object?>{'app_name': 'Settings'}),
            'open fire fox': ('open_app', <String, Object?>{'app_name': 'Firefox'}),
            'open discrd': ('open_app', <String, Object?>{'app_name': 'Discord'}),
            'play musc': ('play_music', <String, Object?>{}),
          };
      expect(cases.length, greaterThanOrEqualTo(12));
      for (final MapEntry<String, (String, Map<String, Object?>)> entry
          in cases.entries) {
        final VoiceMatchResult result = VoiceMatcher.match(
          entry.key,
          apps: apps,
        );
        expect(result.hasMatch, isTrue, reason: entry.key);
        expect(result.ambiguous, isFalse, reason: entry.key);
        final VoiceCandidate best = result.best!;
        expect(best.call?.action, entry.value.$1, reason: entry.key);
        expect(best.call?.args, entry.value.$2, reason: entry.key);
      }
    });

    test('guess reports the phrase it heard when the transcript was unclear', () {
      final VoiceMatchResult result = VoiceMatcher.match(
        'open music if i',
        apps: apps,
      );
      expect(result.guess, isTrue);
      expect(result.best!.canonical, 'open Musify');
      expect(result.best!.label, 'Musify');

      final VoiceMatchResult alarm = VoiceMatcher.match(
        'set an alarm for sevven',
        apps: apps,
      );
      expect(alarm.hasMatch, isTrue);
      expect(alarm.best!.call?.action, 'set_alarm');
      expect(alarm.best!.call?.args['hour'], 7);
    });

    test('every installed app name TV cares about is found in the dictionary', () {
      for (final String name in kTestApps) {
        final VoiceMatchResult result = VoiceMatcher.match(
          'open $name',
          apps: apps,
        );
        expect(result.hasMatch, isTrue, reason: name);
        expect(result.best!.call?.action, 'open_app', reason: name);
        expect(result.best!.call?.args['app_name'], name, reason: name);
      }
    });

    test('the installed list is the source, not a hardcoded test list', () {
      final List<InstalledApp> custom = <InstalledApp>[
        const InstalledApp(name: 'Zephyr Notes', package: 'com.custom.zephyr'),
      ];
      final VoiceMatchResult result = VoiceMatcher.match(
        'open zephyr notes',
        apps: custom,
      );
      expect(result.hasMatch, isTrue);
      expect(result.best!.call?.args['app_name'], 'Zephyr Notes');
    });

    test('close top two or weak command asks instead of running', () {
      final List<InstalledApp> twins = appsFrom(<String>['Musify', 'Musicify']);
      final VoiceMatchResult result = VoiceMatcher.match(
        'opne musify',
        apps: twins,
      );
      expect(result.ambiguous, isTrue);
      expect(result.top, hasLength(2));
      expect(result.top.map((VoiceCandidate c) => c.label), <String>[
        'Musify',
        'Musicify',
      ]);

      final VoiceMatchResult weak = VoiceMatcher.match(
        'open qqqzzz',
        apps: twins,
      );
      expect(weak.ambiguous, isTrue);
    });

    test('a spoken answer picks one option by sound', () {
      final List<InstalledApp> twins = appsFrom(<String>['Musify', 'Musicify']);
      final VoiceMatchResult result = VoiceMatcher.match(
        'opne musify',
        apps: twins,
      );
      final VoiceCandidate? picked = VoiceMatcher.matchAnswer(
        'Musicify',
        result.top,
      );
      expect(picked?.label, 'Musicify');
      final VoiceCandidate? other = VoiceMatcher.matchAnswer(
        'musify',
        result.top,
      );
      expect(other?.label, 'Musify');
    });
  });

  group('installed app dictionary', () {
    tearDown(AppDictionary.resetForTest);

    test('reads phone and PC lists, caches them, and uses both for matching', () async {
      AppDictionary.resetForTest();
      AppDictionary.phoneLoader = () async => appsFrom(<String>['Musify']);
      AppDictionary.pcLoader = () async => appsFrom(
        <String>['Visual Studio Code'],
        source: 'pc',
      );
      await AppDictionary.ensureLoaded();

      expect(AppDictionary.phoneApps.single.name, 'Musify');
      expect(AppDictionary.pcApps.single.name, 'Visual Studio Code');
      expect(AppDictionary.hasApps, isTrue);
      final VoiceMatchResult pc = VoiceMatcher.match(
        'open visual studio code',
      );
      expect(pc.hasMatch, isTrue);
      expect(pc.best!.pcText, 'open Visual Studio Code');
      expect(pc.best!.call, isNull);

      // The PC agent can report its list directly.
      AppDictionary.reportPcApps(<Map<String, String>>[
        <String, String>{'name': 'GIMP', 'package': 'org.gimp.gimp'},
      ]);
      final VoiceMatchResult gimp = VoiceMatcher.match('open gimp');
      expect(gimp.best!.pcText, 'open GIMP');
    });
  });

  group('wake-word ask and spoken answer', () {
    void androidTestWidgets(
      String description,
      Future<void> Function(WidgetTester) body,
    ) {
      testWidgets(description, (WidgetTester tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          await body(tester);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    late _FakeSpeechInput mic;
    late _FakeSpeechOutput speech;
    late _FakePhoneBackend phone;
    late _RecordingWake wake;

    Future<void> pumpHome(WidgetTester tester) async {
      final Directory dir = Directory.systemTemp.createTempSync('nexus_match');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final NexusStore store = NexusStore(explicitPath: '${dir.path}/store.json');
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'phone-1', name: 'Phone', platform: 'android'),
        store: store,
      );
      store.wakeWord = true;
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: NexusTheme.light(),
          home: Scaffold(body: HomeTab(mesh: mesh, onWake: () {})),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    Future<void> wakeAndSay(WidgetTester tester, String text) async {
      final int before = mic.listens;
      wake.fireWakeForTest();
      await tester.pump();
      await tester.pump();
      expect(mic.listens, before + 1);
      final String prompt = speech.said.lastWhere(
        (String s) => s.startsWith('Say ') && s.endsWith(' to continue.'),
      );
      mic.hear(prompt.substring(4, prompt.length - ' to continue.'.length));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(mic.listens, before + 2, reason: 'challenge then command');
      mic.say(text);
      mic.hear(text);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
    }

    setUp(() {
      DeviceCapabilities.override = () => const DeviceCapabilities(
        platformOverride: TargetPlatform.android,
        ramBytes: 8 * 1024 * 1024 * 1024,
      );
      Onboarding.debugOverride = true;
      MicrophoneAccess.debugReset();
      MicrophoneAccess.debugRequestOverride = () async =>
          const MicrophonePermissionResult(granted: true, message: null);
      mic = _FakeSpeechInput();
      SpeechInput.override = () => mic;
      speech = _FakeSpeechOutput();
      SpeechOutput.override = () => speech;
      phone = _FakePhoneBackend();
      SystemActions.override = () => DeviceSystemActions(
        backend: phone,
        clock: () => DateTime(2026, 12, 22, 20, 56),
      );
      wake = _RecordingWake();
      WakeWord.resetForTest();
      WakeWord.debugSetCurrent(wake);
      PairedDevices.override = () => PairedDevices(
        store: MemoryPairedDevicesStore(<PairedDevice>[]),
        seed: const <PairedDevice>[],
      );
      HomeTab.wakePcSendOverride = null;
      ChatLog.override = () => ChatLog(store: MemoryChatLogStore());
      NexusLog.resetForTest();
      AppDictionary.resetForTest();
      AppDictionary.phoneLoader = () async => appsFrom(kTestApps);
    });

    tearDown(() {
      ChatLog.override = null;
      ChatLog.debugReset();
      NexusLog.resetForTest();
      DeviceCapabilities.override = null;
      Onboarding.debugOverride = null;
      MicrophoneAccess.debugRequestOverride = null;
      SpeechInput.override = null;
      SpeechOutput.override = null;
      SystemActions.override = null;
      HomeTab.wakePcSendOverride = null;
      PairedDevices.override = null;
      PairedDevices.debugReset();
      WakeWord.resetForTest();
      AppDictionary.resetForTest();
    });

    androidTestWidgets('ambiguous ask waits, then the spoken answer runs it', (
      tester,
    ) async {
      final List<InstalledApp> twins = appsFrom(<String>['Musify', 'Musicify']);
      AppDictionary.phoneLoader = () async => twins;
      phone.reply = const ActionResult(true, 'Opened Musicify.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'opne musify');

      expect(phone.calls, isEmpty, reason: 'nothing runs on an unclear phrase');
      expect(
        speech.said,
        contains('Did you mean Musify or Musicify?'),
      );
      expect(
        NexusLog.lines,
        contains(
          'NEXUS command: ambiguous "[redacted]" options=Musify|Musicify',
        ),
      );

      expect(mic.listens, 3, reason: 'challenge, command, then the answer');
      mic.hear('Musicify');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$1, AgentActions.appOpen);
      expect(phone.calls.single.$2['query'], 'Musicify');
      expect(
        NexusLog.lines,
        contains('NEXUS command: answer "[redacted]" picked=Musicify'),
      );
    });

    androidTestWidgets('a guess asks Right? and runs only after yes', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened Musify.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'open music if i');

      expect(phone.calls, isEmpty);
      expect(speech.said, contains('I heard open Musify. Right?'));
      expect(mic.listens, 3, reason: 'challenge, command, then the guess answer');
      mic.hear('yes');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$2['query'], 'Musify');
      expect(
        NexusLog.lines,
        contains('NEXUS command: answer "[redacted]" picked=Musify'),
      );
    });

    androidTestWidgets('installed list opens YouTube from open you tube', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened YouTube.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'open you tube');

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$2['query'], 'YouTube');
      expect(find.text('Opened YouTube.'), findsOneWidget);
    });

    androidTestWidgets('the PC agent app list routes a PC app to the PC', (
      tester,
    ) async {
      AppDictionary.pcLoader = () async => appsFrom(
        <String>['Visual Studio Code'],
        source: 'pc',
      );
      PairedDevices.override = () => PairedDevices(
        store: MemoryPairedDevicesStore(<PairedDevice>[]),
        seed: const <PairedDevice>[
          PairedDevice(
            id: 'pc-1',
            name: 'Study PC',
            publicKey: 'pc-key',
            platform: 'linux',
            addresses: <String>['127.0.0.1'],
            port: 9000,
            code: 'control-key',
          ),
        ],
      );
      String? sent;
      HomeTab.wakePcSendOverride = (PairedDevice device, String command) async {
        sent = command;
        return const NexusRequestResult(ok: true, message: 'Sent to Study PC.');
      };
      await pumpHome(tester);
      await wakeAndSay(tester, 'open visual studio code');

      expect(phone.calls, isEmpty);
      expect(sent, 'open Visual Studio Code');
      expect(find.textContaining('Sent to Study PC.'), findsOneWidget);
    });
  });
}

class _FakeSpeechInput extends SpeechInput {
  final StreamController<String> _partials =
      StreamController<String>.broadcast();
  final StreamController<double> _rms = StreamController<double>.broadcast();
  Completer<String?>? _open;
  int listens = 0;

  @override
  bool get available => true;

  @override
  Stream<String> get partials => _partials.stream;

  @override
  Stream<double> get rms => _rms.stream;

  @override
  Future<String?> listen() {
    listens++;
    return (_open = Completer<String?>()).future;
  }

  void say(String text) => _partials.add(text);
  void hear(String text) => _open?.complete(text);

  @override
  Future<void> playCue() async {}

  @override
  Future<void> finish() async {}

  @override
  Future<void> stop() async {
    _open?.complete(null);
    _open = null;
  }
}

class _FakeSpeechOutput extends SpeechOutput {
  final List<String> said = <String>[];
  final StreamController<void> _spoken = StreamController<void>.broadcast();

  @override
  bool get available => true;

  @override
  Stream<void> get spoken => _spoken.stream;

  @override
  Future<bool> speak(String text) async {
    said.add(text);
    _spoken.add(null);
    return true;
  }

  @override
  Future<void> stop() async {
    _spoken.add(null);
  }
}

class _FakePhoneBackend extends DeviceActionBackend {
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];
  ActionResult reply = const ActionResult(true, 'Done.');

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    return reply;
  }
}

class _NoWakeEngine implements WakeWordEngine {
  @override
  Future<bool> init() async => true;
  @override
  void processAudio(Int16List chunk) {}
  @override
  bool get isActivated => false;
  @override
  void destroy() {}
}

class _FakeWakePlatform extends WakeWordPlatform {
  _FakeWakePlatform()
    : super(
        channel: const MethodChannel('voice_match_wake'),
        audio: const EventChannel('voice_match_wake_audio'),
      );
  @override
  Future<bool> bringToFront() async => true;
}

class _RecordingWake extends WakeWordController {
  _RecordingWake()
    : super(engine: _NoWakeEngine(), platform: _FakeWakePlatform());
  @override
  Future<bool> start() async => true;
}
