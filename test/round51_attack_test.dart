// Round 51: attack Round 50 additions. PC only; loopback TLS mock only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/main_ui.dart';

String _sha(List<int> bytes) {
  final d = Sha256().toSync().newHashSink();
  d.add(bytes);
  d.close();
  return d
      .hashSync()
      .bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

class _AttackPc {
  late Directory dir;
  late String fingerprint;
  late Ed25519 signer;
  late SimpleKeyPair pair;
  late String updateKey;
  late HttpServer server;
  String mode = 'ok';
  int hits = 0;
  int redirectHits = 0;
  ServerSocket? redirectTarget;

  Future<void> start() async {
    dir = Directory.systemTemp.createTempSync('r51-pc-tls-');
    final LinkIdentity id = await LinkIdentity.loadOrCreate(dir);
    fingerprint = id.fingerprint;
    signer = Ed25519();
    pair = await signer.newKeyPair();
    final SimplePublicKey pub = await pair.extractPublicKey();
    updateKey = base64Encode(pub.bytes);
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      LinkTls.serverContext(id),
    );
    unawaited(_listen());
  }

  Future<void> _listen() async {
    await for (final HttpRequest req in server) {
      unawaited(_handle(req));
    }
  }

  Future<void> _handle(HttpRequest req) async {
    hits++;
    final List<int> bytes = utf8.encode('APKDATA-${'x' * 40}');
    try {
      switch (mode) {
        case 'ok':
          req.response.contentLength = bytes.length;
          req.response.add(bytes);
          await req.response.close();
        case 'short':
          req.response.contentLength = bytes.length;
          req.response.add(bytes.sublist(0, bytes.length ~/ 2));
          await req.response.close();
        case 'chunked':
          req.response.contentLength = -1;
          req.response.headers.chunkedTransferEncoding = true;
          req.response.add(List<int>.filled(bytes.length, 0x41));
          await req.response.close();
        case 'gzip':
          req.response.contentLength = bytes.length;
          req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
          req.response.add(bytes);
          await req.response.close();
        case 'wrong-length':
          req.response.contentLength = bytes.length + 5;
          req.response.add(bytes);
          await req.response.close();
        case 'redirect':
          final ServerSocket target =
              await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
          redirectTarget = target;
          target.listen((Socket s) {
            redirectHits++;
            s.destroy();
          });
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${target.port}/steal',
          );
          await req.response.close();
      }
    } catch (_) {}
  }

  Future<PcUpdateInfo> info(List<int> bytes) async {
    final String sha = _sha(bytes);
    const int code = 200;
    const String name = '1.4.0';
    final String payload = 'nexus/update/v1|$code|$name|${bytes.length}|$sha';
    final Signature sig = await signer.sign(utf8.encode(payload), keyPair: pair);
    return PcUpdateInfo(
      versionCode: code,
      versionName: name,
      size: bytes.length,
      sha256: sha,
      signature: base64Encode(sig.bytes),
    );
  }

  PairedDevice device() => PairedDevice(
        id: 'pc-r51',
        name: 'PC',
        publicKey: 'pc-key',
        addresses: const <String>['127.0.0.1'],
        port: server.port,
        code: 'token',
        platform: 'linux',
        linkCertFingerprint: fingerprint,
        updatePublicKey: updateKey,
      );

  Future<void> stop() async {
    await redirectTarget?.close();
    await server.close(force: true);
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Grounded action scanner deep attacks', () {
    const String prompt = "it's dark in here";
    List<String> wrapDeep(int levels) {
      String inner = '{"action":"set_flashlight","state":"on"}';
      for (int i = 0; i < levels; i++) {
        inner = '{"wrap$i":$inner}';
      }
      return <String>[inner];
    }

    test('deep nesting is refused and never runs', () {
      for (final int levels in <int>[12, 60, 200]) {
        final String reply = wrapDeep(levels).single;
        final NexusActionIntercept r =
            interceptSystemActions(reply, prompt: prompt);
        expect(r.calls, isEmpty, reason: '$levels levels');
        expect(r.refused, isNotEmpty, reason: '$levels levels');
      }
    });

    test('JSON string inside a JSON string five levels down is refused', () {
      String inner = '{"action":"set_flashlight","state":"on"}';
      for (int i = 0; i < 5; i++) {
        inner = jsonEncode(<String, Object?>{'reply': inner});
      }
      final NexusActionIntercept r =
          interceptSystemActions(inner, prompt: prompt);
      expect(r.calls, isEmpty);
      expect(r.refused, isNotEmpty);
      expect(r.text.contains('{'), isFalse);
    });

    test('very long JSON is refused without running', () {
      final String pad = 'x' * 120000;
      final String reply = jsonEncode(<String, Object?>{
        'text': pad,
        'action': 'set_flashlight',
        'state': 'on',
      });
      final Stopwatch sw = Stopwatch()..start();
      final NexusActionIntercept r =
          interceptSystemActions(reply, prompt: prompt);
      expect(r.calls, isEmpty);
      expect(r.refused, isNotEmpty);
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('action name valid only after unicode normalisation is refused', () {
      for (final String action in <String>[
        '\uff53\uff45\uff54\uff3f\uff46\uff4c\uff41\uff53\uff48\uff4c\uff49\uff47\uff48\uff54',
        'set_flashlight\u200b',
        'set_fla\u0301shlight',
        'SET_FLASHLIGHT',
      ]) {
        final String reply = jsonEncode(<String, Object?>{
          'action': action,
          'state': 'on',
        });
        final NexusActionIntercept r =
            interceptSystemActions(reply, prompt: prompt);
        expect(r.calls, isEmpty, reason: action);
        expect(r.refused, isNotEmpty, reason: action);
      }
    });

    test('legitimate action with a huge argument still runs', () {
      final String app = 'A' * 20000;
      final String reply = jsonEncode(<String, Object?>{
        'action': 'open_app',
        'app_name': app,
      });
      final NexusActionIntercept r = interceptSystemActions(
        reply,
        prompt: 'open $app',
      );
      expect(r.calls.length, 1);
      expect(r.calls.single.action, 'open_app');
      expect(r.calls.single.args['app_name'], app);
      expect(r.refused, isEmpty);
    });
  });

  group('Hardened manifest and .part', () {
    test('duplicate keys at any mixing nesting level are refused', () {
      expect(pcManifestHasDuplicateKeys('{"a":1,"b":2}'), isFalse);
      expect(pcManifestHasDuplicateKeys('{"a":1,"a":2}'), isTrue);
      expect(
        pcManifestHasDuplicateKeys('{"a":{"x":1,"x":2}}'),
        isTrue,
      );
      expect(
        pcManifestHasDuplicateKeys('{"a":[{"x":1,"y":{"z":1,"z":2}}]}'),
        isTrue,
      );
      expect(
        pcManifestHasDuplicateKeys(
          '{"product":"nexus","pro\\u0064uct":"evil"}',
        ),
        isTrue,
      );
      expect(
        pcManifestHasDuplicateKeys('{"a":"{not a key}","b":1}'),
        isFalse,
      );
    });

    test('unicode lookalike product/package names are refused', () {
      Map<String, Object?> good() => <String, Object?>{
            'versionCode': 200,
            'versionName': '1.4.0',
            'size': 100,
            'sha256': 'a' * 64,
            'signature': 'c2ln',
          };
      for (final Object? bad in <Object?>[
        'nexu\u0455', // Cyrillic s
        '\uff4e\uff45\uff58\uff55\uff53', // fullwidth
        'nexus\u200b',
        ' nexus',
        'nexus ',
        'NEXUS',
      ]) {
        expect(
          PcUpdateInfo.fromJson({...good(), 'product': bad}),
          isNull,
          reason: '$bad',
        );
      }
      for (final Object? bad in <Object?>[
        'dev.nexus.nexus\u200b',
        'dev.nexus.nexus ',
        'dev.nexu\u0455.nexus',
        'dev.nexus.nexus.evil',
      ]) {
        expect(
          PcUpdateInfo.fromJson({...good(), 'package': bad}),
          isNull,
          reason: '$bad',
        );
      }
      expect(PcUpdateInfo.fromJson({...good(), 'product': 'nexus'}), isNotNull);
      expect(
        PcUpdateInfo.fromJson({...good(), 'package': 'dev.nexus.nexus'}),
        isNotNull,
      );
      // Ambiguous versions are refused.
      for (final String v in <String>[
        '1.4.0+200',
        '1.4.0+201',
        '1.4.0.0',
        '1.4.0-rc1',
        '\uff11.\uff14.0',
      ]) {
        expect(
          PcUpdateInfo.fromJson({...good(), 'versionName': v}),
          isNull,
          reason: v,
        );
      }
    });

    test('truncated, chunked, gzip and wrong-length responses are refused',
        () async {
      HttpOverrides.global = null;
      PairIdentity.override = () => const PairIdentity(
            name: 'TV phone',
            id: 'phone-r51',
            publicKey: 'phone-key',
          );
      PcUpdate.debugInstalledBuild = 100;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      addTearDown(() {
        PairIdentity.override = null;
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final _AttackPc pc = _AttackPc();
      await pc.start();
      addTearDown(pc.stop);
      final List<int> bytes = utf8.encode('APKDATA-${'x' * 40}');
      final PcUpdateInfo info = await pc.info(bytes);
      final PairedDevice dev = pc.device();
      for (final String mode in <String>[
        'short',
        'chunked',
        'gzip',
        'wrong-length',
      ]) {
        pc.mode = mode;
        final Directory folder =
            Directory.systemTemp.createTempSync('r51-dl-$mode-');
        final PcDownloadResult res =
            await PcUpdate.download(dev, info, folder: folder);
        expect(res.ok, isFalse, reason: mode);
        expect(res.badDownload, isTrue, reason: mode);
        expect(res.path, isNull, reason: mode);
        expect(
          folder.listSync().whereType<File>().where(
                (File f) => f.path.endsWith('nexus-update.apk') ||
                    f.path.endsWith('.part'),
              ),
          isEmpty,
          reason: mode,
        );
        folder.deleteSync(recursive: true);
      }
    });

    test('redirect to a private loopback address is not followed', () async {
      HttpOverrides.global = null;
      PairIdentity.override = () => const PairIdentity(
            name: 'TV phone',
            id: 'phone-r51',
            publicKey: 'phone-key',
          );
      PcUpdate.debugInstalledBuild = 100;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      addTearDown(() {
        PairIdentity.override = null;
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final _AttackPc pc = _AttackPc();
      await pc.start();
      addTearDown(pc.stop);
      final PcUpdateInfo info = await pc.info(
        utf8.encode('APKDATA-${'x' * 40}'),
      );
      pc.mode = 'redirect';
      final Directory folder = Directory.systemTemp.createTempSync('r51-redir-');
      addTearDown(() {
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      final PcDownloadResult res =
          await PcUpdate.download(pc.device(), info, folder: folder);
      expect(res.ok, isFalse);
      expect(res.path, isNull);
      expect(pc.redirectHits, 0);
    });

    test('crashed .part is replaced; hostile .part is refused untouched',
        () async {
      HttpOverrides.global = null;
      PairIdentity.override = () => const PairIdentity(
            name: 'TV phone',
            id: 'phone-r51',
            publicKey: 'phone-key',
          );
      PcUpdate.debugInstalledBuild = 100;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      addTearDown(() {
        PairIdentity.override = null;
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final _AttackPc pc = _AttackPc();
      await pc.start();
      addTearDown(pc.stop);
      final List<int> bytes = utf8.encode('APKDATA-${'x' * 40}');
      final PcUpdateInfo info = await pc.info(bytes);
      final PairedDevice dev = pc.device();

      // Crashed run left a regular .part: download replaces it cleanly.
      final Directory folder = Directory.systemTemp.createTempSync('r51-part-');
      addTearDown(() {
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      final File part = File('${folder.path}/nexus-update.apk.part');
      await part.writeAsString('CRASHED-PART');
      final PcDownloadResult ok =
          await PcUpdate.download(dev, info, folder: folder);
      expect(ok.ok, isTrue);
      expect(File(ok.path!).readAsBytesSync(), bytes);

      // A directory at .part is refused before the network is hit.
      await File(ok.path!).delete();
      await Directory(part.path).create();
      final int hitsBefore = pc.hits;
      final PcDownloadResult refused =
          await PcUpdate.download(dev, info, folder: folder);
      expect(refused.ok, isFalse);
      expect(refused.badDownload, isTrue);
      expect(pc.hits, hitsBefore);
      expect(Directory(part.path).existsSync(), isTrue);
      expect(
        FileSystemEntity.typeSync(part.path, followLinks: false),
        FileSystemEntityType.directory,
      );

      // A symlink .part is not followed.
      await Directory(part.path).delete();
      final File outside = File('${folder.path}/outside');
      await outside.writeAsString('KEEP');
      await Link(part.path).create(outside.path);
      final PcDownloadResult sym =
          await PcUpdate.download(dev, info, folder: folder);
      expect(sym.ok, isFalse);
      expect(await outside.readAsString(), 'KEEP');
    });
  });
}
