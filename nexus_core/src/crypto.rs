//! The split lab's per-pair key and sealed envelope.
//!
//! Must match `lib/core/crypto.dart` and `lib/split/split_protocol.dart` byte
//! for byte: HKDF-SHA256 over the pairing secret with the sorted device ids as
//! salt and `nexus/split/v1` as info, then AES-256-GCM with the 12-byte nonce
//! in front of the ciphertext and tag, all standard base64.

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use hkdf::Hkdf;
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::Sha256;

use crate::protocol::{codes, SplitProtocolError};

/// Length of the nonce prefix in the sealed blob.
pub const NONCE_BYTES: usize = 12;
/// Length of the AES-GCM tag.
pub const TAG_BYTES: usize = 16;

/// Derive the per-pair split key (32 bytes).
pub fn derive_split_key(
    pairing_secret: &str,
    my_id: &str,
    peer_id: &str,
) -> Result<[u8; 32], SplitProtocolError> {
    let mut ids = [my_id, peer_id];
    ids.sort_unstable();
    let salt = format!("{}|{}", ids[0], ids[1]);
    let hkdf = Hkdf::<Sha256>::new(Some(salt.as_bytes()), pairing_secret.as_bytes());
    let mut out = [0u8; 32];
    hkdf.expand(b"nexus/split/v1", &mut out)
        .map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, "hkdf"))?;
    Ok(out)
}

/// Encrypt `clear` with AES-256-GCM and return base64(nonce || ciphertext || tag).
pub fn encrypt_to_b64(clear: &[u8], key: &[u8]) -> Result<String, SplitProtocolError> {
    let cipher = cipher_for(key)?;
    let mut nonce = [0u8; NONCE_BYTES];
    OsRng.fill_bytes(&mut nonce);
    let sealed = cipher
        .encrypt(Nonce::from_slice(&nonce), clear)
        .map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, "encrypt"))?;
    let mut out = Vec::with_capacity(NONCE_BYTES + sealed.len());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&sealed);
    Ok(BASE64.encode(out))
}

/// Decrypt a blob produced by [encrypt_to_b64]. Any failure is `auth_failed`.
pub fn decrypt_from_b64(payload: &str, key: &[u8]) -> Result<Vec<u8>, SplitProtocolError> {
    let raw = BASE64
        .decode(payload)
        .map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, "base64"))?;
    if raw.len() < NONCE_BYTES + TAG_BYTES {
        return Err(SplitProtocolError::new(codes::AUTH_FAILED, "short"));
    }
    let cipher = cipher_for(key)?;
    let (nonce, body) = raw.split_at(NONCE_BYTES);
    cipher
        .decrypt(Nonce::from_slice(nonce), body)
        .map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, "decrypt"))
}

fn cipher_for(key: &[u8]) -> Result<Aes256Gcm, SplitProtocolError> {
    if key.len() != 32 {
        return Err(SplitProtocolError::new(codes::AUTH_FAILED, "key"));
    }
    Aes256Gcm::new_from_slice(key).map_err(|_| SplitProtocolError::new(codes::AUTH_FAILED, "key"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_key_matches_the_dart_hkdf_vector() {
        let key = derive_split_key("shared-secret", "phone-1", "pc-1").unwrap();
        let hex: String = key.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "a8cc5483143f20b12d8fae6da5c75238329fa6867f44e6d21fb2f27856976490"
        );
    }

    #[test]
    fn split_key_is_domain_separated_and_order_independent() {
        let a = derive_split_key("shared-secret", "phone-1", "pc-1").unwrap();
        let b = derive_split_key("shared-secret", "pc-1", "phone-1").unwrap();
        let c = derive_split_key("shared-secret", "phone-1", "pc-2").unwrap();
        assert_eq!(a, b);
        assert_ne!(a, c);
        // Domain-separated from the pairing/session keys: a different secret
        // must give a different key.
        let d = derive_split_key("other-secret", "phone-1", "pc-1").unwrap();
        assert_ne!(a, d);
    }

    #[test]
    fn sealed_blob_round_trips_and_rejects_wrong_key_or_tamper() {
        let key = [7u8; 32];
        let clear = b"nexus split payload";
        let blob = encrypt_to_b64(clear, &key).unwrap();
        assert_eq!(decrypt_from_b64(&blob, &key).unwrap(), clear);

        let wrong = [8u8; 32];
        assert_eq!(
            decrypt_from_b64(&blob, &wrong).unwrap_err().code,
            codes::AUTH_FAILED
        );

        let mut raw = BASE64.decode(&blob).unwrap();
        let last = raw.len() - 1;
        raw[last] ^= 0x01;
        let tampered = BASE64.encode(raw);
        assert_eq!(
            decrypt_from_b64(&tampered, &key).unwrap_err().code,
            codes::AUTH_FAILED
        );
    }

    #[test]
    fn sealed_blob_has_nonce_ciphertext_and_tag() {
        let key = [1u8; 32];
        let clear = b"abc";
        let blob = encrypt_to_b64(clear, &key).unwrap();
        let raw = BASE64.decode(blob).unwrap();
        assert_eq!(raw.len(), NONCE_BYTES + clear.len() + TAG_BYTES);
    }
}
