//! ZKas merged mining, POOL SIDE ONLY — nothing in this file is Blockle
//! consensus, and no Blockle node ever calls it while validating a block.
//!
//! ZKas is a kHeavyHash chain that accepts a KASPA block as its proof of work
//! (AuxPoW). That is what makes true three-way merged mining possible: one
//! Kaspa job whose coinbase carries two commitments,
//!
//! ```text
//!   …/ZKM1<64 hex>BLK1<64 hex>
//! ```
//!
//! and one hash that is then offered to Kaspa, to ZKas and to BLOCK, each
//! against its own target. This module builds the ZKas half: the commitment
//! that goes into the Kaspa coinbase, and the witness that is attached to the
//! ZKas block when the hash clears ZKas's target.
//!
//! Every rule here is transcribed from the ZKas node source
//! (`consensus/core/src/auxpow.rs`, `consensus/pow/src/auxpow.rs`), post
//! security fork (`ZKM1`, mainnet DAA 6,983,500 — long past):
//!
//! 1. `nonce_free = header_hash(zkas_header with nonce = 0)` — timestamp kept.
//! 2. `commitment = blake2b-256 keyed "BlockHash"
//!                  ("zkas_aux_bind1" ‖ genesis ‖ nonce_free)`.
//! 3. The Kaspa coinbase payload carries `ZKM1` + lower-case hex of the
//!    commitment EXACTLY ONCE, and no legacy `ZKMM` commitment at all.
//! 4. Once the Kaspa header is solved, the ZKas block's nonce is set to the
//!    first 8 bytes (LE) of the Kaspa header's hash. The nonce is the binding:
//!    the ZKas block hash covers it, so one block has exactly one parent.
//! 5. The witness is borsh(`AuxPow { parent_header, parent_coinbase,
//!    coinbase_merkle_branch }`), hex, in the `auxPow` field of the header
//!    given to ZKas `submitBlock`.
//!
//! The byte layouts below are checked against the ZKas node's own decoder and
//! `check_pow_gated` (see `tests/zz_trio_zkas.rs` and its fixtures), because a
//! hand-transcribed layout that only round-trips through itself proves nothing.

use crate::kaspa::{KaspaCoinbase, KaspaHeader};

/// ZKas MAINNET genesis hash, which the commitment binds to so that work for
/// one ZKas network can never be replayed on another.
pub const ZKAS_MAINNET_GENESIS: [u8; 32] = [
    0xb6, 0x3f, 0x7f, 0xe8, 0xe5, 0x04, 0x02, 0xaf, 0x34, 0x79, 0x02, 0x65, 0xe2, 0x99, 0xbb, 0x1b,
    0xa6, 0x3e, 0x94, 0x3b, 0x91, 0xa5, 0x9a, 0x67, 0x0e, 0x59, 0x71, 0xb7, 0xa9, 0xe8, 0x4e, 0x6f,
];

const TAG_V1: &[u8; 4] = b"ZKM1";
const TAG_LEGACY: &[u8; 4] = b"ZKMM";
const HEX_LEN: usize = 64;

/// The header hash with the nonce zeroed and the timestamp KEPT.
///
/// Not `pre_pow_hash`, which zeroes both: ZKas binds the timestamp into the
/// commitment so a prover cannot re-time a block after the work is done.
pub fn nonce_free_hash(zkas_header: &KaspaHeader) -> [u8; 32] {
    let mut h = zkas_header.clone();
    h.nonce = 0;
    h.block_hash()
}

/// What the Kaspa coinbase must commit to for this ZKas block.
pub fn bound_commitment(genesis: &[u8; 32], nonce_free: &[u8; 32]) -> [u8; 32] {
    let mut st = blake2b_simd::Params::new()
        .hash_length(32)
        .key(b"BlockHash")
        .to_state();
    st.update(b"zkas_aux_bind1");
    st.update(genesis);
    st.update(nonce_free);
    let mut out = [0u8; 32];
    out.copy_from_slice(st.finalize().as_bytes());
    out
}

/// `ZKM1` + 64 LOWER-CASE hex characters. ZKas's scanner refuses upper case.
pub fn format_commitment(commitment: &[u8; 32]) -> String {
    let mut s = String::with_capacity(4 + HEX_LEN);
    s.push_str("ZKM1");
    for b in commitment {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

/// ZKas's own scanner, tag-parameterised: `None` unless the tag occurs exactly
/// once and is followed by 64 lower-case hex characters.
fn scan(payload: &[u8], tag: &[u8; 4]) -> Option<[u8; 32]> {
    let mut found: Option<[u8; 32]> = None;
    let mut i = 0usize;
    while i + tag.len() <= payload.len() {
        if payload[i..i + tag.len()] == *tag {
            if found.is_some() {
                return None;
            }
            let start = i + tag.len();
            let end = start + HEX_LEN;
            if end > payload.len() {
                return None;
            }
            let mut out = [0u8; 32];
            for (o, pair) in out.iter_mut().zip(payload[start..end].chunks(2)) {
                let nib = |c: u8| match c {
                    b'0'..=b'9' => Some(c - b'0'),
                    b'a'..=b'f' => Some(c - b'a' + 10),
                    _ => None,
                };
                *o = (nib(pair[0])? << 4) | nib(pair[1])?;
            }
            found = Some(out);
            i = start;
        } else {
            i += 1;
        }
    }
    found
}

/// The `ZKM1` commitment in a Kaspa coinbase payload, under the rule ZKas
/// applies: exactly one well-formed `ZKM1`, and NO well-formed legacy `ZKMM`
/// (ZKas refuses a parent that carries both forms).
///
/// A pool runs this on the template it is about to hand out. Finding out that
/// the commitment did not survive `extraData` only when a block is found and
/// refused is the one moment it must not happen.
pub fn find_commitment(payload: &[u8]) -> Option<[u8; 32]> {
    if scan(payload, TAG_LEGACY).is_some() {
        return None;
    }
    scan(payload, TAG_V1)
}

/// The nonce a ZKas block must carry once `parent` is solved.
pub fn nonce_binding(parent: &KaspaHeader) -> u64 {
    let h = parent.block_hash();
    u64::from_le_bytes(h[..8].try_into().expect("32-byte hash"))
}

// ── borsh, as the ZKas node's types lay it out ───────────────────────────────

fn put_u32(o: &mut Vec<u8>, v: usize) {
    o.extend_from_slice(&(v as u32).to_le_bytes());
}

/// `Uint192` is three u64 limbs, least significant first, each little-endian.
/// `blue_work` is held here as a minimal big-endian magnitude.
fn blue_work_limbs(be: &[u8]) -> Option<[u8; 24]> {
    if be.len() > 24 {
        return None;
    }
    let mut out = [0u8; 24];
    for (i, b) in be.iter().rev().enumerate() {
        out[i] = *b;
    }
    Some(out)
}

/// borsh(`Header`): cached hash, version, run-length-compressed parents, the
/// fixed fields, and `aux_pow: None`.
///
/// The parents are RUN-LENGTH ENCODED with CUMULATIVE counts — `[(3,[A]),
/// (5,[B])]` means levels 0–2 are `[A]` and 3–4 are `[B]` — and the decoder
/// refuses an encoding that is not fully compressed, so adjacent identical
/// levels must be merged here rather than written out one by one.
pub fn borsh_header(h: &KaspaHeader) -> Option<Vec<u8>> {
    if h.parents_by_level.len() > 255 {
        return None;
    }
    let mut runs: Vec<(u8, &Vec<[u8; 32]>)> = Vec::new();
    for (i, level) in h.parents_by_level.iter().enumerate() {
        let cum = (i + 1) as u8;
        match runs.last_mut() {
            Some((c, prev)) if *prev == level => *c = cum,
            _ => runs.push((cum, level)),
        }
    }

    let mut o = Vec::with_capacity(512);
    o.extend_from_slice(&h.block_hash());
    o.extend_from_slice(&h.version.to_le_bytes());
    put_u32(&mut o, runs.len());
    for (cum, level) in runs {
        o.push(cum);
        put_u32(&mut o, level.len());
        for p in level {
            o.extend_from_slice(p);
        }
    }
    o.extend_from_slice(&h.hash_merkle_root);
    o.extend_from_slice(&h.accepted_id_merkle_root);
    o.extend_from_slice(&h.utxo_commitment);
    o.extend_from_slice(&h.timestamp.to_le_bytes());
    o.extend_from_slice(&h.bits.to_le_bytes());
    o.extend_from_slice(&h.nonce.to_le_bytes());
    o.extend_from_slice(&h.daa_score.to_le_bytes());
    // NOTE the order: blue_work BEFORE blue_score in the struct, the reverse
    // of the order the two are hashed in.
    o.extend_from_slice(&blue_work_limbs(&h.blue_work)?);
    o.extend_from_slice(&h.blue_score.to_le_bytes());
    o.extend_from_slice(&h.pruning_point);
    o.push(0); // aux_pow: None — a Kaspa parent carries no witness of its own
    Some(o)
}

/// The transaction body as Kaspa hashes it for an ID: no signature scripts and
/// no mass, with the payload optionally left out (the v1 "rest" preimage).
fn id_preimage(cb: &KaspaCoinbase, with_payload: bool) -> Vec<u8> {
    let mut b = Vec::with_capacity(160 + cb.payload.len());
    b.extend_from_slice(&cb.version.to_le_bytes());
    b.extend_from_slice(&0u64.to_le_bytes()); // no inputs
    b.extend_from_slice(&(cb.outputs.len() as u64).to_le_bytes());
    for (amount, spkv, script, cov) in &cb.outputs {
        b.extend_from_slice(&amount.to_le_bytes());
        b.extend_from_slice(&spkv.to_le_bytes());
        b.extend_from_slice(&(script.len() as u64).to_le_bytes());
        b.extend_from_slice(script);
        if cb.version >= 1 {
            match cov {
                None => b.push(0),
                Some((ai, id)) => {
                    b.push(1);
                    b.extend_from_slice(&ai.to_le_bytes());
                    b.extend_from_slice(id);
                }
            }
        }
    }
    b.extend_from_slice(&cb.lock_time.to_le_bytes());
    b.extend_from_slice(&cb.subnetwork_id);
    b.extend_from_slice(&cb.gas.to_le_bytes());
    if with_payload {
        b.extend_from_slice(&(cb.payload.len() as u64).to_le_bytes());
        b.extend_from_slice(&cb.payload);
    } else {
        b.extend_from_slice(&0u64.to_le_bytes());
    }
    b
}

fn blake3_keyed(domain: &[u8], data: &[&[u8]]) -> [u8; 32] {
    let mut key = [0u8; 32];
    key[..domain.len()].copy_from_slice(domain);
    let mut h = blake3::Hasher::new_keyed(&key);
    for d in data {
        h.update(d);
    }
    *h.finalize().as_bytes()
}

/// Kaspa's TransactionID for a coinbase: blake2b `"TransactionID"` for
/// version 0, and the two-part blake3 construction for version ≥ 1.
///
/// ZKas does not consult the cached id of a witness coinbase, but the field is
/// stored and relayed verbatim, so it is computed properly rather than zeroed.
pub fn coinbase_tx_id(cb: &KaspaCoinbase) -> [u8; 32] {
    if cb.version == 0 {
        let mut st = blake2b_simd::Params::new()
            .hash_length(32)
            .key(b"TransactionID")
            .to_state();
        st.update(&id_preimage(cb, true));
        let mut out = [0u8; 32];
        out.copy_from_slice(st.finalize().as_bytes());
        out
    } else {
        let payload_digest = blake3_keyed(b"PayloadDigest", &[&cb.payload]);
        let rest_digest = blake3_keyed(b"TransactionRest", &[&id_preimage(cb, false)]);
        blake3_keyed(b"TransactionV1Id", &[&payload_digest, &rest_digest])
    }
}

/// borsh(`Transaction`) for a coinbase.
pub fn borsh_coinbase(cb: &KaspaCoinbase) -> Vec<u8> {
    let mut o = Vec::with_capacity(200 + cb.payload.len());
    o.extend_from_slice(&cb.version.to_le_bytes());
    put_u32(&mut o, 0); // inputs
    put_u32(&mut o, cb.outputs.len());
    for (amount, spkv, script, cov) in &cb.outputs {
        o.extend_from_slice(&amount.to_le_bytes());
        o.extend_from_slice(&spkv.to_le_bytes());
        put_u32(&mut o, script.len());
        o.extend_from_slice(script);
        match cov {
            None => o.push(0),
            Some((ai, id)) => {
                o.push(1);
                o.extend_from_slice(&ai.to_le_bytes());
                o.extend_from_slice(id);
            }
        }
    }
    o.extend_from_slice(&cb.lock_time.to_le_bytes());
    o.extend_from_slice(&cb.subnetwork_id);
    o.extend_from_slice(&cb.gas.to_le_bytes());
    put_u32(&mut o, cb.payload.len());
    o.extend_from_slice(&cb.payload);
    o.extend_from_slice(&cb.mass.to_le_bytes()); // storage_mass
    o.extend_from_slice(&coinbase_tx_id(cb)); // cached id
    o
}

/// borsh(`AuxPow`): the solved Kaspa header, its coinbase, and the merkle
/// siblings from the coinbase (leaf 0) up to the header's `hash_merkle_root`.
pub fn borsh_aux_pow(
    solved_parent: &KaspaHeader,
    parent_coinbase: &KaspaCoinbase,
    coinbase_branch: &[[u8; 32]],
) -> Option<Vec<u8>> {
    // ZKas caps the branch at 64 levels and refuses anything longer.
    if coinbase_branch.len() > 64 {
        return None;
    }
    let mut o = borsh_header(solved_parent)?;
    o.extend_from_slice(&borsh_coinbase(parent_coinbase));
    put_u32(&mut o, coinbase_branch.len());
    for s in coinbase_branch {
        o.extend_from_slice(s);
    }
    Some(o)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn header(levels: Vec<Vec<[u8; 32]>>) -> KaspaHeader {
        KaspaHeader {
            version: 2,
            parents_by_level: levels,
            hash_merkle_root: [1; 32],
            accepted_id_merkle_root: [2; 32],
            utxo_commitment: [3; 32],
            timestamp: 1_797_018_183_075,
            bits: 0x1a01_0203,
            nonce: 77,
            daa_score: 11,
            blue_score: 12,
            blue_work: vec![0x80, 0x03, 0x5d],
            pruning_point: [4; 32],
        }
    }

    #[test]
    fn the_commitment_round_trips_and_is_lower_case() {
        let c = bound_commitment(&[9; 32], &[7; 32]);
        let s = format_commitment(&c);
        assert_eq!(s.len(), 68);
        assert_eq!(s, s.to_lowercase().replacen("zkm1", "ZKM1", 1));
        assert_eq!(find_commitment(s.as_bytes()), Some(c));

        // Alongside BLOCK's tag, in either order, with a binary prefix.
        let blk = format!("BLK1{}", "ab".repeat(32));
        for joined in [format!("{s}{blk}"), format!("{blk}{s}")] {
            let mut payload = vec![0xff, 0x00, 0x13];
            payload.extend_from_slice(joined.as_bytes());
            assert_eq!(find_commitment(&payload), Some(c));
        }
    }

    #[test]
    fn ambiguous_or_malformed_commitments_are_refused() {
        let c = format_commitment(&[0xab; 32]);
        assert_eq!(find_commitment(format!("{c}{c}").as_bytes()), None, "two tags");
        assert_eq!(find_commitment(&c.as_bytes()[..60]), None, "truncated");
        let upper = format!("ZKM1{}", "AB".repeat(32));
        assert_eq!(find_commitment(upper.as_bytes()), None, "upper-case hex");
        let legacy = format!("ZKMM{}", "05".repeat(32));
        assert_eq!(
            find_commitment(format!("{c}{legacy}").as_bytes()),
            None,
            "ZKas refuses a parent carrying both forms"
        );
        assert_eq!(find_commitment(b"nothing here"), None);
    }

    #[test]
    fn the_nonce_free_hash_keeps_the_timestamp_and_drops_the_nonce() {
        let a = header(vec![vec![[8; 32]]]);
        let mut b = a.clone();
        b.nonce = 123_456;
        assert_eq!(nonce_free_hash(&a), nonce_free_hash(&b));
        let mut c = a.clone();
        c.timestamp += 1;
        assert_ne!(nonce_free_hash(&a), nonce_free_hash(&c));
        assert_ne!(nonce_free_hash(&a), a.pre_pow_hash(), "pre_pow zeroes the time too");
    }

    #[test]
    fn parents_are_run_length_compressed_with_cumulative_counts() {
        let (a, b) = ([0xaa; 32], [0xbb; 32]);
        // levels: [a], [a], [a], [b], [b], [a]  ->  (3,[a]) (5,[b]) (6,[a])
        let h = header(vec![vec![a], vec![a], vec![a], vec![b], vec![b], vec![a]]);
        let enc = borsh_header(&h).unwrap();
        let p = 32 + 2;
        assert_eq!(&enc[p..p + 4], &3u32.to_le_bytes(), "three runs");
        assert_eq!(enc[p + 4], 3);
        assert_eq!(enc[p + 4 + 1 + 4 + 32], 5);
        assert_eq!(enc[p + 4 + 2 * (1 + 4 + 32)], 6);
        assert_eq!(enc.len(), p + 4 + 3 * 37 + 96 + 8 + 4 + 8 + 8 + 24 + 8 + 32 + 1);
        assert_eq!(*enc.last().unwrap(), 0, "aux_pow: None");
        assert_eq!(&enc[..32], &h.block_hash(), "cached hash leads");
    }

    #[test]
    fn blue_work_becomes_little_endian_limbs() {
        let limbs = blue_work_limbs(&[0x01, 0x02, 0x03]).unwrap();
        assert_eq!(&limbs[..4], &[0x03, 0x02, 0x01, 0x00]);
        assert!(limbs[4..].iter().all(|b| *b == 0));
        assert!(blue_work_limbs(&[1; 25]).is_none());
    }

    #[test]
    fn the_nonce_binding_is_the_first_eight_bytes_of_the_parent_hash() {
        let h = header(vec![vec![[8; 32]]]);
        let hash = h.block_hash();
        assert_eq!(nonce_binding(&h).to_le_bytes(), hash[..8]);
    }
}
