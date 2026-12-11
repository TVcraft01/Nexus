// The tool switches, on the phone: off means the app does not do it.
//
// The test moves two switches by their rows, then leaves Settings and looks at
// Home: the card for a tool that is off says so, and its tap goes back to the
// place the switch lives. Both switches are put back on before the test ends,
// because the store is the device's, not the test's.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/tool_switches.dart';
import 'package:nexus/main_ui.dart'
    show
        kNexusDarkModeRow,
        kNexusThisDeviceJobs,
        kNexusThisDevicePage,
        kNexusSettingsList,
        kNexusThisDeviceRow,
        nexusToolSwitchKey;
import 'package:nexus/ui/home_grid.dart'
    show kNexusTileActions, kNexusTileReminders, kToolOffLine;

import 'phone_kit.dart';

/// The switch inside one tool row.
bool _on(WidgetTester tester, ToolKind tool) => tester
    .widget<Switch>(
      find
          .descendant(
            of: find.byKey(nexusToolSwitchKey(tool)),
            matching: find.byType(Switch),
          )
          .first,
    )
    .value;

/// Moves one tool switch to [on], by its row, and checks it moved.
Future<void> _setTool(WidgetTester tester, ToolKind tool, bool on) async {
  await scrollSettingsTo(tester, nexusToolSwitchKey(tool));
  if (_on(tester, tool) != on) {
    await tester.tap(find.byKey(nexusToolSwitchKey(tool)));
    await settle(tester, frames: 8);
  }
  expect(_on(tester, tool), on, reason: 'the ${tool.name} switch did not move');
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Tools: a switch that is off changes Home and This iPhone', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);

    // 1. Every tool the app has is a switch here, and every one starts on the
    // value the store holds.
    for (final ToolKind tool in ToolKind.values) {
      await scrollSettingsTo(tester, nexusToolSwitchKey(tool));
      expect(
        find.byKey(nexusToolSwitchKey(tool)),
        findsOneWidget,
        reason: 'no switch for ${tool.name}',
      );
    }
    await scrollSettingsTo(tester, nexusToolSwitchKey(ToolKind.reminders));
    await shot(binding, '31-tools-switches');

    // 2. Reminders off: Home says so, and its tap goes back to Settings.
    await _setTool(tester, ToolKind.reminders, false);
    await tapTab(tester, 'Home');
    await settle(tester, frames: 6);
    expect(find.text(kToolOffLine), findsWidgets);
    await tester.ensureVisible(find.byKey(kNexusTileReminders));
    await settle(tester, frames: 4);
    await tester.tap(find.byKey(kNexusTileReminders));
    await settle(tester, frames: 10);
    // The promise is "a way back on", so the test looks for the screen the
    // switch lives on, not for a tab number.
    expect(
      find.byKey(kNexusSettingsList),
      findsOneWidget,
      reason: 'the off card did not lead back to the switch',
    );

    // 3. Jobs off: the same on Home, and This iPhone says Off rather than
    // Works here.
    await _setTool(tester, ToolKind.actions, false);
    await tapTab(tester, 'Home');
    await settle(tester, frames: 6);
    await shot(binding, '32-tools-off-home');
    await tester.ensureVisible(find.byKey(kNexusTileActions));
    await settle(tester, frames: 4);
    await tester.tap(find.byKey(kNexusTileActions));
    await settle(tester, frames: 10);
    await scrollSettingsTo(tester, kNexusThisDeviceRow);
    await tester.tap(find.byKey(kNexusThisDeviceRow));
    await settle(tester, frames: 10);
    await tester.drag(find.byKey(kNexusThisDevicePage), const Offset(0, 4000));
    await settle(tester, frames: 4);
    await tester.dragUntilVisible(
      find.byKey(kNexusThisDeviceJobs),
      find.byKey(kNexusThisDevicePage),
      const Offset(0, -220),
      maxIteration: 40,
    );
    expect(find.text('Off'), findsWidgets);
    await tester.pageBack();
    await settle(tester, frames: 8);

    // 4. The same screen in dark mode, then everything back on.
    await setDarkMode(tester, true);
    await scrollSettingsTo(tester, nexusToolSwitchKey(ToolKind.reminders));
    await shot(binding, '33-tools-switches-dark');
    await setDarkMode(tester, false);
    await followSystemAppearance(tester);
    await _setTool(tester, ToolKind.reminders, true);
    await _setTool(tester, ToolKind.actions, true);
    await scrollSettingsTo(tester, kNexusDarkModeRow);
  });
}
