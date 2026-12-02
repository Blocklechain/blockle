//! Every parent algorithm the pool will serve work for must retarget on a
//! lane the chain actually has.
//!
//! THE FIELD REPORT: `createauxblock "kaspa"` advertised bits `1a3298fe`
//! while `connect_block` required `1e112b70`, so every share the Kaspa lane
//! produced came back `BadBits` and the lane could not mine a block.
//!
//! The cause was a string used as a lane that is not one. `"kaspa"` is an
//! accepted parent ALGORITHM, but it deliberately shares the `kheavyhash`
//! LANE (adding an eleventh lane would retarget all ten). `createauxblock`
//! passed the algorithm name straight to `next_bits_for_at`, which then
//! retargeted a lane with no blocks in it, while `connect_block` went through
//! `lane_of` and got the real one.
//!
//! So the invariant is not "the names match" — for `kaspa` they must not. It
//! is that the mapping's OUTPUT is always a lane that exists.

use blockle_chain::{Chain, ChainParams};
use blockle_pow::parent::FIXED_HEADER_ALGOS;

/// Everything `createauxblock` accepts as a parent algorithm. Kept here as a
/// literal rather than imported, so that widening the pool's accept list
/// without checking the lane mapping fails this test by omission.
fn accepted_parent_algos() -> Vec<&'static str> {
    let mut v = vec!["equihash", "kaspa"];
    v.extend(FIXED_HEADER_ALGOS);
    v
}

#[test]
fn every_accepted_parent_algorithm_maps_to_a_real_lane() {
    let chain = Chain::new(ChainParams::mainnet());
    let lanes = chain.lanes();

    for algo in accepted_parent_algos() {
        let lane = Chain::lane_for_parent_algo(algo);
        assert_ne!(
            lane, "unknown",
            "parent algorithm {algo} has no lane, so connect_block rejects it \
             outright"
        );
        assert!(
            lanes.contains(&lane),
            "parent algorithm {algo} maps to lane {lane}, which is not in \
             lanes() — difficulty for it retargets an empty lane, so the bits \
             the pool advertises can never be the bits connect_block expects"
        );
    }
}

/// The one deliberate mismatch, pinned. If this ever becomes an identity the
/// change is a difficulty change for all ten lanes, not a rename.
#[test]
fn kaspa_shares_the_kheavyhash_lane() {
    assert_eq!(Chain::lane_for_parent_algo("kaspa"), "kheavyhash");
    assert_eq!(Chain::lane_for_parent_algo("kheavyhash"), "kheavyhash");
    assert_eq!(
        Chain::new(ChainParams::mainnet()).lanes().len(),
        10,
        "the Kaspa lane shares kheavyhash precisely so this stays at ten"
    );
}

/// A block's lane and its algorithm's lane are the same thing, so the pool
/// and consensus cannot disagree about which one a block is on.
#[test]
fn lane_of_a_block_agrees_with_the_algorithm_mapping() {
    use blockle_core::{AuxPow, Block, BlockHeader};

    // A header of zeroes: `lane_of` reads only `aux_pow`, so nothing else here
    // is an input to what is being tested.
    let header = BlockHeader {
        version: 1,
        prev_hash: [0u8; 32],
        merkle_root: [0u8; 32],
        state_root: [0u8; 32],
        time: 0,
        bits: 0,
        nonce: [0u8; 32],
        solution: vec![],
    };

    for algo in accepted_parent_algos() {
        let mut block = Block {
            header: header.clone(),
            transactions: vec![],
            aux_pow: None,
        };
        assert_eq!(Chain::lane_of(&block), "native", "no aux_pow is the native lane");

        block.aux_pow = Some(AuxPow {
            parent_algo: algo.to_string(),
            parent_header: vec![],
            parent_coinbase: vec![],
            coinbase_branch: vec![],
            chain_branch: vec![],
            chain_index: 0,
        });
        assert_eq!(
            Chain::lane_of(&block),
            Chain::lane_for_parent_algo(algo),
            "lane_of and lane_for_parent_algo disagree about {algo}"
        );
    }
}
