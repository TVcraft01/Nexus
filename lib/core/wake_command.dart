// What the user says right after the wake word, when it is a desktop command.
//
// The PC app's command_router.rs owns the same small grammar for typed input
// (scroll up/down, open <app>, click <text>, find <text>, stop/cancel). This is
// the phone's copy of just that parser: same words, same strictness, so the
// phone never sends the PC something the PC would treat as chat. Anything that
// does not parse here stays an ordinary Nexus chat message and never reaches
// the desktop router.

/// One desktop command the wake word phrase matched.
enum WakeCommandKind { scrollUp, scrollDown, open, click, find, stop }

class WakeCommand {
  const WakeCommand(this.kind, [this.arg = '']);

  final WakeCommandKind kind;

  /// App name for [WakeCommandKind.open], label for click/find, empty else.
  final String arg;

  /// The canonical line the PC's router understands, sent over the control
  /// path as-is.
  String get text => switch (kind) {
    WakeCommandKind.scrollUp => 'scroll up',
    WakeCommandKind.scrollDown => 'scroll down',
    WakeCommandKind.open => 'open $arg',
    WakeCommandKind.click => 'click $arg',
    WakeCommandKind.find => 'find $arg',
    WakeCommandKind.stop => 'stop',
  };
}

/// Reads a spoken transcript as one of the small desktop commands, or null
/// when it is anything else (which then goes to the normal Nexus chat).
///
/// The recognizer writes punctuation and casing of its own, and may catch the
/// wake word a second time, so those are tidied first. The grammar itself is
/// deliberately the PC router's: a plain sentence like "what is the weather"
/// or "stop the music" is not a command.
WakeCommand? parseWakeCommand(String heard) {
  String s = heard.trim();
  if (s.isEmpty) return null;
  // Punctuation the recognizer adds at the end ("scroll down.").
  s = s.replaceAll(RegExp(r'[.,!?;:]+$'), '').trim();
  s = s.replaceAll(RegExp(r'\s+'), ' ');
  if (s.isEmpty) return null;
  String lower = s.toLowerCase();
  // The wake word caught again in the same utterance ("Nexus scroll down").
  for (final String prefix in const <String>['hey nexus ', 'nexus ']) {
    if (lower.startsWith(prefix)) {
      s = s.substring(prefix.length).trim();
      lower = s.toLowerCase();
      break;
    }
  }
  // A polite word around the command ("scroll down please", "please stop").
  if (lower.startsWith('please ')) {
    s = s.substring('please '.length).trim();
    lower = s.toLowerCase();
  }
  if (lower.endsWith(' please')) {
    s = s.substring(0, s.length - ' please'.length).trim();
    lower = s.toLowerCase();
  }
  if (s.isEmpty) return null;

  final int space = s.indexOf(' ');
  final String first = (space < 0 ? s : s.substring(0, space)).toLowerCase();
  final String rest = space < 0 ? '' : s.substring(space + 1).trim();
  final String restLower = rest.toLowerCase();

  switch (first) {
    case 'stop':
    case 'cancel':
      if (restLower.isEmpty ||
          restLower == 'now' ||
          restLower == 'action' ||
          restLower == 'it') {
        return const WakeCommand(WakeCommandKind.stop);
      }
      return null;
    case 'scroll':
      if (restLower == 'up') return const WakeCommand(WakeCommandKind.scrollUp);
      if (restLower == 'down') {
        return const WakeCommand(WakeCommandKind.scrollDown);
      }
      return null;
    case 'open':
      return rest.isEmpty ? null : WakeCommand(WakeCommandKind.open, rest);
    case 'click':
      return rest.isEmpty ? null : WakeCommand(WakeCommandKind.click, rest);
    case 'find':
      return rest.isEmpty ? null : WakeCommand(WakeCommandKind.find, rest);
  }
  return null;
}
