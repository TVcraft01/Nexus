import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/main_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('This iPhone draws every row and the build label', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.pumpWidget(
      MaterialApp(theme: NexusTheme.light(), home: const ThisDevicePage()),
    );
    await tester.pump();

    for (final Key row in <Key>[
      kNexusThisDeviceVoice,
      kNexusThisDeviceClipboard,
      kNexusThisDeviceFiles,
      kNexusThisDeviceReminders,
      kNexusThisDeviceJobs,
      kNexusThisDeviceScreen,
      kNexusThisDevicePairing,
      kNexusThisDevicePc,
      kNexusBuildLabel,
    ]) {
      await tester.dragUntilVisible(
        find.byKey(row),
        find.byKey(kNexusThisDevicePage),
        const Offset(0, -200),
      );
      expect(find.byKey(row), findsOneWidget, reason: 'missing $row');
    }
    expect(tester.takeException(), isNull);
  });
}
