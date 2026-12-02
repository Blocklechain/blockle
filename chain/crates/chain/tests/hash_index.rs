//! The header-hash index must agree with the scan it replaced.
//!
//! `hash_pos` arrived in v1.1.4 to stop `serve_blocks` from re-hashing every
//! header in the chain. v1.1.5 moved two more serving paths onto it —
//! `submit_block`'s "do we already have this?" and `serve_headers`' fork-point
//! search — so three places where a wrong answer is a wrong answer to a PEER
//! now depend on it, and nothing tested it but a `debug_assert`.
//!
//! The failure that matters is not a panic. If the index returned a height for
//! a hash the chain does not have, `serve_headers` would compute a fork point
//! from it and send a syncing node headers from the wrong place — which is how
//! a node ends up on a side branch, the thing the checkpoints exist to catch.
//! So `None` for an unknown hash is asserted as carefully as the hits.

use blockle_chain::{mine_block, Chain, ChainParams};

fn chain_of(n: usize) -> Chain {
    let mut chain = Chain::new(ChainParams::regtest());
    let addr = [3u8; 32];
    for _ in 0..n {
        let (b, _) = mine_block(&chain, addr, &[]).expect("mine");
        chain.connect_block(b).expect("connects");
    }
    chain
}

/// The differential oracle: the index against the whole-chain scan, for every
/// block. This is the equality the three call sites assume.
#[test]
fn the_index_agrees_with_the_scan_for_every_block() {
    let chain = chain_of(40);
    assert_eq!(chain.blocks.len(), 40);

    for (height, block) in chain.blocks.iter().enumerate() {
        let hash = block.header.hash();

        // What the code used to do, kept here as the reference.
        let scanned = chain
            .blocks
            .iter()
            .position(|b| b.header.hash() == hash)
            .map(|i| i as u32);

        assert_eq!(
            chain.height_of(&hash),
            scanned,
            "the index and the scan disagree at height {height}"
        );
        assert_eq!(chain.height_of(&hash), Some(height as u32));
        assert_eq!(
            chain.block_by_hash(&hash).map(|b| b.header.hash()),
            Some(hash),
            "block_by_hash returned a different block at height {height}"
        );
    }

    // Debug-only helper: it is #[cfg(debug_assertions)], and CI runs the tests
    // in release. The assertions above already prove the equivalence this
    // cross-check tests; this is the belt to their braces when it exists.
    #[cfg(debug_assertions)]
    chain.debug_assert_hash_pos();
}

/// A hash the chain does not have must miss. `serve_headers` turns a hit into
/// `start = height + 1` and serves headers from there, so a false hit sends a
/// peer the wrong branch.
#[test]
fn an_unknown_hash_is_not_found() {
    let chain = chain_of(10);

    for probe in [[0u8; 32], [0xffu8; 32], [0x5au8; 32]] {
        assert_eq!(
            chain.height_of(&probe),
            None,
            "an absent hash must not resolve to a height"
        );
        assert!(chain.block_by_hash(&probe).is_none());
    }

    // And a hash that is real but belongs to a DIFFERENT chain: the shape a
    // locator from a peer on a side branch actually has.
    let other = chain_of(12);
    let foreign = other.blocks[11].header.hash();
    assert_eq!(
        chain.height_of(&foreign),
        None,
        "a block from another branch must not resolve against this chain"
    );
}

/// Rebuilding a chain from its blocks rebuilds the index. This is the path a
/// reorg restore and a node restart both take, and a chain whose index was
/// built only by `connect_block` would quietly serve from a stale one.
#[test]
fn rebuilding_from_blocks_rebuilds_the_index() {
    let chain = chain_of(25);
    let blocks: Vec<_> = chain.blocks.iter().map(|b| (**b).clone()).collect();

    let rebuilt = Chain::from_blocks(ChainParams::regtest(), blocks).expect("rebuild");
    #[cfg(debug_assertions)]
    rebuilt.debug_assert_hash_pos();

    for (height, block) in rebuilt.blocks.iter().enumerate() {
        assert_eq!(
            rebuilt.height_of(&block.header.hash()),
            Some(height as u32),
            "the rebuilt index is wrong at height {height}"
        );
    }
    assert_eq!(rebuilt.tip_hash(), chain.tip_hash());
}
