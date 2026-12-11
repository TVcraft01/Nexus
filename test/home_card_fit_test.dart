// A card on Home must show the whole subtitle.
//
// A real iPhone screenshot showed all four visible subtitles cut at the card's
// bottom edge — the second line of "What will ring, and when." was half
// painted — while the same screen looked right in the test environment. The
// cause was the layout, not the words: a card was a fixed 156 pt tall and its
// subtitle sat in a Flexible, so the words were handed whatever height was
// left over. With a font a little wider or taller than the test font, "what is
// left over" was less than two lines, and the last line was painted past the
// card and clipped.
//
// These tests measure the real card in the real grid, on the iPhone 6s surface
// the owner measured from (375 x 667 pt), and ask the only two questions that
// matter: is the subtitle inside the card, and is every line of it whole.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/main_ui.dart';
import 'package:nexus/ui/home_grid.dart';
import 'package:nexus/ui/theme.dart' show NexusSpace;
import 'package:shared_preferences/shared_preferences.dart';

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

/// The card's own padding, in points. The words stop this far from the edge.
const double _pad = NexusSpace.lg;

/// The app on an iPhone 6s surface, [scale] times the normal text size.
Future<void> _pumpHome(WidgetTester tester, {double scale = 1.0}) async {
  tester.view.physicalSize = const Size(750, 1334);
  tester.view.devicePixelRatio = 2;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(const NexusUiApp());
  await tester.pumpAndSettle();
}

/// The subtitle of one card: the last word on it.
Finder _subtitleFinder(Key tile) =>
    find.descendant(of: find.byKey(tile), matching: find.byType(Text)).last;

/// The height this subtitle needs for its lines at the width it is drawn at,
/// with nothing above it limiting the room. This is the number the old layout
/// did not give it: when the box is smaller, the text is cut, not shortened.
double _roomItNeeds(WidgetTester tester, Key tile, Rect card) {
  final Finder finder = _subtitleFinder(tile);
  final Text widget = tester.widget<Text>(finder);
  final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
    finder,
  );
  final TextPainter painter = TextPainter(
    text: paragraph.text,
    textAlign: paragraph.textAlign,
    textDirection: paragraph.textDirection,
    textScaler: paragraph.textScaler,
    maxLines: widget.maxLines,
    locale: paragraph.locale,
    textHeightBehavior: paragraph.textHeightBehavior,
  )..layout(maxWidth: card.width - 2 * _pad);
  final double height = painter.height;
  painter.dispose();
  return height;
}

void main() {
  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    PairedDevices.override = () => PairedDevices(seed: <PairedDevice>[]);
    Onboarding.debugOverride = true;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'has_onboarded': true,
    });
  });

  tearDown(() {
    PairedDevices.override = null;
    Onboarding.debugOverride = null;
  });

  testWidgets(
    '375 x 667: every subtitle ends inside its own card, above the padding',
    (WidgetTester tester) async {
      await _pumpHome(tester);
      expect(tester.takeException(), isNull);

      for (final Key tile in _tiles) {
        expect(find.byKey(tile), findsOneWidget, reason: 'missing card $tile');
        final Rect card = tester.getRect(find.byKey(tile));
        final Rect words = tester.getRect(_subtitleFinder(tile));
        expect(
          words.bottom,
          lessThanOrEqualTo(card.bottom - _pad + 0.5),
          reason:
              '$tile: the subtitle ends at ${words.bottom}, past the card '
              'bottom ${card.bottom} (padding ${card.bottom - _pad})',
        );
        expect(
          words.top,
          greaterThanOrEqualTo(card.top + _pad - 0.5),
          reason: '$tile: the subtitle starts above the card\'s padding',
        );
      }
    },
  );

  testWidgets('375 x 667: no subtitle has its second line cut', (
    WidgetTester tester,
  ) async {
    await _pumpHome(tester);

    for (final Key tile in _tiles) {
      final Rect card = tester.getRect(find.byKey(tile));
      final Finder finder = _subtitleFinder(tile);
      final Rect words = tester.getRect(finder);
      final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
        finder,
      );
      final double needed = _roomItNeeds(tester, tile, card);
      expect(
        words.height,
        greaterThanOrEqualTo(needed - 0.5),
        reason:
            '$tile: the subtitle was given ${words.height} of the $needed it '
            'needs, so its last line is cut',
      );
      // What is painted must sit inside the box the card gave it.
      final List<TextBox> boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: paragraph.text.toPlainText().length),
      );
      if (boxes.isNotEmpty) {
        expect(
          boxes.last.bottom,
          lessThanOrEqualTo(words.height + 0.5),
          reason: '$tile: a line is painted below the room the card gave',
        );
      }
    }
  });

  testWidgets('375 x 667: the cards in a row share the tallest one', (
    WidgetTester tester,
  ) async {
    await _pumpHome(tester);

    final Map<double, List<double>> rowsByTop = <double, List<double>>{};
    for (final Key tile in _tiles) {
      final Rect card = tester.getRect(find.byKey(tile));
      rowsByTop.putIfAbsent(card.top, () => <double>[]).add(card.height);
    }
    for (final MapEntry<double, List<double>> row in rowsByTop.entries) {
      final double tallest = row.value.reduce((double a, double b) => a > b ? a : b);
      for (final double height in row.value) {
        expect(
          height,
          closeTo(tallest, 0.5),
          reason: 'the cards in the row at ${row.key} do not line up',
        );
      }
    }
  });

  testWidgets('at 200 % text the subtitle shortens with an ellipsis, not a cut', (
    WidgetTester tester,
  ) async {
    await _pumpHome(tester, scale: 2);
    expect(tester.takeException(), isNull);

    for (final Key tile in _tiles) {
      // At 200 % text the header and the start-here rows are taller than the
      // screen, so a card is measured where a thumb reaches it: scrolled into
      // view. The question is still the card's own — is its subtitle inside it
      // — and a card that is too far down to be built cannot answer it.
      await tester.scrollUntilVisible(
        find.byKey(tile),
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final Rect card = tester.getRect(find.byKey(tile));
      final Finder finder = _subtitleFinder(tile);
      final Rect words = tester.getRect(finder);
      final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
        finder,
      );
      final double needed = _roomItNeeds(tester, tile, card);
      expect(
        words.bottom,
        lessThanOrEqualTo(card.bottom - _pad + 0.5),
        reason: '$tile: the subtitle is painted past the card at 200 % text',
      );
      expect(
        words.height,
        greaterThanOrEqualTo(needed - 0.5),
        reason:
            '$tile: at 200 % text the subtitle was given ${words.height} of '
            'the $needed it needs, so its last line is cut instead of '
            'shortened',
      );
      // The room is two lines at this size, so words that do not fit end in an
      // ellipsis — which is exactly what the card asked for.
      expect(paragraph.didExceedMaxLines || words.height >= needed - 0.5, isTrue);
    }
  });
}
