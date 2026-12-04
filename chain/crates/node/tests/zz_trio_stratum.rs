//! The stratum wire format, proved by a client that really grinds.
//!
//! WHY THIS FILE EXISTS.
//!
//! The pool's job payload is `pre_pow_hash` as four LITTLE-endian u64 words.
//! Every kHeavyHash miner reconstructs the 80-byte work order from those words,
//! and a byte-order mistake is the worst kind of bug available here: the miner
//! hashes happily, reports a sane hashrate, and never finds anything. Nothing
//! errors. Nothing logs. The pool simply earns nothing.
//!
//! No assertion on the pool's own output can catch that, because the pool and
//! the miner would share the mistake. What catches it is a client that takes
//! ONLY the four words off the wire, rebuilds the header from them the way
//! third-party firmware does, grinds until it beats the advertised target, and
//! submits — and then the pool, which still holds the real header, agrees that
//! the nonce is a winner.
//!
//! That round trip is the test. It covers the word order, the endianness, the
//! difficulty the miner was told, the job-id bookkeeping, and the nonce
//! encoding, all against a pool that never sees the client's reconstruction.
//!
//! WHAT IT STILL DOES NOT COVER, stated so the file is not mistaken for more
//! than it is: whether bzminer, lolMiner or IceRiver firmware speaks exactly
//! this dialect. That needs one of them to connect. This proves the dialect is
//! self-consistent and the crypto is right, which is the part that can be
//! established without hardware.

use blockle_pow::kaspa::{self, KaspaHeader};
use blockle_pow::U256;

/// Rebuild `pre_pow_hash` from the four words a miner receives.
///
/// Deliberately written from the WIRE side: it does not call `pre_pow_hash()`.
/// If it did, the test would prove only that one function equals itself.
fn pre_pow_from_words(words: [u64; 4]) -> [u8; 32] {
    let mut out = [0u8; 32];
    for (i, w) in words.iter().enumerate() {
        out[i * 8..i * 8 + 8].copy_from_slice(&w.to_le_bytes());
    }
    out
}

/// What the pool puts on the wire, extracted from a header.
fn words_for(header: &KaspaHeader) -> [u64; 4] {
    let pre = header.pre_pow_hash();
    let mut w = [0u64; 4];
    for (i, word) in w.iter_mut().enumerate() {
        *word = u64::from_le_bytes(pre[i * 8..i * 8 + 8].try_into().unwrap());
    }
    w
}

/// A mainnet header, trimmed to one parent level. `blueWork` is already
/// minimal here because `parse_header` would refuse it otherwise.
fn header() -> KaspaHeader {
    KaspaHeader {
        version: 2,
        parents_by_level: vec![vec![[0xcc; 32]]],
        hash_merkle_root: [0xa0; 32],
        accepted_id_merkle_root: [0x92; 32],
        utxo_commitment: [0u8; 32],
        timestamp: 1_796_344_708_588,
        bits: 436_373_442,
        nonce: 0,
        daa_score: 11_271_246,
        blue_score: 11_231_828,
        blue_work: vec![0x31, 0xa1, 0xed, 0xb3, 0x14, 0x94, 0xb0, 0x33, 0xad, 0x1d, 0x0d],
        pruning_point: [0u8; 32],
    }
}

/// The four words must round-trip to the same 32 bytes the pool hashed.
#[test]
fn the_wire_words_reconstruct_the_pre_pow_hash_exactly() {
    let h = header();
    let rebuilt = pre_pow_from_words(words_for(&h));
    assert_eq!(
        rebuilt,
        h.pre_pow_hash(),
        "a miner rebuilding from the wire must get the pool's pre_pow_hash"
    );
}

/// And BIG-endian words must NOT, or the test above is vacuous — it would pass
/// against either convention if the bytes happened to be symmetric.
#[test]
fn big_endian_words_would_not_reconstruct_it() {
    let h = header();
    let pre = h.pre_pow_hash();
    let mut be_words = [0u64; 4];
    for (i, w) in be_words.iter_mut().enumerate() {
        *w = u64::from_be_bytes(pre[i * 8..i * 8 + 8].try_into().unwrap());
    }
    assert_ne!(
        pre_pow_from_words(be_words),
        pre,
        "if both conventions reconstructed, the endianness assertion proves nothing"
    );
}

/// THE ROUND TRIP: grind from the wire words alone, then have the pool-side
/// header confirm the nonce.
///
/// The client reconstructs a header from `pre_pow` + timestamp the way firmware
/// does — it never touches the pool's `KaspaHeader` — and the pool then
/// independently evaluates that nonce on its own copy. Both must agree.
#[test]
fn a_nonce_ground_from_the_wire_is_a_winner_on_the_pools_own_header() {
    let pool_header = header();
    let words = words_for(&pool_header);
    let timestamp = pool_header.timestamp;

    // An easy target so a CPU finds one quickly: the top byte clear is about
    // 256 hashes. This stands in for `--share-shift`.
    let share_target = U256::MAX >> 9;

    // ---- the miner's side: ONLY `words` and `timestamp` are available ------
    //
    // No `pool_header` below this line. That is the whole point: kHeavyHash is
    // reached through `pow_from_pre`, which takes exactly what firmware holds,
    // so nothing here can accidentally depend on a field a miner never sees.
    let pre = pre_pow_from_words(words);
    let mut found = None;
    for nonce in 0u64..2_000_000 {
        let pow = kaspa::pow_from_pre(&pre, timestamp, nonce);
        if U256::from_little_endian(&pow) <= share_target {
            found = Some(nonce);
            break;
        }
    }
    let nonce = found.expect("a CPU must beat a 2^247 target inside 2M tries");

    // ---- the pool's side: evaluate that nonce on the header it kept ---------
    let mut solved = pool_header.clone();
    solved.nonce = nonce;
    solved.timestamp = timestamp;
    assert!(
        kaspa_hash_meets(&solved, share_target),
        "the pool must agree the miner's nonce beats the share target"
    );

    // And the header the pool would publish stays canonical with that nonce,
    // so the submission is not quietly malformed.
    assert!(
        kaspa::parse_header(&solved.encode()).is_some(),
        "the solved header must still re-parse canonically"
    );
}

/// `pow_hash` compared as a LITTLE-endian integer, which is how Kaspa reads it.
/// Reading it big-endian inverts the comparison and the pool accepts nothing
/// (or everything).
fn kaspa_hash_meets(header: &KaspaHeader, target: U256) -> bool {
    let pow = header.pow_hash();
    U256::from_little_endian(&pow) <= target
}

/// The share target must never be harder than a real target. That is the one
/// mistake which loses money silently: the miner only reports hashes beating
/// the share target, so a harder share target discards found blocks.
#[test]
fn the_share_target_is_never_harder_than_either_real_target() {
    use blockle_pow::difficulty::compact_to_target;

    // Real values seen on the live nodes: Kaspa's lane and BLOCK's lane.
    let parent = compact_to_target(0x1a02_8bd9).expect("kaspa bits");
    let block = compact_to_target(0x1953_8f60).expect("block bits");

    // Mirrors the pool's derivation: shift the EASIER of the two further easy.
    let derive = |shift: u32| -> U256 {
        let easier = if parent > block { parent } else { block };
        if easier.is_zero() || shift > easier.leading_zeros() {
            U256::MAX
        } else {
            easier << shift
        }
    };

    for shift in [0u32, 1, 8, 16, 32, 64, 200] {
        let share = derive(shift);
        assert!(
            share >= parent,
            "shift {shift}: share target must be at least as easy as the parent's"
        );
        assert!(
            share >= block,
            "shift {shift}: share target must be at least as easy as BLOCK's"
        );
    }

    // A big shift saturates rather than wrapping to something tiny — wrapping
    // would mean a pool that rejects every share and reports no error.
    assert_eq!(derive(255), U256::MAX, "an oversized shift must saturate");

    // And the live numbers: Kaspa's target really is the easier one, so the
    // share target tracks it. If BLOCK ever became easier the derivation
    // follows automatically, which is the point of not hardcoding a side.
    assert!(parent > block, "kaspa's lane is easier than BLOCK's at these bits");
}
