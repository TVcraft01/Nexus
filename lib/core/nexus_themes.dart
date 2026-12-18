// The five colours a Nexus theme is made of, the built-in themes, and the
// contrast check that keeps a custom theme readable.
//
// A theme is not an accent: it carries the page, the cards, the main action
// colour, the small highlight and the text. Everything else in `NexusUiColors`
// is derived from those five, so a screen never has to know which theme is on.
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The five colours a theme names, plus the id and the name shown in Settings.
@immutable
class NexusThemeSpec {
  const NexusThemeSpec({
    required this.id,
    required this.name,
    required this.background,
    required this.surface,
    required this.primary,
    required this.accent,
    required this.text,
    this.builtIn = false,
  });

  final String id;
  final String name;
  final Color background;
  final Color surface;
  final Color primary;
  final Color accent;
  final Color text;
  final bool builtIn;

  /// Light pages get dark ink; dark pages get light ink. Derived from the
  /// background so a custom theme does not need a separate switch.
  bool get isDark => background.computeLuminance() < 0.4;

  Brightness get brightness => isDark ? Brightness.dark : Brightness.light;

  NexusThemeSpec copyWith({
    String? id,
    String? name,
    Color? background,
    Color? surface,
    Color? primary,
    Color? accent,
    Color? text,
    bool? builtIn,
  }) {
    return NexusThemeSpec(
      id: id ?? this.id,
      name: name ?? this.name,
      background: background ?? this.background,
      surface: surface ?? this.surface,
      primary: primary ?? this.primary,
      accent: accent ?? this.accent,
      text: text ?? this.text,
      builtIn: builtIn ?? this.builtIn,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'background': nexusHex(background),
    'surface': nexusHex(surface),
    'primary': nexusHex(primary),
    'accent': nexusHex(accent),
    'text': nexusHex(text),
  };

  /// Reads one saved custom theme. Returns null for a damaged row rather than
  /// letting one bad entry hide every other saved theme.
  static NexusThemeSpec? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['id'];
    final Object? name = raw['name'];
    if (id is! String || id.trim().isEmpty) return null;
    if (name is! String || name.trim().isEmpty) return null;
    final Color? background = nexusParseHex(raw['background']);
    final Color? surface = nexusParseHex(raw['surface']);
    final Color? primary = nexusParseHex(raw['primary']);
    final Color? accent = nexusParseHex(raw['accent']);
    final Color? text = nexusParseHex(raw['text']);
    if (background == null ||
        surface == null ||
        primary == null ||
        accent == null ||
        text == null) {
      return null;
    }
    final String cleanId = id.trim();
    if (NexusThemes.isBuiltInId(cleanId)) return null;
    return NexusThemeSpec(
      id: cleanId,
      name: name.trim(),
      background: background,
      surface: surface,
      primary: primary,
      accent: accent,
      text: text,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NexusThemeSpec &&
      other.id == id &&
      other.name == name &&
      other.background == background &&
      other.surface == surface &&
      other.primary == primary &&
      other.accent == accent &&
      other.text == text &&
      other.builtIn == builtIn;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    background,
    surface,
    primary,
    accent,
    text,
    builtIn,
  );

  @override
  String toString() => 'NexusThemeSpec($id, $name)';
}

/// The themes that ship with Nexus.
abstract final class NexusThemes {
  /// The default. Deep dusk violet with lilac for actions and pink only for
  /// small highlights.
  static const NexusThemeSpec dusk = NexusThemeSpec(
    id: 'dusk',
    name: 'Dusk',
    background: Color(0xFF16112A),
    surface: Color(0xFF231B3F),
    primary: Color(0xFF9277FF),
    accent: Color(0xFFFF7EB8),
    text: Color(0xFFF4EFFF),
    builtIn: true,
  );

  /// The old cyan-on-dark look: deep slate with a blue/cyan accent.
  static const NexusThemeSpec cyan = NexusThemeSpec(
    id: 'cyan',
    name: 'Cyan',
    background: Color(0xFF0B0F14),
    surface: Color(0xFF121821),
    primary: Color(0xFF0A84FF),
    accent: Color(0xFF22D3EE),
    text: Color(0xFFE8ECF2),
    builtIn: true,
  );

  /// A light starter: white cards with dark ink and the old purple action.
  static const NexusThemeSpec daylight = NexusThemeSpec(
    id: 'daylight',
    name: 'Daylight',
    background: Color(0xFFFAFAF8),
    surface: Color(0xFFFFFFFF),
    primary: Color(0xFF773DDC),
    accent: Color(0xFFB82E7A),
    text: Color(0xFF1A1A1A),
    builtIn: true,
  );

  static const List<NexusThemeSpec> builtIn = <NexusThemeSpec>[
    dusk,
    cyan,
    daylight,
  ];

  static const NexusThemeSpec defaultTheme = dusk;

  static bool isBuiltInId(String id) => builtIn.any((t) => t.id == id);

  static NexusThemeSpec? byId(String id) {
    for (final NexusThemeSpec theme in builtIn) {
      if (theme.id == id) return theme;
    }
    return null;
  }
}

/// `#RRGGBB`, the form the editor's fields show.
String nexusHex(Color color) =>
    '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// Reads `#RRGGBB`, `RRGGBB`, or the short `#RGB` form. Null when it is not a
/// colour: a half-typed field must not silently become black.
Color? nexusParseHex(Object? raw) {
  if (raw is! String) return null;
  String value = raw.trim();
  if (value.startsWith('#')) value = value.substring(1);
  if (value.length == 3) {
    value = value.split('').map((String part) => '$part$part').join();
  }
  if (value.length != 6 || !RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(value)) {
    return null;
  }
  final int? rgb = int.tryParse(value, radix: 16);
  if (rgb == null) return null;
  return Color(0xFF000000 | rgb);
}

/// WCAG contrast ratio between two opaque colours, from 1 to 21.
double nexusContrast(Color a, Color b) {
  final double la = a.computeLuminance();
  final double lb = b.computeLuminance();
  final double high = math.max(la, lb);
  final double low = math.min(la, lb);
  return (high + 0.05) / (low + 0.05);
}

/// The ink that reads best on [fill] — near-white or near-black, whichever
/// has more contrast. Used for button labels and badges so a pale primary or a
/// pink accent never gets white text it cannot carry.
Color nexusReadableInk(Color fill) {
  const Color light = Color(0xFFFFFFFF);
  const Color dark = Color(0xFF141414);
  return nexusContrast(light, fill) >= nexusContrast(dark, fill) ? light : dark;
}

/// One contrast check that failed, with the ratio in words a person can read.
@immutable
class NexusContrastIssue {
  const NexusContrastIssue({
    required this.label,
    required this.ratio,
    required this.required,
  });

  final String label;
  final double ratio;
  final double required;

  String get message =>
      '$label contrast is ${ratio.toStringAsFixed(1)}:1; needs ${required.toStringAsFixed(1)}:1.';
}

/// Every low-contrast pair in [theme]. Empty means the theme is readable.
///
/// Text needs 4.5:1 on both the page and a card. The action colour and the
/// small accent are used on text, icons and edges, so they need 3:1 against
/// both. The ink painted *on* primary and accent is chosen automatically and
/// therefore never warns.
List<NexusContrastIssue> nexusContrastIssues(NexusThemeSpec theme) {
  final List<NexusContrastIssue> issues = <NexusContrastIssue>[];
  void check(String label, Color a, Color b, double required) {
    final double ratio = nexusContrast(a, b);
    if (ratio + 0.005 < required) {
      issues.add(
        NexusContrastIssue(label: label, ratio: ratio, required: required),
      );
    }
  }

  check('Text on background', theme.text, theme.background, 4.5);
  check('Text on surface', theme.text, theme.surface, 4.5);
  check('Primary on background', theme.primary, theme.background, 3.0);
  check('Primary on surface', theme.primary, theme.surface, 3.0);
  check('Accent on background', theme.accent, theme.background, 3.0);
  check('Accent on surface', theme.accent, theme.surface, 3.0);
  return issues;
}
