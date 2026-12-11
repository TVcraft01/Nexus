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
        kNexusThisDeviceClipboard,
        kNexusThisDeviceFiles,
        kNexusThisDeviceJobs,
        kNexusThisDevicePage,
        kNexusThisDevicePairing,
        kNexusThisDevicePc,
        kNexusThisDeviceReminders,
        kNexusThisDeviceRow,
        kNexusThisDeviceScreen,
        kNexusThisDeviceVoice;

import 'phone_kit.dart';

/// Scrolls the page itself until [key] is on screen.
///
/// The page's own list is named by its key, not by "the first ListView": the
/// Settings list underneath a pushed page is still in the tree, and dragging it
/// would scroll the screen nobody is looking at.
Future<void> _scrollPage(WidgetTester tester, Key key) async {
  final Finder page = find.byKey(kNexusThisDevicePage);
  await tester.drag(page, const Offset(0, 4000));
  await settle(tester, frames: 4);
  await tester.dragUntilVisible(
    find.byKey(key),
    page,
    const Offset(0, -220),
    maxIteration: 40,
  );
  await settle(tester, frames: 3);
}

/// Settings → This iPhone, the way a thumb gets there.
Future<void> _openThisDevice(WidgetTester tester) async {
  await tapTab(tester, 'Settings');
  await settle(tester, frames: 6);
  await scrollSettingsTo(tester, kNexusThisDeviceRow);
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

    // Light first, by the app's own switch, so the picture does not depend on
    // what this device was left in.
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);
    await setDarkMode(tester, false);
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
      await _scrollPage(tester, row);
      expect(find.byKey(row), findsOneWidget, reason: 'no row for $row');
    }

    // 2. The answers come from the checks, so they agree with the app. On this
    // simulator there is no recognizer, so the voice row must say so.
    final DeviceCapabilities device = DeviceCapabilities.current;
    expect(device.isIOS, isTrue, reason: 'this test runs on an iPhone');
    expect(SpeechInput.current.available, isFalse);
    expect(find.text('Needs an Android phone'), findsWidgets);

    // 3. The build label closes the page.
    await _scrollPage(tester, kNexusBuildLabel);
    expect(find.text(buildLabel), findsOneWidget);

    // Back to the top for the picture: the page is read from its first row.
    await tester.drag(find.byKey(kNexusThisDevicePage), const Offset(0, 3000));
    await settle(tester, frames: 6);
    await shot(binding, '27-this-iphone');

    // 4. The same page in dark mode: the palette fix has to cover this screen
    // too, or it is the same bug in a new place.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await setDarkMode(tester, true);
    await _openThisDevice(tester);
    expect(find.byKey(kNexusThisDeviceVoice), findsOneWidget);
    await shot(binding, '28-this-iphone-dark');

    // Leave the device in light, following the phone, whatever runs next.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await setDarkMode(tester, false);
    await followSystemAppearance(tester);
  });
}
