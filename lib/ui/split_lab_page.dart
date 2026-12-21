part of '../main_ui.dart';

/// The Settings row that opens the Model split lab.
const Key kNexusSplitLabRow = Key('nexus-split-lab-row');

/// The lab's master switch. Off on a fresh install.
const Key kNexusSplitLabSwitch = Key('nexus-split-lab-switch');

/// The direct-link / relay / discovery status line.
const Key kNexusSplitLabStatus = Key('nexus-split-lab-status');

/// The button that runs the tiny reference model split over the real link.
const Key kNexusSplitLabRunButton = Key('nexus-split-lab-run');

/// The last run's plain-text outcome (no prompt or tensor values).
const Key kNexusSplitLabResult = Key('nexus-split-lab-result');

/// The local-only measurements.
const Key kNexusSplitLabMetrics = Key('nexus-split-lab-metrics');

/// The gate verdict before real chat.
const Key kNexusSplitLabGate = Key('nexus-split-lab-gate');

/// The "Try on the PC" offer after a failure that came after the first token.
const Key kNexusSplitTryPcButton = Key('nexus-split-try-pc');

/// The button that asks a paired device for the split permission.
const Key kNexusSplitLabAskPermission = Key('nexus-split-ask-permission');

/// Real Llama 3.2 1B split controls.
const Key kNexusSplitLabRealRunButton = Key('nexus-split-lab-real-run');
const Key kNexusSplitLabRealResult = Key('nexus-split-lab-real-result');
const Key kNexusSplitLabRealProgress = Key('nexus-split-lab-real-progress');
const Key kNexusSplitLabRealPcBaselineButton = Key(
  'nexus-split-lab-real-pc-baseline',
);
const Key kNexusSplitLabRealPcBaseline = Key(
  'nexus-split-lab-real-pc-baseline-result',
);
const Key kNexusSplitLabRealDownloadButton = Key(
  'nexus-split-lab-real-download',
);

/// The opt-in Model split lab screen.
///
/// Default off: the switch starts off on every install, and normal chat, the
/// fast path and Phase A never route through this page. The lab proves the
/// versioned messages, pairing-key encryption, permission guard, ordering,
/// timeouts and failure paths on the real direct iroh link using a tiny
/// deterministic reference model.
class SplitLabPage extends StatefulWidget {
  const SplitLabPage({super.key, required this.mesh, required this.lab});

  final MeshService mesh;
  final SplitLabService lab;

  @override
  State<SplitLabPage> createState() => _SplitLabPageState();
}

class _SplitLabPageState extends State<SplitLabPage> {
  String? _peerId;
  bool _running = false;
  bool _runningPc = false;
  String? _output;
  String? _pcOutput;
  bool _realRunning = false;
  String? _realOutput;
  bool _baselineRunning = false;
  String? _baselineOutput;
  bool _downloadingModel = false;
  double _downloadProgress = 0;
  String? _downloadError;

  @override
  void initState() {
    super.initState();
    unawaited(widget.lab.checkRealModelPresent());
    final List<mesh_svc.PairedDevice> peers = widget.mesh.pairedDevices;
    if (peers.isNotEmpty) {
      _peerId = peers.first.id;
      for (final mesh_svc.PairedDevice peer in peers) {
        unawaited(widget.mesh.requestPermissionState(peer.id));
      }
    }
  }

  Future<void> _askPermission(String peerId, String peerName) async {
    final bool sent = await widget.mesh.requestPermission(
      peerId,
      NexusPermission.runSplitModels,
      reason: 'Model split lab',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          sent
              ? 'Asked $peerName for “Help run split AI models”.'
              : 'Could not reach $peerName to ask.',
        ),
      ),
    );
  }

  Future<void> _run() async {
    final String? peerId = _peerId;
    if (peerId == null || _running) return;
    setState(() {
      _running = true;
      _output = null;
      _pcOutput = null;
    });
    final SplitRunResult result = await widget.lab.runOnPeer(peerId);
    String line;
    if (result.ok) {
      final ReferenceModel model = await ReferenceModel.load();
      final String text = model.detokenize(result.tokens);
      line =
          'Split ran on ${result.tokens.length} tokens. '
          'One-device match: ${result.matchedOneDevice == true ? 'yes' : 'no'}.'
          '${text.isEmpty ? '' : '\nText: $text'}';
    } else {
      final String action = result.failureAction ==
              SplitFailureAction.stopAndOfferPc
          ? 'Stopped after the first token — try on the PC.'
          : 'Stopped before the first token — would fall back to Phase A.';
      line = 'Failure: ${result.errorCode}. $action';
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _output = line;
    });
  }

  Future<void> _tryPc() async {
    if (_runningPc) return;
    setState(() {
      _runningPc = true;
      _pcOutput = null;
    });
    final ReferenceModel model = await ReferenceModel.load();
    final PcReferenceResult pc = await widget.lab.runOnOneDevice();
    final String text = model.detokenize(pc.tokens);
    if (!mounted) return;
    setState(() {
      _runningPc = false;
      _pcOutput =
          'One-device reference ran on ${pc.tokens.length} tokens in '
          '${pc.elapsedMs} ms.'
          '${text.isEmpty ? '' : '\nText: $text'}';
    });
  }

  Future<void> _downloadRealModel() async {
    if (_downloadingModel) return;
    setState(() {
      _downloadingModel = true;
      _downloadProgress = 0;
      _downloadError = null;
    });
    bool ok = false;
    try {
      ok = await OnDeviceModel(choice: OnDeviceModelChoice.llama).download(
        onProgress: (double progress) {
          if (mounted) setState(() => _downloadProgress = progress);
        },
      );
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _downloadingModel = false;
      _downloadError = ok
          ? null
          : 'The download did not finish. Check your connection and try again.';
    });
    await widget.lab.checkRealModelPresent();
  }

  Future<void> _runReal(String peerId) async {
    if (_realRunning) return;
    setState(() {
      _realRunning = true;
      _realOutput = null;
    });
    final RealRunReport report = await widget.lab.runRealOnPeer(peerId);
    String line;
    if (report.ok) {
      final SplitMetrics m = report.result.metrics;
      final String text = (report.answer ?? '').trim();
      line =
          'Split ran on ${report.result.tokens.length} tokens.\n'
          'First token: ${m.firstTokenMs} ms '
          '(prepare ${m.prepareMs} ms, phone prefix ${m.prefixMs} ms, '
          'prefill ${m.prefillMs} ms).\n'
          'Speed: ${m.decodeTokensPerSecond.toStringAsFixed(1)} tokens/s '
          'decode, ${m.tokensPerSecond.toStringAsFixed(1)} overall.\n'
          'Per-token round trip: mean ${m.meanStepRttMs} ms '
          '(min ${m.minStepRttMs}, max ${m.maxStepRttMs}, '
          'jitter ${m.jitterMs} ms).\n'
          'Bytes per token: ${m.lastRunBytesPerToken.toStringAsFixed(1)}.\n'
          'Phone weights loaded: '
          '${(report.phoneModelBytes / (1024 * 1024)).toStringAsFixed(0)} MB '
          '+ KV '
          '${(report.phoneKvBytes / (1024 * 1024)).toStringAsFixed(1)} MB.'
          '${text.isEmpty ? '' : '\nAnswer: $text'}';
    } else {
      line = report.plainFailure;
    }
    if (!mounted) return;
    setState(() {
      _realRunning = false;
      _realOutput = line;
    });
  }

  Future<void> _runRealBaseline() async {
    if (_baselineRunning) return;
    setState(() {
      _baselineRunning = true;
      _baselineOutput = null;
    });
    final RealBaselineResult? baseline = await widget.lab.runRealOnOneDevice();
    if (!mounted) return;
    setState(() {
      _baselineRunning = false;
      if (baseline == null) {
        _baselineOutput =
            'The PC baseline could not run. Check that Llama 3.2 1B is in '
            'Documents on the PC, and that enough memory is free.';
      } else {
        final String text = baseline.answer.trim();
        _baselineOutput =
            'PC alone: first token ${baseline.firstTokenMs} ms '
            '(prefill), '
            '${baseline.decodeTokensPerSecond.toStringAsFixed(1)} tokens/s '
            'decode, ${baseline.tokensPerSecond.toStringAsFixed(1)} overall, '
            'load ${baseline.loadMs} ms, '
            'weights ${(baseline.modelBytes / (1024 * 1024)).toStringAsFixed(0)} '
            'MB + KV ${(baseline.modelKvBytes / (1024 * 1024)).toStringAsFixed(1)} MB.\n'
            'Per-token round trip: mean ${baseline.meanStepRttMs} ms.\n'
            'Tokens: ${baseline.tokens.length}.'
            '${text.isEmpty ? '' : '\nAnswer: $text'}';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        title: const Text(kSplitLabTitle),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.mesh, widget.lab]),
        builder: (BuildContext context, Widget? _) {
          final SplitLabService lab = widget.lab;
          final bool enabled = lab.enabled;
          final IrohLink? iroh = lab.iroh;
          final List<mesh_svc.PairedDevice> peers = widget.mesh.pairedDevices;
          final SplitRunResult? last = lab.lastResult;
          final SplitGateDecision? gate = lab.lastGate;
          final bool canRun =
              enabled && !lab.busy && !_running && _peerId != null;
          // The system navigation bar is part of the screen: the last button
          // must clear it, or it sits under the phone's own keys.
          final EdgeInsets bars = MediaQuery.paddingOf(context);
          return ListView(
            padding: EdgeInsets.fromLTRB(
              NexusLayout.gutter + bars.left,
              8,
              NexusLayout.gutter + bars.right,
              28 + bars.bottom,
            ),
            children: <Widget>[
              NexusRow(
                title: 'Enable Model split lab',
                subtitle: enabled
                    ? 'On. Lab only — the fast path and Phase A are untouched.'
                    : kSplitLabOffLine,
                leading: const NexusIconTile(Icons.science_outlined),
                trailing: Switch(
                  key: kNexusSplitLabSwitch,
                  value: enabled,
                  onChanged: (bool value) =>
                      unawaited(lab.setEnabled(value)),
                ),
                onTap: () => unawaited(lab.setEnabled(!enabled)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 10),
                child: Text(
                  key: kNexusSplitLabStatus,
                  _linkStatus(iroh),
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
              ),
              const NexusSectionLabel('Paired device (PC stage)'),
              if (peers.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    'No paired devices yet. Pair the PC first.',
                    style: NexusType.rowMeta(c),
                  ),
                )
              else
                for (final mesh_svc.PairedDevice peer in peers)
                  _peerTile(context, c, peer, lab),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: kNexusSplitLabRunButton,
                  onPressed: canRun ? _run : null,
                  icon: _running
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow_rounded),
                  label: Text(_running ? 'Running…' : 'Run reference split'),
                ),
              ),
              if (_output != null || last != null) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  key: kNexusSplitLabResult,
                  _output ?? splitResultText(last!),
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
              ],
              if (last != null &&
                  !last.ok &&
                  last.failureAction == SplitFailureAction.stopAndOfferPc)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: OutlinedButton.icon(
                    key: kNexusSplitTryPcButton,
                    onPressed: _runningPc ? null : _tryPc,
                    icon: const Icon(Icons.desktop_windows_outlined),
                    label: Text(_runningPc ? 'Running on PC…' : 'Try on the PC'),
                  ),
                ),
              if (_pcOutput != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  _pcOutput!,
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
              ],
              const NexusSectionLabel('Local measurements'),
              _metricsBox(c, lab),
              const NexusSectionLabel('Gate before real chat'),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                child: Text(
                  key: kNexusSplitLabGate,
                  gate == null
                      ? 'No gate result yet. Phase A stays the only chat path.'
                      : '${gate.promote ? 'Promote candidate' : 'Keep Phase A'} — '
                            '${gate.reason}'
                            '${lab.lastPcOnlyMs == null ? '' : '\nPC-only reference: ${lab.lastPcOnlyMs} ms'}',
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
              ),
              const NexusSectionLabel('Llama 3.2 1B split'),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                child: Text(
                  'Phone: embedding + layers 0–7 · PC: layers 8–15, output + '
                  'sampling.',
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
              ),
              const SizedBox(height: 8),
              _realModelTile(context, c, lab),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: kNexusSplitLabRealRunButton,
                  onPressed:
                      enabled &&
                          !lab.realBusy &&
                          !_realRunning &&
                          _peerId != null &&
                          lab.realModelPresent == true &&
                          !_downloadingModel
                      ? () => unawaited(_runReal(_peerId!))
                      : null,
                  icon: (_realRunning || lab.realBusy)
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow_rounded),
                  label: Text(
                    (_realRunning || lab.realBusy)
                        ? 'Running Llama split…'
                        : 'Run Llama split',
                  ),
                ),
              ),
              if (lab.realPhase.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    key: kNexusSplitLabRealProgress,
                    '${lab.realPhase}'
                    '${lab.realProgressTokens > 0 ? ' (${lab.realProgressTokens} tokens)' : ''}',
                    style: NexusType.rowMeta(c).copyWith(height: 1.4),
                  ),
                ),
              if (_realOutput != null || lab.lastRealRun != null) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  key: kNexusSplitLabRealResult,
                  _realOutput ??
                      (lab.lastRealRun!.ok
                          ? 'Split ran on ${lab.lastRealRun!.result.tokens.length} tokens.'
                          : lab.lastRealRun!.plainFailure),
                  style: NexusType.rowMeta(c).copyWith(height: 1.45),
                ),
              ],
              if (Platform.isLinux || Platform.isWindows || Platform.isMacOS)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: OutlinedButton.icon(
                    key: kNexusSplitLabRealPcBaselineButton,
                    onPressed: (_baselineRunning || lab.realBusy)
                        ? null
                        : () => unawaited(_runRealBaseline()),
                    icon: const Icon(Icons.desktop_windows_outlined),
                    label: Text(
                      _baselineRunning || lab.realBusy
                          ? 'Running on the PC…'
                          : 'Run Llama on the PC alone',
                    ),
                  ),
                ),
              if (_baselineOutput != null || lab.lastRealBaseline != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  key: kNexusSplitLabRealPcBaseline,
                  _baselineOutput ??
                      'PC alone ran on ${lab.lastRealBaseline!.tokens.length} '
                      'tokens: '
                      '${lab.lastRealBaseline!.decodeTokensPerSecond.toStringAsFixed(1)} '
                      'tokens/s decode, first token '
                      '${lab.lastRealBaseline!.firstTokenMs} ms.',
                  style: NexusType.rowMeta(c).copyWith(height: 1.45),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _realModelTile(
    BuildContext context,
    NexusUiColors c,
    SplitLabService lab,
  ) {
    final bool? present = lab.realModelPresent;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            present == null
                ? 'Checking for the Llama 3.2 1B model…'
                : present
                ? 'Llama 3.2 1B Q4_K_M is ready on this device (771 MB).'
                : 'Llama 3.2 1B Q4_K_M is not on this phone yet (771 MB).',
            style: NexusType.rowMeta(c).copyWith(height: 1.4),
          ),
          if (_downloadingModel) ...<Widget>[
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _downloadProgress),
            const SizedBox(height: 4),
            Text(
              'Downloading… ${(_downloadProgress * 100).round()}%',
              style: NexusType.rowMeta(c),
            ),
          ],
          if (_downloadError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_downloadError!, style: NexusType.rowMeta(c)),
            ),
          if (present == false)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: OutlinedButton.icon(
                key: kNexusSplitLabRealDownloadButton,
                onPressed: _downloadingModel
                    ? null
                    : () => unawaited(_downloadRealModel()),
                icon: const Icon(Icons.download_rounded),
                label: const Text('Download Llama 3.2 1B'),
              ),
            ),
        ],
      ),
    );
  }

  String _linkStatus(IrohLink? link) {
    if (link == null) {
      return 'Direct iroh link: unavailable in this build. The lab needs the '
          'shared iroh endpoint with relays and hosted discovery off.';
    }
    if (link.status != IrohStatus.ready) {
      return 'Direct iroh link: ${link.status.name}. Turn on “Reach this '
          'device from anywhere (iroh)” in Settings and keep both devices on '
          'the same local network.';
    }
    return 'Direct iroh link ready. Relays: off. Hosted discovery: off. '
        'One shared endpoint — no second listening port.';
  }

  Widget _peerTile(
    BuildContext context,
    NexusUiColors c,
    mesh_svc.PairedDevice peer,
    SplitLabService lab,
  ) {
    final bool selected = _peerId == peer.id;
    final bool granted = widget.mesh
        .peerGrants(peer.id)
        .contains(NexusPermission.runSplitModels);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        key: ValueKey<String>('split-peer-${peer.id}'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _peerId = peer.id),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? c.accent : c.hairline,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    selected
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    size: 20,
                    color: selected ? c.accent : c.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      peer.name,
                      style: NexusType.rowTitle(c).copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    peer.irohTicket.isEmpty ? 'No direct ticket' : 'Direct ticket',
                    style: NexusType.rowMeta(c),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                granted
                    ? 'Allows “Help run split AI models”.'
                    : 'Has not allowed “Help run split AI models” yet.',
                style: NexusType.rowMeta(c),
              ),
              if (!granted)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: OutlinedButton(
                    key: kNexusSplitLabAskPermission,
                    onPressed: () => unawaited(_askPermission(peer.id, peer.name)),
                    child: const Text('Ask this PC'),
                  ),
                ),
              if (lab.busy)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Running a session…', style: NexusType.rowMeta(c)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _metricsBox(NexusUiColors c, SplitLabService lab) {
    final SplitMetrics m = lab.metrics;
    String list(List<int> values) =>
        values.isEmpty ? '—' : '${values.join(', ')} ms';
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.hairline),
      ),
      child: Text(
        key: kNexusSplitLabMetrics,
        'Prepare: ${m.prepareMs} ms\n'
        'Prefill: ${m.prefillMs} ms\n'
        'Time between tokens: ${list(m.tokenIntervalsMs)}\n'
        'Round-trip: mean ${m.meanRttMs} ms; samples ${list(m.rttMs)}\n'
        'Jitter: ${m.jitterMs} ms\n'
        'Bytes per token: ${m.bytesPerToken.toStringAsFixed(1)}\n'
        'Aborts: ${m.aborts}; fallbacks: ${m.fallbacks}; '
        'PC offers: ${m.pcOffers}\n'
        'Runs: ${m.runs}; tokens: ${m.tokens}',
        style: NexusType.rowMeta(c).copyWith(height: 1.45),
      ),
    );
  }
}
