// Round-twenty-two attacks on URL redaction breadth and storage surfaces.
//
// A URL must not survive in logs, routine history, chat history, reminders,
// notifications, sync offers, memory facts or the agent run log — whether it
// is plain, percent-encoded, base64-looking, split across fields, nested in
// JSON, or inside an error/stack trace.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent/approval_gate.dart' show GateDecision;
import 'package:nexus/core/agent/risk.dart' show RiskTier;
import 'package:nexus/core/agent/run_log.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/location_reminders.dart';
import 'package:nexus/core/memory.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/core/text_safety.dart';

const String _marker = 'https://example.invalid/_r22_marker?token=r22secret';
const String _needle = '_r22_marker';
const String _secret = 'r22secret';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('helper catches plain, percent, base64, escaped, split and nested URLs',
      () {
    final List<String> forms = <String>[
      _marker,
      Uri.encodeComponent(_marker),
      Uri.encodeComponent(Uri.encodeComponent(_marker)),
      base64Encode(utf8.encode(_marker)),
      base64UrlEncode(utf8.encode(_marker)).replaceAll('=', ''),
      jsonEncode(_marker).replaceAll('/', r'\/'),
      'see ${Uri.encodeComponent(_marker)} now',
      'see ${base64Encode(utf8.encode(_marker))} now',
    ];
    for (final String form in forms) {
      final String clean = redactUrlsInText(form);
      expect(clean.contains(_needle), isFalse, reason: 'leaked in: $form');
      expect(clean.contains(_secret), isFalse, reason: 'leaked in: $form');
      expect(containsUrlInValue(form), isTrue, reason: 'missed: $form');
    }

    final Map<String, dynamic> split = <String, dynamic>{
      'scheme': 'https',
      'host': 'example.invalid',
      'path': '/$_needle',
      'query': 'token=$_secret',
    };
    final Object? cleanSplit = redactUrlsInValue(split);
    expect(jsonEncode(cleanSplit).contains(_needle), isFalse);
    expect(jsonEncode(cleanSplit).contains(_secret), isFalse);

    final Map<String, dynamic> nested = <String, dynamic>{
      'outer': <String, dynamic>{
        'url': _marker,
        'list': <Object?>[
          <String, dynamic>{'scheme': 'https', 'path': '/$_needle'},
          base64Encode(utf8.encode(_marker)),
        ],
      },
    };
    final Object? cleanNested = redactUrlsInValue(nested);
    expect(jsonEncode(cleanNested).contains(_needle), isFalse);
    expect(jsonEncode(cleanNested).contains(_secret), isFalse);

    final String inJson = jsonEncode(<String, dynamic>{
      'action': 'open_url',
      'arguments': <String, dynamic>{'url': _marker},
    });
    expect(redactUrlsInText(inJson).contains(_needle), isFalse);
  });

  test('QueryLog strips encoded, split and nested URLs from disk', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r22_log');
    addTearDown(() async {
      QueryLog.i.resetForTest();
      QueryLog.directoryOverride = null;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    QueryLog.directoryOverride = dir;
    QueryLog.flushDelay = const Duration(milliseconds: 10);
    QueryLog.i.write('probe', <String, dynamic>{
      'plain': 'open $_marker',
      'encoded': Uri.encodeComponent(_marker),
      'base64': base64Encode(utf8.encode(_marker)),
      'parts': <String, dynamic>{
        'scheme': 'https',
        'host': 'example.invalid',
        'path': '/$_needle',
      },
      'nested': <Object?>[
        '${base64UrlEncode(utf8.encode(_marker))}',
      ],
    });
    for (int i = 0; i < 8; i++) {
      QueryLog.i.write('probe', <String, dynamic>{'detail': 'repeat $_marker'});
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final File log = File('${dir.path}/assistant_log.jsonl');
    expect(await log.exists(), isTrue);
    final String text = await log.readAsString();
    expect(text.contains(_needle), isFalse);
    expect(text.contains(_secret), isFalse);
    expect(text, contains('[url]'));
  });

  test('routine history and state are clean through restart', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r22_state');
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

    await routines.recordAction(
      'pc_action',
      <String, dynamic>{
        'command': 'open ${Uri.encodeComponent(_marker)}',
        'nested': <String, dynamic>{
          'scheme': 'https',
          'host': 'example.invalid',
          'path': '/$_needle',
        },
      },
      label: 'open ${base64Encode(utf8.encode(_marker))}',
    );
    await routines.recordAction(
      'open_url',
      <String, dynamic>{'url': _marker},
      label: 'opened $_marker',
    );
    await routines.recordAction(
      'open_app',
      <String, dynamic>{
        'app_name': 'Browser',
        'url': base64Encode(utf8.encode(_marker)),
      },
      label: 'opened Browser at ${Uri.encodeComponent(_marker)}',
    );
    final String persisted = await File(path).readAsString();
    expect(persisted.contains(_needle), isFalse);
    expect(persisted.contains(_secret), isFalse);

    // Restart in a fresh store/routines pair: nothing comes back.
    final NexusStore restarted = NexusStore(explicitPath: path);
    await restarted.load();
    final Routines routines2 = Routines(store: restarted);
    await routines2.ensureLoaded();
    final String persisted2 = await File(path).readAsString();
    expect(persisted2.contains(_needle), isFalse);
    expect(persisted2.contains(_secret), isFalse);
    expect(routines2.history.any((ActionObservation o) =>
        jsonEncode(o.toJson()).contains(_needle)), isFalse);

    // A legacy state file carrying a URL is cleaned when loaded and saved.
    final Map<String, dynamic> legacy = <String, dynamic>{
      'agent': <String, dynamic>{
        'routineHistory': <String>[
          jsonEncode(<String, dynamic>{
            'action': 'pc_action',
            'at': DateTime(2026, 12, 25).toIso8601String(),
            'params': <String, dynamic>{'url': _marker},
            'label': 'legacy $_marker',
          }),
        ],
        'routines': <String>[
          jsonEncode(<String, dynamic>{
            'id': 'r1',
            'name': 'routine $_marker',
            'steps': <Object?>[
              <String, dynamic>{
                'action': 'app_open',
                'params': <String, dynamic>{'app_name': 'Browser'},
                'label': 'open ${Uri.encodeComponent(_marker)}',
              },
              <String, dynamic>{
                'action': 'leave',
                'params': <String, dynamic>{'for': 'work'},
              },
            ],
            'occurrences': <Object?>[
              <String, dynamic>{
                'at': DateTime(2026, 12, 25).toIso8601String(),
                'stepTimes': <String>[
                  DateTime(2026, 12, 25).toIso8601String(),
                  DateTime(2026, 12, 25, 0, 5).toIso8601String(),
                ],
              },
            ],
          }),
        ],
      },
    };
    await File(path).writeAsString(jsonEncode(legacy));
    final NexusStore legacyStore = NexusStore(explicitPath: path);
    await legacyStore.load();
    final Routines legacyRoutines = Routines(store: legacyStore);
    await legacyRoutines.ensureLoaded();
    final String cleaned = await File(path).readAsString();
    expect(cleaned.contains(_needle), isFalse);
    expect(cleaned.contains(_secret), isFalse);
    expect(legacyRoutines.routines.length, 1);
    expect(legacyRoutines.routines.single.name, 'routine [url]');
  });

  test('sync routines with a URL at any depth are refused', () {
    final Map<String, dynamic> base = <String, dynamic>{
      'id': 'routine-1',
      'name': 'morning',
      'steps': <Object?>[
        <String, dynamic>{
          'action': 'app_open',
          'params': <String, dynamic>{'app_name': 'Browser'},
          'label': 'open browser',
        },
        <String, dynamic>{
          'action': 'leave',
          'params': <String, dynamic>{'for': 'work'},
        },
      ],
      'occurrences': <Object?>[
        <String, dynamic>{
          'at': DateTime(2026, 12, 25, 8).toIso8601String(),
          'stepTimes': <String>[
            DateTime(2026, 12, 25, 8).toIso8601String(),
            DateTime(2026, 12, 25, 8, 5).toIso8601String(),
          ],
        },
      ],
    };
    expect(syncSafeRoutineFromJson(base), isNotNull);

    final List<Map<String, dynamic>> bad = <Map<String, dynamic>>[
      <String, dynamic>{...base, 'name': _marker},
      <String, dynamic>{
        ...base,
        'steps': <Object?>[
          <String, dynamic>{
            'action': 'app_open',
            'params': <String, dynamic>{'app_name': 'Browser'},
            'label': base64Encode(utf8.encode(_marker)),
          },
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': 'work'},
          },
        ],
      },
      <String, dynamic>{
        ...base,
        'steps': <Object?>[
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': _marker},
          },
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': 'work'},
          },
        ],
      },
    ];
    for (final Map<String, dynamic> raw in bad) {
      expect(syncSafeRoutineFromJson(raw), isNull);
    }
    // A URL hidden in an extra (dropped) parameter field is accepted into
    // the clean copy but never survives in the stored routine.
    final Map<String, dynamic> extra = <String, dynamic>{
      ...base,
      'steps': <Object?>[
        <String, dynamic>{
          'action': 'app_open',
          'params': <String, dynamic>{
            'app_name': 'Browser',
            'nested': <String, dynamic>{'scheme': 'https', 'path': '/$_needle'},
          },
        },
        <String, dynamic>{
          'action': 'leave',
          'params': <String, dynamic>{'for': 'work'},
        },
      ],
    };
    final Routine? cleanExtra = syncSafeRoutineFromJson(extra);
    expect(cleanExtra, isNotNull);
    expect(cleanExtra!.toJsonLine().contains(_needle), isFalse);
    expect(cleanExtra.steps.first.params.containsKey('nested'), isFalse);
  });

  test('stored chat history and sync copy carry no URL', () {
    final String encoded = base64Encode(utf8.encode(_marker));
    final ChatEntry user = ChatEntry(
      'open ${Uri.encodeComponent(_marker)} please',
      mine: true,
      id: 'e1',
      at: 1,
    );
    final ChatEntry answer = ChatEntry(
      'Done with $_marker and $encoded',
      reasoning: 'I saw $_marker',
      visionText: 'photo of $_marker',
      visionLabels: <String>['photo of $_marker'],
      attachmentName: 'file-${Uri.encodeComponent(_marker)}.txt',
      sourceLabel: 'PC',
      id: 'e2',
      at: 2,
    );
    final ChatSession session = ChatSession(
      id: 's1',
      createdAt: DateTime(2026, 12, 25),
      updatedAt: DateTime(2026, 12, 25),
      customTitle: 'chat $_marker',
      entries: <ChatEntry>[user, answer],
    );
    final String stored = encodeStoredSessions(<ChatSession>[session], 's1');
    expect(stored.contains(_needle), isFalse);
    expect(stored.contains(_secret), isFalse);
    final String legacy = encodeStoredEntries(<ChatEntry>[user, answer]);
    expect(legacy.contains(_needle), isFalse);
    expect(legacy.contains(_secret), isFalse);
    expect(jsonEncode(answer.toSyncJson()).contains(_needle), isFalse);

    final ChatSessionData? back = decodeStoredSessions(stored);
    expect(back, isNotNull);
    expect(back!.sessions.single.title.contains(_needle), isFalse);
    expect(
      jsonEncode(<Object?>[for (final ChatSession s in back!.sessions) s.toJson()]),
      isNot(contains(_needle)),
    );
  });

  test('reminder record and notification body carry no URL', () async {
    final String encoded = base64Encode(utf8.encode(_marker));
    final Reminder reminder = Reminder(
      id: 'r1',
      text: 'Check $_marker and ${Uri.encodeComponent(_marker)}',
      dueAt: DateTime(2026, 12, 26, 9),
    );
    final Map<String, dynamic> json = reminder.toJson();
    expect(jsonEncode(json).contains(_needle), isFalse);
    final Reminder? back = Reminder.fromJsonLine(jsonEncode(json));
    expect(back!.text.contains(_needle), isFalse);

    final List<Object?> calls = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.nexus.nexus/reminders'),
      (MethodCall call) async {
        calls.add(call.arguments);
        return null;
      },
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('dev.nexus.nexus/reminders'),
        null,
      );
    });
    final ReminderAlarms alarms = ReminderAlarms();
    await alarms.sync(<Reminder>[reminder]);
    await alarms.notifyNow(reminder);
    expect(calls.length, 2);
    for (final Object? args in calls) {
      final String text = jsonEncode(args);
      expect(text.contains(_needle), isFalse, reason: 'notification leaked: $text');
      expect(text.contains(_secret), isFalse);
    }

    // Engine register/adopt keeps the URL out of the persisted list too.
    final List<List<Reminder>> persisted = <List<Reminder>>[];
    final ReminderEngine engine = ReminderEngine()
      ..onPersist = persisted.add
      ..seed(<String>[
        jsonEncode(<String, dynamic>{
          'id': 'legacy',
          'text': 'legacy $encoded',
          'dueAt': DateTime(2026, 12, 26, 9).toIso8601String(),
          'fired': false,
        }),
      ]);
    expect(jsonEncode(persisted), isNot(contains(_needle)));
    engine.register('check $_marker', DateTime(2026, 12, 26, 9));
    final String saved = <String>[
      for (final List<Reminder> list in persisted)
        for (final Reminder r in list) jsonEncode(r.toJson()),
    ].join('\n');
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);
  });

  test('agent run log and memory records redact URL in args and errors',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r22_run');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/agent-runs.jsonl';
    final RunLog log = RunLog(explicitPath: path);
    await log.record(
      RunLogEntry(
        at: DateTime(2026, 12, 25, 10),
        agent: 'agent',
        tool: 'open_url',
        args: <String, Object?>{
          'url': _marker,
          'encoded': Uri.encodeComponent(_marker),
          'base64': base64Encode(utf8.encode(_marker)),
          'parts': <String, dynamic>{
            'scheme': 'https',
            'host': 'example.invalid',
            'path': '/$_needle',
          },
        },
        risk: RiskTier.read,
        decision: GateDecision.run,
        why: 'because $_marker',
        outcome: 'failed',
        error: 'SocketException: $_marker\n#0 open (${Uri.encodeComponent(_marker)})',
      ),
    );
    final String text = await File(path).readAsString();
    expect(text.contains(_needle), isFalse);
    expect(text.contains(_secret), isFalse);
    final RunLog reloaded = RunLog(explicitPath: path);
    await reloaded.load();
    expect(reloaded.entries.length, 1);
    expect(jsonEncode(reloaded.entries.single.toJson()).contains(_needle), isFalse);

    final MemoryFact fact = MemoryFact(
      'my link is $_marker',
      MemoryStamp.now(MemoryOrigin.explicit, 'test'),
    );
    expect(jsonEncode(fact.toJson()).contains(_needle), isFalse);

    final LocationReminder place = LocationReminder(
      id: 'p1',
      what: 'open $_marker',
      whereQuery: Uri.encodeComponent(_marker),
      placeName: base64Encode(utf8.encode(_marker)),
      lat: 1,
      lng: 2,
    );
    expect(jsonEncode(place.toJson()).contains(_needle), isFalse);
    expect(jsonEncode(place.toJson()).contains(_secret), isFalse);

    final SyncOffer offer = SyncOffer(
      id: 'o1',
      kind: SyncOfferKind.reminder,
      peerId: 'peer',
      peerName: 'Phone',
      payload: jsonEncode(<String, dynamic>{
        'id': 'r1',
        'text': 'remind $_marker',
        'dueAt': DateTime(2026, 12, 26).toIso8601String(),
      }),
      createdAtMs: 1,
    );
    expect(jsonEncode(offer.toJson()).contains(_needle), isFalse);
    expect(jsonEncode(offer.toJson()).contains(_secret), isFalse);
  });
}
