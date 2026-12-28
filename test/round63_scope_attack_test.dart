// Round 63: Dart mirror variant, deleted lock and two-isolate append attacks.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';

Future<String?> _appendInIsolate(String statePath) async {
  final NexusStore s = NexusStore(explicitPath: statePath);
  await s.load();
  await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
  await s.save();
  return s.scopeAuditWarning;
}

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_r63_dart_');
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

  test('mirror loose mode, symlink, duplicate keys and deleted lock fail closed', () async {
    final NexusStore s = await chainStore('variants');
    final File audit = await s.scopeAuditFile();
    final File mirror = await s.scopeAuditMirrorFile();
    final File lock = await s.scopeAuditLockFile();
    final String statePath = s.explicitPath!;
    final String mirrorOrig = mirror.readAsStringSync();
    final int before = audit.readAsLinesSync().length;

    // Loose mode.
    Process.runSync('chmod', <String>['644', mirror.path]);
    final NexusStore r1 = NexusStore(explicitPath: statePath);
    await r1.load();
    expect(r1.scopeAuditWarning, anyOf(contains('loose'), contains('damaged')));
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Symlink.
    final File real = File('${mirror.path}.real');
    mirror.renameSync(real.path);
    Link(mirror.path).createSync(real.path);
    final NexusStore r2 = NexusStore(explicitPath: statePath);
    await r2.load();
    expect(r2.scopeAuditWarning, anyOf(contains('symbolic'), contains('damaged')));
    Link(mirror.path).deleteSync();
    real.renameSync(mirror.path);
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Hard link.
    final String hard = '${mirror.path}.hard';
    expect(Process.runSync('ln', <String>[mirror.path, hard]).exitCode, 0);
    final NexusStore rHard = NexusStore(explicitPath: statePath);
    await rHard.load();
    expect(rHard.scopeAuditWarning, anyOf(contains('hard link'), contains('damaged')));
    File(hard).deleteSync();

    // FIFO.
    mirror.deleteSync();
    expect(Process.runSync('mkfifo', <String>[mirror.path]).exitCode, 0);
    final NexusStore rFifo = NexusStore(explicitPath: statePath);
    await rFifo.load();
    expect(rFifo.scopeAuditWarning, anyOf(contains('regular file'), contains('could not be checked')));
    mirror.deleteSync();
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Wrong types in otherwise valid JSON.
    mirror.writeAsStringSync('{"seed":123,"head":[],"count":"x"}');
    Process.runSync('chmod', <String>['600', mirror.path]);
    final NexusStore rTypes = NexusStore(explicitPath: statePath);
    await rTypes.load();
    expect(rTypes.scopeAuditWarning, anyOf(contains('no valid seed'), contains('damaged')));
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Sparse file (valid prefix, grown with a hole).
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);
    final RandomAccessFile raf = mirror.openSync(mode: FileMode.append);
    raf.truncateSync(1024 * 1024);
    raf.closeSync();
    final NexusStore rSparse = NexusStore(explicitPath: statePath);
    await rSparse.load();
    expect(rSparse.scopeAuditWarning, anyOf(contains('sparse'), contains('damaged')));
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Duplicate keys.
    final Map<String, dynamic> m = jsonDecode(mirrorOrig) as Map<String, dynamic>;
    mirror.writeAsStringSync(
      '{"seed":${jsonEncode(m['seed'])},"seed":${jsonEncode(m['seed'])},'
      '"head":${jsonEncode(m['head'])},"count":${m['count']}}',
    );
    Process.runSync('chmod', <String>['600', mirror.path]);
    final NexusStore r3 = NexusStore(explicitPath: statePath);
    await r3.load();
    expect(r3.scopeAuditWarning, anyOf(contains('duplicate'), contains('damaged')));
    mirror.writeAsStringSync(mirrorOrig);
    Process.runSync('chmod', <String>['600', mirror.path]);

    // Lock deleted while audit active: append refused, unchanged.
    lock.deleteSync();
    final NexusStore r4 = NexusStore(explicitPath: statePath);
    await r4.load();
    await r4.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(r4.scopeAuditWarning, anyOf(contains('missing'), contains('lock')));
    expect(audit.readAsLinesSync().length, before);
  });

  test('two Dart isolates append at once: audit, mirror and state agree', () async {
    final NexusStore s = await chainStore('isolates');
    final File audit = await s.scopeAuditFile();
    final String statePath = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final List<String?> results = await Future.wait(<Future<String?>>[
      Isolate.run(() => _appendInIsolate(statePath)),
      Isolate.run(() => _appendInIsolate(statePath)),
    ]);
    final int ok = results.where((String? e) => e == null).length;
    final int refused = results.where((String? e) => e != null).length;
    expect(ok, 2, reason: '$results');
    expect(refused, 0, reason: '$results');
    expect(audit.readAsLinesSync().length, before + 2);
    final File mirror = await s.scopeAuditMirrorFile();
    final Map<String, dynamic> m =
        jsonDecode(mirror.readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> state =
        jsonDecode(File(statePath).readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> anchor =
        ((state['settings'] as Map)['scopeAudit'] as Map)
            .cast<String, dynamic>();
    expect(m['count'], before + 2);
    expect(anchor['count'], before + 2);
    expect(anchor['head'], m['head']);
    expect(anchor['seed'], m['seed']);
    final NexusStore finalStore = NexusStore(explicitPath: statePath);
    await finalStore.load();
    expect(finalStore.scopeAuditWarning, isNull);
  });

  test('two Dart isolates plus an external lock holder together fail closed', () async {
    final NexusStore s = await chainStore('mixed');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final String statePath = s.explicitPath!;
    final String stateBefore = File(statePath).readAsStringSync();
    final int before = audit.readAsLinesSync().length;
    final Process child = await Process.start('python3', <String>[
      '-c',
      'import fcntl,sys,time; f=open(sys.argv[1],"a+"); fcntl.lockf(f,fcntl.LOCK_EX); print("ready",flush=True); time.sleep(20)',
      lock.path,
    ]);
    await child.stdout.transform(utf8.decoder).first;
    try {
      final List<String?> results = await Future.wait(<Future<String?>>[
        Isolate.run(() => _appendInIsolate(statePath)),
        Isolate.run(() => _appendInIsolate(statePath)),
      ]);
      expect(results.where((String? e) => e != null).length, 2, reason: '$results');
      expect(results.every((String? e) => e!.contains('Another Nexus process') || e.contains('lock') || e.contains('read-only')), isTrue, reason: '$results');
      expect(audit.readAsLinesSync().length, before);
    } finally {
      child.kill();
      await child.exitCode;
    }
    final String? after = await Isolate.run(() => _appendInIsolate(statePath));
    expect(after, isNull);
    expect(audit.readAsLinesSync().length, before + 1);
    final NexusStore finalStore = NexusStore(explicitPath: statePath);
    await finalStore.load();
    expect(finalStore.scopeAuditWarning, isNull);
    expect(File(statePath).readAsStringSync(), isNot(stateBefore));
  });
}
