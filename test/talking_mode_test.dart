import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/earphones_route.dart';
import 'package:nexus/core/talking_mode.dart';

/// Fake audio route: what the phone reports, and a stream of changes.
class FakeRoutePlatform implements EarphonesPlatform {
  List<String> current = const <String>['speaker'];
  final StreamController<List<String>> incoming =
      StreamController<List<String>>.broadcast();

  @override
  Future<List<String>> route() async => current;

  @override
  Stream<List<String>> changes() => incoming.stream;

  Future<void> close() => incoming.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('earphones route detection', () {
    test('wired, USB-C and Bluetooth output routes count as earphones', () {
      for (final String route in const <String>[
        'wired_headset',
        'wired_headphones',
        'usb_headset',
        'bluetooth_sco',
        'bluetooth_a2dp',
        'ble_headset',
      ]) {
        expect(earphonesOnRoute(<String>['speaker', route]), isTrue, reason: route);
      }
    });

    test('speaker and earpiece alone are not earphones', () {
      expect(earphonesOnRoute(const <String>['speaker']), isFalse);
      expect(earphonesOnRoute(const <String>['speaker', 'earpiece']), isFalse);
      expect(earphonesOnRoute(const <String>['other']), isFalse);
      expect(earphonesOnRoute(const <String>[]), isFalse);
    });

    test('monitor follows the route and tells listeners only on a change', () async {
      final platform = FakeRoutePlatform();
      final route = EarphonesRoute(platform: platform);
      addTearDown(() async {
        route.dispose();
        await platform.close();
      });
      var changes = 0;
      route.addListener(() => changes++);

      expect(route.connected, isFalse);
      await route.start();
      expect(route.connected, isFalse);
      expect(changes, 0);

      // Earphones plugged in: one change, reported.
      platform.current = const <String>['speaker', 'wired_headphones'];
      await route.refresh();
      expect(route.connected, isTrue);
      expect(changes, 1);

      // Same route again: no second notification.
      await route.refresh();
      expect(changes, 1);

      // A route event with Bluetooth earbuds keeps it on; taking them out
      // flips it off.
      platform.incoming.add(const <String>['bluetooth_a2dp']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(route.connected, isTrue);
      expect(changes, 1);
      platform.incoming.add(const <String>['speaker']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(route.connected, isFalse);
      expect(changes, 2);
    });

    test('recheck notifies even when the route did not change', () async {
      final platform = FakeRoutePlatform();
      final route = EarphonesRoute(platform: platform);
      addTearDown(() async {
        route.dispose();
        await platform.close();
      });
      var changes = 0;
      route.addListener(() => changes++);
      await route.start();
      await route.recheck();
      expect(changes, 1);
    });
  });

  group('talking-mode question matching', () {
    final DateTime now = DateTime(2026, 12, 22, 17, 5);

    test('what time is it gives the clock answer', () {
      final reply = answerTalkingPhrase('what time is it', now: now);
      expect(reply.kind, TalkingReplyKind.clock);
      expect(reply.spoken, "It's 17:05 on Tuesday 22 December 2026.");
      expect(reply.shown, reply.spoken);
    });

    test('what is the date and what day is it are answered', () {
      expect(
        answerTalkingPhrase('what is the date?', now: now).kind,
        TalkingReplyKind.clock,
      );
      expect(
        answerTalkingPhrase('what day is it', now: now).kind,
        TalkingReplyKind.clock,
      );
      expect(
        answerTalkingPhrase("what's the time", now: now).kind,
        TalkingReplyKind.clock,
      );
    });

    test('actions are blocked with one line naming the wake word', () {
      for (final String said in const <String>[
        'scroll down',
        'scroll up please',
        'open files',
        'open Pinterest',
        'click save',
        'find send',
        'stop',
        'set an alarm for 7am',
        'alarm',
        'volume down',
        'tell me a story',
        'what is the weather',
      ]) {
        final reply = answerTalkingPhrase(said, now: now);
        expect(reply.kind, TalkingReplyKind.blocked, reason: said);
        expect(reply.spoken, 'Say Nexus first for that.');
        expect(reply.shown, 'Say Nexus first for that.');
      }
    });

    test('silence gets the honest unclear answer', () {
      for (final String said in const <String>['', '   ']) {
        final reply = answerTalkingPhrase(said, now: now);
        expect(reply.kind, TalkingReplyKind.unclear, reason: said);
        expect(reply.spoken, "I didn't get that.");
        expect(reply.shown, "I didn't get that.");
      }
    });

    test('simple question kinds are accepted without the wake word', () {
      expect(answerTalkingPhrase('what can you do', now: now).kind,
          TalkingReplyKind.capabilities);
      expect(answerTalkingPhrase('what is the battery', now: now).kind,
          TalkingReplyKind.battery);
      expect(answerTalkingPhrase('what alarms are set', now: now).kind,
          TalkingReplyKind.alarms);
      expect(answerTalkingPhrase('what timers are set', now: now).kind,
          TalkingReplyKind.timers);
    });
  });

  group('failure line repeat guard', () {
    test('one line is reported once, then held back for the cooldown', () {
      DateTime now = DateTime(2026, 12, 22, 17, 0, 0);
      final FailureGuard guard = FailureGuard(clock: () => now);
      expect(guard.shouldReport("I didn't get that."), isTrue);
      expect(guard.shouldReport("I didn't get that."), isFalse);
      // Still inside 8 seconds: no repeat in the ear.
      now = now.add(const Duration(seconds: 7));
      expect(guard.shouldReport("I didn't get that."), isFalse);
      // A different line passes at once.
      expect(guard.shouldReport("Desktop actions need the wake word."), isTrue);
      // After the cooldown the original line may be said again, once.
      now = now.add(const Duration(seconds: 8));
      expect(guard.shouldReport("I didn't get that."), isTrue);
      expect(guard.shouldReport("I didn't get that."), isFalse);
    });

    test('reset lets the next report through', () {
      final DateTime now = DateTime(2026, 12, 22, 17, 0, 0);
      final FailureGuard guard = FailureGuard(clock: () => now);
      expect(guard.shouldReport('line'), isTrue);
      guard.reset();
      expect(guard.shouldReport('line'), isTrue);
    });
  });
}
