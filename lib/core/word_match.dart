/// Word-shaped matching for typed and spoken input.
///
/// The user types fast and makes typos, so a phrase that misses by one or two
/// letters must not be answered with "I don't understand". Everything here
/// works on lowercased words and reports the closest candidate, smallest
/// distance first.
library;

/// Classic Levenshtein distance between two lowercased words.
///
/// Two rolling rows, so a long word pair costs 2n integers rather than n*m.
int wordDistance(String a, String b) {
  final left = a.toLowerCase().trim();
  final right = b.toLowerCase().trim();
  if (left == right) return 0;
  if (left.isEmpty) return right.length;
  if (right.isEmpty) return left.length;
  var prev = List<int>.generate(right.length + 1, (i) => i);
  for (var i = 1; i <= left.length; i++) {
    final curr = List<int>.filled(right.length + 1, 0)..[0] = i;
    for (var j = 1; j <= right.length; j++) {
      final cost = left.codeUnitAt(i - 1) == right.codeUnitAt(j - 1) ? 0 : 1;
      final deletion = curr[j - 1] + 1;
      final insertion = prev[j] + 1;
      final substitution = prev[j - 1] + cost;
      var best = deletion < insertion ? deletion : insertion;
      if (substitution < best) best = substitution;
      curr[j] = best;
    }
    prev = curr;
  }
  return prev[right.length];
}

/// How many edits a word of this length may be away and still count as the
/// same word. One edit for a short word, two from six letters up.
///
/// Guessing is deliberately conservative: "cat" is not a typo of "car" worth
/// acting on, while "spotfy" is obviously "spotify".
int typoTolerance(String word) {
  final length = word.trim().length;
  if (length < 3) return 0;
  if (length < 6) return 1;
  return 2;
}

/// The candidate closest to [input], or null when nothing is close enough.
///
/// [words] are the spellings to consider; [normalize] maps a candidate to the
/// form compared against (labels with spaces, package ids, and so on). An
/// exact match, ignoring case, always wins. Otherwise the smallest distance
/// wins, and a tie goes to the candidate that came first.
String? closestWord(
  String input,
  Iterable<String> words, {
  int? maxDistance,
}) {
  final wanted = input.toLowerCase().trim();
  if (wanted.isEmpty) return null;
  final allowed = maxDistance ?? typoTolerance(wanted);
  final found = closestWordWithDistance(input, words, maxDistance: allowed);
  return found?.$1;
}

/// Same as [closestWord], but reports the distance too, which a caller shows
/// when it wants the user to know how far the guess is.
(String, int)? closestWordWithDistance(
  String input,
  Iterable<String> words, {
  int? maxDistance,
}) {
  final wanted = input.toLowerCase().trim();
  if (wanted.isEmpty) return null;
  final allowed = maxDistance ?? typoTolerance(wanted);
  String? best;
  var bestDistance = allowed + 1;
  for (final candidate in words) {
    final form = candidate.toLowerCase().trim();
    if (form.isEmpty) continue;
    if (form == wanted) return (candidate, 0);
    final distance = wordDistance(wanted, form);
    if (distance < bestDistance) {
      bestDistance = distance;
      best = candidate;
    }
  }
  if (best == null || bestDistance > allowed) return null;
  return (best, bestDistance);
}
