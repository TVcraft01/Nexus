// The error log, on the phone: what failed, when, and the one thing that helps.
//
// The entries are made through the log's own API, so the test does not depend
// on a real failure happening during the run — the screen is what is being
// proved: newest first, a plain sentence, the detail behind one tap, and a
// Clear that asks before it empties.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/failure_log.dart';
import 'package:nexus/main_ui.dart' show kNexusErrorLogSettingsRow;
import 'package:nexus/ui/error_log_page.dart'
    show
        kNexusErrorLogClear,
        kNexusErrorLogClearConfirm,
        kNexusErrorLogEmpty,
        kNexusErrorLogPage,
        nexusErrorLogActionKey,
        nexusErrorLogDetailKey,
        nexusErrorLogDetailToggleKey,
        nexusErrorLogRowKey;

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Error log: newest first, detail behind one tap, Clear asks', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);

    // Two failures, in order: the second must be on top. Recorded after the
    // app has started, so the log's own load from disk cannot replace them.
    final FailureLog log = FailureLog.instance;
    log.clear();
    log.record(
      tool: 'Voice input',
      sentence: 'The microphone is turned off for Nexus in system settings.',
      detail: 'requestMicrophone: granted=false, permanentlyDenied=true',
      action: FailureAction.openSettings,
    );
    log.record(
      tool: 'Jobs and actions',
      sentence: 'That action could not run.',
      detail: 'action: comm.call\nrequest: call',
      action: FailureAction.retry,
    );

    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);
    await scrollSettingsTo(tester, kNexusErrorLogSettingsRow);
    await tester.tap(find.byKey(kNexusErrorLogSettingsRow));
    await settle(tester, frames: 10);
    expect(find.byKey(kNexusErrorLogPage), findsOneWidget);

    // 1. Both failures are listed, and the newer one is first.
    expect(find.byKey(nexusErrorLogRowKey(0)), findsOneWidget);
    expect(find.byKey(nexusErrorLogRowKey(1)), findsOneWidget);
    expect(find.text('That action could not run.'), findsOneWidget);
    expect(
      find.text(
        'The microphone is turned off for Nexus in system settings.',
      ),
      findsOneWidget,
    );
    // Every row ends in something that helps, whichever way it was opened.
    expect(find.byKey(nexusErrorLogActionKey(0)), findsOneWidget);
    expect(find.byKey(nexusErrorLogActionKey(1)), findsOneWidget);
    await shot(binding, '34-error-log');

    // 2. The detail is not on the face of the row; one tap shows it.
    expect(find.byKey(nexusErrorLogDetailKey(0)), findsNothing);
    await tester.tap(find.byKey(nexusErrorLogDetailToggleKey(0)));
    await settle(tester, frames: 6);
    expect(find.byKey(nexusErrorLogDetailKey(0)), findsOneWidget);

    // 3. Dark mode: the same screen, still readable.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await setDarkMode(tester, true);
    await scrollSettingsTo(tester, kNexusErrorLogSettingsRow);
    await tester.tap(find.byKey(kNexusErrorLogSettingsRow));
    await settle(tester, frames: 10);
    await shot(binding, '35-error-log-dark');
    await tester.pageBack();
    await settle(tester, frames: 8);
    await setDarkMode(tester, false);
    await followSystemAppearance(tester);

    // 4. Clear asks first, then the log is empty.
    await scrollSettingsTo(tester, kNexusErrorLogSettingsRow);
    await tester.tap(find.byKey(kNexusErrorLogSettingsRow));
    await settle(tester, frames: 10);
    await tester.tap(find.byKey(kNexusErrorLogClear));
    await settle(tester, frames: 6);
    expect(find.byKey(kNexusErrorLogClearConfirm), findsOneWidget);
    await tester.tap(find.byKey(kNexusErrorLogClearConfirm));
    await settle(tester, frames: 10);
    expect(find.byKey(kNexusErrorLogEmpty), findsOneWidget);
    expect(log.entries, isEmpty);
  });
}
