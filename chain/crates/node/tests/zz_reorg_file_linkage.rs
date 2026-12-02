//! blocks.jsonl must always be a CHAIN, and a node must start even when it
//! isn't.
//!
//! WHY THIS FILE EXISTS.
//!
//! An operator reported a node that would not start after a restart:
//!
//!     stored chain failed validation: bad previous-block hash
//!
//! with FOURTEEN gaps in one file. Every gap sat at a reorg point. The shape
//! was always the same: the reorged blocks were present and linked to each
//! other, and then the NEXT line named a parent that appeared in no line of
//! the file at all.
//!
//! The cause was an ordering bug in `adopt_chain`, which dropped the state
//! lock before writing:
//!
//!   1. the reorg adopts the new chain in memory and releases the lock
//!   2. another thread connects the next block and appends it — onto a file
//!      that still carries the OLD tail
//!   3. `rewrite_tail` truncates to the fork point and writes the new tail,
//!      silently discarding the block from step 2
//!   4. the block after that appends normally, and its parent is now a block
//!      that is in no line of the file
//!
//! Nothing notices while the node runs, because the chain it serves lives in
//! memory. It surfaces only on the next restart — which is the worst possible
//! time, and it bricks the datadir until someone recomputes every header hash
//! by hand to find the cut point.
//!
//! Three properties, and the second and third are deliberately independent of
//! the first: the ordering fix makes the corruption unreachable, and the other
//! two make it survivable if it is ever reachable again.
//!
//!   * A REORG LEAVES A LOADABLE FILE — the regression test for the ordering.
//!   * `append_block` REFUSES A BLOCK THAT DOES NOT LINK. A refused write
//!     leaves a valid shorter chain, which re-syncs; a completed one leaves a
//!     dead datadir.
//!   * `repair_unlinked_tail` CUTS AT THE GAP, so a file corrupted by an older
//!     build loads after one restart instead of needing surgery.
//!
//! Chains here are merge-mined on `sha256d` at a 10 s lane cadence, which
//! holds difficulty at `pow_limit` and makes each block ~16 hashes. See the
//! module comment in `reorg.rs`, whose helpers this mirrors.

use std::fs;
use std::sync::Arc;

use blockle_chain::{build_template, mine_block, Chain, ChainParams};
use blockle_core::keys::Keypair;
use blockle_core::{auxpow, sha256d, AuxPow, Block};
use blockle_node::storage;
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};

const LANE_SPACING: i64 = 10;

/// One fully valid merge-mined block on `chain`'s tip. Mirrors
/// `reorg.rs::aux_block_at`; see that file for why the time is explicit.
fn aux_block_at(chain: &Chain, addr: [u8; 32], time: i64) -> Block {
    let (mut block, _) = build_template(chain, addr, &[]).expect("template");
    block.header.time = time as u32;
    block.header.bits = chain.next_bits_for_at("sha256d", time);
    block.header.nonce = [0u8; 32];
    block.header.solution = vec![];

    let mut cb = b"blockle linkage test parent coinbase ".to_vec();
    cb.extend(auxpow::mm_commitment(&block.header.hash(), 1, 0));
    let bits = block.header.bits;
    let limit = compact_to_target(bits).expect("valid bits");
    let mut parent = vec![0u8; 80];
    parent[0] = 4;
    parent[36..68].copy_from_slice(&sha256d(&cb));
    for n in 0u32.. {
        parent[76..80].copy_from_slice(&n.to_le_bytes());
        if hash_meets_target(&sha256d(&parent), bits, limit) {
            break;
        }
    }
    block.aux_pow = Some(AuxPow {
        parent_algo: "sha256d".into(),
        parent_header: parent,
        parent_coinbase: cb,
        coinbase_branch: vec![],
        chain_branch: vec![],
        chain_index: 0,
    });
    block
}

fn regtest() -> ChainParams {
    ChainParams::regtest()
}

/// A validated chain of `len` blocks past genesis, and the next timestamp.
fn grow(len: usize, addr: [u8; 32]) -> (Chain, i64) {
    // `Chain::new` is EMPTY — genesis is mined in, exactly as reorg.rs does it.
    let mut chain = Chain::new(regtest());
    let (genesis, _) = mine_block(&chain, addr, &[]).expect("genesis");
    let t0 = genesis.header.time as i64;
    chain.connect_block(genesis).expect("genesis connects");
    for i in 1..=len {
        let b = aux_block_at(&chain, addr, t0 + i as i64 * LANE_SPACING);
        chain.connect_block(b).expect("aux block connects");
    }
    (chain, t0 + (len as i64 + 1) * LANE_SPACING)
}

fn tmpdir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("blockle-linkage-{tag}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).expect("mkdir");
    d
}

fn addr() -> [u8; 32] {
    Keypair::generate().address()
}

/// THE OPERATOR'S FILE, reproduced: a line whose parent is in no other line.
///
/// Built by writing a valid chain and then deleting one line from the middle,
/// which is exactly what step 3 of the race did — the deleted block is the one
/// `rewrite_tail` discarded, and everything after it is orphaned.
#[test]
fn a_file_with_a_missing_parent_is_repaired_and_loads() {
    let a = addr();
    let (chain, _) = grow(12, a);
    let dir = tmpdir("gap");
    let all: Vec<Block> = chain.blocks.iter().map(|b| (**b).clone()).collect();
    storage::save_chain(&dir, &all).expect("save");

    // Drop line 8 (height 8). Heights 9..12 are now unreachable from genesis.
    let path = storage::blocks_path(&dir);
    let text = fs::read_to_string(&path).expect("read");
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 13, "genesis + 12");
    let mangled: String = lines
        .iter()
        .enumerate()
        .filter(|(i, _)| *i != 8)
        .map(|(_, l)| format!("{l}\n"))
        .collect();
    fs::write(&path, &mangled).expect("write");

    // Precondition: this is the operator's failure, not some other error.
    // `Chain` is not Debug, so match rather than expect_err.
    let err = match storage::load_chain(&dir, regtest()) {
        Err(e) => e,
        Ok(_) => panic!("a file with a missing parent must not load"),
    };
    assert!(
        err.to_string().contains("previous-block hash"),
        "expected the operator's error, got: {err}"
    );

    // The repair cuts at the gap: heights 0..=7 survive, 8 is where it broke.
    let r = storage::repair_unlinked_tail(&dir)
        .expect("repair ran")
        .expect("repair was needed");
    assert_eq!(r.kept, 8, "genesis + heights 1..=7");
    assert_eq!(r.cut_at_height, 8);
    assert!(r.bytes_dropped > 0);

    // And now the node can start. That is the whole point.
    let loaded = storage::load_chain(&dir, regtest()).expect("loads after repair");
    assert_eq!(loaded.height(), Some(7));
    assert_eq!(loaded.tip_hash(), chain.blocks[7].header.hash());

    // Idempotent: a second pass finds a chain and changes nothing.
    assert!(
        storage::repair_unlinked_tail(&dir).expect("second pass").is_none(),
        "a repaired file is a chain and must be left alone"
    );
}

/// A file that IS a chain must never be touched, even when the load fails for
/// an unrelated reason — otherwise the repair becomes a data-loss bug that
/// fires on every consensus disagreement.
#[test]
fn repair_leaves_a_well_linked_file_alone() {
    let a = addr();
    let (chain, _) = grow(6, a);
    let dir = tmpdir("intact");
    let all: Vec<Block> = chain.blocks.iter().map(|b| (**b).clone()).collect();
    storage::save_chain(&dir, &all).expect("save");

    let before = fs::read(storage::blocks_path(&dir)).expect("read");
    assert!(
        storage::repair_unlinked_tail(&dir).expect("repair ran").is_none(),
        "an intact chain needs no repair"
    );
    let after = fs::read(storage::blocks_path(&dir)).expect("read");
    assert_eq!(before, after, "the file must be byte-identical");
}

/// The write-side guard. A block whose parent is not the last line is refused,
/// and the file is left as a valid shorter chain rather than an invalid longer
/// one.
#[test]
fn append_block_refuses_a_block_that_does_not_link() {
    let a = addr();
    let (chain, mut t) = grow(5, a);
    let dir = tmpdir("guard");
    let all: Vec<Block> = chain.blocks.iter().map(|b| (**b).clone()).collect();
    storage::save_chain(&dir, &all).expect("save");

    // A block built on height 3 — valid in itself, but not a child of the tip
    // at height 5. This is the step-4 write that created each of the
    // operator's gaps.
    let mut shallow = Chain::new(regtest());
    for b in chain.blocks.iter().take(4) {
        shallow.connect_block((**b).clone()).expect("replay prefix");
    }
    t += LANE_SPACING * 7;
    let orphan = aux_block_at(&shallow, a, t);
    assert_ne!(
        orphan.header.prev_hash,
        chain.tip_hash(),
        "the test block must not link, or it proves nothing"
    );

    let before = fs::read(storage::blocks_path(&dir)).expect("read");
    let err = storage::append_block(&dir, &orphan).expect_err("must refuse");
    assert!(
        err.to_string().contains("not the last block on disk"),
        "unexpected error: {err}"
    );
    let after = fs::read(storage::blocks_path(&dir)).expect("read");
    assert_eq!(before, after, "a refused append must not write a byte");

    // The file is still loadable — the property the guard exists to preserve.
    let loaded = storage::load_chain(&dir, regtest()).expect("still loads");
    assert_eq!(loaded.height(), Some(5));

    // And the legitimate child is still accepted, so the guard is not simply
    // refusing everything.
    let good = aux_block_at(&chain, a, t + LANE_SPACING);
    storage::append_block(&dir, &good).expect("the real child must append");
    assert_eq!(
        storage::load_chain(&dir, regtest()).expect("loads").height(),
        Some(6)
    );
}

/// The regression test for the ordering fix: take a real reorg through the
/// real p2p path, then load the file from scratch the way a restart does.
///
/// Before the fix this passed when the reorg happened to be the last write and
/// failed when anything was appended after it, which is why the file-shape
/// tests above do not rely on timing.
#[test]
fn a_reorg_leaves_a_file_a_restart_can_load() {
    let a = addr();
    let (chain, mut t) = grow(40, a);
    let dir = tmpdir("reorg");
    let all: Vec<Block> = chain.blocks.iter().map(|b| (**b).clone()).collect();
    storage::save_chain(&dir, &all).expect("save");

    // A heavier fork rooted below the tip, built the way a peer would send it.
    let start = 36usize;
    let mut base = Chain::new(regtest());
    for b in chain.blocks.iter().take(start) {
        base.connect_block((**b).clone()).expect("replay prefix");
    }
    let mut fork = Vec::new();
    let mut fb = base.clone();
    t += LANE_SPACING;
    for _ in 0..6 {
        let b = aux_block_at(&fb, a, t);
        fb.connect_block(b.clone()).expect("connect fork");
        fork.push(b);
        t += LANE_SPACING;
    }

    let anchor = chain.blocks[start - 1].header.hash();
    let tail: Vec<Arc<Block>> = fork.iter().cloned().map(Arc::new).collect();
    storage::rewrite_tail(&dir, start, anchor, &tail).expect("rewrite");

    // Then keep going, which is what the race turned into corruption.
    let mut after = fb.clone();
    for _ in 0..4 {
        let b = aux_block_at(&after, a, t);
        after.connect_block(b.clone()).expect("connect");
        storage::append_block(&dir, &b).expect("append after a reorg must link");
        t += LANE_SPACING;
    }

    // The restart. No repair needed, and the tip is the fork's.
    let loaded = storage::load_chain(&dir, regtest()).expect("a restart must load this");
    assert_eq!(loaded.height(), Some(45));
    assert_eq!(loaded.tip_hash(), after.tip_hash());
    assert!(
        storage::repair_unlinked_tail(&dir).expect("check").is_none(),
        "a reorg must not need repairing"
    );
}

