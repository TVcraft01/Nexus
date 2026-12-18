// Themes as a preference: Dusk is the default, a stored selection opens before
// the first frame, custom themes round-trip, and a damaged entry is dropped
// without hiding the rest.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/appearance.dart';
import 'package:nexus/core/nexus_themes.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/main_ui.dart' show NexusUiApp, NexusUiColors;
import 'package:shared_preferences/shared_preferences.dart';

const NexusThemeSpec _custom = NexusThemeSpec(
  id: 'custom-sea',
  name: 'Sea Glass',
  background: Color(0xFF10222A),
  surface: Color(0xFF17313C),
  primary: Color(0xFF5FD6C8),
  accent: Color(0xFFFFC857),
  text: Color(0xFFF0FBF8),
);

void main() {
  setUp(() {
    Appearance.debugOverride = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() => Appearance.debugOverride = null);

  group('Dusk is the default', () {
    test('an empty store opens on Dusk with the exact palette', () async {
      final NexusThemeState state = await Appearance.themeState();
      expect(state.activeId, 'dusk');
      expect(state.activeTheme, NexusThemes.dusk);
      expect(state.customThemes, isEmpty);
      expect(NexusThemes.dusk.background, const Color(0xFF16112A));
      expect(NexusThemes.dusk.surface, const Color(0xFF231B3F));
      expect(NexusThemes.dusk.primary, const Color(0xFF9277FF));
      expect(NexusThemes.dusk.accent, const Color(0xFFFF7EB8));
      expect(NexusThemes.dusk.text, const Color(0xFFF4EFFF));
    });

    test('the palette maps primary to actions and accent to the small highlight', () {
      final NexusUiColors palette = NexusUiColors.fromTheme(NexusThemes.dusk);
      expect(palette.background, NexusThemes.dusk.background);
      expect(palette.surface, NexusThemes.dusk.surface);
      expect(palette.accent, NexusThemes.dusk.primary);
      expect(palette.highlight, NexusThemes.dusk.accent);
      expect(palette.textStrong, NexusThemes.dusk.text);
      expect(palette.bubbleMine, isNot(NexusThemes.dusk.accent));
      expect(palette.onAccent, nexusReadableInk(NexusThemes.dusk.primary));
      expect(palette.onHighlight, nexusReadableInk(NexusThemes.dusk.accent));
    });
  });

  group('the store', () {
    test('round trips the active theme and custom themes', () async {
      await Appearance.saveThemeState(
        const NexusThemeState(activeId: 'custom-sea', customThemes: <NexusThemeSpec>[_custom]),
      );
      final NexusThemeState state = await Appearance.themeState();
      expect(state.activeId, 'custom-sea');
      expect(state.activeTheme, _custom);
      expect(state.customThemes, <NexusThemeSpec>[_custom]);
    });

    test('a built-in selection survives a restart', () async {
      await Appearance.saveThemeState(const NexusThemeState(activeId: 'cyan'));
      expect((await Appearance.themeState()).activeTheme, NexusThemes.cyan);
    });

    test('a damaged custom entry is dropped, the others stay', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        Appearance.activeThemeKey: 'custom-good',
        Appearance.customThemesKey:
            '[{"id":"custom-bad","name":"Bad","background":"nope"},'
            '{"id":"custom-good","name":"Good","background":"#10222A",'
            '"surface":"#17313C","primary":"#5FD6C8","accent":"#FFC857",'
            '"text":"#F0FBF8"}]',
      });
      final NexusThemeState state = await Appearance.themeState();
      expect(state.customThemes, hasLength(1));
      expect(state.customThemes.single.id, 'custom-good');
      expect(state.activeTheme.id, 'custom-good');
    });

    test('a missing active id falls back to Dusk', () async {
      await Appearance.saveThemeState(const NexusThemeState(activeId: 'custom-gone'));
      expect((await Appearance.themeState()).activeTheme, NexusThemes.dusk);
    });

    test('a debug override answers before the store is asked', () async {
      Appearance.debugOverride = const NexusThemeState(activeId: 'daylight');
      expect((await Appearance.themeState()).activeTheme, NexusThemes.daylight);
    });
  });

  group('the app it opens', () {
    testWidgets('defaults to Dusk before any tap', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        Onboarding.key: true,
      });
      await tester.pumpWidget(const NexusUiApp());
      await tester.pumpAndSettle();

      final MaterialApp app = tester.widget<MaterialApp>(
        find.byType(MaterialApp),
      );
      expect(app.theme!.colorScheme.primary, NexusThemes.dusk.primary);
      expect(app.theme!.colorScheme.secondary, NexusThemes.dusk.accent);
      expect(app.theme!.scaffoldBackgroundColor, NexusThemes.dusk.background);
    });

    testWidgets('paints the stored theme before any tap', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        Onboarding.key: true,
      });
      await tester.pumpWidget(
        const NexusUiApp(initialTheme: NexusThemes.daylight),
      );
      await tester.pumpAndSettle();

      final MaterialApp app = tester.widget<MaterialApp>(
        find.byType(MaterialApp),
      );
      expect(app.theme!.colorScheme.primary, NexusThemes.daylight.primary);
      expect(
        app.theme!.scaffoldBackgroundColor,
        NexusThemes.daylight.background,
      );
    });
  });
}
