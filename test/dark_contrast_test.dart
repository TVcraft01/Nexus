import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/ui/design/tokens.dart';

/// WCAG relative luminance for one channel, in the 0..1 space [Color.r] uses.
double _channel(double v) =>
    v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();

double luminance(Color c) =>
    0.2126 * _channel(c.r) + 0.7152 * _channel(c.g) + 0.0722 * _channel(c.b);

/// The contrast ratio between two colours, 1:1 to 21:1.
double contrast(Color a, Color b) {
  final double la = luminance(a);
  final double lb = luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  group('dark mode ink clears 4.5:1 on every surface it is drawn on', () {
    final NexusPalette p = NexusPalette.dark;
    final Map<String, Color> surfaces = <String, Color>{
      'page': p.bg,
      'surface': p.surface,
      'elevated': p.surfaceElevated,
    };

    for (final MapEntry<String, Color> surface in surfaces.entries) {
      test('tertiary print on ${surface.key}', () {
        // The dimmest ink in the app: captions and hints. "Not paired yet." on
        // Home is the one that measured 4.17:1 in the running app before this
        // value was raised.
        expect(
          contrast(p.textTertiary, surface.value),
          greaterThanOrEqualTo(4.5),
        );
      });

      test('secondary print on ${surface.key}', () {
        expect(
          contrast(p.textSecondary, surface.value),
          greaterThanOrEqualTo(4.5),
        );
      });

      test('primary print on ${surface.key}', () {
        expect(
          contrast(p.textPrimary, surface.value),
          greaterThanOrEqualTo(7), // body copy, so AAA
        );
      });
    }

    test('tertiary is still quieter than secondary', () {
      // The fix must not flatten the hierarchy it belongs to.
      expect(
        contrast(p.textTertiary, p.bg),
        lessThan(contrast(p.textSecondary, p.bg)),
      );
    });
  });
}
