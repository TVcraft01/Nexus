import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;

import 'private_file.dart';
import 'text_safety.dart';
import 'watchdog_latch.dart';

/// A temporary but honest record of everything the assistant is asked and
/// how it answered, appended as JSON lines to app-private documents storage
/// so the raw questions can be read later — to improve matching and spot bugs
/// without guessing. Buffered and size-capped so it stays easy on the battery.
class QueryLog {
  QueryLog._();
  static final QueryLog i = QueryLog._();

  static const _maxBytes = 512 * 1024;
  static const String fileName = 'assistant_log.jsonl';
  @visibleForTesting
  static Duration flushDelay = const Duration(seconds: 3);

  /// Test seam: write the log in this folder instead of the platform folder.
  @visibleForTesting
  static Directory? directoryOverride;
  File? _file;
  int _clearGeneration = 0;
  final List<String> _pending = [];
  Timer? _flushTimer;
  // The flush is a filesystem write. A write that never returns used to leave
  // the flag set, and the log then went silent for the rest of the run — the
  // one thing a bug log must not do (see watchdog_latch.dart).
  final WatchdogLatch _writeLatch = WatchdogLatch(const Duration(seconds: 30));

  Future<File?> _resolve() async {
    final cached = _file;
    if (cached != null) return cached;
    // App-private documents storage only. Never use another folder: the
    // questions are private and must not outlive an app data wipe.
    for (final dir in await _candidateDirs()) {
      try {
        await dir.create(recursive: true);
        final f = File(
          '${dir.path}${Platform.pathSeparator}assistant_log.jsonl',
        );
        // One rolling page: past the cap we start fresh (the .1 keeps the old).
        if (await f.exists() && await f.length() > _maxBytes) {
          await f.rename('${f.path}.1');
          makePrivatePath('${f.path}.1');
        }
        makePrivatePath(f.path);
        return _file = f;
      } catch (_) {
        // Try the next candidate — logging must never break the assistant.
      }
    }
    return null;
  }

  Future<List<Directory>> _candidateDirs() async {
    // Keep the raw question log in app-private storage only. Shared storage
    // is readable by other apps with file access and survives app data wipe;
    // the app's documents folder is excluded from backup and private.
    final out = <Directory>[];
    final Directory? forced = directoryOverride;
    if (forced != null) {
      out.add(forced);
      return out;
    }
    try {
      out.add(await getApplicationDocumentsDirectory());
    } catch (_) {}
    return out;
  }

  /// Records one event. Fire-and-forget by design.
  void write(String kind, Map<String, dynamic> data) {
    // A URL is a pointer the user opened, not content for a diagnostic log:
    // strip every URL token before the line reaches disk, including values
    // inside nested maps/lists (remote action arguments, queries).
    final Map<String, dynamic> safe =
        redactUrlsInValue(data) as Map<String, dynamic>;
    _pending.add(
      jsonEncode({
        'ts': DateTime.now().toIso8601String(),
        'kind': kind,
        ...safe,
      }),
    );
    _flushTimer ??= Timer(flushDelay, _flush);
    if (_pending.length >= 8) unawaited(_flush());
  }

  /// Deletes the raw question log, its rotated page and anything still queued.
  /// Used by Settings → Privacy's Delete everything.
  Future<void> clear() async {
    _clearGeneration++;
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    final List<File> files = <File>[];
    final File? cached = _file;
    if (cached != null) {
      files.add(cached);
    } else if (directoryOverride != null) {
      files.add(
        File(
          '${directoryOverride!.path}${Platform.pathSeparator}assistant_log.jsonl',
        ),
      );
    } else {
      try {
        final Directory dir = await getApplicationDocumentsDirectory().timeout(
          const Duration(seconds: 1),
        );
        files.add(
          File('${dir.path}${Platform.pathSeparator}assistant_log.jsonl'),
        );
      } catch (_) {}
    }
    for (final File file in files) {
      await _deletePair(file);
    }
    _file = null;
  }

  Future<void> _deletePair(File file) async {
    for (final File target in <File>[file, File('${file.path}.1')]) {
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
    }
  }

  /// Cancels pending work so a test can end without dangling timers.
  @visibleForTesting
  void resetForTest() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
  }

  void ask(String input, String status, String route, String detail) => write(
    'ask',
    {'input': input, 'status': status, 'route': route, 'detail': detail},
  );

  void call(String contact, String outcome, {List<String>? candidates}) =>
      write('call', {
        'contact': contact,
        'outcome': outcome,
        '?candidates': candidates,
      });

  void learned(String phrase, String meaning) =>
      write('learned', {'phrase': phrase, 'meaning': meaning});

  void synced(
    String phrase,
    String meaning, {
    String? from,
    bool conflict = false,
  }) => write('sync', {
    'phrase': phrase,
    'meaning': meaning,
    'from': from,
    'conflict': conflict,
  });

  void fact(String op, String text) => write('fact', {'op': op, 'text': text});

  void syncedFact(String text, {String? from, bool conflict = false}) =>
      write('fact-sync', {'text': text, 'from': from, 'conflict': conflict});

  void remote(String from, String action, String approval, String detail) =>
      write('remote', {
        'from': from,
        'action': action,
        'approval': approval,
        'detail': detail,
      });

  /// Test override for [readAll]: the UI dream flow must complete inside
  /// fake-async widget tests, where real file IO never resolves.
  @visibleForTesting
  static Future<List<String>> Function()? readAllOverride;

  /// All recorded lines, oldest first — the dream pass's raw material.
  /// Includes the rotated page when present. Missing or unreadable history
  /// is skipped, never an error.
  Future<List<String>> readAll() async {
    final override = readAllOverride;
    if (override != null) return override();
    final f = await _resolve();
    if (f == null) return const [];
    final out = <String>[];
    for (final file in [File('${f.path}.1'), f]) {
      try {
        if (await file.exists()) {
          out.addAll(await file.readAsLines());
        }
      } catch (_) {}
    }
    return out;
  }

  Future<void> _flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_pending.isEmpty) return;
    if (!_writeLatch.acquire()) {
      // Another flush is still in flight; try again shortly instead of
      // leaving these lines with no timer.
      _flushTimer ??= Timer(flushDelay, _flush);
      return;
    }
    final int generation = _clearGeneration;
    final batch = List<String>.of(_pending);
    _pending.clear();
    bool failed = false;
    File? written;
    try {
      final f = await _resolve();
      if (f == null) {
        failed = true;
      } else if (generation != _clearGeneration) {
        // Delete everything ran while the file path was resolving. Drop this
        // batch instead of recreating the raw log after the wipe.
        _writeLatch.release();
        return;
      } else {
        await f.writeAsString(
          '${batch.join('\n')}\n',
          // no fsync per line — battery over durability here
          mode: FileMode.append,
        );
        makePrivatePath(f.path);
        written = f;
      }
    } catch (_) {
      // Never crash or nag for logging. Keep the batch to retry: a private
      // file that is briefly unwritable must not silently drop questions.
      failed = true;
    }
    if (failed) {
      // Bounded so a permanently unwritable file cannot grow memory without
      // limit. Newest lines win; put the failed batch back at the front.
      const int maxPending = 256;
      final List<String> retry = <String>[...batch, ..._pending];
      _pending
        ..clear()
        ..addAll(
          retry.length > maxPending
              ? retry.sublist(retry.length - maxPending)
              : retry,
        );
      _file = null;
    }
    _writeLatch.release();
    if (generation != _clearGeneration) {
      // A wipe started during the write: remove what the write put back.
      if (written != null) await _deletePair(written);
      _file = null;
      return;
    }
    if (_pending.isNotEmpty && _flushTimer == null) {
      _flushTimer = Timer(flushDelay, _flush);
    }
  }
}
