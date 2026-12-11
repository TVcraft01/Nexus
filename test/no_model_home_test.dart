// The no-model home: eight jobs, no download, no model.
//
// Two claims, and they are the phase's two claims:
//
//   1. The app opens on the grid, with no model installed and no prompt to
//      fetch one. Nothing on that screen asks a model for anything.
//   2. Every tile leads somewhere real. Each one is tapped here, and what it
//      does is asserted: a page change, a route, a sheet over real data, or an
//      honest sentence when this device cannot do the job.
//
// One test per kind of destination, rather than one long walk: a sheet has its
// own test so nothing has to be dismissed to reach the next tile.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/attachment_pickers.dart'
    show AttachmentPickers, PickedAttachment;
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/paired_devices.dart'
    show PairedDevice, PairedDevices, thisDeviceRow;
import 'package:nexus/core/screen_capture.dart'
    show ScreenCapture, ScreenCaptureResult;
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart' show NexusUiApp, kNexusSheetClose;
import 'package:nexus/mesh/mesh_service.dart' hide PairedDevice;
import 'package:nexus/ui/home_grid.dart';
import 'package:nexus/ui/reminder_form_sheet.dart'
    show kNexusReminderSave, kNexusReminderTitle;
import 'package:nexus/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const List<Key> _allTiles = <Key>[
  kNexusTileFiles,
  kNexusTileSend,
  kNexusTileReminders,
  kNexusTileActions,
  kNexusTileScreen,
  kNexusTileClipboard,
  kNexusTileVoice,
  kNexusTileChat,
];

/// The file browser, scripted: the send tile asks for a file, and a widget test
/// has no picker to open.
class _FakePickers implements AttachmentPickers {
  _FakePickers(this.path);

  final String path;

  @override
  Future<PickedAttachment?> captureImage() async => null;

  @override
  Future<PickedAttachment?> pickImage() async => null;

  @override
  Future<PickedAttachment?> pickFile() async =>
      PickedAttachment(path: path, name: 'notes.txt');
}

/// A mesh that opens no sockets: the grid reads its store and its clipboard,
/// and neither needs a network to answer.
MeshService _idleMesh() {
  final NexusStore store = NexusStore(
    explicitPath:
        '${Directory.systemTemp.createTempSync('grid').path}/state.json',
  )..autoUpdate = false;
  return MeshService(
    identity: DeviceInfo(id: 'grid-device', name: 'Grid PC', platform: 'linux'),
    store: store,
  );
}

List<String> _texts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .toList();

/// The grid on its own, with a mesh, so a tile's real handler can run.
Future<void> _pumpGrid(
  WidgetTester tester, {
  required List<String> opened,
  required MeshService mesh,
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
          onOpenFiles: () => opened.add('files'),
          onOpenChat: () => opened.add('chat'),
          onOpenVoice: () => opened.add('voice'),
          onOpenActions: () => opened.add('actions'),
          onTalk: () => opened.add('talk'),
          onAddReminder: () => opened.add('add-reminder'),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapTile(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(key));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the app opens on the grid with no model, and offers none', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'has_onboarded': true,
    });
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    // No model is installed here: a widget test has no model file, and the
    // shell is never handed one. If the grid reached for a model, this would
    // be the test that noticed.
    await tester.pumpWidget(const NexusUiApp());
    await tester.pumpAndSettle();

    for (final Key tile in _allTiles) {
      expect(find.byKey(tile), findsOneWidget, reason: 'missing tile $tile');
    }

    // A grid, not a composer: nothing to type into on the first screen.
    expect(find.byType(TextField), findsNothing);

    // No wall, no prompt, no "the app does nothing" line.
    expect(find.text('Download Recommended AI'), findsNothing);
    expect(find.textContaining('469 MB'), findsNothing);
    expect(find.textContaining('771 MB'), findsNothing);
    expect(find.textContaining('does nothing'), findsNothing);
    expect(
      find.text('The model is optional. A card that needs something says so.'),
      findsOneWidget,
    );
  });

  testWidgets('Files, Chat and Voice lead to the screens that own those jobs', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    final List<String> opened = <String>[];
    addTearDown(mesh.stop);
    await _pumpGrid(tester, opened: opened, mesh: mesh);

    await _tapTile(tester, kNexusTileFiles);
    await _tapTile(tester, kNexusTileChat);
    await _tapTile(tester, kNexusTileVoice);
    expect(opened, <String>['files', 'chat', 'voice']);
  });

  testWidgets('the send tile asks for a file and offers the paired devices', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    final File picked = File(
      '${Directory.systemTemp.createTempSync('gridfile').path}/notes.txt',
    )..writeAsStringSync('Remember the milk.');
    addTearDown(() => picked.parent.deleteSync(recursive: true));
    AttachmentPickers.override = () => _FakePickers(picked.path);
    addTearDown(() => AttachmentPickers.override = null);
    addTearDown(mesh.stop);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileSend);
    expect(
      find.text('Send to'),
      findsOneWidget,
      reason: 'the send tile must reach the device picker, not a dead end',
    );
  });

  testWidgets('the reminders tile lists what is really set', (tester) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    // The store the reminder engine writes: one promise, due later today.
    mesh.store.agentReminders = <String>[
      '{"id":"r1","text":"call Sam","dueAt":"2030-01-01T18:00:00.000","fired":false}',
    ];
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileReminders);
    expect(find.text('Reminders'), findsWidgets);
    expect(find.text('call Sam'), findsOneWidget);
  });

  testWidgets('the reminders sheet closes with its own button', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileReminders);
    expect(find.byKey(kNexusSheetClose), findsOneWidget);
    await tester.tap(find.byKey(kNexusSheetClose));
    await tester.pumpAndSettle();
    expect(
      find.byKey(kNexusSheetClose),
      findsNothing,
      reason: 'the sheet must never be a screen the user cannot leave',
    );
  });

  testWidgets('the add button opens the reminder form, not Chat', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    final List<String> opened = <String>[];
    await _pumpGrid(tester, opened: opened, mesh: mesh);

    await _tapTile(tester, kNexusTileReminders);
    await tester.tap(find.byKey(kNexusAddReminder));
    await tester.pumpAndSettle();
    // A form, written into this device's store. Chat would answer "Chat needs
    // a model to answer", and a reminder needs no model.
    expect(find.byKey(kNexusReminderTitle), findsOneWidget);
    expect(find.byKey(kNexusReminderSave), findsOneWidget);
    expect(opened, isNot(contains('add-reminder')));
    expect(find.byKey(kNexusAddReminder), findsNothing);
  });

  testWidgets('text in a sheet uses the app text style, not the error style', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    mesh.store.agentReminders = <String>[
      '{"id":"r1","text":"call Sam","dueAt":"2030-01-01T18:00:00.000","fired":false}',
    ];
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileReminders);
    // MaterialApp's fallback style is 48-point red text, double-underlined in
    // yellow: a sheet without a Material ancestor showed exactly that, and it is
    // the underlines the owner saw under the title and the empty state.
    final TextStyle style = DefaultTextStyle.of(
      tester.element(find.text('call Sam')),
    ).style;
    expect(style.decoration, isNot(TextDecoration.underline));
  });

  testWidgets('the line under the cards names the paired device', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    addTearDown(() => PairedDevices.override = null);

    PairedDevices.override = () =>
        PairedDevices(seed: <PairedDevice>[thisDeviceRow()]);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);
    // The line is the last thing on the page, so the list has to reach it.
    await tester.scrollUntilVisible(
      find.text('Not paired yet.'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Not paired yet.'), findsOneWidget);

    PairedDevices.override = () => PairedDevices(
      seed: <PairedDevice>[
        thisDeviceRow(),
        const PairedDevice(id: 'p1', name: 'Office PC', publicKey: ''),
      ],
    );
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);
    await tester.scrollUntilVisible(
      find.text('Paired: Office PC.'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Paired: Office PC.'), findsOneWidget);
  });

  testWidgets('the grid opens at its title and a drag scrolls it', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    final ScrollableState list = tester.state(find.byType(Scrollable).first);
    expect(list.position.pixels, 0);
    expect(tester.getTopLeft(find.text('Nexus')).dy, greaterThan(0));

    await tester.drag(find.byType(Scrollable).first, const Offset(0, -120));
    await tester.pumpAndSettle();
    expect(list.position.pixels, greaterThan(0));

    await tester.drag(find.byType(Scrollable).first, const Offset(0, 250));
    await tester.pumpAndSettle();
    expect(list.position.pixels, 0);
  });

  testWidgets('the actions tile opens the page of jobs', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    final List<String> opened = <String>[];
    await _pumpGrid(tester, opened: opened, mesh: mesh);

    // The tile hands off to the actions page, which the shell owns because it
    // owns the runner: what the page contains is asserted in
    // test/actions_page_test.dart, and what this file owes is that the tile
    // really goes there.
    await _tapTile(tester, kNexusTileActions);
    expect(opened, contains('actions'));
  });

  testWidgets('the screenshot tile repeats what the platform answered', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    ScreenCapture.override = () async =>
        const ScreenCaptureResult(null, 'A test said no screenshot today.');
    addTearDown(() => ScreenCapture.override = null);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileScreen);
    expect(
      _texts(tester).any((String s) => s.contains('no screenshot today')),
      isTrue,
      reason: 'the capture result is what the user is told',
    );
  });

  testWidgets('the clipboard tile says what happened, never silently', (
    tester,
  ) async {
    final MeshService mesh = _idleMesh();
    addTearDown(mesh.stop);
    await _pumpGrid(tester, opened: <String>[], mesh: mesh);

    await _tapTile(tester, kNexusTileClipboard);
    // The clipboard read is bounded at two seconds; a read that never answers
    // is reported after it, so the clock has to pass that mark.
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(
      _texts(tester).any(
        (String s) =>
            s.contains('The clipboard is empty') ||
            s.contains('No paired device is reachable') ||
            s.contains('Sent to'),
      ),
      isTrue,
      reason: 'the clipboard tile must report what happened',
    );
  });
}
