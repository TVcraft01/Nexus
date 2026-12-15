// Turns a Jev decision into what the shell does next.
//
// One place owns the confidence threshold and the label-to-route table. The
// caller never re-reads the sentence: an action goes to [SystemActions], a
// reminder goes to the reminder engine, a question with a fixed answer goes
// to [SystemActions], small talk gets its catalog wording, and everything
// unsure or unlabelled falls through to the assistant model.
library;

import '../system_actions.dart' show SystemActionCall;
import 'jev_catalog.dart';
import 'jev_decider.dart';
import 'jev_patterns.dart';
import 'jev_slots.dart';

/// Every result of routing one Jev decision.
sealed class JevRoute {
  const JevRoute();
}

/// Run a device or local-shell action through [SystemActions].
class JevActionRoute extends JevRoute {
  const JevActionRoute(this.call);
  final SystemActionCall call;
}

/// Create a reminder of one of the three kinds.
class JevReminderRoute extends JevRoute {
  const JevReminderRoute({
    required this.kind,
    this.item,
    this.dueAt,
    this.place,
    this.shopKind,
    this.device,
  });

  /// `time`, `place` or `task`.
  final String kind;
  final String? item;
  final DateTime? dueAt;
  final String? place;
  final String? shopKind;
  final String? device;
}

/// Say a fixed local sentence (small talk, stop, never mind).
class JevReplyRoute extends JevRoute {
  const JevReplyRoute(
    this.reply, {
    this.stopSpeech = false,
    this.cancelPending = false,
  });
  final String reply;
  final bool stopSpeech;
  final bool cancelPending;
}

/// Answer "what is on my list" from the live reminder list.
class JevListRoute extends JevRoute {
  const JevListRoute();
}

/// Ask one short question when two actions are equally close.
class JevClarifyRoute extends JevRoute {
  const JevClarifyRoute(this.clarify);
  final JevClarify clarify;
}

/// Below the threshold, or no command: the assistant model gets the turn.
class JevFallthroughRoute extends JevRoute {
  const JevFallthroughRoute({
    required this.reason,
    required this.belowThreshold,
  });
  final String reason;
  final bool belowThreshold;
}

class JevRouter {
  const JevRouter({this.threshold = kJevConfidenceThreshold});

  /// Confidence below which the assistant model sees the sentence.
  final double threshold;

  JevRoute route(JevDecision decision, {String sentence = ''}) {
    if (decision.confidence < threshold) {
      return JevFallthroughRoute(
        reason:
            'confidence ${decision.confidence.toStringAsFixed(2)} < '
            '${threshold.toStringAsFixed(2)}',
        belowThreshold: true,
      );
    }
    if (decision.clarify != null) {
      return JevClarifyRoute(decision.clarify!);
    }
    if (decision.isNone || jevCommandById(decision.intent) == null) {
      return JevFallthroughRoute(
        reason: 'no command (${decision.intent})',
        belowThreshold: false,
      );
    }
    final JevSlots slots = decision.slots;
    switch (decision.intent) {
      case 'timer.set':
        final int? seconds = slots.seconds;
        if (seconds == null || seconds <= 0) {
          return const JevFallthroughRoute(
            reason: 'timer length missing',
            belowThreshold: false,
          );
        }
        return JevActionRoute(
          SystemActionCall('set_timer', <String, Object?>{'seconds': seconds}),
        );
      case 'timer.cancel':
        return JevActionRoute(
          SystemActionCall('cancel_timers', <String, Object?>{
            'scope': slots.scope ?? 'all',
          }),
        );
      case 'timer.status':
        return const JevActionRoute(SystemActionCall('timer_status'));
      case 'alarm.set':
        final int? hour = slots.hour;
        final int? minute = slots.minute;
        if (hour == null || minute == null) {
          return const JevFallthroughRoute(
            reason: 'alarm time missing',
            belowThreshold: false,
          );
        }
        return JevActionRoute(
          SystemActionCall('set_alarm', <String, Object?>{
            'hour': hour,
            'minute': minute,
          }),
        );
      case 'alarm.cancel':
        return JevActionRoute(
          SystemActionCall('cancel_alarms', <String, Object?>{
            'scope': slots.scope ?? 'next',
          }),
        );
      case 'reminder.time':
        if (slots.dueAt == null || (slots.item ?? '').isEmpty) {
          return const JevFallthroughRoute(
            reason: 'reminder time or task missing',
            belowThreshold: false,
          );
        }
        return JevReminderRoute(
          kind: 'time',
          item: slots.item,
          dueAt: slots.dueAt,
          device: slots.device,
        );
      case 'reminder.place':
        if (slots.place == null || (slots.item ?? '').isEmpty) {
          return const JevFallthroughRoute(
            reason: 'reminder place or task missing',
            belowThreshold: false,
          );
        }
        return JevReminderRoute(
          kind: 'place',
          item: slots.item,
          place: slots.place,
          shopKind: slots.shopKind,
          device: slots.device,
        );
      case 'reminder.task':
        if ((slots.item ?? '').isEmpty) {
          return const JevFallthroughRoute(
            reason: 'reminder task missing',
            belowThreshold: false,
          );
        }
        return JevReminderRoute(
          kind: 'task',
          item: slots.item,
          device: slots.device,
        );
      case 'flashlight.on':
      case 'flashlight.off':
        return JevActionRoute(
          SystemActionCall('set_flashlight', <String, Object?>{
            'state': decision.intent.endsWith('.off') ? 'off' : 'on',
          }),
        );
      case 'airplane.on':
      case 'airplane.off':
        return JevActionRoute(
          SystemActionCall('set_airplane_mode', <String, Object?>{
            'state': decision.intent.endsWith('.off') ? 'off' : 'on',
          }),
        );
      case 'app.open':
        final String app = slots.appName ?? '';
        if (app.isEmpty) {
          return const JevFallthroughRoute(
            reason: 'app name missing',
            belowThreshold: false,
          );
        }
        return JevActionRoute(
          SystemActionCall('open_app', <String, Object?>{'app_name': app}),
        );
      case 'music.play':
        return const JevActionRoute(SystemActionCall('play_music'));
      case 'music.pause':
        return const JevActionRoute(SystemActionCall('pause_music'));
      case 'music.next':
        return const JevActionRoute(SystemActionCall('next_song'));
      case 'music.previous':
        return const JevActionRoute(SystemActionCall('previous_song'));
      case 'volume.up':
        return const JevActionRoute(SystemActionCall('volume_up'));
      case 'volume.down':
        return const JevActionRoute(SystemActionCall('volume_down'));
      case 'wifi.on':
      case 'wifi.off':
        return JevActionRoute(
          SystemActionCall('set_wifi', <String, Object?>{
            'state': decision.intent.endsWith('.off') ? 'off' : 'on',
          }),
        );
      case 'bluetooth.on':
      case 'bluetooth.off':
        return JevActionRoute(
          SystemActionCall('set_bluetooth', <String, Object?>{
            'state': decision.intent.endsWith('.off') ? 'off' : 'on',
          }),
        );
      case 'ringer.silent':
        return const JevActionRoute(
          SystemActionCall('set_ringer', <String, Object?>{'state': 'silent'}),
        );
      case 'ringer.normal':
        return const JevActionRoute(
          SystemActionCall('set_ringer', <String, Object?>{'state': 'normal'}),
        );
      case 'dnd.on':
      case 'dnd.off':
        return JevActionRoute(
          SystemActionCall('set_dnd', <String, Object?>{
            'state': decision.intent.endsWith('.off') ? 'off' : 'on',
          }),
        );
      case 'brightness.up':
        return const JevActionRoute(SystemActionCall('brightness_up'));
      case 'brightness.down':
        return const JevActionRoute(SystemActionCall('brightness_down'));
      case 'brightness.set':
        final int? level = slots.level;
        if (level == null || level < 1 || level > 100) {
          return const JevFallthroughRoute(
            reason: 'brightness level missing',
            belowThreshold: false,
          );
        }
        return JevActionRoute(
          SystemActionCall('set_brightness', <String, Object?>{'level': level}),
        );
      case 'question.time':
        return const JevActionRoute(SystemActionCall('get_time'));
      case 'question.date':
        return const JevActionRoute(SystemActionCall('get_date'));
      case 'question.battery':
        return const JevActionRoute(SystemActionCall('get_battery_level'));
      case 'question.list':
        return const JevListRoute();
      case 'smalltalk.stop':
        return JevReplyRoute(_replyFor('smalltalk.stop'), stopSpeech: true);
      case 'smalltalk.cancel':
        return JevReplyRoute(
          _replyFor('smalltalk.cancel'),
          cancelPending: true,
        );
      default:
        if (decision.intent.startsWith('smalltalk.')) {
          return JevReplyRoute(_replyFor(decision.intent));
        }
        return JevFallthroughRoute(
          reason: 'no route for ${decision.intent}',
          belowThreshold: false,
        );
    }
  }

  /// Reply wording from the catalog, with `{vars}` filled.
  static String replyFor(String intent, {Map<String, String> vars = const {}}) {
    var text = jevCommandById(intent)?.reply ?? '';
    for (final MapEntry<String, String> entry in vars.entries) {
      text = text.replaceAll('{${entry.key}}', entry.value);
    }
    return text;
  }

  static String _replyFor(String intent) {
    final JevCommand? command = jevCommandById(intent);
    return command?.reply ?? '';
  }
}
