// Spoken answers to Nexus's clarification questions.
//
// A clarification question offers at most a few answers: an option's name,
// "yes"/"no", "the first one"/"the second one", or "cancel". The recognizer
// gives words, not choices, so this file turns the heard sentence into the
// choice it names. Option matching is the same sound-alike matcher the rest of
// the voice layer uses; yes/no/cancel also accept small speech typos.
import 'reply_guard.dart';
import 'voice_matcher.dart';

/// What a spoken clarification answer selected.
enum ClarificationReplyKind { option, cancel, none }

class ClarificationReply {
  const ClarificationReply._(this.kind, {this.index = -1, this.option = ''});

  const ClarificationReply.option(int index, String option)
    : this._(ClarificationReplyKind.option, index: index, option: option);

  const ClarificationReply.cancel() : this._(ClarificationReplyKind.cancel);

  const ClarificationReply.none() : this._(ClarificationReplyKind.none);

  final ClarificationReplyKind kind;
  final int index;
  final String option;

  bool get matched => kind != ClarificationReplyKind.none;
}

/// True when [heard] is a usable answer: not empty and not a prompt echo or
/// template the reply guard would drop.
bool clarificationAnswerValid(String? heard) {
  final String text = heard?.trim() ?? '';
  if (text.isEmpty) return false;
  return !nexusReplyLooksBad(text);
}

/// Resolves [heard] against [options]. Returns `none` when the words do not
/// name an option, yes, no, first, second or cancel. With no [options] the
/// caller can still use the raw transcript as a free-form answer.
ClarificationReply matchClarificationAnswer(
  String heard,
  List<String> options,
) {
  final String clean = VoiceMatcher.stripFillers(heard);
  final String raw = heard
      .toLowerCase()
      .replaceAll(RegExp(r"[^a-z0-9\s]"), ' ')
      .trim();
  if (clean.isEmpty && raw.isEmpty) return const ClarificationReply.none();
  final List<String> tokens = clean.isEmpty
      ? const <String>[]
      : clean.split(' ');
  final List<String> rawTokens = raw.isEmpty
      ? const <String>[]
      : raw.split(RegExp(r'\s+'));

  // "cancel", "no", "never mind", "stop" and their close sound-alikes.
  const List<String> cancelWords = <String>[
    'cancel',
    'stop',
    'skip',
    'dismiss',
    'never',
    'no',
    'nope',
    'nah',
    'non',
    'negative',
    'none',
    'dont',
    'don',
  ];
  if (_startsFuzzy(tokens, cancelWords) ||
      _startsFuzzy(rawTokens, cancelWords) ||
      _startsWith(clean, 'do not') ||
      _startsWith(clean, 'don t') ||
      _startsWith(clean, 'never mind') ||
      _startsWith(raw, 'no thanks')) {
    return const ClarificationReply.cancel();
  }

  // "yes", "yeah", "sure", "go ahead" and their close sound-alikes.
  const List<String> yesWords = <String>[
    'yes',
    'yeah',
    'yep',
    'yup',
    'yah',
    'ya',
    'sure',
    'ok',
    'okay',
    'oui',
    'ouais',
    'correct',
    'affirmative',
    'right',
  ];
  final bool yes =
      _startsFuzzy(tokens, yesWords) ||
      _startsFuzzy(rawTokens, yesWords) ||
      _startsWith(clean, 'go ahead') ||
      _startsWith(clean, 'do it') ||
      _startsWith(clean, 'run it') ||
      _startsWith(raw, 'go ahead') ||
      _startsWith(raw, 'do it') ||
      _startsWith(raw, 'run it');

  // "first", "one", "1", "second", "two", "2" and "option two".
  int? ordinal;
  if (tokens.isNotEmpty) {
    final String first = tokens.first;
    if (_isOrdinal(first, first: true)) ordinal = 0;
    if (_isOrdinal(first, first: false)) ordinal = 1;
  }
  if (ordinal == null && tokens.length >= 2) {
    final String head = tokens.first;
    if (head == 'option' || head == 'number' || head == 'choice') {
      if (_isOrdinal(tokens[1], first: true)) ordinal = 0;
      if (_isOrdinal(tokens[1], first: false)) ordinal = 1;
    }
  }
  if (ordinal != null && ordinal < options.length) {
    return ClarificationReply.option(ordinal, options[ordinal]);
  }

  if (yes) {
    if (options.isNotEmpty) {
      return ClarificationReply.option(0, options.first);
    }
    return const ClarificationReply.none();
  }

  if (options.isEmpty) return const ClarificationReply.none();
  final List<VoiceCandidate> candidates = <VoiceCandidate>[
    for (int i = 0; i < options.length; i++)
      VoiceCandidate(
        label: options[i],
        canonical: options[i],
        verb: '',
        phrases: <String>[options[i]],
        targets: <String>[options[i]],
      ),
  ];
  final VoiceCandidate? picked = VoiceMatcher.matchAnswer(clean, candidates);
  if (picked == null) return const ClarificationReply.none();
  final int index = candidates.indexOf(picked);
  return index < 0
      ? const ClarificationReply.none()
      : ClarificationReply.option(index, options[index]);
}

bool _startsWith(String text, String phrase) =>
    text == phrase || text.startsWith('$phrase ');

bool _isOrdinal(String token, {required bool first}) {
  if (first) {
    return token == 'first' || token == 'one' || token == '1' || token == '1st';
  }
  return token == 'second' || token == 'two' || token == '2' || token == '2nd';
}

bool _startsFuzzy(List<String> tokens, List<String> words) {
  if (tokens.isEmpty) return false;
  final String first = tokens.first;
  for (final String word in words) {
    if (first == word) return true;
    if (first.length >= 3 &&
        (VoiceMatcher.soundKey(first) == VoiceMatcher.soundKey(word) ||
            _editDistanceAtMostOne(first, word))) {
      return true;
    }
  }
  return false;
}

bool _editDistanceAtMostOne(String a, String b) {
  if (a == b) return true;
  if ((a.length - b.length).abs() > 1) return false;
  int i = 0;
  int j = 0;
  int edits = 0;
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      i++;
      j++;
      continue;
    }
    edits++;
    if (edits > 1) return false;
    if (a.length > b.length) {
      i++;
    } else if (b.length > a.length) {
      j++;
    } else {
      i++;
      j++;
    }
  }
  if (i < a.length || j < b.length) edits++;
  return edits <= 1;
}
