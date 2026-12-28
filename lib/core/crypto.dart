import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// All cryptography in Nexus.
///
/// Pairing: the pairing code (XXXX-XXXX) is the shared secret. Both sides
/// derive the same 256-bit key from it with HKDF-SHA256 and use AES-GCM.
/// Because the code is shown out-of-band (QR / screen), only a device that
/// actually saw it can decrypt a pairing handshake — this is what stops a
/// stranger on your network from pairing with you.
///
/// After pairing, every message is encrypted with a session key derived from
/// the pairing secret plus both device ids (HKDF), so each device pair gets
/// its own key. AES-GCM authenticates the data, so a tampered or truncated
/// message is detected and rejected.
///
/// Note (honest): this is not forward-secret. If a pairing secret ever leaks,
/// past traffic recorded by an attacker could be decrypted. Forward secrecy
/// (X25519 key exchange per connection) is a planned improvement.

final _aesGcm = AesGcm.with256bits();

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

final _rng = Random.secure();

Uint8List _randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _rng.nextInt(256);
  }
  return out;
}

/// The 256-bit key used for the pairing handshake, derived from the pairing
/// code alone so both sides can compute it before they know each other's id.
Future<Uint8List> derivePairingKey(String code) async {
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final key = await hkdf.deriveKey(
    secretKey: SecretKey(_bytes(code)),
    info: _bytes('nexus/pair/v1'),
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// The per-peer session key used after pairing. Salted with both device ids
/// (sorted, so both sides agree) so each pair of devices uses a distinct key.
Future<Uint8List> deriveSessionKey({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async {
  final ids = [myId, peerId]..sort();
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final key = await hkdf.deriveKey(
    secretKey: SecretKey(_bytes(pairingSecret)),
    nonce: _bytes(ids.join('|')),
    info: _bytes('nexus/session/v1'),
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// The per-pair key for the Model split lab. Domain-separated from the mesh
/// session key and the control key, so a split frame can never be replayed as
/// a channel frame or a control signature.
Future<Uint8List> deriveSplitKey({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async {
  final ids = [myId, peerId]..sort();
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final key = await hkdf.deriveKey(
    secretKey: SecretKey(_bytes(pairingSecret)),
    nonce: _bytes(ids.join('|')),
    info: _bytes('nexus/split/v1'),
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// The per-pair key that signs control requests — a ping, a trackpad
/// movement.
///
/// Deliberately a *different* derivation from [deriveSessionKey], over the same
/// pairing secret and the same sorted ids: same pair, different purpose, and
/// the domain string is what keeps the two from being interchangeable. A
/// signature made for a control request can never be replayed as a channel
/// frame, and a captured channel frame is not a control signature.
///
/// This is why the transfer token never has to travel: both sides of a mesh
/// pairing already hold the pairing secret, so each can compute the other's
/// half of the key without being told. The device-wide transfer token stays
/// where it is — a secret that authenticates files, not a secret that is
/// passed around during pairing.
Future<Uint8List> deriveControlKey({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async {
  final ids = [myId, peerId]..sort();
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final key = await hkdf.deriveKey(
    secretKey: SecretKey(_bytes(pairingSecret)),
    nonce: _bytes(ids.join('|')),
    info: _bytes('nexus/control/v1'),
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// [deriveControlKey] as the string the HMAC signer takes.
///
/// The signer and verifier in the file link both work on Strings; keeping the
/// key in that shape means the control path did not need a second HMAC
/// implementation for a key that happens to be bytes.
Future<String> deriveControlKeyString({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async => base64UrlEncode(
  await deriveControlKey(
    pairingSecret: pairingSecret,
    myId: myId,
    peerId: peerId,
  ),
).replaceAll('=', '');

/// The per-pair key that signs a file link upload. Domain-separated from the
/// channel, split and control keys so a file signature can never be replayed
/// as a control request, and a control signature can never authorise a file.
Future<Uint8List> deriveFileKey({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async {
  final ids = [myId, peerId]..sort();
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final key = await hkdf.deriveKey(
    secretKey: SecretKey(_bytes(pairingSecret)),
    nonce: _bytes(ids.join('|')),
    info: _bytes('nexus/file/v1'),
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// [deriveFileKey] as the string the HMAC signer takes.
Future<String> deriveFileKeyString({
  required String pairingSecret,
  required String myId,
  required String peerId,
}) async => base64UrlEncode(
  await deriveFileKey(
    pairingSecret: pairingSecret,
    myId: myId,
    peerId: peerId,
  ),
).replaceAll('=', '');

/// Proof that a presence frame really came from the device that holds the
/// session key.
///
/// Presence travels unencrypted on purpose: any device on the network must be
/// able to announce itself, and a device we have never paired with has no
/// shared secret to encrypt or prove anything with. The trade that is NOT
/// acceptable is letting an announcement be *believed* without proof — who is
/// online, and where a paired device is reached, are state we act on. So a
/// peer we share a key with attaches this tag, and only a tag that verifies
/// may move that state.
///
/// The tag is an HMAC over the frame's own identity (kind|from|id|ts), so it
/// is bound to one specific frame: it cannot be lifted onto another claim,
/// another sender, or a retimed frame, and it reveals nothing about the key.
Future<String> presenceTag({
  required List<int> key,
  required String kind,
  required String from,
  required String id,
  required int ts,
}) async {
  final mac = await Hmac.sha256().calculateMac(
    _bytes('nexus/present/v1|$kind|$from|$id|$ts'),
    secretKey: SecretKey(key),
  );
  return base64Encode(mac.bytes);
}

/// Compares two proofs without revealing where they first differ — returning
/// early would let a caller learn a valid tag one byte at a time.
bool constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return difference == 0;
}

/// Encrypt [plaintext] with AES-GCM and return
/// base64(iv || ciphertext || mac) — one self-contained blob.
Future<String> encryptToB64(List<int> plaintext, List<int> key) async {
  final nonce = _randomBytes(12);
  final box = await _aesGcm.encrypt(
    plaintext,
    secretKey: SecretKey(key),
    nonce: nonce,
  );
  final out = BytesBuilder()
    ..add(nonce)
    ..add(box.cipherText)
    ..add(box.mac.bytes);
  return base64Encode(out.toBytes());
}

/// Decrypt a blob produced by [encryptToB64]. Throws on wrong key, tampering
/// or truncation — callers must treat a throw as "this message is not from
/// who we think it is".
Future<Uint8List> decryptFromB64(String payload, List<int> key) async {
  final raw = base64Decode(payload);
  if (raw.length < 12 + 16) {
    throw const FormatException('ciphertext too short');
  }
  final nonce = raw.sublist(0, 12);
  final body = raw.sublist(12);
  final cipherText = body.sublist(0, body.length - 16);
  final mac = body.sublist(body.length - 16);
  final box = SecretBox(cipherText, nonce: nonce, mac: Mac(mac));
  final clear = await _aesGcm.decrypt(box, secretKey: SecretKey(key));
  return Uint8List.fromList(clear);
}
