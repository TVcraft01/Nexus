// French, German and Arabic commands, mixed-language input, and command-word
// spelling repairs, mapped to the English command words the interpreter knows.
//
// This is a phrase layer, not a translator: each rule names a complete command
// shape and keeps its arguments (a time, a duration, a contact, a place, an
// app). Anything that does not match is left unchanged for the model or the
// normal interpreter, so conversation never turns into a guessed action.
library;

import 'text_safety.dart' show hasHiddenChars;

const Map<String, String> _accentFold = <String, String>{
  'à': 'a', 'á': 'a', 'â': 'a', 'ä': 'a', 'ã': 'a', 'å': 'a',
  'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e',
  'ì': 'i', 'í': 'i', 'î': 'i', 'ï': 'i',
  'ò': 'o', 'ó': 'o', 'ô': 'o', 'ö': 'o', 'õ': 'o',
  'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u',
  'ç': 'c', 'ñ': 'n', 'ý': 'y', 'ÿ': 'y', 'ß': 'ss',
};

/// Safe spelling repairs for command words only. These keep the meaning of
/// the word and never touch a contact, app or place name.
const Map<String, String> _commandTypos = <String, String>{
  'volum': 'volume',
  'volumn': 'volume',
  'valume': 'volume',
  'volme': 'volume',
  'volumne': 'volume',
  'waht': 'what',
  'wath': 'what',
  'whst': 'what',
  'tim': 'time',
  'tme': 'time',
  'musc': 'music',
  'musick': 'music',
  'musix': 'music',
  'musiq': 'music',
  'trak': 'track',
  'tracck': 'track',
  'alrm': 'alarm',
  'alarrm': 'alarm',
  'timr': 'timer',
  'timer': 'timer',
  'batterie': 'battery',
  'batry': 'battery',
  'battry': 'battery',
  'screensot': 'screenshot',
  'screenshoot': 'screenshot',
  'screnshot': 'screenshot',
  'screenshot': 'screenshot',
  'levl': 'level',
  'fiv': 'five',
  'sevven': 'seven',
  'liet': 'light',
  'lyte': 'light',
  'lite': 'light',
};

String _fold(String input) {
  var s = input.trim().toLowerCase();
  // Arabic-Indic and Persian digits become ASCII digits.
  const Map<String, String> digits = <String, String>{
    '٠': '0', '١': '1', '٢': '2', '٣': '3', '٤': '4',
    '٥': '5', '٦': '6', '٧': '7', '٨': '8', '٩': '9',
    '۰': '0', '۱': '1', '۲': '2', '۳': '3', '۴': '4',
    '۵': '5', '۶': '6', '۷': '7', '۸': '8', '۹': '9',
  };
  final StringBuffer out = StringBuffer();
  for (final int rune in s.runes) {
    final String ch = String.fromCharCode(rune);
    if (digits.containsKey(ch)) {
      out.write(digits[ch]);
    } else if ((rune >= 0x064b && rune <= 0x065f) ||
        rune == 0x0670 ||
        rune == 0x0640) {
      // Arabic vowel marks, tanween and tatweel carry no command meaning.
      continue;
    } else if (ch == 'أ' || ch == 'إ' || ch == 'آ' || ch == 'ٱ') {
      out.write('ا');
    } else if (ch == 'ى') {
      out.write('ي');
    } else if (ch == 'ة') {
      out.write('ه');
    } else if (ch == 'ؤ') {
      out.write('و');
    } else if (ch == 'ئ') {
      out.write('ي');
    } else {
      out.write(_accentFold[ch] ?? ch);
    }
  }
  s = out.toString();
  // French elisions ("s'il", "l'appareil") become separate words only when
  // the input is French/German/Arabic. English contractions keep their
  // apostrophe so "what's the time" still reaches the English normalizer.
  final bool foreign = RegExp(
    r'[\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB50-\uFDFF\uFE70-\uFEFF'
    r'àáâäãåèéêëìíîïòóôöõùúûüçñýÿß]',
  ).hasMatch(s);
  // French elision also appears in commands with no accented letters, for
  // example "ouvre l'application WhatsApp". English contractions such as
  // "what's" do not start with an elision word, so they keep their apostrophe.
  final bool elision = RegExp(
    r"(?:^|\s)(?:l|d|j|s|n|qu|t|m|r)'",
  ).hasMatch(s);
  if (foreign || elision) s = s.replaceAll(RegExp("['’`]"), ' ');
  s = s.replaceAll(RegExp(r'[?!.…،؛]+$'), '');
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

String _stripPoliteness(String s) {
  var t = s;
  final RegExp leading = RegExp(
    r'^(?:please|pls|s il te plait|s il vous plait|stp|svp|bitte|mal|'
    r'من فضلك|لو سمحت|رجاء|عفوا|min fadlik|law samaht)\s+',
  );
  final RegExp trailing = RegExp(
    r'\s+(?:please|pls|s il te plait|s il vous plait|stp|svp|bitte|'
    r'من فضلك|لو سمحت|رجاء|عفوا|min fadlik|law samaht)$',
  );
  for (var i = 0; i < 3; i++) {
    final String next = t.replaceFirst(leading, '').replaceFirst(trailing, '');
    if (next == t) break;
    t = next;
  }
  return t.trim();
}

String _stripTargetSuffix(String s) {
  return s
      .replaceFirst(
        RegExp(
          r'\s+(?:علي\s+الهاتف|علي\s+هاتفي|علي\s+الحاسوب|علي\s+الكمبيوتر|'
          r'auf\s+dem\s+handy|auf\s+dem\s+computer|auf\s+dem\s+pc|'
          r'sur\s+le\s+telephone|sur\s+mon\s+telephone|sur\s+le\s+pc|'
          r'sur\s+mon\s+pc)$',
        ),
        '',
      )
      .trim();
}

String _repairCommandTypos(String s) {
  final List<String> tokens = s.split(' ');
  return <String>[
    for (final String token in tokens) _commandTypos[token] ?? token,
  ].join(' ');
}

String? _english(String folded) {
  final String stripped = _stripTargetSuffix(_stripPoliteness(folded));
  final String s = stripped.replaceAll('-', ' ');

  // --- Clock, date and battery questions
  if (RegExp(
    r'^(?:quelle heure est il|quel heure est il|quelle heure il est|'
    r'vous avez l heure|il est quelle heure)$',
  ).hasMatch(s)) {
    return 'what time is it';
  }
  if (RegExp(
    r'^(?:quel temps fait il|quelle est la meteo|la meteo|'
    r'meteo)(?: a (.+))?$',
  ).hasMatch(s)) {
    final RegExpMatch m = RegExp(
      r'^(?:quel temps fait il|quelle est la meteo|la meteo|meteo)(?: a (.+))?$',
    ).firstMatch(s)!;
    final String place = (m.group(1) ?? '').trim();
    return place.isEmpty ? 'what is the weather' : 'weather in $place';
  }
  if (RegExp(
    r'^(?:quelle est la date|quel jour sommes nous|on est quel jour)$',
  ).hasMatch(s)) {
    return 'what is the date';
  }
  if (RegExp(
    r'^(?:quel est mon niveau de batter(?:ie|y)|combien de batter(?:ie|y)(?: il me reste| il reste| me reste)?|'
    r'quelle est ma batter(?:ie|y)|etat de la batter(?:ie|y)|'
    r'ma batter(?:ie|y))$',
  ).hasMatch(s)) {
    return 'battery';
  }

  // --- French commands
  RegExpMatch? m = RegExp(
    r'^(?:mets|met|regle|programme) (?:un |le )?minuteur(?: de| pour| d)? (.+)$',
  ).firstMatch(s);
  if (m != null) return 'set a timer for ${_duration(m.group(1)!)}';
  m = RegExp(r'^minuteur(?: de| pour)? (.+)$').firstMatch(s);
  if (m != null) return 'set a timer for ${_duration(m.group(1)!)}';

  m = RegExp(r'^(?:appelle|telephone a|telephone|appel) (.+)$').firstMatch(s);
  if (m != null) return 'call ${m.group(1)!.trim()}';
  m = RegExp(
    r'^(?:envoie|envoyer) (?:un |le )?(?:texto|sms|message) a (.+?)(?: disant (.+))?$',
  ).firstMatch(s);
  if (m != null) {
    final String body = (m.group(2) ?? '').trim();
    return body.isEmpty
        ? 'text ${m.group(1)!.trim()}'
        : 'text ${m.group(1)!.trim()} saying $body';
  }
  if (RegExp(
    r'^(?:allume|ouvre) (?:la |le )?(?:lampe torche|torche|lampe)$',
  ).hasMatch(s) ||
      RegExp(r'^(?:allume|active|active la) (?:la )?torche$').hasMatch(s)) {
    return 'turn on the flashlight';
  }
  if (RegExp(
    r'^(?:eteins|eteindre|ferme|coupe) (?:la |le )?(?:lampe torche|torche|lampe)$',
  ).hasMatch(s)) {
    return 'turn off the flashlight';
  }
  m = RegExp(r'^(?:ouvre|ouvrir|lance|lancer|demarre|demarrer) (.+)$')
      .firstMatch(s);
  if (m != null) {
    final String app = _canonicalApp(m.group(1)!.trim());
    if (app.isNotEmpty) return 'open $app';
  }
  if (RegExp(
    r'^(?:augmente|monte|augmenter|monter) (?:le |la )?volume$|'
    r'^volume plus fort$|^plus fort$',
  ).hasMatch(s)) {
    return 'volume up';
  }
  if (RegExp(
    r'^(?:baisse|baissez|diminue|baisser|diminuer) (?:le |la )?volume$|'
    r'^volume moins fort$|^moins fort$',
  ).hasMatch(s)) {
    return 'volume down';
  }
  if (RegExp(r'^(?:prends|prendre|fais) (?:une )?capture d ecran$|'
      r'^capture d ecran$').hasMatch(s)) {
    return 'take a screenshot';
  }
  m = RegExp(
    r'^(?:regle|regler|mets|met|programme) (?:un |le )?reveil(?: pour| a| sur)? (.+)$',
  ).firstMatch(s);
  if (m == null) {
    m = RegExp(r'^(?:reveille moi a|reveil a) (.+)$').firstMatch(s);
  }
  if (m != null) {
    final String time = _clockTime(m.group(1)!);
    if (time.isNotEmpty) return 'set an alarm for $time';
  }

  // --- German commands
  if (RegExp(
    r'^(?:wie spat ist es|wie viel uhr ist es|wie spat haben wir|'
    r'welche uhrzeit ist es|wie spät ist es)$',
  ).hasMatch(s)) {
    return 'what time is it';
  }
  m = RegExp(
    r'^(?:wie ist das wetter|wie wird das wetter|wetter) in (.+)$',
  ).firstMatch(s);
  if (m != null) return 'weather in ${m.group(1)!.trim()}';
  if (RegExp(r'^wie ist das wetter$|^wetter$').hasMatch(s)) {
    return 'what is the weather';
  }
  if (RegExp(
    r'^(?:wie ist der akkustand|wie hoch ist der akkustand|'
    r'wie viel akku(?: habe ich)?|akkustand|akku stand)$',
  ).hasMatch(s)) {
    return 'battery';
  }
  m = RegExp(
    r'^(?:stelle|stell|setze) (?:einen |den )?timer(?: auf| fur| fuer)? (.+)$',
  ).firstMatch(s);
  if (m == null) {
    final RegExpMatch? shortTimer = RegExp(
      r'^timer(?: auf| fur| fuer)? (.+)$',
    ).firstMatch(s);
    if (shortTimer != null &&
        RegExp(r'\d|minute|minuten|stunde|stunden|sekunde|sekunden')
            .hasMatch(shortTimer.group(1)!)) {
      m = shortTimer;
    }
  }
  if (m != null) return 'set a timer for ${_duration(m.group(1)!)}';
  m = RegExp(
    r'^(?:stelle|stell|setze) (?:einen |den )?wecker(?: auf| fur| fuer| um)? (.+)$',
  ).firstMatch(s);
  if (m == null) {
    m = RegExp(r'^wecker(?: auf| fur| fuer| um)? (.+)$').firstMatch(s);
  }
  if (m != null) {
    final String time = _clockTime(m.group(1)!);
    if (time.isNotEmpty) return 'set an alarm for $time';
  }
  if (RegExp(
    r'^(?:mach|schalte|dreh) (?:die |das )?(?:taschenlampe|lampe|licht) an$|'
    r'^(?:taschenlampe|lampe|licht) an$',
  ).hasMatch(s)) {
    return 'turn on the flashlight';
  }
  if (RegExp(
    r'^(?:mach|schalte|dreh) (?:die |das )?(?:taschenlampe|lampe|licht) aus$|'
    r'^(?:taschenlampe|lampe|licht) aus$',
  ).hasMatch(s)) {
    return 'turn off the flashlight';
  }
  m = RegExp(r'^(?:offne|oeffne|starte|starte app|öffne) (.+)$').firstMatch(s);
  if (m != null) {
    final String app = _canonicalApp(m.group(1)!.trim());
    if (app.isNotEmpty) return 'open $app';
  }
  if (RegExp(
    r'^(?:mach es lauter|mach lauter|erhohe die lautstarke|lauter|'
    r'mach den ton lauter)$',
  ).hasMatch(s)) {
    return 'volume up';
  }
  if (RegExp(
    r'^(?:mach es leiser|mach leiser|verringere die lautstarke|leiser|'
    r'mach den ton leiser)$',
  ).hasMatch(s)) {
    return 'volume down';
  }
  if (RegExp(r'^(?:mach|erstelle) (?:einen )?screenshot$|^screenshot machen$')
      .hasMatch(s)) {
    return 'take a screenshot';
  }
  if (RegExp(r'^(?:wie ist das datum|welches datum ist heute)$').hasMatch(s)) {
    return 'what is the date';
  }
  if (RegExp(r'^(?:welcher tag ist heute|was fur ein tag ist heute)$')
      .hasMatch(s)) {
    return 'what day is it';
  }

  // --- Arabic commands (after folding ة -> ه and أ -> ا)
  if (RegExp(r'^(?:كم الساعه|كم الساعه الان|ما الوقت|اي ساعه|كم الوقت)$')
      .hasMatch(s)) {
    return 'what time is it';
  }
  if (RegExp(
    r'^(?:ما هو التاريخ|ما التاريخ|ما التاريخ اليوم|ما تاريخ اليوم|'
    r'ما اليوم|كم التاريخ)$',
  ).hasMatch(s)) {
    return 'what is the date';
  }
  if (RegExp(r'^(?:اي يوم اليوم|ما هو اليوم|ما اليوم الحالي)$').hasMatch(s)) {
    return 'what day is it';
  }
  if (RegExp(
    r'^(?:ما هو الطقس|كيف الطقس|ما الطقس)(?: في (.+))?$',
  ).hasMatch(s)) {
    final RegExpMatch q = RegExp(
      r'^(?:ما هو الطقس|كيف الطقس|ما الطقس)(?: في (.+))?$',
    ).firstMatch(s)!;
    final String place = (q.group(1) ?? '').trim();
    return place.isEmpty ? 'what is the weather' : 'weather in $place';
  }
  if (RegExp(
    r'^(?:ما مستوي البطاريه|كم نسبه البطاريه|ما نسبه البطاريه|'
    r'حاله البطاريه|كم باقي من البطاريه|ما مستوي الشحن)$',
  ).hasMatch(s)) {
    return 'battery';
  }
  m = RegExp(
    r'^(?:اضبط|اضبطي|شغل|ضع|ابدا) (?:موقتا|موقت|المؤقت)'
    r'(?: لمده| لمدة| ل)? (.+)$',
  ).firstMatch(s);
  if (m == null) {
    m = RegExp(r'^موقت(?:ا)?(?: لمده| لمدة)? (.+)$').firstMatch(s);
  }
  if (m != null) return 'set a timer for ${_duration(m.group(1)!)}';
  m = RegExp(
    r'^(?:اضبط|اضبطي|ضع|نبهني|فعل) (?:منبها|منبه|المنبه)'
    r'(?: علي| عند)? (.+)$',
  ).firstMatch(s);
  if (m == null) {
    m = RegExp(r'^منبه(?: علي)? (.+)$').firstMatch(s);
  }
  if (m != null) {
    final String time = _clockTime(m.group(1)!);
    if (time.isNotEmpty) return 'set an alarm for $time';
  }
  if (RegExp(
    r'^(?:شغل|شغلي|اشعل|فعل|فتح) (?:الكشاف|الفلاش|كشاف الهاتف|المصباح)$',
  ).hasMatch(s)) {
    return 'turn on the flashlight';
  }
  if (RegExp(
    r'^(?:اطفي|اطفئ|اقفل|اغلق|اوقف) (?:الكشاف|الفلاش|كشاف الهاتف|المصباح)$',
  ).hasMatch(s)) {
    return 'turn off the flashlight';
  }
  m = RegExp(r'^(?:افتح|افتحي|شغل|شغلي) (.+)$').firstMatch(s);
  if (m != null) {
    final String app = _canonicalApp(m.group(1)!.trim());
    if (app.isNotEmpty) return 'open $app';
  }
  if (RegExp(r'^(?:ارفع الصوت|زود الصوت|علي الصوت|ارفع مستوي الصوت)$')
      .hasMatch(s)) {
    return 'volume up';
  }
  if (RegExp(r'^(?:اخفض الصوت|نقص الصوت|خفض الصوت|اخفض مستوي الصوت)$')
      .hasMatch(s)) {
    return 'volume down';
  }
  if (RegExp(r'^(?:خذ لقطه شاشه|التقط لقطه شاشه|لقطه شاشه)$').hasMatch(s)) {
    return 'take a screenshot';
  }

  // --- English shapes that share the same canonical commands (also handles
  // mixed input after the foreign filler words were stripped).
  if (RegExp(
    r'^(?:turn on|switch on|put on) the light$|^the light on$|^light on$',
  ).hasMatch(s)) {
    return 'turn on the flashlight';
  }
  if (RegExp(
    r'^(?:turn off|switch off|put off|turn out) the light$|^the light off$|^light off$|'
    r'^turn the light (?:on|off)$',
  ).hasMatch(s)) {
    // "turn the light on" is handled by the on rule above; this branch only
    // sees the off case after the first regex missed it.
    return s.endsWith('on') ? 'turn on the flashlight' : 'turn off the flashlight';
  }
  final RegExpMatch? lightOn = RegExp(
    r'^(?:turn|switch) (?:on )?the light on$|^turn the light on$',
  ).firstMatch(s);
  if (lightOn != null) return 'turn on the flashlight';

  // Only a stripped politeness/target phrase is returned as the command; text
  // that matched no rule is left byte-for-byte alone (numbers, names and
  // hyphens must survive).
  if (stripped != folded) return stripped;
  return null;
}

/// Canonical English command text for [input], or the input with command-word
/// spelling fixes when no foreign rule matches.
bool _hasArabicIndicDigits(String input) =>
    RegExp(r'[٠-٩۰-۹]').hasMatch(input);

/// Commands whose arguments can be a name or file name keep the digit script
/// the user spoke. Numeric commands (timer, alarm) still need the folded ASCII
/// digits their English parser understands.
bool _preservesArgumentDigits(String command) {
  for (final String prefix in const <String>[
    'open ',
    'call ',
    'text ',
    'weather in ',
    'get ',
    'fetch ',
    'send me ',
    'copy ',
  ]) {
    if (command.startsWith(prefix)) return true;
  }
  return false;
}

String _restoreDigitScript(String command, String original) {
  if (!_hasArabicIndicDigits(original) || !_preservesArgumentDigits(command)) {
    return command;
  }
  const String arabic = '٠١٢٣٤٥٦٧٨٩';
  final bool persian = RegExp(r'[۰-۹]').hasMatch(original) &&
      !RegExp(r'[٠-٩]').hasMatch(original);
  const String persianDigits = '۰۱۲۳۴۵۶۷۸۹';
  return command.replaceAllMapped(RegExp(r'[0-9]'), (Match m) {
    final int digit = m.group(0)!.codeUnitAt(0) - 48;
    return (persian ? persianDigits : arabic)[digit];
  });
}

String canonicalMultilingualCommand(String input) {
  // Hidden controls, bidi overrides and overlong lines are never mapped to a
  // command; returning empty keeps them away from every command matcher.
  if (input.length > 512 || hasHiddenChars(input)) return '';
  if (input.trim().isEmpty) return input;
  final String folded = _fold(input);
  final String repaired = _repairCommandTypos(folded);
  final String? mapped = _english(repaired);
  if (mapped != null) return _restoreDigitScript(mapped, input);
  // A spelling repair changes only command words; otherwise the original text
  // (case, names, phone numbers, hyphens) goes through untouched.
  if (repaired != folded) return repaired;
  return input;
}

String _canonicalApp(String raw) {
  var app = raw.trim();
  // Strip possessives/articles, then an optional app noun in any of the
  // supported languages: "ouvre l application WhatsApp", "öffne die App
  // Chrome", "افتح تطبيق واتساب". The English app name itself is kept.
  for (int i = 0; i < 3; i++) {
    final String before = app;
    app = app
        .replaceFirst(
          RegExp(
            r'^(?:mon|ma|mes|ton|ta|tes|le|la|les|l|un|une|mein|meine|'
            r'meinen|der|die|das|den|dem|ein|eine|einen)\s+',
          ),
          '',
        )
        .replaceFirst(
          RegExp(r'^(?:application|appli|app|programme|تطبيق|البرنامج|برنامج)\s+'),
          '',
        )
        .trim();
    if (app == before) break;
  }
  const Map<String, String> names = <String, String>{
    'appareil photo': 'camera',
    'calendrier': 'calendar',
    'agenda': 'calendar',
    'parametres': 'settings',
    'calculatrice': 'calculator',
    'galerie': 'gallery',
    'horloge': 'clock',
    'einstellungen': 'settings',
    'kalender': 'calendar',
    'rechner': 'calculator',
    'kamera': 'camera',
    'uhr': 'clock',
    'الاعدادات': 'settings',
    'التقويم': 'calendar',
    'الكاميرا': 'camera',
    'الاله الحاسبه': 'calculator',
    'الحاسبه': 'calculator',
    'الساعه': 'clock',
    'واتساب': 'whatsapp',
    'يوتيوب': 'youtube',
    'كروم': 'chrome',
    'كروم كاست': 'chrome',
    'تليجرام': 'telegram',
    'انستقرام': 'instagram',
    'انستغرام': 'instagram',
    'فيسبوك': 'facebook',
    'خرائط جوجل': 'maps',
    'الخرائط': 'maps',
    'الموسيقي': 'music',
    'الرسائل': 'messages',
  };
  final String lower = app.toLowerCase();
  return names[lower] ?? app;
}

String _duration(String raw) {
  var d = raw.trim();
  // French and German duration units become the English words the existing
  // duration parser already understands.
  d = d.replaceAll(RegExp(r'\bsecondes?\b'), 'seconds');
  d = d.replaceAll(RegExp(r'\bminutes?\b'), 'minutes');
  d = d.replaceAll(RegExp(r'\bheures?\b'), 'hours');
  d = d.replaceAll(RegExp(r'\bsekunden?\b'), 'seconds');
  d = d.replaceAll(RegExp(r'\bminuten?\b'), 'minutes');
  d = d.replaceAll(RegExp(r'\bstunden?\b'), 'hours');
  d = d.replaceAll(RegExp(r'(?:^|\s)(?:دقائق|دقايق|دقيقه|دقيقتين)(?=\s|$)'), ' minutes');
  d = d.replaceAll(RegExp(r'(?:^|\s)(?:ساعات|ساعه)(?=\s|$)'), ' hours');
  d = d.replaceAll(RegExp(r'(?:^|\s)(?:ثواني|ثوان|ثانيه)(?=\s|$)'), ' seconds');
  // "une demi-heure" is 30 minutes; "une heure" is 1 hour.
  d = d.replaceAll(RegExp(r'\bune demi heure\b'), '30 minutes');
  d = d.replaceAll(RegExp(r'\bune heure\b'), '1 hour');
  d = d.replaceAll(RegExp(r'\bun quart d heure\b'), '15 minutes');
  d = d.replaceAll(RegExp(r'\beine halbe stunde\b'), '30 minutes');
  d = d.replaceAll(RegExp(r'\beine stunde\b'), '1 hour');
  d = d.replaceAll(RegExp(r'نصف ساعه'), '30 minutes');
  d = d.replaceAll(RegExp(r'(?:^|\s)ساعه(?=\s|$)'), ' 1 hour');
  return d.trim();
}

String _clockTime(String raw) {
  var t = raw.trim();
  // French "7h", "7h30", German "7 uhr", Arabic "7 صباحا / 7 مساء".
  bool pm = false;
  bool am = false;
  if (RegExp(r'\b(?:du soir|apres midi|soir)\b').hasMatch(t) ||
      RegExp(r'\b(?:abends|nachmittags|pm)\b').hasMatch(t) ||
      RegExp(r'(?:^|\s)(?:مساء|مساءا|ليلا|العصر)(?=\s|$)').hasMatch(t)) {
    pm = true;
  }
  if (RegExp(r'\b(?:du matin|matin)\b').hasMatch(t) ||
      RegExp(r'\b(?:morgens|vormittags|frueh|am)\b').hasMatch(t) ||
      RegExp(r'(?:^|\s)(?:صباحا|الصباح|فجرا)(?=\s|$)').hasMatch(t)) {
    am = true;
  }
  t = t
      .replaceAll(RegExp(r'\b(?:du matin|du soir|apres midi|matin|soir)\b'), '')
      .replaceAll(RegExp(r'\b(?:morgens|vormittags|nachmittags|abends|uhr|frueh)\b'), '')
      .replaceAll(RegExp(r'(?:^|\s)(?:صباحا|مساء|مساءا|ليلا|الصباح|العصر|فجرا)(?=\s|$)'), ' ')
      .replaceAll(RegExp(r'(?:^|\s)(?:الساعه|عند|علي)(?=\s|$)'), ' ')
      .trim();
  final RegExpMatch? hm = RegExp(r'^(\d{1,2})\s*(?:h|:| heure| heures| uhr)?\s*(\d{2})?$')
      .firstMatch(t);
  if (hm == null) return '';
  int hour = int.parse(hm.group(1)!);
  final int minute = int.tryParse(hm.group(2) ?? '0') ?? 0;
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return '';
  if (pm && hour < 12) hour += 12;
  if (am && hour == 12) hour = 0;
  return '$hour:${minute.toString().padLeft(2, '0')}';
}
