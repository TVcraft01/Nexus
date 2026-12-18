// The theme is a preference, not a field.
//
// Android can kill a backgrounded app at any moment, so the chosen theme and
// the user's own themes are written to SharedPreferences the moment they
// change and read before the first frame. A fresh install opens in Dusk, the
// default theme. A damaged preference file falls back to Dusk rather than
// failing the launch, because a colour is never worth an error path.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart'
    show debugPrint, immutable, listEquals, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'nexus_themes.dart';

/// What Settings and the app root need to restore the chosen look.
@immutable
class NexusThemeState {
  const NexusThemeState({
    required this.activeId,
    this.customThemes = const <NexusThemeSpec>[],
  });

  final String activeId;
  final List<NexusThemeSpec> customThemes;

  /// The theme to paint, falling back to Dusk if the saved id is gone.
  NexusThemeSpec get activeTheme {
    for (final NexusThemeSpec theme in customThemes) {
      if (theme.id == activeId) return theme;
    }
    return NexusThemes.byId(activeId) ?? NexusThemes.defaultTheme;
  }

  @override
  bool operator ==(Object other) =>
      other is NexusThemeState &&
      other.activeId == activeId &&
      listEquals(other.customThemes, customThemes);

  @override
  int get hashCode => Object.hash(activeId, Object.hashAll(customThemes));
}

/// The one preference behind the Theme section.
abstract final class Appearance {
  /// Stable keys: renaming one drops every saved theme back to Dusk.
  static const String activeThemeKey = 'nexus_theme_id';
  static const String customThemesKey = 'nexus_custom_themes';

  /// A test seam: a widget test states the themes this device starts with
  /// rather than arranging preferences. The app never sets it.
  @visibleForTesting
  static NexusThemeState? debugOverride;

  /// The saved selection and custom themes, or the Dusk defaults.
  static Future<NexusThemeState> themeState() async {
    final NexusThemeState? forced = debugOverride;
    if (forced != null) return forced;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String activeId = prefs.getString(activeThemeKey) ?? '';
      final String rawCustom = prefs.getString(customThemesKey) ?? '';
      final List<NexusThemeSpec> custom = <NexusThemeSpec>[];
      if (rawCustom.trim().isNotEmpty) {
        final Object? decoded = jsonDecode(rawCustom);
        if (decoded is List) {
          final Set<String> seen = <String>{};
          for (final Object? item in decoded) {
            final NexusThemeSpec? theme = NexusThemeSpec.fromJson(item);
            if (theme == null) continue;
            if (!seen.add(theme.id)) continue;
            custom.add(theme);
            if (custom.length >= 32) break;
          }
        }
      }
      final bool activeValid =
          NexusThemes.isBuiltInId(activeId) ||
          custom.any((NexusThemeSpec t) => t.id == activeId);
      return NexusThemeState(
        activeId: activeValid ? activeId : NexusThemes.defaultTheme.id,
        customThemes: List<NexusThemeSpec>.unmodifiable(custom),
      );
    } on Object catch (error) {
      // The type only: a preference store error can contain a path.
      debugPrint('APPEARANCE: no preferences store (${error.runtimeType})');
      return const NexusThemeState(activeId: 'dusk');
    }
  }

  /// Records the active theme and every custom theme. Never throws.
  static Future<void> saveThemeState(NexusThemeState state) async {
    final NexusThemeState? forced = debugOverride;
    if (forced != null) {
      debugOverride = state;
      return;
    }
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(activeThemeKey, state.activeId);
      await prefs.setString(
        customThemesKey,
        jsonEncode(
          state.customThemes
              .map((NexusThemeSpec theme) => theme.toJson())
              .toList(growable: false),
        ),
      );
    } on Object catch (error) {
      debugPrint(
        'APPEARANCE: could not record the theme (${error.runtimeType})',
      );
    }
  }
}
