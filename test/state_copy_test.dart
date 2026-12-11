// What a row says is the state the row is in.
//
// Three faults from the phone review, each pinned so it cannot come back:
//
//  1. a tool switch kept its "Off — …" sentence while the switch was on, so the
//     row said the opposite of what the owner could see;
//  2. the Chat header's chip claimed an on-device model while the empty screen
//     said no model was set up;
//  3. the Devices screen said nothing could pair and then offered ways to pair.
//
// The Devices half lives in test/pair_flow_test.dart, next to the switch it
// follows.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/ai_status.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/tool_switches.dart';
import 'package:nexus/main_ui.dart'
    show
        HomeTab,
        NexusTheme,
        SettingsTab,
        kNexusChatNeedsModel,
        nexusToolSwitchKey;
import 'package:nexus/mesh/mesh_service.dart';

NexusStore _store() {
  final NexusStore store = NexusStore(
    explicitPath: '${Directory.systemTemp.createTempSync('state').path}/s.json',
  )..autoUpdate = false;
  return store;
}

MeshService _mesh(NexusStore store) => MeshService(
  identity: DeviceInfo(id: 'this-phone', name: 'This phone', platform: 'ios'),
  store: store,
);

void main() {
  test('every tool has a line for each of its two states', () {
    for (final ToolSwitch tool in ToolSwitches.all()) {
      expect(tool.onLine, isNot(tool.offLine), reason: tool.title);
      expect(tool.line(true), tool.onLine, reason: tool.title);
      expect(tool.line(false), tool.offLine, reason: tool.title);
      // The first word is the state, so a row cannot be read as its opposite.
      expect(tool.onLine, startsWith('On.'), reason: tool.title);
      expect(tool.offLine, startsWith('Off.'), reason: tool.title);
      expect(tool.onLine, isNot(contains('Off')), reason: tool.title);
    }
  });

  testWidgets('a switch row says the state its switch is in', (tester) async {
    final NexusStore store = _store();
    final MeshService mesh = _mesh(store);
    addTearDown(mesh.stop);
    store.reminders = true;

    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: Scaffold(
          body: SettingsTab(
            darkMode: false,
            onDarkModeChanged: (bool _) {},
            mesh: mesh,
          ),
        ),
      ),
    );
    await tester.pump();

    final ToolSwitch reminders = ToolSwitches.infoFor(ToolKind.reminders);
    final Key row = nexusToolSwitchKey(ToolKind.reminders);
    await tester.scrollUntilVisible(
      find.byKey(row),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    expect(find.text(reminders.onLine), findsOneWidget, reason: 'on is on');
    expect(find.text(reminders.offLine), findsNothing, reason: 'on is not off');

    await tester.tap(
      find.descendant(of: find.byKey(row), matching: find.byType(Switch)),
    );
    await tester.pump();

    expect(store.reminders, isFalse);
    expect(find.text(reminders.offLine), findsOneWidget, reason: 'off is off');
    expect(find.text(reminders.onLine), findsNothing, reason: 'off is not on');
  });

  testWidgets('the Chat header shows no answering chip when nothing answers', (
    tester,
  ) async {
    // The brain is the one thing a widget test cannot download: the probe is
    // the app's own seam for "nothing on this phone and no PC answered".
    AiStatus.debugProbeOverride = () async => const AiStatus(AiSource.none);
    addTearDown(() => AiStatus.debugProbeOverride = null);
    tester.view.physicalSize = const Size(750, 1334);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: const Scaffold(body: HomeTab()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();

    // The empty screen says there is no model. The chip beside the wordmark
    // used to say "On-Device" in the same frame, cut to "On-De…" on a phone.
    expect(find.text(kNexusChatNeedsModel), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('hive-chip')),
      findsNothing,
      reason: 'nothing answers, so nothing may claim to',
    );
  });
}
