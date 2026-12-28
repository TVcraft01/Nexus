// Round-twenty-one attacks on the phone URL path.
//
// A dropped/remote URL must not leave a footprint in the assistant log, the
// routine history or the device store. The marker `_headers_date` is a URL
// path token that previously leaked into `assistant_log.jsonl` through
// `QueryLog.remote(... request.arguments.toString())` and into `state.json`
// through `Routines.recordAction('open_url', ...)`. Both tests fail on that
// pre-fix code.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/text_safety.dart';

const String _marker = 'https://example.invalid/_headers_date?token=abc123';

void main() {
  test('redactUrlsInText strips URL tokens everywhere in a payload', () {
    expect(redactUrlsInText('Opening $_marker now'), 'Opening [url] now');
    expect(
      redactUrlsInText('see www.example.invalid/_headers_date and http://x/y'),
      'see [url] and [url]',
    );
    final Object? clean = redactUrlsInValue(<String, dynamic>{
      'peer': 'phone',
      'args': <String, dynamic>{
        'action': 'open_url',
        'url': _marker,
        'nested': <Object?>['ok', _marker],
      },
    });
    final String encoded = jsonEncode(clean);
    expect(encoded.contains('_headers_date'), isFalse);
    expect(encoded.contains('token=abc123'), isFalse);
    expect(encoded, contains('[url]'));
  });

  test('remote open.url leaves no marker in assistant_log.jsonl', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r21_log');
    addTearDown(() async {
      QueryLog.i.resetForTest();
      QueryLog.directoryOverride = null;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    QueryLog.directoryOverride = dir;
    QueryLog.flushDelay = const Duration(milliseconds: 10);

    // Exactly the call AssistantView._handleIncoming makes for a peer action.
    QueryLog.i.remote(
      'phone-1',
      'open_url',
      'approved',
      "{action: open_url, url: $_marker}",
    );
    // Trigger a flush: eight queued lines flush immediately.
    for (int i = 0; i < 7; i++) {
      QueryLog.i.write('probe', <String, dynamic>{
        'detail': 'repeat $_marker',
      });
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));

    final File log = File('${dir.path}/assistant_log.jsonl');
    expect(await log.exists(), isTrue, reason: 'log should still record the action');
    final String text = await log.readAsString();
    expect(text, contains('"kind":"remote"'));
    expect(text, contains('open_url'));
    expect(
      text.contains('_headers_date'),
      isFalse,
      reason: 'dropped URL leaked into assistant_log.jsonl',
    );
    expect(text.contains('token=abc123'), isFalse);
  });

  test('recordAction keeps open.url out of routine history and state.json',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r21_state');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    final Routines routines = Routines(store: store);
    await routines.ensureLoaded();

    final ActionObservation observation = await routines.recordAction(
      'open_url',
      <String, dynamic>{'url': _marker},
      label: 'Opening $_marker.',
    );
    expect(observation.label, isNot(contains('_headers_date')));
    expect(observation.params.isEmpty, isTrue);
    expect(routines.history, isEmpty);
    expect(store.routineHistory, isEmpty);

    // Even an allowed action carrying a URL in extra fields or label must not
    // copy it into persisted history.
    await routines.recordAction(
      'open_app',
      <String, dynamic>{'app_name': 'Browser', 'url': _marker},
      label: 'Opened Browser for $_marker.',
    );
    await store.save();
    final String persisted = await File(path).readAsString();
    expect(persisted.contains('_headers_date'), isFalse);
    expect(persisted.contains('token=abc123'), isFalse);

    // The private action itself is still executable and returns an observation.
    expect(canonicalRoutineAction('open_url'), 'open_url');
  });
}
