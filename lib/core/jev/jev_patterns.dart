// Shape-based command patterns: token tolerance, context follow-ups and
// shared pattern knowledge.
//
// A command is read as a shape — an action, an object and an optional value —
// not as a list of exact phrases. Words are matched against a small semantic
// vocabulary with spelling/spacing tolerance; patterns learnt from real use are
// kept in [CommandPatternStore] and can be shared over the mesh.
library;

import 'dart:math' as math;

import 'jev_rule_engine.dart';
import 'jev_slots.dart';

/// A short question asked when two commands are equally close.
class JevClarify {
  const JevClarify({required this.question, required this.options});

  final String question;

  /// Normalized answer word -> canonical command sentence.
  final Map<String, String> options;
}

/// What [JevPatternEngine] found for one sentence.
class JevPatternResult {
  const JevPatternResult.empty()
    : intent = null,
      slots = null,
      guess = null,
      clarify = null;

  const JevPatternResult.match({
    required this.intent,
    required this.slots,
    this.guess,
  }) : clarify = null;

  const JevPatternResult.clarify(this.clarify)
    : intent = null,
      slots = null,
      guess = null;

  final String? intent;
  final JevSlots? slots;

  /// One short line naming the guessed action before it runs.
  final String? guess;
  final JevClarify? clarify;

  bool get isEmpty => intent == null && clarify == null;
}

/// Alias concepts are stored under `word:<surface>` and command shapes under
/// `shape:<object>:<action>`.
class CommandPatternStore {
  CommandPatternStore();

  /// The live store the app and the default deciders share.
  static final CommandPatternStore instance = CommandPatternStore();

  final Map<String, String> _entries = <String, String>{};

  /// Called when this device learns a new surface/pattern. The mesh wires this
  /// to persist and broadcast it; receivers use [adopt] and never echo back.
  void Function(String key, String value)? onLearned;

  Map<String, String> get entries => Map<String, String>.unmodifiable(_entries);

  void loadFrom(Map<String, String> data) {
    for (final MapEntry<String, String> e in data.entries) {
      if (_validKey(e.key) && _validValue(e.value)) {
        _entries[e.key] = e.value;
      }
    }
  }

  /// Adopts knowledge from a paired device. A local correction wins.
  void adopt(String key, String value) {
    if (!_validKey(key) || !_validValue(value)) return;
    if (_entries.containsKey(key)) return;
    _entries[key] = value;
  }

  void learnWord(String surface, String concept) {
    final String s = surface.trim().toLowerCase();
    if (s.isEmpty || !_validValue(concept)) return;
    final String key = 'word:$s';
    if (_entries[key] == concept) return;
    _entries[key] = concept;
    onLearned?.call(key, concept);
  }

  void noteShape(String object, String action, String intent) {
    final String key = 'shape:$object:$action';
    final String value = 'intent:$intent';
    if (_entries[key] == value) return;
    _entries[key] = value;
    onLearned?.call(key, value);
  }

  String? lookup(String surface) => _entries['word:${surface.toLowerCase()}'];

  void reset() {
    _entries.clear();
    onLearned = null;
  }

  static bool _validKey(String key) =>
      key == 'word:' || key.startsWith('word:') || key.startsWith('shape:');

  static bool _validValue(String value) =>
      value.startsWith('act:') ||
      value.startsWith('obj:') ||
      value.startsWith('intent:');
}

class _Resolved {
  const _Resolved(this.kind, this.concept, {this.fuzzy = false});
  final String kind; // obj, act, ignore
  final String concept;
  final bool fuzzy;
}

class _Analysis {
  String? object;
  final Set<String> actions = <String>{};
  final List<String> extra = <String>[];
  bool fuzzy = false;
}

/// Reads a command by shape, with spelling/spacing tolerance and brief memory.
class JevPatternEngine {
  const JevPatternEngine({this.rules = const JevRuleEngine(), this.store});

  final JevRuleEngine rules;
  final CommandPatternStore? store;

  CommandPatternStore get _store => store ?? CommandPatternStore.instance;

  static const Map<String, String> _builtin = <String, String>{
    // Objects.
    'flashlight': 'obj:flashlight',
    'torch': 'obj:flashlight',
    'light': 'obj:flashlight',
    'lights': 'obj:flashlight',
    'lamp': 'obj:flashlight',
    'timer': 'obj:timer',
    'timers': 'obj:timer',
    'countdown': 'obj:timer',
    'alarm': 'obj:alarm',
    'alarms': 'obj:alarm',
    'music': 'obj:music',
    'song': 'obj:music',
    'songs': 'obj:music',
    'tunes': 'obj:music',
    'track': 'obj:music',
    'volume': 'obj:volume',
    'sound': 'obj:volume',
    'brightness': 'obj:brightness',
    'wifi': 'obj:wifi',
    'internet': 'obj:wifi',
    'bluetooth': 'obj:bluetooth',
    'airplane': 'obj:airplane',
    'aeroplane': 'obj:airplane',
    'flight': 'obj:airplane',
    'dnd': 'obj:dnd',
    'ringer': 'obj:ringer',
    'ringtone': 'obj:ringer',

    // Actions.
    'on': 'act:on',
    'enable': 'act:on',
    'activate': 'act:on',
    'off': 'act:off',
    'disable': 'act:off',
    'deactivate': 'act:off',
    'douse': 'act:off',
    'extinguish': 'act:off',
    'snuff': 'act:off',
    'stop': 'act:stop',
    'kill': 'act:stop',
    'cancel': 'act:stop',
    'clear': 'act:stop',
    'end': 'act:stop',
    'abort': 'act:stop',
    'quit': 'act:stop',
    'dismiss': 'act:stop',
    'remove': 'act:stop',
    'delete': 'act:stop',
    'set': 'act:set',
    'start': 'act:set',
    'begin': 'act:set',
    'create': 'act:set',
    'schedule': 'act:set',
    'make': 'act:set',
    'put': 'act:set',
    'play': 'act:play',
    'resume': 'act:play',
    'pause': 'act:pause',
    'hold': 'act:pause',
    'next': 'act:next',
    'skip': 'act:next',
    'previous': 'act:previous',
    'prev': 'act:previous',
    'back': 'act:previous',
    'up': 'act:up',
    'increase': 'act:up',
    'raise': 'act:up',
    'louder': 'act:up',
    'higher': 'act:up',
    'down': 'act:down',
    'decrease': 'act:down',
    'lower': 'act:down',
    'quieter': 'act:down',
    'dimmer': 'act:down',
    'turn': 'act:turn',
    'switch': 'act:turn',
    'toggle': 'act:toggle',

    // Words that shape a sentence without being the action/object.
    'the': 'ignore',
    'a': 'ignore',
    'an': 'ignore',
    'my': 'ignore',
    'your': 'ignore',
    'this': 'ignore',
    'that': 'ignore',
    'these': 'ignore',
    'those': 'ignore',
    'to': 'ignore',
    'for': 'ignore',
    'of': 'ignore',
    'in': 'ignore',
    'at': 'ignore',
    'please': 'ignore',
    'pls': 'ignore',
    'can': 'ignore',
    'could': 'ignore',
    'would': 'ignore',
    'will': 'ignore',
    'you': 'ignore',
    'me': 'ignore',
    'nexus': 'ignore',
    'some': 'ignore',
    'all': 'ignore',
  };

  /// Resolves [sentence] by shape. [history] is oldest first and holds the most
  /// recent conversation turns (HomeTab keeps the last three).
  JevPatternResult match(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  }) {
    final String norm = jevNormalize(sentence);
    if (norm.isEmpty) return const JevPatternResult.empty();
    final (String rawCore, String? device) = jevStripDevice(norm);
    final String core = _stripPoliteness(rawCore);
    if (core.isEmpty) return const JevPatternResult.empty();

    if (_hasPronoun(core)) {
      final JevPatternResult? follow = _followUp(
        core,
        history,
        now: now,
        device: device,
      );
      if (follow != null) return follow;
    }
    return _matchCore(core, sentence, now: now, device: device, learn: true);
  }

  /// A short guessed line for an exact rule that still contains a misspelt
  /// word (for example the legacy `stpo the timer` pattern).
  String? guessForTypo(String sentence, String? intent) {
    if (intent == null) return null;
    final String norm = jevNormalize(sentence);
    final (String rawCore, String? device) = jevStripDevice(norm);
    final String core = _stripPoliteness(rawCore);
    if (core.isEmpty) return null;
    final _Analysis analysis = _analyze(core, learn: false);
    if (!analysis.fuzzy || analysis.object == null) return null;
    final JevPatternResult composed = _compose(
      analysis,
      core,
      now: DateTime.now(),
      device: device,
      learn: false,
      withGuess: true,
    );
    if (composed.intent == intent) return composed.guess;
    return null;
  }

  JevPatternResult _matchCore(
    String core,
    String original, {
    DateTime? now,
    String? device,
    bool learn = true,
    bool withGuess = true,
  }) {
    final _Analysis analysis = _analyze(core, learn: learn);
    if (analysis.object == null) return const JevPatternResult.empty();
    return _compose(
      analysis,
      core,
      now: now,
      device: device,
      learn: learn,
      withGuess: withGuess,
    );
  }

  JevPatternResult? _followUp(
    String core,
    List<String> history, {
    DateTime? now,
    String? device,
  }) {
    if (history.isEmpty) return null;
    String? object;
    for (final String turn in history.reversed) {
      final String norm = jevNormalize(turn);
      if (norm.isEmpty) continue;
      final (String rawCore, String? _) = jevStripDevice(norm);
      final String prior = _stripPoliteness(rawCore);
      if (prior.isEmpty || _hasPronoun(prior)) continue;
      final _Analysis analysis = _analyze(prior, learn: false);
      if (analysis.object != null) {
        object = analysis.object;
        break;
      }
    }
    if (object == null) return null;
    final String word = _objectWord(object);
    if (word.isEmpty) return null;
    final String replaced = core.replaceAll(
      RegExp(r'\b(?:it|that|them|this|those|these)\b'),
      word,
    );
    final JevPatternResult result = _matchCore(
      replaced,
      replaced,
      now: now,
      device: device,
      learn: true,
      withGuess: false,
    );
    return result.isEmpty ? null : result;
  }

  bool _hasPronoun(String core) =>
      RegExp(r'\b(?:it|that|them|this|those|these)\b').hasMatch(core);

  String _objectWord(String object) {
    switch (object) {
      case 'flashlight':
        return 'flashlight';
      case 'timer':
        return 'timer';
      case 'alarm':
        return 'alarm';
      case 'music':
        return 'music';
      case 'volume':
        return 'volume';
      case 'brightness':
        return 'brightness';
      case 'wifi':
        return 'wifi';
      case 'bluetooth':
        return 'bluetooth';
      case 'airplane':
        return 'airplane';
      case 'dnd':
        return 'dnd';
      case 'ringer':
        return 'ringer';
      default:
        return '';
    }
  }

  _Analysis _analyze(String core, {required bool learn}) {
    final List<String> tokens = core
        .split(RegExp(r'\s+'))
        .where((String t) => t.isNotEmpty)
        .toList();
    final _Analysis out = _Analysis();
    int i = 0;
    while (i < tokens.length) {
      _Resolved? exact;
      _Resolved? fuzzy;
      int exactConsumed = 1;
      int fuzzyConsumed = 1;
      String? exactRaw;
      String? fuzzyRaw;
      for (int len = math.min(2, tokens.length - i); len >= 1; len--) {
        final String candidate = tokens.sublist(i, i + len).join();
        final _Resolved? r = _resolve(candidate, learn: learn);
        if (r == null) continue;
        if (!r.fuzzy) {
          if (len > exactConsumed || exact == null) {
            exact = r;
            exactConsumed = len;
            exactRaw = candidate;
          }
        } else {
          // A fuzzy multi-word join must not swallow an action word that
          // follows the object ("tourch on" is object + action, not one join).
          if (len > 1) {
            final String last = tokens[i + len - 1];
            final String? lastConcept = _builtin[last] ?? _store.lookup(last);
            if (lastConcept != null && lastConcept.startsWith('act:')) continue;
          }
          if (fuzzy == null) {
            fuzzy = r;
            fuzzyConsumed = len;
            fuzzyRaw = candidate;
          }
        }
      }
      // An exact join ("flash light", "t orch") wins over a fuzzy one.
      final _Resolved? found = exact ?? fuzzy;
      if (found == null) {
        out.extra.add(tokens[i]);
        i++;
        continue;
      }
      final int consumed = exact != null ? exactConsumed : fuzzyConsumed;
      final String? raw = exact != null ? exactRaw : fuzzyRaw;
      if (found.fuzzy) out.fuzzy = true;
      switch (found.kind) {
        case 'obj':
          out.object ??= found.concept;
          if (learn && found.fuzzy && raw != null) {
            _store.learnWord(raw, 'obj:${found.concept}');
          }
        case 'act':
          out.actions.add(found.concept);
          if (learn && found.fuzzy && raw != null) {
            _store.learnWord(raw, 'act:${found.concept}');
          }
        default:
          break;
      }
      i += consumed;
    }
    return out;
  }

  _Resolved? _resolve(String raw, {required bool learn}) {
    final String word = raw.toLowerCase();
    if (word.isEmpty) return null;
    final String? builtin = _builtin[word];
    if (builtin != null) return _fromConcept(builtin);
    final String? stored = _store.lookup(word);
    if (stored != null) return _fromConcept(stored);
    if (word.length < 3) return null;

    String? bestConcept;
    int bestDistance = 1 << 20;
    final Iterable<String> candidates = <String>{
      ..._builtin.keys.where((String k) => _builtin[k] != 'ignore'),
      ..._store.entries.keys
          .where((String k) => k.startsWith('word:'))
          .map((String k) => k.substring(5)),
    };
    for (final String candidate in candidates) {
      if (candidate.length < 3) continue;
      // A spelling match keeps the first letter: "and" must not become
      // "dnd", and a random word must not turn into a command object.
      if (candidate.codeUnitAt(0) != word.codeUnitAt(0)) continue;
      final int limit = word.length >= 8
          ? 4
          : word.length >= 5
          ? 2
          : 1;
      if ((word.length - candidate.length).abs() > 2) continue;
      final int d = _distance(word, candidate);
      if (d == 0 || d > limit) continue;
      if (d / math.max(word.length, candidate.length) > 0.55) continue;
      if (d < bestDistance) {
        bestDistance = d;
        bestConcept = _builtin[candidate] ?? _store.lookup(candidate);
      }
    }
    if (bestConcept == null) return null;
    return _fromConcept(bestConcept, fuzzy: true);
  }

  _Resolved _fromConcept(String concept, {bool fuzzy = false}) {
    final int colon = concept.indexOf(':');
    if (colon <= 0) return _Resolved('ignore', concept);
    return _Resolved(
      concept.substring(0, colon),
      concept.substring(colon + 1),
      fuzzy: fuzzy,
    );
  }

  JevPatternResult _compose(
    _Analysis analysis,
    String core, {
    DateTime? now,
    String? device,
    bool learn = true,
    bool withGuess = true,
  }) {
    final String object = analysis.object!;
    final Set<String> acts = analysis.actions;
    String? action;
    final Set<String> specific = acts
        .where((String a) => a != 'turn' && a != 'toggle')
        .toSet();
    if (specific.length == 1) {
      action = specific.first;
    } else if (specific.length > 1) {
      for (final String preferred in <String>[
        'on',
        'off',
        'stop',
        'play',
        'pause',
        'set',
        'next',
        'previous',
        'up',
        'down',
      ]) {
        if (specific.contains(preferred)) {
          action = preferred;
          break;
        }
      }
    }

    if (action == null) {
      final JevClarify? clarify = _clarifyFor(object);
      if (clarify != null) return JevPatternResult.clarify(clarify);
      return const JevPatternResult.empty();
    }

    final String residual = analysis.extra.join(' ').trim();
    String? intent;
    JevSlots? slots;
    switch (object) {
      case 'flashlight':
        if (action == 'on') {
          intent = 'flashlight.on';
          slots = JevSlots(state: 'on', device: device);
        } else if (action == 'off' || action == 'stop') {
          intent = 'flashlight.off';
          slots = JevSlots(state: 'off', device: device);
        }
      case 'timer':
        if (action == 'set' || action == 'on' || action == 'play') {
          final int? seconds =
              jevParseDuration(residual) ?? jevParseDuration(core);
          if (seconds != null && seconds > 0) {
            intent = 'timer.set';
            slots = JevSlots(
              time: residual.isEmpty ? core : residual,
              seconds: seconds,
              device: device,
            );
          }
        } else if (action == 'stop' || action == 'off' || action == 'pause') {
          final bool all = RegExp(r'\ball\b').hasMatch(core);
          intent = 'timer.cancel';
          slots = JevSlots(scope: all ? 'all' : 'next', device: device);
        }
      case 'alarm':
        if (action == 'set' || action == 'on') {
          final String rawClock = residual.isEmpty ? core : residual;
          final (int, int)? clock =
              jevParseClock(rawClock) ?? jevParseClock(core);
          if (clock != null) {
            intent = 'alarm.set';
            slots = JevSlots(
              time: rawClock,
              hour: clock.$1,
              minute: clock.$2,
              device: device,
            );
          }
        } else if (action == 'stop' ||
            action == 'off' ||
            action == 'cancel' ||
            action == 'pause') {
          final bool all = RegExp(r'\ball\b').hasMatch(core);
          intent = 'alarm.cancel';
          slots = JevSlots(scope: all ? 'all' : 'next', device: device);
        }
      case 'music':
        if (action == 'play' ||
            action == 'set' ||
            action == 'on' ||
            action == 'up') {
          intent = 'music.play';
          slots = JevSlots(state: 'play', device: device);
        } else if (action == 'pause' ||
            action == 'off' ||
            action == 'stop' ||
            action == 'down') {
          intent = 'music.pause';
          slots = JevSlots(state: 'pause', device: device);
        } else if (action == 'next') {
          intent = 'music.next';
          slots = JevSlots(device: device);
        } else if (action == 'previous') {
          intent = 'music.previous';
          slots = JevSlots(device: device);
        }
      case 'volume':
        if (action == 'up') {
          intent = 'volume.up';
          slots = JevSlots(state: 'up', device: device);
        } else if (action == 'down') {
          intent = 'volume.down';
          slots = JevSlots(state: 'down', device: device);
        }
      case 'brightness':
        if (action == 'up') {
          intent = 'brightness.up';
          slots = JevSlots(state: 'up', device: device);
        } else if (action == 'down') {
          intent = 'brightness.down';
          slots = JevSlots(state: 'down', device: device);
        } else if (action == 'set') {
          final RegExpMatch? m = RegExp(r'(\d{1,3})').firstMatch(residual);
          final int? level = m == null ? null : int.tryParse(m.group(1)!);
          if (level != null && level >= 1 && level <= 100) {
            intent = 'brightness.set';
            slots = JevSlots(level: level, state: 'set', device: device);
          }
        }
      case 'wifi':
        if (action == 'on') {
          intent = 'wifi.on';
          slots = JevSlots(state: 'on', device: device);
        } else if (action == 'off' || action == 'stop') {
          intent = 'wifi.off';
          slots = JevSlots(state: 'off', device: device);
        }
      case 'bluetooth':
        if (action == 'on') {
          intent = 'bluetooth.on';
          slots = JevSlots(state: 'on', device: device);
        } else if (action == 'off' || action == 'stop') {
          intent = 'bluetooth.off';
          slots = JevSlots(state: 'off', device: device);
        }
      case 'airplane':
        if (action == 'on') {
          intent = 'airplane.on';
          slots = JevSlots(state: 'on', device: device);
        } else if (action == 'off' || action == 'stop') {
          intent = 'airplane.off';
          slots = JevSlots(state: 'off', device: device);
        }
      case 'dnd':
        if (action == 'on') {
          intent = 'dnd.on';
          slots = JevSlots(state: 'on', device: device);
        } else if (action == 'off' || action == 'stop') {
          intent = 'dnd.off';
          slots = JevSlots(state: 'off', device: device);
        }
      case 'ringer':
        if (action == 'on' || action == 'set' || action == 'play') {
          intent = 'ringer.normal';
          slots = JevSlots(state: 'normal', device: device);
        } else if (action == 'off' || action == 'stop' || action == 'pause') {
          intent = 'ringer.silent';
          slots = JevSlots(state: 'silent', device: device);
        }
    }
    if (intent == null || slots == null) {
      final JevClarify? clarify = _clarifyFor(object);
      if (clarify != null) return JevPatternResult.clarify(clarify);
      return const JevPatternResult.empty();
    }
    if (learn) _store.noteShape(object, action, intent);
    final String? guess = withGuess ? _guessLabel(object, intent) : null;
    return JevPatternResult.match(intent: intent, slots: slots, guess: guess);
  }

  JevClarify? _clarifyFor(String object) {
    switch (object) {
      case 'flashlight':
        return const JevClarify(
          question: 'Flashlight on or off?',
          options: <String, String>{
            'on': 'turn on the flashlight',
            'off': 'turn off the flashlight',
          },
        );
      case 'wifi':
        return const JevClarify(
          question: 'Wi-Fi on or off?',
          options: <String, String>{
            'on': 'turn on wifi',
            'off': 'turn off wifi',
          },
        );
      case 'bluetooth':
        return const JevClarify(
          question: 'Bluetooth on or off?',
          options: <String, String>{
            'on': 'turn on bluetooth',
            'off': 'turn off bluetooth',
          },
        );
      case 'airplane':
        return const JevClarify(
          question: 'Airplane mode on or off?',
          options: <String, String>{
            'on': 'turn on airplane mode',
            'off': 'turn off airplane mode',
          },
        );
      case 'dnd':
        return const JevClarify(
          question: 'Do not disturb on or off?',
          options: <String, String>{
            'on': 'turn on do not disturb',
            'off': 'turn off do not disturb',
          },
        );
      case 'music':
        return const JevClarify(
          question: 'Music play or pause?',
          options: <String, String>{
            'play': 'play music',
            'pause': 'pause music',
          },
        );
      default:
        return null;
    }
  }

  String _guessLabel(String object, String intent) {
    final String objectLabel;
    switch (object) {
      case 'flashlight':
        objectLabel = 'flashlight';
      case 'timer':
        objectLabel = 'timer';
      case 'alarm':
        objectLabel = 'alarm';
      case 'music':
        objectLabel = 'music';
      case 'volume':
        objectLabel = 'volume';
      case 'brightness':
        objectLabel = 'brightness';
      case 'wifi':
        objectLabel = 'Wi-Fi';
      case 'bluetooth':
        objectLabel = 'Bluetooth';
      case 'airplane':
        objectLabel = 'airplane mode';
      case 'dnd':
        objectLabel = 'do not disturb';
      case 'ringer':
        objectLabel = 'ringer';
      default:
        objectLabel = object;
    }
    final String suffix = intent.contains('.')
        ? intent.substring(intent.lastIndexOf('.') + 1)
        : intent;
    final String verb;
    switch (suffix) {
      case 'cancel':
        verb = 'cancel';
      case 'previous':
        verb = 'previous';
      default:
        verb = suffix;
    }
    return '$objectLabel — $verb';
  }

  static String _stripPoliteness(String core) {
    var s = core.trim();
    for (int i = 0; i < 2; i++) {
      s = s.replaceFirst(RegExp(r'^(?:please|pls)\s+'), '');
      s = s.replaceFirst(
        RegExp(r'^(?:can|could|would|will)\s+you(?:\s+please)?\s+'),
        '',
      );
    }
    return s;
  }

  /// Damerau-Levenshtein distance (adjacent swaps count as one edit), so
  /// `stpo` is one step from `stop`.
  static int _distance(String a, String b) {
    final List<List<int>> d = List<List<int>>.generate(
      a.length + 1,
      (_) => List<int>.filled(b.length + 1, 0),
    );
    for (int i = 0; i <= a.length; i++) {
      d[i][0] = i;
    }
    for (int j = 0; j <= b.length; j++) {
      d[0][j] = j;
    }
    for (int i = 1; i <= a.length; i++) {
      for (int j = 1; j <= b.length; j++) {
        final int cost = a[i - 1] == b[j - 1] ? 0 : 1;
        int value = math.min(
          math.min(d[i - 1][j] + 1, d[i][j - 1] + 1),
          d[i - 1][j - 1] + cost,
        );
        if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
          value = math.min(value, d[i - 2][j - 2] + 1);
        }
        d[i][j] = value;
      }
    }
    return d[a.length][b.length];
  }
}
