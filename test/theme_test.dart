// The five-colour theme system: built-ins and custom themes paint every main
// screen, a custom theme can be created, edited, deleted and survives a
// restart, and low-contrast colours warn in the editor.
import 'dart:io' show Directory;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/advanced_mode.dart';
import 'package:nexus/core/ai_status.dart';
import 'package:nexus/core/appearance.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/local_library.dart';
import 'package:nexus/core/model_capabilities.dart';
import 'package:nexus/core/on_device_model.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/main_ui.dart';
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

class _EmptyLibrary implements LocalLibrary {
  @override
  Future<List<LocalFolder>> read() async => const <LocalFolder>[];
}

void main() {
  late Directory modelsRoot;

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
    modelsRoot = Directory.systemTemp.createTempSync('nexus_theme_models');
  });

  tearDownAll(() {
    if (modelsRoot.existsSync()) modelsRoot.deleteSync(recursive: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    Appearance.debugOverride = null;
    Onboarding.debugOverride = true;
    AdvancedMode.instance.resetForTest(enabled: true);
    PairedDevices.override = () => PairedDevices(seed: <PairedDevice>[]);
    LocalLibrary.override = _EmptyLibrary.new;
    ChatLog.override = () => ChatLog(store: MemoryChatLogStore());
    ModelChoice.override = () => ModelChoice(store: MemoryModelChoiceStore());
    AiStatus.debugProbeOverride = () async => const AiStatus(AiSource.none);
    ModelCapabilities.debugReset();
    OnDeviceModel.debugDirectoryOverride = () async => modelsRoot;
  });

  tearDown(() {
    Appearance.debugOverride = null;
    Onboarding.debugOverride = null;
    AdvancedMode.instance.resetForTest();
    PairedDevices.override = null;
    LocalLibrary.override = null;
    ChatLog.override = null;
    ChatLog.debugReset();
    ModelChoice.override = null;
    ModelChoice.debugReset();
    AiStatus.debugProbeOverride = null;
    ModelCapabilities.debugReset();
    OnDeviceModel.debugDirectoryOverride = null;
  });

  Future<void> pumpApp(
    WidgetTester tester,
    NexusThemeSpec spec, {
    List<NexusThemeSpec> custom = const <NexusThemeSpec>[],
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      NexusUiApp(
        key: ValueKey<String>('app-${spec.id}'),
        initialTheme: spec,
        initialCustomThemes: custom,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openSettings(WidgetTester tester) async {
    await tester.tap(
      find
          .descendant(
            of: find.byType(NexusTabBar),
            matching: find.text('Settings'),
          )
          .first,
    );
    await tester.pumpAndSettle();
  }

  Finder tabInBar(String label) => find
      .descendant(of: find.byType(NexusTabBar), matching: find.text(label))
      .first;

  group('themes paint the whole app', () {
    test('every built-in theme passes the contrast check', () {
      for (final NexusThemeSpec theme in NexusThemes.builtIn) {
        expect(
          nexusContrastIssues(theme),
          isEmpty,
          reason: '${theme.name} should be readable',
        );
      }
    });

    test('contrast check flags low-contrast pairs and picks readable ink', () {
      const NexusThemeSpec bad = NexusThemeSpec(
        id: 'bad',
        name: 'Bad',
        background: Color(0xFFFFFFFF),
        surface: Color(0xFFFFFFFF),
        primary: Color(0xFFFF7EB8),
        accent: Color(0xFFFF7EB8),
        text: Color(0xFFFFC0DD),
      );
      final List<NexusContrastIssue> issues = nexusContrastIssues(bad);
      expect(issues, isNotEmpty);
      expect(
        issues.map((NexusContrastIssue issue) => issue.label),
        contains('Text on background'),
      );
      expect(nexusReadableInk(const Color(0xFFFF7EB8)), const Color(0xFF141414));
      expect(nexusReadableInk(const Color(0xFF773DDC)), const Color(0xFFFFFFFF));
      expect(nexusParseHex('#9277FF'), const Color(0xFF9277FF));
      expect(nexusParseHex('9277ff'), const Color(0xFF9277FF));
      expect(nexusParseHex('#abc'), const Color(0xFFAABBCC));
      expect(nexusParseHex('nope'), isNull);
    });

    final List<NexusThemeSpec> themes = <NexusThemeSpec>[
      ...NexusThemes.builtIn,
      _custom,
    ];
    for (final NexusThemeSpec spec in themes) {
      testWidgets('${spec.name} paints every main screen', (tester) async {
        await pumpApp(
          tester,
          spec,
          custom: spec.builtIn ? const <NexusThemeSpec>[] : <NexusThemeSpec>[spec],
        );

        final ThemeData theme = Theme.of(
          tester.element(find.byType(HomeTab)),
        );
        expect(theme.brightness, spec.brightness);
        expect(theme.scaffoldBackgroundColor, spec.background);
        expect(theme.colorScheme.primary, spec.primary);
        expect(theme.colorScheme.secondary, spec.accent);
        expect(theme.colorScheme.surface, spec.surface);
        expect(theme.textTheme.bodyMedium?.color, spec.text);
        expect(theme.dialogTheme.backgroundColor, spec.surface);
        expect(theme.cardTheme.color, spec.surface);
        expect(theme.popupMenuTheme.color, spec.surface);
        expect(theme.bottomSheetTheme.backgroundColor, spec.surface);
        expect(
          theme.inputDecorationTheme.focusedBorder?.borderSide.color,
          spec.primary,
        );
        expect(
          theme.filledButtonTheme.style?.backgroundColor?.resolve(
            <WidgetState>{},
          ),
          spec.primary,
        );
        expect(
          theme.filledButtonTheme.style?.foregroundColor?.resolve(
            <WidgetState>{},
          ),
          nexusReadableInk(spec.primary),
        );

        final NexusUiColors palette = NexusUiColors.fromTheme(spec);
        for (final Type tabType in <Type>[
          HomeTab,
          FilesTab,
          DevicesTab,
          SettingsTab,
        ]) {
          final BuildContext context = tester.element(
            find.byType(tabType, skipOffstage: false),
          );
          final NexusUiColors painted = Theme.of(
            context,
          ).extension<NexusUiColors>()!;
          expect(painted.background, spec.background);
          expect(painted.surface, spec.surface);
          expect(painted.accent, spec.primary);
          expect(painted.highlight, spec.accent);
          expect(painted.textStrong, spec.text);
        }

        final Finder scaffold = find.byType(Scaffold);
        expect(
          tester.widget<Scaffold>(scaffold.first).backgroundColor,
          spec.background,
        );
        final Iterable<DecoratedBox> barBoxes = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: find.byType(NexusTabBar),
                matching: find.byType(DecoratedBox),
              ),
            );
        expect(
          barBoxes.any(
            (DecoratedBox box) =>
                box.decoration is BoxDecoration &&
                (box.decoration as BoxDecoration).color == spec.surface,
          ),
          isTrue,
          reason: 'the top/tab bar is painted with the theme surface',
        );

        for (final (String label, int index) in <(String, int)>[
          ('Home', 0),
          ('Files', 1),
          ('Devices', 2),
          ('Settings', 3),
        ]) {
          await tester.tap(tabInBar(label));
          await tester.pumpAndSettle();
          expect(
            tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
            index,
          );
          expect(
            tester.widget<Scaffold>(scaffold.first).backgroundColor,
            spec.background,
            reason: '$label keeps the theme background',
          );
          final NexusUiColors page = Theme.of(
            tester.element(find.byType(Scaffold).first),
          ).extension<NexusUiColors>()!;
          expect(page.background, spec.background);
        }

        // Chat bubbles, cards, inputs, buttons and menus use the palette.
        await tester.pumpWidget(
          MaterialApp(
            theme: NexusTheme.fromTheme(spec),
            home: Scaffold(
              body: Column(
                children: <Widget>[
                  const NexusChatBubble(text: 'Hello', mine: true),
                  const Card(child: Text('Card body')),
                  const TextField(
                    decoration: InputDecoration(hintText: 'Message'),
                  ),
                  FilledButton(onPressed: () {}, child: const Text('Action')),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final Finder mineBubble = find.byWidgetPredicate(
          (Widget widget) =>
              widget is Container &&
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).color == palette.bubbleMine,
        );
        expect(mineBubble, findsWidgets);
        expect(
          tester.widget<Text>(find.text('Hello')).style?.color,
          spec.text,
        );
        final Card card = tester.widget<Card>(find.byType(Card));
        expect(card.color ?? Theme.of(tester.element(find.byType(Card))).cardTheme.color, spec.surface);
        final TextField field = tester.widget<TextField>(
          find.byType(TextField),
        );
        expect(field.controller?.text ?? '', isEmpty);
        expect(
          Theme.of(tester.element(find.byType(TextField))).colorScheme.primary,
          spec.primary,
        );
        final Text hint = tester.widget<Text>(
          find.descendant(
            of: find.byType(TextField),
            matching: find.text('Message'),
          ),
        );
        expect(hint.style?.color, palette.textMuted);
        final Material filled = tester.widget<Material>(
          find
              .descendant(
                of: find.byType(FilledButton),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(filled.color, spec.primary);
      });
    }
  });

  testWidgets('a custom theme can be created, edited, deleted and survives restart', (
    tester,
  ) async {
    await pumpApp(tester, NexusThemes.dusk);
    await openSettings(tester);

    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemePicker), findsOneWidget);
    expect(find.text('Cyan'), findsOneWidget);
    expect(find.text('Daylight'), findsOneWidget);

    await tester.tap(find.byKey(kNexusCreateTheme));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemeEditorPreview), findsOneWidget);
    await tester.enterText(find.byKey(kNexusThemeNameField), 'Sea Glass');
    await tester.enterText(
      find.byKey(kNexusThemeHexBackground),
      '#10222A',
    );
    await tester.enterText(find.byKey(kNexusThemeHexSurface), '#17313C');
    await tester.enterText(find.byKey(kNexusThemeHexPrimary), '#5FD6C8');
    await tester.enterText(find.byKey(kNexusThemeHexAccent), '#FFC857');
    await tester.enterText(find.byKey(kNexusThemeHexText), '#F0FBF8');
    await tester.pumpAndSettle();

    final BoxDecoration primaryPreview =
        tester
                .widget<Container>(
                  find.byKey(kNexusThemePreviewPrimaryButton),
                )
                .decoration!
            as BoxDecoration;
    expect(primaryPreview.color, const Color(0xFF5FD6C8));
    final BoxDecoration badgePreview =
        tester
                .widget<Container>(
                  find.byKey(kNexusThemePreviewAccentBadge),
                )
                .decoration!
            as BoxDecoration;
    expect(badgePreview.color, const Color(0xFFFFC857));
    final BoxDecoration previewBackground =
        tester
                .widget<Container>(
                  find
                      .descendant(
                        of: find.byKey(kNexusThemeEditorPreview),
                        matching: find.byType(Container),
                      )
                      .first,
                )
                .decoration!
            as BoxDecoration;
    expect(previewBackground.color, const Color(0xFF10222A));
    final BoxDecoration previewCard =
        tester
                .widget<Container>(find.byKey(kNexusThemePreviewCard))
                .decoration!
            as BoxDecoration;
    expect(previewCard.color, const Color(0xFF17313C));
    expect(find.byKey(kNexusThemeContrastOk), findsOneWidget);
    expect(find.byKey(kNexusThemeWarning), findsNothing);

    await tester.tap(find.byKey(kNexusThemeSave));
    await tester.pumpAndSettle();
    final NexusThemeState saved = await Appearance.themeState();
    expect(saved.customThemes, hasLength(1));
    final String customId = saved.customThemes.single.id;
    expect(saved.customThemes.single.name, 'Sea Glass');

    await tester.tap(find.byKey(nexusThemeOptionKey(customId)));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemePicker), findsNothing);
    expect(
      Theme.of(
        tester.element(find.byType(Scaffold).first),
      ).extension<NexusUiColors>()!.background,
      const Color(0xFF10222A),
    );
    expect((await Appearance.themeState()).activeTheme.id, customId);

    // Edit: rename and change the primary colour while it is active.
    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(nexusThemeEditKey(customId)));
    await tester.pumpAndSettle();
    expect(find.text('Edit theme'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byKey(kNexusThemeNameField)).controller!.text,
      'Sea Glass',
    );
    await tester.enterText(find.byKey(kNexusThemeNameField), 'Deep Sea');
    await tester.enterText(find.byKey(kNexusThemeHexPrimary), '#33AAFF');
    await tester.pumpAndSettle();
    final BoxDecoration editedPrimary =
        tester
                .widget<Container>(
                  find.byKey(kNexusThemePreviewPrimaryButton),
                )
                .decoration!
            as BoxDecoration;
    expect(editedPrimary.color, const Color(0xFF33AAFF));
    await tester.tap(find.byKey(kNexusThemeSave));
    await tester.pumpAndSettle();
    expect(find.text('Deep Sea'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(
      Theme.of(
        tester.element(find.byType(Scaffold).first),
      ).colorScheme.primary,
      const Color(0xFF33AAFF),
    );

    // Restart: the saved active theme and custom list are read back.
    final NexusThemeState restart = await Appearance.themeState();
    await tester.pumpWidget(
      NexusUiApp(
        key: const ValueKey<String>('restart'),
        initialTheme: restart.activeTheme,
        initialCustomThemes: restart.customThemes,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      Theme.of(
        tester.element(find.byType(Scaffold).first),
      ).extension<NexusUiColors>()!.background,
      const Color(0xFF10222A),
    );
    expect(
      Theme.of(
        tester.element(find.byType(Scaffold).first),
      ).colorScheme.primary,
      const Color(0xFF33AAFF),
    );

    // Delete: the custom theme disappears and the app returns to Dusk.
    await openSettings(tester);
    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(nexusThemeDeleteKey(customId)));
    await tester.pumpAndSettle();
    expect(find.text('Delete Deep Sea?'), findsOneWidget);
    await tester.tap(find.byKey(kNexusThemeDeleteConfirm));
    await tester.pumpAndSettle();
    expect(find.text('Deep Sea'), findsNothing);
    expect(find.byKey(kNexusThemeDeleteConfirm), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(
      Theme.of(
        tester.element(find.byType(Scaffold).first),
      ).extension<NexusUiColors>()!.background,
      NexusThemes.dusk.background,
    );
    final NexusThemeState afterDelete = await Appearance.themeState();
    expect(afterDelete.customThemes, isEmpty);
    expect(afterDelete.activeTheme, NexusThemes.dusk);
  });

  testWidgets('low-contrast inputs show a warning that clears when fixed', (
    tester,
  ) async {
    await pumpApp(tester, NexusThemes.dusk);
    await openSettings(tester);
    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusCreateTheme));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(kNexusThemeNameField), 'Pink on white');
    await tester.enterText(find.byKey(kNexusThemeHexBackground), '#FFFFFF');
    await tester.enterText(find.byKey(kNexusThemeHexSurface), '#FFFFFF');
    await tester.enterText(find.byKey(kNexusThemeHexPrimary), '#773DDC');
    await tester.enterText(find.byKey(kNexusThemeHexAccent), '#B82E7A');
    await tester.enterText(find.byKey(kNexusThemeHexText), '#FFC0DD');
    await tester.pumpAndSettle();

    expect(find.byKey(kNexusThemeWarning), findsOneWidget);
    expect(find.text('Low contrast'), findsOneWidget);
    expect(find.textContaining('Text on background'), findsOneWidget);
    expect(find.byKey(kNexusThemeContrastOk), findsNothing);

    await tester.enterText(find.byKey(kNexusThemeHexText), '#1A1A1A');
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemeWarning), findsNothing);
    expect(find.byKey(kNexusThemeContrastOk), findsOneWidget);
    expect(find.text('Contrast looks good.'), findsOneWidget);
  });

  testWidgets('invalid hex or a missing name is refused with a message', (
    tester,
  ) async {
    await pumpApp(tester, NexusThemes.dusk);
    await openSettings(tester);
    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusCreateTheme));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(kNexusThemeSave));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemeError), findsOneWidget);
    expect(find.text('Enter a theme name.'), findsOneWidget);

    await tester.enterText(find.byKey(kNexusThemeNameField), 'Broken');
    await tester.enterText(find.byKey(kNexusThemeHexPrimary), 'nothex');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusThemeSave));
    await tester.pumpAndSettle();
    expect(find.textContaining('valid 6-digit hex colour'), findsOneWidget);
    expect(find.byKey(kNexusThemeEditorPreview), findsOneWidget);
  });
}
