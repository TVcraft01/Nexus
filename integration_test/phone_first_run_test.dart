// The first run, on the phone: three examples that really do something, then
// the optional download, then Skip.
//
// The card is drawn on the first run of a fresh install. A phone that has been
// opened before never sees it, so the test turns it on through the seam the app
// never sets, and then asks the only questions that matter:
//   * are the three examples above the download, and the download above Skip?
//   * does each one open a real screen with the work already started?
//   * does Skip take the card away?
//
// Each screen is given time to finish arriving before it is photographed or
// left (`settle`), and each one is left by its own control — the sheet's Close
// button, the page's navigator — never by a pop fired into a running
// animation.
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

    // Every error the framework is told about, kept as text: a run that fails
    // on "multiple exceptions" says how many and never which, and the answer
    // is what the next person needs. The framework still fails the test.
    final List<String> reports = <String>[];
    final void Function(FlutterErrorDetails)? previousOnError =
        FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails details) {
      reports.add(details.exceptionAsString());
      // Printed as it happens, not in a tear-down: a tear-down runs after the
      // failure is reported, and its output is the first thing a harness cuts.
      debugPrint('FIRST-RUN ERROR: ${details.exceptionAsString()}');
      previousOnError?.call(details);
    };
    addTearDown(() {
      FlutterError.onError = previousOnError;
      if (reports.isEmpty) return;
      debugPrint('FIRST-RUN reported errors (${reports.length}):');
      for (final String report in reports) {
        debugPrint('  - $report');
      }
    });

    await launchNexus(tester);
    expect(tester.takeException(), isNull);

    await pumpUntil(
      tester,
      find.byKey(kNexusFirstRunCard),
      why: 'the first-run card',
    );
    await settle(tester, frames: 10);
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
    await settle(tester, frames: 10);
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
    await pumpUntil(
      tester,
      find.byType(ActionsPage),
      why: 'the Actions page from the first-run card',
    );
    await settle(tester, frames: 10);
    await shot(binding, '24-first-run-actions');
    // Left by the page's own back button, which the AppBar draws for a pushed
    // route: the control a thumb has, not a pop fired from the test.
    await tester.pageBack();
    await pumpUntilGone(
      tester,
      find.byType(ActionsPage),
      why: 'the Actions page after closing it',
    );
    await settle(tester, frames: 10);

    // 4. Pairing: the real sheet, which is the point of the app. Its own title
    //    is what is looked for — a QR button is a platform question, and this
    //    test is about the row reaching the sheet at all.
    await tester.ensureVisible(find.byKey(kNexusFirstRunPair));
    await tester.tap(find.byKey(kNexusFirstRunPair));
    await pumpUntil(
      tester,
      find.text('Add device'),
      why: 'the pairing sheet from the first-run card',
    );
    await settle(tester, frames: 12);
    await shot(binding, '25-first-run-pair');
    // Left by the sheet's own Close button, which is the control a thumb has.
    // The overlay is drawn last, so the last Close on screen is the sheet's.
    await tester.tap(find.byTooltip('Close').last);
    await settle(tester, frames: 10);
    await pumpUntilGone(
      tester,
      find.text('Add device'),
      why: 'the pairing sheet after Close',
    );
    await settle(tester, frames: 10);

    // 5. Skip takes the card away.
    await tester.ensureVisible(find.byKey(kNexusFirstRunSkip));
    await tester.tap(find.byKey(kNexusFirstRunSkip));
    await settle(tester, frames: 10);
    await pumpUntilGone(
      tester,
      find.byKey(kNexusFirstRunCard),
      why: 'the first-run card after Skip',
    );
    await shot(binding, '26-first-run-skipped');

    // Nothing went wrong on the way: a leftover exception is a failure, not a
    // line in a log — and the reason carries the text of every one of them.
    expect(
      tester.takeException(),
      isNull,
      reason: 'errors reported during the run: $reports',
    );
  });
}
