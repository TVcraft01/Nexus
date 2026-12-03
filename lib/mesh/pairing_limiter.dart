// How often a stranger may make this device do pairing work.
//
// A pairing frame that arrives from an unknown peer costs key derivations and
// decryptions, and there is no proof to check before the work is spent — that
// is the shape of the attack: flood `_tryPairingFrame` from anywhere on the
// network and each frame is a PBKDF attempt. The defence is not a better
// check, it is a budget: a small number of attempts per source address, a
// larger number across all sources, and a cooldown that makes the next attempt
// wait rather than queue.
//
// Deliberately a plain object with an injectable clock: the limits are a
// policy that has to be testable without sleeping, and the mesh should not
// carry a second notion of time.
library;

/// Small sliding-window limiter for incoming pairing attempts.
///
/// [perIpLimit] attempts are allowed per [perIpWindow]; the attempt that goes
/// over spends [cooldown] of silence for that address. [globalLimit] caps the
/// work from every address together, so a botnet with many source addresses
/// still cannot make this device derive keys without bound.
class PairingAttemptLimiter {
  PairingAttemptLimiter({
    this.perIpLimit = 6,
    this.perIpWindow = const Duration(seconds: 60),
    this.globalLimit = 40,
    this.globalWindow = const Duration(seconds: 60),
    this.cooldown = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final int perIpLimit;
  final Duration perIpWindow;
  final int globalLimit;
  final Duration globalWindow;
  final Duration cooldown;
  final DateTime Function() _clock;

  final Map<String, List<DateTime>> _perIp = <String, List<DateTime>>{};
  final Map<String, DateTime> _cooling = <String, DateTime>{};
  final List<DateTime> _global = <DateTime>[];

  /// Whether an attempt from [source] may proceed. Refusing costs one map
  /// lookup and spends no key derivation.
  bool admit(String source) {
    final DateTime now = _clock();
    final String key = source.isEmpty ? 'unknown' : source;

    final DateTime? until = _cooling[key];
    if (until != null) {
      if (now.isBefore(until)) return false;
      _cooling.remove(key);
    }

    _global.removeWhere((DateTime t) => now.difference(t) > globalWindow);
    if (_global.length >= globalLimit) return false;

    final List<DateTime> seen = (_perIp[key] ??= <DateTime>[])
      ..removeWhere((DateTime t) => now.difference(t) > perIpWindow);
    if (seen.length >= perIpLimit) {
      _cooling[key] = now.add(cooldown);
      return false;
    }

    seen.add(now);
    _global.add(now);
    // Keep the maps from growing without bound on a long-running process.
    if (_perIp.length > 256) {
      _perIp.removeWhere((String k, List<DateTime> v) => v.isEmpty);
    }
    return true;
  }

  /// How long [source] is still in cooldown, or zero.
  Duration remainingCooldown(String source) {
    final DateTime? until = _cooling[source.isEmpty ? 'unknown' : source];
    if (until == null) return Duration.zero;
    final Duration left = until.difference(_clock());
    return left.isNegative ? Duration.zero : left;
  }

  /// Everything forgotten. Tests use it; the mesh never does.
  void reset() {
    _perIp.clear();
    _cooling.clear();
    _global.clear();
  }
}
