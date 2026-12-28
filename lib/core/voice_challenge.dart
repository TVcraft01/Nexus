// Spoken liveness challenge for voice wakes.
//
// A speaker embedding proves "this sounds like TV"; it cannot prove the sound
// is being spoken now rather than played back from a recording or a clone.
// Every wake therefore asks for a random word from a small list before any
// command is accepted. A fixed recording cannot know the word that will be
// requested next. The challenge is one-use and checked on the phone only; no
// score or transcript leaves the device.
import 'dart:math';

/// Words chosen for clear pronunciation by the on-device recognizer.
const List<String> kVoiceChallengeWords = <String>[
  'amber',
  'canyon',
  'copper',
  'falcon',
  'harbor',
  'lantern',
  'maple',
  'meadow',
  'orbit',
  'pepper',
  'river',
  'silver',
  'willow',
];

/// A fresh random challenge word. [rng] is a test seam only.
String newVoiceChallenge([Random? rng]) {
  final Random use = rng ?? Random.secure();
  return kVoiceChallengeWords[use.nextInt(kVoiceChallengeWords.length)];
}

/// A shuffle bag of challenge words: every word is used once before any word
/// can repeat, and the last word of one round is never the first of the next.
/// A replayed answer from an earlier wake therefore cannot match the next
/// challenge by luck of a repeated word.
class VoiceChallengeDeck {
  VoiceChallengeDeck([Random? rng]) : _rng = rng ?? Random.secure();

  final Random _rng;
  final List<String> _bag = <String>[];
  String? _last;

  String next() {
    if (_bag.isEmpty) {
      _bag.addAll(kVoiceChallengeWords);
      _bag.shuffle(_rng);
      if (_bag.length > 1 && _bag.last == _last) {
        final String first = _bag.first;
        _bag[0] = _bag.last;
        _bag[_bag.length - 1] = first;
      }
    }
    final String word = _bag.removeLast();
    _last = word;
    return word;
  }
}

/// True when [heard] answers [challenge] cleanly: the transcript is only the
/// wanted word, spoken once. Punctuation and case are ignored. Anything else
/// is false (fail closed) — an empty or very long answer, a word hidden in a
/// phrase, two words, a repeated word or the whole list cannot pass.
bool voiceChallengeMatches(String? heard, String challenge) {
  if (heard == null || challenge.trim().isEmpty) return false;
  final String wanted = challenge.trim().toLowerCase();
  final String trimmed = heard.trim();
  // A real one-word answer is tiny. Refuse a huge crafted transcript before
  // running the tokenizer on it.
  if (trimmed.isEmpty || trimmed.length > 80) return false;
  final String lower = trimmed.toLowerCase();
  // Only plain ASCII speech punctuation is allowed around the word. A
  // zero-width joiner, emoji, accented letter or Cyrillic look-alike is not
  // punctuation to ignore; it is a hostile or misheard transcript, refused.
  if (!RegExp(r"^[a-z0-9'.,!? \t\r\n-]+$").hasMatch(lower)) return false;
  final RegExp words = RegExp(r"[a-z0-9']+");
  final List<String> spoken = <String>[
    for (final Match m in words.allMatches(lower)) m.group(0)!,
  ];
  if (spoken.length != 1) return false;
  return spoken.single == wanted;
}

/// Phone-side rule: a local spoken command with no saved voiceprint changes
/// nothing until the person taps the on-screen confirmation. The same tap
/// rule applies to a voice command that is only data (questions need no tap).
bool localSpokenCommandNeedsTap({
  required bool hasVoiceprint,
  required bool fromVoice,
  required bool changesSomething,
}) => fromVoice && changesSomething && !hasVoiceprint;

/// Shown with the phone confirmation when no voiceprint is enrolled.
const String kNoVoiceprintTapRequiredText =
    'Voice not enrolled. Tap Allow on the phone to do this.';
