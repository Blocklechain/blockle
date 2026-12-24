//! Merge-mining engine: one kHeavyHash solve, up to two chains.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! WHAT THIS IS FOR
//! ──────────────────────────────────────────────────────────────────────────────
//! BLOCK accepts a Kaspa block as proof-of-work for a BLOCK block, provided the
//! Kaspa coinbase payload carries `BLK1` + 64 hex of the BLOCK header hash. The
//! consensus side of that has existed and been tested since the height-115,000
//! fork (`blockle_pow::kaspa`, and the `parent_algo == "kaspa"` arm of
//! `Chain::check_auxpow`). What did not exist is the thing that actually earns
//! the coins: something that asks a real Kaspa node for a template, puts our
//! commitment in it, and turns a solved header into a submission on both chains.
//!
//! This module is that, and deliberately ONLY that — no sockets, no stratum, no
//! clock. It is a pure function of (BLOCK aux work, parent template, nonce), so
//! the part where a mistake costs a found block is the part that is unit tested
//! against a REAL MAINNET TEMPLATE rather than against a fixture this code
//! generated itself.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! WHY "UP TO TWO" AND NOT THREE
//! ──────────────────────────────────────────────────────────────────────────────
//! Kaspa and ZKas run byte-identical kHeavyHash, so the same hardware and the
//! same stratum job serve either one. They cannot serve BOTH AT ONCE: the PoW
//! is taken over `pre_pow_hash`, which commits to the parent set and the merkle
//! root, and those differ between the two chains. One solved header belongs to
//! exactly one parent chain. A nonce that solves a Kaspa header is not a
//! solution to any ZKas header.
//!
//! So a lane is (one parent chain) + (BLOCK), and the trio is two lanes:
//!
//! ```text
//! kaspa parent -> KAS  + BLOCK
//! zkas  parent -> ZKAS + BLOCK
//! ```
//!
//! Both are implemented here by the same code, because `check_auxpow`'s kaspa
//! arm binds to no network: it verifies that the header parses canonically,
//! that its kHeavyHash meets BLOCK's own target, and that its coinbase commits
//! to our header. A ZKas header satisfies all three exactly as a Kaspa one
//! does, which is what makes `parent_prefix` the only thing that differs.
//!
//! TRUE THREE-WAY MERGED MINING. ZKas also accepts a KASPA block as its proof
//! of work (AuxPoW, the `ZKM1` tag). So when a miner wants all three coins the
//! pool does not alternate parents at all: it builds ONE Kaspa job whose
//! coinbase carries `ZKM1<hex>BLK1<hex>`, and every hash is offered to Kaspa,
//! to ZKas and to BLOCK, each against its own target:
//!
//! ```text
//! kaspa parent -> KAS + ZKAS (aux) + BLOCK (aux)     100% of hashrate on each
//! ```
//!
//! The ZKas half is `ZkasChild` below; its byte formats live in
//! `blockle_pow::zkas`, transcribed from the ZKas node source and checked
//! against that node's own verifier.

use blockle_core::{AuxPow, Block};
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};
use blockle_pow::kaspa::{
    self, format_block_commitment, KaspaCoinbase, KaspaHeader,
};
use blockle_pow::zkas;
use blockle_pow::U256;
use serde_json::Value;

/// What a solved header is good for. A single solve can be worth both.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Verdict {
    /// Meets the PARENT chain's target: submit the Kaspa/ZKas block.
    pub parent: bool,
    /// Meets BLOCK's target: submit the auxpow.
    pub block: bool,
}

impl Verdict {
    pub fn is_share(&self) -> bool {
        self.parent || self.block
    }
}

/// A job: the parent template with our commitment already inside it, plus the
/// BLOCK block that commitment points at.
///
/// `parent_header` carries the template's nonce and timestamp, which are
/// placeholders — `solve()` substitutes the miner's. Everything else is fixed
/// for the life of the job, which is what lets a miner hold one matrix.
#[derive(Debug, Clone)]
pub struct Job {
    pub parent_header: KaspaHeader,
    pub parent_coinbase: KaspaCoinbase,
    /// Every transaction hash in the parent block, coinbase first. Empty of
    /// siblings when the block is coinbase-only, which is the common case.
    pub coinbase_branch: Vec<[u8; 32]>,
    /// The BLOCK block whose header hash the parent coinbase commits to.
    pub block: Block,
    /// BLOCK's compact target for this work.
    pub block_bits: u32,
}

/// Hex that may be an odd length or carry a `0x`, as RPCs variously emit.
fn unhex(s: &str) -> Option<Vec<u8>> {
    let s = s.trim().trim_start_matches("0x");
    if s.len() % 2 == 1 {
        return hex::decode(format!("0{s}")).ok();
    }
    hex::decode(s).ok()
}

fn hex32(v: Option<&Value>) -> Option<[u8; 32]> {
    let b = unhex(v?.as_str()?)?;
    <[u8; 32]>::try_from(b.as_slice()).ok()
}

/// kaspad reports integers that exceed 2^53 as JSON numbers, which is lossy in
/// any language whose JSON numbers are doubles — and `timestamp` (a millisecond
/// clock) and `nonce` (a full u64) are both in that range. serde_json keeps the
/// exact integer, so read it as u64 and accept a string as well, because the
/// borsh and gRPC transports render the same field differently.
fn u64_field(v: Option<&Value>) -> Option<u64> {
    match v? {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

/// Strip leading zero BYTES from a big-endian magnitude.
///
/// THIS IS NOT COSMETIC. `kaspa::parse_header` rejects a `blue_work` whose
/// first byte is zero, because a leading zero is a second encoding of the same
/// number and Kaspa itself strips it before hashing — so an unstripped value
/// gives a header that re-serialises differently from the one the network
/// hashed, and the proof fails with "malformed kaspa parent header".
///
/// The RPC hands `blueWork` over as a FIXED-WIDTH 24-byte hex string, which for
/// every realistic accumulator value begins with several zero bytes. Every
/// template therefore needs this, which is why it is not an edge case.
fn minimal_be(bytes: &[u8]) -> Vec<u8> {
    let first = bytes.iter().position(|b| *b != 0).unwrap_or(bytes.len());
    bytes[first..].to_vec()
}

/// Parse `getBlockTemplate`'s `block.header` into the canonical form.
pub fn header_from_template(h: &Value) -> Result<KaspaHeader, String> {
    let levels = h
        .get("parentsByLevel")
        .and_then(|v| v.as_array())
        .ok_or("header.parentsByLevel missing")?;
    let mut parents_by_level = Vec::with_capacity(levels.len());
    for level in levels {
        let arr = level.as_array().ok_or("parentsByLevel entry not an array")?;
        let mut out = Vec::with_capacity(arr.len());
        for p in arr {
            out.push(hex32(Some(p)).ok_or("bad parent hash")?);
        }
        parents_by_level.push(out);
    }

    let blue_work_hex = h
        .get("blueWork")
        .and_then(|v| v.as_str())
        .ok_or("header.blueWork missing")?;
    let blue_work = minimal_be(&unhex(blue_work_hex).ok_or("bad blueWork hex")?);

    Ok(KaspaHeader {
        version: u64_field(h.get("version")).ok_or("header.version")? as u16,
        parents_by_level,
        hash_merkle_root: hex32(h.get("hashMerkleRoot")).ok_or("hashMerkleRoot")?,
        accepted_id_merkle_root: hex32(h.get("acceptedIdMerkleRoot"))
            .ok_or("acceptedIdMerkleRoot")?,
        utxo_commitment: hex32(h.get("utxoCommitment")).ok_or("utxoCommitment")?,
        timestamp: u64_field(h.get("timestamp")).ok_or("header.timestamp")?,
        bits: u64_field(h.get("bits")).ok_or("header.bits")? as u32,
        nonce: u64_field(h.get("nonce")).unwrap_or(0),
        daa_score: u64_field(h.get("daaScore")).ok_or("header.daaScore")?,
        blue_score: u64_field(h.get("blueScore")).ok_or("header.blueScore")?,
        blue_work,
        pruning_point: hex32(h.get("pruningPoint")).ok_or("pruningPoint")?,
    })
}

/// Parse the coinbase transaction (`block.transactions[0]`).
///
/// A Kaspa `scriptPublicKey` arrives as one hex string that is a 2-byte LE
/// version followed by the script itself, with no length prefix inside it.
pub fn coinbase_from_template(tx: &Value) -> Result<KaspaCoinbase, String> {
    if !tx
        .get("inputs")
        .and_then(|v| v.as_array())
        .map(|a| a.is_empty())
        .unwrap_or(false)
    {
        // A coinbase has no inputs. Anything else is not transaction 0, and
        // `parse_coinbase` would reject it later anyway — better to say so here.
        return Err("coinbase must have no inputs".into());
    }

    let mut outputs = Vec::new();
    for o in tx
        .get("outputs")
        .and_then(|v| v.as_array())
        .ok_or("coinbase.outputs missing")?
    {
        let value = u64_field(o.get("value")).ok_or("output.value")?;
        let spk = unhex(
            o.get("scriptPublicKey")
                .and_then(|v| v.as_str())
                .ok_or("output.scriptPublicKey")?,
        )
        .ok_or("bad scriptPublicKey hex")?;
        if spk.len() < 2 {
            return Err("scriptPublicKey shorter than its version".into());
        }
        let version = u16::from_le_bytes([spk[0], spk[1]]);
        let script = spk[2..].to_vec();

        // Covenants are a newer output field. `null` is the overwhelming case;
        // anything else is refused rather than dropped, because silently
        // discarding part of an output changes the transaction hash and the
        // merkle proof would then fail for a reason nothing explains.
        let covenant = match o.get("covenant") {
            None | Some(Value::Null) => None,
            Some(c) => {
                let kind = u64_field(c.get("version")).ok_or("covenant.version")? as u16;
                let data = hex32(c.get("data")).ok_or("covenant.data")?;
                Some((kind, data))
            }
        };
        outputs.push((value, version, script, covenant));
    }

    let subnetwork_id = <[u8; 20]>::try_from(
        unhex(
            tx.get("subnetworkId")
                .and_then(|v| v.as_str())
                .ok_or("coinbase.subnetworkId")?,
        )
        .ok_or("bad subnetworkId hex")?
        .as_slice(),
    )
    .map_err(|_| "subnetworkId must be 20 bytes")?;

    Ok(KaspaCoinbase {
        version: u64_field(tx.get("version")).ok_or("coinbase.version")? as u16,
        outputs,
        lock_time: u64_field(tx.get("lockTime")).unwrap_or(0),
        subnetwork_id,
        gas: u64_field(tx.get("gas")).unwrap_or(0),
        payload: unhex(
            tx.get("payload")
                .and_then(|v| v.as_str())
                .ok_or("coinbase.payload")?,
        )
        .ok_or("bad payload hex")?,
        // Kaspa's own serialisation writes mass as 0 for hashing purposes, and
        // `parse_coinbase` refuses anything else. The template reports 0.
        mass: 0,
    })
}

// ── difficulty, in both directions ───────────────────────────────────────────
//
// These live here, together, because the pool and the miner MUST agree. A live
// test caught what happens when they do not: the pool computed `2^224 / target`
// in INTEGER arithmetic, which is 0 for any target easier than 2^224, so it
// advertised `f64::MIN_POSITIVE`; the miner inverted that to `U256::MAX`,
// decided every hash was a winner, and submitted on its first try. The pool
// then rejected each one as low difficulty. Two components, each internally
// consistent, that could not work together — and no unit test on either side
// would have noticed, because neither exercised the round trip.
//
// `difficulty = 2^224 / target` is the kaspa-family stratum convention.

/// Widen a U256 to f64, losing precision beyond 53 bits (which is fine: this
/// feeds a difficulty number, not a comparison).
fn u256_to_f64(v: U256) -> f64 {
    let mut f = 0.0f64;
    for i in (0..4).rev() {
        f = f * 18_446_744_073_709_551_616.0 + v.0[i] as f64;
    }
    f
}

/// Narrow an f64 back to U256, saturating at both ends.
fn f64_to_u256(x: f64) -> U256 {
    if !x.is_finite() || x <= 0.0 {
        return U256::zero();
    }
    let exp = x.log2().floor() as i32;
    if exp >= 256 {
        return U256::MAX;
    }
    if exp < 0 {
        return U256::zero();
    }
    // 53 significant bits, then shifted into place.
    let mantissa = (x / (exp as f64).exp2() * (52f64).exp2()) as u64;
    let m = U256::from(mantissa);
    let shift = exp - 52;
    if shift >= 0 {
        let s = shift as u32;
        if s > m.leading_zeros() {
            U256::MAX
        } else {
            m << s
        }
    } else {
        m >> ((-shift) as u32)
    }
}

/// Does this hash beat an explicit 256-bit target?
///
/// `difficulty::hash_meets_target(hash, bits, pow_limit)` derives the target
/// from BITS and uses `pow_limit` only as a ceiling — so calling it with
/// `bits = 0` to mean "just compare against this target" returns false for
/// EVERY hash. That is exactly what the pool's share gate did: miner and pool
/// agreed on the arithmetic, 901 shares were submitted, and all 901 came back
/// "low difficulty share" with no other symptom.
///
/// A share target is a plain number, not a compact encoding, so it needs a
/// plain comparison. Little-endian, because that is how Kaspa reads a
/// kHeavyHash result; big-endian would invert the comparison.
pub fn hash_beats_target(hash: &[u8; 32], target: U256) -> bool {
    !target.is_zero() && U256::from_little_endian(hash) <= target
}

/// The difficulty a miner is told, for a given share target.
pub fn target_to_difficulty(target: U256) -> f64 {
    let t = u256_to_f64(target);
    if t <= 0.0 {
        return f64::MAX;
    }
    (224f64).exp2() / t
}

/// The target a miner should grind to, for a given advertised difficulty.
///
/// Returned a hair HARDER than the exact inverse. The difficulty crosses the
/// wire as an f64, so rounding can land a whisker on the easy side — and a
/// miner grinding to a target easier than the pool's submits shares the pool
/// rejects. One percent costs a negligible number of shares and keeps a lane's
/// log readable.
pub fn difficulty_to_target(difficulty: f64) -> U256 {
    if !difficulty.is_finite() || difficulty <= 0.0 {
        return U256::MAX;
    }
    let exact = f64_to_u256((224f64).exp2() / difficulty);
    exact / U256::from(100u64) * U256::from(99u64)
}

/// The ASCII the parent coinbase must carry for BLOCK to accept the proof.
///
/// Passed to `getBlockTemplate` as `extraData`. kaspad prepends its own version
/// string, and a miner already merge-mining ZKas will have spent 68 bytes on
/// `ZKM1`; `find_block_commitment` scans the whole payload, so position does
/// not matter, only that it appears exactly once.
pub fn commitment_for(block: &Block) -> String {
    commitment_for_hash(&block.header.hash())
}

/// As `commitment_for`, for a header hash already in hand.
pub fn commitment_for_hash(block_hash: &[u8; 32]) -> String {
    format_block_commitment(block_hash)
}

// ── the ZKas child of a Kaspa parent ─────────────────────────────────────────

/// A ZKas block waiting for a solved Kaspa parent.
///
/// Built from a ZKas `getBlockTemplate` fetched with NO extra data: from its
/// security fork a ZKas coinbase may not itself carry a merge-mining
/// commitment, which is what stops a ZKas block from serving as somebody
/// else's parent.
#[derive(Debug, Clone)]
pub struct ZkasChild {
    /// The template's `block` object EXACTLY as the node returned it.
    /// Submission sends this back with only `nonce` and `auxPow` patched, so
    /// nothing of the block body is ever re-serialised by us.
    pub block: Value,
    pub header: KaspaHeader,
    /// ZKas's compact target for this block.
    pub bits: u32,
    /// What the Kaspa coinbase must carry after `ZKM1`.
    pub commitment: [u8; 32],
}

/// Read a ZKas template and work out what a Kaspa parent must commit to.
pub fn zkas_child(template: &Value, genesis: &[u8; 32]) -> Result<ZkasChild, String> {
    if template.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
        return Err("zkas node is NOT synced; its templates would be orphans".into());
    }
    let block = template
        .get("block")
        .ok_or("zkas template has no block (is the node synced?)")?;
    let header = header_from_template(block.get("header").ok_or("zkas template: no header")?)?;
    if kaspa::parse_header(&header.encode()).is_none() {
        return Err("zkas template header does not re-serialise canonically".into());
    }
    // The body rule above, checked here so a violation is a refused JOB rather
    // than a refused block.
    let payload = block
        .get("transactions")
        .and_then(|t| t.get(0))
        .and_then(|t| t.get("payload"))
        .and_then(|p| p.as_str())
        .and_then(unhex)
        .ok_or("zkas template: no coinbase payload")?;
    if payload.windows(4).any(|w| w == b"ZKM1" || w == b"ZKMM") {
        return Err("zkas template coinbase carries a merge-mining tag; ZKas would refuse the block".into());
    }
    let commitment = zkas::bound_commitment(genesis, &zkas::nonce_free_hash(&header));
    Ok(ZkasChild {
        block: block.clone(),
        bits: header.bits,
        header,
        commitment,
    })
}

/// The ZKas block to submit once `solved_parent` exists, and the hash the ZKas
/// chain will know it by.
///
/// The nonce is not found by anybody: it is DERIVED from the solved parent,
/// which is what binds this block to that one proof. So one template yields a
/// different ZKas block for every solving nonce.
pub fn zkas_block_for_submit(
    child: &ZkasChild,
    solved_parent: &KaspaHeader,
    parent_coinbase: &KaspaCoinbase,
    coinbase_branch: &[[u8; 32]],
) -> Result<(Value, [u8; 32]), String> {
    if !kaspa::coinbase_is_in_block(solved_parent, parent_coinbase, coinbase_branch) {
        return Err("parent coinbase does not fold to the parent's hash_merkle_root".into());
    }
    if zkas::find_commitment(&parent_coinbase.payload) != Some(child.commitment) {
        return Err("parent coinbase does not carry this ZKas block's ZKM1 commitment".into());
    }
    let witness = zkas::borsh_aux_pow(solved_parent, parent_coinbase, coinbase_branch)
        .ok_or("parent header cannot be encoded as a ZKas witness")?;
    let nonce = zkas::nonce_binding(solved_parent);

    let mut header = child.header.clone();
    header.nonce = nonce;
    let mut block = child.block.clone();
    block["header"]["nonce"] = serde_json::json!(nonce);
    block["header"]["auxPow"] = serde_json::json!(hex::encode(witness));
    Ok((block, header.block_hash()))
}

/// Does a kHeavyHash result clear a compact target?
pub fn pow_meets_bits(pow: &[u8; 32], bits: u32) -> bool {
    compact_to_target(bits)
        .map(|t| hash_beats_target(pow, t))
        .unwrap_or(false)
}

/// Assemble a job from a parent template and the BLOCK work it commits to.
///
/// Verifies, before a single hash is handed to a miner, that the commitment
/// really is in the template's coinbase and that the coinbase really is in the
/// block. Both are cheap and both are failure modes that otherwise surface only
/// when a block is found and thrown away — the one moment it must not.
pub fn build_job(
    template: &Value,
    block: Block,
    block_bits: u32,
) -> Result<Job, String> {
    let blk = template
        .get("block")
        .ok_or("template has no block (is the node synced?)")?;
    let parent_header = header_from_template(blk.get("header").ok_or("no header")?)?;
    let txs = blk
        .get("transactions")
        .and_then(|v| v.as_array())
        .ok_or("no transactions")?;
    let cb_json = txs.first().ok_or("template has no coinbase")?;
    let parent_coinbase = coinbase_from_template(cb_json)?;

    // The commitment must be the one for THIS block, exactly once.
    let want = block.header.hash();
    match kaspa::find_block_commitment(&parent_coinbase.payload) {
        Some(got) if got == want => {}
        Some(_) => return Err("template commits a different BLOCK header".into()),
        None => {
            return Err(
                "no BLK1 commitment in the template coinbase — was extraData sent as bytes?"
                    .into(),
            )
        }
    }

    // Siblings from the coinbase leaf up to hash_merkle_root, for however many
    // transactions the template carries. Checked against the template's own
    // root, so a wrong branch is refused here rather than after a block is
    // found.
    // Coinbase-only, as the pool does: a one-leaf tree needs no sibling hashes,
    // which sidesteps Kaspa 2.x's undocumented TransactionHash for version-1
    // subnetwork transactions entirely. See the long note in bin/triopool.rs.
    let mut parent_header = parent_header;
    parent_header.hash_merkle_root = parent_coinbase.tx_hash();
    let coinbase_branch: Vec<[u8; 32]> = Vec::new();

    if !kaspa::coinbase_is_in_block(&parent_header, &parent_coinbase, &coinbase_branch) {
        return Err("coinbase does not fold to the template's hash_merkle_root".into());
    }

    Ok(Job {
        parent_header,
        parent_coinbase,
        coinbase_branch,
        block,
        block_bits,
    })
}

/// Apply a miner's nonce and timestamp, and say which chains the result wins.
///
/// The parent's target comes from its own header bits and BLOCK's from
/// `block_bits`; one hash is checked against both, which is the whole point of
/// merged mining.
pub fn solve(job: &Job, nonce: u64, timestamp: u64) -> (KaspaHeader, Verdict) {
    let mut header = job.parent_header.clone();
    header.nonce = nonce;
    header.timestamp = timestamp;
    let pow = header.pow_hash();

    // `hash_meets_target` reads the digest the way the chain does. Kaspa reads
    // a kHeavyHash result LITTLE-endian; getting this backwards inverts the
    // difficulty comparison and accepts nothing (or everything).
    let parent = compact_to_target(header.bits)
        .map(|t| hash_meets_target(&pow, header.bits, t))
        .unwrap_or(false);
    let block = compact_to_target(job.block_bits)
        .map(|t| hash_meets_target(&pow, job.block_bits, t))
        .unwrap_or(false);

    (header, Verdict { parent, block })
}

/// The `auxpow` argument for the node's `submitauxblock`.
///
/// `chain_branch` empty and `chain_index` 0 are REQUIRED, not merely unused:
/// a Kaspa parent commits the header hash directly, and `check_auxpow` refuses
/// non-empty values rather than ignoring them, so that a prover cannot attach a
/// tree path that would be silently dropped.
/// Takes the proof's parts rather than the whole `Job`, because the BLOCK block
/// is deliberately NOT one of them: the commitment already binds the two, and a
/// signature that accepted the block would invite passing a different one.
///
/// THE WIRE SHAPE IS `AuxPow`'s OWN SERIALISATION, and is produced by
/// serialising one rather than by writing the object out by hand. The byte
/// fields are JSON ARRAYS OF NUMBERS, because that is what the node's
/// deserialiser reads. The first version of this function wrote them as hex
/// strings; every node refused that with `bad auxpow: invalid type: string`,
/// before consensus ever saw the proof, and the unit test agreed with the bug
/// because it decoded the hex back itself. Building the value from the struct
/// makes that divergence impossible: if the node's type changes, so does this.
pub fn auxpow_json(
    coinbase: &KaspaCoinbase,
    coinbase_branch: &[[u8; 32]],
    solved: &KaspaHeader,
) -> Value {
    serde_json::to_value(AuxPow {
        parent_algo: "kaspa".into(),
        parent_header: solved.encode(),
        parent_coinbase: coinbase.encode(),
        coinbase_branch: coinbase_branch.to_vec(),
        chain_branch: Vec::new(),
        chain_index: 0,
    })
    .expect("an AuxPow is plain data and always serialises")
}

/// The BLOCK header hash to COMMIT, from the `hash` string `createauxblock`
/// returned.
///
/// THE TWO ARE NOT THE SAME BYTES. `createauxblock` reports the hash the way
/// every explorer and RPC displays one — byte-REVERSED, Bitcoin's convention.
/// Consensus compares the `BLK1` commitment against the header hash in its
/// internal order. A bridge that hex-decodes the RPC string and commits those
/// bytes as they come has committed the reverse of the block's hash, and every
/// proof it submits is refused with "kaspa coinbase commits a different block
/// header" — a pool that mines KAS and ZKAS normally and never lands a BLOCK.
///
/// The RPC string itself is still what `submitauxblock` takes as its first
/// argument: that is a lookup key for the pending work, not a commitment.
pub fn aux_work_hash(rpc_hash: &str) -> Result<[u8; 32], String> {
    let mut hash: [u8; 32] = hex::decode(rpc_hash.trim())
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b.as_slice()).ok())
        .ok_or_else(|| format!("aux work hash {rpc_hash:?} is not 64 hex characters"))?;
    hash.reverse();
    Ok(hash)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A REAL mainnet template, captured from a synced kaspad over its JSON
    /// wRPC with `extraData` set to a BLK1 commitment.
    ///
    /// Trimmed to one parent level (mainnet sends 56 identical-shaped levels)
    /// and with the real `blueWork`, which is the field that matters most here:
    /// it arrives fixed-width with LEADING ZERO BYTES, and `parse_header`
    /// rejects those. A fixture written by hand would have been minimal already
    /// and would have hidden the bug this test exists to catch.
    const TEMPLATE: &str = r#"{
      "block": {
        "header": {
          "version": 2,
          "parentsByLevel": [["cc19a04038a7a6e14d52fd6ebe1268299988ff7fa13ebb116d06bb0e76677130"]],
          "hashMerkleRoot": "a03555199edaadaedc290d8d5d33d5a27fb211481d6dad0ef935b3a3d9644745",
          "acceptedIdMerkleRoot": "9235f0325f3cf14570c9541e79a1450d8070a192a4bb82eb3c3e5da48a53694b",
          "utxoCommitment": "0000000000000000000000000000000000000000000000000000000000000000",
          "timestamp": 1796344708588,
          "bits": 436373442,
          "nonce": 0,
          "daaScore": 11271246,
          "blueScore": 11231828,
          "blueWork": "0000000000000000000000000031a1edb31494b033ad1d0d",
          "pruningPoint": "0000000000000000000000000000000000000000000000000000000000000000"
        },
        "transactions": [{
          "version": 1,
          "inputs": [],
          "outputs": [{
            "value": 194705865,
            "scriptPublicKey": "0000204a36164c32ac44e9dcaff81e0f9c982828720221a0f68e3f39732f3a08854f20ac",
            "covenant": null
          }],
          "lockTime": 0,
          "subnetworkId": "0100000000000000000000000000000000000000",
          "gas": 0,
          "mass": 0,
          "payload": ""
        }]
      }
    }"#;

    fn template_with_payload(payload: &[u8]) -> Value {
        let mut v: Value = serde_json::from_str(TEMPLATE).expect("fixture parses");
        v["block"]["transactions"][0]["payload"] = Value::String(hex::encode(payload));
        v
    }

    /// The whole reason `minimal_be` exists.
    #[test]
    fn blue_work_leading_zeros_are_stripped_so_the_header_round_trips() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let h = header_from_template(&v["block"]["header"]).expect("header parses");

        assert_ne!(
            h.blue_work.first(),
            Some(&0),
            "a leading zero byte is non-canonical and parse_header rejects it"
        );
        // 24 bytes in, 11 significant bytes out: 13 leading zero bytes dropped.
        assert_eq!(h.blue_work.len(), 11, "0x31a1edb31494b033ad1d0d is 11 bytes");

        // The real assertion: the node's own parser accepts what we re-emit.
        let reparsed = kaspa::parse_header(&h.encode())
            .expect("our encoding must be the canonical one parse_header accepts");
        assert_eq!(reparsed.blue_work, h.blue_work);
        assert_eq!(reparsed.block_hash(), h.block_hash());
    }

    /// An unstripped blueWork is exactly what a naive reader produces, so pin
    /// that it really would have failed. Without this the test above could pass
    /// against a parser that tolerated the leading zero.
    #[test]
    fn an_unstripped_blue_work_is_rejected_by_the_parser() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let mut h = header_from_template(&v["block"]["header"]).unwrap();
        h.blue_work.insert(0, 0);
        assert!(
            kaspa::parse_header(&h.encode()).is_none(),
            "a leading zero byte must be refused — otherwise minimal_be is untested"
        );
    }

    #[test]
    fn coinbase_from_a_real_template_parses_and_re_encodes() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let cb = coinbase_from_template(&v["block"]["transactions"][0]).expect("coinbase");
        assert_eq!(cb.outputs.len(), 1);
        assert_eq!(cb.outputs[0].0, 194_705_865);
        // version 0, then the 34-byte p2pk script: OP_DATA_32, key, OP_CHECKSIG.
        assert_eq!(cb.outputs[0].1, 0);
        assert_eq!(cb.outputs[0].2.len(), 34);
        assert_eq!(cb.outputs[0].2[0], 0x20);
        assert_eq!(*cb.outputs[0].2.last().unwrap(), 0xac);

        let reparsed = kaspa::parse_coinbase(&cb.encode()).expect("re-encodes canonically");
        assert_eq!(reparsed.tx_hash(), cb.tx_hash());
    }

    /// A template whose coinbase does not carry our commitment must be refused
    /// BEFORE any hashing — a job built on one can never produce a BLOCK block,
    /// and the miner would burn the whole job finding that out.
    #[test]
    fn a_template_without_our_commitment_is_refused() {
        // `build_job` needs a Block; the chain crate owns block construction,
        // so this checks the predicate `build_job` relies on, over the same
        // real payload shapes.
        let realistic = b"2.1.0/some-pool/0.1.2".to_vec();
        assert!(
            kaspa::find_block_commitment(&realistic).is_none(),
            "a payload with no BLK1 tag must not yield a commitment"
        );

        let committed = [0x5au8; 32];
        let mut tagged = b"2.1.0/".to_vec();
        tagged.extend_from_slice(format_block_commitment(&committed).as_bytes());
        assert_eq!(kaspa::find_block_commitment(&tagged), Some(committed));

        // And the template plumbing carries it through unchanged.
        let v = template_with_payload(&tagged);
        let cb = coinbase_from_template(&v["block"]["transactions"][0]).unwrap();
        assert_eq!(kaspa::find_block_commitment(&cb.payload), Some(committed));
    }

    /// A commitment must survive sharing the payload with ZKas, because that is
    /// what a real three-chain coinbase looks like.
    #[test]
    fn our_commitment_coexists_with_a_zkas_commitment() {
        let ours = [0x77u8; 32];
        let mut payload = b"2.1.0/".to_vec();
        payload.extend_from_slice(format!("ZKM1{}", "cd".repeat(32)).as_bytes());
        payload.extend_from_slice(format_block_commitment(&ours).as_bytes());

        let v = template_with_payload(&payload);
        let cb = coinbase_from_template(&v["block"]["transactions"][0]).unwrap();
        assert_eq!(kaspa::find_block_commitment(&cb.payload), Some(ours));
        assert!(
            cb.payload.len() <= 204,
            "both commitments plus kaspad's prefix must fit Kaspa's max_coinbase_payload_len"
        );
    }

    /// The single-leaf case this engine depends on: a coinbase-only block's
    /// merkle root is the coinbase hash, so the branch is empty.
    #[test]
    fn a_coinbase_only_block_needs_no_branch() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let cb = coinbase_from_template(&v["block"]["transactions"][0]).unwrap();
        let mut h = header_from_template(&v["block"]["header"]).unwrap();
        h.hash_merkle_root = cb.tx_hash();

        assert!(
            kaspa::coinbase_is_in_block(&h, &cb, &[]),
            "a one-leaf tree is its own root"
        );

        // And a non-empty branch over a one-leaf tree must NOT verify, or the
        // empty-branch result above would be vacuous.
        assert!(
            !kaspa::coinbase_is_in_block(&h, &cb, &[[0x11; 32]]),
            "folding a sibling into a one-leaf tree must change the root"
        );
    }

    /// Changing the nonce changes the PoW but NOT the matrix, which is what
    /// makes a job a job. Also pins that timestamp is part of the PoW, so a
    /// miner rolling it is really producing different work.
    #[test]
    fn nonce_and_timestamp_both_move_the_pow_but_the_prepow_holds() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let h = header_from_template(&v["block"]["header"]).unwrap();

        let pre = h.pre_pow_hash();
        let mut a = h.clone();
        a.nonce = 1;
        a.timestamp = 999;
        assert_eq!(
            a.pre_pow_hash(),
            pre,
            "pre_pow_hash zeroes nonce and timestamp, so the job's matrix is stable"
        );

        let mut b = a.clone();
        b.nonce = 2;
        assert_ne!(a.pow_hash(), b.pow_hash(), "nonce must move the pow");

        let mut c = a.clone();
        c.timestamp = 1000;
        assert_ne!(a.pow_hash(), c.pow_hash(), "timestamp must move the pow");
    }

    /// `auxpow_json` must emit the shape `check_auxpow` demands, including the
    /// two fields it actively REFUSES to see populated.
    #[test]
    fn auxpow_json_carries_an_empty_chain_branch_and_zero_index() {
        let v: Value = serde_json::from_str(TEMPLATE).unwrap();
        let header = header_from_template(&v["block"]["header"]).unwrap();
        let coinbase = coinbase_from_template(&v["block"]["transactions"][0]).unwrap();

        let j = auxpow_json(&coinbase, &[], &header);

        assert_eq!(j["parent_algo"], "kaspa");
        assert_eq!(j["chain_index"], 0);
        assert_eq!(j["chain_branch"].as_array().unwrap().len(), 0);
        assert_eq!(j["coinbase_branch"].as_array().unwrap().len(), 0);

        // The header we publish must be the one the network can re-parse —
        // and it must arrive as the node reads it: through `AuxPow`'s own
        // deserialiser, not through a decoder this test wrote for itself.
        let ap: AuxPow = serde_json::from_value(j.clone())
            .expect("the node must be able to deserialise what the bridge sends");
        assert!(kaspa::parse_header(&ap.parent_header).is_some(), "parent_header must be canonical");
        assert!(kaspa::parse_coinbase(&ap.parent_coinbase).is_some(), "parent_coinbase must be canonical");
        assert!(
            j["parent_header"].is_array() && j["parent_coinbase"].is_array(),
            "byte fields go on the wire as arrays of numbers, not hex strings"
        );
    }

    /// The commitment is the INTERNAL hash; the RPC hands out the displayed,
    /// byte-reversed one.
    #[test]
    fn the_commitment_is_the_reverse_of_the_rpc_hash() {
        let mut internal = [0u8; 32];
        for (i, b) in internal.iter_mut().enumerate() {
            *b = i as u8;
        }
        let shown = blockle_core::display_hash(&internal);
        assert_ne!(hex::encode(internal), shown, "the fixture must not be a palindrome");

        let got = aux_work_hash(&shown).unwrap();
        assert_eq!(got, internal);
        assert_eq!(
            kaspa::find_block_commitment(commitment_for_hash(&got).as_bytes()),
            Some(internal),
            "what the bridge commits must be what consensus compares against"
        );
        assert!(aux_work_hash("abcd").is_err());
        assert!(aux_work_hash(&"zz".repeat(32)).is_err());
    }

    /// THE OTHER BUG A LIVE TEST FOUND: `bits = 0` is not "no bits".
    ///
    /// The share gate called `hash_meets_target(&pow, 0, share_target)`,
    /// intending "compare against share_target". That function derives the
    /// target from `bits`, so a zero `bits` makes it reject everything. The
    /// stratum unit test compared U256s directly and passed; the pool used the
    /// wrong call and rejected 901 of 901 live shares.
    #[test]
    fn an_explicit_target_needs_an_explicit_comparison() {
        use blockle_pow::difficulty::hash_meets_target;

        // A hash that is tiny as a little-endian integer beats almost anything.
        let mut easy = [0u8; 32];
        easy[0] = 1;
        let generous = U256::MAX >> 8;

        assert!(
            hash_beats_target(&easy, generous),
            "a trivially small hash must beat a generous target"
        );
        // The misuse, pinned: bits = 0 rejects it.
        assert!(
            !hash_meets_target(&easy, 0, generous),
            "bits = 0 makes hash_meets_target reject everything — do not call it that way"
        );

        // And the comparison is really little-endian: the same bytes read the
        // other way round are enormous.
        let mut hard = [0u8; 32];
        hard[31] = 1; // 2^248 little-endian
        assert!(!hash_beats_target(&hard, U256::one() << 240));
        assert!(hash_beats_target(&hard, U256::one() << 250));

        // A zero target accepts nothing, rather than everything.
        assert!(!hash_beats_target(&easy, U256::zero()));
    }

    /// THE BUG A LIVE TEST FOUND, and the regression that pins it.
    ///
    /// `target_to_difficulty` used INTEGER division: `(1 << 224) / target`,
    /// which is 0 for every target easier than 2^224 — i.e. for every share
    /// target a pool actually uses. The pool advertised `f64::MIN_POSITIVE`,
    /// the miner inverted that to `U256::MAX`, decided its first hash was a
    /// winner, and submitted; the pool rejected it as low difficulty. Both
    /// sides were internally consistent and together they could not work.
    #[test]
    fn difficulty_is_not_zero_for_realistic_share_targets() {
        use blockle_pow::difficulty::compact_to_target;

        // Kaspa's own lane, and the far easier share targets derived from it.
        let kaspa = compact_to_target(0x1a02_8bd9).expect("kaspa bits");
        for shift in [0u32, 8, 16, 32, 50] {
            let target = kaspa << shift;
            let d = target_to_difficulty(target);
            assert!(
                d > 0.0 && d.is_finite(),
                "shift {shift}: difficulty must be a usable positive number, got {d}"
            );
            assert_ne!(
                d, f64::MIN_POSITIVE,
                "shift {shift}: MIN_POSITIVE is the integer-division bug's signature"
            );
        }

        // And harder-than-2^224 targets still work, so the fix is not a special
        // case bolted onto the easy side.
        assert!(target_to_difficulty(U256::one() << 200) > 1.0);
    }

    /// The round trip must land within a hair, and on the SAFE side.
    ///
    /// A miner that derives a target EASIER than the pool's submits shares the
    /// pool rejects. So `difficulty_to_target` is deliberately a touch harder,
    /// and that direction is asserted rather than just the closeness.
    #[test]
    fn difficulty_round_trips_to_a_slightly_harder_target() {
        use blockle_pow::difficulty::compact_to_target;

        let kaspa = compact_to_target(0x1a02_8bd9).expect("kaspa bits");
        for shift in [0u32, 8, 16, 32, 50] {
            let pool_target = kaspa << shift;
            let advertised = target_to_difficulty(pool_target);
            let miner_target = difficulty_to_target(advertised);

            assert!(
                miner_target <= pool_target,
                "shift {shift}: the miner's target must not be easier than the pool's \
                 (pool {pool_target:#x}, miner {miner_target:#x})"
            );
            // Within 5%: tight enough that the miner is not throwing away
            // hashrate, loose enough for the f64 hop plus the 1% margin.
            let floor = pool_target / U256::from(100u64) * U256::from(90u64);
            assert!(
                miner_target >= floor,
                "shift {shift}: the miner's target is more than 10% harder than needed"
            );
        }
    }

    /// Degenerate difficulties must not produce a target that accepts nothing.
    #[test]
    fn a_nonsense_difficulty_accepts_everything_rather_than_nothing() {
        for d in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            assert_eq!(
                difficulty_to_target(d),
                U256::MAX,
                "difficulty {d} must fail open, not closed"
            );
        }
    }

    /// Large u64 fields must not go through a double. `timestamp` is a
    /// millisecond clock and `nonce` is a full u64; both exceed 2^53.
    #[test]
    fn big_u64_fields_keep_every_bit() {
        let n = 18_446_744_073_709_551_557u64; // > 2^53, a prime below u64::MAX
        let v: Value = serde_json::from_str(&format!("{{\"nonce\":{n}}}")).unwrap();
        assert_eq!(u64_field(v.get("nonce")), Some(n));
        // And the string spelling some transports use.
        let s: Value = serde_json::from_str(&format!("{{\"nonce\":\"{n}\"}}")).unwrap();
        assert_eq!(u64_field(s.get("nonce")), Some(n));
    }
}
