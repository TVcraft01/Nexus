// Fix 5, on the phone: every tab opens, and every card opens and closes.
//
// A tab switch is a page of the stack; a card is either a tab, a pushed page, a
// sheet, or a sentence in a snack bar. Each one is entered and left here, on the
// real phone, with a picture of it.
//
// Two cards are deliberately not tapped, because the thing they open is not the
// app's: "Send a file" asks the phone for its document picker (a system screen a
// test cannot close), and "Send clipboard" pushes what is on the clipboard to a
// real paired device (a test must not do that to the owner's other machine).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/main_ui.dart' show NexusTabBar, VoiceSettingsPage;
import 'package:nexus/ui/actions_page.dart' show ActionsPage, kNexusActionsPage;
import 'package:nexus/ui/components/nexus_ui.dart' show kNexusSheetClose;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

/// Closes the page on top by its own navigator, the way a back gesture does.
Future<void> popPage(WidgetTester tester, Finder page) async {
  Navigator.of(tester.element(page)).pop();
  await settle(tester);
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('every tab opens and closes, and every card opens and closes', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    await shot(binding, '08-home');

    // The three tabs that are not Home. Each one is opened, named, and left.
    for (final (String label, int index) in <(String, int)>[
      ('Devices', 2),
      ('Chat', 4),
      ('Settings', 3),
    ]) {
      await tapTab(tester, label);
      await pumpUntilTrue(
        tester,
        () => selectedTab(tester) == index,
        what: 'the $label tab did not open',
      );
      await settle(tester);
      expect(find.byType(NexusTabBar), findsOneWidget);
      await shot(binding, '09-tab-${label.toLowerCase()}');

      await tapTab(tester, 'Home');
      await pumpUntilTrue(
        tester,
        () => selectedTab(tester) == 0,
        what: 'Home did not come back from $label',
      );
    }

    // The Files card: a page of the stack, not a route.
    await tapCard(tester, kNexusTileFiles);
    await pumpUntilTrue(
      tester,
      () => selectedTab(tester) == 1,
      what: 'the Files card did not open Files',
    );
    await settle(tester);
    await shot(binding, '10-card-files');
    await tapTab(tester, 'Home');

    // The Reminders card: a sheet, closed by its own X.
    await tapCard(tester, kNexusTileReminders);
    await pumpUntil(tester, find.byKey(kNexusSheetClose));
    await settle(tester, frames: 4);
    await shot(binding, '11-card-reminders');
    await tester.tap(find.byKey(kNexusSheetClose));
    await pumpUntilGone(
      tester,
      find.byKey(kNexusSheetClose),
      why: 'the Reminders sheet',
    );

    // The Actions card: a pushed page, closed by its navigator.
    await tapCard(tester, kNexusTileActions);
    await pumpUntil(tester, find.byKey(kNexusActionsPage));
    await settle(tester);
    await shot(binding, '12-card-actions');
    await popPage(tester, find.byKey(kNexusActionsPage));
    await pumpUntilGone(
      tester,
      find.byType(ActionsPage),
      why: 'the Actions page',
    );

    // The Voice card: a pushed page too.
    await tapCard(tester, kNexusTileVoice);
    await pumpUntil(tester, find.byType(VoiceSettingsPage));
    await settle(tester);
    await shot(binding, '13-card-voice');
    await popPage(tester, find.byType(VoiceSettingsPage));
    await pumpUntilGone(
      tester,
      find.byType(VoiceSettingsPage),
      why: 'the Voice page',
    );

    // The Screenshot card: on an iPhone there is nothing to ask, and the card
    // says so in a snack bar instead of opening a dead screen.
    await tapCard(tester, kNexusTileScreen);
    await pumpUntil(
      tester,
      find.text('Screen capture needs an Android phone.'),
      timeout: const Duration(seconds: 10),
      why: 'the screenshot card said nothing',
    );
    await shot(binding, '14-card-screenshot');

    // The Chat card: the conversation's own tab.
    await tapCard(tester, kNexusTileChat);
    await pumpUntilTrue(
      tester,
      () => selectedTab(tester) == 4,
      what: 'the Chat card did not open Chat',
    );
    await settle(tester);
    await shot(binding, '15-card-chat');
    await tapTab(tester, 'Home');
    await pumpUntilTrue(
      tester,
      () => selectedTab(tester) == 0,
      what: 'Home did not come back from the Chat card',
    );
  });
}
