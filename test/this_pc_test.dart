// This PC: the page where the owner shares folders and saves commands.
//
// Before it existed, the phone's Open and Run controls could only ever be
// refused, because nothing on the PC could fill the two lists they read. These
// tests drive the page as its owner does: a fresh install, one folder shared and
// taken back, one command saved, and a command that is refused until it has a
// name and its text.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pc_control.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart';

void main() {
  late Directory dir;
  late NexusStore store;
  late Directory shared;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexus_thispc');
    store = NexusStore(explicitPath: '${dir.path}/store.json');
    shared = Directory.systemTemp.createTempSync('nexus_shared');
  });

  tearDown(() {
    for (final Directory folder in <Directory>[dir, shared]) {
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  });

  Future<void> pumpPage(
    WidgetTester tester, {
    Future<String?> Function()? pick,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: ThisPcPage(store: store, pickFolder: pick),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a fresh PC shows both lists empty and says what to do', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester);

    expect(find.byKey(kNexusThisPcPage), findsOneWidget);
    expect(find.text(kNexusNoSharedFoldersText), findsOneWidget);
    expect(find.text(kNexusNoSavedCommandsText), findsOneWidget);
    // The two ways out of an empty page are both on it.
    expect(find.byKey(kNexusAddSharedFolder), findsOneWidget);
    expect(find.byKey(kNexusAddPcCommand), findsOneWidget);
    expect(pcSharedFolders(store), isEmpty);
    expect(savedPcCommands(store), isEmpty);
  });

  testWidgets('adding a folder shares it, and removing it stops sharing', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester, pick: () async => shared.path);

    await tester.tap(find.byKey(kNexusAddSharedFolder));
    await tester.pumpAndSettle();

    // The path is shown, not hidden behind a nickname: the owner has to be able
    // to see which folder he just handed to a phone.
    expect(find.byKey(nexusSharedFolderKey(shared.path)), findsOneWidget);
    expect(find.text(shared.path), findsOneWidget);
    expect(pcSharedFolders(store), <String>[shared.path]);
    expect(find.text(kNexusNoSharedFoldersText), findsNothing);

    await tester.tap(find.byKey(nexusRemoveSharedFolderKey(shared.path)));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Stop sharing'));
    await tester.pumpAndSettle();

    expect(find.byKey(nexusSharedFolderKey(shared.path)), findsNothing);
    expect(pcSharedFolders(store), isEmpty);
    // The empty page is back, with its instruction rather than a blank list.
    expect(find.text(kNexusNoSharedFoldersText), findsOneWidget);
  });

  testWidgets('a command saved here is what a phone may run, with its folder', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester, pick: () async => shared.path);

    await tester.tap(find.byKey(kNexusAddPcCommand));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(kNexusPcCommandName), 'Build the site');
    await tester.enterText(find.byKey(kNexusPcCommandText), 'make site');
    await tester.enterText(find.byKey(kNexusPcCommandFolder), shared.path);
    await tester.tap(find.byKey(kNexusPcCommandSave));
    await tester.pumpAndSettle();

    final List<PcSavedCommand> saved = savedPcCommands(store);
    expect(saved, hasLength(1));
    expect(saved.single.name, 'Build the site');
    expect(saved.single.command, 'make site');
    expect(saved.single.folder, shared.path);
    expect(find.byKey(nexusSavedPcCommandKey(saved.single.id)), findsOneWidget);
    expect(find.textContaining('make site'), findsOneWidget);

    // Editing changes the text that will run, and keeps the id the phone knows.
    final String id = saved.single.id;
    await tester.tap(find.byKey(nexusEditPcCommandKey(id)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(kNexusPcCommandText), 'make site fast');
    await tester.tap(find.byKey(kNexusPcCommandSave));
    await tester.pumpAndSettle();

    expect(savedPcCommands(store).single.id, id);
    expect(savedPcCommands(store).single.command, 'make site fast');
  });

  testWidgets('a command with no name or no text is not saved', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester);

    await tester.tap(find.byKey(kNexusAddPcCommand));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(kNexusPcCommandName), 'Build the site');
    await tester.tap(find.byKey(kNexusPcCommandSave));
    await tester.pumpAndSettle();

    expect(find.text('A command needs a name and its text.'), findsOneWidget);
    expect(savedPcCommands(store), isEmpty);
  });

  testWidgets('deleting a command forgets the yes it was given', (
    WidgetTester tester,
  ) async {
    writePcCommands(store, <PcSavedCommand>[
      const PcSavedCommand(id: 'build', name: 'Build', command: 'make site'),
    ]);
    approvePcCommand(store, 'build');
    await pumpPage(tester);

    await tester.tap(find.byKey(nexusDeletePcCommandKey('build')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(savedPcCommands(store), isEmpty);
    expect(pcApprovedCommands(store), isEmpty);
    expect(find.text(kNexusNoSavedCommandsText), findsOneWidget);
  });
}
