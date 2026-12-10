// The Learn card, on the phone: it says what it knows, and its sheet is never
// an empty box.
//
// The dream pass reads this device's own log — no model, no network — and keeps
// the phrases the interpreter still does not understand. The card has three
// honest states (reading, nothing yet, N things), and the sheet behind it must
// always offer something real: a phrase to try again in Chat, or a button that
// runs a first pass.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Home: the Learn card is honest, and its sheet is never empty', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    expect(tester.takeException(), isNull);

    await tester.scrollUntilVisible(
      find.byKey(kNexusLearnCard),
      120,
      scrollable: homeScrollable(),
    );
    await settle(tester, frames: 3);
    await shot(binding, '19-card-learn');

    // 1. One of the three states, and the line fits its card.
    final Finder lineFinder = find
        .descendant(
          of: find.byKey(kNexusLearnCard),
          matching: find.byType(Text),
        )
        .last;
    final String line = tester.widget<Text>(lineFinder).data ?? '';
    expect(line, isNotEmpty, reason: 'the Learn card has no line at all');
    expect(
      line.startsWith('Reading what I could not do') ||
          line.startsWith('Nothing to teach yet') ||
          line.endsWith('Tap to see them.'),
      isTrue,
      reason: 'the Learn card claims something it cannot know: "$line"',
    );
    final Rect card = tester.getRect(find.byKey(kNexusLearnCard));
    expect(
      tester.getRect(lineFinder).bottom,
      lessThanOrEqualTo(card.bottom),
      reason: 'the Learn card cuts its own line',
    );

    // 2. The sheet always offers a way forward.
    await tester.tap(find.byKey(kNexusLearnCard));
    await settle(tester);
    await pumpUntilTrue(
      tester,
      () =>
          find.byKey(kNexusLearnStartPass).evaluate().isNotEmpty ||
          find.byKey(kNexusLearnTryInChat).evaluate().isNotEmpty,
      what:
          'the Learn sheet opened with neither a phrase nor a way to start a '
          'pass',
    );
    await shot(binding, '20-learn-sheet');

    // 3. Whichever it offered, it does something.
    if (find.byKey(kNexusLearnTryInChat).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(kNexusLearnTryInChat).first);
      await settle(tester);
      await pumpUntilGone(
        tester,
        find.byKey(kNexusLearnTryInChat),
        why: 'the Learn sheet after "Try in Chat"',
      );
      expect(
        selectedTab(tester),
        4,
        reason: 'the phrase did not open the Chat tab',
      );
    } else {
      await tester.tap(find.byKey(kNexusLearnStartPass));
      await settle(tester);
      await pumpUntilGone(
        tester,
        find.byKey(kNexusLearnStartPass),
        why: 'the Learn sheet after "Start a pass"',
      );
    }
    await shot(binding, '21-learn-next');
  });
}
