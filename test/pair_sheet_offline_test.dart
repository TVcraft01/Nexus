// Fix 7: with no network, the sheet says so and points at offline pairing.
//
// The failure this prevents is the quiet one: a person turns Wi-Fi off, opens
// Add device, shows a code and waits for a phone that cannot reach them. The
// one path that works with every radio off is the offline QR handshake, and it
// has to be named on the screen.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/pair_sheet.dart';
import 'package:nexus/ui/theme.dart';

/// A mesh that never opens a socket: the sheet only needs something to pair
/// with, not something to talk to.
Future<MeshService> _mesh() async {
  final Directory dir = Directory.systemTemp.createTempSync(
    'nexus-offline-sheet',
  );
  final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
  store.autoUpdate = false;
  store.port = 54123;
  store.pairingEnabled = true;
  await store.save();
  return MeshService(
    identity: DeviceInfo(
      id: 'offline-sheet-device',
      name: 'Offline Sheet',
      platform: 'android',
    ),
    store: store,
    heartbeatInterval: const Duration(seconds: 30),
  );
}

void main() {
  tearDown(() => debugPairSheetAddressProbe = null);

  testWidgets('no addresses: the sheet names offline pairing', (tester) async {
    // Built through runAsync and stopped in the finally: a live MeshService
    // holds timers outside the fake clock, and a test that leaves them running
    // never finishes.
    final MeshService mesh = (await tester.runAsync(_mesh))!;
    // Every radio off: no non-loopback address anywhere.
    debugPairSheetAddressProbe = () async => <String>[];

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexusTheme(),
          home: Builder(
            builder: (BuildContext ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showPairSheet(ctx, mesh: mesh),
                  child: const Text('open pairing'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open pairing'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byKey(kNexusNoNetworkBanner), findsOneWidget);
      expect(
        find.textContaining('offline QR pairing still works'),
        findsOneWidget,
      );
    } finally {
      await mesh.stop();
    }
  });
}
