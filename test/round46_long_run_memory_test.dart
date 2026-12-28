// Long-run memory on the real engine classes: 500 chat turns, 500 memory facts
// over the cap, and 200 screen-off wake events in a row.
//
// Each piece of state has a hard cap (500 chat entries per session, 80 facts,
// bounded wake audio/challenge state). This test keeps the real objects alive
// across the workload, checks the caps, and measures process RSS before/after.
// Limit: 16 MiB per phase. The legitimate capped data here is under 1 MiB, so
// 16 MiB leaves room for Flutter test heap/GC noise while still catching a
// retained list that keeps growing past its cap.
import 'dart:async';
import 'dart:io' show ProcessInfo;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride, debugPrint;
import 'package:flutter/services.dart' show EventChannel, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/wake_background_handler.dart';
import 'package:nexus/mesh/wake_background.dart';
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

const int kR46MaxGrowthBytes = 16 * 1024 * 1024;

Future<int> _rss() async {
  await Future<void>.delayed(const Duration(milliseconds: 50));
  return ProcessInfo.currentRss;
}

class _TestEngine implements WakeWordEngine {
  @override
  Future<bool> init() async => true;

  @override
  void processAudio(Int16List chunk) {}

  @override
  bool get isActivated => false;

  @override
  void destroy() {}
}

class _TestPlatform extends WakeWordPlatform {
  _TestPlatform()
    : super(
        channel: const MethodChannel('r46_memory_wake'),
        audio: const EventChannel('r46_memory_audio'),
      );

  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  int starts = 0;
  int stops = 0;

  @override
  Stream<dynamic> audioStream() => incoming.stream;

  @override
  Future<bool> start() async {
    starts++;
    return true;
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _LoopIo implements WakeBackgroundIo {
  int speaks = 0;
  int screens = 0;
  int listens = 0;

  @override
  Future<void> configure(String language) async {}

  @override
  Future<void> playCue() async {}

  @override
  Future<String?> listen() async {
    listens++;
    return 'what time is it';
  }

  @override
  Future<bool> speak(String text) async {
    speaks++;
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async {
    screens++;
    return true;
  }

  @override
  Future<ActionResult> deviceAction(
    String action,
    Map<String, dynamic> args,
  ) async => const ActionResult(false, 'not needed in this test');
}

class _NoDeviceBackend extends DeviceActionBackend {
  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async =>
      const ActionResult(false, 'not needed in this test');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final void Function(String?, {int? wrapWidth}) originalDebugPrint =
      debugPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    debugPrint = (String? message, {int? wrapWidth}) {};
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugPrint = originalDebugPrint;
  });

  test('500 chat turns, 500 facts and 200 screen-off wakes stay flat', () async {
    // --- Chat: real ChatLog with capped entries. Fill to the 500-entry cap,
    // measure, then run 500 more turns (1000 lines) over the cap. ---
    final ChatLog chat = ChatLog(store: MemoryChatLogStore());
    final List<ChatEntry> thread = <ChatEntry>[];
    final String longText = 'word ' * 120; // 600 chars per line, still normal
    void addTurn(int turn) {
      thread.add(ChatEntry('user turn $turn $longText', mine: true));
      thread.add(ChatEntry('assistant turn $turn $longText'));
      if (thread.length > kMaxChatEntriesPerSession) {
        thread.removeRange(0, thread.length - kMaxChatEntriesPerSession);
      }
      chat.save(thread);
    }

    for (int turn = 0; turn < 250; turn++) {
      addTurn(turn);
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final int chatBefore = await _rss();
    for (int turn = 250; turn < 750; turn++) {
      addTurn(turn);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final int chatAfter = await _rss();
    final int chatDelta = chatAfter - chatBefore;
    expect(chat.length, kMaxChatEntriesPerSession);
    expect(
      chat.entries.length,
      kMaxChatEntriesPerSession,
      reason: 'chat entries must stop at the hard cap',
    );
    expect(
      chatDelta,
      lessThanOrEqualTo(kR46MaxGrowthBytes),
      reason:
          'chat RSS grew by $chatDelta bytes (before=$chatBefore after=$chatAfter)',
    );
    // ignore: avoid_print
    print('R46_MEMORY chat before=$chatBefore after=$chatAfter delta=$chatDelta '
        'entries=${chat.entries.length}');

    // --- Memory: real MemoryService. Fill to the 80-fact cap, measure, then
    // add 500 facts over the cap. ---
    final MemoryService memory = MemoryService(store: MemoryMemoryStore());
    await memory.attach();
    for (int i = 0; i < kMemoryFactLimit; i++) {
      await memory.rememberFact('seed$i', 'seed value $i');
    }
    final int memoryBefore = await _rss();
    for (int i = 0; i < 500; i++) {
      await memory.rememberFact('topic$i', 'fact value $i');
    }
    final int memoryAfter = await _rss();
    final int memoryDelta = memoryAfter - memoryBefore;
    expect(memory.notes.length, kMemoryFactLimit);
    expect(
      memoryDelta,
      lessThanOrEqualTo(kR46MaxGrowthBytes),
      reason:
          'memory RSS grew by $memoryDelta bytes (before=$memoryBefore after=$memoryAfter)',
    );
    // ignore: avoid_print
    print(
      'R46_MEMORY facts before=$memoryBefore after=$memoryAfter '
      'delta=$memoryDelta notes=${memory.notes.length}',
    );

    // --- Wake: real controller/coordinator/handler, screen stays off. ---
    final _TestEngine engine = _TestEngine();
    final _TestPlatform platform = _TestPlatform();
    final WakeWordController controller = WakeWordController(
      engine: engine,
      platform: platform,
      cooldown: Duration.zero,
    );
    final _LoopIo io = _LoopIo();
    final WakeBackgroundHandler handler = WakeBackgroundHandler(
      io: io,
      actions: DeviceSystemActions(
        backend: _NoDeviceBackend(),
        clock: () => DateTime(2026, 12, 26, 12, 0),
      ),
    );
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: handler,
      settle: Duration.zero,
      openWindowDuration: Duration.zero,
    );
    addTearDown(() async {
      await coordinator.stop();
      await platform.incoming.close();
    });
    expect(await coordinator.start(), isTrue);
    final int wakeBefore = await _rss();
    for (int i = 0; i < 200; i++) {
      await coordinator.handleWakeNow();
    }
    final int wakeAfter = await _rss();
    final int wakeDelta = wakeAfter - wakeBefore;
    expect(io.speaks, greaterThanOrEqualTo(200));
    expect(io.screens, 0, reason: 'the screen must stay off');
    expect(wakeDelta, lessThanOrEqualTo(kR46MaxGrowthBytes),
        reason:
            'wake RSS grew by $wakeDelta bytes (before=$wakeBefore after=$wakeAfter)');
    // ignore: avoid_print
    print('R46_MEMORY wake before=$wakeBefore after=$wakeAfter '
        'delta=$wakeDelta starts=${platform.starts} stops=${platform.stops}');
    await coordinator.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      platform.incoming.hasListener,
      isFalse,
      reason: 'the wake audio subscription must be released',
    );
  });
}
