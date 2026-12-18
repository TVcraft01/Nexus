// The theme picker's tap target and default look.
//
// The old single-colour wheel was replaced by the Theme row. This file keeps a
// focused check on its hit area and on the fact that a fresh app paints Dusk.
import 'dart:io' show Directory;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/on_device_model.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/main_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory modelsRoot;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PairedDevices.override = () => PairedDevices(seed: <PairedDevice>[]);
    Onboarding.debugOverride = true;
    modelsRoot = Directory.systemTemp.createTempSync('nexus_theme_models');
    OnDeviceModel.debugDirectoryOverride = () async => modelsRoot;
    ModelChoice.override = () => ModelChoice(store: MemoryModelChoiceStore());
  });
  tearDown(() {
    PairedDevices.override = null;
    Onboarding.debugOverride = null;
    OnDeviceModel.debugDirectoryOverride = null;
    ModelChoice.override = null;
    ModelChoice.debugReset();
    if (modelsRoot.existsSync()) modelsRoot.deleteSync(recursive: true);
  });

  Future<void> openSettings(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const NexusUiApp());
    await tester.pumpAndSettle();
    final Finder inNav = find.descendant(
      of: find.byType(NexusTabBar),
      matching: find.text('Settings'),
    );
    await tester.tap(inNav.first);
    await tester.pumpAndSettle();
  }

  testWidgets('the Theme row is a full-width tap target that opens the picker', (
    WidgetTester tester,
  ) async {
    await openSettings(tester);
    final Size size = tester.getSize(find.byKey(kNexusPickTheme));
    final Rect rect = tester.getRect(find.byKey(kNexusPickTheme));
    expect(rect.width, greaterThanOrEqualTo(200));
    expect(size.width, greaterThanOrEqualTo(200));
    expect(size.height, greaterThanOrEqualTo(48));
    expect(find.text('Theme'), findsOneWidget);
    expect(find.textContaining('Dusk'), findsOneWidget);

    await tester.tap(find.byKey(kNexusPickTheme));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusThemePicker), findsOneWidget);
    expect(find.text('Cyan'), findsOneWidget);
    expect(find.text('Daylight'), findsOneWidget);
    expect(find.byKey(kNexusCreateTheme), findsOneWidget);
  });

  testWidgets('a fresh app opens on Dusk, not the old light/purple look', (
    WidgetTester tester,
  ) async {
    await openSettings(tester);
    final Brightness brightness =
        Theme.of(tester.element(find.byType(Scaffold).first)).brightness;
    expect(brightness, Brightness.dark);
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
      NexusThemes.dusk.background,
    );
  });
}
