// Headless entry for the Model split lab.
//
// Linux: two real app processes (`NEXUS_SPLIT_LAB_ROLE=stage|coord` and a
// shared temporary `NEXUS_SPLIT_LAB_DIR`) pair over the real iroh endpoint and
// run the reference model across the process boundary. Used by
// `tool/split_lab_e2e.sh`, and by the tests' two-process run.
//
// Android: debug-only. ADB can start MainActivity with string extras
// `nexus_split_lab_role` and `nexus_split_lab_dir`; release builds ignore the
// intent because `kDebugMode` is false. The phone uses its normal app data
// (the paired devices, the lab switch and the stored identity). Nothing here
// prints a prompt, a tensor value, a key or a ticket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode;
import 'package:flutter/services.dart' show MethodChannel;

import '../core/app_services.dart';
import '../core/device_permissions.dart';
import '../core/identity.dart';
import '../core/store.dart';
import '../mesh/iroh_link.dart';
import '../mesh/mesh_service.dart';
import 'split_lab_service.dart';
import 'split_metrics.dart';
import 'split_protocol.dart';
import 'llama_split_engine.dart';

const String _channel = 'dev.nexus.nexus/installer';

/// The app version of the lab's hidden runner, in words.
const String kSplitHeadlessFlag = 'Model split lab headless runner';

/// Returns `stage` or `coord` when this launch was asked to run headless.
/// Linux uses environment variables; Android uses debug-only intent extras.
Future<String?> splitHeadlessRequest() async {
  if (!Platform.isAndroid) {
    final String? env = Platform.environment['NEXUS_SPLIT_LAB_ROLE'];
    if (env == 'stage' || env == 'coord') return env;
    return null;
  }
  // Debug builds only: a release APK never has a hidden runner.
  if (!kDebugMode) return null;
  try {
    final Object? reply = await const MethodChannel(
      _channel,
    ).invokeMethod<Object?>('splitHeadless', <String, Object?>{
      'flag': kSplitHeadlessFlag,
    });
    if (reply is Map) {
      final Object? role = reply['role'];
      if (role == 'coord' || role == 'stage') return role as String;
    }
  } catch (_) {
    // No platform channel (a test or a build without the plugin): no runner.
  }
  return null;
}

bool _sameTokens(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> _writeAtomic(File file, String text) async {
  final File temp = File('${file.path}.tmp');
  await temp.writeAsString(text, flush: true);
  try {
    await temp.rename(file.path);
  } catch (_) {
    await file.writeAsString(text, flush: true);
    try {
      await temp.delete();
    } catch (_) {}
  }
}

Future<bool> _waitForFile(File file, Duration limit) async {
  final DateTime deadline = DateTime.now().add(limit);
  while (DateTime.now().isBefore(deadline)) {
    if (await file.exists()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return false;
}

/// Runs the hidden lab process and returns its exit code.
Future<int> runSplitLabHeadless({required String role, String dir = ''}) async {
  if (Platform.isAndroid) {
    return _runPhone(role);
  }
  if (dir.isEmpty) {
    // ignore: avoid_print
    debugPrint('SPLIT_E2E error: no NEXUS_SPLIT_LAB_DIR');
    return 2;
  }
  return _runLinuxLab(role: role, dir: dir);
}

Future<int> _runLinuxLab({required String role, required String dir}) async {
  final bool stage = role == 'stage';
  final String myId = stage ? 'lab-pc' : 'lab-phone';
  final String peerId = stage ? 'lab-phone' : 'lab-pc';
  final String roleDir = '$dir/$role';
  await Directory(roleDir).create(recursive: true);
  final String storePath = '$roleDir/state.json';

  final NexusStore seedStore = NexusStore(explicitPath: storePath);
  await seedStore.load();
  seedStore.setIdentity(
    DeviceInfo(
      id: myId,
      name: stage ? 'Lab PC' : 'Lab Phone',
      platform: 'linux',
    ),
  );
  seedStore.irohReach = true;
  seedStore.splitLabEnabled = true;
  await seedStore.save();

  // Lab-only identities derived from fixed labels; not credentials.
  final List<int> secret = await irohSecretForSeed(
    utf8.encode('nexus-split-lab-$role-v1'),
  );
  AppServices? services;
  try {
    services = await startAppServices(
      dataDir: roleDir,
      irohSecret: secret,
      startAgentDashboard: false,
      startBridge: false,
    );
    final IrohLink? iroh = services.iroh;
    final SplitLabService? lab = services.splitLab;
    if (iroh == null || lab == null || iroh.status != IrohStatus.ready) {
      // ignore: avoid_print
      debugPrint('SPLIT_E2E $role error: iroh unavailable');
      return 3;
    }
    if (!iroh.relaysDisabled) {
      // ignore: avoid_print
      debugPrint('SPLIT_E2E $role error: relays are not disabled');
      return 4;
    }
    if (!lab.enabled) {
      // ignore: avoid_print
      debugPrint('SPLIT_E2E $role error: lab switch is off');
      return 5;
    }
    await _writeAtomic(File('$dir/$role.ticket'), iroh.ticket);
    // ignore: avoid_print
    debugPrint(
      'SPLIT_E2E $role iroh=ready relays=off discovery=off ticketWritten',
    );

    if (stage) {
      final File keyFile = File('$dir/pairing.key');
      if (!await keyFile.exists()) {
        final Random random = Random.secure();
        final String key = base64UrlEncode(
          List<int>.generate(24, (_) => random.nextInt(256)),
        );
        await _writeAtomic(keyFile, key);
      }
      if (!await _waitForFile(File('$dir/coord.ticket'), const Duration(seconds: 60)) ||
          !await _waitForFile(keyFile, const Duration(seconds: 10))) {
        // ignore: avoid_print
        debugPrint('SPLIT_E2E stage error: coordinator never arrived');
        return 6;
      }
      final String peerTicket = (await File('$dir/coord.ticket').readAsString()).trim();
      final String pairingSecret = (await keyFile.readAsString()).trim();
      services.store.upsertPaired(<String, dynamic>{
        'id': 'lab-phone',
        'name': 'Lab Phone',
        'platform': 'linux',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': 0,
        'pairingSecret': pairingSecret,
        'irohTicket': peerTicket,
      });
      services.store.grantPermission(
        'lab-phone',
        NexusPermission.runSplitModels,
      );
      await services.store.save();
      services.mesh.reloadPairedDevices();
      await _writeAtomic(File('$dir/stage.ready'), 'ready');
      final bool realMode =
          Platform.environment['NEXUS_SPLIT_LAB_REAL'] == '1';
      if (!await _waitForFile(
        File('$dir/coord.done'),
        Duration(seconds: realMode ? 300 : 90),
      )) {
        // ignore: avoid_print
        debugPrint('SPLIT_E2E stage error: coordinator never finished');
        return 7;
      }
      bool ok = false;
      try {
        final Object? decoded = jsonDecode(
          await File('$dir/result.json').readAsString(),
        );
        ok = decoded is Map && decoded['ok'] == true;
      } catch (_) {}
      // ignore: avoid_print
      debugPrint('SPLIT_E2E stage done ok=$ok');
      return ok ? 0 : 1;
    }

    // Coordinator: phone role in the lab pair.
    final bool realMode =
        Platform.environment['NEXUS_SPLIT_LAB_REAL'] == '1';
    if (!await _waitForFile(
          File('$dir/stage.ticket'),
          Duration(seconds: realMode ? 120 : 60),
        ) ||
        !await _waitForFile(File('$dir/pairing.key'), const Duration(seconds: 10)) ||
        !await _waitForFile(
          File('$dir/stage.ready'),
          Duration(seconds: realMode ? 120 : 60),
        )) {
      // ignore: avoid_print
      debugPrint('SPLIT_E2E coord error: stage never became ready');
      return 6;
    }
    final String peerTicket = (await File('$dir/stage.ticket').readAsString()).trim();
    final String pairingSecret =
        (await File('$dir/pairing.key').readAsString()).trim();
    services.store.upsertPaired(<String, dynamic>{
      'id': 'lab-pc',
      'name': 'Lab PC',
      'platform': 'linux',
      'address': '127.0.0.1',
      'addresses': <String>['127.0.0.1'],
      'port': 0,
      'pairingSecret': pairingSecret,
      'irohTicket': peerTicket,
    });
    await services.store.save();
    services.mesh.reloadPairedDevices();

    if (realMode) {
      final int code = await _runLinuxReal(
        dir: dir,
        lab: lab,
        peerId: peerId,
        services: services,
      );
      return code;
    }

    final SplitRunResult result = await lab.runOnPeer(peerId);
    final PcReferenceResult pc = await lab.runOnOneDevice();
    final SplitGateDecision? gate = lab.lastGate;
    final bool same = _sameTokens(pc.tokens, result.tokens);
    // ignore: avoid_print
    debugPrint(
      'SPLIT_E2E coord ok=${result.ok} matched=${result.matchedOneDevice} '
      'tokens=${result.tokens.length} error=${result.errorCode}',
    );
    // ignore: avoid_print
    debugPrint('SPLIT_E2E metrics ${result.metrics.summary()}');
    // ignore: avoid_print
    debugPrint(
      'SPLIT_E2E gate promote=${gate?.promote} pcMs=${pc.elapsedMs} '
      'pcSame=$same',
    );
    final bool ok =
        result.ok && result.matchedOneDevice == true && same && gate != null;
    await services.store.save();
    await _writeAtomic(
      File('$dir/result.json'),
      jsonEncode(<String, dynamic>{
        'ok': ok,
        'matchedOneDevice': result.matchedOneDevice,
        'tokens': result.tokens.length,
        'errorCode': result.errorCode,
        'pcSame': same,
        'metrics': result.metrics.toJson(),
        'gate': gate?.toJson(),
      }),
    );
    await _writeAtomic(File('$dir/coord.done'), ok ? 'ok' : 'fail');
    return ok ? 0 : 1;
  } catch (error) {
    // Type only: messages can carry paths, and keys must never be logged.
    debugPrint('NEXUS split headless $role failed (${error.runtimeType})');
    return 8;
  } finally {
    if (services != null) {
      await stopAppServices(services);
    }
  }
}

Future<int> _runLinuxReal({
  required String dir,
  required SplitLabService lab,
  required String peerId,
  required AppServices services,
}) async {
  final int runs =
      (int.tryParse(Platform.environment['NEXUS_SPLIT_LAB_RUNS'] ?? '1') ?? 1)
          .clamp(1, 10);
  final String prompt =
      (Platform.environment['NEXUS_SPLIT_LAB_PROMPT'] ?? kRealDefaultPrompt)
          .trim();
  final List<Map<String, Object?>> splitRuns = <Map<String, Object?>>[];
  final List<Map<String, Object?>> baselineRuns = <Map<String, Object?>>[];
  final List<List<int>> splitTokens = <List<int>>[];
  final List<List<int>> baselineTokens = <List<int>>[];
  bool allOk = true;

  for (int i = 0; i < runs; i++) {
    final RealRunReport report = await lab.runRealOnPeer(
      peerId,
      prompt: prompt.isEmpty ? kRealDefaultPrompt : prompt,
    );
    final SplitMetrics m = report.result.metrics;
    splitTokens.add(List<int>.from(report.result.tokens));
    splitRuns.add(<String, Object?>{
      'run': i + 1,
      'ok': report.ok,
      'errorCode': report.result.errorCode,
      'tokens': report.result.tokens.length,
      'loadMs': report.loadMs,
      'phoneModelBytes': report.phoneModelBytes,
      'phoneKvBytes': report.phoneKvBytes,
      'prepareMs': m.prepareMs,
      'prefixMs': m.prefixMs,
      'prefillMs': m.prefillMs,
      'firstTokenMs': m.firstTokenMs,
      'totalMs': m.totalMs,
      'tokensPerSecond': m.tokensPerSecond,
      'decodeTokensPerSecond': m.decodeTokensPerSecond,
      'meanStepRttMs': m.meanStepRttMs,
      'minStepRttMs': m.minStepRttMs,
      'maxStepRttMs': m.maxStepRttMs,
      'jitterMs': m.jitterMs,
      'bytesPerToken': m.lastRunBytesPerToken,
      'tokenIntervalsMs': m.tokenIntervalsMs,
      'stepRttMs': m.stepRttMs,
    });
    // ignore: avoid_print
    debugPrint('SPLIT_REAL split ${jsonEncode(splitRuns.last)}');
    if (!report.ok) {
      allOk = false;
      if (report.result.errorCode == SplitErrorCode.noDirectRoute ||
          report.result.errorCode == SplitErrorCode.disconnected) {
        break;
      }
    }
  }

  for (int i = 0; i < runs; i++) {
    final RealBaselineResult? b = await lab.runRealOnOneDevice(
      prompt: prompt.isEmpty ? kRealDefaultPrompt : prompt,
    );
    if (b == null) {
      allOk = false;
      // ignore: avoid_print
      debugPrint('SPLIT_REAL baseline run=${i + 1} ok=false');
      break;
    }
    baselineTokens.add(List<int>.from(b.tokens));
    final bool matchesSplit =
        i < splitTokens.length && _sameTokens(splitTokens[i], b.tokens);
    if (!matchesSplit) allOk = false;
    baselineRuns.add(<String, Object?>{
      'run': i + 1,
      'ok': true,
      'tokens': b.tokens.length,
      'tokenMatchSplit': matchesSplit,
      'loadMs': b.loadMs,
      'modelBytes': b.modelBytes,
      'modelKvBytes': b.modelKvBytes,
      'prefillMs': b.prefillMs,
      'firstTokenMs': b.firstTokenMs,
      'totalMs': b.totalMs,
      'tokensPerSecond': b.tokensPerSecond,
      'decodeTokensPerSecond': b.decodeTokensPerSecond,
      'meanStepRttMs': b.meanStepRttMs,
      'tokenIntervalsMs': b.tokenIntervalsMs,
      'stepRttMs': b.stepRttMs,
    });
    // ignore: avoid_print
    debugPrint('SPLIT_REAL baseline ${jsonEncode(baselineRuns.last)}');
  }

  final bool baselineMatchAll =
      splitTokens.isNotEmpty &&
      baselineTokens.isNotEmpty &&
      splitTokens.every(
        (List<int> t) => baselineTokens.every((List<int> b) => _sameTokens(t, b)),
      );
  if (!baselineMatchAll) allOk = false;
  final bool ok =
      allOk && splitRuns.isNotEmpty && splitRuns.every((Map<String, Object?> r) => r['ok'] == true);
  await services.store.save();
  await _writeAtomic(
    File('$dir/result.json'),
    jsonEncode(<String, Object?>{
      'ok': ok,
      'mode': 'real',
      'model': kRealModelLabel,
      'modelHash': kRealModelHash,
      'layerCut': kRealLayerCut,
      'totalLayers': kRealTotalLayers,
      'runs': runs,
      'split': splitRuns,
      'baseline': baselineRuns,
      'tokenMatchSplitVsPcAlone': baselineMatchAll,
      'realMetrics': lab.realMetrics.toJson(),
    }),
  );
  await _writeAtomic(File('$dir/coord.done'), ok ? 'ok' : 'fail');
  // ignore: avoid_print
  debugPrint(
    'SPLIT_REAL done ok=$ok runs=${splitRuns.length} '
    'baselineRuns=${baselineRuns.length} tokenMatch=$baselineMatchAll',
  );
  return ok ? 0 : 1;
}

Future<int> _runPhone(String role) async {
  if (role != 'coord') {
    // ignore: avoid_print
    debugPrint('SPLIT_HEADLESS phone error: only the coordinator role runs here');
    return 2;
  }
  AppServices? services;
  try {
    services = await startAppServices(
      startAgentDashboard: false,
      startBridge: false,
    );
    final SplitLabService? lab = services.splitLab;
    final IrohLink? iroh = services.iroh;
    // ignore: avoid_print
    debugPrint(
      'SPLIT_HEADLESS phone labEnabled=${lab?.enabled} '
      'iroh=${iroh?.status.name}',
    );
    if (lab == null || !lab.enabled) {
      // ignore: avoid_print
      debugPrint('SPLIT_HEADLESS blocked: Model split lab is off on this phone');
      return 3;
    }
    if (iroh == null || iroh.status != IrohStatus.ready) {
      // ignore: avoid_print
      debugPrint(
        'SPLIT_HEADLESS blocked: direct iroh link is not ready '
        '(check Reach this device from anywhere, or whether the screen lock '
        'blocked the identity store)',
      );
      return 4;
    }
    final List<PairedDevice> peers = services.mesh.pairedDevices
        .where(
          (PairedDevice p) =>
              p.irohTicket.isNotEmpty && p.pairingSecret.isNotEmpty,
        )
        .toList();
    if (peers.isEmpty) {
      // ignore: avoid_print
      debugPrint('SPLIT_HEADLESS blocked: no paired device with a direct ticket');
      return 5;
    }
    // Prefer a desktop stage when several devices are paired.
    int rank(PairedDevice p) {
      if (p.platform == 'linux' ||
          p.platform == 'windows' ||
          p.platform == 'macos') {
        return 0;
      }
      return 1;
    }

    peers.sort((PairedDevice a, PairedDevice b) => rank(a).compareTo(rank(b)));
    final PairedDevice peer = peers.first;
    final SplitRunResult result = await lab.runOnPeer(peer.id);
    // ignore: avoid_print
    debugPrint(
      'SPLIT_HEADLESS phone peer=${peer.id} ok=${result.ok} '
      'matched=${result.matchedOneDevice} tokens=${result.tokens.length} '
      'error=${result.errorCode}',
    );
    // ignore: avoid_print
    debugPrint('SPLIT_HEADLESS metrics ${result.metrics.summary()}');
    final bool ok = result.ok && result.matchedOneDevice == true;
    return ok ? 0 : 1;
  } catch (error) {
    debugPrint('NEXUS split headless phone failed (${error.runtimeType})');
    return 8;
  } finally {
    if (services != null) {
      await stopAppServices(services);
    }
  }
}
