// Round 58 Job 2: storage attacks on the file link, attachments and local list.
// Real loopback HTTP, real temp folders and real files; no phone and no ADB.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/attachments.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/local_library.dart';
import 'package:nexus/mesh/file_transfer_service.dart';

const String _senderId = 'r58-peer-0001';
const String _token = 'r58-token-0123456789';

class _Rx {
  _Rx(this.service, this.folder);
  final FileTransferService service;
  final Directory folder;
  int get port => service.boundPort;
}

Future<String> _sign(
  String key, {
  required String senderId,
  required String nonce,
  required String filename,
  required int size,
}) async {
  final Mac mac = await Hmac.sha256().calculateMac(
    utf8.encode(
      transferSignaturePayload(
        senderId: senderId,
        nonce: nonce,
        filename: filename,
        size: size,
      ),
    ),
    secretKey: SecretKey(utf8.encode(key)),
  );
  return base64Encode(mac.bytes);
}

Future<String> _nonce(int port) async {
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest request = await client.getUrl(
      Uri(scheme: 'http', host: '127.0.0.1', port: port, path: kNexusHelloPath),
    );
    final HttpClientResponse response = await request.close();
    final String body = await utf8.decoder.bind(response).join();
    return (jsonDecode(body) as Map<String, dynamic>)['nonce'] as String;
  } finally {
    client.close(force: true);
  }
}

Future<({int status, String body})> _upload(
  _Rx rx, {
  String filename = 'note.txt',
  List<int> bytes = const <int>[],
  int? declaredSize,
}) async {
  final int size = declaredSize ?? bytes.length;
  final String nonce = await _nonce(rx.port);
  final String signature = await _sign(
    _token,
    senderId: _senderId,
    nonce: nonce,
    filename: filename,
    size: size,
  );
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest request = await client.postUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: rx.port,
        path: kNexusFilePath,
      ),
    );
    request.headers
      ..set(kHeaderDevice, _senderId)
      ..set(kHeaderName, 'Peer')
      ..set(kHeaderNonce, nonce)
      ..set(kHeaderSignature, signature)
      ..set(kHeaderFilename, filename)
      ..set(kHeaderSize, '$size');
    request.contentLength = bytes.length;
    if (bytes.isNotEmpty) request.add(bytes);
    final HttpClientResponse response = await request.close();
    final String body = await utf8.decoder.bind(response).join();
    return (status: response.statusCode, body: body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory root;
  final List<_Rx> receivers = <_Rx>[];

  setUp(() async {
    LinkTls.debugUsePlainHttp = true;
    FileTransferService.debugFreeSpaceProbe = null;
    FileTransferService.debugNow = null;
    root = await Directory.systemTemp.createTemp('nexus_r58_link_');
  });

  tearDown(() async {
    for (final _Rx rx in receivers) {
      await rx.service.stop();
    }
    receivers.clear();
    FileTransferService.debugFreeSpaceProbe = null;
    FileTransferService.debugNow = null;
    LinkTls.debugUsePlainHttp = false;
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  Future<_Rx> startRx(Directory folder) async {
    final FileTransferService service = FileTransferService(
      port: 0,
      directory: () async => folder,
      token: _token,
    );
    service.peerNameLookup = (String id) => id == _senderId ? 'Peer' : null;
    await service.start();
    expect(service.running, isTrue, reason: service.problem);
    final _Rx rx = _Rx(service, folder);
    receivers.add(rx);
    return rx;
  }

  test(
    'peer names with .. or absolute paths are refused; outside files stay',
    () async {
      final File outside = File('${root.path}/outside.txt')
        ..writeAsStringSync('PERSONAL');
      final String absTarget = '${root.path}/abs-evil.txt';
      final Directory folder = Directory('${root.path}/rx')..createSync();
      final _Rx rx = await startRx(folder);
      for (final String name in <String>[
        '../outside.txt',
        '..\\outside.txt',
        absTarget,
        '..',
        '.',
        'sub/../../outside.txt',
      ]) {
        final ({int status, String body}) result = await _upload(
          rx,
          filename: name,
          bytes: utf8.encode('EVIL'),
        );
        expect(result.status, isNot(HttpStatus.ok), reason: name);
      }
      expect(outside.readAsStringSync(), 'PERSONAL');
      expect(File(absTarget).existsSync(), isFalse);
      expect(folder.listSync(), isEmpty);
      expect(rx.service.received, isEmpty);
    },
  );

  test('a symlink, FIFO or hardlink at a target name is kept; upload gets a conflict name', () async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    final File outside = File('${root.path}/outside.bin')
      ..writeAsStringSync('OUTSIDE');
    final File hardOutside = File('${root.path}/hard-outside.bin')
      ..writeAsStringSync('HARD');
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final String stamp = '20261226-120000';
    final String linkPath = '${folder.path}/$stamp-link.txt';
    final String fifoPath = '${folder.path}/$stamp-fifo.txt';
    final String hardPath = '${folder.path}/$stamp-hard.txt';
    Link(linkPath).createSync(outside.path);
    expect(Process.runSync('mkfifo', <String>[fifoPath]).exitCode, 0);
    expect(
      Process.runSync('ln', <String>[hardOutside.path, hardPath]).exitCode,
      0,
    );
    FileTransferService.debugNow = () => DateTime(2026, 12, 26, 12);
    final _Rx rx = await startRx(folder);

    for (final String name in <String>['link.txt', 'fifo.txt', 'hard.txt']) {
      final ({int status, String body}) result = await _upload(
        rx,
        filename: name,
        bytes: utf8.encode('NEW-$name'),
      );
      expect(result.status, HttpStatus.ok, reason: '$name: ${result.body}');
    }
    expect(outside.readAsStringSync(), 'OUTSIDE');
    expect(hardOutside.readAsStringSync(), 'HARD');
    expect(FileSystemEntity.isLinkSync(linkPath), isTrue);
    expect(Link(linkPath).targetSync(), outside.path);
    expect(
      (Process.runSync('stat', <String>['-c', '%F', fifoPath]).stdout as String)
          .toLowerCase()
          .contains('fifo'),
      isTrue,
    );
    expect(File(hardPath).readAsStringSync(), 'HARD');
    expect(rx.service.received, hasLength(3));
    for (final ReceivedFile received in rx.service.received) {
      expect(received.path, contains(' (1)'));
      expect(File(received.path).readAsStringSync(), startsWith('NEW-'));
    }
  });

  test('startup cleanup removes stale regular parts only; links and hardlinks stay', () async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final File outside = File('${root.path}/outside.txt')
      ..writeAsStringSync('OUTSIDE');
    final File hardOutside = File('${root.path}/hard.txt')
      ..writeAsStringSync('HARD');
    final File stale = File('${folder.path}/stale.part')
      ..writeAsStringSync('old part');
    final String linkPart = '${folder.path}/link.part';
    Link(linkPart).createSync(outside.path);
    final String hardPart = '${folder.path}/hard.part';
    expect(
      Process.runSync('ln', <String>[hardOutside.path, hardPart]).exitCode,
      0,
    );

    await startRx(folder);
    expect(stale.existsSync(), isFalse);
    expect(FileSystemEntity.isLinkSync(linkPart), isTrue);
    expect(Link(linkPart).targetSync(), outside.path);
    expect(File(hardPart).existsSync(), isTrue);
    expect(outside.readAsStringSync(), 'OUTSIDE');
    expect(hardOutside.readAsStringSync(), 'HARD');
  });

  test('0-byte and 1-byte files save; an oversized upload is refused with nothing left', () async {
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final _Rx rx = await startRx(folder);
    expect(
      (await _upload(rx, filename: 'empty.bin', bytes: const <int>[])).status,
      HttpStatus.ok,
    );
    expect(
      (await _upload(rx, filename: 'one.bin', bytes: const <int>[7])).status,
      HttpStatus.ok,
    );
    final ({int status, String body}) huge = await _upload(
      rx,
      filename: 'huge.bin',
      bytes: const <int>[1],
      declaredSize: kMaxUploadBytes + 1,
    );
    expect(huge.status, HttpStatus.requestEntityTooLarge);
    expect(rx.service.received, hasLength(2));
    final ReceivedFile empty = rx.service.received.firstWhere(
      (ReceivedFile f) => f.name == 'empty.bin',
    );
    final ReceivedFile one = rx.service.received.firstWhere(
      (ReceivedFile f) => f.name == 'one.bin',
    );
    expect(File(empty.path).lengthSync(), 0);
    expect(File(one.path).readAsBytesSync(), <int>[7]);
    expect(
      folder.listSync().where((FileSystemEntity e) => e.path.endsWith('.part')),
      isEmpty,
    );
    expect(folder.listSync(), hasLength(2));
  });

  test('two devices writing the same name at once keep both files', () async {
    FileTransferService.debugNow = () => DateTime(2026, 12, 26, 12, 30);
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final _Rx rx = await startRx(folder);
    final List<({int status, String body})> results = await Future.wait(
      <Future<({int status, String body})>>[
        _upload(rx, filename: 'same.txt', bytes: utf8.encode('AAA')),
        _upload(rx, filename: 'same.txt', bytes: utf8.encode('BBB')),
      ],
    );
    expect(results.every((r) => r.status == HttpStatus.ok), isTrue);
    expect(rx.service.received, hasLength(2));
    final Set<String> paths = rx.service.received
        .map((ReceivedFile f) => f.path)
        .toSet();
    expect(paths, hasLength(2));
    final Set<String> bodies = paths
        .map((String p) => File(p).readAsStringSync())
        .toSet();
    expect(bodies, <String>{'AAA', 'BBB'});
    expect(
      folder.listSync().where((FileSystemEntity e) => e.path.endsWith('.part')),
      isEmpty,
    );
  });

  test('a full disk refuses the upload and leaves old files valid', () async {
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final _Rx rx = await startRx(folder);
    expect(
      (await _upload(
        rx,
        filename: 'old.txt',
        bytes: utf8.encode('KEEP'),
      )).status,
      HttpStatus.ok,
    );
    FileTransferService.debugFreeSpaceProbe = (String dir) async => 1024;
    final ({int status, String body}) full = await _upload(
      rx,
      filename: 'full.txt',
      bytes: utf8.encode('SHOULD NOT LAND'),
    );
    expect(full.status, HttpStatus.insufficientStorage);
    expect(rx.service.received, hasLength(1));
    expect(File(rx.service.received.single.path).readAsStringSync(), 'KEEP');
    expect(folder.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
    expect(folder.listSync(), hasLength(1));
  });

  test(
    'a revoked write folder keeps old files and leaves no partial',
    () async {
      if (!Platform.isLinux && !Platform.isMacOS) return;
      final Directory folder = Directory('${root.path}/rx')..createSync();
      final _Rx rx = await startRx(folder);
      expect(
        (await _upload(
          rx,
          filename: 'old.txt',
          bytes: utf8.encode('KEEP'),
        )).status,
        HttpStatus.ok,
      );
      final String oldPath = rx.service.received.single.path;
      expect(
        Process.runSync('chmod', <String>['500', folder.path]).exitCode,
        0,
      );
      try {
        final ({int status, String body}) failed = await _upload(
          rx,
          filename: 'new.txt',
          bytes: utf8.encode('NEW'),
        );
        expect(failed.status, isNot(HttpStatus.ok));
        expect(rx.service.received, hasLength(1));
        expect(File(oldPath).readAsStringSync(), 'KEEP');
        expect(
          folder.listSync().where((e) => e.path.endsWith('.part')),
          isEmpty,
        );
      } finally {
        Process.runSync('chmod', <String>['700', folder.path]);
      }
    },
  );

  test(
    'deleting an old file while a new upload writes keeps the new file whole',
    () async {
      final Directory folder = Directory('${root.path}/rx')..createSync();
      final _Rx rx = await startRx(folder);
      expect(
        (await _upload(
          rx,
          filename: 'old.txt',
          bytes: utf8.encode('OLD'),
        )).status,
        HttpStatus.ok,
      );
      final File oldFile = File(rx.service.received.single.path);
      final List<int> payload = List<int>.generate(8192, (int i) => i % 251);
      final String nonce = await _nonce(rx.port);
      final String signature = await _sign(
        _token,
        senderId: _senderId,
        nonce: nonce,
        filename: 'during.txt',
        size: payload.length,
      );
      final HttpClient client = HttpClient();
      try {
        final HttpClientRequest request = await client.postUrl(
          Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: rx.port,
            path: kNexusFilePath,
          ),
        );
        request.headers
          ..set(kHeaderDevice, _senderId)
          ..set(kHeaderName, 'Peer')
          ..set(kHeaderNonce, nonce)
          ..set(kHeaderSignature, signature)
          ..set(kHeaderFilename, 'during.txt')
          ..set(kHeaderSize, '${payload.length}');
        request.contentLength = payload.length;
        request.add(payload.sublist(0, 2048));
        await request.flush();
        oldFile.deleteSync();
        expect(oldFile.existsSync(), isFalse);
        request.add(payload.sublist(2048));
        final HttpClientResponse response = await request.close();
        await response.drain<void>();
        expect(response.statusCode, HttpStatus.ok);
      } finally {
        client.close(force: true);
      }
      expect(rx.service.received, hasLength(2));
      final ReceivedFile fresh = rx.service.received.firstWhere(
        (ReceivedFile f) => f.name == 'during.txt',
      );
      expect(File(fresh.path).readAsBytesSync(), payload);
      expect(oldFile.existsSync(), isFalse);
      expect(folder.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
    },
  );

  test('clock changes and same-size same-time content changes never overwrite old files', () async {
    final Directory folder = Directory('${root.path}/rx')..createSync();
    final _Rx rx = await startRx(folder);
    FileTransferService.debugNow = () => DateTime(2026, 12, 26, 10);
    expect(
      (await _upload(
        rx,
        filename: 'clock.txt',
        bytes: utf8.encode('OLD1'),
      )).status,
      HttpStatus.ok,
    );
    final String firstPath = rx.service.received.single.path;
    // Clock moves backwards; old file mtime even moves into the future.
    File(firstPath).setLastModifiedSync(DateTime(2035, 1, 1));
    FileTransferService.debugNow = () => DateTime(2026, 12, 26, 9);
    expect(
      (await _upload(
        rx,
        filename: 'clock.txt',
        bytes: utf8.encode('NEW2'),
      )).status,
      HttpStatus.ok,
    );
    expect(
      (await _upload(
        rx,
        filename: 'clock.txt',
        bytes: utf8.encode('NEW3'),
      )).status,
      HttpStatus.ok,
    );
    expect(rx.service.received, hasLength(3));
    final Set<String> paths = rx.service.received
        .map((ReceivedFile f) => f.path)
        .toSet();
    expect(paths, hasLength(3));
    expect(File(firstPath).readAsStringSync(), 'OLD1');
    final Set<String> bodies = paths
        .map((String p) => File(p).readAsStringSync())
        .toSet();
    expect(bodies, <String>{'OLD1', 'NEW2', 'NEW3'});
  });

  test('a symlinked receive folder is refused and never touched', () async {
    final Directory outside = Directory('${root.path}/outside-dir')
      ..createSync();
    final File victim = File('${outside.path}/victim.txt')
      ..writeAsStringSync('VICTIM');
    final String linkedFolder = '${root.path}/rx-link';
    Link(linkedFolder).createSync(outside.path);
    final _Rx rx = await startRx(Directory(linkedFolder));
    final ({int status, String body}) result = await _upload(
      rx,
      filename: 'evil.txt',
      bytes: utf8.encode('EVIL'),
    );
    expect(result.status, HttpStatus.internalServerError);
    expect(victim.readAsStringSync(), 'VICTIM');
    expect(
      outside.listSync().map((e) => e.path.split('/').last).toSet(),
      <String>{'victim.txt'},
    );
    expect(rx.service.received, isEmpty);
  });

  group('attachment store and local library', () {
    test(
      'attachment store never follows a symlinked folder or source',
      () async {
        final Directory outside = Directory('${root.path}/outside')
          ..createSync();
        final File victim = File('${outside.path}/victim.txt')
          ..writeAsStringSync('VICTIM');
        final String linkFolderPath = '${root.path}/attachments-link';
        Link(linkFolderPath).createSync(outside.path);
        final File source = File('${root.path}/source.txt')
          ..writeAsStringSync('SAFE');
        final AttachmentStore linkedStore = AttachmentStore(
          directory: () async => Directory(linkFolderPath),
        );
        expect(
          await linkedStore.keep(source.path, kind: AttachmentKind.document),
          source.path,
        );
        await linkedStore.clear();
        expect(victim.existsSync(), isTrue);
        expect(victim.readAsStringSync(), 'VICTIM');
        expect(outside.listSync(), hasLength(1));

        final Directory real = Directory('${root.path}/real')..createSync();
        final AttachmentStore store = AttachmentStore(
          directory: () async => real,
        );
        final String sourceLink = '${root.path}/source-link.txt';
        Link(sourceLink).createSync(victim.path);
        expect(
          await store.keep(sourceLink, kind: AttachmentKind.document),
          isNull,
        );
        expect(victim.readAsStringSync(), 'VICTIM');
        expect(real.listSync(), isEmpty);
      },
    );

    test(
      'attachment delete skips symlinks and hardlinks to outside files',
      () async {
        if (!Platform.isLinux && !Platform.isMacOS) return;
        final Directory outside = Directory('${root.path}/outside')
          ..createSync();
        final File victim = File('${outside.path}/victim.txt')
          ..writeAsStringSync('VICTIM');
        final Directory storeDir = Directory('${root.path}/attachments')
          ..createSync();
        final String linkPath = '${storeDir.path}/link.txt';
        Link(linkPath).createSync(victim.path);
        final String hardPath = '${storeDir.path}/hard.txt';
        expect(
          Process.runSync('ln', <String>[victim.path, hardPath]).exitCode,
          0,
        );
        final AttachmentStore store = AttachmentStore(
          directory: () async => storeDir,
        );
        await store.deleteFiles(<String>[linkPath, hardPath]);
        expect(victim.existsSync(), isTrue);
        expect(victim.readAsStringSync(), 'VICTIM');
        expect(FileSystemEntity.isLinkSync(linkPath), isTrue);
        expect(File(hardPath).existsSync(), isTrue);
      },
    );

    test(
      'attachment keep conflicts and a revoked folder keep old files valid',
      () async {
        final Directory folder = Directory('${root.path}/attachments')
          ..createSync();
        final File source = File('${root.path}/voice.wav')
          ..writeAsBytesSync(List<int>.filled(32, 1));
        final AttachmentStore store = AttachmentStore(
          directory: () async => folder,
        );
        final String? first = await store.keep(
          source.path,
          kind: AttachmentKind.document,
        );
        expect(first, isNotNull);
        expect(File(first!).readAsBytesSync(), List<int>.filled(32, 1));
        // Same size and preserved modified time, changed content: new copy.
        final DateTime stamp = File(first).lastModifiedSync();
        source.writeAsBytesSync(List<int>.filled(32, 2));
        source.setLastModifiedSync(stamp);
        final String? second = await store.keep(
          source.path,
          kind: AttachmentKind.document,
        );
        expect(second, isNotNull);
        expect(second, isNot(first));
        expect(File(first).readAsBytesSync(), List<int>.filled(32, 1));
        expect(File(second!).readAsBytesSync(), List<int>.filled(32, 2));
        // Two keeps at once keep both copies.
        final List<String?> concurrent = await Future.wait(<Future<String?>>[
          store.keep(source.path, kind: AttachmentKind.photo),
          store.keep(source.path, kind: AttachmentKind.photo),
        ]);
        expect(concurrent[0], isNotNull);
        expect(concurrent[1], isNotNull);
        expect(concurrent[0], isNot(concurrent[1]));

        if (Platform.isLinux || Platform.isMacOS) {
          expect(
            Process.runSync('chmod', <String>['500', folder.path]).exitCode,
            0,
          );
          try {
            final String? fallback = await store.keep(
              source.path,
              kind: AttachmentKind.document,
            );
            expect(fallback, source.path);
            expect(File(first).readAsBytesSync(), List<int>.filled(32, 1));
            expect(
              folder.listSync().where(
                (FileSystemEntity e) =>
                    e.path.contains('.attach-') || e.path.endsWith('.tmp'),
              ),
              isEmpty,
            );
          } finally {
            Process.runSync('chmod', <String>['700', folder.path]);
          }
        }
      },
    );

    test(
      'local library refuses symlinked folders and skips links and FIFOs',
      () async {
        if (!Platform.isLinux && !Platform.isMacOS) return;
        final Directory outside = Directory('${root.path}/outside-docs')
          ..createSync();
        final File victim = File('${outside.path}/person.txt')
          ..writeAsStringSync('PERSONAL');
        final String linked = '${root.path}/docs-link';
        Link(linked).createSync(outside.path);
        final LocalFolder refused = await DeviceLocalLibrary.readFolder(
          'Documents',
          linked,
        );
        expect(refused.error, isNotNull);
        expect(refused.entries, isEmpty);
        expect(victim.readAsStringSync(), 'PERSONAL');

        final Directory docs = Directory('${root.path}/docs')..createSync();
        File('${docs.path}/safe.txt').writeAsStringSync('SAFE');
        final String linkFile = '${docs.path}/link.txt';
        Link(linkFile).createSync(victim.path);
        final String fifo = '${docs.path}/pipe';
        expect(Process.runSync('mkfifo', <String>[fifo]).exitCode, 0);
        final LocalFolder listed = await DeviceLocalLibrary.readFolder(
          'Documents',
          docs.path,
        );
        expect(listed.error, isNull);
        expect(listed.entries.map((e) => e.name).toList(), <String>[
          'safe.txt',
        ]);
        expect(victim.readAsStringSync(), 'PERSONAL');
        expect(FileSystemEntity.isLinkSync(linkFile), isTrue);
        expect(File('${docs.path}/safe.txt').readAsStringSync(), 'SAFE');
      },
    );
  });
}
