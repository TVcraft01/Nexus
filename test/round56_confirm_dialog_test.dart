// Round 56 Job 1: widget tests for the confirmation prompt itself.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/assistant_view.dart';
import 'package:nexus/ui/device_executor.dart';
import 'package:nexus/ui/theme.dart';

class _PromptExecutor extends DeviceExecutor {
  final List<AgentRequest> runs = <AgentRequest>[];

  @override
  Future<ActionResult> run(AgentRequest request) async {
    runs.add(request);
    return const ActionResult(true, 'Done.');
  }
}

/// A mesh with one paired peer and no open sockets, so the confirmation card
/// is rendered exactly as the assistant view renders it in the app.
class _PromptMesh extends MeshService {
  _PromptMesh({required NexusStore store, required this.peer})
    : super(
        identity: DeviceInfo(
          id: 'this-device',
          name: 'This Device',
          platform: 'linux',
        ),
        store: store,
      );

  final PairedDevice peer;

  @override
  List<PairedDevice> get pairedDevices => <PairedDevice>[peer];
}

AgentRequest _request(
  String id, {
  String action = 'media.play',
  Map<String, dynamic> args = const <String, dynamic>{},
}) => AgentRequest(
  requestId: id,
  target: 'this-device',
  action: action,
  arguments: args,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late NexusStore store;
  late QueryLog log;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('nexus-r56-confirm-');
    QueryLog.directoryOverride = tmp;
    QueryLog.flushDelay = const Duration(milliseconds: 5);
    log = QueryLog.i;
    log.resetForTest();
    store = NexusStore(explicitPath: '${tmp.path}/store.json');
  });

  tearDown(() async {
    QueryLog.i.resetForTest();
    QueryLog.directoryOverride = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Widget tree(_PromptMesh mesh, _PromptExecutor executor) => MaterialApp(
    theme: buildNexusTheme(),
    home: Scaffold(body: AssistantView(mesh: mesh, executor: executor)),
  );

  Future<_PromptExecutor> pumpPrompt(
    WidgetTester tester,
    _PromptMesh mesh,
  ) async {
    final executor = _PromptExecutor();
    await tester.pumpWidget(tree(mesh, executor));
    await tester.pump();
    return executor;
  }

  Future<void> refresh(WidgetTester tester, _PromptMesh mesh, _PromptExecutor executor) async {
    await tester.pumpWidget(tree(mesh, executor));
    await tester.pump();
  }

  testWidgets('prompt shows the real peer target name and sanitized action', (
    tester,
  ) async {
    final mesh = _PromptMesh(
      store: store,
      peer: PairedDevice(
        id: 'peer-1',
        name: 'Kitchen Phone',
        platform: 'android',
        address: '127.0.0.1',
        port: 1,
        pairingSecret: 's',
      ),
    );
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('a', action: 'clipboard.write', args: <String, dynamic>{
        'text': 'Secret\u202e text\u200b',
      }),
    };
    await pumpPrompt(tester, mesh);
    expect(find.text('Kitchen Phone wants to: Copy "Secret text"'), findsOneWidget);
    expect(find.text('Approve'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);
  });

  testWidgets('long, look-alike unicode and truncated names show the same safe name', (
    tester,
  ) async {
    final longName = '  Kitchen Phone \u202e${'very-long-device-name ' * 8}  ';
    final mesh = _PromptMesh(
      store: store,
      peer: PairedDevice(id: 'peer-1', name: longName, platform: 'android', address: '127.0.0.1', port: 1, pairingSecret: 's'),
    );
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('a'),
    };
    await pumpPrompt(tester, mesh);
    final title = tester.widget<Text>(
      find.byWidgetPredicate(
        (w) => w is Text && (w.data ?? '').contains('wants to:') && (w.data ?? '').startsWith('Kitchen Phone'),
      ),
    );
    final text = title.data!;
    expect(text.contains('\u202e'), isFalse);
    expect(text.contains('\u200b'), isFalse);
    expect(text.contains('  '), isFalse);
    expect(text.contains('…'), isTrue);
    expect(text, startsWith('Kitchen Phone '));
    // The title line is not merged with a second request or prompt.
    expect(find.textContaining('wants to:'), findsOneWidget);
  });

  testWidgets('two requests at once do not merge into one prompt', (
    tester,
  ) async {
    final mesh = _PromptMesh(
      store: store,
      peer: PairedDevice(id: 'peer-1', name: 'Kitchen Phone', platform: 'android', address: '127.0.0.1', port: 1, pairingSecret: 's'),
    );
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('first', action: 'media.play'),
    };
    final executor = await pumpPrompt(tester, mesh);
    expect(find.text('Kitchen Phone wants to: Play music'), findsOneWidget);
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('second', action: 'media.pause'),
    };
    await refresh(tester, mesh, executor);
    expect(find.text('Kitchen Phone wants to: Pause music'), findsOneWidget);
    expect(find.text('Kitchen Phone wants to: Play music'), findsNothing);
    expect(find.text('Approve'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);
  });

  testWidgets('a prompt replaced by a peer request cannot approve the new one', (
    tester,
  ) async {
    final mesh = _PromptMesh(
      store: store,
      peer: PairedDevice(id: 'peer-1', name: 'Kitchen Phone', platform: 'android', address: '127.0.0.1', port: 1, pairingSecret: 's'),
    );
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('old', action: 'media.play'),
    };
    final executor = await pumpPrompt(tester, mesh);
    final oldApprove = tester
        .widget<FilledButton>(
          find.ancestor(of: find.text('Approve'), matching: find.byType(FilledButton)),
        )
        .onPressed!;
    // The peer request replaces the card before the old Approve is handled.
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('new', action: 'media.pause'),
    };
    await refresh(tester, mesh, executor);
    oldApprove();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(executor.runs, isEmpty, reason: 'stale prompt must not run the new request');
    expect(find.text('Kitchen Phone wants to: Pause music'), findsOneWidget);
    expect(find.text('That request was replaced. Nothing was done.'), findsOneWidget);
    expect(mesh.isCurrentIncomingAgentRequest('peer-1', 'new'), isTrue);
    expect(mesh.isCurrentIncomingAgentRequest('peer-1', 'old'), isFalse);
    expect(
      mesh.dismissIncomingAgentRequest(from: 'peer-1', requestId: 'old'),
      isFalse,
    );
    expect(mesh.isCurrentIncomingAgentRequest('peer-1', 'new'), isTrue);
  });

  testWidgets('approving the exact current prompt runs it once and clears it', (
    tester,
  ) async {
    final mesh = _PromptMesh(
      store: store,
      peer: PairedDevice(id: 'peer-1', name: 'Kitchen Phone', platform: 'android', address: '127.0.0.1', port: 1, pairingSecret: 's'),
    );
    mesh.lastIncomingAgentRequest = <String, dynamic>{
      'from': 'peer-1',
      'request': _request('exact', action: 'media.play'),
    };
    final executor = await pumpPrompt(tester, mesh);
    await tester.tap(find.text('Approve'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(executor.runs.length, 1);
    expect(executor.runs.single.requestId, 'exact');
    expect(mesh.lastIncomingAgentRequest, isNull);
  });
}
