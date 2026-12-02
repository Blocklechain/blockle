//! Checkpoints reject a wrong branch, and the table is in the right byte order.
//!
//! Both of these exist because of field reports. The first: an operator's node
//! took a side branch around height 58,000 and ended up with `e614c72c…` at
//! 59,999 where the network has `01e83287…`. The second, worse one: v1.1.4
//! shipped the checkpoint table in DISPLAY byte order while `connect_block`
//! compares against INTERNAL order, so every node rejected the real chain at
//! height 53,000 — including from our own published bootstrap file.
//!
//! The test that was supposed to prevent that compared `hex::encode(hash)`
//! against the same display-order string the table was written in. It was
//! consistent with the bug and proved nothing, which is the whole lesson:
//! **a hash test that never touches a real block tests only itself.**

use blockle_chain::genesis::embedded_genesis;
use blockle_chain::params::{hex_hash_for_test, MAINNET_CHECKPOINTS};
use blockle_chain::{mine_block, Chain, ChainError, ChainParams};
use blockle_core::display_hash;

/// THE REGRESSION TEST. Decoding a display-order hash must produce the bytes
/// `header.hash()` actually returns.
///
/// Pinned to the embedded mainnet genesis: a real header, already in the
/// binary, so this needs no fixture and cannot be satisfied by being
/// self-consistent. Had this existed, v1.1.4 would not have shipped.
#[test]
fn checkpoint_decoding_round_trips_a_real_block() {
    let genesis = embedded_genesis("blockle-main").expect("mainnet has an embedded genesis");
    let internal = genesis.header.hash();
    let displayed = display_hash(&internal);

    assert_eq!(
        hex_hash_for_test(&displayed),
        internal,
        "hex_hash must turn an explorer-order hash into internal bytes; if this \
         fails, every checkpoint is byte-reversed and no node can load the chain"
    );

    // And the two orders really are different, so the assertion above is not
    // vacuously true for a palindromic hash.
    assert_ne!(
        displayed,
        hex::encode(internal),
        "display and internal order must differ, or this test proves nothing"
    );
}

/// The mainnet list must be well-formed: ascending, no duplicate heights, and
/// no all-zero hash (which is what a mis-decoded constant looks like).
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

/// The hashes are the ones the explorer shows. Compared through `display_hash`,
/// which is the conversion the old version of this test was missing.
#[test]
fn mainnet_checkpoints_are_the_canonical_hashes() {
    let find = |h: u64| {
        MAINNET_CHECKPOINTS
            .iter()
            .find(|(height, _)| *height == h)
            .map(|(_, hash)| display_hash(hash))
    };

    assert_eq!(
        find(53_000).as_deref(),
        Some("05e457ff9e6abbde4e0f200287138e1f83f5553ec53944ed8230730d2c381dca"),
        "53,000 is the cross-algo activation, and the height v1.1.4 died at"
    );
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

/// Every checkpoint against the real chain. Opt-in, because it needs the
/// block file — but it is the check that proves the table end to end, and it
/// is what `scripts/verify-checkpoints.sh` runs before a release.
///
///   BLOCKLE_MAINNET_BLOCKS=/path/to/blocks.jsonl \
///     cargo test -p blockle-chain --release --test checkpoints -- --nocapture
#[test]
fn every_checkpoint_matches_the_real_chain() {
    let Ok(path) = std::env::var("BLOCKLE_MAINNET_BLOCKS") else {
        eprintln!("SKIPPED: set BLOCKLE_MAINNET_BLOCKS to the real blocks.jsonl");
        return;
    };

    let highest = MAINNET_CHECKPOINTS
        .iter()
        .map(|(h, _)| *h)
        .max()
        .expect("checkpoints is non-empty") as usize;

    // Read only as far as the deepest checkpoint; the file is over a gigabyte.
    use std::io::BufRead;
    let file = std::fs::File::open(&path).expect("open blocks.jsonl");
    let mut checked = 0;
    for (height, line) in std::io::BufReader::new(file).lines().enumerate() {
        if height > highest {
            break;
        }
        let Some((_, want)) = MAINNET_CHECKPOINTS.iter().find(|(h, _)| *h as usize == height)
        else {
            continue;
        };
        let line = line.expect("read line");
        let block: blockle_core::Block = serde_json::from_str(&line).expect("parse block");
        let got = block.header.hash();
        assert_eq!(
            display_hash(&got),
            display_hash(want),
            "checkpoint at height {height} does not match the real chain"
        );
        checked += 1;
        eprintln!("  height {height}: {} OK", display_hash(&got));
    }
    assert_eq!(
        checked,
        MAINNET_CHECKPOINTS.len(),
        "not every checkpoint height was present in the block file"
    );
}

/// A block at a checkpoint height with the wrong hash is refused.
#[test]
fn a_block_that_misses_a_checkpoint_is_rejected() {
    static IMPOSSIBLE: &[(u64, [u8; 32])] = &[(1, [0x11u8; 32])];
    let mut params = ChainParams::regtest();
    params.checkpoints = IMPOSSIBLE;

    let mut chain = Chain::new(params);
    let addr = [7u8; 32];
    let (genesis, _) = mine_block(&chain, addr, &[]).expect("genesis");
    chain.connect_block(genesis).expect("genesis connects");

    let (one, _) = mine_block(&chain, addr, &[]).expect("block 1");

    match chain.connect_block(one) {
        Err(ChainError::CheckpointMismatch { height, want, .. }) => {
            assert_eq!(height, 1);
            // Reported in display order, which is what an operator can compare
            // against an explorer.
            assert_eq!(want, display_hash(&[0x11u8; 32]));
        }
        other => panic!("expected a checkpoint rejection, got {other:?}"),
    }
}

/// A chain with no checkpoints is unaffected.
#[test]
fn no_checkpoints_means_no_new_rejections() {
    let chain = Chain::new(ChainParams::regtest());
    assert!(
        chain.params.checkpoints.is_empty(),
        "regtest ships no checkpoints, or every test chain would be rejected"
    );
}
