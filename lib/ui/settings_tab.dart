// Settings and the pages it opens: appearance, voice, the brain, the memory
// vault and the privacy pages.
//
// A part of the shell rather than a library: these pages read and write the
// app-wide settings singletons and the shell's own rows, confirmations and
// keys.

part of '../main_ui.dart';

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

/// The single status line on the Settings AI section.
const Key kNexusSettingsAiStatus = Key('nexus-settings-ai-status');

/// The key on the Brain section's download bar — the filled part, so a test can
/// read how far along a fetch is without measuring pixels. Kept for older
/// tests; the gallery now owns downloads.
const Key kNexusBrainProgress = Key('nexus-brain-progress');

/// The same bar, for the vision model. Two downloads share one bar widget, and
/// two bars on screen at once would need to be told apart by a test.
const Key kNexusVisionProgress = Key('nexus-vision-progress');

/// The desktop-only row that opens the phone pairing code.
const Key kNexusPairPhoneRow = Key('nexus-pair-phone-row');

/// The switch that lets text copied here reach paired devices. Off on a fresh
/// install, and the row says so in the same breath as what it does.
const Key kNexusClipboardSyncToggle = Key('nexus-clipboard-sync-toggle');

/// The row that pushes what is on the clipboard right now, without waiting for
/// the next copy.
const Key kNexusSendClipboard = Key('nexus-send-clipboard');

/// The row that opens the Server Agent — the only screen in the app that can
/// change a machine other than this one.
const Key kNexusServerAgentRow = Key('nexus-server-agent-row');

/// The switch that makes this phone listen for the wake word ("Nexus").
const Key kNexusWakeWordToggle = Key('nexus-wake-word-toggle');

/// The switch that keeps the wake word listening in the background service.
const Key kNexusBackgroundListenToggle = Key(
  'nexus-background-listen-toggle',
);

/// The row that explains and opens Android's battery optimization setting.
const Key kNexusBatteryOptimizationRow = Key(
  'nexus-battery-optimization-row',
);

/// The Voice & speech row that opens the voice training flow.
const Key kNexusVoiceTrainingRow = Key('nexus-voice-training-row');

/// The switch that offers the File manager tab. Off on a fresh install.
const Key kNexusAdvancedRow = Key('nexus-advanced-row');

/// The switch that lets paired devices reach this one from anywhere (iroh).
const Key kNexusIrohReachRow = Key('nexus-iroh-reach-row');

/// The settings screen: appearance, voice, the brain, privacy, and what this
/// build is.
/// The row that opens Automations, on a build that can run them.
const Key kNexusAutomationsRow = Key('nexus-automations-row');

/// The plain-text discovery status under Settings → Devices.
const Key kNexusDiscoveryStatusLine = Key('nexus-discovery-status-line');

/// The Settings row that opens the per-device Permissions screen.
const Key kNexusPermissionsRow = Key('nexus-permissions-row');

/// The Settings row that erases every local Nexus key, token, chat,
/// voiceprint, profile setting and log. Kept apart from the older Privacy row
/// that only clears memory and chats: this one is the full local erase.
const Key kNexusEraseLocalData = Key('nexus-erase-local-data');
const String kNexusEraseLocalDataRow = 'Erase all local data';
const String kNexusEraseLocalDataTitle = 'Erase all local Nexus data?';

class SettingsTab extends StatefulWidget {
  const SettingsTab({
    super.key,
    // Legacy appearance fields kept optional so direct callers keep building;
    // the app root drives the five-colour theme through the fields below.
    this.darkMode = false,
    this.onDarkModeChanged,
    this.followSystem = true,
    this.onFollowSystemChanged,
    this.accent = NexusAccent.purple,
    this.onAccentChanged,
    this.theme,
    this.customThemes = const <NexusThemeSpec>[],
    this.onThemeSelected,
    this.onCustomThemeSaved,
    this.onCustomThemeDeleted,
    this.scrollController,
    this.onDevice,
    this.vision,
    this.refreshEpoch = 0,
    this.mesh,
    this.services,
  });

  /// Everything the launch started, when there was a launch.
  ///
  /// It reaches exactly one row here: Automations, which is the only screen on
  /// this page about something that is not this device's own setting. Null is a
  /// widget test that pumped the tab on its own, which is also why the row is
  /// absent rather than disabled.
  final AppServices? services;

  /// The running mesh, when the shell started one.
  ///
  /// It reaches exactly one row here: "Pair Phone". That page's code has to
  /// carry a mesh pairing as well as a transfer token, and the pairing is the
  /// mesh's to mint — a code without one is a scan that pairs files only, which
  /// the phone now refuses with a sentence about updating.
  final MeshService? mesh;

  /// The appearance on screen right now — which, while [followSystem] is on, is
  /// the phone's answer rather than the user's.
  final bool darkMode;

  final ValueChanged<bool>? onDarkModeChanged;

  /// Whether the phone's own light/dark setting is the one in charge.
  final bool followSystem;

  final ValueChanged<bool>? onFollowSystemChanged;

  /// Legacy single-colour accent, kept for direct callers.
  final NexusAccent accent;
  final ValueChanged<NexusAccent>? onAccentChanged;

  /// The five-colour theme currently in force.
  final NexusThemeSpec? theme;

  /// The user's own saved themes.
  final List<NexusThemeSpec> customThemes;

  final ValueChanged<NexusThemeSpec>? onThemeSelected;
  final ValueChanged<NexusThemeSpec>? onCustomThemeSaved;
  final ValueChanged<String>? onCustomThemeDeleted;

  /// The list's scroll position, owned by the shell so that arriving on this
  /// screen always starts at the top. Null builds one of its own, which is what
  /// a widget test that pumps the tab by itself gets.
  final ScrollController? scrollController;

  /// The on-device brain the Brain section manages. Null builds the real one;
  /// a test supplies one pointed at a temp directory, which is what makes the
  /// status, download and delete rows provable without 470 MB or a platform
  /// channel.
  final OnDeviceAiService? onDevice;

  /// The eyes the Vision rows manage. Null builds the app's own service; a test
  /// supplies one whose files are a temp directory, which is what makes the
  /// download, the delete and the "not here" row provable without 1.8 GB.
  final VlmVisionService? vision;

  /// Bumped by the shell each time this tab is opened.
  ///
  /// The Brain section asks where answers come from once, on mount, because
  /// that question costs a file check and an HTTP probe. Keeping that answer for
  /// ever is the bug this exists to stop: on a phone whose PC's Ollama starts
  /// after Nexus did, the row said "No AI" for the rest of the session while
  /// answers worked. A changed number means "you are being looked at again", so
  /// the answer is re-read — and while the reading is in flight the row says so.
  final int refreshEpoch;

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  /// Whether anything in the Voice section can be switched on this device. The
  /// wake word is Android-only (openWakeWord over ONNX Runtime) and spoken
  /// replies are the platform's own TTS, wired up for Android here; a device
  /// with neither gets no Voice section rather than a screen of dead switches.
  bool get _voiceSupported =>
      DeviceCapabilities.current.supportsWakeWord ||
      DeviceCapabilities.current.supportsSpokenReplies;

  /// The brain whose files the AI section reports.
  late final OnDeviceAiService _onDevice =
      widget.onDevice ?? OnDeviceAiService();

  /// The one truth about every model, read from the files on disk.
  ModelGalleryState? _gallery;

  /// The selection itself, shared with the brain — not a copy of it. A switch
  /// made in the gallery is what the next question loads.
  late final ModelChoice _choice = ModelChoice.instance;

  /// The scroll position, either the shell's or this screen's own.
  late final ScrollController _scroll =
      widget.scrollController ?? ScrollController();

  /// Seven taps on the version row toggle the hidden Developer Logs tab: the
  /// first seven open it, the next seven hide it again. The counter resets after
  /// a few seconds so a slow reader does not unlock it by opening About seven
  /// times over a week.
  ///
  /// It is a toggle rather than one-way because the tab is reached by accident
  /// as well as on purpose: a user tapping an About row out of curiosity should
  /// be able to put the screen back where they found it.
  int _versionTaps = 0;
  Timer? _versionTapReset;

  /// True while the full local erase is running, so a double tap cannot run
  /// two wipes at once.
  bool _erasingAllLocalData = false;

  /// Developer and test tools stay folded away until asked for.
  bool _advancedOpen = false;

  /// The PC's proactive help setting and log, shared by the three rows and
  /// the pages they open.
  late final ProactiveHelpController _proactive = ProactiveHelpController();

  void _versionTapped() {
    _versionTapReset?.cancel();
    _versionTapReset = Timer(const Duration(seconds: 3), () {
      _versionTaps = 0;
    });
    _versionTaps++;
    if (_versionTaps < 7) return;
    _versionTaps = 0;
    _versionTapReset?.cancel();
    final bool unlocking = !LogService.instance.developerUnlocked;
    unawaited(LogService.instance.setDeveloperMode(unlocking));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: ValueKey<String>(
            unlocking ? 'developer-mode-unlocked' : 'developer-mode-locked',
          ),
          content: Text(
            unlocking ? 'Developer Mode Unlocked!' : 'Developer Mode Locked',
          ),
        ),
      );
  }

  @override
  void dispose() {
    _versionTapReset?.cancel();
    _proactive.dispose();
    _choice.removeListener(_onModelChoiceChanged);
    // Only a controller this state made is this state's to free; the shell's
    // outlives the tab it lent it to.
    if (widget.scrollController == null) _scroll.dispose();
    super.dispose();
  }

  /// The selection changed — here, or somewhere else that shares it — so the
  /// rows that describe it are re-read rather than re-rendered from the old
  /// model's size and state.
  void _onModelChoiceChanged() {
    if (!mounted) return;
    setState(() {});
    unawaited(_refreshBrain());
  }

  /// Turns the anywhere link on or off, and remembers it.
  ///
  /// Off closes the endpoint before the flag is written: a switch that says
  /// off while a route is still open is the one thing this row must never do.
  Future<void> _setIrohReach(bool value) async {
    final MeshService? mesh = widget.mesh;
    final IrohLink? link = mesh?.irohLink;
    if (mesh == null || link == null) return;
    if (!value) await link.setEnabled(false);
    mesh.store.irohReach = value;
    if (mounted) setState(() {});
    await mesh.store.save();
    if (value) {
      // The seed is only read on the way back on, and never leaves memory.
      await link.setEnabled(true, secret: await irohSecretForThisDevice());
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refreshBrain());
    _choice.addListener(_onModelChoiceChanged);
    _proactive.bind(widget.mesh);
  }

  @override
  void didUpdateWidget(covariant SettingsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The tab was just opened again: re-read the brain, so the rows describe
    // the moment the user is looking at them rather than the moment the app
    // started. The number is a signal and never a value.
    if (oldWidget.mesh != widget.mesh) {
      _proactive.bind(widget.mesh);
    }
    if (oldWidget.refreshEpoch != widget.refreshEpoch) {
      unawaited(_refreshBrain());
      unawaited(_proactive.refresh());
    }
  }

  /// Re-reads the real model state from the files on disk.
  Future<void> _refreshBrain() async {
    await _choice.ensureLoaded();
    final int? ram = await readDeviceRamBytes();
    final ModelGalleryState gallery = await readAndSyncModelGalleryState(
      model: _onDevice.model,
      ramBytes: ram,
    );
    if (!mounted) return;
    setState(() => _gallery = gallery);
  }

  /// Opens the real model gallery and re-reads the state when the user returns.
  Future<void> _openModelGallery() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext routeContext) => ModelGalleryPage(
          onDevice: widget.onDevice,
          vision: widget.vision,
        ),
      ),
    );
    if (!mounted) return;
    await _refreshBrain();
  }

  /// True from the tap on "Send this clipboard" until the mesh has answered:
  /// one send per tap, and the row shows that it is working.
  bool _sendingClip = false;

  /// Turns clipboard sync on or off. The mesh reads the flag per copy, so this
  /// is the whole change — no restart, and the next copy is the one affected.
  Future<void> _setClipboardSync(bool value) async {
    final MeshService? mesh = widget.mesh;
    if (mesh == null || mesh.store.clipboardSync == value) return;
    setState(() => mesh.store.clipboardSync = value);
    unawaited(mesh.store.save());
  }

  /// Turns chat sync on or off. The permission is still per device, and
  /// local-only/incognito chats never leave this device either way.
  Future<void> _setChatSync(bool value) async {
    final MeshService? mesh = widget.mesh;
    if (mesh == null || mesh.store.chatSyncEnabled == value) return;
    setState(() => mesh.store.chatSyncEnabled = value);
    ChatSyncBridge.enabled.value = value;
    unawaited(mesh.store.save());
    unawaited(mesh.pushChatSync());
  }

  /// Sends what is on this device's clipboard now, and says what happened.
  ///
  /// Reading and sending are one action: a text this screen never read is a
  /// text the user cannot see going out, so the clipboard is read first and a
  /// read that answers nothing is reported rather than treated as a quiet
  /// success. The count is the mesh's own — a peer that did not take the copy
  /// (offline, or not active) is not counted as one that did.
  Future<void> _sendClipboard() async {
    final MeshService? mesh = widget.mesh;
    if (mesh == null || _sendingClip) return;
    setState(() => _sendingClip = true);
    String? text;
    try {
      text = await mesh.clipboard.readText();
    } catch (_) {
      text = null;
    }
    final bool empty = text == null || text.trim().isEmpty;
    final int sent = empty ? 0 : await mesh.broadcastClipboard(text);
    if (!mounted) return;
    setState(() => _sendingClip = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: ValueKey<String>(
            empty
                ? 'clipboard-send-empty'
                : sent == 0
                ? 'clipboard-send-nobody'
                : 'clipboard-send-done',
          ),
          content: Text(
            empty
                ? 'Nothing to send — copy some text first.'
                : sent == 0
                ? 'No paired device took it. Check that one is online.'
                : 'Sent to $sent ${sent == 1 ? 'device' : 'devices'}.',
          ),
        ),
      );
  }

  /// True while a release check is in flight, so a second tap cannot start a
  /// second request or stack two dialogs.
  bool _checkingUpdate = false;

  /// True while the PC update is downloading and being handed to Android.
  bool _updatingFromPc = false;

  void _notice(String text, {int seconds = 5}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          duration: Duration(seconds: seconds),
        ),
      );
  }

  Future<void> _showPcUpdateError(String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey<String>('pc-update-error'),
        backgroundColor: dialogContext.ui.surface,
        title: Text('Update failed', style: NexusType.rowTitle(dialogContext.ui)),
        content: Text(
          message,
          key: const ValueKey<String>('pc-update-error-message'),
          style: NexusType.rowMeta(dialogContext.ui).copyWith(height: 1.4),
        ),
        actions: <Widget>[
          FilledButton(
            key: const ValueKey<String>('pc-update-error-ok'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  /// Downloads the signed update from the paired PC, checks its size and
  /// sha256, then opens Android's installer. A bad file is deleted before the
  /// installer is called and the phone stays on the old build.
  Future<void> _installPcUpdate(
    PairedDevice device,
    PcUpdateInfo info,
  ) async {
    if (_updatingFromPc) return;
    setState(() => _updatingFromPc = true);
    final NavigatorState nav = Navigator.of(context, rootNavigator: true);
    bool dialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: AlertDialog(
            key: const ValueKey<String>('pc-update-progress'),
            backgroundColor: dialogContext.ui.surface,
            content: Row(
              children: <Widget>[
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    'Downloading Nexus ${info.label} from your PC…',
                    style: NexusType.rowMeta(
                      dialogContext.ui,
                    ).copyWith(height: 1.4),
                  ),
                ),
              ],
            ),
          ),
        ),
      ).whenComplete(() => dialogOpen = false),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    PcDownloadResult result;
    try {
      final String controlKey =
          await widget.mesh?.controlKeyFor(device.id) ?? '';
      result = await PcUpdate.download(
        device,
        info,
        controlKey: controlKey,
        onProgress: (double p) {
          debugPrint('NEXUS update: downloading ${(p * 100).round()}%');
        },
      );
    } catch (_) {
      result = const PcDownloadResult.failed(
        kBadDownloadMessage,
        badDownload: true,
      );
    }
    if (dialogOpen && nav.mounted) nav.pop();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted) return;
    setState(() => _updatingFromPc = false);
    if (!result.ok || result.path == null) {
      debugPrint('NEXUS update: refused — ${result.message}');
      await _showPcUpdateError(result.message);
      return;
    }
    await PcUpdate.markPendingInstall(info);
    final UpdateApply outcome = await Updater.applyUpdate(result.path!);
    if (!mounted) return;
    if (outcome == UpdateApply.failed) {
      await _showPcUpdateError(
        'Could not open the Android installer. Try again.',
      );
      return;
    }
    final String? note = updateHandoffNote(outcome);
    if (note != null) _notice(note);
  }

  /// On Android asks the paired PC first for a newer build and shows the PC
  /// prompt. Without Wi-Fi it says so calmly; with no pairing it gives no
  /// update prompt. Other platforms keep the GitHub release check.
  Future<void> _checkForUpdates() async {
    if (_checkingUpdate || _updatingFromPc) return;
    setState(() => _checkingUpdate = true);

    if (defaultTargetPlatform == TargetPlatform.android) {
      if (!await PcUpdate.isOnWifi()) {
        if (!mounted) return;
        setState(() => _checkingUpdate = false);
        _notice('Connect to Wi-Fi to check your PC for updates.');
        return;
      }
      final PairedDevice? device = PcUpdate.findPairedPcFor(
        mesh: widget.mesh,
      );
      if (device == null) {
        if (!mounted) return;
        setState(() => _checkingUpdate = false);
        _notice('No PC is paired. Pair your PC to get updates from it.');
        return;
      }
      final int currentBuild = await installedAppBuildNumber();
      final String controlKey =
          await widget.mesh?.controlKeyFor(device.id) ?? '';
      final PcUpdateInfo? pcInfo = await PcUpdate.fetchManifest(
        device,
        controlKey: controlKey,
      );
      if (!mounted) return;
      setState(() => _checkingUpdate = false);
      if (pcInfo == null) {
        _notice(kPcUpdateOfflineMessage);
        return;
      }
      if (pcInfo.versionCode <= currentBuild) {
        _notice('Nexus is up to date!');
        return;
      }
      final bool go = await showPcUpdatePrompt(context, pcInfo);
      if (!mounted || !go) return;
      await _installPcUpdate(device, pcInfo);
      return;
    }

    final String current = await installedAppVersion();
    final UpdateCheck check = await Updater.checkForUpdate(
      currentVersion: current,
    );
    if (!mounted) return;
    setState(() => _checkingUpdate = false);

    final UpdateInfo? info = check.info;
    if (info == null) {
      final String? failure = check.failure;
      _notice(
        failure == null
            ? 'Nexus is up to date!'
            : 'Could not check for updates — $failure',
        seconds: 3,
      );
      return;
    }

    await showNexusUpdateDialog(context, info);
  }

  /// Confirms, then erases every local trace Nexus owns on this device:
  /// secure keys and tokens, paired state, chats, remembered facts,
  /// attachments, voiceprint, profile/onboarding preferences and logs. Only
  /// Nexus-owned names are removed; unrelated user files stay on disk.
  Future<void> _confirmEraseAllLocalData() async {
    if (_erasingAllLocalData) return;
    final bool confirmed = await showNexusConfirm(
      context,
      title: kNexusEraseLocalDataTitle,
      message:
          'This erases every Nexus key, token, chat, voiceprint, profile '
          'setting and log on this device. Unrelated files outside the '
          'Nexus folder stay. This cannot be undone.',
      confirmLabel: 'Erase everything',
    );
    if (!confirmed || !mounted) return;
    setState(() => _erasingAllLocalData = true);
    try {
      final MeshService? mesh = widget.mesh;
      if (mesh != null) {
        try {
          await mesh.stop();
        } catch (_) {}
      }
      // Empty live copies first so the running UI reflects the erase and does
      // not put the old data back on disk after the wipe.
      try {
        await ChatLog.instance.attach();
        await ChatLog.instance.clearAll();
      } catch (_) {}
      try {
        await MemoryService.instance.attach();
        await MemoryService.instance.clear();
      } catch (_) {}
      await SystemPrompt.instance.clear();
      CommandService.clearAllLiveMemory();
      try {
        await AttachmentStore.instance.clear();
      } catch (_) {}
      try {
        await QueryLog.i.clear();
      } catch (_) {}
      await LocalWipe.eraseAll();
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text(
              'All local Nexus data erased. Restart Nexus to set up again.',
            ),
            duration: Duration(seconds: 3),
          ),
        );
    } finally {
      if (mounted) setState(() => _erasingAllLocalData = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return NexusTabBody(
      title: context.tr('Settings'),
      child: ListView(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(
          NexusLayout.gutter,
          0,
          NexusLayout.gutter,
          28,
        ),
        children: <Widget>[
          NexusSectionLabel(context.tr('Theme'), first: true),
          _ThemeRow(
            selected: widget.theme ?? NexusThemes.defaultTheme,
            customThemes: widget.customThemes,
            onSelected: widget.onThemeSelected,
            onCustomSaved: widget.onCustomThemeSaved,
            onCustomDeleted: widget.onCustomThemeDeleted,
          ),
          NexusRow(
            title: context.tr('Customization'),
            subtitle: context.tr('App icon — and what else you can change'),
            leading: const NexusIconTile(Icons.tune_rounded),
            trailing: const NexusChevron(),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (routeContext) => const CustomizationPage(),
              ),
            ),
          ),
          // The anywhere link: the one route that works when the two devices
          // share no network. It sits beside the other tool switches because
          // that is where a person looks for a transport, and its line is the
          // switch's own state, not a promise.
          if (widget.mesh?.irohLink != null) ...<Widget>[
            NexusSectionLabel(context.tr('Network')),
            ListenableBuilder(
              listenable: widget.mesh!.irohLink!,
              builder: (BuildContext context, Widget? _) {
                final IrohLink link = widget.mesh!.irohLink!;
                final bool on = link.enabled;
                return NexusRow(
                  key: kNexusIrohReachRow,
                  title: context.tr(
                    'Reach this device from anywhere (iroh)',
                  ),
                  subtitle: link.sentence,
                  leading: const NexusIconTile(Icons.public_rounded),
                  trailing: Switch(
                    value: on,
                    onChanged: (bool value) =>
                        unawaited(_setIrohReach(value)),
                  ),
                  onTap: () => unawaited(_setIrohReach(!on)),
                );
              },
            ),
          ],
          // This phone, on a phone that has to leave work to the PC.
          //
          // iOS keeps no socket alive in the background, this build bundles no
          // wake word for it, and an app may not drive the device — so the two
          // facts a person needs are here, on the first screen, rather than in
          // a document nobody opens. The rules ask for the working half to be
          // named in the same breath (§1 honest, §7 a setting that cannot work
          // is not shown), which is why this is a statement of what does work
          // and not an apology for what does not.
          if (DeviceCapabilities.current.isIOS) ...<Widget>[
            NexusSectionLabel(context.tr('This phone')),
            NexusRow(
              title: context.tr('Light device'),
              subtitle: context.tr(
                'Pairing, files, and clipboard work here. Your PC runs the '
                'heavy AI.',
              ),
              leading: const NexusIconTile(Icons.phone_iphone_rounded),
            ),
            NexusRow(
              title: context.tr('Not on this phone'),
              subtitle: context.tr(
                'Wake word, background sync, and remote control are not '
                'available.',
              ),
              leading: const NexusIconTile(Icons.info_outline_rounded),
            ),
          ],
          if (_voiceSupported) ...<Widget>[
            NexusSectionLabel(context.tr('Voice')),
            _VoiceSettingsPage(mesh: widget.mesh),
          ],
          ProactiveHelpRows(controller: _proactive, mesh: widget.mesh),
          NexusSectionLabel(context.tr('Privacy')),
          NexusRow(
            title: context.tr('Privacy'),
            // The page is no longer only about the microphone: it holds the
            // vault, so the row has to promise that too, or the one screen that
            // shows what Nexus remembers is found by accident.
            subtitle: context.tr(
              'Voice, memory, and what stays on this device',
            ),
            leading: const NexusIconTile(Icons.privacy_tip_outlined),
            trailing: const NexusChevron(),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (routeContext) => PrivacyPage(mesh: widget.mesh),
              ),
            ),
          ),
          NexusSectionLabel(context.tr('Reset')),
          NexusRow(
            key: kNexusEraseLocalData,
            title: context.tr(kNexusEraseLocalDataRow),
            subtitle: _erasingAllLocalData
                ? context.tr('Erasing…')
                : context.tr(
                    'Delete keys, tokens, chats, voiceprint, profile and '
                    'logs on this device',
                  ),
            leading: const NexusIconTile(Icons.delete_forever_outlined),
            trailing: _erasingAllLocalData
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const NexusChevron(),
            dangerTitle: true,
            onTap: _erasingAllLocalData ? null : _confirmEraseAllLocalData,
          ),
          // Copy and paste across devices is the one capability here that acts
          // on its own the moment it is switched on, so what it does is said in
          // the row that switches it, not on a page behind it. The second row
          // is the deliberate version of the same wire: one copy, now, without
          // waiting for the user to press Ctrl+C again.
          if (widget.mesh != null) ...<Widget>[
            NexusSectionLabel(context.tr('Clipboard')),
            NexusRow(
              key: kNexusClipboardSyncToggle,
              title: context.tr('Clipboard sync'),
              subtitle: context.tr(
                'Send what you copy to paired devices — off until you turn '
                'it on',
              ),
              leading: const NexusIconTile(Icons.sync_rounded),
              trailing: Switch.adaptive(
                value: widget.mesh!.store.clipboardSync,
                onChanged: (bool value) => unawaited(_setClipboardSync(value)),
              ),
              // The whole row is the control, as it is for the appearance
              // switches above: a thumb that lands on the label is asking for
              // the same thing.
              onTap: () => unawaited(
                _setClipboardSync(!widget.mesh!.store.clipboardSync),
              ),
            ),
            NexusRow(
              key: kNexusSendClipboard,
              title: context.tr('Send this clipboard'),
              subtitle: context.tr(
                'Copy text first, then send it to your paired devices',
              ),
              leading: const NexusIconTile(Icons.send_rounded),
              // No chevron while it works: the row is a button that answers in
              // a snack bar, and a chevron would promise a page that never
              // opens.
              trailing: _sendingClip
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : null,
              onTap: _sendClipboard,
            ),
          ],
          // What Nexus may touch, and the record of what it has. The one screen
          // in the app that can take a capability away, so it sits beside the
          // privacy promise rather than inside the developer log.
          // One switch, not a section of settings: exactly one screen lives
          // behind it here, and the row says which. The Files tab is a second
          // view of the devices the Devices tab already lists — a tree, which
          // is the right shape for someone who knows the path and the wrong
          // one for someone who does not. Sending a file never needed it:
          // "send this to my PC" stays in the chat, on the file itself.
          NexusSectionLabel(context.tr('Advanced')),
          NexusRow(
            key: const Key('nexus-advanced-toggle'),
            title: context.tr('Advanced'),
            subtitle: _advancedOpen
                ? context.tr('Developer and test tools shown')
                : context.tr('Developer and test tools'),
            leading: const NexusIconTile(Icons.build_outlined),
            trailing: Icon(
              _advancedOpen
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              color: c.textMuted,
            ),
            onTap: () => setState(() => _advancedOpen = !_advancedOpen),
          ),
          if (_advancedOpen) ...<Widget>[
            AnimatedBuilder(
              animation: AdvancedMode.instance,
              builder: (BuildContext context, Widget? _) {
                final bool on = AdvancedMode.instance.enabled;
                return NexusRow(
                  key: kNexusAdvancedRow,
                  title: context.tr('File manager'),
                  subtitle: on
                      ? context.tr('On — Files is in the bar at the bottom')
                      : context.tr('Off — send files from the chat instead'),
                  leading: const NexusIconTile(Icons.folder_outlined),
                  trailing: Switch(
                    value: on,
                    onChanged: (bool value) =>
                        unawaited(AdvancedMode.instance.setEnabled(value)),
                  ),
                  onTap: () =>
                      unawaited(AdvancedMode.instance.setEnabled(!on)),
                );
              },
            ),
            NexusRow(
              key: kNexusConnectionsRow,
              title: context.tr('Connections'),
              subtitle: context.tr('What Nexus can do, and what it did lately'),
              leading: const NexusIconTile(Icons.hub_outlined),
              trailing: const NexusChevron(),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (routeContext) => const ConnectionsPage(),
                ),
              ),
            ),
          ],
          // A server is a computer the user owns, not a device Nexus paired
          // with: there is no handshake and no shared key, only a login they
          // already have. The page it opens holds the only shell text the app
          // will ever run on another machine (see server_playbooks.dart), which
          // is why it is filed under an advanced row rather than offered in the
          // chat.
          NexusSectionLabel(context.tr('Devices')),
          // Discovery is a status, not a switch: whether a device is found by
          // an announcement or by a TCP proof is the app's problem to solve,
          // and this is the one place the user can see which happened. Plain
          // text, because "found via TCP" is information, not a control.
          if (widget.mesh != null)
            AnimatedBuilder(
              animation: widget.mesh!,
              builder: (BuildContext context, Widget? _) => Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
                child: Text(
                  widget.mesh!.discoveryStatusLine,
                  key: kNexusDiscoveryStatusLine,
                  style: NexusType.rowMeta(context.ui).copyWith(height: 1.5),
                ),
              ),
            ),
          // What a paired device may ask this one to do. Here rather than on the
          // Devices list: a permission table is a setting, and the two dozen
          // rows it needs would push the devices that list exists for off the
          // screen. Nothing is pre-approved until the user chooses it.
          if (widget.mesh != null)
            NexusRow(
              key: kNexusPeerRequestsRow,
              title: context.tr('Peer requests'),
              subtitle: context.tr('What a paired device may ask this one to do'),
              leading: const NexusIconTile(Icons.notifications_active_rounded),
              trailing: const NexusChevron(),
              onTap: () => unawaited(
                showPeerRequestPolicySheet(context, mesh: widget.mesh!),
              ),
            ),
          // Per-device permissions: what each paired device is allowed to do on
          // this one, and what it has granted to this one. Starts empty.
          if (widget.mesh != null)
            NexusRow(
              key: kNexusPermissionsRow,
              title: context.tr('Permissions'),
              subtitle: context.tr('What each paired device is allowed to do here'),
              leading: const NexusIconTile(
                Icons.admin_panel_settings_outlined,
              ),
              trailing: const NexusChevron(),
              onTap: () => unawaited(
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext routeContext) =>
                        PermissionsPage(mesh: widget.mesh!),
                  ),
                ),
              ),
            ),
          if (widget.mesh != null) ...<Widget>[
            NexusSectionLabel(context.tr('Chat sync')),
            NexusRow(
              key: kNexusChatSyncToggle,
              title: context.tr('Chat sync'),
              subtitle: widget.mesh!.store.chatSyncEnabled
                  ? context.tr(
                      'Normal chats appear on your paired devices that allow chats.',
                    )
                  : context.tr('Off — every chat stays on this device.'),
              leading: const NexusIconTile(Icons.forum_outlined),
              trailing: Switch.adaptive(
                value: widget.mesh!.store.chatSyncEnabled,
                onChanged: (bool value) => unawaited(_setChatSync(value)),
              ),
              onTap: () => unawaited(
                _setChatSync(!widget.mesh!.store.chatSyncEnabled),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
              child: Text(
                context.tr(
                  'Messages, answers, titles, pins and deletes sync. Photos and '
                  'files stay on the device that has them. Incognito chats and '
                  'chats set to “Keep this chat on this device only” never sync. '
                  'Allow each device in Permissions.',
                ),
                style: NexusType.rowMeta(
                  context.ui,
                ).copyWith(height: 1.45),
              ),
            ),
          ],
          // The agent core, given a face. Only where it can really run: a
          // phone has no Ollama and no tool set, and a control that could
          // only refuse is not a control.
          if (widget.services?.agentsRunHere ?? false) ...<Widget>[
            NexusSectionLabel(context.tr('Automations')),
            NexusRow(
              key: kNexusAutomationsRow,
              title: context.tr('Automations'),
              subtitle: nexusAgentsSubtitle(widget.services!),
              leading: const NexusIconTile(Icons.smart_toy_outlined),
              trailing: const NexusChevron(),
              onTap: () {
                final AppServices services = widget.services!;
                final AgentStore? store = services.agents;
                final AgentService? service = services.agentService;
                if (store == null || service == null) return;
                unawaited(
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (BuildContext routeContext) => AgentsPage(
                        store: store,
                        service: service,
                        dashboard: services.dashboard,
                        tools: services.agentTools?.tools ?? const <Tool>[],
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
          if (_advancedOpen)
            NexusRow(
              key: kNexusServerAgentRow,
              title: context.tr('Server Agent'),
              subtitle: context.tr('Set up software on a Linux server over SSH'),
              leading: const NexusIconTile(Icons.dns_outlined),
              trailing: const NexusChevron(),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (routeContext) => const ServerAgentPage(),
                ),
              ),
            ),
          // The desktop half of pairing. A phone scans this; nobody types an
          // address, because the code already carries the one the PC found.
          if (nexusIsDesktopApp) ...<Widget>[
            NexusSectionLabel(context.tr('This PC')),
            NexusRow(
              key: kNexusPairPhoneRow,
              title: context.tr('Pair Phone'),
              subtitle: context.tr(
                'Show a code your phone scans — no address to type',
              ),
              leading: const NexusIconTile(Icons.phone_iphone_rounded),
              trailing: const NexusChevron(),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (routeContext) => PairPhonePage(mesh: widget.mesh),
                ),
              ),
            ),
          ],
          // The clean AI page: one status line, the current chat model, and
          // one clear way into the model gallery. Downloads, switching and
          // delete all live in the gallery, on each model's own row.
          NexusSectionLabel(context.tr('AI')),
          if (_gallery == null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: Text(
                  context.tr('Checking this device’s model…'),
                  style: NexusType.rowMeta(c),
                ),
              ),
            )
          else ...<Widget>[
            Padding(
              key: kNexusSettingsAiStatus,
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
              child: Row(
                children: <Widget>[
                  const NexusIconTile(Icons.memory_rounded),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _gallery!.statusWithSize,
                      style: NexusType.rowTitle(c).copyWith(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            NexusRow(
              title: context.tr('Current chat model'),
              leading: const NexusIconTile(Icons.chat_bubble_outline_rounded),
              trailing: Text(
                _gallery!.readyLabel ?? context.tr('None'),
                style: NexusType.rowMeta(c).copyWith(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: kNexusModelGalleryRow,
                  onPressed: () => unawaited(_openModelGallery()),
                  icon: const Icon(Icons.widgets_outlined, size: 22),
                  label: const Text(kModelGalleryTitle),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                    textStyle: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
          ],
          // Default-off lab: an opt-in experiment with its own switch on the
          // page. Normal chat, the fast path and Phase A never use it.
          if (_advancedOpen &&
              widget.mesh != null &&
              widget.services?.splitLab != null) ...<Widget>[
            NexusSectionLabel(context.tr('Model split lab')),
            NexusRow(
              key: kNexusSplitLabRow,
              title: kSplitLabTitle,
              subtitle: widget.services!.splitLab!.enabled
                  ? context.tr(
                      'On — opt-in test of split AI across your devices',
                    )
                  : context.tr(
                      'Off — opt-in test; normal chat stays on Phase A',
                    ),
              leading: const NexusIconTile(Icons.science_outlined),
              trailing: const NexusChevron(),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext routeContext) => SplitLabPage(
                    mesh: widget.mesh!,
                    lab: widget.services!.splitLab!,
                  ),
                ),
              ),
            ),
          ],
          // The one piece of the system turn the user owns. It is not a chat
          // message and it is not memory: a name or a language asked for here
          // applies to every answer, including the first one after a restart.
          if (_advancedOpen) const _SystemPromptField(),
          NexusSectionLabel(context.tr('About')),
          NexusRow(
            title: context.tr(kNexusCheckUpdatesRow),
            subtitle: _checkingUpdate
                ? context.tr('Checking your PC for the newest build…')
                : context.tr('Check your PC for a newer build'),
            leading: const NexusIconTile(Icons.system_update_alt_rounded),
            // No chevron: this row does not open anything. A chevron that only
            // starts a network request reads as a page the tap failed to open.
            // The spinner is the row's whole answer, and the snack bar after it
            // says what the check found.
            trailing: _checkingUpdate || _updatingFromPc
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : null,
            onTap: _checkForUpdates,
          ),
          // The build's own name, not a description of what is not wired yet:
          // the row used to read "UI shell preview — no model attached" while
          // the model was answering questions, which is the kind of line a user
          // reads once and then trusts.
          NexusRow(
            key: const ValueKey<String>('app-version-row'),
            title: context.tr('Version'),
            subtitle:
                'Nexus $appVersion — on-device answers, no account, no cloud',
            leading: const NexusIconTile(Icons.info_outline_rounded),
            trailing: Text(appVersion, style: NexusType.rowMeta(c)),
            onTap: _versionTapped,
          ),
          const _AppLanguageRow(),
        ],
      ),
    );
  }
}

/// The custom system prompt, in place under the Brain status row.
///
/// A real field rather than a dialog behind a row: the instruction is short,
/// the user wants to reread it while editing it, and a setting that describes
/// every answer should be visible where the answer's source is described. The
/// write is per keystroke and deliberately not awaited; a preference write must
/// never make typing wait.
class _SystemPromptField extends StatefulWidget {
  const _SystemPromptField();

  @override
  State<_SystemPromptField> createState() => _SystemPromptFieldState();
}

class _SystemPromptFieldState extends State<_SystemPromptField> {
  late final SystemPrompt _prompt = SystemPrompt.instance;
  late final TextEditingController _controller = TextEditingController(
    text: _prompt.text,
  );

  @override
  void initState() {
    super.initState();
    unawaited(
      _prompt.attach().then((_) {
        if (!mounted) return;
        if (_controller.text.trim().isEmpty && _prompt.text.isNotEmpty) {
          _controller.text = _prompt.text;
          _controller.selection = TextSelection.collapsed(
            offset: _controller.text.length,
          );
        }
        setState(() {});
      }),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const NexusIconTile(Icons.edit_note_rounded),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('System prompt', style: NexusType.rowTitle(c)),
                    const SizedBox(height: 3),
                    Text(
                      'Applies to every chat. Example: “The user’s name is '
                      'TVCraft. Always answer in French.”',
                      style: NexusType.rowMeta(c),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('nexus-system-prompt'),
            controller: _controller,
            minLines: 2,
            maxLines: 5,
            maxLength: kSystemPromptLimit,
            textCapitalization: TextCapitalization.sentences,
            style: NexusType.rowTitle(c)
                .copyWith(fontSize: 14, fontWeight: FontWeight.w400),
            decoration: InputDecoration(
              hintText: 'Custom instructions for Nexus',
              hintStyle: NexusType.hint(c).copyWith(fontSize: 14),
              filled: true,
              fillColor: c.surface,
              counterStyle: NexusType.rowMeta(c).copyWith(fontSize: 10.5),
              enabledBorder: OutlineInputBorder(
                borderRadius: const BorderRadius.all(NexusLayout.tile),
                borderSide: BorderSide(color: c.hairline),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: const BorderRadius.all(NexusLayout.tile),
                borderSide: BorderSide(color: c.accent),
              ),
            ),
            onChanged: _prompt.setTextSoon,
          ),
          const SizedBox(height: 8),
          // Honest expectations. The 1B on the A25 followed a name but ignored
          // "answer in French", and a field that promises more than the model
          // can do is a field the user blames themselves for. The example is
          // deliberately a short fact rather than an instruction.
          Text(
            'Note: Small on-device models may ignore complex instructions. '
            'For best results, keep it brief (e.g., \'My name is TVCraft\').',
            key: const Key('nexus-system-prompt-note'),
            style: NexusType.rowMeta(c).copyWith(height: 1.45),
          ),
        ],
      ),
    );
  }
}

/// One model in the picker: what it is, whether it is on the disk, and whether
/// it is the one the brain will load.
///
/// A row rather than a radio button in a dialog: the two models differ by size
/// and by what that size buys, and a user choosing between 470 MB and 770 MB
/// should be able to read both sentences at once. The tick is the selection —
/// one of them is always selected, so this is a choice with a current answer,
/// not a checkbox.
class _ModelChoiceRow extends StatelessWidget {
  const _ModelChoiceRow({
    required this.choice,
    required this.selected,
    required this.present,
    this.canRun = true,
    this.reason = '',
    required this.onTap,
  });

  final OnDeviceModelChoice choice;
  final bool selected;

  /// Whether these weights are on this device. Drives the subtitle, not the
  /// selection: a model that has not been downloaded yet can still be chosen.
  final bool present;

  /// Whether this phone can run the model at all.
  final bool canRun;

  /// Short reason when [canRun] is false.
  final String reason;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final int megabytes = choice.weights.megabytes;
    final Widget row = NexusRow(
      title: choice.label,
      subtitle: !canRun
          ? '$megabytes MB · Cannot run on this phone\n'
                '${reason.isEmpty ? 'Not enough RAM on this phone' : reason}'
          : present
          ? '$megabytes MB · Downloaded\n${choice.blurb}'
          : '$megabytes MB · Download\n${choice.blurb}',
      leading: NexusIconTile(
        present && selected ? Icons.memory_rounded : Icons.memory_outlined,
      ),
      trailing: !canRun
          ? null
          : (present && selected
                ? Icon(Icons.check_circle, size: 20, color: c.accent)
                : const NexusChevron()),
      onTap: canRun ? onTap : null,
    );
    return canRun ? row : Opacity(opacity: 0.55, child: row);
  }
}

/// One vision model in the Brain section: what it is, whether it is on the
/// disk, and no way to be *selected*.
///
/// There is nothing to switch between, which is the one way these rows differ
/// from [_ModelChoiceRow]: the service uses the best installed model that fits,
/// and ML Kit when none does. So the tick reports the download rather than a
/// preference, and a tap on an undownloaded row is the download.
class _VisionChoiceRow extends StatelessWidget {
  const _VisionChoiceRow({
    required this.pair,
    required this.present,
    required this.onTap,
  });

  /// The model this row is about.
  final VisionModelPair pair;

  /// Whether both files are on this device.
  final bool present;

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return NexusRow(
      title: pair.label,
      subtitle: present
          ? '${pair.megabytes} MB · on this device\n${pair.blurb}'
          : '${pair.megabytes} MB · tap to download\n${pair.blurb}',
      leading: NexusIconTile(
        present ? Icons.visibility_rounded : Icons.visibility_outlined,
      ),
      trailing: present
          ? Icon(Icons.check_circle, size: 20, color: c.accent)
          : const NexusChevron(),
      onTap: onTap,
    );
  }
}

/// The download in progress: one row saying how far along it is, and one thin
/// bar underneath that the eye can read from across a room.
///
/// A bar rather than only a percentage because the number is the detail and the
/// bar is the answer: 470 MB is minutes of waiting, and a user who can see it
/// moving knows the app is working.
class _BrainProgress extends StatelessWidget {
  const _BrainProgress({
    required this.progress,
    required this.label,
    required this.megabytes,
    this.barKey = kNexusBrainProgress,
    this.onCancel,
  });

  /// 0 to 1, from [Llm.download] through [OnDeviceAiService.download].
  final double progress;

  final String label;
  final int megabytes;

  /// The filled part's key. Two downloads share this widget, and a test that
  /// cannot say which bar it measured has measured neither.
  final Key barKey;

  /// Stops the fetch. Null draws no Cancel button.
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final int percent = (progress * 100).round();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const NexusIconTile(Icons.downloading_rounded),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('Downloading $label', style: NexusType.rowTitle(c)),
                    const SizedBox(height: 3),
                    Text(
                      '$percent% of $megabytes MB — keep Nexus open',
                      style: NexusType.rowMeta(c),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Text('$percent%', style: NexusType.rowMeta(c)),
            ],
          ),
          if (onCancel != null) ...<Widget>[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton(
                key: const ValueKey<String>('settings-cancel-download'),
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
          ],
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: const BorderRadius.all(NexusLayout.tile),
            child: SizedBox(
              height: 4,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ColoredBox(color: c.raised),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      key: barKey,
                      widthFactor: progress.clamp(0.0, 1.0),
                      heightFactor: 1,
                      child: ColoredBox(color: c.accent),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Customization
// ---------------------------------------------------------------------------

/// One group on the Customization page: the section label and the rows under
/// it.
///
/// The page is a list of these rather than a hand-written column of widgets, so
/// the options still to come — accent colour, type, motion — arrive as one more
/// entry with a row each. The page's layout, its scrolling, the row anatomy and
/// the way a choice is stored all stay as they are.
@immutable
class NexusCustomizationSection {
  const NexusCustomizationSection({required this.label, required this.rows});

  /// The group's heading, e.g. "Launcher icon".
  final String label;

  /// The rows under it, in the order they are shown.
  final List<Widget> rows;
}

/// What each icon mode means, in the same words the row and the picker use.
String _iconModeMeaning(IconMode mode) => switch (mode) {
  IconMode.light => 'Always the light mark.',
  IconMode.dark => 'Always the dark mark.',
  IconMode.auto => 'Follows the system theme.',
};

/// Everything about how Nexus looks: what the Settings row of the same name
/// pushes to.
///
/// It is the one place in the shell wired to real behaviour — [IconService],
/// which stores the choice and tells Android which launcher alias to enable —
/// because the launcher mark lives in the app manifest and cannot be faked in
/// the UI layer. Every other setting on this page can be.
class CustomizationPage extends StatefulWidget {
  const CustomizationPage({super.key});

  @override
  State<CustomizationPage> createState() => _CustomizationPageState();
}

class _CustomizationPageState extends State<CustomizationPage> {
  /// The mode the row shows. Held here so a tap redraws the row at once; the
  /// truth still lives in [IconService].
  IconMode _iconMode = IconService.instance.mode;

  @override
  void initState() {
    super.initState();
    // The stored choice arrives asynchronously — it is a preference read — so
    // the row corrects itself from the settled service rather than staying on
    // the default it was first built with. attach() is idempotent, and it is
    // also what keeps Auto following the system theme while the app runs.
    unawaited(
      IconService.instance.attach().then((_) {
        if (mounted) setState(() => _iconMode = IconService.instance.mode);
      }),
    );
  }

  /// What the icon row says: the chosen mode, and the one platform that can act
  /// on it.
  String _iconSubtitle() {
    if (!IconService.instance.switchingSupported) {
      return 'Light, Dark or Auto — the launcher mark switches on Android.';
    }
    return _iconModeMeaning(_iconMode);
  }

  /// Every group on the page, in the order it is shown: adding an option is
  /// adding a section here and nothing else.
  List<NexusCustomizationSection> _sections() => <NexusCustomizationSection>[
    NexusCustomizationSection(
      label: 'Launcher icon',
      rows: <Widget>[
        NexusRow(
          title: 'App icon',
          subtitle: _iconSubtitle(),
          leading: const NexusIconTile(Icons.apps_outlined),
          trailing: _IconModeValue(mode: _iconMode),
          onTap: _chooseIcon,
        ),
      ],
    ),
  ];

  /// The icon picker: three choices, one tap. The choice goes to [IconService],
  /// which stores it and switches the launcher alias — this only reports the
  /// outcome, and says so plainly when Android refuses the switch or when this
  /// platform has no icon to switch.
  Future<void> _chooseIcon() async {
    final IconMode? chosen = await showModalBottomSheet<IconMode>(
      context: context,
      builder: (sheetContext) => _IconPicker(current: _iconMode),
    );
    if (chosen == null || !mounted) return;
    setState(() => _iconMode = chosen);
    await IconService.instance.setMode(chosen);
    if (!mounted) return;
    final String? failure = IconService.instance.failure;
    if (failure != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Icon not switched: $failure')));
    } else if (!IconService.instance.switchingSupported) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Saved — the launcher mark switches on Android'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(title: const Text('Customization')),
      body: ListView(
        // The gesture bar is drawn over the screen, not below it. A list that
        // ends at a fixed 28 leaves its last row under that bar on every phone
        // with no navigation buttons — which is now most of them.
        padding: EdgeInsets.fromLTRB(
          NexusLayout.gutter,
          8,
          NexusLayout.gutter,
          28 + MediaQuery.paddingOf(context).bottom,
        ),
        children: <Widget>[
          for (final section in _sections()) ...<Widget>[
            NexusSectionLabel(section.label),
            ...section.rows,
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 24, 4, 0),
            child: Text(
              'Accent colour, type and motion join this page the same way — one '
              'row each.',
              style: NexusType.rowMeta(c).copyWith(height: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}

/// The icon row's value: the mode in force, then the chevron that says the row
/// opens something.
class _IconModeValue extends StatelessWidget {
  const _IconModeValue({required this.mode});

  final IconMode mode;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(mode.label, style: NexusType.rowMeta(context.ui)),
        const NexusChevron(),
      ],
    );
  }
}

/// The icon picker: the three marks, the one in force ticked.
///
/// A sheet in the shell's own idiom, offering the same three choices, in the
/// same words, to the same [IconService] the row does; only the chrome is the
/// shell's.
class _IconPicker extends StatelessWidget {
  const _IconPicker({required this.current});

  /// The mode in force when the sheet opened.
  final IconMode current;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Center(
              child: Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: c.raised,
                  borderRadius: const BorderRadius.all(Radius.circular(2)),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Text('App icon', style: NexusType.rowTitle(c)),
            const SizedBox(height: 6),
            Text(
              'Android names the launcher icon in the app manifest: the switch '
              'takes effect at once, and the phone redraws it a moment later. '
              'Only Android can do this — the choice is remembered either way.',
              style: NexusType.rowMeta(c).copyWith(height: 1.5, fontSize: 11.5),
            ),
            const SizedBox(height: 10),
            for (final mode in IconMode.values)
              NexusRow(
                title: mode.label,
                subtitle: _iconModeMeaning(mode),
                // The tick says which mark is in force to the eye; the
                // semantics label says it to a screen reader, which cannot see
                // a tick.
                semanticLabel: mode == current
                    ? '${mode.label}. ${_iconModeMeaning(mode)} Selected'
                    : '${mode.label}. ${_iconModeMeaning(mode)}',
                trailing: mode == current
                    ? Icon(Icons.check_rounded, size: 20, color: c.accent)
                    : null,
                onTap: () => Navigator.of(context).pop(mode),
              ),
          ],
        ),
      ),
    );
  }
}

/// The one pushed page in the shell, so the back gesture has something real to
/// do: the voice controls the Settings tab points at.
class _VoiceSettingsPage extends StatefulWidget {
  const _VoiceSettingsPage({this.mesh});

  /// The running mesh owns the store where the choice is saved. Null only in
  /// a widget test that pumps the page with no app services behind it.
  final MeshService? mesh;

  @override
  State<_VoiceSettingsPage> createState() => _VoiceSettingsPageState();
}

class _VoiceSettingsPageState extends State<_VoiceSettingsPage> {
  late final VoiceSettings _voice = VoiceSettings.instance;
  bool _wakeBusy = false;
  bool _batteryIgnoring = false;

  /// The saved voice training, or null when this phone has none yet.
  VoiceTrainingProfile? _training;

  /// The saved voiceprint, or null when this phone has none yet.
  Voiceprint? _voiceprint;

  @override
  void initState() {
    super.initState();
    _voice.addListener(_onVoiceChanged);
    unawaited(
      _voice.attach().then((_) {
        if (mounted) setState(() {});
      }),
    );
    unawaited(
      VoiceTrainingProfile.load().then((VoiceTrainingProfile? profile) {
        if (mounted) setState(() => _training = profile);
      }),
    );
    unawaited(
      Voiceprint.load().then((Voiceprint? print) {
        if (mounted) setState(() => _voiceprint = print);
      }),
    );
    unawaited(
      BatteryOptimization.isIgnoring().then((bool ignoring) {
        if (mounted) setState(() => _batteryIgnoring = ignoring);
      }),
    );
  }

  /// Opens the voice training flow and re-reads the result on return, so the
  /// row shows the new threshold straight away.
  Future<void> _openVoiceTraining() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _VoiceTrainingPage(mesh: widget.mesh),
      ),
    );
    if (!mounted) return;
    final VoiceTrainingProfile? updated = await VoiceTrainingProfile.load();
    final Voiceprint? updatedPrint = await Voiceprint.load();
    if (mounted) {
      setState(() {
        _training = updated;
        _voiceprint = updatedPrint;
      });
    }
  }

  void _onVoiceChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _voice.removeListener(_onVoiceChanged);
    super.dispose();
  }

  /// Turns the wake word on or off at once: the stored choice and the listening
  /// loop move together. Turning it on asks for the microphone first, and a
  /// refusal leaves the switch off with the reason on screen.
  Future<void> _setWakeWord(bool on) async {
    final MeshService? mesh = widget.mesh;
    if (mesh == null || _wakeBusy || mesh.store.wakeWord == on) return;
    if (!on) {
      setState(() => _wakeBusy = true);
      await WakeWord.current?.stop();
      await WakeBackgroundService.syncSettings(
        wakeWord: false,
        backgroundListening: mesh.store.backgroundListen,
      );
      if (!mounted) return;
      setState(() {
        mesh.store.wakeWord = false;
        _wakeBusy = false;
      });
      await mesh.store.save();
      // Talking mode follows this toggle while earphones are in; let Home
      // look at the route again.
      unawaited(EarphonesRoute.instance.recheck());
      return;
    }
    setState(() => _wakeBusy = true);
    final MicrophonePermissionResult permission =
        await MicrophoneAccess.requestOnce();
    if (!mounted) return;
    if (!permission.granted) {
      setState(() => _wakeBusy = false);
      final bool permanently = MicrophoneAccess.permanentlyDenied;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              permission.message ??
                  'Wake word needs the microphone. Allow it and try again.',
            ),
            action: permanently
                ? SnackBarAction(
                    label: 'Open Settings',
                    onPressed: () =>
                        unawaited(DeviceCapabilities.current.openAppSettings()),
                  )
                : null,
          ),
        );
      return;
    }
    final bool background = mesh.store.backgroundListen;
    final bool serviceOwns = background
        ? await WakeBackgroundService.syncSettings(
            wakeWord: true,
            backgroundListening: true,
          )
        : false;
    if (serviceOwns) {
      await WakeWord.current?.stop();
    } else {
      if (!background) {
        await WakeBackgroundService.syncSettings(
          wakeWord: true,
          backgroundListening: false,
        );
      }
    }
    final bool started = serviceOwns || await WakeWord.startIfSupported();
    if (!mounted) return;
    if (!started) {
      setState(() => _wakeBusy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              WakeWord.supported
                  ? 'Wake word could not start. Try again.'
                  : gapAnswer(
                      'listen for the wake word',
                      'your Android phone',
                    ),
            ),
          ),
        );
      return;
    }
    setState(() {
      mesh.store.wakeWord = true;
      _wakeBusy = false;
    });
    await mesh.store.save();
    if (background) await _askBatteryOnce(mesh);
    unawaited(EarphonesRoute.instance.recheck());
  }

  /// Turns background listening on or off. Turning it on asks for the
  /// microphone if Nexus does not have it yet, and asks Android once for the
  /// battery optimization exemption so the service survives screen-off.
  Future<void> _setBackgroundListen(bool on) async {
    final MeshService? mesh = widget.mesh;
    if (mesh == null || _wakeBusy || mesh.store.backgroundListen == on) return;
    if (!on) {
      setState(() {
        mesh.store.backgroundListen = false;
        _wakeBusy = true;
      });
      await mesh.store.save();
      await WakeBackgroundService.syncSettings(
        wakeWord: mesh.store.wakeWord,
        backgroundListening: false,
      );
      if (mounted) setState(() => _wakeBusy = false);
      return;
    }
    setState(() => _wakeBusy = true);
    final MicrophonePermissionResult permission =
        await MicrophoneAccess.requestOnce();
    if (!mounted) return;
    if (!permission.granted) {
      setState(() => _wakeBusy = false);
      final bool permanently = MicrophoneAccess.permanentlyDenied;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              permission.message ??
                  'Background listening needs the microphone. Allow it and '
                  'try again.',
            ),
            action: permanently
                ? SnackBarAction(
                    label: 'Open Settings',
                    onPressed: () =>
                        unawaited(DeviceCapabilities.current.openAppSettings()),
                  )
                : null,
          ),
        );
      return;
    }
    setState(() {
      mesh.store.backgroundListen = true;
      _wakeBusy = false;
    });
    await mesh.store.save();
    final bool serviceOwns = await WakeBackgroundService.syncSettings(
      wakeWord: mesh.store.wakeWord,
      backgroundListening: true,
    );
    if (serviceOwns && mesh.store.wakeWord) {
      await WakeWord.current?.stop();
    }
    await _askBatteryOnce(mesh);
  }

  /// Asks once for Android's battery optimization exemption and explains how
  /// to allow it. The stored flag makes this a once-per-install ask.
  Future<void> _askBatteryOnce(MeshService mesh) async {
    if (mesh.store.batteryExemptionAsked) return;
    mesh.store.batteryExemptionAsked = true;
    await mesh.store.save();
    final bool opened = await BatteryOptimization.requestExemption();
    if (!opened) await BatteryOptimization.openSettings();
    final bool ignoring = await BatteryOptimization.isIgnoring();
    if (!mounted) return;
    setState(() => _batteryIgnoring = ignoring);
    if (ignoring) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Text(
            'Allow Nexus to run without battery limits so Android keeps '
            'listening when the screen is off.',
          ),
          action: SnackBarAction(
            label: 'Battery settings',
            onPressed: () => unawaited(_allowBattery()),
          ),
        ),
      );
  }

  Future<void> _allowBattery() async {
    final bool opened = await BatteryOptimization.requestExemption();
    if (!opened) await BatteryOptimization.openSettings();
    final bool ignoring = await BatteryOptimization.isIgnoring();
    if (mounted) setState(() => _batteryIgnoring = ignoring);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final MeshService? mesh = widget.mesh;
    final bool supported = WakeWord.supported;
    final bool wakeOn = mesh?.store.wakeWord ?? false;
    final bool backgroundOn = mesh?.store.backgroundListen ?? true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
          // The wake word is a phone-only engine, so the row is drawn only
          // where it can really listen. The gate is the platform capability,
          // not an Android version: any Android this build installs on has
          // the native audio loop behind it.
          if (mesh != null && supported) ...<Widget>[
            NexusRow(
              key: kNexusWakeWordToggle,
              title: 'Wake word',
              subtitle: wakeOn
                  ? 'Wake word is on. Say "Nexus".'
                  : 'Listen for "Nexus" when Nexus is open. Off until you turn it on.',
              leading: const NexusIconTile(Icons.hearing_rounded),
              trailing: Switch.adaptive(
                value: wakeOn,
                onChanged: _wakeBusy
                    ? null
                    : (bool value) => unawaited(_setWakeWord(value)),
              ),
              onTap: _wakeBusy
                  ? null
                  : () => unawaited(_setWakeWord(!wakeOn)),
            ),
            NexusRow(
              key: kNexusBackgroundListenToggle,
              title: 'Listen in the background',
              subtitle: backgroundOn
                  ? 'On. Nexus listens when the app is closed or the screen is off.'
                  : 'Off. Nexus listens only while the app is open.',
              leading: const NexusIconTile(Icons.mic_external_on_rounded),
              trailing: Switch.adaptive(
                value: backgroundOn,
                onChanged: _wakeBusy
                    ? null
                    : (bool value) =>
                          unawaited(_setBackgroundListen(value)),
              ),
              onTap: _wakeBusy
                  ? null
                  : () => unawaited(_setBackgroundListen(!backgroundOn)),
            ),
            if (backgroundOn && wakeOn)
              NexusRow(
                key: kNexusBatteryOptimizationRow,
                title: 'Battery optimization',
                subtitle: _batteryIgnoring
                    ? 'Unrestricted. Android can keep Nexus listening.'
                    : 'Allow Nexus without battery limits so Android keeps '
                          'the microphone on.',
                leading: const NexusIconTile(Icons.battery_charging_full_rounded),
                trailing: Icon(Icons.chevron_right_rounded, color: c.textMuted),
                onTap: () => unawaited(_allowBattery()),
              ),
            NexusRow(
              key: kNexusVoiceTrainingRow,
              title: 'Train Nexus to my voice',
              subtitle: _training == null
                  ? 'Say "Nexus" 5 times so it learns your voice.'
                  : _voiceprint == null
                  ? 'Wake threshold '
                        '${_training!.threshold.toStringAsFixed(2)}. Voice '
                        'check is off. Tap to train again to add it.'
                  : 'Trained. Nexus recognises your voice. Wake threshold '
                        '${_training!.threshold.toStringAsFixed(2)}. '
                        'Tap to train again.',
              leading: const NexusIconTile(Icons.record_voice_over_rounded),
              trailing: Icon(Icons.chevron_right_rounded, color: c.textMuted),
              onTap: () => unawaited(_openVoiceTraining()),
            ),
            const SizedBox(height: 8),
          ],
          const _LanguageRow(),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 24, 4, 0),
            child: Text(
              'Speech is recognized on this device when your language pack is '
              'available. Otherwise your phone’s system recognizer handles it, '
              'which may use the network.',
              style: NexusType.rowMeta(c).copyWith(height: 1.5),
            ),
          ),
      ],
    );
  }
}

/// What the voice training page is doing right now.
enum _TrainPhase { preparing, noise, prompt, listening, tick, done, failed }

/// The short flow that learns the user's voice: stay quiet for a moment, then
/// say five short lines (each starts with "Nexus" and is a real command or
/// question). Every line is one tap on Record and one recording window. A
/// window with no voice above the room noise keeps the same line and asks for
/// a retry; the flow never moves on a timer alone. Each sample is scored by
/// the same on-device wake model the phone already runs; the saved threshold
/// comes from those scores, and the voiceprint from the same recordings. The
/// audio itself is never saved.
class _VoiceTrainingPage extends StatefulWidget {
  const _VoiceTrainingPage({this.mesh});

  final MeshService? mesh;

  @override
  State<_VoiceTrainingPage> createState() => _VoiceTrainingPageState();
}

class _VoiceTrainingPageState extends State<_VoiceTrainingPage> {
  /// How long the room is listened to before the samples.
  static const Duration _noiseWindow = Duration(milliseconds: 1500);

  static const Duration _tickHold = Duration(milliseconds: 700);

  /// Time given to the system recognizer to get ready before the captured
  /// line is played back to it for the speech check.
  static const Duration _speechReadyDelay = Duration(milliseconds: 400);

  _TrainPhase _phase = _TrainPhase.preparing;
  int _index = 0;
  double _noise = 0;

  /// Room level (RMS, 16-bit units) measured just before the lines. A sample
  /// must be clearly louder than this to count as a voice.
  double _noiseRms = 0;
  final List<double> _scores = <double>[];
  final List<List<double>> _embeddings = <List<double>>[];

  /// Noisy copy of each line (measured room noise at 10 dB SNR), in memory
  /// only, so the voiceprint matches the owner in a normal room.
  final List<List<double>> _noisyEmbeddings = <List<double>>[];
  Int16List _roomNoise = Int16List(0);
  int _matchScore = 0;
  VoiceTrainingProfile? _saved;
  String? _problem;

  /// Shown on the current line after a recording held no voice.
  String? _tooQuiet;

  /// Live microphone level (0..1) and whether a voice was heard in this
  /// recording, for the bar under "Listening…".
  double _level = 0;
  bool _voiceHeard = false;

  /// True while the captured line is played to the recognizer for the
  /// "did it hear the words?" check.
  bool _checking = false;
  bool _recording = false;
  bool _begun = false;
  bool _cancelled = false;
  bool _wasRunning = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_begin()));
  }

  @override
  void dispose() {
    _cancelled = true;
    final WakeWordController? wake = WakeWord.current;
    wake?.endTrainingSession();
    // Training started the loop only for this session when the wake word was
    // off; put that back. With the setting on, the loop stays listening.
    if (wake != null &&
        wake.running &&
        !_wasRunning &&
        widget.mesh?.store.wakeWord != true) {
      unawaited(wake.stop());
    }
    super.dispose();
  }

  Future<void> _begin() async {
    if (_begun) return;
    _begun = true;
    _cancelled = false;
    setState(() {
      _phase = _TrainPhase.preparing;
      _problem = null;
      _saved = null;
      _scores.clear();
      _embeddings.clear();
      _noisyEmbeddings.clear();
      _roomNoise = Int16List(0);
      _matchScore = 0;
      _index = 0;
      _noise = 0;
      _noiseRms = 0;
      _tooQuiet = null;
      _recording = false;
    });
    // Same microphone ask as the wake-word toggle: a refusal says why and the
    // flow stops before it records anything.
    final MicrophonePermissionResult permission =
        await MicrophoneAccess.requestOnce();
    if (!mounted || _cancelled) return;
    if (!permission.granted) {
      setState(
        () => _problem =
            permission.message ??
            'Nexus needs the microphone to listen. Allow it and try again.',
      );
      return;
    }
    final WakeWordController? existing = WakeWord.current;
    _wasRunning = existing?.running ?? false;
    if (existing == null || !existing.running) {
      final bool started = await WakeWord.startIfSupported();
      if (!mounted || _cancelled) return;
      if (!started) {
        setState(() => _problem = 'Nexus could not start listening. Try again.');
        return;
      }
    }
    // The speaker model for the voice check must be ready before the samples:
    // each sample's audio is turned into a voiceprint vector as it arrives.
    final bool voiceReady = await SpeakerModel.ensureReady();
    if (!mounted || _cancelled) return;
    if (!voiceReady) {
      setState(
        () => _problem =
            'The voice check model could not start. Tap "Try again".',
      );
      return;
    }
    final WakeWordController wake = WakeWord.ensure();
    wake.beginTrainingSession();
    // Let the engine take in a little audio before the first measurement.
    await Future<void>.delayed(const Duration(milliseconds: 900));
    if (!mounted || _cancelled) return;
    setState(() => _phase = _TrainPhase.noise);
    final TrainingSample noiseSample = await wake.captureTrainingSample(
      _noiseWindow,
    );
    if (!mounted || _cancelled) return;
    final double noise = noiseSample.score;
    _noise = noise;
    _noiseRms = pcmRms(noiseSample.audio);
    _roomNoise = noiseSample.audio;
    debugPrint(
      'NEXUS training: noise ${noise.toStringAsFixed(2)} '
      'rms=${_noiseRms.toStringAsFixed(0)} '
      'room=${(_roomNoise.length / 16000).toStringAsFixed(1)}s',
    );
    // Wait for the user: the first line starts only when Record is tapped.
    if (!mounted || _cancelled) return;
    setState(() {
      _index = 0;
      _tooQuiet = null;
      _phase = _TrainPhase.prompt;
    });
    debugPrint('NEXUS training: waiting for line 1 of $kVoiceTrainingSamples');
  }

  /// Records the current line on a tap of Record. Recording stays open until
  /// the user has spoken and then paused (about 0.8 s of quiet, at least 1 s,
  /// at most 8 s), so a slow line is never cut off. Moves on only when the
  /// recording held a real voice above the room noise; otherwise the same line
  /// stays and says so.
  Future<void> _recordCurrent() async {
    if (_phase != _TrainPhase.prompt || _recording) return;
    _recording = true;
    setState(() {
      _phase = _TrainPhase.listening;
      _tooQuiet = null;
      _level = 0;
      _voiceHeard = false;
    });
    final WakeWordController wake = WakeWord.ensure();
    final double voiceThreshold = _noiseRms * 3.0 > kVoiceSampleFloorRms
        ? _noiseRms * 3.0
        : kVoiceSampleFloorRms;
    final double barFull = voiceThreshold * 12.0 > 1200.0
        ? voiceThreshold * 12.0
        : 1200.0;
    final TrainingSample sample = await wake.captureTrainingUtterance(
      noiseRms: _noiseRms,
      onLevel: (double rms, bool voice) {
        if (!mounted || _phase != _TrainPhase.listening) return;
        final double level = (rms / barFull).clamp(0.03, 1.0);
        setState(() {
          _level = level;
          if (voice) _voiceHeard = true;
        });
      },
    );
    if (!mounted || _cancelled) {
      _recording = false;
      return;
    }
    final bool hasVoice = trainingSampleHasVoice(
      audio: sample.audio,
      noiseRms: _noiseRms,
    );
    if (!hasVoice) {
      debugPrint(
        'NEXUS training: line ${_index + 1} not captured '
        '(speech peak rms ${pcmPeakFrameRms(sample.audio).toStringAsFixed(0)}, '
        'room rms ${_noiseRms.toStringAsFixed(0)}, no voice)',
      );
      _recording = false;
      if (!mounted) return;
      setState(() {
        _tooQuiet = 'I did not hear you, tap Record and say the whole line.';
        _phase = _TrainPhase.prompt;
      });
      return;
    }
    // Second signal: the same recognizer the commands use must understand the
    // line. A sample it cannot hear is asked for again, even if it was loud.
    final String phrase = kVoiceTrainingPhrases[_index];
    final bool understood = await _checkSpokenLine(phrase, sample.audio);
    if (!mounted || _cancelled) {
      _recording = false;
      return;
    }
    if (!understood) {
      _recording = false;
      setState(() {
        _tooQuiet = 'I did not hear the whole line.';
        _phase = _TrainPhase.prompt;
      });
      return;
    }
    final Float32List? vector = SpeakerModel.embed(sample.audio);
    if (vector == null) {
      debugPrint(
        'NEXUS training: line ${_index + 1} not captured '
        '(speech was heard but no voiceprint could be made)',
      );
      _recording = false;
      if (!mounted) return;
      setState(() {
        _tooQuiet = 'I did not hear you, tap Record and say the whole line.';
        _phase = _TrainPhase.prompt;
      });
      return;
    }
    _scores.add(sample.score);
    _embeddings.add(vector.toList(growable: false));
    // A noisy copy of the same line, using the room noise measured before the
    // lines. Skipped when the room was silent (no noise to add).
    final Int16List? mixed = mixVoiceNoise(
      sample.audio,
      _roomNoise,
      offsetSamples: _index * 4000,
    );
    final Float32List? noisyVector = mixed == null
        ? null
        : SpeakerModel.embed(mixed);
    if (noisyVector != null) {
      _noisyEmbeddings.add(noisyVector.toList(growable: false));
    }
    debugPrint(
      'NEXUS training: line ${_index + 1} '
      '"[redacted]" '
      'score=${sample.score.toStringAsFixed(2)} '
      'audio=${(sample.audio.length / 16000).toStringAsFixed(2)}s '
      'voiceprint=${vector.length} numbers '
      'noisy=${noisyVector == null ? 'skipped' : 'yes'}',
    );
    if (!mounted || _cancelled) {
      _recording = false;
      return;
    }
    setState(() => _phase = _TrainPhase.tick);
    await Future<void>.delayed(_tickHold);
    _recording = false;
    if (!mounted || _cancelled) return;
    if (_index + 1 >= kVoiceTrainingSamples) {
      await _finish();
      return;
    }
    setState(() {
      _index++;
      _tooQuiet = null;
      _phase = _TrainPhase.prompt;
    });
  }

  /// Plays the captured line to the phone's own recognizer (the one commands
  /// use) and checks it heard at least half the words on screen.
  ///
  /// The wake microphone is stopped for this check so the recognizer gets a
  /// clean recording, then started again for the next line. Returns true when
  /// the recognizer is not available on this device (no second signal to add).
  Future<bool> _checkSpokenLine(String phrase, Int16List pcm) async {
    final SpeechInput speech = SpeechInput.current;
    if (!speech.available) {
      debugPrint('NEXUS training: speech check skipped (no recognizer)');
      return true;
    }
    final WakeWordController wake = WakeWord.ensure();
    await wake.stop();
    if (!mounted || _cancelled) return false;
    setState(() => _checking = true);
    final Future<String?> listen = speech.listen();
    await Future<void>.delayed(_speechReadyDelay);
    await speech.playClip(pcm);
    String? heard;
    try {
      heard = await listen.timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
    } catch (_) {
      heard = null;
    }
    final bool understood = lineMatchesTranscript(phrase, heard);
    final int matched = lineWordMatchCount(phrase, heard);
    final int total = lineWords(phrase).toSet().length;
    debugPrint(
      'NEXUS training: speech check "[redacted]" heard "[redacted]" '
      'matched=$matched/$total ${understood ? 'ok' : 'not matched'}',
    );
    final bool resumed = await wake.start();
    if (!resumed) {
      debugPrint('NEXUS training: wake loop failed to restart after speech check');
    }
    if (!mounted || _cancelled) return false;
    wake.beginTrainingSession();
    setState(() => _checking = false);
    return understood;
  }

  /// All five lines are in: save the averaged voiceprint and show the result.
  /// The voiceprint averages the clean vectors and the noisy vectors (10 dB
  /// SNR with the measured room noise), so it accepts the owner in a normal
  /// room and still refuses other voices. The wake threshold stays at the
  /// default 0.65; the whole-line wake scores are logged for reference only.
  Future<void> _finish() async {
    final WakeWordController wake = WakeWord.ensure();
    wake.endTrainingSession();
    final VoiceTrainingProfile profile = VoiceTrainingProfile(
      samples: List<double>.unmodifiable(_scores),
      mean: trainingMean(_scores),
      lowest: trainingLowest(_scores),
      noise: _noise,
      threshold: kDefaultWakeThreshold,
    );
    final List<double> average = averageVoiceprints(<List<double>>[
      ..._embeddings,
      ..._noisyEmbeddings,
    ]);
    if (_embeddings.length < kVoiceTrainingSamples ||
        average.length != kVoiceprintDimensions) {
      debugPrint(
        'NEXUS training: voiceprint incomplete '
        '(${_embeddings.length}/$kVoiceTrainingSamples samples)',
      );
      setState(
        () => _problem =
            'The voice check could not read '
            '${kVoiceTrainingSamples - _embeddings.length} of the lines. '
            'Tap "Try again".',
      );
      return;
    }
    final int matchScore = voiceprintMatchScore(average, _embeddings).round();
    // Save only scores and the averaged voiceprint. Audio is dropped here.
    await VoiceTrainingProfile.save(profile);
    await Voiceprint.save(Voiceprint(embedding: average));
    await wake.reloadVoiceprint();
    await wake.applyStoredThreshold();
    debugPrint(
      'NEXUS training: saved mean=${profile.mean.toStringAsFixed(2)} '
      'lowest=${profile.lowest.toStringAsFixed(2)} '
      'threshold=${profile.threshold.toStringAsFixed(2)} '
      'voiceprint=${average.length} numbers '
      'from ${_embeddings.length} clean + ${_noisyEmbeddings.length} noisy '
      'vectors',
    );
    _roomNoise = Int16List(0);
    if (!mounted || _cancelled) return;
    setState(() {
      _saved = profile;
      _matchScore = matchScore;
      _phase = _TrainPhase.done;
    });
  }

  /// Starts the whole flow again, keeping the saved result until a new one is
  /// accepted.
  Future<void> _retry() async {
    WakeWord.current?.endTrainingSession();
    _begun = false;
    await _begin();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(title: const Text('Train Nexus to my voice')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _body(c),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _body(NexusUiColors c) {
    final String? problem = _problem;
    if (problem != null) {
      return <Widget>[
        Icon(Icons.mic_off_rounded, size: 56, color: c.textMuted),
        const SizedBox(height: 16),
        Text(problem, textAlign: TextAlign.center, style: NexusType.rowTitle(c)),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: () => unawaited(_retry()),
          child: const Text('Try again'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ];
    }
    switch (_phase) {
      case _TrainPhase.preparing:
        return <Widget>[
          const Center(child: CircularProgressIndicator()),
          const SizedBox(height: 16),
          Text(
            'Getting ready…',
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c),
          ),
        ];
      case _TrainPhase.noise:
        return <Widget>[
          Icon(Icons.hearing_rounded, size: 56, color: c.accent),
          const SizedBox(height: 16),
          Text(
            'Stay quiet for a second…',
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c),
          ),
          const SizedBox(height: 8),
          Text(
            'Nexus is listening to the room so it can tell your voice apart '
            'from background noise.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
        ];
      case _TrainPhase.prompt:
      case _TrainPhase.listening:
      case _TrainPhase.tick:
        final bool ticked = _phase == _TrainPhase.tick;
        final bool listening = _phase == _TrainPhase.listening;
        final int at = _index.clamp(0, kVoiceTrainingPhrases.length - 1);
        final String phrase = kVoiceTrainingPhrases[at];
        final String? note = _tooQuiet;
        return <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List<Widget>.generate(kVoiceTrainingSamples, (int i) {
              final bool done = i < _scores.length;
              final bool now = !done && i == _index;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  done
                      ? Icons.check_circle_rounded
                      : now
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 22,
                  color: done || now ? c.accent : c.textMuted,
                ),
              );
            }),
          ),
          const SizedBox(height: 24),
          Icon(
            ticked
                ? Icons.check_circle_rounded
                : listening
                ? Icons.mic_rounded
                : Icons.record_voice_over_rounded,
            size: ticked ? 72 : 56,
            color: ticked || listening ? c.accent : c.textMuted,
          ),
          const SizedBox(height: 14),
          Text(
            ticked ? 'Got it!' : phrase,
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c).copyWith(fontSize: 24),
          ),
          const SizedBox(height: 10),
          Text(
            ticked
                ? 'Line ${_index + 1} of $kVoiceTrainingSamples done.'
                : _checking
                ? 'Checking the line…'
                : listening
                ? (_voiceHeard
                      ? 'Hearing you… finish the line.'
                      : 'Listening… say the whole line.')
                : 'Line ${_index + 1} of $kVoiceTrainingSamples. Tap Record, '
                      'then say the whole line.',
            key: const ValueKey<String>('voice-training-hint'),
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.4),
          ),
          if (listening && !_checking) ...<Widget>[
            const SizedBox(height: 14),
            // A live bar so the user can see Nexus hears the voice.
            ClipRRect(
              borderRadius: const BorderRadius.all(Radius.circular(4)),
              child: LinearProgressIndicator(
                key: const ValueKey<String>('voice-level-bar'),
                value: _level,
                minHeight: 8,
                backgroundColor: c.raised,
                color: c.accent,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _voiceHeard ? 'I hear you' : 'Waiting for your voice',
              key: const ValueKey<String>('voice-level-caption'),
              textAlign: TextAlign.center,
              style: NexusType.rowMeta(c),
            ),
          ],
          if (!ticked && !listening && note != null) ...<Widget>[
            const SizedBox(height: 14),
            Text(
              note,
              key: const ValueKey<String>('voice-training-note'),
              textAlign: TextAlign.center,
              style: NexusType.rowTitle(c).copyWith(fontSize: 15),
            ),
          ],
          const SizedBox(height: 22),
          if (!ticked && !listening)
            FilledButton(
              key: const ValueKey<String>('voice-record-button'),
              onPressed: () => unawaited(_recordCurrent()),
              child: const Text('Record'),
            ),
          const SizedBox(height: 10),
          Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ),
        ];
      case _TrainPhase.done:
        final VoiceTrainingProfile p = _saved!;
        final String band = voiceMatchBand(_matchScore);
        return <Widget>[
          Icon(Icons.check_circle_rounded, size: 72, color: c.accent),
          const SizedBox(height: 16),
          Text(
            'Trained. Nexus now recognises your voice.',
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c),
          ),
          const SizedBox(height: 12),
          Text(
            'Voice match score',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c),
          ),
          const SizedBox(height: 2),
          Text(
            '$_matchScore / 100 — $band',
            key: const ValueKey<String>('voice-match-score'),
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c).copyWith(
              fontSize: 32,
              color: c.accent,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            band == 'Good'
                ? 'Good: your 5 lines match the saved voiceprint closely.'
                : band == 'Fair'
                ? 'Fair: the lines matched. Train again in a quiet spot to '
                      'make the voiceprint stronger.'
                : 'Weak: the lines did not match well. Train again in a quiet '
                      'spot.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 12),
          Text(
            'Nexus learned $kVoiceTrainingSamples short lines in your voice, '
            'each a real command or question — not just one word.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 8),
          Text(
            'Wake score ${p.mean.toStringAsFixed(2)} (for reference only). '
            'Wake threshold stays at ${p.threshold.toStringAsFixed(2)}.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 8),
          Text(
            'Voice check is on: Nexus compares each "Nexus" with your '
            'voiceprint (accept line '
            '${kVoiceprintThreshold.toStringAsFixed(2)}). The voiceprint also '
            'learns your voice with room noise, so it works in a normal room.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 8),
          Text(
            'Only these scores and one voiceprint are saved on this device. '
            'Your audio is not kept and nothing is sent to a server.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () => unawaited(_retry()),
            child: const Text('Train again'),
          ),
        ];
      case _TrainPhase.failed:
        return <Widget>[
          Icon(Icons.mic_none_rounded, size: 56, color: c.textMuted),
          const SizedBox(height: 16),
          Text(
            '"Nexus" did not come through clearly. Move somewhere quieter '
            'and try again.',
            textAlign: TextAlign.center,
            style: NexusType.rowTitle(c),
          ),
          const SizedBox(height: 12),
          Text(
            'Lowest score ${trainingLowest(_scores).toStringAsFixed(2)}, room '
            'noise ${_noise.toStringAsFixed(2)}. You need a lowest score of '
            'at least '
            '${trainingRequiredLowest(noise: _noise).toStringAsFixed(2)}.',
            textAlign: TextAlign.center,
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => unawaited(_retry()),
            child: const Text('Try again'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ];
    }
  }
}

/// The language dropdown, and the row that explains what it changes.
///
/// One setting for both halves of voice on purpose: a transcript in French
/// answered by an English voice is not a choice anybody made. The value is
/// applied through [VoiceSettings], which updates the recognizer and the TTS
/// engine and stores the tag.
class _LanguageRow extends StatefulWidget {
  const _LanguageRow();

  @override
  State<_LanguageRow> createState() => _LanguageRowState();
}

class _LanguageRowState extends State<_LanguageRow> {
  late final VoiceSettings _voice = VoiceSettings.instance;

  @override
  void initState() {
    super.initState();
    // The setting is a ChangeNotifier: it changes itself when a language is
    // chosen, so the row listens rather than assuming the next build will
    // come along. Without this the dropdown kept drawing the old language
    // until the page was reopened — the choice worked and looked ignored.
    _voice.addListener(_onVoiceChanged);
    unawaited(
      _voice.attach().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  void _onVoiceChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _voice.removeListener(_onVoiceChanged);
    super.dispose();
  }

  Future<void> _pickLanguage() async {
    final String? tag = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: context.ui.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (BuildContext sheetContext) {
        final c = sheetContext.ui;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.9,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 12, 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          sheetContext.tr('Language'),
                          style: NexusType.rowTitle(c),
                        ),
                      ),
                      IconButton(
                        tooltip: sheetContext.tr('Close'),
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: Icon(Icons.close_rounded, color: c.textMuted),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      const double rowExtent = 48;
                      final int wholeRows =
                          (constraints.maxHeight / rowExtent).floor().clamp(
                            1,
                            kVoiceLanguages.length,
                          );
                      return SizedBox(
                        height: wholeRows * rowExtent,
                        child: ListView.builder(
                          key: const Key('nexus-voice-language-list'),
                          physics: const ClampingScrollPhysics(),
                          padding: EdgeInsets.zero,
                          itemExtent: rowExtent,
                          itemCount: kVoiceLanguages.length,
                          itemBuilder: (BuildContext context, int index) {
                            final VoiceLanguage language =
                                kVoiceLanguages[index];
                            final bool selected =
                                language.tag == _voice.language;
                            return _LanguageSheetRow(
                              key: ValueKey<String>(
                                'voice-language-${language.tag}',
                              ),
                              label: language.label,
                              tag: language.tag,
                              selected: selected,
                              onTap: () => Navigator.of(
                                sheetContext,
                              ).pop(language.tag),
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (tag == null) return;
    await _voice.setLanguage(tag);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return NexusRow(
      key: const Key('nexus-voice-language'),
      title: context.tr('Language'),
      subtitle: context.tr('Used for both listening and speaking'),
      leading: const NexusIconTile(Icons.translate_rounded),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            _voice.choice.label,
            style: NexusType.rowMeta(c).copyWith(color: c.textStrong),
          ),
          const SizedBox(width: 4),
          Icon(Icons.expand_more_rounded, color: c.textMuted),
        ],
      ),
      onTap: _pickLanguage,
    );
  }
}

/// The app (screen text) language row. Separate from the voice language row
/// above: choosing French here changes the words on screen and leaves the
/// recognizer and speaker alone. Stored under `nexus.app.language`.
class _AppLanguageRow extends StatefulWidget {
  const _AppLanguageRow();

  @override
  State<_AppLanguageRow> createState() => _AppLanguageRowState();
}

class _AppLanguageRowState extends State<_AppLanguageRow> {
  late final AppLanguageSettings _appLanguage = AppLanguageSettings.instance;

  @override
  void initState() {
    super.initState();
    _appLanguage.addListener(_onChanged);
    unawaited(
      _appLanguage.attach().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _appLanguage.removeListener(_onChanged);
    super.dispose();
  }

  Future<void> _pickLanguage() async {
    final String? tag = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: context.ui.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (BuildContext sheetContext) {
        final c = sheetContext.ui;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.9,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 12, 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              sheetContext.tr('App language'),
                              style: NexusType.rowTitle(c),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              sheetContext.tr(
                                "Used for the text on Nexus's screens.",
                              ),
                              style: NexusType.rowMeta(c),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: sheetContext.tr('Close'),
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: Icon(Icons.close_rounded, color: c.textMuted),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      const double rowExtent = 48;
                      final int wholeRows =
                          (constraints.maxHeight / rowExtent).floor().clamp(
                            1,
                            kVoiceLanguages.length,
                          );
                      return SizedBox(
                        height: wholeRows * rowExtent,
                        child: ListView.builder(
                          key: const Key('nexus-app-language-list'),
                          physics: const ClampingScrollPhysics(),
                          padding: EdgeInsets.zero,
                          itemExtent: rowExtent,
                          itemCount: kVoiceLanguages.length,
                          itemBuilder: (BuildContext context, int index) {
                            final VoiceLanguage language =
                                kVoiceLanguages[index];
                            final bool selected =
                                language.tag == _appLanguage.language;
                            return _LanguageSheetRow(
                              key: ValueKey<String>(
                                'app-language-${language.tag}',
                              ),
                              label: language.label,
                              tag: language.tag,
                              selected: selected,
                              onTap: () => Navigator.of(
                                sheetContext,
                              ).pop(language.tag),
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (tag == null) return;
    await _appLanguage.setLanguage(tag);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return NexusRow(
      key: const Key('nexus-app-language'),
      title: context.tr('App language'),
      subtitle: context.tr("Used for the text on Nexus's screens."),
      leading: const NexusIconTile(Icons.language_rounded),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            _appLanguage.choice.label,
            style: NexusType.rowMeta(c).copyWith(color: c.textStrong),
          ),
          const SizedBox(width: 4),
          Icon(Icons.expand_more_rounded, color: c.textMuted),
        ],
      ),
      onTap: _pickLanguage,
    );
  }
}

/// One fixed-height row of a language sheet. The sheet sizes the list to a
/// whole number of these rows, so a language is never cut in half at the edge.
class _LanguageSheetRow extends StatelessWidget {
  const _LanguageSheetRow({
    super.key,
    required this.label,
    required this.tag,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String tag;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return SizedBox(
      height: 48,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  label,
                  style: NexusType.rowTitle(c).copyWith(fontSize: 14),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                tag,
                style: NexusType.rowMeta(c).copyWith(fontSize: 12),
              ),
              if (selected) ...<Widget>[
                const SizedBox(width: 8),
                Icon(Icons.check_rounded, size: 20, color: c.accent),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The privacy screen the Settings row of the same name pushes to: the one
/// promise this build can make about voice, said in the open where a store
/// review and a nervous user both go looking for it.
///
/// It is deliberately a stub — two lines and no policy — because the policy is
/// not this file's to write. What it *is* this file's to say, it says exactly:
/// recognition runs on the platform's own on-device recognizer, and nothing
/// here posts audio anywhere. The second line is the shape of the link that will
/// replace it, with [policyLink] standing in until there is a URL to point at.
/// The one destructive row in Privacy. Keyed because the test that proves the
/// wipe happens has to reach the same control a thumb does.
const Key kNexusDeleteAllData = Key('nexus-delete-all-data');
const String kNexusDeleteAllDataRow = 'Delete All Memory & Chats';
const String kNexusDeleteAllDataTitle = 'Delete All Memory & Chats?';

/// The Privacy row into the memory vault, and the vault's own controls.
///
/// Keyed because the point of the page is that a user can *prove* what is
/// stored: the tests reach the same rows a thumb does.
const Key kNexusMemoryVaultRow = Key('nexus-memory-vault');
const String kNexusMemoryVaultRowLabel = 'What Nexus knows about you';
const Key kNexusMemoryAdd = Key('nexus-memory-add');
const Key kNexusMemoryDeleteAll = Key('nexus-memory-delete-all');
const String kNexusMemoryDeleteAllLabel = 'Delete All Memory';
const Key kNexusMemoryTopicField = Key('nexus-memory-topic');
const Key kNexusMemoryFactField = Key('nexus-memory-fact');
const Key kNexusMemorySave = Key('nexus-memory-save');

/// \"What Nexus knows about you\": the whole vault, one row per fact.
///
/// A list rather than a paragraph because this is the page a user opens when
/// they want to *check*, and a check is done row by row: what it is about, what
/// it says, and a bin beside it. The two other controls are the only two edits a
/// vault needs — add one, or delete them all — and the second one asks first.
///
/// Everything here is read from [MemoryService], the same file the prompt reads,
/// so this page cannot show a comfortable version of the truth.
class NexusMemoryVaultPage extends StatefulWidget {
  const NexusMemoryVaultPage({super.key});

  @override
  State<NexusMemoryVaultPage> createState() => _NexusMemoryVaultPageState();
}

class _NexusMemoryVaultPageState extends State<NexusMemoryVaultPage> {
  final MemoryService _memory = MemoryService.instance;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_memory.attach());
    _memory.addListener(_onChanged);
  }

  @override
  void dispose() {
    _memory.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// Deletes one fact, and says which one went. No dialog: the bin is beside the
  /// row it deletes, and a confirmation in front of every line would make the
  /// vault feel dangerous to tidy.
  Future<void> _forget(MemoryNote note) async {
    final bool gone = await _memory.forgetNote(note);
    if (!mounted || !gone) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('Forgot ${note.topicLabel}.'),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  /// The `+`: one fact, typed by hand. Two fields because the file has two —
  /// the topic is what makes a later correction replace this fact instead of
  /// sitting beside it.
  Future<void> _addFact() async {
    final TextEditingController topic = TextEditingController();
    final TextEditingController fact = TextEditingController();
    final (String, String)? added = await showDialog<(String, String)>(
      context: context,
      builder: (BuildContext dialogContext) {
        final NexusUiColors c = dialogContext.ui;
        return AlertDialog(
          backgroundColor: c.surface,
          title: Text('Add a fact', style: NexusType.rowTitle(c)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                key: kNexusMemoryTopicField,
                controller: topic,
                autofocus: true,
                maxLength: kMemoryTopicLimit,
                decoration: const InputDecoration(
                  labelText: 'Topic',
                  hintText: 'e.g. name',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: kNexusMemoryFactField,
                controller: fact,
                maxLength: kMemoryTextLimit,
                decoration: const InputDecoration(
                  labelText: 'Fact',
                  hintText: 'e.g. TVCraft',
                ),
                onSubmitted: (_) =>
                    Navigator.of(dialogContext)
                        .pop((topic.text.trim(), fact.text.trim())),
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text('Cancel', style: TextStyle(color: c.textMuted)),
            ),
            TextButton(
              key: kNexusMemorySave,
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop((topic.text.trim(), fact.text.trim())),
              child: Text('Remember', style: TextStyle(color: c.accent)),
            ),
          ],
        );
      },
    );
    topic.dispose();
    fact.dispose();
    if (added == null || !mounted) return;
    if (added.$2.isEmpty) return;
    await _memory.rememberFact(
      added.$1.isEmpty ? kMemoryNoteTopic : added.$1,
      added.$2,
    );
  }

  Future<void> _confirmDeleteAll() async {
    if (_busy) return;
    final bool confirmed = await showNexusConfirm(
      context,
      title: 'Delete all memory?',
      message:
          'This deletes every fact Nexus has learned about you. It cannot be '
          'undone, and the next answer will be from a blank slate.',
      confirmLabel: 'Delete everything',
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    await _memory.clear();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Memory deleted.'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final List<MemoryNote> notes = _memory.notes;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        title: const Text(kNexusMemoryVaultRowLabel),
        actions: <Widget>[
          IconButton(
            key: kNexusMemoryAdd,
            tooltip: 'Add a fact',
            icon: const Icon(Icons.add_rounded),
            onPressed: _addFact,
          ),
        ],
      ),
      body: ListView(
        // The bar at the side of a landscape phone is over the screen, not
        // beside it: without its inset the bin on each row is under the nav
        // buttons, which is the one control this page exists for.
        padding: EdgeInsets.fromLTRB(
          20 + MediaQuery.paddingOf(context).left,
          12,
          20 + MediaQuery.paddingOf(context).right,
          28 + MediaQuery.paddingOf(context).bottom,
        ),
        children: <Widget>[
          Text(
            'Facts Nexus has learned, kept in one file on this phone. They are '
            'given to the model on this device and never sent anywhere.',
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 20),
          if (notes.isEmpty)
            Text(
              'Nothing yet. Tell Nexus something about yourself in a chat, or '
              'add a fact with the + button.',
              key: const Key('nexus-memory-empty'),
              style: NexusType.rowTitle(c).copyWith(color: c.textMuted),
            )
          else
            for (final MemoryNote note in notes)
              NexusRow(
                key: ValueKey<String>('memory-${note.topic}-${note.fact}'),
                title: note.topicLabel,
                subtitle: note.fact,
                leading: const NexusIconTile(Icons.label_outline_rounded),
                trailing: IconButton(
                  key: ValueKey<String>('memory-forget-${note.topic}'),
                  tooltip: 'Forget this',
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: c.danger,
                  ),
                  onPressed: () => unawaited(_forget(note)),
                ),
              ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: kNexusMemoryDeleteAll,
              onPressed: notes.isEmpty || _busy ? null : _confirmDeleteAll,
              style: FilledButton.styleFrom(
                backgroundColor: c.danger.withValues(alpha: 0.16),
                foregroundColor: c.danger,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.all(NexusLayout.tile),
                ),
              ),
              child: Text(
                _busy ? 'Deleting…' : kNexusMemoryDeleteAllLabel,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class PrivacyPage extends StatefulWidget {
  const PrivacyPage({super.key, this.mesh});

  /// The live mesh and store, so Delete everything can clear the agent memory
  /// and ask a paired PC to clear its proactive help log.
  final MeshService? mesh;

  @override
  State<PrivacyPage> createState() => _PrivacyPageState();
}

/// The whole privacy promise, on one screen: the text the Privacy page has
/// been pointing at since it shipped with a placeholder link.
///
/// A paragraph rather than a list of rows, because this is the one place the
/// app makes a claim about itself, and a claim broken into rows reads as a
/// feature list. One copy of the wording, [policy], so the page and any test
/// cannot drift apart.
class PrivacyPolicyPage extends StatelessWidget {
  const PrivacyPolicyPage({super.key});

  /// The same sentences [PrivacyPolicyView] shows — one copy, two shells, so a
  /// promise cannot fork between the settings page and the policy screen.
  static const String policy = PrivacyPolicyView.policy;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(title: const Text('Privacy Policy')),
      body: ListView(
        // The last paragraph is the point of the page, so it must not be the
        // line the gesture bar covers.
        padding: EdgeInsets.fromLTRB(
          20,
          16,
          20,
          28 + MediaQuery.paddingOf(context).bottom,
        ),
        children: <Widget>[
          Text(
            'What Nexus does with your data — and what it never does.',
            style: NexusType.rowMeta(c).copyWith(fontSize: 13.5, height: 1.5),
          ),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: c.hairline),
            ),
            child: Text(
              policy,
              style: NexusType.rowTitle(c).copyWith(height: 1.55),
            ),
          ),
          const SizedBox(height: 24),
          const NexusSectionLabel('In practice'),
          const SizedBox(height: 8),
          for (final (IconData icon, String title, String detail) in [
            (
              Icons.wifi_off_rounded,
              'Works offline',
              'Answers come from the model on this phone.',
            ),
            (
              Icons.person_off_outlined,
              'No account',
              'There is nothing to sign in to, and nothing to sign up for.',
            ),
            (
              Icons.share_outlined,
              'You choose what leaves',
              'Only a file or message you send to a paired device moves.',
            ),
          ])
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(icon, size: 20, color: c.textMuted),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(title, style: NexusType.rowTitle(c)),
                        const SizedBox(height: 2),
                        Text(detail, style: NexusType.rowMeta(c)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PrivacyPageState extends State<PrivacyPage> {
  bool _busy = false;

  /// The vault, so the row above the destructive one can say how much is in it
  /// and stay right after a fact is added or deleted on the page below.
  final MemoryService _memory = MemoryService.instance;

  @override
  void initState() {
    super.initState();
    unawaited(_memory.attach());
    _memory.addListener(_onMemoryChanged);
  }

  @override
  void dispose() {
    _memory.removeListener(_onMemoryChanged);
    super.dispose();
  }

  void _onMemoryChanged() {
    if (mounted) setState(() {});
  }

  /// What the vault row says under its title: the count, in the words a person
  /// would use, or the truth that there is nothing yet.
  String _factsSubtitle() {
    final int facts = _memory.length;
    if (facts == 0) return 'Nothing yet — view, add or delete what it learns';
    return '$facts ${facts == 1 ? 'fact' : 'facts'} · view, edit or delete them';
  }

  /// Asks, then deletes every copy this app kept on the device: the remembered
  /// facts file, every chat session, the attachments copied out of the camera
  /// and picker, and the old single-thread key. The dialog is the whole safety
  /// net — there is no backup anywhere to restore from.
  Future<void> _confirmDeleteAll() async {
    if (_busy) return;
    await ChatLog.instance.attach();
    await MemoryService.instance.attach();
    if (!mounted) return;
    final int chats = ChatLog.instance.sessionCount;
    final int facts = MemoryService.instance.length;
    String plural(int n, String one, String many) => n == 1 ? one : many;
    final bool confirmed = await showNexusConfirm(
      context,
      title: kNexusDeleteAllDataTitle,
      message:
          'This deletes $chats ${plural(chats, 'chat', 'chats')}, '
          '$facts remembered ${plural(facts, 'fact', 'facts')}, and every '
          'attached picture or file on this device. Nothing was uploaded, and '
          'nothing can be recovered.',
      confirmLabel: 'Delete everything',
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    await MemoryService.instance.clear();
    await SystemPrompt.instance.clear();
    CommandService.clearAllLiveMemory();
    final MeshService? mesh = widget.mesh;
    if (mesh != null) {
      await mesh.store.clearAgentMemory();
      if (mesh.pairedPc != null) {
        final ProactiveHelpReply cleared = await mesh.clearProactiveLog();
        if (!cleared.ok) {
          debugPrint('PRIVACY: PC proactive log was not cleared (${cleared.error})');
        }
      }
    }
    await ChatLog.instance.clearAll();
    await AttachmentStore.instance.clear();
    await QueryLog.i.clear();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Memory, chats and attachments deleted.'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(title: const Text('Privacy')),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          20 + MediaQuery.paddingOf(context).left,
          12,
          20 + MediaQuery.paddingOf(context).right,
          28 + MediaQuery.paddingOf(context).bottom,
        ),
        children: <Widget>[
          Text(
            'Voice input is processed on this device. Audio is never sent '
            'anywhere.',
            style: NexusType.rowTitle(c),
          ),
          const SizedBox(height: 10),
          Text(
            'Chats, remembered facts and attachments live in Nexus\'s own '
            'app folder. Nothing is uploaded, and uninstalling the app deletes '
            'all of it.',
            style: NexusType.rowMeta(c).copyWith(height: 1.5),
          ),
          const SizedBox(height: 24),
          const NexusSectionLabel('Your data'),
          NexusRow(
            key: kNexusMemoryVaultRow,
            title: kNexusMemoryVaultRowLabel,
            subtitle: _factsSubtitle(),
            leading: const NexusIconTile(Icons.psychology_outlined),
            trailing: const NexusChevron(),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (routeContext) => const NexusMemoryVaultPage(),
              ),
            ),
          ),
          NexusRow(
            key: kNexusDeleteAllData,
            title: kNexusDeleteAllDataRow,
            subtitle: _busy
                ? 'Deleting…'
                : 'Erase every chat, remembered fact and attachment',
            leading: const NexusIconTile(Icons.delete_forever_outlined),
            trailing: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const NexusChevron(),
            dangerTitle: true,
            onTap: _busy ? null : _confirmDeleteAll,
          ),
          const SizedBox(height: 12),
          NexusRow(
            title: 'Privacy Policy',
            subtitle: 'The full promise, in one page',
            leading: const NexusIconTile(Icons.policy_outlined),
            trailing: const NexusChevron(),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (routeContext) => const PrivacyPolicyPage(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
