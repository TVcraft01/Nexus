// The Model split lab screen is present, default-off, and turns on only when
// the user flips its switch.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/split/split_lab_service.dart';

void main() {
  late Directory tmp;
  late NexusStore store;
  late MeshService mesh;
  late SplitLabService lab;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_split_ui');
    store = NexusStore(explicitPath: '${tmp.path}/s.json')..port = 0;
    mesh = MeshService(
      identity: DeviceInfo(id: 'phone-1', name: 'Phone', platform: 'android'),
      store: store,
    );
    lab = SplitLabService(mesh: mesh);
  });

  tearDown(() async {
    lab.dispose();
    await mesh.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets('the lab screen starts off and does not run', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: SplitLabPage(mesh: mesh, lab: lab),
      ),
    );
    await tester.pump();

    expect(find.text(kSplitLabTitle), findsOneWidget);
    expect(find.text(kSplitLabOffLine), findsOneWidget);
    final Switch sw = tester.widget<Switch>(find.byKey(kNexusSplitLabSwitch));
    expect(sw.value, isFalse);
    final FilledButton run = tester.widget<FilledButton>(
      find.byKey(kNexusSplitLabRunButton),
    );
    expect(run.onPressed, isNull);
    expect(store.splitLabEnabled, isFalse);
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pump();
    expect(find.byKey(kNexusSplitLabGate), findsOneWidget);
    expect(find.textContaining('Phase A'), findsWidgets);
  });

  testWidgets('flipping the switch opts in and saves it', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: SplitLabPage(mesh: mesh, lab: lab),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(kNexusSplitLabSwitch));
    await tester.pumpAndSettle();

    expect(lab.enabled, isTrue);
    expect(store.splitLabEnabled, isTrue);
    final Switch sw = tester.widget<Switch>(find.byKey(kNexusSplitLabSwitch));
    expect(sw.value, isTrue);
    expect(find.text(kSplitLabOffLine), findsNothing);
  });
}
