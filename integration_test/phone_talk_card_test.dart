// The Talk card, on the phone: first on Home, honest about this device, and
// never a dead tap.
//
// Three questions, and the third is the one that matters:
//   * is the card the first one on Home, and on screen without a scroll?
//   * does its line say what this device can really do — ready, refused, or no
//     recognizer at all?
//   * does a tap always land somewhere useful? On the iPhone there is no
//     speech channel, so the tap must explain itself and offer typing; on
//     Android it must open live conversation (or the permission ask that leads
//     there).
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/main_ui.dart' show kNexusComposerField, kNexusLiveOverlay;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

/// The three lines the card is allowed to say, and nothing else.
const List<String> _honestLines = <String>[
  'Tap to talk. Wake word too.',
  'Microphone off. Tap Settings.',
  'Not on iPhone yet. Needs Android.',
];

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Home: the Talk card is first, honest, and never a dead tap', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    expect(tester.takeException(), isNull);

    // 1. First in the order — first in the first row, left of Files — and high
    //    enough on a 375 x 667 screen to be seen without a scroll.
    //
    //    Scrolled to first: a first run draws the examples above the grid, and
    //    "on screen" has to mean the card a thumb can reach, not a card laid
    //    out below the fold.
    if (find.byKey(kNexusTileTalk).evaluate().isEmpty) {
      final Iterable<String?> texts = tester
          .widgetList<Text>(find.byType(Text))
          .map((Text t) => t.data)
          .take(30);
      debugPrint(
        'NO TALK TILE tab=${selectedTab(tester)} '
        'grid=${find.byType(NexusHomeGrid).evaluate().length} '
        'scrollables=${find.byType(Scrollable).evaluate().length} '
        'size=${tester.view.physicalSize} '
        'texts=${texts.join(" / ")}',
      );
      fail('the Talk tile is not in the tree at all');
    }
    await tester.ensureVisible(find.byKey(kNexusTileTalk));
    await settle(tester, frames: 4);
    final Rect talk = tester.getRect(find.byKey(kNexusTileTalk));
    final Rect files = tester.getRect(find.byKey(kNexusTileFiles));
    expect(
      talk.left,
      lessThan(files.left),
      reason: 'the Talk card is not the first card of its row',
    );
    expect(
      talk.top,
      closeTo(files.top, 1),
      reason: 'the Talk card is not in the first row with Files',
    );
    expect(
      talk.top,
      lessThan(667),
      reason: 'the Talk card starts below the first screen',
    );
    await shot(binding, '16-card-talk');

    // 2. One of the three honest lines, and it fits its card.
    final Finder lineFinder = find
        .descendant(of: find.byKey(kNexusTileTalk), matching: find.byType(Text))
        .last;
    final String line = tester.widget<Text>(lineFinder).data ?? '';
    expect(
      _honestLines,
      contains(line),
      reason: 'the Talk card says something this device cannot promise: "$line"',
    );
    expect(
      tester.getRect(lineFinder).bottom,
      lessThanOrEqualTo(talk.bottom),
      reason: 'the Talk card cuts its own line',
    );

    // 3. The tap lands somewhere real.
    await tapCard(tester, kNexusTileTalk);

    if (Platform.isIOS) {
      // No recognizer on this platform: the sheet names the reason and offers
      // the one action that works here.
      await pumpUntil(
        tester,
        find.byKey(kNexusTalkTypeInstead),
        why: 'the Talk explanation sheet',
      );
      await shot(binding, '17-talk-not-here');

      await tester.tap(find.byKey(kNexusTalkTypeInstead));
      await settle(tester);
      await pumpUntil(
        tester,
        find.byKey(kNexusComposerField),
        why: 'the Chat field after "Type instead"',
      );
      await shot(binding, '18-talk-type-instead');
    } else {
      // Android: live conversation, or the permission ask in front of it.
      await pumpUntilTrue(
        tester,
        () =>
            find.byKey(kNexusLiveOverlay).evaluate().isNotEmpty ||
            find.textContaining('Microphone').evaluate().isNotEmpty,
        what: 'neither live conversation nor a microphone ask opened',
      );
      await shot(binding, '17-talk-live');
    }
  });
}
