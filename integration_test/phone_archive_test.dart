// The archive, on the phone: one file out of Settings, the same file back in.
//
// The system save sheet is another process, so no test can tap it. The seams in
// `ArchiveIo` take a file instead — the app never sets them — and the rest is
// the real screen: the two rows in Settings, the notice with its counts, the
// conversation coming back exactly once.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/archive.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/ui/archive_rows.dart'
    show kNexusArchiveExportRow, kNexusArchiveImportRow;

import 'phone_kit.dart';

int _lines() => ChatLog.instance.sessions.fold<int>(
  0,
  (int sum, ChatSession session) => sum + session.entries.length,
);

int _withText(String text) {
  int found = 0;
  for (final ChatSession session in ChatLog.instance.sessions) {
    for (final ChatEntry entry in session.entries) {
      if (entry.text == text) found++;
    }
  }
  return found;
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Archive: one file out of Settings, taken back without duplicates', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);

    // One conversation to carry, made the way the screen makes it.
    await ChatLog.instance.attach();
    ChatLog.instance.save(<ChatEntry>[
      const ChatEntry('A line the archive keeps', mine: true),
      const ChatEntry('And the answer.'),
    ]);
    await settle(tester, frames: 6);

    String? written;
    ArchiveIo.saveOverride = (String name, String contents) async {
      written = contents;
      return '/tmp/$name';
    };
    ArchiveIo.openOverride = () async => written;
    addTearDown(ArchiveIo.debugReset);

    // 1. Export: the sheet is the seam, the file is real text.
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);
    await scrollSettingsTo(tester, kNexusArchiveExportRow);
    await tester.tap(find.byKey(kNexusArchiveExportRow));
    await settle(tester, frames: 12);
    expect(written, isNotNull, reason: 'the export wrote no file');
    expect(written!.contains('"format": "nexus-archive"'), isTrue);
    expect(find.textContaining('Saved'), findsOneWidget);
    await shot(binding, '38-archive');

    // 2. The same two rows in the dark.
    await setDarkMode(tester, true);
    await scrollSettingsTo(tester, kNexusArchiveExportRow);
    await shot(binding, '39-archive-dark');
    await followSystemAppearance(tester);

    // 3. A phone without that conversation takes it back, once.
    final int sessionsBefore = ChatLog.instance.sessions.length;
    ChatLog.instance.clear();
    await settle(tester, frames: 6);
    expect(_lines(), 0);

    await scrollSettingsTo(tester, kNexusArchiveImportRow);
    await tester.tap(find.byKey(kNexusArchiveImportRow));
    await settle(tester, frames: 12);
    expect(find.textContaining('Imported'), findsOneWidget);
    expect(_withText('A line the archive keeps'), 1);
    expect(_lines(), 2);
    expect(
      ChatLog.instance.sessions.length,
      sessionsBefore,
      reason: 'the import added a second copy of the conversation',
    );

    // 4. The same file again changes nothing, which is the promise on the row.
    await tester.tap(find.byKey(kNexusArchiveImportRow));
    await settle(tester, frames: 12);
    expect(_lines(), 2);
    expect(
      ChatLog.instance.sessions.length,
      sessionsBefore,
      reason: 'importing twice duplicated the conversation',
    );
  });
}
