// The archive: one readable file out, the same file back in, nothing twice.
//
// These tests are about the file and the merge rules, not the screen: the
// envelope round-trips, no key or token can appear in it, a foreign file is
// refused with a sentence, and the second import of one archive changes
// nothing. The screen's own half is proved on the phone, in
// `integration_test/phone_archive_test.dart`.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/archive.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/failure_log.dart';
import 'package:nexus/core/tool_switches.dart' show ToolKind;

ChatEntry _line(String text, {bool mine = false}) =>
    ChatEntry(text, mine: mine);

ChatSession _session(List<ChatEntry> entries, {String id = 'chat-1'}) =>
    ChatSession(
      id: id,
      createdAt: DateTime.utc(2026, 12, 10, 8),
      updatedAt: DateTime.utc(2026, 12, 10, 9),
      entries: entries,
    );

void main() {
  group('the file', () {
    test('round-trips every section it carries', () {
      final ChatSession session = _session(<ChatEntry>[
        _line('What is my wifi password?', mine: true),
        _line('Nexus does not keep that.'),
      ]);
      final String text = NexusArchive.build(
        chat: <String, dynamic>{
          'sessions': <Map<String, Object?>>[session.toJson()],
        },
        failureLog: <String, dynamic>{
          'entries': <Map<String, dynamic>>[
            FailureEntry(
              time: DateTime.utc(2026, 12, 11, 9, 30),
              tool: 'Clipboard',
              sentence: 'That did not reach the other device.',
              detail: 'socket closed',
            ).toJson(),
          ],
        },
        phrases: <String, String>{'bring me home': 'show my devices'},
        tools: <String, bool>{'clipboard': false, 'pairing': true},
        devices: <Map<String, String>>[
          <String, String>{'name': 'My PC', 'id': 'example-pc'},
        ],
        now: DateTime.utc(2026, 12, 11, 9),
      );

      final ArchiveData data = ArchiveData.parse(text);
      expect(data.sessions.single.id, 'chat-1');
      expect(data.lineCount, 2);
      expect(data.sessions.single.entries.first.text, 'What is my wifi password?');
      expect(data.failures.single.tool, 'Clipboard');
      expect(data.phrases['bring me home'], 'show my devices');
      expect(data.tools['pairing'], isTrue);
      expect(data.devices.single.name, 'My PC');
      expect(data.exportedAt, DateTime.utc(2026, 12, 11, 9));
    });

    test('is written to be read: indented, and saying what is not in it', () {
      final String text = NexusArchive.build(
        chat: <String, dynamic>{'sessions': <Map<String, Object?>>[]},
        failureLog: <String, dynamic>{'entries': <Map<String, dynamic>>[]},
        phrases: <String, String>{},
        tools: <String, bool>{},
        devices: <Map<String, String>>[],
      );
      expect(text.contains('\n  "format": "nexus-archive"'), isTrue);
      expect(text.contains(kArchiveNoSecretsLine), isTrue);
    });

    test('carries no key, token or pairing code', () {
      final String text = NexusArchive.build(
        chat: <String, dynamic>{'sessions': <Map<String, Object?>>[]},
        failureLog: <String, dynamic>{'entries': <Map<String, dynamic>>[]},
        phrases: <String, String>{'a': 'b'},
        tools: <String, bool>{'clipboard': true},
        devices: <Map<String, String>>[
          <String, String>{'name': 'My PC', 'id': 'example-pc'},
        ],
      ).toLowerCase();
      // The promise line names the words it leaves out, so it is removed before
      // the search: what is being proved is that nothing else says them.
      final String body = text.replaceAll(
        kArchiveNoSecretsLine.toLowerCase(),
        '',
      );
      for (final String forbidden in <String>[
        'publickey',
        'public_key',
        'token',
        'secret',
        'pairingcode',
        'bridge',
      ]) {
        expect(
          body.contains(forbidden),
          isFalse,
          reason: 'an archive must not carry "$forbidden"',
        );
      }
    });

    test('says plainly what a device name is not', () {
      const ArchiveDevice device = ArchiveDevice(id: 'pc', name: 'My PC');
      expect(device.toJson().keys, containsAll(<String>['name', 'id']));
      expect(ArchiveDevice.fromJson(<String, Object?>{'name': 'x'}), isNull);
    });
  });

  group('a file that is not ours', () {
    test('is refused when it is not text', () {
      expect(
        () => ArchiveData.parse('this is not a file'),
        throwsA(
          isA<ArchiveFormatException>().having(
            (ArchiveFormatException e) => e.message,
            'message',
            contains('not text'),
          ),
        ),
      );
    });

    test('is refused when the format is somebody else\'s', () {
      expect(
        () => ArchiveData.parse('{"format":"something-else","version":1}'),
        throwsA(
          isA<ArchiveFormatException>().having(
            (ArchiveFormatException e) => e.message,
            'message',
            contains('not a Nexus archive'),
          ),
        ),
      );
    });

    test('is refused when a newer Nexus wrote it', () {
      expect(
        () => ArchiveData.parse(
          '{"format":"nexus-archive","version":${kArchiveVersion + 1}}',
        ),
        throwsA(
          isA<ArchiveFormatException>().having(
            (ArchiveFormatException e) => e.message,
            'message',
            contains('newer Nexus'),
          ),
        ),
      );
    });
  });

  group('merging', () {
    test('importing one archive twice adds its lines once', () {
      final ChatLog log = ChatLog(store: MemoryChatLogStore());
      final ChatSession incoming = _session(<ChatEntry>[
        _line('A line the archive keeps', mine: true),
        _line('And the answer.'),
      ]);

      expect(log.mergeSessions(<ChatSession>[incoming]), 2);
      expect(log.mergeSessions(<ChatSession>[incoming]), 0);
      expect(log.sessions.length, 1);
      expect(log.sessions.single.entries.length, 2);
    });

    test('a conversation the phone already has gains only the lines it lacks', () {
      final ChatLog log = ChatLog(store: MemoryChatLogStore());
      log.mergeSessions(<ChatSession>[
        _session(<ChatEntry>[_line('one', mine: true)]),
      ]);

      final int added = log.mergeSessions(<ChatSession>[
        _session(<ChatEntry>[
          _line('one', mine: true),
          _line('two', mine: true),
        ]),
      ]);

      expect(added, 1);
      expect(log.sessions.single.entries.length, 2);
      // The conversation keeps the time it was started here.
      expect(log.sessions.single.createdAt, DateTime.utc(2026, 12, 10, 8));
    });

    test('a new conversation arrives whole', () {
      final ChatLog log = ChatLog(store: MemoryChatLogStore());
      final int added = log.mergeSessions(<ChatSession>[
        _session(<ChatEntry>[_line('fresh', mine: true)], id: 'chat-2'),
      ]);
      expect(added, 1);
      expect(log.sessions.single.id, 'chat-2');
    });

    test('failures keep one copy of each and stay newest first', () {
      final FailureEntry older = FailureEntry(
        time: DateTime.utc(2026, 12, 10, 8),
        tool: 'Pairing',
        sentence: 'The other device stopped answering.',
        detail: 'timeout',
      );
      final FailureEntry newer = FailureEntry(
        time: DateTime.utc(2026, 12, 11, 8),
        tool: 'Clipboard',
        sentence: 'That did not reach the other device.',
        detail: 'socket closed',
      );

      final List<FailureEntry> merged = ArchiveMerge.failures(
        <FailureEntry>[newer],
        <FailureEntry>[older, newer],
      );
      expect(merged.length, 2);
      expect(merged.first.tool, 'Clipboard');
      expect(merged.last.tool, 'Pairing');
    });

    test('phrases the phone already learned are not overwritten', () {
      final Map<String, String> merged = ArchiveMerge.phrases(
        <String, String>{'bring me home': 'show my devices'},
        <String, String>{
          'bring me home': 'something else',
          'make it dark': 'dark mode',
        },
      );
      expect(merged.length, 2);
      expect(merged['bring me home'], 'show my devices');
      expect(merged['make it dark'], 'dark mode');
    });

    test('devices are matched by id and the phone\'s own row wins', () {
      final List<ArchiveDevice> merged = ArchiveMerge.devices(
        <ArchiveDevice>[const ArchiveDevice(id: 'pc', name: 'My PC')],
        <ArchiveDevice>[
          const ArchiveDevice(id: 'pc', name: 'An older name'),
          const ArchiveDevice(id: 'mac', name: 'Studio Mac'),
        ],
      );
      expect(merged.length, 2);
      expect(merged.first.name, 'My PC');
    });

    test('a switch the owner has set is not moved by an import', () {
      // A fresh install: every switch is at its shipped default, so the file
      // may set them all.
      final Map<String, bool> listed = <String, bool>{
        'clipboard': true,
        'reminders': false,
        'pairing': true,
        'not a tool': true,
      };
      final Map<String, bool> fresh = ArchiveMerge.toolsToApply(
        ArchiveMerge.readTools(
          (ToolKind tool) => kArchiveToolDefaults[tool.name]!,
        ),
        listed,
      );
      expect(fresh, <String, bool>{
        'clipboard': true,
        'reminders': false,
        'pairing': true,
      });

      // The owner turned reminders off here; the file's value is theirs to keep.
      final Map<String, bool> current = <String, bool>{
        for (final ToolKind tool in ToolKind.values)
          tool.name: kArchiveToolDefaults[tool.name]!,
      }..['reminders'] = false;
      final Map<String, bool> applied = ArchiveMerge.toolsToApply(
        current,
        <String, bool>{'reminders': true, 'clipboard': true},
      );
      expect(applied, <String, bool>{'clipboard': true});
    });
  });
}
