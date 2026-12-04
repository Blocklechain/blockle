//! A REAL Kaspa template, through the REAL consensus check, to an accepted
//! BLOCK block.
//!
//! WHY THIS FILE EXISTS.
//!
//! `trio.rs`'s unit tests prove the engine's pieces: that a template parses,
//! that `blueWork` gets stripped to canonical form, that the commitment is
//! found, that a one-leaf tree needs no branch. Every one of them is a
//! statement about the engine's own output.
//!
//! None of them proves the thing that actually matters — that `check_auxpow`
//! ACCEPTS what the engine builds. That is a different claim, and it is the one
//! that costs a found block if it is wrong. The failure mode is specific: an
//! engine whose proof is self-consistent and which consensus rejects produces a
//! pool that mines perfectly and submits nothing, and the only symptom is
//! revenue that never arrives.
//!
//! The test is possible because of an asymmetry worth stating plainly: BLOCK
//! checks the parent header's kHeavyHash against BLOCK'S OWN TARGET, not
//! Kaspa's. A header that would never be a Kaspa block is still a perfectly
//! good BLOCK parent. So a regtest chain at `pow_limit = MAX >> 4` — about 16
//! hashes — can be mined on a CPU using a header taken from mainnet, and the
//! whole proof path runs for real: canonical re-serialisation, the kHeavyHash,
//! the commitment scan, the merkle fold, and `connect_block`.
//!
//! The negative cases are the point of the file as much as the positive one. A
//! proof that is accepted tells you the happy path works; proofs that are
//! refused for the RIGHT REASON tell you the check is actually checking.

use blockle_core::{AuxPow, Block};
use blockle_chain::{build_template, mine_block, Chain, ChainParams};
use blockle_core::keys::Keypair;
use blockle_node::trio;
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};
use blockle_pow::kaspa::{KaspaCoinbase, KaspaHeader};
use serde_json::Value;

/// A template captured from a synced mainnet kaspad over its JSON wRPC.
///
/// Trimmed to one parent level (mainnet sends 56) and one output. `blueWork` is
/// verbatim, leading zero bytes included, because that is what the RPC emits
/// and stripping them is the engine's job.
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

fn regtest() -> ChainParams {
    ChainParams::regtest()
}

/// A regtest chain with genesis mined in. `Chain::new` is empty.
fn fresh_chain() -> (Chain, [u8; 32], i64) {
    let addr = Keypair::generate().address();
    let mut chain = Chain::new(regtest());
    let (genesis, _) = mine_block(&chain, addr, &[]).expect("genesis mines");
    let t0 = genesis.header.time as i64;
    chain.connect_block(genesis).expect("genesis connects");
    (chain, addr, t0)
}

/// A BLOCK block templated onto the tip, retargeted for the Kaspa lane.
///
/// The lane is `kheavyhash`, NOT `kaspa` — a Kaspa parent shares the
/// kheavyhash lane rather than adding an eleventh one, and asking for bits on a
/// lane that does not exist yields work `connect_block` is always going to
/// refuse.
fn block_on_tip(chain: &Chain, addr: [u8; 32], time: i64) -> Block {
    let (mut block, _) = build_template(chain, addr, &[]).expect("template");
    block.header.time = time as u32;
    block.header.bits = chain.next_bits_for_at(Chain::lane_for_parent_algo("kaspa"), time);
    block.header.nonce = [0u8; 32];
    block.header.solution = vec![];
    block
}

/// The mainnet template, with its coinbase payload rewritten to commit to
/// `block_hash` and its merkle root recomputed to match.
///
/// Rewriting the root is correct rather than a shortcut: the coinbase is the
/// only transaction, so the root IS its hash, and changing the payload changes
/// that hash. A test that left the original root would be proving that the
/// merkle check fails, not that it passes.
fn parent_committing_to(block_hash: &[u8; 32]) -> (KaspaHeader, KaspaCoinbase) {
    let v: Value = serde_json::from_str(TEMPLATE).expect("fixture parses");

    // Shaped like a real payload: kaspad's version prefix, a pool tag, a ZKas
    // commitment, then ours. If the scan only worked at a fixed offset, or
    // only in a payload containing nothing else, this is where it would show.
    let mut payload = b"2.1.0/blockle-trio/".to_vec();
    payload.extend_from_slice(format!("ZKM1{}", "cd".repeat(32)).as_bytes());
    payload.extend_from_slice(trio::commitment_for_hash(block_hash).as_bytes());
    assert!(
        payload.len() <= 204,
        "must fit Kaspa's max_coinbase_payload_len, or no real pool could send it"
    );

    let mut tx = v["block"]["transactions"][0].clone();
    tx["payload"] = Value::String(hex::encode(&payload));
    let coinbase = trio::coinbase_from_template(&tx).expect("coinbase parses");

    let mut header = trio::header_from_template(&v["block"]["header"]).expect("header parses");
    header.hash_merkle_root = coinbase.tx_hash();
    (header, coinbase)
}

/// Grind the parent's nonce until its kHeavyHash meets BLOCK's target.
///
/// Expected work at regtest's `pow_limit` (MAX >> 4) is ~16 hashes; the cap is
/// generous so a fluke run fails with a clear message rather than hanging.
fn grind(header: &KaspaHeader, block_bits: u32) -> KaspaHeader {
    let limit = compact_to_target(block_bits).expect("valid bits");
    let mut h = header.clone();
    for nonce in 0u64..2_000_000 {
        h.nonce = nonce;
        if hash_meets_target(&h.pow_hash(), block_bits, limit) {
            return h;
        }
    }
    panic!("no nonce met BLOCK's regtest target in 2,000,000 tries");
}

fn auxpow_for(coinbase: &KaspaCoinbase, solved: &KaspaHeader) -> AuxPow {
    AuxPow {
        parent_algo: "kaspa".into(),
        parent_header: solved.encode(),
        parent_coinbase: coinbase.encode(),
        coinbase_branch: vec![],
        chain_branch: vec![],
        chain_index: 0,
    }
}

/// THE TEST THIS FILE IS FOR: consensus accepts what the engine builds.
#[test]
fn a_real_kaspa_parent_is_accepted_as_proof_of_work_for_a_block_block() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);

    let (header, coinbase) = parent_committing_to(&block.header.hash());
    let solved = grind(&header, block.header.bits);

    // Sanity, before consensus is asked: the engine's own view agrees that
    // this wins BLOCK. If this fails the grind is wrong, not consensus.
    let job_verdict = hash_meets_target(
        &solved.pow_hash(),
        block.header.bits,
        compact_to_target(block.header.bits).unwrap(),
    );
    assert!(job_verdict, "the ground header must meet BLOCK's target");

    block.aux_pow = Some(auxpow_for(&coinbase, &solved));
    let expect_tip = block.header.hash();

    chain
        .connect_block(block)
        .expect("consensus must accept a real Kaspa parent that commits to this header");

    assert_eq!(chain.height(), Some(1));
    assert_eq!(chain.tip_hash(), expect_tip);
}

/// And the engine's own `solve()` must agree with consensus about the same
/// header — otherwise a pool would either discard winners or submit losers.
#[test]
fn the_engines_verdict_matches_what_consensus_does() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);
    let (header, coinbase) = parent_committing_to(&block.header.hash());
    let solved = grind(&header, block.header.bits);

    let job = trio::Job {
        parent_header: header,
        parent_coinbase: coinbase.clone(),
        coinbase_branch: vec![],
        block: block.clone(),
        block_bits: block.header.bits,
    };
    let (replayed, verdict) = trio::solve(&job, solved.nonce, solved.timestamp);

    assert_eq!(
        replayed.block_hash(),
        solved.block_hash(),
        "solve() must reproduce the same header from (nonce, timestamp)"
    );
    assert!(verdict.block, "solve() must call this a BLOCK win");
    assert!(verdict.is_share());
    // Mainnet Kaspa difficulty is far above regtest's, so this header is NOT a
    // Kaspa block. That asymmetry is exactly what makes this test possible.
    assert!(
        !verdict.parent,
        "a regtest-difficulty solve must not be mistaken for a Kaspa block"
    );

    block.aux_pow = Some(auxpow_for(&coinbase, &replayed));
    chain.connect_block(block).expect("and consensus agrees");
}

// ── the refusals, each for its own reason ────────────────────────────────────

/// A parent that commits to a DIFFERENT BLOCK header must be refused. This is
/// the one that matters for theft: without it, one Kaspa solve could be replayed
/// against any number of BLOCK blocks.
#[test]
fn a_parent_committing_to_another_block_is_refused() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);

    let wrong = [0x5au8; 32];
    assert_ne!(wrong, block.header.hash());
    let (header, coinbase) = parent_committing_to(&wrong);
    let solved = grind(&header, block.header.bits);

    block.aux_pow = Some(auxpow_for(&coinbase, &solved));
    let err = match chain.connect_block(block) {
        Err(e) => e.to_string(),
        Ok(_) => panic!("a parent committing to another block must not be accepted"),
    };
    assert!(
        err.contains("commits a different block"),
        "expected the commitment mismatch, got: {err}"
    );
}

/// A payload with no commitment at all.
#[test]
fn a_parent_with_no_commitment_is_refused() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);

    let (header, coinbase) = parent_committing_to(&block.header.hash());
    // Strip the tag, keep everything else, and re-root so the merkle proof
    // still holds — isolating the commitment check from the merkle check.
    let mut stripped = coinbase.clone();
    stripped.payload = b"2.1.0/blockle-trio/".to_vec();
    let mut h = header;
    h.hash_merkle_root = stripped.tx_hash();
    let solved = grind(&h, block.header.bits);

    block.aux_pow = Some(auxpow_for(&stripped, &solved));
    let err = match chain.connect_block(block) {
        Err(e) => e.to_string(),
        Ok(_) => panic!("a parent with no BLK1 commitment must not be accepted"),
    };
    assert!(
        err.contains("no BLK1 commitment"),
        "expected the missing-commitment error, got: {err}"
    );
}

/// A coinbase that is not the parent block's transaction 0. The commitment is
/// correct here — only the merkle fold fails — so this isolates the proof that
/// the committing coinbase really belongs to the block that did the work.
#[test]
fn a_coinbase_not_in_the_parent_block_is_refused() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);

    let (mut header, coinbase) = parent_committing_to(&block.header.hash());
    // Leave the root pointing at something else entirely.
    header.hash_merkle_root = [0x99u8; 32];
    let solved = grind(&header, block.header.bits);

    block.aux_pow = Some(auxpow_for(&coinbase, &solved));
    let err = match chain.connect_block(block) {
        Err(e) => e.to_string(),
        Ok(_) => panic!("an unproven coinbase must not be accepted"),
    };
    assert!(
        err.contains("not proven in parent block"),
        "expected the merkle failure, got: {err}"
    );
}

/// `chain_branch` and `chain_index` must be empty and zero. Consensus REFUSES
/// populated values rather than ignoring them, so that a prover cannot attach a
/// tree path that would be silently dropped.
#[test]
fn a_populated_chain_branch_is_refused_not_ignored() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);
    let (header, coinbase) = parent_committing_to(&block.header.hash());
    let solved = grind(&header, block.header.bits);

    let mut ap = auxpow_for(&coinbase, &solved);
    ap.chain_branch = vec![[0x11u8; 32]];
    block.aux_pow = Some(ap);

    let err = match chain.connect_block(block) {
        Err(e) => e.to_string(),
        Ok(_) => panic!("a populated chain_branch must be refused"),
    };
    assert!(
        err.contains("chain_branch must be empty"),
        "expected the chain_branch refusal, got: {err}"
    );
}

/// An insufficient nonce. Proves the PoW is genuinely checked against BLOCK's
/// target and that every acceptance above was earned by the grind.
#[test]
fn a_parent_whose_pow_misses_blocks_target_is_refused() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);
    let (mut header, coinbase) = parent_committing_to(&block.header.hash());

    // Find a nonce that explicitly FAILS, rather than trusting that nonce 0
    // happens to.
    let limit = compact_to_target(block.header.bits).unwrap();
    let mut failing = None;
    for nonce in 0u64..10_000 {
        header.nonce = nonce;
        if !hash_meets_target(&header.pow_hash(), block.header.bits, limit) {
            failing = Some(nonce);
            break;
        }
    }
    header.nonce = failing.expect("some nonce must miss even a regtest target");

    block.aux_pow = Some(auxpow_for(&coinbase, &header));
    assert!(
        chain.connect_block(block).is_err(),
        "a parent that does not meet BLOCK's target must be refused"
    );
}

/// The canonical-encoding rule, end to end: an unstripped `blueWork` is what a
/// naive template reader produces, and it must fail rather than half-work.
#[test]
fn an_unstripped_blue_work_fails_consensus() {
    let (mut chain, addr, t0) = fresh_chain();
    let mut block = block_on_tip(&chain, addr, t0 + 1);
    let (header, coinbase) = parent_committing_to(&block.header.hash());
    let solved = grind(&header, block.header.bits);

    let mut ap = auxpow_for(&coinbase, &solved);
    // Re-emit the header the way an engine without `minimal_be` would.
    let mut naive = solved.clone();
    naive.blue_work.insert(0, 0);
    ap.parent_header = naive.encode();
    block.aux_pow = Some(ap);

    let err = match chain.connect_block(block) {
        Err(e) => e.to_string(),
        Ok(_) => panic!("a non-canonical parent header must not be accepted"),
    };
    assert!(
        err.contains("malformed kaspa parent header"),
        "expected the canonical-encoding refusal, got: {err}"
    );
}

/// Two BLOCK blocks in a row, each with its own Kaspa parent — a pool does this
/// continuously, and a one-block test would not catch work that is only valid
/// against genesis.
#[test]
fn consecutive_blocks_each_with_their_own_parent() {
    let (mut chain, addr, t0) = fresh_chain();

    for i in 1..=3i64 {
        let mut block = block_on_tip(&chain, addr, t0 + i);
        let (header, coinbase) = parent_committing_to(&block.header.hash());
        let solved = grind(&header, block.header.bits);
        block.aux_pow = Some(auxpow_for(&coinbase, &solved));
        let want = block.header.hash();
        chain
            .connect_block(block)
            .unwrap_or_else(|e| panic!("block {i} must connect: {e}"));
        assert_eq!(chain.tip_hash(), want);
    }
    assert_eq!(chain.height(), Some(3));
}
