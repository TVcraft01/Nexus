// Background wake word: boot policy, cue before listening, mic-busy pause and
// resume, and screen-off command handling.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show debugPrint, TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart'
    show EventChannel, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/wake_background_handler.dart';
import 'package:nexus/mesh/wake_background.dart';
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEngine implements WakeWordEngine {
  bool fireOnChunk = false;
  bool _activated = false;

  @override
  Future<bool> init() async => true;

  @override
  void processAudio(Int16List chunk) {
    _activated = fireOnChunk;
  }

  @override
  bool get isActivated => _activated;

  @override
  void destroy() {
    _activated = false;
  }
}

class _FakePlatform extends WakeWordPlatform {
  _FakePlatform()
    : super(
        channel: const MethodChannel('wake_bg_test'),
        audio: const EventChannel('wake_bg_test_audio'),
      );

  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  bool startResult = true;
  int starts = 0;
  int stops = 0;

  @override
  Stream<dynamic> audioStream() => incoming.stream;

  @override
  Future<bool> start() async {
    starts++;
    return startResult;
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _FakeIo implements WakeBackgroundIo {
  final List<String> events = <String>[];
  final List<String?> listenQueue = <String?>[];
  final Map<String, String> deviceReplies = <String, String>{};
  String? transcript = 'what time is it';
  String openedMessage = 'Opened Pinterest.';
  int _transcriptUses = 0;

  @override
  Future<void> configure(String language) async {}

  @override
  Future<void> playCue() async {
    events.add('cue');
  }

  @override
  Future<String?> listen() async {
    events.add('listen');
    if (listenQueue.isNotEmpty) return listenQueue.removeAt(0);
    return _transcriptUses++ == 0 ? transcript : null;
  }

  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async {
    events.add('ui:$reason');
    return true;
  }

  @override
  Future<ActionResult> deviceAction(
    String action,
    Map<String, dynamic> args,
  ) async {
    events.add('device:$action');
    if (action == 'open_app') {
      return ActionResult(true, openedMessage);
    }
    return ActionResult(true, deviceReplies[action] ?? 'Done.');
  }
}

class _FakeBackend extends DeviceActionBackend {
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];
  ActionResult reply = const ActionResult(true, 'Done.');

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    return reply;
  }
}

Uint8List _chunk() => Uint8List(1280 * 2);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final void Function(String?, {int? wrapWidth}) originalDebugPrint =
      debugPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugPrint = originalDebugPrint;
  });

  test('boot starts the wake service only when both settings are on', () {
    expect(
      shouldStartWakeOnBoot(wakeWord: true, backgroundListening: true),
      isTrue,
    );
    expect(
      shouldStartWakeOnBoot(wakeWord: false, backgroundListening: true),
      isFalse,
      reason: 'wake word was never turned on',
    );
    expect(
      shouldStartWakeOnBoot(wakeWord: true, backgroundListening: false),
      isFalse,
      reason: 'TV turned background listening off',
    );
    expect(
      shouldStartWakeOnBoot(wakeWord: false, backgroundListening: false),
      isFalse,
    );
  });

  test('wake detection plays the cue, then listens, then speaks the answer', () async {
    final _FakeEngine engine = _FakeEngine()..fireOnChunk = true;
    final _FakePlatform platform = _FakePlatform();
    final WakeWordController controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    final _FakeIo io = _FakeIo()
      ..transcript = null
      ..listenQueue.addAll(<String?>['silver', 'what time is it']);
    final _FakeBackend backend = _FakeBackend();
    final WakeBackgroundHandler handler = WakeBackgroundHandler(
      io: io,
      actions: DeviceSystemActions(
        backend: backend,
        clock: () => DateTime(2026, 12, 22, 20, 56),
      ),
    );
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: handler,
      settle: Duration.zero,
      challengeGenerator: () => 'silver',
    );
    addTearDown(() async {
      await coordinator.stop();
      await platform.incoming.close();
    });

    expect(await coordinator.start(), isTrue);
    platform.incoming.add(_chunk());
    final Stopwatch clock = Stopwatch()..start();
    while (!io.events.any((String e) => e.startsWith('speak:')) &&
        clock.elapsed < const Duration(seconds: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await coordinator.idle;

    expect(io.events[0], 'cue', reason: 'chime plays before the microphone');
    expect(
      io.events[1],
      'speak:To continue, say silver.',
      reason: 'challenge prompt plays before listening',
    );
    expect(io.events[2], 'listen', reason: 'listening starts after the cue');
    expect(io.events.any((String e) => e.startsWith('speak:')), isTrue);
    expect(
      io.events.firstWhere(
        (String e) => e.startsWith('speak:') && e.contains("It's"),
      ),
      contains("It's 20:56 on Tuesday 22 December 2026."),
    );
    expect(backend.calls, isEmpty, reason: 'clock needs no backend');
    expect(
      controller.running,
      isFalse,
      reason: 'after an answer the microphone belongs to the open window',
    );
  });

  test('open window answers questions with no cue, blocks actions, expires', () async {
    final List<String> logs = <String>[];
    final void Function(String?, {int? wrapWidth}) original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
      original(message, wrapWidth: wrapWidth);
    };
    DateTime now = DateTime(2026, 12, 22, 20, 56);
    final _FakeEngine engine = _FakeEngine()..fireOnChunk = true;
    final _FakePlatform platform = _FakePlatform();
    final WakeWordController controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    final _FakeIo io = _FakeIo()
      ..transcript = null
      ..listenQueue.addAll(<String?>[
        'silver',
        'what time is it',
        'what is the battery',
        'open Pinterest',
      ])
      ..deviceReplies['battery'] = 'Battery at 82%.';
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: WakeBackgroundHandler(
        io: io,
        actions: DeviceSystemActions(
          backend: _FakeBackend(),
          clock: () => now,
        ),
      ),
      settle: Duration.zero,
      clock: () => now,
      pause: (Duration d) async {
        now = now.add(d);
      },
      openIdlePause: const Duration(seconds: 30),
      challengeGenerator: () => 'silver',
    );
    addTearDown(() async {
      await coordinator.stop();
      await platform.incoming.close();
    });

    expect(await coordinator.start(), isTrue);
    await coordinator.handleWakeNow();
    // Wait for the window loop to finish answering and expire.
    final Stopwatch watch = Stopwatch()..start();
    while (!controller.running && watch.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(
      io.events.where((String e) => e == 'cue').length,
      2,
      reason: 'the wake challenge and its pass each play the chime once',
    );
    expect(io.events, contains('speak:Battery at 82%.'));
    expect(io.events, contains('speak:Say Nexus first for that.'));
    expect(
      logs,
      contains(
        'NEXUS listen: open window answer [redacted] kind=battery',
      ),
    );
    expect(
      logs,
      contains('NEXUS listen: window action blocked [redacted]'),
    );
    expect(controller.running, isTrue, reason: 'window expired and re-armed');
    expect(coordinator.openWindow.isOpen, isFalse);
  });

  test('a cue is never played without a listen attempt after it', () async {
    final WakeWordController controller = WakeWordController(
      engine: _FakeEngine(),
      platform: _FakePlatform(),
    );
    final _FakeIo io = _FakeIo()..transcript = null;
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: WakeBackgroundHandler(
        io: io,
        actions: DeviceSystemActions(backend: _FakeBackend()),
      ),
      settle: Duration.zero,
      challengeGenerator: () => 'silver',
    );
    addTearDown(coordinator.stop);

    await coordinator.handleWakeNow();
    expect(io.events, containsAllInOrder(<String>['cue', 'listen']));
    expect(
      io.events.where((String e) => e.startsWith('speak:')).toList(),
      <String>[
        'speak:To continue, say silver.',
        'speak:Voice check did not pass. Say Nexus again.',
      ],
      reason: 'a failed challenge speaks only the prompt and refusal',
    );
  });

  test('audio focus loss pauses the detector and release resumes it', () async {
    final List<String> logs = <String>[];
    final void Function(String?, {int? wrapWidth}) original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
      original(message, wrapWidth: wrapWidth);
    };
    final _FakeEngine engine = _FakeEngine()..fireOnChunk = true;
    final _FakePlatform platform = _FakePlatform();
    final WakeWordController controller = WakeWordController(
      engine: engine,
      platform: platform,
      cooldown: Duration.zero,
    );
    int wakes = 0;
    controller.onWake = () => wakes++;
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    expect(await controller.start(), isTrue);
    controller.pauseForMicBusy();
    expect(controller.paused, isTrue);
    platform.incoming.add(_chunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 0, reason: 'a chunk heard while mic is busy cannot wake');
    expect(logs, contains('NEXUS wake: mic busy, paused'));

    controller.resumeAfterMicBusy();
    expect(controller.paused, isFalse);
    platform.incoming.add(_chunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
    expect(logs, contains('NEXUS wake: mic free, resumed'));
  });

  test('time, alarm and open app run and speak with the screen off', () async {
    final _FakeIo io = _FakeIo();
    final _FakeBackend backend = _FakeBackend();
    final WakeBackgroundHandler handler = WakeBackgroundHandler(
      io: io,
      actions: DeviceSystemActions(
        backend: backend,
        clock: () => DateTime(2026, 12, 22, 20, 56),
      ),
    );

    final time = await handler.handle('what time is it');
    expect(time.single.needsUi, isFalse);
    expect(time.single.message, contains("It's 20:56"));
    expect(io.events, contains('speak:${time.single.message}'));

    backend.reply = const ActionResult(true, 'Alarm is set.');
    final alarm = await handler.handle('set an alarm for 7am');
    expect(alarm.single.needsUi, isFalse);
    expect(backend.calls.last.$1, 'alarm.set');
    expect(backend.calls.last.$2['hour'], 7);
    expect(backend.calls.last.$2['minute'], 0);
    expect(alarm.single.message, 'Alarm set for 07:00.');
    expect(io.events, contains('speak:Alarm set for 07:00.'));

    backend.reply = const ActionResult(true, 'Opened Pinterest.');
    final open = await handler.handle('open Pinterest');
    expect(open.single.needsUi, isFalse);
    expect(backend.calls.last.$1, 'app.open');
    expect(backend.calls.last.$2['query'], 'Pinterest');
    expect(open.single.message, 'Opened Pinterest.');
    expect(io.events, contains('speak:Opened Pinterest.'));
    expect(io.events.where((String e) => e.startsWith('ui:')), isEmpty);
  });

  test('file picker and chat bring the screen up instead of running blind', () async {
    final _FakeIo io = _FakeIo();
    final _FakeBackend backend = _FakeBackend();
    final WakeBackgroundHandler handler = WakeBackgroundHandler(
      io: io,
      actions: DeviceSystemActions(backend: backend),
    );

    final picker = await handler.handle('open music file');
    expect(picker.single.needsUi, isTrue);
    expect(backend.calls, isEmpty, reason: 'no file picker from background');
    expect(io.events.any((String e) => e.startsWith('ui:')), isTrue);
    expect(io.events.any((String e) => e.startsWith('speak:')), isTrue);
    expect(
      io.events.firstWhere((String e) => e.startsWith('speak:')),
      contains('files'),
    );

    io.events.clear();
    final chat = await handler.handle('tell me a story');
    expect(chat.single.needsUi, isTrue);
    expect(backend.calls, isEmpty);
    expect(io.events.any((String e) => e.startsWith('spoken')), isFalse);
    expect(io.events.firstWhere((String e) => e.startsWith('speak:')),
        contains('show you that in Nexus'));
    expect(io.events.any((String e) => e.startsWith('ui:')), isTrue);
  });
}
