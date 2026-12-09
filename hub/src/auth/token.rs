//! Secrets and their encodings: random codes and bearers, SHA-256 hashes, HMAC-derived
//! rotation successors and UUIDs.

use sha2::{Digest, Sha256};

/// Bytes of randomness in a bearer or invitation code (43 base64url characters).
const SECRET_BYTES: usize = 32;

/// Fills `buf` from the operating system's secure random generator (through rustls' ring
/// provider, which the TLS listener uses anyway).
///
/// # Panics
/// When the system random generator fails; nothing secret can be made safely then.
pub fn fill_random(buf: &mut [u8]) {
    rustls::crypto::ring::default_provider()
        .secure_random
        .fill(buf)
        .expect("system random generator failed");
}

/// `N` random bytes.
pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut buf = [0u8; N];
    fill_random(&mut buf);
    buf
}

/// SHA-256 of `data`.
pub fn sha256(data: &[u8]) -> [u8; 32] {
    let mut out = [0u8; 32];
    out.copy_from_slice(&Sha256::digest(data));
    out
}

/// HMAC-SHA-256 (RFC 2104).
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    const BLOCK: usize = 64;
    let mut block_key = [0u8; BLOCK];
    if key.len() > BLOCK {
        block_key[..32].copy_from_slice(&sha256(key));
    } else {
        block_key[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    inner.update(block_key.map(|b| b ^ 0x36));
    inner.update(message);
    let mut outer = Sha256::new();
    outer.update(block_key.map(|b| b ^ 0x5c));
    outer.update(inner.finalize());
    let mut out = [0u8; 32];
    out.copy_from_slice(&outer.finalize());
    out
}

/// Lowercase hexadecimal.
pub fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(char::from(DIGITS[usize::from(b >> 4)]));
        out.push(char::from(DIGITS[usize::from(b & 0x0f)]));
    }
    out
}

/// Unpadded base64url (RFC 4648 section 5).
pub fn base64url(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = chunk
            .iter()
            .enumerate()
            .fold(0u32, |acc, (i, b)| acc | u32::from(*b) << (16 - 8 * i));
        for i in 0..=chunk.len() {
            out.push(char::from(ALPHABET[((n >> (18 - 6 * i)) & 0x3f) as usize]));
        }
    }
    out
}

/// A new random secret in base64url: a bearer or an invitation code.
pub fn new_secret() -> String {
    base64url(&random_bytes::<SECRET_BYTES>())
}

/// A new random (version 4) UUID in lowercase hyphenated form.
pub fn new_uuid() -> String {
    let mut b = random_bytes::<16>();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex(&b);
    format!(
        "{}-{}-{}-{}-{}",
        &h[0..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..32]
    )
}

/// The bearer that replaces the presented bearer on `device_id`.
///
/// Deterministic, so a rotation retried with the replaced bearer returns the same successor
/// although a database copy contains neither the replaced bearer nor its successor.
pub fn rotation_successor(secret: &[u8], device_id: &str, replaced: &str) -> String {
    successor(
        b"trackex-hub rotate v2",
        secret,
        device_id,
        replaced.as_bytes(),
    )
}

/// Reproduce a successor issued by an older hub, for a grace retry only.
pub(crate) fn legacy_rotation_successor(secret: &[u8], device_id: &str, hash: &[u8]) -> String {
    successor(b"trackex-hub rotate v1", secret, device_id, hash)
}

fn successor(label: &[u8], secret: &[u8], device_id: &str, replaced: &[u8]) -> String {
    let mut message = Vec::with_capacity(label.len() + device_id.len() + replaced.len() + 2);
    message.extend_from_slice(label);
    message.push(0);
    message.extend_from_slice(device_id.as_bytes());
    message.push(0);
    message.extend_from_slice(replaced);
    base64url(&hmac_sha256(secret, &message))
}

/// True for 32 to 128 characters of `[A-Za-z0-9_-]` (the bearer shape of `pair-response`).
pub fn is_bearer_shaped(s: &str) -> bool {
    is_url_safe(s, 32, 128)
}

/// True for 22 to 64 characters of `[A-Za-z0-9_-]` (the code shape of `pair-request`).
pub fn is_code_shaped(s: &str) -> bool {
    is_url_safe(s, 22, 64)
}

fn is_url_safe(s: &str, min: usize, max: usize) -> bool {
    (min..=max).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hmac_matches_rfc_4231_case_2() {
        let mac = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            hex(&mac),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn hmac_hashes_a_long_key_first() {
        // RFC 4231 case 6: a 131-byte key.
        let mac = hmac_sha256(
            &[0xaa; 131],
            b"Test Using Larger Than Block-Size Key - Hash Key First",
        );
        assert_eq!(
            hex(&mac),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );
    }

    #[test]
    fn base64url_matches_rfc_4648_vectors() {
        for (input, expected) in [
            ("", ""),
            ("f", "Zg"),
            ("fo", "Zm8"),
            ("foo", "Zm9v"),
            ("foob", "Zm9vYg"),
            ("fooba", "Zm9vYmE"),
            ("foobar", "Zm9vYmFy"),
        ] {
            assert_eq!(base64url(input.as_bytes()), expected);
        }
        assert_eq!(base64url(&[0xfb, 0xff]), "-_8");
    }

    #[test]
    fn secrets_and_uuids_have_their_shapes() {
        let secret = new_secret();
        assert_eq!(secret.len(), 43);
        assert!(is_bearer_shaped(&secret) && is_code_shaped(&secret));
        assert_ne!(secret, new_secret());
        let id = new_uuid();
        assert_eq!(id.len(), 36);
        assert_eq!(&id[14..15], "4");
        assert!(matches!(&id[19..20], "8" | "9" | "a" | "b"));
    }

    #[test]
    fn successor_is_deterministic_and_keyed() {
        let a = rotation_successor(b"k1", "dev", "bearer");
        assert_eq!(a, rotation_successor(b"k1", "dev", "bearer"));
        assert_ne!(a, rotation_successor(b"k2", "dev", "bearer"));
        assert_ne!(a, rotation_successor(b"k1", "dev", "other"));
        assert!(is_bearer_shaped(&a));
    }

    #[test]
    fn shapes_refuse_bad_characters_and_lengths() {
        assert!(!is_bearer_shaped(&"a".repeat(31)));
        assert!(!is_bearer_shaped(&"a".repeat(129)));
        assert!(!is_bearer_shaped(&format!("{}+", "a".repeat(40))));
        assert!(!is_code_shaped(&"a".repeat(21)));
        assert!(is_code_shaped(&"a".repeat(22)));
    }
}
