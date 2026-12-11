// Fix 2, on the phone: the Reminders card opens, the X closes it, and Home is
// still the tab that is selected afterwards.
//
// The sheet is a real modal on a real screen, so this also proves the card's tap
// target is where a thumb is: the old layout put the card's words over its own
// edge, and this is the card that had to be tapped.
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/ui/components/nexus_ui.dart' show kNexusSheetClose;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Reminders card opens, the X closes it, Home is selected', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    expect(selectedTab(tester), 0, reason: 'the app did not open on Home');

    await tapCard(tester, kNexusTileReminders);
    await pumpUntil(tester, find.byKey(kNexusSheetClose));
    await settle(tester, frames: 6);

    // What the sheet is for: the list, the way out, and the way to start one.
    expect(find.byKey(kNexusSheetClose), findsOneWidget);
    expect(find.byKey(kNexusAddReminder), findsOneWidget);
    await shot(binding, '03-reminders-sheet-open');

    await tester.tap(find.byKey(kNexusSheetClose));
    await pumpUntilGone(
      tester,
      find.byKey(kNexusSheetClose),
      why: 'the Reminders sheet',
    );
    await settle(tester);

    // Closed, not navigated away: the same tab, the same page.
    expect(selectedTab(tester), 0, reason: 'the X left Home');
    expect(find.byKey(kNexusTileReminders), findsOneWidget);
    expect(find.byKey(kNexusSheetClose), findsNothing);
    await shot(binding, '04-reminders-sheet-closed');
  });
}
