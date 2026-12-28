// The app (screen text) language for the phone UI. It is stored under
// `nexus.app.language` (shared_preferences writes it as
// `flutter.nexus.app.language`) and is deliberately separate from the voice
// language in [VoiceSettings]: a person can listen in one language and read
// the screen in another.
library;

import 'dart:async';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, debugPrint, visibleForTesting;
import 'package:flutter/widgets.dart' show Locale;
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import 'voice_settings.dart';

/// Reads a stored app-language tag into a supported tag, with English fallback.
String normalizeAppLanguageTag(String? tag) {
  final String trimmed = (tag ?? '').trim();
  if (trimmed.isEmpty) return AppLanguageSettings.defaultTag;
  for (final VoiceLanguage language in kVoiceLanguages) {
    if (language.tag.toLowerCase() == trimmed.toLowerCase()) return language.tag;
  }
  final String primary = trimmed.split(RegExp('[-_]')).first.toLowerCase();
  for (final VoiceLanguage language in kVoiceLanguages) {
    if (language.tag.split('-').first.toLowerCase() == primary) {
      return language.tag;
    }
  }
  return AppLanguageSettings.defaultTag;
}

/// The chosen app language, persisted across restarts and independent of voice.
class AppLanguageSettings extends ChangeNotifier {
  AppLanguageSettings({String? initial})
    : _language = normalizeAppLanguageTag(initial);

  @visibleForTesting
  static AppLanguageSettings Function()? override;

  static AppLanguageSettings? _instance;

  static AppLanguageSettings get instance =>
      override?.call() ?? (_instance ??= AppLanguageSettings());

  @visibleForTesting
  static void debugReset() => _instance = null;

  /// Shared-preferences key. Stored on disk as `flutter.nexus.app.language`,
  /// matching the PC side's `nexus.app.language`.
  static const String key = 'nexus.app.language';
  static const String defaultTag = 'en-US';

  String _language;
  bool _attached = false;

  String get language => _language;

  Locale get locale => appLocaleForTag(_language);

  VoiceLanguage get choice {
    for (final VoiceLanguage language in kVoiceLanguages) {
      if (language.tag == _language) return language;
    }
    return kVoiceLanguages.first;
  }

  /// Reads the stored app language. Idempotent.
  Future<void> attach() async {
    if (_attached) return;
    _attached = true;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? stored = prefs.getString(key);
      if (stored != null && stored.trim().isNotEmpty) {
        final String next = normalizeAppLanguageTag(stored);
        if (next != _language) {
          _language = next;
          notifyListeners();
        }
      }
    } catch (error) {
      debugPrint('APP LANGUAGE: no preference (${error.runtimeType})');
    }
  }

  /// Changes the screen text language and remembers it.
  Future<void> setLanguage(String tag) async {
    final String next = normalizeAppLanguageTag(tag);
    if (next == _language) return;
    _language = next;
    notifyListeners();
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, next);
    } catch (error) {
      debugPrint('APP LANGUAGE: could not store the language (${error.runtimeType})');
    }
  }
}
