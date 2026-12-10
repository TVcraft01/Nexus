// Fix 1, on the phone: no Home card cuts its subtitle.
//
// The four subtitles on the owner's iPhone were clipped by a third to two
// fifths of their second line, while the same cards passed a widget test. The
// cause was the layout — a fixed 156 pt card with the subtitle in a Flexible,
// handed the height that was left over — and the reason the test did not see it
// is that the test font is narrower and shorter than the iPhone's own.
//
// This test runs in the real app, with the real font, on the real phone, and
// asks the only two questions the bug is about:
//   * is every word of the subtitle painted inside its own card?
//   * was the box the card gave it at least as tall as its lines need?
//
// It also demands that nothing is shortened at the normal text size: an
// ellipsis here would be a card that stopped saying what it does.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/ui/home_grid.dart';
import 'package:nexus/ui/theme.dart' show NexusSpace;

import 'phone_kit.dart';

/// Every card, in the order the grid draws them.
const List<Key> _tiles = <Key>[
  kNexusTileFiles,
  kNexusTileSend,
  kNexusTileReminders,
  kNexusTileActions,
  kNexusTileScreen,
  kNexusTileClipboard,
  kNexusTileVoice,
  kNexusTileChat,
];

/// The card's own padding: the words stop this far from its edge.
const double _pad = NexusSpace.lg;

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Home: every card subtitle is painted inside its card', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    expect(tester.takeException(), isNull);
    await shot(binding, '01-home-cards');

    for (final Key tile in _tiles) {
      await tester.scrollUntilVisible(
        find.byKey(tile),
        120,
        scrollable: homeScrollable(),
      );
      await settle(tester, frames: 3);

      final Rect card = tester.getRect(find.byKey(tile));
      final Finder subtitle = find
          .descendant(of: find.byKey(tile), matching: find.byType(Text))
          .last;
      final Text widget = tester.widget<Text>(subtitle);
      final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
        subtitle,
      );
      final Rect words = tester.getRect(subtitle);

      // 1. The words sit inside the card's padding box.
      expect(
        words.bottom,
        lessThanOrEqualTo(card.bottom - _pad + 0.5),
        reason:
            '$tile: the subtitle ends at ${words.bottom} and the card\'s '
            'padding ends at ${card.bottom - _pad}',
      );
      expect(
        words.top,
        greaterThanOrEqualTo(card.top + _pad - 0.5),
        reason: '$tile: the subtitle starts above the card\'s own padding',
      );

      // 2. Every line of it is painted inside the box the card gave it.
      final List<TextBox> boxes = paragraph.getBoxesForSelection(
        TextSelection(
          baseOffset: 0,
          extentOffset: paragraph.text.toPlainText().length,
        ),
      );
      expect(boxes, isNotEmpty, reason: '$tile: nothing was painted');
      for (final TextBox box in boxes) {
        expect(
          box.bottom,
          lessThanOrEqualTo(words.height + 0.5),
          reason:
              '$tile: a line is painted at ${box.bottom} and the box is only '
              '${words.height} tall',
        );
      }

      // 3. The room given is the room the lines need — the old layout gave the
      //    subtitle less than that, which is what cutting looks like.
      final TextPainter painter = TextPainter(
        text: paragraph.text,
        textAlign: paragraph.textAlign,
        textDirection: paragraph.textDirection,
        textScaler: paragraph.textScaler,
        maxLines: widget.maxLines,
        locale: paragraph.locale,
        textHeightBehavior: paragraph.textHeightBehavior,
      )..layout(maxWidth: card.width - 2 * _pad);
      final double needed = painter.height;
      painter.dispose();
      expect(
        words.height,
        greaterThanOrEqualTo(needed - 0.5),
        reason:
            '$tile: the subtitle was given ${words.height} of the $needed it '
            'needs, so its last line is cut',
      );

      // 4. At the normal text size nothing is shortened either: the card is as
      //    tall as its words, not the other way round.
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '$tile: the subtitle was shortened, not all of it is shown',
      );
    }

    await shot(binding, '02-home-cards-bottom');
  });
}
