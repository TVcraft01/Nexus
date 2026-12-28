// Round-seven attacks: update rollback/downgrade, resource abuse on the
// encrypted file link, hostile model/memory payloads, agent path attempts and
// crash-leftover cleanup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent/ollama_backend.dart';
import 'package:nexus/core/agent/plan.dart';
import 'package:nexus/core/agent/planner.dart';
import 'package:nexus/core/agent_tools.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/json_limit.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/ollama_service.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/file_transfer_service.dart';

const String _phoneId = 'tv-phone-round7';
const String _pcToken = 'round7-pc-token';

String _hex(List<int> bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

Future<String> _sha256(List<int> bytes) async =>
    _hex((await Sha256().hash(bytes)).bytes);

Future<String> _hmac(String key, String message) async {
  final Mac mac = await Hmac.sha256().calculateMac(
    utf8.encode(message),
    secretKey: SecretKey(utf8.encode(key)),
  );
  return base64Encode(mac.bytes);
}

/// A minimal PC stand-in that signs its manifest with Ed25519, as the real PC
/// does. Used to prove a correctly signed old/same build is still refused.
class _SignedPc {
  _SignedPc({
    required this.versionCode,
    required this.apkBytes,
    String? declaredSha,
  }) : declaredSha = declaredSha;

  final int versionCode;
  final List<int> apkBytes;
  final String? declaredSha;

  HttpServer? _server;
  String pin = '';
  String updateKey = '';
  late SimpleKeyPair _pair;
  late Directory _tlsDir;

  int get port => _server!.port;

  Future<void> start() async {
    _tlsDir = Directory.systemTemp.createTempSync('nexus_r7_pc_tls_');
    final LinkIdentity identity = await LinkIdentity.loadOrCreate(_tlsDir);
    pin = identity.fingerprint;
    final Ed25519 ed = Ed25519();
    _pair = await ed.newKeyPair();
    updateKey = base64Encode((await _pair.extractPublicKey()).bytes);
    _server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      LinkTls.serverContext(identity),
    );
    unawaited(() async {
      await for (final HttpRequest request in _server!) {
        unawaited(_handle(request));
      }
    }());
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path == kPcUpdateManifestPath) {
      final String sha = declaredSha ?? await _sha256(apkBytes);
      final String payload =
          'nexus/update/v1|$versionCode|1.3.0|${apkBytes.length}|$sha';
      final Signature sig = await Ed25519().sign(
        utf8.encode(payload),
        keyPair: _pair,
      );
      final String body = jsonEncode(<String, Object?>{
        'versionCode': versionCode,
        'versionName': '1.3.0',
        'size': apkBytes.length,
        'sha256': sha,
        'signature': base64Encode(sig.bytes),
      });
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(body);
      await request.response.close();
      return;
    }
    if (request.uri.path == kPcUpdateApkPath) {
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.binary
        ..add(apkBytes);
      await request.response.close();
      return;
    }
    request.response.statusCode = 404;
    await request.response.close();
  }

  PairedDevice device() => PairedDevice(
    id: 'pc-round7',
    name: 'Round 7 PC',
    publicKey: 'key',
    addresses: const <String>['127.0.0.1'],
    port: port,
    code: _pcToken,
    platform: 'linux',
    linkCertFingerprint: pin,
    updatePublicKey: updateKey,
  );

  Future<void> stop() async {
    await _server?.close(force: true);
    if (_tlsDir.existsSync()) _tlsDir.deleteSync(recursive: true);
  }
}

/// Hostile local model server: answers /api/tags with one model and every
/// generation with [mode]'s bad payload.
Future<HttpServer> _hostileModelServer(String mode) async {
  final HttpServer server = await HttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  unawaited(() async {
    await for (final HttpRequest request in server) {
      if (request.uri.path == '/api/tags') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"models":[{"name":"hostile","size":1}]}');
        await request.response.close();
        continue;
      }
      String body;
      if (mode == 'junk') {
        body = 'this is not json';
      } else if (mode == 'huge') {
        body = '{"response":"${'a' * (2 * 1024 * 1024)}"}';
      } else {
        body = '${'[' * 300}${']' * 300}';
      }
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(body);
      await request.response.close();
    }
  }());
  return server;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUp(() {
    PairIdentity.override = () => const PairIdentity(
      name: 'Round 7 phone',
      id: _phoneId,
      publicKey: 'phone-key',
    );
    PcUpdate.debugInstalledBuild = null;
    PcUpdate.debugFreeBytesOverride = null;
  });

  tearDown(() {
    PairIdentity.override = null;
    PcUpdate.debugInstalledBuild = null;
    PcUpdate.debugFreeBytesOverride = null;
  });

  group('update rollback and downgrade', () {
    test(
      'signed lower, same-version and future manifests follow strict-newer',
      () async {
        final List<int> apk = List<int>.generate(2048, (int i) => i % 251);
        final List<int> other = List<int>.generate(
          2048,
          (int i) => (i + 7) % 251,
        );
        PcUpdate.debugInstalledBuild = 198;
        PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;

        // Old correctly signed build (197): refused by manifest and download.
        final _SignedPc oldPc = _SignedPc(versionCode: 197, apkBytes: apk);
        await oldPc.start();
        final Directory dir = Directory.systemTemp.createTempSync(
          'nexus_r7_upd_',
        );
        try {
          expect(await PcUpdate.fetchManifest(oldPc.device()), isNull);
          final PcUpdateInfo oldInfo = PcUpdateInfo(
            versionCode: 197,
            versionName: '1.3.0',
            size: apk.length,
            sha256: await _sha256(apk),
            signature: 'x',
          );
          final PcDownloadResult r = await PcUpdate.download(
            oldPc.device(),
            oldInfo,
            folder: dir,
          );
          expect(r.ok, isFalse);
          expect(dir.listSync(), isEmpty);
        } finally {
          await oldPc.stop();
          dir.deleteSync(recursive: true);
        }

        // Same version 198 with a different hash: refused.
        final _SignedPc samePc = _SignedPc(versionCode: 198, apkBytes: other);
        await samePc.start();
        final Directory dir2 = Directory.systemTemp.createTempSync(
          'nexus_r7_upd2_',
        );
        try {
          expect(await PcUpdate.fetchManifest(samePc.device()), isNull);
          final PcUpdateInfo sameInfo = PcUpdateInfo(
            versionCode: 198,
            versionName: '1.3.0',
            size: other.length,
            sha256: await _sha256(other),
            signature: 'x',
          );
          final PcDownloadResult r = await PcUpdate.download(
            samePc.device(),
            sameInfo,
            folder: dir2,
          );
          expect(r.ok, isFalse);
          expect(dir2.listSync(), isEmpty);
        } finally {
          await samePc.stop();
          dir2.deleteSync(recursive: true);
        }

        // Strictly newer 199: offered, downloaded and hash-verified.
        final _SignedPc newPc = _SignedPc(versionCode: 199, apkBytes: apk);
        await newPc.start();
        final Directory dir3 = Directory.systemTemp.createTempSync(
          'nexus_r7_upd3_',
        );
        try {
          final PcUpdateInfo? info = await PcUpdate.fetchManifest(
            newPc.device(),
          );
          expect(info, isNotNull);
          expect(info!.versionCode, 199);
          final PcDownloadResult r = await PcUpdate.download(
            newPc.device(),
            info,
            folder: dir3,
          );
          expect(r.ok, isTrue, reason: r.message);
          expect(File(r.path!).readAsBytesSync(), apk);
          expect(
            dir3.listSync().where(
              (FileSystemEntity e) => e.path.endsWith('.part'),
            ),
            isEmpty,
          );
        } finally {
          await newPc.stop();
          dir3.deleteSync(recursive: true);
        }
      },
    );

    test('newer manifest with a mismatched served APK is deleted', () async {
      final List<int> apk = List<int>.generate(1024, (int i) => i % 251);
      final List<int> served = List<int>.generate(1024, (int i) => 9);
      PcUpdate.debugInstalledBuild = 198;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      // The manifest is correctly signed for `apk` (so signature verification
      // passes), but the server serves `served` bytes of the same length.
      final _SignedPc pc = _SignedPc(
        versionCode: 200,
        apkBytes: served,
        declaredSha: await _sha256(apk),
      );
      await pc.start();
      final Directory dir = Directory.systemTemp.createTempSync(
        'nexus_r7_badapk_',
      );
      try {
        final PcUpdateInfo? real = await PcUpdate.fetchManifest(pc.device());
        expect(real, isNotNull);
        final PcDownloadResult r = await PcUpdate.download(
          pc.device(),
          real!,
          folder: dir,
        );
        expect(r.ok, isFalse);
        expect(r.badDownload, isTrue);
        expect(dir.listSync(), isEmpty);
      } finally {
        await pc.stop();
        dir.deleteSync(recursive: true);
      }
    });

    test(
      'a half-written update part is cleaned and no .part is left',
      () async {
        final Directory dir = Directory.systemTemp.createTempSync(
          'nexus_r7_part_',
        );
        try {
          File('${dir.path}/nexus-update.apk.part').writeAsStringSync('half');
          File('${dir.path}/keep.txt').writeAsStringSync('keep');
          await PcUpdate.cleanupPartialDownloads(folder: dir);
          expect(
            File('${dir.path}/nexus-update.apk.part').existsSync(),
            isFalse,
          );
          expect(File('${dir.path}/keep.txt').existsSync(), isTrue);
        } finally {
          dir.deleteSync(recursive: true);
        }
      },
    );
  });

  group('file link resource abuse', () {
    late Directory rx;
    late FileTransferService receiver;

    PairedDevice receiverDevice() => PairedDevice(
      id: 'phone-rx',
      name: 'Receiver',
      publicKey: 'key',
      addresses: const <String>['127.0.0.1'],
      port: receiver.boundPort,
      code: 'receiver-token',
      linkCertFingerprint: receiver.certFingerprint,
    );

    setUp(() async {
      rx = Directory.systemTemp.createTempSync('nexus_r7_rx_');
      receiver = FileTransferService(
        port: 0,
        directory: () async => rx,
        token: 'receiver-token',
      );
      receiver.peerNameLookup = (String id) => id == _phoneId ? 'Phone' : null;
      await receiver.start();
      expect(receiver.running, isTrue, reason: receiver.problem ?? '');
    });

    tearDown(() async {
      await receiver.stop();
      if (rx.existsSync()) rx.deleteSync(recursive: true);
    });

    Future<(int, String)> rawPost(
      String path, {
      Map<String, String> headers = const <String, String>{},
      List<int>? body,
      int? contentLength,
    }) async {
      final HttpClient client = LinkTls.pinnedClient(receiver.certFingerprint);
      try {
        final HttpClientRequest req = await client.postUrl(
          Uri(
            scheme: LinkTls.scheme,
            host: '127.0.0.1',
            port: receiver.boundPort,
            path: path,
          ),
        );
        headers.forEach(req.headers.set);
        if (contentLength != null) req.contentLength = contentLength;
        if (body != null) req.add(body);
        final HttpClientResponse res = await req.close();
        final String text = await utf8.decodeStream(res);
        return (res.statusCode, text);
      } finally {
        client.close(force: true);
      }
    }

    test(
      'huge claimed upload is refused 413 and the listener still answers',
      () async {
        final FileTransferHello hello = (await receiver.hello(
          receiverDevice(),
        ))!;
        const int huge = kMaxUploadBytes + 1;
        final String sig = await _hmac(
          'receiver-token',
          transferSignaturePayload(
            senderId: _phoneId,
            nonce: hello.nonce,
            filename: 'huge.bin',
            size: huge,
          ),
        );
        final (int status, _) = await rawPost(
          kNexusFilePath,
          headers: <String, String>{
            kHeaderDevice: _phoneId,
            kHeaderName: 'Phone',
            kHeaderNonce: hello.nonce,
            kHeaderSignature: sig,
            kHeaderFilename: 'huge.bin',
            kHeaderSize: '$huge',
          },
          contentLength: 0,
        );
        expect(status, HttpStatus.requestEntityTooLarge);
        expect(rx.listSync(), isEmpty);
        expect(await receiver.hello(receiverDevice()), isNotNull);
      },
    );

    test(
      'a lied file size is refused and leaves no half-written file',
      () async {
        final FileTransferHello hello = (await receiver.hello(
          receiverDevice(),
        ))!;
        final String sig = await _hmac(
          'receiver-token',
          transferSignaturePayload(
            senderId: _phoneId,
            nonce: hello.nonce,
            filename: 'lie.bin',
            size: 10,
          ),
        );
        final Map<String, String> headers = <String, String>{
          kHeaderDevice: _phoneId,
          kHeaderName: 'Phone',
          kHeaderNonce: hello.nonce,
          kHeaderSignature: sig,
          kHeaderFilename: 'lie.bin',
          kHeaderSize: '10',
        };
        // Content-Length disagrees with the signed size.
        final (int bad, _) = await rawPost(
          kNexusFilePath,
          headers: headers,
          body: List<int>.filled(20, 1),
          contentLength: 20,
        );
        expect(bad, HttpStatus.badRequest);

        // Chunked body longer than the signed size.
        final FileTransferHello hello2 = (await receiver.hello(
          receiverDevice(),
        ))!;
        final String sig2 = await _hmac(
          'receiver-token',
          transferSignaturePayload(
            senderId: _phoneId,
            nonce: hello2.nonce,
            filename: 'lie2.bin',
            size: 10,
          ),
        );
        final (int chunked, _) = await rawPost(
          kNexusFilePath,
          headers: <String, String>{
            kHeaderDevice: _phoneId,
            kHeaderName: 'Phone',
            kHeaderNonce: hello2.nonce,
            kHeaderSignature: sig2,
            kHeaderFilename: 'lie2.bin',
            kHeaderSize: '10',
          },
          body: List<int>.filled(20, 1),
        );
        expect(chunked, isNot(HttpStatus.ok));
        expect(
          rx.listSync().where((FileSystemEntity e) => e.path.endsWith('.part')),
          isEmpty,
        );
        expect(receiver.received, isEmpty);
        expect(await receiver.hello(receiverDevice()), isNotNull);
      },
    );

    test('very long sender ids are refused and names are bounded', () async {
      final String longId = 'p' * 500;
      final FileTransferHello hello = (await receiver.hello(receiverDevice()))!;
      final String sig = await _hmac(
        'receiver-token',
        transferSignaturePayload(
          senderId: longId,
          nonce: hello.nonce,
          filename: 'a.bin',
          size: 0,
        ),
      );
      final (int status, _) = await rawPost(
        kNexusFilePath,
        headers: <String, String>{
          kHeaderDevice: longId,
          kHeaderName: 'n' * 5000,
          kHeaderNonce: hello.nonce,
          kHeaderSignature: sig,
          kHeaderFilename: 'a.bin',
          kHeaderSize: '0',
        },
        contentLength: 0,
      );
      expect(status, HttpStatus.badRequest);
      expect(await receiver.hello(receiverDevice()), isNotNull);
    });

    test(
      'stale .part from a crash is removed on restart, good files stay',
      () async {
        await receiver.stop();
        File('${rx.path}/leftover.abc.part').writeAsStringSync('half');
        File('${rx.path}/keep.txt').writeAsStringSync('keep');
        receiver = FileTransferService(
          port: 0,
          directory: () async => rx,
          token: 'receiver-token',
        );
        await receiver.start();
        expect(File('${rx.path}/leftover.abc.part').existsSync(), isFalse);
        expect(File('${rx.path}/keep.txt').existsSync(), isTrue);
        expect(await receiver.hello(receiverDevice()), isNotNull);
      },
    );
  });

  group('hostile model and memory payloads', () {
    for (final String mode in <String>['junk', 'huge', 'recursive']) {
      test('$mode model reply is refused without a crash', () async {
        final HttpServer server = await _hostileModelServer(mode);
        final String base = 'http://127.0.0.1:${server.port}';
        try {
          final OllamaService phone = OllamaService(
            baseUrl: base,
            timeout: const Duration(seconds: 2),
            model: 'hostile',
          );
          await expectLater(
            phone.generateResponse('hello'),
            throwsA(isA<OllamaException>()),
          );

          final LocalBrain brain = LocalBrain(
            baseUrl: base,
            tagsTimeout: const Duration(seconds: 2),
            chatTimeout: const Duration(seconds: 2),
          );
          final BrainReply reply = await brain.reply(
            system: 's',
            history: const <ChatTurn>[(role: 'user', content: 'hi')],
          );
          expect(reply.text, isNull);

          final OllamaBackend backend = OllamaBackend(
            baseUrl: base,
            model: 'hostile',
            timeout: const Duration(seconds: 2),
          );
          await expectLater(
            backend.generateStream('hello').toList(),
            throwsA(isA<OllamaUnavailable>()),
          );
        } finally {
          await server.close(force: true);
        }
      });
    }

    test(
      'deeply nested JSON is rejected before jsonDecode and by readProposal',
      () {
        final String deep = '${'[' * 300}${']' * 300}';
        expect(() => decodeLimitedJson(deep), throwsA(isA<FormatException>()));
        expect(jsonTooDeep(deep), isTrue);
        final ProposedPlan plan = readProposal(deep, goal: 'x');
        expect(plan.readable, isFalse);
        final String huge = '{"response":"${'a' * (2 * 1024 * 1024)}"}';
        expect(() => decodeLimitedJson(huge), throwsA(isA<FormatException>()));
      },
    );

    test('memory file junk, huge and recursive payloads are ignored safely', () async {
      final Directory docs = Directory.systemTemp.createTempSync(
        'nexus_r7_mem_',
      );
      try {
        final File file = File('${docs.path}/$kMemoryFileName');
        Future<MemoryService> loadWith(String raw) async {
          await file.writeAsString(raw);
          final MemoryService m = MemoryService(
            store: FileMemoryStore(directory: () async => docs),
          );
          await m.attach();
          return m;
        }

        expect((await loadWith('not json at all')).notes, isEmpty);
        expect(
          (await loadWith('${'{"facts":[' * 200}${']}' * 200}')).notes,
          isEmpty,
        );
        expect(
          (await loadWith(
            '{"facts":[{"topic":"name","fact":"${'x' * (2 * 1024 * 1024)}"}]}',
          )).notes,
          isEmpty,
        );
        // A normal save still works after the bad files.
        final MemoryService good = MemoryService(
          store: FileMemoryStore(directory: () async => docs),
        );
        await good.attach();
        expect(await good.remember('My name is Round7'), isTrue);
        final MemoryService reloaded = MemoryService(
          store: FileMemoryStore(directory: () async => docs),
        );
        await reloaded.attach();
        expect(reloaded.notes.single.fact, 'Round7');
      } finally {
        docs.deleteSync(recursive: true);
      }
    });
  });

  group('agent tool boundary', () {
    test('model cannot ask get_file for a path or hidden file', () async {
      for (final String bad in <String>[
        '../../.ssh/id_rsa',
        '~/.ssh/id_rsa',
        '/etc/passwd',
        r'..\secret.txt',
        '.bashrc',
      ]) {
        final ToolCall call = ToolCall(NexusTool.getFile, <String, dynamic>{
          'name': bad,
        });
        expect(
          toolRefusal(call, 'get my file'),
          isNotNull,
          reason: '$bad must be refused',
        );
      }
      final ToolCall plain = ToolCall(NexusTool.getFile, <String, dynamic>{
        'name': 'report.pdf',
      });
      expect(toolRefusal(plain, 'get my file'), isNull);

      final List<String> fetched = <String>[];
      final LocalToolRunner runner = LocalToolRunner(
        fetch: (String name, String? from) async {
          fetched.add(name);
          return 'ok';
        },
      );
      final String answer = await runner.run(
        ToolCall(NexusTool.getFile, <String, dynamic>{
          'name': '../../.ssh/id_rsa',
        }),
      );
      expect(answer, contains('plain file name'));
      expect(fetched, isEmpty);
      await runner.run(plain);
      expect(fetched, <String>['report.pdf']);
    });

    test('stale state tmp is cleaned on load and state survives', () async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'nexus_r7_store_',
      );
      try {
        final File state = File('${tmp.path}/state.json')
          ..writeAsStringSync('{"identity":{"id":"device-1","name":"Phone"}}');
        File('${state.path}.tmp').writeAsStringSync('{"half":');
        final NexusStore store = NexusStore(explicitPath: state.path);
        await store.load();
        expect(File('${state.path}.tmp').existsSync(), isFalse);
        expect(store.identity.id, 'device-1');
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
