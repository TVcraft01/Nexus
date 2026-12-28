// Where a phrase spoken after "Nexus" acts, and what the app shows for it.
//
// Phone actions run on the phone with no PC at all. Desktop commands go to the
// paired PC; when it is not reachable the user gets one plain line.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show EventChannel, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart' show AgentActions;
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/mic_access.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/voice_command_router.dart';
import 'package:nexus/mesh/file_transfer_service.dart' show NexusRequestResult;
import 'package:nexus/mesh/mesh_service.dart' show MeshService;
import 'package:nexus/mesh/wake_word.dart';
import 'package:nexus/main_ui.dart'
    show HomeTab, NexusSystemBubble, NexusTheme, kPcNotReachableLine;

class _FakeSpeechInput extends SpeechInput {
  final StreamController<String> _partials =
      StreamController<String>.broadcast();
  final StreamController<double> _rms = StreamController<double>.broadcast();
  Completer<String?>? _open;
  int listens = 0;
  int cues = 0;
  final List<String> events = <String>[];

  @override
  bool get available => true;

  @override
  Stream<String> get partials => _partials.stream;

  @override
  Stream<double> get rms => _rms.stream;

  @override
  Future<String?> listen() {
    listens++;
    events.add('listen');
    return (_open = Completer<String?>()).future;
  }

  void say(String text) => _partials.add(text);
  void hear(String text) => _open?.complete(text);

  @override
  Future<void> playCue() async {
    cues++;
    events.add('cue');
  }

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
  final List<ActionResult> queued = <ActionResult>[];

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    if (queued.isNotEmpty) return queued.removeAt(0);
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
        channel: const MethodChannel('wake_routing_test'),
        audio: const EventChannel('wake_routing_test_audio'),
      );
  @override
  Future<bool> bringToFront() async => true;
}

class _RecordingWake extends WakeWordController {
  _RecordingWake()
    : super(engine: _NoWakeEngine(), platform: _FakeWakePlatform());
  int starts = 0;

  @override
  Future<bool> start() async {
    starts++;
    return true;
  }
}

class _FakeMicAsk {
  int asks = 0;
  Future<MicrophonePermissionResult> call() async {
    asks++;
    return const MicrophonePermissionResult(granted: true, message: null);
  }
}

void main() {
  group('routing a spoken phrase', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
    });

    test('phone actions never go to the PC', () {
      final SpokenCommandPlan open = planSpokenCommand('open Pinterest');
      expect(open.target, SpokenTarget.phone, reason: 'open app');
      expect(open.phoneCall?.action, 'open_app');
      expect(open.phoneCall?.args['app_name'], 'Pinterest');

      final SpokenCommandPlan time = planSpokenCommand('what time is it');
      expect(time.target, SpokenTarget.phone, reason: 'time');
      expect(time.phoneCall?.action, 'get_time');

      final SpokenCommandPlan date = planSpokenCommand('what is the date');
      expect(date.target, SpokenTarget.phone, reason: 'date');
      expect(date.phoneCall?.action, 'get_time');

      final SpokenCommandPlan timer = planSpokenCommand(
        'set a timer for five minutes',
      );
      expect(timer.target, SpokenTarget.phone, reason: 'timer');
      expect(timer.phoneCall?.action, 'set_timer');
      expect(timer.phoneCall?.args['seconds'], 300);

      final SpokenCommandPlan alarm = planSpokenCommand('set an alarm for 7am');
      expect(alarm.target, SpokenTarget.phone, reason: 'alarm');
      expect(alarm.phoneCall?.action, 'set_alarm');

      final SpokenCommandPlan torch = planSpokenCommand('turn on the torch');
      expect(torch.target, SpokenTarget.phone, reason: 'torch');
      expect(torch.phoneCall?.action, 'set_flashlight');

      final SpokenCommandPlan volume = planSpokenCommand('set volume to 30');
      expect(volume.target, SpokenTarget.phone, reason: 'volume');
      expect(volume.phoneCall?.action, 'set_volume');

      expect(
        planSpokenCommand('open Pinterest on my phone').phoneCall?.action,
        'open_app',
      );
    });

    test('PC actions go to the PC, including open on the PC', () {
      expect(planSpokenCommand('scroll up on my PC').pcText, 'scroll up');
      expect(planSpokenCommand('scroll down on my PC').pcText, 'scroll down');
      expect(
        planSpokenCommand('open Calculator on the PC').pcText,
        'open Calculator',
      );
      expect(planSpokenCommand('click Save').pcText, 'click Save');
      expect(
        planSpokenCommand('find Send message').pcText,
        'find Send message',
      );
      expect(planSpokenCommand('stop').pcText, 'stop');
    });

    test('anything else is chat', () {
      expect(
        planSpokenCommand('what is the weather').target,
        SpokenTarget.chat,
      );
      expect(planSpokenCommand('how are you today').target, SpokenTarget.chat);
    });

    test('phone gestures stay on the phone and never go to the PC', () {
      for (final (String said, String action) in <(String, String)>[
        ('scroll down', 'swipe_up'),
        ('scroll up', 'swipe_down'),
        ('scroll to the top', 'scroll_top'),
        ('scroll to the bottom', 'scroll_bottom'),
        ('swipe left', 'swipe_left'),
        ('swipe right', 'swipe_right'),
        ('swipe to the left', 'swipe_left'),
        ('swipe left please', 'swipe_left'),
        ('swipe to the right', 'swipe_right'),
        ('swipe right please', 'swipe_right'),
        ('go back', 'go_back'),
        ('go home', 'go_home'),
        ('scroll down on my phone', 'swipe_up'),
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(said);
        expect(plan.target, SpokenTarget.phone, reason: said);
        expect(plan.phoneCall?.action, action, reason: said);
        expect(plan.pcText, isNull, reason: said);
        expect(plan.phoneCall?.args, isEmpty, reason: said);
      }
    });

    test('open an app beats play music, whatever the casing or wording', () {
      for (final String phrase in <String>[
        'open musify',
        'open Musify',
        'launch musify',
        'open my music app',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.phone, reason: phrase);
        expect(plan.phoneCall?.action, 'open_app', reason: phrase);
        expect(
          plan.phoneCall?.action,
          isNot('play_music'),
          reason: 'opening Musify must not play music: $phrase',
        );
      }
      expect(
        planSpokenCommand('open my music app').phoneCall?.args['app_name'],
        'music',
      );
      expect(planSpokenCommand('play music').phoneCall?.action, 'play_music');
      expect(
        planSpokenCommand('play my playlist').phoneCall?.action,
        'play_music',
      );
    });

    test('music file and folder phrases go to the files route', () {
      for (final String phrase in <String>[
        'open music file',
        'open my music',
        'open music folder',
        'open the music files',
        'opne music file',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.phone, reason: phrase);
        expect(plan.phoneCall?.action, 'open_music_folder', reason: phrase);
        expect(
          plan.phoneCall?.action,
          isNot('open_app'),
          reason: 'a file phrase must not open an app: $phrase',
        );
      }
    });

    test('bare music and musify still open the app', () {
      for (final String phrase in <String>[
        'open music',
        'open musify',
        'open Musify',
        'open my music app',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.phone, reason: phrase);
        expect(plan.phoneCall?.action, 'open_app', reason: phrase);
        expect(
          plan.phoneCall?.action,
          isNot('open_music_folder'),
          reason: 'bare music means the app: $phrase',
        );
      }
      expect(
        planSpokenCommand('open musify').phoneCall?.args['app_name'],
        'musify',
      );
      expect(
        planSpokenCommand('open music').phoneCall?.args['app_name'],
        'music',
      );
    });

    test('a song or file name searches local audio', () {
      final Map<String, String> phrases = <String, String>{
        'open song yesterday': 'yesterday',
        'open track 2': '2',
        'open yesterday.mp3': 'yesterday.mp3',
        'open hotline bling': 'hotline bling',
      };
      for (final MapEntry<String, String> entry in phrases.entries) {
        final SpokenCommandPlan plan = planSpokenCommand(entry.key);
        expect(plan.target, SpokenTarget.phone, reason: entry.key);
        expect(plan.phoneCall?.action, 'open_audio_file', reason: entry.key);
        expect(plan.phoneCall?.args['query'], entry.value, reason: entry.key);
      }
    });

    test('volume down and timer pages are phone actions', () {
      final SpokenCommandPlan down = planSpokenCommand('turn the volume down');
      expect(down.target, SpokenTarget.phone);
      expect(down.phoneCall?.action, 'set_volume');
      expect(down.phoneCall?.args['mode'], 'down');
      final SpokenCommandPlan timer = planSpokenCommand('open the timer');
      expect(timer.target, SpokenTarget.phone);
      expect(timer.phoneCall?.action, 'show_alarms');
      expect(timer.phoneCall?.args['what'], 'timers');
    });

    test('one utterance with several commands splits in order', () {
      final List<SpokenCommandPlan> plans = planSpokenCommands(
        'open musify and play my playlist',
      );
      expect(plans, hasLength(2));
      expect(plans[0].phoneCall?.action, 'open_app');
      expect(plans[0].phoneCall?.args['app_name'], 'musify');
      expect(plans[1].phoneCall?.action, 'play_music');

      final List<SpokenCommandPlan> two = planSpokenCommands(
        'turn the volume down and open the timer',
      );
      expect(two, hasLength(2));
      expect(two[0].phoneCall?.action, 'set_volume');
      expect(two[0].phoneCall?.args['mode'], 'down');
      expect(two[1].phoneCall?.action, 'show_alarms');

      final List<SpokenCommandPlan> comma = planSpokenCommands(
        'open Pinterest, what time is it',
      );
      expect(comma, hasLength(2));
      expect(comma[0].phoneCall?.action, 'open_app');
      expect(comma[1].phoneCall?.action, 'get_time');
    });

    test('an unclear part becomes a notice for that part only', () {
      final List<SpokenCommandPlan> plans = planSpokenCommands(
        'open Instagram and go to the real step',
      );
      expect(plans, hasLength(2));
      expect(plans[0].target, SpokenTarget.phone);
      expect(plans[1].target, SpokenTarget.notice);
      expect(plans[1].noticeLine, contains('go to the real step'));
    });
  });

  group('build 194 wake-then-command phrase sets', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
    });

    test(
      'every required flashlight and music phrase picks the right action',
      () {
        for (final (String phrase, String action) in <(String, String)>[
          ('flash light', 'set_flashlight'),
          ('flashlight', 'set_flashlight'),
          ('torch', 'set_flashlight'),
          ('turn the flashlight on', 'set_flashlight'),
          ('turn the flashlight off', 'set_flashlight'),
          ('play music', 'play_music'),
          ('play some music', 'play_music'),
          ('pause music', 'pause_music'),
          ('next track', 'next_song'),
        ]) {
          final SpokenCommandPlan plan = planSpokenCommand(phrase);
          expect(plan.target, SpokenTarget.phone, reason: phrase);
          expect(plan.phoneCall?.action, action, reason: phrase);
        }
        expect(
          planSpokenCommand('flash light').phoneCall?.args['state'],
          'toggle',
        );
        expect(
          planSpokenCommand('turn the flashlight on').phoneCall?.args['state'],
          'on',
        );
        expect(
          planSpokenCommand('turn the flashlight off').phoneCall?.args['state'],
          'off',
        );
      },
    );

    test(
      '"turn it off" after the flashlight runs the flashlight, not chat',
      () {
        const SystemActionCall lit = SystemActionCall(
          'set_flashlight',
          <String, Object?>{'state': 'on'},
        );
        final SpokenCommandPlan plan = planSpokenCommand(
          'turn it off',
          lastAction: lit,
        );
        expect(plan.target, SpokenTarget.phone);
        expect(plan.phoneCall?.action, 'set_flashlight');
        expect(plan.phoneCall?.args['state'], 'off');

        final List<SpokenCommandPlan> chained = planSpokenCommands(
          'flash light and turn it off',
        );
        expect(chained, hasLength(2));
        expect(chained[0].phoneCall?.action, 'set_flashlight');
        expect(chained[1].phoneCall?.action, 'set_flashlight');
        expect(chained[1].phoneCall?.args['state'], 'off');
      },
    );

    test('a wake word before a comma and repeated wake words still act', () {
      for (final String phrase in <String>[
        'nexus, flash light',
        'Nexus flash light',
        'hey nexus, play music',
        'nexus nexus flashlight',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.phone, reason: phrase);
        expect(
          plan.phoneCall?.action,
          anyOf('set_flashlight', 'play_music'),
          reason: phrase,
        );
      }
      expect(
        planSpokenCommand('nexus, flash light').phoneCall?.action,
        'set_flashlight',
      );
      expect(
        planSpokenCommand('nexus, play music').phoneCall?.action,
        'play_music',
      );
    });

    test('only a bare wake word gets the bare-wake answer', () {
      for (final String phrase in <String>[
        'nexus',
        'Nexus',
        'nexus,',
        'hey nexus',
        'nexus nexus',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.bareWake, reason: phrase);
        expect(plan.phoneCall, isNull, reason: phrase);
        expect(plan.pcText, isNull, reason: phrase);
      }
      // Any phrase that holds a command is never bare and never chat's
      // "say it again" fallback.
      for (final String phrase in <String>[
        'nexus flash light',
        'nexus play music',
        'nexus turn the flashlight off',
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, isNot(SpokenTarget.bareWake), reason: phrase);
        expect(plan.target, isNot(SpokenTarget.chat), reason: phrase);
      }
    });

    test('fuzzy forms of the closed phrase sets act and pick the action', () {
      for (final (String phrase, String action) in <(String, String)>[
        ('flesh light', 'set_flashlight'),
        ('flash lite', 'set_flashlight'),
        ('play musc', 'play_music'),
        ('pause musick', 'pause_music'),
      ]) {
        final SpokenCommandPlan plan = planSpokenCommand(phrase);
        expect(plan.target, SpokenTarget.phone, reason: phrase);
        expect(plan.phoneCall?.action, action, reason: phrase);
      }
    });
  });

  group('a wake-word command on the phone', () {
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
      final Directory dir = Directory.systemTemp.createTempSync('nexus_route');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final NexusStore store = NexusStore(
        explicitPath: '${dir.path}/store.json',
      );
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
          home: Scaffold(
            body: HomeTab(mesh: mesh, onWake: () {}),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    String challengeWord() {
      final String prompt = speech.said.lastWhere(
        (String s) => s.startsWith('Say ') && s.endsWith(' to continue.'),
      );
      return prompt.substring(4, prompt.length - ' to continue.'.length);
    }

    Future<void> wakeAndSay(WidgetTester tester, String text) async {
      final int before = mic.listens;
      wake.fireWakeForTest();
      await tester.pump();
      await tester.pump();
      expect(mic.listens, before + 1);
      final String answer = challengeWord();
      mic.hear(answer);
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
      final _FakeMicAsk ask = _FakeMicAsk();
      MicrophoneAccess.debugRequestOverride = ask.call;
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
    });

    androidTestWidgets(
      '"open Pinterest" opens the app on the phone with no PC',
      (tester) async {
        phone.reply = const ActionResult(true, 'Opened Pinterest.');
        await pumpHome(tester);
        await wakeAndSay(tester, 'open Pinterest');

        expect(phone.calls, hasLength(1));
        expect(phone.calls.single.$1, AgentActions.appOpen);
        expect(phone.calls.single.$2['query'], 'Pinterest');
        expect(find.text('Opened Pinterest.'), findsOneWidget);
        expect(speech.said, contains('Opened Pinterest.'));
      },
    );

    androidTestWidgets('"what time is it" answers on the phone with no PC', (
      tester,
    ) async {
      await pumpHome(tester);
      await wakeAndSay(tester, 'what time is it');

      expect(phone.calls, isEmpty, reason: 'the clock needs no backend');
      expect(
        find.text("It's 20:56 on Tuesday 22 December 2026."),
        findsWidgets,
      );
      expect(speech.said, contains("It's 20:56 on Tuesday 22 December 2026."));
    });

    androidTestWidgets('date, timer, volume and torch all run on the phone', (
      tester,
    ) async {
      await pumpHome(tester);
      await wakeAndSay(tester, 'what is the date');
      expect(
        find.text("It's 20:56 on Tuesday 22 December 2026."),
        findsWidgets,
      );

      await wakeAndSay(tester, 'set a timer for five minutes');
      expect(phone.calls.last.$1, AgentActions.timerSet);
      expect(phone.calls.last.$2['seconds'], 300);
      expect(find.text('Timer set for 5 minutes.'), findsOneWidget);

      await wakeAndSay(tester, 'set volume to 30');
      expect(phone.calls.last.$1, AgentActions.volumeSet);
      expect(phone.calls.last.$2['level'], 30);

      await wakeAndSay(tester, 'turn on the torch');
      expect(phone.calls.last.$1, AgentActions.flashlightToggle);
      expect(find.text('Flashlight on.'), findsOneWidget);
    });

    androidTestWidgets(
      'scroll down swipes the phone screen via the accessibility backend',
      (tester) async {
        phone.reply = const ActionResult(true, 'Scrolled down.');
        await pumpHome(tester);
        await wakeAndSay(tester, 'scroll down');

        expect(phone.calls, hasLength(1));
        expect(phone.calls.single.$1, 'phoneGesture');
        expect(phone.calls.single.$2['direction'], 'up');
        expect(find.text('Scrolled down.'), findsOneWidget);
      },
    );

    androidTestWidgets(
      'a PC command with no PC reachable shows the plain line',
      (tester) async {
        await pumpHome(tester);
        await wakeAndSay(tester, 'scroll down on my PC');

        expect(phone.calls, isEmpty);
        expect(find.text(kPcNotReachableLine), findsOneWidget);
        expect(
          kPcNotReachableLine,
          'Your PC is not reachable. Open Nexus on the PC and try again.',
        );
      },
    );

    androidTestWidgets(
      'a PC command when the paired PC is off shows the plain line',
      (tester) async {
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
        int sends = 0;
        HomeTab
            .wakePcSendOverride = (PairedDevice device, String command) async {
          sends++;
          return const NexusRequestResult(
            ok: false,
            message:
                "Study PC isn't reachable — check it is on this network and "
                'Nexus is open on the PC.',
          );
        };
        await pumpHome(tester);
        await wakeAndSay(tester, 'scroll up on my PC');

        expect(sends, 1);
        expect(phone.calls, isEmpty);
        expect(find.text(kPcNotReachableLine), findsOneWidget);
      },
    );

    androidTestWidgets(
      'a PC command reaches the paired PC when it is reachable',
      (tester) async {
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
        String? sentTo;
        String? sentCommand;
        HomeTab.wakePcSendOverride =
            (PairedDevice device, String command) async {
              sentTo = device.name;
              sentCommand = command;
              return const NexusRequestResult(
                ok: true,
                message: 'Sent to Study PC.',
              );
            };
        await pumpHome(tester);
        await wakeAndSay(tester, 'scroll down on my PC');

        expect(sentTo, 'Study PC');
        expect(sentCommand, 'scroll down');
        expect(phone.calls, isEmpty);
        expect(find.textContaining('Sent to Study PC.'), findsOneWidget);
      },
    );

    androidTestWidgets('"open musify" opens the app and never plays music', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened Musify.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'open musify');

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$1, AgentActions.appOpen);
      expect(phone.calls.single.$2['query'], 'musify');
      expect(find.text('Opened Musify.'), findsOneWidget);
      expect(speech.said, contains('Opened Musify.'));
      expect(
        NexusLog.lines,
        contains('NEXUS command: "[redacted]" -> phone action open_app'),
      );
    });

    androidTestWidgets('"open music file" takes the files route and logs it', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened your music folder.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'open music file');

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$1, AgentActions.musicFolderOpen);
      expect(find.text('Opened your music folder.'), findsOneWidget);
      expect(speech.said, contains('Opened your music folder.'));
      expect(
        NexusLog.lines,
        contains(
          'NEXUS command: "[redacted]" -> phone action open_music_folder',
        ),
      );
    });

    androidTestWidgets('a typo "opne music file" still takes the files route', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened your music folder.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'opne music file');

      expect(phone.calls, hasLength(1));
      expect(phone.calls.single.$1, AgentActions.musicFolderOpen);
      expect(
        NexusLog.lines,
        contains(
          'NEXUS command: "[redacted]" -> phone action open_music_folder',
        ),
      );
    });

    androidTestWidgets(
      'a missing song logs the audio route and says I did not get that',
      (tester) async {
        phone.reply = const ActionResult(false, "I didn't get that.");
        await pumpHome(tester);
        await wakeAndSay(tester, 'open song missing');

        expect(phone.calls, hasLength(1));
        expect(phone.calls.single.$1, AgentActions.audioFileOpen);
        expect(phone.calls.single.$2['query'], 'missing');
        expect(find.text("I didn't get that."), findsOneWidget);
        expect(speech.said, contains("I didn't get that."));
        expect(
          NexusLog.lines,
          contains(
            'NEXUS command: "[redacted]" -> phone action open_audio_file',
          ),
        );
        expect(
          NexusLog.lines,
          contains(
            'NEXUS command: result open_audio_file failed — [redacted]',
          ),
        );
      },
    );

    androidTestWidgets('the wake word plays the cue before listening', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Pinterest is open.');
      await pumpHome(tester);
      wake.fireWakeForTest();
      await tester.pump();
      await tester.pump();
      expect(mic.cues, 1, reason: 'the wake word plays the chime');
      expect(mic.listens, 1);
      expect(mic.events.take(2).toList(), <String>[
        'cue',
        'listen',
      ], reason: 'the chime is before listening, never after');
      mic.say('open Pinterest');
      mic.hear('open Pinterest');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump();
    });

    androidTestWidgets(
      'a tap on the mic starts listening with a cue and acts',
      (tester) async {
        phone.reply = const ActionResult(true, 'Opened Pinterest.');
        await pumpHome(tester);
        await tester.tap(find.byTooltip('Tap to talk, hold to dictate'));
        await tester.pump();
        await tester.pump();
        expect(mic.listens, 1);
        expect(mic.cues, 1, reason: 'the listening cue plays once');
        expect(find.byTooltip('Stop listening'), findsOneWidget);
        expect(find.text('Listening…'), findsOneWidget);
        mic.say('open Pinterest');
        mic.hear('open Pinterest');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        expect(phone.calls.single.$1, AgentActions.appOpen);
        expect(find.text('Opened Pinterest.'), findsOneWidget);
      },
    );

    androidTestWidgets('several commands run in order and all succeed', (
      tester,
    ) async {
      phone.queued.addAll(const <ActionResult>[
        ActionResult(true, 'Opened Musify.'),
        ActionResult(true, 'Playing.'),
      ]);
      await pumpHome(tester);
      await wakeAndSay(tester, 'open musify and play my playlist');

      expect(phone.calls, hasLength(2));
      expect(phone.calls[0].$1, AgentActions.appOpen);
      expect(phone.calls[0].$2['query'], 'musify');
      expect(phone.calls[1].$1, 'mediaKey');
      expect(phone.calls[1].$2['mode'], 'play');
      expect(find.text('Opened Musify.'), findsOneWidget);
      expect(find.text('Playing.'), findsOneWidget);
      final Iterable<NexusSystemBubble> bubbles = tester
          .widgetList<NexusSystemBubble>(find.byType(NexusSystemBubble));
      expect(bubbles, isNotEmpty);
      expect(bubbles.every((NexusSystemBubble b) => b.ok), isTrue);
    });

    androidTestWidgets(
      'volume down then open the timer both run on the phone',
      (tester) async {
        phone.queued.addAll(const <ActionResult>[
          ActionResult(true, 'Volume down.'),
          ActionResult(true, 'Opened your timers.'),
        ]);
        await pumpHome(tester);
        await wakeAndSay(tester, 'turn the volume down and open the timer');

        expect(phone.calls, hasLength(2));
        expect(phone.calls[0].$1, AgentActions.volumeSet);
        expect(phone.calls[0].$2['mode'], 'down');
        expect(phone.calls[1].$1, AgentActions.alarmShow);
        expect(phone.calls[1].$2['what'], 'timers');
        expect(find.text('Volume down.'), findsOneWidget);
        expect(find.text('Opened your timers.'), findsOneWidget);
      },
    );

    androidTestWidgets('an unclear part is reported alone and has no tick', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Opened Instagram.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'open Instagram and go to the real step');

      expect(phone.calls.single.$1, AgentActions.appOpen);
      expect(phone.calls.single.$2['query'], 'Instagram');
      expect(find.text('Opened Instagram.'), findsOneWidget);
      expect(find.text('I didn\'t get "go to the real step".'), findsOneWidget);
      final Iterable<NexusSystemBubble> bubbles = tester
          .widgetList<NexusSystemBubble>(find.byType(NexusSystemBubble));
      expect(bubbles, isNotEmpty);
      expect(
        bubbles.every((NexusSystemBubble b) => !b.ok),
        isTrue,
        reason: 'no purple tick when part of the request failed',
      );
    });

    androidTestWidgets(
      'bare wake answers once and keeps the 8-second window for the command',
      (tester) async {
        final int before = mic.listens;
        await pumpHome(tester);
        wake.fireWakeForTest();
        await tester.pump();
        await tester.pump();
        expect(mic.listens, before + 1);
        final String prompt = speech.said.lastWhere(
          (String s) => s.startsWith('Say ') && s.endsWith(' to continue.'),
        );
        mic.hear(prompt.substring(4, prompt.length - ' to continue.'.length));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(mic.listens, before + 2, reason: 'challenge then command');

        mic.say('nexus');
        mic.hear('nexus');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(mic.listens, before + 3, reason: 'bare wake listens again');
        expect(
          NexusLog.lines.any((String l) => l.contains('bare wake')),
          isTrue,
        );
        expect(
          NexusLog.lines.any(
            (String l) =>
                l.toLowerCase().contains('say it again') ||
                l.toLowerCase().contains('call nexus'),
          ),
          isFalse,
        );
        expect(phone.calls, isEmpty);

        mic.say('flash light');
        mic.hear('flash light');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        expect(phone.calls.last.$1, AgentActions.flashlightToggle);
        expect(phone.calls.last.$2['mode'], 'toggle');
      },
    );

    androidTestWidgets('"nexus, flash light" acts in one go', (tester) async {
      phone.reply = const ActionResult(true, 'Flashlight on.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'nexus, flash light');
      expect(phone.calls.single.$1, AgentActions.flashlightToggle);
      expect(phone.calls.single.$2['mode'], 'toggle');
      expect(find.text('Flashlight on.'), findsOneWidget);
      expect(
        NexusLog.lines.any(
          (String l) =>
              l.contains('-> phone action set_flashlight') &&
              l.contains('state=toggle'),
        ),
        isTrue,
      );
    });

    androidTestWidgets('"nexus, play music" acts in one go', (tester) async {
      phone.reply = const ActionResult(true, 'Playing.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'nexus, play music');
      expect(phone.calls.single.$1, 'mediaKey');
      expect(phone.calls.single.$2['mode'], 'play');
      expect(
        NexusLog.lines.any(
          (String l) => l.contains('-> phone action play_music'),
        ),
        isTrue,
      );
    });

    androidTestWidgets(
      '"turn the flashlight off" and a later "turn it off" both act',
      (tester) async {
        phone.queued.addAll(const <ActionResult>[
          ActionResult(true, 'Flashlight on.'),
          ActionResult(true, 'Flashlight off.'),
        ]);
        await pumpHome(tester);
        await wakeAndSay(tester, 'nexus, flash light');
        expect(phone.calls.single.$1, AgentActions.flashlightToggle);
        expect(phone.calls.single.$2['mode'], 'toggle');

        await wakeAndSay(tester, 'turn it off');
        expect(phone.calls, hasLength(2));
        expect(phone.calls.last.$1, AgentActions.flashlightToggle);
        expect(phone.calls.last.$2['mode'], 'off');

        await wakeAndSay(tester, 'turn the flashlight off');
        expect(phone.calls, hasLength(3));
        expect(phone.calls.last.$1, AgentActions.flashlightToggle);
        expect(phone.calls.last.$2['mode'], 'off');
      },
    );

    androidTestWidgets('a fuzzy form acts and logs the picked action', (
      tester,
    ) async {
      phone.reply = const ActionResult(true, 'Playing.');
      await pumpHome(tester);
      await wakeAndSay(tester, 'flesh light');
      expect(phone.calls.single.$1, AgentActions.flashlightToggle);
      expect(phone.calls.single.$2['mode'], 'toggle');
      expect(
        NexusLog.lines.any(
          (String l) =>
              l.contains('"[redacted]" -> phone action set_flashlight'),
        ),
        isTrue,
      );

      await wakeAndSay(tester, 'play musc');
      expect(phone.calls, hasLength(2));
      expect(phone.calls.last.$1, 'mediaKey');
      expect(phone.calls.last.$2['mode'], 'play');
    });
  });
}
