// Sound-alike command matching over the whole phrase.
//
// Speech recognition can split or misspell a command in ways no single-word
// typo fix catches ("open music if i" for "open Musify", "open music fille"
// for "open music file"). This matcher compares the whole cleaned phrase with
// the command grammar and with the real installed app names, using consonant
// sound groups so vowels and small spelling differences score together. The
// verb around the key word votes (open/play/set), and an unclear winner or a
// close top two becomes a spoken question instead of a guess that runs.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;

import 'app_dictionary.dart';
import 'system_actions.dart';
import 'text_safety.dart' show hasHiddenChars;

/// What the matcher found for one heard phrase.
@immutable
class VoiceCandidate {
  const VoiceCandidate({
    required this.label,
    required this.canonical,
    required this.verb,
    required this.phrases,
    required this.targets,
    this.call,
    this.pcText,
    this.score = 0,
  });

  /// The short name spoken in a question: "Musify", "your music folder".
  final String label;

  /// The full phrase spoken while confirming a guess: "open Musify".
  final String canonical;

  /// The first word, used to check the words around the key word.
  final String verb;

  /// Phrases this candidate may sound like.
  final List<String> phrases;

  /// The target part of those phrases (app name, "music folder").
  final List<String> targets;

  /// The phone action to run, when this candidate runs here.
  final SystemActionCall? call;

  /// The desktop command for a PC app candidate, when it runs there.
  final String? pcText;

  /// Match score, 0..1 (filled by the matcher).
  final double score;

  VoiceCandidate withScore(double value) => VoiceCandidate(
    label: label,
    canonical: canonical,
    verb: verb,
    phrases: phrases,
    targets: targets,
    call: call,
    pcText: pcText,
    score: value,
  );

  @override
  String toString() => 'VoiceCandidate($label, $score)';
}

/// The whole result for one heard phrase.
@immutable
class VoiceMatchResult {
  const VoiceMatchResult({
    this.top = const <VoiceCandidate>[],
    this.ambiguous = false,
    this.guess = false,
  });

  /// Best candidate first (at most two are kept).
  final List<VoiceCandidate> top;

  /// Top two are close, or nothing reached the confidence threshold.
  final bool ambiguous;

  /// One confident candidate, but the transcript was not the clear phrase.
  final bool guess;

  VoiceCandidate? get best => top.isEmpty ? null : top.first;
  bool get hasMatch => top.isNotEmpty;
}

/// A token that uses digit/letter lookalikes to spell a command word
/// ("l1ght", "0pen", "v0lume", "7imer"). Time forms like "7am" and file
/// names with extensions like "yesterday.mp3" are not lookalike commands.
bool hasLookalikeCommandToken(String text) {
  const Set<String> commandWords = <String>{
    'open',
    'play',
    'pause',
    'next',
    'previous',
    'restart',
    'set',
    'turn',
    'torch',
    'flash',
    'flashlight',
    'take',
    'screenshot',
    'volume',
    'brightness',
    'music',
    'song',
    'track',
    'time',
    'date',
    'timer',
    'alarm',
    'battery',
    'scroll',
    'click',
    'find',
    'type',
    'stop',
    'cancel',
    'start',
    'show',
    'send',
    'call',
    'text',
    'dial',
    'remind',
    'light',
    'on',
    'off',
    'up',
    'down',
    'wifi',
    'bluetooth',
    'lock',
    'home',
    'back',
  };
  for (final String rawToken in text.split(RegExp(r'\s+'))) {
    final String token = rawToken.replaceAll(
      RegExp(r'^[^A-Za-z0-9]+|[^A-Za-z0-9]+$'),
      '',
    );
    if (token.isEmpty || token.contains('.')) continue;
    if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(token)) continue;
    if (!RegExp(r'[A-Za-z]').hasMatch(token) ||
        !RegExp(r'[0-9]').hasMatch(token)) {
      continue;
    }
    final String folded = token
        .toLowerCase()
        .replaceAll('0', 'o')
        .replaceAll('3', 'e')
        .replaceAll('4', 'a')
        .replaceAll('5', 's')
        .replaceAll('6', 'g')
        .replaceAll('7', 't')
        .replaceAll('8', 'b')
        .replaceAll('9', 'g');
    if (commandWords.contains(folded.replaceAll('1', 'i')) ||
        commandWords.contains(folded.replaceAll('1', 'l'))) {
      return true;
    }
  }
  return false;
}

/// Whole-phrase sound-alike matching for spoken commands.
class VoiceMatcher {
  VoiceMatcher._();

  static const double confidenceThreshold = 0.78;
  static const double gapThreshold = 0.08;
  static const double weakThreshold = 0.30;

  static const List<String> _numberWords = <String>[
    'zero',
    'one',
    'two',
    'three',
    'four',
    'five',
    'six',
    'seven',
    'eight',
    'nine',
    'ten',
    'eleven',
    'twelve',
  ];

  /// Matches [heard] against the command grammar and [apps] (the cached
  /// installed list when omitted).
  static VoiceMatchResult match(
    String heard, {
    List<InstalledApp>? apps,
    bool allowWeak = true,
  }) {
    if (heard.length > 512 || hasHiddenChars(heard)) {
      return const VoiceMatchResult();
    }
    // The sound-alike layer is for English command phrases. A Latin letter
    // from another lookalike range (for example dotless ı) must not be
    // normalized into an English command word.
    for (final int r in heard.runes) {
      if ((r >= 0x00c0 && r <= 0x024f) ||
          (r >= 0x0370 && r <= 0x03ff) ||
          (r >= 0x0400 && r <= 0x052f) ||
          (r >= 0xff00 && r <= 0xffef)) {
        return const VoiceMatchResult();
      }
    }
    if (hasLookalikeCommandToken(heard)) {
      return const VoiceMatchResult();
    }
    final String clean = stripFillers(heard);
    if (clean.isEmpty) return const VoiceMatchResult();

    final List<String> heardTokens = clean.split(' ');
    final String heardVerb = heardTokens.first;
    final String remainder = heardTokens.skip(1).join(' ');
    final String heardKey = soundKey(clean);
    final String remainderKey = soundKey(remainder);
    final String verbKey = soundKey(heardVerb);

    final List<VoiceCandidate> pool = candidates(
      apps: apps ?? AppDictionary.apps,
    );
    final List<VoiceCandidate> scored = <VoiceCandidate>[];
    for (final VoiceCandidate candidate in pool) {
      final String candidateVerbKey = soundKey(candidate.verb);
      final double verbSim = _sim(verbKey, candidateVerbKey);
      // The words around the key word must vote: a phrase whose first word is
      // not this action's verb is not this action.
      if (verbSim < 0.6) continue;

      double whole = 0;
      bool exact = false;
      for (final String phrase in candidate.phrases) {
        final String pClean = stripFillers(phrase);
        whole = math.max(whole, _sim(heardKey, soundKey(pClean)));
        if (clean == pClean ||
            clean.replaceAll(' ', '') == pClean.replaceAll(' ', '')) {
          exact = true;
        }
      }
      double object = 0;
      for (final String target in candidate.targets) {
        object = math.max(
          object,
          _sim(remainderKey, soundKey(stripFillers(target))),
        );
      }
      double score = 0.50 * whole + 0.25 * verbSim + 0.25 * object;
      if (exact) score = 1.0;
      scored.add(candidate.withScore(score));
    }

    scored.sort(
      (VoiceCandidate a, VoiceCandidate b) => b.score.compareTo(a.score),
    );
    // Drop duplicate names from the same action and keep the best two.
    final List<VoiceCandidate> top = <VoiceCandidate>[];
    final Set<String> seen = <String>{};
    for (final VoiceCandidate c in scored) {
      final String key =
          '${c.label.toLowerCase()}|${c.call?.action ?? c.pcText}';
      if (!seen.add(key)) continue;
      top.add(c);
      if (top.length == 2) break;
    }
    if (top.isEmpty) return const VoiceMatchResult();

    final bool clear = _isClear(clean, top.first);
    final bool exactPhrase = _isExact(clean, top.first);
    final double gap = top.length > 1 ? top[0].score - top[1].score : 1.0;
    if (top[0].score >= confidenceThreshold) {
      // A close second candidate that is also a clear reading is a real
      // ambiguity. A second candidate that is only phonetically nearby (for
      // example "turn on" vs "turn off" after "the" is stripped) is not.
      final bool rivalClear =
          top.length > 1 && _isClear(clean, top[1]);
      if (!exactPhrase && gap < gapThreshold && (!clear || rivalClear)) {
        return VoiceMatchResult(top: top, ambiguous: true);
      }
      return VoiceMatchResult(top: top, guess: !clear);
    }
    // Nothing reached the threshold: if a command verb pulled candidates in,
    // ask rather than run the best of a weak field. Ordinary chat ("what is
    // the weather") must not become a question just because its first word
    // resembles an action verb.
    if (!allowWeak || top[0].score < weakThreshold) {
      return const VoiceMatchResult();
    }
    const Set<String> commandVerbs = <String>{
      'open',
      'play',
      'set',
      'pause',
      'next',
      'previous',
      'restart',
      'turn',
      'take',
    };
    final Set<String> commandVerbKeys = commandVerbs.map(soundKey).toSet();
    if (!commandVerbKeys.contains(verbKey)) {
      return const VoiceMatchResult();
    }
    return VoiceMatchResult(top: top, ambiguous: true);
  }

  /// Picks the option a spoken answer names, or null when it names none.
  static VoiceCandidate? matchAnswer(
    String answer,
    List<VoiceCandidate> options,
  ) {
    final String clean = stripFillers(answer);
    if (clean.isEmpty || options.isEmpty) return null;
    if (options.length > 1) {
      final List<String> tokens = clean.split(' ');
      final String first = tokens.first;
      if (first == 'first' || first == 'one' || first == '1') {
        return options.first;
      }
      if (first == 'second' || first == 'two' || first == '2') {
        return options[1];
      }
    }
    final String answerKey = soundKey(clean);
    VoiceCandidate? best;
    double bestScore = 0;
    for (final VoiceCandidate option in options) {
      double score = 0;
      for (final String phrase in <String>[
        option.label,
        option.canonical,
        ...option.targets,
      ]) {
        final String pClean = stripFillers(phrase);
        // An exact spelling outranks a sound-alike tie: "Musicify" must pick
        // Musicify even when Musify has the same sound key.
        if (clean == pClean ||
            clean.replaceAll(' ', '') == pClean.replaceAll(' ', '')) {
          score = 1.1;
          break;
        }
        score = math.max(score, _sim(answerKey, soundKey(pClean)));
      }
      if (score > bestScore) {
        bestScore = score;
        best = option;
      }
    }
    return bestScore >= 0.6 ? best : null;
  }

  /// The candidate pool: real installed apps first, then the command grammar.
  static List<VoiceCandidate> candidates({required List<InstalledApp> apps}) {
    final List<VoiceCandidate> out = <VoiceCandidate>[];
    final Set<String> appNames = <String>{};
    for (final InstalledApp app in apps) {
      final String name = app.name.trim();
      if (name.isEmpty) continue;
      final String key = name.toLowerCase();
      if (!appNames.add(key)) continue;
      final bool pc = app.source == 'pc';
      out.add(
        VoiceCandidate(
          label: name,
          canonical: 'open $name',
          verb: 'open',
          phrases: <String>['open $name'],
          targets: <String>[name],
          call: pc
              ? null
              : SystemActionCall('open_app', <String, Object?>{
                  'app_name': name,
                }),
          pcText: pc ? 'open $name' : null,
        ),
      );
    }

    // The files route and the action grammar ("the real names of actions").
    out.addAll(<VoiceCandidate>[
      const VoiceCandidate(
        label: 'your music folder',
        canonical: 'open music folder',
        verb: 'open',
        phrases: <String>[
          'open music folder',
          'open music file',
          'open music files',
          'open my music',
        ],
        targets: <String>[
          'music folder',
          'music file',
          'music files',
          'my music',
        ],
        call: SystemActionCall('open_music_folder'),
      ),
      const VoiceCandidate(
        label: 'music',
        canonical: 'play music',
        verb: 'play',
        phrases: <String>[
          'play music',
          'play musick',
          'play some music',
          'start music',
        ],
        targets: <String>['music'],
        call: SystemActionCall('play_music'),
      ),
      const VoiceCandidate(
        label: 'pause music',
        canonical: 'pause music',
        verb: 'pause',
        phrases: <String>['pause music', 'pause musick', 'stop music'],
        targets: <String>['music'],
        call: SystemActionCall('pause_music'),
      ),
      const VoiceCandidate(
        label: 'next song',
        canonical: 'next song',
        verb: 'next',
        phrases: <String>[
          'next song',
          'next track',
          'skip this song',
          'skip track',
          'nex song',
          'next trak',
        ],
        targets: <String>['song', 'track'],
        call: SystemActionCall('next_song'),
      ),
      const VoiceCandidate(
        label: 'previous song',
        canonical: 'previous song',
        verb: 'previous',
        phrases: <String>[
          'previous song',
          'previous track',
          'prev song',
          'prev track',
          'previous trak',
        ],
        targets: <String>['song', 'track'],
        call: SystemActionCall('previous_song'),
      ),
      const VoiceCandidate(
        label: 'restart song',
        canonical: 'restart song',
        verb: 'restart',
        phrases: <String>[
          'restart song',
          'restart this song',
          'restart this track',
          'restart songg',
        ],
        targets: <String>['song', 'track'],
        call: SystemActionCall('restart_song'),
      ),
      const VoiceCandidate(
        label: 'volume up',
        canonical: 'volume up',
        verb: 'volume',
        phrases: <String>[
          'volume up',
          'volume upp',
          'vol up',
          'turn volume up',
          'turn the volume up',
          'louder',
        ],
        targets: <String>['up', 'volume up'],
        call: SystemActionCall('set_volume', <String, Object?>{
          'mode': 'up',
        }),
      ),
      const VoiceCandidate(
        label: 'volume down',
        canonical: 'volume down',
        verb: 'volume',
        phrases: <String>[
          'volume down',
          'volume downn',
          'vol down',
          'turn volume down',
          'turn the volume down',
          'quieter',
        ],
        targets: <String>['down', 'volume down'],
        call: SystemActionCall('set_volume', <String, Object?>{
          'mode': 'down',
        }),
      ),
      const VoiceCandidate(
        label: 'battery level',
        canonical: 'battery level',
        verb: 'battery',
        phrases: <String>[
          'battery level',
          'battery',
          'battery status',
          'battery percentage',
          'check battery',
          'my battery',
          'battery levl',
        ],
        targets: <String>['battery level', 'battery'],
        call: SystemActionCall('get_battery_level'),
      ),
      const VoiceCandidate(
        label: 'torch',
        canonical: 'flashlight',
        verb: 'flash',
        phrases: <String>['flash light', 'flashlight'],
        targets: <String>['light'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'toggle',
        }),
      ),
      const VoiceCandidate(
        label: 'torch',
        canonical: 'torch',
        verb: 'torch',
        phrases: <String>['torch'],
        targets: <String>['torch'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'toggle',
        }),
      ),
      const VoiceCandidate(
        label: 'torch',
        canonical: 'turn on the torch',
        verb: 'turn',
        phrases: <String>[
          'turn on the torch',
          'turn on the flashlight',
          'turn on the light',
          'turn the light on',
          'turn the torch on',
          'turn the flashlight on',
          'flashlight on',
          'light on',
        ],
        targets: <String>[
          'on the torch',
          'on the flashlight',
          'on the light',
          'light on',
        ],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'on',
        }),
      ),
      const VoiceCandidate(
        label: 'torch off',
        canonical: 'turn off the torch',
        verb: 'turn',
        phrases: <String>[
          'turn off the torch',
          'turn off the flashlight',
          'turn off the light',
          'turn the light off',
          'turn the torch off',
          'turn the flashlight off',
          'flashlight off',
          'light off',
        ],
        targets: <String>[
          'off the torch',
          'off the flashlight',
          'off the light',
          'light off',
        ],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'off',
        }),
      ),
      const VoiceCandidate(
        label: 'torch on',
        canonical: 'torch on',
        verb: 'torch',
        phrases: <String>['torch on', 'torche on', 'torch onn'],
        targets: <String>['on'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'on',
        }),
      ),
      const VoiceCandidate(
        label: 'torch off',
        canonical: 'torch off',
        verb: 'torch',
        phrases: <String>['torch off', 'torche off', 'torch offe'],
        targets: <String>['off'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'off',
        }),
      ),
      const VoiceCandidate(
        label: 'switch the torch on',
        canonical: 'switch the torch on',
        verb: 'flashlight',
        phrases: <String>[
          'flashlight on',
          'flashlight onn',
          'flashlight switched on',
        ],
        targets: <String>['flashlight on'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'on',
        }),
      ),
      const VoiceCandidate(
        label: 'switch the torch off',
        canonical: 'switch the torch off',
        verb: 'flashlight',
        phrases: <String>['flashlight off', 'flashlight offe'],
        targets: <String>['flashlight off'],
        call: SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'off',
        }),
      ),
      const VoiceCandidate(
        label: 'the time',
        canonical: 'what time is it',
        verb: 'what',
        phrases: <String>[
          'what time is it',
          'what is the time',
          'whats the time',
        ],
        targets: <String>['time'],
        call: SystemActionCall('get_time'),
      ),
      const VoiceCandidate(
        label: 'the date',
        canonical: 'what is the date',
        verb: 'what',
        phrases: <String>[
          'what is the date',
          'whats the date',
          'what day is it',
          'what is today',
        ],
        targets: <String>['date', 'day'],
        call: SystemActionCall('get_time'),
      ),
      const VoiceCandidate(
        label: 'a screenshot',
        canonical: 'take a screenshot',
        verb: 'take',
        phrases: <String>['take a screenshot', 'screenshot'],
        targets: <String>['screenshot'],
        call: SystemActionCall('screenshot'),
      ),
      const VoiceCandidate(
        label: 'a timer for five minutes',
        canonical: 'set a timer for five minutes',
        verb: 'set',
        phrases: <String>[
          'set a timer for five minutes',
          'set timer for five minutes',
          'set a timer for 5 minutes',
        ],
        targets: <String>['a timer for five minutes'],
        call: SystemActionCall('set_timer', <String, Object?>{'seconds': 300}),
      ),
    ]);

    // Alarm grammar with the hour slot, so "set an alarm for seven" and its
    // mis-hearings compare as one whole phrase including the number.
    for (int hour = 1; hour <= 12; hour++) {
      final String word = _numberWords[hour];
      out.add(
        VoiceCandidate(
          label: 'an alarm for $word',
          canonical: 'set an alarm for $word',
          verb: 'set',
          phrases: <String>[
            'set an alarm for $word',
            'set alarm for $word',
            'set an alarm for $hour',
          ],
          targets: <String>['an alarm for $word', 'alarm for $word'],
          call: SystemActionCall('set_alarm', <String, Object?>{
            'hour': hour,
            'minute': 0,
          }),
        ),
      );
    }
    return out;
  }

  static bool _isExact(String cleanHeard, VoiceCandidate candidate) {
    for (final String phrase in candidate.phrases) {
      final String pClean = stripFillers(phrase);
      if (cleanHeard == pClean ||
          cleanHeard.replaceAll(' ', '') == pClean.replaceAll(' ', '')) {
        return true;
      }
    }
    return false;
  }

  static bool _isClear(String cleanHeard, VoiceCandidate candidate) {
    if (_isExact(cleanHeard, candidate)) return true;
    final List<String> heard = cleanHeard.split(' ');
    for (final String phrase in candidate.phrases) {
      final String pClean = stripFillers(phrase);
      if (pClean.isEmpty) continue;
      final List<String> said = pClean.split(' ');
      // Same word count, and every word either a small typo or the same sound
      // with at most one extra letter. This accepts "volum up" and
      // "flash lite" but never turns "open music if i" into "open Musify".
      if (heard.length != said.length) continue;
      bool allClose = true;
      for (int i = 0; i < heard.length; i++) {
        if (heard[i] == said[i]) continue;
        final int d = _levenshtein(heard[i], said[i]);
        final int limit =
            (heard[i].length <= 3 || said[i].length <= 3) ? 1 : 2;
        final bool sameSoundWithSmallTail =
            soundKey(heard[i]) == soundKey(said[i]) &&
            (heard[i].length - said[i].length).abs() <= 1;
        if (d > limit && !sameSoundWithSmallTail) {
          allClose = false;
          break;
        }
      }
      if (allClose) return true;
    }
    return false;
  }

  /// True when the phrase opens like a command (or names a command object).
  /// Used only to decide between the model and "I didn't get that".
  static bool looksLikeCommand(String heard) {
    if (heard.length > 512 || hasHiddenChars(heard)) return false;
    final String clean = stripFillers(heard);
    if (clean.isEmpty) return false;
    final List<String> tokens = clean.split(' ');
    const Set<String> nouns = <String>{
      'volume',
      'brightness',
      'timer',
      'alarm',
      'torch',
      'flashlight',
      'screenshot',
      'battery',
      'music',
      'song',
      'track',
      'time',
      'date',
    };
    if (tokens.any(nouns.contains)) return true;
    const Set<String> verbs = <String>{
      'open',
      'play',
      'pause',
      'next',
      'previous',
      'restart',
      'set',
      'turn',
      'torch',
      'flash',
      'flashlight',
      'take',
      'screenshot',
      'volume',
      'call',
      'text',
      'message',
      'timer',
      'alarm',
      'battery',
      'scroll',
      'click',
      'find',
      'type',
      'stop',
      'cancel',
      'start',
      'skip',
      'show',
      'send',
      'dial',
      'remind',
    };
    final String first = tokens.first.replaceAll(RegExp(r'[^a-z]'), '');
    if (verbs.contains(first)) return true;
    // A question word is not a misspelled command: "how" is one letter from
    // "show" and must never turn a question into an unclear-command notice.
    const Set<String> questionWords = <String>{
      'how',
      'what',
      'why',
      'when',
      'where',
      'who',
      'which',
      'is',
      'are',
      'was',
      'were',
      'do',
      'does',
      'did',
      'can',
      'could',
      'would',
      'should',
      'will',
      'tell',
      'explain',
      'write',
      'give',
    };
    if (questionWords.contains(first)) return false;
    for (final String verb in verbs) {
      final int d = _levenshtein(first, verb);
      final int limit = verb.length <= 4 ? 1 : 2;
      if (d <= limit) return true;
    }
    return false;
  }

  /// Lowercase, remove punctuation and filler words, collapse spaces.
  static String stripFillers(String text) {
    String s = text.toLowerCase();
    s = s.replaceAll(RegExp(r"[^a-z0-9\s]"), ' ');
    final List<String> out = <String>[];
    const Set<String> anywhere = <String>{
      'um',
      'uh',
      'er',
      'please',
      'hey',
      'nexus',
      'a',
      'an',
      'the',
    };
    const Set<String> leading = <String>{
      'ok',
      'okay',
      'so',
      'just',
      'can',
      'could',
      'would',
      'you',
    };
    bool atStart = true;
    for (final String token in s.split(RegExp(r'\s+'))) {
      if (token.isEmpty) continue;
      if (atStart && leading.contains(token)) continue;
      atStart = false;
      if (anywhere.contains(token)) continue;
      out.add(token);
    }
    return out.join(' ');
  }

  /// Consonant sound key for [input], after folding digits and accents.
  ///
  /// Vowels (and h/w/y) drop, letters in the same sound group map together
  /// (b/p, d/t, f/v, k/c/q, s/z/x, soft c), and repeated groups collapse.
  /// Spaces are ignored so "music if i" and "musify" compare as whole sounds.
  static String soundKey(String input) {
    String s = input.toLowerCase();
    const Map<String, String> accents = <String, String>{
      'à': 'a',
      'â': 'a',
      'ä': 'a',
      'é': 'e',
      'è': 'e',
      'ê': 'e',
      'ë': 'e',
      'î': 'i',
      'ï': 'i',
      'ô': 'o',
      'ö': 'o',
      'ù': 'u',
      'û': 'u',
      'ü': 'u',
      'ç': 's',
      'ñ': 'n',
    };
    final StringBuffer folded = StringBuffer();
    for (int i = 0; i < s.length; i++) {
      final String ch = s[i];
      if (ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57) {
        folded.write(_numberWords[ch.codeUnitAt(0) - 48]);
        continue;
      }
      final String? mapped = accents[ch];
      if (mapped != null) {
        folded.write(mapped);
        continue;
      }
      if (ch.codeUnitAt(0) >= 97 && ch.codeUnitAt(0) <= 122) {
        folded.write(ch);
      }
    }
    s = folded.toString();

    final List<String> groups = <String>[];
    void add(String g) {
      if (g.isEmpty) return;
      if (groups.isNotEmpty && groups.last == g) return;
      groups.add(g);
    }

    int i = 0;
    while (i < s.length) {
      final String c = s[i];
      final String next = i + 1 < s.length ? s[i + 1] : '';
      final String two = c + next;
      if (two == 'ph') {
        add('F');
        i += 2;
        continue;
      }
      if (two == 'gh') {
        i += 2;
        continue;
      }
      if (two == 'ck') {
        add('K');
        i += 2;
        continue;
      }
      if (two == 'qu') {
        add('K');
        i += 2;
        continue;
      }
      if (two == 'sh') {
        add('X');
        i += 2;
        continue;
      }
      if (two == 'ch') {
        add('C');
        i += 2;
        continue;
      }
      if (two == 'th') {
        add('T');
        i += 2;
        continue;
      }
      switch (c) {
        case 'a':
        case 'e':
        case 'i':
        case 'o':
        case 'u':
        case 'h':
        case 'w':
        case 'y':
          break;
        case 'b':
        case 'p':
          add('P');
          break;
        case 'd':
        case 't':
          add('T');
          break;
        case 'f':
        case 'v':
          add('F');
          break;
        case 'g':
          add('eiy'.contains(next) ? 'J' : 'K');
          break;
        case 'c':
          add('eiy'.contains(next) ? 'S' : 'K');
          break;
        case 'j':
          add('J');
          break;
        case 'k':
        case 'q':
          add('K');
          break;
        case 's':
        case 'z':
          add('S');
          break;
        case 'x':
          add('K');
          add('S');
          break;
        case 'm':
          add('M');
          break;
        case 'n':
          add('N');
          break;
        case 'l':
          add('L');
          break;
        case 'r':
          add('R');
          break;
      }
      i++;
    }
    return groups.join();
  }

  static double _sim(String a, String b) {
    if (a == b) return a.isEmpty ? 0 : 1;
    if (a.isEmpty || b.isEmpty) return 0;
    final int dist = _levenshtein(a, b);
    return 1 - dist / math.max(a.length, b.length);
  }

  static int _levenshtein(String a, String b) {
    if (a == b) return 0;
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;
    List<int> prev = List<int>.generate(b.length + 1, (int i) => i);
    for (int i = 1; i <= a.length; i++) {
      final List<int> curr = List<int>.filled(b.length + 1, 0);
      curr[0] = i;
      for (int j = 1; j <= b.length; j++) {
        final int cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        curr[j] = math.min(
          math.min(curr[j - 1] + 1, prev[j] + 1),
          prev[j - 1] + cost,
        );
      }
      prev = curr;
    }
    return prev[b.length];
  }
}
