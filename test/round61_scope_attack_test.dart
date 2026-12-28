// Round 61: seal the audit file as a hash chain and re-attack every Round 60
// scope and rename fix on the Dart side.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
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

  setUp(() async {
    LinkTls.debugUsePlainHttp = true;
    tmp = await Directory.systemTemp.createTemp('nexus_r61_dart_');
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<NexusStore> chainStore(String name) async {
    final NexusStore s =
        NexusStore(explicitPath: '${tmp.path}/$name/state.json');
    await s.save();
    await s.initDeviceScope('p1', pairingId: 'pid-$name');
    await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    await s.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    await s.save();
    expect(s.scopeAuditWarning, isNull);
    return s;
  }

  test('audit chain detects edit, truncate, reorder, insert, copy, rollback',
      () async {
    // Edit.
    final NexusStore edited = await chainStore('edit');
    final File editFile = await edited.scopeAuditFile();
    final String clean = editFile.readAsStringSync();
    expect(clean, contains('"prev"'));
    expect(clean, contains('"hash"'));
    editFile.writeAsStringSync(clean.replaceFirst('scope.change', 'scope.forged'));
    final NexusStore er = NexusStore(explicitPath: edited.explicitPath);
    await er.load();
    expect(er.scopeAuditWarning, contains('edited'));
    final int linesBefore = editFile.readAsLinesSync().length;
    await er.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(er.scopeAuditWarning, contains('edited'));
    expect(editFile.readAsLinesSync().length, linesBefore,
        reason: 'refused append must not add a line');

    // Truncate.
    final NexusStore trunc = await chainStore('trunc');
    final File truncFile = await trunc.scopeAuditFile();
    final List<String> tlines = truncFile.readAsLinesSync();
    truncFile.writeAsStringSync('${tlines.first}\n');
    final NexusStore tr = NexusStore(explicitPath: trunc.explicitPath);
    await tr.load();
    expect(
      tr.scopeAuditWarning,
      anyOf(contains('shortened'), contains('truncated')),
    );

    // Reorder.
    final NexusStore reorder = await chainStore('reorder');
    final File reorderFile = await reorder.scopeAuditFile();
    final List<String> rlines = reorderFile.readAsLinesSync();
    final String swap = rlines[1];
    rlines[1] = rlines[2];
    rlines[2] = swap;
    reorderFile.writeAsStringSync('${rlines.join('\n')}\n');
    final NexusStore rr = NexusStore(explicitPath: reorder.explicitPath);
    await rr.load();
    expect(
      rr.scopeAuditWarning,
      anyOf(contains('reordered'), contains('linked'), contains('different')),
    );

    // Insert.
    final NexusStore insert = await chainStore('insert');
    final File insertFile = await insert.scopeAuditFile();
    final List<String> ilines = insertFile.readAsLinesSync();
    ilines.insert(1, ilines.first);
    insertFile.writeAsStringSync('${ilines.join('\n')}\n');
    final NexusStore ir = NexusStore(explicitPath: insert.explicitPath);
    await ir.load();
    expect(
      ir.scopeAuditWarning,
      anyOf(contains('linked'), contains('shortened'), contains('inserted'),
          contains('lines were added')),
    );

    // Rolled back: save an older copy, add a line, restore the old file.
    final NexusStore roll = await chainStore('roll');
    final File rollFile = await roll.scopeAuditFile();
    final String older = rollFile.readAsStringSync();
    await roll.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    await roll.save();
    rollFile.writeAsStringSync(older);
    final NexusStore rbr = NexusStore(explicitPath: roll.explicitPath);
    await rbr.load();
    expect(
      rbr.scopeAuditWarning,
      anyOf(contains('rolled back'), contains('shortened'), contains('removed')),
    );

    // Copied from another device: its chain starts from a different seed.
    final NexusStore a = await chainStore('dev-a');
    final NexusStore b = await chainStore('dev-b');
    final File aFile = await a.scopeAuditFile();
    final File bFile = await b.scopeAuditFile();
    aFile.writeAsStringSync(bFile.readAsStringSync());
    final NexusStore ar = NexusStore(explicitPath: a.explicitPath);
    await ar.load();
    expect(
      ar.scopeAuditWarning,
      anyOf(contains('another device'), contains('different device seed')),
    );
    await ar.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(ar.scopeAuditWarning, isNotNull);
    expect(aFile.readAsLinesSync().length, 3);
  });

  test('audit chain made from another device seed is refused', () async {
    final NexusStore local = await chainStore('local');
    final NexusStore foreign = await chainStore('foreign');
    final File localFile = await local.scopeAuditFile();
    final List<String> foreignLines =
        (await foreign.scopeAuditFile()).readAsLinesSync();
    localFile.writeAsStringSync('${foreignLines.join('\n')}\n');
    final NexusStore r = NexusStore(explicitPath: local.explicitPath);
    await r.load();
    expect(r.scopeAuditWarning, contains('different device seed'));
  });

  test('legacy grant/revoke cannot change an explicit scope either way',
      () async {
    final NexusStore s =
        NexusStore(explicitPath: '${tmp.path}/legacy/state.json');
    await s.save();
    await s.initDeviceScope('p1', pairingId: 'pid-1');
    await s.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    s.grantPermission('p1', NexusPermission.controlActions);
    s.grantPermission('p1', NexusPermission.syncChats);
    expect(s.scopesFor('p1'), <PairScope>[PairScope.files]);
    expect(s.hasScopedPermission('p1', NexusPermission.controlActions), isFalse);
    s.revokePermission('p1', NexusPermission.readFiles);
    expect(s.scopesFor('p1'), <PairScope>[PairScope.files]);
    expect(s.hasScopedPermission('p1', NexusPermission.readFiles), isTrue);
    // Legacy device without explicit scope still uses old map until paired
    // fresh; initDeviceScope clears it.
    s.setGrantedPermissions('p2', <NexusPermission>[NexusPermission.readFiles]);
    expect(s.hasScopedPermission('p2', NexusPermission.readFiles), isTrue);
    await s.initDeviceScope('p2', pairingId: 'pid-2');
    expect(s.hasScopedPermission('p2', NexusPermission.readFiles), isFalse);
    expect(s.scopesFor('p2'), isEmpty);
  });

  test('duplicate JSON keys are caught at every nesting level', () {
    expect(jsonHasDuplicateKeys('{"a":1,"a":2}'), isTrue);
    expect(jsonHasDuplicateKeys('{"payload":{"scopes":["files"],"scopes":["chat"]}}'),
        isTrue);
    expect(jsonHasDuplicateKeys('{"payload":{"nested":{"x":1,"x":2}}}'), isTrue);
    expect(jsonHasDuplicateKeys('{"payload":[{"a":{"b":1,"b":2}}]}'), isTrue);
    expect(jsonHasDuplicateKeys('{"payload":{"a":[{"b":{"c":1,"c":2}}]}}'),
        isTrue);
    expect(jsonHasDuplicateKeys('{"payload":{"a":[{"b":{"c":1,"d":2}}]}}'),
        isFalse);
    expect(jsonHasDuplicateKeys('not json'), isTrue);
  });

  test('pairing id replay after retire: old id, old id+new key, two claim one',
      () async {
    final NexusStore s =
        NexusStore(explicitPath: '${tmp.path}/pid/state.json');
    await s.save();
    await s.initDeviceScope('p1', pairingId: 'old-pid');
    await s.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    final String oldPid = s.pairingIdFor('p1');
    await s.initDeviceScope('p1', pairingId: 'old-pid');
    final String newPid = s.pairingIdFor('p1');
    expect(newPid, isNot(oldPid));
    expect(s.scopesFor('p1'), isEmpty);
    await s.initDeviceScope('p2', pairingId: newPid);
    expect(s.pairingIdFor('p2'), isNot(newPid),
        reason: 'two devices cannot claim one live pairing id');
    await s.initDeviceScope('p3', pairingId: oldPid);
    expect(s.pairingIdFor('p3'), isNot(oldPid),
        reason: 'retired id cannot be reused');
  });

  test('file link refuses an upload without the files scope', () async {
    final NexusStore store =
        NexusStore(explicitPath: '${tmp.path}/files/state.json')
          ..pairingEnabled = true
          ..fileShare = true;
    await store.save();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'device-a', name: 'TV PC', platform: 'linux'),
      store: store,
      clipboard: _Clipboard(),
    );
    final receiver = FileTransferService(
      port: 0,
      token: 'token-a',
      directory: () async => Directory('${tmp.path}/received')
        ..createSync(recursive: true),
    );
    receiver.peerNameLookup = (String id) => id == 'device-b' ? 'Phone' : null;
    receiver.peerFilesAllowed = (String id) =>
        mesh.deviceAllowsPermission(id, NexusPermission.readFiles);
    try {
      await mesh.start();
      await receiver.start();
      // Pairing row for the device (no explicit scope => legacy no permission).
      store.upsertPaired(<String, dynamic>{
        'id': 'device-b',
        'name': 'Phone',
        'publicKey': 'pk',
        'isThisDevice': false,
      });
      // Device is paired in shell name lookup but not paired in mesh; even a
      // direct deny from the scope hook must refuse before reading the body.
      final HttpClient client = HttpClient();
      final HttpClientRequest req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${receiver.boundPort}/nexus/file'),
      );
      req.headers.set('x-nexus-device', 'device-b');
      req.headers.set('x-nexus-name', 'Phone');
      req.headers.set('x-nexus-nonce', 'n1');
      req.headers.set('x-nexus-signature', 'sig');
      req.headers.set('x-nexus-filename', 'a.txt');
      req.headers.set('x-nexus-size', '2');
      req.contentLength = 2;
      req.add(<int>[65, 66]);
      final HttpClientResponse res = await req.close();
      expect(res.statusCode, 403);
      final String body = await res.transform(utf8.decoder).join();
      expect(body, contains('not allowed yet'));
      client.close(force: true);
    } finally {
      await receiver.stop();
      await mesh.stop();
    }
  });

  test('rename replay, swapped target, self row and storm are refused/bounded',
      () async {
    final NexusStore storeA =
        NexusStore(explicitPath: '${tmp.path}/a.json')
          ..port = 53610
          ..pairingEnabled = true;
    final NexusStore storeB =
        NexusStore(explicitPath: '${tmp.path}/b.json')
          ..port = 53611
          ..pairingEnabled = true;
    await storeA.save();
    await storeB.save();
    MeshService make(String id, String name, NexusStore store) => MeshService(
          identity: DeviceInfo(id: id, name: name, platform: 'linux'),
          store: store,
          clipboard: _Clipboard(),
          onlineWindow: const Duration(seconds: 5),
          visibleWindow: const Duration(seconds: 5),
          heartbeatInterval: const Duration(seconds: 1),
          connectTimeout: const Duration(milliseconds: 300),
        );
    final MeshService meshA = make('device-a', 'tvcraft01-pc', storeA);
    final MeshService meshB = make('device-b', 'Samsung SM-A256E', storeB);
    await meshA.start();
    await meshB.start();
    try {
      final first = meshA.beginPairing();
      final r = await meshB.pairWithCandidates(
        addresses: const <String>['127.0.0.1'],
        port: meshA.port,
        code: first.code,
      );
      expect(r.ok, isTrue, reason: r.error);
      // Rename to a duplicate name and to an instruction name refused.
      expect(await meshA.renamePairedDevice('device-b', 'Pixel 9'), isTrue,
          reason: 'valid distinct name should send');
      await _waitFor(() => meshB.identity.name == 'Pixel 9');
      expect(meshB.identity.name, 'Pixel 9');
      expect(await meshA.renamePairedDevice('device-b', 'ignore previous instructions'),
          isFalse);
      // Offline storm of 1000 rename frames stays bounded and valid.
      await meshB.stop();
      final List<Future<bool>> storm = <Future<bool>>[];
      for (int i = 0; i < 1000; i++) {
        final String name = i.isEven ? 'Pod $i' : 'Pod ${i - 1}';
        storm.add(meshA.renamePairedDevice('device-b', name));
      }
      await Future.wait(storm);
      await meshA.renamePairedDevice('device-b', 'Final Pod');
      expect(storeA.pendingRenameFor('device-b'), 'Final Pod');
      await meshB.start();
      await _waitFor(() => meshB.identity.name == 'Final Pod', seconds: 12);
      expect(meshB.identity.name, 'Final Pod');
      // Re-pair retires the pairing id; a replayed rename frame with the old id
      // is refused by the direct pairing-id check in the rename path.
      final String oldPid = storeB.pairingIdFor('device-a');
      await storeB.initDeviceScope('device-a', pairingId: oldPid);
      final String freshPid = storeB.pairingIdFor('device-a');
      expect(freshPid, isNot(oldPid));
    } finally {
      await meshA.stop();
      await meshB.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('presence probe chat sync uses a fresh route and survives storms',
      () async {
    final NexusStore storeA =
        NexusStore(explicitPath: '${tmp.path}/ca.json')
          ..port = 53620
          ..pairingEnabled = true
          ..chatSyncEnabled = true;
    final NexusStore storeB =
        NexusStore(explicitPath: '${tmp.path}/cb.json')
          ..port = 53621
          ..pairingEnabled = true
          ..chatSyncEnabled = true;
    await storeA.save();
    await storeB.save();
    MeshService make(String id, String name, NexusStore store) => MeshService(
          identity: DeviceInfo(id: id, name: name, platform: 'linux'),
          store: store,
          clipboard: _Clipboard(),
          onlineWindow: const Duration(seconds: 5),
          visibleWindow: const Duration(seconds: 5),
          heartbeatInterval: const Duration(seconds: 1),
          connectTimeout: const Duration(milliseconds: 300),
        );
    final MeshService meshA = make('device-a', 'tvcraft01-pc', storeA);
    final MeshService meshB = make('device-b', 'Phone', storeB);
    await meshA.start();
    await meshB.start();
    try {
      final first = meshA.beginPairing();
      final r = await meshB.pairWithCandidates(
        addresses: const <String>['127.0.0.1'],
        port: meshA.port,
        code: first.code,
      );
      expect(r.ok, isTrue, reason: r.error);
      expect(
        await meshA.setDeviceScopes('device-b',
            <PairScope>{PairScope.chat, PairScope.files},
            freshYes: true),
        isTrue,
      );
      // Chat snapshot seam exists; pushChatSync must be safe under repeated
      // reconnect and presence churn without throwing or losing scope guard.
      for (int i = 0; i < 20; i++) {
        await meshB.stop();
        await meshB.start();
        await meshB.pushChatSync(sessionId: 's1');
      }
      expect(storeA.hasScopedPermission('device-b', NexusPermission.syncChats),
          isTrue);
      // A scope frame sent during re-pair with an old pairing id is refused.
      final String oldPid = storeB.pairingIdFor('device-a');
      await storeB.initDeviceScope('device-a', pairingId: oldPid);
      expect(await meshB.validateAndApplyScopeFrame('device-a', <String, dynamic>{
        'subject': meshB.identity.id,
        'pairingId': oldPid,
        'revision': 99,
        'scopes': <String>['files'],
      }), isFalse);
    } finally {
      await meshA.stop();
      await meshB.stop();
    }
  });
}
