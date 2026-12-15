// The Laya implementation of the command decider.
//
// Laya (laya-ai.com, Apache 2.0) does typed decisions without writing text:
// one request names a choice question with a short criteria list, and the
// reply carries the chosen criterion, its confidence and the distribution. It
// runs on the same PC as a local HTTP server (`laya-serve`, Python), so this
// client talks to `127.0.0.1` and nothing leaves the machine.
//
// Smallest checkpoint checked: `laya-multilingual` is mmBERT-base (about
// 322M parameters). Quantised ONNX builds fit a phone (roughly 180 MB int4),
// but there is no Flutter phone runtime for it yet; the Node runtime is
// desktop. So this decider is only wired on desktop platforms and the phone
// honestly uses the rule decider — see `jev_decider.dart`.
//
// The HTTP call is injectable so tests prove the request shape and response
// parsing without starting Python. Any error, timeout or unexpected response
// throws, and the composite decider falls back to the rules.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'jev_catalog.dart';
import 'jev_decider.dart';
import 'jev_rule_engine.dart';
import 'jev_slots.dart';

/// The wire call: POST [body] to [uri], parsed as JSON. Injectable for tests.
typedef JevJsonPost = Future<Map<String, dynamic>?> Function(
  Uri uri,
  Map<String, dynamic> body,
  Duration timeout,
);

/// Thrown when Laya did not answer in a usable way. Never shown to the user:
/// the composite decider turns it into the instant rule fallback.
class LayaUnavailable implements Exception {
  const LayaUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'LayaUnavailable($reason)';
}

class LayaCommandDecider implements CommandDecider, HistoryAwareCommandDecider {
  LayaCommandDecider({
    Uri? endpoint,
    this.model = 'multilingual',
    this.timeout = const Duration(milliseconds: 1500),
    this.probeTimeout = const Duration(milliseconds: 120),
    JevJsonPost? post,
    DateTime Function()? now,
  }) : endpoint = endpoint ?? Uri.parse('http://127.0.0.1:8000/v1/systemone'),
       _post = post,
       _now = now ?? DateTime.now;

  /// Full `/v1/systemone` URL of the local `laya-serve`.
  final Uri endpoint;

  /// Laya checkpoint name. `multilingual` is the smallest open checkpoint.
  final String model;

  /// How long a decision may take before the rule fallback answers.
  final Duration timeout;

  /// How long the health probe may take. A dead local port refuses at once;
  /// this bounds a hung server.
  final Duration probeTimeout;

  final JevJsonPost? _post;
  final DateTime Function() _now;

  bool? _available;
  DateTime _checkedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// How long a successful probe is trusted, and how long a failed one is
  /// remembered before probing again. Keeps the per-command cost to one
  /// request while a stopped server is noticed within a few seconds.
  static const Duration _healthyFor = Duration(seconds: 15);
  static const Duration _unhealthyFor = Duration(seconds: 5);

  /// Whether Laya answered a recent health probe. Tests with an injected
  /// [post] skip the probe and are always available until [markUnavailable].
  Future<bool> available() async {
    if (_post != null) return _available ?? true;
    final DateTime now = _now();
    final bool? cached = _available;
    if (cached != null) {
      final Duration age = now.difference(_checkedAt);
      if (cached && age < _healthyFor) return true;
      if (!cached && age < _unhealthyFor) return false;
    }
    final bool ok = await _probe();
    _available = ok;
    _checkedAt = _now();
    return ok;
  }

  /// Called by the composite decider when a decision call failed.
  void markUnavailable() {
    _available = false;
    _checkedAt = _now();
  }

  Future<bool> _probe() async {
    final Uri health = endpoint.replace(path: '/health', query: null);
    final HttpClient client = HttpClient()..connectionTimeout = probeTimeout;
    try {
      final HttpClientRequest req = await client
          .getUrl(health)
          .timeout(probeTimeout);
      final HttpClientResponse res = await req.close().timeout(probeTimeout);
      await res.drain<void>();
      return res.statusCode < 500;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// The choice criteria sent to Laya, keyed by criterion text so the reply's
  /// chosen text maps back to a catalog id.
  /// Short descriptions that tested well with `laya-multilingual` on CPU:
  /// plain words, no quotes or examples that confuse on/off pairs. Kept
  /// beside the client so the choice stays inside the 512-token head budget
  /// (the earlier long pattern-group criteria pushed CPU latency over 5 s and
  /// mixed up `timer.set` with `timer.status`).
  static const Map<String, String> _criteriaText = <String, String>{
    'question.time': 'ask what time it is',
    'question.date': "ask today's date or what day it is",
    'question.battery': 'ask the battery level or how much battery is left',
    'question.list': 'ask what is on my list, reminders or tasks',
    'timer.set': 'set or start a timer for a length of time like 10 minutes',
    'timer.cancel': 'cancel, stop or clear my timer or timers',
    'timer.status': 'ask how long is left on the timer or timer status',
    'alarm.set': 'set an alarm or wake me up at a clock time like 7 or 7am',
    'alarm.cancel': 'cancel, dismiss or turn off my alarm or alarms',
    'reminder.time':
        'remind me to do a task at a time like 8pm or in 10 minutes',
    'reminder.place': 'remind me to do a task at a place like the store or work when I arrive',
    'reminder.task': 'remind me to do a task with no time or place',
    'flashlight.on': 'turn on the flashlight or torch',
    'flashlight.off': 'turn off the flashlight or torch',
    'music.play': 'play or resume music',
    'music.pause': 'pause or stop the music',
    'music.next': 'play the next song or skip this song',
    'music.previous': 'play the previous song or go back',
    'volume.up': 'turn the volume or sound up, louder',
    'volume.down': 'turn the volume or sound down, quieter',
    'wifi.on': 'turn on wifi',
    'wifi.off': 'turn off wifi',
    'bluetooth.on': 'turn on bluetooth',
    'bluetooth.off': 'turn off bluetooth',
    'ringer.silent':
        'put the phone on silent, silence the phone or turn the ringer off',
    'ringer.normal': 'turn the ringer on or normal ring mode',
    'dnd.on': 'turn on do not disturb',
    'dnd.off': 'turn off do not disturb',
    'brightness.up': 'turn the brightness or screen up, brighter',
    'brightness.down': 'turn the brightness or screen down, dimmer',
    'brightness.set': 'set brightness to a percentage like 60',
    'app.open':
        'open or launch an app by name like musify, pulse, spotify or my music',
    'smalltalk.hello': 'say hello, hi or good morning',
    'smalltalk.thanks': 'say thanks or thank you',
    'smalltalk.how_are_you': 'ask how are you',
    'smalltalk.bye': 'say goodbye or bye',
    'smalltalk.stop': 'say stop, stop talking or be quiet',
    'smalltalk.cancel': 'say cancel, never mind or forget it',
  };

  static Map<String, String> buildCriteria() {
    final Map<String, String> out = <String, String>{};
    for (final JevCommand command in kJevCommands) {
      final String text = _criteriaText[command.id] ?? command.title;
      out['${command.id}: $text'] = command.id;
    }
    out['$kJevConversationLabel: anything else, a general question or normal '
            'conversation not a command'] =
        kJevConversationLabel;
    return out;
  }

  /// The request body for [sentence]. Public so tests and docs can pin it.
  ///
  /// [history] is the last 2–3 conversation turns, oldest first. It is put in
  /// front of the current sentence and also sent as `context`, so the decider
  /// sees what "it" or "that" refers to.
  Map<String, dynamic> buildRequest(
    String sentence, {
    List<String> history = const <String>[],
  }) {
    final List<String> criteria = buildCriteria().keys.toList();
    final String state = history.isEmpty
        ? sentence
        : <String>[
            for (final String turn in history) 'User: $turn',
            'User: $sentence',
          ].join('\n');
    return <String, dynamic>{
      'state': state,
      if (history.isNotEmpty) 'context': history,
      'model': model,
      'head_max_len': 512,
      'questions': <String, dynamic>{
        'intent': <String, dynamic>{
          'type': 'choice',
          'instructions':
              'Choose the local command the user asked for, or conversation '
              'when the sentence is not one of the commands.',
          'criteria': criteria,
        },
      },
    };
  }

  @override
  Future<JevDecision> decide(String sentence, {DateTime? now}) =>
      decideWithHistory(sentence, now: now);

  @override
  Future<JevDecision> decideWithHistory(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  }) async {
    final Stopwatch clock = Stopwatch()..start();
    final Map<String, dynamic> body = buildRequest(sentence, history: history);
    final Map<String, dynamic>? raw;
    try {
      if (_post != null) {
        raw = await _post(endpoint, body, timeout);
      } else {
        raw = await _httpPost(body);
      }
    } catch (error) {
      throw LayaUnavailable('request failed: $error');
    }
    if (raw == null) throw const LayaUnavailable('empty response');
    final String? choice = _choiceOf(raw);
    if (choice == null || choice.trim().isEmpty) {
      throw const LayaUnavailable('response has no intent choice');
    }
    final String intent = _resolveIntent(choice);
    final double confidence = _confidenceOf(raw);
    final JevSlots slots = const JevRuleEngine().slotsFor(
      intent,
      sentence,
      now: now ?? _now(),
    );
    clock.stop();
    return JevDecision(
      intent: intent,
      confidence: confidence.clamp(0.0, 1.0).toDouble(),
      slots: slots,
      source: JevSource.laya,
      elapsedMicros: clock.elapsedMicroseconds,
    );
  }

  Future<Map<String, dynamic>?> _httpPost(Map<String, dynamic> body) async {
    final HttpClient client = HttpClient()..connectionTimeout = timeout;
    try {
      final HttpClientRequest req = await client
          .postUrl(endpoint)
          .timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
      final HttpClientResponse res = await req.close().timeout(timeout);
      final String text = await res
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw LayaUnavailable('HTTP ${res.statusCode}');
      }
      final Object? decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      throw const LayaUnavailable('response is not a JSON object');
    } finally {
      client.close(force: true);
    }
  }

  /// Laya's choice for the `intent` question. Tolerates the documented
  /// `answers.intent.choice` shape and the flatter aliases a local server
  /// build may return.
  static String? _choiceOf(Map<String, dynamic> raw) {
    final Object? answers = raw['answers'];
    if (answers is Map) {
      final Object? intent = answers['intent'];
      if (intent is Map) {
        final Object? choice = intent['choice'];
        if (choice is String) return choice;
        if (choice is List && choice.isNotEmpty)
          return choice.first?.toString();
        final Object? id = intent['id'];
        if (id is String) return id;
      } else if (intent is String) {
        return intent;
      }
      // A one-question server may answer directly under the question name.
      final Object? direct = answers.values.firstOrNull;
      if (direct is Map && direct['choice'] is String) {
        return direct['choice'] as String;
      }
    }
    final Object? answer = raw['answer'];
    if (answer is String) return answer;
    if (answer is Map && answer['choice'] is String) {
      return answer['choice'] as String;
    }
    return null;
  }

  /// Confidence of the chosen answer. `answer_confidence` may be a number or
  /// a map keyed by question name; `probabilities.intent.choice` is the
  /// fallback when a server build reports only the distribution.
  static double _confidenceOf(Map<String, dynamic> raw) {
    double? asNumber(Object? v) {
      if (v is num) return v.toDouble();
      if (v is String) return double.tryParse(v);
      return null;
    }

    // The real laya-serve 0.6 response nests the score under
    // `answers.intent`: `answer_confidence` (probability of the chosen
    // criterion) and `confidence` (the answer score), with
    // `probabilities.choice` as the full distribution.
    final Object? answers = raw['answers'];
    if (answers is Map) {
      final Object? intent = answers['intent'] ?? answers.values.firstOrNull;
      if (intent is Map) {
        final double? nested =
            asNumber(intent['answer_confidence']) ??
            asNumber(intent['confidence']);
        if (nested != null) return nested;
        final Object? probs = intent['probabilities'];
        if (probs is Map) {
          final Object? choiceDist =
              probs['choice'] ?? probs['choices'] ?? probs;
          if (choiceDist is Map) {
            double best = 0;
            for (final Object? v in choiceDist.values) {
              final double? n = asNumber(v);
              if (n != null && n > best) best = n;
            }
            if (best > 0) return best;
          }
        }
      }
    }

    final Object? ac = raw['answer_confidence'] ?? raw['confidence'];
    final double? direct = asNumber(ac);
    if (direct != null) return direct;
    if (ac is Map) {
      final double? docs = asNumber(ac['intent']);
      if (docs != null) return docs;
      for (final Object? v in ac.values) {
        final double? n = asNumber(v);
        if (n != null) return n;
      }
    }
    final Object? probabilities = raw['probabilities'];
    if (probabilities is Map) {
      final Object? intentDist = probabilities['intent'] ?? probabilities;
      if (intentDist is Map) {
        final Object? choiceDist =
            intentDist['choice'] ?? intentDist['choices'] ?? intentDist;
        if (choiceDist is Map) {
          double best = 0;
          for (final Object? v in choiceDist.values) {
            final double? n = asNumber(v);
            if (n != null && n > best) best = n;
          }
          if (best > 0) return best;
        }
      }
    }
    return 0;
  }

  /// Maps the chosen criterion text back to a catalog id. Exact ids,
  /// `"<id> — ..."` prefixes and the not-a-command option are all accepted;
  /// an unknown label becomes [kJevNoneLabel] with zero confidence (below the
  /// threshold, so the assistant answers).
  static String _resolveIntent(String choice) {
    final String c = choice.trim();
    if (c == kJevConversationLabel || kJevConversationLabel == c) {
      return kJevConversationLabel;
    }
    for (final JevCommand command in kJevCommands) {
      if (c == command.id) return command.id;
      if (c.startsWith('${command.id} —') ||
          c.startsWith('${command.id} -') ||
          c.startsWith('${command.id}:')) {
        return command.id;
      }
    }
    final Map<String, String> criteria = buildCriteria();
    final String? exact = criteria[c];
    if (exact != null) return exact;
    for (final JevCommand command in kJevCommands) {
      if (c.toLowerCase().contains(command.id)) return command.id;
    }
    if (c.toLowerCase().contains(kJevConversationLabel)) {
      return kJevConversationLabel;
    }
    return kJevNoneLabel;
  }
}
