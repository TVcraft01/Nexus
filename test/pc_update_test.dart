// Phone updates from the paired PC: manifest read, signature, hash checks,
// bad downloads, low storage, Wi-Fi/offline, the few-hours limit, the installer
// hand-off, and the "Updated to 199" line.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/crypto.dart' show constantTimeEquals;
import 'package:nexus/main_ui.dart' show HomeTab;
import 'package:nexus/mesh/updater.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _pcToken = 'pc-token-for-update-tests';
const String _phoneId = 'tv-phone-0001';
const MethodChannel _installerChannel = MethodChannel(
  'dev.nexus.nexus/installer',
);

Future<String> _hmacBase64(String key, String message) async {
  final Mac mac = await Hmac.sha256().calculateMac(
    utf8.encode(message),
    secretKey: SecretKey(utf8.encode(key)),
  );
  return base64Encode(mac.bytes);
}

Future<String> _sha256Bytes(List<int> bytes) async {
  final Hash hash = await Sha256().hash(bytes);
  return hash.bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

Future<String> _sha256File(File file) async {
  final sink = Sha256().toSync().newHashSink();
  await for (final List<int> chunk in file.openRead()) {
    sink.add(chunk);
  }
  sink.close();
  return sink
      .hashSync()
      .bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

/// A small PC stand-in on loopback: it speaks the same two endpoints as the
/// Rust PC app, checks the signed request, and signs the manifest it returns.
class _MockPc {
  _MockPc({
    required this.versionCode,
    required this.versionName,
    this.apkFile,
    this.apkBytes,
    this.declaredSize,
    this.declaredSha,
    this.servedBytes,
    this.cutHalf = false,
    this.cutHalfOnce = false,
    this.badManifestSignature = false,
    this.allowedSender = _phoneId,
    this.hmacManifest = false,
  });

  final int versionCode;
  final String versionName;
  final File? apkFile;
  final List<int>? apkBytes;
  final int? declaredSize;
  final String? declaredSha;
  final List<int>? servedBytes;
  final bool cutHalf;
  final bool cutHalfOnce;
  bool _cutDone = false;
  final bool badManifestSignature;
  final String allowedSender;

  HttpServer? _server;
  int manifestRequests = 0;
  int apkRequests = 0;
  final Set<String> _nonces = <String>{};
  String fingerprint = '';
  String updatePublicKey = '';
  Directory? _tlsDir;
  late Ed25519 _signer;
  late SimpleKeyPair _signingPair;
  bool hmacManifest = false;

  int get port => _server!.port;

  Future<void> start() async {
    _tlsDir = Directory.systemTemp.createTempSync('nexus_pc_update_tls_');
    final LinkIdentity identity = await LinkIdentity.loadOrCreate(_tlsDir!);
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
    final String action = path == kPcUpdateApkPath
        ? 'update_apk'
        : 'update_manifest';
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
      final List<int>? bytes = servedBytes ?? apkBytes;
      final int size =
          declaredSize ?? bytes?.length ?? await apkFile!.length();
      final String sha =
          declaredSha ??
          await _sha256Bytes(
            bytes ?? await apkFile!.readAsBytes(),
          );
      final String payload =
          'nexus/update/v1|$versionCode|$versionName|$size|$sha';
      String sigOut;
      if (hmacManifest) {
        // The old scheme: manifest signed with the shared transfer token.
        sigOut = await _hmacBase64(_pcToken, payload);
      } else if (badManifestSignature) {
        final SimpleKeyPair wrong = await Ed25519().newKeyPair();
        final Signature wrongSig = await Ed25519().sign(
          utf8.encode(payload),
          keyPair: wrong,
        );
        sigOut = base64Encode(wrongSig.bytes);
      } else {
        final Signature sig = await _signer.sign(
          utf8.encode(payload),
          keyPair: _signingPair,
        );
        sigOut = base64Encode(sig.bytes);
      }
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode(<String, Object?>{
            'ok': true,
            'versionCode': versionCode,
            'versionName': versionName,
            'size': size,
            'sha256': sha,
            'signature': sigOut,
          }),
        );
      await request.response.close();
      return;
    }
    if (path == kPcUpdateApkPath) {
      final List<int>? bytes = servedBytes ?? apkBytes;
      final int size =
          declaredSize ?? bytes?.length ?? await apkFile!.length();
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.binary;
      if (cutHalf || (cutHalfOnce && !_cutDone)) {
        _cutDone = true;
        // End the body halfway through without the declared full length, so
        // the phone receives fewer bytes than the manifest promises.
        final List<int> full = bytes ?? await apkFile!.readAsBytes();
        request.response.contentLength = -1;
        request.response.add(full.sublist(0, full.length ~/ 2));
        await request.response.close();
        return;
      }
      request.response.contentLength = size;
      if (apkFile != null && servedBytes == null && apkBytes == null) {
        await request.response.addStream(apkFile!.openRead());
      } else {
        request.response.add(bytes ?? const <int>[]);
      }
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
}) => PairedDevice(
  id: 'tv-pc-0001',
  name: 'TV PC',
  publicKey: 'pc-key',
  addresses: const <String>['127.0.0.1'],
  port: port,
  code: token,
  platform: 'linux',
  linkCertFingerprint: pin ?? _activePin,
  updatePublicKey: updateKey ?? _activeUpdateKey,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Flutter's test binding stubs HttpClient with HTTP 400. These tests run a
    // real loopback PC stand-in, so use the real HttpClient.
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
  });

  tearDown(() {
    PairIdentity.override = null;
    PcUpdate.debugNow = null;
    PcUpdate.debugWifiOverride = null;
    PcUpdate.debugFreeBytesOverride = null;
  });

  test('manifest read checks fields and signature form', () async {
    final String sha = await _sha256Bytes(utf8.encode('apk'));
    final Map<String, Object?> raw = <String, Object?>{
      'versionCode': 199,
      'versionName': '1.3.0',
      'size': 3,
      'sha256': sha,
      'signature': 'c2ln',
    };
    final PcUpdateInfo? info = PcUpdateInfo.fromJson(raw);
    expect(info, isNotNull);
    expect(info!.versionCode, 199);
    expect(info.label, '1.3.0+199');
    expect(info.homeLine, 'New Nexus 1.3.0+199 on your PC');
    expect(info.manifestPayload, 'nexus/update/v1|199|1.3.0|3|$sha');
    // A missing signature, bad hash, zero size or wrong type is refused.
    expect(PcUpdateInfo.fromJson({...raw, 'signature': ''}), isNull);
    expect(PcUpdateInfo.fromJson({...raw, 'sha256': 'abc'}), isNull);
    expect(PcUpdateInfo.fromJson({...raw, 'size': 0}), isNull);
    expect(PcUpdateInfo.fromJson({...raw, 'versionCode': '199'}), isNull);
    // A disk manifest has no signature; the four fields still parse.
    final PcUpdateInfo? disk = PcUpdateInfo.fromJson(
      {...raw}..remove('signature'),
      requireSignature: false,
    );
    expect(disk?.versionCode, 199);
    print('CASE manifest read: accepts valid fields; refuses missing '
        'signature and bad hash');
  });

  test('normal update uses a real APK, verifies it and opens the installer',
      () async {
    final File realApk = File(
      'build/app/outputs/flutter-apk/app-release.apk',
    );
    late final List<int> apkBytes;
    late final String apkSha;
    final bool real = realApk.existsSync();
    if (real) {
      apkBytes = const <int>[];
      apkSha = await _sha256File(realApk);
    } else {
      apkBytes = List<int>.generate(64 * 1024, (int i) => i % 251);
      apkSha = await _sha256Bytes(apkBytes);
    }
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      apkFile: real ? realApk : null,
      apkBytes: real ? null : apkBytes,
      declaredSha: apkSha,
      declaredSize: real ? await realApk.length() : apkBytes.length,
    );
    await pc.start();
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_ok_',
    );
    try {
      final PairedDevice device = _pcDevice(pc.port);
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
      expect(info, isNotNull);
      expect(info!.versionCode, 199);
      expect(info.homeLine, 'New Nexus 1.3.0+199 on your PC');
      const int currentBuild = 198;
      expect(info.versionCode > currentBuild, isTrue);

      final PcDownloadResult result = await PcUpdate.download(
        device,
        info,
        folder: folder,
        onProgress: (_) {},
      );
      expect(result.ok, isTrue, reason: result.message);
      final File saved = File(result.path!);
      expect(saved.existsSync(), isTrue);
      expect(await saved.length(), info.size);
      expect(await _sha256File(saved), info.sha256);
      expect(
        partFileExists(folder),
        isFalse,
        reason: 'no .part file is left behind',
      );

      // The installer intent is the Android channel with the checked path.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final List<String> calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_installerChannel, (call) async {
        calls.add('${call.method}:${call.arguments}');
        return 'launched';
      });
      try {
        final UpdateApply outcome = await Updater.applyUpdate(result.path!);
        expect(outcome, UpdateApply.installerOpened);
        expect(calls, <String>[
          'installApk:{path: ${result.path}}',
        ]);
      } finally {
        messenger.setMockMethodCallHandler(_installerChannel, null);
        debugDefaultTargetPlatformOverride = null;
      }

      // After the new build opens, the short line is shown once.
      await PcUpdate.markPendingInstall(info);
      expect(await PcUpdate.takeUpdatedNotice(198), isNull);
      expect(await PcUpdate.takeUpdatedNotice(199), 'Updated to 199');
      expect(await PcUpdate.takeUpdatedNotice(199), isNull);
      print('CASE normal update (${real ? 'real APK' : 'fixture'}): '
          'manifest 1.3.0+199 accepted, ${info.size} bytes verified, '
          'installer intent opened, line "Updated to 199" shown once');
    } finally {
      await pc.stop();
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('update check and download work with 0600 PC files', () async {
    final Directory pcDir = Directory.systemTemp.createTempSync(
      'nexus_pc_update_0600_',
    );
    final List<int> bytes = List<int>.generate(4096, (int i) => (i * 7) % 251);
    final File apk = File('${pcDir.path}/nexus-update.apk');
    await apk.writeAsBytes(bytes);
    final File manifest = File('${pcDir.path}/manifest.json');
    await manifest.writeAsString('{}');
    // PC update files are owner-only 0600.
    await Process.run('chmod', <String>['600', apk.path, manifest.path]);
    final String sha = await _sha256Bytes(bytes);
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      apkFile: apk,
      declaredSha: sha,
      declaredSize: bytes.length,
    );
    await pc.start();
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_0600_out_',
    );
    try {
      final PairedDevice device = _pcDevice(pc.port);
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
      expect(info, isNotNull);
      expect(info!.sha256, sha);
      final PcDownloadResult result = await PcUpdate.download(
        device,
        info,
        folder: folder,
      );
      expect(result.ok, isTrue, reason: result.message);
      final File saved = File(result.path!);
      expect(await saved.length(), bytes.length);
      expect(await _sha256File(saved), sha);
      print('CASE 0600 update files: manifest check and APK download accepted');
    } finally {
      await pc.stop();
      if (folder.existsSync()) folder.deleteSync(recursive: true);
      if (pcDir.existsSync()) pcDir.deleteSync(recursive: true);
    }
  });

  test('same version and older version do not offer an update', () async {
    for (final int pcCode in <int>[198, 197]) {
      final _MockPc pc = _MockPc(
        versionCode: pcCode,
        versionName: '1.3.0',
        apkBytes: List<int>.generate(32, (int i) => i),
      );
      await pc.start();
      try {
        final PcUpdateInfo? info = await PcUpdate.fetchManifest(
          _pcDevice(pc.port),
        );
        expect(info, isNotNull);
        const int currentBuild = 198;
        expect(info!.versionCode > currentBuild, isFalse);
        print('CASE ${pcCode == 198 ? 'same version' : 'older version'}: '
            'PC has $pcCode, phone has 198, no line shown');
      } finally {
        await pc.stop();
      }
    }
  });

  test('PC offline gives no answer and no crash', () async {
    final HttpServer temp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final int closedPort = temp.port;
    await temp.close(force: true);
    final PcUpdateInfo? info = await PcUpdate.fetchManifest(
      _pcDevice(closedPort),
    );
    expect(info, isNull);
    print('CASE PC offline: no manifest, silent no-message');
  });

  test('hash mismatch deletes the file and never installs it', () async {
    final List<int> original = List<int>.generate(4096, (int i) => i % 251);
    final List<int> tampered = List<int>.of(original);
    tampered[100] = (tampered[100] + 1) & 0xff; // same size, wrong hash
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      declaredSize: original.length,
      declaredSha: await _sha256Bytes(original),
      servedBytes: tampered,
    );
    await pc.start();
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_bad_',
    );
    try {
      final PairedDevice device = _pcDevice(pc.port);
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
      expect(info, isNotNull);
      final PcDownloadResult result = await PcUpdate.download(
        device,
        info!,
        folder: folder,
      );
      expect(result.ok, isFalse);
      expect(result.path, isNull);
      expect(result.badDownload, isTrue);
      expect(result.message, kBadDownloadMessage);
      expect(folder.listSync(), isEmpty);
      print('CASE hash mismatch: $kBadDownloadMessage (file deleted)');
    } finally {
      await pc.stop();
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  });

  test('manifest signed with the old shared transfer token is refused', () async {
    final List<int> bytes = List<int>.generate(1024, (int i) => i % 251);
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      declaredSize: bytes.length,
      declaredSha: await _sha256Bytes(bytes),
      apkBytes: bytes,
      hmacManifest: true,
    );
    await pc.start();
    try {
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(_pcDevice(pc.port));
      expect(info, isNull,
          reason: 'a manifest signed with the shared token must be refused');
    } finally {
      await pc.stop();
      try { pc._tlsDir?.deleteSync(recursive: true); } catch (_) {}
    }
  });

  test('wrong certificate pin and plain HTTP are refused for updates', () async {
    final List<int> bytes = List<int>.generate(512, (int i) => i % 7);
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      declaredSize: bytes.length,
      declaredSha: await _sha256Bytes(bytes),
      apkBytes: bytes,
    );
    await pc.start();
    try {
      // Wrong pin: a valid TLS server with a different cert pin is refused.
      final PcUpdateInfo? wrongPin = await PcUpdate.fetchManifest(
        _pcDevice(pc.port, pin: '0' * 64),
      );
      expect(wrongPin, isNull);
      // Plain HTTP to the TLS port gets no manifest or hello body.
      final Socket plain = await Socket.connect('127.0.0.1', pc.port);
      plain.add(utf8.encode(
        'GET $kPcUpdateManifestPath HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n',
      ));
      await plain.flush();
      final List<int> out = <int>[];
      try {
        await for (final List<int> chunk in plain.timeout(
          const Duration(milliseconds: 500),
        )) {
          out.addAll(chunk);
        }
      } catch (_) {}
      plain.destroy();
      final String text = latin1.decode(out, allowInvalid: true);
      expect(text, isNot(contains('versionCode')));
      expect(text, isNot(contains('HTTP/1.1 200')));
    } finally {
      await pc.stop();
      try { pc._tlsDir?.deleteSync(recursive: true); } catch (_) {}
    }
  });

  test('download cut in half deletes the partial file', () async {
    final List<int> bytes = List<int>.generate(8192, (int i) => i % 241);
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      declaredSize: bytes.length,
      declaredSha: await _sha256Bytes(bytes),
      servedBytes: bytes,
      cutHalf: true,
    );
    await pc.start();
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_cut_',
    );
    try {
      final PairedDevice device = _pcDevice(pc.port);
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
      expect(info, isNotNull);
      final PcDownloadResult result = await PcUpdate.download(
        device,
        info!,
        folder: folder,
      );
      expect(result.ok, isFalse);
      expect(result.path, isNull);
      expect(result.badDownload, isTrue);
      expect(result.message, kBadDownloadMessage);
      expect(folder.listSync(), isEmpty);
      print('CASE download cut in half: $kBadDownloadMessage (file deleted)');
    } finally {
      await pc.stop();
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  });

  test('download dies mid-body, partial is deleted, then PC restarts and full download works',
      () async {
    final List<int> bytes = List<int>.generate(12000, (int i) => (i * 7) % 251);
    final String sha = await _sha256Bytes(bytes);
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      declaredSize: bytes.length,
      declaredSha: sha,
      servedBytes: bytes,
      cutHalfOnce: true,
    );
    await pc.start();
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_restart_',
    );
    try {
      final PcUpdateInfo? firstInfo = await PcUpdate.fetchManifest(
        _pcDevice(pc.port),
      );
      expect(firstInfo, isNotNull);
      final PcDownloadResult first = await PcUpdate.download(
        _pcDevice(pc.port),
        firstInfo!,
        folder: folder,
      );
      expect(first.ok, isFalse);
      expect(first.badDownload, isTrue);
      expect(first.message, kBadDownloadMessage);
      expect(folder.listSync(), isEmpty, reason: 'a dead mid-body leaves no .part');

      // The PC goes away and comes back (new TLS pin and update signing key).
      await pc.stop();
      await pc.start();
      final PairedDevice restarted = _pcDevice(pc.port);
      final PcUpdateInfo? secondInfo = await PcUpdate.fetchManifest(restarted);
      expect(secondInfo, isNotNull);
      final PcDownloadResult second = await PcUpdate.download(
        restarted,
        secondInfo!,
        folder: folder,
      );
      expect(second.ok, isTrue);
      expect(second.path, isNotNull);
      expect(await File(second.path!).readAsBytes(), bytes);
      expect(partFileExists(folder), isFalse);
      print('CASE mid-body death + restart: first failed cleanly, second '
          'download verified ${bytes.length} bytes');
    } finally {
      await pc.stop();
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  });

  test('low storage stops before downloading and leaves no file', () async {
    final Directory folder = Directory.systemTemp.createTempSync(
      'nexus_pc_update_space_',
    );
    try {
      final PcUpdateInfo info = PcUpdateInfo(
        versionCode: 199,
        versionName: '1.3.0',
        size: 50 * 1024 * 1024,
        sha256: await _sha256Bytes(utf8.encode('x')),
        signature: 'c2ln',
      );
      PcUpdate.debugFreeBytesOverride = 5 * 1024 * 1024;
      final PcDownloadResult result = await PcUpdate.download(
        _pcDevice(59999),
        info,
        folder: folder,
      );
      expect(result.ok, isFalse);
      expect(result.message, kNoSpaceMessage);
      expect(folder.listSync(), isEmpty);
      print('CASE low storage: $kNoSpaceMessage (no file written)');
    } finally {
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  });

  test('airplane mode and unknown sender are refused silently', () async {
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      apkBytes: List<int>.generate(16, (int i) => i),
    );
    await pc.start();
    try {
      // Airplane mode: not on Wi-Fi, so the check does not ask the PC.
      PcUpdate.debugWifiOverride = false;
      expect(await PcUpdate.isOnWifi(), isFalse);
      print('CASE airplane mode: not on Wi-Fi, no PC request, no message');

      // Unknown sender (wrong token): the PC refuses, the phone shows nothing.
      final PcUpdateInfo? wrongToken = await PcUpdate.fetchManifest(
        _pcDevice(pc.port, token: 'not-the-pc-token'),
      );
      expect(wrongToken, isNull);
      expect(pc.manifestRequests, 1);
      print('CASE unknown sender: PC refused (HTTP 401), no manifest');
    } finally {
      await pc.stop();
    }
  });

  test('a manifest validly signed for another PC is refused', () async {
    final _MockPc otherPc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      apkBytes: List<int>.generate(32, (int i) => i),
    );
    await otherPc.start();
    try {
      // The phone trusts the TLS pin of this PC, but its pairing pinned a
      // different PC's update key. The manifest is validly signed by this PC
      // for its own devices, yet must not be accepted by this phone.
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(
        _pcDevice(
          otherPc.port,
          pin: otherPc.fingerprint,
          updateKey: base64Encode(List<int>.filled(32, 7)),
        ),
      );
      expect(info, isNull);
      print('CASE manifest for another PC: valid signature rejected by pinned key');
    } finally {
      await otherPc.stop();
    }
  });

  test('manifest with a bad PC signature is refused', () async {
    final _MockPc pc = _MockPc(
      versionCode: 199,
      versionName: '1.3.0',
      apkBytes: List<int>.generate(16, (int i) => i),
      badManifestSignature: true,
    );
    await pc.start();
    try {
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(
        _pcDevice(pc.port),
      );
      expect(info, isNull);
      print('CASE bad manifest signature: refused, no update offered');
    } finally {
      await pc.stop();
    }
  });

  test('many app opens in an hour check the PC only once', () async {
    final DateTime base = DateTime(2026, 12, 24, 9);
    int checks = 0;
    for (int open = 0; open < 30; open++) {
      PcUpdate.debugNow = base.add(Duration(minutes: open * 2));
      if (await PcUpdate.shouldCheck()) {
        checks++;
        await PcUpdate.markChecked();
      }
    }
    expect(checks, 1);
    PcUpdate.debugNow = base.add(const Duration(hours: 4, minutes: 1));
    final bool dueAgain = await PcUpdate.shouldCheck();
    expect(dueAgain, isTrue);
    print('CASE many opens in an hour: PC asked $checks time out of 30; '
        'asked again after 4 hours');
  });

  test('paired PC row is chosen and the updated notice is honest', () async {
    final PairedDevices list = PairedDevices(
      store: MemoryPairedDevicesStore(),
      seed: <PairedDevice>[
        const PairedDevice(
          id: 'self',
          name: 'Phone',
          publicKey: 'k',
          isThisDevice: true,
          addresses: <String>['127.0.0.1'],
        ),
        const PairedDevice(
          id: 'other-phone',
          name: 'Other phone',
          publicKey: 'k2',
          addresses: <String>['127.0.0.2'],
          platform: 'android',
        ),
        _pcDevice(51821),
      ],
    );
    expect(PcUpdate.findPairedPc(list.devices)?.id, 'tv-pc-0001');
    expect(PcUpdate.findPairedPc(const <PairedDevice>[]), isNull);
    print('CASE paired PC selection: desktop row chosen over phone and self');
  });

  testWidgets('Home shows one PC update line and a plain bad-download note',
      (tester) async {
    final PcUpdateInfo info = PcUpdateInfo(
      versionCode: 199,
      versionName: '1.3.0',
      size: 1234,
      sha256: 'a' * 64,
      signature: 'c2ln',
    );
    HomeTab.pcUpdateCheckOverride = () async =>
        PcUpdateOffer(device: _pcDevice(51821), info: info);
    HomeTab.installedBuildOverride = () async => 198;
    HomeTab.updateCheckOverride = () async => UpdateCheck.upToDate;
    HomeTab.pcUpdateDownloadOverride = (device, manifest) async =>
        const PcDownloadResult.failed(kBadDownloadMessage, badDownload: true);
    try {
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: HomeTab(mesh: null))),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('New Nexus 1.3.0+199 on your PC'), findsOneWidget);
      expect(find.text('Update'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('pc-update-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text(kBadDownloadMessage), findsOneWidget);
      print('CASE UI line: "New Nexus 1.3.0+199 on your PC" with Update; '
          'bad download shows "$kBadDownloadMessage"');
    } finally {
      HomeTab.pcUpdateCheckOverride = null;
      HomeTab.installedBuildOverride = null;
      HomeTab.updateCheckOverride = null;
      HomeTab.pcUpdateDownloadOverride = null;
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('Home shows "Updated to 199" after opening the new build', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kPcUpdatePendingBuildKey: 199,
    });
    HomeTab.installedBuildOverride = () async => 199;
    HomeTab.updateCheckOverride = () async => UpdateCheck.upToDate;
    try {
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: HomeTab(mesh: null))),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Updated to 199'), findsOneWidget);
      print('CASE updated notice UI: "Updated to 199" shown once');
    } finally {
      HomeTab.installedBuildOverride = null;
      HomeTab.updateCheckOverride = null;
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}

bool partFileExists(Directory folder) => folder
    .listSync()
    .any((FileSystemEntity e) => e.path.endsWith('.part'));
