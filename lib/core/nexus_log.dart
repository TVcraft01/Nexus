// The diagnostic log that survives the session: a small in-memory ring and a
// file with the last 200 diagnostic lines. Only explicit NEXUS chat/command,
// microphone, speech and audio lines are written here; it is not a dump of all
// debug output, because other debug lines can contain a bridge token or a key.
library;

import 'dart:io' show Directory, File, Platform;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;

import 'private_file.dart';
import 'text_safety.dart' show redactUrlsInText;

/// How many lines the diagnostic file keeps. Old lines fall off the front.
const int kNexusLogLineLimit = 200;

/// The one sentence spoken and shown when no model endpoint can be reached.
const String kNoModelEndpointText =
    "I can't reach a model right now. Open Nexus on the PC and try again.";

/// The short-lived diagnostic ring plus its file. The app calls [install] at
/// launch, Dart code calls [line], and Android's native speech/audio lines
/// arrive through the method channel and land in the same file.
class NexusLog {
  NexusLog._();

  static const MethodChannel _channel = MethodChannel('dev.nexus.nexus/diag');

  static final List<String> _lines = <String>[];
  static bool _installed = false;
  static bool _writing = false;
  static bool _dirty = false;
  static Future<void> _writeChain = Future<void>.value();
  static String? _path;

  /// Test seam: write to this exact file instead of the platform folder.
  @visibleForTesting
  static String? fileOverride;

  /// Test seam: write `nexus.log` in this folder.
  @visibleForTesting
  static Directory? directoryOverride;

  /// The last [kNexusLogLineLimit] diagnostic lines, oldest first.
  static List<String> get lines => List<String>.unmodifiable(_lines);

  /// The file last written, when one was written.
  static String? get filePath => _path;

  /// Wires the native bridge once. Safe to call on every launch.
  static void install() {
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method != 'line') return null;
      final Object? args = call.arguments;
      final Object? text = args is Map ? args['line'] : args;
      if (text is String) platformLine(text);
      return null;
    });
  }

  /// A diagnostic line from Dart: printed to logcat and kept in the file.
  ///
  /// Lines without a known diagnostic prefix are dropped. A continuation
  /// line (spoken text arriving in two writes) has no prefix, so it can never
  /// reach logcat or the file even when the first write ended mid-quote.
  static void line(String message) {
    final String clean = _singleLine(_sanitize(message));
    if (clean.isEmpty || !_allowedPrefix(clean)) return;
    debugPrint(clean);
    _append(clean);
  }

  /// A line Android already wrote to logcat. Only the diagnostic prefixes are
  /// accepted so a native call can never put a secret in the file.
  static void platformLine(String message) {
    final String clean = _singleLine(_sanitize(message));
    if (clean.isEmpty || !_allowedPrefix(clean)) return;
    _append(clean);
  }

  /// The same redaction used for the diagnostic log, for the in-memory
  /// Developer Logs ring that captures raw `debugPrint` output.
  static String sanitizeForDisplay(String message) => _sanitize(message);

  static bool _allowedPrefix(String line) {
    final String lower = line.toLowerCase();
    return lower.startsWith('nexus chat:') ||
        lower.startsWith('nexus command:') ||
        lower.startsWith('nexus voice:') ||
        lower.startsWith('nexus clarify:') ||
        lower.startsWith('nexus training:') ||
        lower.startsWith('nexus wake:') ||
        lower.startsWith('nexus routine:') ||
        lower.startsWith('nexus listen:') ||
        lower.startsWith('nexus swipe:') ||
        lower.startsWith('mic:') ||
        lower.startsWith('speech:') ||
        lower.startsWith('audio:');
  }

  static String _singleLine(String text) =>
      text.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

  static bool _isWordChar(String ch) =>
      RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(ch);

  /// Positions of straight single quotes that are quote delimiters rather
  /// than apostrophes inside a word (didn't, don't).
  static List<int> _singleQuotePositions(String text) {
    final List<int> out = <int>[];
    for (int i = 0; i < text.length; i++) {
      if (text[i] != "'") continue;
      final bool apostrophe =
          i > 0 &&
          i + 1 < text.length &&
          _isWordChar(text[i - 1]) &&
          _isWordChar(text[i + 1]);
      if (!apostrophe) out.add(i);
    }
    return out;
  }

  static String _redactStraightDouble(String text) {
    final int first = text.indexOf('"');
    if (first < 0) return text;
    final int last = text.lastIndexOf('"');
    if (last == first) {
      return '${text.substring(0, first)}[redacted]';
    }
    return '${text.substring(0, first)}"[redacted]"${text.substring(last + 1)}';
  }

  static String _redactCurlyDouble(String text) {
    String out = text;
    final int first = out.indexOf('“');
    final int last = out.lastIndexOf('”');
    if (first >= 0 && last > first) {
      out = '${out.substring(0, first)}“[redacted]”${out.substring(last + 1)}';
    }
    final int leftover = out.indexOf(RegExp(r'[“”]'));
    if (leftover >= 0) {
      out = '${out.substring(0, leftover)}[redacted]';
    }
    return out;
  }

  static String _redactStraightSingle(String text) {
    final List<int> positions = _singleQuotePositions(text);
    if (positions.isEmpty) return text;
    if (positions.length == 1) {
      return '${text.substring(0, positions.first)}[redacted]';
    }
    return "${text.substring(0, positions.first)}'[redacted]'${text.substring(positions.last + 1)}";
  }

  static String _redactCurlySingle(String text) {
    final int open = text.indexOf('‘');
    if (open >= 0) {
      final int close = text.lastIndexOf('’');
      if (close > open) {
        return '${text.substring(0, open)}‘[redacted]’${text.substring(close + 1)}';
      }
      return '${text.substring(0, open)}[redacted]';
    }
    // Some recognizers emit two right single quotes: ’private’.
    final List<int> positions = <int>[];
    for (int i = 0; i < text.length; i++) {
      if (text[i] != '’') continue;
      final bool openerLike = i == 0 || !_isWordChar(text[i - 1]);
      if (openerLike) positions.add(i);
    }
    if (positions.isEmpty) return text;
    if (positions.length == 1) {
      return '${text.substring(0, positions.first)}[redacted]';
    }
    final int last = positions.last;
    return '${text.substring(0, positions.first)}’[redacted]’${text.substring(last + 1)}';
  }

  static String _redactBackticks(String text) {
    final int first = text.indexOf('`');
    if (first < 0) return text;
    final int last = text.lastIndexOf('`');
    if (last == first) return '${text.substring(0, first)}[redacted]';
    return '${text.substring(0, first)}`[redacted]`${text.substring(last + 1)}';
  }

  /// Replaces every supported quote style, including nested and malformed
  /// quotes. For a nested or repeated pair the whole span from the first
  /// opener to the last closer is redacted so the middle cannot survive; an
  /// unmatched opener cuts the rest of the line.
  static String _redactQuotes(String text) {
    String out = _redactStraightDouble(text);
    out = _redactCurlyDouble(out);
    out = _redactStraightSingle(out);
    out = _redactCurlySingle(out);
    out = _redactBackticks(out);
    return out;
  }

  /// True when [message] has an opener with no matching closer. LogService
  /// uses this to keep a quote that spans several debugPrint writes from
  /// dropping its continuation text into the Developer Logs ring.
  static bool hasUnclosedQuote(String message) {
    final String text = _singleLine(message);
    int count(String ch) {
      int n = 0;
      for (int i = 0; i < text.length; i++) {
        if (text[i] == ch) n++;
      }
      return n;
    }

    if (count('"').isOdd || count('`').isOdd) return true;
    if (count('“') > count('”') || count('”') > count('“')) return true;
    if (_singleQuotePositions(text).length.isOdd) return true;
    if (count('‘') > count('’') || count('’') > count('‘')) {
      // Apostrophes in normal words count as ’, so only a real unmatched
      // curly single opener counts as an open quote here.
      if (text.contains('‘')) return true;
    }
    return false;
  }

  /// True when the line carries any quote character; LogService uses it to
  /// end a multi-write continuation once the closing quote arrives.
  static bool containsQuoteCharacter(String message) =>
      message.contains(RegExp(r'["\x27`“”‘’]'));

  static String _sanitize(String message) {
    String out = _singleLine(message);
    // A link opened or dropped into the app is never diagnostic content.
    out = redactUrlsInText(out);
    // Never let a voiceprint number, token, key or password reach the file.
    out = out.replaceAllMapped(
      RegExp(
        r'\b(voiceprint|embedding)\b(\s*[:=]\s*)(\[[^\]]*\]|(?!\d+ numbers\b)\S+)',
        caseSensitive: false,
      ),
      (Match m) => '${m[1]}${m[2]}[redacted]',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'\b(token|secret|password|passcode|api[_-]?key|private[_-]?key)\b(\s*[:=]\s*)(\S+)',
        caseSensitive: false,
      ),
      (Match m) => '${m[1]}${m[2]}[redacted]',
    );
    out = out.replaceAllMapped(
      RegExp(r'\bBearer\s+\S+', caseSensitive: false),
      (_) => 'Bearer [redacted]',
    );
    // Heard voice text is private: keep the diagnostic event, not the words.
    // This runs for every prefix and mixed case, and handles unclosed quotes
    // by dropping the rest of the line.
    out = _redactQuotes(out);
    // Interim microphone words can include a challenge answer or a private
    // command: never keep the words themselves.
    out = out.replaceAllMapped(
      RegExp(r'^(mic:partial)\s+.*$', caseSensitive: false),
      (Match m) => '${m[1]} [redacted]',
    );
    // Chat reply previews and error details are unquoted or can contain an
    // exception message with private text or a file path.
    out = out.replaceAllMapped(
      RegExp(r'^NEXUS chat: text .*$', caseSensitive: false),
      (_) => 'NEXUS chat: text [redacted]',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'^NEXUS chat: error kind=([a-z_]+) detail=.*$',
        caseSensitive: false,
      ),
      (Match m) => 'NEXUS chat: error kind=${m[1]} detail=[redacted]',
    );
    // Action outcomes and device results are free text (contacts, file names,
    // replies). Keep only the action name and its result word.
    out = out.replaceAllMapped(
      RegExp(
        r'^(ACTION:\s+)([a-z_]+)\s+(ok|failed|refused)\s+—\s+.*$',
        caseSensitive: false,
      ),
      (Match m) => '${m[1]}${m[2]} ${m[3]} — [redacted]',
    );
    // Long mixed tokens that look like base64 or hashes carry no diagnostic
    // value and could be a pasted secret. Class names and model ids are shorter.
    out = out.replaceAllMapped(
      RegExp(
        r'\b(?=[A-Za-z0-9+/]{16,}={0,2}\b)(?=[A-Za-z0-9+/]*[0-9+/])[A-Za-z0-9+/]+={0,2}',
      ),
      (_) => '[redacted]',
    );
    // A free-form tail on a command result or device notice can contain a
    // file name, contact or spoken reply. Keep the structured event only.
    out = out.replaceAllMapped(
      RegExp(r'^(NEXUS command: .* — ).*$', caseSensitive: false),
      (Match m) => '${m[1]}[redacted]',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'^(NEXUS command: .* parsed, sending to ).*$',
        caseSensitive: false,
      ),
      (Match m) => '${m[1]}[redacted]',
    );
    // Only known diagnostic shapes may keep an unquoted tail. Anything else
    // after an allowed prefix is treated as private speech and redacted.
    out = _enforcePrefixShape(out);
    return out;
  }

  static const Set<String> _knownLabels = <String>{
    'your music folder',
    'music',
    'pause music',
    'next song',
    'previous song',
    'restart song',
    'torch',
    'torch off',
    'the time',
    'the date',
    'a screenshot',
    'a timer for five minutes',
    'an alarm for one',
    'an alarm for two',
    'an alarm for three',
    'an alarm for four',
    'an alarm for five',
    'an alarm for six',
    'an alarm for seven',
    'an alarm for eight',
    'an alarm for nine',
    'an alarm for ten',
    'an alarm for eleven',
    'an alarm for twelve',
  };

  static const Set<String> _knownCanonicals = <String>{
    'open music folder',
    'play music',
    'pause music',
    'next song',
    'previous song',
    'restart song',
    'flashlight',
    'torch',
    'turn on the torch',
    'turn off the torch',
    'what time is it',
    'what is the date',
    'take a screenshot',
    'set a timer for five minutes',
  };

  static const Set<String> _knownActions = <String>{
    'call_contact',
    'send_message',
    'restart_song',
    'set_wifi',
    'set_bluetooth',
    'set_flashlight',
    'set_timer',
    'call_number',
    'get_battery_level',
    'set_volume',
    'set_alarm',
    'show_alarms',
    'cancel_alarms',
    'cancel_timers',
    'send_sms',
    'send_email',
    'next_song',
    'previous_song',
    'navigate_to',
    'open_app',
    'screenshot',
    'tell_joke',
    'get_time',
    'play_music',
    'pause_music',
    'swipe_up',
    'swipe_down',
    'swipe_left',
    'swipe_right',
    'scroll_top',
    'scroll_bottom',
    'go_back',
    'go_home',
    'open_music_folder',
    'open_audio_file',
    'set_brightness',
  };

  static bool _safeAction(String value) => _knownActions.contains(value);

  static bool _safeCommandRoute(String body) {
    final Match? route = RegExp(
      r'^"\[redacted\]" -> phone action ([a-z_]+)(?: (state|mode|level)=([a-z0-9_]+))?$',
    ).firstMatch(body);
    if (route != null) {
      if (!_safeAction(route.group(1)!)) return false;
      if (route.group(2) == null) return true;
      if (route.group(2) == 'level')
        return RegExp(r'^\d+$').hasMatch(route.group(3)!);
      return RegExp(r'^(toggle|on|off|up|down|mute|play|pause)$')
          .hasMatch(route.group(3)!);
    }
    final Match? result = RegExp(
      r'^result ([a-z_]+) (ok|failed) — \[redacted\]$',
    ).firstMatch(body);
    if (result != null) return _safeAction(result.group(1)!);
    return false;
  }

  /// Exact model names this app knows how to route to. A model id is a
  /// closed set, not a free string: otherwise `llama3.2:<private>` would be
  /// accepted as a shape and carry speech into the log.
  static const Set<String> _knownModels = <String>{
    'm',
    'local',
    'llama3.2',
    'llama3.2:3b',
    'llama3.2:1b',
    'qwen2.5:3b',
    'qwen2.5:1.5b',
    'qwen2.5-0.5b',
    'qwen2.5-1.5b',
    'llama-3.2-1b',
    'llama-3.2-3b',
    'smollm2-360m',
    'dolphin3.0-llama3.2-1b',
    'dolphin3.0-qwen2.5-0.5b',
  };

  static bool _safeModel(String value) => _knownModels.contains(value);

  /// App labels that are known fixed command targets. A label from speech is
  /// never accepted as free text; only these fixed words and the grammar's
  /// own labels pass.
  static const Set<String> _knownAppLabels = <String>{
    'Musify',
    'Musicify',
    'Music',
    'Chrome',
    'Google Maps',
    'Maps',
    'Spotify',
    'YouTube',
    'Files',
    'Camera',
    'Settings',
    'Gallery',
    'Phone',
    'Messages',
    'Clock',
    'Calendar',
    'Gmail',
    'Drive',
    'Photos',
    'Play Store',
    'Calculator',
    'Contacts',
  };

  static bool _safeLabel(String value) =>
      _knownLabels.contains(value) || _knownAppLabels.contains(value);

  static const Set<String> _knownErrorTypes = <String>{
    'AgentServiceError',
    'ArgumentError',
    'AssertionError',
    'ConcurrentModificationError',
    'DatabaseException',
    'Error',
    'Exception',
    'FileSystemException',
    'FormatException',
    'HandshakeException',
    'HttpException',
    'IOException',
    'InsufficientMemoryException',
    'MissingPluginException',
    'ModelNotFoundException',
    'NoSuchMethodError',
    'OSError',
    'Object',
    'OfflinePairingException',
    'OllamaException',
    'OllamaUnavailable',
    'OnDeviceAiException',
    'PathAccessException',
    'PathNotFoundException',
    'PlatformException',
    'PostgrestException',
    'RangeError',
    'SocketException',
    'SplitModelException',
    'SplitProtocolException',
    'SshFailure',
    'StateError',
    'TierNotApproved',
    'TimeoutException',
    'TlsException',
    'ToolRefused',
    'TypeError',
    'UnimplementedError',
    'UnsupportedError',
    'VisionFailed',
    'VisionUnavailable',
  };

  /// Exact error class names only. A private word is not an error type: an
  /// allow-by-shape rule would carry speech through `(_MyPrivatePhrase)`.
  static bool _safeErrorType(String value) => _knownErrorTypes.contains(value);

  /// Fixed snake_case identifiers that appear in real diagnostic lines.
  static const Set<String> _knownDiagnosticIdentifiers = <String>{
    'agent_action',
    'agent_result',
    'brain_ask',
    'brain_answer',
    'chat_sync',
    'file_get',
    'file_list',
    'open_audio_file',
    'open_music_folder',
    'pair_request',
    'qr_accept',
    'qr_request',
    'screen_capture',
    'set_flashlight',
    'swipe_down',
    'swipe_left',
    'swipe_right',
    'swipe_up',
  };

  /// Fixed words that may appear in diagnostic lines from other modules. Any
  /// other word is replaced with [redacted], so a free phrase cannot ride
  /// through the Developer Logs ring as an unknown prefix.
  static const Set<String> _diagnosticWords = <String>{
    'a',
    'about',
    'accepted',
    'access',
    'action',
    'actions',
    'after',
    'again',
    'all',
    'already',
    'an',
    'and',
    'announce',
    'announced',
    'answer',
    'append',
    'appended',
    'are',
    'as',
    'at',
    'attach',
    'attachments',
    'audio',
    'available',
    'back',
    'bad',
    'be',
    'been',
    'before',
    'bind',
    'bound',
    'brain',
    'button',
    'by',
    'bytes',
    'camera',
    'can',
    'cannot',
    'capture',
    'captured',
    'certificate',
    'chat',
    'check',
    'checked',
    'clarify',
    'client',
    'close',
    'closed',
    'code',
    'command',
    'complete',
    'completed',
    'connect',
    'connection',
    'control',
    'could',
    'count',
    'create',
    'created',
    'data',
    'decode',
    'decoded',
    'delete',
    'deleted',
    'denied',
    'device',
    'devices',
    'directory',
    'discovery',
    'done',
    'down',
    'download',
    'dropped',
    'during',
    'else',
    'empty',
    'encode',
    'encoded',
    'engine',
    'error',
    'every',
    'failed',
    'failure',
    'file',
    'files',
    'finish',
    'finished',
    'flag',
    'folder',
    'for',
    'from',
    'gallery',
    'granted',
    'had',
    'handshake',
    'has',
    'have',
    'headless',
    'host',
    'hz',
    'id',
    'identity',
    'if',
    'in',
    'install',
    'installed',
    'integer',
    'invalid',
    'ios',
    'iroh',
    'is',
    'isolate',
    'it',
    'its',
    'key',
    'kind',
    'launch',
    'launched',
    'legacy',
    'length',
    'less',
    'level',
    'line',
    'linux',
    'listen',
    'listener',
    'listening',
    'load',
    'loaded',
    'local',
    'logs',
    'macos',
    'made',
    'make',
    'may',
    'mesh',
    'mic',
    'might',
    'missing',
    'mode',
    'model',
    'models',
    'more',
    'ms',
    'music',
    'native',
    'network',
    'new',
    'no',
    'not',
    'now',
    'number',
    'numbers',
    'of',
    'off',
    'ok',
    'old',
    'on',
    'once',
    'only',
    'open',
    'opened',
    'or',
    'out',
    'pair',
    'paired',
    'pairing',
    'parse',
    'parsed',
    'path',
    'pc',
    'peer',
    'peers',
    'per',
    'permission',
    'phone',
    'pin',
    'pinned',
    'plain',
    'platform',
    'port',
    'preferences',
    'prompt',
    'question',
    'ready',
    'received',
    'redacted',
    'refused',
    'rejected',
    'relay',
    'remote',
    'remove',
    'removed',
    'request',
    'response',
    'retry',
    'retrying',
    'rotate',
    'rotated',
    'routine',
    'save',
    'saved',
    'scan',
    'scanned',
    'screen',
    'secure',
    'send',
    'sent',
    'server',
    'set',
    'settings',
    'should',
    'size',
    'socket',
    'source',
    'speech',
    'split',
    'stage',
    'start',
    'started',
    'state',
    'step',
    'still',
    'stop',
    'stopped',
    'store',
    'success',
    'succeeded',
    'swipe',
    'sync',
    'system',
    'target',
    'than',
    'that',
    'the',
    'then',
    'these',
    'they',
    'this',
    'those',
    'through',
    'time',
    'timeout',
    'timed',
    'times',
    'to',
    'token',
    'too',
    'training',
    'try',
    'trying',
    'turned',
    'unknown',
    'unavailable',
    'update',
    'updater',
    'up',
    'upload',
    'use',
    'used',
    'using',
    'via',
    'visible',
    'voice',
    'wait',
    'waiting',
    'wake',
    'was',
    'web',
    'were',
    'while',
    'will',
    'windows',
    'wipe',
    'wiped',
    'with',
    'without',
    'worker',
    'working',
    'would',
    'write',
    'writer',
    'writing',
    'wrong',
  };

  static bool _safeDiagnosticToken(String raw) {
    if (raw == '[redacted]' || raw == '"[redacted]"') return true;
    if (_knownErrorTypes.contains(raw)) return true;
    // A parenthesised error type: `(FileSystemException)`.
    if (raw.length > 2 && raw.startsWith('(') && raw.endsWith(')')) {
      return _safeErrorType(raw.substring(1, raw.length - 1));
    }
    // Numbers, timestamps, sizes, addresses and ports carry no speech.
    if (RegExp(
      r'^[-+]?\d+(?:[.,:/]\d+)*(?:ms|s|dB|Hz|MB|KB|GB|bytes|chars|fps|%|\))?[,.:;)]?$',
    ).hasMatch(raw)) {
      return true;
    }
    if (RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z?$')
        .hasMatch(raw)) {
      return true;
    }
    if (RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}(?::\d{1,5})?$').hasMatch(raw)) {
      return true;
    }
    final String lower = raw.toLowerCase();
    if (_diagnosticWords.contains(lower)) return true;
    if (_knownDiagnosticIdentifiers.contains(raw)) return true;
    if (_knownActions.contains(raw)) return true;
    return false;
  }

  /// Free text from an unknown prefix is word-scrubbed: known diagnostic words
  /// and values stay, any other word becomes [redacted].
  static String _scrubDiagnosticBody(String body) {
    final List<String> words = body.split(RegExp(r'\s+'));
    final List<String> out = <String>[];
    bool changed = false;
    for (final String word in words) {
      if (word.isEmpty) continue;
      final String trimmed = word.replaceAll(
        RegExp(r'^[\[(\"\x27,.;:]+|[\])\"\x27,.;:]+$'),
        '',
      );
      if (trimmed.isEmpty) {
        out.add(word);
        continue;
      }
      final String prefix = word.substring(0, word.indexOf(trimmed));
      final String suffix = word.substring(
        word.indexOf(trimmed) + trimmed.length,
      );
      if (_safeDiagnosticToken(trimmed)) {
        out.add(word);
      } else {
        changed = true;
        out.add('$prefix[redacted]$suffix');
      }
    }
    if (!changed) return body;
    return out.join(' ');
  }

  static bool _safeCanonical(String value) {
    if (_knownCanonicals.contains(value)) return true;
    if (value.startsWith('set an alarm for ')) {
      return _knownLabels.contains('an alarm for ${value.substring(17)}');
    }
    if (value.startsWith('open ')) return _safeLabel(value.substring(5));
    return false;
  }

  static bool _safeChatRequestBody(String body) {
    final List<String> parts = body.split(RegExp(r'\s+'));
    if (parts.length != 5 || parts[0] != 'request') return false;
    if (parts[1] != '"[redacted]"') return false;
    if (!parts[2].startsWith('model=') || !_safeModel(parts[2].substring(6))) {
      return false;
    }
    if (!RegExp(r'^endpoint=(pc|phone|local)$').hasMatch(parts[3])) {
      return false;
    }
    return RegExp(r'^surface=(chat|voice)$').hasMatch(parts[4]);
  }

  static bool _safeChatReplyBody(String body) {
    final List<String> parts = body.split(RegExp(r'\s+'));
    if (parts.length < 4 || parts[0] != 'reply') return false;
    if (!parts[1].startsWith('model=') || !_safeModel(parts[1].substring(6))) {
      return false;
    }
    if (!RegExp(r'^chars=\d+$').hasMatch(parts[2])) return false;
    if (!RegExp(r'^ms=\d+$').hasMatch(parts[3])) return false;
    for (final String part in parts.skip(4)) {
      if (part.startsWith('local-small:')) {
        if (!_safeModel(part.substring(12))) return false;
      } else if (part == 'fallback=pc' ||
          part == 'fallback=phone' ||
          part == 'peer=mesh' ||
          part == 'peer=PC') {
        continue;
      } else {
        return false;
      }
    }
    return true;
  }

  static bool _safeCommandBody(String body) {
    final Match? ambiguous = RegExp(r'^ambiguous "\[redacted\]" options=(.+)$')
        .firstMatch(body);
    if (ambiguous != null) {
      final List<String> options = ambiguous.group(1)!.split('|');
      return options.isNotEmpty && options.every(_safeLabel);
    }
    final Match? guess = RegExp(r'^guess "\[redacted\]" -> (.+)$')
        .firstMatch(body);
    if (guess != null) return _safeCanonical(guess.group(1)!);
    final Match? picked = RegExp(r'^answer "\[redacted\]" picked=(.+)$')
        .firstMatch(body);
    if (picked != null) {
      final String value = picked.group(1)!;
      return value == 'none' || _safeLabel(value);
    }
    return false;
  }

  static String _enforcePrefixShape(String line) {
    final int colon = line.indexOf(':');
    if (colon < 0) return line;
    final String prefix = line.substring(0, colon + 1);
    final String lower = prefix.toLowerCase();
    final String body = line.substring(colon + 1).trim();
    bool any(List<String> patterns) =>
        patterns.any((String p) => RegExp(p).hasMatch(body));

    switch (lower) {
      case 'nexus chat:':
        if (body == 'text [redacted]' ||
            body == 'dropped bad reply; retry 1/1' ||
            _safeChatRequestBody(body) ||
            _safeChatReplyBody(body) ||
            RegExp(
              r'^error kind=(no_endpoint|empty_reply|timeout|http|decode|model|tts) detail=\[redacted\]$',
            ).hasMatch(body)) {
          return line;
        }
        break;
      case 'nexus command:':
        if (_safeCommandBody(body) ||
            _safeCommandRoute(body) ||
            any(<String>[
              r'^transcript "\[redacted\]"( \(\d+ parts\))?$',
              r'^bare wake -> "\[redacted\]"$',
              r'^not a command, sending to chat$',
              r'^"\[redacted\]" -> (pc|notice|chat|bare wake)$',
              r'^"\[redacted\]" result (ok|failed|notice) — \[redacted\]$',
              r'^"\[redacted\]" result failed — PC not reachable$',
              r'^"\[redacted\]" parsed, sending to \[redacted\]$',
              r'^"\[redacted\]" not understood$',
            ])) {
          return line;
        }
        break;
      case 'nexus listen:':
        if (any(<String>[
          r'^(open window answer|window action blocked) (\[redacted\]|"\[redacted\]")( kind=(time|date|day|battery|alarms|timers|capabilities))?$',
        ])) {
          return line;
        }
        break;
      case 'nexus routine:':
        if (any(<String>[
          r'^offer "\[redacted\]"$',
          r'^run "\[redacted\]" steps=\d+$',
        ])) {
          return line;
        }
        break;
      case 'nexus wake:':
        if (any(<String>[
          r'^(voice refused|voice challenge not answered; refused|heard nothing after wake|heard nothing after bare wake|background runner listening|background runner could not start|mic busy, paused|mic free, resumed|engine init failed|native audio loop refused|stopped|silence timeout, back to idle|no wake word on this platform, not starting)$',
          r'^background transcript (\[redacted\]|"\[redacted\]")$',
          r'^bare wake -> "\[redacted\]"$',
          r'^threshold \d+\.\d+( \((default|trained)\))?$',
          r'^listening for "\[redacted\]"$',
          r'^detected "\[redacted\]"$',
          r'^heard "\[redacted\]" but voice refused$',
        ])) {
          return line;
        }
        final Match? wakeFail = RegExp(
          r'^background (listen|handling) failed \(([^()]*)\)$',
        ).firstMatch(body);
        if (wakeFail != null && _safeErrorType(wakeFail.group(2)!)) {
          return line;
        }
        break;
      case 'nexus voice:':
        if (any(<String>[
          r'^voiceprint=\[redacted\] token=\[redacted\]$',
          r'^model (ready|failed \(-?\d+\))$',
          r'^no voiceprint saved \(wake only\)$',
          r'^speaker model unavailable — wakes refused until it loads$',
          r'^voiceprint ready \(\d+ numbers, bar \d+\.\d+\)$',
          r'^first-open prompt (shown|dismissed|-> training)$',
          r'^refused wake$',
          r'^old-style voiceprint ignored — retrain to turn the voice check back on$',
        ])) {
          return line;
        }
        final Match? voiceFail = RegExp(
          r'^could not (read|save) prompt flag \(([^()]*)\)$',
        ).firstMatch(body);
        if (voiceFail != null && _safeErrorType(voiceFail.group(2)!)) {
          return line;
        }
        break;
      case 'nexus clarify:':
        if (any(<String>[
          r'^dropped "\[redacted\]" by reply guard$',
          r'^cancelled by "\[redacted\]"$',
          r'^voice answer "\[redacted\]" -> "\[redacted\]"$',
          r'^(guard|unmatched) again — buttons stay$',
          r'^(guard|unmatched) — asking once more$',
        ])) {
          return line;
        }
        break;
      case 'nexus training:':
        if (any(<String>[
          r'^noise \d+\.\d+ rms=\d+ room=\d+\.\ds$',
          r'^waiting for line \d+ of \d+$',
          r'^line \d+ not captured \((speech peak rms \d+, room rms \d+, no voice|speech was heard but no voiceprint could be made)\)$',
          r'^line \d+ "\[redacted\]" score=\d+\.\d+ audio=\d+\.\d+s voiceprint=\d+ numbers noisy=(yes|skipped)$',
          r'^speech check skipped \(no recognizer\)$',
          r'^speech check "\[redacted\]" heard "\[redacted\]" matched=\d+/\d+ (ok|not matched)$',
          r'^wake loop failed to restart after speech check$',
          r'^voiceprint incomplete \(\d+/\d+ samples\)$',
          r'^saved mean=\d+\.\d+ lowest=\d+\.\d+ threshold=\d+\.\d+ voiceprint=\d+ numbers from \d+ clean \+ \d+ noisy vectors$',
        ])) {
          return line;
        }
        break;
      case 'nexus swipe:':
        if (RegExp(
          r'^(swipe_up|swipe_down|swipe_left|swipe_right|scroll_top|scroll_bottom|go_back|go_home) (requested|ok|failed)$',
        ).hasMatch(body)) {
          return line;
        }
        break;
      case 'mic:':
        if (any(<String>[
          r'^partial \[redacted\]$',
          r'^start \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z? mode=(continuous|oneShot|live|wake|talking|clarify)( attempt=\d+)?$',
          r'^stop \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z? reason=(empty|final|stopped|timeout|error|background|cancelled|closed)$',
          r'^(release|settle) \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z?$',
          r'^(wake command window closed|talking window closed|talking silence, asking for the transcript|wake silence, asking for the transcript|clarify silence, asking for the transcript|clarify fallback no recognizer|clarify fallback mic refused|clarify window closed|clarify silence — buttons stay)$',
        ])) {
          return line;
        }
        break;
      case 'speech:':
        if (any(<String>[
          r'^played listening cue$',
          r'^played clip \(\d+ frames at \d+ Hz\)$',
          r'^heard \d+ chars \(peak -?\d+dB\)$',
          r'^partial \d+ chars$',
          r'^nothing recognized \(error -?\d+, peak -?\d+dB\)$',
          r'^listening on-device \(no network\)$',
          r'^listening via the system recognizer$',
          r'^finishing for the transcript$',
          r'^stopped by the user$',
        ])) {
          return line;
        }
        break;
      case 'audio:':
        if (any(<String>[
          r'^music (ducked|restored) \d+ -> \d+$',
          r'^music restored on exit -> \d+$',
        ])) {
          return line;
        }
        break;
      case 'action:':
        final Match? action = RegExp(
          r'^([a-z_]+) (ok|failed|refused) — \[redacted\]$',
        ).firstMatch(body);
        if (action != null && _safeAction(action.group(1)!)) {
          return line;
        }
        break;
      case 'fast:':
        if (RegExp(r'^set_flashlight ok in \d+ms$').hasMatch(body)) {
          return line;
        }
        break;
      case 'test:':
        if (body == 'developer logs are visible') return line;
        break;
      default:
        // Never pass an unknown prefix through as free text. The body is
        // scrubbed word by word, so a private phrase cannot hide behind a
        // prefix that has no shape of its own.
        return '$prefix ${_scrubDiagnosticBody(body)}';
    }
    return '$prefix [redacted]';
  }

  static void _append(String line) {
    _lines.add(line);
    if (_lines.length > kNexusLogLineLimit) {
      _lines.removeRange(0, _lines.length - kNexusLogLineLimit);
    }
    _scheduleWrite();
  }

  static void _scheduleWrite() {
    _dirty = true;
    if (_writing) return;
    _writing = true;
    _writeChain = _drain();
  }

  static Future<void> _drain() async {
    try {
      while (_dirty) {
        _dirty = false;
        await _writeNow();
      }
    } finally {
      _writing = false;
    }
  }

  static Future<void> _writeNow() async {
    final File? file = await _resolveFile();
    if (file == null) return;
    final File tmp = File('${file.path}.tmp');
    try {
      await file.parent.create(recursive: true);
      makePrivatePath(file.parent.path, mode: '700');
      await tmp.writeAsString('${_lines.join('\n')}\n', flush: true);
      makePrivatePath(tmp.path);
      await tmp.rename(file.path);
      makePrivatePath(file.path);
      _path = file.path;
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      // A full or read-only disk must never break the assistant.
    }
  }

  static Future<File?> _resolveFile() async {
    if (fileOverride != null) return File(fileOverride!);
    try {
      final Directory dir = directoryOverride ??
          await getApplicationDocumentsDirectory();
      return File('${dir.path}/nexus.log');
    } catch (_) {
      return null;
    }
  }

  /// Waits for every queued write to finish. Tests call this before reading.
  @visibleForTesting
  static Future<void> flush() async {
    await _writeChain;
    await _writeNow();
  }

  /// Forgets the ring and the file override. Tests only.
  @visibleForTesting
  static void resetForTest() {
    _lines.clear();
    _dirty = false;
    _writing = false;
    _writeChain = Future<void>.value();
    _path = null;
    fileOverride = null;
    directoryOverride = null;
  }
}
