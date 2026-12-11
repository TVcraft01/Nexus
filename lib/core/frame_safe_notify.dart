// Notifying listeners without breaking the frame they land in.
//
// A `ChangeNotifier` in Nexus is written from sockets, timers, file reads and
// taps. Most of those run between frames, and notifying there is the normal
// case. But some land *inside* a frame — a discovery tick during a rebuild, a
// session written while the chat page is building — and a listener that is a
// `ListenableBuilder` then asks the framework to rebuild it mid-build. The
// framework refuses: "setState() or markNeedsBuild() called during build", with
// no clue which notifier did it.
//
// This is the one rule that makes them all safe: a notification that arrives
// while a frame is being built is delivered at the end of that frame instead of
// in the middle of it. Every other notification is delivered immediately.
import 'package:flutter/scheduler.dart';

/// Calls [notify] now, or at the end of the frame in progress.
void notifySafely(void Function() notify) {
  final SchedulerBinding? binding = _bindingOrNull();
  final SchedulerPhase? phase = binding?.schedulerPhase;
  if (binding != null &&
      (phase == SchedulerPhase.persistentCallbacks ||
          phase == SchedulerPhase.midFrameMicrotasks)) {
    binding.addPostFrameCallback((_) => notify());
    return;
  }
  notify();
}

/// The scheduler binding, when there is one.
///
/// A pure Dart test has no binding, and nothing is building there — so the
/// answer is "notify now" rather than an exception in the middle of a chat log
/// write.
SchedulerBinding? _bindingOrNull() {
  try {
    return SchedulerBinding.instance;
  } on Object {
    return null;
  }
}
