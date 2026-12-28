// Round-thirty-four attacks on the PC update path, model downloads, and who
// may run actions or leave traces in logs, state, and receipts.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/conversation.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/llm.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart' hide PairedDevice;
import 'package:nexus/core/pair_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _pcToken = 'pc-token-for-round34';
const String _phoneId = 'r34-phone-0001';

Future<String> _hmacBase64(String key, String message) async {
  final Mac mac = await Hmac.sha256().calculateMac(
    utf8.encode(message),
    secretKey: SecretKey(utf8.encode(key)),
  );
  return base64Encode(mac.bytes);
}

Future<String> _sha256Bytes(List<int> bytes) async {
  final Hash hash = await Sha256().hash(bytes);
  return hash.bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// A small valid GGUF-shaped payload for download/verify tests: 24-byte header
/// (GGUF magic, version 3, one tensor, one metadata entry) plus filler.
List<int> _ggufPayload(int length, {int seed = 0}) {
  final List<int> out = List<int>.generate(
    length,
    (int i) => (i + seed) % 251,
  );
  if (length < 24) throw ArgumentError('GGUF header needs 24 bytes');
  out[0] = 0x47;
  out[1] = 0x47;
  out[2] = 0x55;
  out[3] = 0x46;
  out[4] = 3;
  out[5] = 0;
  out[6] = 0;
  out[7] = 0;
  out[8] = 1;
  for (int i = 9; i < 24; i++) {
    out[i] = i == 16 ? 1 : 0;
  }
  return out;
}

String _sha256Sync(List<int> bytes) => Sha256()
    .toSync()
    .hashSync(bytes)
    .bytes
    .map((int b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

Future<int> _freePort() async {
  final ServerSocket probe =
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<bool> _waitFor(bool Function() test, Duration timeout) async {
  final DateTime end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (test()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return test();
}

// ---------------------------------------------------------------------------
// Update path

class _MockPc {
  _MockPc({
    required this.versionCode,
    required this.versionName,
    this.apkBytes,
    this.declaredSize,
    this.declaredSha,
    this.servedBytes,
    this.badManifestSignature = false,
    this.allowedSender = _phoneId,
    this.extraManifestFields = const <String, Object?>{},
  });

  final int versionCode;
  final String versionName;
  final List<int>? apkBytes;
  final int? declaredSize;
  final String? declaredSha;
  final List<int>? servedBytes;
  final bool badManifestSignature;
  final String allowedSender;
  final Map<String, Object?> extraManifestFields;

  HttpServer? _server;
  int manifestRequests = 0;
  int apkRequests = 0;
  final Set<String> _nonces = <String>{};
  String fingerprint = '';
  String updatePublicKey = '';
  Directory? tlsDir;
  late Ed25519 _signer;
  late SimpleKeyPair _signingPair;

  int get port => _server!.port;

  Future<void> start() async {
    tlsDir = Directory.systemTemp.createTempSync('nexus_r34_update_tls_');
    final LinkIdentity identity = await LinkIdentity.loadOrCreate(tlsDir!);
    fingerprint = identity.fingerprint;
    _activePin = fingerprint;
    _signer = Ed25519();
    _signingPair = await _signer.newKeyPair();
    final SimplePublicKey pub = await _signingPair.extractPublicKey();
    updatePublicKey = base64Encode(pub.bytes);
    _activeUpdateKey = updatePublicKey;
    _server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      LinkTls.serverContext(identity),
    );
    unawaited(_listen());
  }

  Future<void> _listen() async {
    await for (final HttpRequest request in _server!) {
      unawaited(_handle(request));
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final String path = request.uri.path;
    final String device = request.headers.value('x-nexus-device') ?? '';
    final String nonce = request.headers.value('x-nexus-nonce') ?? '';
    final String ts = request.headers.value('x-nexus-ts') ?? '';
    final String sig = request.headers.value('x-nexus-signature') ?? '';
    Future<void> refuse(int status, String error) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write('{"ok":false,"error":"$error"}');
      await request.response.close();
    }

    if (device != allowedSender) {
      await refuse(403, 'update is only for a paired device');
      return;
    }
    final String action =
        path == kPcUpdateApkPath ? 'update_apk' : 'update_manifest';
    if (path == kPcUpdateManifestPath) manifestRequests++;
    if (path == kPcUpdateApkPath) apkRequests++;
    final String canonical =
        'nexus/control/v1|$device|$nonce|$ts|$action';
    final String expected = await _hmacBase64(_pcToken, canonical);
    if (nonce.isEmpty ||
        ts.isEmpty ||
        !constantTimeEquals(expected, sig) ||
        !_nonces.add(nonce)) {
      await refuse(401, 'update needs a verified device');
      return;
    }
    if (path == kPcUpdateManifestPath) {
      final List<int> bytes = servedBytes ?? apkBytes ?? const <int>[];
      final int size = declaredSize ?? bytes.length;
      final String sha = declaredSha ?? await _sha256Bytes(apkBytes ?? bytes);
      final String payload =
          'nexus/update/v1|$versionCode|$versionName|$size|$sha';
      String sigOut;
      if (badManifestSignature) {
        final SimpleKeyPair wrong = await Ed25519().newKeyPair();
        final Signature wrongSig = await Ed25519().sign(
          utf8.encode(payload),
          keyPair: wrong,
        );
        sigOut = base64Encode(wrongSig.bytes);
      } else {
        final Signature signature = await _signer.sign(
          utf8.encode(payload),
          keyPair: _signingPair,
        );
        sigOut = base64Encode(signature.bytes);
      }
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(<String, Object?>{
          'ok': true,
          'versionCode': versionCode,
          'versionName': versionName,
          'size': size,
          'sha256': sha,
          'signature': sigOut,
          ...extraManifestFields,
        }));
      await request.response.close();
      return;
    }
    if (path == kPcUpdateApkPath) {
      final List<int> bytes = servedBytes ?? apkBytes ?? const <int>[];
      final int size = declaredSize ?? bytes.length;
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.binary
        ..contentLength = size
        ..add(bytes);
      await request.response.close();
      return;
    }
    await refuse(404, 'not found');
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }
}

String _activePin = '';
String _activeUpdateKey = '';

PairedDevice _pcDevice(
  int port, {
  String token = _pcToken,
  String? pin,
  String? updateKey,
}) =>
    PairedDevice(
      id: 'r34-pc-0001',
      name: 'TV PC',
      publicKey: 'pc-key',
      addresses: const <String>['127.0.0.1'],
      port: port,
      code: token,
      platform: 'linux',
      linkCertFingerprint: pin ?? _activePin,
      updatePublicKey: updateKey ?? _activeUpdateKey,
    );

// ---------------------------------------------------------------------------
// Model servers

class _ModelServer {
  _ModelServer(
    this.http, {
    this.status = 200,
    this.omitLength = false,
    this.cutHalf = false,
    this.chunkDelay = Duration.zero,
    this.declaredLength,
  });

  final HttpServer http;
  final int status;
  final bool omitLength;
  final bool cutHalf;
  final Duration chunkDelay;
  final int? declaredLength;
  int hits = 0;

  int get port => http.port;

  static Future<_ModelServer> start(
    List<int> payload, {
    int status = 200,
    bool omitLength = false,
    bool cutHalf = false,
    Duration chunkDelay = Duration.zero,
    int? declaredLength,
  }) async {
    final HttpServer http =
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final _ModelServer server = _ModelServer(
      http,
      status: status,
      omitLength: omitLength,
      cutHalf: cutHalf,
      chunkDelay: chunkDelay,
      declaredLength: declaredLength,
    );
    http.listen((HttpRequest request) async {
      server.hits++;
      request.response.statusCode = server.status;
      if (server.status != 200) {
        await request.response.close();
        return;
      }
      List<int> body = payload;
      if (server.cutHalf) body = payload.sublist(0, payload.length ~/ 2);
      if (server.omitLength) {
        request.response.contentLength = -1;
      } else {
        request.response.contentLength = server.declaredLength ?? body.length;
      }
      if (server.chunkDelay == Duration.zero) {
        request.response.add(body);
      } else {
        const int piece = 1024;
        for (int i = 0; i < body.length; i += piece) {
          if (i > 0) await Future<void>.delayed(server.chunkDelay);
          request.response.add(
            body.sublist(i, i + piece > body.length ? body.length : i + piece),
          );
          await request.response.flush();
        }
      }
      try {
        await request.response.close();
      } catch (_) {}
    });
    return server;
  }

  Future<void> stop() => http.close(force: true);
}

class _FakeRuntime implements LlmRuntime {
  int loads = 0;

  @override
  Future<void> load(String modelPath,
      {required int contextSize, required int threads}) async {
    loads++;
  }

  @override
  Future<String> generate(List<ChatTurn> messages,
          {required int maxTokens, required double temperature}) async =>
      'answer';

  @override
  Stream<String> generateStream(List<ChatTurn> messages,
      {required int maxTokens, required double temperature}) async* {
    yield 'answer';
  }

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {}
}

// ---------------------------------------------------------------------------
// Mesh helpers

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

MeshService _mesh(NexusStore store, String id, {String? fileRoot}) =>
    MeshService(
      identity: DeviceInfo(id: id, name: 'R34', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      fileRoot: fileRoot,
      onlineWindow: const Duration(seconds: 3),
      visibleWindow: const Duration(seconds: 3),
      heartbeatInterval: const Duration(seconds: 1),
      connectTimeout: const Duration(milliseconds: 300),
    );

Future<MeshService> _newMesh(Directory tmp, String name, {String? fileRoot}) async {
  final NexusStore store = NexusStore(explicitPath: '${tmp.path}/$name.json');
  await store.load();
  store.port = await _freePort();
  store.pairingEnabled = true;
  store.fileShare = true;
  await store.save();
  final MeshService mesh = _mesh(store, name, fileRoot: fileRoot);
  await mesh.start();
  return mesh;
}

Future<void> _pairOne(MeshService host, MeshService guest) async {
  final PairingSession session = host.beginPairing();
  final PairResult result = await guest.pairWith(
    address: '127.0.0.1',
    port: host.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
}

class _Wire {
  _Wire(this.socket, this.key, this.from, this.to) {
    socket.listen(
      (chunk) {
        _decoder.add(chunk);
        final frames = _decoder.takeFrames();
        if (frames == null) return;
        for (final raw in frames) {
          unawaited(_onFrame(raw));
        }
      },
      onError: (_) {},
      onDone: () {},
    );
  }

  final Socket socket;
  final Uint8List key;
  final String from;
  final String to;
  final FrameDecoder _decoder = FrameDecoder();
  final Queue<Map<String, dynamic>> _queue = Queue<Map<String, dynamic>>();
  Completer<Map<String, dynamic>?>? _waiter;

  Future<void> _onFrame(List<int> raw) async {
    try {
      final outer = jsonDecode(utf8.decode(raw));
      if (outer is! Map<String, dynamic>) return;
      final enc = outer['enc'];
      if (enc is! String) return;
      final clear = await decryptFromB64(enc, key);
      final msg = jsonDecode(utf8.decode(clear));
      if (msg is! Map<String, dynamic>) return;
      final waiter = _waiter;
      if (waiter != null && !waiter.isCompleted) {
        _waiter = null;
        waiter.complete(msg);
      } else {
        _queue.add(msg);
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> next(
      {Duration timeout = const Duration(seconds: 3)}) async {
    if (_queue.isNotEmpty) return _queue.removeFirst();
    final completer = Completer<Map<String, dynamic>?>();
    _waiter = completer;
    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      if (identical(_waiter, completer)) _waiter = null;
      return null;
    }
  }

  Future<void> send(String type, Map<String, dynamic> payload) async {
    final msg = NexusMessage(
      type: type,
      from: from,
      to: to,
      payload: payload,
      id: 'r34-${DateTime.now().microsecondsSinceEpoch}-${payload.hashCode}',
      ts: DateTime.now().millisecondsSinceEpoch,
    );
    final enc = await encryptToB64(utf8.encode(jsonEncode(msg.toJson())), key);
    socket.add(FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc}))));
    await socket.flush();
  }

  void destroy() => socket.destroy();
}

Future<_Wire> _wire(int port, String secret, String from, String to) async {
  final key = await deriveSessionKey(
    pairingSecret: secret,
    myId: from,
    peerId: to,
  );
  final socket = await Socket.connect('127.0.0.1', port,
      timeout: const Duration(seconds: 2));
  return _Wire(socket, key, from, to);
}

Future<Map<String, dynamic>?> _nextWithReq(
  _Wire wire,
  String req, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final DateTime end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    final Map<String, dynamic>? msg =
        await wire.next(timeout: end.difference(DateTime.now()));
    if (msg == null) return null;
    if (msg['payload']?['req'] == req) return msg;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PairIdentity.override = () => const PairIdentity(
          name: 'TV phone',
          id: _phoneId,
          publicKey: 'phone-key',
        );
    PcUpdate.debugNow = null;
    PcUpdate.debugWifiOverride = null;
    PcUpdate.debugFreeBytesOverride = null;
    PcUpdate.debugInstalledBuild = 202;
  });

  tearDown(() {
    PairIdentity.override = null;
    PcUpdate.debugNow = null;
    PcUpdate.debugWifiOverride = null;
    PcUpdate.debugFreeBytesOverride = null;
    PcUpdate.debugInstalledBuild = null;
  });

  group('update path attacks', () {
    test('wrong token and replayed update request are refused', () async {
      final List<int> bytes = List<int>.generate(2048, (int i) => i % 199);
      final _MockPc pc = _MockPc(
        versionCode: 203,
        versionName: '1.4.0',
        apkBytes: bytes,
      );
      await pc.start();
      try {
        // Guessed token: the PC refuses before a manifest is signed or sent.
        expect(
          await PcUpdate.fetchManifest(
            _pcDevice(pc.port, token: 'guess-the-update-token'),
          ),
          isNull,
        );
        // Valid token but a captured nonce replayed: refused.
        final int now = DateTime.now().millisecondsSinceEpoch;
        final String canonical =
            'nexus/control/v1|$_phoneId|r34-replay|$now|update_manifest';
        final String sig = await _hmacBase64(_pcToken, canonical);
        Future<int> ask() async {
          final HttpClient client =
              LinkTls.pinnedClient(_pcDevice(pc.port).linkCertFingerprint);
          try {
            final HttpClientRequest request = await client.getUrl(Uri(
              scheme: LinkTls.scheme,
              host: '127.0.0.1',
              port: pc.port,
              path: kPcUpdateManifestPath,
            ));
            request.headers
              ..set('x-nexus-device', _phoneId)
              ..set('x-nexus-name', 'TV phone')
              ..set('x-nexus-nonce', 'r34-replay')
              ..set('x-nexus-ts', '$now')
              ..set('x-nexus-signature', sig);
            final HttpClientResponse response = await request.close();
            await response.drain<void>();
            return response.statusCode;
          } finally {
            client.close(force: true);
          }
        }

        expect(await ask(), HttpStatus.ok);
        expect(await ask(), HttpStatus.unauthorized);
        // A valid fresh request still works after the replay was refused.
        expect(await PcUpdate.fetchManifest(_pcDevice(pc.port)), isNotNull);
      } finally {
        await pc.stop();
        try {
          pc.tlsDir?.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('older or same-version manifest is refused and cannot download',
        () async {
      final List<int> bytes = List<int>.generate(1024, (int i) => i % 97);
      for (final int older in <int>[201, 202]) {
        final _MockPc pc = _MockPc(
          versionCode: older,
          versionName: '1.3.0',
          apkBytes: bytes,
        );
        await pc.start();
        try {
          expect(await PcUpdate.fetchManifest(_pcDevice(pc.port)), isNull,
              reason: 'build $older is not newer than 202');
          final PairedDevice device = _pcDevice(pc.port);
          final PcUpdateInfo forged = PcUpdateInfo(
            versionCode: older,
            versionName: '1.3.0',
            size: bytes.length,
            sha256: _sha256Sync(bytes),
            signature: 'AAAA',
          );
          final Directory folder =
              Directory.systemTemp.createTempSync('nexus_r34_downgrade_');
          try {
            final PcDownloadResult result =
                await PcUpdate.download(device, forged, folder: folder);
            expect(result.ok, isFalse);
            expect(result.path, isNull);
            expect(result.message, contains('already up to date'));
            expect(pc.apkRequests, 0);
            expect(folder.listSync(), isEmpty);
          } finally {
            if (folder.existsSync()) folder.deleteSync(recursive: true);
          }
        } finally {
          await pc.stop();
          try {
            pc.tlsDir?.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    });

    test('tampered APK with wrong hash is refused and deleted', () async {
      final List<int> bytes = List<int>.generate(4096, (int i) => i % 241);
      final List<int> tampered = List<int>.of(bytes);
      tampered[2000] ^= 0xff;
      final _MockPc pc = _MockPc(
        versionCode: 203,
        versionName: '1.4.0',
        apkBytes: bytes,
        servedBytes: tampered,
      );
      await pc.start();
      final Directory folder =
          Directory.systemTemp.createTempSync('nexus_r34_bad_hash_');
      try {
        final PairedDevice device = _pcDevice(pc.port);
        final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
        expect(info, isNotNull);
        final PcDownloadResult result =
            await PcUpdate.download(device, info!, folder: folder);
        expect(result.ok, isFalse);
        expect(result.path, isNull);
        expect(result.badDownload, isTrue);
        expect(result.message, kBadDownloadMessage);
        expect(folder.listSync(), isEmpty, reason: 'no APK or .part remains');
      } finally {
        await pc.stop();
        try {
          pc.tlsDir?.deleteSync(recursive: true);
        } catch (_) {}
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      }
    });

    test('update offer to an unpaired device is refused', () async {
      final List<int> bytes = List<int>.generate(512, (int i) => i % 41);
      final _MockPc pc = _MockPc(
        versionCode: 203,
        versionName: '1.4.0',
        apkBytes: bytes,
        allowedSender: 'some-other-phone',
      );
      await pc.start();
      try {
        expect(await PcUpdate.fetchManifest(_pcDevice(pc.port)), isNull);
        expect(pc.manifestRequests, 0);
      } finally {
        await pc.stop();
        try {
          pc.tlsDir?.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('manifest URL outside the LAN is ignored; bytes come only from PC',
        () async {
      final List<int> bytes = List<int>.generate(3000, (int i) => i % 131);
      final _MockPc pc = _MockPc(
        versionCode: 203,
        versionName: '1.4.0',
        apkBytes: bytes,
        extraManifestFields: <String, Object?>{
          'url': 'http://203.0.113.9/evil.apk',
          'apkUrl': 'http://203.0.113.9/evil.apk',
          'address': '203.0.113.9',
          'host': 'evil.example',
        },
      );
      await pc.start();
      final Directory folder =
          Directory.systemTemp.createTempSync('nexus_r34_lan_');
      try {
        final PairedDevice device = _pcDevice(pc.port);
        final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
        expect(info, isNotNull);
        expect(info!.toJson().values.join(' '), isNot(contains('203.0.113.9')));
        final PcDownloadResult result =
            await PcUpdate.download(device, info, folder: folder);
        expect(result.ok, isTrue, reason: result.message);
        expect(await File(result.path!).readAsBytes(), bytes);
        expect(pc.apkRequests, 1);
        expect(pc.manifestRequests, 1);
        expect(folder.listSync().any((e) => e.path.endsWith('.part')), isFalse);
      } finally {
        await pc.stop();
        try {
          pc.tlsDir?.deleteSync(recursive: true);
        } catch (_) {}
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      }
    });

    test('another app install intent cannot reach the install path', () {
      final String manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      final String activity =
          File('android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt')
              .readAsStringSync();
      expect(manifest, contains('android:authorities="\${applicationId}.updater"'));
      final RegExp provider = RegExp(
        r'<provider[^>]*FileProvider[^>]*>',
        dotAll: true,
      );
      final String providerBlock = provider.firstMatch(manifest)!.group(0)!;
      expect(providerBlock, contains('android:exported="false"'));
      expect(providerBlock, contains('android:grantUriPermissions="true"'));
      // No manifest data rule accepts an APK from outside, and the activity
      // does not read a path from its launching Intent.
      expect(manifest, isNot(contains('application/vnd.android.package-archive')));
      expect(manifest, isNot(contains('android.intent.action.INSTALL_PACKAGE')));
      expect(activity, isNot(contains('getIntent()')));
      expect(activity, isNot(contains('intent.data')));
      expect(activity, isNot(contains('intent?.data')));
      // The APK path is only a copy of the checked app file, never a URI from
      // another app; Android still shows its own Install confirmation.
      final int installAt = activity.indexOf('private fun launchInstaller');
      expect(installAt, greaterThan(0));
      final String launch = activity.substring(installAt, installAt + 2200);
      expect(launch, contains('File(cacheDir, "nexus-update.apk")'));
      expect(launch, contains('Intent.ACTION_VIEW'));
      expect(launch, contains('FLAG_GRANT_READ_URI_PERMISSION'));
      expect(launch, isNot(contains('getIntent')));
      // PcUpdate.download itself never invokes the installer channel.
      final String pcUpdate =
          File('lib/core/pc_update.dart').readAsStringSync();
      expect(pcUpdate, isNot(contains("'installApk'")));
      expect(pcUpdate, isNot(contains('installApk')));
    });
  });

  group('model file attacks', () {
    test('model names with traversal, slash or bad characters are refused',
        () async {
      final Directory parent =
          Directory.systemTemp.createTempSync('nexus_r34_model_parent_');
      final Directory models = Directory('${parent.path}/models');
      models.createSync();
      addTearDown(() {
        try {
          parent.deleteSync(recursive: true);
        } catch (_) {}
      });
      final List<String> badNames = <String>[
        '../escape',
        '..',
        '.',
        '.hidden',
        'a/b',
        'a\\b',
        'sub/../escape',
        '..middle..',
        'name with space',
        'name\u0000x',
        'a' * 129,
        '',
      ];
      for (final String name in badNames) {
        expect(isSafeModelFileName(name), isFalse, reason: name);
        final LlmModel model = LlmModel(
          name: name,
          url: 'http://127.0.0.1:1/model.gguf',
          sha256: '00' * 32,
          bytes: 10,
        );
        final _FakeRuntime runtime = _FakeRuntime();
        final Llm llm = Llm(
          model: model,
          runtime: runtime,
          modelsDir: () async => models,
        );
        expect(await llm.download(), isFalse, reason: 'download $name');
        expect(await llm.complete('hello'), '', reason: 'complete $name');
        expect(llm.status, LlmStatus.unavailable);
        expect(runtime.loads, 0);
      }
      expect(File('${parent.path}/escape.gguf').existsSync(), isFalse);
      expect(models.listSync(), isEmpty);
      expect(parent.listSync().map((e) => e.path.split('/').last).toList(),
          <String>['models']);
    });

    test('wrong size, truncated body and wrong hash leave no file and never load',
        () async {
      final List<int> payload = _ggufPayload(4096, seed: 113);
      // Declared connection size does not match the model's promised size.
      final _ModelServer wrongLength = await _ModelServer.start(payload);
      final Directory dirLength =
          Directory.systemTemp.createTempSync('nexus_r34_bad_len_');
      addTearDown(() async {
        await wrongLength.stop();
        if (dirLength.existsSync()) dirLength.deleteSync(recursive: true);
      });
      final LlmModel lengthModel = LlmModel(
        name: 'r34-length',
        url: 'http://127.0.0.1:${wrongLength.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: payload.length + 10,
      );
      final _FakeRuntime lengthRuntime = _FakeRuntime();
      final Llm lengthLlm = Llm(
        model: lengthModel,
        runtime: lengthRuntime,
        modelsDir: () async => dirLength,
      );
      expect(await lengthLlm.download(), isFalse);
      expect(lengthRuntime.loads, 0);
      expect(dirLength.listSync(), isEmpty);
      expect(await lengthLlm.complete('hello'), '');
      expect(lengthRuntime.loads, 0);

      // Truncated body with no declared length (connection closes early).
      final _ModelServer cut = await _ModelServer.start(
        payload,
        omitLength: true,
        cutHalf: true,
      );
      final Directory dirCut =
          Directory.systemTemp.createTempSync('nexus_r34_cut_');
      addTearDown(() async {
        await cut.stop();
        if (dirCut.existsSync()) dirCut.deleteSync(recursive: true);
      });
      final LlmModel cutModel = LlmModel(
        name: 'r34-cut',
        url: 'http://127.0.0.1:${cut.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: payload.length,
      );
      final _FakeRuntime cutRuntime = _FakeRuntime();
      final Llm cutLlm = Llm(
        model: cutModel,
        runtime: cutRuntime,
        modelsDir: () async => dirCut,
      );
      expect(await cutLlm.download(), isFalse);
      expect(cutRuntime.loads, 0);
      expect(dirCut.listSync(), isEmpty);
      expect(cutLlm.status, LlmStatus.unavailable);

      // Full length, wrong hash.
      final List<int> swapped = _ggufPayload(4096, seed: 101);
      final _ModelServer hashServer = await _ModelServer.start(swapped);
      final Directory dirHash =
          Directory.systemTemp.createTempSync('nexus_r34_hash_');
      addTearDown(() async {
        await hashServer.stop();
        if (dirHash.existsSync()) dirHash.deleteSync(recursive: true);
      });
      final LlmModel hashModel = LlmModel(
        name: 'r34-hash',
        url: 'http://127.0.0.1:${hashServer.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: swapped.length,
      );
      final _FakeRuntime hashRuntime = _FakeRuntime();
      final Llm hashLlm = Llm(
        model: hashModel,
        runtime: hashRuntime,
        modelsDir: () async => dirHash,
      );
      expect(await hashLlm.download(), isFalse);
      expect(hashRuntime.loads, 0);
      expect(dirHash.listSync(), isEmpty);
      expect(await hashLlm.complete('hello'), '');
      expect(hashRuntime.loads, 0);
    });

    test('deleting the partial file or folder during download leaves no half file; retry works',
        () async {
      final List<int> payload =
          _ggufPayload(64 * 1024, seed: 211);
      final _ModelServer slow = await _ModelServer.start(
        payload,
        chunkDelay: const Duration(milliseconds: 15),
      );
      final Directory root =
          Directory.systemTemp.createTempSync('nexus_r34_delete_');
      final Directory models = Directory('${root.path}/models');
      models.createSync();
      addTearDown(() async {
        await slow.stop();
        try {
          root.deleteSync(recursive: true);
        } catch (_) {}
      });
      final LlmModel model = LlmModel(
        name: 'r34-delete',
        url: 'http://127.0.0.1:${slow.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: payload.length,
      );
      final File part = File('${models.path}/r34-delete.gguf.part');
      final File target = File('${models.path}/r34-delete.gguf');
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: model,
        runtime: runtime,
        modelsDir: () async => models,
      );
      final Future<bool> running = llm.download();
      expect(
        await _waitFor(() => part.existsSync(), const Duration(seconds: 3)),
        isTrue,
      );
      // A delete during the download: remove both the partial and its folder.
      try {
        part.deleteSync();
      } catch (_) {}
      try {
        models.deleteSync(recursive: true);
      } catch (_) {}
      final bool ok = await running;
      expect(ok, isFalse);
      expect(runtime.loads, 0);
      expect(target.existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
      expect(llm.status, LlmStatus.unavailable);
      // Clean retry: a fresh server and instance download a complete file.
      final List<int> full = _ggufPayload(4096, seed: 89);
      final _ModelServer fast = await _ModelServer.start(full);
      addTearDown(fast.stop);
      final Directory retryDir =
          Directory.systemTemp.createTempSync('nexus_r34_retry_');
      addTearDown(() {
        if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
      });
      final LlmModel retryModel = LlmModel(
        name: 'r34-retry',
        url: 'http://127.0.0.1:${fast.port}/model.gguf',
        sha256: _sha256Sync(full),
        bytes: full.length,
      );
      final _FakeRuntime retryRuntime = _FakeRuntime();
      final Llm retry = Llm(
        model: retryModel,
        runtime: retryRuntime,
        modelsDir: () async => retryDir,
      );
      expect(await retry.download(), isTrue);
      expect(retryRuntime.loads, 0, reason: 'download does not load');
      final File retryFile = File('${retryDir.path}/r34-retry.gguf');
      expect(retryFile.readAsBytesSync(), full);
      expect(
        retryDir.listSync().any((e) => e.path.endsWith('.part')),
        isFalse,
      );
      expect(await retry.complete('hello'), 'answer');
      expect(retryRuntime.loads, 1);
    });

    test('stale interrupted part is removed before retry; write failure leaves nothing',
        () async {
      final List<int> payload = _ggufPayload(2048, seed: 67);
      final _ModelServer failServer = await _ModelServer.start(payload, status: 500);
      final Directory dir = Directory.systemTemp.createTempSync('nexus_r34_stale_');
      addTearDown(() async {
        await failServer.stop();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final File part = File('${dir.path}/r34-stale.gguf.part');
      part.writeAsBytesSync(<int>[1, 2, 3, 4]);
      final LlmModel staleModel = LlmModel(
        name: 'r34-stale',
        url: 'http://127.0.0.1:${failServer.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: payload.length,
      );
      final _FakeRuntime staleRuntime = _FakeRuntime();
      final Llm stale = Llm(
        model: staleModel,
        runtime: staleRuntime,
        modelsDir: () async => dir,
      );
      expect(await stale.download(), isFalse);
      expect(part.existsSync(), isFalse, reason: 'stale half file was removed');
      expect(dir.listSync(), isEmpty);
      expect(staleRuntime.loads, 0);

      // Disk full / write failure: an unwritable model folder gives the same
      // clean no-file outcome and never loads anything.
      final String uid = Process.runSync('id', <String>['-u']).stdout.toString().trim();
      if (uid != '0') {
        final _ModelServer fullServer = await _ModelServer.start(payload);
        final Directory locked =
            Directory.systemTemp.createTempSync('nexus_r34_full_');
        addTearDown(() async {
          await fullServer.stop();
          try {
            locked.parent;
            Process.runSync('chmod', <String>['755', locked.path]);
            if (locked.existsSync()) locked.deleteSync(recursive: true);
          } catch (_) {}
        });
        Process.runSync('chmod', <String>['555', locked.path]);
        final LlmModel fullModel = LlmModel(
          name: 'r34-full',
          url: 'http://127.0.0.1:${fullServer.port}/model.gguf',
          sha256: _sha256Sync(payload),
          bytes: payload.length,
        );
        final _FakeRuntime fullRuntime = _FakeRuntime();
        final Llm full = Llm(
          model: fullModel,
          runtime: fullRuntime,
          modelsDir: () async => locked,
        );
        expect(await full.download(), isFalse);
        expect(full.status, LlmStatus.unavailable);
        expect(fullRuntime.loads, 0);
        expect(locked.listSync(), isEmpty);
        expect(await full.complete('hello'), '');
        expect(fullRuntime.loads, 0);
      }
    });

    test('second download of the same model at the same time is refused',
        () async {
      final List<int> payload =
          _ggufPayload(48 * 1024, seed: 173);
      final _ModelServer slow = await _ModelServer.start(
        payload,
        chunkDelay: const Duration(milliseconds: 15),
      );
      final Directory dir = Directory.systemTemp.createTempSync('nexus_r34_dupe_');
      addTearDown(() async {
        await slow.stop();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final LlmModel model = LlmModel(
        name: 'r34-same',
        url: 'http://127.0.0.1:${slow.port}/model.gguf',
        sha256: _sha256Sync(payload),
        bytes: payload.length,
      );
      final Llm firstLlm = Llm(
        model: model,
        runtime: _FakeRuntime(),
        modelsDir: () async => dir,
      );
      final Llm secondLlm = Llm(
        model: model,
        runtime: _FakeRuntime(),
        modelsDir: () async => dir,
      );
      final Future<bool> first = firstLlm.download();
      expect(
        await _waitFor(
          () =>
              firstLlm.status == LlmStatus.downloading &&
              File('${dir.path}/r34-same.gguf.part').existsSync(),
          const Duration(seconds: 3),
        ),
        isTrue,
      );
      final bool secondOk = await secondLlm.download();
      expect(secondOk, isFalse);
      expect(secondLlm.status, isNot(LlmStatus.downloading));
      expect(await first, isTrue);
      expect(slow.hits, 1, reason: 'only one wire fetch for one model path');
      expect(File('${dir.path}/r34-same.gguf').readAsBytesSync(), payload);
      expect(
        dir.listSync().any((e) => e.path.endsWith('.part')),
        isFalse,
      );
    });
  });

  group('who may run actions', () {
    test('unpaired and removed peers cannot queue or run; stale grants are refused',
        () async {
      final Directory tmp = await Directory.systemTemp.createTemp('nexus_r34_act');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final MeshService pc = await _newMesh(tmp, 'pc');
      final MeshService phone = await _newMesh(tmp, 'phone');
      addTearDown(() async {
        await phone.stop();
        await pc.stop();
      });
      await _pairOne(pc, phone);
      final String pcId = pc.identity.id;
      final String phoneId = phone.identity.id;
      final String secret = phone.pairedDevices.single.pairingSecret;

      // Unpaired stranger encrypts an action with a guessed secret: dropped.
      final String strangerKey =
          base64Encode(List<int>.generate(32, (int i) => i + 1));
      final _Wire stranger = await _wire(pc.port, strangerKey, 'ghost-1', pcId);
      addTearDown(stranger.destroy);
      await stranger.send(NexusMessage.agentAction, <String, dynamic>{
        'request': AgentRequest(
          requestId: 'r34-ghost',
          target: pcId,
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': 'terminal'},
        ).toJson(),
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(pc.takeIncomingAgentAction(), isNull,
          reason: 'unpaired sender must not queue an action');

      // Permission guards refuse an unpaired id even when called directly.
      await pc.setDeviceScopes('ghost-1', <PairScope>{PairScope.pcActions}, freshYes: true);
      expect(pc.hasPermission('ghost-1', NexusPermission.controlActions), isFalse);
      await pc.answerPermissionRequest(
        const IncomingPermissionRequest(
          id: 'r34-perm',
          from: 'ghost-1',
          permissions: <NexusPermission>[NexusPermission.controlActions],
        ),
        true,
      );
      expect(pc.hasPermission('ghost-1', NexusPermission.controlActions), isFalse);

      // Removed peer retries over its old socket/secret: PC must drop it.
      await pc.forgetDevice(phoneId);
      expect(pc.pairedDevices.any((d) => d.id == phoneId), isFalse);
      expect(pc.grantedPermissions(phoneId), isEmpty);
      final _Wire removed = await _wire(pc.port, secret, phoneId, pcId);
      addTearDown(removed.destroy);
      await removed.send(NexusMessage.agentAction, <String, dynamic>{
        'request': AgentRequest(
          requestId: 'r34-removed',
          target: pcId,
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': 'terminal'},
        ).toJson(),
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(pc.takeIncomingAgentAction(), isNull,
          reason: 'removed peer must not queue an action');

      // A stale pair row/grant left in the store must not let an action run.
      pc.store.grantPermission('ghost-1', NexusPermission.controlActions);
      final IncomingAgentAction stale = IncomingAgentAction(
        (String id, AgentDispatchResult result) async => true,
        from: 'ghost-1',
        request: const AgentRequest(
          requestId: 'r34-stale',
          target: 'pc',
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': 'terminal'},
        ),
        trusted: true,
        policy: AgentPolicy.auto,
        requiredPermission: NexusPermission.controlActions,
        permissionGranted: true,
      );
      int ran = 0;
      final AgentDispatchResult result = await pc.resolveIncomingAgentAction(
        stale,
        () async {
          ran++;
          return const AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'ran',
          );
        },
      );
      expect(ran, 0, reason: 'stale grant must not execute');
      expect(result.status, AgentResultStatus.denied);
      expect(result.message, contains('no longer paired'));
    });

    test('two peers asking at once queue both; both stay permission gated and logs/state do not leak text',
        () async {
      final Directory tmp = await Directory.systemTemp.createTemp('nexus_r34_two');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final MeshService pc = await _newMesh(tmp, 'pc');
      final MeshService phoneA = await _newMesh(tmp, 'phone-a');
      final MeshService phoneB = await _newMesh(tmp, 'phone-b');
      addTearDown(() async {
        await phoneA.stop();
        await phoneB.stop();
        await pc.stop();
      });
      await _pairOne(pc, phoneA);
      await _pairOne(pc, phoneB);
      final String pcId = pc.identity.id;
      const String secretText = 'R34-TOP-SECRET-COMMAND-TEXT-9f3a';
      final List<String> logs = <String>[];
      final DebugPrintCallback oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = oldPrint);

      final Future<AgentDispatchResult?> a = phoneA.sendAgentRequest(
        pcId,
        AgentRequest(
          requestId: 'r34-a',
          target: pcId,
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': secretText},
        ),
      );
      final Future<AgentDispatchResult?> b = phoneB.sendAgentRequest(
        pcId,
        AgentRequest(
          requestId: 'r34-b',
          target: pcId,
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': secretText},
        ),
      );
      expect(
        await _waitFor(
          () => pc.lastIncomingAgentRequest != null,
          const Duration(seconds: 4),
        ),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final IncomingAgentAction? first = pc.takeIncomingAgentAction();
      final IncomingAgentAction? second = pc.takeIncomingAgentAction();
      expect(first, isNotNull);
      expect(second, isNotNull, reason: 'two peers at once must not overwrite');
      expect(
        <String>{first!.from, second!.from},
        <String>{phoneA.identity.id, phoneB.identity.id},
      );
      expect(pc.takeIncomingAgentAction(), isNull);
      int ran = 0;
      for (final IncomingAgentAction action in <IncomingAgentAction>[first, second]) {
        final AgentDispatchResult denied = await pc.resolveIncomingAgentAction(
          action,
          () async {
            ran++;
            return const AgentDispatchResult(
              status: AgentResultStatus.succeeded,
              message: 'ran',
            );
          },
        );
        expect(denied.status, AgentResultStatus.denied);
        expect(denied.permission, NexusPermission.controlActions.name);
      }
      expect(ran, 0, reason: 'no permission means nothing runs');
      final AgentDispatchResult? ra = await a;
      final AgentDispatchResult? rb = await b;
      expect(ra?.status, AgentResultStatus.denied);
      expect(rb?.status, AgentResultStatus.denied);
      final String joinedLogs = logs.join('\n');
      expect(joinedLogs, isNot(contains(secretText)),
          reason: 'action argument text must not enter logs');
      expect(joinedLogs, contains('peer action app.open'));
      // State on disk carries no action argument text.
      final NexusStore pcStore = pc.store;
      await pcStore.save();
      final String state =
          File('${tmp.path}/pc.json').readAsStringSync();
      expect(state, isNot(contains(secretText)));
      expect(state, isNot(contains('R34-TOP-SECRET')));
    });

    test('file name stays only in the receipt key; content never in logs, state or receipt value',
        () async {
      final Directory tmp = await Directory.systemTemp.createTemp('nexus_r34_leak');
      final Directory incomingRoot =
          Directory('${tmp.path}/served')..createSync();
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final MeshService phone = await _newMesh(tmp, 'phone', fileRoot: incomingRoot.path);
      final MeshService pc = await _newMesh(tmp, 'pc');
      addTearDown(() async {
        await pc.stop();
        await phone.stop();
      });
      final PairingSession session = phone.beginPairing();
      final String code = session.code;
      final PairResult result = await pc.pairWith(
        address: '127.0.0.1',
        port: phone.port,
        code: code,
      );
      expect(result.ok, isTrue, reason: result.error);
      await phone.setDeviceScopes(pc.identity.id, <PairScope>{PairScope.files}, freshYes: true);
      final _Wire wire = await _wire(phone.port, code, pc.identity.id, phone.identity.id);
      addTearDown(wire.destroy);
      final List<String> logs = <String>[];
      final DebugPrintCallback oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = oldPrint);
      const String fileName = 'r34-private-note.txt';
      const String body = 'R34-SECRET-FILE-BODY-77c1';
      await wire.send(NexusMessage.filePush, <String, dynamic>{
        'req': 'r34-leak',
        'name': fileName,
        'offset': 0,
        'data': base64.encode(utf8.encode(body)),
        'total': body.length,
        'done': true,
        'overwrite': true,
      });
      final Map<String, dynamic>? ack = await _nextWithReq(wire, 'r34-leak');
      expect(ack?['type'], NexusMessage.filePushAck);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final String receiptPath =
          '${incomingRoot.path}/Nexus Incoming/.nexus-tmp/.nexus-receipts.json';
      final Map<String, dynamic> receipts =
          jsonDecode(File(receiptPath).readAsStringSync())
              as Map<String, dynamic>;
      final String? key = receipts.keys
          .cast<String>()
          .where((String k) => k.endsWith('\u0000r34-leak'))
          .firstOrNull;
      expect(key, isNotNull);
      expect(key, contains(fileName), reason: 'receipt key is the design slot for name');
      expect(receipts[key], pc.identity.id);
      expect(jsonEncode(receipts), isNot(contains(body)));
      final String joined = logs.join('\n');
      expect(joined, isNot(contains(body)));
      expect(joined, isNot(contains(fileName)));
      final String stateFile = '${tmp.path}/phone.json';
      await phone.store.save();
      final String state = File(stateFile).readAsStringSync();
      expect(state, isNot(contains(body)));
      expect(state, isNot(contains(fileName)));
      expect(File('${incomingRoot.path}/Nexus Incoming/$fileName').readAsStringSync(), body);
    });
  });
}
