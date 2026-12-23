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
    /// The note's value does not cover the payment amount plus the fee.
    Insufficient,
    /// The assembled transaction could not be serialized.
    Encode,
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
            ShieldedError::Insufficient => f.write_str("note value does not cover amount + fee"),
            ShieldedError::Encode => f.write_str("could not serialize the transaction"),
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

/// Deterministically derive a self-owned note's secrets from the wallet's
/// decapsulation key `dk` and a per-note `index`. Distinct personalization tags
/// (`BlklSf*`) keep these from ever colliding with the KEM-shared-secret note
/// derivation (`BlklNt*`). Because the inputs are the (secret) `dk` plus a small
/// integer, the secrets are UNLINKABLE to outsiders yet always reproducible by
/// the wallet — the fix for randomly-keyed notes whose secrets, once dropped,
/// stranded the funds forever.
fn derive_self_note_secrets(dk: &[u8], index: u64) -> ([BaseElement; 2], BaseElement) {
    let mut seed = Vec::with_capacity(dk.len() + 8);
    seed.extend_from_slice(dk);
    seed.extend_from_slice(&index.to_le_bytes());
    let kdf = |tag: &[u8]| -> BaseElement {
        let h = blockle_core::hash::blake2b_256_personal(tag, &seed);
        BaseElement::new(u128::from_le_bytes(h[..16].try_into().unwrap()))
    };
    ([kdf(b"BlklSfN0"), kdf(b"BlklSfN1")], kdf(b"BlklSfRr"))
}

/// Build a self-owned note of `value` base units with DETERMINISTIC secrets
/// derived from (`dk`, `index`). Used for shield-to-self outputs and for
/// transfer/unshield change — notes the wallet keeps but that carry no on-chain
/// memo. The caller persists `(index, value)` (both non-secret) so the note can
/// be re-derived from the seed alone; the raw secrets never need to be the sole
/// copy. Replaces the old OsRng `new_note`.
pub fn self_note(dk: &[u8], index: u64, value: u64) -> NoteSecret {
    let (nullifier, blinding) = derive_self_note_secrets(dk, index);
    let commitment = zk::commitment(nullifier, value, blinding);
    note_secret(nullifier, blinding, commitment, value)
}

/// Convert a stored [`NoteSecret`] into the prover's [`zk::NoteOpening`]
/// (byte-identical to the node's `note_opening`).
fn opening(note: &NoteSecret) -> Result<zk::NoteOpening, ShieldedError> {
    Ok(zk::NoteOpening {
        nullifier: zk::bytes_to_felts(&note.nullifier).map_err(|_| ShieldedError::BadLength)?,
        value: note.value,
        blinding: BaseElement::new(u128::from_le_bytes(note.blinding)),
    })
}

/// A fully-assembled, ready-to-submit shielded transfer.
#[derive(Debug, Clone)]
pub struct BuiltTransfer {
    /// The raw transaction: `hex(bincode(tx))`. Submit it verbatim via
    /// `submitrawtransaction [tx_hex]` or `/api/submit {"raw": tx_hex}`.
    pub tx_hex: String,
    /// The transaction id.
    pub txid: [u8; 32],
    /// The sender's change note — persist its secrets; it is spendable later.
    /// `value == 0` when the payment consumed the whole note (no real change).
    pub change_note: NoteSecret,
    /// The payment note's commitment (the recipient scans the on-chain memo).
    pub pay_commitment: [u8; 32],
}

/// Assemble a complete **hidden-amount** shielded transfer that spends `spend`
/// into a payment note (encrypted to `recipient_ek`, worth `pay_value`) and a
/// change note back to the sender, paying a public `fee`. `leaves` is the
/// current note-commitment tree (from a synced feed). Returns the raw tx plus
/// the change note to persist.
///
/// This does the ENTIRE consensus-critical assembly natively — including the
/// sighash over the exact `Transaction` layout and the STARK `prove_transfer` —
/// so the result is byte-identical to the node's `zsend` and the Dart side only
/// has to submit `tx_hex` and store `change_note`. Value conservation
/// (`spend = pay + change + fee`) is enforced by the proof.
///
/// NOTE: proving is CPU-heavy — run it off the UI thread/isolate.
pub fn build_transfer(
    spend: &NoteSecret,
    recipient_ek: &[u8],
    pay_value: u64,
    fee: u64,
    leaves: &[[u8; 32]],
    dk: &[u8],
    change_index: u64,
) -> Result<BuiltTransfer, ShieldedError> {
    let change_value = spend
        .value
        .checked_sub(pay_value)
        .and_then(|v| v.checked_sub(fee))
        .ok_or(ShieldedError::Insufficient)?;

    let tree = zk::NoteTree::from_leaves(leaves).map_err(|_| ShieldedError::Tree)?;
    let index = leaves
        .iter()
        .position(|l| *l == spend.commitment)
        .ok_or(ShieldedError::NoteNotFound)?;
    let branch = tree.branch(index).map_err(|_| ShieldedError::Tree)?;

    // Payment note (encrypted to the recipient) + change note (sender keeps).
    // The change note's secrets are DETERMINISTIC from (dk, change_index) so a
    // lost local record can be re-derived — it is never the sole copy.
    let (memo, pay_note) = encrypt_note_to(recipient_ek, pay_value)?;
    let change_note = self_note(dk, change_index, change_value);

    let old = opening(spend)?;
    let pay = opening(&pay_note)?;
    let change = opening(&change_note)?;

    let mut tx = blockle_core::Transaction {
        version: 1,
        inputs: vec![],
        outputs: vec![],
        coinbase_data: vec![],
        shielded: Some(blockle_core::ShieldedBundle {
            spends: vec![],
            outputs: vec![],
            transfers: vec![blockle_core::ShieldedTransfer {
                anchor: tree.root(),
                nullifier: spend.nullifier,
                commitment1: pay_note.commitment,
                commitment2: change_note.commitment,
                fee,
                memo,
                proof: vec![],
            }],
        }),
        contract: None,
    };
    // The sighash is taken over the tx with an EMPTY proof (the proof binds the
    // sighash via its transcript instead), exactly as the node does.
    let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
    let proof = zk::prove_transfer(&old, &pay, &change, fee, branch, index, sighash)
        .map_err(|e| ShieldedError::Prove(e.to_string()))?;
    tx.shielded.as_mut().unwrap().transfers[0].proof = proof;

    let txid = tx.txid();
    let raw = bincode::serialize(&tx).map_err(|_| ShieldedError::Encode)?;
    Ok(BuiltTransfer {
        tx_hex: hex::encode(raw),
        txid,
        change_note,
        pay_commitment: pay_note.commitment,
    })
}

/// A fully-assembled unshield (z→t) transaction.
#[derive(Debug, Clone)]
pub struct BuiltUnshield {
    /// The raw transaction: `hex(bincode(tx))`. Submit via `/api/submit`.
    pub tx_hex: String,
    /// The transaction id.
    pub txid: [u8; 32],
    /// The remainder kept as a PRIVATE change note — persist its secrets; it is
    /// spendable later. `value == 0` when the whole note left the pool.
    pub change_note: NoteSecret,
}

/// Assemble a complete **unshield** (z→t): spend `spend` and pay `amount` base
/// units to the transparent `recipient` (`block1…`) address, keeping any
/// remainder as a private change note, paying a public `fee`. `leaves` is the
/// current note-commitment tree (from a synced feed).
///
/// Unlike a z→z transfer this LEAVES the shielded pool, so the spent note's
/// value and the transparent output are PUBLIC on-chain — only the link to the
/// sender's other notes stays hidden (nullifier + STARK proof). No transparent
/// input and no ML-DSA signature: the STARK `prove_spend` is the sole
/// authorization. Byte-identical to the node's `unshield`.
///
/// NOTE: proving is CPU-heavy — run it off the UI thread/isolate.
pub fn build_unshield(
    spend: &NoteSecret,
    recipient: &str,
    amount: u64,
    fee: u64,
    leaves: &[[u8; 32]],
    dk: &[u8],
    change_index: u64,
) -> Result<BuiltUnshield, ShieldedError> {
    let change_value = spend
        .value
        .checked_sub(amount)
        .and_then(|v| v.checked_sub(fee))
        .ok_or(ShieldedError::Insufficient)?;
    let to = blockle_core::keys::decode_address(recipient).map_err(|_| ShieldedError::BadAddress)?;

    let tree = zk::NoteTree::from_leaves(leaves).map_err(|_| ShieldedError::Tree)?;
    let index = leaves
        .iter()
        .position(|l| *l == spend.commitment)
        .ok_or(ShieldedError::NoteNotFound)?;
    let branch = tree.branch(index).map_err(|_| ShieldedError::Tree)?;

    // Any remainder stays private as a change note with DETERMINISTIC secrets
    // from (dk, change_index) — re-derivable from the seed, never stranded.
    let change_note = self_note(dk, change_index, change_value);
    let mut z_outputs = vec![];
    if change_value > 0 {
        z_outputs.push(blockle_core::ShieldedOutput {
            commitment: change_note.commitment,
            value: change_value,
        });
    }

    let mut tx = blockle_core::Transaction {
        version: 1,
        inputs: vec![],
        outputs: vec![blockle_core::TxOutput { recipient: to, amount }],
        coinbase_data: vec![],
        shielded: Some(blockle_core::ShieldedBundle {
            spends: vec![blockle_core::ShieldedSpend {
                anchor: tree.root(),
                nullifier: spend.nullifier,
                value: spend.value,
                proof: vec![],
            }],
            outputs: z_outputs,
            transfers: vec![],
        }),
        contract: None,
    };
    // The sighash is taken with an EMPTY proof (the proof binds it via its
    // transcript), exactly as the node does.
    let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
    let nullifier = zk::bytes_to_felts(&spend.nullifier).map_err(|_| ShieldedError::BadLength)?;
    let value = BaseElement::new(spend.value as u128);
    let blinding = BaseElement::new(u128::from_le_bytes(spend.blinding));
    let proof = zk::prove_spend(nullifier, value, blinding, branch, index, sighash)
        .map_err(|e| ShieldedError::Prove(e.to_string()))?;
    tx.shielded.as_mut().unwrap().spends[0].proof = proof;

    let txid = tx.txid();
    let raw = bincode::serialize(&tx).map_err(|_| ShieldedError::Encode)?;
    Ok(BuiltUnshield {
        tx_hex: hex::encode(raw),
        txid,
        change_note,
    })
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
    fn build_transfer_is_consensus_valid_and_recipient_recovers_payment() {
        // Sender owns a 1000-unit note (its commitment is the only tree leaf).
        let (sender_ek, sender_dk) = keygen_from_root(b"sender seed").unwrap();
        let (sender_memo, spend) = encrypt_note_to(&sender_ek, 1000).unwrap();
        let _ = sender_memo; // the sender already holds `spend`
        let leaves = vec![spend.commitment];

        // Recipient's shielded key.
        let (recip_ek, recip_dk) = keygen_from_root(b"recipient seed").unwrap();

        // Pay 600, fee 100 → change 300. Change note is deterministic from dk+idx.
        let built = build_transfer(&spend, &recip_ek, 600, 100, &leaves, &sender_dk, 0).unwrap();
        assert_eq!(built.change_note.value, 300);
        assert!(!built.tx_hex.is_empty());
        // The change note is exactly what self_note re-derives — so it can be
        // rebuilt from the seed alone given (index, value).
        assert_eq!(built.change_note.commitment, self_note(&sender_dk, 0, 300).commitment);

        // Decode the raw tx exactly as a node would, and pull out the transfer.
        let raw = hex::decode(&built.tx_hex).unwrap();
        let tx: blockle_core::Transaction = bincode::deserialize(&raw).unwrap();
        let t = &tx.shielded.as_ref().unwrap().transfers[0];

        // The STARK proof verifies against the public inputs — i.e. consensus
        // would accept it. The sighash is recomputed from the decoded tx (the
        // proof is excluded from the sighash), so this is the node's exact check.
        let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
        let ok = zk::verify_transfer(
            &t.proof,
            zk::bytes_to_felts(&t.anchor).unwrap(),
            zk::bytes_to_felts(&t.nullifier).unwrap(),
            zk::bytes_to_felts(&t.commitment1).unwrap(),
            zk::bytes_to_felts(&t.commitment2).unwrap(),
            t.fee,
            sighash,
        );
        assert!(ok, "mobile-built transfer must verify under consensus rules");

        // The recipient scans the on-chain memo and recovers the 600 payment.
        let got = try_decrypt_memo(&recip_dk, &t.memo, &t.commitment1)
            .expect("recipient recovers the payment note");
        assert_eq!(got.value, 600);
        assert_eq!(got.commitment, built.pay_commitment);

        // Tamper check: a one-bit flip in the sighash must fail verification.
        let mut bad = tx.sighash();
        bad[0] ^= 1;
        assert!(!zk::verify_transfer(
            &t.proof,
            zk::bytes_to_felts(&t.anchor).unwrap(),
            zk::bytes_to_felts(&t.nullifier).unwrap(),
            zk::bytes_to_felts(&t.commitment1).unwrap(),
            zk::bytes_to_felts(&t.commitment2).unwrap(),
            t.fee,
            zk::bytes_to_felts_reduced(&bad),
        ));
    }

    #[test]
    fn build_unshield_is_consensus_valid_and_conserves_value() {
        // Own a 1000-unit note (its commitment is the only tree leaf).
        let (ek, dk) = keygen_from_root(b"unshield seed").unwrap();
        let (_memo, note) = encrypt_note_to(&ek, 1000).unwrap();
        let leaves = vec![note.commitment];

        // Withdraw 600 to a transparent block1… address, fee 100 → 300 stays shielded.
        let to = blockle_core::keys::encode_address(&[7u8; 32]);
        let built = build_unshield(&note, &to, 600, 100, &leaves, &dk, 0).unwrap();
        assert_eq!(built.change_note.value, 300);
        // The private change note is deterministic — re-derivable from the seed.
        assert_eq!(built.change_note.commitment, self_note(&dk, 0, 300).commitment);

        let raw = hex::decode(&built.tx_hex).unwrap();
        let tx: blockle_core::Transaction = bincode::deserialize(&raw).unwrap();
        let b = tx.shielded.as_ref().unwrap();
        let s = &b.spends[0];

        // Transparent output pays 600; the private change output is 300.
        assert_eq!(tx.outputs.len(), 1);
        assert_eq!(tx.outputs[0].amount, 600);
        assert_eq!(b.outputs.len(), 1);
        assert_eq!(b.outputs[0].value, 300);
        // Value conservation: spend.value == t_out + z_out + fee.
        assert_eq!(s.value, 600 + 300 + 100);

        // The STARK spend proof verifies under consensus public inputs — the
        // node's exact check (sighash recomputed from the decoded tx).
        let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
        assert!(
            zk::verify_spend(
                &s.proof,
                zk::bytes_to_felts(&s.anchor).unwrap(),
                zk::bytes_to_felts(&s.nullifier).unwrap(),
                BaseElement::new(s.value as u128),
                sighash,
            ),
            "mobile-built unshield must verify under consensus rules"
        );

        // Tamper: a one-bit flip in the sighash must fail verification.
        let mut bad = tx.sighash();
        bad[0] ^= 1;
        assert!(!zk::verify_spend(
            &s.proof,
            zk::bytes_to_felts(&s.anchor).unwrap(),
            zk::bytes_to_felts(&s.nullifier).unwrap(),
            BaseElement::new(s.value as u128),
            zk::bytes_to_felts_reduced(&bad),
        ));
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
    fn self_note_is_deterministic_unlinkable_and_spendable() {
        let (_ek, dk) = keygen_from_root(b"self-note seed").unwrap();

        // Deterministic: same (dk, index, value) → identical secrets every time.
        let a = self_note(&dk, 5, 1234);
        let b = self_note(&dk, 5, 1234);
        assert_eq!(a.commitment, b.commitment);
        assert_eq!(a.nullifier, b.nullifier);
        assert_eq!(a.blinding, b.blinding);

        // Distinct index, distinct value, or distinct dk → distinct notes.
        assert_ne!(a.nullifier, self_note(&dk, 6, 1234).nullifier);
        assert_ne!(a.commitment, self_note(&dk, 5, 1235).commitment);
        let (_ek2, dk2) = keygen_from_root(b"other seed").unwrap();
        assert_ne!(a.nullifier, self_note(&dk2, 5, 1234).nullifier);

        // Re-derivable from the seed alone (the recovery guarantee): rebuilding
        // from (dk, index, value) reproduces a byte-identical, spendable note.
        let rebuilt = self_note(&dk, 5, 1234);
        let leaves = vec![rebuilt.commitment];
        let sp = prove_note_spend(&rebuilt, &leaves, &[9u8; 32]).unwrap();
        assert_eq!(sp.value, 1234);
        assert!(!sp.proof.is_empty());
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
