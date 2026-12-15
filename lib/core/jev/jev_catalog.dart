// The Jev command catalog: one owner for the label, the sentence pattern
// group, the reply wording, the permission and the platform support of every
// local command.
//
// The rule decider, the Laya decider's choice list, the router and
// `docs/COMMANDS.md` all read this file, so a command cannot be routed on a
// phone while the docs claim it is everywhere, or answer with wording nobody
// wrote down.
//
// Patterns are written against [jevNormalize] output: lower case, no
// apostrophes or hyphens, punctuation as spaces, colon kept inside a clock
// time. They are the rule fallback's own grammar — a command needs its
// patterns to match, not just its label to exist.
library;

/// Platforms a command can run on tonight. A platform outside the set gets an
/// honest sentence naming where the command does work, never silence.
enum JevPlatform {
  android,
  ios,
  linux,
  windows,
  macos;

  String get label => switch (this) {
    JevPlatform.android => 'Android',
    JevPlatform.ios => 'iPhone',
    JevPlatform.linux => 'Linux PC',
    JevPlatform.windows => 'Windows PC',
    JevPlatform.macos => 'Mac',
  };
}

/// Which of [platforms] the current platform belongs to, when it is known.
const Set<JevPlatform> kJevAllPlatforms = <JevPlatform>{
  JevPlatform.android,
  JevPlatform.ios,
  JevPlatform.linux,
  JevPlatform.windows,
  JevPlatform.macos,
};

/// One local command, in words a person reads.
class JevCommand {
  const JevCommand({
    required this.id,
    required this.title,
    required this.patternGroup,
    required this.examples,
    required this.patterns,
    required this.reply,
    required this.permission,
    required this.platforms,
    this.limits,
  });

  /// Stable intent label, e.g. `timer.set`. This is what Laya chooses between
  /// and what the router switches on.
  final String id;

  /// Short name for the docs.
  final String title;

  /// The sentence pattern group: a plain-word shape, e.g. "set a timer for
  /// <length>".
  final String patternGroup;

  /// Example sentences a user can say.
  final List<String> examples;

  /// Regular expressions the instant rule decider tries, in catalog order.
  final List<String> patterns;

  /// Reply wording. Phrases in braces are filled by the router or the shell
  /// (e.g. `{time}`). Device switches are answered by the device backends
  /// because only they know what really happened.
  final String reply;

  /// The permission or platform access the command needs, in plain words.
  final String permission;

  /// Platforms where this command runs locally without a cloud account.
  final Set<JevPlatform> platforms;

  /// One honest sentence about a platform limit, when there is one.
  final String? limits;

  bool supports(JevPlatform platform) => platforms.contains(platform);

  String get platformList => platforms.map((p) => p.label).join(', ');
}

/// Every Jev command, in matching order: specific commands first, small talk
/// last, so "stop the music" reaches `music.pause` before `smalltalk.stop`.
const List<JevCommand> kJevCommands = <JevCommand>[
  // --- Questions Nexus answers locally ---
  JevCommand(
    id: 'question.time',
    title: 'Time',
    patternGroup: '"what time is it", "what\'s the time", "time now"',
    examples: <String>['what time is it', "what's the time", 'time now'],
    patterns: <String>[
      r'^(?:what(?:s| is)?(?: the)? time(?: is it| is it now| now)?|tell me the time|time now|current time)$',
      r'^(?:what time is it|what time it is)$',
    ],
    reply: '{clock}',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'question.date',
    title: 'Date',
    patternGroup: '"what\'s the date", "what day is it", "today\'s date"',
    examples: <String>["what's the date", 'what day is it', "today's date"],
    patterns: <String>[
      r'^(?:what(?:s| is)?(?: the| todays?)? date(?: today)?|what day is it(?: today)?|what(?:s| is) today|todays date|date today|tell me the date|current date|what date is it)$',
    ],
    reply: '{date}',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'question.battery',
    title: 'Battery level',
    patternGroup: '"battery", "how much battery is left", "what\'s my battery level"',
    examples: <String>['battery', 'how much battery is left', "what's my battery level"],
    patterns: <String>[
      r'^(?:what(?:s| is)?(?: the| my)? battery(?: level| status| percentage)?|battery(?: level| status| percentage)?|how much battery(?: is left| do i have| have i got| left)?|how is (?:the|my) battery)$',
    ],
    reply: '{battery}',
    permission: 'None beyond reading the device status. Android battery reads need no extra permission; a Linux PC with a battery reads /sys/class/power_supply.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot read the battery through Nexus yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'question.list',
    title: 'What is on my list',
    patternGroup: '"what\'s on my list", "show my reminders", "show my tasks"',
    examples: <String>[
      "what's on my list",
      'show my reminders',
      'show my tasks',
      'what are my reminders',
    ],
    patterns: <String>[
      r'^(?:what(?:s| is) on (?:my|the) list|my list|show (?:me )?my list|show (?:me )?my reminders|read (?:me )?my reminders|show (?:me )?my tasks|what reminders do i have|what(?:s| is) on my to ?do list|what are my reminders)$',
    ],
    reply: '{list}',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),

  // --- Timers ---
  JevCommand(
    id: 'timer.set',
    title: 'Set a timer',
    patternGroup:
        '"set a timer for <length>", "start a <length> timer", "timer for <length>"',
    examples: <String>[
      'set a timer for 10 minutes',
      'set a timer for 1 hour 30 minutes',
      'start a 5 minute timer',
      'timer for 30 seconds',
    ],
    patterns: <String>[
      r'^(?:set|start|begin|put on)\s+(?:a\s+|an\s+|the\s+|my\s+)?(?:timer|countdown)\s*(?:for\s+|of\s+|to\s+)?(.+)$',
      r'^(?:timer|countdown)\s+(?:for\s+|of\s+)?(.+)$',
      r'^(?:set|start|begin|put on)\s+(?:a\s+|an\s+|the\s+|my\s+)?(.+?)\s+(?:timer|countdown)$',
      r'^(?:a\s+|an\s+|the\s+)?(.+?)\s+(?:timer|countdown)$',
    ],
    reply: 'Timer set for {time}.',
    permission:
        'None on the phone (Android Clock). On a Linux PC, desktop notifications (notify-send); the timer runs while Nexus is open.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot set timers yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'timer.cancel',
    title: 'Cancel timers',
    patternGroup:
        '"cancel my timers", "cancel the timer", "stop the timer", "clear my timers"',
    examples: <String>[
      'cancel my timers',
      'cancel the timer',
      'stop my 5 min timer',
      'stpo the timer',
      'clear all timers',
    ],
    patterns: <String>[
      r'^(?:stop|stpo|stp|sopp|cancel|canel|cancle|clear|end|delete|remove|dismiss|kill|turn off|switch off|shut off)\s+(?:(?:all|my|the|this|that|a)\s+)*(?:\d+\s*(?:hours?|hrs?|hr|h|minutes?|mins?|min|m|seconds?|secs?|sec|s)\s+)?(?:timer|timers|countdown|countdowns|minuteur|minuteurs)(?:\s+(?:for\s+)?\d+\s*(?:hours?|hrs?|hr|h|minutes?|mins?|min|m|seconds?|secs?|sec|s))?$',
      r'^(?:turn|switch|shut)\s+(?:the\s+|my\s+)?(?:timer|countdown|minuteur)\s+off$',
      r'^(?:cancel|stop|clear)\s+all\s+timers$',
    ],
    reply: 'Timers cancelled.',
    permission:
        'Android Notification access, so Nexus can use the Clock app timer notification\'s own Cancel button and confirm the timer disappeared. On a Linux PC, none.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'On Android, stopping a running Clock timer needs Notification access for Nexus. Without it Nexus opens the switch and does not claim a stop.',
  ),
  JevCommand(
    id: 'timer.status',
    title: 'Timer time left',
    patternGroup:
        '"how long is left", "how much time is left on my timer", "timer status"',
    examples: <String>[
      'how long is left',
      'how much time is left',
      'timer status',
      'how long is left on my timer',
    ],
    patterns: <String>[
      r'^(?:how long is left(?: on (?:my |the )?timer)?|how much time (?:is )?left(?: on (?:my |the )?timer)?|time (?:left|remaining)(?: on (?:my |the )?timer)?|timer status|how long until (?:the |my )?timer(?: rings)?|how long (?:does|is) (?:my|the) timer(?: have left)?)$',
    ],
    reply: 'Time left on the timer.',
    permission: 'None.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Nexus reports timers it set. A timer started in the Clock app is not visible to an app on Android.',
  ),

  // --- Alarms ---
  JevCommand(
    id: 'alarm.set',
    title: 'Set an alarm',
    patternGroup:
        '"set an alarm for <time>", "wake me up at <time>", "alarm for <time>"',
    examples: <String>[
      'set an alarm for 7',
      'set an alarm for 7am',
      'wake me up at 6:45',
      'alarm for 8:30 pm',
    ],
    patterns: <String>[
      r'^(?:set|put|make)\s+(?:an?\s+|my\s+|the\s+)?alarm\s+(?:for\s+|at\s+)?(.+)$',
      r'^wake me (?:up )?(?:at|for)?\s*(.+)$',
      r'^alarm\s+(?:for\s+|at\s+)?(.+)$',
      r'^(?:set|put|make)\s+(?:a\s+|an\s+|my\s+|the\s+)?(.+?)\s+alarm$',
      r'^(?:a\s+|an\s+|the\s+)?(.+?)\s+alarm$',
    ],
    reply: 'Alarm set for {time}.',
    permission:
        'Android alarm permission (SET_ALARM), no extra prompt. On a Linux PC, desktop notifications while Nexus is open.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot set alarms yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'alarm.cancel',
    title: 'Cancel alarms',
    patternGroup:
        '"cancel my alarm", "cancel all my alarms", "turn off my alarm", "dismiss my alarm"',
    examples: <String>[
      'cancel my alarm',
      'cancel all my alarms',
      'turn off the alarm',
      'dismiss my alarm',
    ],
    patterns: <String>[
      r'^(?:cancel|stop|dismiss|clear|turn off|delete|remove)\s+(?:all\s+)?(?:my\s+|the\s+)?alarms?$',
      r'^(?:cancel|turn off|dismiss)\s+all\s+(?:my\s+)?alarms$',
    ],
    reply: 'Alarm cancelled.',
    permission: 'Android alarm permission (SET_ALARM), no extra prompt.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot cancel alarms yet; they say so in one sentence.',
  ),

  // --- Reminders: time, place, task (all routed through the decider) ---
  JevCommand(
    id: 'reminder.time',
    title: 'Time reminder',
    patternGroup:
        '"remind me to <task> at <time>", "remind me in <length> to <task>", "set a reminder to <task> at <time>"',
    examples: <String>[
      'remind me to take out the trash at 8pm',
      'remind me in 10 minutes to stretch',
      'remind me at 7:30 to call mom',
      'remind me to buy milk at 6 pm',
    ],
    patterns: <String>[
      r'^(?:remind me|set (?:a |the )?reminder|remember to|reminder)\b.*$',
    ],
    reply: 'Reminder set for {time} — I\'ll tell you then.',
    permission: 'None for a reminder while Nexus is open; Android notifications for a reminder that rings in the background.',
    platforms: kJevAllPlatforms,
    limits:
        'Background alarm ringing is Android only; on a PC a reminder fires while Nexus is open.',
  ),
  JevCommand(
    id: 'reminder.place',
    title: 'Place reminder',
    patternGroup:
        '"remind me to <task> at <place>", "remind me to <task> when I get to <place>"',
    examples: <String>[
      'remind me to buy milk at the store',
      'remind me to call mom when I get to work',
      'remind me at the pharmacy to pick up pills',
    ],
    patterns: <String>[
      r'^(?:remind me|set (?:a |the )?reminder|remember to|reminder)\b.*$',
    ],
    reply: 'I will remind you to {item} when you arrive at {place}.',
    permission:
        'Location reminders switch in Settings › Capabilities, plus Android location permission. The place name is looked up on OpenStreetMap once.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Place reminders need the phone\'s geofences, so they run on Android only; a PC says so in one sentence.',
  ),
  JevCommand(
    id: 'reminder.task',
    title: 'Task reminder',
    patternGroup:
        '"remind me to <task>" (no time or place), "set a reminder to <task>"',
    examples: <String>[
      'remind me to call mom',
      'remind me to buy milk',
      'set a reminder to stretch',
    ],
    patterns: <String>[
      r'^(?:remind me|set (?:a |the )?reminder|remember to|reminder)\b.*$',
    ],
    reply: 'Added to your list: {item}.',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),

  // --- Flashlight ---
  JevCommand(
    id: 'flashlight.on',
    title: 'Flashlight on',
    patternGroup:
        '"turn on the flashlight", "turn the torch on", "flash on"',
    examples: <String>[
      'turn on the flashlight',
      'torch on',
      'flash on',
      'switch the flashlight on',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put)\s+on\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash|light)$',
      r'^(?:turn|switch)\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash|light)\s+on$',
      r'^(?:flashlight|torch|flash)\s+on$',
      r'^(?:enable|start)\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash)$',
    ],
    reply: 'Flashlight on.',
    permission: 'Android camera flash (no runtime prompt on most phones).',
    platforms: <JevPlatform>{JevPlatform.android},
    limits: 'Only Android phones have a flashlight Nexus can switch.',
  ),
  JevCommand(
    id: 'flashlight.off',
    title: 'Flashlight off',
    patternGroup:
        '"turn off the flashlight", "turn the torch off", "flash off"',
    examples: <String>[
      'turn off the flashlight',
      'torch off',
      'flash off',
      'switch the flashlight off',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put)\s+off\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash|light)$',
      r'^(?:turn|switch)\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash|light)\s+off$',
      r'^(?:flashlight|torch|flash)\s+off$',
      r'^(?:disable|stop)\s+(?:the\s+|my\s+)?(?:flashlight|torch|flash)$',
    ],
    reply: 'Flashlight off.',
    permission: 'Android camera flash.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits: 'Only Android phones have a flashlight Nexus can switch.',
  ),

  // --- Music ---
  JevCommand(
    id: 'music.play',
    title: 'Play music',
    patternGroup: '"play", "resume", "play music", "play some music"',
    examples: <String>['play', 'resume', 'play music', 'play some music'],
    patterns: <String>[
      r'^(?:play|resume)(?:\s+(?:some|the|my))?(?:\s*(?:music|musique|playback))?$',
      r'^(?:start|put on)\s+(?:some\s+|the\s+|my\s+)?music$',
    ],
    reply: 'Playing.',
    permission:
        'Android media session (no extra permission); on Linux PC, playerctl (MPRIS).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot control the media session yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'music.pause',
    title: 'Pause music',
    patternGroup: '"pause", "pause the music", "stop the music"',
    examples: <String>['pause', 'pause music', 'stop the music'],
    patterns: <String>[
      r'^pause(?:\s+(?:the\s+|my\s+)?(?:music|playback|song))?$',
      r'^(?:stop|hold)\s+(?:the\s+|my\s+)?(?:music|playback)$',
    ],
    reply: 'Paused.',
    permission: 'Android media session; on Linux PC, playerctl.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot control the media session yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'music.next',
    title: 'Next song',
    patternGroup: '"next", "next song", "skip", "skip this song"',
    examples: <String>['next', 'next song', 'skip', 'skip this song'],
    patterns: <String>[
      r'^(?:next|skip)(?:\s+(?:this\s+|the\s+|a\s+)?(?:song|track))?$',
    ],
    reply: 'Next track.',
    permission: 'Android media session; on Linux PC, playerctl.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot control the media session yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'music.previous',
    title: 'Previous song',
    patternGroup: '"previous", "previous song", "go back"',
    examples: <String>['previous', 'previous song', 'go back a song'],
    patterns: <String>[
      r'^(?:previous|prev)(?:\s+(?:song|track))?$',
      r'^(?:play\s+(?:the\s+)?previous\s+(?:song|track)|go back(?:\s+a\s+(?:song|track))?)$',
    ],
    reply: 'Previous track.',
    permission: 'Android media session; on Linux PC, playerctl.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot control the media session yet; they say so in one sentence.',
  ),

  // --- Volume ---
  JevCommand(
    id: 'volume.up',
    title: 'Volume up',
    patternGroup:
        '"volume up", "turn the volume up", "turn it up", "louder"',
    examples: <String>[
      'volume up',
      'turn the volume up',
      'turn it up',
      'louder',
    ],
    patterns: <String>[
      r'^(?:(?:turn|switch)\s+)?(?:the\s+|my\s+)?(?:volume|sound)\s+up$',
      r'^(?:turn|switch)\s+(?:it|(?:the\s+)?(?:volume|sound|music))\s+up$',
      r'^(?:louder|make it louder|increase (?:the )?(?:volume|sound)|raise (?:the )?(?:volume|sound)|turn up (?:the )?(?:volume|sound|music))$',
    ],
    reply: 'Volume up.',
    permission: 'Android audio volume access (none on a normal phone).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot change the volume yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'volume.down',
    title: 'Volume down',
    patternGroup:
        '"volume down", "turn the volume down", "turn it down", "quieter"',
    examples: <String>[
      'volume down',
      'turn the volume down',
      'turn it down',
      'quieter',
    ],
    patterns: <String>[
      r'^(?:(?:turn|switch)\s+)?(?:the\s+|my\s+)?(?:volume|sound)\s+down$',
      r'^(?:turn|switch)\s+(?:it|(?:the\s+)?(?:volume|sound|music))\s+down$',
      r'^(?:quieter|turn it down|lower (?:the )?(?:volume|sound)|decrease (?:the )?(?:volume|sound)|turn down (?:the )?(?:volume|sound|music))$',
    ],
    reply: 'Volume down.',
    permission: 'Android audio volume access (none on a normal phone).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot change the volume yet; they say so in one sentence.',
  ),

  // --- Wi-Fi ---
  JevCommand(
    id: 'wifi.on',
    title: 'Wi-Fi on',
    patternGroup: '"turn on Wi-Fi", "Wi-Fi on", "enable Wi-Fi"',
    examples: <String>['turn on wifi', 'wifi on', 'enable the wifi'],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:on\s+(?:the\s+|my\s+)?wifi|(?:the\s+|my\s+)?wifi\s+on|on\s+wifi)$',
      r'^wifi\s+on$',
      r'^(?:enable|start)\s+(?:the\s+|my\s+)?wifi$',
    ],
    reply: 'Wi-Fi on.',
    permission:
        'None on Android 9 and older; newer Android does not let apps switch Wi-Fi, so Nexus says it cannot and offers the Wi-Fi settings page. Linux uses NetworkManager (nmcli).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Android 10 and newer block apps from switching Wi-Fi directly; Nexus says so and offers to open Wi-Fi settings, only opening it if you say yes.',
  ),
  JevCommand(
    id: 'wifi.off',
    title: 'Wi-Fi off',
    patternGroup: '"turn off Wi-Fi", "Wi-Fi off", "disable Wi-Fi"',
    examples: <String>['turn off wifi', 'wifi off', 'disable the wifi'],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:off\s+(?:the\s+|my\s+)?wifi|(?:the\s+|my\s+)?wifi\s+off|off\s+wifi)$',
      r'^wifi\s+off$',
      r'^(?:disable|stop)\s+(?:the\s+|my\s+)?wifi$',
    ],
    reply: 'Wi-Fi off.',
    permission:
        'Newer Android does not let apps switch Wi-Fi, so Nexus says it cannot and offers the Wi-Fi settings page. Linux uses NetworkManager (nmcli).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Android 10 and newer block apps from switching Wi-Fi directly; Nexus says so and offers to open Wi-Fi settings, only opening it if you say yes.',
  ),

  // --- Bluetooth ---
  JevCommand(
    id: 'bluetooth.on',
    title: 'Bluetooth on',
    patternGroup:
        '"turn on Bluetooth", "Bluetooth on", "enable Bluetooth"',
    examples: <String>[
      'turn on bluetooth',
      'bluetooth on',
      'enable bluetooth',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:on\s+(?:the\s+|my\s+)?bluetooth|(?:the\s+|my\s+)?bluetooth\s+on|on\s+bluetooth)$',
      r'^bluetooth\s+on$',
      r'^(?:enable|start)\s+(?:the\s+|my\s+)?bluetooth$',
    ],
    reply: 'Bluetooth on.',
    permission:
        'Android 11 and older Bluetooth permission; Android 12 and newer block apps from switching Bluetooth, so Nexus says it cannot and offers Bluetooth settings. Linux uses bluetoothctl.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Android 12 and newer block apps from switching Bluetooth directly; Nexus says so and offers to open Bluetooth settings, only opening it if you say yes.',
  ),
  JevCommand(
    id: 'bluetooth.off',
    title: 'Bluetooth off',
    patternGroup:
        '"turn off Bluetooth", "Bluetooth off", "disable Bluetooth"',
    examples: <String>[
      'turn off bluetooth',
      'bluetooth off',
      'disable bluetooth',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:off\s+(?:the\s+|my\s+)?bluetooth|(?:the\s+|my\s+)?bluetooth\s+off|off\s+bluetooth)$',
      r'^bluetooth\s+off$',
      r'^(?:disable|stop)\s+(?:the\s+|my\s+)?bluetooth$',
    ],
    reply: 'Bluetooth off.',
    permission:
        'Newer Android does not let apps switch Bluetooth, so Nexus says it cannot and offers Bluetooth settings. Linux uses bluetoothctl.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Android 12 and newer block apps from switching Bluetooth directly; Nexus says so and offers to open Bluetooth settings, only opening it if you say yes.',
  ),

  // --- Airplane mode ---
  JevCommand(
    id: 'airplane.on',
    title: 'Airplane mode on',
    patternGroup:
        '"turn on airplane mode", "airplane mode on", "enable airplane mode"',
    examples: <String>[
      'turn on airplane mode',
      'airplane mode on',
      'enable airplane mode',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:on\s+(?:the\s+|my\s+)?(?:airplane|flight)\s+mode|(?:the\s+|my\s+)?(?:airplane|flight)\s+mode\s+on|on\s+(?:airplane|flight)\s+mode)$',
      r'^(?:airplane|flight)\s+mode\s+on$',
      r'^(?:enable|start)\s+(?:the\s+|my\s+)?(?:airplane|flight)\s+mode$',
    ],
    reply: 'Airplane mode on.',
    permission:
        'Android 4.2 and newer block ordinary apps from switching airplane mode; Nexus says it cannot and offers the airplane mode settings page.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Airplane mode is Android only; Nexus says it cannot change it and offers to open airplane mode settings, only opening it if you say yes.',
  ),
  JevCommand(
    id: 'airplane.off',
    title: 'Airplane mode off',
    patternGroup:
        '"turn off airplane mode", "airplane mode off", "disable airplane mode"',
    examples: <String>[
      'turn off airplane mode',
      'airplane mode off',
      'disable airplane mode',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put|power)\s+(?:off\s+(?:the\s+|my\s+)?(?:airplane|flight)\s+mode|(?:the\s+|my\s+)?(?:airplane|flight)\s+mode\s+off|off\s+(?:airplane|flight)\s+mode)$',
      r'^(?:airplane|flight)\s+mode\s+off$',
      r'^(?:disable|stop)\s+(?:the\s+|my\s+)?(?:airplane|flight)\s+mode$',
    ],
    reply: 'Airplane mode off.',
    permission:
        'Android 4.2 and newer block ordinary apps from switching airplane mode; Nexus says it cannot and offers the airplane mode settings page.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Airplane mode is Android only; Nexus says it cannot change it and offers to open airplane mode settings, only opening it if you say yes.',
  ),

  // --- Ringer / silent ---
  JevCommand(
    id: 'ringer.silent',
    title: 'Silent mode',
    patternGroup:
        '"silent", "put the phone on silent", "silence the phone", "turn the ringer off"',
    examples: <String>[
      'silent',
      'put the phone on silent',
      'silence the phone',
      'turn the ringer off',
    ],
    patterns: <String>[
      r'^(?:put\s+(?:the\s+|my\s+)?phone\s+(?:on|in)\s+)?silent(?:\s+mode)?$',
      r'^(?:turn|switch)\s+(?:the\s+|my\s+)?(?:ringer|sound)\s+off$',
      r'^(?:silence|mute)\s+(?:the\s+|my\s+)?phone$',
      r'^(?:set\s+(?:the\s+|my\s+)?phone\s+to\s+silent|phone\s+silent)$',
    ],
    reply: 'Phone is silent.',
    permission:
        'Android sound settings. Some phones block silent mode while Do Not Disturb is in charge; Nexus then says so and offers sound settings, opening them only after a yes.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Desktop PCs have no phone ringer for Nexus to switch; Android only.',
  ),
  JevCommand(
    id: 'ringer.normal',
    title: 'Ringer on',
    patternGroup:
        '"ringer on", "turn the ringer on", "unsilence the phone", "normal mode"',
    examples: <String>[
      'turn the ringer on',
      'ringer on',
      'unsilence the phone',
      'normal mode',
    ],
    patterns: <String>[
      r'^(?:turn|switch)\s+(?:the\s+|my\s+)?(?:ringer|sound)\s+on$',
      r'^(?:ringer\s+on|normal\s+mode|ring\s+mode)$',
      r'^(?:take\s+(?:the\s+|my\s+)?phone\s+off\s+silent|unsilence\s+(?:the\s+|my\s+)?phone)$',
    ],
    reply: 'Ringer is on.',
    permission:
        'Android sound settings. Some phones block the change through Do Not Disturb; Nexus then says so and offers sound settings, opening them only after a yes.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Desktop PCs have no phone ringer for Nexus to switch; Android only.',
  ),

  // --- Do Not Disturb ---
  JevCommand(
    id: 'dnd.on',
    title: 'Do Not Disturb on',
    patternGroup:
        '"do not disturb", "turn on do not disturb", "turn on DND"',
    examples: <String>[
      'do not disturb',
      'turn on do not disturb',
      'turn on dnd',
    ],
    patterns: <String>[
      r'^(?:turn|switch|put)\s+(?:on\s+(?:do not disturb|dnd)|(?:do not disturb|dnd)\s+on)$',
      r'^do not disturb(?:\s+on)?$',
      r'^dnd\s+on$',
      r'^(?:enable|start)\s+(?:do not disturb|dnd)$',
    ],
    reply: 'Do Not Disturb is on.',
    permission:
        'Android Do Not Disturb access (Settings › Notifications › Do Not Disturb access). Without it Nexus says so and offers the access page, opening it only after a yes.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Do Not Disturb access is Android only; without the grant Nexus says so and offers the access page, opening it only after a yes.',
  ),
  JevCommand(
    id: 'dnd.off',
    title: 'Do Not Disturb off',
    patternGroup:
        '"turn off do not disturb", "turn off DND", "do not disturb off"',
    examples: <String>[
      'turn off do not disturb',
      'turn off dnd',
      'do not disturb off',
    ],
    patterns: <String>[
      r'^(?:turn|switch)\s+(?:off\s+(?:do not disturb|dnd)|(?:do not disturb|dnd)\s+off)$',
      r'^(?:turn off|disable|stop)\s+(?:do not disturb|dnd)$',
      r'^do not disturb\s+off$',
      r'^dnd\s+off$',
    ],
    reply: 'Do Not Disturb is off.',
    permission:
        'Android Do Not Disturb access (Settings › Notifications › Do Not Disturb access). Without it Nexus says so and offers the access page, opening it only after a yes.',
    platforms: <JevPlatform>{JevPlatform.android},
    limits:
        'Do Not Disturb access is Android only; without the grant Nexus says so and offers the access page, opening it only after a yes.',
  ),

  // --- Brightness ---
  JevCommand(
    id: 'brightness.up',
    title: 'Brightness up',
    patternGroup:
        '"brightness up", "turn the brightness up", "brighter", "make the screen brighter"',
    examples: <String>[
      'brightness up',
      'turn the brightness up',
      'brighter',
    ],
    patterns: <String>[
      r'^(?:(?:turn|make)\s+)?(?:the\s+)?(?:screen\s+)?brightness\s+up$',
      r'^(?:increase|raise|turn up)\s+(?:the\s+)?(?:screen\s+)?brightness$',
      r'^(?:brighter|make\s+(?:the\s+)?screen\s+brighter)$',
    ],
    reply: 'Brightness up.',
    permission:
        'Android screen brightness; Linux uses xrandr (X11). Linux brightness changes reset when you log out or unplug the display.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot change the brightness yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'brightness.down',
    title: 'Brightness down',
    patternGroup:
        '"brightness down", "turn the brightness down", "dimmer", "make the screen darker"',
    examples: <String>[
      'brightness down',
      'turn the brightness down',
      'dimmer',
    ],
    patterns: <String>[
      r'^(?:(?:turn|make)\s+)?(?:the\s+)?(?:screen\s+)?brightness\s+down$',
      r'^(?:decrease|lower|turn down)\s+(?:the\s+)?(?:screen\s+)?brightness$',
      r'^(?:dimmer|darker|make\s+(?:the\s+)?screen\s+(?:dimmer|darker))$',
    ],
    reply: 'Brightness down.',
    permission:
        'Android screen brightness; Linux uses xrandr (X11).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot change the brightness yet; they say so in one sentence.',
  ),
  JevCommand(
    id: 'brightness.set',
    title: 'Set brightness',
    patternGroup: '"set brightness to <percent>", "brightness <percent>"',
    examples: <String>[
      'set brightness to 60',
      'brightness 40',
      'set brightness to 80%',
    ],
    patterns: <String>[
      r'^(?:set|change|turn)\s+(?:the\s+)?(?:screen\s+)?brightness\s+(?:to\s+)?(\d{1,3})\s*(?:%|percent)?$',
      r'^(?:screen\s+)?brightness\s+(\d{1,3})\s*(?:%|percent)?$',
    ],
    reply: 'Brightness set to {level}%.',
    permission:
        'Android screen brightness (no prompt for the app\'s own window; writing system settings needs "modify system settings"). Linux uses xrandr (X11).',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot change the brightness yet; they say so in one sentence.',
  ),

  // --- Open apps (found on the device, not a fixed list) ---
  JevCommand(
    id: 'app.open',
    title: 'Open an app',
    patternGroup:
        '"open <app>", "open my music", "launch <app>", "start <app>"',
    examples: <String>[
      'open musify',
      'open my music',
      'open spotify',
      'launch pulse',
    ],
    patterns: <String>[
      r'^(?:open|launch|start)\s+(?:the\s+|my\s+)?(.+)$',
    ],
    reply: 'Opened {app}.',
    permission:
        'None on Android (the launcher lists installed apps through a package query). Linux launches an installed app from PATH or the desktop entry.',
    platforms: <JevPlatform>{JevPlatform.android, JevPlatform.linux},
    limits:
        'Windows and Mac cannot open apps by name yet; they say so in one sentence.',
  ),

  // --- Small talk and stop/cancel ---
  JevCommand(
    id: 'smalltalk.hello',
    title: 'Hello',
    patternGroup: '"hi", "hello", "hey", "good morning", "good evening"',
    examples: <String>['hi', 'hello', 'hey nexus', 'good morning'],
    patterns: <String>[
      r'^(?:hi|hello|hey|hey nexus|hello nexus|hi nexus|good morning|good afternoon|good evening|bonjour|salut)$',
    ],
    reply: 'Hello. How can I help?',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'smalltalk.thanks',
    title: 'Thanks',
    patternGroup: '"thanks", "thank you", "thanks a lot", "merci"',
    examples: <String>['thanks', 'thank you', 'thanks a lot', 'merci'],
    patterns: <String>[
      r'^(?:thanks|thank you|thanks a lot|thank you nexus|merci|merci beaucoup)$',
    ],
    reply: "You're welcome.",
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'smalltalk.how_are_you',
    title: 'How are you',
    patternGroup: '"how are you", "how are you doing", "how\'s it going"',
    examples: <String>['how are you', 'how are you doing', "how's it going"],
    patterns: <String>[
      r'^(?:how are you(?: doing)?|how is it going|hows it going|comment ca va|ca va)$',
    ],
    reply: "I'm fine, thanks. How can I help?",
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'smalltalk.bye',
    title: 'Goodbye',
    patternGroup: '"bye", "goodbye", "see you later", "au revoir"',
    examples: <String>['bye', 'goodbye', 'see you later'],
    patterns: <String>[
      r'^(?:bye|goodbye|good bye|see you|see you later|au revoir|a plus)$',
    ],
    reply: 'Goodbye.',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'smalltalk.stop',
    title: 'Stop',
    patternGroup: '"stop", "stop it", "be quiet", "stop talking"',
    examples: <String>['stop', 'stop it', 'be quiet', 'stop talking'],
    patterns: <String>[
      r'^(?:stop|stop it|be quiet|quiet|shut up|stop talking|enough|tais toi|arrete)$',
    ],
    reply: 'Stopped.',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
  JevCommand(
    id: 'smalltalk.cancel',
    title: 'Cancel / never mind',
    patternGroup: '"cancel", "never mind", "cancel that", "forget it"',
    examples: <String>['cancel', 'never mind', 'cancel that', 'forget it'],
    patterns: <String>[
      r'^(?:cancel|never mind|nevermind|cancel that|forget it|forget that|annule|peu importe|tant pis|nothing)$',
    ],
    reply: 'Okay, cancelled.',
    permission: 'None.',
    platforms: kJevAllPlatforms,
  ),
];

/// Look up one command by intent label.
JevCommand? jevCommandById(String id) {
  for (final JevCommand command in kJevCommands) {
    if (command.id == id) return command;
  }
  return null;
}

/// The label Laya is told to choose when the sentence is not a command.
const String kJevConversationLabel = 'conversation';

/// Label shown in logs when the decider found no command.
const String kJevNoneLabel = 'none';
