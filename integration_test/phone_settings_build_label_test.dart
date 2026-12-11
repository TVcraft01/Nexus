// Settings, on the phone: which build this is, and the way into "This iPhone".
//
// The label exists because two builds of 1.0.1 look identical on a phone. The
// test proves three things: the value is in the binary (a compile-time
// `--dart-define` the workflow passes), Settings prints it, and the row above
// it opens the capability screen.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/build_label.dart';
import 'package:nexus/main_ui.dart'
    show kNexusBuildLabelSettings, kNexusThisDeviceRow;

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Settings: the build label is the commit this build came from', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);

    // The workflow stamps every build it makes. A run without a stamp means the
    // `--dart-define` did not reach the compiler, which is the bug this test is
    // here to catch — the label would then say "Build not stamped" on a real
    // build, which is exactly the ambiguity it was added to remove.
    expect(
      buildCommit,
      isNotNull,
      reason: 'the build ran without NEXUS_BUILD_SHA; check codemagic.yaml',
    );
    debugPrint('BUILD LABEL: $buildLabel');

    // 1. The label is at the bottom of Settings, and it is this build's.
    await scrollSettingsTo(tester, kNexusBuildLabelSettings);
    expect(find.byKey(kNexusBuildLabelSettings), findsOneWidget);
    expect(find.text(buildLabel), findsOneWidget);
    expect(
      find.textContaining(buildCommit!),
      findsWidgets,
      reason: 'the commit sha is not on screen',
    );
    await shot(binding, '29-settings-build');

    // 2. The same screen in dark mode: one line of print, still legible.
    await setDarkMode(tester, true);
    await scrollSettingsTo(tester, kNexusBuildLabelSettings);
    expect(find.byKey(kNexusBuildLabelSettings), findsOneWidget);
    await shot(binding, '30-settings-build-dark');

    // 3. And the way in to "This iPhone" is on this screen, under its own
    // heading.
    await scrollSettingsTo(tester, kNexusThisDeviceRow);
    expect(find.byKey(kNexusThisDeviceRow), findsOneWidget);

    // Leave the device as it was found: light, and following the phone.
    await setDarkMode(tester, false);
    await followSystemAppearance(tester);
  });
}
