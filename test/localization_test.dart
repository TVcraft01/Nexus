// App language on the phone: ARB tables with 9 translations and an English
// fallback, separate from the voice language, persisted across restart, RTL in
// Arabic, and German fitting on a small phone.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/app_language.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/voice_settings.dart';
import 'package:nexus/l10n/app_localizations_data.dart';
import 'package:nexus/l10n/l10n.dart';
import 'package:nexus/main_ui.dart' show NexusUiApp, SettingsTab;
import 'package:nexus/mesh/mesh_service.dart' show MeshService;
import 'package:nexus/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const List<String> _codes = <String>[
  'en',
  'fr',
  'es',
  'de',
  'it',
  'pt',
  'hi',
  'ar',
  'zh',
  'ja',
];

Map<String, String> _arb(String code) {
  final Map<String, dynamic> raw =
      jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
          as Map<String, dynamic>;
  return <String, String>{
    for (final MapEntry<String, dynamic> entry in raw.entries)
      if (!entry.key.startsWith('@')) entry.key: entry.value as String,
  };
}

/// Reads one Rust string table (`const FR: &[&str] = &[...]`) from the PC i18n.
List<String> _rustList(String source, String pattern) {
  final RegExpMatch? match = RegExp(pattern, dotAll: true).firstMatch(source);
  expect(match, isNotNull);
  return RegExp(r'"((?:[^"\\]|\\.)*)"')
      .allMatches(match!.group(1)!)
      .map((RegExpMatch m) => jsonDecode('"${m.group(1)}"') as String)
      .toList();
}

Widget _localized({
  required Locale locale,
  required Widget home,
  AppLanguageSettings? language,
}) {
  if (language != null) {
    return ListenableBuilder(
      listenable: language,
      builder: (BuildContext context, Widget? _) => MaterialApp(
        theme: buildNexusTheme(brightness: Brightness.light),
        locale: language.locale,
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
          AppLocalizationsDelegate(),
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: appSupportedLocales,
        home: home,
      ),
    );
  }
  return MaterialApp(
    theme: buildNexusTheme(brightness: Brightness.light),
    locale: locale,
    localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
      AppLocalizationsDelegate(),
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: appSupportedLocales,
    home: home,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  group('ARB localization files', () {
    test('all 10 tables exist with the same keys and no empty text', () {
      final Map<String, String> english = _arb('en');
      expect(english.length, greaterThanOrEqualTo(106));
      for (final String code in _codes) {
        final Map<String, String> table = _arb(code);
        expect(table.keys.toSet(), english.keys.toSet(), reason: code);
        for (final MapEntry<String, String> entry in table.entries) {
          expect(entry.value.trim(), isNotEmpty, reason: '$code ${entry.key}');
        }
      }
      // English is the template: each key maps to itself.
      for (final MapEntry<String, String> entry in english.entries) {
        expect(entry.value, entry.key);
      }
    });

    test('PC wording is copied for all 106 PC UI strings', () {
      final String rust =
          File('nexus_rust_ui/src/i18n.rs').readAsStringSync();
      final List<String> keys = _rustList(
        rust,
        r'pub const KEYS: &\[&str\] = &\[(.*?)\n\];',
      );
      expect(keys.length, 106);
      final Map<String, String> pcCodes = <String, String>{
        'FR': 'fr',
        'ES': 'es',
        'DE': 'de',
        'IT': 'it',
        'PT': 'pt',
        'HI': 'hi',
        'AR': 'ar',
        'ZH': 'zh',
        'JA': 'ja',
      };
      for (final MapEntry<String, String> lang in pcCodes.entries) {
        final List<String> values = _rustList(
          rust,
          'const ${lang.key}: &\\[&str\\] = &\\[(.*?)\\n\\];',
        );
        expect(values.length, keys.length, reason: lang.key);
        final Map<String, String> arb = _arb(lang.value);
        for (int i = 0; i < keys.length; i++) {
          expect(
            arb[keys[i]],
            values[i],
            reason: '${lang.value}: ${keys[i]}',
          );
        }
      }
    });

    test('missing key and unknown language fall back to English', () {
      const String missing = 'A string that is not in the table';
      for (final String code in _codes) {
        expect(AppLocalizations(Locale(code)).tr(missing), missing);
      }
      expect(AppLocalizations(const Locale('xx')).tr('Settings'), 'Settings');
      expect(AppLocalizations(const Locale('xx')).tr(missing), missing);
    });
  });

  group('every language renders with no crash', () {
    const Map<String, String> expectedSettings = <String, String>{
      'en': 'Settings',
      'fr': 'Paramètres',
      'es': 'Ajustes',
      'de': 'Einstellungen',
      'it': 'Impostazioni',
      'pt': 'Configurações',
      'hi': 'सेटिंग्स',
      'ar': 'الإعدادات',
      'zh': '设置',
      'ja': '設定',
    };

    testWidgets('switches through all 9 languages and English', (
      WidgetTester tester,
    ) async {
      final Map<String, Map<String, String>> all =
          appLocalizationTables;
      expect(all.length, 10);
      for (final String code in _codes) {
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(code),
            localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
              AppLocalizationsDelegate(),
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
            supportedLocales: appSupportedLocales,
            home: Builder(
              builder: (BuildContext context) {
                expect(context.l10n.tr('Settings'), expectedSettings[code]);
                expect(context.l10n.tr('Nonexistent key'), 'Nonexistent key');
                return Scaffold(
                  body: Column(
                    children: <Widget>[
                      Text(context.tr('Settings')),
                      Text(context.tr('Privacy')),
                      Text(context.tr('Voice')),
                      Text(context.tr('Home')),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: code);
        expect(find.text(expectedSettings[code]!), findsOneWidget);
        for (final String key in all[code]!.keys) {
          expect(
            AppLocalizations(Locale(code)).tr(key).trim(),
            isNotEmpty,
            reason: '$code $key',
          );
        }
      }
    });

    testWidgets('Arabic is right-to-left', (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ar', 'SA'),
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            AppLocalizationsDelegate(),
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (BuildContext context) => Scaffold(
              body: Text(
                '${context.tr('Settings')}|'
                '${Directionality.of(context).name}',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('الإعدادات|rtl'), findsOneWidget);
    });
  });

  group('app language setting', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      AppLanguageSettings.debugReset();
      VoiceSettings.debugReset();
    });

    tearDown(() {
      AppLanguageSettings.debugReset();
      VoiceSettings.debugReset();
    });

    test('defaults to English and normalizes tags', () {
      expect(AppLanguageSettings().language, 'en-US');
      expect(normalizeAppLanguageTag('fr'), 'fr-FR');
      expect(normalizeAppLanguageTag('de-DE'), 'de-DE');
      expect(normalizeAppLanguageTag('not-a-language'), 'en-US');
      expect(normalizeAppLanguageTag(''), 'en-US');
    });

    test('is separate from voice language and survives a restart', () async {
      final VoiceSettings voice = VoiceSettings();
      await voice.setLanguage('fr-FR');
      final AppLanguageSettings app = AppLanguageSettings();
      await app.attach();
      expect(app.language, 'en-US', reason: 'voice must not move app text');

      await app.setLanguage('de-DE');
      expect(app.language, 'de-DE');
      expect(voice.language, 'fr-FR');
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppLanguageSettings.key), 'de-DE');

      // A fresh instance reads the saved language, like a restart.
      AppLanguageSettings.debugReset();
      final AppLanguageSettings next = AppLanguageSettings();
      await next.attach();
      expect(next.language, 'de-DE');
      expect(next.locale, const Locale('de', 'DE'));

      // Changing voice later leaves the app language alone.
      await voice.setLanguage('ja-JP');
      expect(voice.language, 'ja-JP');
      expect(next.language, 'de-DE');
      expect(prefs.getString(VoiceSettings.key), 'ja-JP');
      expect(prefs.getString(AppLanguageSettings.key), 'de-DE');
    });

    testWidgets('Settings has a separate App language row and picker', (
      WidgetTester tester,
    ) async {
      DeviceCapabilities.override = () => const DeviceCapabilities(
        platformOverride: TargetPlatform.android,
        ramBytes: 8 * 1024 * 1024 * 1024,
      );
      addTearDown(() => DeviceCapabilities.override = null);
      final Directory dir = Directory.systemTemp.createTempSync('l10n-settings');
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

      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _localized(
          locale: const Locale('en'),
          language: app,
          home: Scaffold(
            body: SettingsTab(
              mesh: mesh,
              darkMode: false,
              onDarkModeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final Finder voiceRow = find.byKey(const Key('nexus-voice-language'));
      await tester.scrollUntilVisible(
        voiceRow,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(voiceRow, findsOneWidget);
      expect(find.text('Language'), findsOneWidget);
      expect(find.byKey(const Key('nexus-app-language')), findsNothing);

      final Finder appRow = find.byKey(const Key('nexus-app-language'));
      await tester.scrollUntilVisible(
        appRow,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(appRow, findsOneWidget);
      expect(find.text('App language'), findsOneWidget);
      await tester.ensureVisible(appRow);
      await tester.pumpAndSettle();

      await tester.tap(appRow);
      await tester.pumpAndSettle();
      final Finder german = find.byKey(
        const ValueKey<String>('app-language-de-DE'),
      );
      await tester.scrollUntilVisible(
        german,
        150,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.ensureVisible(german);
      await tester.pumpAndSettle();
      await tester.tap(german);
      await tester.pumpAndSettle();

      expect(app.language, 'de-DE');
      expect(find.text('Einstellungen'), findsWidgets);
      expect(find.text('App-Sprache'), findsWidgets);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('nexus.app.language'), 'de-DE');
      expect(prefs.getString('nexus.voice.language'), isNull);
      expect(VoiceSettings().language, 'en-US');
    });

    testWidgets('chosen language survives restart in the app root', (
      WidgetTester tester,
    ) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'nexus.profile.onboarded': true,
        'nexus.app.language': 'fr-FR',
      });
      Onboarding.debugOverride = true;
      addTearDown(() => Onboarding.debugOverride = null);
      PairedDevices.override = () =>
          PairedDevices(seed: <PairedDevice>[]);
      addTearDown(() => PairedDevices.override = null);
      await tester.pumpWidget(const NexusUiApp());
      await tester.pumpAndSettle();
      final MaterialApp app = tester.widget<MaterialApp>(
        find.byType(MaterialApp),
      );
      expect(app.locale, const Locale('fr', 'FR'));
      expect(find.text('Accueil'), findsOneWidget);
      expect(find.text('Paramètres'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('longest translations on a small phone width', () {
    testWidgets('German Settings at 320 px has no overflow', (
      WidgetTester tester,
    ) async {
      DeviceCapabilities.override = () => const DeviceCapabilities(
        platformOverride: TargetPlatform.android,
        ramBytes: 8 * 1024 * 1024 * 1024,
      );
      addTearDown(() => DeviceCapabilities.override = null);
      SharedPreferences.setMockInitialValues(<String, Object>{
        'nexus.app.language': 'de-DE',
      });
      AppLanguageSettings.debugReset();
      addTearDown(AppLanguageSettings.debugReset);
      final AppLanguageSettings app = AppLanguageSettings();
      await app.attach();
      final Directory dir = Directory.systemTemp.createTempSync('l10n-de');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'phone', name: 'Phone', platform: 'android'),
        store: store,
      );

      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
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
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Einstellungen'), findsOneWidget);
      final Finder appRow = find.byKey(const Key('nexus-app-language'));
      await tester.scrollUntilVisible(
        appRow,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('App-Sprache'), findsOneWidget);
      expect(tester.takeException(), isNull);
      // Scroll through the whole page: every row is laid out at least once.
      for (int i = 0; i < 14; i++) {
        await tester.drag(
          find.byType(Scrollable).first,
          const Offset(0, -320),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'after scroll $i');
      }
      expect(tester.takeException(), isNull);
    });
  });
}
