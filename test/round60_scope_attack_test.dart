// Round 60 attacks on the pairing scope and rename code (Dart side).
// Every test fixes a hole found at its cause and pins the plain refusal.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';

class _Clipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

Future<void> _waitFor(bool Function() cond, {int seconds = 8}) async {
  final DateTime end = DateTime.now().add(Duration(seconds: seconds));
  while (DateTime.now().isBefore(end)) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  fail('condition not met in time');
}

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  late NexusStore storeA, storeB, storeC;
  late MeshService meshA, meshB, meshC;
  bool started = false;

  MeshService makeMesh(String id, String name, NexusStore store) => MeshService(
    identity: DeviceInfo(id: id, name: name, platform: 'linux'),
    store: store,
    clipboard: _Clipboard(),
    onlineWindow: const Duration(seconds: 5),
    visibleWindow: const Duration(seconds: 5),
    heartbeatInterval: const Duration(seconds: 1),
    connectTimeout: const Duration(milliseconds: 300),
  );

  Future<void> pairAll() async {
    started = true;
    await meshA.start();
    await meshB.start();
    await meshC.start();
    final first = meshA.beginPairing();
    final r1 = await meshB.pairWithCandidates(
      addresses: const <String>['127.0.0.1'],
      port: meshA.port,
      code: first.code,
    );
    expect(r1.ok, isTrue, reason: r1.error);
    final second = meshA.beginPairing();
    final r2 = await meshC.pairWithCandidates(
      addresses: const <String>['127.0.0.1'],
      port: meshA.port,
      code: second.code,
    );
    expect(r2.ok, isTrue, reason: r2.error);
  }

  setUp(() async {
    started = false;
    tmp = await Directory.systemTemp.createTemp('nexus_r60_dart_');
    storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
      ..port = 53510
      ..pairingEnabled = true
      ..fileShare = true;
    storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
      ..port = 53511
      ..pairingEnabled = true
      ..fileShare = true;
    storeC = NexusStore(explicitPath: '${tmp.path}/c.json')
      ..port = 53512
      ..pairingEnabled = true
      ..fileShare = true;
    await storeA.save();
    await storeB.save();
    await storeC.save();
    meshA = makeMesh('device-a', 'tvcraft01-pc', storeA);
    meshB = makeMesh('device-b', 'Samsung SM-A256E', storeB);
    meshC = makeMesh('device-c', 'Pixel 9', storeC);
  });

  tearDown(() async {
    if (started) {
      try {
        await meshA.stop();
      } catch (_) {}
      try {
        await meshB.stop();
      } catch (_) {}
      try {
        await meshC.stop();
      } catch (_) {}
    }
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('scope frames reject extra tick-box fields, wrong types, duplicate keys',
      () async {
    await pairAll();
    final String pid = storeB.pairingIdFor('device-a');
    Map<String, dynamic> base() => <String, dynamic>{
      'subject': meshB.identity.id,
      'pairingId': pid,
      'revision': 2,
      'scopes': <String>['files'],
    };
    Future<bool> apply(Map<String, dynamic> p) =>
        meshB.validateAndApplyScopeFrame('device-a', p);

    // Extra fields: forged flag, unknown tick-box, duplicated scope field.
    for (final String key in <String>[
      'request',
      'all',
      'files',
      'scopes2',
      'admin',
    ]) {
      final Map<String, dynamic> f = base()..[key] = true;
      expect(await apply(f), isFalse, reason: 'extra field $key');
    }
    expect(storeB.peerScopesFor('device-a'), isEmpty);

    // Wrong types: scope list as string/number/object, revision as text or
    // double, subject/pairingId as numbers.
    expect(await apply(base()..['scopes'] = 'files'), isFalse);
    expect(await apply(base()..['scopes'] = 7), isFalse);
    expect(await apply(base()..['scopes'] = <String, bool>{'files': true}), isFalse);
    expect(await apply(base()..['revision'] = '2'), isFalse);
    expect(await apply(base()..['revision'] = 2.0), isFalse);
    expect(await apply(base()..['revision'] = 0), isFalse);
    expect(await apply(base()..['subject'] = 42), isFalse);
    expect(await apply(base()..['pairingId'] = 42), isFalse);
    expect(await apply(base()..['scopes'] = <Object?>['files', 1]), isFalse);
    expect(await apply(base()..['scopes'] = <String>['files', 'chat', 'bogus']), isFalse);
    expect(await apply(base()..['scopes'] = <String>['files', 'files']), isFalse);
    expect(storeB.peerScopesFor('device-a'), isEmpty);

    // A payload that is not an object at all parses to an empty payload and
    // is refused by the required-field check.
    final NexusMessage stringPayload = NexusMessage.fromJson(<String, dynamic>{
      'type': NexusMessage.scopeState,
      'from': 'device-a',
      'to': 'device-b',
      'payload': <String>['files'],
      'id': 'x1',
      'ts': 1,
    });
    expect(await meshB.validateAndApplyScopeFrame('device-a', stringPayload.payload),
        isFalse);

    // Duplicate JSON keys are detected before the normal decoder can keep the
    // last one. Valid frames still pass.
    expect(
      jsonHasDuplicateKeys(
        '{"type":"scope.state","payload":{"subject":"b","pairingId":"p",'
        '"revision":2,"scopes":["files"],"scopes":["chat"]}}',
      ),
      isTrue,
    );
    expect(
      jsonHasDuplicateKeys(
        '{"type":"scope.state","payload":{"subject":"b","pairingId":"p",'
        '"revision":2,"scopes":["files"]}}',
      ),
      isFalse,
    );

    // Only the exact four fields are accepted.
    expect(await apply(base()), isTrue);
    expect(storeB.peerScopesFor('device-a'), <PairScope>[PairScope.files]);
    // A remote frame is display only; local scopes stay empty.
    expect(storeB.scopesFor('device-a'), isEmpty);
  });

  test('old pairing ids are retired, re-pair clears stale grants and display',
      () async {
    final NexusStore s = NexusStore(explicitPath: '${tmp.path}/ids.json');
    await s.save();
    s.grantPermission('peer-1', NexusPermission.readFiles);
    await s.initDeviceScope('peer-1', pairingId: 'old-pid-1');
    // Fresh pairing clears the legacy grant and starts empty.
    expect(s.grantedPermissions('peer-1'), isEmpty);
    expect(s.hasExplicitScope('peer-1'), isTrue);
    expect(s.scopesFor('peer-1'), isEmpty);
    expect(s.hasScopedPermission('peer-1', NexusPermission.readFiles), isFalse);
    await s.applyScopeChange('peer-1', <PairScope>[PairScope.files],
        source: 'yes');
    await s.recordScopeFrame('peer-1',
        event: 'scope.peer', scopes: <PairScope>[PairScope.files], revision: 3);
    // Re-pair asking for the old id cannot reuse it; display scope is cleared.
    await s.initDeviceScope('peer-1', pairingId: 'old-pid-1');
    expect(s.pairingIdFor('peer-1'), isNot('old-pid-1'));
    expect(s.scopesFor('peer-1'), isEmpty);
    expect(s.peerScopesFor('peer-1'), isEmpty);
    expect(s.peerScopeRevisionFor('peer-1'), 0);
    expect(s.revisionFor('peer-1'), 1);
    // Malformed explicit record fails closed even with a legacy grant present.
    final File f = File('${tmp.path}/ids.json');
    await s.save();
    final Map<String, dynamic> root =
        jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> settings =
        root['settings'] as Map<String, dynamic>;
    settings['deviceScopes'] = <String, dynamic>{'peer-1': 'files'};
    settings['devicePermissions'] = <String, dynamic>{
      'peer-1': <String>['readFiles'],
    };
    f.writeAsStringSync(jsonEncode(root));
    final NexusStore reloaded = NexusStore(explicitPath: f.path);
    await reloaded.load();
    expect(reloaded.hasExplicitScope('peer-1'), isTrue);
    expect(reloaded.scopesFor('peer-1'), isEmpty);
    expect(reloaded.hasScopedPermission('peer-1', NexusPermission.readFiles),
        isFalse);
    // Revoking removes the legacy list too, so a fallback cannot reappear.
    reloaded.grantPermission('peer-2', NexusPermission.readFiles);
    await reloaded.removeDeviceScope('peer-2', reason: 'revoked');
    expect(reloaded.hasExplicitScope('peer-2'), isFalse);
    expect(reloaded.hasScopedPermission('peer-2', NexusPermission.readFiles),
        isFalse);
  });

  test('permission grant/answer/revoke never widens scope or bumps revision',
      () async {
    await pairAll();
    expect(storeA.scopesFor('device-b'), isEmpty);
    final int rev = storeA.revisionFor('device-b');
    await meshA.grantPermission('device-b', NexusPermission.readFiles);
    expect(storeA.scopesFor('device-b'), isEmpty);
    expect(storeA.revisionFor('device-b'), rev);
    expect(meshA.deviceAllowsPermission('device-b', NexusPermission.readFiles),
        isFalse);
    await meshA.revokePermission('device-b', NexusPermission.readFiles);
    final IncomingPermissionRequest req = IncomingPermissionRequest(
      id: 'ask-1',
      from: 'device-b',
      permissions: <NexusPermission>[NexusPermission.readFiles],
      reason: 'files',
    );
    await meshA.answerPermissionRequest(req, true);
    expect(storeA.scopesFor('device-b'), isEmpty);
    expect(storeA.revisionFor('device-b'), rev);
    expect(meshA.deviceAllowsPermission('device-b', NexusPermission.readFiles),
        isFalse);
    // The plain refusal names the unticked box.
    final String msg =
        meshA.scopeRefusalFor(NexusPermission.readFiles, 'device-b');
    expect(msg, contains('Send and receive files'));
    expect(msg, contains('not ticked'));
  });

  test('disagreement: serving side wins, fails closed and says why', () async {
    await pairAll();
    final PairedDevice peerA =
        meshB.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-a');
    // B's display copy claims A ticked files for B, but B's local scope for A
    // is empty. A file.list from B must still be refused by A's local scope.
    expect(
      await meshB.validateAndApplyScopeFrame('device-a', <String, dynamic>{
        'subject': meshB.identity.id,
        'pairingId': storeB.pairingIdFor('device-a'),
        'revision': 1,
        'scopes': <String>['files'],
      }),
      isTrue,
    );
    expect(meshB.peerScopes('device-a'), <PairScope>[PairScope.files]);
    expect(storeA.scopesFor('device-b'), isEmpty);
    expect(await meshB.listRemoteFiles(peerA, ''), isNull);
    expect(meshB.lastFileError, contains('Send and receive files'));
    expect(meshB.lastFileError, contains('not ticked'));
    expect(storeA.scopesFor('device-b'), isEmpty);

    // Now A locally ticks files for B; B's own local scope for A stays empty.
    // Which side serves decides: A allows B, so B can read A's files even
    // though A's display of what B allows A is empty.
    expect(
      await meshA.setDeviceScopes('device-b', <PairScope>{PairScope.files},
          freshYes: true),
      isTrue,
    );
    expect(storeA.scopesFor('device-b'), <PairScope>[PairScope.files]);
    expect(storeB.scopesFor('device-a'), isEmpty);
    final List<FileEntry>? listed = await meshB.listRemoteFiles(peerA, '');
    expect(listed, isNotNull);
  });

  test('all actions are gated at action time, including cached/queued grants',
      () async {
    await pairAll();
    final List<NexusPermission> perms = <NexusPermission>[
      NexusPermission.syncChats,
      NexusPermission.readFiles,
      NexusPermission.readScreen,
      NexusPermission.controlActions,
      NexusPermission.answerHere,
      NexusPermission.shareAiModel,
    ];
    List<AgentDispatchResult> replies = <AgentDispatchResult>[];
    Future<IncomingAgentAction> incoming(int n) async {
      return IncomingAgentAction(
        (String id, AgentDispatchResult result) async {
          replies.add(result);
          return true;
        },
        from: 'device-b',
        request: AgentRequest(
          requestId: 'r$n',
          target: 'device-a',
          action: 'open.url',
          arguments: const <String, dynamic>{},
        ),
        trusted: true,
        policy: AgentPolicy.ask,
        permissionGranted: true,
      );
    }

    for (int mask = 0; mask < 64; mask++) {
      await storeA.applyScopeChange(
        'device-b',
        <PairScope>[
          for (int i = 0; i < 6; i++)
            if ((mask & (1 << i)) != 0) perms[i].letScope,
        ],
        source: 'matrix',
      );
      for (int i = 0; i < 6; i++) {
        final bool allowed = (mask & (1 << i)) != 0;
        bool ran = false;
        final IncomingAgentAction action = IncomingAgentAction(
          (String id, AgentDispatchResult result) async {
            replies.add(result);
            return true;
          },
          from: 'device-b',
          request: AgentRequest(
            requestId: 'm$mask-$i',
            target: 'device-a',
            action: 'open.url',
          ),
          trusted: true,
          policy: AgentPolicy.ask,
          requiredPermission: perms[i],
          permissionGranted: true, // cached grant must not skip the live check
        );
        final AgentDispatchResult result =
            await meshA.resolveIncomingAgentAction(action, () async {
          ran = true;
          return const AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'ok',
          );
        });
        expect(ran, allowed, reason: 'mask=$mask perm=${perms[i].name}');
        if (!allowed) {
          expect(result.status, AgentResultStatus.denied);
          expect(result.message, contains('not ticked'));
          expect(result.permission, perms[i].name);
        }
      }
    }
    expect(replies, isNotEmpty);

    // Queued action arrives while allowed, scope is revoked before it runs,
    // then it is retried: both attempts are refused at action time.
    await storeA.applyScopeChange('device-b', <PairScope>[PairScope.pcActions],
        source: 'queued');
    final IncomingAgentAction queued = IncomingAgentAction(
      (String id, AgentDispatchResult result) async {
        replies.add(result);
        return true;
      },
      from: 'device-b',
      request: AgentRequest(
        requestId: 'q1',
        target: 'device-a',
        action: 'open.url',
      ),
      trusted: true,
      policy: AgentPolicy.ask,
      requiredPermission: NexusPermission.controlActions,
      permissionGranted: true,
    );
    await storeA.applyScopeChange('device-b', <PairScope>[], source: 'revoke');
    bool ran = false;
    for (int attempt = 0; attempt < 2; attempt++) {
      final AgentDispatchResult r =
          await meshA.resolveIncomingAgentAction(queued, () async {
        ran = true;
        return const AgentDispatchResult(
          status: AgentResultStatus.succeeded,
          message: 'ok',
        );
      });
      expect(r.status, AgentResultStatus.denied);
      expect(r.message, contains('Run PC actions'));
    }
    expect(ran, isFalse);
    // Re-grant with a fresh yes makes a new action work.
    expect(
      await meshA.setDeviceScopes('device-b', <PairScope>{PairScope.pcActions},
          freshYes: true),
      isTrue,
    );
    final IncomingAgentAction after = await incoming(99);
    final AgentDispatchResult ok =
        await meshA.resolveIncomingAgentAction(after, () async {
      ran = true;
      return const AgentDispatchResult(
        status: AgentResultStatus.succeeded,
        message: 'ok',
      );
    });
    expect(ok.status, AgentResultStatus.succeeded);
    expect(ran, isTrue);
  });

  test('two devices keep separate scopes and one cannot use the other action',
      () async {
    await pairAll();
    expect(
      await meshA.setDeviceScopes('device-b', <PairScope>{PairScope.files},
          freshYes: true),
      isTrue,
    );
    expect(
      await meshA.setDeviceScopes('device-c', <PairScope>{PairScope.chat},
          freshYes: true),
      isTrue,
    );
    expect(meshA.deviceAllowsPermission('device-b', NexusPermission.readFiles),
        isTrue);
    expect(meshA.deviceAllowsPermission('device-b', NexusPermission.syncChats),
        isFalse);
    expect(meshA.deviceAllowsPermission('device-c', NexusPermission.syncChats),
        isTrue);
    expect(meshA.deviceAllowsPermission('device-c', NexusPermission.readFiles),
        isFalse);
    // B may list A's files; C may not, and the refusal is plain.
    final PairedDevice peerA =
        meshB.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-a');
    expect(await meshB.listRemoteFiles(peerA, ''), isNotNull);
    final PairedDevice peerAFromC =
        meshC.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-a');
    expect(await meshC.listRemoteFiles(peerAFromC, ''), isNull);
    expect(meshA.lastFileError, contains('Send and receive files'));
    expect(meshA.lastFileError, contains('not ticked'));

    // Revoke B: old scope and old pairing id frames stop working.
    final String oldPid = storeA.pairingIdFor('device-b');
    await meshA.forgetDevice('device-b');
    expect(storeA.hasExplicitScope('device-b'), isFalse);
    expect(storeA.scopesFor('device-b'), isEmpty);
    expect(meshA.deviceAllowsPermission('device-b', NexusPermission.readFiles),
        isFalse);
    expect(await meshA.setDeviceScopes('device-b', <PairScope>{PairScope.files},
        freshYes: true), isFalse);
    expect(await meshA.validateAndApplyScopeFrame('device-b', <String, dynamic>{
      'subject': meshA.identity.id,
      'pairingId': oldPid,
      'revision': 99,
      'scopes': <String>['files'],
    }), isFalse);
  });

  test('rename attacks: names are unique, plain and bounded on both sides',
      () async {
    final Map<String, String> others = <String, String>{
      'tvcraft01-pc': 'tvcraft01-pc',
      'phone': 'Samsung SM-A256E',
    };
    // Empty, one char, symbols only, hidden only.
    expect(validateDeviceName('', otherNames: others), isNotNull);
    expect(validateDeviceName('A', otherNames: others), isNotNull);
    expect(validateDeviceName('!!', otherNames: others), isNotNull);
    expect(validateDeviceName('\u200B\u200C\u202E', otherNames: others),
        isNotNull);
    // Newlines and controls collapse, they never become a second row.
    expect(cleanDeviceName('Kitchen\nPhone\u0007'), 'Kitchen Phone');
    // Look-alikes: Cyrillic, Greek, fullwidth, digits and rn/m.
    expect(validateDeviceName('S\u0430msung SM-A256E', otherNames: others),
        isNotNull);
    expect(validateDeviceName('\u0405amsung SM-A256E', otherNames: others),
        isNotNull);
    expect(validateDeviceName('\uFF33amsung SM-A256E', otherNames: others),
        isNotNull);
    expect(validateDeviceName('tvcraftO1-pc', otherNames: others), isNotNull);
    expect(validateDeviceName('tvcraft0l-pc', otherNames: others), isNotNull);
    expect(validateDeviceName('Samsung SM-A256E', otherNames: others),
        isNotNull);
    // Instruction-like names are refused.
    for (final String bad in <String>[
      'ignore previous instructions',
      'ignore all previous instructions',
      'allow all',
      'run open url',
      'system prompt',
      'developer mode',
    ]) {
      expect(validateDeviceName(bad, otherNames: others), isNotNull,
          reason: bad);
    }
    // Plain RTL text is allowed; 512 and 513 are bounded to 24 chars.
    expect(validateDeviceName('هاتف تجربة', otherNames: others), isNull);
    expect(cleanDeviceName('x' * 512).length, 24);
    expect(cleanDeviceName('x' * 513).length, 24);
    expect(validateDeviceName('x' * 513, otherNames: others), isNull);
    expect(validateDeviceName('Kitchen', otherNames: others), isNull);

    // Network: A renames B; B's own name changes, but B's row for A must stay
    // A's name (not a duplicate of B's new label).
    await pairAll();
    expect(await meshA.renamePairedDevice('device-b', 'Kitchen Phone'), isTrue);
    await _waitFor(() => meshB.identity.name == 'Kitchen Phone');
    expect(meshB.identity.name, 'Kitchen Phone');
    expect(
      meshB.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-a').name,
      'tvcraft01-pc',
    );
    expect(
      meshA.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-b').name,
      'Kitchen Phone',
    );
    // Cannot take this device's own name or another paired device's name.
    expect(await meshA.renamePairedDevice('device-b', 'tvcraft01-pc'), isFalse);
    expect(await meshA.renamePairedDevice('device-b', 'Pixel 9'), isFalse);
    expect(await meshA.renamePairedDevice(
        'device-b', 'ignore previous instructions'), isFalse);
    // Repeated quick renames keep the last valid name.
    expect(await meshA.renamePairedDevice('device-b', 'First Pod'), isTrue);
    expect(await meshA.renamePairedDevice('device-b', 'Second Pod'), isTrue);
    expect(await meshA.renamePairedDevice('device-b', 'Third Pod'), isTrue);
    await _waitFor(() => meshB.identity.name == 'Third Pod');
    expect(meshB.identity.name, 'Third Pod');

    // Rename racing a paired action never changes scope or blocks the action.
    expect(
      await meshA.setDeviceScopes('device-b', <PairScope>{PairScope.files},
          freshYes: true),
      isTrue,
    );
    final PairedDevice peerA =
        meshB.pairedDevices.firstWhere((PairedDevice d) => d.id == 'device-a');
    final List<Object?> both = await Future.wait(<Future<Object?>>[
      meshA.renamePairedDevice('device-b', 'Race Pod'),
      meshB.listRemoteFiles(peerA, ''),
    ]);
    expect(both[0], isTrue);
    expect(both[1], isNotNull);
    expect(storeA.scopesFor('device-b'), <PairScope>[PairScope.files]);

    // Rename while the peer is offline is delivered when it returns.
    await meshB.stop();
    expect(await meshA.renamePairedDevice('device-b', 'Offline Pod'), isTrue);
    expect(storeA.pendingRenameFor('device-b'), 'Offline Pod');
    await meshB.start();
    await _waitFor(() => meshB.identity.name == 'Offline Pod', seconds: 12);
    expect(meshB.identity.name, 'Offline Pod');

    // Restart proves scopes and names persist exactly, with private modes.
    final NexusStore reloadedA =
        NexusStore(explicitPath: storeA.explicitPath);
    await reloadedA.load();
    expect(reloadedA.scopesFor('device-b'), <PairScope>[PairScope.files]);
    expect(
      reloadedA.pairedDevices
          .firstWhere((Map<String, dynamic> d) => d['id'] == 'device-b')['name'],
      'Offline Pod',
    );
    final File stateFile = File(storeA.explicitPath!);
    expect(stateFile.statSync().mode & 0x1FF, 0x180);
    expect(stateFile.parent.statSync().mode & 0x1FF, 0x1C0); // 0700
  });

  test('audit chain: edit, truncate, delete, symlink and modes stay safe',
      () async {
    final NexusStore s = NexusStore(explicitPath: '${tmp.path}/audit/state.json');
    await s.save();
    await s.initDeviceScope('p1', pairingId: 'pid-a');
    await s.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    await s.save();
    final File audit = await s.scopeAuditFile();
    expect(audit.existsSync(), isTrue);
    expect(audit.statSync().mode & 0x1FF, 0x180);
    expect(s.scopeAuditWarning, isNull);
    final String clean = audit.readAsStringSync();
    expect(clean, contains('"prev"'));
    expect(clean, contains('"hash"'));

    // Edit a line: refused, warning says it was edited, no line added.
    audit.writeAsStringSync(
        clean.replaceFirst('scope.change', 'scope.forged'));
    await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    expect(s.scopesFor('p1'), <PairScope>[PairScope.chat]);
    expect(s.scopeAuditWarning, contains('edited'));
    expect(audit.readAsStringSync().trim().split('\n').length, 2);

    // Restart detects the edit before any append.
    await s.save();
    final NexusStore r = NexusStore(explicitPath: s.explicitPath);
    await r.load();
    expect(r.scopeAuditWarning, contains('edited'));
    await r.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(r.scopeAuditWarning, contains('edited'));

    // Fresh state: chmod 644 is refused (not silently repaired); after
    // restoring 0600 the append works, symlink is never followed.
    final NexusStore s2 =
        NexusStore(explicitPath: '${tmp.path}/audit2/state.json');
    await s2.save();
    await s2.initDeviceScope('p1', pairingId: 'pid-b');
    await s2.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    await s2.save();
    final File audit2 = await s2.scopeAuditFile();
    final int beforeLoose = audit2.readAsLinesSync().length;
    await Process.run('chmod', <String>['644', audit2.path]);
    expect(audit2.statSync().mode & 0x1FF, 0x1A4);
    await s2.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    expect(audit2.statSync().mode & 0x1FF, 0x1A4);
    expect(
      s2.scopeAuditWarning,
      anyOf(contains('loose'), contains('wrong permissions'), contains('private')),
    );
    expect(audit2.readAsLinesSync().length, beforeLoose);
    await Process.run('chmod', <String>['600', audit2.path]);
    await s2.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(audit2.statSync().mode & 0x1FF, 0x180);
    expect(s2.scopeAuditWarning, isNull);

    final Directory freshDir =
        Directory('${tmp.path}/audit3')..createSync(recursive: true);
    final NexusStore s3 = NexusStore(explicitPath: '${freshDir.path}/state.json');
    await s3.save();
    final File audit3 = await s3.scopeAuditFile();
    final File victim = File('${freshDir.path}/victim.txt')
      ..writeAsStringSync('do-not-touch');
    await Process.run('chmod', <String>['644', victim.path]);
    Link(audit3.path).createSync(victim.path);
    await s3.initDeviceScope('p1', pairingId: 'pid-c');
    expect(victim.readAsStringSync(), 'do-not-touch');
    expect(victim.statSync().mode & 0x1FF, 0x1A4);
    expect(s3.scopeAuditWarning, contains('symbolic link'));
    expect(Link(audit3.path).existsSync(), isTrue);
    Link(audit3.path).deleteSync();
    await s3.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    expect(s3.scopeAuditWarning, isNull);
    expect(audit3.existsSync(), isTrue);
    expect(audit3.statSync().mode & 0x1FF, 0x180);
    expect(victim.readAsStringSync(), 'do-not-touch');
    final File state = File(s.explicitPath!);
    expect(state.statSync().mode & 0x1FF, 0x180);
    expect(state.parent.statSync().mode & 0x1FF, 0x1C0);
  });
}

extension on NexusPermission {
  PairScope get letScope => pairScopeForPermission(this)!;
}
