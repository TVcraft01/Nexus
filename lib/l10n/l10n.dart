// Localization for the phone UI. English text is the key, and each language
// table in lib/l10n/app_<code>.arb holds its translation. A missing key falls
// back to English. The app language is separate from the voice language.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'app_localizations_data.dart';

/// Every language the phone app can show its text in, in the same order as the
/// voice language dropdown. English is the template and the fallback.
const List<String> appLocalizationLanguageCodes = <String>[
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

/// A language tag from [AppLanguageSettings] as the [Locale] the app runs in.
///
/// `en-US` becomes `Locale('en', 'US')`; an unknown or empty tag becomes
/// plain English.
Locale appLocaleForTag(String tag) {
  final String trimmed = tag.trim().replaceAll('_', '-');
  if (trimmed.isEmpty) return const Locale('en');
  final List<String> parts = trimmed.split('-');
  if (parts.isEmpty) return const Locale('en');
  final String language = parts.first.toLowerCase();
  if (!appLocalizationLanguageCodes.contains(language)) {
    return const Locale('en');
  }
  if (parts.length == 1) return Locale(language);
  return Locale.fromSubtags(
    languageCode: language,
    scriptCode: parts.length >= 3 ? parts[2] : null,
    countryCode: parts[1],
  );
}

/// Every locale the app's Material, widget and app strings can render in.
final List<Locale> appSupportedLocales = <Locale>[
  for (final String code in appLocalizationLanguageCodes)
    if (code == 'en') ...<Locale>[
      const Locale('en'),
      const Locale('en', 'GB'),
      const Locale('en', 'US'),
    ] else
      Locale(code),
];

/// One loaded language table.
class AppLocalizations {
  const AppLocalizations(this.locale);

  final Locale locale;

  static AppLocalizations? of(BuildContext context) =>
      Localizations.of<AppLocalizations>(context, AppLocalizations);

  static AppLocalizations? maybeOf(BuildContext context) => of(context);

  /// Translates the English source string [source] into this language. Unknown
  /// keys and empty entries return [source].
  String tr(String source) {
    if (locale.languageCode == 'en') return source;
    final Map<String, String>? table =
        appLocalizationTables[locale.languageCode];
    final String? value = table?[source];
    return (value == null || value.isEmpty) ? source : value;
  }
}

/// Adds `context.l10n` and `context.tr(...)` to any widget context.
extension AppLocalizationContext on BuildContext {
  AppLocalizations get l10n =>
      AppLocalizations.of(this) ??
      AppLocalizations(Localizations.maybeLocaleOf(this) ?? const Locale('en'));

  String tr(String source) => l10n.tr(source);
}

class AppLocalizationsDelegate extends LocalizationsDelegate<AppLocalizations> {
  const AppLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) =>
      appLocalizationLanguageCodes.contains(locale.languageCode);

  @override
  Future<AppLocalizations> load(Locale locale) =>
      SynchronousFuture<AppLocalizations>(AppLocalizations(locale));

  @override
  bool shouldReload(AppLocalizationsDelegate old) => false;
}
