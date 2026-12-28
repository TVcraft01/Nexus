// Display order for mixed right-to-left and left-to-right text.
//
// Arabic text with an English number, Latin word or file path
// ("افتح Chrome الساعة 7", "/home/user/report-١٢٣.pdf") needs the Latin,
// number and path runs to keep their own left-to-right order inside the
// right-to-left line. Unicode directional isolates do this without changing
// the stored text: each such run is wrapped in LRI ... PDI at paint time.
// Bidi overrides and zero-width controls from untrusted text are removed
// first so they can never reorder the rest of the line.
library;

const String _lri = '\u2066';
const String _pdi = '\u2069';

bool _isArabic(int rune) =>
    (rune >= 0x0600 && rune <= 0x06ff) ||
    (rune >= 0x0750 && rune <= 0x077f) ||
    (rune >= 0x08a0 && rune <= 0x08ff) ||
    (rune >= 0xfb50 && rune <= 0xfdff) ||
    (rune >= 0xfe70 && rune <= 0xfeff);

/// Bidi marks/overrides, isolates and zero-width characters that can flip or
/// hide display order. Line breaks are kept; every other control is removed.
bool _isBidiControl(int r) =>
    r == 0x061c ||
    (r >= 0x200b && r <= 0x200f) ||
    (r >= 0x202a && r <= 0x202e) ||
    (r >= 0x2060 && r <= 0x206f) ||
    r == 0xfeff;

bool _isLatinOrDigit(int rune) =>
    (rune >= 0x30 && rune <= 0x39) ||
    (rune >= 0x41 && rune <= 0x5a) ||
    (rune >= 0x61 && rune <= 0x7a) ||
    // Latin-1 letters (é, à, ß ...) and Latin Extended-A/B (œ, ł ...).
    (rune >= 0x00c0 && rune <= 0x024f) ||
    // Arabic-Indic and Persian digits belong to an LTR file name too.
    (rune >= 0x0660 && rune <= 0x0669) ||
    (rune >= 0x06f0 && rune <= 0x06f9);

/// Characters that can sit inside an LTR file path or label next to letters.
bool _isRunChar(int r) =>
    _isLatinOrDigit(r) ||
    r == 0x23 || // #
    r == 0x2f || // /
    r == 0x5c || // \
    r == 0x40 || // @
    r == 0x2e || // .
    r == 0x5f || // _
    r == 0x2d || // -
    r == 0x3a || // :
    r == 0x7e || // ~
    r == 0x3f || // ?
    r == 0x3d || // =
    r == 0x26 || // &
    r == 0x25 || // %
    r == 0x2b || // +
    r == 0x2c || // ,
    r == 0x3b || // ;
    r == 0x27 || // '
    r == 0x22 || // "
    r == 0x28 || // (
    r == 0x29 || // )
    r == 0x5b || // [
    r == 0x5d || // ]
    r == 0x7b || // {
    r == 0x7d; // }

/// [text] with bidi marks, isolates, overrides and zero-width controls removed,
/// leaving the stored characters untouched. Use this for copy, selection and
/// speech so display-only isolates never leak into what the user keeps.
String stripBidiControls(String text) {
  if (text.isEmpty) return text;
  return String.fromCharCodes(text.runes.where((int r) => !_isBidiControl(r)));
}

/// Wraps Latin, digit and file-path runs in left-to-right isolates when [text]
/// has Arabic. Text without Arabic, or without any such run, is returned
/// unchanged apart from removed bidi/zero-width controls.
String formatMixedDirection(String text) {
  if (text.isEmpty) return text;
  final String clean = stripBidiControls(text);
  if (clean.isEmpty) return clean;
  final bool hasArabic = clean.runes.any(_isArabic);
  if (!hasArabic) return clean;
  final bool hasLtr = clean.runes.any(_isLatinOrDigit);
  if (!hasLtr) return clean;

  final List<int> runes = clean.runes.toList();
  final StringBuffer out = StringBuffer();
  var i = 0;
  while (i < runes.length) {
    if (_isRunChar(runes[i])) {
      int j = i;
      int lastGood = i;
      bool runHasLtr = false;
      while (j < runes.length) {
        final int r = runes[j];
        if (_isRunChar(r)) {
          if (_isLatinOrDigit(r)) runHasLtr = true;
          j++;
          lastGood = j;
          continue;
        }
        if (r == 0x20) {
          // Include a space only when the next run token also has a
          // Latin/digit, so "Chrome 7:30" stays one run and a trailing space
          // stays in the RTL text.
          int k = j;
          while (k < runes.length && runes[k] == 0x20) {
            k++;
          }
          if (k >= runes.length || !_isRunChar(runes[k])) break;
          int t = k;
          bool nextHasLtr = false;
          while (t < runes.length && _isRunChar(runes[t])) {
            if (_isLatinOrDigit(runes[t])) nextHasLtr = true;
            t++;
          }
          if (!nextHasLtr) break;
          j = k;
          continue;
        }
        break;
      }
      if (runHasLtr && lastGood > i) {
        out.write(_lri);
        out.write(String.fromCharCodes(runes.sublist(i, lastGood)));
        out.write(_pdi);
        i = lastGood;
      } else {
        out.writeCharCode(runes[i]);
        i++;
      }
    } else {
      out.writeCharCode(runes[i]);
      i++;
    }
  }
  return out.toString();
}
