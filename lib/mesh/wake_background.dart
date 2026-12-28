// The wake word when Nexus is not the visible app.
//
// Android runs WakeWordService as a microphone foreground service with a
// persistent notice and a partial wake lock. That service owns a headless
// Flutter engine running this runner: the same openWakeWord model, the same
// SpeechRecognizer, the same command router, and background TTS. The visible
// app only tells the service whether to run and handles the battery ask.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart'
    show EventChannel, MethodCall, MethodChannel;

import '../core/device_actions.dart';
import '../core/open_listen_window.dart';
import '../core/system_actions.dart';
import '../core/voice_challenge.dart';
import '../core/voice_settings.dart';
import '../core/wake_command.dart';
import '../core/voice_command_router.dart' show kBareWakeLine;
import '../core/wake_background_handler.dart';
import 'wake_word.dart';

/// The platform seam for the headless wake runner.
class BackgroundWakePlatform extends WakeWordPlatform
    implements WakeBackgroundIo {
  BackgroundWakePlatform()
    : super(
        channel: const MethodChannel('dev.nexus.nexus/wake_runner'),
        audio: const EventChannel('dev.nexus.nexus/wake_runner_audio'),
      );

  @override
  Future<void> configure(String language) async {
    try {
      await channel.invokeMethod<void>('configure', <String, Object?>{
        'language': language,
      });
    } catch (_) {
      // The service falls back to the phone's own language.
    }
  }

  @override
  Future<void> playCue() async {
    try {
      await channel.invokeMethod<void>('playCue');
    } catch (_) {
      // A phone that cannot play the chime still listens.
    }
  }

  @override
  Future<String?> listen() async {
    try {
      return await channel.invokeMethod<String>('listen');
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> speak(String text) async {
    try {
      return await channel.invokeMethod<bool>('speak', <String, Object?>{
            'text': text,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> showOnScreen(String reason) async {
    try {
      return await channel.invokeMethod<bool>('bringToFront', <String, Object?>{
            'reason': reason,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<ActionResult> deviceAction(
    String action,
    Map<String, dynamic> args,
  ) async {
    try {
      final Map<String, dynamic>? raw = await channel
          .invokeMapMethod<String, dynamic>('deviceAction', <String, Object?>{
            'action': action,
            'args': args,
          });
      if (raw == null) {
        return const ActionResult(false, 'Your phone did not answer that one.');
      }
      return ActionResult(
        raw['ok'] == true,
        raw['message']?.toString() ?? 'Done.',
        candidates: (raw['candidates'] as List<dynamic>? ?? const <dynamic>[])
            .map((Object? c) => c.toString())
            .toList(),
        data: raw['data'] is Map
            ? Map<String, dynamic>.from(raw['data'] as Map)
            : null,
      );
    } catch (_) {
      return const ActionResult(
        false,
        "Your phone couldn't do that just now — try again.",
      );
    }
  }
}

/// Binds `WakeWordController` to the background platform and command handler.
///
/// On a real wake the detector releases the microphone, the chime plays, then
/// one phrase is heard and routed. The cue is never played without the listen
/// attempt after it. After any spoken answer, a two-minute open window accepts
/// simple follow-up questions without the wake word and without a chime. Other
/// phrases in that window are blocked with "Say Nexus first for that.", and
/// the window ends by re-arming the wake detector. When audio focus is lost
/// the controller is paused; when it returns the controller resumes.
class BackgroundWakeCoordinator {
  BackgroundWakeCoordinator({
    required this.controller,
    required this.io,
    required this.handler,
    this.settle = const Duration(milliseconds: 250),
    this.log,
    this.challengeGenerator,
    Duration openWindowDuration = kOpenWindowDuration,
    DateTime Function()? clock,
    Future<void> Function(Duration)? pause,
    this.openIdlePause = const Duration(milliseconds: 250),
  }) : _clock = clock ?? DateTime.now,
       _pause = pause ?? Future<void>.delayed,
       openWindow = OpenListenWindow(
         duration: openWindowDuration,
         clock: clock,
         deviceAction: io.deviceAction,
       ) {
    handler.onSpoke = _onSpoke;
  }

  final WakeWordController controller;
  final WakeBackgroundIo io;
  final WakeBackgroundHandler handler;
  final Duration settle;
  final void Function(String line)? log;

  /// Test seam for the spoken liveness challenge word.
  final String Function()? challengeGenerator;

  /// Production challenge words never repeat until the whole list is used.
  final VoiceChallengeDeck _challengeDeck = VoiceChallengeDeck();

  /// The two-minute no-wake follow-up window, shared with talking mode.
  final OpenListenWindow openWindow;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _pause;

  /// How long the window waits after a silent recognizer result before trying
  /// again. Tests inject a pause that advances their clock.
  final Duration openIdlePause;

  bool _busy = false;
  bool _serviceOn = false;

  bool get busy => _busy;

  /// Waits for an in-flight wake to finish (used by tests and clean stops).
  Future<void> get idle async {
    while (_busy) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<bool> start() async {
    if (_serviceOn) return true;
    controller.onWake = _onWake;
    controller.onVoiceRefused = (double? similarity) {
      log?.call('NEXUS wake: voice refused');
    };
    final bool ok = await controller.start();
    _serviceOn = ok;
    return ok;
  }

  Future<void> stop() async {
    _serviceOn = false;
    openWindow.close();
    controller.onWake = null;
    controller.onVoiceRefused = null;
    await controller.stop();
  }

  void _onSpoke() {
    openWindow.reset(_clock());
  }

  void _onWake() {
    unawaited(_handleWake());
  }

  /// Test seam: runs the wake path now, awaited.
  @visibleForTesting
  Future<void> handleWakeNow() => _handleWake();

  /// Test seam: runs one follow-up window turn (listen, answer/block, speak).
  @visibleForTesting
  Future<OpenListenReply?> handleFollowUpNow() async {
    String? heard;
    try {
      heard = await io.listen();
    } catch (_) {
      heard = null;
    }
    final String text = heard?.trim() ?? '';
    if (text.isEmpty) return null;
    return _answerOpenPhrase(text);
  }

  /// A phrase heard inside the two-minute follow-up window. A wake-prefixed
  /// phrase must NOT run a command here: that would skip the one-use spoken
  /// challenge. Close the window and require a fresh wake with a challenge.
  Future<OpenListenReply?> _answerOpenPhrase(String text) async {
    // Models and recognizers sometimes wrap the wake word in markdown, quotes
    // or Unicode punctuation. Look at the first word once leading punctuation
    // and whitespace are gone, so **Nexus**, "Nexus, or —Nexus all count.
    String wakeLead = text.replaceFirst(
      RegExp(r'^\s*```[A-Za-z0-9_+\-]*\s*'),
      '',
    );
    wakeLead = wakeLead.replaceFirst(
      RegExp(r'^[^\p{L}\p{N}]+', unicode: true),
      '',
    );
    // Models also emit numbered or bulleted list prefixes before the wake
    // word: "1. Nexus", "- Nexus", "• Nexus".
    wakeLead = wakeLead.replaceFirst(
      RegExp(r'^(?:\d+[.)、:]\s*)+'),
      '',
    );
    wakeLead = wakeLead.replaceFirst(
      RegExp(r'^[^\p{L}\p{N}]+', unicode: true),
      '',
    );
    final bool repeatedWake = RegExp(
      r'\bnexus\b.*\bnexus\b',
      caseSensitive: false,
    ).hasMatch(wakeLead);
    if (RegExp(r'^nexus\b', caseSensitive: false).hasMatch(wakeLead) ||
        repeatedWake) {
      openWindow.close();
      const OpenListenReply reply = OpenListenReply(
        null,
        kOpenWindowBlockedLine,
        blocked: true,
      );
      try {
        await io.speak(reply.spoken);
      } catch (_) {
        // Speaking is best effort; the window still closed.
      }
      return reply;
    }
    final OpenListenReply reply = await openWindow.answer(text);
    try {
      await io.speak(reply.spoken);
    } catch (_) {
      // Speaking is best effort; the answer still resets the window.
    }
    return reply;
  }

  Future<void> _handleWake() async {
    if (_busy) return;
    _busy = true;
    try {
      // The wake loop owns the microphone; release it before the recognizer.
      await controller.stop();
      if (settle > Duration.zero) await Future<void>.delayed(settle);
      // Cue first, then open the recognizer. Cue failure never skips listening.
      try {
        await io.playCue();
      } catch (_) {
        // Best effort; the listen still runs.
      }
      // A saved voiceprint proves "sounds like TV", not "is speaking now".
      // Ask for a fresh random word before any command is accepted so a
      // played-back recording or fixed clone cannot wake the phone.
      if (controller.requiresVoiceChallenge) {
        final String challenge =
            (challengeGenerator ?? _challengeDeck.next)();
        try {
          await io.speak('To continue, say $challenge.');
        } catch (_) {
          // Best effort; the challenge listen still runs.
        }
        String? answer;
        try {
          answer = await io.listen();
        } catch (_) {
          answer = null;
        }
        if (!voiceChallengeMatches(answer, challenge)) {
          log?.call('NEXUS wake: voice challenge not answered; refused');
          try {
            await io.speak('Voice check did not pass. Say Nexus again.');
          } catch (_) {}
          return;
        }
        try {
          await io.playCue();
        } catch (_) {}
      }
      String? heard;
      try {
        heard = await io.listen();
      } catch (error) {
        log?.call(
          'NEXUS wake: background listen failed (${error.runtimeType})',
        );
        heard = null;
      }
      String text = heard?.trim() ?? '';
      if (text.isEmpty) {
        log?.call('NEXUS wake: heard nothing after wake');
        return;
      }
      // The recognizer caught only "nexus": answer it once and listen again
      // for the command, without sending the bare wake word to chat.
      if (isBareWakePhrase(text)) {
        log?.call('NEXUS wake: bare wake -> "$kBareWakeLine"');
        try {
          await io.speak(kBareWakeLine);
        } catch (_) {
          // Speaking is best effort; the second listen still runs.
        }
        String? again;
        try {
          again = await io.listen();
        } catch (_) {
          again = null;
        }
        text = again?.trim() ?? '';
        if (text.isEmpty) {
          log?.call('NEXUS wake: heard nothing after bare wake');
          return;
        }
      }
      // Never write the heard command words to the diagnostic log.
      log?.call('NEXUS wake: background transcript [redacted]');
      await handler.handle(text);
    } catch (error) {
      log?.call(
        'NEXUS wake: background handling failed (${error.runtimeType})',
      );
    } finally {
      _busy = false;
      if (_serviceOn && openWindow.isOpen) {
        // The answer opened the follow-up window: keep the recognizer free
        // for questions, with no chime, until the window expires.
        unawaited(_runOpenWindow());
      } else {
        await _rearmWake();
      }
    }
  }

  Future<void> _rearmWake() async {
    if (!_serviceOn) return;
    final bool ok = await controller.start();
    if (ok) {
      // Do not let the command or answer wake the phone again.
      controller.suppress(const Duration(seconds: 1));
    }
  }

  Future<void> _runOpenWindow() async {
    try {
      while (_serviceOn && openWindow.isOpen) {
        String? heard;
        try {
          heard = await io.listen();
        } catch (_) {
          heard = null;
        }
        if (!_serviceOn) return;
        final String text = heard?.trim() ?? '';
        if (text.isNotEmpty) {
          await _answerOpenPhrase(text);
          continue;
        }
        if (!openWindow.isOpen) break;
        await _pause(openIdlePause);
      }
    } finally {
      await _rearmWake();
    }
  }

  /// Returns the service to the snoozed state after audio focus returns.
  void onMicBusy() => controller.pauseForMicBusy();
  void onMicFree() => controller.resumeAfterMicBusy();
}

/// Boot policy: the boot receiver starts the wake service only when TV turned
/// wake word on and left background listening on. Default background is on.
bool shouldStartWakeOnBoot({
  required bool wakeWord,
  required bool backgroundListening,
}) => wakeWord && backgroundListening;

/// The visible app's only link to the foreground service.
class WakeBackgroundService {
  static const MethodChannel channel = MethodChannel(
    'dev.nexus.nexus/wake_background_service',
  );

  /// Widget tests have no Android service behind the channel. Without this
  /// the first channel call would wait forever and stall the test UI.
  static bool get _noNativeService =>
      Platform.environment['FLUTTER_TEST'] == 'true';

  /// Tells Android whether the service should run. Returns true when the
  /// native service took ownership (or was already running). False on a
  /// platform or test with no channel, so the caller can use the in-app loop.
  static Future<bool> syncSettings({
    required bool wakeWord,
    required bool backgroundListening,
  }) async {
    if (_noNativeService) return false;
    try {
      return await channel
              .invokeMethod<bool>('syncSettings', <String, Object?>{
                'wakeWord': wakeWord,
                'backgroundListening': backgroundListening,
              })
              .timeout(const Duration(milliseconds: 500)) ??
          false;
    } catch (_) {
      // No service on this platform, a test, or the service did not answer.
      return false;
    }
  }

  static Future<bool> isRunning() async {
    if (_noNativeService) return false;
    try {
      return await channel
              .invokeMethod<bool>('isRunning')
              .timeout(const Duration(milliseconds: 500)) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stop() async {
    if (_noNativeService) return;
    try {
      await channel
          .invokeMethod<void>('stop')
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {
      // Nothing to stop.
    }
  }
}

/// Runs inside the foreground service's headless Flutter engine.
Future<void> runBackgroundWakeService() async {
  final BackgroundWakePlatform platform = BackgroundWakePlatform();
  final WakeWordController controller = WakeWordController(
    engine: OpenWakeWordEngine(),
    platform: platform,
  );
  platform.channel.setMethodCallHandler((MethodCall call) async {
    if (call.method == 'micBusy') {
      controller.pauseForMicBusy();
    } else if (call.method == 'micFree') {
      controller.resumeAfterMicBusy();
    }
    return null;
  });
  final WakeBackgroundHandler handler = WakeBackgroundHandler(
    io: platform,
    actions: DeviceSystemActions(
      backend: BackgroundWakeDeviceBackend(platform),
    ),
  );
  final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
    controller: controller,
    io: platform,
    handler: handler,
    log: debugPrint,
  );
  await VoiceSettings.instance.attach();
  await platform.configure(VoiceSettings.instance.language);
  final bool ok = await coordinator.start();
  debugPrint(
    ok
        ? 'NEXUS wake: background runner listening'
        : 'NEXUS wake: background runner could not start',
  );
}
