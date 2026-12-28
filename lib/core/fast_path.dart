// The handful of sentences that must never wait for a model.
//
// A phone assistant that thinks for four seconds before turning on a torch is
// not an assistant. The vocabulary in [SystemActionCall] is closed and the
// interpreter already knows most of it, so a strict command can be recognised
// here — before a single token is generated — and executed directly.
//
// The rule for adding a phrase is the same one the interpreter uses: it has to
// name an action and every argument it needs. "It's dark in here" is a
// reasonable request for a flashlight, but it is not a *command*, and guessing
// at it here would make the fast path a place where a conversation can turn
// into an action. That is the model's job. This file is only for the Siri-shaped
// sentences a user says when they expect an instant result.
//
// "Call …" is the one phrase the interpreter already understands but the chat
// shell did not act on. It becomes [call_number] here so the phone dials through
// its own dialer rather than asking a 0.5B model to write JSON about it.
library;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;

import 'agent_contract.dart' show AgentActions, knownOpenTargets;
import 'command_interpreter.dart'
    show CommandInterpreter, InterpretOutcome, InterpretResult;
import 'multilingual_commands.dart' show canonicalMultilingualCommand;
import 'phone_gestures.dart';
import 'system_actions.dart';
import 'text_safety.dart' show hasHiddenChars;

/// Longest phrase the fast path inspects, matching the spoken command cap.
const int _kMaxFastPathChars = 512;

bool _unsafeFastPathText(String text) =>
    text.length > _kMaxFastPathChars || hasHiddenChars(text);

/// The interpreter the battery bridge reads with. Const and stateless, like the
/// one in system_actions.dart.
const CommandInterpreter _phrases = CommandInterpreter();

/// The call phrase, anchored to the whole sentence. Deliberately narrower than
/// the interpreter's: "ring the changes" is a conversation, and "call it a day"
/// is an idiom. A target is required, and "call me maybe" is a song title, not a
/// request to dial the user.
final RegExp _call = RegExp(
  r'^(?:call|dial)\s+(?:up\s+)?(.+?)[.!?]*$',
  caseSensitive: false,
);

/// Words that make a "call …" sentence something other than a dial request.
const Set<String> _callNotActions = <String>{
  'me',
  'maybe',
  'it',
  'this',
  'that',
  'a',
  'the',
  'back',
  'off',
  'out',
};

/// What Nexus says when it is asked about the weather.
///
/// Pinned word for word, because it is a promise rather than an apology: this
/// app is local-first, nothing here reaches a weather service, and a model
/// asked for tomorrow's forecast will invent a plausible one. A sentence that
/// names the limit is the only honest answer, and it is a fast path because the
/// user should not wait four seconds to be told so.
const String kNoWeatherText =
    'I need internet access to check the weather. I am a local AI.';

/// A weather question, anchored to the words that make one.
///
/// Narrow on purpose: "it's raining" is a remark and stays a conversation. A
/// question about the weather names the weather, a forecast, or the temperature
/// — and gets the one true sentence instead of a guess.
final RegExp _weather = RegExp(
  r'\b(weather|forecast|temperature outside|how (?:hot|cold) is it|'
  r'is it (?:going to )?(?:rain|snow)|will it (?:rain|snow)|'
  r'meteo|météo)\b',
  caseSensitive: false,
);

/// A question whose answer is a fixed sentence rather than the model's, or
/// null when the model is the right place to ask.
///
/// Only the weather lives here: the clock, the date and arithmetic are answered
/// by their own functions ([isClockQuestion], [nexusMathAnswer]) and the battery
/// is a device action, so none of them needs a canned sentence — they need a
/// fast path *to* the thing that really knows.
String? fastPathReply(String text) {
  if (_unsafeFastPathText(text)) return null;
  final String said = text.trim();
  if (said.isEmpty) return null;
  if (_weather.hasMatch(said)) return kNoWeatherText;
  final InterpretResult greeting = _phrases.interpret(said);
  if (greeting.outcome == InterpretOutcome.matched &&
      greeting.command?.action == AgentActions.greet) {
    return fastPathSmallTalkReply(said);
  }
  return null;
}

/// The short, fixed reply for everyday small talk (greetings, thanks, "how are
/// you"). It needs no model and no network, so "hi" never waits on the big
/// model or on a paired device.
@visibleForTesting
String fastPathSmallTalkReply(String said) {
  final String lower = CommandInterpreter.normalizePhrase(said);
  if (RegExp(r'\b(thanks?|merci)\b').hasMatch(lower)) {
    return "You're welcome!";
  }
  if (lower.contains('how are you') ||
      lower.contains('how is it going') ||
      lower.contains('how do you do')) {
    return "I'm doing well, thanks! How can I help?";
  }
  if (lower == 'good night' || lower == 'bonsoir') return 'Good night!';
  return 'Hello! How can I help?';
}

/// "Turn it off" after a command that had an on/off target: the pronoun means
/// the last command's target (the flashlight, Wi-Fi, Bluetooth, or music).
///
/// Returns null when there is no previous target or the sentence is not a
/// follow-up, so the caller leaves it to the normal interpreter/model.
SystemActionCall? followUpAction(String text, SystemActionCall? last) {
  if (last == null || _unsafeFastPathText(text)) return null;
  final String said = CommandInterpreter.normalizePhrase(text);
  final RegExpMatch? match =
      RegExp(
        r'^(?:turn|switch|shut|power|put)\s+(?:it|that|this)'
        r'(?:\s+back)?\s+(on|off)$',
      ).firstMatch(said) ??
      RegExp(r'^(?:turn|switch|shut|power)\s+(on|off)\s+(?:it|that|this)$')
          .firstMatch(said);
  if (match == null) return null;
  final String want = match.group(1)!;
  switch (last.action) {
    case 'set_flashlight':
    case 'set_wifi':
    case 'set_bluetooth':
      return SystemActionCall(last.action, <String, Object?>{'state': want});
  }
  if (last.action == 'play_music' && want == 'off') {
    return const SystemActionCall('pause_music');
  }
  if (last.action == 'pause_music' && want == 'on') {
    return const SystemActionCall('play_music');
  }
  return null;
}

/// A strict command in [text], or null when it is a conversation.
///
/// Timer and flashlight go through [actionFromPhrase], which is the same
/// interpreter the composer already consults; call is parsed here because the
/// model's vocabulary now has a dial action and the phrase should reach it
/// without the model. The result is a [SystemActionCall], so the caller runs it
/// through exactly the same executor and bubble as any other action.
SystemActionCall? fastPathAction(String text) {
  if (_unsafeFastPathText(text)) return null;
  final String said = text.trim();
  if (said.isEmpty) return null;
  final RegExpMatch? call = _call.firstMatch(said);
  if (call != null) {
    final String target = call
        .group(1)!
        .trim()
        .replaceFirst(RegExp(r'^(?:the|my)\s+', caseSensitive: false), '')
        .trim();
    final String key = target.toLowerCase();
    final String first = key.split(RegExp(r'\s+')).first;
    if (target.isEmpty ||
        _callNotActions.contains(key) ||
        _callNotActions.contains(first)) {
      return null;
    }
    // Hand the cleaned target back to the interpreter rather than building
    // the call here: it already knows a trailing "on my phone" is a device
    // marker and "on facetime" is a video call the model owns.
    final SystemActionCall? parsed = actionFromPhrase('call $target');
    if (parsed == null || parsed.action != 'call_number') return parsed;
    // The interpreter normalises the whole phrase to lower case, which is
    // right for matching and wrong for the words the user typed: the phone's
    // confirmation said `tvcraft01` for "TVcraft01". When the target came back
    // unchanged, restore the spelling that was spoken — contacts and numbers
    // that were read from it (a device marker removed, video routed away)
    // never enter this branch.
    final Object? resolved = parsed.args['number'];
    final String spokenTarget = target
        .replaceFirst(
          RegExp(
            r'\s+on\s+(?:my|the)\s+(?:phone|mobile)$',
            caseSensitive: false,
          ),
          '',
        )
        .trim();
    if (resolved is String &&
        spokenTarget.isNotEmpty &&
        resolved.toLowerCase() == spokenTarget.toLowerCase()) {
      return SystemActionCall('call_number', <String, Object?>{
        'number': spokenTarget,
      });
    }
    return parsed;
  }
  // Phone screen gestures run on the phone's accessibility service before the
  // interpreter or the model sees them. A typed "swipe left" or "go back" must
  // never become chat prose or a media key. On the desktop this stays null so
  // the shell keeps its old behaviour there.
  if (defaultTargetPlatform == TargetPlatform.android) {
    final SystemActionCall? gesture = phoneGestureCommand(said);
    if (gesture != null) return _here(gesture);
  }
  // "Battery" and "how much battery is left" are the phone's to answer, and
  // waiting on a model to translate a closed phrase is the four-second torch
  // problem again. The interpreter already recognises the whole family; this is
  // only the bridge from its action to the shell's vocab entry.
  if (canonicalMultilingualCommand(said).toLowerCase().contains('battery')) {
    final InterpretResult battery = _phrases.interpret(said);
    if (battery.outcome == InterpretOutcome.matched &&
        battery.command?.action == AgentActions.batteryGet) {
      return const SystemActionCall('get_battery_level');
    }
  }
  final SystemActionCall? media = openMusicRoute(said);
  if (media != null) return media;
  return _here(actionFromPhrase(said)) ?? openAppCommand(said);
}

/// The words after an "open …" / "launch …" / "start …" command, or null.
///
/// A one-letter typo of "open" (including a swapped pair, "opne") is accepted
/// so a spoken command still reaches the right route.
String? openPhraseTarget(String text) {
  if (_unsafeFastPathText(text)) return null;
  final String said = text.trim().replaceAll(RegExp(r'[.!?]+$'), '').trim();
  if (said.isEmpty) return null;
  final RegExpMatch? match = RegExp(r'^(\S+)(?:\s+(.+))?$').firstMatch(said);
  if (match == null) return null;
  final String verb = match.group(1)!.toLowerCase();
  if (!_isOpenVerb(verb)) return null;
  final String rest = (match.group(2) ?? '').trim();
  return rest.isEmpty ? null : rest;
}

bool _isOpenVerb(String word) {
  if (word == 'open' || word == 'launch' || word == 'start') return true;
  return word.length == 4 && _oneEditFrom(word, 'open');
}

/// True when [a] and [b] differ by at most one inserted, deleted, replaced or
/// swapped character ("opne" is one swap from "open").
bool _oneEditFrom(String a, String b) {
  if (a == b) return true;
  if ((a.length - b.length).abs() > 1) return false;
  if (a.length == b.length) {
    final List<int> diff = <int>[
      for (int i = 0; i < a.length; i++)
        if (a[i] != b[i]) i,
    ];
    if (diff.length == 1) return true;
    return diff.length == 2 &&
        diff[1] == diff[0] + 1 &&
        a[diff[0]] == b[diff[1]] &&
        a[diff[1]] == b[diff[0]];
  }
  final String shorter = a.length < b.length ? a : b;
  final String longer = a.length < b.length ? b : a;
  int i = 0;
  int j = 0;
  bool skipped = false;
  while (i < shorter.length && j < longer.length) {
    if (shorter[i] == longer[j]) {
      i++;
      j++;
      continue;
    }
    if (skipped) return false;
    skipped = true;
    j++;
  }
  return true;
}

/// The music-file routes hidden inside "open …": the Music folder/picker and
/// a named local audio file. Bare "open music" returns null so it still opens
/// Musify. This runs before the interpreter so "open my music" cannot become
/// an app-open for the word "music".
SystemActionCall? openMusicRoute(String text) {
  if (defaultTargetPlatform != TargetPlatform.android) return null;
  // "start the song over" begins with an open verb, but it is a playback
  // command, not a request to open an audio file named "over".
  if (isRestartSongPhrase(text)) return null;
  final String? found = openPhraseTarget(text);
  if (found == null) return null;
  final String target = found
      .replaceFirst(
        RegExp(
          r'\s+on\s+(?:my|the|this)\s+(?:phone|mobile)$',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  return _openMusicCommand(target);
}

/// "open Pinterest" on the phone: any installed app by name, not only the
/// handful in the interpreter's closed list.
///
/// The phone's native openApp fuzzy-matches the installed labels and says
/// which app it resolved ("Opened Pinterest."), so an app the list never heard
/// of still opens. On the desktop this returns null: opening apps there is the
/// model's job, as before.
SystemActionCall? openAppCommand(String text) {
  if (defaultTargetPlatform != TargetPlatform.android) return null;
  final String? found = openPhraseTarget(text);
  if (found == null) return null;
  String target = found
      .replaceFirst(
        RegExp(
          r'\s+on\s+(?:my|the|this)\s+(?:phone|mobile)$',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  final SystemActionCall? media = _openMusicCommand(target);
  if (media != null) return media;
  // "open my music app" / "launch the Musify application": the words around
  // the name are not part of it. Strip them repeatedly so "my the ..." works.
  var previous = '';
  while (target != previous) {
    previous = target;
    target = target
        .replaceFirst(RegExp(r'^(?:the|my)\s+', caseSensitive: false), '')
        .replaceFirst(
          RegExp(r'\s+(?:app|application)$', caseSensitive: false),
          '',
        )
        .trim();
  }
  if (target.isEmpty) return null;
  if (target.contains('.') || target.toLowerCase().startsWith('http')) {
    return null;
  }
  return SystemActionCall('open_app', <String, Object?>{'app_name': target});
}

/// The files routes hidden inside "open …": the Music folder/picker and a
/// named local audio file. Bare "open music" is left null so it still opens
/// Musify.
SystemActionCall? _openMusicCommand(String target) {
  final String raw = target.trim();
  final String lower = raw.toLowerCase();
  final bool appSuffix = RegExp(
    r'\s+(?:app|application)$',
    caseSensitive: false,
  ).hasMatch(lower);
  final String noArticle = raw
      .replaceFirst(RegExp(r'^(?:the|my)\s+', caseSensitive: false), '')
      .trim();
  final String plain = noArticle.toLowerCase();
  if (appSuffix) return null;
  final bool folderWord = RegExp(
    r'\b(?:file|files|folder|folders|directory|directories)\b',
  ).hasMatch(plain);
  final bool musicWord = RegExp(r'\bmusic\b').hasMatch(plain);
  if ((musicWord && folderWord) ||
      lower == 'my music' ||
      lower == 'the music') {
    return const SystemActionCall('open_music_folder');
  }
  if (RegExp(
    r'\.(?:mp3|m4a|aac|wav|ogg|oga|opus|flac|wma|amr|mid|midi)$',
    caseSensitive: false,
  ).hasMatch(plain)) {
    return SystemActionCall('open_audio_file', <String, Object?>{
      'query': noArticle,
    });
  }
  final RegExpMatch? named = RegExp(
    r'^(?:song|track|audio|file)\s+(.+)$',
    caseSensitive: false,
  ).firstMatch(noArticle);
  if (named != null) {
    final String query = named.group(1)!.trim();
    if (query.isNotEmpty) {
      return SystemActionCall('open_audio_file', <String, Object?>{
        'query': query,
      });
    }
  }
  // A multi-word name that is not a known app is more likely a song or a file
  // name than an app nobody installed ("open hotline bling").
  if (noArticle.contains(' ') &&
      !knownOpenTargets.contains(plain) &&
      !folderWord) {
    return SystemActionCall('open_audio_file', <String, Object?>{
      'query': noArticle,
    });
  }
  return null;
}

/// The actions whose only implementation is the phone's own intents.
///
/// The shell runs on this PC too ([lib/main.dart] starts it everywhere), and
/// there the same sentences are not commands this file can run: the desktop
/// backend answers an `open_app` or a `screenshot` with a gap sentence, so
/// claiming them here would turn "open Spotify" from something the model could
/// answer into a refusal that names the wrong platform. On Android they are the
/// point — a closed list of intents the phone already had.
const Set<String> _phoneOnly = <String>{
  'open_app',
  'open_music_folder',
  'open_audio_file',
  'send_sms',
  'send_email',
  'navigate_to',
  'screenshot',
  'set_alarm',
  'cancel_alarms',
  'cancel_timers',
  'show_alarms',
  'next_song',
  'previous_song',
  'restart_song',
  'swipe_up',
  'swipe_down',
  'swipe_left',
  'swipe_right',
  'scroll_top',
  'scroll_bottom',
  'go_back',
  'go_home',
};

/// [call] when this device can actually run it, or null when it is the phone's.
SystemActionCall? _here(SystemActionCall? call) {
  if (call == null) return null;
  if (_phoneOnly.contains(call.action) &&
      defaultTargetPlatform != TargetPlatform.android) {
    return null;
  }
  return call;
}
