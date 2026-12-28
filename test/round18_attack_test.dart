// Round-eighteen attacks on the pending-offer queue and the Add card:
//   1. queue cap across kinds, duplicate/replayed offers, bounded seen keys;
//   2. restart persistence, replay after restart, no silent adoption;
//   3. unpair purges pending offers and stale approval is refused;
//   4. Add card hostile peer name, control/bidi/long previews, routine preview
//      matches the canonical action that is adopted;
//   5. Add races: double tap adopts once, past-due reminder refused, second
//      offer arriving during Add waits its turn.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/sync_approval_card.dart';

class _FakeClipboard implements ClipboardBackend {
  String? value;
  @override
  Future<String?> readText() async => value;
  @override
  Future<void> writeText(String text) async => value = text;
}

Future<int> _freePort() async {
  final ServerSocket probe = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 12),
  String? reason,
}) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail(reason ?? 'condition never became true within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _Pair {
  _Pair(this.pc, this.phone, this.tmp, this.code);
  final MeshService pc;
  final MeshService phone;
  final Directory tmp;
  final String code;

  Future<void> stop() async {
    await pc.stop();
    await phone.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

Future<_Pair> _pair() async {
  final Directory tmp = await Directory.systemTemp.createTemp('nexus_round18');
  final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  await storeA.save();
  await storeB.save();
  final MeshService pc = MeshService(
    identity: DeviceInfo(id: 'r18-pc', name: 'PC', platform: 'linux'),
    store: storeA,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final MeshService phone = MeshService(
    identity: DeviceInfo(id: 'r18-phone', name: 'Phone', platform: 'android'),
    store: storeB,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  await pc.start();
  await phone.start();
  final PairingSession session = pc.beginPairing();
  final PairResult result = await phone.pairWith(
    address: '127.0.0.1',
    port: pc.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  return _Pair(pc, phone, tmp, session.code.trim().toUpperCase());
}

Future<Uint8List> _rawFrame({
  required String code,
  required String from,
  required String to,
  required String type,
  required Map<String, dynamic> payload,
  String? id,
}) async {
  final Uint8List key = await deriveSessionKey(
    pairingSecret: code,
    myId: from,
    peerId: to,
  );
  final NexusMessage msg = NexusMessage(
    type: type,
    from: from,
    to: to,
    payload: payload,
    id: id ?? 'raw-${DateTime.now().microsecondsSinceEpoch}',
    ts: DateTime.now().millisecondsSinceEpoch,
  );
  final String enc = await encryptToB64(
    utf8.encode(jsonEncode(msg.toJson())),
    key,
  );
  return FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc})));
}

Future<void> _sendRawFrame(int port, Uint8List frame) async {
  final Socket socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(milliseconds: 500),
  );
  socket.add(frame);
  await socket.flush();
  await Future<void>.delayed(const Duration(milliseconds: 25));
  socket.destroy();
}

Map<String, Object?> _safeRoutine({
  String id = 'r18-routine',
  String name = 'Night routine',
  List<Map<String, Object?>>? steps,
}) => <String, Object?>{
  'id': id,
  'name': name,
  'steps':
      steps ??
      <Map<String, Object?>>[
        <String, Object?>{
          'action': 'open_app',
          'params': <String, Object?>{'app_name': 'Notes'},
        },
        <String, Object?>{'action': 'leave'},
      ],
};

void main() {
  // Round 59 legacy replay: these attacks predate the six tick boxes; tick
  // them right after each pairing so the attack condition itself is tested.
  debugAfterPairHook = (MeshService m, String peer) async {
    await m.store.applyScopeChange(peer, PairScope.values.toList(), source: 'legacy-test');
    m.store.setGrantedPermissions(peer, PairScope.values.map((sc) => sc.permission));
  };
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  tearDown(() {
    Reminders.nowOverride = null;
  });

  group('1. pending offer queue caps and duplicates', () {
    test(
      'facts, learned phrases and a routine share the 500 ceiling; duplicates '
      'and a dismissed replay cannot add or resurrect offers',
      () async {
        final _Pair h = await _pair();
        int factCalls = 0;
        int learnedCalls = 0;
        int routineCalls = 0;
        h.phone.onFactReceived = (_, [_ = '']) => factCalls++;
        h.phone.onLearnedPhraseReceived = (_, __, [_ = '']) => learnedCalls++;
        h.phone.onRoutineReceived = (_) => routineCalls++;
        int count(SyncOfferKind kind) => h.phone.pendingSyncOffers
            .where((SyncOffer o) => o.kind == kind)
            .length;
        try {
          for (int i = 0; i < 90; i++) {
            await h.pc.broadcastFact('queue fact $i');
          }
          await _waitFor(() => count(SyncOfferKind.fact) == 80);
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(count(SyncOfferKind.fact), 80, reason: 'fact cap is 80');
          expect(h.phone.pendingSyncOffers.length, 80);

          for (int i = 0; i < 520; i++) {
            await h.pc.broadcastLearnedPhrase('queue phrase $i', 'meaning $i');
          }
          await _waitFor(() => h.phone.pendingSyncOffers.length == 500);
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(
            h.phone.pendingSyncOffers.length,
            500,
            reason: 'global pending cap is 500',
          );
          expect(count(SyncOfferKind.learned), 420);
          expect(<int>[factCalls, learnedCalls, routineCalls], <int>[0, 0, 0]);
          expect(h.phone.store.agentFacts, isEmpty);
          expect(h.phone.store.agentLearned, isEmpty);

          // Duplicates of already pending shares are dropped.
          await h.pc.broadcastFact('queue fact 0');
          await h.pc.broadcastLearnedPhrase('queue phrase 0', 'meaning 0');
          await Future<void>.delayed(const Duration(milliseconds: 250));
          expect(h.phone.pendingSyncOffers.length, 500);
          expect(count(SyncOfferKind.fact), 80);
          expect(count(SyncOfferKind.learned), 420);

          // A fresh routine cannot bypass the full queue.
          await h.pc.broadcastRoutine(jsonEncode(_safeRoutine()));
          await Future<void>.delayed(const Duration(milliseconds: 250));
          expect(count(SyncOfferKind.routine), 0);
          expect(h.phone.pendingSyncOffers.length, 500);

          // Dismiss one fact: a new routine fits; replaying the dismissed
          // fact is refused and never brings the card back.
          final SyncOffer dismissed = h.phone.pendingSyncOffers.firstWhere(
            (SyncOffer o) => o.kind == SyncOfferKind.fact,
          );
          expect(await h.phone.dismissSyncOffer(dismissed.id), isTrue);
          expect(h.phone.pendingSyncOffers.length, 499);
          await h.pc.broadcastRoutine(jsonEncode(_safeRoutine()));
          await _waitFor(() => count(SyncOfferKind.routine) == 1);
          expect(h.phone.pendingSyncOffers.length, 500);
          await h.pc.broadcastFact(dismissed.payload);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(count(SyncOfferKind.fact), 79);
          expect(count(SyncOfferKind.routine), 1);
          expect(h.phone.pendingSyncOffers.length, 499 + 1);
          expect(factCalls, 0);
          print(
            'CASE queue: facts 80, learned 420, routine 1 fit 500; dupes and '
            'dismissed replay dropped',
          );
        } finally {
          await h.stop();
        }
      },
    );
  });

  group('2. restart persistence and replay', () {
    test('all six kinds survive restart as pending only and replays after '
        'restart do not duplicate or adopt', () async {
      final _Pair h = await _pair();
      int deliveries = 0;
      h.phone.onFactReceived = (_, [_ = '']) => deliveries++;
      h.phone.onLearnedPhraseReceived = (_, __, [_ = '']) => deliveries++;
      h.phone.onDefaultReceived = (_, __, [_ = '']) => deliveries++;
      h.phone.onProfileReceived = (_, __) => deliveries++;
      h.phone.onReminderReceived = (_) => deliveries++;
      h.phone.onRoutineReceived = (_) => deliveries++;
      final int phonePort = h.phone.port;
      final String due = DateTime.now()
          .add(const Duration(hours: 1))
          .toIso8601String();
      final String reminderLine = jsonEncode(<String, Object?>{
        'id': 'r18-reminder',
        'text': 'take out the trash',
        'dueAt': due,
      });
      final String routineLine = jsonEncode(_safeRoutine());
      final Map<String, dynamic> frames = <String, dynamic>{
        NexusMessage.agentFact: <String, dynamic>{'text': 'persist fact'},
        NexusMessage.agentLearned: <String, dynamic>{
          'phrase': 'persist phrase',
          'meaning': 'persist meaning',
        },
        NexusMessage.agentDefault: <String, dynamic>{
          'key': 'timer.set.seconds',
          'value': '5 minutes',
        },
        NexusMessage.agentProfile: <String, dynamic>{
          'userName': 'Sam',
          'assistantName': 'Nexus',
        },
        NexusMessage.agentReminder: <String, dynamic>{'reminder': reminderLine},
        NexusMessage.agentRoutine: <String, dynamic>{'routine': routineLine},
      };
      MeshService? phone2;
      try {
        await h.pc.broadcastFact('persist fact');
        await h.pc.broadcastLearnedPhrase('persist phrase', 'persist meaning');
        await h.pc.broadcastDefault('timer.set.seconds', '5 minutes');
        await h.pc.broadcastProfile(userName: 'Sam', assistantName: 'Nexus');
        await h.pc.broadcastReminder(reminderLine);
        await h.pc.broadcastRoutine(routineLine);
        await _waitFor(() => h.phone.pendingSyncOffers.length == 6);
        // Nothing was adopted with no card.
        expect(deliveries, 0);
        expect(h.phone.store.agentFacts, isEmpty);
        expect(h.phone.store.agentLearned, isEmpty);
        expect(h.phone.store.agentDefaults, isEmpty);
        expect(h.phone.store.agentReminders, isEmpty);
        expect(h.phone.store.agentRoutines, isEmpty);
        expect(h.phone.store.profileUserName, isNull);
        expect(h.phone.store.profileAssistantName, isNull);

        final SyncOffer reminder = h.phone.pendingSyncOffers.firstWhere(
          (SyncOffer o) => o.kind == SyncOfferKind.reminder,
        );
        expect(reminder.preview, contains('take out the trash'));
        expect(
          reminder.preview,
          matches(RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2} — ')),
        );
        final SyncOffer routine = h.phone.pendingSyncOffers.firstWhere(
          (SyncOffer o) => o.kind == SyncOfferKind.routine,
        );
        expect(routine.preview, contains('2 steps: app_open, leave'));
        expect(routine.preview, isNot(contains('open_app')));
        final SyncOffer learned = h.phone.pendingSyncOffers.firstWhere(
          (SyncOffer o) => o.kind == SyncOfferKind.learned,
        );
        expect(learned.preview, contains('persist phrase -> '));
        final SyncOffer profile = h.phone.pendingSyncOffers.firstWhere(
          (SyncOffer o) => o.kind == SyncOfferKind.profile,
        );
        expect(profile.preview, contains('Your name: Sam'));
        expect(profile.preview, contains('Assistant name: Nexus'));

        await h.phone.stop();
        final NexusStore reloaded = NexusStore(
          explicitPath: '${h.tmp.path}/b.json',
        )..port = phonePort;
        await reloaded.load();
        expect(reloaded.pendingSyncOffers.length, 6);
        expect(
          reloaded.pendingSyncOffers.map((SyncOffer o) => o.kind).toSet(),
          SyncOfferKind.values.toSet(),
        );
        for (final String prefix in <String>[
          'fact:',
          'learned:',
          'default:',
          'profile:',
          'reminder:',
          'routine:',
        ]) {
          expect(
            reloaded.agentSyncSeen.keys.any((String k) => k.startsWith(prefix)),
            isTrue,
            reason: 'seen key $prefix must persist',
          );
        }
        phone2 = MeshService(
          identity: DeviceInfo(
            id: 'r18-phone',
            name: 'Phone',
            platform: 'android',
          ),
          store: reloaded,
          clipboard: _FakeClipboard(),
        );
        await phone2.start();
        await _waitFor(() => phone2!.isPaired('r18-pc'));
        await Future<void>.delayed(const Duration(milliseconds: 150));

        // Replay all six with fresh frame ids after restart.
        for (final MapEntry<String, dynamic> entry in frames.entries) {
          final Uint8List frame = await _rawFrame(
            code: h.code,
            from: 'r18-pc',
            to: 'r18-phone',
            type: entry.key,
            payload: Map<String, dynamic>.from(entry.value as Map),
          );
          await _sendRawFrame(phonePort, frame);
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(
          phone2.pendingSyncOffers.length,
          6,
          reason: 'replays after restart do not add cards',
        );
        expect(phone2.store.agentFacts, isEmpty);
        expect(phone2.store.agentLearned, isEmpty);
        expect(phone2.store.agentDefaults, isEmpty);
        expect(phone2.store.agentReminders, isEmpty);
        expect(phone2.store.agentRoutines, isEmpty);

        // Dismiss one, replay it: the seen set keeps it gone.
        final SyncOffer factOffer = phone2.pendingSyncOffers.firstWhere(
          (SyncOffer o) => o.kind == SyncOfferKind.fact,
        );
        expect(await phone2.dismissSyncOffer(factOffer.id), isTrue);
        expect(phone2.pendingSyncOffers.length, 5);
        await _sendRawFrame(
          phonePort,
          await _rawFrame(
            code: h.code,
            from: 'r18-pc',
            to: 'r18-phone',
            type: NexusMessage.agentFact,
            payload: <String, dynamic>{'text': 'persist fact'},
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(phone2.pendingSyncOffers.length, 5);
        print(
          'CASE restart: six kinds persist pending, replay blocked, '
          'dismissed share stays gone',
        );
      } finally {
        await phone2?.stop();
        await h.pc.stop();
        try {
          await h.tmp.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('3. unpair purges offers', () {
    test(
      'pending offers disappear on forget and stale offers cannot approve',
      () async {
        final _Pair h = await _pair();
        final int phonePort = h.phone.port;
        try {
          await h.pc.broadcastFact('pre-unpair fact');
          await h.pc.broadcastLearnedPhrase('pre-unpair', 'meaning');
          await _waitFor(() => h.phone.pendingSyncOffers.length == 2);
          await h.phone.forgetDevice('r18-pc');
          expect(h.phone.pendingSyncOffers, isEmpty);

          final NexusStore reloaded = NexusStore(
            explicitPath: '${h.tmp.path}/b.json',
          );
          await reloaded.load();
          expect(reloaded.pendingSyncOffers, isEmpty);

          // A stale offer left in storage for the forgotten device must never
          // be approved or adopted.
          h.phone.store.pendingSyncOffers = <SyncOffer>[
            const SyncOffer(
              id: 'stale-unpaired',
              kind: SyncOfferKind.fact,
              peerId: 'r18-pc',
              peerName: 'PC',
              payload: 'stale fact after unpair',
              createdAtMs: 1,
            ),
          ];
          expect(await h.phone.approveSyncOffer('stale-unpaired'), isFalse);
          expect(h.phone.pendingSyncOffers, isEmpty);
          expect(h.phone.store.agentFacts, isEmpty);

          // A new frame from the forgotten peer is refused.
          await _sendRawFrame(
            phonePort,
            await _rawFrame(
              code: h.code,
              from: 'r18-pc',
              to: 'r18-phone',
              type: NexusMessage.agentFact,
              payload: <String, dynamic>{'text': 'after unpair'},
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(h.phone.pendingSyncOffers, isEmpty);
          expect(h.phone.store.agentFacts, isEmpty);
          print(
            'CASE unpair: pending purged from memory/disk, stale add refused, '
            'forgotten peer frames dropped',
          );
        } finally {
          await h.stop();
        }
      },
    );
  });

  group('4. Add card content', () {
    testWidgets(
      'hostile peer name, newlines, control/bidi and long text stay plain; '
      'routine preview matches adopted canonical actions',
      (WidgetTester tester) async {
        final Directory tmp = Directory.systemTemp.createTempSync(
          'nexus_r18_card_',
        );
        addTearDown(() {
          try {
            tmp.deleteSync(recursive: true);
          } catch (_) {}
        });
        final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
        store.upsertPaired(<String, dynamic>{
          'id': 'pc',
          'name': 'PC',
          'platform': 'linux',
          'address': '127.0.0.1',
          'addresses': <String>['127.0.0.1'],
          'port': 51820,
        });
        final MeshService mesh = MeshService(
          identity: DeviceInfo(
            id: 'r18-ui',
            name: 'Phone',
            platform: 'android',
          ),
          store: store,
          clipboard: _FakeClipboard(),
        );
        final String hostilePayload = 'line1\nline2\r\u202e\x07 ${'z' * 260}';
        store.pendingSyncOffers = <SyncOffer>[
          SyncOffer(
            id: 'ui-routine',
            kind: SyncOfferKind.routine,
            peerId: 'pc',
            peerName: 'PC',
            payload: jsonEncode(_safeRoutine()),
            createdAtMs: 1,
          ),
          SyncOffer(
            id: 'ui-fact',
            kind: SyncOfferKind.fact,
            peerId: 'pc',
            peerName: 'PC\nFake\u202e\x00',
            payload: hostilePayload,
            createdAtMs: 2,
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SyncApprovalCard(mesh: mesh)),
          ),
        );
        expect(find.textContaining('Routine from PC'), findsOneWidget);
        expect(
          find.textContaining('Night routine — 2 steps: app_open, leave'),
          findsOneWidget,
        );
        expect(find.textContaining('open_app'), findsNothing);
        Future<void> settleCard() async {
          await tester.pump();
          for (int i = 0; i < 20; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
        }

        await tester.tap(
          find.byKey(const ValueKey<String>('sync-approval-add')),
        );
        await settleCard();
        expect(mesh.pendingSyncOffers.length, 1);
        final Routine adopted = Routine.fromJsonLine(
          store.agentRoutines.single,
        )!;
        expect(
          adopted.steps.map((RoutineStep s) => s.action).toList(),
          <String>['app_open', 'leave'],
        );

        // Next card: hostile peer name and preview are cleaned on screen.
        final Finder title = find.textContaining('Fact from PC');
        expect(title, findsOneWidget);
        final Text titleText = tester.widget<Text>(title);
        expect(titleText.data, isNot(contains('\n')));
        expect(titleText.data, isNot(contains('\u202e')));
        expect(titleText.data, isNot(contains('\x00')));
        final Text previewText = tester.widget<Text>(
          find.textContaining('line1 line2'),
        );
        expect(previewText.data, isNot(contains('\n')));
        expect(previewText.data, isNot(contains('\r')));
        expect(previewText.data, isNot(contains('\u202e')));
        expect(previewText.data, isNot(contains('\x07')));
        expect(previewText.data!.runes.length, lessThanOrEqualTo(180));
        expect(previewText.data, endsWith('...'));
        await tester.tap(
          find.byKey(const ValueKey<String>('sync-approval-dismiss')),
        );
        await settleCard();
        expect(mesh.pendingSyncOffers, isEmpty);
        expect(store.agentFacts, isEmpty);

        // An unsafe routine says "invalid routine" and Add adopts nothing.
        store.pendingSyncOffers = <SyncOffer>[
          SyncOffer(
            id: 'ui-bad-routine',
            kind: SyncOfferKind.routine,
            peerId: 'pc',
            peerName: 'PC',
            payload: jsonEncode(
              _safeRoutine(
                id: 'bad',
                steps: <Map<String, Object?>>[
                  <String, Object?>{'action': 'shell'},
                  <String, Object?>{'action': 'leave'},
                ],
              ),
            ),
            createdAtMs: 3,
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SyncApprovalCard(mesh: mesh)),
          ),
        );
        expect(find.textContaining('invalid routine'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('sync-approval-add')),
        );
        await settleCard();
        expect(mesh.pendingSyncOffers, isEmpty);
        expect(store.agentRoutines.length, 1);
        await tester.pump(const Duration(seconds: 4));
        print(
          'CASE card: hostile text stays single-line/plain, routine preview '
          'matches adopted app_open/leave, unsafe routine adopts nothing',
        );
      },
    );
  });

  group('5. Add races', () {
    test(
      'double tap adopts once, past-due reminder refuses, second offer waits',
      () async {
        final _Pair h = await _pair();
        try {
          await h.pc.broadcastFact('race fact A');
          await h.pc.broadcastFact('race fact B');
          await _waitFor(() => h.phone.pendingSyncOffers.length == 2);
          final SyncOffer offerA = h.phone.pendingSyncOffers.firstWhere(
            (SyncOffer o) => o.payload == 'race fact A',
          );
          final List<bool> results = await Future.wait(<Future<bool>>[
            h.phone.approveSyncOffer(offerA.id),
            h.phone.approveSyncOffer(offerA.id),
          ]);
          expect(results.where((bool ok) => ok).length, 1);
          expect(h.phone.store.agentFacts.length, 1);
          expect(h.phone.store.agentFacts.single.text, 'race fact A');
          expect(h.phone.pendingSyncOffers.length, 1);

          // A second offer arriving around Add waits for its own tap.
          final SyncOffer offerB = h.phone.pendingSyncOffers.single;
          final Future<bool> approveB = h.phone.approveSyncOffer(offerB.id);
          await _sendRawFrame(
            h.phone.port,
            await _rawFrame(
              code: h.code,
              from: 'r18-pc',
              to: 'r18-phone',
              type: NexusMessage.agentFact,
              payload: <String, dynamic>{'text': 'race fact C'},
            ),
          );
          expect(await approveB, isTrue);
          await _waitFor(
            () => h.phone.pendingSyncOffers.any(
              (SyncOffer o) => o.payload == 'race fact C',
            ),
          );
          expect(h.phone.store.agentFacts.length, 2);
          expect(h.phone.pendingSyncOffers.length, 1);

          // A reminder that becomes past-due before the tap never adopts.
          final String due = DateTime.now()
              .add(const Duration(milliseconds: 500))
              .toIso8601String();
          final String line = jsonEncode(<String, Object?>{
            'id': 'r18-past-due',
            'text': 'too late now',
            'dueAt': due,
          });
          await _sendRawFrame(
            h.phone.port,
            await _rawFrame(
              code: h.code,
              from: 'r18-pc',
              to: 'r18-phone',
              type: NexusMessage.agentReminder,
              payload: <String, dynamic>{'reminder': line},
            ),
          );
          await _waitFor(
            () => h.phone.pendingSyncOffers.any(
              (SyncOffer o) => o.kind == SyncOfferKind.reminder,
            ),
          );
          final SyncOffer late = h.phone.pendingSyncOffers.firstWhere(
            (SyncOffer o) => o.kind == SyncOfferKind.reminder,
          );
          await Future<void>.delayed(const Duration(milliseconds: 750));
          expect(await h.phone.approveSyncOffer(late.id), isFalse);
          expect(h.phone.store.agentReminders, isEmpty);
          expect(h.phone.pendingSyncOffers.length, 1);
          print(
            'CASE race: double Add adopts once, late reminder refused, '
            'second offer waits its turn',
          );
        } finally {
          Reminders.nowOverride = null;
          await h.stop();
        }
      },
    );
  });
}
