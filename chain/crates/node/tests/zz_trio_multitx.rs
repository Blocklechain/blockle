//! A multi-transaction parent template, and why the pool mines coinbase-only.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! THE HISTORY, because the conclusion looks arbitrary without it
//! ──────────────────────────────────────────────────────────────────────────────
//! The engine's first version handled only coinbase-only parent blocks: a
//! one-leaf merkle tree, where the root IS the coinbase hash and the branch is
//! empty. Every unit test passed and the probe was green — because Kaspa's
//! mempool happened to be empty at that moment. Minutes of real use produced:
//!
//!     parent template carries 3 transactions; this engine handles
//!     coinbase-only blocks
//!
//! An empty mempool is not the common case. It is what was true during the
//! first probe.
//!
//! Computing the branch means hashing the sibling transactions. That was
//! implemented, and a batch of twelve live templates split cleanly:
//!
//!   * every template whose siblings were all VERSION 0 rebuilt correctly
//!   * every template containing a VERSION 1 transaction did not
//!
//! The version-1 ones live on a non-native subnetwork (`97b1…`), carry
//! `computeBudget: 10`, and have a non-empty payload. A search over 192
//! plausible conventions — field order, computeBudget position and width, the
//! mass rule, the covenant byte, payload as raw bytes or as a hash, gas and
//! subnetwork omitted — reproduced the live root for NONE of them. Nothing on
//! the box documents Kaspa 2.x's TransactionHash for that case.
//!
//! Shipping a hasher that is right for most transactions and wrong for some is
//! the worst available option: the pool mines happily and the proof is refused
//! only after a block is found.
//!
//! So the mempool is dropped and the parent is rebuilt with the coinbase alone.
//! One leaf, empty branch, no sibling ever hashed — for any transaction
//! version, now or later. The cost is the dropped transactions' fees, which on
//! Kaspa is small and arguably zero for the mining block: every coinbase output
//! in a live template carries the identical per-blue-block subsidy, which is
//! what a fee-independent coinbase looks like.
//!
//! What this file pins is that the rebuild is CORRECT and that the merkle
//! helpers agree with the verifier. The remaining claim — that kaspad accepts
//! the rebuilt block's shape — cannot be settled by a unit test, so
//! `triopool --probe` settles it against the live node by submitting the
//! rebuilt block with a deliberately bad nonce and requiring kaspad to object
//! to the proof of work and to nothing else.

use blockle_node::trio;
use blockle_pow::kaspa;
use serde_json::Value;

const FIXTURE: &str = include_str!("fixtures-kaspa-multitx.json");

fn fixture() -> Value {
    serde_json::from_str(FIXTURE).expect("fixture parses")
}

/// The fixture must actually be a multi-transaction template, or this file
/// tests the case that already worked.
#[test]
fn the_fixture_is_a_multi_transaction_template() {
    let f = fixture();
    let txs = f["transactions"].as_array().expect("transactions");
    assert!(txs.len() >= 2, "fixture must have a non-coinbase transaction");
    assert_eq!(
        txs[0]["inputs"].as_array().unwrap().len(),
        0,
        "transaction 0 is the coinbase"
    );
    assert!(
        !txs[1]["inputs"].as_array().unwrap().is_empty(),
        "transaction 1 must carry inputs"
    );
}

/// THE REBUILD: dropping the siblings makes the coinbase the whole tree, and
/// the consensus verifier accepts an EMPTY branch against that root.
#[test]
fn a_coinbase_only_rebuild_verifies_with_no_branch() {
    let f = fixture();
    let txs = f["transactions"].as_array().unwrap();
    let coinbase = trio::coinbase_from_template(&txs[0]).expect("coinbase parses");
    let mut header = trio::header_from_template(&f["header"]).expect("header parses");

    // Before: the template's root commits to every transaction, so the
    // coinbase alone does NOT fold to it. This is the half that makes the
    // rebuild necessary rather than cosmetic.
    assert!(
        !kaspa::coinbase_is_in_block(&header, &coinbase, &[]),
        "a multi-transaction root must not verify against the coinbase alone"
    );

    // The rebuild.
    header.hash_merkle_root = coinbase.tx_hash();

    assert!(
        kaspa::coinbase_is_in_block(&header, &coinbase, &[]),
        "after the rebuild the coinbase IS the tree"
    );
    // And the header stays canonical, so the proof is not quietly malformed.
    assert!(
        kaspa::parse_header(&header.encode()).is_some(),
        "the rebuilt header must re-parse canonically"
    );
}

/// The rebuilt root must be the coinbase's own hash and nothing else — pinned
/// against `merkle_root_of` on a single leaf, so the two agree.
#[test]
fn a_one_leaf_tree_is_its_own_root() {
    let f = fixture();
    let coinbase =
        trio::coinbase_from_template(&f["transactions"][0]).expect("coinbase parses");
    let leaf = coinbase.tx_hash();
    assert_eq!(kaspa::merkle_root_of(&[leaf]), leaf);
    assert!(kaspa::coinbase_merkle_branch(&[leaf]).is_empty());
}

/// The merkle helpers must agree with the verifier's fold for every leaf count
/// a real block can have, including the odd ones where padding matters.
///
/// Kept even though the pool now mines one leaf: these are the pieces a general
/// implementation would need, and an unverified helper is worse than none.
#[test]
fn the_branch_folds_to_the_root_for_any_transaction_count() {
    for n in 1..=9usize {
        let leaves: Vec<[u8; 32]> = (0..n).map(|i| [i as u8 + 1; 32]).collect();
        let root = kaspa::merkle_root_of(&leaves);
        let branch = kaspa::coinbase_merkle_branch(&leaves);

        // Fold leaf 0 upward exactly as `coinbase_is_in_block` does.
        let mut acc = leaves[0];
        for sib in &branch {
            acc = kaspa::merkle_node_hash(&acc, sib);
        }
        assert_eq!(acc, root, "n={n}: the coinbase branch must fold to the root");

        let want_depth = if n <= 1 { 0 } else { (n as f64).log2().ceil() as usize };
        assert_eq!(branch.len(), want_depth, "n={n}: branch depth");
    }
}

/// A sibling the branch does not account for must change the root. Without
/// this, "the branch folds" could hold for a helper that ignored its input.
#[test]
fn a_different_sibling_changes_the_root() {
    let a = kaspa::merkle_root_of(&[[1u8; 32], [2u8; 32]]);
    let b = kaspa::merkle_root_of(&[[1u8; 32], [3u8; 32]]);
    assert_ne!(a, b, "the second leaf must affect the root");

    // And order matters: the coinbase is always the LEFT child.
    let swapped = kaspa::merkle_root_of(&[[2u8; 32], [1u8; 32]]);
    assert_ne!(a, swapped, "leaf order must affect the root");
}
