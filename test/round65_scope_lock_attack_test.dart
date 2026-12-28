// Round 65: attack the Dart claim-file lock and the audit recheck edges.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/private_file.dart';

Future<String?> _appendMany(String statePath, int count) async {
  final NexusStore s = NexusStore(explicitPath: statePath);
  await s.load();
  String? warning;
  for (int i = 0; i < count; i++) {
    await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'yes');
    warning = s.scopeAuditWarning;
    if (warning != null) return warning;
  }
  return warning;
}

String _flutterBin() {
  final String root = Platform.environment['FLUTTER_ROOT'] ?? '';
  if (root.isNotEmpty) return '$root/bin/flutter';
  return 'flutter';
}

Future<ProcessResult> _runHelper(
  String statePath, {
  String mode = 'append',
  int count = 1,
  Map<String, String> extra = const <String, String>{},
}) async {
  final String out = '$statePath.round65-out';
  try {
    File(out).deleteSync();
  } catch (_) {}
  final ProcessResult r = await Process.run(
    _flutterBin(),
    <String>['test', 'test/round65_helper_test.dart', '--concurrency=1'],
    workingDirectory: Directory.current.path,
    environment: <String, String>{
      ...Platform.environment,
      'NEXUS_R65_STATE': statePath,
      'NEXUS_R65_CHILD_MODE': mode,
      'NEXUS_R65_APPEND_COUNT': '$count',
      'NEXUS_R65_OUT': out,
      ...extra,
    },
  );
  return ProcessResult(r.pid, r.exitCode, r.stdout, r.stderr);
}

Future<String> _helperWarning(ProcessResult r, String out) async {
  expect(r.exitCode, 0, reason: 'helper failed: ${r.stdout}\n${r.stderr}');
  return File(out).readAsStringSync().trim();
}

Future<Map<String, dynamic>> _anchors(NexusStore s) async {
  final File mirror = await s.scopeAuditMirrorFile();
  final File audit = await s.scopeAuditFile();
  final Map<String, dynamic> m =
      jsonDecode(mirror.readAsStringSync()) as Map<String, dynamic>;
  final Map<String, dynamic> state =
      jsonDecode(File(s.explicitPath!).readAsStringSync()) as Map<String, dynamic>;
  final Map<String, dynamic> a =
      ((state['settings'] as Map)['scopeAudit'] as Map).cast<String, dynamic>();
  return <String, dynamic>{
    'audit': audit.readAsLinesSync().where((String l) => l.trim().isNotEmpty).length,
    'mirror': m,
    'state': a,
  };
}

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_r65_dart_');
  });
  tearDown(() async {
    try {
      if (tmp.existsSync()) Process.runSync('chmod', <String>['-R', 'u+rwx', tmp.path]);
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

  test('stale dead claim is reclaimed; empty, unreadable and wrong claims fail closed', () async {
    final NexusStore s = await chainStore('claims');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final File claim = File('${lock.path}.claim');
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;

    // Stale claim left by a dead process.
    claim.writeAsStringSync('999999:old');
    Process.runSync('chmod', <String>['600', claim.path]);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
    expect(audit.readAsLinesSync().length, before + 1);
    expect(claim.existsSync(), isFalse);

    // Empty claim.
    claim.writeAsStringSync('');
    Process.runSync('chmod', <String>['600', claim.path]);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, anyOf(contains('empty'), contains('damaged')));
    expect(audit.readAsLinesSync().length, before + 1);
    claim.deleteSync();

    // Unreadable claim (chmod 000) and wrong mode.
    claim.writeAsStringSync('$pid:live');
    Process.runSync('chmod', <String>['000', claim.path]);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, anyOf(contains('unreadable'), contains('loose'), contains('could not')));
    expect(audit.readAsLinesSync().length, before + 1);
    Process.runSync('chmod', <String>['666', claim.path]);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, contains('loose'));
    Process.runSync('chmod', <String>['600', claim.path]);
    claim.deleteSync();

    // Symlink, hard link, FIFO and directory claims.
    final File victim = File('${tmp.path}/claim-victim');
    victim.writeAsStringSync('victim');
    Process.runSync('chmod', <String>['600', victim.path]);
    Link(claim.path).createSync(victim.path);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, contains('symbolic link'));
    expect(victim.readAsStringSync(), 'victim');
    claim.deleteSync();

    expect(Process.runSync('ln', <String>[victim.path, claim.path]).exitCode, 0);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, anyOf(contains('hard link'), contains('damaged'), contains('empty')));
    expect(victim.readAsStringSync(), 'victim');
    claim.deleteSync();

    expect(Process.runSync('mkfifo', <String>[claim.path]).exitCode, 0);
    final Stopwatch sw = Stopwatch()..start();
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(sw.elapsedMilliseconds, lessThan(2000), reason: 'FIFO claim must not block');
    expect(s.scopeAuditWarning, contains('not a regular file'));
    claim.deleteSync();

    Directory(claim.path).createSync();
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, contains('not a regular file'));
    Directory(claim.path).deleteSync();

    // Clean append works again and chain agrees.
    final String? warn = await Isolate.run(() => _appendMany(sp, 1));
    expect(warn, isNull, reason: warn);
    final NexusStore check = NexusStore(explicitPath: sp);
    await check.load();
    expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
    final Map<String, dynamic> a = await _anchors(check);
    final int n = a['audit'] as int;
    expect((a['mirror'] as Map)['count'], n);
    expect((a['state'] as Map)['count'], n);
    expect((a['mirror'] as Map)['head'], (a['state'] as Map)['head']);
  });

  test('lock file wrong mode, symlink, hard link, FIFO, directory and missing fail closed', () async {
    final NexusStore s = await chainStore('lockfile');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final String origMode = '600';

    Future<void> expectRefusal(String part) async {
      final NexusStore r = NexusStore(explicitPath: sp);
      await r.load();
      await r.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(r.scopeAuditWarning, anyOf(contains(part), contains('lock'), contains('missing')));
      expect(audit.readAsLinesSync().length, before);
    }

    Process.runSync('chmod', <String>['644', lock.path]);
    await expectRefusal('loose');
    Process.runSync('chmod', <String>['600', lock.path]);

    final File victim = File('${tmp.path}/lock-victim');
    victim.writeAsStringSync('keep');
    final String saved = lock.path; // save identity path only
    // Symlink lock.
    File(lock.path).deleteSync();
    Link(lock.path).createSync(victim.path);
    await expectRefusal('symbolic link');
    expect(victim.readAsStringSync(), 'keep');
    File(lock.path).deleteSync();

    // Hard link lock.
    expect(Process.runSync('ln', <String>[victim.path, lock.path]).exitCode, 0);
    await expectRefusal('hard link');
    expect(victim.readAsStringSync(), 'keep');
    File(lock.path).deleteSync();

    // FIFO lock.
    expect(Process.runSync('mkfifo', <String>[lock.path]).exitCode, 0);
    final Stopwatch sw = Stopwatch()..start();
    await expectRefusal('regular');
    expect(sw.elapsedMilliseconds, lessThan(2000), reason: 'FIFO lock must not block');
    File(lock.path).deleteSync();

    // Directory lock.
    Directory(lock.path).createSync();
    await expectRefusal('regular');
    Directory(lock.path).deleteSync();

    // Missing lock while audit active.
    await expectRefusal('missing');

    // Restore a private lock file and prove append works.
    File(saved).writeAsStringSync('');
    makePrivatePath(saved, mode: origMode);
    final String? warn = await Isolate.run(() => _appendMany(sp, 1));
    expect(warn, isNull, reason: warn);
  });

  test('10s boundary: claim released at 9.9s is taken, held past 10.1s is refused', () async {
    final NexusStore s = await chainStore('boundary');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final File claim = File('${lock.path}.claim');
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;

    // Holder releases just before 10s: waiter takes over.
    claim.writeAsStringSync('$pid:holder');
    Process.runSync('chmod', <String>['600', claim.path]);
    final Timer t = Timer(const Duration(milliseconds: 9900), () {
      try {
        if (claim.existsSync()) claim.deleteSync();
      } catch (_) {}
    });
    final Stopwatch sw = Stopwatch()..start();
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    t.cancel();
    expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
    expect(sw.elapsedMilliseconds, inInclusiveRange(8500, 10900));
    expect(audit.readAsLinesSync().length, before + 1);

    // A live unrelated process owns the PID in the claim: refused at about 10s.
    final Process sleeper = await Process.start('sleep', <String>['30']);
    claim.writeAsStringSync('${sleeper.pid}:reused');
    Process.runSync('chmod', <String>['600', claim.path]);
    final Stopwatch sw2 = Stopwatch()..start();
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    final int elapsed = sw2.elapsedMilliseconds;
    expect(s.scopeAuditWarning, anyOf(contains('Another Nexus process'), contains('claim')));
    expect(elapsed, inInclusiveRange(9000, 12000));
    expect(audit.readAsLinesSync().length, before + 1);
    sleeper.kill();
    await sleeper.exitCode;
    claim.deleteSync();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('folder deleted or replaced while a waiter polls refuses without a busy loop', () async {
    for (final String mode in <String>['delete', 'replace']) {
      final NexusStore s = await chainStore('folder_$mode');
      final File audit = await s.scopeAuditFile();
      final File lock = await s.scopeAuditLockFile();
      final File claim = File('${lock.path}.claim');
      final Directory dir = Directory(File(s.explicitPath!).parent.path);
      final String sp = s.explicitPath!;
      final int before = audit.readAsLinesSync().length;
      claim.writeAsStringSync('$pid:poll');
      Process.runSync('chmod', <String>['600', claim.path]);
      final String movedPath = '${tmp.path}/moved_$mode';
      final Future<String?> waiter = Isolate.run(() => _appendMany(sp, 1));
      await Future<void>.delayed(const Duration(milliseconds: 900));
      dir.renameSync(movedPath);
      if (mode == 'replace') {
        dir.createSync();
        File(lock.path).writeAsStringSync('');
        makePrivatePath(lock.path, mode: '600');
      }
      final Stopwatch sw = Stopwatch()..start();
      final String? warn = await waiter;
      expect(sw.elapsedMilliseconds, lessThan(4000), reason: 'waiter must not spin');
      expect(warn, anyOf(contains('removed or replaced'), contains('replaced'), contains('lock'), contains('missing')));
      if (mode == 'replace') {
        dir.deleteSync(recursive: true);
      }
      Directory(movedPath).renameSync(dir.path);
      expect(audit.readAsLinesSync().length, before);
    }
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('lock folder read-only refuses and leaves files unchanged', () async {
    final NexusStore s = await chainStore('readonly');
    final File audit = await s.scopeAuditFile();
    final Directory dir = Directory(File(s.explicitPath!).parent.path);
    final int before = audit.readAsLinesSync().length;
    Process.runSync('chmod', <String>['500', dir.path]);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    Process.runSync('chmod', <String>['700', dir.path]);
    expect(s.scopeAuditWarning, anyOf(contains('read-only'), contains('could not')));
    expect(audit.readAsLinesSync().length, before);
    await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
    expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
    expect(audit.readAsLinesSync().length, before + 1);
  });

  test('20 isolates append at once: audit, mirror and state agree', () async {
    final NexusStore s = await chainStore('many');
    final File audit = await s.scopeAuditFile();
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final List<String?> results = await Future.wait(<Future<String?>>[
      for (int i = 0; i < 20; i++) Isolate.run(() => _appendMany(sp, 1)),
    ]);
    expect(results.where((String? e) => e != null).toList(), isEmpty);
    expect(audit.readAsLinesSync().length, before + 20);
    final NexusStore check = NexusStore(explicitPath: sp);
    await check.load();
    expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
    final Map<String, dynamic> a = await _anchors(check);
    expect((a['mirror'] as Map)['count'], before + 20);
    expect((a['state'] as Map)['count'], before + 20);
    expect((a['state'] as Map)['head'], (a['mirror'] as Map)['head']);
    expect((a['state'] as Map)['seed'], (a['mirror'] as Map)['seed']);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('two helper processes and two isolates mixed keep one chain', () async {
    final NexusStore s = await chainStore('mixedprocs');
    final File audit = await s.scopeAuditFile();
    final File mirror = await s.scopeAuditMirrorFile();
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final String out1 = '$sp.round65-out1';
    final String out2 = '$sp.round65-out2';
    Future<ProcessResult> startChild(String out) => Process.run(
          _flutterBin(),
          <String>['test', 'test/round65_helper_test.dart', '--concurrency=1'],
          workingDirectory: Directory.current.path,
          environment: <String, String>{
            ...Platform.environment,
            'NEXUS_R65_STATE': sp,
            'NEXUS_R65_CHILD_MODE': 'append',
            'NEXUS_R65_APPEND_COUNT': '3',
            'NEXUS_R65_OUT': out,
          },
        );
    final Future<ProcessResult> c1 = startChild(out1);
    final Future<ProcessResult> c2 = startChild(out2);
    final List<String?> isolates = await Future.wait(<Future<String?>>[
      Isolate.run(() => _appendMany(sp, 2)),
      Isolate.run(() => _appendMany(sp, 2)),
    ]);
    for (final String? e in isolates) {
      if (e != null) {
        expect(e, anyOf(contains('Another Nexus process'), contains('lock')), reason: e);
      }
    }
    final List<ProcessResult> rs = await Future.wait(<Future<ProcessResult>>[c1, c2]);
    for (final ProcessResult r in rs) {
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    }
    final String o1 = File(out1).readAsStringSync().trim();
    final String o2 = File(out2).readAsStringSync().trim();
    for (final String o in <String>[o1, o2]) {
      expect(o, anyOf(equals('ok'), contains('Another Nexus process'), contains('lock')), reason: o);
    }
    // Whatever mix of successful appends and fail-closed refusals happened,
    // audit, mirror and state must agree and the chain must verify.
    final int lines = audit.readAsLinesSync().where((String l) => l.trim().isNotEmpty).length;
    expect(lines, greaterThanOrEqualTo(before));
    final NexusStore check = NexusStore(explicitPath: sp);
    await check.load();
    expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
    final Map<String, dynamic> m = jsonDecode(mirror.readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> st = jsonDecode(File(sp).readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> sa = ((st['settings'] as Map)['scopeAudit'] as Map).cast<String, dynamic>();
    expect(m['count'], lines);
    expect(sa['count'], lines);
    expect(sa['head'], m['head']);
    expect(sa['seed'], m['seed']);
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('holder killed with kill -9 leaves a stale claim that is reclaimed', () async {
    final NexusStore s = await chainStore('killed');
    final File audit = await s.scopeAuditFile();
    final File lock = await s.scopeAuditLockFile();
    final File claim = File('${lock.path}.claim');
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final Process child = await Process.start(
      _flutterBin(),
      <String>['test', 'test/round65_helper_test.dart', '--concurrency=1'],
      workingDirectory: Directory.current.path,
      environment: <String, String>{
        ...Platform.environment,
        'NEXUS_R65_STATE': sp,
        'NEXUS_R65_CHILD_MODE': 'append',
        'NEXUS_R65_APPEND_COUNT': '1',
        'NEXUS_R65_HOLD_AFTER_CLAIM_MS': '15000',
        'NEXUS_R65_OUT': '$sp.killed-out',
      },
    );
    int? holderPid;
    final Stopwatch sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 15000) {
      if (claim.existsSync()) {
        final String raw = claim.readAsStringSync().trim();
        final int? p = int.tryParse(raw.split(':').first);
        if (p != null && p > 1) {
          holderPid = p;
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(holderPid, isNotNull, reason: 'holder never created its claim');
    Process.killPid(holderPid!, ProcessSignal.sigkill);
    await child.exitCode.timeout(const Duration(seconds: 15), onTimeout: () {
      child.kill();
      return -1;
    });
    // Claim must still be there from the killed process.
    expect(claim.existsSync(), isTrue);
    final String? warn = await _appendMany(sp, 1);
    expect(warn, isNull, reason: warn);
    expect(audit.readAsLinesSync().length, before + 1);
    expect(claim.existsSync(), isFalse);
    final NexusStore check = NexusStore(explicitPath: sp);
    await check.load();
    expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('disk full while claiming refuses cleanly and leaves audit unchanged', () async {
    final NexusStore s = await chainStore('diskfull');
    final File audit = await s.scopeAuditFile();
    final String sp = s.explicitPath!;
    final int before = audit.readAsLinesSync().length;
    final ProcessResult r = await _runHelper(sp, extra: <String, String>{
      'NEXUS_R65_FAIL_CLAIM': 'enospc',
    });
    final String msg = await _helperWarning(r, '$sp.round65-out');
    expect(msg, anyOf(contains('No space'), contains('could not be created')), reason: msg);
    expect(audit.readAsLinesSync().length, before);
    final NexusStore check = NexusStore(explicitPath: sp);
    await check.load();
    expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('lock deleted or swapped after audit write blocks the anchor update', () async {
    for (final String action in <String>['delete', 'swap']) {
      final NexusStore s = await chainStore('lock_$action');
      final File audit = await s.scopeAuditFile();
      final File mirror = await s.scopeAuditMirrorFile();
      final File lock = await s.scopeAuditLockFile();
      final String sp = s.explicitPath!;
      final int before = audit.readAsLinesSync().length;
      final Map<String, dynamic> mBefore =
          jsonDecode(mirror.readAsStringSync()) as Map<String, dynamic>;
      final ProcessResult r = await _runHelper(sp, extra: <String, String>{
        'NEXUS_R65_LOCK_ACTION': action,
      });
      final String msg = await _helperWarning(r, '$sp.round65-out');
      expect(msg, anyOf(contains('deleted or replaced'), contains('replaced'), contains('lock')), reason: msg);
      expect(audit.readAsLinesSync().length, before + 1);
      expect(mirror.readAsStringSync(), jsonEncode(mBefore));
      final NexusStore check = NexusStore(explicitPath: sp);
      if (action == 'swap' && lock.existsSync()) {
        await check.load();
        expect(check.scopeAuditWarning, isNotNull);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 90)));
}
