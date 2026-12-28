import 'dart:async';

/// Runs asynchronous tasks one at a time, in the order they were submitted.
///
/// Rapid chat messages used to start overlapping model requests, which the
/// model endpoint can reject or answer out of order. One queue per chat keeps
/// each turn whole and in order.
class SerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() task) {
    final Future<void> previous = _tail.catchError((Object _) {});
    final Completer<void> done = Completer<void>();
    _tail = done.future;
    return previous.then((_) => task()).whenComplete(() {
      if (!done.isCompleted) done.complete();
    });
  }
}
