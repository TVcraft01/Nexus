// Per-device permissions on the screen: the Permissions page with its
// switches, the request card with Allow and Not now, the action-triggered
// permission card, and the Settings row that opens the page.
import 'dart:io' show Directory;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart' show DeviceInfo;
import 'package:nexus/core/paired_devices.dart' as shell
    show PairedDevice, PairedDevices;
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show
        DevicesTab,
        NexusTheme,
        PermissionsPage,
        SettingsTab,
        kNexusPermissionsRow;
import 'package:nexus/mesh/mesh_service.dart'
    show
        IncomingAgentAction,
        IncomingPermissionRequest,
        MeshService,
        PairedDevice;

IncomingAgentAction _incomingPermissionAction({
  required bool trusted,
  required bool permissionGranted,
  String action = AgentActions.appOpen,
}) => IncomingAgentAction(
  (String requestId, AgentDispatchResult result) async => true,
  from: 'phone-1',
  request: AgentRequest(
    requestId: 'card-1',
    target: 'car-1',
    action: action,
    arguments: const <String, dynamic>{'app': 'camera'},
  ),
  trusted: trusted,
  policy: AgentPolicy.ask,
  requiredPermission: NexusPermission.controlActions,
  permissionGranted: permissionGranted,
);

void main() {
  late Directory tmp;
  late MeshService mesh;
  late NexusStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('nexus-perm-ui-');
    store = NexusStore(explicitPath: '${tmp.path}/store.json')
      ..pairingEnabled = true;
    store.upsertPaired(
      PairedDevice(
        id: 'phone-1',
        name: 'Kit',
        platform: 'android',
        address: '127.0.0.1',
        port: 1,
        pairingSecret: 'ABCD-2345',
      ).toJson(),
    );
    await store.save();
    mesh = MeshService(
      identity: DeviceInfo(
        id: 'car-1',
        name: 'My Phone',
        platform: 'android',
      ),
      store: store,
      connectTimeout: const Duration(milliseconds: 10),
    );
    shell.PairedDevices.override = () => shell.PairedDevices(
      seed: <shell.PairedDevice>[
        shell.PairedDevice(
          id: 'phone-1',
          name: 'Kit',
          publicKey: 'k1',
          platform: 'android',
        ),
      ],
    );
    addTearDown(() async {
      shell.PairedDevices.override = null;
      await mesh.stop();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
  });

  Future<void> pumpDevices(
    WidgetTester tester, {
    IncomingAgentAction? request,
    IncomingPermissionRequest? permissionRequest,
    Future<void> Function(bool allow)? onPermissionAnswered,
    Future<void> Function(IncomingAgentAction action, bool approve)? onAnswered,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: Scaffold(
          body: DevicesTab(
            mesh: mesh,
            peerRequest: request,
            onPeerRequestAnswered: onAnswered,
            permissionRequest: permissionRequest,
            onPermissionRequestAnswered: onPermissionAnswered,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpPermissions(WidgetTester tester) async {
    // Tall enough that every switch and Ask button is built without scrolling.
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(theme: NexusTheme.light(), home: PermissionsPage(mesh: mesh)),
    );
    await tester.pump();
    // Let the state-request dial time out to the unreachable test peer so no
    // timer is left pending when the test ends.
    await tester.pump(const Duration(milliseconds: 100));
  }

  group('the Permissions screen', () {
    testWidgets('a fresh pairing shows every switch off', (tester) async {
      await pumpPermissions(tester);

      expect(find.text('Kit'), findsOneWidget);
      expect(find.text('Control phone actions'), findsOneWidget);
      expect(find.text('Read the screen'), findsOneWidget);
      expect(find.text('Read files'), findsOneWidget);
      expect(find.text('Let Nexus answer here'), findsOneWidget);
      expect(find.text("Share this device's AI model"), findsOneWidget);
      for (final NexusPermission permission in NexusPermission.values) {
        final Switch toggle = tester.widget<Switch>(
          find.byKey(
            ValueKey<String>('permission-switch-phone-1-${permission.name}'),
          ),
        );
        expect(toggle.value, isFalse, reason: permission.name);
      }
      expect(
        find.byKey(const ValueKey<String>('permission-grants-empty-phone-1')),
        findsOneWidget,
      );
    });

    testWidgets('toggling a switch grants and revokes that device only', (
      tester,
    ) async {
      store.grantPermission('phone-1', NexusPermission.readFiles);
      await pumpPermissions(tester);

      final Finder readFilesSwitch = find.byKey(
        const ValueKey<String>('permission-switch-phone-1-readFiles'),
      );
      expect(tester.widget<Switch>(readFilesSwitch).value, isTrue);

      // Turn it off.
      await tester.tap(readFilesSwitch);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(mesh.hasPermission('phone-1', NexusPermission.readFiles), isFalse);

      // Turn on control actions; the store holds it for the next launch.
      await tester.tap(
        find.byKey(
          const ValueKey<String>('permission-switch-phone-1-controlActions'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        mesh.hasPermission('phone-1', NexusPermission.controlActions),
        isTrue,
      );
      expect(
        store.hasPermission('phone-1', NexusPermission.readFiles),
        isFalse,
      );
    });

    testWidgets('shows what the paired device granted and offers Ask for the rest', (
      tester,
    ) async {
      store.setPeerGrants('phone-1', <NexusPermission>[
        NexusPermission.controlActions,
      ]);
      await pumpPermissions(tester);

      expect(
        find.byKey(
          const ValueKey<String>(
            'permission-granted-phone-1-controlActions',
          ),
        ),
        findsOneWidget,
      );
      expect(find.text('Control phone actions'), findsWidgets);
      // Granted permissions have no Ask button; the others do, so a declined
      // request can be asked again from this screen.
      expect(
        find.byKey(
          const ValueKey<String>('permission-ask-phone-1-controlActions'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('permission-ask-phone-1-readFiles')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('permission-ask-phone-1-shareAiModel'),
        ),
        findsOneWidget,
      );
    });
  });

  group('the request card', () {
    testWidgets('says what it will allow and has Allow and Not now', (
      tester,
    ) async {
      final List<bool> answers = <bool>[];
      await pumpDevices(
        tester,
        permissionRequest: const IncomingPermissionRequest(
          id: 'req-1',
          from: 'phone-1',
          permissions: <NexusPermission>[NexusPermission.readFiles],
          reason: 'to read files for you',
        ),
        onPermissionAnswered: (bool allow) async => answers.add(allow),
      );

      expect(
        find.byKey(const ValueKey<String>('permission-request-card')),
        findsOneWidget,
      );
      expect(
        find.text('Allow Kit to read files on this device?'),
        findsOneWidget,
      );
      expect(find.textContaining('Browse, fetch, and manage files'), findsOneWidget);
      expect(find.text('Nothing happens until you allow it.'), findsOneWidget);
      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Not now'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('permission-request-allow')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('permission-request-not-now')),
      );
      await tester.pump();
      expect(answers, <bool>[true, false]);
    });

    testWidgets('a shell with no app above it cannot answer', (tester) async {
      await pumpDevices(
        tester,
        permissionRequest: const IncomingPermissionRequest(
          id: 'req-1',
          from: 'phone-1',
          permissions: <NexusPermission>[NexusPermission.readFiles],
        ),
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(
                const ValueKey<String>('permission-request-allow'),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(
                const ValueKey<String>('permission-request-not-now'),
              ),
            )
            .onPressed,
        isNull,
      );
    });
  });

  group('an action whose permission is missing', () {
    testWidgets('shows the friendly permission card, not Run it here', (
      tester,
    ) async {
      final List<bool> answers = <bool>[];
      await pumpDevices(
        tester,
        request: _incomingPermissionAction(
          trusted: true,
          permissionGranted: false,
        ),
        onAnswered: (IncomingAgentAction action, bool approve) async => answers.add(approve),
      );

      expect(
        find.byKey(const ValueKey<String>('permission-action-card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('peer-request-card')),
        findsNothing,
      );
      expect(
        find.text('Allow Kit to control phone actions on this device?'),
        findsOneWidget,
      );
      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Not now'), findsOneWidget);
      expect(find.text('Run it here'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('permission-allow')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('permission-not-now')),
      );
      await tester.pump();
      expect(answers, <bool>[true, false]);
    });

    testWidgets('a granted action keeps the existing action card', (
      tester,
    ) async {
      await pumpDevices(
        tester,
        request: _incomingPermissionAction(
          trusted: true,
          permissionGranted: true,
        ),
      );
      expect(
        find.byKey(const ValueKey<String>('peer-request-card')),
        findsOneWidget,
      );
      expect(find.text('Run it here'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('permission-action-card')),
        findsNothing,
      );
    });
  });

  testWidgets('Settings has a Permissions row that opens the screen', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: Scaffold(
          body: SettingsTab(
            darkMode: false,
            onDarkModeChanged: (bool _) {},
            mesh: mesh,
          ),
        ),
      ),
    );
    await tester.pump();

    final Finder row = find.byKey(kNexusPermissionsRow);
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(find.byType(PermissionsPage), findsOneWidget);
    expect(find.text('Permissions'), findsOneWidget);
  });
}
