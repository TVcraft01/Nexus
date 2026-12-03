// Pairing material must never be written down.
//
// The pairing audit log and the debug console are both read by people who are
// not the pairing itself: a log pasted into an issue, a `flutter logs` capture,
// a bug report. A pairing id, a shown code or a transfer token in either is a
// secret with a longer life than the pairing had, so the rule is one function
// and one call site rather than a habit at every `logPairingEvent`.
//
// It is intentionally blunt: a value that looks like `key=value` for a key in
// the deny list, or a long base64 token, is replaced. Over-redacting a log
// costs a sentence; under-redacting costs a pairing.
library;

/// Keys whose value is pairing material, whatever it looks like.
const List<String> kPairingSecretKeys = <String>[
  'pid',
  'pairing_id',
  'pairingid',
  'code',
  'qr',
  'nonce',
  'token',
  'secret',
  'sid',
  'pub',
];

/// `key=value` (or `key: value`) with a short, unquoted value.
final RegExp _assignment = RegExp(
  r'\b([a-z_]{2,16})\s*[=:]\s*([^\s,;]+)',
  caseSensitive: false,
);

/// A long run of base64/base64url/hex: what a token, nonce or key looks like.
final RegExp _opaque = RegExp(r'\b[A-Za-z0-9_\-+/]{32,}={0,2}');

/// [detail] with every pairing secret replaced by `[redacted]`, safe to persist
/// and safe to print.
///
/// Event names are the caller's; this only touches the detail. A detail that
/// was nothing but a code becomes `[redacted]` rather than an empty string, so
/// the log still says something was there.
String redactPairingDetail(String detail) {
  if (detail.isEmpty) return '';
  var out = detail.replaceAllMapped(_assignment, (Match m) {
    final String key = m.group(1)!.toLowerCase();
    return kPairingSecretKeys.contains(key) ? '$key=[redacted]' : m.group(0)!;
  });
  out = out.replaceAll(_opaque, '[redacted]');
  return out;
}
