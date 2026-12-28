import 'system_actions.dart';
import 'wake_command.dart' show tidyWakePhrase;

/// A phone-screen gesture phrase, or null when the words are not one.
///
/// Shared by the spoken router and the composer fast path so a typed gesture
/// runs through the accessibility service instead of reaching the chat model.
SystemActionCall? phoneGestureCommand(String heard) {
  final String s = tidyWakePhrase(heard).toLowerCase();
  if (s.isEmpty) return null;
  switch (s) {
    case 'scroll down':
    case 'scroll the screen down':
    case 'swipe up':
      return const SystemActionCall('swipe_up');
    case 'scroll up':
    case 'scroll the screen up':
    case 'swipe down':
      return const SystemActionCall('swipe_down');
    case 'scroll left':
    case 'scroll the screen left':
    case 'swipe to the left':
    case 'swipe to left':
    case 'swipe left':
      return const SystemActionCall('swipe_left');
    case 'scroll right':
    case 'scroll the screen right':
    case 'swipe to the right':
    case 'swipe to right':
    case 'swipe right':
      return const SystemActionCall('swipe_right');
    case 'scroll to the top':
    case 'scroll to top':
    case 'scroll back to the top':
    case 'go to the top':
      return const SystemActionCall('scroll_top');
    case 'scroll to the bottom':
    case 'scroll to bottom':
    case 'go to the bottom':
      return const SystemActionCall('scroll_bottom');
    case 'go back':
    case 'back':
    case 'go back one screen':
      return const SystemActionCall('go_back');
    case 'go home':
    case 'go to home':
    case 'go to the home screen':
    case 'go home screen':
    case 'home screen':
      return const SystemActionCall('go_home');
  }
  return null;
}
