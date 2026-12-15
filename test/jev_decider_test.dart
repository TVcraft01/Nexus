// Tests for the Jev decider: intent routing, slots, the confidence
// fall-through threshold, the Laya request/response seam and the fallback.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/jev/jev_catalog.dart';
import 'package:nexus/core/jev/jev_decider.dart';
import 'package:nexus/core/jev/jev_laya.dart';
import 'package:nexus/core/jev/jev_router.dart';
import 'package:nexus/core/jev/jev_rule_engine.dart';
import 'package:nexus/core/jev/jev_slots.dart';

class _FakeDecider implements CommandDecider {
  _FakeDecider(this.decision);
  final JevDecision decision;
  int calls = 0;
  @override
  Future<JevDecision> decide(String sentence, {DateTime? now}) async {
    calls++;
    return decision;
  }
}

void main() {
  const JevRuleEngine engine = JevRuleEngine();
  final DateTime now = DateTime(2026, 12, 15, 10, 0);

  group('rule decider routes every catalog command', () {
    for (final JevCommand command in kJevCommands) {
      test('${command.id} matches its own examples', () {
        for (final String example in command.examples) {
          final JevRuleMatch? match = engine.match(example, now: now);
          expect(
            match?.intent,
            command.id,
            reason: '"$example" should route to ${command.id}',
          );
        }
      });
    }
  });

  group('slots', () {
    test('timer carries length and time words', () {
      final match = engine.match('set a timer for 10 minutes', now: now)!;
      expect(match.intent, 'timer.set');
      expect(match.slots.seconds, 600);
      expect(match.slots.time, '10 minutes');
    });

    test('word numbers and mixed units work', () {
      expect(
        engine.match('set a timer for ten minutes', now: now)!.slots.seconds,
        600,
      );
      expect(
        engine.match(
          'set a timer for 1 hour 30 minutes',
          now: now,
        )!.slots.seconds,
        5400,
    );
    });

    test('alarm carries clock hour and minute', () {
      final match = engine.match('set an alarm for 7', now: now)!;
      expect(match.intent, 'alarm.set');
      expect(match.slots.hour, 7);
      expect(match.slots.minute, 0);

      final pm = engine.match('wake me up at 6:45 pm', now: now)!;
      expect(pm.slots.hour, 18);
      expect(pm.slots.minute, 45);
    });

    test('time reminder carries item and due time', () {
      final match = engine.match(
        'remind me to take out the trash at 8pm',
        now: now,
      )!;
      expect(match.intent, 'reminder.time');
      expect(match.slots.item, 'take out the trash');
      expect(match.slots.time, '8pm');
      expect(match.slots.dueAt, DateTime(2026, 12, 15, 20, 0));
    });

    test('relative reminder resolves against now', () {
      final match = engine.match(
        'remind me in 10 minutes to stretch',
        now: now,
      )!;
      expect(match.intent, 'reminder.time');
      expect(match.slots.item, 'stretch');
      expect(match.slots.seconds, 600);
      expect(match.slots.dueAt, DateTime(2026, 12, 15, 10, 10));
    });

    test('place reminder carries place, item and shop kind', () {
      final match = engine.match(
        'remind me to buy milk at the store',
        now: now,
      )!;
      expect(match.intent, 'reminder.place');
      expect(match.slots.item, 'buy milk');
      expect(match.slots.place, 'the store');
      expect(match.slots.shopKind, 'grocery');

      final pharmacy = engine.match(
        'remind me to pick up pills at the pharmacy',
        now: now,
      )!;
      expect(pharmacy.intent, 'reminder.place');
      expect(pharmacy.slots.shopKind, 'pharmacy');

      final arrive = engine.match(
        'remind me to call mom when i get to work',
        now: now,
      )!;
      expect(arrive.intent, 'reminder.place');
      expect(arrive.slots.place, 'work');
      expect(arrive.slots.item, 'call mom');
    });

    test('task reminder carries only the item', () {
      final match = engine.match('remind me to call mom', now: now)!;
      expect(match.intent, 'reminder.task');
      expect(match.slots.item, 'call mom');
      expect(match.slots.dueAt, isNull);
      expect(match.slots.place, isNull);
    });

    test('open app carries the app name, not a fixed list', () {
      final musify = engine.match('open musify', now: now)!;
      expect(musify.intent, 'app.open');
      expect(musify.slots.appName, 'musify');

      final music = engine.match('open my music', now: now)!;
      expect(music.intent, 'app.open');
      expect(music.slots.appName, 'music');

      final pulse = engine.match('open pulse', now: now)!;
      expect(pulse.slots.appName, 'pulse');
    });

    test('device slot is read from the tail and removed from the command', () {
      final timer = engine.match(
        'set a timer for 10 minutes on my phone',
        now: now,
      )!;
      expect(timer.intent, 'timer.set');
      expect(timer.slots.seconds, 600);
      expect(timer.slots.device, 'phone');

      final app = engine.match('open musify on my pc', now: now)!;
      expect(app.intent, 'app.open');
      expect(app.slots.appName, 'musify');
      expect(app.slots.device, 'pc');
    });

    test('brightness level is bounded', () {
      final match = engine.match('set brightness to 60', now: now)!;
      expect(match.intent, 'brightness.set');
      expect(match.slots.level, 60);
      expect(engine.match('set brightness to 120', now: now), isNull);
    });

    test('non-commands match nothing', () {
      for (final String sentence in <String>[
        'what is the capital of France',
        "tell me a joke about cats",
        'why is the sky blue',
        'open github.com',
      ]) {
        expect(
          engine.match(sentence, now: now),
          isNull,
          reason: '"$sentence" is not a command',
        );
      }
    });
  });

  group('confidence threshold falls through to the assistant', () {
    test('below threshold routes to fallthrough, not an action', () async {
      final _FakeDecider fake = _FakeDecider(
        const JevDecision(
          intent: 'timer.set',
          confidence: 0.42,
          slots: JevSlots(seconds: 600, time: '10 minutes'),
          source: JevSource.laya,
        ),
      );
      final JevDecision decision = await fake.decide('set a timer for 10 minutes');
      const JevRouter router = JevRouter(threshold: 0.6);
      final JevRoute route = router.route(decision);
      expect(route, isA<JevFallthroughRoute>());
      expect((route as JevFallthroughRoute).belowThreshold, isTrue);
    });

    test('at or above threshold routes to the action', () async {
      final _FakeDecider fake = _FakeDecider(
        const JevDecision(
          intent: 'timer.set',
          confidence: 0.6,
          slots: JevSlots(seconds: 600, time: '10 minutes'),
          source: JevSource.laya,
        ),
      );
      final JevDecision decision = await fake.decide('set a timer for 10 minutes');
      final JevRoute route = const JevRouter().route(decision);
      expect(route, isA<JevActionRoute>());
      final JevActionRoute action = route as JevActionRoute;
      expect(action.call.action, 'set_timer');
      expect(action.call.args['seconds'], 600);
    });

    test('conversation label falls through without a threshold warning',
        () async {
      final _FakeDecider fake = _FakeDecider(
        const JevDecision(
          intent: kJevConversationLabel,
          confidence: 0.99,
          slots: JevSlots(),
          source: JevSource.laya,
        ),
      );
      final JevDecision decision = await fake.decide('what is the capital of France');
      final JevRoute route = const JevRouter().route(decision);
      expect(route, isA<JevFallthroughRoute>());
      expect((route as JevFallthroughRoute).belowThreshold, isFalse);
    });

    test('rules are confident and handle every route type', () async {
      const JevRuleCommandDecider decider = JevRuleCommandDecider();
      expect((await decider.decide('set a timer for 10 minutes')).confidence, 1.0);
      expect((await decider.decide('what is the capital of France')).isNone, isTrue);
    });
  });

  group('router routes each family to the right shape', () {
    const JevRouter router = JevRouter();

    JevRoute routeFor(String sentence) {
      final JevRuleMatch match = engine.match(sentence, now: now)!;
      return router.route(
        JevDecision(
          intent: match.intent,
          confidence: 1.0,
          slots: match.slots,
          source: JevSource.rules,
        ),
        sentence: sentence,
      );
    }

    test('device actions map to their SystemActionCall', () {
      expect((routeFor('turn on the flashlight') as JevActionRoute).call.action,
          'set_flashlight');
      expect((routeFor('volume up') as JevActionRoute).call.action, 'volume_up');
      expect((routeFor('silent') as JevActionRoute).call.action, 'set_ringer');
      expect((routeFor('do not disturb') as JevActionRoute).call.action, 'set_dnd');
      expect((routeFor('wifi off') as JevActionRoute).call.action, 'set_wifi');
      expect((routeFor('battery') as JevActionRoute).call.action,
          'get_battery_level');
      expect((routeFor('what time is it') as JevActionRoute).call.action,
          'get_time');
      expect((routeFor("what's the date") as JevActionRoute).call.action,
          'get_date');
    });

    test('reminders route to the three kinds', () {
      final time = routeFor('remind me to stretch at 8pm') as JevReminderRoute;
      expect(time.kind, 'time');
      expect(time.item, 'stretch');
      final place =
          routeFor('remind me to buy milk at the pharmacy') as JevReminderRoute;
      expect(place.kind, 'place');
      expect(place.shopKind, 'pharmacy');
      final task = routeFor('remind me to call mom') as JevReminderRoute;
      expect(task.kind, 'task');
      expect(task.item, 'call mom');
    });

    test('list and small talk have their own routes', () {
      expect(routeFor("what's on my list"), isA<JevListRoute>());
      final stop = routeFor('stop') as JevReplyRoute;
      expect(stop.stopSpeech, isTrue);
      expect(stop.reply, isNotEmpty);
      final cancel = routeFor('never mind') as JevReplyRoute;
      expect(cancel.cancelPending, isTrue);
      expect(cancel.reply, isNotEmpty);
    });

    test('app open routes the app name through', () {
      final route = routeFor('open musify') as JevActionRoute;
      expect(route.call.action, 'open_app');
      expect(route.call.args['app_name'], 'musify');
    });
  });

  group('Laya decider', () {
    test('sends a typed choice question over the local endpoint', () async {
      Uri? seenUri;
      Map<String, dynamic>? seenBody;
      final LayaCommandDecider laya = LayaCommandDecider(
        post: (uri, body, timeout) async {
          seenUri = uri;
          seenBody = body;
          return <String, dynamic>{
            'answers': <String, dynamic>{
              'intent': <String, dynamic>{
                'choice': 'timer.set — Set a timer: "set a timer for <length>"',
              },
            },
            'answer_confidence': <String, dynamic>{'intent': 0.93},
          };
        },
      );
      final JevDecision decision = await laya.decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(seenUri.toString(), 'http://127.0.0.1:8000/v1/systemone');
      expect(seenBody!['state'], 'set a timer for 10 minutes');
      expect(seenBody!['model'], 'multilingual');
      final questions = seenBody!['questions'] as Map<String, dynamic>;
      final intent = questions['intent'] as Map<String, dynamic>;
      expect(intent['type'], 'choice');
      expect(intent['criteria'], isA<List<dynamic>>());
      expect(
        (intent['criteria'] as List<dynamic>)
            .any((c) => c.toString().startsWith('timer.set')),
        isTrue,
      );
      expect(decision.intent, 'timer.set');
      expect(decision.confidence, closeTo(0.93, 0.001));
      expect(decision.source, JevSource.laya);
      expect(decision.slots.seconds, 600);
    });

    test('reads confidence as a bare number and from probabilities', () async {
      final LayaCommandDecider bare = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{'choice': 'alarm.set'},
          },
          'answer_confidence': 0.77,
        },
      );
      expect((await bare.decide('set an alarm for 7', now: now)).confidence,
          closeTo(0.77, 0.001));

      final LayaCommandDecider dist = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{'choice': 'volume.up'},
          },
          'probabilities': <String, dynamic>{
            'intent': <String, dynamic>{
              'choice': <String, dynamic>{'volume.up': 0.81, 'conversation': 0.19},
            },
          },
        },
      );
      expect((await dist.decide('volume up')).confidence, closeTo(0.81, 0.001));
    });

    test('maps conversation and unknown labels', () async {
      final LayaCommandDecider conv = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{'choice': kJevConversationLabel},
          },
          'answer_confidence': 0.9,
        },
      );
      final JevDecision d = await conv.decide('what is the capital of France');
      expect(d.intent, kJevConversationLabel);
      expect(const JevRouter().route(d), isA<JevFallthroughRoute>());

      final LayaCommandDecider odd = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{'choice': 'something.unknown'},
          },
          'answer_confidence': 0.95,
        },
      );
      final JevDecision unknown = await odd.decide('hmm');
      expect(unknown.intent, kJevNoneLabel);
      expect(const JevRouter().route(unknown), isA<JevFallthroughRoute>());
    });

    test('slots are filled by the same rules for a Laya label', () async {
      final LayaCommandDecider laya = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{
              'choice': 'reminder.place — Place reminder',
            },
          },
          'answer_confidence': 0.9,
        },
      );
      final JevDecision d = await laya.decide(
        'remind me to buy milk at the pharmacy',
        now: now,
      );
      expect(d.intent, 'reminder.place');
      expect(d.slots.item, 'buy milk');
      expect(d.slots.place, 'the pharmacy');
      expect(d.slots.shopKind, 'pharmacy');
    });

    test('a failing Laya call falls back to instant rules', () async {
      int posts = 0;
      final LayaCommandDecider broken = LayaCommandDecider(
        post: (uri, body, timeout) async {
          posts++;
          throw Exception('connection refused');
        },
      );
      final JevDecider decider = JevDecider(laya: broken);
      final JevDecision decision = await decider.decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(posts, 1);
      expect(decision.source, JevSource.rules);
      expect(decision.intent, 'timer.set');
      expect(decision.slots.seconds, 600);
    });

    test('a low-confidence Laya answer falls through when rules miss',
        () async {
      final LayaCommandDecider unsure = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{
              'choice': 'timer.set',
              'answer_confidence': 0.2,
            },
          },
        },
      );
      final JevDecider decider = JevDecider(laya: unsure);
      final JevDecision decision = await decider.decide(
        'could you kindly start a ten minute egg timer please',
        now: now,
      );
      expect(decision.source, JevSource.laya);
      expect(decision.confidence, closeTo(0.2, 0.001));
      expect(const JevRouter().route(decision), isA<JevFallthroughRoute>());
    });

    test('a low-confidence Laya answer is rescued by an exact rule match',
        () async {
      final LayaCommandDecider unsure = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{
              'choice': 'timer.set: set or start a timer',
              'answer_confidence': 0.42,
            },
          },
        },
      );
      final JevDecider decider = JevDecider(laya: unsure);
      final JevDecision decision = await decider.decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(decision.source, JevSource.rules);
      expect(decision.intent, 'timer.set');
      expect(decision.confidence, 1.0);
      expect(const JevRouter().route(decision), isA<JevActionRoute>());
    });

    test('a confident Laya command wins even when rules could match',
        () async {
      final LayaCommandDecider sure = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{
              'choice': 'timer.set: set or start a timer',
              'answer_confidence': 0.95,
            },
          },
        },
      );
      final JevDecision decision = await JevDecider(laya: sure).decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(decision.source, JevSource.laya);
      expect(decision.confidence, closeTo(0.95, 0.001));
      expect(decision.slots.seconds, 600);
    });

    test('the real laya-serve response shape is parsed', () async {
      final LayaCommandDecider real = LayaCommandDecider(
        post: (uri, body, timeout) async => <String, dynamic>{
          'answers': <String, dynamic>{
            'intent': <String, dynamic>{
              'type': 'choice',
              'choice': 'timer.set: set or start a timer',
              'probabilities': <String, dynamic>{
                'timer.set: set or start a timer': 0.9,
              },
              'confidence': 0.93,
              'answer_confidence': 0.9,
            },
          },
          'usage': <String, dynamic>{'input_tokens': 337, 'truncated': false},
          'routing': <String, dynamic>{'model': 'multilingual'},
        },
      );
      final JevDecision d = await real.decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(d.intent, 'timer.set');
      expect(d.confidence, closeTo(0.9, 0.001));
    });

    test('every catalog command has a short Laya criterion', () {
      final Map<String, String> criteria = LayaCommandDecider.buildCriteria();
      for (final JevCommand command in kJevCommands) {
        expect(
          criteria.values.contains(command.id),
          isTrue,
          reason: 'missing criterion for ${command.id}',
        );
      }
      expect(
        criteria.values.contains(kJevConversationLabel),
        isTrue,
      );
    });

    test('the decider interface returns label, confidence and slots', () async {
      const JevRuleCommandDecider rules = JevRuleCommandDecider();
      final JevDecision decision = await rules.decide(
        'set a timer for 10 minutes',
        now: now,
      );
      expect(decision.intent, 'timer.set');
      expect(decision.confidence, 1.0);
      expect(decision.slots.toMap()['seconds'], 600);
      expect(decision.toLogMap()['source'], 'rules');
      expect(decision.elapsedMicros, greaterThanOrEqualTo(0));
    });
  });

  test('normalisation keeps clock colons and drops punctuation', () {
    expect(jevNormalize("Set an alarm for 7:30 p.m."), 'set an alarm for 7:30 pm');
    expect(jevNormalize('reminder: call mom'), 'reminder call mom');
    expect(jevNormalize('wi-fi off'), 'wifi off');
  });
}
