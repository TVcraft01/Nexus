import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show
        SettingsTab,
        kNexusBackgroundListenToggle,
        kNexusServerAgentRow,
        kNexusWakeWordToggle;
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/theme.dart';

void main() {
  testWidgets('Settings is one simple page with voice clear and Advanced folded', (
    tester,
  ) async {
    DeviceCapabilities.override = () => const DeviceCapabilities(
      platformOverride: TargetPlatform.android,
      ramBytes: 8 * 1024 * 1024 * 1024,
    );
    addTearDown(() => DeviceCapabilities.override = null);
    final Directory dir = Directory.systemTemp.createTempSync('settings-simple');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'phone', name: 'Phone', platform: 'android'),
      store: store,
    );

    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(brightness: Brightness.light),
        home: Scaffold(body: SettingsTab(mesh: mesh, darkMode: false, onDarkModeChanged: (_) {})),
      ),
    );
    await tester.pump();
    await tester.pump();

    // Voice lives on the one page, and each switch appears exactly once.
    final Finder wake = find.byKey(kNexusWakeWordToggle);
    await tester.scrollUntilVisible(
      wake,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(wake, findsOneWidget);
    expect(find.byKey(kNexusBackgroundListenToggle), findsOneWidget);
    expect(find.text('Voice & speech'), findsNothing);

    // Developer and test tools are folded away by default.
    expect(find.byKey(kNexusServerAgentRow), findsNothing);
    expect(find.text('Server Agent'), findsNothing);
    expect(find.text('Connections'), findsNothing);

    final Finder toggle = find.byKey(const Key('nexus-advanced-toggle'));
    await tester.scrollUntilVisible(
      toggle,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final Finder row = find.byKey(kNexusServerAgentRow);
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(row, findsOneWidget);
    expect(find.text('Server Agent'), findsOneWidget);
    expect(find.text('Server Agent (Advanced)'), findsNothing);
  });
}
