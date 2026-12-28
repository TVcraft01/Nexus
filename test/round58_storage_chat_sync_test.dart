// Round 58 Job 2: storage attacks against chat sync and audio-note metadata.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  final List<DocumentsChatLogStore> stores = <DocumentsChatLogStore>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    root = await Directory.systemTemp.createTemp('nexus_r58_chat_storage_');
    stores.clear();
  });

  tearDown(() async {
    for (final DocumentsChatLogStore store in stores) {
      await store.flush();
    }
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } catch (_) {
      try {
        Process.runSync('chmod', <String>['-R', '700', root.path]);
        root.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  DocumentsChatLogStore makeStore(String name) {
    final Directory dir = Directory('${root.path}/$name');
    final DocumentsChatLogStore store = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(store);
    return store;
  }

  Future<ChatLog> makeLog(
    String name, {
    List<ChatSession>? seed,
  }) async {
    final DocumentsChatLogStore store = makeStore(name);
    if (seed != null) {
      await store.writeSessions(seed, seed.isEmpty ? null : seed.last.id);
      await store.flush();
    }
    final ChatLog chat = ChatLog(store: store, sessions: store);
    await chat.attach();
    return chat;
  }

  ChatSession session(
    String id,
    List<ChatEntry> entries, {
    DateTime? createdAt,
    DateTime? updatedAt,
    String? title,
    int metaRevision = 0,
    bool pinned = false,
  }) {
    final DateTime at = updatedAt ?? DateTime.utc(2026, 1, 1);
    return ChatSession(
      id: id,
      createdAt: createdAt ?? DateTime.utc(2026, 1, 1),
      updatedAt: at,
      entries: entries,
      customTitle: title,
      metaRevision: metaRevision,
      pinned: pinned,
    );
  }

  Map<String, dynamic> frame(
    ChatSession? session, {
    required String id,
    Map<String, int> deleted = const <String, int>{},
    int rev = 1,
  }) => <String, dynamic>{
    'v': 1,
    'rev': rev,
    'sessionId': id,
    'sessions': <Map<String, Object?>>[
      if (session != null) session.toSyncJson(),
    ],
    'deleted': deleted,
  };

  ChatSession? sessionById(ChatLog chat, String id) {
    for (final ChatSession item in chat.sessions) {
      if (item.id == id) return item;
    }
    return null;
  }

  test('symlink, hardlink, fifo, device link and temp link never touch user files',
      () async {
    final Directory nexus = Directory('${root.path}/nexus')..createSync();
    final Directory outside = Directory('${root.path}/personal')..createSync();
    final File victim = File('${outside.path}/keep.txt')
      ..writeAsStringSync('PERSONAL FILE');
    final File outsideChats = File('${outside.path}/outside_chats.json')
      ..writeAsStringSync('OUTSIDE CHAT SECRET');
    final String chatFile = '${nexus.path}/$kChatSessionsFileName';
    final DocumentsChatLogStore store = makeStore('nexus');

    // A symlink at the store path must not be followed on read or write.
    final Link symlink = Link(chatFile);
    symlink.createSync(outsideChats.path);
    expect(await store.readSessions(), isNull);
    await store.writeSessions(<ChatSession>[
      session('sym-link', const <ChatEntry>[ChatEntry('new', mine: true)]),
    ], 'sym-link');
    await store.flush();
    expect(outsideChats.readAsStringSync(), 'OUTSIDE CHAT SECRET');
    expect(FileSystemEntity.isLinkSync(chatFile), isTrue);
    expect(victim.readAsStringSync(), 'PERSONAL FILE');
    expect(
      nexus.listSync().where((e) => e.path.endsWith('.tmp')).toList(),
      isEmpty,
    );
    symlink.deleteSync();

    // A hardlink to a user file is refused; neither side is modified.
    final File outsideHard = File('${outside.path}/hard.json')
      ..writeAsStringSync('OUTSIDE HARDLINK');
    final ProcessResult ln = Process.runSync('ln', <String>[
      outsideHard.path,
      chatFile,
    ]);
    expect(ln.exitCode, 0);
    expect(await store.readSessions(), isNull);
    await store.writeSessions(<ChatSession>[
      session('hard-link', const <ChatEntry>[ChatEntry('new', mine: true)]),
    ], 'hard-link');
    await store.flush();
    expect(outsideHard.readAsStringSync(), 'OUTSIDE HARDLINK');
    File(chatFile).deleteSync();

    // A FIFO must not block a read or accept a write.
    final ProcessResult fifo = Process.runSync('mkfifo', <String>[chatFile]);
    if (fifo.exitCode == 0) {
      final Stopwatch watch = Stopwatch()..start();
      expect(await store.readSessions(), isNull);
      await store.writeSessions(<ChatSession>[
        session('fifo', const <ChatEntry>[ChatEntry('new', mine: true)]),
      ], 'fifo');
      await store.flush();
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(FileSystemEntity.typeSync(chatFile, followLinks: false),
          FileSystemEntityType.pipe);
      expect(victim.readAsStringSync(), 'PERSONAL FILE');
      File(chatFile).deleteSync();
    }

    // A symlink to a device file is refused like any other link.
    final Link deviceLink = Link(chatFile);
    deviceLink.createSync('/dev/null');
    expect(await store.readSessions(), isNull);
    await store.writeSessions(<ChatSession>[
      session('device', const <ChatEntry>[ChatEntry('new', mine: true)]),
    ], 'device');
    await store.flush();
    expect(FileSystemEntity.isLinkSync(chatFile), isTrue);
    expect(victim.readAsStringSync(), 'PERSONAL FILE');
    deviceLink.deleteSync();

    // A pre-created fixed temp symlink cannot redirect the atomic write.
    await store.writeSessions(<ChatSession>[
      session('tmp-safe', const <ChatEntry>[ChatEntry('old', mine: true)]),
    ], 'tmp-safe');
    await store.flush();
    final Link tmpLink = Link('$chatFile.tmp');
    tmpLink.createSync(victim.path);
    await store.writeSessions(<ChatSession>[
      session('tmp-safe', const <ChatEntry>[ChatEntry('new', mine: true)]),
    ], 'tmp-safe');
    await store.flush();
    expect(victim.readAsStringSync(), 'PERSONAL FILE');
    final ChatSessionData? saved = await store.readSessions();
    expect(saved?.sessions.single.entries.single.text, 'new');
    tmpLink.deleteSync();

    // A symlinked Nexus folder cannot redirect the store into personal files.
    final Directory linkedFolder = Directory('${root.path}/linked_nexus');
    final Link folderLink = Link(linkedFolder.path);
    folderLink.createSync(outside.path);
    final DocumentsChatLogStore linkedStore = DocumentsChatLogStore(
      directory: () async => linkedFolder,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(linkedStore);
    expect(await linkedStore.readSessions(), isNull);
    await linkedStore.writeSessions(<ChatSession>[
      session('folder-link', const <ChatEntry>[ChatEntry('bad', mine: true)]),
    ], 'folder-link');
    await linkedStore.flush();
    expect(victim.readAsStringSync(), 'PERSONAL FILE');
    expect(outside.listSync().map((e) => e.path.split('/').last).toSet(),
        <String>{'keep.txt', 'outside_chats.json', 'hard.json'});
  });

  test('0-byte, 1-byte and huge chat files do not crash or resurrect old prefs',
      () async {
    final Directory dir = Directory('${root.path}/sizes')..createSync();
    final DocumentsChatLogStore store = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(store);
    final ChatSession old = session('old-preferences',
        const <ChatEntry>[ChatEntry('STALE PREFERENCE', mine: true)]);
    SharedPreferences.setMockInitialValues(<String, Object>{
      SharedPrefsChatLogStore.sessionsKey:
          encodeStoredSessions(<ChatSession>[old], old.id),
    });
    final File file = File('${dir.path}/$kChatSessionsFileName');

    for (final List<int> bytes in <List<int>>[
      <int>[],
      <int>[0x7b],
    ]) {
      file.writeAsBytesSync(bytes, flush: true);
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      expect(chat.sessions, isEmpty);
      expect(
        chat.sessions.any(
          (ChatSession s) => s.entries.any((ChatEntry e) => e.text.contains('STALE')),
        ),
        isFalse,
      );
    }

    // A huge file is refused by length before any JSON decode.
    final RandomAccessFile raf = file.openSync(mode: FileMode.write);
    raf.setPositionSync(kMaxChatStoreBytes + 32);
    raf.writeFromSync(<int>[1]);
    raf.closeSync();
    expect(file.lengthSync(), greaterThan(kMaxChatStoreBytes));
    final Stdout? _ = null;
    final Stopwatch watch = Stopwatch()..start();
    expect(await store.readSessions(), isNull);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));

    // A valid new store still lands after the damaged one.
    await store.writeSessions(<ChatSession>[
      session('fresh', const <ChatEntry>[ChatEntry('recovered', mine: true)]),
    ], 'fresh');
    await store.flush();
    final ChatLog again = ChatLog(store: store, sessions: store);
    await again.attach();
    expect(again.sessions.single.entries.single.text, 'recovered');
  });

  test('full disk leaves the old valid store and removes every temp file',
      () async {
    final Directory dir = Directory('${root.path}/full')..createSync();
    final DocumentsChatLogStore store = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(store);
    final File file = File('${dir.path}/$kChatSessionsFileName');
    await store.writeSessions(<ChatSession>[
      session('full', const <ChatEntry>[ChatEntry('before full', mine: true)]),
    ], 'full');
    await store.flush();
    final String before = file.readAsStringSync();
    expect(before, contains('before full'));

    Process.runSync('chmod', <String>['500', dir.path]);
    try {
      await store.writeSessions(<ChatSession>[
        session('full', const <ChatEntry>[ChatEntry('while full', mine: true)]),
      ], 'full');
      await store.flush();
      expect(file.readAsStringSync(), before);
      expect(
        dir.listSync().where((e) => e.path.endsWith('.tmp')).toList(),
        isEmpty,
      );
      expect(decodeStoredSessions(file.readAsStringSync()), isNotNull);
    } finally {
      Process.runSync('chmod', <String>['700', dir.path]);
    }

    await store.writeSessions(<ChatSession>[
      session('full', const <ChatEntry>[ChatEntry('after restore', mine: true)]),
    ], 'full');
    await store.flush();
    expect(file.readAsStringSync(), contains('after restore'));
    expect(
      dir.listSync().where((e) => e.path.endsWith('.tmp')).toList(),
      isEmpty,
    );
  });

  test('two stores writing the same chat file at once keep whole valid JSON',
      () async {
    final Directory dir = Directory('${root.path}/race')..createSync();
    final DocumentsChatLogStore a = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    final DocumentsChatLogStore b = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(a);
    stores.add(b);
    for (int i = 0; i < 6; i++) {
      await Future.wait(<Future<void>>[
        a.writeSessions(<ChatSession>[
          session('race-a-$i', <ChatEntry>[
            ChatEntry('A writes whole $i ${'a' * 100}', mine: true),
          ]),
        ], 'race-a-$i'),
        b.writeSessions(<ChatSession>[
          session('race-b-$i', <ChatEntry>[
            ChatEntry('B writes whole $i ${'b' * 100}', mine: true),
          ]),
        ], 'race-b-$i'),
      ]);
    }
    await a.flush();
    await b.flush();
    final DocumentsChatLogStore check = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(check);
    final ChatSessionData? data = await check.readSessions();
    expect(data, isNotNull);
    expect(data!.sessions, hasLength(1));
    final ChatSession only = data.sessions.single;
    expect(only.id, anyOf(startsWith('race-a-'), startsWith('race-b-')));
    expect(only.entries, hasLength(1));
    expect(
      only.entries.single.text,
      startsWith(only.id.startsWith('race-a-') ? 'A writes whole' : 'B writes whole'),
    );
    expect(only.entries.single.id, isNull);
    expect(
      dir.listSync().where((e) => e.path.endsWith('.tmp')).toList(),
      isEmpty,
    );
  });

  test('same size and time content change is read fresh, and same-id conflicts keep both',
      () async {
    final Directory dir = Directory('${root.path}/same')..createSync();
    final File file = File('${dir.path}/$kChatSessionsFileName');
    final DateTime when = DateTime.utc(2026, 1, 1);
    final ChatSession first = ChatSession(
      id: 'same-size',
      createdAt: when,
      updatedAt: when,
      entries: const <ChatEntry>[
        ChatEntry('AAAA', mine: true, id: 'e1', at: 1),
      ],
    );
    file.writeAsStringSync(encodeStoredSessions(<ChatSession>[first], first.id));
    final FileStat stat = file.statSync();
    final int length = file.lengthSync();
    final DateTime modified = stat.modified;
    final ChatSession second = ChatSession(
      id: 'same-size',
      createdAt: when,
      updatedAt: when,
      entries: const <ChatEntry>[
        ChatEntry('BBBB', mine: true, id: 'e1', at: 1),
      ],
    );
    final String encodedSecond =
        encodeStoredSessions(<ChatSession>[second], second.id);
    expect(encodedSecond.length, length);
    file.writeAsStringSync(encodedSecond, flush: true);
    file.setLastModifiedSync(modified);
    expect(file.lengthSync(), length);
    expect(file.statSync().modified, modified);

    final DocumentsChatLogStore store = DocumentsChatLogStore(
      directory: () async => dir,
      legacy: SharedPrefsChatLogStore(),
    );
    stores.add(store);
    final ChatLog fresh = ChatLog(store: store, sessions: store);
    await fresh.attach();
    expect(fresh.sessions.single.entries.single.text, 'BBBB');

    // The same entry id with changed content, size and timestamp equal on two
    // devices is a conflict; both lines survive and both devices converge.
    final ChatEntry entryA = const ChatEntry('AAAA', mine: true, id: 'e1', at: 1);
    final ChatEntry entryB = const ChatEntry('BBBB', mine: true, id: 'e1', at: 1);
    final ChatLog logA = await makeLog('conf-a', seed: <ChatSession>[
      session('conf-1', <ChatEntry>[entryA]),
    ]);
    final ChatLog logB = await makeLog('conf-b', seed: <ChatSession>[
      session('conf-1', <ChatEntry>[entryB]),
    ]);
    expect(logB.applySyncState(logA.exportSyncState(sessionId: 'conf-1')), isTrue);
    expect(logA.applySyncState(logB.exportSyncState(sessionId: 'conf-1')), isTrue);
    final List<String> textsA = sessionById(logA, 'conf-1')!
        .entries
        .map((ChatEntry e) => e.text)
        .toList()
      ..sort();
    final List<String> textsB = sessionById(logB, 'conf-1')!
        .entries
        .map((ChatEntry e) => e.text)
        .toList()
      ..sort();
    expect(textsA, <String>['AAAA', 'BBBB']);
    expect(textsB, textsA);
    expect(
      sessionById(logA, 'conf-1')!.entries.map((ChatEntry e) => e.id).toList(),
      sessionById(logB, 'conf-1')!.entries.map((ChatEntry e) => e.id).toList(),
    );
  });

  test('a clock change that makes an old session look newer cannot replace newer content or title',
      () async {
    final ChatLog current = await makeLog('clock', seed: <ChatSession>[
      session(
        'clock-1',
        const <ChatEntry>[
          ChatEntry('Old line', mine: true, id: 'e1', at: 1),
          ChatEntry('New line', mine: true, id: 'e2', at: 2),
        ],
        updatedAt: DateTime.utc(2026, 1, 2),
        title: 'New title',
        metaRevision: 1,
      ),
    ]);
    final ChatSession old = session(
      'clock-1',
      const <ChatEntry>[ChatEntry('Old line', mine: true, id: 'e1', at: 1)],
      createdAt: DateTime.utc(2000, 1, 1),
      updatedAt: DateTime.utc(2099, 1, 1),
      title: 'Old title',
      metaRevision: 0,
    );
    expect(
      current.applySyncState(frame(old, id: 'clock-1', rev: 999)),
      isTrue,
    );
    final ChatSession main = sessionById(current, 'clock-1')!;
    expect(main.title, 'New title');
    expect(
      main.entries.map((ChatEntry e) => e.text).toSet(),
      containsAll(<String>['Old line', 'New line']),
    );
    // The losing old title is kept as a conflict copy, not lost.
    expect(
      current.sessions.any(
        (ChatSession s) => s.id != 'clock-1' && s.customTitle == 'Old title',
      ),
      isTrue,
    );
  });

  test('rename and delete arriving in either order after reconnect settle to a kept tombstone',
      () async {
    for (final bool renameFirst in <bool>[true, false]) {
      final String name = renameFirst ? 'order-rf' : 'order-df';
      final ChatLog chat = await makeLog(name, seed: <ChatSession>[
        session('order-1', const <ChatEntry>[
          ChatEntry('Shared line', mine: true, id: 'e1', at: 1),
        ]),
      ]);
      final ChatSession renamed = session(
        'order-1',
        const <ChatEntry>[ChatEntry('Shared line', mine: true, id: 'e1', at: 1)],
        updatedAt: DateTime.utc(2026, 2, 1),
        title: 'Renamed',
        metaRevision: 1,
      );
      final int deleteAt = DateTime.now().microsecondsSinceEpoch + 1000;
      final Map<String, dynamic> renameFrame =
          frame(renamed, id: 'order-1', rev: 2);
      final Map<String, dynamic> deleteFrame =
          frame(null, id: 'order-1', deleted: <String, int>{'order-1': deleteAt}, rev: 3);
      if (renameFirst) {
        expect(chat.applySyncState(renameFrame), isTrue);
        expect(chat.applySyncState(deleteFrame), isTrue);
      } else {
        expect(chat.applySyncState(deleteFrame), isTrue);
        expect(chat.applySyncState(renameFrame), isFalse);
      }
      expect(sessionById(chat, 'order-1'), isNull);
      expect(chat.deletedSessions.containsKey('order-1'), isTrue);
      // A stale renamed copy with a future clock cannot revive the chat.
      final ChatSession futureRename = session(
        'order-1',
        const <ChatEntry>[ChatEntry('Shared line', mine: true, id: 'e1', at: 1)],
        updatedAt: DateTime.utc(2099, 1, 1),
        title: 'Renamed',
        metaRevision: 1,
      );
      expect(
        chat.applySyncState(frame(futureRename, id: 'order-1', rev: 999)),
        isFalse,
      );
      expect(sessionById(chat, 'order-1'), isNull);

      final DocumentsChatLogStore store = makeStore('$name-restart');
      final DocumentsChatLogStore original = stores[stores.length - 2];
      await original.flush();
      final ChatLog restart = ChatLog(store: original, sessions: original);
      await restart.attach();
      expect(sessionById(restart, 'order-1'), isNull);
      expect(restart.deletedSessions.containsKey('order-1'), isTrue);
      expect(store, isNotNull);
    }
  });

  test('malformed frames and voice-note paths are refused or reduced to safe metadata',
      () async {
    final ChatLog chat = await makeLog('frames', seed: <ChatSession>[
      session('safe-1', const <ChatEntry>[
        ChatEntry('Local line', mine: true, id: 'e1', at: 1),
      ]),
    ]);
    final File victim = File('${root.path}/victim.wav')
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    final DocumentsChatLogStore store = stores.last;
    await store.flush();
    final File chatFile = File('${root.path}/frames/$kChatSessionsFileName');
    final String before = chatFile.readAsStringSync();

    final List<Map<String, dynamic>> bad = <Map<String, dynamic>>[
      frame(session('safe-1', const <ChatEntry>[ChatEntry('x')]), id: '../../safe-1'),
      frame(session('safe-1', const <ChatEntry>[ChatEntry('x')]), id: '/tmp/safe-1'),
      <String, dynamic>{
        'v': 1,
        'sessionId': 'safe-1',
        'sessions': <Map<String, Object?>>[
          session('safe-1', const <ChatEntry>[ChatEntry('x')]).toSyncJson(),
          session('safe-1', const <ChatEntry>[ChatEntry('y')]).toSyncJson(),
        ],
        'deleted': <String, int>{},
      },
      <String, dynamic>{
        'v': 1,
        'sessionId': 'safe-1',
        'sessions': <Map<String, Object?>>[],
        'deleted': <String, Object?>{'safe-1': 'not-a-time'},
      },
      <String, dynamic>{
        'v': 1,
        'sessionId': 'safe-1',
        'sessions': <Map<String, Object?>>[],
        'deleted': <String, Object?>{'other': 123},
      },
    ];
    for (final Map<String, dynamic> payload in bad) {
      expect(ChatLog.isSafeSyncPayload(payload), isFalse);
      expect(chat.applySyncState(payload), isFalse);
    }
    final Map<String, dynamic> huge = <String, dynamic>{
      'v': 1,
      'sessionId': 'safe-1',
      'sessions': <Map<String, Object?>>[
        session('safe-1', <ChatEntry>[
          ChatEntry('z' * (ChatLog.kMaxSyncPayloadBytes + 100), mine: true),
        ]).toSyncJson(),
      ],
      'deleted': <String, int>{},
    };
    expect(ChatLog.isSafeSyncPayload(huge), isFalse);
    expect(chat.applySyncState(huge), isFalse);
    await store.flush();
    expect(chatFile.readAsStringSync(), before);

    final Map<String, dynamic> noteFrame = <String, dynamic>{
      'v': 1,
      'rev': 2,
      'sessionId': 'safe-1',
      'sessions': <Map<String, Object?>>[
        <String, Object?>{
          'id': 'safe-1',
          'createdAt': DateTime.utc(2026, 1, 1).toIso8601String(),
          'updatedAt': DateTime.utc(2026, 1, 1).toIso8601String(),
          'entries': <Map<String, Object?>>[
            <String, Object?>{
              'text': 'Voice note attached',
              'mine': true,
              'id': 'e2',
              'at': 2,
              'attachmentName': '../../victim.wav',
              'filePath': victim.path,
              'imagePath': victim.path,
              'image': victim.path,
            },
            <String, Object?>{
              'text': 'Absolute name',
              'mine': true,
              'id': 'e3',
              'at': 3,
              'attachmentName': '/etc/passwd',
            },
            <String, Object?>{
              'text': 'Dot name',
              'mine': true,
              'id': 'e4',
              'at': 4,
              'attachmentName': '..',
            },
          ],
        },
      ],
      'deleted': <String, int>{},
    };
    expect(ChatLog.isSafeSyncPayload(noteFrame), isTrue);
    expect(chat.applySyncState(noteFrame), isTrue);
    final ChatSession merged = sessionById(chat, 'safe-1')!;
    final List<ChatEntry> entries = merged.entries;
    final ChatEntry voice = entries.firstWhere((e) => e.id == 'e2');
    expect(voice.attachmentName, 'victim.wav');
    expect(voice.filePath, isNull);
    expect(voice.imagePath, isNull);
    expect(voice.imagePaths, isEmpty);
    expect(entries.firstWhere((e) => e.id == 'e3').attachmentName, 'passwd');
    expect(entries.firstWhere((e) => e.id == 'e4').attachmentName, isNull);
    expect(victim.readAsBytesSync(), <int>[1, 2, 3, 4]);
    expect(
      root.listSync().where((e) => e.path.split('/').last == 'voice.wav'),
      isEmpty,
    );
    // Export also scrubs a local path-like attachment name.
    final ChatLog local = await makeLog('local-note', seed: <ChatSession>[
      session('local-note-1', const <ChatEntry>[
        ChatEntry('Voice', mine: true, id: 'e1', at: 1, attachmentName: '../secret.wav'),
      ]),
    ]);
    final Map<String, dynamic> exported =
        local.exportSyncState(sessionId: 'local-note-1');
    final Map<dynamic, dynamic> row =
        (exported['sessions'] as List<dynamic>).single as Map<dynamic, dynamic>;
    final Map<dynamic, dynamic> entry =
        (row['entries'] as List<dynamic>).single as Map<dynamic, dynamic>;
    expect(entry['attachmentName'], 'secret.wav');
    expect(entry.containsKey('file'), isFalse);
    expect(entry.containsKey('image'), isFalse);
  });
}
