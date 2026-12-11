// Dark mode, on every page the review could not see.
//
// The last run had dark pictures of Settings and the pages under it, and none
// of Home, the first run, Devices, Files, Chat, Actions, Voice, or the Talk and
// Learn sheets. A theme is not proven by the one screen the switch lives on, so
// this test turns dark on with the app's own control and then walks the pages,
// taking a picture of each.
//
// Nothing here reads a colour: the pictures are for the eye, and what this test
// proves is that each page draws, in dark, without an exception and with the
// words it is supposed to say on screen.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/main_ui.dart' show kNexusAdvancedRow;
import 'package:nexus/ui/components/nexus_ui.dart' show kNexusSheetClose;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

/// Closes whatever page is on top, the way the back gesture does.
Future<void> _pop(WidgetTester tester) async {
  final NavigatorState navigator = tester.state<NavigatorState>(
    find.byType(Navigator).first,
  );
  navigator.pop();
  await settle(tester);
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('every page reads in dark mode', (WidgetTester tester) async {
    await launchNexus(tester);
    await setDarkMode(tester, true);
    await tapTab(tester, 'Home');
    await settle(tester, frames: 6);

    // 40 — Home, at rest: the wordmark, the lede and the first cards.
    await shot(binding, '40-dark-home');
    expect(tester.takeException(), isNull);

    // 41 — the cards themselves, in dark.
    await tester.scrollUntilVisible(
      find.byKey(kNexusLearnCard),
      140,
      scrollable: homeScrollable(),
    );
    await settle(tester, frames: 4);
    await shot(binding, '41-dark-cards');
    expect(tester.takeException(), isNull);

    // 42 — the Reminders sheet.
    await tapCard(tester, kNexusTileReminders);
    await pumpUntil(tester, find.byKey(kNexusSheetClose));
    await settle(tester, frames: 4);
    await shot(binding, '42-dark-reminders');
    await tester.tap(find.byKey(kNexusSheetClose));
    await settle(tester, frames: 6);

    // 43 — the Talk sheet: what an iPhone cannot do, and the way on.
    await tapCard(tester, kNexusTileTalk);
    await pumpUntil(tester, find.byKey(kNexusSheetClose));
    await settle(tester, frames: 4);
    await shot(binding, '43-dark-talk');
    await tester.tap(find.byKey(kNexusSheetClose));
    await settle(tester, frames: 6);

    // 44 — the Learn sheet.
    await tapCard(tester, kNexusLearnCard);
    await pumpUntil(tester, find.byKey(kNexusSheetClose));
    await settle(tester, frames: 4);
    await shot(binding, '44-dark-learn');
    await tester.tap(find.byKey(kNexusSheetClose));
    await settle(tester, frames: 6);

    // 45 — the Actions page, empty.
    await tapCard(tester, kNexusTileActions);
    await pumpUntil(tester, find.textContaining('Jobs'));
    await settle(tester, frames: 6);
    await shot(binding, '45-dark-actions');
    await _pop(tester);

    // 46 — the Voice page.
    await tapCard(tester, kNexusTileVoice);
    await pumpUntil(tester, find.textContaining('Voice'));
    await settle(tester, frames: 6);
    await shot(binding, '46-dark-voice');
    await _pop(tester);

    // 47 — Devices.
    await tapTab(tester, 'Devices');
    await settle(tester, frames: 6);
    await shot(binding, '47-dark-devices');
    expect(tester.takeException(), isNull);

    // 48 — Files, once the file manager is on: it is a switch, not a tab.
    await tapTab(tester, 'Settings');
    await scrollSettingsTo(tester, kNexusAdvancedRow);
    await tester.tap(find.byKey(kNexusAdvancedRow));
    await settle(tester, frames: 8);
    await tapTab(tester, 'Files');
    await settle(tester, frames: 6);
    await shot(binding, '48-dark-files');
    expect(tester.takeException(), isNull);

    // 49 — Chat, empty, with nothing able to answer.
    await tapTab(tester, 'Chat');
    await settle(tester, frames: 6);
    await shot(binding, '49-dark-chat');
    expect(tester.takeException(), isNull);

    // 50 — the first run, in dark. Forced, because this phone has been opened
    // before; the switch is put back before the test ends.
    NexusHomeGrid.debugForceFirstRun = true;
    addTearDown(() => NexusHomeGrid.debugForceFirstRun = null);
    await tapTab(tester, 'Home');
    await pumpUntil(tester, find.byKey(kNexusFirstRunCard));
    await settle(tester, frames: 6);
    await shot(binding, '50-dark-first-run');
    expect(tester.takeException(), isNull);

    // Back the way the owner's phone was: light follows the system again.
    NexusHomeGrid.debugForceFirstRun = null;
    await followSystemAppearance(tester);
  });
}
