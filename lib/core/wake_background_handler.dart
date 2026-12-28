// What happens after the background wake service hears "Nexus".
//
// The phone may be locked, the screen off, and the app not on screen. Simple
// phone answers (time, alarm, open app) run and are spoken right here. Anything
// that needs a screen — a file picker, a settings page, a model answer — wakes
// the screen and brings Nexus forward with one spoken line that says so. A file
// picker is never opened from the background.
import 'dart:async';

import 'device_actions.dart';
import 'speech.dart' show spokenToWritten;
import 'system_actions.dart';
import 'voice_command_router.dart';

/// What the background platform can do for the wake runner.
abstract class WakeBackgroundIo {
  Future<void> configure(String language);
  Future<void> playCue();
  Future<String?> listen();
  Future<bool> speak(String text);
  Future<bool> showOnScreen(String reason);
  Future<ActionResult> deviceAction(String action, Map<String, dynamic> args);
}

/// One line or screen decision produced for a background command.
class WakeBackgroundOutcome {
  const WakeBackgroundOutcome.spoken(this.message)
    : kind = WakeBackgroundOutcomeKind.spoken,
      needsUi = false;

  const WakeBackgroundOutcome.needsUi(this.message)
    : kind = WakeBackgroundOutcomeKind.needsUi,
      needsUi = true;

  final WakeBackgroundOutcomeKind kind;
  final String message;
  final bool needsUi;
}

enum WakeBackgroundOutcomeKind { spoken, needsUi }

/// The background device backend: the same action names as the foreground
/// backend, routed to the foreground service's own native handler.
class BackgroundWakeDeviceBackend extends DeviceActionBackend {
  BackgroundWakeDeviceBackend(this.io);

  final WakeBackgroundIo io;

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) =>
      io.deviceAction(action, args);
}

/// Runs a spoken command the same way the visible app does, with background
/// rules: local actions answer aloud, screen-only actions bring Nexus up.
class WakeBackgroundHandler {
  WakeBackgroundHandler({
    required this.io,
    required this.actions,
    this.sendToPc,
    this.answerChat,
  });

  final WakeBackgroundIo io;
  final SystemActions actions;
  final Future<String?> Function(String pcText)? sendToPc;
  final Future<String?> Function(String prompt)? answerChat;

  /// Called after Nexus actually spoke a line. The coordinator uses this to
  /// open or reset the two-minute no-wake follow-up window.
  void Function()? onSpoke;

  /// Actions Android must show a screen for. None of these are attempted here.
  static const Set<String> uiActions = <String>{
    'open_music_folder',
    'open_audio_file',
    'screenshot',
    'send_sms',
    'send_email',
    'navigate_to',
    'call_number',
    'show_alarms',
    'cancel_alarms',
    'cancel_timers',
  };

  /// The last on/off action that ran, so "turn it off" knows the target.
  SystemActionCall? _lastAction;

  static const Set<String> _followUpActions = <String>{
    'set_flashlight',
    'set_wifi',
    'set_bluetooth',
    'play_music',
    'pause_music',
  };

  Future<List<WakeBackgroundOutcome>> handle(String heard) async {
    final String text = spokenToWritten(heard.trim());
    if (text.isEmpty) return const <WakeBackgroundOutcome>[];
    final List<WakeBackgroundOutcome> outcomes = <WakeBackgroundOutcome>[];
    for (final SpokenCommandPlan plan in planSpokenCommands(
      text,
      lastAction: _lastAction,
    )) {
      switch (plan.target) {
        case SpokenTarget.phone:
          final SystemActionCall call = plan.phoneCall!;
          if (uiActions.contains(call.action)) {
            final String line = _uiLine(call);
            await _speak(line);
            await _bringToFront(line);
            outcomes.add(WakeBackgroundOutcome.needsUi(line));
            return outcomes;
          }
          final SystemActionOutcome result = await actions.execute(call);
          if (result.ok && _followUpActions.contains(call.action)) {
            _lastAction = call;
          }
          await _speak(result.message);
          outcomes.add(WakeBackgroundOutcome.spoken(result.message));
          break;
        case SpokenTarget.pc:
          final String pcText = plan.pcText!;
          final String? sent = await sendToPc?.call(pcText);
          if (sent != null) {
            await _speak(sent);
            outcomes.add(WakeBackgroundOutcome.spoken(sent));
            break;
          }
          const String line = 'I need Nexus open for that.';
          await _speak(line);
          await _bringToFront('Send to PC');
          outcomes.add(const WakeBackgroundOutcome.needsUi(line));
          return outcomes;
        case SpokenTarget.notice:
          final String line = plan.noticeLine!;
          await _speak(line);
          outcomes.add(WakeBackgroundOutcome.spoken(line));
          break;
        case SpokenTarget.bareWake:
          await _speak(kBareWakeLine);
          outcomes.add(const WakeBackgroundOutcome.spoken(kBareWakeLine));
          break;
        case SpokenTarget.chat:
          final String? answer = await answerChat?.call(plan.phrase);
          if (answer != null && answer.trim().isNotEmpty) {
            await _speak(answer.trim());
            outcomes.add(WakeBackgroundOutcome.spoken(answer.trim()));
            break;
          }
          const String line = 'I need to show you that in Nexus.';
          await _speak(line);
          await _bringToFront('Answer chat');
          outcomes.add(const WakeBackgroundOutcome.needsUi(line));
          return outcomes;
      }
    }
    return outcomes;
  }

  Future<void> _speak(String line) async {
    if (line.trim().isEmpty) return;
    try {
      final bool spoke = await io.speak(line);
      if (spoke) onSpoke?.call();
    } catch (_) {
      // Speaking is best effort; the action still happened.
    }
  }

  Future<void> _bringToFront(String reason) async {
    try {
      await io.showOnScreen(reason);
    } catch (_) {
      // The spoken line already told the user what is needed.
    }
  }

  static String _uiLine(SystemActionCall call) {
    switch (call.action) {
      case 'open_music_folder':
      case 'open_audio_file':
        return 'I need the screen to open your files.';
      case 'show_alarms':
      case 'cancel_alarms':
      case 'cancel_timers':
        return 'I need the screen to show your alarms.';
      case 'screenshot':
        return 'I need the screen and your permission to take a screenshot.';
      case 'send_sms':
      case 'send_email':
        return 'I need the screen to open that message.';
      case 'navigate_to':
        return 'I need the screen to show the map.';
      case 'call_number':
        return 'I need the screen to open the dialer.';
      default:
        return 'I need the screen for that.';
    }
  }
}
