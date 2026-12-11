part of '../main_ui.dart';

// This iPhone: what Nexus can do on the device in your hand, and where a
// feature needs a different device.
//
// Every line here comes from a check the app already makes at runtime — the
// speech service's own `available`, the microphone refusal the OS reported, the
// capability switches in the store, the job catalogue filtered by this
// platform, the screen-capture channel's platform check, the paired list.
// Nothing is typed in by hand, so the screen cannot drift from the app: when a
// feature arrives on this platform, its row changes with it.
//
// A row that says no always says the one thing that would change it — a
// sentence, or a button that opens the system page where the switch lives. No
// row ends in "not supported" with nothing after it.

/// The page itself.
const Key kNexusThisDevicePage = Key('nexus-this-device-page');

/// The Settings row that opens it.
const Key kNexusThisDeviceRow = Key('nexus-this-device-row');

/// One row per feature, by id.
const Key kNexusThisDeviceVoice = Key('nexus-this-device-voice');
const Key kNexusThisDeviceClipboard = Key('nexus-this-device-clipboard');
const Key kNexusThisDeviceFiles = Key('nexus-this-device-files');
const Key kNexusThisDeviceReminders = Key('nexus-this-device-reminders');
const Key kNexusThisDeviceJobs = Key('nexus-this-device-jobs');
const Key kNexusThisDeviceScreen = Key('nexus-this-device-screen');
const Key kNexusThisDevicePairing = Key('nexus-this-device-pairing');
const Key kNexusThisDevicePc = Key('nexus-this-device-pc');

/// The button that opens this app's page in the OS settings, on a refused
/// microphone.
const Key kNexusThisDeviceMicSettings = Key('nexus-this-device-mic-settings');

/// The build line at the bottom of this page, and in Settings.
const Key kNexusBuildLabel = Key('nexus-build-label');
const Key kNexusBuildLabelSettings = Key('nexus-build-label-settings');

/// What a feature's row says about this device.
enum ThisDeviceState {
  /// It works here, now.
  works,

  /// It is real, and this platform's build does not carry it: the answer names
  /// the phone that does.
  needsPhone,

  /// It works, but only between devices: nothing is paired yet.
  needsDevice,

  /// It works, and a permission the user owns is the only thing in the way.
  needsPermission,

  /// It is a switch in Settings, and the switch is off.
  off,
}

/// One row: what the feature is, what is true here, and the one next step.
class ThisDeviceFact {
  const ThisDeviceFact({
    required this.key,
    required this.title,
    required this.state,
    required this.line,
    this.next,
    this.nextLabel,
    this.onNext,
  });

  final Key key;
  final String title;
  final ThisDeviceState state;

  /// What is true here, in one or two short sentences.
  final String line;

  /// The one thing that would change it. Null only where [line] already names
  /// where the feature does work.
  final String? next;

  /// The label of the button that does [onNext], when the step is a tap rather
  /// than a sentence.
  final String? nextLabel;

  final Future<void> Function()? onNext;
}

/// The page.
class ThisDevicePage extends StatelessWidget {
  const ThisDevicePage({super.key, this.mesh});

  /// The mesh, when the shell has one. Its store holds the two capability
  /// switches the clipboard and file rows read, and a build with no mesh says
  /// so on the pairing row instead of guessing.
  final MeshService? mesh;

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    final DeviceCapabilities device = DeviceCapabilities.current;
    final List<ThisDeviceFact> facts = _factsFor(device);
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        foregroundColor: c.textStrong,
        title: Text(
          device.isIOS ? 'This iPhone' : 'This phone',
          style: NexusType.pageTitle(c).copyWith(fontSize: 18),
        ),
      ),
      body: ListView(
        key: kNexusThisDevicePage,
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 40),
        children: <Widget>[
          Text(
            'What Nexus can do here, from the checks this build makes now. '
            'Where something needs another device, the line says which.',
            key: const ValueKey<String>('this-device-intro'),
            style: NexusType.lede(c),
          ),
          const SizedBox(height: 16),
          for (final ThisDeviceFact fact in facts) _FactRow(fact: fact, c: c),
          const SizedBox(height: 20),
          Text(
            buildLabel,
            key: kNexusBuildLabel,
            style: NexusType.rowMeta(c),
          ),
        ],
      ),
    );
  }

  /// Every row, answered by the code that owns the question.
  List<ThisDeviceFact> _factsFor(DeviceCapabilities device) {
    final List<PairedDevice> paired = PairedDevices.instance.devices;
    final bool clipboardOn = mesh?.store.clipboardSync ?? false;
    final bool fileShareOn = mesh?.store.fileShare ?? false;
    // The same switches Settings writes. A tool switched off reads "Off" here,
    // not "Works here": this page is the one place that claims what the app
    // can do, and a claim that ignores the switch is the lie it exists to
    // prevent.
    final bool remindersOn = mesh?.store.reminders ?? true;
    final bool actionsOn = mesh?.store.actions ?? true;
    final bool screenOn = mesh?.store.screenCapture ?? true;
    final bool pairingOn = mesh?.store.pairingEnabled ?? false;
    // The catalogue's own platform names are the ones `DeviceCapabilities`
    // reports to the Actions page, so this is the same filter that page uses.
    final String platformName = device.isAndroid
        ? 'android'
        : device.isIOS
        ? 'ios'
        : device.platform.name;
    final int jobs = verifiedActions(platform: platformName).length;
    final int computers = paired
        .where(
          (PairedDevice d) => d.platform != 'android' && d.platform != 'ios',
        )
        .length;

    return <ThisDeviceFact>[
      // 1. Voice input. The recognizer is Android's (SpeechInput.available),
      // and a permanent refusal is the OS's own answer, remembered.
      if (!SpeechInput.current.available)
        const ThisDeviceFact(
          key: kNexusThisDeviceVoice,
          title: 'Voice input',
          state: ThisDeviceState.needsPhone,
          line:
              'Nexus listens with Android’s speech service. On this iPhone you '
              'type — the same answers, the same jobs.',
          next: 'To talk, use Nexus on an Android phone.',
        )
      else if (MicrophoneAccess.permanentlyDenied)
        ThisDeviceFact(
          key: kNexusThisDeviceVoice,
          title: 'Voice input',
          state: ThisDeviceState.needsPermission,
          line:
              'The microphone is turned off for Nexus. Voice stays off until '
              'it is turned back on.',
          next: 'Turn the microphone back on in system settings.',
          nextLabel: 'Open Settings',
          onNext: () => device.openAppSettings(),
        )
      else
        ThisDeviceFact(
          key: kNexusThisDeviceVoice,
          title: 'Voice input',
          state: ThisDeviceState.works,
          line: device.supportsWakeWord
              ? 'Tap the microphone in Chat to talk, or say “Hey Nexus” on '
                    'Home.'
              : 'Tap the microphone in Chat to talk.',
        ),

      // 2. Clipboard sharing: a real switch in Settings, and a real list of
      // devices to send to.
      ThisDeviceFact(
        key: kNexusThisDeviceClipboard,
        title: 'Clipboard sharing',
        state: !clipboardOn
            ? ThisDeviceState.off
            : paired.isEmpty
            ? ThisDeviceState.needsDevice
            : ThisDeviceState.works,
        line: !clipboardOn
            ? 'Clipboard sharing is off, so nothing you copy leaves this '
                  'phone.'
            : paired.isEmpty
            ? 'Clipboard sharing is on, but no device is paired to send it to.'
            : 'Copy here, then send it from Settings → Send this clipboard.',
        // Names the switch exactly as Settings draws it: "Clipboard sync" was
        // a row this screen offered that no other screen had.
        next: !clipboardOn
            ? 'Turn it on in Settings → Clipboard sharing.'
            : paired.isEmpty
            ? 'Pair a device in Devices → Add device.'
            : null,
      ),

      // 3. File sharing: the switch, then the paired list. Both are the real
      // gate.
      ThisDeviceFact(
        key: kNexusThisDeviceFiles,
        title: 'File sharing',
        state: !fileShareOn
            ? ThisDeviceState.off
            : paired.isEmpty
            ? ThisDeviceState.needsDevice
            : ThisDeviceState.works,
        line: !fileShareOn
            ? 'Paired devices may not browse this phone’s files: the switch is '
                  'off.'
            : paired.isEmpty
            ? 'The switch is on, but no device is paired to share with.'
            : 'Send a file from the chat: the paperclip, then a paired device.',
        next: !fileShareOn
            ? 'Turn it on in Settings → File sharing.'
            : paired.isEmpty
            ? 'Pair a device in Devices → Add device.'
            : null,
      ),

      // 4. Reminders: the alarm bridge ships on both phone platforms (see
      // `reminder_alarms.dart`), so the check is "is this a phone".
      ThisDeviceFact(
        key: kNexusThisDeviceReminders,
        title: 'Reminders',
        state: !remindersOn
            ? ThisDeviceState.off
            : device.isMobile
            ? ThisDeviceState.works
            : ThisDeviceState.needsPhone,
        line: !remindersOn
            ? 'Reminders are off, so nothing rings — not even a reminder set '
                  'before the switch moved.'
            : device.isMobile
            ? 'A reminder rings with Nexus closed, on the phone’s own clock.'
            : 'Reminders ring on a phone.',
        next: !remindersOn
            ? 'Turn Reminders on in Settings.'
            : device.isMobile
            ? (ReminderAlarms.asksForPermission
                  ? 'This system asks once to show notifications. Allow it and '
                        'every reminder rings.'
                  : null)
            : 'Add reminders on an Android phone or an iPhone.',
      ),

      // 5. Jobs and actions: the same catalogue the Actions page draws, so a
      // row here and a list there cannot disagree.
      ThisDeviceFact(
        key: kNexusThisDeviceJobs,
        title: 'Jobs and actions',
        state: !actionsOn
            ? ThisDeviceState.off
            : jobs == 0
            ? ThisDeviceState.needsPhone
            : ThisDeviceState.works,
        line: !actionsOn
            ? 'Jobs and actions are off, so nothing runs here.'
            : jobs == 0
            ? 'No job runs on this iPhone yet. Everything else on Home still '
                  'works.'
            : '$jobs jobs run here, with no model and no network.',
        next: !actionsOn
            ? 'Turn Jobs and actions on in Settings.'
            : jobs == 0
            ? 'Run jobs from an Android phone, or ask a paired PC.'
            : null,
      ),

      // 6. Screen capture: one frame of this phone, through the platform's own
      // projection API — an Android channel, checked as such.
      ThisDeviceFact(
        key: kNexusThisDeviceScreen,
        title: 'Screen capture',
        state: !screenOn
            ? ThisDeviceState.off
            : ScreenCapture.available
            ? ThisDeviceState.works
            : ThisDeviceState.needsPhone,
        line: !screenOn
            ? 'Screen capture is off, so Nexus never asks to record this '
                  'screen.'
            : ScreenCapture.available
            ? 'Takes one picture of this phone when you ask. Nothing records '
                  'in the background.'
            : 'Screen capture is Android only. Nothing here will ask to record '
                  'your screen.',
        next: !screenOn
            ? 'Turn Screen capture on in Settings.'
            : ScreenCapture.available
            ? null
            : 'Use an Android phone when you need a screenshot.',
      ),

      // 7. Pairing: the mesh this shell was given.
      ThisDeviceFact(
        key: kNexusThisDevicePairing,
        title: 'Pairing',
        state: mesh == null || !pairingOn
            ? ThisDeviceState.off
            : ThisDeviceState.works,
        line: mesh == null
            ? 'This build has no mesh, so it cannot pair.'
            : !pairingOn
            ? 'Pairing is off, so this phone is not visible and nothing new '
                  'can pair.'
            : 'Pair with your PC or an Android phone on the same Wi-Fi.',
        next: mesh == null
            ? null
            : !pairingOn
            ? 'Turn Pairing and discovery on in Settings.'
            : 'Devices → Add device, then scan the code.',
      ),

      // 8. The computer on the other end: what a paired PC adds.
      ThisDeviceFact(
        key: kNexusThisDevicePc,
        title: 'Your PC',
        state: computers == 0
            ? ThisDeviceState.needsDevice
            : ThisDeviceState.works,
        line: computers == 0
            ? 'No PC is paired. Opening its files and running its saved '
                  'commands need one.'
            : 'Open files shared by your PC, and run the commands it saved.',
        next: computers == 0 ? 'Pair your PC in Devices → Add device.' : null,
      ),
    ];
  }
}

/// One row: title, status, the true line, and the one next step.
class _FactRow extends StatelessWidget {
  const _FactRow({required this.fact, required this.c});

  final ThisDeviceFact fact;
  final NexusUiColors c;

  @override
  Widget build(BuildContext context) {
    final (String label, Color colour) = switch (fact.state) {
      ThisDeviceState.works => ('Works here', c.online),
      ThisDeviceState.needsPhone => ('Needs an Android phone', c.textMuted),
      ThisDeviceState.needsDevice => ('Needs a paired device', c.textMuted),
      ThisDeviceState.needsPermission => ('Needs your permission', c.danger),
      ThisDeviceState.off => ('Off', c.textMuted),
    };
    return Container(
      key: fact.key,
      padding: const EdgeInsets.only(top: 12, bottom: 14),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: Text(fact.title, style: NexusType.rowTitle(c))),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  textAlign: TextAlign.right,
                  style: NexusType.rowMeta(
                    c,
                  ).copyWith(color: colour, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(fact.line, style: NexusType.rowMeta(c).copyWith(height: 1.4)),
          if (fact.next != null) ...<Widget>[
            const SizedBox(height: 6),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    fact.next!,
                    style: NexusType.rowMeta(
                      c,
                    ).copyWith(color: c.textMuted, fontStyle: FontStyle.italic),
                  ),
                ),
                if (fact.onNext != null && fact.nextLabel != null)
                  TextButton(
                    key: kNexusThisDeviceMicSettings,
                    onPressed: () => unawaited(fact.onNext!()),
                    child: Text(fact.nextLabel!),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
