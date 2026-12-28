// Phone updates from the paired PC over the existing local pairing link.
//
// The PC app keeps the newest release APK and a small manifest in its update
// folder. When Nexus opens on Wi-Fi it asks the paired PC for the manifest,
// compares the version code with the installed build, and offers one short
// line when the PC has a newer build.
//
// The request is signed with the pairing token the phone already holds. The
// PC refuses any sender that is not a paired, verified device. The manifest
// answer is signed by the PC's transfer token, and the APK bytes must match
// the signed sha256 before Nexus hands them to Android's installer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, TargetPlatform, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;
import 'package:shared_preferences/shared_preferences.dart';

import 'link_tls.dart';
import 'version.dart' show installedAppBuildNumber;
import 'pair_invite.dart' show PairIdentity;
import 'paired_devices.dart' show PairedDevice, PairedDevices;
import '../mesh/mesh_service.dart' as mesh_service;

/// Paths the PC app answers for the phone update link.
const String kPcUpdateManifestPath = '/nexus/update/manifest';
const String kPcUpdateApkPath = '/nexus/update/apk';

/// Ports the PC file link may answer on (same ladder as `FileTransferService`).
const int kPcUpdatePort = 51821;
const int kPcUpdateLegacyPort = 51820;

/// At most one PC update question in this window, even across many app opens.
const Duration kPcUpdateCheckInterval = Duration(hours: 4);

/// SharedPreferences keys on the phone.
const String kPcUpdateLastCheckKey = 'nexus.update.pc_last_check';
const String kPcUpdatePendingBuildKey = 'nexus.update.pending_build';

/// Plain sentence shown when the downloaded file fails its size or hash check.
const String kBadDownloadMessage =
    'The download was bad. The file was deleted and was not installed.';

/// Plain sentence shown when the phone has too little free space.
const String kNoSpaceMessage = 'Not enough free space on this phone.';

/// Plain sentence shown when the PC cannot be reached.
const String kPcUpdateOfflineMessage =
    'Your PC is not reachable. Check that Nexus is open on the PC.';

const MethodChannel _updateChannel = MethodChannel('dev.nexus.nexus/update');

/// Small manifest read from the PC, plus the PC's signature over its fields.
class PcUpdateInfo {
  const PcUpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.size,
    required this.sha256,
    required this.signature,
  });

  final int versionCode;
  final String versionName;
  final int size;
  final String sha256;
  final String signature;

  /// The full version label, for example `1.3.0+199`.
  String get label =>
      versionName.contains('+') ? versionName : '$versionName+$versionCode';

  /// The exact bytes the PC's manifest signature covers.
  String get manifestPayload =>
      'nexus/update/v1|$versionCode|$versionName|$size|$sha256';

  /// Reads a manifest JSON object. With [requireSignature] false the four
  /// fields are still checked (for a disk manifest); a network answer must
  /// carry the signature too.
  static PcUpdateInfo? fromJson(Object? raw, {bool requireSignature = true}) {
    if (raw is! Map) return null;
    final Object? code = raw['versionCode'];
    final Object? name = raw['versionName'];
    final Object? size = raw['size'];
    final Object? sha = raw['sha256'];
    final Object? sig = raw['signature'];
    if (code is! int || code <= 0) return null;
    if (name is! String || name.trim().isEmpty) return null;
    final String versionName = name.trim();
    if (versionName.length > 80 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(versionName)) {
      return null;
    }
    if (size is! int || size <= 0) return null;
    if (sha is! String || !_isSha256(sha.trim().toLowerCase())) return null;
    // Product/package binding: a validly signed manifest for another product is
    // not an update for Nexus.
    final Object? product = raw['product'];
    if (product != null && (product is! String || product != 'nexus')) {
      return null;
    }
    final Object? package = raw['package'];
    if (package != null &&
        (package is! String ||
            !const <String>['dev.nexus.nexus', 'nexus'].contains(package))) {
      return null;
    }
    // Version name must be a clean dotted 2-3 part numeric version. Build
    // metadata and 4-part forms are refused because another comparator treats
    // them as equal to the same version.
    final RegExp versionPattern = RegExp(r'^\d+(?:\.\d+){1,2}$');
    if (!versionPattern.hasMatch(versionName)) return null;
    // A huge or duplicate entry list is not part of this format; refuse it.
    final Object? entries = raw['entries'];
    if (entries != null) {
      if (entries is! List || entries.length > 64) return null;
      final Set<String> seen = <String>{};
      for (final Object? e in entries) {
        final Object? p = e is Map ? e['path'] : null;
        if (p is! String || p.trim().isEmpty || !seen.add(p.trim())) {
          return null;
        }
      }
    }
    final String signature = sig is String ? sig.trim() : '';
    if (requireSignature && signature.isEmpty) return null;
    return PcUpdateInfo(
      versionCode: code,
      versionName: versionName,
      size: size,
      sha256: sha.trim().toLowerCase(),
      signature: signature,
    );
  }

  Map<String, Object?> toJson({bool includeSignature = true}) =>
      <String, Object?>{
        'versionCode': versionCode,
        'versionName': versionName,
        'size': size,
        'sha256': sha256,
        if (includeSignature) 'signature': signature,
      };

  /// The one short line the Home screen shows.
  String get homeLine => 'New Nexus $label on your PC';

  /// Plain byte size for the update prompt, for example `339 MB`.
  String get sizeLabel {
    final double mb = size / (1024 * 1024);
    if (mb >= 10) return '${mb.round()} MB';
    if (mb >= 1) return '${mb.toStringAsFixed(1)} MB';
    final double kb = size / 1024;
    if (kb >= 1) return '${kb.round()} KB';
    return '$size bytes';
  }

  /// The short line under the Home prompt: size and where it comes from.
  String get homeDetail => '$sizeLabel from your PC';
}

/// A newer build offered by one paired PC.
class PcUpdateOffer {
  const PcUpdateOffer({required this.device, required this.info});

  final PairedDevice device;
  final PcUpdateInfo info;
}

class PcDownloadResult {
  const PcDownloadResult._({
    required this.ok,
    required this.message,
    this.path,
    this.badDownload = false,
  });

  const PcDownloadResult.ok(String path)
    : this._(ok: true, message: '', path: path);

  const PcDownloadResult.failed(String message, {bool badDownload = false})
    : this._(ok: false, message: message, badDownload: badDownload);

  final bool ok;
  final String message;
  final String? path;

  /// True when the file was deleted because its size or hash was wrong.
  final bool badDownload;
}

bool _isSha256(String value) =>
    value.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

/// The phone half of PC-to-phone self update. All platform and network details
/// are here so the rules can be tested against a mock PC on loopback.
abstract final class PcUpdate {
  /// Set by tests only.
  @visibleForTesting
  static DateTime? debugNow;

  /// Set by tests only: true = Wi-Fi, false = mobile/airplane mode, null =
  /// ask the Android channel.
  @visibleForTesting
  static bool? debugWifiOverride;

  /// Set by tests only: free bytes for the low-storage case.
  @visibleForTesting
  static int? debugFreeBytesOverride;

  /// Set by tests only: the build number this app compares against. Null reads
  /// the installed package on a device (0 in unit tests without a plugin).
  @visibleForTesting
  static int? debugInstalledBuild;

  /// Set by tests only: replace the idle/total body timeout. A real update
  /// allows 30 s between chunks and 15 minutes overall.
  @visibleForTesting
  static Duration? debugDownloadTimeout;

  /// Set by tests only: override only the overall wall-clock deadline, so a
  /// short test can keep the real idle rule apart from the total limit.
  @visibleForTesting
  static Duration? debugDownloadTotalTimeout;

  /// One update download at a time across the whole process, so two installer
  /// starts cannot race on the same `.part` and target files.
  static bool _downloadInFlight = false;

  static Future<int> _currentBuild() async =>
      debugInstalledBuild ?? await installedAppBuildNumber();

  /// Whether the phone currently has a Wi-Fi transport. False when the
  /// platform does not answer (or in a plain test), so no request is made.
  static Future<bool> isOnWifi() async {
    final bool? forced = debugWifiOverride;
    if (forced != null) return forced;
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _updateChannel.invokeMethod<bool>('isOnWifi') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Free bytes on the app's own storage, or null when it cannot be read.
  static Future<int?> freeStorageBytes() async {
    final int? forced = debugFreeBytesOverride;
    if (forced != null) return forced;
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      return await _updateChannel.invokeMethod<int>('freeBytes');
    } catch (_) {
      return null;
    }
  }

  /// True when enough time has passed since the last PC check. The check is
  /// attempted at most once per [kPcUpdateCheckInterval], however often the
  /// app opens.
  static Future<bool> shouldCheck({DateTime? now}) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final int last = prefs.getInt(kPcUpdateLastCheckKey) ?? 0;
      if (last <= 0) return true;
      final DateTime current = now ?? debugNow ?? DateTime.now();
      return current.millisecondsSinceEpoch - last >=
          kPcUpdateCheckInterval.inMilliseconds;
    } catch (_) {
      return true;
    }
  }

  /// Remembers that a PC check was attempted now.
  static Future<void> markChecked({DateTime? now}) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final DateTime current = now ?? debugNow ?? DateTime.now();
      await prefs.setInt(kPcUpdateLastCheckKey, current.millisecondsSinceEpoch);
    } catch (_) {
      // A missing preference plugin is not worse than one extra check.
    }
  }

  /// The paired PC row to ask, or null when no PC is paired.
  static PairedDevice? findPairedPc([List<PairedDevice>? devices]) {
    final List<PairedDevice> list = devices ?? PairedDevices.instance.devices;
    PairedDevice? fallback;
    for (final PairedDevice device in list) {
      if (device.isThisDevice) continue;
      if (device.addresses.every((String a) => a.trim().isEmpty)) continue;
      final String platform = device.platform.trim().toLowerCase();
      if (platform == 'linux' || platform == 'windows' || platform == 'macos') {
        return device;
      }
      fallback ??= device;
    }
    return fallback;
  }

  /// Finds the PC to ask, preferring a shell row that carries a transfer
  /// token and otherwise the mesh pairing row (whose `transferToken` comes
  /// from the PC's `pair-accept` reply).
  static PairedDevice? findPairedPcFor({
    List<PairedDevice>? devices,
    mesh_service.MeshService? mesh,
  }) {
    final PairedDevice? shell = findPairedPc(devices);
    // A shell row from a scanned QR has the pairing code but not the mesh's
    // TLS pin or update signing key. That is not enough to trust the PC, so
    // only use it when it already carries both pinned values (or there is no
    // mesh row to ask); the mesh pairing row learns both during pairing.
    if (shell != null &&
        shell.code.trim().isNotEmpty &&
        shell.linkCertFingerprint.trim().isNotEmpty &&
        shell.updatePublicKey.trim().isNotEmpty) {
      return shell;
    }
    if (mesh != null) {
      PairedDevice? fallback;
      for (final mesh_service.PairedDevice peer in mesh.pairedDevices) {
        final String token = peer.transferToken.trim().isNotEmpty
            ? peer.transferToken.trim()
            : peer.pairingSecret.trim();
        if (token.isEmpty) continue;
        final List<String> addresses = peer.addresses.isNotEmpty
            ? peer.addresses
            : <String>[peer.address];
        final PairedDevice row = PairedDevice(
          id: peer.id,
          name: peer.name,
          publicKey: '',
          addresses: addresses,
          port: peer.port,
          code: token,
          platform: peer.platform,
          linkCertFingerprint: peer.linkCertFingerprint,
          updatePublicKey: peer.updatePublicKey,
        );
        final String platform = peer.platform.trim().toLowerCase();
        if (platform == 'linux' ||
            platform == 'windows' ||
            platform == 'macos') {
          return row;
        }
        fallback ??= row;
      }
      if (fallback != null) return fallback;
    }
    return shell;
  }

  /// Asks [device] for its manifest. Returns null when the PC is unreachable,
  /// refuses the request, or the manifest signature does not verify.
  static Future<PcUpdateInfo?> fetchManifest(
    PairedDevice device, {
    String? controlKey,
  }) async {
    await cleanupPartialDownloads();
    final String derived = (controlKey ?? '').trim();
    final String key = derived.isNotEmpty ? derived : device.code.trim();
    if (key.isEmpty) {
      debugPrint('NEXUS update: paired device has no transfer token');
      return null;
    }
    final String updateKey = device.updatePublicKey.trim();
    if (updateKey.isEmpty) {
      debugPrint('NEXUS update: pairing has no pinned update signing key');
      return null;
    }
    final String? address = _addressOf(device);
    if (address == null) return null;
    final PairIdentity me = PairIdentity.current;
    for (final int port in _candidatePorts(device)) {
      final HttpClient client = LinkTls.pinnedClient(
        device.linkCertFingerprint,
      );
      try {
        final HttpClientRequest request = await client
            .getUrl(
              Uri(
                scheme: LinkTls.scheme,
                host: address,
                port: port,
                path: kPcUpdateManifestPath,
              ),
            )
            .timeout(const Duration(seconds: 3));
        final Map<String, String> headers = await _signedHeaders(
          key: key,
          senderId: me.id,
          senderName: me.name,
          action: 'update_manifest',
        );
        headers.forEach(request.headers.set);
        request.followRedirects = false;
        final HttpClientResponse response = await request.close().timeout(
          const Duration(seconds: 3),
        );
        if (response.contentLength > 64 * 1024) {
          await _discardResponse(response);
          debugPrint('NEXUS update: manifest is too large');
          return null;
        }
        final String? manifestEncoding =
            response.headers.value(HttpHeaders.contentEncodingHeader);
        if (manifestEncoding != null &&
            manifestEncoding.trim().toLowerCase() != 'identity') {
          await _discardResponse(response);
          debugPrint('NEXUS update: encoded manifest response refused');
          return null;
        }
        if (response.headers.value(HttpHeaders.contentRangeHeader) != null) {
          await _discardResponse(response);
          debugPrint('NEXUS update: manifest used a range response — refused');
          return null;
        }
        final List<int> manifestBytes = <int>[];
        final Stopwatch manifestClock = Stopwatch()..start();
        final StreamIterator<List<int>> manifestStream =
            StreamIterator<List<int>>(response);
        try {
          while (true) {
            final Duration remaining =
                const Duration(seconds: 10) - manifestClock.elapsed;
            if (remaining <= Duration.zero) {
              throw TimeoutException('manifest took too long');
            }
            final Duration wait = remaining < const Duration(seconds: 3)
                ? remaining
                : const Duration(seconds: 3);
            final bool more = await manifestStream.moveNext().timeout(wait);
            if (!more) break;
            if (manifestClock.elapsed > const Duration(seconds: 10)) {
              throw TimeoutException('manifest took too long');
            }
            manifestBytes.addAll(manifestStream.current);
            if (manifestBytes.length > 64 * 1024) {
              debugPrint('NEXUS update: manifest is too large');
              return null;
            }
          }
        } finally {
          try {
            await manifestStream.cancel();
          } catch (_) {}
        }
        final String body = utf8.decode(manifestBytes, allowMalformed: false);
        if (response.statusCode != HttpStatus.ok) {
          debugPrint(
            'NEXUS update: manifest refused (HTTP ${response.statusCode})',
          );
          return null;
        }
        if (_hasDuplicateJsonKeys(body)) {
          debugPrint('NEXUS update: manifest has duplicate keys');
          return null;
        }
        Object? decoded;
        try {
          decoded = jsonDecode(body);
        } catch (_) {
          return null;
        }
        final PcUpdateInfo? info = PcUpdateInfo.fromJson(decoded);
        if (info == null) {
          debugPrint('NEXUS update: manifest is not valid');
          return null;
        }
        if (response.headers.value(HttpHeaders.contentRangeHeader) != null) {
          debugPrint('NEXUS update: manifest used a range response — refused');
          return null;
        }
        // The manifest is signed with the dedicated Ed25519 update key whose
        // public half was pinned at pairing. A manifest signed with the old
        // shared transfer token (HMAC) fails this check and is refused.
        final bool valid = await _verifyUpdateSignature(
          updateKey,
          info.manifestPayload,
          info.signature,
        );
        if (!valid) {
          debugPrint(
            'NEXUS update: manifest signature is not from the pinned key',
          );
          return null;
        }
        // A correctly signed manifest is still refused unless it is strictly
        // newer than this build: rollback and same-version replacement are
        // never offered, even to the installer.
        final int current = await _currentBuild();
        if (info.versionCode <= current) {
          debugPrint(
            'NEXUS update: manifest ${info.versionCode} is not newer than '
            'build $current — refused',
          );
          return null;
        }
        return info;
      } catch (_) {
        // Try the other port, then report unreachable as no answer.
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// Downloads the APK from [device] into the app's own folder, checks its
  /// size and signed sha256, and returns the checked path. A failed check
  /// deletes the file and never returns a path. Only one download may run at
  /// a time; a second concurrent start is refused without touching files.
  static Future<PcDownloadResult> download(
    PairedDevice device,
    PcUpdateInfo info, {
    String? controlKey,
    Directory? folder,
    void Function(double progress)? onProgress,
    Future<int?> Function()? freeBytes,
  }) async {
    if (_downloadInFlight) {
      return const PcDownloadResult.failed(
        'An update download is already running. Wait for it to finish.',
      );
    }
    _downloadInFlight = true;
    try {
      return await _download(
        device,
        info,
        controlKey: controlKey,
        folder: folder,
        onProgress: onProgress,
        freeBytes: freeBytes,
      );
    } finally {
      _downloadInFlight = false;
    }
  }

  static Future<PcDownloadResult> _download(
    PairedDevice device,
    PcUpdateInfo info, {
    String? controlKey,
    Directory? folder,
    void Function(double progress)? onProgress,
    Future<int?> Function()? freeBytes,
  }) async {
    final String derived = (controlKey ?? '').trim();
    final String key = derived.isNotEmpty ? derived : device.code.trim();
    if (key.isEmpty) {
      return const PcDownloadResult.failed(
        'This pairing cannot verify the PC. Pair the PC again.',
      );
    }
    final String? address = _addressOf(device);
    if (address == null) {
      return const PcDownloadResult.failed(kPcUpdateOfflineMessage);
    }
    // Defense in depth: the UI checks the version too, but the download
    // itself must never fetch a rollback or a same-version replacement.
    final int current = await _currentBuild();
    if (info.versionCode <= current) {
      debugPrint(
        'NEXUS update: refused download of ${info.versionCode}, '
        'not newer than build $current',
      );
      return const PcDownloadResult.failed('Nexus is already up to date.');
    }
    final int? free = await (freeBytes ?? freeStorageBytes)();
    if (free != null && free < info.size + 1024 * 1024) {
      return const PcDownloadResult.failed(kNoSpaceMessage);
    }
    // A caller can hand download() an info object that did not come from
    // fetchManifest(). Verify the pinned update key signs it too, so a forged
    // or swapped manifest cannot make the phone fetch bytes under the
    // attacker's hash.
    final String updateKey = device.updatePublicKey.trim();
    if (updateKey.isEmpty ||
        info.signature.trim().isEmpty ||
        !await _verifyUpdateSignature(
          updateKey,
          info.manifestPayload,
          info.signature,
        )) {
      debugPrint('NEXUS update: download refused unsigned manifest');
      return const PcDownloadResult.failed(
        'The update could not be verified. Ask your PC to check the update.',
      );
    }
    Directory targetDir;
    try {
      targetDir =
          folder ??
          Directory(
            '${(await getApplicationDocumentsDirectory()).path}'
            '${Platform.pathSeparator}updates',
          );
      await targetDir.create(recursive: true);
    } catch (_) {
      return const PcDownloadResult.failed(kNoSpaceMessage);
    }
    final File part = File(
      '${targetDir.path}${Platform.pathSeparator}nexus-update.apk.part',
    );
    final File target = File(
      '${targetDir.path}${Platform.pathSeparator}nexus-update.apk',
    );
    final FileSystemEntityType partType = await FileSystemEntity.type(
      part.path,
      followLinks: false,
    );
    if (partType == FileSystemEntityType.link) {
      debugPrint('NEXUS update: .part is a symlink, refused');
      return const PcDownloadResult.failed(kBadDownloadMessage, badDownload: true);
    }
    if (partType != FileSystemEntityType.notFound &&
        partType != FileSystemEntityType.file) {
      debugPrint('NEXUS update: .part is not a regular file, refused');
      return const PcDownloadResult.failed(kBadDownloadMessage, badDownload: true);
    }
    if (partType == FileSystemEntityType.file) {
      debugPrint('NEXUS update: removing crashed .part');
    }
    final FileSystemEntityType targetType = await FileSystemEntity.type(
      target.path,
      followLinks: false,
    );
    if (targetType != FileSystemEntityType.notFound &&
        targetType != FileSystemEntityType.file) {
      debugPrint('NEXUS update: target is a symlink or special file, refused');
      return const PcDownloadResult.failed(kBadDownloadMessage, badDownload: true);
    }
    await _deleteQuietly(part);
    final PairIdentity me = PairIdentity.current;
    String? refusal;
    for (final int port in _candidatePorts(device)) {
      final HttpClient client = LinkTls.pinnedClient(
        device.linkCertFingerprint,
      );
      IOSink? sink;
      HashSink? digest;
      bool responseStarted = false;
      try {
        final HttpClientRequest request = await client
            .getUrl(
              Uri(
                scheme: LinkTls.scheme,
                host: address,
                port: port,
                path: kPcUpdateApkPath,
              ),
            )
            .timeout(const Duration(seconds: 5));
        final Map<String, String> headers = await _signedHeaders(
          key: key,
          senderId: me.id,
          senderName: me.name,
          action: 'update_apk',
        );
        headers.forEach(request.headers.set);
        request.followRedirects = false;
        final HttpClientResponse response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        responseStarted = true;
        if (response.headers.value(HttpHeaders.contentRangeHeader) != null) {
          await _discardResponse(response);
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        final String? encoding =
            response.headers.value(HttpHeaders.contentEncodingHeader);
        if (encoding != null &&
            encoding.trim().toLowerCase() != 'identity') {
          await _discardResponse(response);
          debugPrint('NEXUS update: encoded APK response refused');
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        if (response.statusCode != HttpStatus.ok) {
          await _discardResponse(response);
          debugPrint(
            'NEXUS update: APK refused (HTTP ${response.statusCode}) on port '
            '$port',
          );
          refusal =
              'Your PC refused the update request (HTTP ${response.statusCode}).';
          continue;
        }
        if (response.contentLength >= 0 &&
            response.contentLength != info.size) {
          await _discardResponse(response);
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        // Exclusive create: a pre-placed .part file or symlink must never be
        // written through.
        part.createSync(exclusive: true);
        sink = part.openWrite();
        digest = Sha256().newHashSink();
        int received = 0;
        double shown = -1;
        final Duration idleTimeout =
            debugDownloadTimeout ?? const Duration(seconds: 30);
        final Duration totalTimeout =
            debugDownloadTotalTimeout ??
            debugDownloadTimeout ??
            const Duration(minutes: 15);
        final Stopwatch downloadClock = Stopwatch()..start();
        // The overall limit is a wall-clock deadline: every chunk gets only
        // the time left before it, so a slow trickle that beats the idle rule
        // still stops on time and a stall right at the deadline ends there.
        final StreamIterator<List<int>> body = StreamIterator<List<int>>(
          response,
        );
        try {
          while (true) {
            final Duration remaining = totalTimeout - downloadClock.elapsed;
            if (remaining <= Duration.zero) {
              throw TimeoutException('update download took too long');
            }
            final Duration wait = remaining < idleTimeout
                ? remaining
                : idleTimeout;
            final bool more = await body.moveNext().timeout(
              wait,
              onTimeout: () => throw TimeoutException(
                'update download idle or total timeout',
              ),
            );
            if (!more) break;
            if (downloadClock.elapsed > totalTimeout) {
              throw TimeoutException('update download took too long');
            }
            final List<int> chunk = body.current;
            received += chunk.length;
            if (received > info.size) {
              throw const FormatException('more bytes than the manifest size');
            }
            sink.add(chunk);
            digest.add(chunk);
            final double p = info.size <= 0
                ? 1
                : (received / info.size).clamp(0.0, 1.0);
            if (p - shown >= 0.01 || p >= 1) {
              shown = p;
              onProgress?.call(p);
            }
          }
        } finally {
          try {
            await body.cancel();
          } catch (_) {}
        }
        await sink.flush();
        await sink.close();
        sink = null;
        digest.close();
        final String actual = (await digest.hash()).bytes
            .map((int b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        digest = null;
        if (received != info.size || actual != info.sha256) {
          await _deleteQuietly(part);
          debugPrint(
            'NEXUS update: bad download '
            '(size $received/${info.size}, hash $actual != ${info.sha256})',
          );
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        if (!_isStrictRegularFileSync(part) ||
            !await _diskSha256(part).then(
              (String disk) => disk == info.sha256,
            )) {
          await _deleteQuietly(part);
          debugPrint('NEXUS update: .part changed on disk');
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        if (await target.exists()) await _deleteQuietly(target);
        await part.rename(target.path);
        if (!_isStrictRegularFileSync(target)) {
          await _deleteQuietly(target);
          debugPrint('NEXUS update: target changed after rename');
          return const PcDownloadResult.failed(
            kBadDownloadMessage,
            badDownload: true,
          );
        }
        onProgress?.call(1);
        debugPrint('NEXUS update: APK verified (${info.size} bytes)');
        return PcDownloadResult.ok(target.path);
      } on FileSystemException catch (error) {
        await _deleteQuietly(part);
        final String detail = '${error.message} ${error.osError?.message ?? ''}'
            .toLowerCase();
        final bool noSpace =
            detail.contains('no space') ||
            detail.contains('enospc') ||
            error.osError?.errorCode == 28;
        debugPrint('NEXUS update: write failed (${error.runtimeType})');
        return PcDownloadResult.failed(
          noSpace ? kNoSpaceMessage : kBadDownloadMessage,
          badDownload: !noSpace,
        );
      } catch (error) {
        await _deleteQuietly(part);
        if (!responseStarted) {
          // Wrong service on this port (the mesh port closes the connection),
          // or nothing listening: try the next port before giving up.
          debugPrint(
            'NEXUS update: download on port $port failed before response '
            '(${error.runtimeType})',
          );
          continue;
        }
        // A connection that drops mid-body lands here: the partial file is
        // deleted and the user sees the plain bad-download sentence.
        debugPrint('NEXUS update: download failed (${error.runtimeType})');
        return const PcDownloadResult.failed(
          kBadDownloadMessage,
          badDownload: true,
        );
      } finally {
        try {
          await sink?.close();
        } catch (_) {}
        try {
          digest?.close();
        } catch (_) {}
        client.close(force: true);
      }
    }
    if (refusal != null) return PcDownloadResult.failed(refusal);
    return const PcDownloadResult.failed(kPcUpdateOfflineMessage);
  }

  /// Removes a half-written APK left by a crash during an update download.
  /// Called before every manifest check and download; never throws.
  static Future<void> cleanupPartialDownloads({Directory? folder}) async {
    try {
      final Directory dir =
          folder ??
          Directory(
            '${(await getApplicationDocumentsDirectory()).path}'
            '${Platform.pathSeparator}updates',
          );
      if (!await dir.exists()) return;
      await for (final FileSystemEntity entity in dir.list()) {
        if (entity is! File) continue;
        final String name = entity.path.split(Platform.pathSeparator).last;
        if (name.endsWith('.part')) await _deleteQuietly(entity);
      }
    } catch (_) {
      // No update folder yet, or no platform channel in a unit test.
    }
  }

  /// Remembers the build the phone is about to install. The next launch on a
  /// build at or above it shows "Updated to 199" (that build number) once.
  static Future<void> markPendingInstall(PcUpdateInfo info) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setInt(kPcUpdatePendingBuildKey, info.versionCode);
    } catch (_) {
      // Without preferences the install still works, only the line is lost.
    }
  }

  /// The short line to show after the phone restarts on the new build, or
  /// null. It is consumed once.
  static Future<String?> takeUpdatedNotice(int currentBuild) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final int? pending = prefs.getInt(kPcUpdatePendingBuildKey);
      if (pending == null || pending <= 0) return null;
      if (currentBuild < pending) return null;
      await prefs.remove(kPcUpdatePendingBuildKey);
      return 'Updated to $pending';
    } catch (_) {
      return null;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Stops reading an unwanted response without draining an attacker-sized
  /// body into the connection. Cancelling closes the stream promptly.
  static Future<void> _discardResponse(HttpClientResponse response) async {
    try {
      await response.listen(null).cancel();
    } catch (_) {}
  }

  static String? _addressOf(PairedDevice device) {
    for (final String address in device.addresses) {
      final String trimmed = address.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }

  static List<int> _candidatePorts(PairedDevice device) {
    final List<int> ports = <int>[];
    void add(int port) {
      if (port > 0 && !ports.contains(port)) ports.add(port);
    }

    add(device.port);
    add(kPcUpdatePort);
    add(kPcUpdateLegacyPort);
    return ports;
  }

  static Future<bool> _verifyUpdateSignature(
    String publicKeyBase64,
    String payload,
    String signatureBase64,
  ) async {
    try {
      final List<int> pub = base64Decode(publicKeyBase64.trim());
      final List<int> sig = base64Decode(signatureBase64.trim());
      if (pub.length != 32 || sig.length != 64) return false;
      return await Ed25519().verify(
        utf8.encode(payload),
        signature: Signature(
          sig,
          publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519),
        ),
      );
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, String>> _signedHeaders({
    required String key,
    required String senderId,
    required String senderName,
    required String action,
  }) async {
    final String nonce = _nonce();
    final int ts = DateTime.now().millisecondsSinceEpoch;
    final String canonical = 'nexus/control/v1|$senderId|$nonce|$ts|$action';
    return <String, String>{
      'x-nexus-device': senderId,
      'x-nexus-name': senderName,
      'x-nexus-nonce': nonce,
      'x-nexus-ts': '$ts',
      'x-nexus-signature': await _hmacBase64(key, canonical),
    };
  }

  static Future<String> _hmacBase64(String key, String message) async {
    final Mac mac = await Hmac.sha256().calculateMac(
      utf8.encode(message),
      secretKey: SecretKey(utf8.encode(key)),
    );
    return base64Encode(mac.bytes);
  }

  static String _nonce() {
    final Random rng = Random.secure();
    final List<int> bytes = List<int>.generate(18, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}

bool _isStrictRegularFileSync(File file) {
  try {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    final ProcessResult r = Process.runSync('stat', <String>[
      '-c',
      '%b %B %h',
      file.path,
    ]);
    if (r.exitCode != 0) return false;
    final List<String> p = (r.stdout as String).trim().split(' ');
    if (p.length != 3) return false;
    final int blocks = int.tryParse(p[0]) ?? -1;
    final int blockSize = int.tryParse(p[1]) ?? -1;
    final int links = int.tryParse(p[2]) ?? -1;
    if (blocks < 0 || blockSize <= 0 || links != 1) return false;
    return blocks * blockSize >= file.lengthSync();
  } catch (_) {
    return false;
  }
}

Future<String> _diskSha256(File file) async {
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

/// Rejects repeated keys in any JSON object at any nesting level. jsonDecode
/// would otherwise silently keep the last value and hide the first.
@visibleForTesting
bool pcManifestHasDuplicateKeys(String raw) => _hasDuplicateJsonKeys(raw);

bool _hasDuplicateJsonKeys(String raw) {
  int pos = 0;
  bool duplicate = false;
  void ws() {
    while (pos < raw.length &&
        const <String>[' ', '\n', '\r', '\t'].contains(raw[pos])) {
      pos++;
    }
  }

  bool parseString({StringBuffer? out}) {
    if (pos >= raw.length || raw[pos] != '"') return false;
    final int start = pos;
    pos++;
    bool escaped = false;
    while (pos < raw.length) {
      final String ch = raw[pos];
      pos++;
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        if (out != null) {
          try {
            out.write(jsonDecode(raw.substring(start, pos)) as String);
          } catch (_) {
            return false;
          }
        }
        return true;
      } else if (ch.codeUnitAt(0) < 0x20) {
        return false;
      }
    }
    return false;
  }

  bool parseValue() {
    ws();
    if (pos >= raw.length) return false;
    final String ch = raw[pos];
    if (ch == '{') {
      pos++;
      ws();
      if (pos < raw.length && raw[pos] == '}') {
        pos++;
        return true;
      }
      final Set<String> keys = <String>{};
      while (true) {
        ws();
        final StringBuffer key = StringBuffer();
        if (!parseString(out: key)) return false;
        if (!keys.add(key.toString())) {
          duplicate = true;
          return false;
        }
        ws();
        if (pos >= raw.length || raw[pos] != ':') return false;
        pos++;
        if (!parseValue()) return false;
        ws();
        if (pos >= raw.length) return false;
        final String sep = raw[pos++];
        if (sep == ',') continue;
        if (sep == '}') return true;
        return false;
      }
    }
    if (ch == '[') {
      pos++;
      ws();
      if (pos < raw.length && raw[pos] == ']') {
        pos++;
        return true;
      }
      while (true) {
        if (!parseValue()) return false;
        ws();
        if (pos >= raw.length) return false;
        final String sep = raw[pos++];
        if (sep == ',') continue;
        if (sep == ']') return true;
        return false;
      }
    }
    if (ch == '"') return parseString();
    final int start = pos;
    while (pos < raw.length &&
        !const <String>[',', '}', ']', ' ', '\n', '\r', '\t']
            .contains(raw[pos])) {
      pos++;
    }
    return pos > start;
  }

  parseValue();
  return duplicate;
}
