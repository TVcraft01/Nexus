import 'dart:math' as math;

import 'agent_contract.dart';
import 'intent.dart';
import 'multilingual_commands.dart';

/// How an input was understood. These are genuinely different findings, and
/// collapsing any two of them loses something a caller needs:
///
///  - [matched] — understood, and Nexus can act.
///  - [needsInfo] — understood, short one detail Nexus must ask for.
///  - [ambiguous] — understood, and the sentence means two things; asking is
///    the answer, not guessing.
///  - [unsupported] — understood, and Nexus cannot do it. This is *not* the
///    same as [unknown]: reporting "I don't understand" for a request Nexus
///    comprehends perfectly blames the user's phrasing for a missing
///    capability.
///  - [unknown] — genuinely not understood.
enum InterpretOutcome { matched, needsInfo, ambiguous, unsupported, unknown }

/// The content of a capture whose optional connective went unconsumed.
///
/// A pattern like `^(note|write down)( that)? (.+)$` treats the connective as
/// optional, so when the user types only the verb the `(.+)` claims the word
/// instead: "note that" arrives as a note whose text is `that`, "search for"
/// as a search for `for`. Neither is a command — the person typed a verb and
/// stopped — so the connective is stripped and an empty answer means the
/// sentence named nothing after all.
String _contentWithoutConnective(String value) {
  final String text = value.trim();
  if (text.isEmpty) return '';
  final String lower = text.toLowerCase();
  for (final String word in const <String>[
    'that',
    'to',
    'for',
    'the',
    'about',
    'saying',
  ]) {
    if (lower == word) return '';
  }
  return text;
}

class InterpretResult {
  final InterpretOutcome outcome;
  final ParsedCommand? command;
  final String? missingArgKey;
  final String? question;

  /// The two readings when [outcome] is [InterpretOutcome.ambiguous].
  final AmbiguousPhrasing? ambiguity;

  /// Why Nexus cannot help, when [outcome] is [InterpretOutcome.unsupported].
  final String? explanation;

  const InterpretResult._(
    this.outcome, {
    this.command,
    this.missingArgKey,
    this.question,
    this.ambiguity,
    this.explanation,
  });

  factory InterpretResult.matched(ParsedCommand command) =>
      InterpretResult._(InterpretOutcome.matched, command: command);

  factory InterpretResult.needsInfo(
    String argKey,
    String question,
    ParsedCommand command,
  ) => InterpretResult._(
    InterpretOutcome.needsInfo,
    command: command,
    missingArgKey: argKey,
    question: question,
  );

  factory InterpretResult.ambiguous(AmbiguousPhrasing ambiguity) =>
      InterpretResult._(
        InterpretOutcome.ambiguous,
        ambiguity: ambiguity,
        question: ambiguity.question,
      );

  factory InterpretResult.unsupported(String explanation) =>
      InterpretResult._(InterpretOutcome.unsupported, explanation: explanation);

  factory InterpretResult.unknown() =>
      const InterpretResult._(InterpretOutcome.unknown);
}

/// Where a sentence is understood, in rank order — the single statement of
/// how an input is read, which used to be readable only by walking the body of
/// [CommandInterpreter.interpret].
///
/// Rank, not position: the exact catalogue is not one contiguous block — the
/// paraphrase layer sits inside it — but it outranks it wherever the two can
/// answer the same sentence. A phrase the user has already learned keeps the
/// answer the catalogue gives it; the layer may only add understanding for the
/// phrasings the catalogue does not own; the generic readings catch what is
/// left. `test/intent_precedence_test.dart` holds behaviour to all three.
enum InterpretLayer {
  /// The exact phrases and patterns the catalogue owns.
  catalogue,

  /// Natural phrasings of the same capabilities. Its own order is
  /// [kIntentStages], because inside one layer precedence is a stage question.
  paraphrase,

  /// The generic readings (`what is X`) that ask memory, then the web.
  fallback,
}

/// Every layer, in rank order — first named wins when two can answer one
/// sentence. A layer missing from this list can never run; one listed twice
/// asks the same rules twice.
const List<InterpretLayer> kInterpretLayers = [
  InterpretLayer.catalogue,
  InterpretLayer.paraphrase,
  InterpretLayer.fallback,
];

class CommandInterpreter {
  const CommandInterpreter({this.paraphrase = true});

  /// A phrase that is nothing but a recipient: "to my pc", "on the laptop".
  /// The vocabulary is [IntentArgs]'s, so the send family declares it once.
  static final RegExp _recipientOnly = RegExp(
    '^(?:${IntentArgs.recipientPrepositions.join('|')}) (?:my |the )?'
    '(?:${IntentArgs.deviceNouns})\$',
  );

  /// Whether a sentence may be read by [InterpretLayer.paraphrase].
  ///
  /// True in the product. The switch exists so the layer's promise — it may
  /// add understanding, never change an answer the catalogue already gives —
  /// is checked against real phrases rather than asserted in a comment:
  /// `test/intent_precedence_test.dart` interprets the advertised vocabulary
  /// both ways and fails on any difference.
  final bool paraphrase;

  /// The paraphrase layer — [InterpretLayer.paraphrase]. It sits inside the
  /// catalogue rather than after it (the blocks below it have not had their
  /// chance yet), which is exactly why the promise has to be enforced rather
  /// than assumed from the call site's position.
  static const _intents = IntentResolver();

  /// One canonical, fully-understood phrase per intent — the vocabulary used
  /// for "did you mean …?" when an input nearly matches something known.
  /// Every entry must parse (interpret() must match it) because a suggestion
  /// the user confirms becomes the command that runs.
  static const List<String> suggestionCatalog = [
    // Time & system
    'what time is it',
    'what is the date',
    'show my devices',
    // Content-free phrases only: a suggestion runs verbatim, so
    // parameterized "remember …"/"forget …" stay out.
    'what do you know about me',
    'system info',
    // Actions on this device
    'call mom',
    'text mom saying hi',
    'make my phone ring',
    'find my phone',
    'open youtube',
    'open github.com',
    'close chrome',
    'search for cats',
    'note that buy milk',
    'blink the esp32',
    'copy hello to my devices',
    // Media
    'play music',
    'play hotline bling',
    'pause music',
    'next track',
    'previous track',
    'shuffle',
    'repeat',
    // System toggles & display
    'volume up',
    'volume down',
    'mute',
    'brightness up',
    'brightness 50',
    'flashlight on',
    'wifi on',
    'bluetooth off',
    'lock screen',
    'airplane mode on',
    'battery',
    'screenshot',
    'restart',
    // Productivity
    'set a timer for 5 minutes',
    'add milk to my shopping list',
    'add lunch with mom to my calendar',
    'set an alarm for 7am',
    'remind me to buy milk',
    'define serendipity',
    'translate hello to french',
    'convert 5 miles to km',
    'convert 100 usd to eur',
    // Weather & getting around
    'what is the weather',
    'weather in paris',
    'when is sunset',
    'what time is it in tokyo',
    'take me home',
    'navigate to the office',
    'where am i',
    // Communication
    'email mom saying hi',
    'take a picture',
    // Math with words
    'what is 15% of 80',
    // Fun
    'roll a dice',
    'flip a coin',
    'random 1 to 100',
    'tell me a joke',
    'who are you',
    // Help & French
    'help',
    'quelle heure est il',
  ];

  /// How close two normalized phrases are, 0..1. Combines a character-level
  /// edit-distance score (catches typos) with word-overlap (catches added or
  /// reworded words). 1.0 means identical.
  static double phraseSimilarity(String a, String b) {
    if (a == b) return 1.0;
    if (a.isEmpty || b.isEmpty) return 0.0;
    final dist = _levenshtein(a, b);
    final lengthScore = 1 - dist / math.max(a.length, b.length);
    final tokensA = a.split(' ');
    final tokensB = b.split(' ');
    final common = tokensA.toSet().intersection(tokensB.toSet()).length;
    final tokenScore = 2 * common / (tokensA.length + tokensB.length);
    return lengthScore * 0.55 + tokenScore * 0.45;
  }

  /// Finds the closest known phrase for an unrecognized input. Returns the
  /// meaning that phrase maps to plus its score, or null when nothing is
  /// close enough to risk guessing. Guessing is deliberately conservative:
  /// the caller only ever offers it — the user confirms before anything runs.
  static (String meaning, double score)? closestMeaning(
    String normalizedInput,
    Map<String, String> candidates,
  ) {
    if (normalizedInput.length < 6) return null;
    final List<String> inputDigits = RegExp(r'\d+')
        .allMatches(normalizedInput)
        .map((RegExpMatch m) => m.group(0)!)
        .toList();
    final List<String> inputTokens = normalizedInput.split(' ');
    String? bestMeaning;
    var bestScore = 0.0;
    for (final entry in candidates.entries) {
      final candidate = normalizePhrase(entry.key);
      if (candidate == normalizedInput) continue;
      // A different number is a different request (10 minutes is not 5).
      final List<String> candidateDigits = RegExp(r'\d+')
          .allMatches(candidate)
          .map((RegExpMatch m) => m.group(0)!)
          .toList();
      if (inputDigits.isNotEmpty &&
          candidateDigits.join(',') != inputDigits.join(',')) {
        continue;
      }
      final score = phraseSimilarity(normalizedInput, candidate);
      final charScore =
          1 -
          _levenshtein(normalizedInput, candidate) /
              math.max(normalizedInput.length, candidate.length);
      var eligible = false;
      if (charScore >= 0.85 && score >= 0.68) {
        // A close spelling of the whole phrase ("what time is is", "tex mom
        // saying hi").
        eligible = true;
      } else if (charScore >= 0.74) {
        // Same word count, each word a near spelling of the candidate's word
        // ("flashlite on" -> "flashlight on"). This rejects free chat that
        // only shares filler words ("tell me a story" is not "tell me a
        // joke").
        final List<String> candidateTokens = candidate.split(' ');
        if (inputTokens.length == candidateTokens.length) {
          var allClose = true;
          for (var i = 0; i < inputTokens.length; i++) {
            final String a = inputTokens[i];
            final String b = candidateTokens[i];
            final double tokenScore =
                1 - _levenshtein(a, b) / math.max(a.length, b.length);
            if (tokenScore < 0.69) {
              allClose = false;
              break;
            }
          }
          if (allClose) eligible = true;
        }
      }
      if (eligible && score > bestScore) {
        bestScore = score;
        bestMeaning = entry.value;
      }
    }
    if (bestMeaning == null) return null;
    return (bestMeaning, bestScore);
  }

  /// Currency codes and the everyday names people actually say (EN + FR):
  /// "dollars", "quid", "yen", "euros"… A conversion only qualifies when
  /// both sides are known, so "2 points in the game" never becomes one.
  static const Set<String> _currencyWords = {
    'usd',
    'dollar',
    'dollars',
    'buck',
    'bucks',
    'eur',
    'euro',
    'euros',
    'gbp',
    'pound',
    'pounds',
    'quid',
    'quids',
    'jpy',
    'yen',
    'yens',
    'chf',
    'franc',
    'francs',
    'cad',
    'aud',
    'cny',
    'yuan',
    'renminbi',
    'inr',
    'rupee',
    'rupees',
    'btc',
    'bitcoin',
    'bitcoins',
  };

  /// Unit words the converter knows (mirrors _convertUnit's table):
  /// length, weight, temperature, speed and volume.
  static const Set<String> _unitWords = {
    'km',
    'kilometer',
    'kilometers',
    'm',
    'meter',
    'meters',
    'cm',
    'centimeter',
    'centimeters',
    'mm',
    'millimeter',
    'millimeters',
    'mile',
    'miles',
    'mi',
    'yard',
    'yards',
    'yd',
    'foot',
    'feet',
    'ft',
    'inch',
    'inches',
    'kg',
    'kilogram',
    'kilograms',
    'g',
    'gram',
    'grams',
    'mg',
    'milligram',
    'milligrams',
    'lb',
    'lbs',
    'pound',
    'pounds',
    'ounce',
    'ounces',
    'oz',
    'stone',
    'stones',
    'c',
    'celsius',
    'f',
    'fahrenheit',
    'k',
    'kelvin',
    'kmh',
    'kph',
    'km/h',
    'mph',
    'liter',
    'liters',
    'litre',
    'litres',
    'l',
    'gallon',
    'gallons',
    'cup',
    'cups',
    'pint',
    'pints',
    'quart',
    'quarts',
  };

  /// True when [from]/[to] are symbols or known unit/currency words.
  static bool _knownConvertWords(String from, String to) {
    bool known(String w) =>
        w == r'$' ||
        w == '€' ||
        w == '£' ||
        _currencyWords.contains(w.toLowerCase()) ||
        _unitWords.contains(w.toLowerCase());
    return known(from) && known(to);
  }

  /// Matches "100 dollars in yen", "10 km to miles", "100$ vers yen" —
  /// returns (value, from, to) when both sides are known units/currencies.
  static (String, String, String)? _conversionMatch(String text) {
    final m = RegExp(
      r'^(\d+(?:\.\d+)?)\s*(\$|€|£|\w+)\s+(?:in|to|into|en|vers)\s+(\$|€|£|\w+)$',
    ).firstMatch(text.trim().toLowerCase());
    if (m == null || !_knownConvertWords(m.group(2)!, m.group(3)!)) {
      return null;
    }
    return (m.group(1)!, m.group(2)!, m.group(3)!);
  }

  /// Classic Levenshtein edit distance, two rolling rows so it stays cheap
  /// even if the catalog grows.
  static int _levenshtein(String a, String b) {
    if (a == b) return 0;
    var prev = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final curr = List<int>.filled(b.length + 1, 0)..[0] = i;
      for (var j = 1; j <= b.length; j++) {
        curr[j] = math.min(
          math.min(
            curr[j - 1] + 1, // deletion
            prev[j] + 1, // insertion
          ),
          prev[j - 1] + (a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1),
        );
      }
      prev = curr;
    }
    return prev[b.length];
  }

  /// The parser's own word shapes, for repairing an unspaced transcript.
  ///
  /// A recognizer sometimes returns the whole utterance as one token —
  /// measured on the phone as "getreportpdffrommypc" for "get report.pdf
  /// from my pc". Android's SpeechRecognizer offers no word boundaries and
  /// no re-spacing option (EXTRA_PARTIAL_RESULTS carries the same glued
  /// hypothesis), so the repair is here. The vocabulary is deliberately the
  /// grammar's own — the file-fetch verbs, the listing/finding verbs, the
  /// connectors, the device nouns find/ring already knows, and the number
  /// words a transcript may spell out — never the words a user asks *about*:
  /// those are exactly the ones no vocabulary can hold, and they are
  /// recovered as content runs below instead.
  static const Map<String, String> _segmentVocabulary = {
    // The file grammar's own verbs, glued included ("sendme" is itself the
    // missing space inside the phrase).
    'sendme': 'send me',
    'get': 'get',
    'fetch': 'fetch',
    'copy': 'copy',
    // The parser's other action verbs.
    'find': 'find',
    'show': 'show',
    'open': 'open',
    'remember': 'remember',
    // Connectors.
    'from': 'from',
    'my': 'my',
    'the': 'the',
    'a': 'a',
    'an': 'an',
    'on': 'on',
    'in': 'in',
    'to': 'to',
    // Device nouns — the find/ring list plus the registry's ("tv",
    // "television", "devices"), so "showmypc" and "findmytv" can breathe.
    'phone': 'phone',
    'cellphone': 'cellphone',
    'cell': 'cell',
    'mobile': 'mobile',
    'tablet': 'tablet',
    'ipad': 'ipad',
    'pc': 'pc',
    'laptop': 'laptop',
    'computer': 'computer',
    'desktop': 'desktop',
    'device': 'device',
    'devices': 'devices',
    'watch': 'watch',
    'tv': 'tv',
    'television': 'television',
    // Number words, when a transcript spells a number out.
    'zero': 'zero',
    'one': 'one',
    'two': 'two',
    'three': 'three',
    'four': 'four',
    'five': 'five',
    'six': 'six',
    'seven': 'seven',
    'eight': 'eight',
    'nine': 'nine',
    'ten': 'ten',
    'eleven': 'eleven',
    'twelve': 'twelve',
    'thirteen': 'thirteen',
    'fourteen': 'fourteen',
    'fifteen': 'fifteen',
    'sixteen': 'sixteen',
    'seventeen': 'seventeen',
    'eighteen': 'eighteen',
    'nineteen': 'nineteen',
    'twenty': 'twenty',
    'thirty': 'thirty',
    'forty': 'forty',
    'fifty': 'fifty',
    'sixty': 'sixty',
    'seventy': 'seventy',
    'eighty': 'eighty',
    'ninety': 'ninety',
  };

  /// File extensions are vocabulary too, and they are the boundary a glued
  /// filename presents: "reportpdf" is "report" + "pdf", and the file
  /// grammar needs the dot back to see a file at all. A content run that
  /// ends right before one of these rejoins as "name.ext".
  static const Set<String> _fileExtensions = {
    'pdf',
    'txt',
    'jpg',
    'jpeg',
    'png',
    'bin',
    'md',
    'csv',
    'zip',
  };

  /// Puts back the spaces a recognizer dropped: an unspaced sentence is
  /// re-segmented by greedy longest match against [_segmentVocabulary], and
  /// a run of letters no vocabulary word covers is kept whole as one content
  /// word — a filename, a contact, a song title: the words a user asks
  /// about, which are precisely the ones no vocabulary can hold.
  ///
  /// The gate is deliberately narrow: a sentence with a space in it, or a
  /// short unspaced one, is returned exactly as given — a glued transcript
  /// that long enough to be more than one word is the whole defect this
  /// repairs. Segmentation never invents a command: whatever it produces
  /// still runs every rule below, so a string it cannot account for ends in
  /// the same "I don't understand" it found before.
  static String segmentUnspaced(String norm) {
    if (norm.contains(' ') || norm.length <= 15) return norm;
    final words = <String>[];
    final content = StringBuffer();
    var i = 0;
    while (i < norm.length) {
      // The longest word at this position — vocabulary or extension,
      // longest first so a longer word is never mistaken for a shorter one
      // plus its leftovers ("sendme" over "send", "jpeg" over "jpg").
      String? best;
      String? bestSpoken;
      for (final entry in _segmentVocabulary.entries) {
        if (norm.startsWith(entry.key, i) &&
            (best == null || entry.key.length > best.length)) {
          best = entry.key;
          bestSpoken = entry.value;
        }
      }
      for (final extension in _fileExtensions) {
        if (norm.startsWith(extension, i) &&
            (best == null || extension.length > best.length)) {
          best = extension;
          bestSpoken = extension;
        }
      }
      if (best != null) {
        // An extension right after a content run rejoins as "name.ext":
        // that is the dot the recognizer ate ("reportpdf" → "report.pdf").
        if (_fileExtensions.contains(best) && content.isNotEmpty) {
          content.write('.$best');
          i += best.length;
          continue;
        }
        if (content.isNotEmpty) {
          words.add(content.toString());
          content.clear();
        }
        words.add(bestSpoken!);
        i += best.length;
        continue;
      }
      content.write(norm[i]);
      i++;
    }
    if (content.isNotEmpty) words.add(content.toString());
    return words.join(' ');
  }

  static String normalizePhrase(String input) {
    var t = input.trim().toLowerCase();
    const accents = {
      'à': 'a',
      'á': 'a',
      'â': 'a',
      'ä': 'a',
      'ã': 'a',
      'å': 'a',
      'è': 'e',
      'é': 'e',
      'ê': 'e',
      'ë': 'e',
      'ì': 'i',
      'í': 'i',
      'î': 'i',
      'ï': 'i',
      'ò': 'o',
      'ó': 'o',
      'ô': 'o',
      'ö': 'o',
      'õ': 'o',
      'ù': 'u',
      'ú': 'u',
      'û': 'u',
      'ü': 'u',
      'ç': 'c',
      'ñ': 'n',
      'ý': 'y',
      'ÿ': 'y',
    };
    t = t.replaceAllMapped(
      RegExp('[àáâäãåèéêëìíîïòóôöõùúûüçñýÿ]'),
      (m) => accents[m.group(0)]!,
    );
    // Siri-style wake words and comma-dropped filler: "hey siri, call mom",
    // "hey, what time is it". The lookahead keeps a bare "hey," intact.
    t = t.replaceAll(
      RegExp(r'^(?:hey|ok|okay|yo|so|alright|right|um|uh|please)[,\s]+(?=\S)'),
      '',
    );
    t = t.replaceAll(
      RegExp(r'^(?:(?:hey|ok|okay|yo)[,\s]*)?(?:siri|nexus)[,\s]+(?=\S)'),
      '',
    );
    // Strip conversational prefixes that friends naturally type
    t = t
        .replaceAll(
          RegExp(
            r'^(?:can you|could you|would you|will you|please|hey|yo|uh|um|so|okay|ok|alright|right)\s+',
          ),
          '',
        )
        .replaceAll(
          RegExp(
            "^(?:i want to|i would like to|i'd like to|i need to|i need you to|go ahead and|just|try to)\\s+",
          ),
          '',
        )
        .replaceAll(RegExp(r'^(?:can you|could you|would you)\s+'), '');
    // "help me open youtube" is a request for the verb after it, so the
    // politeness goes — but a bare "help me out" is a request for help
    // itself, and stripping the noun would leave the single word "out", a
    // fragment that means nothing and can never match anything. The strip
    // therefore only happens when something command-like follows.
    t = t.replaceAll(RegExp(r'^help me (?=\S+\s+\S)'), '');
    // Sentence punctuation is not part of the command. People type
    // "what can you do?" and "what time is it?" at least as often as the bare
    // phrase, and dictation adds the mark for them; the exact-match catalogue
    // reads the phrase as unknown when a mark is left on. Worse, the mark
    // survives into captured arguments, so "what is the weather in paris?"
    // would search for "paris?" and "call mom?" would offer to remember a
    // contact called "mom?". A trailing run is dropped here, before the
    // filler strips below and before matching, so everything downstream sees
    // the phrase the person said; punctuation *inside* it is untouched
    // ("what is 2.5 plus 3", "open notes.txt").
    t = t.replaceAll(RegExp(r'[?!.\u2026]+$'), '');
    // Strip trailing filler
    t = t
        .replaceAll(RegExp(r'\s+(?:please|thanks|thank you|pls|thx|ty)$'), '')
        .replaceAll(RegExp(r'\s+for me$'), '')
        .replaceAll(RegExp(r'\s+for me\s*$'), '');
    // Keep stripping repeated leading filler so "hey please call mom"
    // and "can you please open youtube" both reach their patterns.
    var previous = '';
    while (t != previous) {
      previous = t;
      t = t.replaceAll(
        RegExp(
          r'^(?:can you|could you|would you|will you|please|hey|yo|uh|um|so|okay|ok|alright|right|just|try to|go ahead and)\s+',
        ),
        '',
      );
    }
    // "flash light" is the same word as "flashlight"; typing it with a space
    // must not send a torch command to the model.
    t = t.replaceAll(RegExp(r'\bflash[\s-]*light\b'), 'flashlight');
    return t
        .replaceAll("what's", 'what is')
        // "whats up" becomes "what is up", but "whatsapp" must survive
        // untouched — it is an app name, not a question.
        .replaceAll(RegExp(r"whats(?!app)"), 'what is')
        .replaceAll("'s", ' is')
        .replaceAll(RegExp(r'\s+'), ' ')
        // Siri dictation often appends commas — "call mom," is still a call.
        .replaceAll(RegExp(r',$'), '')
        .trim();
  }

  InterpretResult interpret(String input) {
    final norm = segmentUnspaced(
      normalizePhrase(canonicalMultilingualCommand(input)),
    );

    // --- Greetings
    if (_oneOf(norm, const [
      'hello',
      'hi',
      'hey',
      'yo',
      'hiya',
      'sup',
      'salut',
      'bonjour',
      'coucou',
      'bonsoir',
      'what\'s up',
      'whats up',
      // normalizePhrase turns both "what's up" and "whats up" into this.
      'what is up',
      'good morning',
      'good afternoon',
      'good evening',
      'good night',
      'how are you',
      'how\'s it going',
      'how are you doing',
      'what\'s good',
      'how do you do',
      'hi there',
      'hello there',
      'hey there',
      'howdy',
      'thank you',
      'thank you very much',
      'thanks',
      'thanks a lot',
      'merci',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.greet, target: 'local'),
      );
    }

    // --- Identity: "call me sam" / "my name is sam smith" — the
    // assistant calls you by name from then on (greetings included). Must
    // run before the call rule, which would otherwise dial "me sam". Time
    // words ("call me tomorrow") are not names and fall through untouched.
    final setName = RegExp(
      r'^(?:call me|my name is|my names|you can call me|please call me|'
      r'je m appelle|mon nom est) (.+)$',
    ).firstMatch(norm);
    if (setName != null) {
      final name = _titleCase(setName.group(1)!.trim());
      final isPlausible =
          name.isNotEmpty &&
          name.length <= 32 &&
          !RegExp(
            r'^(?:tomorrow|later|tonight|back|soon|now|again|when|'
            r'in |at |on |for |from |after )',
          ).hasMatch(name.toLowerCase()) &&
          !RegExp(r'\d').hasMatch(name);
      if (isPlausible) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.profileSet,
            target: 'local',
            arguments: {'kind': 'user', 'name': name},
          ),
        );
      }
    }
    // "call yourself sophie" / "your name is sophie" renames the
    // assistant itself (set on first run, changed here anytime).
    final rename = RegExp(
      r'^(?:call yourself|your name is|rename yourself|renames toi) (.+)$',
    ).firstMatch(norm);
    if (rename != null) {
      final name = _titleCase(rename.group(1)!.trim());
      if (name.isNotEmpty &&
          name.length <= 24 &&
          !RegExp(r'\d').hasMatch(name)) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.profileSet,
            target: 'local',
            arguments: {'kind': 'assistant', 'name': name},
          ),
        );
      }
    }
    if (_oneOf(norm, const [
      'what is my name',
      'whats my name',
      'do you know my name',
      'who am i',
      'what do you call me',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.profileGet, target: 'local'),
      );
    }

    // --- About the assistant: identity questions get honest answers, never
    // pretend sentience — "I'm Nexus, born August 2026".
    if (_oneOf(norm, const [
      'who are you',
      'what are you',
      'what is your name',
      'how old are you',
      'what is your age',
      'are you a robot',
      'are you an ai',
      'are you human',
      'are you real',
      'are you there',
      'are you listening',
      'are you awake',
      'are you alive',
      'who made you',
      'who created you',
      'qui es tu',
      'tu es qui',
      'comment tu t appelles',
      'quel age as tu',
      'tu es un robot',
      'tu es la',
      'tu es reveille',
      'c est quoi ton nom',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.intro, target: 'local'),
      );
    }

    // --- Where am I? The device fix (one-time grant) or network detection
    // answers; the reply names the area it resolved, never a guess.
    if (_oneOf(norm, const [
      'where am i',
      'where am i at',
      'where am i right now',
      'where are we',
      'what is my location',
      'where am i located',
      'my location',
      'ou suis je',
      'ou es je',
      'ou sommes nous',
      'ma position',
      'quelle est ma position',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.locationGet, target: 'local'),
      );
    }

    // "Who is online" asks about the fleet, not a person: the device list,
    // answered from the live registry with each device's state. It is an
    // exact match on purpose — anything longer ("who is online now guys")
    // is a sentence for the brain, and anything else starting with "who
    // is" belongs to the person rule further down.
    if (_oneOf(norm, const ['who is online', "who's online"])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.deviceList, target: 'local'),
      );
    }

    // --- Device list
    // A question about the devices Nexus is paired with must be answered by
    // Nexus, never by the web search further down that claims the verb
    // "find": that search is both the wrong answer and a false claim that
    // the assistant can't do something it does well.
    //
    // The discriminator is the noun's number, not the verb. "devices"
    // (plural) with any listing or locating verb is a question about the
    // Nexus registry; the singular "my device" is the generic noun that the
    // find/ring block below owns ("find my device", "where is my laptop").
    // Matching "devices?" here, or letting this block slide below find/ring,
    // silently steals those — the verb can't be the test, because "find"
    // and "where" meaningfully begin both kinds of question.
    final aboutDevices = RegExp(
      r'^(?:show|list|find|locate|see|where|what|which)\b.*\bdevices\b',
    ).hasMatch(norm);
    if (aboutDevices ||
        _oneOf(norm, const [
          'devices',
          'my devices',
          'my other devices',
          'other devices',
          'nexus devices',
          'my nexus devices',
        ])) {
      // "what devices can you use" and "what can my devices do" are the same
      // registry lookup as "show my devices" with a different question behind
      // them: not which devices exist, but what each of them can do. The
      // detail rides on the command so the catalogue answers what was asked.
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.deviceList,
          target: 'local',
          arguments: asksWhatDevicesCanDo(IntentText(norm))
              ? const {'detail': 'capabilities'}
              : const {},
        ),
      );
    }

    // --- LED blink
    final blink = RegExp(r'^(?:blink|flash) (?:the )?(.+)$').firstMatch(norm);
    if (blink != null) {
      final String target = _contentWithoutConnective(blink.group(1)!);
      // "blink the" names no node. Blinking nothing is not a command.
      if (target.isEmpty) return InterpretResult.unknown();
      return InterpretResult.matched(
        ParsedCommand(action: AgentActions.ledBlink, target: target),
      );
    }

    // --- Time & date
    if (_oneOf(norm, const [
      'what is the time',
      'what time is it',
      'current time',
      'time now',
      'tell me the time',
      'tell me the time please',
      'what time',
      'time',
      'now',
      'what is it now',
      'what time do you have',
      'do you have the time',
      'got the time',
      'check the time',
      'what time is it right now',
      'what time is it currently',
      'quelle heure est il',
      'il est quelle heure',
      'quelle heure',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.timeGet,
          target: 'local',
          arguments: {'kind': 'time'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'what is the date',
      'what is today',
      'what date is it',
      'what day is it',
      'today',
      'todays date',
      'date',
      'day',
      'what day is today',
      'what is today date',
      'check the date',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.timeGet,
          target: 'local',
          arguments: {'kind': 'date'},
        ),
      );
    }

    // --- Weather (before math: "what is the weather in paris" must never
    // become a memory question about "the weather in paris").
    final weather = RegExp(
      r'^(?:'
      r'what is the weather(?: like)?(?: today| now| right now| outside| tomorrow| demain| this week)?|'
      r'how is the weather(?: like)?(?: today| now| right now| outside| tomorrow| demain)?|'
      r'tell me the weather(?: today| now| outside| tomorrow| demain)?|'
      r'check the weather|'
      r'weather(?: today| now| tomorrow| demain| forecast| report)?|'
      r'weather (.+)|'
      r'(?:is it going to|will it|is it) rain(?: today| now| later)?|'
      r'is it raining(?: today| now| outside)?|'
      r'temperature|what is the temperature(?: today| now| outside)?|'
      r'how hot is it|how cold is it|'
      r'quel temps fait il|meteo|il pleut|il va pleuvoir|va t il pleuvoir|'
      r'quelle est la temperature|il fait quel temps'
      r')(?: (?:in|at|for|a|dans|sur|de) (.+))?$',
    ).firstMatch(norm);
    if (weather != null) {
      // No city given? "what is the weather" is still a real command — the
      // device's location (one-time grant) or IP detection answers it. An
      // empty place means auto, handled in the executor. Two capture
      // shapes: "weather paris" (bare) and "weather in paris" (connector).
      // A time phrase after the connector is not a city: "will it rain in
      // the morning" must ask about here, not about a place called "the
      // morning". [IntentArgs.cleanWeatherPlace] is the paraphrase layer's own
      // reader, reused here, so the two cannot disagree about what a place
      // is.
      final place = IntentArgs.cleanWeatherPlace(
        weather.group(1)?.trim() ?? weather.group(2)?.trim() ?? '',
      );
      final rainy = RegExp(r'rain|pleuvoir|pleut').hasMatch(norm);
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.weatherGet,
          target: 'local',
          arguments: {'place': place, 'kind': rainy ? 'rain' : 'now'},
        ),
      );
    }

    // --- App defaults: "always use deezer (from now on)" remembers a
    // Nexus-level favorite per domain, so bare phrases ("play music",
    // "navigate home", "add dinner to my calendar") route there directly
    // while a phrase that names an app still wins for that one command.
    // Android's chooser "Always" memory has no voice escape hatch buried
    // in system settings — this is it: "stop using deezer" clears it.
    // Unknown names fall through untouched, never misfiring.
    final appDefault = _appDefaultTarget(norm);
    if (appDefault != null) {
      final (verb, domain, app, name) = appDefault;
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.appDefault,
          target: 'local',
          arguments: {'verb': verb, 'domain': domain, 'app': app, 'name': name},
        ),
      );
    }

    // --- Navigation: "take me home" and friends open the map app.
    // "navigate home with waze": home phrasings plus a known nav app route
    // there directly (the picked app is remembered by Android, like Siri).
    // An unknown "with …" — usually a companion — falls through untouched.
    final homeApp = _appTargetAtFirst(
      norm,
      prefix: _navHomePhrases,
      connector: _navConnectors,
      apps: navApps,
      allowEmptyTitle: true,
    );
    if (homeApp != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.navOpen,
          target: 'local',
          arguments: {'query': 'home', 'app': homeApp.$2},
        ),
      );
    }
    if (_oneOf(norm, const [
      'take me home',
      'bring me home',
      'get me home',
      'how do i get home',
      'navigate home',
      'directions home',
      'ramene moi a la maison',
      'ramene moi chez moi',
      'je veux rentrer',
    ])) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.navOpen,
          target: 'local',
          arguments: {'query': 'home'},
        ),
      );
    }
    final navTo = RegExp(
      r'^(?:navigate to|directions to|route to|how do i get to|'
      r'take me to|get me to|drive me to|show me the way to|'
      r'navigue vers|itineraire vers|comment aller a|'
      r'emmene moi (?:a|vers)|conduis moi (?:a|vers)) (.+)$',
    ).firstMatch(norm);
    if (navTo != null) {
      final place = navTo.group(1)!.trim();
      // "take me to paris on google maps" routes to that app; "with my
      // brother" stays part of the destination, never an app guess.
      final appTarget = _appTargetAtFirst(
        place,
        prefix: '',
        connector: _navConnectors,
        apps: navApps,
      );
      final app = appTarget?.$2;
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.navOpen,
          target: 'local',
          arguments: {
            'query': app == null ? place : appTarget!.$1,
            if (app != null) 'app': app,
          },
        ),
      );
    }

    // --- Calendar: "add lunch with mom to my calendar" opens the system's
    // new-event screen with the title pre-filled (the user confirms — apps
    // cannot silently write calendars). Opening the calendar launches the
    // calendar app itself.
    final calAdd = RegExp(
      r'^(?:add|put|schedule|plan|ajoute|mets|planifie) (.+?) (?:to|on|in|dans|sur|a) (?:my |the |mon |le |la )?((?:google|outlook) )?(?:calendar|agenda|calendrier)$',
    ).firstMatch(norm);
    if (calAdd != null) {
      // The app rides inside the noun phrase ("google calendar") — the one
      // grammar that cannot be a connector split — but resolves through the
      // same registry lookup as the music and nav routes.
      final raw = calAdd.group(2)?.trim();
      final app = raw == null ? null : _appFor(raw, calendarApps);
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.calendarAdd,
          target: 'local',
          arguments: {
            'title': calAdd.group(1)!.trim(),
            if (app != null) 'app': app,
          },
        ),
      );
    }
    // Reading the calendar is a question, not an app launch: "what is on my
    // calendar" returns the real next events (READ_CALENDAR, asked on first
    // use). The horizon is captured so the native side can bound the query.
    final calRead = RegExp(
      r'^(what is on my calendar|what is on the calendar|what is my schedule|what is my agenda|what is on|what do i have on|do i have anything|do i have any plans|have i got anything|show me (?:my )?calendar|mon agenda|mes rendez vous|qu est ce que j ai (?:sur mon |au |dans mon )?(?:calendrier|agenda))(.*)$',
    ).firstMatch(norm);
    if (calRead != null) {
      final prefix = calRead.group(1)!;
      final rest = calRead.group(2)!.trim();
      // A bare "what is on" (normalized from "whats on") is a schedule
      // question — but "what is on netflix" is not. Only treat it as a
      // calendar read when nothing follows or a calendar-ish word does;
      // otherwise fall through to the other rules.
      final isCalendarRest =
          rest.isEmpty ||
          rest.contains(
            RegExp(
              r'calendar|agenda|schedule|calendrier|tomorrow|demain|week|semaine',
            ),
          );
      if (prefix != 'what is on' || isCalendarRest) {
        final when = rest.contains('tomorrow') || rest.contains('demain')
            ? 'tomorrow'
            : (rest.contains('week') ||
                  rest.contains('semaine') ||
                  RegExp(
                    r'(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|lundi|mardi|mercredi|jeudi|vendredi|samedi|dimanche)',
                  ).hasMatch(rest))
            ? 'week'
            : 'today';
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.calendarRead,
            target: 'local',
            arguments: {'when': when},
          ),
        );
      }
    }
    if (_oneOf(norm, const [
      'open my calendar',
      'open the calendar',
      'open calendar',
      'show my calendar',
      'show the calendar',
      'show calendar',
      'ouvre mon calendrier',
      'ouvre le calendrier',
      'ouvre mon agenda',
      'mon calendrier',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.appOpen,
          target: 'local',
          arguments: {'query': 'calendar'},
        ),
      );
    }

    // --- Shopping list: a dedicated scratch list, separate from notes.
    final shopAdd = RegExp(
      r'^(?:add|put|get|remember to buy|ajoute|mets|prends) (.+?) (?:to|on|dans|sur|a) (?:my |the |ma |la |mon |le )?(?:shopping list|liste de courses|liste des courses)$',
    ).firstMatch(norm);
    if (shopAdd != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.shoppingListAdd,
          target: 'local',
          arguments: {'item': shopAdd.group(1)!.trim()},
        ),
      );
    }
    if (_oneOf(norm, const [
      'show my shopping list',
      'what is on my shopping list',
      'show the shopping list',
      'what is on the shopping list',
      'my shopping list',
      'shopping list',
      'ma liste de courses',
      'ma liste des courses',
      'mes courses',
      'ma liste',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.shoppingListGet,
          target: 'local',
        ),
      );
    }

    // --- Sun: "when is sunset" — wttr.in's astronomy section answers
    // inline through the existing weather path.
    final sun = RegExp(
      r'^(?:when is|what time is) (?:the )?(sunset|sunrise)(?: today| tonight| tomorrow)?$|'
      r'^(?:a quelle heure est|quand est|a quelle heure) (?:le |la |au |a la )?(coucher de soleil|lever du soleil|leve du soleil)(?: aujourd hui)?$',
    ).firstMatch(norm);
    if (sun != null) {
      final which = sun.group(1) ?? sun.group(2) ?? '';
      final isRise = which.contains('rise') || which.contains('leve');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.weatherGet,
          target: 'local',
          arguments: {'place': '', 'kind': isRise ? 'sunrise' : 'sunset'},
        ),
      );
    }

    // --- Timezone questions ("what time is it in tokyo") — a curated
    // city map answers inline via a live time service; unmapped places
    // honestly fall back to a web search.
    final tz =
        RegExp(r'^what time is it in (.+)$').firstMatch(norm) ??
        RegExp(r'^quelle heure est il (?:a|dans|en) (.+)$').firstMatch(norm);
    if (tz != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.timezoneGet,
          target: 'local',
          arguments: {'place': tz.group(1)!.trim()},
        ),
      );
    }

    // --- Battery (before math: "what is my battery at" must never become
    // a memory question about "my battery at").
    if (_oneOf(norm, const [
      'battery',
      'battery level',
      'how much battery',
      'how much charge',
      'power left',
      'battery percentage',
      'charge level',
      'battery status',
      'what is my battery',
      'how charged is my phone',
      'how charged is my battery',
      'how full is the battery',
      'am i running low',
      'battery life',
      'how much battery do i have',
      'how much battery do i have left',
      'how much battery is left',
      'how much battery left',
      'how much battery remains',
      'how much charge do i have',
      'how much charge is left',
      'what percentage is my battery',
      'what is my battery at',
      'battery left',
      'how is my battery',
      'is my battery low',
      'am i low on battery',
      'my battery',
      'combien de batterie il me reste',
      'batterie restante',
      'quel est le niveau de batterie',
      'what is my battery level',
      'check battery',
      'battery check',
      'batterie',
      'niveau de batterie',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.batteryGet, target: 'local'),
      );
    }

    // --- Math, in the words a transcript actually carries.
    //
    // "12 times 5" is how a voice says arithmetic; "12*5" is how a keyboard
    // types it. The blocks below read the keyboard's shapes: they keep the
    // typed expression intact so the echo shows what was written, and they
    // reach word operators only by a substring translation that cannot tell
    // the operator "x" in "12 x 5" from a letter, knows no "and", and
    // rejects the symbols a recognizer's output really contains (×, ÷).
    // This rule owns the spoken shape instead — one operation, two
    // operands — and its answer is computed here on this device: no mesh
    // round-trip, no network. Everything it declines (parentheses, chains
    // like "7 plus 3 times 2", a second number word) falls through to the
    // general evaluator below, exactly as before.
    final spokenMath = _spokenMathPhrase(norm);
    if (spokenMath != null) return InterpretResult.matched(spokenMath);

    // --- Paraphrase resolution — [InterpretLayer.paraphrase]. It sits inside
    // the catalogue, not after it: the command blocks above have had their
    // chance, the blocks below have not. So a rule here can add understanding
    // for a phrasing the catalogue does not own ("check my calendar", "what
    // can nexus do"), refuse what Nexus cannot do ("generate an image of a
    // cat"), or ask about one that honestly means two things — but it must
    // never change an answer the catalogue already gives. That promise is
    // enforced rather than believed: `test/intent_precedence_test.dart` reads
    // the advertised vocabulary with this layer on and off and fails on any
    // difference. Placed before the `what is X` fallback on purpose: that
    // fallback answers "what's happening on my calendar" as a memory question
    // about the literal phrase "happening on my calendar", which is worse
    // than not understanding it. A phrase this layer declines falls through to
    // the previous behaviour untouched.
    if (paraphrase) {
      switch (_intents.resolve(norm)) {
        case IntentMatched(:final command):
          return InterpretResult.matched(command);
        case IntentAmbiguous(:final phrasing):
          return InterpretResult.ambiguous(phrasing);
        case IntentUnsupported(:final message):
          return InterpretResult.unsupported(message);
        case null:
          break;
      }
    }

    final what = RegExp(
      r'^(what is|how much is|calculate|compute|work out|solve) (.+)$',
    ).firstMatch(norm);
    if (what != null) {
      final expr = _toSymbols(what.group(2)!);
      if (RegExp(r'^[0-9+\-*/().% ]+$').hasMatch(expr) &&
          RegExp(r'\d').hasMatch(expr)) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.mathCalc,
            target: 'local',
            arguments: {'expr': expr},
          ),
        );
      }
      // "how much is 100 dollars in yen" is a conversion, not a math
      // expression — route it to the unit converter (live currency rates)
      // instead of a web search.
      final whatConvert = _conversionMatch(what.group(2)!.trim());
      if (whatConvert != null) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.unitConvert,
            target: 'local',
            arguments: {
              'value': double.tryParse(whatConvert.$1) ?? 0,
              'from': whatConvert.$2,
              'to': whatConvert.$3,
            },
          ),
        );
      }
      // A personal question ("what is my wifi password") must not become a
      // web search for the user's own secret — ask the user for it instead
      // and remember the answer like a conversation. The service stores the
      // reply as a default and re-answers the question with it.
      final topic = what.group(2)!.trim();
      if (RegExp(r'^(my|mon|ma|mes) ').hasMatch(topic)) {
        final yours = topic
            .replaceFirst(RegExp(r'^my '), 'your ')
            .replaceFirst(RegExp(r'^mes '), 'your ')
            .replaceFirst(RegExp(r'^mon '), 'your ')
            .replaceFirst(RegExp(r'^ma '), 'your ');
        return InterpretResult.needsInfo(
          'memory.ask.$topic',
          'I don\'t know that yet — what is $yours?',
          ParsedCommand(
            action: AgentActions.memoryQuestion,
            target: 'local',
            arguments: {'topic': topic},
          ),
        );
      }
      // "what's in my downloads" asks about this device's own storage, not
      // about a fact the user told us. Memory has no entry for the phrase
      // "in my downloads", so the fallback below searched the web for it and
      // the browser answered a question about the phone's own folder. No
      // intent claims this shape — it falls through to the local brain,
      // whose list_local_files tool reads the folder, which is that tool's
      // own example sentence (see agent_tools.dart).
      final folderAsk = RegExp(
        r'^(?:in|inside) (?:my |the )?'
        r'(?:downloads?|documents?|docs?|pictures?|photos?)'
        r'(?: folder| directory)?$',
      ).hasMatch(topic);
      if (!folderAsk) {
        // General knowledge the assistant can't answer: ask memory first;
        // the service falls back to the web honestly when memory has nothing.
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.memoryQuestion,
            target: 'local',
            arguments: {'topic': topic},
          ),
        );
      }
    }
    // Bare arithmetic: "2 + 2", "15 percent of 80" (via _toSymbols), and
    // "15% of 80". Spaced expressions stay untouched so the echo shows
    // what was typed.
    final bare = norm.trim();
    if (RegExp(r'^\d').hasMatch(bare) &&
        RegExp(r'^[0-9+\-*/().%a-z ]+$').hasMatch(bare) &&
        (RegExp(r'[+\-*/%]').hasMatch(bare) ||
            RegExp(
              r'(?:percent|plus|minus|times|divided by|over|multiplied by)',
            ).hasMatch(bare))) {
      final expr = RegExp(r'[a-z]').hasMatch(bare) ? _toSymbols(bare) : bare;
      if (RegExp(r'^[0-9+\-*/().% ]+$').hasMatch(expr) &&
          RegExp(r'\d').hasMatch(expr)) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.mathCalc,
            target: 'local',
            arguments: {'expr': expr},
          ),
        );
      }
    }

    // --- Find/ring my device (before web-search & call: "find my phone"
    // must not become a web search, "ring my phone" must not dial a
    // contact named "my phone"). "ring mom" still falls through to call.
    final devicesNoun =
        r'(phone|cellphone|cell|mobile|tablet|ipad|pc|laptop|computer|desktop|device|watch)';
    final findDev = RegExp(
      r'^(?:find|where is|locate) (?:my |the )?' + devicesNoun + r'$',
    ).firstMatch(norm);
    if (findDev != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.findDevice,
          target: findDev.group(1)!,
        ),
      );
    }
    // The same question with the verb left out: "my phone" is still about
    // that device, and answering it beats the teach flow's "I don't
    // understand". One rule covers the whole noun list, and the possessive is
    // required so a bare "phone" stays available to whatever else may want it.
    final bareDev = RegExp(r'^my ' + devicesNoun + r'$').firstMatch(norm);
    if (bareDev != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.findDevice,
          target: bareDev.group(1)!,
        ),
      );
    }
    final ringDev =
        RegExp(r'^(?:ring|beep) (?:my |the )?' + devicesNoun + r'$')
            .firstMatch(norm) ??
        RegExp(r'^make (?:my |the )?' + devicesNoun + r' ring$')
            .firstMatch(norm) ??
        RegExp(r'^play (?:a )?sound on (?:my |the )?' + devicesNoun + r'$')
            .firstMatch(norm) ??
        RegExp(r'^make noise on (?:my |the )?' + devicesNoun + r'$')
            .firstMatch(norm);
    if (ringDev != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.ringDevice,
          target: ringDev.group(1)!,
        ),
      );
    }

    // --- Definition -> web search
    final define = RegExp(r'^what does (.+) mean$').firstMatch(norm);
    if (define != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.webSearch,
          target: 'local',
          arguments: {'query': 'define ${define.group(1)!.trim()}'},
        ),
      );
    }

    // --- Timer status & cancel. System timers (set via the Clock app
    // intent) cannot be read or stopped from inside an app — the honest
    // answer lives in the catalog.
    if (_oneOf(norm, const [
      'how much time is left',
      'time left',
      'time remaining',
      'timer status',
      'how long until the timer',
      'how long is left',
      'how long is left on the timer',
      'time left on the timer',
      'combien de temps reste il',
      'temps restant',
      'etat du minuteur',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.timerStatus, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'cancel the timer',
      'cancel timer',
      'cancel my timer',
      'stop the timer',
      'stop timer',
      'stop my timer',
      'end the timer',
      'end my timer',
      'end timer',
      'abort timer',
      'delete the timer',
      'arrete le minuteur',
      'stop le minuteur',
      'annule le minuteur',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.timerCancel, target: 'local'),
      );
    }

    // --- Timer
    final timer = RegExp(
      r'^((?:set|start|begin|mets) (?:a |the |un |le )?(?:timer|countdown|minuteur)|'
      r'(?:a )?(?:timer|countdown|minuteur))'
      r'(?: (?:for |to |de )?(.+))?$',
    ).firstMatch(norm);
    if (timer != null) {
      final length = timer.group(2)?.trim();
      final seconds = length == null ? null : parseDurationSeconds(length);
      if (seconds == null) {
        return InterpretResult.needsInfo(
          'timer.set.seconds',
          length == null
              ? 'How long should the timer run?'
              : 'How long is "$length"? Try "5 minutes" or "1 hour 30 minutes".',
          const ParsedCommand(action: AgentActions.timerSet, target: 'local'),
        );
      }
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.timerSet,
          target: 'local',
          arguments: {'seconds': seconds},
        ),
      );
    }

    // --- Web search: "search for X" / "google X"
    final search = RegExp(
      r'^(search|google|look up|search the web|find)( for )?(.+)$',
    ).firstMatch(norm);
    if (search != null) {
      final String query = _contentWithoutConnective(search.group(3)!);
      // "search for" has nothing to search for.
      if (query.isEmpty) return InterpretResult.unknown();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.webSearch,
          target: 'local',
          arguments: {'query': query},
        ),
      );
    }

    // --- Show the clock's alarms or timers. The clock app owns both lists;
    // this asks Android for the page the user named rather than opening the
    // app at whatever screen it last showed.
    if (_oneOf(norm, const [
      'show alarms',
      'show my alarms',
      'show the alarms',
      'show me my alarms',
      'open the alarms',
      'open my alarms',
      'open the alarm list',
      'view my alarms',
      'list alarms',
      'list my alarms',
      'what alarms do i have',
      'what alarms have i got',
      'what alarms do i have set',
      'liste des alarmes',
      'montre mes alarmes',
    ])) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.alarmShow,
          target: 'local',
          arguments: {'what': 'alarms'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'show timers',
      'show my timers',
      'show the timers',
      'show the timer',
      'show my timer',
      'open my timers',
      'open the timers',
      'open timers',
      'open timer',
      'open the timer',
      'open my timer',
      'view my timers',
      'view the timer',
      'liste des minuteurs',
      'montre mes minuteurs',
    ])) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.alarmShow,
          target: 'local',
          arguments: {'what': 'timers'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'show my clock',
      'open my clock',
      'open the clock app',
      'show the clock app',
    ])) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.appOpen,
          target: 'local',
          arguments: {'query': 'clock'},
        ),
      );
    }

    // --- Open URL / website
    final open = RegExp(r'^(open|go to|launch|start|ouvre) (.+)$')
        .firstMatch(norm);
    if (open != null) {
      final target = open.group(2)!.trim();
      if (target.contains('.') || target.startsWith('http')) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.openUrl,
            target: 'local',
            arguments: {'url': target},
          ),
        );
      }
      // "open calculator" / "open youtube" -> app open, but ONLY for an
      // app the assistant can actually open (see knownOpenTargets).
      // Anything else — "open the navigator" — is not an app open: fall
      // through to the conversational brain instead of fuzzy-launching
      // whatever the platform guesses.
      final appName = target
          .replaceFirst(RegExp(r'^(?:the |my )'), '')
          .replaceFirst(RegExp(r' (?:app|application)$'), '');
      if (!knownOpenTargets.contains(appName)) return InterpretResult.unknown();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.appOpen,
          target: 'local',
          arguments: {'query': target},
        ),
      );
    }

    // --- Stop everything: media and alarms. MUST run before the
    // close/kill rule — its `stop (.+)` pattern would otherwise try to
    // close an app named "the music". A bare "stop" pauses playback,
    // like Siri.
    if (_oneOf(norm, const [
      'stop',
      'stop the music',
      'stop music',
      'stop the song',
      'stop the track',
      'stop playing',
      'stop it',
      'arrete la musique',
      'arretez la musique',
      'stop la musique',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaPause, target: 'local'),
      );
    }
    // "cancel all my alarms" is the plural the single-alarm rule below must
    // not read as "the next one": Android's dismiss intent distinguishes
    // them by search mode, so the difference is carried as an argument.
    if (_oneOf(norm, const [
      'cancel all alarms',
      'cancel all my alarms',
      'turn off all alarms',
      'turn off all my alarms',
      'delete all alarms',
      'delete all my alarms',
      'dismiss all alarms',
      'dismiss all my alarms',
      'annule toutes les alarmes',
      'eteins toutes les alarmes',
    ])) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.alarmDismiss,
          target: 'local',
          arguments: {'scope': 'all'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'stop the alarm',
      'stop my alarm',
      'cancel the alarm',
      'cancel my alarm',
      'dismiss the alarm',
      'dismiss my alarm',
      'dismiss alarm',
      'turn off alarm',
      'turn off the alarm',
      'turn off my alarm',
      'arrete le reveil',
      'arrete mon reveil',
      'stop le reveil',
      'eteins le reveil',
      'annule le reveil',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.alarmDismiss, target: 'local'),
      );
    }

    // --- Close/kill app
    final close = RegExp(r'^(?:close|kill|stop|quit) (.+)$').firstMatch(norm);
    if (close != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.appClose,
          target: 'local',
          arguments: {'query': close.group(1)!.trim()},
        ),
      );
    }

    // --- Who am I: a memory question about the user themselves, answered
    // conversationally (the service asks for the name and remembers it).
    if (_oneOf(norm, const ['who am i', 'who am i again'])) {
      return InterpretResult.needsInfo(
        'memory.ask.my name',
        'I don\'t know that yet — what is your name?',
        const ParsedCommand(
          action: AgentActions.memoryQuestion,
          target: 'local',
          arguments: {'topic': 'my name'},
        ),
      );
    }

    // --- Memory: facts the user tells us about their world. These land in
    // the fact store, not in notes — remembering is the assistant's own
    // business, a note is a scratchpad the user can edit. "remember to …"
    // still means a reminder, never a fact.
    final remember = RegExp(r'^remember(?: (?:that|this):?)? (?!to\b)(.+)$')
        .firstMatch(norm);
    if (remember != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryRemember,
          target: 'local',
          arguments: {'text': remember.group(1)!.trim()},
        ),
      );
    }
    final forget = RegExp(r'^forget(?: that| the fact that)? (.+)$')
        .firstMatch(norm);
    if (forget != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryForget,
          target: 'local',
          arguments: {'text': forget.group(1)!.trim()},
        ),
      );
    }
    if (_oneOf(norm, const [
      'what do you remember',
      'what do you remember about me',
      'what do you know about me',
      'what have you remembered',
      'what have i told you',
      'what did i tell you',
      'what do i know',
      'tell me what you remember',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.memoryRecall, target: 'local'),
      );
    }
    final recallTopic = RegExp(r'^what do you (?:know|remember) about (.+)$')
        .firstMatch(norm);
    if (recallTopic != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryRecall,
          target: 'local',
          arguments: {'topic': recallTopic.group(1)!.trim()},
        ),
      );
    }
    // Short personal questions: "who is mom", "who's my mechanic". Same
    // memory-first routing as the "what is" family — but marked as a
    // person question, so the service can tell a name nobody taught us
    // (a general-knowledge "who is albert einstein") from a fact question
    // and hand the unknown name to the local brain instead of the web.
    final whoIs = RegExp(r"^who(?: is|'s) (?:my |the )?(.+)$").firstMatch(norm);
    if (whoIs != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryQuestion,
          target: 'local',
          arguments: {'topic': whoIs.group(1)!.trim(), 'kind': 'who'},
        ),
      );
    }
    // "where is/are the X": locations the user told us to keep.
    final whereIs = RegExp(r'^where (?:is|are) (?:the |my )?(.+)$')
        .firstMatch(norm);
    if (whereIs != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryQuestion,
          target: 'local',
          arguments: {'topic': whereIs.group(1)!.trim()},
        ),
      );
    }
    // --- Why Nexus knows something: the same question about memory, asked
    // about its provenance. It is the same capability (what Nexus knows about
    // you), so it is the same action with a different question — the answer
    // reads the stored origin and source rather than a canned line.
    final whyKnow = RegExp(
      r'^(?:why do you (?:know|remember)|how do you know|where did you '
      r'(?:learn|hear|get|find))(?: about| of)? (?:my |the )?(.*)$',
    ).firstMatch(norm);
    if (whyKnow != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.memoryQuestion,
          target: 'local',
          arguments: {'topic': whyKnow.group(1)!.trim(), 'kind': 'provenance'},
        ),
      );
    }

    // --- What Nexus worked out on its own. The same capability (what Nexus
    // knows about you) asked about conclusions instead of entries, answered
    // from the stored origins — which today means saying plainly that no
    // inference exists, rather than presenting an assumption as a fact.
    if (RegExp(
      r'^(?:what (?:did|do|have) you (?:infer|inferred|deduce|deduced|'
      r'guess|guessed|assume|assumed|figure out|figured out|work out|'
      r'worked out)|what have you (?:inferred|deduced|guessed|assumed|'
      r'figured out|worked out)|did you (?:infer|deduce|guess|assume) '
      r'anything|have you (?:inferred|deduced|guessed|assumed) anything)$',
    ).hasMatch(norm)) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.memoryQuestion,
          target: 'local',
          arguments: {'kind': 'inferred'},
        ),
      );
    }

    // --- Notes: "note that X" / "save X"
    final note =
        RegExp(r'^(note|write down|make a note)( down)?( that)? (.+)$')
            .firstMatch(norm) ??
        RegExp(r'^save (.+)$').firstMatch(norm);
    if (note != null) {
      final String text = _contentWithoutConnective(
        note.group(note.groupCount) ?? '',
      );
      // "note that" is a request without a note, not a note saying "that".
      if (text.isEmpty) return InterpretResult.unknown();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.noteCreate,
          target: 'local',
          arguments: {'text': text},
        ),
      );
    }

    // --- System info
    if (_oneOf(norm, const [
      'system info',
      'systeminfo',
      'what are my specs',
      'my specs',
      'computer info',
      'pc info',
      'machine info',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.systemInfo, target: 'local'),
      );
    }

    // --- Screenshot
    if (_oneOf(norm, const [
      'take a screenshot',
      'screenshot',
      'capture screen',
      'screen capture',
      'take screenshot',
      'grab screen',
      'snap',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.screenshot, target: 'local'),
      );
    }

    // --- Camera: "take a picture" opens the camera app. The shutter itself
    // lives in the system app — Nexus never fakes a photo it didn't take.
    if (_oneOf(norm, const [
      'take a picture',
      'take a photo',
      'take a selfie',
      'take a pic',
      'take picture',
      'take photo',
      'snap a picture',
      'snap a photo',
      'snap a selfie',
      'shoot a picture',
      'shoot a photo',
      'prends une photo',
      'prends une selfie',
      'prends moi en photo',
      'prends moi en selfie',
      'fais une photo',
      'fais un selfie',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.appOpen,
          target: 'local',
          arguments: {'query': 'camera'},
        ),
      );
    }

    // --- Flashlight
    if (_oneOf(norm, const [
      'flashlight on',
      'torch on',
      'turn on flashlight',
      'turn on torch',
      'turn on the flashlight',
      'turn on the torch',
      'turn on the light',
      'turn flashlight on',
      'turn torch on',
      'turn light on',
      'turn the flashlight on',
      'turn the torch on',
      'turn the light on',
      'switch on the light',
      'switch the light on',
      'switch on the flashlight',
      'switch on the torch',
      'switch the flashlight on',
      'switch the torch on',
      'enable flashlight',
      'enable torch',
      'enable the flashlight',
      'enable the torch',
      'light on',
      'the flashlight on',
      'the torch on',
      'allume la torche',
      'allume la lampe',
      'allume la lampe torche',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.flashlightToggle,
          target: 'local',
          arguments: {'state': 'on'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'flashlight off',
      'torch off',
      'turn off flashlight',
      'turn off torch',
      'turn off the flashlight',
      'turn off the torch',
      'turn off the light',
      'turn flashlight off',
      'turn torch off',
      'turn light off',
      'turn the flashlight off',
      'turn the torch off',
      'turn the light off',
      'switch off the light',
      'switch the light off',
      'switch off the flashlight',
      'switch off the torch',
      'switch the flashlight off',
      'switch the torch off',
      'disable flashlight',
      'disable torch',
      'disable the flashlight',
      'disable the torch',
      'light off',
      'the flashlight off',
      'the torch off',
      'eteins la torche',
      'eteins la lampe',
      'eteins la lampe torche',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.flashlightToggle,
          target: 'local',
          arguments: {'state': 'off'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'flashlight',
      'torch',
      'the flashlight',
      'the torch',
      'toggle flashlight',
      'toggle torch',
      'toggle the flashlight',
      'toggle the torch',
      'flip flashlight',
      'la torche',
      'la lampe',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.flashlightToggle,
          target: 'local',
        ),
      );
    }

    // --- Brightness
    final brightUp = RegExp(
      r'^(?:brightness (?:up|higher|increase)|brighter|(?:make it )?(?:more )?bright)$',
    ).firstMatch(norm);
    if (brightUp != null) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.brightnessSet,
          target: 'local',
          arguments: {'mode': 'up'},
        ),
      );
    }
    final brightDown = RegExp(
      r'^(?:brightness (?:down|lower|decrease)|dimmer|darker|(?:make it )?(?:more )?dim|(?:make it )?(?:more )?dark)$',
    ).firstMatch(norm);
    if (brightDown != null) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.brightnessSet,
          target: 'local',
          arguments: {'mode': 'down'},
        ),
      );
    }
    // The same shape as the numeric volume below, plus the verb a person
    // actually uses: "set brightness to 60" is how the phone was asked, and a
    // pattern that only took "brightness 60" sent it to the model, which
    // answered "Brightness set to 60%." and did nothing.
    final brightNum = RegExp(
      r'^(?:set |change |adjust )?(?:the )?brightness (?:to |at )?(\d{1,3})(?:\s*%)?$',
    ).firstMatch(norm);
    if (brightNum != null) {
      final level = int.tryParse(brightNum.group(1)!);
      if (level != null && level >= 0 && level <= 100) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.brightnessSet,
            target: 'local',
            arguments: {'mode': 'set', 'level': level},
          ),
        );
      }
    }

    // --- Volume to a level: "volume 50" / "set volume to 50%" — Siri's
    // numeric phrasing, mapped to a set mode the executor can honor.
    final volumeNum =
        RegExp(r'^(?:set )?(?:the )?volume (?:to |at )?(\d{1,3})(?:\s*%)?$')
            .firstMatch(norm) ??
        RegExp(r'^mets (?:le |la )?volume (?:a|sur) (\d{1,3})(?:\s*%)?$')
            .firstMatch(norm);
    if (volumeNum != null) {
      final level = int.tryParse(volumeNum.group(1)!);
      if (level != null && level >= 0 && level <= 100) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.volumeSet,
            target: 'local',
            arguments: {'mode': 'set', 'level': level},
          ),
        );
      }
    }

    // --- Volume. Every alternative is captured so "mute", "unmute",
    // "volume up and down" and "toggle volume" each map to the mode they
    // mean — never silently all the way to mute.
    final volume = RegExp(
      r'^(?:volume (up|down|up and down|toggle)|(toggle volume)|turn (?:the )?volume (up|down)|turn it (up|down)|(?:make it )?(louder|quieter|quiet)|(mute|unmute))$',
    ).firstMatch(norm);
    if (volume != null) {
      final word =
          (volume.group(1) ??
                  volume.group(2) ??
                  volume.group(3) ??
                  volume.group(4) ??
                  volume.group(5) ??
                  volume.group(6) ??
                  'mute')
              .toLowerCase();
      final mode = switch (word) {
        'up' || 'louder' => 'up',
        'down' || 'quieter' || 'quiet' => 'down',
        'up and down' || 'toggle' || 'unmute' || 'toggle volume' => 'toggle',
        _ => 'mute',
      };
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.volumeSet,
          target: 'local',
          arguments: {'mode': mode},
        ),
      );
    }

    // --- WiFi
    if (_oneOf(norm, const [
      'wifi on',
      'turn on wifi',
      'enable wifi',
      'turn on the wifi',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.wifiToggle,
          target: 'local',
          arguments: {'state': 'on'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'wifi off',
      'turn off wifi',
      'disable wifi',
      'turn off the wifi',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.wifiToggle,
          target: 'local',
          arguments: {'state': 'off'},
        ),
      );
    }
    if (_oneOf(norm, const ['toggle wifi', 'wifi', 'switch wifi'])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.wifiToggle, target: 'local'),
      );
    }

    // --- Bluetooth
    if (_oneOf(norm, const [
      'bluetooth on',
      'turn on bluetooth',
      'enable bluetooth',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.bluetoothToggle,
          target: 'local',
          arguments: {'state': 'on'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'bluetooth off',
      'turn off bluetooth',
      'disable bluetooth',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.bluetoothToggle,
          target: 'local',
          arguments: {'state': 'off'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'bluetooth',
      'toggle bluetooth',
      'switch bluetooth',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.bluetoothToggle,
          target: 'local',
        ),
      );
    }

    // --- Lock screen
    if (_oneOf(norm, const [
      'lock screen',
      'lock my phone',
      'lock the phone',
      'lock this device',
      'lock the device',
      'lock my device',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.lockScreen, target: 'local'),
      );
    }

    // --- Dark mode (honest answer in the service layer — an app cannot
    // switch the system theme by itself).
    if (_oneOf(norm, const [
      'dark mode on',
      'turn on dark mode',
      'enable dark mode',
      'dark mode',
      'dark theme',
      'mode sombre',
      'theme sombre',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.darkModeSet, target: 'local'),
      );
    }

    // --- Airplane mode (honest answer in the service layer — an app
    // cannot toggle the radios by itself).
    if (_oneOf(norm, const [
      'airplane mode on',
      'turn on airplane mode',
      'enable airplane mode',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.airplaneModeSet,
          target: 'local',
          arguments: {'state': 'on'},
        ),
      );
    }
    if (_oneOf(norm, const [
      'airplane mode off',
      'turn off airplane mode',
      'disable airplane mode',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.airplaneModeSet,
          target: 'local',
          arguments: {'state': 'off'},
        ),
      );
    }
    if (_oneOf(norm, const ['airplane mode', 'toggle airplane mode'])) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.airplaneModeSet,
          target: 'local',
        ),
      );
    }

    // --- Restart (honest: no app restarts the machine it runs on).
    if (RegExp(
      r'^(?:restart|reboot)(?: (?:this|the|my) )?(?:device|phone|pc|laptop|computer|tablet)?$',
    ).hasMatch(norm)) {
      return InterpretResult.matched(
        const ParsedCommand(
          action: AgentActions.deviceRestart,
          target: 'local',
        ),
      );
    }

    // --- Video call: only ever starts in an app the user names. A bare
    // "video call mom" is answered honestly (which app?) — never silently
    // becomes a phone call or picks a default app for them.
    final video = RegExp(
      r'^(?:video call|videocall|video chat|face time|facetime) '
      r'(.+?)(?:\s+(?:on|via|using|through)\s+(.+))?$',
    ).firstMatch(norm);
    if (video != null) {
      var app = video.group(2)?.trim().toLowerCase();
      // "video call mom on my phone" names no app — drop the device suffix.
      if (app != null &&
          RegExp(r'^(?:my\s+)?(?:phone|device|cell)$').hasMatch(app)) {
        app = null;
      }
      final isFacetime =
          norm.startsWith('facetime') || norm.startsWith('face time');
      final resolvedApp = app ?? (isFacetime ? 'facetime' : null);
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.callPlace,
          target: 'local',
          arguments: {
            'contact': video.group(1)!.trim(),
            'mode': 'video',
            if (resolvedApp != null) 'app': resolvedApp,
          },
        ),
      );
    }

    // "whatsapp video call mom" — app first, contact last.
    final appVideo = RegExp(
      r'^(whatsapp|telegram|skype)\s+(?:video\s+)?call\s+(.+)$',
    ).firstMatch(norm);
    if (appVideo != null) {
      var who = appVideo.group(2)!.trim();
      who = who.replaceAll(
        RegExp(r'\s+(?:on|from)\s+(?:my\s+)?(?:phone|device|cell)$'),
        '',
      );
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.callPlace,
          target: 'local',
          arguments: {
            'contact': who,
            'mode': 'video',
            'app': appVideo.group(1)!.trim().toLowerCase(),
          },
        ),
      );
    }

    // --- Call
    final call = RegExp(r'^(?:call|dial|phone|ring|appelle|appeler) (.+)$')
        .firstMatch(norm);
    if (call != null) {
      var who = call.group(1)!.trim();
      // "call mom on facetime" is a video call in that app — the suffix
      // must never become part of the contact name.
      final appCall = RegExp(
        r'^(.*?)\s+(?:on|via|using|through)\s+(facetime|face time|whatsapp|telegram|skype|signal|zoom|teams)$',
      ).firstMatch(who);
      if (appCall != null) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.callPlace,
            target: 'local',
            arguments: {
              'contact': appCall.group(1)!.trim(),
              'mode': 'video',
              'app': appCall.group(2)!.toLowerCase(),
            },
          ),
        );
      }
      // A trailing device marker says where the call happens, not who it is.
      // Read off by the one marker reader the whole interpreter shares, so
      // "call jamie on my pc" names jamie too rather than a contact called
      // "jamie on my pc". When the marker is all there is ("call on my
      // phone"), nobody was named and the honest answer asks who.
      final cleaned = _stripDeviceSuffix(who);
      if (cleaned.isEmpty) {
        return InterpretResult.needsInfo(
          'call.contact',
          AgentAsks.whoToCall,
          const ParsedCommand(action: AgentActions.callPlace, target: 'local'),
        );
      }
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.callPlace,
          target: 'local',
          arguments: {'contact': cleaned},
        ),
      );
    }
    // "give mom a call" word order
    final callGive = RegExp(r'^give (.+) (?:a|the) call$').firstMatch(norm);
    if (callGive != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.callPlace,
          target: 'local',
          arguments: {'contact': callGive.group(1)!.trim()},
        ),
      );
    }

    // --- Send text / SMS — every phrasing friends actually type, English
    // and French. A bare trailing message ("text mom love you") stays part
    // of the contact; the native side drops trailing words until the
    // contact resolves and treats the rest as the body. A trailing "on my
    // phone" is always a device marker, never part of the contact or the
    // draft.
    final textMsg = RegExp(
      r'^(?:text|sms|message|msg|texte|texto) '
      r'(.+?)(?:\s+(?:saying|disant|en disant)\s+(.+))?$',
    ).firstMatch(norm);
    if (textMsg != null) {
      // The trailing device marker ("on my phone") is read off first: it is
      // where the send goes, not part of who it goes to, and leaving it in
      // would read a real contact as an object carrying a recipient.
      final object = _stripDeviceSuffix(textMsg.group(1)!).trim();
      // The object *is* the device marker: "text on my phone" names where the
      // text would go and nobody to send it to. Asking for the recipient is
      // the honest answer — reading "my phone" as a contact opened a text to
      // a person who does not exist.
      if (object.isEmpty) {
        return InterpretResult.needsInfo(
          'message.contact',
          AgentAsks.whoToText,
          const ParsedCommand(
            action: AgentActions.messageSend,
            target: 'local',
          ),
        );
      }
      // "text to mom" names mom: the preposition introduces the recipient here
      // exactly as it does for a send, so it is read off rather than folded
      // into the name. An object that carries a recipient and names nobody
      // ("text to", "text hello to mom") is a sentence Nexus did not
      // understand, and a demonstrative names no contact at all.
      if (IntentArgs.isUnattachedValue(object) ||
          IntentArgs.namesNoRecipient(object)) {
        return InterpretResult.unknown();
      }
      final contact = IntentArgs.leadingRecipient(object) ?? object;
      final body = _stripDeviceSuffix(textMsg.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.messageSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }

    // "send a text to mom saying hi" / "send an sms to mom". A bare
    // trailing body ("send a text to mom love you") stays in the contact
    // so the native side can split it — multi-word contacts ("varlet
    // florence") are never broken apart here.
    final sendTextTo = RegExp(
      r'^send (?:a |an )?(?:text|text message|texto|sms|message) to '
      r'(.+?)(?:\s+(?:saying|disant|en disant)\s+(.+))?'
      r'(?:\s+(.+))?$',
    ).firstMatch(norm);
    if (sendTextTo != null) {
      final contact = _stripDeviceSuffix(
        '${sendTextTo.group(1)!.trim()} ${sendTextTo.group(3) ?? ''}'.trim(),
      );
      final body = _stripDeviceSuffix(sendTextTo.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.messageSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }

    // "send mom a text saying hi" / "send mom a text love you" (bare body
    // stays in the contact; native side splits it)
    final sendObj = RegExp(
      r'^send (.+?) (?:a text|a texto|an? sms|a message|un message)'
      r'(?:\s+(?:saying|disant|en disant)\s+(.+))?'
      r'(?:\s+(.+))?$',
    ).firstMatch(norm);
    if (sendObj != null) {
      final contact = _stripDeviceSuffix(
        '${sendObj.group(1)!.trim()} ${sendObj.group(3) ?? ''}'.trim(),
      );
      final body = _stripDeviceSuffix(sendObj.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.messageSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }

    // French: "envoie un message a mom disant salut" (accents are folded
    // by normalizePhrase, so "à" arrives as "a").
    final frSend = RegExp(
      r'^envoie (?:un |une )?(?:message|texto|sms) a '
      r'(.+?)(?:\s+(?:disant|en disant|saying)\s+(.+))?$',
    ).firstMatch(norm);
    if (frSend != null) {
      final contact = _stripDeviceSuffix(frSend.group(1)!);
      final body = _stripDeviceSuffix(frSend.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.messageSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }

    // --- Email: "email mom", "email mom saying hi", "send an email to
    // mom" — mirrors the text flow; the native side resolves the contact's
    // email address.
    final emailTo = RegExp(
      r'^(?:email|e mail|mail) (.+?)(?:\s+(?:saying|disant|en disant)\s+(.+))?$',
    ).firstMatch(norm);
    if (emailTo != null) {
      final contact = _stripDeviceSuffix(emailTo.group(1)!);
      final body = _stripDeviceSuffix(emailTo.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.emailSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }
    final emailSendTo = RegExp(
      r'^send (?:an? )?(?:email|e mail|mail) to '
      r'(.+?)(?:\s+(?:saying|disant|en disant)\s+(.+))?$',
    ).firstMatch(norm);
    if (emailSendTo != null) {
      final contact = _stripDeviceSuffix(emailSendTo.group(1)!);
      final body = _stripDeviceSuffix(emailSendTo.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.emailSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }
    final emailObj = RegExp(
      r'^send (.+?) (?:an email|an e mail|a mail)'
      r'(?:\s+(?:saying|disant|en disant)\s+(.+))?$',
    ).firstMatch(norm);
    if (emailObj != null) {
      final contact = _stripDeviceSuffix(emailObj.group(1)!);
      final body = _stripDeviceSuffix(emailObj.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.emailSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }
    // French: "envoie un email a mom disant salut"
    final frEmail = RegExp(
      r'^envoie (?:un |une )?(?:email|mail|e mail) a '
      r'(.+?)(?:\s+(?:disant|en disant|saying)\s+(.+))?$',
    ).firstMatch(norm);
    if (frEmail != null) {
      final contact = _stripDeviceSuffix(frEmail.group(1)!);
      final body = _stripDeviceSuffix(frEmail.group(2) ?? '');
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.emailSend,
          target: 'local',
          arguments: {'contact': contact, if (body.isNotEmpty) 'body': body},
        ),
      );
    }

    // --- File fetch from a paired device: "get report.pdf from my pc". A
    // local-only transfer over the mesh — the PC locates the file and streams
    // it back. The object must look like a file (it carries an extension), so
    // the clipboard's "copy <text>" below and the send family keep every
    // sentence that is not asking for a file. Two shapes: with the source
    // device named, the request is complete; without it, the only missing
    // detail is which device to ask, and Nexus asks for it.
    const fileFetchVerbs = 'get|fetch|send me|copy';
    final fileFromDevice = RegExp(
      '^($fileFetchVerbs) (?:the |a )?'
      r'([\w\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF][\w\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF .\-]*\.[a-z0-9]{1,8}) from (?:my |the |your )?(.+)$',
    ).firstMatch(norm);
    if (fileFromDevice != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.fileFetch,
          target: 'remote',
          arguments: {
            'filename': fileFromDevice.group(2)!.trim(),
            'deviceName': fileFromDevice.group(3)!.trim(),
          },
        ),
      );
    }
    final fileNoDevice = RegExp(
      '^($fileFetchVerbs) (?:the |a )?'
      r'([\w\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF][\w\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF .\-]*\.[a-z0-9]{1,8})$',
    ).firstMatch(norm);
    if (fileNoDevice != null) {
      final filename = fileNoDevice.group(2)!.trim();
      return InterpretResult.needsInfo(
        'file.fetch.deviceName',
        'Which device should I get $filename from?',
        ParsedCommand(
          action: AgentActions.fileFetch,
          target: 'remote',
          arguments: {'filename': filename},
        ),
      );
    }

    // --- Clipboard: "copy <text>" or "send <text> to <device>". Only the
    // "copy" verb and device-targeted sends land here — a bare "send papi
    // salut" is a message to a person, never a clipboard write.
    //
    // The object has to be a value. "copy this" and "send this to my PC" name
    // something with no referent in a typed conversation, and capturing the
    // word "this" as the text pushed it to every paired device. The empty
    // text is deliberate: the contract layer already answers "nothing to copy"
    // honestly and asks for the text, which is what is actually missing.
    final copy = RegExp(r'^copy (.+)$').firstMatch(norm);
    if (copy != null) {
      var text = copy.group(1)!.trim();
      // The preposition list is [IntentArgs]'s rather than a second copy of it:
      // one vocabulary decides what names a device for every verb, so "copy
      // this onto my pc" reaches the same answer as "copy this on my pc".
      final recipient = RegExp(
        '(?:^|\\s)(?:${IntentArgs.recipientPrepositions.join('|')}) '
        '(?:my |the )?(?:${IntentArgs.deviceNouns})\$',
      ).firstMatch(text);
      if (recipient != null) text = text.substring(0, recipient.start).trim();
      // A recipient left in the text names no device this verb can copy to,
      // and a preposition is not text: "copy to mom" used to put the words
      // "to mom" on the clipboard and push them to every paired device — the
      // same invented value the send family no longer produces.
      if (IntentArgs.carriesRecipient(text)) return InterpretResult.unknown();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.clipboardWrite,
          target: 'local',
          arguments: {'text': IntentArgs.isUnattachedValue(text) ? '' : text},
        ),
      );
    }
    // The destination prepositions, not every recipient preposition: for a
    // send, "on <device>" names the device that performs it — how every other
    // verb here already reads a trailing "on my phone" — so it cannot also
    // mean the device the text is pushed to. "send mom on my phone" is a
    // message to mom, not the word "mom" on the clipboard; "send hello to my
    // pc" is unchanged. A copy is text by definition, so it keeps all three.
    final sendClip = RegExp(
      '^send (.+) (?:${IntentArgs.personPrepositions.join('|')}) '
      '(?:my |the )?(?:${IntentArgs.deviceNouns})\$',
    ).firstMatch(norm);
    if (sendClip != null) {
      final text = sendClip.group(1)!.trim();
      // The same rule as the bare send: the thing going to a device has to
      // be a value. "send this to my PC" names a demonstrative with no referent,
      // and "send to mary jane on my phone" names a recipient — neither is
      // text, so neither may become the text pushed to every paired device.
      final isValue =
          !IntentArgs.isUnattachedValue(text) &&
          !IntentArgs.carriesRecipient(text);
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.clipboardWrite,
          target: 'local',
          arguments: {'text': isValue ? text : ''},
        ),
      );
    }

    // Bare "send X": someone-directed, not clipboard (device-targeted
    // sends were caught above) — but only when X really is a name. "send
    // this" names no value, and "send this to the TV" carries a recipient of
    // its own, so reading either as a contact invents a person *and* offers
    // to remember a phone number for them. Both are sentences Nexus did not
    // understand, and saying so is the honest answer.
    final bareSend = RegExp(r'^send (.+)$').firstMatch(norm);
    if (bareSend != null) {
      // The trailing device marker is read off first, for every shape below:
      // it says where the send happens, never who or what it is. "send mom on
      // my phone" names mom, and "send on my laptop" names nothing at all.
      final raw = bareSend.group(1)!.trim();
      final object = _stripDeviceSuffix(raw);
      // Nothing but a device marker ("send to my pc", "send on my laptop"):
      // what is missing is the text, and the clipboard path already asks for
      // it by name.
      if (object.isEmpty || _recipientOnly.hasMatch(raw)) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.clipboardWrite,
            target: 'local',
            arguments: const {'text': ''},
          ),
        );
      }
      final recipient = IntentArgs.leadingRecipient(object);
      // A recipient with nothing to send is *understood*: the recipient was
      // parsed and a detail is missing. "I don't understand" claims Nexus did
      // not parse a sentence whose recipient it plainly did.
      if (recipient != null) {
        // Anyone else is someone to send to, so the missing detail is asked
        // for in the family that sends to people: the answer fills the body,
        // and the send is armed with the name the user gave — never with the
        // preposition folded into it ("to mom" is a recipient called mom, not
        // a contact called "to mom").
        // A trailing device marker says where the send goes, not who it goes
        // to: "send to jamie from my phone" names jamie, never a contact
        // called "jamie from my phone".
        final who = _stripDeviceSuffix(recipient);
        // A recipient-only send names no value and claims nothing, so it asks
        // for the missing half whatever the recipient turns out to be: the
        // address book, not this layer, is the judge of who the user meant.
        // The value-then-recipient form below is stricter for exactly that
        // reason — there the sentence's own words say which half is the name,
        // and Nexus would be claiming a message rather than asking a question.
        return InterpretResult.needsInfo(
          'message.body',
          'What should I send to $who?',
          ParsedCommand(
            action: AgentActions.messageSend,
            target: 'local',
            arguments: {'contact': who},
          ),
        );
      }
      // "send hello to mom" names both halves of the sentence: what is sent,
      // and who it goes to. Read as a message to that person, with the words
      // before the preposition as the body — the alternative (messaging a
      // contact called "hello to mom") invents a name the user never said, and
      // refusing the sentence claims Nexus did not parse one whose parts it
      // plainly did.
      final split = IntentArgs.splitAtRecipient(object);
      if (split != null) {
        // "send this to mom" still names no value to send.
        if (IntentArgs.isUnattachedValue(split.value)) {
          return InterpretResult.unknown();
        }
        // The sentence said which half is which, so the half after the
        // preposition has to be able to be a recipient. "send hello to my
        // fridge" names a thing where a person goes, and messaging it — or
        // offering to remember its number — is inventing a contact the user
        // never named. Pronouncing it unread is what this family does with
        // every other object it cannot hand to the address book.
        final who = _stripDeviceSuffix(split.recipient);
        if (!IntentArgs.namesPerson(who)) return InterpretResult.unknown();
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.messageSend,
            target: 'local',
            arguments: {'contact': who, 'body': split.value},
          ),
        );
      }
      if (IntentArgs.isUnattachedValue(object) ||
          IntentArgs.namesNoRecipient(object)) {
        // A pronoun, or a head that names nobody ("this to the tv"): the value
        // was never said, so Nexus says it did not understand rather than
        // inventing a person to message.
        return InterpretResult.unknown();
      }
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.messageSend,
          target: 'local',
          arguments: {'contact': object},
        ),
      );
    }

    // --- Media controls
    if (_oneOf(norm, const [
      'play',
      'play music',
      'play the music',
      'resume',
      'resume music',
      'start playing',
      'unpause',
      'continue playing',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaPlay, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'pause',
      'pause music',
      'pause the music',
      'stop music',
      'stop playing',
      'pause playing',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaPause, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'next',
      'next track',
      'next song',
      'skip',
      'skip track',
      'skip song',
      'skip this song',
      'skip this track',
      'skip the song',
      'skip the track',
      'skip this one',
      'play the next song',
      'play the next track',
      'go to the next song',
      'go to the next track',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaNext, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'previous',
      'previous track',
      'previous song',
      'last track',
      'last song',
      'back a track',
      'play the previous song',
      'play the previous track',
      'go to the previous song',
      'go to the previous track',
      'go back a song',
      'go back a track',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaPrev, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'shuffle',
      'toggle shuffle',
      'randomize',
      'shuffle songs',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaShuffle, target: 'local'),
      );
    }
    if (_oneOf(norm, const [
      'repeat',
      'toggle repeat',
      'repeat song',
      'repeat track',
      'loop',
      'loop song',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.mediaRepeat, target: 'local'),
      );
    }
    // "play hotline bling on spotify" routes to that player (deep link into
    // its search) instead of searching Deezer for the literal phrase — the
    // picked app is remembered by Android, exactly like Siri. The title is
    // everything up to the connector right before the player ("love on the
    // brain on spotify" → "love on the brain"); an unknown "on <thing>"
    // never strips — the whole literal is searched, so song titles like
    // "rolling in the deep" survive exactly as before this feature.
    // Greedy last-connector split first so titles keep their full text
    // ("love on the brain on spotify" → "love on the brain"), then a
    // lenient split for an empty title ("play on spotify").
    final appTarget =
        _appTargetAtLast(
          norm,
          prefix: _playPrefix,
          connector: _musicConnectors,
          apps: musicApps,
        ) ??
        _appTargetAtFirst(
          norm,
          prefix: _playPrefix,
          connector: _musicConnectors,
          apps: musicApps,
          allowEmptyTitle: true,
        );
    if (appTarget != null) {
      final (song, app) = appTarget;
      // A generic "some music"-style song part — or a pronoun with no
      // resolvable context ("play it on spotify") — opens the player
      // itself; a named song deep-links into its search. Searching for the
      // literal word "it" would be nonsense.
      final generic =
          song.isEmpty ||
          song == 'my playlist' ||
          song == 'playlist' ||
          song == 'it' ||
          song == 'that' ||
          song == 'this' ||
          song == 'that song' ||
          song == 'this song' ||
          _genericPlayPhrases.contains(song);
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.musicSearch,
          target: 'local',
          arguments: {'query': generic ? '' : song, 'app': app},
        ),
      );
    }

    // "play my playlist" stays a control command (no library search); a
    // named song or vibe searches the real catalog (Deezer, free API) and
    // opens the top hit — never a fake "playing!".
    final playQuery =
        RegExp(r'^play (.+)$').firstMatch(norm) ??
        RegExp(r'^joue (?:moi )?(?:ma |la |de la )?(.+)$').firstMatch(norm);
    if (playQuery != null) {
      var target = playQuery.group(1)!.trim();
      // "play hotline bling on my phone" — the device marker is not part
      // of the song title (never strips anything else).
      target = target
          .replaceAll(
            RegExp(r'\s+(?:on|from|in)\s+(?:my\s+)?(?:phone|device|cell)$'),
            '',
          )
          .trim();
      // "play some music" isn't a song title — it's a generic play, which
      // asks which app should play (or resumes what's playing). Searching
      // Deezer for "some music" would be nonsense.
      if (target == 'my playlist' ||
          target == 'playlist' ||
          _genericPlayPhrases.contains(target)) {
        return InterpretResult.matched(
          const ParsedCommand(action: AgentActions.mediaPlay, target: 'local'),
        );
      }
      // Pronouns without a resolvable context resume what was playing,
      // like Siri — never a Deezer search for the word "it".
      if (_oneOf(target, const [
        'it',
        'that',
        'this',
        'it again',
        'that again',
        'this again',
        'that song',
        'this song',
        'the song',
      ])) {
        return InterpretResult.matched(
          const ParsedCommand(action: AgentActions.mediaPlay, target: 'local'),
        );
      }
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.musicSearch,
          target: 'local',
          arguments: {'query': target},
        ),
      );
    }

    // "wake me up at 7" — Siri's phrasing for setting an alarm.
    final wake = RegExp(r'^wake me (?:up )?(?:at|for)? ?(.+)$')
        .firstMatch(norm);
    if (wake != null) {
      final parsed = parseClockTime(wake.group(1)!.trim());
      if (parsed != null) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.alarmSet,
            target: 'local',
            arguments: {'hour': parsed.$1, 'minute': parsed.$2},
          ),
        );
      }
    }
    final reveil = RegExp(r'^reveille (?:moi|me) (?:a|sur)? ?(.+)$')
        .firstMatch(norm);
    if (reveil != null) {
      final parsed = parseClockTime(reveil.group(1)!.trim());
      if (parsed != null) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.alarmSet,
            target: 'local',
            arguments: {'hour': parsed.$1, 'minute': parsed.$2},
          ),
        );
      }
    }

    // --- Alarm
    final alarm = RegExp(r'^(?:set )?(?:an? )?alarm (?:for )?(.+)$')
        .firstMatch(norm);
    if (alarm != null) {
      final timeStr = alarm.group(1)!.trim();
      final parsed = parseClockTime(timeStr);
      if (parsed != null) {
        return InterpretResult.matched(
          ParsedCommand(
            action: AgentActions.alarmSet,
            target: 'local',
            arguments: {'hour': parsed.$1, 'minute': parsed.$2},
          ),
        );
      }
      return InterpretResult.needsInfo(
        'alarm.set.time',
        'What time should the alarm be? Try "7am" or "14:30".',
        const ParsedCommand(action: AgentActions.alarmSet, target: 'local'),
      );
    }

    // --- Reminder
    final remind = RegExp(
      r'^(?:remind me|set a reminder|remember to|reminder)(?: (to|at|for|in|dans))? (.+)$',
    ).firstMatch(norm);
    if (remind != null) {
      final connector = remind.group(1);
      final String rest = _contentWithoutConnective(remind.group(2)!);
      // "remind me to" and nothing after it is a reminder about the word "to".
      if (rest.isEmpty) return InterpretResult.unknown();
      // "remind me in 10 minutes" is a delay, not a reminder text — it
      // becomes a real timer so it actually fires in 10 minutes.
      if (connector == 'in' || connector == 'dans') {
        final seconds = CommandInterpreter.parseDurationSeconds(rest);
        if (seconds != null) {
          return InterpretResult.matched(
            ParsedCommand(
              action: AgentActions.timerSet,
              target: 'local',
              arguments: {'seconds': seconds},
            ),
          );
        }
      }
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.reminderSet,
          target: 'local',
          arguments: {'text': rest},
        ),
      );
    }

    // --- Define word
    final defWord = RegExp(
      r'^(?:what does|define|definition of|meaning of|look up) (.+?)(?:\s+mean)?$',
    ).firstMatch(norm);
    if (defWord != null) {
      final word = defWord.group(1)!.trim();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.defineWord,
          target: 'local',
          arguments: {'word': word},
        ),
      );
    }

    // --- Translate
    final trans = RegExp(
      r'^(?:translate|how do you say) (.+?)(?:\s+(?:to|into|in) (.+))?$',
    ).firstMatch(norm);
    if (trans != null) {
      final text = trans.group(1)!.trim();
      final lang = trans.group(2)?.trim();
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.translateText,
          target: 'local',
          arguments: {'text': text, if (lang != null) 'language': lang},
        ),
      );
    }

    // --- Unit conversion
    final convert = RegExp(
      r'^(?:convert|convertis|how (?:many|much)|what is) (\d+(?:\.\d+)?)\s*(\$|€|£|\w+)\s+(?:to|in|into|en|vers) (\$|€|£|\w+)$',
    ).firstMatch(norm);
    if (convert != null &&
        _knownConvertWords(convert.group(2)!, convert.group(3)!)) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.unitConvert,
          target: 'local',
          arguments: {
            'value': double.tryParse(convert.group(1)!) ?? 0,
            'from': convert.group(2)!,
            'to': convert.group(3)!,
          },
        ),
      );
    }
    // Bare conversion, no verb: "100 dollars in yen" or "10 km in miles".
    // Only known unit/currency words qualify, so "2 points in the game"
    // never becomes a conversion.
    final bareConvert = _conversionMatch(norm);
    if (bareConvert != null) {
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.unitConvert,
          target: 'local',
          arguments: {
            'value': double.tryParse(bareConvert.$1) ?? 0,
            'from': bareConvert.$2,
            'to': bareConvert.$3,
          },
        ),
      );
    }

    // --- Roll dice
    if (_oneOf(norm, const [
      'roll a dice',
      'roll dice',
      'roll the dice',
      'roll a die',
      'dice',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.randomDice, target: 'local'),
      );
    }

    // --- Flip coin
    if (_oneOf(norm, const [
      'flip a coin',
      'flip coin',
      'flip the coin',
      'coin flip',
      'coin',
      'heads or tails',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.randomCoin, target: 'local'),
      );
    }

    // --- Random number
    final randNum = RegExp(
      r'^(?:random|pick a number|give me a number|number between) (?:number )?(?:between )?(\d+)\s*(?:and|to|-)\s*(\d+)$',
    ).firstMatch(norm);
    if (randNum != null) {
      final a = int.tryParse(randNum.group(1)!) ?? 1;
      final b = int.tryParse(randNum.group(2)!) ?? 100;
      return InterpretResult.matched(
        ParsedCommand(
          action: AgentActions.randomNumber,
          target: 'local',
          arguments: {'min': a < b ? a : b, 'max': a < b ? b : a},
        ),
      );
    }

    // --- Tell me a joke
    if (_oneOf(norm, const [
      'tell me a joke',
      'tell a joke',
      'joke',
      'say something funny',
      'make me laugh',
      'funny',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.tellJoke, target: 'local'),
      );
    }

    // --- Help
    if (_oneOf(norm, const [
      'help',
      'i need help',
      'what can you do',
      'what can i do',
      'what are you able to do',
      'what can you help with',
      'what can you help me with',
      'what commands do you know',
      'what do you know how to do',
      'show me what you can do',
      'what are your abilities',
      'what are you capable of',
      'commands',
      'what do you know',
      'liste des commandes',
      'tu sais faire quoi',
      'abilities',
      'how do you work',
      'options',
      'what are your commands',
      'aide',
      'aide moi',
      'que peux tu faire',
      'que sais tu faire',
    ])) {
      return InterpretResult.matched(
        const ParsedCommand(action: AgentActions.helpGet, target: 'local'),
      );
    }

    return InterpretResult.unknown();
  }

  static (int, int)? parseClockTime(String raw) {
    final t = raw
        .trim()
        .toLowerCase()
        .replaceAll('.', '')
        // French clock format: "7h" / "7h30" / "19h30" — only when the h
        // follows digits, so "midnight" never becomes "mid:nit".
        .replaceAllMapped(RegExp(r'(?<=\d)h'), (_) => ':');
    if (t == 'noon') return (12, 0);
    if (t == 'midnight') return (0, 0);
    final m = RegExp(r'^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$').firstMatch(t);
    if (m == null) return null;
    var hour = int.tryParse(m.group(1)!);
    final minute = m.group(2) == null ? 0 : (int.tryParse(m.group(2)!) ?? 0);
    final suffix = m.group(3);
    if (hour == null || minute > 59) return null;
    if (suffix != null) {
      if (hour < 1 || hour > 12) return null;
      if (suffix == 'pm' && hour != 12) hour += 12;
      if (suffix == 'am' && hour == 12) hour = 0;
    } else if (hour > 23) {
      return null;
    }
    return (hour, minute);
  }

  static int? parseDurationSeconds(String raw) {
    // Spoken durations are often words: "five minutes", "an hour". Turn the
    // small number words into digits first, so the one parser below handles
    // both "5 minutes" and "five minutes".
    String text = raw.trim().toLowerCase();
    const Map<String, int> ones = <String, int>{
      'one': 1,
      'two': 2,
      'three': 3,
      'four': 4,
      'five': 5,
      'six': 6,
      'seven': 7,
      'eight': 8,
      'nine': 9,
      'ten': 10,
      'eleven': 11,
      'twelve': 12,
      'thirteen': 13,
      'fourteen': 14,
      'fifteen': 15,
      'sixteen': 16,
      'seventeen': 17,
      'eighteen': 18,
      'nineteen': 19,
      'twenty': 20,
      'thirty': 30,
      'forty': 40,
      'fifty': 50,
      'sixty': 60,
    };
    text = text.replaceAllMapped(
      RegExp(
        r'\b(twenty|thirty|forty|fifty)[\s-]+(one|two|three|four|five|six|seven|eight|nine)\b',
      ),
      (Match m) => '${ones[m.group(1)!]! + ones[m.group(2)!]!}',
    );
    text = text.replaceAllMapped(
      RegExp('\\b(${ones.keys.join('|')})\\b'),
      (Match m) => '${ones[m.group(1)!]!}',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\b(?:a|an)\s+(?=(?:hours?|hrs?|min(?:utes?)?|seconds?|secs?)\b)',
      ),
      (_) => '1 ',
    );
    final matches = RegExp(
      r'(\d+)\s*(hours?|hrs?|h|min(?:utes?)?|m|seconds?|secs?|s)\b',
    ).allMatches(text).toList();
    if (matches.isEmpty) return null;
    var total = 0;
    for (final m in matches) {
      final n = int.tryParse(m.group(1)!);
      if (n == null) return null;
      total += switch (m.group(2)![0]) {
        'h' => n * 3600,
        'm' => n * 60,
        _ => n,
      };
    }
    return total > 0 ? total : null;
  }

  bool _oneOf(String norm, List<String> forms) => forms.contains(norm);

  /// "play some music"-style phrasings that mean generic play (which app
  /// should play, or resume) — never a Deezer search for nonsense.
  static const _genericPlayPhrases = {
    'some music',
    'music',
    'a song',
    'something',
    'anything',
    'de la musique',
    'la musique',
    'musique',
    'un truc',
  };

  /// Connector words for "X on <app>" phrasings. Music omits "via" —
  /// navigation accepts it ("take me to paris via waze"); the sets stay
  /// per-domain so each route parses exactly as before.
  static const _musicConnectors = r'(?:on|in|with|sur|dans|avec)';
  static const _navConnectors = r'(?:with|on|in|via|sur|avec|dans)';
  static const _playPrefix = r'(?:play|joue (?:moi )?(?:ma |la |de la )?)';
  static const _navHomePhrases =
      r'(?:take me home|bring me home|get me home|navigate home|directions home|'
      r'ramene moi (?:a la maison|chez moi)|je veux rentrer)';

  /// The canonical app id for a spoken app name ("spotify", "youtube
  /// music", "the waze app"…), or null when it isn't a known app in
  /// [apps]. The one resolver shared by the music, navigation and
  /// calendar routes.
  String? _appFor(String raw, Map<String, (String, String)> apps) {
    var name = raw.trim();
    name = name.replaceFirst(RegExp(r'^(?:the |my )?'), '');
    name = name.replaceFirst(RegExp(r' (?:app|application)$'), '');
    return apps.containsKey(name) ? name : null;
  }

  /// Splits "<prefix> X <connector> <app>" at the connector right before
  /// a known app, so titles that contain connectors keep their full text
  /// ("love on the brain on spotify" → "love on the brain"). Null when no
  /// known app is named — callers then keep the whole literal, which is
  /// the one ambiguity policy for every domain.
  (String, String)? _appTargetAtLast(
    String text, {
    required String prefix,
    required String connector,
    required Map<String, (String, String)> apps,
  }) {
    final m = RegExp('^$prefix (.+) $connector (.+)\$').firstMatch(text);
    if (m == null) return null;
    final app = _appFor(m.group(2)!, apps);
    return app == null ? null : (m.group(1)!.trim(), app);
  }

  /// First-connector variant of [_appTargetAtLast]: destinations rarely
  /// contain connectors, so "take me to paris on google maps" splits at
  /// the first one and a companion clause ("with my brother") never looks
  /// like an app. [allowEmptyTitle] lets the title be absent ("play on
  /// spotify", "navigate home with waze").
  (String, String)? _appTargetAtFirst(
    String text, {
    required String prefix,
    required String connector,
    required Map<String, (String, String)> apps,
    bool allowEmptyTitle = false,
  }) {
    final gap = allowEmptyTitle ? ' ?' : ' ';
    final lead = prefix.isEmpty ? '' : gap;
    final m = RegExp('^$prefix$lead(.*?)$gap$connector (.+)\$')
        .firstMatch(text);
    if (m == null) return null;
    final app = _appFor(m.group(2)!, apps);
    return app == null ? null : (m.group(1)!.trim(), app);
  }

  /// "always use deezer", "use spotify from now on", "use waze for
  /// directions", "stop using google calendar": SET/CLEAR a remembered
  /// per-domain default app. Returns (verb, domain, appId, displayName) or
  /// null so the phrase falls through to the existing rules untouched.
  (String, String, String, String)? _appDefaultTarget(String norm) {
    // SET: use X | always use X | use X from now on | use X for <domain>.
    final set = RegExp(
      r'^(?:always |please )?(?:use|utilise|utilises|utilisez) (?:the )?'
      r'(.+?)(?: from now on| desormais)?'
      r'(?: for (music|musique|navigation|directions|nav|calendar|calendrier))?$',
    ).firstMatch(norm);
    if (set != null) {
      final target = _resolveDefaultApp(set.group(1)!.trim(), set.group(2));
      if (target == null) return null;
      final (domain, app, name) = target;
      return ('set', domain, app, name);
    }
    // CLEAR: stop using X | dont use X (anymore) | no longer use X.
    final clear = RegExp(
      r'^(?:stop using|quit using|dont use|do not use|no longer use|'
      r'arrete d utiliser|arretez d utiliser|ne plus utiliser) (?:the )?'
      r'(.+?)(?: anymore)?'
      r'(?: for (music|musique|navigation|directions|nav|calendar|calendrier))?$',
    ).firstMatch(norm);
    if (clear != null) {
      final target = _resolveDefaultApp(clear.group(1)!.trim(), clear.group(2));
      if (target == null) return null;
      final (domain, app, name) = target;
      return ('clear', domain, app, name);
    }
    return null;
  }

  /// Registry lookup for default phrases: full key first ("youtube music"),
  /// then first word ("google calendar" → "google"); the first registry to
  /// hit owns the domain, so "use spotify" can never claim navigation.
  /// [domainHint] ("music"/"navigation"/"calendar") restricts the search
  /// when the phrase names the domain explicitly.
  (String, String, String)? _resolveDefaultApp(String raw, String? domainHint) {
    for (final (domain, apps) in const [
      ('music', musicApps),
      ('navigation', navApps),
      ('calendar', calendarApps),
    ]) {
      if (domainHint != null && !_domainMatches(domainHint, domain)) continue;
      for (final key in {raw, raw.split(' ').first}) {
        final entry = apps[key];
        if (entry != null) return (domain, key, entry.$1);
      }
    }
    return null;
  }

  /// "sam smith" → "Sam Smith": stored and spoken names are proper.
  String _titleCase(String s) => s
      .split(' ')
      .where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');

  bool _domainMatches(String hint, String domain) => switch (hint) {
    'music' || 'musique' => domain == 'music',
    'navigation' || 'directions' || 'nav' => domain == 'navigation',
    'calendar' || 'calendrier' => domain == 'calendar',
    _ => true,
  };

  /// Removes a device marker ("on my phone", "from my laptop") so it never
  /// becomes part of a contact name or a message draft — and returns nothing
  /// at all when the object *is* the marker ("text on my phone" names no
  /// recipient, so the caller asks for one instead of messaging a person
  /// called "my phone").
  ///
  /// The vocabulary is [IntentArgs.deviceNouns]'s, read rather than restated,
  /// so every device this interpreter knows is a marker for every verb: a
  /// hand-written list of three nouns here meant "text jamie on my pc" kept
  /// "on my pc" in the contact while "text jamie on my phone" did not.
  String _stripDeviceSuffix(String s) => s
      .replaceAll(
        RegExp(
          '(?:^|\\s+)(?:on|from|via|using)\\s+(?:my\\s+|the\\s+)?'
          '(?:${IntentArgs.deviceNouns})\$',
        ),
        '',
      )
      .trim();

  /// Prefixes a spoken math question may carry — the same set the generic
  /// `what is …` reading accepts, stripped so "what is 12 times 5" and
  /// "12 times 5" are one sentence.
  static final RegExp _mathQuestionPrefix = RegExp(
    r'^(?:what is|how much is|calculate|compute|work out|solve)\s+',
  );

  /// One operation between two operands, as a voice says it: word
  /// operators (times, x, multiplied by, plus, minus, divided by, over,
  /// percent of, and) and the symbols a transcript writes (×, ÷). Both
  /// operands must be there and nothing else may be — a phrase with a
  /// second operation, a trailing noun or a missing side is not this
  /// pattern's sentence and falls through to the general evaluator. Pure
  /// keyboard symbols ("12*5", "2 + 2") are deliberately not claimed:
  /// those keep the existing path, whose echo shows what was typed.
  static final RegExp _spokenMathPhrasePattern = RegExp(
    r'^(\d+(?:\.\d+)?)\s*'
    r'(multiplied by|divided by|percent of|% of|times|plus|minus|over|and|x|×|÷)\s*'
    r'(\d+(?:\.\d+)?)$',
  );

  /// The math command for a spoken phrase, or null when [norm] is not one
  /// operation between two numbers. The expression is canonical symbols
  /// ("12*5", "50/100*80") so the evaluator and the card behind it are
  /// unchanged; `spoken: true` is what tells the answer catalog the reply
  /// may be words — "Sixty." — instead of the typed echo.
  static ParsedCommand? _spokenMathPhrase(String norm) {
    final body = norm.replaceFirst(_mathQuestionPrefix, '').trim();
    final m = _spokenMathPhrasePattern.firstMatch(body);
    if (m == null) return null;
    final a = m.group(1)!;
    final b = m.group(3)!;
    final expr = switch (m.group(2)!) {
      'times' || 'multiplied by' || 'x' || '×' => '$a*$b',
      'plus' || 'and' => '$a+$b',
      'minus' => '$a-$b',
      'divided by' || 'over' || '÷' => '$a/$b',
      _ => '$a/100*$b', // percent of / % of: "50 percent of 80"
    };
    return ParsedCommand(
      action: AgentActions.mathCalc,
      target: 'local',
      arguments: {'expr': expr, 'spoken': true},
    );
  }

  String _toSymbols(String expr) {
    return expr
        .replaceAll('divided by', '/')
        .replaceAll('multiplied by', '*')
        .replaceAll('times', '*')
        .replaceAll('plus', '+')
        .replaceAll('minus', '-')
        .replaceAll('over', '/')
        // "15 percent of 80" / "15% of 80" -> 15/100*80
        .replaceAll('percent', '%')
        .replaceAll('%', '/100')
        .replaceAll(RegExp(r'\bof\b'), '*')
        .replaceAll(RegExp(r'\s+'), '');
  }
}
