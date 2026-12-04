//! Kaspa-native proof adapter: bit-exact kHeavyHash over a real Kaspa header.
//!
//! WHY THIS EXISTS. The `kheavyhash` lane already registered in this crate is a
//! Blockle-shaped variant: it takes a synthetic 80-byte bitcoin-family header and
//! reseeds the 64×64 matrix from the pre-hash on EVERY nonce. Kaspa does neither.
//! Kaspa derives the matrix once per job from `pre_pow_hash` (the header with
//! nonce and timestamp zeroed) via xoShiRo256++, and its header is a variable
//! length structure with multi-level parents, not 80 bytes. A Kaspa ASIC has the
//! per-job matrix wired into silicon, so it cannot produce work for the existing
//! lane at all — the rejection rate is 100%, and no stratum proxy can bridge it,
//! because the difference is the hash function and not the serialization.
//!
//! So this is a second, separate lane that verifies Kaspa's own PoW rules.
//!
//! CONFORMANCE. Every constant and every step below is taken from the canonical
//! implementation, not inferred:
//!   * `consensus/core/src/hashing/header.rs`  — field order, nonce/time override
//!   * `consensus/core/src/hashing/mod.rs`     — write_len / write_var_array /
//!                                               write_blue_work encodings
//!   * `consensus/pow/src/matrix.rs`           — matrix generation, rank, heavy_hash
//!   * `consensus/pow/src/xoshiro.rs`          — the PRNG
//!   * `domain/consensus/utils/hashes/domains.go` — cSHAKE256(N = "", S = domain)
//!                                               and blake2b-256 keyed "BlockHash"
//!
//! It is checked against real mainnet blocks (see the tests): for each, the
//! reproduced block hash must equal the hash the Kaspa network assigned it, and
//! its PoW must come out at or under the target its own `bits` encodes. A wrong
//! implementation fails that second check essentially always, because a mainnet
//! target demands tens of leading zero bits.

use tiny_keccak::{CShake, Hasher as KeccakHasher};

/// Longest `parents_by_level` Kaspa is permitted to present. Mainnet runs 56; the
/// cap exists so a hostile proof cannot make a verifier allocate without bound.
const MAX_PARENT_LEVELS: usize = 255;
/// Longest single level. Mainnet runs 16.
const MAX_PARENTS_PER_LEVEL: usize = 255;

/// A Kaspa block header, in the only encoding this chain accepts.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KaspaHeader {
    pub version: u16,
    pub parents_by_level: Vec<Vec<[u8; 32]>>,
    pub hash_merkle_root: [u8; 32],
    pub accepted_id_merkle_root: [u8; 32],
    pub utxo_commitment: [u8; 32],
    pub timestamp: u64,
    pub bits: u32,
    pub nonce: u64,
    pub daa_score: u64,
    pub blue_score: u64,
    /// Big-endian, leading zeros already stripped — the form Kaspa hashes.
    pub blue_work: Vec<u8>,
    pub pruning_point: [u8; 32],
}

/// Strictly parse the canonical encoding. Rejects anything it cannot re-emit
/// identically, so one header has exactly one valid byte string.
///
/// A permissive parser here would be a consensus bug, not a convenience: two
/// encodings of one header, or one encoding accepted by some nodes and not
/// others, splits the chain. Hence the exact-length requirement and the
/// no-leading-zero rule on blue_work.
pub fn parse_header(b: &[u8]) -> Option<KaspaHeader> {
    let mut p = 0usize;
    macro_rules! take {
        ($n:expr) => {{
            let n = $n;
            if p + n > b.len() {
                return None;
            }
            let s = &b[p..p + n];
            p += n;
            s
        }};
    }
    let version = u16::from_le_bytes(take!(2).try_into().ok()?);
    let levels = take!(1)[0] as usize;
    if levels == 0 || levels > MAX_PARENT_LEVELS {
        return None;
    }
    let mut parents_by_level = Vec::with_capacity(levels);
    for _ in 0..levels {
        let cnt = take!(1)[0] as usize;
        if cnt == 0 || cnt > MAX_PARENTS_PER_LEVEL {
            return None;
        }
        let mut level = Vec::with_capacity(cnt);
        for _ in 0..cnt {
            level.push(<[u8; 32]>::try_from(take!(32)).ok()?);
        }
        parents_by_level.push(level);
    }
    let hash_merkle_root = <[u8; 32]>::try_from(take!(32)).ok()?;
    let accepted_id_merkle_root = <[u8; 32]>::try_from(take!(32)).ok()?;
    let utxo_commitment = <[u8; 32]>::try_from(take!(32)).ok()?;
    let timestamp = u64::from_le_bytes(take!(8).try_into().ok()?);
    let bits = u32::from_le_bytes(take!(4).try_into().ok()?);
    let nonce = u64::from_le_bytes(take!(8).try_into().ok()?);
    let daa_score = u64::from_le_bytes(take!(8).try_into().ok()?);
    let blue_score = u64::from_le_bytes(take!(8).try_into().ok()?);
    let bw_len = take!(1)[0] as usize;
    if bw_len > 24 {
        return None; // blue_work is a 192-bit accumulator in Kaspa
    }
    let blue_work = take!(bw_len).to_vec();
    // Canonical: minimal big-endian. A leading zero byte would be a second
    // encoding of the same number, and Kaspa itself strips them before hashing.
    if blue_work.first() == Some(&0) {
        return None;
    }
    let pruning_point = <[u8; 32]>::try_from(take!(32)).ok()?;
    if p != b.len() {
        return None; // trailing bytes: reject rather than ignore
    }
    Some(KaspaHeader {
        version,
        parents_by_level,
        hash_merkle_root,
        accepted_id_merkle_root,
        utxo_commitment,
        timestamp,
        bits,
        nonce,
        daa_score,
        blue_score,
        blue_work,
        pruning_point,
    })
}

impl KaspaHeader {
    /// Re-emit the canonical encoding. `parse_header(h.encode()) == Some(h)`.
    pub fn encode(&self) -> Vec<u8> {
        let mut o = Vec::with_capacity(256 + 32 * 64);
        o.extend_from_slice(&self.version.to_le_bytes());
        o.push(self.parents_by_level.len() as u8);
        for level in &self.parents_by_level {
            o.push(level.len() as u8);
            for h in level {
                o.extend_from_slice(h);
            }
        }
        o.extend_from_slice(&self.hash_merkle_root);
        o.extend_from_slice(&self.accepted_id_merkle_root);
        o.extend_from_slice(&self.utxo_commitment);
        o.extend_from_slice(&self.timestamp.to_le_bytes());
        o.extend_from_slice(&self.bits.to_le_bytes());
        o.extend_from_slice(&self.nonce.to_le_bytes());
        o.extend_from_slice(&self.daa_score.to_le_bytes());
        o.extend_from_slice(&self.blue_score.to_le_bytes());
        o.push(self.blue_work.len() as u8);
        o.extend_from_slice(&self.blue_work);
        o.extend_from_slice(&self.pruning_point);
        o
    }

    /// blake2b-256 keyed `"BlockHash"` over Kaspa's header serialization, with
    /// `nonce` and `timestamp` substituted. This IS Kaspa's block hash function.
    fn hash_override_nonce_time(&self, nonce: u64, timestamp: u64) -> [u8; 32] {
        let mut st = blake2b_simd::Params::new()
            .hash_length(32)
            .key(b"BlockHash")
            .to_state();
        st.update(&self.version.to_le_bytes());
        // write_len is a u64 LE count — of LEVELS here, then of each level's len.
        st.update(&(self.parents_by_level.len() as u64).to_le_bytes());
        for level in &self.parents_by_level {
            st.update(&(level.len() as u64).to_le_bytes());
            for h in level {
                st.update(h);
            }
        }
        st.update(&self.hash_merkle_root);
        st.update(&self.accepted_id_merkle_root);
        st.update(&self.utxo_commitment);
        st.update(&timestamp.to_le_bytes());
        st.update(&self.bits.to_le_bytes());
        st.update(&nonce.to_le_bytes());
        st.update(&self.daa_score.to_le_bytes());
        st.update(&self.blue_score.to_le_bytes());
        // write_blue_work == write_var_bytes(minimal BE): u64 LE length, then bytes.
        st.update(&(self.blue_work.len() as u64).to_le_bytes());
        st.update(&self.blue_work);
        st.update(&self.pruning_point);
        let mut out = [0u8; 32];
        out.copy_from_slice(st.finalize().as_bytes());
        out
    }

    /// The hash the Kaspa network knows this block by.
    pub fn block_hash(&self) -> [u8; 32] {
        self.hash_override_nonce_time(self.nonce, self.timestamp)
    }

    /// The per-job value the matrix is derived from: the header with nonce and
    /// timestamp zeroed. This is exactly why a Kaspa ASIC can hold one matrix
    /// for a whole job, and why this lane had to be written separately.
    pub fn pre_pow_hash(&self) -> [u8; 32] {
        self.hash_override_nonce_time(0, 0)
    }

    /// Kaspa's kHeavyHash of this header. Compare against a target as a
    /// LITTLE-endian 256-bit integer — that is how Kaspa reads it
    /// (`Uint256::from_le_bytes`), and reading it big-endian silently inverts
    /// the difficulty comparison.
    pub fn pow_hash(&self) -> [u8; 32] {
        pow_from_pre(&self.pre_pow_hash(), self.timestamp, self.nonce)
    }
}

/// kHeavyHash from the three values a MINER actually holds.
///
/// A stratum job carries `pre_pow_hash` (as four little-endian u64 words) and a
/// timestamp; the miner supplies the nonce. It never sees a header. So this is
/// the real shape of the function, and `pow_hash` is the convenience wrapper —
/// not the other way round.
///
/// Exposing it matters for more than tidiness: without it, anything verifying
/// the wire format has to rebuild a `KaspaHeader` to reach the hash, which
/// means it can only compare the header against itself. With it, a client can
/// be written from the wire bytes alone — which is the only way to catch a word
/// order or endianness mistake, the failure where the miner hashes happily,
/// reports a sane hashrate, and never finds anything.
pub fn pow_from_pre(pre: &[u8; 32], timestamp: u64, nonce: u64) -> [u8; 32] {
    let matrix = Matrix::generate(pre);
    let first = pow_cshake(pre, timestamp, nonce);
    matrix.heavy_hash(&first)
}

/// cSHAKE256(N = "", S = "ProofOfWorkHash") over the 80-byte work order:
/// `pre_pow_hash(32) || timestamp(8 LE) || zeros(32) || nonce(8 LE)`.
fn pow_cshake(pre: &[u8; 32], timestamp: u64, nonce: u64) -> [u8; 32] {
    let mut buf = [0u8; 80];
    buf[0..32].copy_from_slice(pre);
    buf[32..40].copy_from_slice(&timestamp.to_le_bytes());
    // buf[40..72] stays zero — the padding Kaspa folds into its precomputed state.
    buf[72..80].copy_from_slice(&nonce.to_le_bytes());
    let mut h = CShake::v256(b"", b"ProofOfWorkHash");
    h.update(&buf);
    let mut out = [0u8; 32];
    h.finalize(&mut out);
    out
}

/// xoShiRo256++, seeded from the four little-endian u64 words of `pre_pow_hash`.
struct XoShiRo {
    s: [u64; 4],
}

impl XoShiRo {
    fn new(seed: &[u8; 32]) -> Self {
        let mut s = [0u64; 4];
        for (i, w) in s.iter_mut().enumerate() {
            *w = u64::from_le_bytes(seed[i * 8..i * 8 + 8].try_into().expect("8 bytes"));
        }
        Self { s }
    }

    fn next_u64(&mut self) -> u64 {
        let s = &mut self.s;
        let res = s[0].wrapping_add(s[0].wrapping_add(s[3]).rotate_left(23));
        let t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = s[3].rotate_left(45);
        res
    }
}

/// A 64×64 matrix of nibbles over GF(16), regenerated until it is full rank.
struct Matrix([[u16; 64]; 64]);

impl Matrix {
    /// Draw matrices from the PRNG until one has rank 64.
    ///
    /// The retry loop is part of the hash: skipping the rank test would give a
    /// different matrix for some headers, hence a different PoW, hence rejecting
    /// blocks Kaspa accepted. The loop terminates with overwhelming probability
    /// on the first or second draw — a random 64×64 GF(16) matrix is singular
    /// with probability under 7%.
    fn generate(pre: &[u8; 32]) -> Self {
        let mut g = XoShiRo::new(pre);
        loop {
            let m = Self::draw(&mut g);
            if m.rank() == 64 {
                return m;
            }
        }
    }

    fn draw(g: &mut XoShiRo) -> Self {
        let mut m = [[0u16; 64]; 64];
        for row in m.iter_mut() {
            let mut val = 0u64;
            for (j, cell) in row.iter_mut().enumerate() {
                let shift = j % 16;
                if shift == 0 {
                    val = g.next_u64();
                }
                *cell = ((val >> (4 * shift)) & 0x0F) as u16;
            }
        }
        Self(m)
    }

    /// Rank by Gaussian elimination in f64, matching the reference exactly —
    /// including that it is floating point and uses EPS rather than exact GF(16)
    /// arithmetic.
    ///
    /// This is deliberately a transliteration and not an improvement. An "obvious"
    /// rewrite to exact arithmetic would be more correct in the abstract and WRONG
    /// here: it could disagree with the reference on a near-singular draw, pick a
    /// different matrix, and reject a valid Kaspa block. The operation order is
    /// preserved for the same reason — f64 is deterministic, but only per order of
    /// operations.
    fn rank(&self) -> usize {
        const EPS: f64 = 1e-9;
        let mut m = [[0f64; 64]; 64];
        for (dst, src) in m.iter_mut().zip(self.0.iter()) {
            for (d, &s) in dst.iter_mut().zip(src.iter()) {
                *d = f64::from(s);
            }
        }
        let mut rank = 0usize;
        let mut row_selected = [false; 64];
        for i in 0..64 {
            let mut j = 0usize;
            while j < 64 {
                if !row_selected[j] && m[j][i].abs() > EPS {
                    break;
                }
                j += 1;
            }
            if j != 64 {
                rank += 1;
                row_selected[j] = true;
                for p in (i + 1)..64 {
                    m[j][p] /= m[j][i];
                }
                for k in 0..64 {
                    if k != j && m[k][i].abs() > EPS {
                        for p in (i + 1)..64 {
                            m[k][p] -= m[j][p] * m[k][i];
                        }
                    }
                }
            }
        }
        rank
    }

    /// Matrix × nibble-vector, truncate each sum to its bits 10..14, recombine to
    /// bytes, xor with the input, then cSHAKE256(N = "", S = "HeavyHash").
    fn heavy_hash(&self, h: &[u8; 32]) -> [u8; 32] {
        let mut vec = [0u16; 64];
        for (i, &b) in h.iter().enumerate() {
            vec[2 * i] = u16::from(b >> 4);
            vec[2 * i + 1] = u16::from(b & 0x0F);
        }
        let mut product = [0u8; 32];
        for (i, out) in product.iter_mut().enumerate() {
            let mut s1: u16 = 0;
            let mut s2: u16 = 0;
            for (j, &v) in vec.iter().enumerate() {
                // Max per sum is 64*15*15 = 14_400, so u16 cannot overflow.
                s1 += self.0[2 * i][j] * v;
                s2 += self.0[2 * i + 1][j] * v;
            }
            *out = (((s1 >> 10) << 4) as u8) | ((s2 >> 10) as u8);
        }
        for (p, hb) in product.iter_mut().zip(h.iter()) {
            *p ^= hb;
        }
        let mut f = CShake::v256(b"", b"HeavyHash");
        f.update(&product);
        let mut out = [0u8; 32];
        f.finalize(&mut out);
        out
    }
}


// ---------------------------------------------------------------------------
// The commitment side: proving a BLOCK header hash is committed by this Kaspa
// block.
//
// Kaspa has no Bitcoin-style coinbase script to carry the Namecoin magic, so the
// commitment rides in the coinbase PAYLOAD and is proven into the header's
// `hash_merkle_root`. That root is covered by `pre_pow_hash`, which is what the
// matrix and therefore the PoW is derived from, so a miner cannot alter the
// commitment without redoing the work.
//
// ERA INDEPENDENCE, FOR FREE. Kaspa has two transaction-hash rules either side of
// its Crescendo fork (`hash` vs `hash_pre_crescendo`, differing in whether the
// mass field is committed). We do not detect which era a parent belongs to and we
// do not need to: the leaf is computed under ONE rule and must fold to the root
// the header already published. Under the wrong rule it simply does not fold, and
// the lane fails closed. No era oracle, no chance of accepting a proof whose rule
// we guessed.

/// blake2b-256 keyed `"MerkleBranchHash"` over `left || right` — Kaspa's internal
/// merkle node.
fn merkle_node(left: &[u8; 32], right: &[u8; 32]) -> [u8; 32] {
    let mut st = blake2b_simd::Params::new()
        .hash_length(32)
        .key(b"MerkleBranchHash")
        .to_state();
    st.update(left);
    st.update(right);
    let mut out = [0u8; 32];
    out.copy_from_slice(st.finalize().as_bytes());
    out
}

/// Fold the coinbase leaf up to `hash_merkle_root` using the supplied siblings.
///
/// The coinbase is always transaction 0, so it is the LEFT child at every level
/// and the sibling is always on the right. That is enforced rather than
/// parameterised: accepting an index would let a prover fold some other
/// transaction of the block, and only the coinbase payload is a place the pool
/// controls and commits to.
fn fold_coinbase_to_root(leaf: &[u8; 32], siblings: &[[u8; 32]]) -> [u8; 32] {
    let mut acc = *leaf;
    for sib in siblings {
        acc = merkle_node(&acc, sib);
    }
    acc
}

/// Tag that introduces a Blockle commitment inside a Kaspa coinbase payload.
///
/// WHY A TEXT TAG AND NOT THE NAMECOIN BLOB. Kaspa pools write coinbase extra
/// data through `getBlockTemplate`'s `extraData`, which is declared `string` in
/// rpc.proto — a protobuf3 string, so it MUST be valid UTF-8. The classic
/// merged-mining commitment (`fabe6d6d` magic, 32-byte root, size, nonce) is raw
/// binary and cannot survive that field at all. Hex is the only form that both
/// fits the wire type and stays readable to a human reading a block explorer.
///
/// AND WHY ONLY 32 BYTES OF PAYLOAD. The budget is tight and fixed by Kaspa
/// consensus: `max_coinbase_payload_len` is 204, of which 19 are the coinbase
/// header (blue score 8 + subsidy 8 + script version 2 + script length 1), ~34
/// are the payout script, and kaspad prepends its own version string. That
/// leaves roughly 145 bytes of extra data, and a Kaspa miner merge-mining Zkas
/// has already spent 68 of them on `ZKM1` + 64 hex. 68 bytes is what is left to
/// us, so the commitment is one hash and nothing else — no aux merkle root, no
/// tree size, no nonce. There is no room for a multi-chain commitment tree, so
/// this lane commits the BLOCK header hash DIRECTLY.
const COMMIT_TAG: &[u8] = b"BLK1";
/// `BLK1` + 64 hex characters.
const COMMIT_LEN: usize = 4 + 64;

/// Find the BLOCK header hash committed in a Kaspa coinbase payload.
///
/// The tag may appear ANYWHERE in the payload and must appear EXACTLY ONCE.
///
/// Position is deliberately not fixed. A miner's payload already carries other
/// chains' commitments (Zkas writes `ZKM1` + 64 hex) plus kaspad's version
/// prefix, and demanding a fixed offset would make Blockle and Zkas mutually
/// exclusive on the same hardware — which would defeat the point of the lane.
///
/// Exactly once, though, is a soundness requirement rather than a convenience.
/// Two tags would let one proof name two different BLOCK headers and claim
/// whichever one happened to win, so a second occurrence is a rejection, not a
/// "first wins".
/// The pre-112,000 rule, kept ONLY so a block below the fix height validates
/// exactly as it did when it was mined.
///
/// In practice that set is empty — no Kaspa-parented block was ever accepted,
/// because this is the function that made all of them impossible — but a
/// consensus rule that changes at a height must still be able to answer for
/// the heights below it.
pub fn find_block_commitment_legacy_utf8(payload: &[u8]) -> Option<[u8; 32]> {
    // THE BUG. The payload arrives inside a protobuf `string`, which led to the
    // conclusion that the whole payload must be UTF-8. Only the trailing EXTRA
    // DATA is that string; Kaspa builds the full payload around it as binary —
    // blue score (8 bytes LE), subsidy (8), script version (2), script length
    // (1), then the payout script, and a P2PK script's final byte is `0xAC`,
    // which is not valid UTF-8 by itself. So this returned None for every real
    // coinbase and the lane could not mine at all.
    core::str::from_utf8(payload).ok()?;
    find_block_commitment(payload)
}

pub fn find_block_commitment(payload: &[u8]) -> Option<[u8; 32]> {
    // SEARCHED AS BYTES. The tag and the 64 hex characters after it are ASCII,
    // so they are found the same way whatever surrounds them, and the binary
    // coinbase header in front of the extra data is simply skipped over rather
    // than disqualifying the payload.
    //
    // The "exactly once" rule still counts TAG occurrences, not well-formed
    // commitments. A stray `BLK1` that is not followed by 64 hex names no
    // block and could safely be ignored, but counting it keeps this rule
    // identical to the one reviewed for soundness, and the cost of the
    // conservative reading falls only on a miner who put the four bytes in
    // their own payout script.
    let bytes = payload;

    let mut found: Option<usize> = None;
    let mut i = 0usize;
    while i + COMMIT_TAG.len() <= bytes.len() {
        if &bytes[i..i + COMMIT_TAG.len()] == COMMIT_TAG {
            if found.is_some() {
                return None; // a second tag: ambiguous, reject
            }
            found = Some(i);
            i += COMMIT_TAG.len();
        } else {
            i += 1;
        }
    }
    let start = found?;
    if start + COMMIT_LEN > bytes.len() {
        return None; // tag present but the hash is truncated
    }
    let hex = &bytes[start + COMMIT_TAG.len()..start + COMMIT_LEN];
    let mut out = [0u8; 32];
    for (o, pair) in out.iter_mut().zip(hex.chunks(2)) {
        let hi = (pair[0] as char).to_digit(16)?;
        let lo = (pair[1] as char).to_digit(16)?;
        *o = ((hi << 4) | lo) as u8;
    }
    Some(out)
}

/// Render a commitment for a pool to place in its Kaspa coinbase extra data.
/// Lower-case hex; the verifier accepts either case.
pub fn format_block_commitment(block_hash: &[u8; 32]) -> String {
    let mut s = String::with_capacity(COMMIT_LEN);
    s.push_str("BLK1");
    for b in block_hash {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

/// A Kaspa coinbase transaction, in the only encoding this chain accepts.
///
/// Only coinbases are representable: there is no input list, because a Kaspa
/// coinbase has none. A proof therefore cannot smuggle in some other transaction
/// even before the index-0 rule above applies.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KaspaCoinbase {
    pub version: u16,
    /// (amount, script_public_key version, script, covenant)
    pub outputs: Vec<(u64, u16, Vec<u8>, Option<(u16, [u8; 32])>)>,
    pub lock_time: u64,
    pub subnetwork_id: [u8; 20],
    pub gas: u64,
    pub payload: Vec<u8>,
    /// Consensus requires a coinbase to commit zero mass; carried so the hash
    /// can be reproduced exactly, and checked on parse.
    pub mass: u64,
}

const MAX_COINBASE_OUTPUTS: usize = 255;
const MAX_SCRIPT_LEN: usize = 255;
const MAX_PAYLOAD_LEN: usize = 16 * 1024;

pub fn parse_coinbase(b: &[u8]) -> Option<KaspaCoinbase> {
    let mut p = 0usize;
    macro_rules! take {
        ($n:expr) => {{
            let n = $n;
            if p + n > b.len() {
                return None;
            }
            let s = &b[p..p + n];
            p += n;
            s
        }};
    }
    let version = u16::from_le_bytes(take!(2).try_into().ok()?);
    let n_out = take!(1)[0] as usize;
    if n_out == 0 || n_out > MAX_COINBASE_OUTPUTS {
        return None;
    }
    let mut outputs = Vec::with_capacity(n_out);
    for _ in 0..n_out {
        let amount = u64::from_le_bytes(take!(8).try_into().ok()?);
        let spk_version = u16::from_le_bytes(take!(2).try_into().ok()?);
        let slen = take!(1)[0] as usize;
        if slen > MAX_SCRIPT_LEN {
            return None;
        }
        let script = take!(slen).to_vec();
        let covenant = match take!(1)[0] {
            0 => None,
            1 => {
                // Only version >= 1 commits a covenant at all; a flag on a v0
                // output would be a field the hash never reads, i.e. a second
                // encoding of the same transaction.
                if version < 1 {
                    return None;
                }
                let ai = u16::from_le_bytes(take!(2).try_into().ok()?);
                Some((ai, <[u8; 32]>::try_from(take!(32)).ok()?))
            }
            _ => return None,
        };
        outputs.push((amount, spk_version, script, covenant));
    }
    let lock_time = u64::from_le_bytes(take!(8).try_into().ok()?);
    let subnetwork_id = <[u8; 20]>::try_from(take!(20)).ok()?;
    let gas = u64::from_le_bytes(take!(8).try_into().ok()?);
    let plen = u16::from_le_bytes(take!(2).try_into().ok()?) as usize;
    if plen > MAX_PAYLOAD_LEN {
        return None;
    }
    let payload = take!(plen).to_vec();
    let mass = u64::from_le_bytes(take!(8).try_into().ok()?);
    // Kaspa consensus requires coinbase mass == 0, and the whole reason the
    // coinbase hash is stable across the Crescendo change is that it is zero.
    // A non-zero value here is not a coinbase.
    if mass != 0 {
        return None;
    }
    if p != b.len() {
        return None;
    }
    Some(KaspaCoinbase {
        version,
        outputs,
        lock_time,
        subnetwork_id,
        gas,
        payload,
        mass,
    })
}

impl KaspaCoinbase {
    pub fn encode(&self) -> Vec<u8> {
        let mut o = Vec::with_capacity(128 + self.payload.len());
        o.extend_from_slice(&self.version.to_le_bytes());
        o.push(self.outputs.len() as u8);
        for (amount, spkv, script, cov) in &self.outputs {
            o.extend_from_slice(&amount.to_le_bytes());
            o.extend_from_slice(&spkv.to_le_bytes());
            o.push(script.len() as u8);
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
        o.extend_from_slice(&self.lock_time.to_le_bytes());
        o.extend_from_slice(&self.subnetwork_id);
        o.extend_from_slice(&self.gas.to_le_bytes());
        o.extend_from_slice(&(self.payload.len() as u16).to_le_bytes());
        o.extend_from_slice(&self.payload);
        o.extend_from_slice(&self.mass.to_le_bytes());
        o
    }

    /// Kaspa's TransactionHash (NOT TransactionID — this one commits the
    /// signature scripts and the mass, and it is what `hash_merkle_root` is
    /// built from). blake2b-256 keyed `"TransactionHash"`.
    pub fn tx_hash(&self) -> [u8; 32] {
        let mut st = blake2b_simd::Params::new()
            .hash_length(32)
            .key(b"TransactionHash")
            .to_state();
        st.update(&self.version.to_le_bytes());
        // A coinbase has no inputs: write_len(0).
        st.update(&0u64.to_le_bytes());
        st.update(&(self.outputs.len() as u64).to_le_bytes());
        for (amount, spkv, script, cov) in &self.outputs {
            st.update(&amount.to_le_bytes());
            st.update(&spkv.to_le_bytes());
            st.update(&(script.len() as u64).to_le_bytes());
            st.update(script);
            if self.version >= 1 {
                match cov {
                    None => st.update(&[0u8]),
                    Some((ai, id)) => {
                        st.update(&[1u8]);
                        st.update(&ai.to_le_bytes());
                        st.update(id)
                    }
                };
            }
        }
        st.update(&self.lock_time.to_le_bytes());
        st.update(&self.subnetwork_id);
        st.update(&self.gas.to_le_bytes());
        st.update(&(self.payload.len() as u64).to_le_bytes());
        st.update(&self.payload);
        // FULL encoding: v>=1 always commits mass; v0 only when non-zero, and a
        // coinbase's is zero, which is why the two eras agree for v0 coinbases.
        if self.version >= 1 {
            st.update(&self.mass.to_le_bytes());
        } else if self.mass > 0 {
            st.update(&self.mass.to_le_bytes());
        }
        let mut out = [0u8; 32];
        out.copy_from_slice(st.finalize().as_bytes());
        out
    }
}

/// Kaspa's internal merkle node. Exposed so a pool can rebuild the tree a
/// template implies; `fold_coinbase_to_root` is the verifier's half.
pub fn merkle_node_hash(left: &[u8; 32], right: &[u8; 32]) -> [u8; 32] {
    merkle_node(left, right)
}

/// Kaspa's `hash_merkle_root` over a block's transaction hashes, in order.
///
/// Odd layers pad on the RIGHT with the zero hash, which is what Kaspa's
/// next-power-of-two construction amounts to: a missing right child hashes as
/// zero, and a wholly missing left subtree never arises on the coinbase's path.
pub fn merkle_root_of(leaves: &[[u8; 32]]) -> [u8; 32] {
    if leaves.is_empty() {
        return [0u8; 32];
    }
    let mut layer = leaves.to_vec();
    while layer.len() > 1 {
        layer = layer
            .chunks(2)
            .map(|pair| merkle_node(&pair[0], pair.get(1).unwrap_or(&[0u8; 32])))
            .collect();
    }
    layer[0]
}

/// The siblings on the path from transaction 0 up to `hash_merkle_root`.
///
/// The coinbase is transaction 0, so it is the LEFT child at every level and
/// every sibling is on the right — which is exactly the shape
/// `fold_coinbase_to_root` enforces rather than parameterises.
pub fn coinbase_merkle_branch(leaves: &[[u8; 32]]) -> Vec<[u8; 32]> {
    let mut branch = Vec::new();
    if leaves.is_empty() {
        return branch;
    }
    let mut layer = leaves.to_vec();
    while layer.len() > 1 {
        branch.push(*layer.get(1).unwrap_or(&[0u8; 32]));
        layer = layer
            .chunks(2)
            .map(|pair| merkle_node(&pair[0], pair.get(1).unwrap_or(&[0u8; 32])))
            .collect();
    }
    branch
}

/// Does `coinbase` sit in `header.hash_merkle_root` as transaction 0, given
/// `siblings`?
pub fn coinbase_is_in_block(
    header: &KaspaHeader,
    coinbase: &KaspaCoinbase,
    siblings: &[[u8; 32]],
) -> bool {
    fold_coinbase_to_root(&coinbase.tx_hash(), siblings) == header.hash_merkle_root
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::U256;

    /// Golden vectors: REAL Kaspa mainnet blocks, captured from api.kaspa.org.
    ///
    /// Each one pins two independent things. The block hash pins the header
    /// serialization byte-for-byte — get one field, order or width wrong and it
    /// cannot match. The PoW-under-target check pins the whole kHeavyHash chain:
    /// pre_pow_hash, the xoShiRo seeding, the matrix draw AND its rank retry, the
    /// two cSHAKE domains, the >>10 truncation and the little-endian comparison.
    /// These blocks were accepted by the Kaspa network, so a correct verifier must
    /// find them valid; an incorrect one produces an essentially random 256-bit
    /// value, which clears a mainnet target with probability near zero.
    struct Vector {
        header: &'static str, // canonical encoding, hex
        block_hash: &'static str,
        pre_pow_hash: &'static str,
        pow_hash: &'static str,
    }

    include!("kaspa_vectors.rs");

    /// Coinbase vectors from blocks containing ONLY a coinbase. For those the
    /// merkle tree is one leaf, so the block's published `hash_merkle_root` IS
    /// the coinbase TransactionHash — isolating the transaction encoding from the
    /// tree and pinning it to a value Kaspa itself produced.
    struct CoinbaseVector {
        coinbase: &'static str,
        tx_hash: &'static str,
        #[allow(dead_code)]
        block: &'static str,
    }

    include!("kaspa_cb_vectors.rs");

    #[test]
    fn coinbase_tx_hash_matches_mainnet() {
        assert!(!COINBASE_VECTORS.is_empty());
        for (n, v) in COINBASE_VECTORS.iter().enumerate() {
            let bytes = unhex(v.coinbase);
            let cb = parse_coinbase(&bytes).unwrap_or_else(|| panic!("cb {n}: parse"));
            assert_eq!(cb.encode(), bytes, "cb {n}: encoding is not canonical");
            assert_eq!(hex(&cb.tx_hash()), v.tx_hash, "cb {n}: TransactionHash");
        }
    }

    #[test]
    fn a_single_leaf_tree_is_the_leaf_so_an_empty_branch_proves_it() {
        // Reconstruct the 1-transaction case the vectors come from: with no
        // siblings the fold must return the leaf itself.
        let cb = parse_coinbase(&unhex(COINBASE_VECTORS[0].coinbase)).expect("parse");
        let leaf = cb.tx_hash();
        assert_eq!(fold_coinbase_to_root(&leaf, &[]), leaf);
    }

    #[test]
    fn commitment_binds_to_the_header_root() {
        let cb = parse_coinbase(&unhex(COINBASE_VECTORS[0].coinbase)).expect("parse");
        let mut h = parse_header(&unhex(VECTORS[0].header)).expect("parse");
        // Point the header at this coinbase as a single-transaction block.
        h.hash_merkle_root = cb.tx_hash();
        assert!(coinbase_is_in_block(&h, &cb, &[]), "must verify");

        // Any change to the payload — which is where the BLOCK commitment lives —
        // must break the binding. This is the property the whole lane rests on.
        let mut tampered = cb.clone();
        tampered.payload.push(0xff);
        assert!(
            !coinbase_is_in_block(&h, &tampered, &[]),
            "a changed coinbase payload must not still verify"
        );
    }

    // ---- the BLK1 payload commitment -------------------------------------

    const H: [u8; 32] = [
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e,
        0x0f, 0x10,
    ];

    #[test]
    fn commitment_round_trips_and_is_68_ascii_bytes() {
        let s = format_block_commitment(&H);
        assert_eq!(s.len(), 68, "must be BLK1 + 64 hex");
        assert!(s.is_ascii(), "must survive a protobuf3 string field");
        assert_eq!(find_block_commitment(s.as_bytes()), Some(H));
    }

    #[test]
    fn commitment_is_found_anywhere_and_coexists_with_zkas() {
        // A real payload: kaspad's version prefix, then Zkas, then us. Position
        // is not fixed precisely so both chains can share one coinbase.
        let zkas = format!("ZKM1{}", "ab".repeat(32));
        let ours = format_block_commitment(&H);
        for p in [
            format!("2.1.0/{zkas}{ours}"),
            format!("2.1.0/{ours}{zkas}"),
            format!("{ours}"),
            format!("2.1.0/{zkas}{ours}trailing-notes"),
        ] {
            assert_eq!(
                find_block_commitment(p.as_bytes()),
                Some(H),
                "should have found the commitment in {p:?}"
            );
        }
    }

    #[test]
    fn a_second_tag_is_rejected_not_first_wins() {
        // Two commitments could name two different BLOCK headers and the prover
        // would claim whichever won. Ambiguity must fail, not resolve.
        let a = format_block_commitment(&H);
        let mut other = H;
        other[0] ^= 0xff;
        let b = format_block_commitment(&other);
        assert_eq!(find_block_commitment(format!("{a}{b}").as_bytes()), None);
        assert_eq!(find_block_commitment(format!("{a}xx{a}").as_bytes()), None);
    }

    /// A payload shaped like one kaspad actually builds: binary coinbase
    /// header, binary payout script, then the UTF-8 extra data.
    ///
    /// The layout is fixed by Kaspa consensus, so this is not a guess — blue
    /// score (8 LE), subsidy (8 LE), script version (2 LE), script length (1),
    /// the script, then the extra data.
    fn realistic_payload(extra: &str) -> Vec<u8> {
        let mut v = Vec::new();
        v.extend_from_slice(&111_137u64.to_le_bytes()); // blue score
        v.extend_from_slice(&500_000_000u64.to_le_bytes()); // subsidy
        v.extend_from_slice(&0u16.to_le_bytes()); // script version
        let mut script = vec![0x20u8]; // P2PK: push 32
        script.extend_from_slice(&[0x9f; 32]); // the payout pubkey
        script.push(0xac); // OP_CHECKSIG — not valid UTF-8 on its own
        v.push(script.len() as u8);
        v.extend_from_slice(&script);
        v.extend_from_slice(extra.as_bytes());
        v
    }

    /// THE REGRESSION TEST. A real Kaspa coinbase payload must yield its
    /// commitment.
    ///
    /// Every test here used to hand `find_block_commitment` an ASCII-only
    /// payload, so the `from_utf8` over the whole thing never failed and the
    /// suite stayed green while the lane could not mine a single block. One of
    /// them went further and asserted the broken behaviour as a requirement.
    /// The first genuine submissions, at heights 111,137 and 111,141, were both
    /// refused with "no BLK1 commitment in the kaspa coinbase payload".
    #[test]
    fn commitment_is_found_in_a_real_binary_coinbase_payload() {
        let payload = realistic_payload(&format!(
            "kaspad-0.12.17/{}",
            format_block_commitment(&H)
        ));

        assert!(
            core::str::from_utf8(&payload).is_err(),
            "the fixture must NOT be valid UTF-8, or it cannot show the bug"
        );
        assert_eq!(
            find_block_commitment(&payload),
            Some(H),
            "a real coinbase payload is binary in front of the extra data, so \
             the commitment has to be found in the bytes"
        );

        // And the rule in force below the fix height refuses it — which is
        // exactly why the lane produced nothing.
        assert_eq!(
            find_block_commitment_legacy_utf8(&payload),
            None,
            "the pre-fix rule must still reject it, or the height gate is moot"
        );
    }

    /// Alongside another chain's commitment, which is the whole reason the tag
    /// is position-free — and still binary in front of both.
    #[test]
    fn commitment_coexists_with_zkas_in_a_binary_payload() {
        let payload = realistic_payload(&format!(
            "ZKM1{}{}",
            "ab".repeat(32),
            format_block_commitment(&H)
        ));
        assert_eq!(find_block_commitment(&payload), Some(H));
    }

    /// Two tags are still ambiguous when the payload is binary.
    #[test]
    fn two_tags_in_a_binary_payload_are_rejected() {
        let one = format_block_commitment(&H);
        let two = format_block_commitment(&[0x11u8; 32]);
        let payload = realistic_payload(&format!("{one}{two}"));
        assert_eq!(find_block_commitment(&payload), None);
    }

    #[test]
    fn commitment_rejects_truncated_and_non_hex() {
        let s = format_block_commitment(&H);
        assert_eq!(
            find_block_commitment(&s.as_bytes()[..s.len() - 1]),
            None,
            "truncated hash must be refused"
        );
        let bad_hex = format!("BLK1{}", "zz".repeat(32));
        assert_eq!(find_block_commitment(bad_hex.as_bytes()), None, "non-hex must be refused");
        assert_eq!(find_block_commitment(b"no tag here"), None);
    }

    #[test]
    fn commitment_accepts_either_hex_case() {
        let lower = format_block_commitment(&H);
        let upper = format!("BLK1{}", lower[4..].to_uppercase());
        assert_eq!(find_block_commitment(upper.as_bytes()), Some(H));
    }

    #[test]
    fn commitment_fits_the_real_kaspa_payload_budget() {
        // Kaspa consensus: max_coinbase_payload_len = 204, minus 19 bytes of
        // coinbase header and the payout script, minus kaspad's version prefix.
        // Zkas has already taken 68. Ours must still fit in what is left.
        const MAX_PAYLOAD: usize = 204;
        const COINBASE_HEADER: usize = 19; // blue_score 8 + subsidy 8 + spk ver 2 + spk len 1
        const SCRIPT: usize = 34; // standard pubkey script
        let version_prefix = "2.1.0/".len();
        let zkas = 68;
        let budget = MAX_PAYLOAD - COINBASE_HEADER - SCRIPT - version_prefix - zkas;
        assert!(
            COMMIT_LEN <= budget,
            "BLK1 commitment is {COMMIT_LEN} bytes but only {budget} remain after Zkas"
        );
    }

    #[test]
    fn coinbase_rejects_non_zero_mass_and_trailing_bytes() {
        let bytes = unhex(COINBASE_VECTORS[0].coinbase);
        let mut t = bytes.clone();
        t.push(0);
        assert!(parse_coinbase(&t).is_none(), "trailing bytes");

        let mut cb = parse_coinbase(&bytes).expect("parse");
        cb.mass = 1; // consensus requires a coinbase to commit zero mass
        assert!(parse_coinbase(&cb.encode()).is_none(), "non-zero mass must be rejected");
    }

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("hex"))
            .collect()
    }

    #[test]
    fn mainnet_blocks_round_trip_and_verify() {
        assert!(!VECTORS.is_empty(), "no golden vectors compiled in");
        for (n, v) in VECTORS.iter().enumerate() {
            let bytes = unhex(v.header);
            let h = parse_header(&bytes).unwrap_or_else(|| panic!("vector {n}: parse failed"));

            // The encoding is canonical: re-emitting must reproduce the input.
            assert_eq!(h.encode(), bytes, "vector {n}: encode is not canonical");

            assert_eq!(
                hex(&h.block_hash()),
                v.block_hash,
                "vector {n}: block hash — header serialization is wrong"
            );
            assert_eq!(hex(&h.pre_pow_hash()), v.pre_pow_hash, "vector {n}: pre_pow_hash");
            assert_eq!(hex(&h.pow_hash()), v.pow_hash, "vector {n}: kHeavyHash");

            // And the proof actually satisfies the difficulty it claims.
            let pow = U256::from_little_endian(&h.pow_hash());
            let target = crate::difficulty::compact_to_target(h.bits).expect("mainnet bits decode");
            assert!(
                pow <= target,
                "vector {n}: a real mainnet block failed its own target"
            );
        }
    }

    #[test]
    fn rejects_trailing_bytes() {
        let mut b = unhex(VECTORS[0].header);
        b.push(0);
        assert!(parse_header(&b).is_none(), "trailing bytes must be rejected");
    }

    #[test]
    fn rejects_truncated() {
        let b = unhex(VECTORS[0].header);
        for cut in [1usize, 2, 40, b.len() - 1] {
            assert!(parse_header(&b[..cut]).is_none(), "truncation at {cut} must fail");
        }
    }

    #[test]
    fn rejects_non_minimal_blue_work() {
        // Re-emit vector 0 with a leading zero byte on blue_work: a second
        // encoding of the same number, which must not be accepted.
        let mut h = parse_header(&unhex(VECTORS[0].header)).expect("parse");
        h.blue_work.insert(0, 0);
        assert!(
            parse_header(&h.encode()).is_none(),
            "a leading zero in blue_work must be rejected"
        );
    }

    #[test]
    fn rejects_zero_levels() {
        let mut h = parse_header(&unhex(VECTORS[0].header)).expect("parse");
        h.parents_by_level.clear();
        assert!(parse_header(&h.encode()).is_none(), "zero parent levels must fail");
    }

    #[test]
    fn a_changed_nonce_breaks_the_proof() {
        let mut h = parse_header(&unhex(VECTORS[0].header)).expect("parse");
        let good = h.pow_hash();
        h.nonce ^= 1;
        assert_ne!(h.pow_hash(), good, "the nonce must feed the PoW");
        // The matrix is per-JOB, so flipping the nonce must NOT disturb it.
        assert_eq!(
            hex(&h.pre_pow_hash()),
            VECTORS[0].pre_pow_hash,
            "pre_pow_hash must be independent of the nonce — that is the whole \
             reason a Kaspa ASIC can hold one matrix per job"
        );
    }

    fn hex(b: &[u8]) -> String {
        b.iter().map(|x| format!("{x:02x}")).collect()
    }
}
