/// The services the app starts before it draws its first frame.
///
/// One place that answers three questions the shell used to answer in pieces:
/// who this device is, where its state lives, and what the mesh is listening
/// on. `lib/main.dart` → `main_ui.main()` and the preserved `main_old.dart`
/// both call [startAppServices], so a process has one identity, one store and
/// one mesh rather than two answers that drift apart.
///
/// The order below is the whole point of the file:
///
///   1. the store is loaded, so an id the device already has is read rather
///      than replaced;
///   2. an identity is created and saved only when the store has none;
///   3. it is installed into [PairIdentity], so the QR, the discovery
///      announcements and the file link all speak the same id;
///   4. the mesh starts — and binds TCP 51820 — *before* the file link, which
///      is what makes the file link take 51821 on a new build and 51820 on a
///      build where nothing is on 51820 (see `FileTransferService.start`).
library;

import 'dart:convert' show base64Url;
import 'dart:io' show File, Platform;
import 'dart:math' show Random;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugPrint, defaultTargetPlatform;

import '../mesh/bridge.dart';
import '../mesh/iroh_link.dart';
import '../mesh/mesh_service.dart';
import '../mesh/offline_pairing.dart' show PairingIdentity;
import '../split/split_lab_service.dart';
import 'identity_seed_store.dart';
import 'voiceprint.dart';
import 'agent/agent_dashboard.dart';
import 'agent/agent_records.dart' show AgentDefinition;
import 'agent/agent_runner.dart';
import 'agent/agent_service.dart';
import 'agent/agent_store.dart';
import 'agent/agent_tools.dart';
import 'agent/executor.dart';
import 'agent/kill_switch.dart';
import 'agent/ollama_backend.dart';
import 'agent/plan_validator.dart';
import 'agent/planner.dart';
import 'agent/registry.dart';
import 'agent/run_log.dart';
import 'agent/tools/detached_runner.dart';
import 'agent/tools/revert_guard.dart';
import 'agent/undo.dart';
import 'text_generation_backend.dart';
import 'capability_probe.dart' show CapabilityProbe;
import 'identity.dart';
import 'pair_invite.dart' show PairIdentity;
import 'pair_token.dart';
import 'pc_update.dart' show PcUpdate;
import 'secret_store.dart';
import 'store.dart';

/// A safe log form for a bearer token: never print the full value.
String maskDashboardUrl(String url) {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null) return '(invalid dashboard url)';
  final List<String> segments = uri.pathSegments;
  if (segments.isEmpty) return url;
  final String masked = maskBridgeToken(segments.first);
  return uri.replace(pathSegments: <String>[masked, ...segments.skip(1)]).toString();
}

String maskBridgeToken(String token) {
  final String trimmed = token.trim();
  if (trimmed.isEmpty) return '(empty)';
  if (trimmed.length <= 4) return '****';
  return '${trimmed.substring(0, 4)}... (${trimmed.length} chars)';
}

/// Everything a launched Nexus owns for as long as it runs.
///
/// Passed down by constructor rather than reached through a static: the mesh
/// needs an identity and a store, and a process-scoped singleton of a class
/// with required constructor arguments is exactly the kind of "it is always
/// there" that a test cannot state.
class AppServices {
  AppServices({
    required this.store,
    required this.identity,
    required this.mesh,
    this.iroh,
    this.splitLab,
    this.agents,
    this.agentService,
    this.dashboard,
    this.bridge,
    this.agentsRunHere = false,
    this.agentTools,
  });

  final NexusStore store;
  final DeviceInfo identity;
  final MeshService mesh;

  /// The anywhere link (iroh): null on a launch that never made one. It is the
  /// last route the mesh tries, never the first — see [MeshService.attachIroh].
  final IrohLink? iroh;

  /// The Model split lab, default off. It shares the iroh endpoint with the
  /// mesh on its own ALPN and is never used by normal chat.
  final SplitLabService? splitLab;

  /// Agent definitions and the opt-in usage log, on this device's disk.
  final AgentStore? agents;

  /// The background service that starts, pauses and runs agents on schedule.
  final AgentService? agentService;

  /// The local-only dashboard for those agents, when this platform serves one.
  final AgentDashboard? dashboard;

  /// The loopback HTTP bridge: Tailscale-shaped status, Home Assistant-shaped
  /// states and service calls, and the named intent a Shortcut calls.
  final NexusBridge? bridge;

  /// Whether this launch can really plan and run an agent: a desktop with a
  /// model, or a runner somebody injected. False on a phone, where the honest
  /// answer is that there is nothing here to plan with — Settings hides the
  /// Automations screen there instead of offering a control that cannot work.
  final bool agentsRunHere;

  /// The tools an agent may be given here, when this build registered any.
  /// The Automations screen lists them so a new agent's allow-list is chosen
  /// from what this device can actually run, not from a guess.
  final ToolRegistry? agentTools;
}

/// This platform, spelled the way [DeviceInfo] and the mesh spell it.
///
/// `TargetPlatform.name` is right for most of them and wrong for two — the
/// same correction `defaultPairPlatformToken` makes for the pairing code, so a
/// device is described the same way by the store, the mesh and the QR.
String appPlatformToken([TargetPlatform? platform]) =>
    switch (platform ?? defaultTargetPlatform) {
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      _ => 'other',
    };

/// Loads the device's state, settles its identity, and starts the mesh.
///
/// [dataDir] is a test seam: a directory to keep `state.json` in instead of the
/// platform's app-support folder. [clipboard] and [capabilityProbe] are passed
/// through to the mesh for the same reason the mesh accepts them — a test that
/// cannot run a platform channel or a hardware probe states one instead.
Future<AppServices> startAppServices({
  String? dataDir,
  ClipboardBackend? clipboard,
  CapabilityProbe? capabilityProbe,
  AgentRunner? agentRunner,
  TextGenerationBackend? agentBackend,
  ToolRegistry? agentTools,
  bool? startAgentDashboard,
  bool? startBridge,
  List<int>? irohSecret,
}) async {
  final NexusStore store = NexusStore(
    explicitPath: dataDir == null
        ? null
        : '$dataDir${Platform.pathSeparator}state.json',
  );
  await store.load();

  // Move legacy plaintext secrets out of state.json / SharedPreferences on
  // every launch, even on a phone that never starts the desktop bridge.
  await SecureSecrets.migrateLegacyBridgeToken(store);
  await SecureSecrets.migratePeerTransferTokens(store);
  await SecureSecrets.migratePeerPairingSecrets(store);
  await PairToken.current();
  // Move any old plain voiceprint out of SharedPreferences on every launch,
  // not only when the wake-word screen or service happens to load it.
  await Voiceprint.load();
  // Remove a half-written update from a crash before any screen can offer an
  // update again; a verified APK is kept until the installer has used it.
  await PcUpdate.cleanupPartialDownloads();

  DeviceInfo identity = store.identity;
  final String platformToken = appPlatformToken();
  final String resolvedModel = await resolveDefaultDeviceName(
    platform: platformToken,
  );
  if (!isValidDeviceId(identity.id)) {
    identity = DeviceInfo(
      id: generateDeviceId(),
      name: resolvedModel,
      platform: platformToken,
    );
    store.setIdentity(identity);
    await store.save();
  } else if (identity.name == 'My phone' || identity.name == 'My device') {
    // A fresh Android identity used to say "My phone"; prefer the real model
    // name now that the platform channel can read it.
    final String clean = cleanDeviceName(resolvedModel);
    if (clean.isNotEmpty) {
      identity.name = clean;
      store.setIdentity(identity);
      await store.save();
    }
  }

  // Every surface that names this device reads this one id from here on.
  // Below `PairIdentity.override`, so a test that states who it is still wins.
  PairIdentity.install(identity);

  final MeshService mesh = MeshService(
    identity: identity,
    store: store,
    clipboard: clipboard ?? devClipboardFromEnvironment(),
    capabilityProbe: capabilityProbe,
  );
  await mesh.start();

  // The anywhere link starts after the LAN listener: the local path is the one
  // that must work even when this fails. A bind that fails (no native library,
  // no keyring) leaves the mesh exactly as it was and the Settings row says so
  // in one sentence.
  // The PC keeps one fixed local UDP port for iroh, chosen once and stored,
  // so a firewall rule for that port stays valid and its ticket is stable
  // across restarts. Phones dial out and keep a random port.
  final bool fixedPortHost =
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;
  if (fixedPortHost && store.irohFixedPort == 0) {
    store.irohFixedPort = kIrohFixedPort;
    await store.save();
  }
  final IrohLink iroh = IrohLink(
    IrohFlutterEndpoint.bind,
    enabled: store.irohReach,
    fixedPort: fixedPortHost ? store.irohFixedPort : 0,
  );
  mesh.attachIroh(iroh);
  if (iroh.enabled) {
    await iroh.start(irohSecret ?? await irohSecretForThisDevice());
  }
  final SplitLabService splitLab = SplitLabService(mesh: mesh, iroh: iroh);

  // Agent definitions are data, so they are read before anything can run: a
  // launch that restored no agents would show an empty dashboard and quietly
  // forget everything the user already made.
  final AgentStore agents = AgentStore(
    explicitPath: dataDir == null
        ? null
        : '$dataDir${Platform.pathSeparator}agents.json',
  );
  await agents.load();

  // The audit log is not the usage log: it records what agents did and why,
  // on by default, and it never feeds the working-hours offer.
  final RunLog runLog = RunLog(
    explicitPath: dataDir == null
        ? null
        : '$dataDir${Platform.pathSeparator}agent-runs.jsonl',
  );
  await runLog.load();

  // One switch, shared by the service and the executor, so "halt all" reaches
  // a run that is already walking its steps.
  final KillSwitch halt = KillSwitch();

  final UndoJournal undo = UndoJournal();

  AgentRunner runner;
  ToolRegistry? registeredTools;
  bool runsAgentsHere = false;
  if (agentRunner != null) {
    runner = agentRunner;
    runsAgentsHere = true;
  } else if (agentBackend != null || agentTools != null || _wiresRealAgents()) {
    // The desktop path: the installed Ollama model plans and the real network
    // tools run. On a phone neither is built unless a caller states one — a
    // phone has no Ollama here, and its honest answer is that it has no model
    // rather than a run that fails on every tick.
    final ToolRegistry tools =
        agentTools ??
        realAgentTools(
          guard: RevertGuard(
            runner: const SystemDetachedRunner(),
            stateDir: await agentRevertStateDir(dataDir),
          ),
        );
    registeredTools = tools;
    runsAgentsHere = true;
    final TextGenerationBackend backend = agentBackend ?? OllamaBackend();
    runner = PlannedAgentRunner(
      planner: Planner(backend: backend, registry: tools),
      validator: PlanValidator(tools),
      executor: Executor(registry: tools, killSwitch: halt),
      runLog: runLog,
      killSwitch: halt,
      undo: undo,
    ).call;
    debugPrint(
      'NEXUS agents: real runs via the planner, ${tools.names.length} tools',
    );
  } else {
    // No model and no tool set are wired into this build, so the honest answer
    // is that nothing ran — not a run that pretends to have planned.
    runner = _nothingToRunYet;
  }
  final AgentService agentService = AgentService(
    store: agents,
    runner: runner,
    halt: halt,
    undo: undo,
    runLog: runLog,
  );

  AgentDashboard? dashboard;
  if (startAgentDashboard ?? _servesDashboard()) {
    final AgentDashboard candidate = AgentDashboard(service: agentService);
    try {
      final String url = await candidate.start();
      dashboard = candidate;
      // The URL carries a per-launch key: print only its masked form so a
      // release logcat or crash report never holds the bearer token.
      debugPrint('NEXUS agents dashboard: ${maskDashboardUrl(url)}');
    } catch (error) {
      // A port that is taken is not worth the launch: the agents still run.
      debugPrint('NEXUS agents: dashboard not started: ${error.runtimeType}');
    }
  }
  // The bridge answers on loopback only, so nothing outside this machine can
  // reach it; the token is what keeps a web page in the user's own browser
  // from driving it. It is started after the agents because its one action is
  // an agent run.
  NexusBridge? bridge;
  if (startBridge ?? _servesBridge()) {
    final String token = await SecureSecrets.bridgeToken(
      store,
      () => NexusBridge.newToken(Random.secure()),
    );
    final NexusBridge candidate = NexusBridge(
      deviceId: identity.id,
      deviceName: identity.name,
      platform: identity.platform,
      meshPort: mesh.port,
      port: store.bridgePort,
      token: token,
      peers: () => <BridgePeer>[
        for (final PairedDevice peer in mesh.pairedDevices)
          BridgePeer(
            id: peer.id,
            name: peer.name,
            platform: peer.platform,
            address: peer.address,
            port: peer.port,
            online: mesh.isOnline(peer.id),
            reach: mesh.reachabilityOf(peer.id),
            addresses: peer.addresses,
          ),
      ],
      udpUnavailable: () => mesh.udpDiscoveryUnavailable,
      runAgent: (String name) async {
        final AgentRun run = await agentService.runNow(name);
        return BridgeRun(
          agent: run.agent,
          ok: run.ok,
          result: run.result,
          at: run.at,
        );
      },
    );
    try {
      await candidate.start();
      bridge = candidate;
      if (store.bridgePort != candidate.boundPort) {
        store.bridgePort = candidate.boundPort;
        await store.save();
      }
      // Never write the bearer token to the log: release logcat can be read
      // on a device that is not ours. Print only the URL and that it is set.
      debugPrint(
        'NEXUS bridge: ${candidate.baseUrl} token ${maskBridgeToken(candidate.token)}',
      );
    } catch (error) {
      // A bridge that could not bind is worth a log line, not a failed launch:
      // the assistant, the mesh and the agents all still work.
      debugPrint('NEXUS bridge: not started: ${error.runtimeType}');
    }
  }

  agentService.startTicking();

  return AppServices(
    store: store,
    identity: identity,
    mesh: mesh,
    iroh: iroh,
    splitLab: splitLab,
    agents: agents,
    agentService: agentService,
    dashboard: dashboard,
    bridge: bridge,
    agentsRunHere: runsAgentsHere,
    agentTools: registeredTools,
  );
}

/// Whether this launch plans agent runs for real: a desktop, never a phone (no
/// Ollama there), and never a test run.
bool _wiresRealAgents() {
  if ((Platform.environment['FLUTTER_TEST'] ?? 'false') != 'false') {
    return false;
  }
  return switch (defaultTargetPlatform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };
}

/// Whether this launch serves the bridge. Every platform, because the caller
/// is always on the same machine: a phone's Shortcut and a desktop's Home
/// Assistant both reach `127.0.0.1`. Never under `flutter test`, where a test
/// states the bridge it wants.
bool _servesBridge() {
  return (Platform.environment['FLUTTER_TEST'] ?? 'false') == 'false';
}

/// Whether this launch serves the agents dashboard. A desktop, never a phone —
/// the dashboard is a page for the PC Nexus runs on — and never a test run.
bool _servesDashboard() {
  if ((Platform.environment['FLUTTER_TEST'] ?? 'false') != 'false') {
    return false;
  }
  return switch (defaultTargetPlatform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };
}

/// What a run does until a model and a tool set are wired in: it says plainly
/// that it had nothing to do, rather than reporting work it did not do.
Future<AgentOutcome> _nothingToRunYet(AgentDefinition agent) async =>
    AgentOutcome(
      'nothing ran: no language model and tool set are wired into this build '
      'yet, so the run for “${agent.goal}” had nothing it could plan with',
      ok: false,
    );

/// Stops the dashboard, the agents' timer, and the mesh — and with it the
/// Android foreground service and the listening socket on 51820 — and leaves
/// the process able to start again.
Future<void> stopAppServices(AppServices services) async {
  services.splitLab?.dispose();
  services.iroh?.dispose();
  await services.bridge?.stop();
  await services.dashboard?.stop();
  await services.agentService?.dispose();
  await services.mesh.stop();
}

/// The iroh key for this device, derived from the identity seed offline
/// pairing already keeps in the platform's secret store.
///
/// The seed is made here, once, if this device never paired offline: the
/// endpoint's identity has to be the device's identity, so it cannot be a
/// second random key that appears the first time somebody is off the LAN.
/// Null when the store cannot be read — the link then stays unavailable rather
/// than inventing an identity that would change on the next launch.
Future<List<int>?> irohSecretForThisDevice({IdentitySeedStore? store}) async {
  try {
    final IdentitySeedStore seeds = store ?? identitySeedStoreForThisPlatform();
    Map<String, dynamic>? saved = await seeds.read();
    if (saved == null) {
      final PairingIdentity fresh = await PairingIdentity.generate();
      saved = await fresh.toJson();
      await seeds.write(saved);
    }
    final Object? seed = saved['seed'];
    if (seed is! String || seed.isEmpty) return null;
    final List<int> secret = await irohSecretForSeed(base64Url.decode(seed));
    return secret;
  } catch (error) {
    // The type only: a stack trace from a key store can carry a path, and the
    // seed must never reach a log.
    debugPrint('NEXUS iroh: no identity seed (${error.runtimeType})');
    return null;
  }
}

/// A clipboard kept in a file, turned on only by `NEXUS_CLIPBOARD_FILE=<path>`.
///
/// Two windows on one desk share one OS clipboard, which makes a clipboard that
/// travels between them impossible to watch: copying in one is copying in both,
/// and an echo looks exactly like a delivery. A file per instance is the seam
/// [ClipboardBackend] was left for. Unset — the ordinary case — returns null and
/// the mesh keeps the platform clipboard it always had.
ClipboardBackend? devClipboardFromEnvironment() {
  final String path = (Platform.environment['NEXUS_CLIPBOARD_FILE'] ?? '')
      .trim();
  if (path.isEmpty) return null;
  return _FileClipboard(path);
}

/// One text file standing in for the system clipboard. Missing or empty reads
/// as "nothing was copied", which is what the real one answers too.
class _FileClipboard implements ClipboardBackend {
  _FileClipboard(this.path);

  final String path;

  @override
  Future<String?> readText() async {
    try {
      final File file = File(path);
      if (!await file.exists()) return null;
      final String text = (await file.readAsString()).trim();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeText(String text) async {
    final File file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(text, flush: true);
  }
}
