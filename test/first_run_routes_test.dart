// The first-run routes a new user could not find.
//
// The walkthrough spent three minutes on sentences that say "in Settings" with
// nothing to tap, could not finish a pairing, could not set a reminder without
// a model, and could not get back to Home. Each one is a test here, because
// each one is a route rather than a sentence: a screen that names a place has
// to open it.
import 'dart:io';

import 'package:flutter/cupertino.dart' show CupertinoTextField;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart' show DeviceInfo;
import 'package:nexus/core/paired_devices.dart'
    show PairedDevice, PairedDevices, thisDeviceRow;
import 'package:nexus/core/reminder_alarms.dart' show ReminderPermission;
import 'package:nexus/core/reminders.dart' show Reminder;
import 'package:nexus/core/store.dart' show NexusStore;
import 'package:nexus/main_ui.dart'
    show FilesTab, HomeTab, kNexusChatHome, kNexusFilesHome;
import 'package:nexus/mesh/mesh_service.dart' hide PairedDevice;
import 'package:nexus/ui/home_grid.dart';
import 'package:nexus/ui/pair_sheet.dart';
import 'package:nexus/ui/reminder_form_sheet.dart';
import 'package:nexus/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A store on a scratch file, so a saved reminder can be read back.
NexusStore _store(String name) {
  final Directory dir = Directory.systemTemp.createTempSync(name);
  return NexusStore(explicitPath: '${dir.path}/state.json')..autoUpdate = false;
}

/// A mesh that opens no sockets: the grid and the sheet read its store only.
MeshService _idleMesh(NexusStore store) => MeshService(
  identity: DeviceInfo(id: 'fresh-device', name: 'Fresh PC', platform: 'linux'),
  store: store,
);

Future<void> _pumpGrid(
  WidgetTester tester, {
  required MeshService mesh,
  required void Function() onSettings,
  void Function()? onPair,
  bool firstRun = false,
}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexusTheme(),
      home: Scaffold(
        body: NexusHomeGrid(
          mesh: mesh,
          firstRun: firstRun,
          onOpenFiles: () {},
          onOpenChat: () {},
          onOpenVoice: () {},
          onOpenActions: () {},
          onTalk: () {},
          onOpenSettings: onSettings,
          onPair: onPair,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    PairedDevices.override = null;
    NexusHomeGrid.debugForceFirstRun = null;
  });

  testWidgets('Home has a Settings gear, and the first-run model row opens it',
      (WidgetTester tester) async {
    int settings = 0;
    await _pumpGrid(
      tester,
      mesh: _idleMesh(_store('gear')),
      onSettings: () => settings++,
      firstRun: true,
    );

    expect(find.byKey(kNexusSettingsGear), findsOneWidget);
    await tester.tap(find.byKey(kNexusSettingsGear));
    expect(settings, 1, reason: 'the gear did not open Settings');

    await tester.ensureVisible(find.byKey(kNexusFirstRunModel));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusFirstRunModel));
    expect(settings, 2, reason: 'the "Settings → Brain" row did not open it');
  });

  testWidgets('a fresh install shows no example devices', (
    WidgetTester tester,
  ) async {
    PairedDevices.override = () =>
        PairedDevices(seed: <PairedDevice>[thisDeviceRow()]);
    await _pumpGrid(
      tester,
      mesh: _idleMesh(_store('empty')),
      onSettings: () {},
      onPair: () {},
    );

    // The line is under the grid, so the list has to be dragged to it before
    // it is built: that is where a real thumb finds it too.
    await tester.drag(find.byType(ListView), const Offset(0, -4000));
    await tester.pumpAndSettle();

    expect(find.text('Not paired yet.'), findsOneWidget);
    expect(find.text('Pair a device'), findsOneWidget);
    expect(find.textContaining('My PC'), findsNothing);
    expect(find.textContaining('Studio Mac'), findsNothing);
  });

  testWidgets('first-run pairing is finished inside the sheet, and the fields '
      'look typed', (WidgetTester tester) async {
    final NexusStore store = _store('pair');
    final MeshService mesh = _idleMesh(store);
    expect(store.pairingEnabled, isFalse, reason: 'a fresh install starts off');

    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(),
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showPairSheet(ctx, mesh: mesh),
                child: const Text('open pairing'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open pairing'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Step 1 of 2'), findsOneWidget);
    expect(find.byKey(kNexusPairEnableSwitch), findsOneWidget);

    await tester.tap(find.byKey(kNexusPairEnableSwitch));
    await tester.pump();
    expect(store.pairingEnabled, isTrue, reason: 'the switch stayed off');

    await tester.tap(find.text('More ways to connect'));
    await tester.pump();
    await tester.tap(find.text('Enter a code from the other device'));
    await tester.pump();

    expect(find.text('Step 2 of 2'), findsOneWidget);
    for (final Key key in <Key>[
      kNexusPairCodeField,
      kNexusPairAddressField,
      kNexusPairPortField,
    ]) {
      expect(find.byKey(key), findsOneWidget);
    }
    final CupertinoTextField code =
        tester.widget<CupertinoTextField>(find.byKey(kNexusPairCodeField));
    expect(
      code.style?.color,
      kNexusPairFieldInk,
      reason: 'the typed code must be dark ink, not the system grey',
    );
    final BoxDecoration decoration = code.decoration!;
    expect(decoration.color, const Color(0xFFFFFFFF));
  });

  testWidgets('a reminder is saved with no model anywhere', (
    WidgetTester tester,
  ) async {
    final NexusStore store = _store('reminder');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(),
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showReminderFormSheet(
                  ctx,
                  store: store,
                  permission: ReminderPermission.granted,
                ),
                child: const Text('open form'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open form'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(kNexusReminderTitle), 'Take out the bin');
    await tester.tap(find.byKey(kNexusReminderSave));
    await tester.pumpAndSettle();

    expect(store.agentReminders.length, 1);
    final Reminder? saved = Reminder.fromJsonLine(store.agentReminders.single);
    expect(saved?.text, 'Take out the bin');
    expect(saved!.dueAt.isAfter(DateTime.now()), isTrue);
  });

  testWidgets('Files has a control that goes back to Home', (
    WidgetTester tester,
  ) async {
    int home = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(),
        home: FilesTab(active: false, onGoHome: () => home++),
      ),
    );
    await tester.pump();
    expect(find.byKey(kNexusFilesHome), findsOneWidget);
    await tester.tap(find.byKey(kNexusFilesHome));
    expect(home, 1);
  });

  testWidgets('Chat has a control that goes back to Home', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    int home = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(),
        home: HomeTab(onGoHome: () => home++),
      ),
    );
    await tester.pump();
    expect(find.byKey(kNexusChatHome), findsOneWidget);
    await tester.tap(find.byKey(kNexusChatHome));
    expect(home, 1);
  });
}
