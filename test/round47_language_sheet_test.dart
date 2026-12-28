// Round 47: the language sheets show whole rows only. The last language row is
// fully inside the sheet, never cut in half.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/app_language.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/voice_settings.dart';
import 'package:nexus/l10n/l10n.dart';
import 'package:nexus/main_ui.dart' show SettingsTab;
import 'package:nexus/mesh/mesh_service.dart' show MeshService;
import 'package:nexus/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  testWidgets('every language row is whole inside the app language sheet', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppLanguageSettings.debugReset();
    VoiceSettings.debugReset();
    addTearDown(() {
      AppLanguageSettings.debugReset();
      VoiceSettings.debugReset();
    });
    final Directory dir = Directory.systemTemp.createTempSync('r47-lang-sheet');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'phone', name: 'Phone', platform: 'android'),
      store: store,
    );
    final AppLanguageSettings app = AppLanguageSettings.instance;
    await app.attach();

    tester.view.physicalSize = const Size(1080, 2160);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ListenableBuilder(
        listenable: app,
        builder: (BuildContext context, Widget? _) => MaterialApp(
          theme: buildNexusTheme(brightness: Brightness.light),
          locale: app.locale,
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            AppLocalizationsDelegate(),
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: SettingsTab(
              mesh: mesh,
              darkMode: false,
              onDarkModeChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final Finder appRow = find.byKey(const Key('nexus-app-language'));
    await tester.scrollUntilVisible(
      appRow,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(appRow);
    await tester.pumpAndSettle();
    await tester.tap(appRow);
    await tester.pumpAndSettle();

    final Finder list = find.byKey(const Key('nexus-app-language-list'));
    expect(list, findsOneWidget);
    final Rect listRect = tester.getRect(list);
    // Every language row is fully inside the list viewport: top and bottom.
    for (final VoiceLanguage language in kVoiceLanguages) {
      final Finder row = find.byKey(
        ValueKey<String>('app-language-${language.tag}'),
      );
      expect(row, findsOneWidget, reason: language.tag);
      final Rect rect = tester.getRect(row);
      expect(rect.top, greaterThanOrEqualTo(listRect.top - 0.01),
          reason: '${language.tag} top cut');
      expect(rect.bottom, lessThanOrEqualTo(listRect.bottom + 0.01),
          reason: '${language.tag} bottom cut');
    }
    // The last row (Hindi) and its tag are visible and not half-drawn.
    expect(find.text('हिन्दी'), findsOneWidget);
    expect(find.text('hi-IN'), findsOneWidget);
  });

}
