// The model gallery: the one place a user sees which models exist, which ones
// this phone can run, what is already downloaded, and how to get one.
//
// The list comes from Hugging Face on open, grouped into plain sections and
// sorted by fit for this phone. The rows, status line and downloads all read
// the real files on disk, so the gallery, Settings and the chat chip cannot
// disagree. Delete lives here, on each downloaded model's own row.

part of '../main_ui.dart';

/// The row in Settings that opens the gallery.
const Key kNexusModelGalleryRow = Key('nexus-model-gallery-row');

/// The small link in chat above the composer.
const Key kNexusOpenModelGallery = Key('nexus-open-model-gallery');

/// The status line at the top of the gallery.
const Key kNexusGalleryStatusText = Key('nexus-gallery-status');

/// The error notice in the gallery after a failed or cancelled download.
const Key kNexusGalleryError = Key('nexus-gallery-error');

/// The notice shown when the live Hugging Face list could not load.
const Key kNexusGalleryNotice = Key('nexus-gallery-notice');

/// The line saying the list came from Hugging Face.
const Key kNexusGallerySource = Key('nexus-gallery-source');

/// The Cancel button while a model is downloading.
const Key kNexusCancelDownload = Key('nexus-cancel-download');

/// The one-line suggestion shown when a paired PC can run a bigger model.
const Key kNexusPcSuggestion = Key('nexus-pc-suggestion');
const String kPcBiggerModelText =
    'Bigger model: Llama 3.2 3B — runs on your PC.';

/// The real model gallery.
class ModelGalleryPage extends StatefulWidget {
  const ModelGalleryPage({
    super.key,
    this.onDevice,
    this.vision,
    this.ramProbe,
    this.pcPeers,
    this.catalogLoader,
    this.visionSupportedOverride,
  });

  /// The service the gallery reads its files from. Null uses the app's own;
  /// a test points it at a temp directory so no 470 MB download is needed.
  final OnDeviceAiService? onDevice;

  /// The vision service. Null uses the app's own.
  final VlmVisionService? vision;

  /// Reads this device's RAM. Null asks the real device.
  final Future<int?> Function()? ramProbe;

  /// Paired devices for the PC suggestion. Null reads the app's pairings.
  final List<PairedDevice>? pcPeers;

  /// Loads the Hugging Face catalog. Null asks Hugging Face live; a test can
  /// supply a fixed catalog so no socket is needed.
  final Future<HuggingFaceCatalogResult> Function()? catalogLoader;

  /// Whether this platform can use vision models. Null asks the real engine.
  final bool? visionSupportedOverride;

  @override
  State<ModelGalleryPage> createState() => _ModelGalleryPageState();
}

class _ModelGalleryPageState extends State<ModelGalleryPage> {
  late final OnDeviceAiService _onDevice =
      widget.onDevice ?? OnDeviceAiService();

  late final VlmVisionService _vision =
      widget.vision ?? VlmVisionService.instance;

  OnDeviceModel get _model => _onDevice.model;

  ModelGalleryState? _state;
  HuggingFaceCatalogResult? _catalog;
  Map<String, bool> _visionPresent = const <String, bool>{};
  int? _ramBytes;
  bool _loading = true;

  String? _downloadingId;
  double _progress = 0;
  bool _cancelRequested = false;
  String? _error;
  int _downloadSeq = 0;

  bool get _visionSupported =>
      widget.visionSupportedOverride ?? VisionEngine.isSupported;

  Future<int?> _probeRam() async {
    if (widget.ramProbe != null) return widget.ramProbe!();
    return readDeviceRamBytes();
  }

  Future<Map<String, bool>> _readVisionPresence() async {
    final Map<String, bool> present = <String, bool>{};
    for (final VisionModelPair pair in kVisionPairs) {
      present[pair.id] = await _vision.filesFor(pair).isPresent();
    }
    return present;
  }

  Future<void> _loadAll() async {
    final Future<HuggingFaceCatalogResult> catalogFuture =
        widget.catalogLoader?.call() ?? HuggingFaceCatalog.load();
    final int? ram = await _probeRam();
    final ModelGalleryState state = await readAndSyncModelGalleryState(
      model: _model,
      ramBytes: ram,
    );
    HuggingFaceCatalogResult catalog;
    try {
      catalog = await catalogFuture;
    } on Object {
      catalog = HuggingFaceCatalog.saved();
    }
    final Map<String, bool> visionPresent = await _readVisionPresence();
    if (!mounted) return;
    setState(() {
      _ramBytes = ram;
      _state = state;
      _catalog = catalog;
      _visionPresent = visionPresent;
      _loading = false;
    });
  }

  Future<void> _refresh() async {
    final int? ram = _ramBytes ?? await _probeRam();
    final ModelGalleryState state = await readAndSyncModelGalleryState(
      model: _model,
      ramBytes: ram,
    );
    final Map<String, bool> visionPresent = await _readVisionPresence();
    if (!mounted) return;
    setState(() {
      _ramBytes = ram;
      _state = state;
      _visionPresent = visionPresent;
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadAll());
  }

  /// A chat model built with the live Hugging Face details, writing to the
  /// choice's normal file.
  OnDeviceModel _modelForDownload(GalleryModel entry) {
    final OnDeviceModelChoice choice = entry.choice!;
    final LlmModel weights = LlmModel(
      name: choice.weights.name,
      url: entry.downloadUrl,
      sha256: entry.sha256,
      bytes: entry.weightsSizeBytes,
    );
    return OnDeviceModel(
      model: weights,
      choice: choice,
      directory: _model.directory,
      engine: _model.engine,
    );
  }

  /// A vision pair with the live Hugging Face details, using the pair's normal
  /// local file names.
  VisionModelPair _visionPairFor(GalleryModel entry) {
    final VisionModelPair pair = entry.visionPair!;
    final String? projectorUrl = entry.projectorUrl;
    final int? projectorBytes = entry.projectorSizeBytes;
    final String? projectorSha = entry.projectorSha256;
    if (!entry.fromHuggingFace ||
        projectorUrl == null ||
        projectorBytes == null ||
        projectorSha == null) {
      return pair;
    }
    return VisionModelPair(
      id: pair.id,
      label: pair.label,
      blurb: pair.blurb,
      weights: LlmModel(
        name: pair.weights.name,
        url: entry.downloadUrl,
        sha256: entry.sha256,
        bytes: entry.weightsSizeBytes,
      ),
      projector: LlmModel(
        name: pair.projector.name,
        url: projectorUrl,
        sha256: projectorSha,
        bytes: projectorBytes,
      ),
      workingSetBytes: pair.workingSetBytes,
      prompt: pair.prompt,
    );
  }

  Future<void> _startDownload(GalleryModel entry) async {
    if (_downloadingId != null) return;
    final int seq = ++_downloadSeq;
    setState(() {
      _downloadingId = entry.id;
      _progress = 0;
      _error = null;
      _cancelRequested = false;
    });
    final OnDeviceModel? target = entry.choice == null
        ? null
        : _modelForDownload(entry);
    final VisionModelFiles? visionFiles = entry.visionPair == null
        ? null
        : _vision.filesFor(_visionPairFor(entry));
    final bool ok = target != null
        ? await target.download(
            onProgress: (double progress) {
              if (!mounted || seq != _downloadSeq) return;
              setState(() => _progress = progress.clamp(0.0, 1.0));
            },
          )
        : await visionFiles!.download(
            onProgress: (double progress) {
              if (!mounted || seq != _downloadSeq) return;
              setState(() => _progress = progress.clamp(0.0, 1.0));
            },
          );
    if (!mounted || seq != _downloadSeq) return;
    if (_cancelRequested) {
      // A cancel that arrived just as the file finished must still leave the
      // phone as the user asked: nothing downloaded.
      if (target != null) {
        await target.delete();
      } else {
        await visionFiles!.delete();
      }
      if (!mounted) return;
      setState(() {
        _downloadingId = null;
        _error = 'Download cancelled. Nothing was kept.';
      });
      await _refresh();
      return;
    }
    if (ok) {
      if (entry.choice != null) {
        await ModelChoice.instance.select(entry.choice!);
      } else {
        await _vision.refresh();
      }
      if (!mounted) return;
      setState(() {
        _downloadingId = null;
        _error = null;
      });
      await _refresh();
      return;
    }
    // A failed pair download can leave the first verified file behind (for
    // example the weights when the projector fails). Remove it so the phone
    // is left with nothing. Chat downloads already removed their part.
    if (target != null) {
      await target.delete();
    } else {
      await visionFiles!.delete();
    }
    if (!mounted) return;
    setState(() {
      _downloadingId = null;
      _error =
          'Download failed. Check your internet and try again. '
          'Nothing was kept.';
    });
    await _refresh();
  }

  Future<void> _cancelDownload() async {
    final String? id = _downloadingId;
    if (id == null) return;
    final GalleryModel? entry = _catalog?.byId(id);
    if (entry == null) return;
    setState(() => _cancelRequested = true);
    if (entry.choice != null) {
      await _modelForDownload(entry).cancelDownload();
    } else {
      await _vision.filesFor(_visionPairFor(entry)).cancelDownload();
    }
  }

  Future<void> _use(GalleryModel entry) async {
    if (_downloadingId != null || entry.choice == null) return;
    await ModelChoice.instance.select(entry.choice!);
    if (!mounted) return;
    setState(() => _error = null);
    await _refresh();
  }

  Future<void> _confirmDelete(GalleryModel entry) async {
    if (_downloadingId != null) return;
    final String message = entry.visionPair != null
        ? 'This frees ${entry.megabytes} MB from ${entry.label}, but photos '
              'will go back to basic reading on this phone.'
        : 'This frees ${entry.megabytes} MB from ${entry.label}, but you will '
              'not be able to chat offline with it.';
    final bool confirmed = await showNexusConfirm(
      context,
      title: kNexusDeleteModelTitle,
      message: message,
      confirmLabel: 'Delete',
    );
    if (!confirmed || !mounted) return;
    setState(() => _error = null);
    int freed;
    if (entry.choice != null) {
      final OnDeviceModelChoice choice = entry.choice!;
      freed = await _model.withChoice(choice).delete();
      await _refresh();
      if (choice == ModelChoice.instance.choice) {
        final OnDeviceModelChoice? ready = _state?.readyChoice;
        if (ready != null) await ModelChoice.instance.select(ready);
      }
    } else {
      freed = await _vision.filesFor(entry.visionPair!).delete();
      await _vision.refresh();
      await _refresh();
    }
    if (!mounted) return;
    final int megabytes = (freed + 1024 * 1024 - 1) ~/ (1024 * 1024);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Freed $megabytes MB.')));
  }

  /// The paired PC that can run a bigger model, or null.
  ///
  /// A paired desktop is the peer this suggestion is for. Its shared RAM is
  /// used when it is known (a small PC is skipped); when an older pairing did
  /// not carry RAM, the desktop is still offered because the PC, not the
  /// phone, would run the bigger model. An online peer is preferred, but a
  /// paired PC that is asleep is still the PC the user owns.
  PairedDevice? get _pcPeer {
    final List<PairedDevice> devices =
        widget.pcPeers ?? PairedDevices.instance.devices;
    PairedDevice? paired;
    for (final PairedDevice device in devices) {
      if (device.isThisDevice) continue;
      final String where =
          '${device.name} ${device.detail} ${device.platform}'.toLowerCase();
      final bool computer =
          device.ollama ||
          where.contains('pc') ||
          where.contains('desktop') ||
          where.contains('windows') ||
          where.contains('linux') ||
          where.contains('mac');
      if (!computer) continue;
      final int? ram = device.ramBytes;
      if (ram != null && ram <= kComfortablePcRamBytes) continue;
      if (device.online) return device;
      paired ??= device;
    }
    return paired;
  }

  Widget _sectionTitle(BuildContext context, GallerySection section) {
    final c = context.ui;
    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 8),
      child: Text(
        section.title,
        key: ValueKey<String>('section-${section.name}'),
        style: NexusType.rowTitle(
          c,
        ).copyWith(fontSize: 19, fontWeight: FontWeight.w700),
      ),
    );
  }

  Widget _noteCard(
    BuildContext context,
    String text, {
    Key? key,
  }) {
    final c = context.ui;
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.hairline),
        borderRadius: const BorderRadius.all(NexusLayout.tile),
      ),
      child: Text(
        text,
        style: NexusType.rowMeta(c).copyWith(fontSize: 15, height: 1.4),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final ModelGalleryState? state = _state;
    final HuggingFaceCatalogResult? catalog = _catalog;
    final PairedDevice? peer = _pcPeer;
    final int? ram = _ramBytes;
    final bool mainSupported = state?.supported ?? false;
    final bool visionSupported = _visionSupported;
    final String? downloadingId = _downloadingId;

    final List<GalleryModel> mainModels = catalog == null
        ? const <GalleryModel>[]
        : HuggingFaceCatalog.sortedForPhone(
            catalog.inSection(GallerySection.main),
            ramBytes: ram,
            supported: mainSupported,
          );
    final List<GalleryModel> visionModels = catalog == null
        ? const <GalleryModel>[]
        : HuggingFaceCatalog.sortedForPhone(
            catalog.inSection(GallerySection.vision),
            ramBytes: ram,
            supported: visionSupported,
          );
    // The one "Best for this phone" row: the same rule the welcome screen
    // recommends by, so both screens name the same model.
    final GalleryModel? bestMain = bestModelForPhone(
      mainModels,
      ramBytes: ram,
      supported: mainSupported,
    );

    return Scaffold(
      backgroundColor: c.background,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 10, 16, 6),
              child: Row(
                children: <Widget>[
                  IconButton(
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: Icon(
                      Icons.arrow_back_rounded,
                      color: c.textStrong,
                      size: 28,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      kModelGalleryTitle,
                      style: NexusType.rowTitle(c).copyWith(
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 6, 18, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: c.surface,
                        border: Border.all(color: c.hairline),
                        borderRadius: const BorderRadius.all(
                          NexusLayout.card,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            'On this phone',
                            style: NexusType.rowMeta(c).copyWith(fontSize: 14),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _loading
                                ? 'Checking…'
                                : (state?.statusText ??
                                      kNoModelInstalledLabel),
                            key: kNexusGalleryStatusText,
                            style: NexusType.rowTitle(c).copyWith(
                              fontSize: 21,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (peer != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Container(
                        key: kNexusPcSuggestion,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: c.accent.withValues(alpha: 0.10),
                          border: Border.all(
                            color: c.accent.withValues(alpha: 0.3),
                          ),
                          borderRadius: const BorderRadius.all(
                            NexusLayout.tile,
                          ),
                        ),
                        child: Row(
                          children: <Widget>[
                            Icon(
                              Icons.computer_rounded,
                              color: c.accent,
                              size: 22,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                kPcBiggerModelText,
                                style: NexusType.rowTitle(
                                  c,
                                ).copyWith(fontSize: 15.5, height: 1.3),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_error != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Container(
                        key: kNexusGalleryError,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: c.danger.withValues(alpha: 0.12),
                          border: Border.all(
                            color: c.danger.withValues(alpha: 0.45),
                          ),
                          borderRadius: const BorderRadius.all(
                            NexusLayout.tile,
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(
                              Icons.warning_amber_rounded,
                              color: c.danger,
                              size: 22,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                _error!,
                                style: NexusType.rowTitle(
                                  c,
                                ).copyWith(fontSize: 15.5, height: 1.35),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (_loading)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Row(
                          children: <Widget>[
                            SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: c.accent,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Loading models from Hugging Face…',
                                style: NexusType.rowMeta(
                                  c,
                                ).copyWith(fontSize: 15),
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (catalog != null) ...<Widget>[
                      if (catalog.notice != null)
                        Container(
                          key: kNexusGalleryNotice,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: c.danger.withValues(alpha: 0.08),
                            border: Border.all(
                              color: c.danger.withValues(alpha: 0.3),
                            ),
                            borderRadius: const BorderRadius.all(
                              NexusLayout.tile,
                            ),
                          ),
                          child: Row(
                            children: <Widget>[
                              Icon(
                                Icons.cloud_off_rounded,
                                color: c.danger,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  catalog.notice!,
                                  style: NexusType.rowMeta(c).copyWith(
                                    fontSize: 14.5,
                                    height: 1.35,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        Row(
                          key: kNexusGallerySource,
                          children: <Widget>[
                            Icon(
                              Icons.cloud_done_outlined,
                              color: c.textMuted,
                              size: 19,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                kHfLiveNotice,
                                style: NexusType.rowMeta(
                                  c,
                                ).copyWith(fontSize: 14.5),
                              ),
                            ),
                          ],
                        ),
                      _sectionTitle(context, GallerySection.main),
                      for (final GalleryModel entry in mainModels)
                        _GalleryModelRow(
                          key: ValueKey<String>('model-row-${entry.id}'),
                          entry: entry,
                          downloaded:
                              state?.entryFor(entry.choice!).downloaded ?? false,
                          canRun:
                              state?.entryFor(entry.choice!).canRun ?? false,
                          reason: state?.entryFor(entry.choice!).reason ?? '',
                          active: state?.readyChoice == entry.choice,
                          best: entry == bestMain,
                          vision: false,
                          downloading: downloadingId == entry.id,
                          busy: downloadingId != null &&
                              downloadingId != entry.id,
                          progress: _progress,
                          onDownload: () => unawaited(_startDownload(entry)),
                          onCancel: () => unawaited(_cancelDownload()),
                          onUse: () => unawaited(_use(entry)),
                          onDelete: () => unawaited(_confirmDelete(entry)),
                        ),
                      _sectionTitle(context, GallerySection.vision),
                      if (!visionSupported)
                        _noteCard(
                          context,
                          'Vision models are not supported on this phone.',
                        )
                      else ...<Widget>[
                        for (final GalleryModel entry in visionModels)
                          _GalleryModelRow(
                            key: ValueKey<String>('model-row-${entry.id}'),
                            entry: entry,
                            downloaded: _visionPresent[entry.id] ?? false,
                            canRun: entry.fits(
                              ramBytes: ram,
                              supported: visionSupported,
                            ),
                            reason: entry.reason(
                              ramBytes: ram,
                              supported: visionSupported,
                            ),
                            active: false,
                            best:
                                entry == visionModels.first &&
                                entry.fits(
                                  ramBytes: ram,
                                  supported: visionSupported,
                                ),
                            vision: true,
                            downloading: downloadingId == entry.id,
                            busy: downloadingId != null &&
                                downloadingId != entry.id,
                            progress: _progress,
                            onDownload: () => unawaited(_startDownload(entry)),
                            onCancel: () => unawaited(_cancelDownload()),
                            onUse: () {},
                            onDelete: () => unawaited(_confirmDelete(entry)),
                          ),
                      ],
                      _sectionTitle(context, GallerySection.voice),
                      _noteCard(
                        context,
                        'Speech to text and spoken replies use your phone’s own '
                        'voice tools. No voice model can be downloaded yet.',
                        key: const ValueKey<String>('section-voice-note'),
                      ),
                      _sectionTitle(context, GallerySection.decision),
                      _noteCard(
                        context,
                        'Plans and phone actions use your main chat model or '
                        'your PC. No separate decision model can be downloaded '
                        'yet.',
                        key: const ValueKey<String>('section-decision-note'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The maker's logo next to a gallery row. Bundled assets, so the logo is
/// always there, even when Hugging Face is unreachable.
class _MakerLogo extends StatelessWidget {
  const _MakerLogo({required this.entry});

  final GalleryModel entry;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Semantics(
      label: '${entry.maker} logo',
      image: true,
      child: Container(
        width: 44,
        height: 44,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: const BorderRadius.all(Radius.circular(10)),
          border: Border.all(color: c.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: Image.asset(
          entry.logoAsset,
          fit: BoxFit.contain,
          errorBuilder:
              (BuildContext context, Object error, StackTrace? stackTrace) =>
                  Center(
                    child: Text(
                      entry.maker.isEmpty ? '?' : entry.maker[0],
                      style: const TextStyle(
                        color: Colors.black87,
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
        ),
      ),
    );
  }
}

/// A small readable tag on a gallery row: the top-row "Best for this phone"
/// badge, or the "Uncensored" label on models that really are uncensored.
class _GalleryTag extends StatelessWidget {
  const _GalleryTag({super.key, required this.text, required this.best});

  final String text;
  final bool best;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: best ? c.accent.withValues(alpha: 0.16) : c.raised,
        border: Border.all(
          color: best
              ? c.accent.withValues(alpha: 0.5)
              : c.textMuted.withValues(alpha: 0.65),
        ),
        borderRadius: const BorderRadius.all(Radius.circular(999)),
      ),
      child: Text(
        text,
        style: NexusType.rowMeta(c).copyWith(
          fontSize: 13,
          height: 1.1,
          fontWeight: FontWeight.w700,
          letterSpacing: 0,
          color: best ? c.accent : c.textStrong,
        ),
      ),
    );
  }
}

/// One model row in the gallery: logo, name, size, what it is good for, its
/// state, and the actions it offers. Delete lives only on this row.
class _GalleryModelRow extends StatelessWidget {
  const _GalleryModelRow({
    super.key,
    required this.entry,
    required this.downloaded,
    required this.canRun,
    required this.reason,
    required this.active,
    required this.best,
    required this.vision,
    required this.downloading,
    required this.busy,
    required this.progress,
    required this.onDownload,
    required this.onCancel,
    required this.onUse,
    required this.onDelete,
  });

  final GalleryModel entry;
  final bool downloaded;
  final bool canRun;
  final String reason;
  final bool active;
  final bool best;
  final bool vision;
  final bool downloading;
  final bool busy;
  final double progress;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onUse;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final bool muted = !canRun;
    final int percent = (progress * 100).round();
    final ButtonStyle deleteStyle = OutlinedButton.styleFrom(
      minimumSize: const Size(84, 44),
      foregroundColor: muted ? c.textMuted : c.danger,
      side: BorderSide(
        color: (muted ? c.textMuted : c.danger).withValues(alpha: 0.6),
      ),
      textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
    );
    return Opacity(
      opacity: muted ? 0.55 : 1,
      child: Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.hairline),
          borderRadius: const BorderRadius.all(NexusLayout.card),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _MakerLogo(entry: entry),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              entry.label,
                              style: NexusType.rowTitle(c).copyWith(
                                fontSize: 19,
                                fontWeight: FontWeight.w700,
                                color: muted ? c.textMuted : c.textStrong,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${entry.megabytes} MB',
                            style: NexusType.rowMeta(c).copyWith(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: muted ? c.textMuted : c.textStrong,
                            ),
                          ),
                        ],
                      ),
                      if (best || entry.uncensored) ...<Widget>[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: <Widget>[
                            if (best)
                              _GalleryTag(
                                key: ValueKey<String>('best-${entry.id}'),
                                text: 'Best for this phone',
                                best: true,
                              ),
                            if (entry.uncensored)
                              _GalleryTag(
                                key: ValueKey<String>(
                                  'uncensored-${entry.id}',
                                ),
                                text: 'Uncensored',
                                best: false,
                              ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 6),
                      Text(
                        entry.blurb,
                        style: NexusType.rowMeta(
                          c,
                        ).copyWith(fontSize: 14.5, height: 1.4),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (muted) ...<Widget>[
              Text(
                'Cannot run on this phone',
                style: NexusType.rowTitle(c).copyWith(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w600,
                  color: c.textMuted,
                ),
              ),
              if (reason.isNotEmpty) ...<Widget>[
                const SizedBox(height: 3),
                Text(
                  reason,
                  style: NexusType.rowMeta(
                    c,
                  ).copyWith(fontSize: 14, color: c.textMuted),
                ),
              ],
              if (downloaded) ...<Widget>[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: OutlinedButton(
                    key: ValueKey<String>('delete-${entry.id}'),
                    onPressed: busy ? null : onDelete,
                    style: deleteStyle,
                    child: const Text('Delete'),
                  ),
                ),
              ],
            ] else if (downloading) ...<Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Downloading ${entry.label}',
                      style: NexusType.rowTitle(c).copyWith(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '$percent%',
                    style: NexusType.rowTitle(c).copyWith(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: const BorderRadius.all(NexusLayout.tile),
                child: LinearProgressIndicator(
                  key: ValueKey<String>('model-progress-${entry.id}'),
                  value: progress,
                  minHeight: 8,
                  backgroundColor: c.raised,
                  color: c.accent,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '$percent% of ${entry.megabytes} MB — keep Nexus open',
                style: NexusType.rowMeta(c).copyWith(fontSize: 14),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: OutlinedButton(
                  key: kNexusCancelDownload,
                  onPressed: onCancel,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(100, 44),
                    foregroundColor: c.danger,
                    side: BorderSide(color: c.danger.withValues(alpha: 0.6)),
                    textStyle: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('Cancel'),
                ),
              ),
            ] else if (downloaded) ...<Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.check_circle_rounded, color: c.accent, size: 22),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      active ? 'Downloaded · in use' : 'Downloaded',
                      style: NexusType.rowTitle(c).copyWith(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!vision && !active) ...<Widget>[
                    OutlinedButton(
                      key: ValueKey<String>('use-${entry.id}'),
                      onPressed: busy ? null : onUse,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(76, 44),
                        textStyle: const TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      child: const Text('Use'),
                    ),
                    const SizedBox(width: 8),
                  ],
                  OutlinedButton(
                    key: ValueKey<String>('delete-${entry.id}'),
                    onPressed: busy ? null : onDelete,
                    style: deleteStyle,
                    child: const Text('Delete'),
                  ),
                ],
              ),
            ] else ...<Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Download',
                      style: NexusType.rowTitle(c).copyWith(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  FilledButton(
                    key: ValueKey<String>('download-${entry.id}'),
                    onPressed: busy ? null : onDownload,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(120, 46),
                      textStyle: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    child: const Text('Download'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
