//! Shielded note machinery — the canonical, reusable implementation of
//! BLOCK's post-quantum shielded-pool wallet primitives.
//!
//! This is the **Phase-1 "wallet/SDK reach"** work from `docs/shielded-block.md`:
//! the shielded pool, its STARK circuits and in-consensus verification already
//! exist (`blockle-zk`, `blockle-chain::check_shielded`). What was missing was a
//! *reusable* surface for the pieces a wallet/SDK/adapter needs to build and
//! detect shielded sends. Previously these lived inline in the `blockle-chain`
//! binary (`main.rs`) and nothing else could reach them.
//!
//! Everything here is **post-quantum** and byte-identical to what the node CLI
//! and consensus already use:
//!   * shielded addresses are **ML-KEM-768** (FIPS 203) encapsulation keys,
//!   * received notes are delivered **encrypted on-chain** in the transfer memo
//!     as `kem_ct(1088) ‖ value XOR Blake2b(ss) (8) ‖ MAC tag(32)` (SPEC §6),
//!   * note commitments / nullifiers / blindings are Rescue-Prime field elements
//!     over `blockle-zk`.
//!
//! No consensus change, no new crypto: this module only *relocates and tests*
//! the existing primitive so the BLOCK chain adapter, the TS SDK (via a prover
//! backend), and the wallets can request shielded BLOCK through one source of
//! truth.
//!
//! ## Security caveats carried from SPEC §9 (do not paper over these)
//! * **Amounts are public on the `shield`/`unshield` path.** Only the
//!   hidden-amount `zsend`/transfer path (which uses [`encrypt_note_to`]) hides
//!   the value. Callers must not market a plain shield/unshield as "private".
//! * **Bearer-note theft-by-sender.** The sender of a transfer *chooses* the
//!   recipient's note secrets (that is how it encrypts them to the recipient's
//!   ML-KEM key), so until the recipient re-sends into a fresh self-owned note
//!   the sender can still spend it. Wallets must auto-sweep received notes and
//!   surface the un-swept state honestly. A real fix (recipient-derived
//!   nullifiers) is a Phase-3 consensus fork.

use anyhow::{anyhow, Result};
use blockle_zk::{self as zk, BaseElement, StarkField};
use fips203::ml_kem_768;
use fips203::traits::{Decaps, Encaps, SerDes};

use crate::storage::NoteRecord;

/// Human-readable prefix for a shielded address (an ML-KEM-768 encapsulation
/// key, hex-encoded). Matches the node CLI `zaddress` output.
pub const ZADDR_PREFIX: &str = "zblockpk";

/// ML-KEM-768 encapsulation-key length (bytes) — the shielded-address payload.
pub const KEM_EK_LEN: usize = ml_kem_768::EK_LEN;
/// ML-KEM-768 ciphertext length (bytes).
pub const KEM_CT_LEN: usize = ml_kem_768::CT_LEN;
/// ML-KEM-768 decapsulation-key length (bytes) — the incoming viewing key.
pub const KEM_DK_LEN: usize = ml_kem_768::DK_LEN;

/// On-chain encrypted-note memo length: `kem_ct ‖ enc(value) ‖ tag`.
pub const MEMO_LEN: usize = KEM_CT_LEN + 8 + 32;

// ---------- shielded address (ML-KEM-768 encapsulation key) ----------

/// Encode an ML-KEM-768 encapsulation key as a `zblockpk…` shielded address.
pub fn encode_zaddr(ek: &[u8]) -> String {
    format!("{ZADDR_PREFIX}{}", hex::encode(ek))
}

/// Decode and validate a `zblockpk…` shielded address, returning the raw
/// ML-KEM-768 encapsulation-key bytes. Fails closed on a bad prefix, non-hex
/// payload, wrong length, or a payload that is not a valid ML-KEM key.
pub fn decode_zaddr(addr: &str) -> Result<Vec<u8>> {
    let ek_hex = addr
        .strip_prefix(ZADDR_PREFIX)
        .ok_or_else(|| anyhow!("shielded address must start with {ZADDR_PREFIX}"))?;
    let ek = hex::decode(ek_hex).map_err(|_| anyhow!("shielded address is not valid hex"))?;
    if ek.len() != KEM_EK_LEN {
        return Err(anyhow!(
            "shielded address is {} bytes, expected {KEM_EK_LEN} (ML-KEM-768)",
            ek.len()
        ));
    }
    let ek_arr: [u8; KEM_EK_LEN] = ek
        .clone()
        .try_into()
        .map_err(|_| anyhow!("bad shielded address length"))?;
    // Reject payloads ML-KEM cannot parse as an encapsulation key.
    ml_kem_768::EncapsKey::try_from_bytes(ek_arr)
        .map_err(|e| anyhow!("shielded address is not a valid ML-KEM-768 key: {e}"))?;
    Ok(ek)
}

/// True if `addr` is a syntactically valid shielded address.
pub fn is_zaddr(addr: &str) -> bool {
    decode_zaddr(addr).is_ok()
}

// ---------- field-element <-> hex helpers (NoteRecord encoding) ----------

/// Hex of a 16-byte blinding field element.
pub fn blinding_to_hex(b: BaseElement) -> String {
    hex::encode(b.as_int().to_le_bytes())
}

/// Parse a 16-byte hex blinding into a field element.
pub fn hex_to_blinding(s: &str) -> Result<BaseElement> {
    let bytes: [u8; 16] = hex::decode(s)?
        .try_into()
        .map_err(|_| anyhow!("blinding must be 16 bytes"))?;
    Ok(BaseElement::new(u128::from_le_bytes(bytes)))
}

/// Parse 32 bytes of hex (a commitment or nullifier).
pub fn hex_to_hash32(s: &str) -> Result<[u8; 32]> {
    hex::decode(s)?
        .try_into()
        .map_err(|_| anyhow!("expected 32 bytes of hex"))
}

// ---------- note construction ----------

/// Generate fresh random note secrets for `value` (used for self-owned notes:
/// `shield` outputs and transfer change).
pub fn new_note(value: u64) -> NoteRecord {
    let nullifier = [zk::random_felt(), zk::random_felt()];
    let blinding = zk::random_felt();
    let commitment = zk::commitment(nullifier, value, blinding);
    NoteRecord {
        commitment: hex::encode(commitment),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    }
}

/// A stored [`NoteRecord`] as a circuit note opening (secrets a spend proof
/// needs).
pub fn note_opening(record: &NoteRecord) -> Result<zk::NoteOpening> {
    Ok(zk::NoteOpening {
        nullifier: zk::bytes_to_felts(&hex_to_hash32(&record.nullifier)?)
            .map_err(|e| anyhow!("{e}"))?,
        value: record.value,
        blinding: hex_to_blinding(&record.blinding)?,
    })
}

// ---------- ML-KEM-768 encrypted note delivery (SPEC §6) ----------

/// Derive deterministic note secrets from a KEM shared secret — both sender and
/// recipient compute the same `(nullifier, blinding)`.
pub fn derive_note_secrets(ss: &[u8; 32]) -> ([BaseElement; 2], BaseElement) {
    let kdf = |tag: &[u8]| -> BaseElement {
        let h = blockle_core::hash::blake2b_256_personal(tag, ss);
        BaseElement::new(u128::from_le_bytes(h[..16].try_into().unwrap()))
    };
    ([kdf(b"BlklNtN0"), kdf(b"BlklNtN1")], kdf(b"BlklNtRr"))
}

/// Keyed MAC over `(shared_secret, enc_value, commitment)` binding the memo to
/// its note.
pub fn memo_tag(ss: &[u8; 32], enc_v: &[u8; 8], commitment: &[u8; 32]) -> [u8; 32] {
    let mut data = Vec::with_capacity(72);
    data.extend_from_slice(ss);
    data.extend_from_slice(enc_v);
    data.extend_from_slice(commitment);
    blockle_core::hash::blake2b_256_personal(b"BlklNtTG", &data)
}

/// Encrypt a hidden-amount note to a recipient's shielded address (raw ML-KEM
/// encapsulation-key bytes). Returns `(memo, note the RECIPIENT will derive)`.
///
/// The sender keeps **no** spendable copy of the recipient's note beyond the
/// returned record (see the bearer-note caveat in the module docs).
pub fn encrypt_note_to(zaddr_ek: &[u8], value: u64) -> Result<(Vec<u8>, NoteRecord)> {
    let ek_bytes: [u8; KEM_EK_LEN] = zaddr_ek
        .try_into()
        .map_err(|_| anyhow!("bad shielded address length"))?;
    let ek = ml_kem_768::EncapsKey::try_from_bytes(ek_bytes)
        .map_err(|e| anyhow!("bad shielded address: {e}"))?;
    let (ssk, ct) = ek
        .try_encaps()
        .map_err(|e| anyhow!("encapsulation failed: {e}"))?;
    let ss: [u8; 32] = ssk.into_bytes();
    let (nullifier, blinding) = derive_note_secrets(&ss);
    let commitment = zk::commitment(nullifier, value, blinding);
    let pad = blockle_core::hash::blake2b_256_personal(b"BlklNtEV", &ss);
    let mut enc_v = [0u8; 8];
    for (i, b) in value.to_le_bytes().iter().enumerate() {
        enc_v[i] = b ^ pad[i];
    }
    let tag = memo_tag(&ss, &enc_v, &commitment);
    let mut memo = Vec::with_capacity(MEMO_LEN);
    memo.extend_from_slice(&ct.into_bytes());
    memo.extend_from_slice(&enc_v);
    memo.extend_from_slice(&tag);
    let record = NoteRecord {
        commitment: hex::encode(commitment),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    };
    Ok((memo, record))
}

/// Try to decrypt a transfer memo with a KEM secret key (incoming viewing key);
/// checks the MAC and that the derived commitment matches the on-chain one.
/// Returns `None` for any note not addressed to this key, or any tampering.
pub fn try_decrypt_memo(dk_bytes: &[u8], memo: &[u8], commitment1: &[u8; 32]) -> Option<NoteRecord> {
    if memo.len() != MEMO_LEN {
        return None;
    }
    let dk_arr: [u8; KEM_DK_LEN] = dk_bytes.try_into().ok()?;
    let dk = ml_kem_768::DecapsKey::try_from_bytes(dk_arr).ok()?;
    let ct_arr: [u8; KEM_CT_LEN] = memo[..KEM_CT_LEN].try_into().ok()?;
    let ct = ml_kem_768::CipherText::try_from_bytes(ct_arr).ok()?;
    let ss: [u8; 32] = dk.try_decaps(&ct).ok()?.into_bytes();
    let enc_v: [u8; 8] = memo[KEM_CT_LEN..KEM_CT_LEN + 8].try_into().ok()?;
    let tag: [u8; 32] = memo[KEM_CT_LEN + 8..].try_into().ok()?;
    if memo_tag(&ss, &enc_v, commitment1) != tag {
        return None;
    }
    let pad = blockle_core::hash::blake2b_256_personal(b"BlklNtEV", &ss);
    let mut v_bytes = [0u8; 8];
    for i in 0..8 {
        v_bytes[i] = enc_v[i] ^ pad[i];
    }
    let value = u64::from_le_bytes(v_bytes);
    let (nullifier, blinding) = derive_note_secrets(&ss);
    if zk::commitment(nullifier, value, blinding) != *commitment1 {
        return None;
    }
    Some(NoteRecord {
        commitment: hex::encode(commitment1),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use fips203::traits::KeyGen;

    fn keypair() -> (Vec<u8>, Vec<u8>) {
        let (ek, dk) = ml_kem_768::KG::try_keygen().expect("keygen");
        (ek.into_bytes().to_vec(), dk.into_bytes().to_vec())
    }

    #[test]
    fn memo_len_matches_spec() {
        // kem_ct(1088) || enc_value(8) || tag(32)
        assert_eq!(KEM_CT_LEN, 1088);
        assert_eq!(KEM_EK_LEN, 1184);
        assert_eq!(KEM_DK_LEN, 2400);
        assert_eq!(MEMO_LEN, 1088 + 8 + 32);
    }

    #[test]
    fn zaddr_roundtrips() {
        let (ek, _dk) = keypair();
        let addr = encode_zaddr(&ek);
        assert!(addr.starts_with(ZADDR_PREFIX));
        assert!(is_zaddr(&addr));
        assert_eq!(decode_zaddr(&addr).unwrap(), ek);
    }

    #[test]
    fn zaddr_rejects_bad_input() {
        let (ek, _dk) = keypair();
        let addr = encode_zaddr(&ek);
        // wrong prefix
        assert!(decode_zaddr(&format!("block1{}", hex::encode(&ek))).is_err());
        // not hex
        assert!(decode_zaddr(&format!("{ZADDR_PREFIX}zzzz")).is_err());
        // truncated (wrong length)
        assert!(decode_zaddr(&addr[..addr.len() - 4]).is_err());
        // empty payload
        assert!(decode_zaddr(ZADDR_PREFIX).is_err());
        assert!(!is_zaddr("not-a-shielded-address"));
    }

    #[test]
    fn encrypt_then_decrypt_roundtrip() {
        let (ek, dk) = keypair();
        let value = 123_456_789u64;
        let (memo, sender_rec) = encrypt_note_to(&ek, value).unwrap();
        assert_eq!(memo.len(), MEMO_LEN);

        let c1 = hex_to_hash32(&sender_rec.commitment).unwrap();
        let recip = try_decrypt_memo(&dk, &memo, &c1).expect("recipient decrypts");
        // Sender and recipient derive the SAME note (the bearer-note property).
        assert_eq!(recip.value, value);
        assert_eq!(recip.commitment, sender_rec.commitment);
        assert_eq!(recip.nullifier, sender_rec.nullifier);
        assert_eq!(recip.blinding, sender_rec.blinding);
    }

    #[test]
    fn decrypt_fails_for_wrong_key() {
        let (ek, _dk) = keypair();
        let (_ek2, dk2) = keypair(); // unrelated viewing key
        let (memo, rec) = encrypt_note_to(&ek, 42).unwrap();
        let c1 = hex_to_hash32(&rec.commitment).unwrap();
        assert!(try_decrypt_memo(&dk2, &memo, &c1).is_none());
    }

    #[test]
    fn decrypt_detects_tampering() {
        let (ek, dk) = keypair();
        let (mut memo, rec) = encrypt_note_to(&ek, 1_000).unwrap();
        let c1 = hex_to_hash32(&rec.commitment).unwrap();
        // flip a bit in the encrypted-value region -> MAC/commitment mismatch
        memo[KEM_CT_LEN] ^= 0x01;
        assert!(try_decrypt_memo(&dk, &memo, &c1).is_none());
        // a memo of the wrong length is rejected outright
        assert!(try_decrypt_memo(&dk, &memo[..MEMO_LEN - 1], &c1).is_none());
    }

    #[test]
    fn note_opening_roundtrips_through_record() {
        let rec = new_note(777);
        let opening = note_opening(&rec).unwrap();
        assert_eq!(opening.value, 777);
        // the opening regenerates the stored commitment
        let c = zk::commitment(opening.nullifier, opening.value, opening.blinding);
        assert_eq!(hex::encode(c), rec.commitment);
    }
}
