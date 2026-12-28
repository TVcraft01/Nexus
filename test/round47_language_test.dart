// Round 47: French, German and Arabic phone commands, mixed-language input,
// and Arabic right-to-left display with Latin words and English digits.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart' show AgentActions;
import 'package:nexus/core/bidi_text.dart';
import 'package:nexus/core/command_interpreter.dart';

void main() {
  const CommandInterpreter interpreter = CommandInterpreter();

  InterpretResult matched(String input, String reason) {
    final InterpretResult result = interpreter.interpret(input);
    expect(result.outcome, InterpretOutcome.matched, reason: '$reason: $input');
    return result;
  }

  test('French sentences the phone could not handle now match', () {
    final List<(String, String, Map<String, Object?>)> cases =
        <(String, String, Map<String, Object?>)>[
          (
            'quelle heure est-il',
            AgentActions.timeGet,
            <String, Object?>{},
          ),
          (
            'mets un minuteur de 5 minutes',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          ('appelle maman', AgentActions.callPlace, <String, Object?>{
            'contact': 'maman',
          }),
          (
            'envoie un texto a maman',
            AgentActions.messageSend,
            <String, Object?>{'contact': 'maman'},
          ),
          (
            'quel temps fait-il a paris',
            AgentActions.weatherGet,
            <String, Object?>{'place': 'paris'},
          ),
          (
            'allume la lampe torche',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'on'},
          ),
          (
            'eteins la lampe torche',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'off'},
          ),
          (
            'quel est mon niveau de batterie',
            AgentActions.batteryGet,
            <String, Object?>{},
          ),
          (
            'ouvre whatsapp',
            AgentActions.appOpen,
            <String, Object?>{'query': 'whatsapp'},
          ),
          (
            'augmente le volume',
            AgentActions.volumeSet,
            <String, Object?>{'mode': 'up'},
          ),
          (
            'prends une capture d ecran',
            AgentActions.screenshot,
            <String, Object?>{},
          ),
        ];
    for (final (String said, String action, Map<String, Object?> args)
        in cases) {
      final InterpretResult result = matched(said, 'French');
      expect(result.command?.action, action, reason: said);
      for (final MapEntry<String, Object?> entry in args.entries) {
        expect(result.command?.arguments[entry.key], entry.value, reason: said);
      }
    }
  });

  test('German sentences the phone could not handle now match', () {
    final List<(String, String, Map<String, Object?>)> cases =
        <(String, String, Map<String, Object?>)>[
          ('wie spät ist es', AgentActions.timeGet, <String, Object?>{}),
          (
            'stelle einen Timer für 5 Minuten',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          (
            'stelle einen Wecker auf 7 Uhr',
            AgentActions.alarmSet,
            <String, Object?>{'hour': 7, 'minute': 0},
          ),
          (
            'mach die Taschenlampe an',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'on'},
          ),
          (
            'mach die Taschenlampe aus',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'off'},
          ),
          (
            'wie ist der Akkustand',
            AgentActions.batteryGet,
            <String, Object?>{},
          ),
          (
            'wie ist das Wetter in Berlin',
            AgentActions.weatherGet,
            <String, Object?>{'place': 'berlin'},
          ),
          (
            'öffne Einstellungen',
            AgentActions.appOpen,
            <String, Object?>{'query': 'settings'},
          ),
          (
            'mach es lauter',
            AgentActions.volumeSet,
            <String, Object?>{'mode': 'up'},
          ),
          (
            'mach einen Screenshot',
            AgentActions.screenshot,
            <String, Object?>{},
          ),
        ];
    for (final (String said, String action, Map<String, Object?> args)
        in cases) {
      final InterpretResult result = matched(said, 'German');
      expect(result.command?.action, action, reason: said);
      for (final MapEntry<String, Object?> entry in args.entries) {
        expect(result.command?.arguments[entry.key], entry.value, reason: said);
      }
    }
  });

  test('Arabic sentences and Arabic-Indic digits now match', () {
    final List<(String, String, Map<String, Object?>)> cases =
        <(String, String, Map<String, Object?>)>[
          ('كم الساعة', AgentActions.timeGet, <String, Object?>{}),
          (
            'ما هو التاريخ',
            AgentActions.timeGet,
            <String, Object?>{},
          ),
          (
            'اضبط مؤقتا لمدة 5 دقائق',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          (
            'اضبط مؤقتا لمدة ٥ دقائق',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          (
            'اضبط منبها على الساعة 7 صباحا',
            AgentActions.alarmSet,
            <String, Object?>{'hour': 7, 'minute': 0},
          ),
          (
            'اضبط منبها على الساعة ٧ صباحا',
            AgentActions.alarmSet,
            <String, Object?>{'hour': 7, 'minute': 0},
          ),
          (
            'شغل الكشاف',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'on'},
          ),
          (
            'اطفي الكشاف',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'off'},
          ),
          (
            'ما مستوى البطارية',
            AgentActions.batteryGet,
            <String, Object?>{},
          ),
          (
            'ما هو الطقس في باريس',
            AgentActions.weatherGet,
            <String, Object?>{'place': 'باريس'},
          ),
          (
            'افتح واتساب',
            AgentActions.appOpen,
            <String, Object?>{'query': 'whatsapp'},
          ),
          (
            'اخفض الصوت',
            AgentActions.volumeSet,
            <String, Object?>{'mode': 'down'},
          ),
          (
            'خذ لقطة شاشة',
            AgentActions.screenshot,
            <String, Object?>{},
          ),
        ];
    for (final (String said, String action, Map<String, Object?> args)
        in cases) {
      final InterpretResult result = matched(said, 'Arabic');
      expect(result.command?.action, action, reason: said);
      for (final MapEntry<String, Object?> entry in args.entries) {
        expect(result.command?.arguments[entry.key], entry.value, reason: said);
      }
    }
  });

  test('mixed-language input is handled like one command', () {
    final List<(String, String, Map<String, Object?>)> cases =
        <(String, String, Map<String, Object?>)>[
          (
            'quelle heure est-il please',
            AgentActions.timeGet,
            <String, Object?>{},
          ),
          (
            'mets un minuteur de 5 minutes please',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          (
            'set a timer for 5 minutes من فضلك',
            AgentActions.timerSet,
            <String, Object?>{'seconds': 300},
          ),
          (
            'turn on the lite bitte',
            AgentActions.flashlightToggle,
            <String, Object?>{'state': 'on'},
          ),
          (
            'volume up من فضلك',
            AgentActions.volumeSet,
            <String, Object?>{'mode': 'up'},
          ),
          (
            'wie spät ist es please',
            AgentActions.timeGet,
            <String, Object?>{},
          ),
          (
            'open WhatsApp auf dem Handy',
            AgentActions.appOpen,
            <String, Object?>{'query': 'whatsapp'},
          ),
        ];
    for (final (String said, String action, Map<String, Object?> args)
        in cases) {
      final InterpretResult result = matched(said, 'mixed');
      expect(result.command?.action, action, reason: said);
      for (final MapEntry<String, Object?> entry in args.entries) {
        expect(result.command?.arguments[entry.key], entry.value, reason: said);
      }
    }
  });

  test('Arabic RTL text with Latin and digits isolates each LTR run in order', () {
    const String mixed = 'افتح Chrome الساعة 7';
    final String shown = formatMixedDirection(mixed);
    expect(shown, contains('\u2066Chrome\u2069'));
    expect(shown, contains('\u20667\u2069'));
    // Removing the isolates gives back the exact stored text.
    expect(shown.replaceAll('\u2066', '').replaceAll('\u2069', ''), mixed);
    // The visual run order is still Chrome before the digit, Arabic between.
    final int chromeAt = shown.indexOf('Chrome');
    final int digitAt = shown.indexOf('7');
    expect(chromeAt, lessThan(digitAt));
    // Pure English or pure Arabic text is untouched.
    expect(formatMixedDirection('open Chrome'), 'open Chrome');
    expect(formatMixedDirection('كم الساعة'), 'كم الساعة');
  });

  test('Arabic mixed reply isolates more than one Latin/number run', () {
    const String mixed = 'تم فتح WhatsApp الساعة 7:30 صباحا';
    final String shown = formatMixedDirection(mixed);
    expect(shown, contains('\u2066WhatsApp\u2069'));
    expect(shown, contains('\u20667:30\u2069'));
    expect(shown.replaceAll('\u2066', '').replaceAll('\u2069', ''), mixed);
  });
}
