// Round 62: audit anchor mirror + real lock, and files-scope matrix on Dart.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/file_transfer_service.dart';

String _canonical(Object? value) {
  if (value is Map) {
    final List<String> keys = value.keys.map((Object? k) => k.toString()).toList()..sort();
    final StringBuffer out = StringBuffer('{');
    for (int i = 0; i < keys.length; i++) {
      if (i > 0) out.write(',');
      out.write(jsonEncode(keys[i]));
      out.write(':');
      out.write(_canonical(value[keys[i]]));
    }
    out.write('}');
    return out.toString();
  }
  if (value is List) return '[${value.map(_canonical).join(',')}]';
  return jsonEncode(value);
}

Future<String> _sha(String text) async {
  final digest = await Sha256().hash(utf8.encode(text));
  return digest.bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Future<List<String>> _makeChain(String seed, int count) async {
  String prev = seed;
  final List<String> out = <String>[];
  for (int i = 0; i < count; i++) {
    final Map<String, dynamic> body = <String, dynamic>{
      'prev': prev,
      'ts': DateTime.now().toUtc().toIso8601String(),
      'event': 'scope.changed',
      'deviceId': 'p1',
      'before': <String>[],
      'after': <String>['files'],
      'revision': i,
      'reason': 'rewritten',
    };
    final String seal = await _sha(_canonical(body));
    out.add(jsonEncode(<String, dynamic>{...body, 'hash': seal}));
    prev = seal;
  }
  return out;
}

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  setUp(() async {
    LinkTls.debugUsePlainHttp = true;
    tmp = await Directory.systemTemp.createTemp('nexus_r62_dart_');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<NexusStore> chainStore(String name) async {
    final NexusStore s = NexusStore(explicitPath: '${tmp.path}/$name/state.json');
    await s.save();
    await s.initDeviceScope('p1', pairingId: 'pid-$name');
    await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    await s.applyScopeChange('p1', <PairScope>[PairScope.files], source: 'yes');
    await s.save();
    expect(s.scopeAuditWarning, isNull);
    return s;
  }

  void setStateAnchor(String statePath, String seed, String head, int count) {
    final Map<String, dynamic> data =
        jsonDecode(File(statePath).readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> settings =
        (data['settings'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
    data['settings'] = settings;
    settings['scopeAudit'] = <String, dynamic>{
      'seed': seed,
      'head': head,
      'count': count,
    };
    File(statePath).writeAsStringSync(jsonEncode(data));
  }

  test('audit anchor mirror catches rewritten state+audit, one-sided edits, missing and truncated', () async {
    final NexusStore s = await chainStore('anchor');
    final File audit = await s.scopeAuditFile();
    final File mirror = await s.scopeAuditMirrorFile();
    final String statePath = s.explicitPath!;
    final String auditOrig = audit.readAsStringSync();
    final String mirrorOrig = mirror.readAsStringSync();
    final Map<String, dynamic> mirrorVal = jsonDecode(mirrorOrig) as Map<String, dynamic>;
    final String seed = mirrorVal['seed'] as String;
    final String head = mirrorVal['head'] as String;
    final int count = mirrorVal['count'] as int;

    // Rewrite both state and audit with a fresh, internally valid chain; the
    // mirror still holds the old anchor and catches it.
    final String newSeed = 'a' * 64;
    final List<String> newLines = await _makeChain(newSeed, 3);
    final Map<String, dynamic> last = jsonDecode(newLines.last) as Map<String, dynamic>;
    audit.writeAsStringSync('${newLines.join('\n')}\n');
    setStateAnchor(statePath, newSeed, last['hash'] as String, 3);
    final NexusStore r1 = NexusStore(explicitPath: statePath);
    await r1.load();
    expect(r1.scopeAuditWarning, contains('disagree'));
    await r1.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    expect(r1.scopeAuditWarning, contains('disagree'));
    expect(audit.readAsLinesSync().length, 3);

    // State only.
    audit.writeAsStringSync(auditOrig);
    mirror.writeAsStringSync(mirrorOrig);
    setStateAnchor(statePath, seed, 'b' * 64, count);
    final NexusStore r2 = NexusStore(explicitPath: statePath);
    await r2.load();
    expect(r2.scopeAuditWarning, contains('disagree'));

    // Mirror only.
    setStateAnchor(statePath, seed, head, count);
    mirror.writeAsStringSync(jsonEncode(<String, dynamic>{'seed': seed, 'head': 'c' * 64, 'count': count}));
    final NexusStore r3 = NexusStore(explicitPath: statePath);
    await r3.load();
    expect(r3.scopeAuditWarning, contains('disagree'));

    // Audit only (valid JSON but edited content).
    mirror.writeAsStringSync(mirrorOrig);
    audit.writeAsStringSync(auditOrig.replaceAll('scope.change', 'scope.forged'));
    final NexusStore r4 = NexusStore(explicitPath: statePath);
    await r4.load();
    expect(r4.scopeAuditWarning, contains('edited'));

    // Truncated mirror.
    audit.writeAsStringSync(auditOrig);
    mirror.writeAsStringSync('{');
    final NexusStore r5 = NexusStore(explicitPath: statePath);
    await r5.load();
    expect(r5.scopeAuditWarning, anyOf(contains('damaged'), contains('anchor')));

    // Delete mirror.
    mirror.deleteSync();
    final NexusStore r6 = NexusStore(explicitPath: statePath);
    await r6.load();
    expect(r6.scopeAuditWarning, contains('missing'));
    await r6.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    expect(audit.readAsLinesSync().length, 3);

    // Delete audit.
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);
    audit.deleteSync();
    final NexusStore r7 = NexusStore(explicitPath: statePath);
    await r7.load();
    expect(r7.scopeAuditWarning, contains('missing'));

    // Delete state seed while audit and mirror remain.
    audit.writeAsStringSync(auditOrig);
    final Map<String, dynamic> data =
        jsonDecode(File(statePath).readAsStringSync()) as Map<String, dynamic>;
    ((data['settings'] as Map)['scopeAudit'] as Map).clear();
    File(statePath).writeAsStringSync(jsonEncode(data));
    final NexusStore r8 = NexusStore(explicitPath: statePath);
    await r8.load();
    expect(r8.scopeAuditWarning, anyOf(contains('no audit seed'), contains('refused')));
  });

  test('valid-hash chain attacks: wrong seed, count, tail insert, forward file, symlink, hardlink, read-only', () async {
    final NexusStore s = await chainStore('chain');
    final File audit = await s.scopeAuditFile();
    final File mirror = await s.scopeAuditMirrorFile();
    final String statePath = s.explicitPath!;
    final String auditOrig = audit.readAsStringSync();
    final String mirrorOrig = mirror.readAsStringSync();
    final Map<String, dynamic> mv = jsonDecode(mirrorOrig) as Map<String, dynamic>;
    final String seed = mv['seed'] as String;
    final String head = mv['head'] as String;
    final int count = mv['count'] as int;

    // Valid hashes from a wrong seed.
    final List<String> foreign = await _makeChain('d' * 64, 3);
    audit.writeAsStringSync('${foreign.join('\n')}\n');
    final NexusStore r1 = NexusStore(explicitPath: statePath);
    await r1.load();
    expect(r1.scopeAuditWarning, contains('different device seed'));

    // Head matches but count/length does not.
    audit.writeAsStringSync(auditOrig);
    setStateAnchor(statePath, seed, head, 2);
    mirror.writeAsStringSync(jsonEncode(<String, dynamic>{'seed': seed, 'head': head, 'count': 2}));
    final NexusStore r2 = NexusStore(explicitPath: statePath);
    await r2.load();
    expect(r2.scopeAuditWarning, contains('lines but'));

    // Valid extra tail line with correct prev, without updating state/mirror.
    setStateAnchor(statePath, seed, head, count);
    mirror.writeAsStringSync(mirrorOrig);
    final Map<String, dynamic> body = <String, dynamic>{
      'prev': head,
      'ts': DateTime.now().toUtc().toIso8601String(),
      'event': 'scope.changed',
      'deviceId': 'p1',
      'before': <String>[],
      'after': <String>['chat'],
      'revision': 9,
      'reason': 'tail',
    };
    final String seal = await _sha(_canonical(body));
    audit.writeAsStringSync('${auditOrig.trim()}\n${jsonEncode(<String, dynamic>{...body, 'hash': seal})}\n');
    final NexusStore r3 = NexusStore(explicitPath: statePath);
    await r3.load();
    expect(r3.scopeAuditWarning, contains('lines but'));

    // Rolled-forward file from a later run moved back under older state+mirror.
    audit.writeAsStringSync(auditOrig);
    final NexusStore live = NexusStore(explicitPath: statePath);
    await live.load();
    await live.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    final String future = audit.readAsStringSync();
    audit.writeAsStringSync(future);
    setStateAnchor(statePath, seed, head, count);
    mirror.writeAsStringSync(mirrorOrig);
    final NexusStore r4 = NexusStore(explicitPath: statePath);
    await r4.load();
    expect(r4.scopeAuditWarning, contains('lines but'));

    // Planted symlink at the audit path.
    audit.writeAsStringSync(auditOrig);
    final File real = File('${audit.path}.real');
    audit.renameSync(real.path);
    Link(audit.path).createSync(real.path);
    final NexusStore r5 = NexusStore(explicitPath: statePath);
    await r5.load();
    expect(r5.scopeAuditWarning, anyOf(contains('symbolic link'), contains('symbolic')));
    Link(audit.path).deleteSync();
    real.renameSync(audit.path);

    // Planted hard link at the audit path.
    final String hard = '${audit.path}.hard';
    expect(Process.runSync('ln', <String>[audit.path, hard]).exitCode, 0);
    final NexusStore r6 = NexusStore(explicitPath: statePath);
    await r6.load();
    expect(r6.scopeAuditWarning, contains('hard link'));
    File(hard).deleteSync();

    // Read-only audit folder: append is refused, unchanged.
    final int before = audit.readAsLinesSync().length;
    final NexusStore ro = NexusStore(explicitPath: statePath);
    await ro.load();
    expect(ro.scopeAuditWarning, isNull);
    expect(Process.runSync('chmod', <String>['500', audit.parent.path]).exitCode, 0);
    await ro.applyScopeChange('p1', <PairScope>[PairScope.modelFiles], source: 'yes');
    expect(Process.runSync('chmod', <String>['700', audit.parent.path]).exitCode, 0);
    expect(audit.readAsLinesSync().length, before);
    expect(ro.scopeAuditWarning, anyOf(contains('read-only'), contains('could not'), contains('denied')));
  });

  test('audit lock held by another process refuses append with plain words', () async {
    final NexusStore s = await chainStore('lock');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final int before = audit.readAsLinesSync().length;
    final Process child = await Process.start('python3', <String>[
      '-c',
      'import fcntl,sys,time; f=open(sys.argv[1],"a+"); fcntl.lockf(f,fcntl.LOCK_EX); print("ready",flush=True); time.sleep(20)',
      lock.path,
    ]);
    await child.stdout.transform(utf8.decoder).first;
    try {
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(s.scopeAuditWarning, anyOf(contains('Another Nexus process'), contains('lock')));
      expect(audit.readAsLinesSync().length, before);
    } finally {
      child.kill();
      await child.exitCode;
    }
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, isNull);
    expect(audit.readAsLinesSync().length, before + 1);
  });

  test('Dart file link refuses every scope set without files and plain refusal on revoke/re-pair', () async {
    final NexusStore receiverStore = NexusStore(explicitPath: '${tmp.path}/recv/state.json')..pairingEnabled = true;
    final NexusStore senderStore = NexusStore(explicitPath: '${tmp.path}/send/state.json')..pairingEnabled = true;
    await receiverStore.save();
    await senderStore.save();
    await receiverStore.initDeviceScope('device-b', pairingId: 'rpid');
    await senderStore.initDeviceScope('device-a', pairingId: 'spid');
    final Directory out = Directory('${tmp.path}/received')..createSync(recursive: true);
    final FileTransferService receiver = FileTransferService(
      port: 0,
      token: 'token-a',
      directory: () async => out,
    );
    receiver.peerNameLookup = (String id) => id == 'device-b' ? 'Phone' : null;
    receiver.peerFilesAllowed = (String id) =>
        receiverStore.hasScopedPermission(id, NexusPermission.readFiles);
    try {
      await receiver.start();
      final HttpClient client = HttpClient();
      Future<HttpClientResponse> upload() async {
        final HttpClientRequest req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${receiver.boundPort}/nexus/file'),
        );
        req.headers.set('x-nexus-device', 'device-b');
        req.headers.set('x-nexus-name', 'Phone');
        req.headers.set('x-nexus-nonce', 'n');
        req.headers.set('x-nexus-signature', 'sig');
        req.headers.set('x-nexus-filename', 'a.txt');
        req.headers.set('x-nexus-size', '2');
        req.contentLength = 2;
        req.add(<int>[65, 66]);
        return req.close();
      }

      // Every combination of the six scopes: without files it must refuse
      // before checking anything else; with files it passes the scope gate.
      for (int mask = 0; mask < 64; mask++) {
        final List<PairScope> scopes = <PairScope>[];
        for (int i = 0; i < PairScope.values.length; i++) {
          if (mask & (1 << i) != 0) scopes.add(PairScope.values[i]);
        }
        await receiverStore.applyScopeChange('device-b', scopes, source: 'yes');
        final HttpClientResponse res = await upload();
        final String body = await res.transform(utf8.decoder).join();
        if (scopes.contains(PairScope.files)) {
          expect(res.statusCode, isNot(403), reason: 'files granted mask=$mask body=$body');
        } else {
          expect(res.statusCode, 403, reason: 'mask=$mask body=$body');
          expect(body, contains('not allowed yet'));
          expect(body, contains('files'));
        }
      }

      // Grant only on the sender's side: receiver denies -> 403.
      await receiverStore.applyScopeChange('device-b', <PairScope>[], source: 'yes');
      await senderStore.applyScopeChange('device-a', <PairScope>[PairScope.files], source: 'yes');
      final HttpClientResponse senderOnly = await upload();
      expect(senderOnly.statusCode, 403);
      expect(await senderOnly.transform(utf8.decoder).join(), contains('not allowed yet'));

      // Grant only on the receiver's side: scope gate passes, signature check
      // still refuses the invalid signature (401, not 403).
      await receiverStore.applyScopeChange('device-b', <PairScope>[PairScope.files], source: 'yes');
      await senderStore.applyScopeChange('device-a', <PairScope>[], source: 'yes');
      final HttpClientResponse receiverOnly = await upload();
      expect(receiverOnly.statusCode, 401);
      client.close(force: true);
    } finally {
      await receiver.stop();
    }
  });
}
