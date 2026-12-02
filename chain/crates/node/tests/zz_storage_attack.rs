//! ADVERSARIAL: the recovery story `rewrite_tail`'s doc comment relies on.
//!
//! It claims: "a crash midway through the appends leaves a shorter valid chain
//! plus possibly one half-written final line, which `read_blocks` drops. Either
//! way the node starts and the next heartbeat re-fetches the rest."
//!
//! These tests follow that exact sequence one step further than the comment
//! does: drop the partial line, then append the next block, then restart again.

use blockle_chain::{build_template, mine_block, Chain, ChainParams};
use blockle_core::{auxpow, sha256d, AuxPow, Block};
use blockle_node::storage;
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};

fn datadir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!(
        "blockle-storage-attack-{tag}-{}-{:?}",
        std::process::id(),
        std::thread::current().id()
    ));
    let _ = std::fs::remove_dir_all(&d);
    d
}

/// Two regtest blocks, natively mined (regtest equihash 48,5 is cheap).
fn two_blocks() -> (ChainParams, Vec<blockle_core::Block>) {
    let params = ChainParams::regtest();
    let mut chain = Chain::new(params.clone());
    let addr = [7u8; 32];
    let mut out = Vec::new();
    for _ in 0..2 {
        let (b, _) = mine_block(&chain, addr, &[]).expect("mine");
        chain.connect_block(b.clone()).expect("connects");
        out.push(b);
    }
    (params, out)
}

/// Seconds between blocks on one lane: `target_spacing x lanes()`. Holding to
/// this cadence pins difficulty at `pow_limit`, which is what makes a long test
/// chain affordable — see the module comment in `reorg.rs`.
const LANE_SPACING: i64 = 10;

/// A LINKED chain of `len` merge-mined blocks past genesis.
///
/// `appending_does_not_scale_with_the_size_of_the_block_file` used to append
/// one block over and over, which measured the right thing but was never a
/// chain — and `append_block` now refuses a block that does not link to the
/// last line, because writing one bricks the datadir on the next restart. So
/// the benchmark needs real successors. Merge-mined on `sha256d` at a fixed
/// cadence: ~16 hashes a block rather than a native equihash solve.
fn linked_chain(len: usize) -> Vec<Block> {
    let mut chain = Chain::new(ChainParams::regtest());
    let addr = [7u8; 32];
    let (genesis, _) = mine_block(&chain, addr, &[]).expect("genesis");
    let t0 = genesis.header.time as i64;
    chain.connect_block(genesis.clone()).expect("genesis connects");
    let mut out = vec![genesis];
    for i in 1..=len {
        let time = t0 + i as i64 * LANE_SPACING;
        let (mut block, _) = build_template(&chain, addr, &[]).expect("template");
        block.header.time = time as u32;
        block.header.bits = chain.next_bits_for_at("sha256d", time);
        block.header.nonce = [0u8; 32];
        block.header.solution = vec![];

        let mut cb = b"blockle storage scaling parent coinbase ".to_vec();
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
        chain.connect_block(block.clone()).expect("aux block connects");
        out.push(block);
    }
    out
}

#[test]
fn an_interrupted_append_bricks_the_datadir_on_the_second_restart() {
    let dir = datadir("interrupted");
    let (params, blocks) = two_blocks();

    // --- Normal operation: genesis is appended and the file is well formed.
    storage::append_block(&dir, &blocks[0]).expect("append genesis");

    // --- The interrupted append. `append_block` is `writeln!` on an unbuffered
    // File, so std issues the JSON and the '\n' as SEPARATE write_all calls;
    // ENOSPC or a kill between them leaves exactly this state. (Simulated here
    // by writing the bytes without the newline, which is what the file looks
    // like either way.)
    {
        use std::io::Write as _;
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(storage::blocks_path(&dir))
            .expect("open");
        let line = serde_json::to_string(&blocks[1]).expect("serialize");
        // Half the bytes and no '\n' — the process died here.
        f.write_all(&line.as_bytes()[..line.len() / 2]).expect("partial write");
    }

    // --- RESTART 1. This is the behaviour the new code added, and it works:
    // the truncated final line is dropped and the node comes up one block short.
    let loaded = storage::load_blocks_or_empty(&dir).expect("restart 1 should succeed");
    assert_eq!(loaded.len(), 1, "the truncated final line should be dropped");

    // --- The node now re-fetches block 1 and appends it, exactly as the
    // comment says it will. Nothing truncated the stale bytes, so this append
    // lands on a line that has no newline in front of it.
    storage::append_block(&dir, &blocks[1]).expect("re-append block 1");

    let raw = std::fs::read_to_string(storage::blocks_path(&dir)).expect("read");
    println!("lines on disk: {}", raw.lines().count());

    // --- RESTART 2.
    let again = storage::load_blocks_or_empty(&dir);
    match &again {
        Ok(v) => println!("restart 2 loaded {} blocks", v.len()),
        Err(e) => println!("restart 2 FAILED: {e}"),
    }
    assert!(
        again.is_ok(),
        "restart 2 failed: the datadir is unrecoverable. {:?}",
        again.err().map(|e| format!("{e:#}"))
    );
    assert_eq!(
        again.unwrap().len(),
        2,
        "the re-appended block was swallowed by the stale partial line"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// The healthy path must not rewrite or re-read the file.
///
/// `truncate_torn_tail` runs before EVERY append. It used to `fs::read` the
/// whole block file to look at its last byte, which made the common case —
/// a file that ends in a newline, i.e. every append of an uncorrupted
/// datadir — cost one full file read. This asserts the early return leaves
/// every pre-existing byte exactly as it was.
#[test]
fn a_healthy_append_leaves_every_existing_byte_untouched() {
    let dir = datadir("healthy");
    let (_, blocks) = two_blocks();
    storage::save_chain(&dir, &blocks[..1]).expect("save genesis");

    let before = std::fs::read(storage::blocks_path(&dir)).expect("read");
    assert_eq!(before.last(), Some(&b'\n'), "save_chain terminates its lines");

    storage::append_block(&dir, &blocks[1]).expect("append block 1");

    let after = std::fs::read(storage::blocks_path(&dir)).expect("read");
    assert_eq!(
        &after[..before.len()],
        &before[..],
        "a healthy append must not disturb the bytes already on disk"
    );
    assert_eq!(
        storage::load_blocks_or_empty(&dir).expect("load").len(),
        2,
        "both blocks should be readable back"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Appending must not cost a pass over the whole file.
///
/// THE FIELD REPORT THIS EXISTS FOR: "sync gets slower the closer you get to
/// the tip." Each appended block re-read the entire block file, so syncing
/// was O(n^2) in bytes - at height 110,000 that is a gigabyte re-read per
/// block, and on a node with less RAM than the chain it was a gigabyte read
/// back off the disk per block.
///
/// Measured as a RATIO, not against a wall-clock bound. A fixed bound is what
/// a first attempt at this test used, and it passed with the fix reverted:
/// 16 GB moves through a warm page cache on a fast SSD in a few seconds, so
/// any bound loose enough not to flake was also loose enough to miss the bug.
/// The same number of appends is timed against a small file and then against
/// a file 64x larger. Per-append cost must not track file size, so the two
/// must come out close; if the full read is back, the second phase is ~64x
/// the first. The allowance below is generous and the test self-calibrates to
/// whatever disk it runs on.
#[test]
fn appending_does_not_scale_with_the_size_of_the_block_file() {
    let dir = datadir("scaling");
    // 16 warm-up + 128 + 128 measured appends, all of which must LINK.
    let blocks = linked_chain(16 + 128 + 128);
    storage::save_chain(&dir, &blocks[..1]).expect("save genesis");
    let mut next = 1usize;

    // Newline-terminated junk. `truncate_torn_tail` works on bytes and never
    // parses, so this exercises exactly the path under test; the chain is not
    // loaded again afterwards.
    let pad = |mb: usize| {
        use std::io::Write as _;
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(storage::blocks_path(&dir))
            .expect("open");
        let filler = vec![b'x'; 1024 * 1024 - 1];
        for _ in 0..mb {
            f.write_all(&filler).expect("pad");
            f.write_all(b"\n").expect("pad newline");
        }
        f.sync_all().expect("sync");
    };
    let mut appends = |n: usize| {
        let started = std::time::Instant::now();
        for _ in 0..n {
            storage::append_block(&dir, &blocks[next]).expect("append");
            next += 1;
        }
        started.elapsed()
    };

    const N: usize = 128;

    pad(1);
    let small_len = std::fs::metadata(storage::blocks_path(&dir)).expect("stat").len();
    appends(16); // warm the cache and the allocator; not measured
    let small = appends(N);

    pad(63);
    let large_len = std::fs::metadata(storage::blocks_path(&dir)).expect("stat").len();
    let large = appends(N);

    println!(
        "{N} appends: {small:?} against {small_len} bytes, {large:?} against {large_len} bytes \
         ({}x the file)",
        large_len / small_len
    );
    assert!(large_len / small_len >= 32, "phase two must be much larger");

    // 8x the small-file time, plus a 250ms floor so a near-zero baseline on a
    // fast machine cannot make this impossible to pass. A whole-file read per
    // append would be ~64x here.
    let allowed = small * 8 + std::time::Duration::from_millis(250);
    assert!(
        large < allowed,
        "{N} appends took {large:?} against a {large_len}-byte file but only \
         {small:?} against a {small_len}-byte file (budget {allowed:?}) - \
         per-append cost is tracking file size, so the whole file is being \
         read per append again and sync is O(n^2)"
    );
    let _ = std::fs::remove_dir_all(&dir);
}
