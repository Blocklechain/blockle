//! Chain-state-INDEPENDENT shielded-wallet primitives for BLOCK.
//!
//! These are the pieces of the shielded ("z") wallet that need only keys and a
//! memo — NOT a synced view of the chain: post-quantum **ML-KEM-768** shielded
//! addresses (`zblockpk…`), deterministic note-secret derivation, and note memo
//! **encrypt** (to a recipient address) / **trial-decrypt** (scan your incoming
//! notes). They are extracted verbatim from the node wallet so the node and the
//! mobile wallet FFI share ONE implementation and produce byte-identical notes.
//!
//! What is deliberately NOT here (it needs a synced chain view — a light client
//! or full node): the note commitment tree + anchor, the nullifier set, picking
//! spendable notes, and building/verifying the STARK spend proof
//! (`blockle_zk::{prove_spend, prove_transfer}`). The mobile engine layers that
//! on top of these primitives plus a note/anchor feed.

use blockle_zk::{self as zk, BaseElement, StarkField};
use fips203::ml_kem_768;
use fips203::traits::{Decaps, Encaps, KeyGen, SerDes};

/// Human-readable prefix of a BLOCK shielded address (matches the node).
pub const ZADDR_PREFIX: &str = "zblockpk";
/// Memo wire layout: ML-KEM ciphertext || xor-encrypted value (8) || MAC tag (32).
pub const MEMO_LEN: usize = ml_kem_768::CT_LEN + 8 + 32;

/// Errors from the shielded primitives. Deliberately coarse — a caller never
/// needs to know which byte of an address was wrong, only that it was rejected.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShieldedError {
    /// The address was not a valid `zblockpk…` ML-KEM encapsulation key.
    BadAddress,
    /// A key/buffer had the wrong length for ML-KEM-768.
    BadLength,
    /// ML-KEM key generation failed (RNG failure).
    KeyGen,
    /// ML-KEM encapsulation failed.
    Encaps,
    /// The note commitment tree could not be built from the supplied leaves.
    Tree,
    /// The note to spend was not found among the supplied leaves (unconfirmed,
    /// or the leaf feed is stale).
    NoteNotFound,
    /// STARK spend proving failed (carries the prover's message).
    Prove(String),
}

impl core::fmt::Display for ShieldedError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            ShieldedError::BadAddress => f.write_str("invalid shielded address"),
            ShieldedError::BadLength => f.write_str("wrong key length for ML-KEM-768"),
            ShieldedError::KeyGen => f.write_str("shielded key generation failed"),
            ShieldedError::Encaps => f.write_str("shielded encapsulation failed"),
            ShieldedError::Tree => f.write_str("could not build the note tree"),
            ShieldedError::NoteNotFound => f.write_str("note not found in the current tree (unconfirmed or stale feed)"),
            ShieldedError::Prove(e) => write!(f, "spend proving failed: {e}"),
        }
    }
}
impl std::error::Error for ShieldedError {}

/// A note's secrets, as recovered by the recipient (scan) or created by the
/// sender (encrypt). Raw bytes throughout for a clean FFI boundary — the node's
/// hex-string `NoteRecord` is just a serialization of these same values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteSecret {
    /// 32-byte on-chain note commitment (the locator in the note tree).
    pub commitment: [u8; 32],
    /// 32-byte nullifier (secret until the note is spent).
    pub nullifier: [u8; 32],
    /// 16-byte blinding field element (little-endian).
    pub blinding: [u8; 16],
    /// Note value in base units (public in protocol v1).
    pub value: u64,
}

/// Generate a fresh ML-KEM-768 shielded keypair. Returns `(ek, dk)` as raw
/// bytes: `ek` is published in the shielded address, `dk` is spend-critical
/// secret material the wallet MUST persist encrypted (it is the incoming
/// viewing key — losing it loses the ability to detect and spend received
/// notes). Uses the OS RNG.
pub fn keygen() -> Result<(Vec<u8>, Vec<u8>), ShieldedError> {
    let (ek, dk) = ml_kem_768::KG::try_keygen().map_err(|_| ShieldedError::KeyGen)?;
    Ok((ek.into_bytes().to_vec(), dk.into_bytes().to_vec()))
}

/// Deterministically derive the shielded keypair from the wallet's root seed.
///
/// This is what a NON-CUSTODIAL wallet uses: the same mnemonic always produces
/// the same `zblockpk…` address and the same spend-critical `dk`, so shielded
/// funds survive a device loss — they are recoverable from the seed phrase
/// alone, exactly like every transparent chain. (The plain [`keygen`] above is
/// random and is kept only for ephemeral/testing use.)
///
/// FIPS 203 ML-KEM.KeyGen takes two independent 32-byte seeds `(d, z)`; we
/// derive each from `root` with a distinct personalization tag via the same
/// domain-separated blake2b the note secrets use, so the derivation is pinned
/// and cannot collide with any other key material derived from the seed.
pub fn keygen_from_root(root: &[u8]) -> Result<(Vec<u8>, Vec<u8>), ShieldedError> {
    let d = blockle_core::hash::blake2b_256_personal(b"BlklShKd", root);
    let z = blockle_core::hash::blake2b_256_personal(b"BlklShKz", root);
    let (ek, dk) = ml_kem_768::KG::keygen_from_seed(d, z);
    Ok((ek.into_bytes().to_vec(), dk.into_bytes().to_vec()))
}

/// Encode an ML-KEM encapsulation key as a `zblockpk…` shielded address.
pub fn encode_address(ek: &[u8]) -> String {
    format!("{ZADDR_PREFIX}{}", hex::encode(ek))
}

/// Decode a `zblockpk…` shielded address back to the ML-KEM encapsulation key,
/// validating the prefix and length.
pub fn decode_address(addr: &str) -> Result<Vec<u8>, ShieldedError> {
    let hexpart = addr.strip_prefix(ZADDR_PREFIX).ok_or(ShieldedError::BadAddress)?;
    let ek = hex::decode(hexpart).map_err(|_| ShieldedError::BadAddress)?;
    if ek.len() != ml_kem_768::EK_LEN {
        return Err(ShieldedError::BadLength);
    }
    Ok(ek)
}

/// Derive deterministic note secrets from a KEM shared secret — both sender and
/// recipient compute the same `(nullifier, blinding)`. (Byte-identical to the
/// node's `derive_note_secrets`.)
fn derive_note_secrets(ss: &[u8; 32]) -> ([BaseElement; 2], BaseElement) {
    let kdf = |tag: &[u8]| -> BaseElement {
        let h = blockle_core::hash::blake2b_256_personal(tag, ss);
        BaseElement::new(u128::from_le_bytes(h[..16].try_into().unwrap()))
    };
    ([kdf(b"BlklNtN0"), kdf(b"BlklNtN1")], kdf(b"BlklNtRr"))
}

/// Memo MAC tag binding the shared secret, the encrypted value and the note
/// commitment (byte-identical to the node's `memo_tag`).
fn memo_tag(ss: &[u8; 32], enc_v: &[u8; 8], commitment: &[u8; 32]) -> [u8; 32] {
    let mut data = Vec::with_capacity(72);
    data.extend_from_slice(ss);
    data.extend_from_slice(enc_v);
    data.extend_from_slice(commitment);
    blockle_core::hash::blake2b_256_personal(b"BlklNtTG", &data)
}

fn note_secret(
    nullifier: [BaseElement; 2],
    blinding: BaseElement,
    commitment: [u8; 32],
    value: u64,
) -> NoteSecret {
    NoteSecret {
        commitment,
        nullifier: zk::felts_to_bytes(&nullifier),
        blinding: blinding.as_int().to_le_bytes(),
        value,
    }
}

/// Encrypt a note of `value` to a recipient's shielded encapsulation key
/// (`ek_bytes`, as from [`decode_address`]). Returns the on-chain `memo` and the
/// `NoteSecret` the RECIPIENT will independently derive (the sender keeps no
/// copy). Byte-identical to the node's `encrypt_note_to`.
pub fn encrypt_note_to(ek_bytes: &[u8], value: u64) -> Result<(Vec<u8>, NoteSecret), ShieldedError> {
    let arr: [u8; ml_kem_768::EK_LEN] =
        ek_bytes.try_into().map_err(|_| ShieldedError::BadLength)?;
    let ek = ml_kem_768::EncapsKey::try_from_bytes(arr).map_err(|_| ShieldedError::BadAddress)?;
    let (ssk, ct) = ek.try_encaps().map_err(|_| ShieldedError::Encaps)?;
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
    Ok((memo, note_secret(nullifier, blinding, commitment, value)))
}

/// Trial-decrypt a transfer `memo` with this wallet's decapsulation key
/// (`dk_bytes`), given the on-chain note `commitment`. Returns the recovered
/// [`NoteSecret`] iff the memo was addressed to this key (the MAC and the
/// re-derived commitment must both match). This is the per-note scan step.
/// Byte-identical to the node's `try_decrypt_memo`.
pub fn try_decrypt_memo(dk_bytes: &[u8], memo: &[u8], commitment: &[u8; 32]) -> Option<NoteSecret> {
    if memo.len() != MEMO_LEN {
        return None;
    }
    let dk_arr: [u8; ml_kem_768::DK_LEN] = dk_bytes.try_into().ok()?;
    let dk = ml_kem_768::DecapsKey::try_from_bytes(dk_arr).ok()?;
    let ct_arr: [u8; ml_kem_768::CT_LEN] = memo[..ml_kem_768::CT_LEN].try_into().ok()?;
    let ct = ml_kem_768::CipherText::try_from_bytes(ct_arr).ok()?;
    let ss: [u8; 32] = dk.try_decaps(&ct).ok()?.into_bytes();
    let enc_v: [u8; 8] = memo[ml_kem_768::CT_LEN..ml_kem_768::CT_LEN + 8].try_into().ok()?;
    let tag: [u8; 32] = memo[ml_kem_768::CT_LEN + 8..].try_into().ok()?;
    if memo_tag(&ss, &enc_v, commitment) != tag {
        return None;
    }
    let pad = blockle_core::hash::blake2b_256_personal(b"BlklNtEV", &ss);
    let mut v_bytes = [0u8; 8];
    for i in 0..8 {
        v_bytes[i] = enc_v[i] ^ pad[i];
    }
    let value = u64::from_le_bytes(v_bytes);
    let (nullifier, blinding) = derive_note_secrets(&ss);
    if zk::commitment(nullifier, value, blinding) != *commitment {
        return None;
    }
    Some(note_secret(nullifier, blinding, *commitment, value))
}

/// The witness + STARK proof authorizing the spend of one shielded note — the
/// data a caller assembles into a `ShieldedSpend` in a transaction. (The caller
/// adds the transparent/shielded outputs, submits, and the chain verifies with
/// `blockle_zk::verify_spend`.)
#[derive(Debug, Clone)]
pub struct SpendProof {
    /// The note-tree root (anchor) the proof was built against.
    pub anchor: [u8; 32],
    /// The spent note's nullifier (published, prevents double-spend).
    pub nullifier: [u8; 32],
    /// The spent note's value (public in protocol v1).
    pub value: u64,
    /// The STARK proof bytes.
    pub proof: Vec<u8>,
}

/// Build a STARK spend proof for `note`, proving it is a member of the note
/// commitment tree formed by `leaves` and authorizing the transaction whose
/// sighash is `sighash` (32 bytes). The caller supplies the current `leaves`
/// from a synced feed — the phone holds no full node — and binds the proof to
/// the transaction it is building via `sighash`. This is the on-device proving
/// step of a shielded spend.
pub fn prove_note_spend(
    note: &NoteSecret,
    leaves: &[[u8; 32]],
    sighash: &[u8; 32],
) -> Result<SpendProof, ShieldedError> {
    let tree = zk::NoteTree::from_leaves(leaves).map_err(|_| ShieldedError::Tree)?;
    let index = leaves
        .iter()
        .position(|l| *l == note.commitment)
        .ok_or(ShieldedError::NoteNotFound)?;
    let branch = tree.branch(index).map_err(|_| ShieldedError::Tree)?;
    let nullifier = zk::bytes_to_felts(&note.nullifier).map_err(|_| ShieldedError::BadLength)?;
    let value = BaseElement::new(note.value as u128);
    let blinding = BaseElement::new(u128::from_le_bytes(note.blinding));
    let sighash_felts = zk::bytes_to_felts_reduced(sighash);
    let proof = zk::prove_spend(nullifier, value, blinding, branch, index, sighash_felts)
        .map_err(|e| ShieldedError::Prove(e.to_string()))?;
    Ok(SpendProof { anchor: tree.root(), nullifier: note.nullifier, value: note.value, proof })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn address_roundtrips_and_validates() {
        let (ek, _dk) = keygen().unwrap();
        let addr = encode_address(&ek);
        assert!(addr.starts_with(ZADDR_PREFIX));
        assert_eq!(decode_address(&addr).unwrap(), ek);
        assert_eq!(decode_address("btc1qxyz"), Err(ShieldedError::BadAddress));
        // right prefix, wrong length
        assert_eq!(decode_address("zblockpkdeadbeef"), Err(ShieldedError::BadLength));
    }

    #[test]
    fn keygen_from_root_is_deterministic_and_recoverable() {
        let root = b"wallet root seed material 0123456789";
        // Same seed -> same address AND same dk (so the mnemonic recovers funds).
        let (ek1, dk1) = keygen_from_root(root).unwrap();
        let (ek2, dk2) = keygen_from_root(root).unwrap();
        assert_eq!(ek1, ek2, "address must be deterministic from the seed");
        assert_eq!(dk1, dk2, "spend key must be deterministic from the seed");
        // A different seed -> a different key.
        let (ek3, _) = keygen_from_root(b"a different seed").unwrap();
        assert_ne!(ek1, ek3);
        // The derived key is a real, usable keypair: a note sent to its address
        // is recovered by its dk.
        let (memo, sent) = encrypt_note_to(&ek1, 42).unwrap();
        let got = try_decrypt_memo(&dk1, &memo, &sent.commitment).expect("recover");
        assert_eq!(got.value, 42);
    }

    #[test]
    fn note_encrypts_and_the_recipient_recovers_it() {
        let (ek, dk) = keygen().unwrap();
        let value = 123_456_789u64;
        let (memo, sent) = encrypt_note_to(&ek, value).unwrap();
        assert_eq!(memo.len(), MEMO_LEN);
        // The recipient (holding dk) recovers the exact same note.
        let got = try_decrypt_memo(&dk, &memo, &sent.commitment).expect("recipient recovers note");
        assert_eq!(got, sent);
        assert_eq!(got.value, value);
    }

    #[test]
    fn a_stranger_cannot_decrypt_the_note() {
        let (ek, _dk) = keygen().unwrap();
        let (_other_ek, other_dk) = keygen().unwrap();
        let (memo, sent) = encrypt_note_to(&ek, 42).unwrap();
        // Wrong decapsulation key: the MAC check fails -> None.
        assert_eq!(try_decrypt_memo(&other_dk, &memo, &sent.commitment), None);
    }

    #[test]
    fn a_tampered_commitment_is_rejected() {
        let (ek, dk) = keygen().unwrap();
        let (memo, sent) = encrypt_note_to(&ek, 7).unwrap();
        let mut bad = sent.commitment;
        bad[0] ^= 0xff;
        assert_eq!(try_decrypt_memo(&dk, &memo, &bad), None);
        // A truncated memo is rejected outright.
        assert_eq!(try_decrypt_memo(&dk, &memo[..MEMO_LEN - 1], &sent.commitment), None);
    }

    #[test]
    fn spend_proof_builds_and_verifies() {
        // Receive a note, then prove a spend of it and verify the proof the way
        // the chain would (blockle_zk::verify_spend) — the full on-device path.
        let (ek, _dk) = keygen().unwrap();
        let (_memo, note) = encrypt_note_to(&ek, 1_000).unwrap();
        // A tree with a decoy leaf + our note.
        let (ek2, _) = keygen().unwrap();
        let (_, decoy) = encrypt_note_to(&ek2, 5).unwrap();
        let leaves = vec![decoy.commitment, note.commitment];
        let sighash = [7u8; 32];

        let sp = prove_note_spend(&note, &leaves, &sighash).unwrap();
        assert_eq!(sp.value, 1_000);
        assert!(!sp.proof.is_empty());

        // Verify against the public inputs, exactly as consensus does.
        let tree = zk::NoteTree::from_leaves(&leaves).unwrap();
        let root = zk::bytes_to_felts(&tree.root()).unwrap();
        let nf = zk::bytes_to_felts(&note.nullifier).unwrap();
        let sh = zk::bytes_to_felts_reduced(&sighash);
        assert!(zk::verify_spend(&sp.proof, root, nf, BaseElement::new(1_000), sh));
        // A different sighash must NOT verify (the proof is bound to the tx).
        let sh2 = zk::bytes_to_felts_reduced(&[9u8; 32]);
        assert!(!zk::verify_spend(&sp.proof, root, nf, BaseElement::new(1_000), sh2));

        // A note not in the tree can't be proven.
        let (ek3, _) = keygen().unwrap();
        let (_, outsider) = encrypt_note_to(&ek3, 1).unwrap();
        assert!(matches!(
            prove_note_spend(&outsider, &leaves, &sighash),
            Err(ShieldedError::NoteNotFound)
        ));
    }

    #[test]
    fn values_survive_the_full_range() {
        let (ek, dk) = keygen().unwrap();
        for v in [0u64, 1, 210_000 * 100_000_000, u64::MAX] {
            let (memo, sent) = encrypt_note_to(&ek, v).unwrap();
            let got = try_decrypt_memo(&dk, &memo, &sent.commitment).unwrap();
            assert_eq!(got.value, v);
        }
    }
}
