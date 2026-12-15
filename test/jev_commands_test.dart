// Tests for every Jev command's reply, its catalog entry, platform gap
// sentences, timers and the desktop PC command set.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/jev/jev_catalog.dart';
import 'package:nexus/core/jev/jev_decider.dart';
import 'package:nexus/core/jev/jev_router.dart';
import 'package:nexus/core/jev/jev_rule_engine.dart';
import 'package:nexus/core/jev/jev_timers.dart';
import 'package:nexus/core/system_actions.dart';

class _FakeBackend implements DeviceActionBackend {
  final List<(String, Map<String, dynamic>)> calls = [];
  String reply;
  bool ok;
  _FakeBackend({this.reply = 'Done.', this.ok = true});
  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    return ActionResult(ok, reply);
  }

  @override
  Future<(double, double)?> currentLocation() async => null;
  @override
  Future<bool> openLinkChooser(String url, String title) async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const JevRuleEngine engine = JevRuleEngine();
  final DateTime now = DateTime(2026, 12, 15, 10, 0);

  setUp(() {
    JevTimers.instance.clear();
  });

  group('catalog completeness', () {
    test('every command has a pattern, reply, permission and platform list',
        () {
      expect(kJevCommands, isNotEmpty);
      final Set<String> ids = <String>{};
      for (final JevCommand c in kJevCommands) {
        expect(ids.add(c.id), isTrue, reason: 'duplicate id ${c.id}');
        expect(c.patternGroup.trim(), isNotEmpty, reason: c.id);
        expect(c.examples, isNotEmpty, reason: c.id);
        expect(c.reply.trim(), isNotEmpty, reason: c.id);
        expect(c.permission.trim(), isNotEmpty, reason: c.id);
        expect(c.platforms, isNotEmpty, reason: c.id);
        expect(c.patterns, isNotEmpty, reason: c.id);
        for (final String pattern in c.patterns) {
          expect(() => RegExp(pattern), returnsNormally, reason: '${c.id} $pattern');
        }
      }
    });

    test('every catalog command is reachable by the rule engine from an '
        'example', () {
      for (final JevCommand c in kJevCommands) {
        final List<String> probes = <String>[
          ...c.examples,
          // The three reminder kinds share an opener; each has its own shape.
          if (c.id == 'reminder.time') 'remind me to stretch at 8pm',
          if (c.id == 'reminder.place')
            'remind me to buy milk at the store',
          if (c.id == 'reminder.task') 'remind me to call mom',
        ];
        expect(
          probes.any((p) => engine.match(p, now: now)?.intent == c.id),
          isTrue,
          reason: 'no probe reached ${c.id}',
        );
      }
    });

    test('every command has a route through the decider and router', () {
      for (final JevCommand c in kJevCommands) {
        final String probe = switch (c.id) {
          'reminder.time' => 'remind me to stretch at 8pm',
          'reminder.place' => 'remind me to buy milk at the store',
          'reminder.task' => 'remind me to call mom',
          _ => c.examples.first,
        };
        final match = engine.match(probe, now: now)!;
        final JevRoute route = const JevRouter().route(
          JevDecision(
            intent: match.intent,
            confidence: 1.0,
            slots: match.slots,
            source: JevSource.rules,
          ),
        );
        expect(
          route,
          isNot(isA<JevFallthroughRoute>()),
          reason: '${c.id} fell through',
        );
      }
    });
  });

  group('command replies', () {
    Future<SystemActionOutcome> runCall(
      SystemActionCall call,
      _FakeBackend backend, {
      DateTime? at,
    }) {
      return DeviceSystemActions(
        backend: backend,
        clock: () => at ?? now,
      ).execute(call);
    }

    JevActionRoute actionFor(String sentence) {
      final match = engine.match(sentence, now: now)!;
      return const JevRouter()
          .route(
            JevDecision(
              intent: match.intent,
              confidence: 1.0,
              slots: match.slots,
              source: JevSource.rules,
            ),
            sentence: sentence,
          ) as JevActionRoute;
    }

    test('shell answers time and date with the catalog wording', () async {
      final _FakeBackend backend = _FakeBackend();
      final time = await runCall(
        actionFor('what time is it').call,
        backend,
        at: DateTime(2026, 12, 15, 14, 24),
      );
      expect(time.message, contains('14:24'));
      final date = await runCall(
        actionFor("what's the date").call,
        backend,
        at: DateTime(2026, 12, 15, 14, 24),
      );
      expect(date.message, 'Today is Tuesday 15 December 2026.');
    });

    test('timer set, status and cancel reply honestly', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Timer set.');
      final set = await runCall(actionFor('set a timer for 10 minutes').call,
          backend);
      expect(set.message, 'Timer set for 10 minutes.');
      expect(backend.calls.last.$1, AgentActions.timerSet);
      expect(backend.calls.last.$2['seconds'], 600);

      final status = await DeviceSystemActions(
        backend: backend,
        clock: () => now,
      ).execute(SystemActionCall('timer_status'));
      expect(status.message, '10 minutes left.');

      backend.reply = 'Timer cleared.';
      final cancel = await DeviceSystemActions(
        backend: backend,
        clock: () => now,
      ).execute(SystemActionCall('cancel_timers'));
      expect(cancel.message, 'Timer cleared.');
      expect(backend.calls.last.$1, AgentActions.timerCancel);

      final empty = await DeviceSystemActions(
        backend: backend,
        clock: () => now,
      ).execute(SystemActionCall('timer_status'));
      expect(empty.message, 'No timer is running.');
    });

    test('timer stop phrasings route to cancel_timers with scope', () {
      for (final String phrase in <String>[
        'stop the timer',
        'cancel timer',
        'stop my 5 min timer',
        'stpo the timer',
      ]) {
        expect(
          actionFor(phrase).call.action,
          'cancel_timers',
          reason: phrase,
        );
      }
      expect(actionFor('stop the timer').call.args['scope'], 'next');
      expect(actionFor('cancel all timers').call.args['scope'], 'all');
    });

    test('a refused timer stop does not tick and keeps the timer listed',
        () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Timer set.');
      await runCall(actionFor('set a timer for 10 minutes').call, backend);
      backend
        ..ok = false
        ..reply = 'The Clock timer is still running.';
      final cancel = await runCall(
        actionFor('stop the timer').call,
        backend,
      );
      expect(cancel.ok, isFalse);
      expect(cancel.message, 'The Clock timer is still running.');
      expect(backend.calls.last.$1, AgentActions.timerCancel);
      expect(backend.calls.last.$2['scope'], 'next');
      final status = await DeviceSystemActions(
        backend: backend,
        clock: () => now,
      ).execute(SystemActionCall('timer_status'));
      expect(status.message, '10 minutes left.');
    });

    test('a verified timer stop ticks and clears the tracked timer', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Timer set.');
      await runCall(actionFor('set a timer for 10 minutes').call, backend);
      backend.reply = 'Timer stopped.';
      final cancel = await runCall(
        actionFor('stop my 5 min timer').call,
        backend,
      );
      expect(cancel.ok, isTrue);
      expect(cancel.message, 'Timer stopped.');
      final status = await DeviceSystemActions(
        backend: backend,
        clock: () => now,
      ).execute(SystemActionCall('timer_status'));
      expect(status.message, 'No timer is running.');
    });

    test('timer status reports seconds and multiple timers', () async {
      final _FakeBackend backend = _FakeBackend();
      final base = DateTime(2026, 12, 15, 10, 0);
      JevTimers.instance.start(90, now: base);
      JevTimers.instance.start(300, now: base);
      final status = await DeviceSystemActions(
        backend: backend,
        clock: () => base.add(const Duration(seconds: 30)),
      ).execute(SystemActionCall('timer_status'));
      expect(status.message, 'Next timer: 1 minute left (2 timers running).');
      JevTimers.instance.cancelAll();
      JevTimers.instance.start(90, now: base);
      final single = await DeviceSystemActions(
        backend: backend,
        clock: () => base.add(const Duration(seconds: 30)),
      ).execute(SystemActionCall('timer_status'));
      expect(single.message, '1 minute left.');
    });

    test('alarm set and cancel use the shell wording and backend', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Alarm set.');
      final set = await runCall(actionFor('set an alarm for 7').call, backend);
      expect(set.message, 'Alarm set for 07:00.');
      expect(backend.calls.last.$1, AgentActions.alarmSet);
      expect(backend.calls.last.$2, <String, dynamic>{'hour': 7, 'minute': 0});

      final cancel =
          await runCall(actionFor('cancel my alarm').call, backend);
      expect(cancel.message, 'Alarm set.');
      expect(backend.calls.last.$1, AgentActions.alarmDismiss);
      expect(backend.calls.last.$2['scope'], 'next');
    });

    test('flashlight routes to the tool without touching the off bug', () {
      final on = actionFor('turn on the flashlight').call;
      expect(on.action, 'set_flashlight');
      expect(on.args['state'], 'on');
      final off = actionFor('turn off the flashlight').call;
      expect(off.action, 'set_flashlight');
      expect(off.args['state'], 'off');
    });

    test('open app sends the spoken name and never a fixed list', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Opened musify.');
      final route = actionFor('open musify');
      expect(route.call.action, 'open_app');
      expect(route.call.args['app_name'], 'musify');
      final out = await runCall(route.call, backend);
      expect(out.message, 'Opened musify.');
      expect(backend.calls.last.$1, AgentActions.appOpen);
      expect(backend.calls.last.$2['query'], 'musify');
    });

    test('music controls map to media keys and control', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Paused.');
      expect(actionFor('play').call.action, 'play_music');
      expect(actionFor('pause').call.action, 'pause_music');
      final next = actionFor('next song');
      expect(next.call.action, 'next_song');
      await runCall(next.call, backend);
      expect(backend.calls.last.$1, AgentActions.mediaNext);
      final prev = actionFor('previous');
      expect(prev.call.action, 'previous_song');
      await runCall(prev.call, backend);
      expect(backend.calls.last.$1, AgentActions.mediaPrev);
    });

    test('volume, brightness, radios, ringer and DND map with replies',
        () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Changed.');
      final cases = <String, (String, String)>{
        'volume up': (AgentActions.volumeSet, 'up'),
        'volume down': (AgentActions.volumeSet, 'down'),
        'brightness up': (AgentActions.brightnessSet, 'up'),
        'brightness down': (AgentActions.brightnessSet, 'down'),
        'set brightness to 60': (AgentActions.brightnessSet, 'set'),
        'wifi on': (AgentActions.wifiToggle, 'on'),
        'wifi off': (AgentActions.wifiToggle, 'off'),
        'turn on bluetooth': (AgentActions.bluetoothToggle, 'on'),
        'turn off bluetooth': (AgentActions.bluetoothToggle, 'off'),
        'silent': (AgentActions.ringerSet, 'silent'),
        'turn the ringer on': (AgentActions.ringerSet, 'normal'),
        'do not disturb': (AgentActions.dndSet, 'on'),
        'turn off do not disturb': (AgentActions.dndSet, 'off'),
      };
      for (final entry in cases.entries) {
        final route = actionFor(entry.key);
        final out = await runCall(route.call, backend);
        expect(out.message, 'Changed.', reason: entry.key);
        expect(backend.calls.last.$1, entry.value.$1, reason: entry.key);
        expect(backend.calls.last.$2['mode'], entry.value.$2, reason: entry.key);
      }
    });

    test('battery and list answers', () async {
      final _FakeBackend backend = _FakeBackend(reply: 'Battery at 84%.');
      final battery =
          await runCall(actionFor('battery').call, backend);
      expect(battery.message, 'Battery at 84%.');
      expect(backend.calls.last.$1, AgentActions.batteryGet);

      final route = engine.match("what's on my list", now: now)!;
      expect(
        const JevRouter().route(
          JevDecision(
            intent: route.intent,
            confidence: 1,
            slots: route.slots,
            source: JevSource.rules,
          ),
        ),
        isA<JevListRoute>(),
      );
    });

    test('small talk, stop and cancel use catalog wording', () {
      expect(JevRouter.replyFor('smalltalk.hello'), 'Hello. How can I help?');
      expect(JevRouter.replyFor('smalltalk.thanks'), "You're welcome.");
      expect(JevRouter.replyFor('smalltalk.bye'), 'Goodbye.');
      expect(JevRouter.replyFor('smalltalk.how_are_you'), isNotEmpty);
      expect(JevRouter.replyFor('smalltalk.stop'), 'Stopped.');
      expect(JevRouter.replyFor('smalltalk.cancel'), 'Okay, cancelled.');
    });

    test('reminder replies and task wording come from the catalog', () {
      final task =
          JevRouter.replyFor('reminder.task', vars: {'item': 'call mom'});
      expect(task, 'Added to your list: call mom.');
      final time = JevRouter.replyFor(
        'reminder.time',
        vars: {'time': '20:00'},
      );
      expect(time, contains('20:00'));
      expect(time, contains('Reminder set'));
    });
  });

  group('platform limits are one plain sentence', () {
    test('desktop gap sentences name the system and where it works', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final _FakeBackend backend = _FakeBackend();
        // A real Desktop backend with localCommands off is what the old shell
        // uses; the gap sentence comes from the shared table.
        final out = await DeviceSystemActions(
          backend: DesktopDeviceActionBackend(),
          clock: () => now,
        ).execute(SystemActionCall('set_flashlight', {'state': 'on'}));
        expect(out.message, notOnThisSystem(AgentActions.flashlightToggle));
        expect(out.message, contains('Linux'));
        expect(out.message, contains('Nexus does that on'));
        expect(backend.calls, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('ringer and DND are phone-only with an honest desktop sentence', () {
      for (final action in <String>[AgentActions.ringerSet, AgentActions.dndSet]) {
        final message = notOnThisSystem(action);
        expect(message, contains('Nexus does that on your phone'));
      }
    });

    test('Java-free catalog check: Android ringer/DND native methods exist',
        () {
      final String kotlin = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(kotlin, contains('private fun setRinger'));
      expect(kotlin, contains('private fun setDnd'));
      expect(kotlin, contains('"ringer" -> setRinger'));
      expect(kotlin, contains('"dnd" -> setDnd'));
      expect(kotlin, contains('CATEGORY_APP_MUSIC'));
      // The torch fix made setTorch state-aware (on, off or toggle from the
      // platform's real state), so the merged method takes the camera manager
      // and an optional requested state.
      expect(
        kotlin,
        contains('private fun setTorch(cm: CameraManager, requested: Boolean?)'),
      );
    });
  });

  group('desktop PC backend command set', () {
    test('alarm, volume, brightness, radios, media and apps answer', () async {
      final List<String> commands = <String>[];
      Future<ProcessResult> run(String program, List<String> args) async {
        commands.add([program, ...args].join(' '));
        if (program == 'xrandr' && args.contains('--current')) {
          return ProcessResult(0, 0, 'HDMI-1 connected primary\n  Brightness: 0.50\n', '');
        }
        if (program == 'xrandr' && args.contains('--verbose')) {
          return ProcessResult(0, 0, 'HDMI-1 connected primary\n  Brightness: 0.50\n', '');
        }
        if (program == 'which' || program == 'gtk-launch') {
          return ProcessResult(
            0,
            args.contains('definitely-not-here') ? 1 : 0,
            '',
            '',
          );
        }
        return ProcessResult(0, 0, '', '');
      }

      final DesktopDeviceActionBackend backend = DesktopDeviceActionBackend(
        run: run,
        localCommands: true,
      );

      final alarm = await backend.run(AgentActions.alarmSet, {
        'hour': 7,
        'minute': 0,
      });
      expect(alarm.ok, isTrue);
      expect(alarm.message, 'Alarm set for 07:00.');
      final cancel = await backend.run(AgentActions.alarmDismiss, {
        'scope': 'all',
      });
      expect(cancel.ok, isTrue);
      expect(cancel.message, 'All alarms cancelled.');

      final volume = await backend.run(AgentActions.volumeSet, {'mode': 'up'});
      expect(volume.message, 'Volume up.');
      final brightness = await backend.run(AgentActions.brightnessSet, {
        'mode': 'set',
        'level': 60,
      });
      expect(brightness.message, 'Brightness set to 60%.');

      final wifi = await backend.run(AgentActions.wifiToggle, {'mode': 'off'});
      expect(wifi.message, 'Wi-Fi off.');
      final bt = await backend.run(AgentActions.bluetoothToggle, {'mode': 'on'});
      expect(bt.message, 'Bluetooth on.');

      final play = await backend.run('mediaKey', {'mode': 'play'});
      expect(play.message, 'Playing.');
      final next = await backend.run(AgentActions.mediaNext, {'mode': 'next'});
      expect(next.message, 'Next track.');

      final open = await backend.run(AgentActions.appOpen, {'query': 'musify'});
      expect(open.ok, isTrue);
      expect(open.message, 'Opened musify.');
      final missing = await backend.run(AgentActions.appOpen, {
        'query': 'definitely-not-here',
      });
      expect(missing.ok, isFalse);
      expect(missing.message, contains('definitely-not-here'));
      expect(commands, isNotEmpty);

      // In-app PC timer: stop the real Dart timer and tick only when one ran.
      final timer = await backend.run(AgentActions.timerSet, {'seconds': 300});
      expect(timer.ok, isTrue);
      final stopped = await backend.run(AgentActions.timerCancel, {
        'scope': 'all',
      });
      expect(stopped.ok, isTrue);
      expect(stopped.message, 'Timer cancelled.');
      final again = await backend.run(AgentActions.timerCancel, {
        'scope': 'all',
      });
      expect(again.ok, isFalse);
      expect(again.message, 'There is no timer running.');
    });

    test('ringer and DND answer with the shared gap sentence on Linux',
        () async {
      final DesktopDeviceActionBackend backend = DesktopDeviceActionBackend(
        run: (p, a) async => ProcessResult(0, 0, '', ''),
        localCommands: true,
      );
      final ringer = await backend.run(AgentActions.ringerSet, {
        'mode': 'silent',
      });
      expect(ringer.ok, isFalse);
      expect(ringer.message, notOnThisSystem(AgentActions.ringerSet));
      final dnd = await backend.run(AgentActions.dndSet, {'mode': 'on'});
      expect(dnd.message, notOnThisSystem(AgentActions.dndSet));
    });
  });
}
