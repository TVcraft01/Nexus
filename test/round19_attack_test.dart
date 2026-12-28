// Round-nineteen attacks on the seen set, offer store, Add card text and
// routine preview/adoption, plus hidden-character sync checks.
//   1. seen set: fresh-full refuses burst/replay; age eviction is oldest-first
//      and only after the 30-day window; normal device keeps accepting;
//   2. offer store: Add at full queue, many Adds, burst during Add, Add vs
//      unpair, failed save recovery, corrupt/truncated store startup;
//   3. Add card: hidden/bidi/zero-width/private/combining/emoji text, grapheme
//      truncation, long/lookalike peer names, whitespace preview, LTR direction;
//   4. routine preview vs adopted canonical actions across aliases/case/space
//      and extra keys, unsafe forms refused;
//   5. all six sync kinds with hidden characters refused before the card.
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
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/core/text_safety.dart';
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
  final Directory tmp = await Directory.systemTemp.createTemp('nexus_round19');
  final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  await storeA.save();
  await storeB.save();
  final MeshService pc = MeshService(
    identity: DeviceInfo(id: 'r19-pc', name: 'PC', platform: 'linux'),
    store: storeA,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final MeshService phone = MeshService(
    identity: DeviceInfo(id: 'r19-phone', name: 'Phone', platform: 'android'),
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

Future<void> _sendFact(_Pair h, String text) async {
  await _sendRawFrame(
    h.phone.port,
    await _rawFrame(
      code: h.code,
      from: 'r19-pc',
      to: 'r19-phone',
      type: NexusMessage.agentFact,
      payload: <String, dynamic>{'text': text},
    ),
  );
}

Future<void> _sendLearned(_Pair h, String phrase, String meaning) async {
  await _sendRawFrame(
    h.phone.port,
    await _rawFrame(
      code: h.code,
      from: 'r19-pc',
      to: 'r19-phone',
      type: NexusMessage.agentLearned,
      payload: <String, dynamic>{'phrase': phrase, 'meaning': meaning},
    ),
  );
}

SyncOffer _offer(
  String id,
  String payload, {
  SyncOfferKind kind = SyncOfferKind.fact,
  String peerId = 'r19-pc',
  String peerName = 'PC',
}) => SyncOffer(
  id: id,
  kind: kind,
  peerId: peerId,
  peerName: peerName,
  payload: payload,
  createdAtMs: 1,
);

Map<String, Object?> _safeRoutine({
  String id = 'r19-routine',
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

  group('1. seen set eviction pressure and age', () {
    test('a fresh full seen set refuses a burst and a replay; an expired entry '
        'is evicted oldest-first after the window and a normal device keeps '
        'accepting new shares after years', () async {
      final _Pair h = await _pair();
      final int now = DateTime.now().millisecondsSinceEpoch;
      String contentHash(String value) {
        int hash = 0x811c9dc5;
        for (final int unit in value.codeUnits) {
          hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
        }
        return hash.toRadixString(16).padLeft(8, '0');
      }

      final String seededKey = 'fact:${contentHash('seeded seen target')}';
      try {
        // (a) Fill all 2,000 slots with young stamps. A flood of new
        // offers cannot evict any key, and replaying a previously seen
        // item (seeded key, no session set) is refused.
        final Map<String, String> young = <String, String>{seededKey: '$now'};
        int i = 0;
        while (young.length < 2000) {
          young['young-dummy-${i++}'] = '$now';
        }
        h.phone.store.agentSyncSeen = young;
        for (int n = 0; n < 20; n++) {
          await _sendFact(h, 'pressure fact $n');
        }
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(h.phone.pendingSyncOffers, isEmpty);
        expect(h.phone.store.agentSyncSeen.length, 2000);
        expect(h.phone.store.agentSyncSeen.containsKey(seededKey), isTrue);
        await _sendFact(h, 'seeded seen target');
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(h.phone.pendingSyncOffers, isEmpty);
        expect(h.phone.store.agentSyncSeen.containsKey(seededKey), isTrue);

        // (b) With expired entries present, the oldest expired entry goes
        // first; the young key and the newer expired entry stay.
        final Map<String, String> aged = <String, String>{
          seededKey: '$now',
          'oldest-expired': '${now - 1000 * 86400000}',
          'older-expired': '${now - 900 * 86400000}',
        };
        i = 0;
        while (aged.length < 2000) {
          aged['young-${i++}'] = '$now';
        }
        h.phone.store.agentSyncSeen = aged;
        await _sendFact(h, 'new after old window');
        await _waitFor(
          () => h.phone.pendingSyncOffers.any(
            (SyncOffer o) => o.payload == 'new after old window',
          ),
        );
        expect(h.phone.pendingSyncOffers.length, 1);
        expect(h.phone.store.agentSyncSeen.length, 2000);
        expect(
          h.phone.store.agentSyncSeen.containsKey('oldest-expired'),
          isFalse,
          reason: 'oldest expired entry must be evicted first',
        );
        expect(
          h.phone.store.agentSyncSeen.containsKey('older-expired'),
          isTrue,
        );
        expect(h.phone.store.agentSyncSeen.containsKey(seededKey), isTrue);
        // The previously seen item is still refused after that eviction.
        await _sendFact(h, 'seeded seen target');
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(h.phone.pendingSyncOffers.length, 1);

        // (c) Years later all old entries are expired; new shares keep
        // working, oldest-first, once per share.
        final int fiveYears = now + 5 * 365 * 86400000;
        h.phone.debugSyncNowMs = fiveYears;
        await _sendFact(h, 'years later share');
        await _waitFor(
          () => h.phone.pendingSyncOffers.any(
            (SyncOffer o) => o.payload == 'years later share',
          ),
        );
        expect(
          h.phone.store.agentSyncSeen.containsKey('older-expired'),
          isFalse,
          reason: 'oldest remaining expired entry is evicted after years',
        );
        expect(h.phone.store.agentSyncSeen.containsKey(seededKey), isTrue);
        expect(h.phone.pendingSyncOffers.length, 2);

        h.phone.store.agentSyncSeen = <String, String>{
          for (int n = 0; n < 2000; n++)
            'aged-$n': '${fiveYears - 6 * 365 * 86400000 + n}',
        };
        final int before = h.phone.pendingSyncOffers.length;
        for (int n = 0; n < 4; n++) {
          await _sendFact(h, 'normal device year share $n');
        }
        await _waitFor(() => h.phone.pendingSyncOffers.length == before + 4);
        expect(h.phone.store.agentSyncSeen.length, 2000);
        expect(h.phone.store.agentSyncSeen.containsKey('aged-0'), isFalse);
        expect(h.phone.store.agentSyncSeen.containsKey('aged-3'), isFalse);
        expect(h.phone.store.agentSyncSeen.containsKey('aged-4'), isTrue);
        print(
          'CASE seen: fresh full set blocked burst/replay; expired oldest '
          'evicted first; years-old device accepted 4 new shares',
        );
      } finally {
        h.phone.debugSyncNowMs = null;
        await h.stop();
      }
    });
  });

  group('2. offer store, saves and startup', () {
    test('Add works at a full queue, many Adds in one second all persist, and a '
        'coalesced burst while Add is in flight is saved', () async {
      final _Pair h = await _pair();
      try {
        // Full queue: 250 learned + 250 remembered answers fill the 500
        // ceiling without putting any per-kind cap at its limit, so a new
        // share is refused by the global queue cap; Add frees one slot and
        // the next share can use it.
        h.phone.store.pendingSyncOffers = <SyncOffer>[
          for (int i = 0; i < 250; i++)
            _offer(
              'full-$i',
              jsonEncode(<String, Object?>{
                'phrase': 'full phrase $i',
                'meaning': 'meaning $i',
              }),
              kind: SyncOfferKind.learned,
            ),
          for (int i = 0; i < 250; i++)
            _offer(
              'full-def-$i',
              jsonEncode(<String, Object?>{
                'key': 'full key $i',
                'value': 'value $i',
              }),
              kind: SyncOfferKind.defaultValue,
            ),
        ];
        await _sendLearned(h, 'over full queue', 'meaning');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(h.phone.pendingSyncOffers.length, 500);
        expect(
          h.phone.pendingSyncOffers.any(
            (SyncOffer o) => o.payload.contains('over full queue'),
          ),
          isFalse,
        );
        expect(await h.phone.approveSyncOffer('full-0'), isTrue);
        expect(h.phone.pendingSyncOffers.length, 499);
        expect(h.phone.store.agentLearned.length, 1);
        await _sendLearned(h, 'fits after add', 'meaning');
        await _waitFor(
          () => h.phone.pendingSyncOffers.length == 500,
          reason: 'fits after add: ${h.phone.pendingSyncOffers.length}',
        );
        expect(
          h.phone.pendingSyncOffers.any(
            (SyncOffer o) => o.payload.contains('fits after add'),
          ),
          isTrue,
        );

        // Many Adds started in the same second all adopt once and persist.
        h.phone.store.pendingSyncOffers = <SyncOffer>[
          for (int i = 0; i < 30; i++) _offer('many-$i', 'many fact $i'),
        ];
        final Stopwatch watch = Stopwatch()..start();
        final List<bool> results = await Future.wait(<Future<bool>>[
          for (int i = 0; i < 30; i++) h.phone.approveSyncOffer('many-$i'),
        ]);
        watch.stop();
        expect(results.every((bool ok) => ok), isTrue);
        expect(h.phone.pendingSyncOffers, isEmpty);
        expect(
          h.phone.store.agentFacts
              .where((f) => f.text.startsWith('many fact '))
              .length,
          30,
        );
        final NexusStore manyReload = NexusStore(
          explicitPath: '${h.tmp.path}/b.json',
        );
        await manyReload.load();
        expect(
          manyReload.agentFacts
              .where((f) => f.text.startsWith('many fact '))
              .length,
          30,
        );
        expect(manyReload.pendingSyncOffers, isEmpty);

        // Burst queued while one Add is in flight; after the Add and the
        // debounce settle, every pending offer is on disk.
        h.phone.store.pendingSyncOffers = <SyncOffer>[
          _offer('in-flight', 'approved during burst'),
        ];
        final Future<bool> addInFlight = h.phone.approveSyncOffer('in-flight');
        final Future<void> burst = () async {
          for (int i = 0; i < 12; i++) {
            await _sendFact(h, 'burst during add $i');
          }
        }();
        final List<Object?> both = await Future.wait<Object?>(<Future<Object?>>[
          addInFlight,
          burst,
        ]);
        expect(both[0], isTrue);
        await _waitFor(
          () => h.phone.pendingSyncOffers.length == 12,
          reason: 'burst 12: ${h.phone.pendingSyncOffers.length}',
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        final NexusStore burstReload = NexusStore(
          explicitPath: '${h.tmp.path}/b.json',
        );
        await burstReload.load();
        expect(
          burstReload.agentFacts.any((f) => f.text == 'approved during burst'),
          isTrue,
        );
        expect(burstReload.pendingSyncOffers.length, 12);
        final Set<String> burstPayloads = burstReload.pendingSyncOffers
            .map((SyncOffer o) => o.payload)
            .toSet();
        for (int i = 0; i < 12; i++) {
          expect(burstPayloads.contains('burst during add $i'), isTrue);
        }
        print(
          'CASE store: full queue Add frees slot; 30 Adds (${watch.elapsedMilliseconds} ms) '
          'and 12-offer burst during Add all persisted',
        );
      } finally {
        await h.stop();
      }
    });

    test('Add racing unpair never adopts, and a save failure part-way recovers '
        'without corruption', () async {
      final _Pair h = await _pair();
      try {
        // Unpair called while Add is in flight: Add yields before adoption
        // and sees the pairing gone.
        h.phone.store.pendingSyncOffers = <SyncOffer>[
          _offer('race-purge', 'race purge fact'),
        ];
        final Future<bool> racingAdd = h.phone.approveSyncOffer('race-purge');
        await h.phone.forgetDevice('r19-pc');
        expect(await racingAdd, isFalse);
        expect(
          h.phone.store.agentFacts.where((f) => f.text == 'race purge fact'),
          isEmpty,
        );
        expect(h.phone.pendingSyncOffers, isEmpty);
        final NexusStore purgeReload = NexusStore(
          explicitPath: '${h.tmp.path}/b.json',
        );
        await purgeReload.load();
        expect(
          purgeReload.agentFacts.where((f) => f.text == 'race purge fact'),
          isEmpty,
        );
        expect(purgeReload.pendingSyncOffers, isEmpty);

        // Fresh pair for the failed save case.
        final _Pair h2 = await _pair();
        try {
          h2.phone.store.pendingSyncOffers = <SyncOffer>[
            _offer('fail-save', 'save failure fact'),
          ];
          // A directory at the temp path makes writeAsString fail. The
          // real state file must stay intact and parseable.
          final Directory blocker = Directory('${h2.tmp.path}/b.json.tmp');
          await blocker.create();
          expect(await h2.phone.approveSyncOffer('fail-save'), isTrue);
          expect(h2.phone.pendingSyncOffers, isEmpty);
          expect(
            h2.phone.store.agentFacts.any((f) => f.text == 'save failure fact'),
            isTrue,
          );
          final NexusStore oldDisk = NexusStore(
            explicitPath: '${h2.tmp.path}/b.json',
          );
          await oldDisk.load();
          expect(oldDisk.agentFacts, isEmpty);
          expect(oldDisk.pendingSyncOffers, isEmpty);

          // Remove the blocker: the next save flushes both facts and the
          // chain is not stuck after the failure.
          await blocker.delete(recursive: true);
          await _sendFact(h2, 'after failed save');
          await _waitFor(
            () => h2.phone.pendingSyncOffers.any(
              (SyncOffer o) => o.payload == 'after failed save',
            ),
          );
          final SyncOffer second = h2.phone.pendingSyncOffers.firstWhere(
            (SyncOffer o) => o.payload == 'after failed save',
          );
          expect(await h2.phone.approveSyncOffer(second.id), isTrue);
          final NexusStore recovered = NexusStore(
            explicitPath: '${h2.tmp.path}/b.json',
          );
          await recovered.load();
          final Set<String> texts = recovered.agentFacts
              .map((f) => f.text)
              .toSet();
          expect(texts.contains('save failure fact'), isTrue);
          expect(texts.contains('after failed save'), isTrue);
          expect(recovered.pendingSyncOffers, isEmpty);
          print(
            'CASE store: Add vs unpair refused; failed save kept old file '
            'valid and next save recovered',
          );
        } finally {
          await h2.stop();
        }
      } finally {
        await h.stop();
      }
    });

    test('truncated or type-corrupt store files start clean without throwing '
        'and keep the valid paired row and valid offers', () async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'nexus_r19_store_',
      );
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      // Truncated JSON.
      final File truncated = File('${tmp.path}/truncated.json');
      truncated.writeAsStringSync(
        '{"identity":{"id":"x","name":"N","platform":"android"},'
        '"agent":{"pendingSync":[{"id":"t"',
      );
      final NexusStore a = NexusStore(explicitPath: truncated.path);
      await a.load();
      expect(a.pendingSyncOffers, isEmpty);
      expect(a.agentSyncSeen, isEmpty);

      // Valid JSON, but pendingSync/syncSeen/facts have the wrong types.
      final File corrupt = File('${tmp.path}/corrupt.json');
      corrupt.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'paired': <Object?>[
            <String, Object?>{
              'id': 'pc-ok',
              'name': 'PC',
              'platform': 'linux',
              'address': '127.0.0.1',
              'addresses': <String>['127.0.0.1'],
              'port': 51820,
            },
          ],
          'agent': <String, Object?>{
            'pendingSync': 'not-a-list',
            'syncSeen': <Object?>['bad'],
            'facts': 'bad',
            'reminders': 42,
            'learned': <Object?>[],
          },
          'settings': 'bad',
        }),
      );
      final NexusStore b = NexusStore(explicitPath: corrupt.path);
      await b.load();
      expect(b.pairedDevices.length, 1);
      expect(b.pairedDevices.single['id'], 'pc-ok');
      expect(b.pendingSyncOffers, isEmpty);
      expect(b.agentSyncSeen, isEmpty);
      expect(b.agentFacts, isEmpty);

      // Valid JSON with bad entries inside pendingSync/syncSeen: no throw,
      // dupes/invalid kinds dropped, created string tolerated, old "1"
      // seen marker migrated to a real timestamp, non-string seen dropped.
      final File partly = File('${tmp.path}/partly.json');
      partly.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'paired': <Object?>[
            <String, Object?>{
              'id': 'pc-ok',
              'name': 'PC',
              'platform': 'linux',
              'address': '127.0.0.1',
              'addresses': <String>['127.0.0.1'],
              'port': 51820,
            },
          ],
          'agent': <String, Object?>{
            'pendingSync': <Object?>[
              <String, Object?>{
                'id': 'good-1',
                'kind': 'fact',
                'peerId': 'pc-ok',
                'peerName': 'PC',
                'payload': 'good one',
                'createdAtMs': 1,
              },
              <String, Object?>{
                'id': 'good-2',
                'kind': 'fact',
                'peerId': 'pc-ok',
                'peerName': 'PC',
                'payload': 'good two',
                'createdAtMs': 'oops',
              },
              <String, Object?>{
                'id': 'good-1',
                'kind': 'fact',
                'peerId': 'pc-ok',
                'peerName': 'PC',
                'payload': 'dupe',
                'createdAtMs': 1,
              },
              42,
              <String, Object?>{
                'id': 'bad-kind',
                'kind': 'nope',
                'peerId': 'pc-ok',
                'peerName': 'PC',
                'payload': 'x',
                'createdAtMs': 1,
              },
            ],
            'syncSeen': <String, Object?>{
              'old-marker': '1',
              'bad-value': 123,
              'stamped': '1700000000000',
            },
          },
        }),
      );
      final NexusStore c = NexusStore(explicitPath: partly.path);
      await c.load();
      expect(c.pendingSyncOffers.length, 2);
      expect(c.pendingSyncOffers.map((SyncOffer o) => o.id).toSet(), <String>{
        'good-1',
        'good-2',
      });
      final Map<String, String> seen = c.agentSyncSeen;
      expect(seen.containsKey('old-marker'), isTrue);
      expect(int.parse(seen['old-marker']!), greaterThan(1000000000000));
      expect(seen.containsKey('bad-value'), isFalse);
      expect(seen['stamped'], '1700000000000');
      print(
        'CASE store: truncated/corrupt startup clean, pair and valid offers '
        'survive, seen marker migrated',
      );
    });
  });

  group('3. Add card text hygiene', () {
    test(
      'cleanText strips zero-width/bidi/RTL/private characters, drops orphan '
      'combining marks, keeps base+combining and emoji whole, and cuts on '
      'grapheme boundaries',
      () {
        const String hostile =
            'A\u200bB\u200cC\u200dD\u200eE\u200fF\u061cG\u202aH'
            '\u202eI\u2066J\u2069K\ufeffL\u00adM\uE000N\u0000O\nP';
        final String clean = SyncOffer.cleanText(hostile);
        expect(clean, contains('A B C D E F G H I J K L M N O P'));
        for (final int bad in <int>[
          0x200b,
          0x200c,
          0x200d,
          0x200e,
          0x200f,
          0x061c,
          0x202a,
          0x202e,
          0x2066,
          0x2069,
          0xfeff,
          0x00ad,
          0xe000,
          0x0000,
          0x000a,
        ]) {
          expect(clean.runes.contains(bad), isFalse, reason: 'bad rune $bad');
        }
        expect(hasHiddenChars(clean), isFalse);
        expect(hasOrphanMarks(clean), isFalse);

        // Whitespace/zero-width/bidi only and orphan combining marks only
        // become empty, so the card shows its plain fallback.
        expect(SyncOffer.cleanText(' \t\n\u200b\u202e '), isEmpty);
        expect(SyncOffer.cleanText('\u0301\u0302'), isEmpty);
        expect(hasOrphanMarks('\u0301\u0302'), isTrue);
        expect(SyncOffer.cleanText('e\u0301'), 'e\u0301');
        expect(hasOrphanMarks('e\u0301'), isFalse);

        // ZWJ is zero-width and removed; emoji remain readable.
        final String family = SyncOffer.cleanText('👨‍👩‍👧‍👦');
        expect(family.runes.contains(0x200d), isFalse);
        expect(family.runes.contains(0x1f468), isTrue);

        // A cut that would land inside e+combining drops the whole cluster.
        final String cut = SyncOffer.cleanText(
          'abcdefgh\u0065\u0301z',
          max: 10,
        );
        expect(cut, 'abcdefg...');
        expect(cut.runes.any(isCombiningMarkRune), isFalse);
        expect(cut.runes.contains(0x1f3fd), isFalse);

        // Emoji with a skin-tone modifier is not split at the boundary.
        final String emojiCut = SyncOffer.cleanText(
          '${'a' * 178}👍🏽😀',
          max: 180,
        );
        expect(emojiCut.endsWith('...'), isTrue);
        expect(emojiCut.contains('\u{1F3FD}'), isFalse);
        expect(emojiCut.runes.length, lessThanOrEqualTo(180));
        expect(emojiCut.runes.every((int r) => r == 0xfffd), isFalse);

        // Long names/previews are bounded by both code points and clusters.
        final SyncOffer longOffer = _offer(
          'long',
          'x' * 300,
          peerName: 'P\u200bC\u202e' + 'n' * 300,
        );
        expect(longOffer.displayPeerName.runes.length, lessThanOrEqualTo(60));
        expect(longOffer.displayPeerName.endsWith('...'), isTrue);
        expect(longOffer.preview.runes.length, lessThanOrEqualTo(180));
        expect(longOffer.preview.endsWith('...'), isTrue);
        expect(longOffer.displayPeerName, isNot(contains('\u200b')));
        expect(longOffer.displayPeerId, 'r19-pc');
        print('CASE text: hidden/bidi/private/combining/emoji handled safely');
      },
    );

    testWidgets(
      'Add card shows plain LTR text, bounded peer name, a stable peer ID for '
      'lookalike names, whitespace preview fallback, and no hidden runes',
      (WidgetTester tester) async {
        final Directory tmp = Directory.systemTemp.createTempSync(
          'nexus_r19_card_',
        );
        addTearDown(() {
          try {
            tmp.deleteSync(recursive: true);
          } catch (_) {}
        });
        final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
        store.upsertPaired(<String, dynamic>{
          'id': 'pc-lookalike',
          'name': 'PC',
          'platform': 'linux',
          'address': '127.0.0.1',
          'addresses': <String>['127.0.0.1'],
          'port': 51820,
        });
        final MeshService mesh = MeshService(
          identity: DeviceInfo(
            id: 'r19-ui',
            name: 'Phone',
            platform: 'android',
          ),
          store: store,
          clipboard: _FakeClipboard(),
        );
        Future<void> showOffer(SyncOffer offer) async {
          store.pendingSyncOffers = <SyncOffer>[offer];
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(body: SyncApprovalCard(mesh: mesh)),
            ),
          );
          await tester.pump();
        }

        final SyncOffer hostile = _offer(
          'ui-hostile',
          '   \u200b\u202e\n\t ',
          peerId: 'pc-lookalike',
          peerName: 'PC\u200b\u202e\n\u0301' + 'x' * 120,
        );
        await showOffer(hostile);
        final Finder card = find.byKey(
          const ValueKey<String>('sync-approval-card'),
        );
        expect(card, findsOneWidget);
        final Finder titleFinder = find.descendant(
          of: card,
          matching: find.textContaining('Fact from'),
        );
        expect(titleFinder, findsOneWidget);
        final Text title = tester.widget<Text>(titleFinder);
        expect(title.textDirection, TextDirection.ltr);
        expect(title.data, contains('Fact from PC x'));
        expect(title.data, isNot(contains('\n')));
        expect(title.data, isNot(contains('\u202e')));
        expect(title.data, isNot(contains('\u200b')));
        expect(title.data, isNot(contains('\u0301')));
        expect(hostile.displayPeerName.runes.length, lessThanOrEqualTo(60));
        expect(title.data!.runes.length, lessThanOrEqualTo(90));

        final Finder previewFinder = find.descendant(
          of: card,
          matching: find.text('No preview'),
        );
        expect(previewFinder, findsOneWidget);
        final Text preview = tester.widget<Text>(previewFinder);
        expect(preview.textDirection, TextDirection.ltr);

        final Finder idFinder = find.byKey(
          const ValueKey<String>('sync-approval-peer-id'),
        );
        expect(idFinder, findsOneWidget);
        expect(tester.widget<Text>(idFinder).data, 'Device ID: pc-lookalike');
        expect(tester.widget<Text>(idFinder).textDirection, TextDirection.ltr);

        for (final Text t in tester.widgetList<Text>(
          find.descendant(of: card, matching: find.byType(Text)),
        )) {
          final String data = t.data ?? '';
          expect(
            data.runes.any(isHiddenOrControlRune),
            isFalse,
            reason: 'hidden rune reached card text: $data',
          );
          expect(
            hasOrphanMarks(data),
            isFalse,
            reason: 'orphan combining mark reached card text: $data',
          );
        }

        // Same visible name "PC" from a different peer ID: the Device ID line
        // tells the owner which paired device sent it.
        await showOffer(
          _offer(
            'ui-lookalike',
            'the sky is blue',
            peerId: 'pc-real-2',
            peerName: 'PC',
          ),
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey<String>('sync-approval-peer-id')),
              )
              .data,
          'Device ID: pc-real-2',
        );
        expect(find.text('the sky is blue'), findsOneWidget);

        // RTL letters plus a bidi override keep a plain LTR card and no mark.
        await showOffer(
          _offer('ui-rtl', 'مرحبا\u202eabc\u200b', peerName: 'PC'),
        );
        final Finder rtlPreview = find.textContaining('مرحبا');
        expect(rtlPreview, findsOneWidget);
        final Text rtl = tester.widget<Text>(rtlPreview);
        expect(rtl.textDirection, TextDirection.ltr);
        expect(rtl.data, isNot(contains('\u202e')));
        expect(rtl.data, isNot(contains('\u200b')));
        print(
          'CASE card: hidden/bidi/combining/long/whitespace/RTL text stayed '
          'plain LTR; peer ID line distinguishes lookalike names',
        );
      },
    );
  });

  group('4. routine preview vs adopted actions', () {
    test('aliases, case, whitespace and extra keys preview the same canonical '
        'actions that are adopted; unsafe forms preview invalid and adopt nothing', () async {
      final List<Map<String, Object?>> safeCases = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'r-alias-1',
          'name': 'Alias one',
          'steps': <Object?>[
            <String, Object?>{
              'action': ' open_app ',
              'params': <String, Object?>{
                'app_name': ' Notes ',
                'shell': 'rm -rf',
              },
            },
            <String, Object?>{
              'action': 'APP_OPEN',
              'params': <String, Object?>{'app_name': 'Calendar'},
            },
            <String, Object?>{
              'action': 'set_alarm',
              'params': <String, Object?>{
                'hour': 7,
                'minute': 10,
                'command': 'x',
              },
            },
          ],
        },
        <String, Object?>{
          'id': 'r-alias-2',
          'name': 'Alias two',
          'steps': <Object?>[
            <String, Object?>{
              'action': 'app.open',
              'params': <String, Object?>{'app_name': 'Maps'},
            },
            <String, Object?>{
              'action': 'media.play',
              'params': <String, Object?>{'track': 'x'},
            },
            <String, Object?>{
              'action': 'device.flashlight',
              'params': <String, Object?>{'mode': 'on', 'extra': 1},
            },
          ],
        },
        <String, Object?>{
          'id': 'r-alias-3',
          'name': 'Alias three',
          'steps': <Object?>[
            <String, Object?>{
              'action': ' timer.set ',
              'params': <String, Object?>{'seconds': 60, 'x': 'y'},
            },
            <String, Object?>{
              'action': 'open_music_folder',
              'params': <String, Object?>{'path': '/sdcard'},
            },
            <String, Object?>{
              'action': 'leave',
              'params': <String, Object?>{'for': '5 minutes', 'x': 'y'},
            },
          ],
        },
        <String, Object?>{
          'id': 'r-alias-4',
          'name': 'Alias four',
          'steps': <Object?>[
            <String, Object?>{
              'action': 'SET_TIMER',
              'params': <String, Object?>{'seconds': 30},
            },
            <String, Object?>{
              'action': 'set_flashlight',
              'params': <String, Object?>{'state': 'off', 'extra': true},
            },
          ],
        },
      ];
      for (final Map<String, Object?> raw in safeCases) {
        final Routine? parsed = syncSafeRoutineFromJson(raw);
        expect(parsed, isNotNull, reason: 'safe routine ${raw['id']}');
        final Routine adopted = Routine.fromJsonLine(parsed!.toJsonLine())!;
        final List<String> unique = <String>[];
        for (final RoutineStep step in adopted.steps) {
          if (!unique.contains(step.action)) unique.add(step.action);
        }
        final SyncOffer offer = _offer(
          'routine-${raw['id']}',
          jsonEncode(raw),
          kind: SyncOfferKind.routine,
          peerName: 'PC',
        );
        expect(
          offer.preview,
          '${adopted.name} — ${adopted.steps.length} steps: '
          '${unique.join(', ')}',
        );
        expect(unique.every(kSyncedRoutineActions.contains), isTrue);
        // Extra keys never survive into the steps that would run.
        for (final RoutineStep step in adopted.steps) {
          if (step.action == 'play_music' ||
              step.action == 'open_music_folder') {
            expect(step.params, isEmpty);
          }
          expect(step.params.containsKey('shell'), isFalse);
          expect(step.params.containsKey('command'), isFalse);
          expect(step.params.containsKey('extra'), isFalse);
          expect(step.params.containsKey('x'), isFalse);
        }
      }
      expect(
        syncSafeRoutineFromJson(safeCases[1])!.steps.map((s) => s.action),
        <String>['app_open', 'play_music', 'flashlight'],
      );

      final List<Map<String, Object?>> badCases = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'bad-shell',
          'name': 'Bad shell',
          'steps': <Object?>[
            <String, Object?>{'action': 'shell'},
            <String, Object?>{'action': 'leave'},
          ],
        },
        <String, Object?>{
          'id': 'bad-zero-width',
          'name': 'Bad zero width',
          'steps': <Object?>[
            <String, Object?>{
              'action': 'open_app\u200b',
              'params': <String, Object?>{'app_name': 'Notes'},
            },
            <String, Object?>{'action': 'leave'},
          ],
        },
        <String, Object?>{
          'id': 'bad-space',
          'name': 'Bad space',
          'steps': <Object?>[
            <String, Object?>{'action': 'open app'},
            <String, Object?>{'action': 'leave'},
          ],
        },
        <String, Object?>{
          'id': 'bad-param',
          'name': 'Bad param',
          'steps': <Object?>[
            <String, Object?>{
              'action': 'open_app',
              'params': <String, Object?>{'app_name': 'Notes\u202e'},
            },
            <String, Object?>{'action': 'leave'},
          ],
        },
        <String, Object?>{
          'id': 'bad-name',
          'name': 'Night\u200b',
          'steps': <Object?>[
            <String, Object?>{'action': 'open_app'},
            <String, Object?>{'action': 'leave'},
          ],
        },
      ];
      for (final Map<String, Object?> raw in badCases) {
        expect(
          syncSafeRoutineFromJson(raw),
          isNull,
          reason: 'unsafe routine ${raw['id']} must not parse',
        );
        final SyncOffer offer = _offer(
          'bad-${raw['id']}',
          jsonEncode(raw),
          kind: SyncOfferKind.routine,
        );
        expect(offer.preview, contains('invalid routine'));
        expect(offer.preview, isNot(contains('\u200b')));
        expect(offer.preview, isNot(contains('\u202e')));
      }

      // Tap Add on an alias routine: adopted actions are canonical and match
      // the preview exactly.
      final Directory tmp = Directory.systemTemp.createTempSync(
        'nexus_r19_routine_',
      );
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      store.upsertPaired(<String, dynamic>{
        'id': 'r19-pc',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': 51820,
      });
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'r19-r', name: 'Phone', platform: 'android'),
        store: store,
        clipboard: _FakeClipboard(),
      );
      final SyncOffer aliasOffer = _offer(
        'alias-adopt',
        jsonEncode(safeCases[1]),
        kind: SyncOfferKind.routine,
      );
      store.pendingSyncOffers = <SyncOffer>[aliasOffer];
      final String shown = aliasOffer.preview;
      expect(await mesh.approveSyncOffer(aliasOffer.id), isTrue);
      final Routine adopted = Routine.fromJsonLine(store.agentRoutines.single)!;
      expect(adopted.steps.map((RoutineStep s) => s.action).toList(), <String>[
        'app_open',
        'play_music',
        'flashlight',
      ]);
      expect(shown, 'Alias two — 3 steps: app_open, play_music, flashlight');
      expect(adopted.toJsonLine(), isNot(contains('media.play')));
      expect(adopted.toJsonLine(), isNot(contains('device.flashlight')));
      print(
        'CASE routine: aliases/case/space/extra keys preview == adopted '
        'canonical actions; unsafe forms refused',
      );
    });
  });

  group('5. hidden characters across all six sync kinds', () {
    test(
      'facts, learned phrases, reminders, defaults, profiles and routines with '
      'hidden/private/bidi characters never queue or adopt',
      () async {
        final _Pair h = await _pair();
        try {
          final String due = DateTime.now()
              .add(const Duration(hours: 1))
              .toIso8601String();
          final String badReminder = jsonEncode(<String, Object?>{
            'id': 'r19-bad-reminder',
            'text': 'pay\u200brent\u202e',
            'dueAt': due,
          });
          final String badRoutine = jsonEncode(
            _safeRoutine(id: 'r19-bad-routine', name: 'Night\u202e'),
          );
          final Map<String, Map<String, dynamic>> frames =
              <String, Map<String, dynamic>>{
                NexusMessage.agentFact: <String, dynamic>{
                  'text': 'hidden\u200bfact',
                },
                NexusMessage.agentLearned: <String, dynamic>{
                  'phrase': 'hidden\u202ephrase',
                  'meaning': 'x',
                },
                NexusMessage.agentReminder: <String, dynamic>{
                  'reminder': badReminder,
                },
                NexusMessage.agentDefault: <String, dynamic>{
                  'key': 'timer.set.seconds',
                  'value': '5\u200bminutes',
                },
                NexusMessage.agentProfile: <String, dynamic>{
                  'userName': 'Sam\u202e',
                  'assistantName': 'Nexus\u200b',
                },
                NexusMessage.agentRoutine: <String, dynamic>{
                  'routine': badRoutine,
                },
              };
          for (final MapEntry<String, Map<String, dynamic>> e
              in frames.entries) {
            await _sendRawFrame(
              h.phone.port,
              await _rawFrame(
                code: h.code,
                from: 'r19-pc',
                to: 'r19-phone',
                type: e.key,
                payload: e.value,
              ),
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(h.phone.pendingSyncOffers, isEmpty);
          expect(h.phone.store.agentFacts, isEmpty);
          expect(h.phone.store.agentLearned, isEmpty);
          expect(h.phone.store.agentReminders, isEmpty);
          expect(h.phone.store.agentDefaults, isEmpty);
          expect(h.phone.store.agentRoutines, isEmpty);
          expect(h.phone.store.profileUserName, isNull);
          expect(h.phone.store.profileAssistantName, isNull);

          // A clean share still works and its preview has no hidden runes.
          await _sendRawFrame(
            h.phone.port,
            await _rawFrame(
              code: h.code,
              from: 'r19-pc',
              to: 'r19-phone',
              type: NexusMessage.agentFact,
              payload: <String, dynamic>{'text': 'clean visible fact'},
            ),
          );
          await _waitFor(() => h.phone.pendingSyncOffers.length == 1);
          final SyncOffer offer = h.phone.pendingSyncOffers.single;
          expect(offer.preview, 'clean visible fact');
          expect(offer.preview.runes.any(isHiddenOrControlRune), isFalse);
          print(
            'CASE hidden sync: all six kinds with hidden characters refused; '
            'clean share still queued',
          );
        } finally {
          await h.stop();
        }
      },
    );
  });
}
