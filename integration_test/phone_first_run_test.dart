// The first run, on the phone: three examples that really do something, then
// the optional download, then Skip.
//
// The card is drawn on the first run of a fresh install. A phone that has been
// opened before never sees it, so the test turns it on through the seam the app
// never sets, and then asks the only questions that matter:
//   * are the three examples above the download, and the download above Skip?
//   * does each one open a real screen with the work already started?
//   * does Skip take the card away?
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/ui/actions_page.dart' show ActionsPage;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('First run: three examples that work, then the download, then Skip', (
    WidgetTester tester,
  ) async {
    NexusHomeGrid.debugForceFirstRun = true;
    addTearDown(() => NexusHomeGrid.debugForceFirstRun = null);

    await launchNexus(tester);
    expect(tester.takeException(), isNull);

    await pumpUntil(
      tester,
      find.byKey(kNexusFirstRunCard),
      why: 'the first-run card',
    );
    await shot(binding, '22-first-run');

    // 1. The order: three examples, then the download, then Skip.
    final Rect reminder = tester.getRect(find.byKey(kNexusFirstRunReminder));
    final Rect actions = tester.getRect(find.byKey(kNexusFirstRunActions));
    final Rect pair = tester.getRect(find.byKey(kNexusFirstRunPair));
    final Rect model = tester.getRect(find.byKey(kNexusFirstRunModel));
    final Rect skip = tester.getRect(find.byKey(kNexusFirstRunSkip));
    expect(reminder.top, lessThan(actions.top));
    expect(actions.top, lessThan(pair.top));
    expect(
      pair.top,
      lessThan(model.top),
      reason: 'the download is not after the three examples',
    );
    expect(
      model.top,
      lessThan(skip.top),
      reason: 'Skip is not the last thing on the card',
    );

    // 2. A reminder: the real Chat field, with the sentence started.
    await tester.ensureVisible(find.byKey(kNexusFirstRunReminder));
    await tester.tap(find.byKey(kNexusFirstRunReminder));
    await settle(tester);
    expect(
      selectedTab(tester),
      4,
      reason: 'the reminder example did not open Chat',
    );
    expect(
      find.text('Remind me to '),
      findsWidgets,
      reason: 'the Chat field was not started with the reminder sentence',
    );
    await shot(binding, '23-first-run-reminder');

    // 3. A job this device can do: the real Actions page.
    await tapTab(tester, 'Home');
    await tester.ensureVisible(find.byKey(kNexusFirstRunActions));
    await tester.tap(find.byKey(kNexusFirstRunActions));
    await settle(tester);
    await pumpUntil(
      tester,
      find.byType(ActionsPage),
      why: 'the Actions page from the first-run card',
    );
    await shot(binding, '24-first-run-actions');
    // Popped by the page's own navigator rather than by a back-button finder:
    // the page's header is its own, and a test that needs a particular back
    // affordance would be testing the header, not the way back.
    Navigator.of(tester.element(find.byType(ActionsPage))).pop();
    await settle(tester);
    await pumpUntilGone(
      tester,
      find.byType(ActionsPage),
      why: 'the Actions page after closing it',
    );

    // 4. Pairing: the real sheet, which is the point of the app.
    await tester.ensureVisible(find.byKey(kNexusFirstRunPair));
    await tester.tap(find.byKey(kNexusFirstRunPair));
    await settle(tester);
    // The sheet's own title, which is there whatever the device can scan or
    // see: a QR button is a platform question, and this test is about the row
    // reaching the sheet at all.
    await pumpUntil(
      tester,
      find.text('Add device'),
      why: 'the pairing sheet from the first-run card',
    );
    await shot(binding, '25-first-run-pair');
    Navigator.of(tester.element(find.text('Add device').first)).pop();
    await settle(tester);

    // 5. Skip takes the card away.
    await tester.ensureVisible(find.byKey(kNexusFirstRunSkip));
    await tester.tap(find.byKey(kNexusFirstRunSkip));
    await settle(tester);
    await pumpUntilGone(
      tester,
      find.byKey(kNexusFirstRunCard),
      why: 'the first-run card after Skip',
    );
    await shot(binding, '26-first-run-skipped');
  });
}
