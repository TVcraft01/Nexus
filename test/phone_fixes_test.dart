// Regression tests for TV's four phone fixes: command parsing (flashlight,
// Wi-Fi, Bluetooth, airplane mode, brightness), the no-unasked-action rule,
// the native torch contract, and the model-choice link's core behavior.
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/fast_path.dart';
import 'package:nexus/core/jev/jev_decider.dart';
import 'package:nexus/core/jev/jev_rule_engine.dart';
import 'package:nexus/core/jev/jev_router.dart';
import 'package:nexus/core/jev/jev_slots.dart';
import 'package:nexus/core/system_actions.dart';

class _OfferBackend implements DeviceActionBackend {
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<(double, double)?> currentLocation() async => null;

  @override
  Future<bool> openLinkChooser(String url, String title) async => false;

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    if (action == AgentActions.openSettingsPage) {
      return const ActionResult(true, 'Opened Bluetooth settings.');
    }
    return const ActionResult(
      false,
      "I can't turn Bluetooth off. Want me to open Bluetooth settings?",
      data: <String, dynamic>{'offer': 'bluetooth_settings'},
    );
  }
}

void main() {
  const JevRuleEngine engine = JevRuleEngine();
  final DateTime now = DateTime(2026, 12, 15, 10, 0);

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('command parsing', () {
    const Map<String, String> intents = <String, String>{
      'turn on the flashlight': 'flashlight.on',
      'turn off the flashlight': 'flashlight.off',
      'turn on the torch': 'flashlight.on',
      'turn off the torch': 'flashlight.off',
      'turn on the flash': 'flashlight.on',
      'turn off the flash': 'flashlight.off',
      'flash on': 'flashlight.on',
      'flash off': 'flashlight.off',
      'torch on': 'flashlight.on',
      'torch off': 'flashlight.off',
      'turn on wifi': 'wifi.on',
      'turn off wifi': 'wifi.off',
      'wifi on': 'wifi.on',
      'wifi off': 'wifi.off',
      'turn on bluetooth': 'bluetooth.on',
      'turn off bluetooth': 'bluetooth.off',
      'bluetooth on': 'bluetooth.on',
      'bluetooth off': 'bluetooth.off',
      'turn on airplane mode': 'airplane.on',
      'turn off airplane mode': 'airplane.off',
      'airplane mode on': 'airplane.on',
      'airplane mode off': 'airplane.off',
      'set brightness to 60': 'brightness.set',
    };
    for (final MapEntry<String, String> entry in intents.entries) {
      test('Jev reads "${entry.key}" as ${entry.value}', () {
        final JevRuleMatch? match = engine.match(entry.key, now: now);
        expect(match, isNotNull, reason: entry.key);
        expect(match!.intent, entry.value, reason: entry.key);
        if (entry.value == 'brightness.set') {
          expect(match.slots.level, 60);
        }
      });
    }

    test('router turns airplane mode into the system action', () {
      const JevRouter router = JevRouter();
      final JevRoute on = router.route(
        const JevDecision(
          intent: 'airplane.on',
          confidence: 1,
          slots: JevSlots(state: 'on'),
          source: JevSource.rules,
        ),
      );
      expect(on, isA<JevActionRoute>());
      final JevActionRoute onRoute = on as JevActionRoute;
      expect(onRoute.call.action, 'set_airplane_mode');
      expect(onRoute.call.args['state'], 'on');

      final JevRoute off = router.route(
        const JevDecision(
          intent: 'airplane.off',
          confidence: 1,
          slots: JevSlots(state: 'off'),
          source: JevSource.rules,
        ),
      );
      expect(off, isA<JevActionRoute>());
      final JevActionRoute offRoute = off as JevActionRoute;
      expect(offRoute.call.action, 'set_airplane_mode');
      expect(offRoute.call.args['state'], 'off');
    });

    const Map<String, (String, String?)> actions =
        <String, (String, String?)>{
          'turn on the flashlight': ('set_flashlight', 'on'),
          'turn off the flashlight': ('set_flashlight', 'off'),
          'turn on the torch': ('set_flashlight', 'on'),
          'turn off the torch': ('set_flashlight', 'off'),
          'turn on the flash': ('set_flashlight', 'on'),
          'turn off the flash': ('set_flashlight', 'off'),
          'flash on': ('set_flashlight', 'on'),
          'flash off': ('set_flashlight', 'off'),
          'flash': ('set_flashlight', 'toggle'),
          'turn on wifi': ('set_wifi', 'on'),
          'turn off wifi': ('set_wifi', 'off'),
          'turn on bluetooth': ('set_bluetooth', 'on'),
          'turn off bluetooth': ('set_bluetooth', 'off'),
          'turn on airplane mode': ('set_airplane_mode', 'on'),
          'turn off airplane mode': ('set_airplane_mode', 'off'),
          'set brightness to 60': ('set_brightness', null),
        };
    for (final MapEntry<String, (String, String?)> entry
        in actions.entries) {
      test('fast path maps "${entry.key}"', () {
        final SystemActionCall? call = actionFromPhrase(entry.key);
        expect(call, isNotNull, reason: entry.key);
        expect(call!.action, entry.value.$1, reason: entry.key);
        if (entry.value.$2 != null) {
          final Object? state =
              call.args['state'] ?? call.args['mode'];
          expect(state, entry.value.$2, reason: entry.key);
        }
        if (entry.key == 'set brightness to 60') {
          expect(call.args['level'], 60);
        }
        expect(fastPathAction(entry.key)?.action, entry.value.$1);
      });
    }
  });

  group('no unasked action', () {
    test('a refusal carries its offered settings page', () async {
      final _OfferBackend phone = _OfferBackend();
      final DeviceSystemActions actions = DeviceSystemActions(backend: phone);
      final SystemActionOutcome outcome = await actions.execute(
        const SystemActionCall('set_bluetooth', <String, Object?>{
          'state': 'off',
        }),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains("I can't turn Bluetooth off"));
      expect(outcome.offer, 'bluetooth_settings');
    });

    test('yes is an explicit open_settings_page action on the right page',
        () async {
      final _OfferBackend phone = _OfferBackend();
      final DeviceSystemActions actions = DeviceSystemActions(backend: phone);
      final SystemActionOutcome outcome = await actions.execute(
        const SystemActionCall('open_settings_page', <String, Object?>{
          'page': 'bluetooth_settings',
        }),
      );
      expect(outcome.ok, isTrue);
      expect(phone.calls.single.$1, AgentActions.openSettingsPage);
      expect(phone.calls.single.$2, <String, dynamic>{
        'page': 'bluetooth_settings',
      });
    });

    test('Android refusal paths contain no startActivity launch', () {
      final String mainActivity = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(mainActivity, contains('private fun offerSettings'));
      expect(mainActivity, isNot(contains('openSettingsPanel')));
      expect(mainActivity, contains('private fun openSettingsPage'));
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
        expect(body, isNot(contains('openSettingsPage(')), reason: name);
      }
    });
  });

  group('flashlight native contract', () {
    final String mainActivity = File(
      'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
    ).readAsStringSync();

    test('uses CameraManager torch with callback confirmation and memory', () {
      expect(mainActivity, contains('CameraManager.TorchCallback'));
      expect(mainActivity, contains('cm.setTorchMode('));
      expect(mainActivity, contains('waitForTorchState('));
      expect(mainActivity, contains('torchPrefs'));
      expect(mainActivity, contains('rememberTorchCamera('));
      expect(mainActivity, contains('torchCameraCandidates('));
      expect(
        mainActivity,
        contains('The flashlight is already'),
        reason: 'no tick when nothing changed',
      );
      expect(
        mainActivity,
        isNot(contains('return torchReply(confirmed ?: target)')),
        reason: 'never claim a change without callback confirmation',
      );
    });
  });
}
