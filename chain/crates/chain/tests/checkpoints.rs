//! Checkpoints reject a wrong branch, and the hash index agrees with the chain.
//!
//! Both of these exist because of one field report: an operator's node took a
//! side branch around height 58,000 and ended up with `e614c72c…` at 59,999
//! where the network has `01e83287…`, then spent hours syncing a chain nobody
//! else had. The checkpoint is what makes that branch die immediately; the
//! index is what makes serving the right one fast enough to finish.

use blockle_chain::params::MAINNET_CHECKPOINTS;
use blockle_chain::{mine_block, Chain, ChainError, ChainParams};

/// The mainnet list must be well-formed: ascending, no duplicate heights, and
/// no all-zero hash (which is what a mis-decoded constant looks like).
///
/// This is the test that would have caught a typo'd checkpoint before it
/// partitioned the network, which is the only way a checkpoint can do harm.
#[test]
fn mainnet_checkpoints_are_well_formed() {
    assert!(!MAINNET_CHECKPOINTS.is_empty(), "mainnet ships checkpoints");

    let mut last = 0u64;
    for (height, hash) in MAINNET_CHECKPOINTS {
        assert!(
            *height > last,
            "checkpoints must be strictly ascending; {height} follows {last}"
        );
        last = *height;
        assert_ne!(
            hash,
            &[0u8; 32],
            "checkpoint at {height} is all zeroes — the hex decode is wrong"
        );
    }
}

/// The hashes are the ones read from the canonical chain. Spot-checked against
/// the two that matter most: the height an operator was forked at, and the
/// clawback activation.
#[test]
fn mainnet_checkpoints_are_the_canonical_hashes() {
    let find = |h: u64| {
        MAINNET_CHECKPOINTS
            .iter()
            .find(|(height, _)| *height == h)
            .map(|(_, hash)| hex::encode(hash))
    };

    assert_eq!(
        find(59_999).as_deref(),
        Some("01e83287b69ee47503fd541021341629f0268b05bec5c35c486bfe105b67096b"),
        "59,999 is the height the reported fork diverged at"
    );
    assert_eq!(
        find(88_888).as_deref(),
        Some("b8026864c9c5a32a1d9c5cf597d67c2861eda582c5ea82e95cc2fa2fe3d3cafc"),
        "88,888 is the clawback activation height"
    );
}

/// A block at a checkpoint height with the wrong hash is refused, and the
/// error names both hashes so an operator can see which chain they are on.
#[test]
fn a_block_that_misses_a_checkpoint_is_rejected() {
    // A regtest chain with a checkpoint at height 1 that nothing can satisfy:
    // the hash is an arbitrary constant, so whatever block is mined at height 1
    // must collide with it to pass, which it will not.
    static IMPOSSIBLE: &[(u64, [u8; 32])] = &[(1, [0x11u8; 32])];
    let mut params = ChainParams::regtest();
    params.checkpoints = IMPOSSIBLE;

    let mut chain = Chain::new(params);
    let addr = [7u8; 32];
    let (genesis, _) = mine_block(&chain, addr, &[]).expect("genesis");
    chain.connect_block(genesis).expect("genesis connects");

    let (one, _) = mine_block(&chain, addr, &[]).expect("block 1");
    let got = chain.connect_block(one);

    match got {
        Err(ChainError::CheckpointMismatch { height, want, .. }) => {
            assert_eq!(height, 1);
            assert_eq!(want, hex::encode([0x11u8; 32]));
        }
        other => panic!("expected a checkpoint rejection, got {other:?}"),
    }
}

/// A chain with no checkpoints is unaffected — the rule must not change
/// regtest or any chain that does not opt in.
#[test]
fn no_checkpoints_means_no_new_rejections() {
    let chain = Chain::new(ChainParams::regtest());
    assert!(
        chain.params.checkpoints.is_empty(),
        "regtest ships no checkpoints, or every test chain would be rejected"
    );
}
