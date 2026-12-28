// Round 52 parity: file limits, PC update manifest/.part/target checks, model
// file guards, memory file guards and updater URL/version checks.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/mesh/updater.dart';

String _sha(List<int> bytes) {
  final sink = Sha256().toSync().newHashSink();
  sink.add(bytes);
  sink.close();
  return sink
      .hashSync()
      .bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

Future<PairIdentity> _setupPcUpdate() async {
  HttpOverrides.global = null;
  PairIdentity.override = () => const PairIdentity(
        name: 'TV phone',
        id: 'phone-r52',
        publicKey: 'phone-key',
      );
  PcUpdate.debugInstalledBuild = 100;
  PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
  return PairIdentity.current;
}

Future<({PcUpdateInfo info, PairedDevice device})> _signedInfo(
  int port,
) async {
  final Ed25519 signer = Ed25519();
  final SimpleKeyPair pair = await signer.newKeyPair();
  final SimplePublicKey pub = await pair.extractPublicKey();
  final List<int> bytes = utf8.encode('round52-apk-payload');
  final String sha = _sha(bytes);
  const int code = 200;
  const String name = '1.4.0';
  final String payload = 'nexus/update/v1|$code|$name|${bytes.length}|$sha';
  final Signature sig = await signer.sign(utf8.encode(payload), keyPair: pair);
  final PcUpdateInfo info = PcUpdateInfo(
    versionCode: code,
    versionName: name,
    size: bytes.length,
    sha256: sha,
    signature: base64Encode(sig.bytes),
  );
  final PairedDevice device = PairedDevice(
    id: 'pc-r52',
    name: 'PC',
    publicKey: 'pc-key',
    addresses: const <String>['127.0.0.1'],
    port: port,
    code: 'token',
    platform: 'linux',
    linkCertFingerprint: '',
    updatePublicKey: base64Encode(pub.bytes),
  );
  return (info: info, device: device);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Updater URL and version parity (phone)', () {
    test('private, file, localhost and malformed update URLs are refused', () {
      for (final String bad in <String>[
        'http://example.com/n.apk',
        'file:///tmp/n.apk',
        'https://localhost/n.apk',
        'https://127.0.0.1/n.apk',
        'https://10.0.0.5/n.apk',
        'https://192.168.1.2/n.apk',
        'https://[::1]/n.apk',
        'https://user:pass@example.com/n.apk',
        'https://example.com/../secret',
        'https://example.com/n.apk\nX: y',
        'https://example.com/${'a' * 2050}',
      ]) {
        expect(Updater.safeUpdateUrl(bad), isNull, reason: bad);
      }
      expect(
        Updater.safeUpdateUrl('https://example.com/n.apk'),
        'https://example.com/n.apk',
      );
    });

    test('oversized and overflowing version tags are refused cleanly', () {
      for (final String v in <String>[
        '1.2.${'9' * 30}',
        '${'9' * 19}.2.0',
        '1.2.3+${'9' * 19}',
        '1.2.${'0' * 80}',
        'v1.2.3\u202e',
      ]) {
        expect(Updater.versionFormatValid(v), isFalse, reason: v);
        expect(Updater.versionIsStrictlyNewer(v, '1.0.0'), isFalse);
      }
    });

    test('hostile release asset or release page URL is never returned',
        () async {
      final String body = jsonEncode(<String, Object?>{
        'tag_name': 'v0.2.0',
        'html_url': 'file:///tmp/evil',
        'assets': <Map<String, String>>[
          <String, String>{
            'name': 'nexus-linux-x64.tar.gz',
            'browser_download_url': 'https://127.0.0.1/steal',
          },
        ],
      });
      final UpdateCheck check = await Updater.checkForUpdate(
        currentVersion: '0.1.1',
        fetch: (_) async => UpdateResponse(200, body),
      );
      expect(check.info, isNull);
      expect(check.failed, isTrue);
      // A valid download URL with a hostile release page keeps only the asset.
      final String okBody = jsonEncode(<String, Object?>{
        'tag_name': 'v0.2.0',
        'html_url': 'https://localhost/evil',
        'assets': <Map<String, String>>[
          <String, String>{
            'name': 'nexus-linux-x64.tar.gz',
            'browser_download_url': 'https://example.com/n.tar.gz',
          },
          <String, String>{
            'name': 'nexus.apk',
            'browser_download_url': 'https://example.com/n.apk',
          },
        ],
      });
      final UpdateCheck ok = await Updater.checkForUpdate(
        currentVersion: '0.1.1',
        fetch: (_) async => UpdateResponse(200, okBody),
      );
      expect(ok.info, isNotNull);
      expect(ok.info!.releaseUrl, isNull);
    });
  });

  group('PC update target and manifest guards (phone)', () {
    test('a symlink or directory at the APK target is refused before network',
        () async {
      await _setupPcUpdate();
      addTearDown(() {
        PairIdentity.override = null;
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final Directory dir =
          Directory.systemTemp.createTempSync('r52-pcupdate-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final File outside = File('${dir.path}/outside');
      final File target = File('${dir.path}/nexus-update.apk');
      final ({PcUpdateInfo info, PairedDevice device}) signed =
          await _signedInfo(1);
      // Symlink at target.
      final Directory folder1 = Directory('${dir.path}/f1')..createSync();
      await outside.writeAsString('KEEP');
      await Link('${folder1.path}/nexus-update.apk').create(outside.path);
      PcDownloadResult res =
          await PcUpdate.download(signed.device, signed.info, folder: folder1);
      expect(res.ok, isFalse);
      expect(res.badDownload, isTrue);
      expect(await outside.readAsString(), 'KEEP');
      // Directory at target.
      final Directory folder2 = Directory('${dir.path}/f2')..createSync();
      Directory('${folder2.path}/nexus-update.apk').createSync();
      res =
          await PcUpdate.download(signed.device, signed.info, folder: folder2);
      expect(res.ok, isFalse);
      expect(res.badDownload, isTrue);
      expect(target.existsSync(), isFalse);
    });

    test('gzip-encoded or ranged manifest response is refused', () async {
      await _setupPcUpdate();
      addTearDown(() {
        PairIdentity.override = null;
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final Directory tls =
          Directory.systemTemp.createTempSync('r52-manifest-tls-');
      final LinkIdentity id = await LinkIdentity.loadOrCreate(tls);
      final HttpServer server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        LinkTls.serverContext(id),
      );
      String mode = 'gzip';
      unawaited(() async {
        await for (final HttpRequest req in server) {
          final List<int> body = utf8.encode('{"versionCode":200}');
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          if (mode == 'gzip') {
            req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
            req.response.contentLength = body.length;
            req.response.add(body);
          } else {
            req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-1/10');
            req.response.contentLength = body.length;
            req.response.add(body);
          }
          await req.response.close();
        }
      }());
      addTearDown(() async {
        await server.close(force: true);
        if (tls.existsSync()) tls.deleteSync(recursive: true);
      });
      final PairedDevice dev = PairedDevice(
        id: 'pc-r52',
        name: 'PC',
        publicKey: 'pc-key',
        addresses: const <String>['127.0.0.1'],
        port: server.port,
        code: 'token',
        platform: 'linux',
        linkCertFingerprint: id.fingerprint,
        updatePublicKey: base64Encode(List<int>.filled(32, 1)),
      );
      expect(await PcUpdate.fetchManifest(dev), isNull);
      mode = 'range';
      expect(await PcUpdate.fetchManifest(dev), isNull);
    });
  });

  group('Memory file strict checks (phone)', () {
    test('hardlink, sparse, FIFO and symlink memory files are refused',
        () async {
      final Directory dir =
          Directory.systemTemp.createTempSync('r52-memory-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final File file = File('${dir.path}/$kMemoryFileName');
      const String good = '{"version":2,"facts":[{"topic":"name","fact":"Sam"}]}';
      final FileMemoryStore store = FileMemoryStore(
        directory: () async => dir,
      );
      // A plain file loads.
      await file.writeAsString(good);
      expect(await store.read(), contains('Sam'));
      // Hard link at the memory path.
      final File outside = File('${dir.path}/outside.json');
      await outside.writeAsString(good);
      await file.delete();
      final ProcessResult hl =
          await Process.run('ln', <String>[outside.path, file.path]);
      expect(hl.exitCode, 0);
      expect(await store.read(), isNull);
      await file.delete();
      // Symlink at the memory path.
      await Link(file.path).create(outside.path);
      expect(await store.read(), isNull);
      await file.delete();
      // Sparse file at the memory path.
      final RandomAccessFile sparse = await file.open(mode: FileMode.write);
      await sparse.setPosition(1024 * 1024);
      await sparse.writeByte(0x7d);
      await sparse.close();
      expect(await store.read(), isNull);
      await file.delete();
      // FIFO at the memory path must refuse without blocking.
      final ProcessResult fifo =
          await Process.run('mkfifo', <String>[file.path]);
      expect(fifo.exitCode, 0);
      final String? raw = await store.read().timeout(
        const Duration(seconds: 2),
      );
      expect(raw, isNull);
    });
  });
}
