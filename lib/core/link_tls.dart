// TLS identity and certificate pinning for the PC/phone file, control and
// update link.
//
// Each device makes a self-signed ECDSA P-256 certificate on first run and
// keeps the key at 0600 in its private app-support directory. The certificate
// fingerprint (SHA-256 of the DER bytes, lowercase hex) is exchanged during
// pairing and pinned on the peer row. A client only trusts a server whose
// certificate DER hashes to the pinned value; a changed certificate therefore
// needs a fresh pairing. Nothing here uses a public CA, account or server.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart';

import 'private_file.dart';

Uint8List _derLen(int n) {
  if (n < 128) return Uint8List.fromList(<int>[n]);
  final List<int> bytes = <int>[];
  while (n > 0) {
    bytes.insert(0, n & 0xff);
    n >>= 8;
  }
  return Uint8List.fromList(<int>[0x80 | bytes.length, ...bytes]);
}

Uint8List _tlv(int tag, List<int> value) =>
    Uint8List.fromList(<int>[tag, ..._derLen(value.length), ...value]);

Uint8List _seq(List<List<int>> parts) =>
    _tlv(0x30, parts.expand((List<int> e) => e).toList());

Uint8List _set(List<List<int>> parts) =>
    _tlv(0x31, parts.expand((List<int> e) => e).toList());

Uint8List _integer(List<int> raw) {
  final List<int> b = raw.toList();
  while (b.length > 1 && b[0] == 0) {
    b.removeAt(0);
  }
  if (b.isEmpty) b.add(0);
  if (b[0] & 0x80 != 0) b.insert(0, 0);
  return _tlv(0x02, b);
}

Uint8List _oid(List<int> enc) => _tlv(0x06, enc);

const List<int> _oidEcPublic = <int>[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01];
const List<int> _oidP256 = <int>[
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x03,
  0x01,
  0x07,
];
const List<int> _oidEcdsaSha256 = <int>[
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x04,
  0x03,
  0x02,
];
const List<int> _oidCn = <int>[0x55, 0x04, 0x03];

Uint8List _name(String cn) => _seq(<List<int>>[
  _set(<List<int>>[
    _seq(<List<int>>[_oid(_oidCn), _tlv(0x0c, utf8.encode(cn))]),
  ]),
]);

String _pem(String label, List<int> der) {
  final String b = base64.encode(der);
  final List<String> lines = <String>[];
  for (int i = 0; i < b.length; i += 64) {
    lines.add(b.substring(i, i + 64 > b.length ? b.length : i + 64));
  }
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}

Uint8List _pemDer(String pem, String label) {
  final List<String> lines = pem
      .split('\n')
      .map((String l) => l.trim())
      .where((String l) => l.isNotEmpty && !l.startsWith('-----'))
      .toList();
  return Uint8List.fromList(base64.decode(lines.join()));
}

String _hex(List<int> bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

String _fingerprintOfDer(List<int> der) =>
    _hex(SHA256Digest().process(Uint8List.fromList(der)));

List<int> _bigIntBytes(BigInt v) {
  String h = v.toRadixString(16);
  if (h.length.isOdd) h = '0$h';
  return List<int>.generate(
    h.length ~/ 2,
    (int i) => int.parse(h.substring(i * 2, i * 2 + 2), radix: 16),
  );
}

/// A device's self-signed TLS certificate and private key in PEM form.
class LinkIdentity {
  LinkIdentity({
    required this.fingerprint,
    required this.certPem,
    required this.keyPem,
    this.certPath = '',
    this.keyPath = '',
  });

  final String fingerprint;
  final String certPem;
  final String keyPem;
  final String certPath;
  final String keyPath;

  static LinkIdentity? _cached;

  /// The running device's identity. On a device with a writable app-support
  /// directory it is loaded from or written to `link.crt` / `link.key` (0600).
  /// If no support directory is available (host unit tests without the
  /// path_provider plugin), a private temp directory is used for that process.
  static Future<LinkIdentity> current() async {
    if (_cached != null) return _cached!;
    try {
      final Directory support = await getApplicationSupportDirectory();
      final Directory dir = Directory('${support.path}/nexus/tls');
      return _cached = await loadOrCreate(dir);
    } catch (error) {
      debugPrint(
        'LINK TLS: support directory unavailable, using temp (${error.runtimeType})',
      );
      final Directory fallback = await Directory.systemTemp.createTemp(
        'nexus-link-tls-',
      );
      return _cached = await loadOrCreate(fallback);
    }
  }

  /// Load `link.crt`/`link.key` from [dir], or create both with mode 0600.
  static Future<LinkIdentity> loadOrCreate(Directory dir) async {
    await dir.create(recursive: true);
    makePrivatePath(dir.path, mode: '700');
    final File certFile = File('${dir.path}/link.crt');
    final File keyFile = File('${dir.path}/link.key');
    // Only load plain regular files. A symlink or special file must never be
    // followed for a secret or certificate; matching the PC, a bad pair is
    // replaced with a fresh identity instead of failing at server bind.
    final bool regular =
        FileSystemEntity.typeSync(certFile.path, followLinks: false) ==
                FileSystemEntityType.file &&
            FileSystemEntity.typeSync(keyFile.path, followLinks: false) ==
                FileSystemEntityType.file;
    if (regular) {
      try {
        final String certPem = await certFile.readAsString();
        final String keyPem = await keyFile.readAsString();
        if (certPem.contains('BEGIN CERTIFICATE') &&
            keyPem.contains('BEGIN PRIVATE KEY') &&
            _keyMatchesCert(certPem, keyPem)) {
          final LinkIdentity existing = LinkIdentity(
            fingerprint: _fingerprintOfDer(_pemDer(certPem, 'CERTIFICATE')),
            certPem: certPem,
            keyPem: keyPem,
            certPath: certFile.path,
            keyPath: keyFile.path,
          );
          await _lockDown(certFile, keyFile);
          return existing;
        }
      } catch (_) {
        // Corrupt files fall through to a fresh identity below.
      }
    }
    final LinkIdentity fresh = await generate();
    // Remove any old file or symlink before writing so the write creates a
    // fresh regular file and never follows a link.
    for (final File f in <File>[certFile, keyFile]) {
      final FileSystemEntityType t =
          FileSystemEntity.typeSync(f.path, followLinks: false);
      if (t == FileSystemEntityType.link ||
          t == FileSystemEntityType.file) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
    await certFile.writeAsString(fresh.certPem, flush: true);
    await keyFile.writeAsString(fresh.keyPem, flush: true);
    await _lockDown(certFile, keyFile);
    return LinkIdentity(
      fingerprint: fresh.fingerprint,
      certPem: fresh.certPem,
      keyPem: fresh.keyPem,
      certPath: certFile.path,
      keyPath: keyFile.path,
    );
  }

  static Future<void> _lockDown(File certFile, File keyFile) async {
    for (final File f in <File>[certFile, keyFile]) {
      try {
        await Process.run('chmod', <String>['600', f.path]);
      } catch (_) {
        // Android app-private storage is already owner-only; host tests may
        // not have chmod. File permissions are not the pinning boundary.
      }
    }
  }

  /// Make a fresh in-memory self-signed ECDSA P-256 identity.
  static Future<LinkIdentity> generate() async {
    final Random random = Random.secure();
    final Uint8List seed = Uint8List.fromList(
      List<int>.generate(32, (_) => random.nextInt(256)),
    );
    final FortunaRandom rng = FortunaRandom()..seed(KeyParameter(seed));
    final ECKeyGenerator generator = ECKeyGenerator()
      ..init(
        ParametersWithRandom(
          ECKeyGeneratorParameters(ECCurve_prime256v1()),
          rng,
        ),
      );
    final AsymmetricKeyPair<PublicKey, PrivateKey> pair = generator
        .generateKeyPair();
    final ECPublicKey pub = pair.publicKey as ECPublicKey;
    final ECPrivateKey priv = pair.privateKey as ECPrivateKey;
    final List<int> point = pub.Q!.getEncoded(false);
    final String scalar = priv.d!.toRadixString(16).padLeft(64, '0');
    final Uint8List scalarBytes = Uint8List.fromList(
      List<int>.generate(
        32,
        (int i) => int.parse(scalar.substring(i * 2, i * 2 + 2), radix: 16),
      ),
    );
    final Uint8List spki = _seq(<List<int>>[
      _seq(<List<int>>[_oid(_oidEcPublic), _oid(_oidP256)]),
      _tlv(0x03, <int>[0x00, ...point]),
    ]);
    final Uint8List algo = _seq(<List<int>>[_oid(_oidEcdsaSha256)]);
    final Uint8List serial = Uint8List.fromList(
      List<int>.generate(16, (_) => random.nextInt(256)),
    );
    final Uint8List tbs = _seq(<List<int>>[
      _tlv(0xa0, _integer(<int>[2])),
      _integer(serial),
      algo,
      _name('Nexus Phone'),
      _seq(<List<int>>[
        _tlv(0x17, ascii.encode('200101000000Z')),
        _tlv(0x17, ascii.encode('491231235959Z')),
      ]),
      _name('Nexus Phone'),
      spki,
    ]);
    final Uint8List digest = SHA256Digest().process(tbs);
    final ECDSASigner signer = ECDSASigner(
      SHA256Digest(),
      HMac(SHA256Digest(), 64),
    )..init(true, PrivateKeyParameter<ECPrivateKey>(priv));
    final ECSignature sig = signer.generateSignature(digest) as ECSignature;
    final Uint8List sigDer = _seq(<List<int>>[
      _integer(_bigIntBytes(sig.r)),
      _integer(_bigIntBytes(sig.s)),
    ]);
    final Uint8List certDer = _seq(<List<int>>[
      tbs,
      algo,
      _tlv(0x03, <int>[0x00, ...sigDer]),
    ]);
    final Uint8List ecPriv = _seq(<List<int>>[
      _integer(<int>[1]),
      _tlv(0x04, scalarBytes),
      _tlv(0xa0, _oid(_oidP256)),
      _tlv(0xa1, _tlv(0x03, <int>[0x00, ...point])),
    ]);
    final Uint8List pki = _seq(<List<int>>[
      _integer(<int>[0]),
      _seq(<List<int>>[_oid(_oidEcPublic), _oid(_oidP256)]),
      _tlv(0x04, ecPriv),
    ]);
    return LinkIdentity(
      fingerprint: _fingerprintOfDer(certDer),
      certPem: _pem('CERTIFICATE', certDer),
      keyPem: _pem('PRIVATE KEY', pki),
    );
  }
}

/// TLS helpers shared by the file link and update client.
class _Asn1 {
  _Asn1(this.bytes);
  final List<int> bytes;
  int pos = 0;

  ({int tag, List<int> value}) read() {
    if (pos >= bytes.length) throw const FormatException('short DER');
    final int tag = bytes[pos++];
    if (pos >= bytes.length) throw const FormatException('short DER length');
    int len = bytes[pos++];
    if (len & 0x80 != 0) {
      final int n = len & 0x7f;
      if (n == 0 || n > 4 || pos + n > bytes.length) {
        throw const FormatException('bad DER length');
      }
      len = 0;
      for (int i = 0; i < n; i++) {
        len = (len << 8) | bytes[pos++];
      }
    }
    if (len < 0 || pos + len > bytes.length) {
      throw const FormatException('bad DER body');
    }
    final List<int> value = bytes.sublist(pos, pos + len);
    pos += len;
    return (tag: tag, value: value);
  }
}

List<int>? _pointFromBitString(List<int> bitString) {
  if (bitString.length != 66 || bitString[0] != 0 || bitString[1] != 4) {
    return null;
  }
  return bitString.sublist(2);
}

List<int>? _certPublicPoint(List<int> der) {
  try {
    final _Asn1 top = _Asn1(der);
    final ({int tag, List<int> value}) certSeq = top.read();
    if (certSeq.tag != 0x30) return null;
    final _Asn1 cert = _Asn1(certSeq.value);
    final ({int tag, List<int> value}) tbsSeq = cert.read();
    if (tbsSeq.tag != 0x30) return null;
    final _Asn1 tbs = _Asn1(tbsSeq.value);
    var child = tbs.read();
    if (child.tag == 0xa0) child = tbs.read();
    if (child.tag != 0x02) return null;
    for (int i = 0; i < 4; i++) {
      tbs.read(); // signature algorithm, issuer, validity, subject
    }
    final ({int tag, List<int> value}) spki = tbs.read();
    if (spki.tag != 0x30) return null;
    final _Asn1 spkiSeq = _Asn1(spki.value);
    spkiSeq.read(); // algorithm
    final ({int tag, List<int> value}) bit = spkiSeq.read();
    if (bit.tag != 0x03) return null;
    return _pointFromBitString(bit.value);
  } catch (_) {
    return null;
  }
}

List<int>? _keyPublicPoint(List<int> der) {
  try {
    final _Asn1 top = _Asn1(der);
    final ({int tag, List<int> value}) pkiSeq = top.read();
    if (pkiSeq.tag != 0x30) return null;
    final _Asn1 pki = _Asn1(pkiSeq.value);
    pki.read(); // version
    pki.read(); // algorithm
    final ({int tag, List<int> value}) oct = pki.read();
    if (oct.tag != 0x04) return null;
    final _Asn1 ec = _Asn1(oct.value);
    final ({int tag, List<int> value}) ecSeq = ec.read();
    if (ecSeq.tag != 0x30) return null;
    final _Asn1 inner = _Asn1(ecSeq.value);
    inner.read(); // version
    inner.read(); // private scalar
    while (inner.pos < inner.bytes.length) {
      final ({int tag, List<int> value}) field = inner.read();
      if (field.tag == 0xa1) {
        final _Asn1 pub = _Asn1(field.value);
        final ({int tag, List<int> value}) bit = pub.read();
        if (bit.tag != 0x03) return null;
        return _pointFromBitString(bit.value);
      }
    }
    return null;
  } catch (_) {
    return null;
  }
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _keyMatchesCert(String certPem, String keyPem) {
  try {
    final List<int>? cp = _certPublicPoint(_pemDer(certPem, 'CERTIFICATE'));
    final List<int>? kp = _keyPublicPoint(_pemDer(keyPem, 'PRIVATE KEY'));
    return cp != null && kp != null && _sameBytes(cp, kp);
  } catch (_) {
    return false;
  }
}

class LinkTls {
  LinkTls._();

  /// Test seam: the legacy host tests that use plain HTTP fixtures set this
  /// to true. Production code never changes it, so every real link is TLS.
  static bool debugUsePlainHttp = false;

  static String get scheme => debugUsePlainHttp ? 'http' : 'https';

  static bool verifyPin(Uint8List der, String expectedHex) {
    final String expected = expectedHex.trim().toLowerCase();
    if (expected.length != 64) return false;
    return _fingerprintOfDer(der) == expected;
  }

  static SecurityContext serverContext(LinkIdentity identity) {
    final SecurityContext ctx = SecurityContext();
    if (identity.certPath.isNotEmpty && identity.keyPath.isNotEmpty) {
      ctx.useCertificateChain(identity.certPath);
      ctx.usePrivateKey(identity.keyPath);
    } else {
      // SecurityContext needs files; tests with an in-memory identity can
      // still bind because they use debugUsePlainHttp or temp files.
      throw StateError('TLS identity has no files on disk');
    }
    return ctx;
  }

  /// An [HttpClient] that trusts only a certificate whose DER matches [pin].
  /// A wrong, unknown, corrupted or empty pin makes every TLS handshake fail.
  static HttpClient pinnedClient(String pin) {
    // Use an empty trust store so EVERY server certificate reaches the
    // callback below. With default trusted roots, a certificate that chains
    // to a public CA would pass validation before the pin is ever checked.
    final HttpClient client = HttpClient(
      context: SecurityContext(withTrustedRoots: false),
    )..connectionTimeout = const Duration(seconds: 4);
    if (debugUsePlainHttp) return client;
    final String expected = pin.trim().toLowerCase();
    client.badCertificateCallback =
        (X509Certificate cert, String host, int port) {
          if (expected.length != 64) return false;
          if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) return false;
          return _fingerprintOfDer(cert.der) == expected;
        };
    return client;
  }

  /// Bind an HTTPS server with [identity]'s certificate, or bind plain HTTP
  /// only when the host-test seam is on.
  static Future<HttpServer> bindServer(
    LinkIdentity? identity,
    InternetAddress address,
    int port,
  ) async {
    if (debugUsePlainHttp) {
      return HttpServer.bind(address, port, shared: false);
    }
    if (identity == null) {
      throw StateError('TLS identity missing');
    }
    return HttpServer.bindSecure(
      address,
      port,
      serverContext(identity),
      shared: false,
    );
  }
}
