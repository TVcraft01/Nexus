import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/jev/jev_decider.dart';
import 'package:nexus/core/jev/jev_laya.dart';
import 'package:nexus/core/jev/jev_patterns.dart';
import 'package:nexus/core/jev/jev_routines.dart';
import 'package:nexus/core/jev/jev_router.dart';
import 'package:nexus/core/jev/jev_slots.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/device_executor.dart';

class _FakeClipboard implements ClipboardBackend {
  String? value;
  @override
  Future<String?> readText() async => value;
  @override
  Future<void> writeText(String text) async => value = text;
}

void main() {
  late CommandPatternStore patterns;
  late JevRuleCommandDecider decider;

  setUp(() {
    patterns = CommandPatternStore();
    decider = JevRuleCommandDecider(patterns: patterns);
  });

  tearDown(() {
    CommandPatternStore.instance.reset();
  });

  group('follow-ups with short conversation memory', () {
    test('turn it off knows the previous flashlight', () async {
      final JevDecision off = await decider.decideWithHistory(
        'turn it off',
        history: const <String>['turn on the flashlight'],
      );
      expect(off.intent, 'flashlight.off');
      expect(off.slots.state, 'off');
      expect(off.isCommand, isTrue);
    });

    test('cancel it knows the previous timer', () async {
      final JevDecision cancel = await decider.decideWithHistory(
        'cancel it',
        history: const <String>['set a timer for 5 minutes'],
      );
      expect(cancel.intent, 'timer.cancel');
      expect(cancel.isCommand, isTrue);
    });

    test('Laya sees the last conversation turns in its request', () async {
      Map<String, dynamic>? seen;
      final LayaCommandDecider laya = LayaCommandDecider(
        post: (uri, body, timeout) async {
          seen = body;
          return <String, dynamic>{
            'answers': <String, dynamic>{
              'intent': <String, dynamic>{
                'choice': 'flashlight.off',
                'confidence': 0.91,
              },
            },
          };
        },
      );
      final JevDecision decision = await laya.decideWithHistory(
        'turn it off',
        history: const <String>['turn on the flashlight'],
      );
      expect(decision.intent, 'flashlight.off');
      expect(seen, isNotNull);
      expect(seen!['state'].toString(), contains('turn on the flashlight'));
      expect(seen!['context'], contains('turn on the flashlight'));
    });
  });

  group('tolerance for spaced and misspelt commands', () {
    test('spaced and misspelt flashlight words reach flashlight.on', () async {
      for (final String phrase in <String>[
        'turn flash light on',
        'turn flahlite on',
        'turn tourch on',
        'turn on t orch',
      ]) {
        final JevDecision d = await decider.decide(phrase);
        expect(d.intent, 'flashlight.on', reason: phrase);
        expect(d.source, JevSource.pattern, reason: phrase);
        expect(d.guess, 'flashlight — on', reason: phrase);
      }
    });

    test('stpo the timer reaches timer.cancel', () async {
      final JevDecision d = await decider.decide('stpo the timer');
      expect(d.intent, 'timer.cancel');
      expect(d.isCommand, isTrue);
      expect(d.guess, isNotNull);
    });

    test('a bare misspelt object asks a short either/or question', () async {
      final JevDecision d = await decider.decide('flahlite');
      expect(d.clarify, isNotNull);
      expect(d.clarify!.question, 'Flashlight on or off?');
      expect(d.clarify!.options.keys, containsAll(<String>['on', 'off']));
      final JevRoute route = const JevRouter().route(d, sentence: 'flahlite');
      expect(route, isA<JevClarifyRoute>());
    });
  });

  group('shape patterns learn and generalise', () {
    test('new phrasings work without adding a phrase', () async {
      final JevDecision light = await decider.decide('douse the light');
      expect(light.intent, 'flashlight.off');
      expect(light.guess, 'flashlight — off');

      final JevDecision timer = await decider.decide('kill the timer');
      expect(timer.intent, 'timer.cancel');

      final JevDecision timed = await decider.decide(
        'stpo a 5 minute countdown',
      );
      expect(timed.intent, 'timer.cancel');
    });

    test(
      'a learnt spelling is stored and used by a fresh pattern engine',
      () async {
        final JevDecision first = await decider.decide('turn flahlite on');
        expect(first.intent, 'flashlight.on');
        expect(patterns.entries['word:flahlite'], 'obj:flashlight');
        expect(patterns.entries['shape:flashlight:on'], 'intent:flashlight.on');

        // Reload the stored patterns into a new store, as a restart would.
        final CommandPatternStore restored = CommandPatternStore()
          ..loadFrom(patterns.entries);
        final JevPatternEngine fresh = JevPatternEngine(store: restored);
        final JevPatternResult result = fresh.match('flahlite off');
        expect(result.intent, 'flashlight.off');
      },
    );
  });

  group('routines', () {
    JevRoutineStep step(String action, Map<String, Object?> args) =>
        JevRoutineStep(action: action, args: args, label: action);

    final JevRoutineStep flash = step('set_flashlight', const <String, Object?>{
      'state': 'on',
    });
    final JevRoutineStep app = step('open_app', const <String, Object?>{
      'app_name': 'musify',
    });
    final JevRoutineStep music = step('play_music', const <String, Object?>{});

    JevRoutineCandidate? observeMorning(JevRoutineEngine engine, DateTime at) {
      JevRoutineCandidate? offer;
      for (final JevRoutineStep s in <JevRoutineStep>[flash, app, music]) {
        offer = engine.record(s, at: at) ?? offer;
      }
      return offer;
    }

    test('a repeated routine is offered once in one line, never auto-run', () {
      final JevRoutineEngine engine = JevRoutineEngine();
      expect(observeMorning(engine, DateTime(2026, 12, 13, 8)), isNull);
      expect(engine.offered, isEmpty);

      final JevRoutineCandidate? offer = observeMorning(
        engine,
        DateTime(2026, 12, 14, 8),
      );
      expect(offer, isNotNull);
      expect(offer!.steps.length, 3);
      expect(engine.offered.length, 1);
      // Replaying the same routine on a third day offers nothing new.
      expect(observeMorning(engine, DateTime(2026, 12, 15, 8)), isNull);
      expect(engine.offered.length, 1);
    });

    test('offer line says the routine word and step count', () {
      final JevRoutineEngine engine = JevRoutineEngine();
      JevRoutineCandidate? offer;
      final DateTime day1 = DateTime(2026, 12, 13, 8);
      final DateTime day2 = DateTime(2026, 12, 14, 8);
      for (final JevRoutineStep s in <JevRoutineStep>[flash, app, music]) {
        engine.record(s, at: day1);
      }
      for (final JevRoutineStep s in <JevRoutineStep>[flash, app, music]) {
        offer = engine.record(s, at: day2) ?? offer;
      }
      expect(offer, isNotNull);
      expect(offer!.offerLine, 'say morning and i do your 3 morning steps');
    });

    test('traces saved on day one survive a restart', () {
      final JevRoutineEngine first = JevRoutineEngine();
      observeMorning(first, DateTime(2026, 12, 13, 8));
      final Map<String, dynamic> saved = first.save();
      final JevRoutineEngine restarted = JevRoutineEngine()..load(saved);
      final JevRoutineCandidate? offer = observeMorning(
        restarted,
        DateTime(2026, 12, 14, 8),
      );
      expect(offer, isNotNull);
      expect(offer!.offerLine, 'say morning and i do your 3 morning steps');
    });

    test('the routine only matches its explicit word', () {
      final JevRoutineEngine engine = JevRoutineEngine();
      observeMorning(engine, DateTime(2026, 12, 13, 8));
      observeMorning(engine, DateTime(2026, 12, 14, 8));
      expect(engine.trigger('good morning'), isNull);
      expect(engine.trigger('what is the weather'), isNull);
      final JevRoutineCandidate? run = engine.trigger('morning');
      expect(run, isNotNull);
      expect(run!.steps.length, 3);
      expect(run.steps.first.action, 'set_flashlight');
    });
  });

  test('a pattern taught on one device syncs to its paired peer', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_pat');
    try {
      final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = 53220
        ..pairingEnabled = true;
      final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
        ..port = 53221
        ..pairingEnabled = true;
      await storeA.save();
      await storeB.save();
      final MeshService meshA = MeshService(
        identity: DeviceInfo(
          id: 'device-a',
          name: 'Phone A',
          platform: 'android',
        ),
        store: storeA,
        clipboard: _FakeClipboard(),
      );
      final MeshService meshB = MeshService(
        identity: DeviceInfo(id: 'device-b', name: 'PC B', platform: 'linux'),
        store: storeB,
        clipboard: _FakeClipboard(),
      );
      addTearDown(() async {
        meshA.dispose();
        meshB.dispose();
        await tmp.delete(recursive: true);
      });
      await meshA.start();
      await meshB.start();
      final session = meshA.beginPairing();
      final result = await meshB.pairWith(
        address: '127.0.0.1',
        port: meshA.port,
        code: session.code,
      );
      expect(result.ok, isTrue);

      String? gotKey;
      String? gotValue;
      meshB.onPatternReceived = (key, value, [from = '']) {
        gotKey = key;
        gotValue = value;
        CommandPatternStore.instance.adopt(key, value);
        meshB.store.agentPatterns = <String, String>{
          ...meshB.store.agentPatterns,
          key: value,
        };
      };
      await meshA.broadcastCommandPattern('word:flahlite', 'obj:flashlight');
      for (int i = 0; i < 40 && gotKey == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(gotKey, 'word:flahlite');
      expect(gotValue, 'obj:flashlight');
      expect(meshB.store.agentPatterns['word:flahlite'], 'obj:flashlight');
      final JevPatternEngine onB = JevPatternEngine(
        store: CommandPatternStore.instance,
      );
      expect(onB.match('turn flahlite on').intent, 'flashlight.on');
    } finally {
      CommandPatternStore.instance.reset();
    }
  });

  test('slots normalisation keeps follow-up text readable', () {
    expect(jevNormalize('Turn it OFF!'), 'turn it off');
  });
}
