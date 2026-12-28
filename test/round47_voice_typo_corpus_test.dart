// Round 47: a corpus of realistic misspellings and short spoken forms.
// Each case runs the exact spoken routing path (planSpokenCommand) and lands
// on the right phone action, or says "I didn't get that." when too far off.
// No case may pick a different phone or PC action.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/voice_command_router.dart';

void main() {
  const Map<String, (String, Map<String, Object?>)> actions =
      <String, (String, Map<String, Object?>)>{
        // Volume
        'volum up': ('set_volume', <String, Object?>{'mode': 'up'}),
        'volumn up': ('set_volume', <String, Object?>{'mode': 'up'}),
        'volume upp': ('set_volume', <String, Object?>{'mode': 'up'}),
        'valume up': ('set_volume', <String, Object?>{'mode': 'up'}),
        'vol up': ('set_volume', <String, Object?>{'mode': 'up'}),
        'volum down': ('set_volume', <String, Object?>{'mode': 'down'}),
        'volumn down': ('set_volume', <String, Object?>{'mode': 'down'}),
        'vol down': ('set_volume', <String, Object?>{'mode': 'down'}),
        'volume downn': ('set_volume', <String, Object?>{'mode': 'down'}),
        // Torch / light
        'turn on the lite': ('set_flashlight', <String, Object?>{'state': 'on'}),
        'turn on the light': ('set_flashlight', <String, Object?>{'state': 'on'}),
        'turn off the lite': ('set_flashlight', <String, Object?>{'state': 'off'}),
        'turn on the flashlite': (
          'set_flashlight',
          <String, Object?>{'state': 'on'},
        ),
        'flashlite on': ('set_flashlight', <String, Object?>{'state': 'on'}),
        'flashlite off': ('set_flashlight', <String, Object?>{'state': 'off'}),
        'torch on': ('set_flashlight', <String, Object?>{'state': 'on'}),
        'torch off': ('set_flashlight', <String, Object?>{'state': 'off'}),
        'torche on': ('set_flashlight', <String, Object?>{'state': 'on'}),
        'torche off': ('set_flashlight', <String, Object?>{'state': 'off'}),
        'flash lite': ('set_flashlight', <String, Object?>{'state': 'toggle'}),
        'flesh light': ('set_flashlight', <String, Object?>{'state': 'toggle'}),
        // Time / date
        'waht time is it': ('get_time', <String, Object?>{}),
        'what tim is it': ('get_time', <String, Object?>{}),
        'wat time is it': ('get_time', <String, Object?>{}),
        'waht day is it': ('get_time', <String, Object?>{}),
        'what is the dat': ('get_time', <String, Object?>{}),
        'whats the date': ('get_time', <String, Object?>{}),
        // Music
        'play musc': ('play_music', <String, Object?>{}),
        'play musick': ('play_music', <String, Object?>{}),
        'play some musc': ('play_music', <String, Object?>{}),
        'pause musc': ('pause_music', <String, Object?>{}),
        'paus music': ('pause_music', <String, Object?>{}),
        'next trak': ('next_song', <String, Object?>{}),
        'nex song': ('next_song', <String, Object?>{}),
        'skip the trak': ('next_song', <String, Object?>{}),
        'prev song': ('previous_song', <String, Object?>{}),
        'previus song': ('previous_song', <String, Object?>{}),
        'restart this trak': ('restart_song', <String, Object?>{}),
        'restart songg': ('restart_song', <String, Object?>{}),
        // Screenshot
        'take a screensot': ('screenshot', <String, Object?>{}),
        'take a screenshoot': ('screenshot', <String, Object?>{}),
        'screnshot': ('screenshot', <String, Object?>{}),
        'take screenshot': ('screenshot', <String, Object?>{}),
        // Timer (countdown, seconds only)
        'set a timr for five minutes': (
          'set_timer',
          <String, Object?>{'seconds': 300},
        ),
        'set a timer for fiv minutes': (
          'set_timer',
          <String, Object?>{'seconds': 300},
        ),
        'sett a timer for five minutes': (
          'set_timer',
          <String, Object?>{'seconds': 300},
        ),
        'set timer for five minutes': (
          'set_timer',
          <String, Object?>{'seconds': 300},
        ),
        'set a timer for 5 minutes': (
          'set_timer',
          <String, Object?>{'seconds': 300},
        ),
        // Alarm (clock time, hour/minute only)
        'set an alrm for seven': (
          'set_alarm',
          <String, Object?>{'hour': 7, 'minute': 0},
        ),
        'set an alarm for sevven': (
          'set_alarm',
          <String, Object?>{'hour': 7, 'minute': 0},
        ),
        'set a alarm for seven': (
          'set_alarm',
          <String, Object?>{'hour': 7, 'minute': 0},
        ),
        'set an alarm for 7': (
          'set_alarm',
          <String, Object?>{'hour': 7, 'minute': 0},
        ),
        // Battery
        'battery levl': ('get_battery_level', <String, Object?>{}),
        'what is my batterie': ('get_battery_level', <String, Object?>{}),
        'batterie level': ('get_battery_level', <String, Object?>{}),
      };

  test('corpus has at least 40 realistic misspellings and short forms', () {
    expect(actions.length, greaterThanOrEqualTo(40));
  });

  test('every corpus phrase lands on the right phone action', () {
    for (final MapEntry<String, (String, Map<String, Object?>)> entry
        in actions.entries) {
      final SpokenCommandPlan plan = planSpokenCommand(entry.key);
      expect(plan.target, SpokenTarget.phone, reason: entry.key);
      expect(plan.phoneCall?.action, entry.value.$1, reason: entry.key);
      expect(plan.phoneCall?.args, entry.value.$2, reason: entry.key);
      expect(plan.pcText, isNull, reason: 'must not touch the PC: ${entry.key}');
    }
  });

  test('too far off command-like phrases say I did not get that', () {
    for (final String phrase in <String>[
      'volum blorptastic',
      'turn on the qqqzzz',
      'play zzzqqq',
      'set the quux to ninety nine',
      'send florb to nobody',
    ]) {
      final SpokenCommandPlan plan = planSpokenCommand(phrase);
      expect(plan.target, SpokenTarget.notice, reason: phrase);
      expect(plan.noticeLine, "I didn't get that.", reason: phrase);
      expect(plan.phoneCall, isNull, reason: phrase);
      expect(plan.pcText, isNull, reason: phrase);
    }
  });

  test('ordinary conversation still goes to chat, not a guess', () {
    for (final String phrase in <String>[
      'what is the weather',
      'how are you today',
      'tell me a story about a robot',
    ]) {
      final SpokenCommandPlan plan = planSpokenCommand(phrase);
      expect(plan.target, SpokenTarget.chat, reason: phrase);
    }
  });
}
