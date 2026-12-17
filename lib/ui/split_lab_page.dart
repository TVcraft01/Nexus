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

  @override
  void initState() {
    super.initState();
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
          return ListView(
            padding: const EdgeInsets.fromLTRB(
              NexusLayout.gutter,
              8,
              NexusLayout.gutter,
              28,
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
            ],
          );
        },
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
