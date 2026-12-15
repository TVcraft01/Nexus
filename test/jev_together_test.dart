// Regression tests for TV's three Samsung faults plus the clock-app timer:
// number-first and glued timer/alarm forms, the plain not-understood sentence,
// the success tick only on real success, and the Android Clock app hand-off.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/jev/jev_rule_engine.dart';
import 'package:nexus/core/jev/jev_slots.dart';
import 'package:nexus/core/jev/jev_unknown.dart';
import 'package:nexus/core/system_actions.dart';

class _ReplyBackend extends DeviceActionBackend {
  _ReplyBackend(this.reply);
  final ActionResult reply;
  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async =>
      reply;
}

void main() {
  const JevRuleEngine engine = JevRuleEngine();
  final DateTime now = DateTime(2026, 12, 15, 10, 0);

  group('fault 1: timer forms parse', () {
    const Map<String, int> durations = <String, int>{
      '5min': 300,
      '5 min': 300,
      '5 minutes': 300,
      'set a timer for 5min': 300,
      'set a timer for 5 min': 300,
      'set a timer for 5 minutes': 300,
      'set a 5min timer': 300,
      'set a 5 min timer': 300,
      'a 5min timer': 300,
      '5min timer': 300,
      'timer 5': 300,
      'timer 5 minutes': 300,
      'set a timer for 5': 300,
      'set a timer for five': 300,
      'half an hour': 1800,
      'half an hour timer': 1800,
      'set a timer for half an hour': 1800,
      'an hour and a half': 5400,
      'an hour and a half timer': 5400,
      'set a timer for an hour and a half': 5400,
      '1h30': 5400,
      'set a timer for 1h30': 5400,
      'timer 1h30': 5400,
      '1 h 30': 5400,
      '1h30m': 5400,
      '1.5 hours': 5400,
      '5m30s': 330,
      'please set a timer for 5min': 300,
      'can you set a timer for 5 minutes': 300,
    };
    for (final MapEntry<String, int> entry in durations.entries) {
      final String phrase = entry.key;
      final int expected = entry.value;
      test('"$phrase" -> $expected seconds', () {
        final JevRuleMatch? match = engine.match(phrase, now: now);
        expect(match, isNotNull, reason: '"$phrase" must parse as a timer');
        expect(match!.intent, 'timer.set', reason: phrase);
        expect(match.slots.seconds, expected, reason: phrase);
      });
    }

    test('bare duration words parse directly', () {
      expect(jevParseDuration('5min'), 300);
      expect(jevParseDuration('5 min'), 300);
      expect(jevParseDuration('half an hour'), 1800);
      expect(jevParseDuration('an hour and a half'), 5400);
      expect(jevParseDuration('1h30'), 5400);
    });
  });

  group('timer stop phrasings and typos', () {
    const List<String> phrases = <String>[
      'stop the timer',
      'cancel timer',
      'cancel the timer',
      'stop my 5 min timer',
      'stop the 5-minute timer',
      'stpo the timer',
      'turn off the timer',
      'turn the timer off',
      'clear all timers',
    ];
    for (final String phrase in phrases) {
      test('"$phrase" -> timer.cancel', () {
        final JevRuleMatch? match = engine.match(phrase, now: now);
        expect(match, isNotNull, reason: phrase);
        expect(match!.intent, 'timer.cancel', reason: phrase);
      });
    }

    test('timer.cancel carries all vs next scope', () {
      expect(
        engine.match('stop the timer', now: now)!.slots.scope,
        'next',
      );
      expect(
        engine.match('stop my 5 min timer', now: now)!.slots.scope,
        'next',
      );
      expect(
        engine.match('cancel all timers', now: now)!.slots.scope,
        'all',
      );
    });
  });

  group('fault 1: alarm forms parse', () {
    const Map<String, (int, int)> clocks = <String, (int, int)>{
      'set an alarm for 7': (7, 0),
      'set an alarm for 7am': (7, 0),
      'set an alarm for 7:30': (7, 30),
      'set an alarm for 7:30 pm': (19, 30),
      'set an alarm for 19:30': (19, 30),
      'set an alarm for 0730': (7, 30),
      'set an alarm for 730': (7, 30),
      'set an alarm for 7h30': (7, 30),
      'set an alarm for 7 30': (7, 30),
      'set an alarm for seven thirty': (7, 30),
      'set an alarm for half past seven': (7, 30),
      'set an alarm for quarter past 8': (8, 15),
      'set a 7am alarm': (7, 0),
      '7am alarm': (7, 0),
      'please set an alarm for 7:30 pm': (19, 30),
    };
    for (final MapEntry<String, (int, int)> entry in clocks.entries) {
      final String phrase = entry.key;
      final (int, int) expected = entry.value;
      test('"$phrase" -> ${expected.$1}:${expected.$2}', () {
        final JevRuleMatch? match = engine.match(phrase, now: now);
        expect(match, isNotNull, reason: '"$phrase" must parse as an alarm');
        expect(match!.intent, 'alarm.set', reason: phrase);
        expect((match.slots.hour, match.slots.minute), expected, reason: phrase);
      });
    }
  });

  group('fault 2: command-like but unknown is one plain sentence', () {
    const List<String> commands = <String>[
      'set the flux capacitor to eleven',
      'please open the fridge',
      'can you turn on the torch',
      'timer something',
      'cancel the moon',
    ];
    for (final String phrase in commands) {
      test('"$phrase" is command-like', () {
        expect(jevLooksLikeCommand(phrase), isTrue, reason: phrase);
      });
    }

    const List<String> questionsAndRequests = <String>[
      'what is the capital of France',
      'how are you',
      'make me a page',
      'do something silly',
      'tell me a story',
      'remember this',
      'draft above the keys',
      'I need to focus: begin a countdown of five minutes',
      '',
    ];
    for (final String phrase in questionsAndRequests) {
      test('"$phrase" is not treated as an unknown command', () {
        expect(jevLooksLikeCommand(phrase), isFalse, reason: phrase);
      });
    }

    test('the sentence is the fixed plain one', () {
      expect(
        kJevUnknownCommandReply,
        "I did not get that. Try 'set a timer for 5 minutes'.",
      );
    });
  });

  group('fault 3: reply-card success flag follows the real result', () {
    test('timer failure stays ok false', () async {
      final DeviceSystemActions actions = DeviceSystemActions(
        backend: _ReplyBackend(
          const ActionResult(false, 'That did not work.'),
        ),
      );
      final SystemActionOutcome outcome = await actions.execute(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":300}')!,
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, 'That did not work.');
    });

    test('Android clock-app timer sentence is kept on success', () async {
      const String said =
          'Timer set for 5 minutes; it will ring in the clock app.';
      final DeviceSystemActions actions = DeviceSystemActions(
        backend: _ReplyBackend(const ActionResult(true, said)),
      );
      final SystemActionOutcome outcome = await actions.execute(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":300}')!,
      );
      expect(outcome.ok, isTrue);
      expect(outcome.message, said);
    });

    test('clock refused fallback sentence is kept too', () async {
      const String said =
          'Timer set for 5 minutes; your clock app refused, '
          'so Nexus will ring instead.';
      final DeviceSystemActions actions = DeviceSystemActions(
        backend: _ReplyBackend(const ActionResult(true, said)),
      );
      final SystemActionOutcome outcome = await actions.execute(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":300}')!,
      );
      expect(outcome.ok, isTrue);
      expect(outcome.message, said);
    });
  });

  group('clock-app timer and failure tick on Android', () {
    final String mainActivity = File(
      'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
    ).readAsStringSync();
    final String alarms = File(
      'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
    ).readAsStringSync();

    test('setTimer talks to both the Clock app and Nexus own alarm', () {
      expect(mainActivity, contains('AlarmClock.ACTION_SET_TIMER'));
      expect(mainActivity, contains('ReminderAlarms(this).scheduleTimer('));
      expect(
        mainActivity,
        contains('it will ring in the clock app'),
      );
      expect(
        mainActivity,
        contains('your clock app refused, so Nexus will ring instead'),
      );
      expect(alarms, contains('fun scheduleTimer('));
      expect(alarms, contains('fun cancelTimers()'));
    });

    test('timer stop uses the Clock action and verifies removal before ok',
        () {
      final String manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      final String listener = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ClockTimerListener.kt',
      ).readAsStringSync();
      expect(listener, contains('class ClockTimerListener : NotificationListenerService()'));
      expect(listener, contains('action.actionIntent.send()'));
      expect(listener, contains('activeNotifications?.any { it.key == key }'));
      expect(listener, contains('if (!stillThere)'));
      expect(mainActivity, contains('ClockTimerListener.stopClockTimers'));
      expect(mainActivity, contains('ClockTimerListener.hasAccess'));
      expect(mainActivity, contains('ACTION_NOTIFICATION_LISTENER_SETTINGS'));
      expect(mainActivity, contains('I need Notification access to stop the timer'));
      expect(mainActivity, contains('"ok" to true'));
      expect(mainActivity, contains('"ok" to false'));
      expect(manifest, contains('android.permission.BIND_NOTIFICATION_LISTENER_SERVICE'));
      expect(manifest, contains('.ClockTimerListener'));
      expect(manifest, contains('android.intent.action.SHOW_TIMERS'));
    });

    test('settings fallback and missing brightness access are offers, not successes',
        () {
      final int offer = mainActivity.indexOf('private fun offerSettings');
      expect(offer, greaterThanOrEqualTo(0));
      final String offerBody = mainActivity.substring(offer, offer + 420);
      expect(offerBody, contains('"ok" to false'));
      expect(offerBody, contains('"offer" to page'));

      final int brightness = mainActivity.indexOf('private fun setBrightness');
      expect(brightness, greaterThanOrEqualTo(0));
      final String brightnessBody = mainActivity.substring(
        brightness,
        brightness + 1600,
      );
      expect(brightnessBody, contains('offerSettings('));
      expect(brightnessBody, contains('modify system settings'));
      expect(brightnessBody, isNot(contains('startActivity(')));

      // Every system toggle refuses and offers; none launches a screen by
      // itself. Only openSettingsPage (called after an explicit yes) starts an
      // activity for a settings page.
      for (final String name in <String>[
        'setWifi',
        'setBluetooth',
        'setBrightness',
        'setRinger',
        'setDnd',
        'setAirplaneMode',
        'stopTimerAction',
        'dismissTimer',
      ]) {
        final int at = mainActivity.indexOf('private fun $name');
        expect(at, greaterThanOrEqualTo(0), reason: name);
        final String rest = mainActivity.substring(at);
        final int next = rest.indexOf('\n    private fun ', 10);
        final String body = next > 0 ? rest.substring(0, next) : rest;
        expect(body, isNot(contains('startActivity(')), reason: name);
        expect(body, isNot(contains('openSettingsPanel')), reason: name);
      }
      expect(mainActivity, isNot(contains('openSettingsPanel')));
      expect(mainActivity, contains('private fun openSettingsPage'));
    });
  });
}
