//! ADVERSARIAL, on REAL mainnet blocks: `Chain::from_stored_blocks` skips
//! re-deriving proof of work under a checkpoint it verifies, and this is the
//! evidence that the shortcut is a shortcut and not a hole.
//!
//! Three properties, in the order they matter:
//!
//!   1. EQUIVALENCE — a trusted replay and a full replay of the same blocks
//!      produce byte-identical state (`state_fingerprint`). If this fails, the
//!      optimisation changes consensus state and must not ship.
//!   2. TAMPERING BELOW THE HORIZON IS STILL CAUGHT. This is the whole
//!      soundness argument: skipping the solution check is safe *because*
//!      `prev_hash` linkage plus the checkpoint pin every block's exact bytes.
//!      A test that only corrupted blocks ABOVE the horizon would pass while
//!      proving nothing about the blocks whose work we stopped checking.
//!   3. A CHAIN TOO SHORT TO REACH A CHECKPOINT IS VERIFIED IN FULL. The
//!      dangerous bug would be trusting up to checkpoint height H on a datadir
//!      that stops below H — every block skipped and the commitment that
//!      justified skipping never reached.
//!
//!   BLOCKLE_MAINNET_BLOCKS=/path/to/blocks.jsonl \
//!     cargo test -p blockle-chain --release --test zz_trusted_replay_equivalence -- --nocapture

use blockle_chain::params::MAINNET_CHECKPOINTS;
use blockle_chain::{Chain, ChainParams};
use blockle_core::Block;

fn load(limit: usize) -> Option<Vec<Block>> {
    let path = std::env::var("BLOCKLE_MAINNET_BLOCKS").ok()?;
    let f = std::fs::File::open(&path).expect("open blocks.jsonl");
    let r = std::io::BufReader::with_capacity(1 << 20, f);
    use std::io::BufRead as _;
    let blocks: Vec<Block> = r
        .lines()
        .map_while(Result::ok)
        .filter(|l| !l.trim().is_empty())
        .take(limit)
        .map(|l| serde_json::from_str(&l).expect("parse block"))
        .collect();
    eprintln!("loaded {} real mainnet blocks", blocks.len());
    Some(blocks)
}

/// Enough blocks to clear the first two checkpoints (53,000 and 59,999) so the
/// horizon is real, without replaying the whole chain twice in CI.
fn limit() -> usize {
    std::env::var("BLOCKLE_TRUST_LIMIT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(60_500)
}

#[test]
fn a_trusted_replay_and_a_full_replay_agree() {
    let Some(blocks) = load(limit()) else {
        eprintln!("SKIPPED: set BLOCKLE_MAINNET_BLOCKS");
        return;
    };
    let highest = MAINNET_CHECKPOINTS
        .iter()
        .map(|(h, _)| *h)
        .filter(|h| (*h as usize) < blocks.len())
        .max()
        .expect("the fixture must contain at least one checkpoint to be meaningful");
    eprintln!("trust horizon should be checkpoint {highest}");

    let p = ChainParams::mainnet();
    let full = Chain::from_blocks(p.clone(), blocks.clone()).expect("full replay");
    let trusted = Chain::from_stored_blocks(p, blocks).expect("trusted replay");

    assert_eq!(full.height(), trusted.height(), "height differs");
    assert_eq!(full.total_work(), trusted.total_work(), "total work differs");
    assert_eq!(full.utxos.len(), trusted.utxos.len(), "utxo count differs");
    // The one that covers every map at once, including any field added later.
    assert_eq!(
        full.state_fingerprint(),
        trusted.state_fingerprint(),
        "trusted replay produced DIFFERENT state — the shortcut is not a shortcut"
    );
}

#[test]
fn tampering_below_the_trust_horizon_is_still_rejected() {
    let Some(blocks) = load(limit()) else {
        eprintln!("SKIPPED: set BLOCKLE_MAINNET_BLOCKS");
        return;
    };
    let highest = MAINNET_CHECKPOINTS
        .iter()
        .map(|(h, _)| *h)
        .filter(|h| (*h as usize) < blocks.len())
        .max()
        .expect("fixture must contain a checkpoint");

    // Well below the horizon — exactly the region whose proof of work a
    // trusted replay does NOT re-derive.
    let victim = (highest / 2) as usize;
    for mutate in ["nonce", "time", "merkle"] {
        let mut t = blocks.clone();
        let h = &mut t[victim].header;
        match mutate {
            "nonce" => h.nonce[0] ^= 0x01,
            "time" => h.time ^= 0x01,
            _ => h.merkle_root[0] ^= 0x01,
        }
        let err = Chain::from_stored_blocks(ChainParams::mainnet(), t)
            .err()
            .unwrap_or_else(|| {
                panic!("a trusted replay ACCEPTED a chain with {mutate} corrupted at height {victim} — the checkpoint did not pin it")
            });
        eprintln!("corrupt {mutate} at {victim} -> rejected: {err}");
    }
}

#[test]
fn a_chain_that_reaches_no_checkpoint_is_verified_in_full() {
    let first = MAINNET_CHECKPOINTS.iter().map(|(h, _)| *h).min().expect("checkpoints");
    // Stop short of the FIRST checkpoint, so no commitment covers any block.
    let Some(blocks) = load(first as usize) else {
        eprintln!("SKIPPED: set BLOCKLE_MAINNET_BLOCKS");
        return;
    };
    assert!((blocks.len() as u64) <= first, "fixture must stop below the first checkpoint");

    /*
     * CORRUPT THE *LAST* BLOCK, AND NOTHING ELSE.
     *
     * This is the only position that isolates the question. Altering any
     * earlier block changes its hash, so the block AFTER it fails the
     * `prev_hash` check and the chain is rejected whether or not the proof of
     * work was ever examined — a passing test there would prove nothing about
     * verification. The final block has no successor, so the only thing that
     * can reject it is the work check itself.
     *
     * `nonce`, not `solution`: a merge-mined block carries an empty solution
     * (its work lives in the parent), and most of this chain is merge-mined.
     * Changing the nonce invalidates BOTH shapes — the Equihash solution for a
     * native block, and the header-hash commitment inside the parent coinbase
     * for an auxpow one.
     */
    let last = blocks.len() - 1;
    let mut t = blocks.clone();
    t[last].header.nonce[0] ^= 0x01;
    let err = Chain::from_stored_blocks(ChainParams::mainnet(), t)
        .err()
        .expect("a chain below every checkpoint was trusted anyway — the horizon is not bounded by length");
    eprintln!("corrupt nonce in the final block below every checkpoint -> rejected: {err}");

    // And the untampered short chain must still load.
    Chain::from_stored_blocks(ChainParams::mainnet(), blocks).expect("clean short chain loads");
}

#[test]
fn tampering_above_the_trust_horizon_is_rejected() {
    // The complement of the test above: with a checkpoint reachable, blocks
    // ABOVE it get no trust and their work must still be verified. Again the
    // final block, for the same reason — nothing downstream can catch it.
    let Some(blocks) = load(limit()) else {
        eprintln!("SKIPPED: set BLOCKLE_MAINNET_BLOCKS");
        return;
    };
    let highest = MAINNET_CHECKPOINTS
        .iter()
        .map(|(h, _)| *h)
        .filter(|h| (*h as usize) < blocks.len())
        .max()
        .expect("fixture must contain a checkpoint");
    let last = blocks.len() - 1;
    assert!(last as u64 > highest, "the fixture must extend past the checkpoint");

    let mut t = blocks.clone();
    t[last].header.nonce[0] ^= 0x01;
    let err = Chain::from_stored_blocks(ChainParams::mainnet(), t)
        .err()
        .expect("a corrupted block ABOVE the trust horizon was accepted");
    eprintln!("corrupt nonce at {last} (above checkpoint {highest}) -> rejected: {err}");
}
