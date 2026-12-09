/// Versioned contracts for future device actions.
///
/// This layer deliberately does not execute actions or choose an AI model.
/// MeshService can later transport an [AgentRequest] after pairing and apply
/// the target device's [DeviceCapabilities] before dispatch.
abstract final class AgentActions {
  // --- Core ---
  static const deviceList = 'device.list';
  static const ledBlink = 'led.blink';
  static const greet = 'greet';
  static const timeGet = 'time.get';
  static const mathCalc = 'math.calc';
  static const helpGet = 'help.get';
  static const clipboardWrite = 'clipboard.write';
  static const webSearch = 'search.web';
  static const noteCreate = 'note.create';
  static const timerSet = 'timer.set';
  static const openUrl = 'open.url';
  static const systemInfo = 'system.info';
  static const volumeSet = 'device.volume';

  // --- System ---
  static const appOpen = 'app.open';
  static const appClose = 'app.close';
  static const screenshot = 'device.screenshot';
  static const batteryGet = 'device.battery';
  static const brightnessSet = 'device.brightness';
  static const flashlightToggle = 'device.flashlight';
  static const airplaneModeSet = 'device.airplane';
  static const wifiToggle = 'device.wifi';
  static const bluetoothToggle = 'device.bluetooth';
  static const lockScreen = 'device.lock';
  static const deviceRestart = 'device.restart';

  // --- Communication ---
  static const callPlace = 'comm.call';
  static const messageSend = 'comm.message';
  static const emailSend = 'comm.email';

  // --- Media ---
  static const mediaPlay = 'media.play';

  /// Opens the phone's music player — `MediaStore.INTENT_ACTION_MUSIC_PLAYER`.
  /// Deliberately separate from [mediaPlay]: that one is a transport key for a
  /// player that is already running, and this one is the intent that starts one.
  static const musicPlay = 'music.play';
  static const mediaPause = 'media.pause';
  static const mediaNext = 'media.next';
  static const mediaPrev = 'media.prev';
  static const mediaShuffle = 'media.shuffle';
  static const mediaRepeat = 'media.repeat';

  // --- Productivity ---
  static const alarmSet = 'alarm.set';
  static const alarmDismiss = 'alarm.dismiss';

  /// Opens the clock app on its alarms page — the companion to [alarmSet],
  /// for "show my alarms". Deliberately not [appOpen] with `clock`: opening
  /// the app is not opening the list the user asked to see.
  static const alarmShow = 'alarm.show';
  static const timerStatus = 'timer.status';
  static const timerCancel = 'timer.cancel';
  static const reminderSet = 'reminder.set';
  static const weatherGet = 'weather.get';
  static const navOpen = 'nav.open';
  static const locationGet = 'location.get';
  static const intro = 'intro';
  static const musicSearch = 'music.search';
  static const currencyGet = 'currency.get';
  static const timezoneGet = 'timezone.get';
  static const calendarAdd = 'calendar.add';
  static const calendarRead = 'calendar.read';
  static const appDefault = 'assistant.appDefault';
  static const profileSet = 'profile.set';
  static const profileGet = 'profile.get';
  static const shoppingListAdd = 'note.shopping.add';
  static const shoppingListGet = 'note.shopping.get';
  static const darkModeSet = 'display.dark';
  static const defineWord = 'define.word';
  static const translateText = 'translate.text';
  static const unitConvert = 'convert.unit';

  // --- Fun ---
  static const randomDice = 'random.dice';
  static const randomCoin = 'random.coin';
  static const randomNumber = 'random.number';
  static const tellJoke = 'tell.joke';

  // --- Memory: facts the user tells us about their world ---
  static const memoryRemember = 'memory.remember';
  static const memoryRecall = 'memory.recall';
  static const memoryForget = 'memory.forget';
  static const memoryQuestion = 'memory.question';

  // --- Cross-device (mesh) ---
  static const findDevice = 'device.find';
  static const ringDevice = 'device.ring';

  /// Fetch a named file from a paired device over the local mesh. The
  /// request travels phone -> PC; the PC locates the file and streams it
  /// back. No cloud, no model — a deterministic, local-only transfer.
  static const fileFetch = 'file.fetch';

  // --- PC control: what a paired phone may ask a desktop to do ----------
  // Keyed requests, not sentences: a path, a window title, or the id of a
  // command saved on the PC. See `core/pc_control.dart` for the rules.
  static const pcOpenPath = 'pc.open';
  static const pcFocusWindow = 'pc.focus';
  static const pcRunSaved = 'pc.run';

  /// Read-only: the folders this PC shares and the names of its saved commands.
  /// The phone shows a picker instead of asking a person to type an id.
  static const pcList = 'pc.list';

  /// Read-only: one level of one shared folder, so the phone can pick a file.
  static const pcBrowse = 'pc.browse';
}

/// "play hotline bling on spotify": the known music players the assistant
/// can route to. Key is the normalized spoken name; value is the display
/// name and the app's search deep link. https links are used so the system
/// chooser can offer the installed player AND the browser fallback (the
/// web player) — the first pick is remembered by Android, like Siri.
/// The query text is appended URL-encoded.
const Map<String, (String, String)> musicApps = {
  'spotify': ('Spotify', 'https://open.spotify.com/search/'),
  'deezer': ('Deezer', 'https://www.deezer.com/search/'),
  'youtube music': ('YouTube Music', 'https://music.youtube.com/search?q='),
  'yt music': ('YouTube Music', 'https://music.youtube.com/search?q='),
  'youtube': ('YouTube', 'https://www.youtube.com/results?search_query='),
  'apple music': ('Apple Music', 'https://music.apple.com/search?term='),
  'amazon music': ('Amazon Music', 'https://music.amazon.com/search/'),
  'tidal': ('Tidal', 'https://tidal.com/search?q='),
  'soundcloud': ('SoundCloud', 'https://soundcloud.com/search?q='),
  'pandora': ('Pandora', 'https://www.pandora.com/search/'),
};

/// "navigate home with waze": the known navigation apps for voice routing,
/// keyed by normalized spoken name. https links keep the browser fallback
/// (web maps) alongside the installed app in the chooser.
const Map<String, (String, String)> navApps = {
  'waze': ('Waze', 'https://waze.com/ul?q='),
  'google maps': (
    'Google Maps',
    'https://www.google.com/maps/dir/?api=1&destination=',
  ),
  'maps': (
    'Google Maps',
    'https://www.google.com/maps/dir/?api=1&destination=',
  ),
  'apple maps': ('Apple Maps', 'https://maps.apple.com/?daddr='),
};

/// "add dinner to google calendar": the known calendar apps for voice
/// routing. The deep links open the app's new-event form with the title
/// pre-filled — the user still confirms, exactly like the system intent.
const Map<String, (String, String)> calendarApps = {
  'google': (
    'Google Calendar',
    'https://calendar.google.com/calendar/render?action=TEMPLATE&text=',
  ),
  'outlook': (
    'Outlook Calendar',
    'https://outlook.live.com/calendar/0/deeplink/compose?subject=',
  ),
};

/// Every target `open <app>` (and its "launch" / "start" / "go to"
/// variants) may name without asking the brain first: the union of the
/// voice-routed stores above and the apps the executor can actually launch
/// (Android package aliases and desktop site shortcuts in
/// `device_executor.dart`, plus the system basics). Anything else —
/// "open the navigator" — is not an app open; the interpreter returns unknown so
/// the phrase falls through to the conversational brain instead of
/// fuzzy-launching whatever the platform guesses.
const Set<String> knownOpenTargets = {
  // Voice-routed stores.
  'spotify',
  'deezer',
  'youtube music',
  'yt music',
  'youtube',
  'apple music',
  'amazon music',
  'tidal',
  'soundcloud',
  'pandora',
  'waze',
  'google maps',
  'maps',
  'apple maps',
  'google',
  'outlook',
  // Apps the executor can launch or open in the browser.
  'chrome',
  'browser',
  'gmail',
  'email',
  'mail',
  'camera',
  'photos',
  'gallery',
  'calendar',
  'clock',
  'calculator',
  'settings',
  'messages',
  'sms',
  'phone',
  'dialer',
  'contacts',
  'files',
  'music',
  'netflix',
  'instagram',
  'twitter',
  'x',
  'facebook',
  'whatsapp',
  'telegram',
  'discord',
  'slack',
  'teams',
  'zoom',
  'tiktok',
  'reddit',
  'pinterest',
  'snapchat',
  'linkedin',
  'podcast',
  'news',
  'drive',
  'docs',
  'sheets',
  'slides',
  'keep',
  'wallet',
  'play store',
  'playstore',
  'store',
  'github',
};

/// "open spotify" spoken on Android: the package whose launcher entry is a
/// better target than the spoken word. Keyed by the lower-case name the user
/// says; the native side prefers the hint and falls back to fuzzy-matching the
/// installed app labels, so a missing or renamed package is not a dead end.
///
/// The map lives here because two callers need it — the command executor's
/// app routes and the fast path's [AgentActions.appOpen] — and a second copy is
/// how "open browser" came to mean Chrome in one path and nothing in another.
const Map<String, String> androidAppPackages = <String, String>{
  'youtube': 'com.google.android.youtube',
  'chrome': 'com.android.chrome',
  'browser': 'com.android.chrome',
  'gmail': 'com.google.android.gm',
  'email': 'com.google.android.gm',
  'mail': 'com.google.android.gm',
  'maps': 'com.google.android.apps.maps',
  'camera': 'com.android.camera',
  'photos': 'com.google.android.apps.photos',
  'gallery': 'com.google.android.apps.photos',
  'calendar': 'com.google.android.calendar',
  'clock': 'com.google.android.deskclock',
  'calculator': 'com.google.android.calculator',
  'settings': 'com.android.settings',
  'messages': 'com.google.android.apps.messaging',
  'sms': 'com.google.android.apps.messaging',
  'phone': 'com.google.android.dialer',
  'dialer': 'com.google.android.dialer',
  'contacts': 'com.google.android.contacts',
  'files': 'com.google.android.apps.nbu.files',
  'spotify': 'com.spotify.music',
  'music': 'com.google.android.apps.music',
  'netflix': 'com.netflix.mediaclient',
  'instagram': 'com.instagram.android',
  'twitter': 'com.twitter.android',
  'x': 'com.twitter.android',
  'facebook': 'com.facebook.katana',
  'whatsapp': 'com.whatsapp',
  'telegram': 'org.telegram.messenger',
  'discord': 'com.discord',
  'slack': 'com.Slack',
  'teams': 'com.microsoft.teams',
  'zoom': 'us.zoom.videomeetings',
  'tiktok': 'com.zhiliaoapp.musically',
  'reddit': 'com.reddit.frontpage',
  'pinterest': 'com.pinterest',
  'snapchat': 'com.snapchat.android',
  'linkedin': 'com.linkedin.android',
  'deezer': 'deezer.android.app',
  'podcast': 'com.google.android.apps.podcasts',
  'news': 'com.google.android.apps.magazines',
  'drive': 'com.google.android.apps.docs',
  'docs': 'com.google.android.apps.docs',
  'sheets': 'com.google.android.apps.docs.editors.sheets',
  'slides': 'com.google.android.apps.docs.editors.slides',
  'keep': 'com.google.android.apps.keep',
  'wallet': 'com.google.android.apps.walletnfcrel',
  'play store': 'com.android.vending',
  'playstore': 'com.android.vending',
  'store': 'com.android.vending',
};

/// The package hint for a spoken app name: the alias when there is one, or the
/// name itself so the native side's fuzzy match still has something to try.
String androidPackageHint(String query) {
  final lower = query.toLowerCase().trim().replaceFirst(RegExp(r'^the '), '');
  return androidAppPackages[lower] ?? lower;
}

class ParsedCommand {
  final String action;
  final String target;
  final Map<String, dynamic> arguments;

  const ParsedCommand({
    required this.action,
    required this.target,
    this.arguments = const {},
  });

  AgentRequest toRequest({
    required String requestId,
    AgentApproval approval = AgentApproval.required,
  }) => AgentRequest(
    requestId: requestId,
    target: target,
    action: action,
    arguments: arguments,
    approval: approval,
  );
}

/// Parses only deterministic commands whose target and arguments are explicit.
/// A future model can produce the same [ParsedCommand] shape without changing
/// execution or authorization.
ParsedCommand? parseCommand(String input) {
  final text = input.trim().toLowerCase();
  if (text == 'show my devices' || text == 'list devices') {
    return const ParsedCommand(
      action: AgentActions.deviceList,
      target: 'local',
    );
  }
  final blink = RegExp(r'^(?:blink|flash) (.+)$').firstMatch(text);
  if (blink != null) {
    final target = blink.group(1)!.replaceFirst(RegExp(r'^the '), '').trim();
    return ParsedCommand(action: AgentActions.ledBlink, target: target);
  }
  return null;
}

class AgentDeviceSnapshot {
  final String id;
  final String name;
  final bool online;
  final List<DeviceCapability> capabilities;

  /// Whether the supplied peer capabilities arrived in a proven frame. False
  /// is unproven; null means legacy snapshot semantics.
  final bool? capabilitiesVerified;

  /// Explicit peer advertisement state; empty announced lists must not trigger
  /// a platform fallback.
  final bool capabilitiesAnnounced;

  /// The platform the device reported, or '' when it never said. It is a plain
  /// string rather than an enum because peers report whatever they are, and an
  /// unrecognised platform must read as "unknown", not as a wrong kind.
  final String platform;

  const AgentDeviceSnapshot({
    required this.id,
    required this.name,
    required this.online,
    this.capabilities = const [],
    this.capabilitiesVerified,
    this.capabilitiesAnnounced = false,
    this.platform = '',
  });

  @override
  bool operator ==(Object other) =>
      other is AgentDeviceSnapshot &&
      other.id == id &&
      other.name == name &&
      other.online == online &&
      other.platform == platform &&
      other.capabilitiesVerified == capabilitiesVerified &&
      other.capabilitiesAnnounced == capabilitiesAnnounced &&
      _sameCapabilities(other.capabilities, capabilities);

  @override
  int get hashCode => Object.hash(id, name, online, capabilities.length);

  static bool _sameCapabilities(
    List<DeviceCapability> a,
    List<DeviceCapability> b,
  ) =>
      a.length == b.length &&
      a.indexed.every(
        (entry) =>
            entry.$2.id == b[entry.$1].id &&
            entry.$2.version == b[entry.$1].version,
      );
}

sealed class AgentDispatch {
  const AgentDispatch();
}

class AgentDeviceList extends AgentDispatch {
  final List<AgentDeviceSnapshot> devices;

  const AgentDeviceList(this.devices);
}

class AgentActionPlan extends AgentDispatch {
  final AgentRequest request;

  const AgentActionPlan(this.request);
}

/// A plain answer, rendered as text — e.g. the time, a math result, or a
/// greeting. No device action is involved.
class AgentMessage extends AgentDispatch {
  final String text;

  /// When true the UI keeps the answer fresh (e.g. a ticking clock) instead
  /// of freezing the value from the moment the command ran.
  final bool live;

  /// The action that triggered this message, if any. Used by the UI to
  /// execute side effects (open browser, save note, etc.).
  final String? action;

  /// Arguments for the action, if any.
  final Map<String, dynamic>? arguments;

  /// Structured payload behind this message. A successful file fetch carries
  /// its file here ({'path', 'name', 'size', 'peer'}) so the card can render
  /// the file as an object to act on — open, share, delete — instead of a
  /// sentence with a raw path in it. Null for plain answers.
  final Map<String, dynamic>? data;

  const AgentMessage(
    this.text, {
    this.live = false,
    this.action,
    this.arguments,
    this.data,
  });
}

// Platform gating is not here: this file is the vocabulary (action ids and
// message shapes) and nothing else. What a device of a given platform
// advertises is derived from the capability registry — see
// `core/capability.dart`'s `defaultCapabilitiesFor`.

/// The questions Nexus asks when a sentence named the action but not the
/// contact, worded once for every layer that can raise one.
///
/// The interpreter asks before dispatch ("text on my phone"), the catalogue
/// asks when the dispatched command reached it with no contact, and a device
/// agent asks when its own address book needs the name. Three layers, one
/// question: a user who is asked the same thing twice must not read two
/// different sentences, and a wording owned in three places drifts the first
/// time one of them is edited.
abstract final class AgentAsks {
  static const String whoToCall = 'Who should I call?';
  static const String whoToText = 'Who should I text?';
  static const String whoToEmail = 'Who should I email?';
}

/// The assistant needs one more piece of information before it can act —
/// either a missing argument ("which playlist?") or a phrase it has never
/// heard before ("what should \"bring me home\" mean?"). The UI shows the
/// question and sends the answer back through the same input box.
class AgentClarification extends AgentDispatch {
  final String question;

  /// Identifies what is being asked. `arg:<key>` asks for an argument
  /// default (e.g. `arg:media.play.playlist`); `teach:<phrase>` asks the user
  /// to teach a new phrase by typing the command it should mean.
  final String key;

  /// Optional examples / expected shape, shown under the question.
  final String? hint;

  const AgentClarification({
    required this.question,
    required this.key,
    this.hint,
  });
}

class AgentDispatchResult {
  final AgentResultStatus status;
  final String message;
  final AgentDispatch? dispatch;

  /// The list a read-only action answered with (a PC share list, a folder
  /// listing). Null for every other answer, and never sent when empty, so an
  /// ordinary reply still fits in a message and a sentence.
  final Map<String, dynamic>? data;

  const AgentDispatchResult({
    required this.status,
    this.message = '',
    this.dispatch,
    this.data,
  });
}

class DeviceCapability {
  final String id;
  final int version;

  const DeviceCapability(this.id, {this.version = 1});

  Map<String, dynamic> toJson() => {'id': id, 'version': version};

  factory DeviceCapability.fromJson(Map<String, dynamic> json) =>
      DeviceCapability(
        json['id'] as String,
        version: (json['version'] as num?)?.toInt() ?? 1,
      );
}

class DeviceCapabilities {
  final String deviceId;
  final int version;
  final List<DeviceCapability> capabilities;

  const DeviceCapabilities({
    required this.deviceId,
    this.version = 1,
    this.capabilities = const [],
  });

  bool supports(String id, {int version = 1}) =>
      capabilities.any((c) => c.id == id && c.version >= version);

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'version': version,
    'capabilities': capabilities.map((c) => c.toJson()).toList(),
  };

  factory DeviceCapabilities.fromJson(Map<String, dynamic> json) =>
      DeviceCapabilities(
        deviceId: json['deviceId'] as String,
        version: (json['version'] as num?)?.toInt() ?? 1,
        capabilities: (json['capabilities'] as List? ?? const [])
            .whereType<Map>()
            .map(
              (item) =>
                  DeviceCapability.fromJson(Map<String, dynamic>.from(item)),
            )
            .toList(),
      );
}

enum AgentApproval { required, approved, denied }

enum AgentResultStatus { succeeded, required, denied, unavailable, needsInfo }

/// What a status means, in words. The vocabulary lives with the enum it
/// describes so the three places that speak about a result — the chip, the
/// line under "Sent to …", and the fallback when a result carries no reason
/// — cannot drift apart or disagree about what the same status means.
///
/// Colour is deliberately not here: which tint a status wears is a theme
/// decision and belongs to the UI, while what it *says* is core vocabulary.
extension AgentResultStatusWording on AgentResultStatus {
  /// The chip's short name for this status.
  String get label => switch (this) {
    AgentResultStatus.succeeded => 'Done',
    AgentResultStatus.required => 'Approval needed',
    AgentResultStatus.denied => 'Denied',
    AgentResultStatus.unavailable => 'Unavailable',
    AgentResultStatus.needsInfo => 'Question',
  };

  /// Whether Nexus is *asking* rather than reporting an outcome.
  ///
  /// A question is answered by the user, so it is never a verdict on the
  /// request. "Who should I call?" means the sentence was incomplete, not
  /// that calling is broken, and reading it under the label `Unavailable`
  /// said the opposite of what the app had actually done.
  bool get isQuestion => this == AgentResultStatus.needsInfo;

  /// Whether this status is something Nexus genuinely could not do.
  ///
  /// This is the whole vocabulary of the core's error state, and the reason
  /// it is spelled out here rather than compared inline: the two statuses
  /// that look most like failures are not. [AgentResultStatus.denied] is a no
  /// the user gave and [AgentResultStatus.required] is a gate they have not
  /// answered yet — both are the user exercising control, and colouring the
  /// core red for either would blame them for it. Only
  /// [AgentResultStatus.unavailable] means "Nexus tried and could not".
  bool get isFailure => this == AgentResultStatus.unavailable;

  /// The full honest sentence for a result that came back from a *paired
  /// device*, which is the same obligation as [explain] in a different voice.
  ///
  /// [words] is what the device answered when it answered in words, and
  /// [message] is the reason it gave; the most specific thing it said always
  /// wins, because a result is never worth reporting without its reason.
  ///
  /// With neither, this refuses to invent one. It used to return a bare
  /// fragment — "it could not do it." — that the caller glued onto a delivery
  /// claim, producing "Sent to TVcraft's phone — it could not do it.": a
  /// sentence that contradicts itself and explains nothing. So a failure is
  /// now attributed to the device that actually tried, and "Sent to" is only
  /// used where the work really was accepted.
  ///
  /// Wording that describes what *this* device can do belongs to [explain]
  /// and is not reused here: the peer may well have capabilities this device
  /// lacks, so those sentences would be false about it.
  String reportFrom(String device, {String message = '', String? words}) {
    final said = words?.trim() ?? '';
    final reason = said.isNotEmpty ? said : message.trim();
    if (reason.isNotEmpty) {
      return this == AgentResultStatus.succeeded
          ? 'Sent to $device — $reason'
          : '$device — $reason';
    }
    return switch (this) {
      AgentResultStatus.succeeded => 'Sent to $device — done.',
      AgentResultStatus.required => '$device is waiting for approval.',
      AgentResultStatus.denied => '$device was told no, so nothing ran.',
      AgentResultStatus.unavailable => '$device couldn\'t do that.',
      AgentResultStatus.needsInfo => '$device needs one more detail.',
    };
  }

  /// The full honest explanation, preferring the result's own [message].
  ///
  /// A bare verdict like "Unavailable" tells the user nothing about what is
  /// missing or what would change it, and reads as the app pretending it
  /// tried. Results normally carry a specific reason, but one can arrive
  /// empty — a few dispatch paths return none, and a paired device can send
  /// one over the mesh — so a non-success status always falls back to
  /// explaining itself. Success has nothing to apologise for and stays empty.
  String explain([String message = '']) {
    final said = message.trim();
    if (said.isNotEmpty) return said;
    return switch (this) {
      AgentResultStatus.succeeded => '',
      AgentResultStatus.required => 'Waiting for your go-ahead.',
      AgentResultStatus.denied => 'You said no, so nothing ran.',
      AgentResultStatus.needsInfo => 'I need one more detail first.',
      AgentResultStatus.unavailable =>
        'I can\'t do that on this device — it needs an app or a capability '
            'that isn\'t here. A paired device that has it can, from Devices.',
    };
  }
}

class AgentRequest {
  final int version;
  final String requestId;
  final String target;
  final String action;
  final Map<String, dynamic> arguments;
  final AgentApproval approval;

  const AgentRequest({
    required this.requestId,
    required this.target,
    required this.action,
    this.arguments = const {},
    this.approval = AgentApproval.required,
    this.version = 1,
  });

  Map<String, dynamic> toJson() => {
    'version': version,
    'requestId': requestId,
    'target': target,
    'action': action,
    'arguments': arguments,
    'approval': approval.name,
  };

  factory AgentRequest.fromJson(Map<String, dynamic> json) => AgentRequest(
    version: (json['version'] as num?)?.toInt() ?? 1,
    requestId: json['requestId'] as String,
    target: json['target'] as String,
    action: json['action'] as String,
    arguments: Map<String, dynamic>.from(
      (json['arguments'] as Map?) ?? const {},
    ),
    approval: AgentApproval.values.firstWhere(
      (value) => value.name == json['approval'],
      orElse: () => AgentApproval.required,
    ),
  );

  bool isAuthorized(DeviceCapabilities device) =>
      approval == AgentApproval.approved &&
      target.toLowerCase() == device.deviceId.toLowerCase() &&
      device.supports(action);
}

/// Converts one parsed command into a local result or a checked request.
AgentDispatchResult dispatchCommand({
  required ParsedCommand command,
  List<AgentDeviceSnapshot> devices = const [],
  DeviceCapabilities? targetDevice,
  AgentApproval approval = AgentApproval.required,
  String requestId = 'local-command',
}) {
  if (command.action == AgentActions.deviceList && command.target == 'local') {
    return AgentDispatchResult(
      status: AgentResultStatus.succeeded,
      dispatch: AgentDeviceList(List.unmodifiable(devices)),
    );
  }
  // clipboard.write: an explicit, cross-device action — it pushes text to
  // every other device and needs the same local approval as a hardware action.
  if (command.action == AgentActions.clipboardWrite &&
      command.target == 'local') {
    final text = (command.arguments['text'] as String?)?.trim() ?? '';
    if (text.isEmpty) {
      // Nothing to copy is a missing detail, not a broken feature: the user
      // said "copy to my phone" without saying what.
      return const AgentDispatchResult(
        status: AgentResultStatus.needsInfo,
        message: 'Nothing to copy. Try "copy hello to my phone".',
      );
    }
    if (approval == AgentApproval.required) {
      return const AgentDispatchResult(
        status: AgentResultStatus.required,
        message: 'Local approval is required.',
      );
    }
    if (approval == AgentApproval.denied) {
      return const AgentDispatchResult(
        status: AgentResultStatus.denied,
        message: 'The action was denied locally.',
      );
    }
    return AgentDispatchResult(
      status: AgentResultStatus.succeeded,
      dispatch: AgentActionPlan(
        command.toRequest(
          requestId: requestId,
          approval: AgentApproval.approved,
        ),
      ),
    );
  }
  if (command.action != AgentActions.ledBlink) {
    return const AgentDispatchResult(status: AgentResultStatus.unavailable);
  }
  if (command.target.trim().isEmpty) {
    return const AgentDispatchResult(
      status: AgentResultStatus.unavailable,
      message: 'A target device is required.',
    );
  }
  final target = targetDevice;
  if (target == null ||
      target.deviceId.toLowerCase() != command.target.toLowerCase() ||
      !target.supports(AgentActions.ledBlink)) {
    return const AgentDispatchResult(
      status: AgentResultStatus.unavailable,
      message: 'The target does not support led.blink.',
    );
  }
  if (approval == AgentApproval.required) {
    return const AgentDispatchResult(
      status: AgentResultStatus.required,
      message: 'Local approval is required.',
    );
  }
  if (approval == AgentApproval.denied) {
    return const AgentDispatchResult(
      status: AgentResultStatus.denied,
      message: 'The action was denied locally.',
    );
  }
  final request = command.toRequest(
    requestId: requestId,
    approval: AgentApproval.approved,
  );
  return AgentDispatchResult(
    status: AgentResultStatus.succeeded,
    dispatch: AgentActionPlan(request),
  );
}
