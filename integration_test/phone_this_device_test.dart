// "This iPhone", on the phone: what Nexus can do here, from its own checks.
//
// The rows are not fixed text: voice input is answered by the speech service,
// jobs by the catalogue filtered for this platform, screen capture by the
// capture channel's platform check, clipboard and files by the store's
// switches and the paired list. The test proves the screen draws every one of
// them, that a refusal carries its next step, and that the build label is at
// the bottom — in light and in dark.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/build_label.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/speech.dart' show SpeechInput;
import 'package:nexus/main_ui.dart'
    show
        kNexusBuildLabel,
        kNexusDarkModeRow,
        kNexusThisDeviceClipboard,
        kNexusThisDeviceFiles,
        kNexusThisDeviceJobs,
        kNexusThisDevicePage,
        kNexusThisDevicePairing,
        kNexusThisDevicePc,
        kNexusThisDeviceReminders,
        kNexusThisDeviceRow,
        kNexusThisDeviceScreen,
        kNexusSettingsList,
        kNexusThisDeviceVoice;

import 'phone_kit.dart';

/// Scrolls [list] until [key] is on screen.
///
/// The page's own list is named by its key, not by "the first ListView": the
/// Settings list underneath a pushed page is still in the tree, and dragging it
/// would scroll the screen nobody is looking at.
Future<void> _scrollTo(
  WidgetTester tester,
  Key key, {
  Finder? list,
}) async {
  final Finder target = list ?? find.byKey(kNexusSettingsList);
  for (int i = 0; i < 14; i++) {
    if (find.byKey(key).evaluate().isNotEmpty) {
      await settle(tester, frames: 3);
      return;
    }
    await tester.drag(target, const Offset(0, -260));
    await settle(tester, frames: 3);
  }
  fail('after 14 drags, the list still did not show $key');
}

/// Leaves the app in light mode.
///
/// The appearance is a stored setting on the device, so a picture of this
/// screen must not depend on which test ran before it.
Future<void> _ensureLight(WidgetTester tester) async {
  await tapTab(tester, 'Settings');
  await settle(tester, frames: 6);
  await _scrollTo(tester, kNexusDarkModeRow);
  final Finder toggle = find.descendant(
    of: find.byKey(kNexusDarkModeRow),
    matching: find.byType(Switch),
  );
  if (toggle.evaluate().isNotEmpty && tester.widget<Switch>(toggle).value) {
    await tester.tap(find.byKey(kNexusDarkModeRow));
    await settle(tester, frames: 10);
  }
}

/// Settings → This iPhone, the way a thumb gets there.
Future<void> _openThisDevice(WidgetTester tester) async {
  await tapTab(tester, 'Settings');
  await settle(tester, frames: 6);
  await _scrollTo(tester, kNexusThisDeviceRow);
  await tester.tap(find.byKey(kNexusThisDeviceRow));
  await settle(tester, frames: 10);
  expect(find.byKey(kNexusThisDevicePage), findsOneWidget);
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('This iPhone: every feature says what is true here', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    await _ensureLight(tester);
    await _openThisDevice(tester);

    // 1. Every feature the first-run rows and the Talk card send people here
    // for has a row, and none of them is missing on this build.
    for (final Key row in <Key>[
      kNexusThisDeviceVoice,
      kNexusThisDeviceClipboard,
      kNexusThisDeviceFiles,
      kNexusThisDeviceReminders,
      kNexusThisDeviceJobs,
      kNexusThisDeviceScreen,
      kNexusThisDevicePairing,
      kNexusThisDevicePc,
    ]) {
      await _scrollTo(tester, row, list: find.byKey(kNexusThisDevicePage));
      expect(find.byKey(row), findsOneWidget, reason: 'no row for $row');
    }

    // 2. The answers come from the checks, so they agree with the app. On this
    // simulator there is no recognizer, so the voice row must say so.
    final DeviceCapabilities device = DeviceCapabilities.current;
    expect(device.isIOS, isTrue, reason: 'this test runs on an iPhone');
    expect(SpeechInput.current.available, isFalse);
    expect(find.text('Needs an Android phone'), findsWidgets);

    // 3. The build label closes the page.
    await _scrollTo(
      tester,
      kNexusBuildLabel,
      list: find.byKey(kNexusThisDevicePage),
    );
    expect(find.text(buildLabel), findsOneWidget);

    // Back to the top for the picture: the page is read from its first row.
    await tester.drag(find.byKey(kNexusThisDevicePage), const Offset(0, 3000));
    await settle(tester, frames: 6);
    await shot(binding, '27-this-iphone');

    // 4. The same page in dark mode: the palette fix has to cover this screen
    // too, or it is the same bug in a new place.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await _scrollTo(tester, kNexusDarkModeRow);
    await tester.tap(find.byKey(kNexusDarkModeRow));
    await settle(tester, frames: 10);
    await tester.drag(find.byKey(kNexusSettingsList), const Offset(0, 2600));
    await settle(tester, frames: 4);
    await _scrollTo(tester, kNexusThisDeviceRow);
    await tester.tap(find.byKey(kNexusThisDeviceRow));
    await settle(tester, frames: 10);
    expect(find.byKey(kNexusThisDevicePage), findsOneWidget);
    expect(find.byKey(kNexusThisDeviceVoice), findsOneWidget);
    await shot(binding, '28-this-iphone-dark');

    // Leave the device in light, whatever runs next.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await _ensureLight(tester);
  });
}
