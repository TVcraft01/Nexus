// Typing fast means typing wrong. These tests pin the word-level edit distance
// the typo fix rests on: a swapped pair is two edits, a missing letter is one,
// and a word that is not close at all must never be offered as a guess.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/word_match.dart';

void main() {
  group('word distance', () {
    test('the same word in another case is no distance at all', () {
      expect(wordDistance('Spotify', 'spotify'), 0);
    });

    test('one missing letter is one edit', () {
      expect(wordDistance('spotfy', 'spotify'), 1);
      expect(wordDistance('musif', 'musify'), 1);
    });

    test('two letters swapped count as two edits', () {
      expect(wordDistance('opne', 'open'), 2);
    });

    test('an unrelated word is far away', () {
      expect(wordDistance('zebra', 'spotify'), greaterThan(3));
    });
  });

  group('how much a typo may be off', () {
    test('two letters is too short to guess', () {
      expect(typoTolerance('tv'), 0);
    });

    test('a short word moves by one letter', () {
      expect(typoTolerance('app'), 1);
      expect(typoTolerance('open'), 1);
    });

    test('a long word moves by two', () {
      expect(typoTolerance('spotify'), 2);
    });
  });

  group('closest word', () {
    const names = ['Pulse', 'Spotify', 'Musify', 'Calculator'];

    test('an exact name wins, whatever the case', () {
      expect(closestWord('spotify', names), 'Spotify');
      expect(closestWord('PULSE', names), 'Pulse');
    });

    test('a typo finds the name it meant', () {
      expect(closestWord('musif', names), 'Musify');
      expect(closestWord('spotfy', names), 'Spotify');
      expect(closestWord('calcualtor', names), 'Calculator');
    });

    test('nothing close means no guess', () {
      expect(closestWord('zebra', names), isNull);
      expect(closestWord('video', names), isNull);
    });

    test('the distance is reported alongside the guess', () {
      expect(closestWordWithDistance('musif', names), ('Musify', 1));
      expect(closestWordWithDistance('pulse', names), ('Pulse', 0));
    });
  });
}
