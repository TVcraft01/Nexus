// Round 66: attack the Dart audit lock claim and the audit journal / anchors.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/private_file.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';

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

Future<Process> _startHelper(
  String statePath,
  String out, {
  String mode = 'append',
  Map<String, String> extra = const <String, String>{},
}) async {
  try {
    File(out).deleteSync();
  } catch (_) {}
  return Process.start(
    _flutterBin(),
    <String>['test', 'test/round66_helper_test.dart', '--concurrency=1'],
    workingDirectory: Directory.current.path,
    environment: <String, String>{
      ...Platform.environment,
      'NEXUS_R66_CHILD_MODE': mode,
      'NEXUS_R66_STATE': statePath,
      'NEXUS_R66_OUT': out,
      ...extra,
    },
  );
}

Future<String> _runHelper(
  String statePath,
  String out, {
  String mode = 'append',
  Map<String, String> extra = const <String, String>{},
}) async {
  final Process p = await _startHelper(statePath, out, mode: mode, extra: extra);
  final StringBuffer stdout = StringBuffer();
  final StringBuffer stderr = StringBuffer();
  p.stdout.transform(utf8.decoder).listen(stdout.write);
  p.stderr.transform(utf8.decoder).listen(stderr.write);
  final int code = await p.exitCode.timeout(const Duration(seconds: 40));
  expect(code, 0, reason: 'helper failed: $stdout\n$stderr');
  final File f = File(out);
  expect(f.existsSync(), isTrue, reason: 'helper wrote no result: $stdout\n$stderr');
  final String raw = f.readAsStringSync();
  return raw.startsWith('warn:') ? raw.substring(5) : raw;
}

Map<String, dynamic> _anchorOfState(String statePath) {
  final Map<String, dynamic> state =
      jsonDecode(File(statePath).readAsStringSync()) as Map<String, dynamic>;
  final Map<String, dynamic> settings =
      (state['settings'] as Map).cast<String, dynamic>();
  final Map<String, dynamic> audit =
      (settings['scopeAudit'] as Map).cast<String, dynamic>();
  return <String, dynamic>{
    'seed': audit['seed'],
    'head': audit['head'],
    'count': audit['count'],
  };
}

int _lineCount(File audit) => audit
    .readAsLinesSync()
    .length;

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_r66_dart_');
  });
  tearDown(() async {
    try {
      if (tmp.existsSync()) {
        Process.runSync('chmod', <String>['-R', 'u+rwx', tmp.path]);
      }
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
    expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
    return s;
  }

  group('Job 1: audit lock claim', () {
    test('two isolates and two processes claim at the same moment', () async {
      final NexusStore s = await chainStore('same_moment');
      final File audit = await s.scopeAuditFile();
      final String sp = s.explicitPath!;
      final int before = _lineCount(audit);
      final String out1 = '${tmp.path}/out1';
      final String out2 = '${tmp.path}/out2';
      final Future<String> h1 = _runHelper(sp, out1);
      final Future<String> h2 = _runHelper(sp, out2);
      final Future<String?> i1 = Isolate.run(() => _appendMany(sp, 1));
      final Future<String?> i2 = Isolate.run(() => _appendMany(sp, 1));
      final List<Object?> results = await Future.wait<Object?>(<Future<Object?>>[
        h1,
        h2,
        i1,
        i2,
      ]);
      expect(results[0], 'ok', reason: '${results[0]}');
      expect(results[1], 'ok', reason: '${results[1]}');
      expect(results[2], isNull);
      expect(results[3], isNull);
      expect(_lineCount(audit), before + 4);
      final NexusStore check = NexusStore(explicitPath: sp);
      await check.load();
      expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
      expect(_anchorOfState(sp)['count'], before + 4);
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('stale claim naming a live unrelated PID with a reused PID start time is reclaimed', () async {
      final NexusStore s = await chainStore('pid_reuse');
      final File audit = await s.scopeAuditFile();
      final File lock = await s.scopeAuditLockFile();
      final File claim = File('${lock.path}.claim');
      final int before = _lineCount(audit);

      final Process sleeper = await Process.start('sleep', <String>['30']);
      // Modern token, but the start time is from an older process that used
      // this PID before it was reused by the unrelated sleep process.
      claim.writeAsStringSync('${sleeper.pid}:1:1700000000000000:deadbeef');
      makePrivatePath(claim.path, mode: '600');
      final Stopwatch sw = Stopwatch()..start();
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(sw.elapsedMilliseconds, lessThan(3000));
      expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
      expect(claim.existsSync(), isFalse);
      expect(_lineCount(audit), before + 1);
      sleeper.kill();
      await sleeper.exitCode;
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('interrupted empty claim, symlink, FIFO, directory and other-account claim fail closed', () async {
      final NexusStore s = await chainStore('claim_types');
      final File audit = await s.scopeAuditFile();
      final File lock = await s.scopeAuditLockFile();
      final File claim = File('${lock.path}.claim');
      final String sp = s.explicitPath!;
      final int before = _lineCount(audit);

      // Interrupted claim: exclusive create happened, token write did not.
      claim.writeAsStringSync('');
      makePrivatePath(claim.path, mode: '600');
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(s.scopeAuditWarning, anyOf(contains('empty'), contains('damaged')));
      expect(_lineCount(audit), before);
      claim.deleteSync();

      final File victim = File('${tmp.path}/claim-victim');
      victim.writeAsStringSync('victim');
      makePrivatePath(victim.path, mode: '600');

      Link(claim.path).createSync(victim.path);
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(s.scopeAuditWarning, contains('symbolic link'));
      expect(victim.readAsStringSync(), 'victim');
      claim.deleteSync();

      expect(Process.runSync('mkfifo', <String>[claim.path]).exitCode, 0);
      final Stopwatch sw = Stopwatch()..start();
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(sw.elapsedMilliseconds, lessThan(2000));
      expect(s.scopeAuditWarning, contains('not a regular file'));
      claim.deleteSync();

      Directory(claim.path).createSync();
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(s.scopeAuditWarning, contains('not a regular file'));
      Directory(claim.path).deleteSync();

      // Claim owned by another account (simulated by changing the effective
      // owner check in a child process) is refused before its contents matter.
      claim.writeAsStringSync('$pid:999:123456:other');
      makePrivatePath(claim.path, mode: '600');
      final String uid = Process.runSync('id', <String>['-u']).stdout.toString().trim();
      final String ownOut = '${tmp.path}/own-out';
      final String warn = await _runHelper(sp, ownOut, extra: <String, String>{
        'NEXUS_R66_FAKE_CLAIM_UID': '${(int.tryParse(uid) ?? 0) + 1}',
      });
      expect(warn, contains('owned by another account'), reason: warn);
      expect(_lineCount(audit), before);
      expect(claim.existsSync(), isTrue);
      claim.deleteSync();
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('holder that turns into a zombie mid-append is treated as dead and reclaimed', () async {
      final NexusStore s = await chainStore('zombie');
      final File audit = await s.scopeAuditFile();
      final File lock = await s.scopeAuditLockFile();
      final File claim = File('${lock.path}.claim');
      final int before = _lineCount(audit);
      final String script = '''
import os, sys, time
claim = sys.argv[1]
r, w = os.pipe()
pid = os.fork()
if pid == 0:
    os.close(r)
    os.write(w, b'x')
    os.close(w)
    os._exit(0)
os.close(w)
os.read(r, 1)
os.close(r)
stat = open('/proc/%d/stat' % pid).read()
start = stat[stat.rfind(')') + 2:].split()[19]
open(claim, 'w').write('%d:%s:123456:zombie' % (pid, start))
os.chmod(claim, 0o600)
time.sleep(30)
''';
      final Process py = await Process.start(
        'python3',
        <String>['-c', script, claim.path],
      );
      try {
        final Stopwatch wait = Stopwatch()..start();
        while (!claim.existsSync() && wait.elapsedMilliseconds < 5000) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(claim.existsSync(), isTrue, reason: 'helper did not create claim');
        final String raw = claim.readAsStringSync().trim();
        final int holderPid = int.parse(raw.split(':').first);
        final String procStat = File('/proc/$holderPid/stat').readAsStringSync();
        final String state = procStat.substring(procStat.lastIndexOf(')') + 2, procStat.lastIndexOf(')') + 3);
        expect(state, 'Z', reason: 'holder should be a zombie');
        final Stopwatch sw = Stopwatch()..start();
        await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
        expect(sw.elapsedMilliseconds, lessThan(3000));
        expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
        expect(claim.existsSync(), isFalse);
        expect(_lineCount(audit), before + 1);
      } finally {
        py.kill();
        await py.exitCode;
      }
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('10s boundary: 9.99s release is taken, 10.01s hold is refused', () async {
      final NexusStore s = await chainStore('boundary_999');
      final File audit = await s.scopeAuditFile();
      final File lock = await s.scopeAuditLockFile();
      final File claim = File('${lock.path}.claim');
      final int before = _lineCount(audit);

      claim.writeAsStringSync('$pid:hold-legacy');
      makePrivatePath(claim.path, mode: '600');
      final Timer t1 = Timer(const Duration(milliseconds: 9990), () {
        try {
          if (claim.existsSync()) claim.deleteSync();
        } catch (_) {}
      });
      final Stopwatch sw1 = Stopwatch()..start();
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      t1.cancel();
      expect(s.scopeAuditWarning, isNull, reason: s.scopeAuditWarning);
      expect(sw1.elapsedMilliseconds, inInclusiveRange(8500, 10900));
      expect(_lineCount(audit), before + 1);

      claim.writeAsStringSync('$pid:hold-legacy');
      makePrivatePath(claim.path, mode: '600');
      final Stopwatch sw2 = Stopwatch()..start();
      await s.applyScopeChange('p1', <PairScope>[PairScope.screen, PairScope.modelFiles],
          source: 'yes');
      final int elapsed = sw2.elapsedMilliseconds;
      // The claim is held past the 10 s deadline (never released early).
      expect(claim.existsSync(), isTrue,
          reason: 'claim must still be held when the lock gives up');
      expect(s.scopeAuditWarning, contains('Another Nexus process'),
          reason: s.scopeAuditWarning);
      expect(elapsed, inInclusiveRange(9500, 11500));
      expect(_lineCount(audit), before + 1);
      if (claim.existsSync()) claim.deleteSync();
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('/proc unreadable fails closed and does not treat a dead PID as dead', () async {
      final String out1 = '${tmp.path}/proc-dead';
      final String dead = await _runHelper('', out1,
          mode: 'proc', extra: <String, String>{'NEXUS_R66_PID': '999999'});
      expect(dead, 'dead');
      final String out2 = '${tmp.path}/proc-unreadable';
      final String alive = await _runHelper('', out2, mode: 'proc', extra: <String, String>{
        'NEXUS_R66_PID': '999999',
        'NEXUS_R66_PROC_UNREADABLE': '1',
      });
      expect(alive, 'alive',
          reason: 'unreadable /proc must fail closed and keep the claim');
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  group('Job 2: audit journal line and half-written state', () {
    test('journal line attacks: newline, NUL, control, UTF-8, 4KiB, 1MiB, empty, duplicate keys, truncated', () async {
      Future<void> reject(
        String name,
        Future<void> Function(File audit, List<String> lines) mutate,
        List<String> needles,
      ) async {
        final NexusStore s = await chainStore('line_$name');
        final File audit = await s.scopeAuditFile();
        final String sp = s.explicitPath!;
        final List<String> lines = audit.readAsStringSync().split('\n')
          ..removeLast();
        await mutate(audit, lines);
        final List<int> mutated = audit.readAsBytesSync();
        final NexusStore r = NexusStore(explicitPath: sp);
        await r.load();
        expect(r.scopeAuditWarning, isNotNull, reason: '$name must be refused');
        expect(
          needles.any((String n) => r.scopeAuditWarning!.contains(n)),
          isTrue,
          reason: '$name warning was: ${r.scopeAuditWarning}',
        );
        await r.applyScopeChange('p1', <PairScope>[PairScope.screen],
            source: 'yes');
        expect(r.scopeAuditWarning, isNotNull, reason: name);
        expect(audit.readAsBytesSync(), mutated,
            reason: '$name must not append after the refusal');
      }

      await reject('newline', (File a, List<String> l) async {
        final String one = l[0];
        l[0] = '${one.substring(0, one.length ~/ 2)}\n${one.substring(one.length ~/ 2)}';
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['lines', 'not valid JSON', 'damaged']);

      await reject('nul', (File a, List<String> l) async {
        l[0] = '${l[0].substring(0, 5)}\u0000${l[0].substring(5)}';
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['control', 'not valid JSON', 'damaged']);

      await reject('control', (File a, List<String> l) async {
        l[0] = '${l[0].substring(0, 5)}\u0007${l[0].substring(5)}';
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['control', 'not valid JSON', 'damaged']);

      await reject('broken_utf8', (File a, List<String> l) async {
        a.writeAsBytesSync(<int>[0xFF, ...utf8.encode('${l.join('\n')}\n')]);
      }, <String>['UTF-8']);

      await reject('4k', (File a, List<String> l) async {
        l[0] = 'x' * 4096;
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['not valid JSON', 'damaged', 'lines']);

      await reject('1m', (File a, List<String> l) async {
        l[0] = 'x' * (1024 * 1024);
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['too long']);

      await reject('empty_line', (File a, List<String> l) async {
        l[0] = '';
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['empty', 'lines', 'damaged']);

      await reject('duplicate_prev', (File a, List<String> l) async {
        l[0] = l[0].replaceFirst('"prev":', '"prev":"${'a' * 64}","prev":');
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['duplicate']);

      await reject('duplicate_hash', (File a, List<String> l) async {
        l[0] = l[0].replaceFirst('"hash":', '"hash":"${'b' * 64}","hash":');
        a.writeAsStringSync('${l.join('\n')}\n');
      }, <String>['duplicate']);

      await reject('truncated_last', (File a, List<String> l) async {
        final String text = '${l.join('\n')}\n';
        a.writeAsStringSync(text.substring(0, text.length - 5));
      }, <String>['not valid JSON', 'edited', 'damaged', 'lines']);

      // A sealed 4 KiB line is still a legitimate line under the 16 KiB cap.
      final NexusStore ok = await chainStore('line_4k_valid');
      final File audit = await ok.scopeAuditFile();
      final int before = _lineCount(audit);
      await ok.applyScopeChange('p1', <PairScope>[PairScope.screen],
          source: 'a' * 4000);
      expect(ok.scopeAuditWarning, isNull, reason: ok.scopeAuditWarning);
      expect(_lineCount(audit), before + 1);
      expect(audit.readAsLinesSync().last.length, greaterThan(4000));
      final NexusStore check = NexusStore(explicitPath: ok.explicitPath!);
      await check.load();
      expect(check.scopeAuditWarning, isNull, reason: check.scopeAuditWarning);
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('half-written state: mirror fail, state fail, rename EACCES all fail closed', () async {
      Future<void> runCase(
        String name,
        String envKey,
        String envValue,
        List<String> needles,
        String loadNeedle,
        void Function(Map<String, dynamic> before, Map<String, dynamic> after) checkAnchors,
      ) async {
        final NexusStore s = await chainStore(name);
        final File audit = await s.scopeAuditFile();
        final File mirror = await s.scopeAuditMirrorFile();
        final String sp = s.explicitPath!;
        final int beforeLines = _lineCount(audit);
        final String mirrorBefore = mirror.readAsStringSync();
        final Map<String, dynamic> stateBefore = _anchorOfState(sp);
        final String out = '${tmp.path}/$name-out';
        final String warn =
            await _runHelper(sp, out, extra: <String, String>{envKey: envValue});
        expect(warn, isNot('ok'), reason: '$name must report a warning');
        expect(needles.any((String n) => warn.contains(n)), isTrue,
            reason: '$name warning was: $warn');
        expect(_lineCount(audit), beforeLines + 1,
            reason: '$name: the audit line was written');
        final Map<String, dynamic> stateAfter = _anchorOfState(sp);
        final String mirrorAfter = mirror.readAsStringSync();
        checkAnchors(
          <String, dynamic>{'state': stateBefore, 'mirror': mirrorBefore},
          <String, dynamic>{'state': stateAfter, 'mirror': mirrorAfter},
        );
        expect(File('$sp.tmp').existsSync(), isFalse,
            reason: '$name left a state temp file');
        final List<int> auditBytes = audit.readAsBytesSync();
        final NexusStore r = NexusStore(explicitPath: sp);
        await r.load();
        expect(r.scopeAuditWarning, isNotNull, reason: name);
        expect(r.scopeAuditWarning, contains(loadNeedle),
            reason: '$name load warning: ${r.scopeAuditWarning}');
        await r.applyScopeChange('p1', <PairScope>[PairScope.screen],
            source: 'yes');
        expect(r.scopeAuditWarning, isNotNull, reason: name);
        expect(audit.readAsBytesSync(), auditBytes,
            reason: '$name must not append again while blocked');
      }

      // Mirror write fails (disk full between audit line and mirror).
      await runCase(
        'mirror_fail',
        'NEXUS_R66_FAIL_MIRROR_WRITE',
        'enospc',
        <String>['line was written but the anchor was not updated', 'No space'],
        'lines',
        (Map<String, dynamic> b, Map<String, dynamic> a) {
          expect(a['mirror'], b['mirror']);
          expect(a['state'], b['state']);
        },
      );

      // State write fails (disk full between mirror and state).
      await runCase(
        'state_fail',
        'NEXUS_R66_FAIL_STATE_WRITE',
        'enospc',
        <String>['state.json could not be saved', 'No space'],
        'disagree',
        (Map<String, dynamic> b, Map<String, dynamic> a) {
          expect(a['state'], b['state']);
          expect(a['mirror'], isNot(b['mirror']));
        },
      );

      // EACCES on the state rename: the temp file is cleaned, mirror is new,
      // state is old and the next load refuses the disagreement.
      await runCase(
        'rename_eacces',
        'NEXUS_R66_FAIL_STATE_RENAME',
        'eacces',
        <String>['state.json could not be saved', 'anchor were written'],
        'disagree',
        (Map<String, dynamic> b, Map<String, dynamic> a) {
          expect(a['state'], b['state']);
          expect(a['mirror'], isNot(b['mirror']));
        },
      );
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('lock, folder, hard link or chmod replaced between check and append refuses with no line', () async {
      const List<String> actions = <String>[
        'lock_delete',
        'lock_swap',
        'folder_swap',
        'file_hardlink',
        'file_chmod644',
        'file_chmod400',
      ];
      for (final String action in actions) {
        final NexusStore s = await chainStore('pre_$action');
        final File audit = await s.scopeAuditFile();
        final File mirror = await s.scopeAuditMirrorFile();
        final String sp = s.explicitPath!;
        final int before = _lineCount(audit);
        final String mirrorBefore = mirror.readAsStringSync();
        final Map<String, dynamic> stateBefore = _anchorOfState(sp);
        final String out = '${tmp.path}/pre_$action-out';
        final String warn = await _runHelper(sp, out,
            extra: <String, String>{'NEXUS_R66_PRE_APPEND': action});
        expect(warn, isNot('ok'), reason: '$action must warn');
        expect(
          <String>[
            'lock',
            'replaced',
            'removed',
            'folder',
            'hard link',
            'loose',
            'wrong permissions',
            'private',
            'missing',
          ].any((String n) => warn.contains(n)),
          isTrue,
          reason: '$action warning was: $warn',
        );
        final String folder = action == 'folder_swap'
            ? '${tmp.path}/pre_$action.r66-moved'
            : File(audit.path).parent.path;
        final File auditNow = File(
          action == 'folder_swap'
              ? '$folder/scope_audit.jsonl'
              : action == 'file_hardlink'
                  ? '${audit.path}.r66-orig'
                  : audit.path,
        );
        final File mirrorNow = File('$folder/scope_audit.mirror.json');
        expect(_lineCount(auditNow), before,
            reason: '$action must not append an audit line');
        expect(mirrorNow.readAsStringSync(), mirrorBefore,
            reason: '$action changed the mirror');
        expect(_anchorOfState(action == 'folder_swap' ? '$folder/state.json' : sp),
            stateBefore,
            reason: '$action changed the state anchor');
        if (action == 'file_hardlink') {
          expect(File('${audit.path}.r66-victim').readAsStringSync(), 'keep');
          expect(File(audit.path).readAsStringSync(), 'keep');
        }
      }
    }, timeout: const Timeout(Duration(seconds: 120)));

    test('audit path replaced with hard link after open writes to neither victim nor new file', () async {
      final NexusStore s = await chainStore('after_open');
      final File audit = await s.scopeAuditFile();
      final File mirror = await s.scopeAuditMirrorFile();
      final String sp = s.explicitPath!;
      final int before = _lineCount(audit);
      final String mirrorBefore = mirror.readAsStringSync();
      final Map<String, dynamic> stateBefore = _anchorOfState(sp);
      final String out = '${tmp.path}/after_open-out';
      final String warn = await _runHelper(sp, out, extra: <String, String>{
        'NEXUS_R66_AFTER_OPEN': 'file_hardlink',
      });
      expect(warn, contains('replaced'), reason: warn);
      expect(File('${audit.path}.r66-victim2').readAsStringSync(), 'keep');
      expect(File(audit.path).readAsStringSync(), 'keep');
      expect(_lineCount(File('${audit.path}.r66-orig2')), before);
      expect(mirror.readAsStringSync(), mirrorBefore);
      expect(_anchorOfState(sp), stateBefore);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('audit file chmod 0644 static and 0644/0400 mid-append block the anchor update', () async {
      // Static 0644 is refused before append.
      final NexusStore s = await chainStore('chmod_static');
      final File audit = await s.scopeAuditFile();
      final String sp = s.explicitPath!;
      final int before = _lineCount(audit);
      Process.runSync('chmod', <String>['644', audit.path]);
      final NexusStore r = NexusStore(explicitPath: sp);
      await r.load();
      expect(r.scopeAuditWarning, anyOf(contains('loose'), contains('private'), contains('wrong permissions')),
          reason: r.scopeAuditWarning);
      await r.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(r.scopeAuditWarning, isNotNull);
      expect(_lineCount(audit), before);
      Process.runSync('chmod', <String>['600', audit.path]);

      for (final String mode in <String>['644', '0400']) {
        final NexusStore m = await chainStore('mid_$mode');
        final File a = await m.scopeAuditFile();
        final File mirror = await m.scopeAuditMirrorFile();
        final String msp = m.explicitPath!;
        final int linesBefore = _lineCount(a);
        final String mirrorBefore = mirror.readAsStringSync();
        final Map<String, dynamic> stateBefore = _anchorOfState(msp);
        final String out = '${tmp.path}/mid_$mode-out';
        final String warn = await _runHelper(msp, out, extra: <String, String>{
          'NEXUS_R66_AFTER_APPEND': mode == '644' ? 'chmod644' : 'chmod0400',
        });
        expect(warn, contains('permissions or owner changed'), reason: warn);
        expect(warn, contains('anchor was not updated'), reason: warn);
        expect(_lineCount(a), linesBefore + 1,
            reason: 'the line was already appended before the chmod');
        expect((a.statSync().mode & 0x1FF), mode == '644' ? 0x1a4 : 0x100);
        expect(mirror.readAsStringSync(), mirrorBefore);
        expect(_anchorOfState(msp), stateBefore);
        final NexusStore rr = NexusStore(explicitPath: msp);
        await rr.load();
        expect(rr.scopeAuditWarning, anyOf(contains('loose'), contains('private'), contains('wrong permissions')),
            reason: rr.scopeAuditWarning);
        Process.runSync('chmod', <String>['600', a.path]);
        final NexusStore fixed = NexusStore(explicitPath: msp);
        await fixed.load();
        expect(
          fixed.scopeAuditWarning,
          anyOf(contains('lines but'), contains('does not end')),
          reason: 'anchor was not updated, so the line stays unsealed: ${fixed.scopeAuditWarning}',
        );
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('static hard link at the audit path is refused on load and append', () async {
      final NexusStore s = await chainStore('audit_hard');
      final File audit = await s.scopeAuditFile();
      final String sp = s.explicitPath!;
      final int before = _lineCount(audit);
      final String hard = '${audit.path}.hard';
      expect(Process.runSync('ln', <String>[audit.path, hard]).exitCode, 0);
      final NexusStore r = NexusStore(explicitPath: sp);
      await r.load();
      expect(r.scopeAuditWarning, contains('hard link'));
      final List<int> bytes = audit.readAsBytesSync();
      await r.applyScopeChange('p1', <PairScope>[PairScope.screen], source: 'yes');
      expect(r.scopeAuditWarning, contains('hard link'));
      expect(audit.readAsBytesSync(), bytes);
      expect(_lineCount(audit), before);
      File(hard).deleteSync();
    }, timeout: const Timeout(Duration(seconds: 40)));
  });
}
