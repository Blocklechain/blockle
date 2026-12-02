//! The Kaspa commitment fix is a RELAXATION, so it needs a flag day.
//!
//! `find_block_commitment` used to require the whole Kaspa coinbase payload to
//! be valid UTF-8. A real payload never is — it opens with blue score, subsidy,
//! script version, script length and the payout script, and a P2PK script ends
//! in `0xAC` — so every genuine proof was refused and the lane could not mine.
//!
//! Fixing it makes blocks valid that an unpatched node rejects outright. That
//! is a hard fork in the same sense the lane's own activation was, so it is
//! gated on a height far enough ahead for operators to upgrade, and the pre-fix
//! rule is kept so the heights below it still have an answer.

use blockle_chain::ChainParams;

#[test]
fn the_fix_activates_after_the_lane_it_fixes() {
    let p = ChainParams::mainnet();

    assert!(
        p.kaspa_commitment_fix_height > p.kaspa_aux_activation_height,
        "the lane activates at {} and the fix at {} — a fix that precedes the \
         feature would be live before anything could use it",
        p.kaspa_aux_activation_height,
        p.kaspa_commitment_fix_height,
    );

    // Pinned. Changing this is a chain split, not a tuning decision: nodes that
    // disagree about the height disagree about whether a Kaspa-parented block
    // is valid.
    assert_eq!(p.kaspa_aux_activation_height, 111_111);
    assert_eq!(p.kaspa_commitment_fix_height, 115_000);

    // Far enough ahead of the tip at release (111,250) to be an upgrade window
    // rather than an announcement.
    assert!(
        p.kaspa_commitment_fix_height - p.kaspa_aux_activation_height > 3_000,
        "too little room between the lane opening and the fix landing"
    );
}

/// Local chains are not forks of anything, so they get the working rule from
/// block 0 — otherwise every regtest Kaspa proof would have to reproduce a bug
/// to be accepted.
#[test]
fn local_chains_have_the_fix_from_genesis() {
    assert_eq!(ChainParams::regtest().kaspa_commitment_fix_height, 0);
}

/// The two rules really do differ on a realistic payload — if they agreed, the
/// gate would be pointless and the field reports unexplained.
#[test]
fn the_two_rules_disagree_on_a_real_payload() {
    use blockle_pow::kaspa::{
        find_block_commitment, find_block_commitment_legacy_utf8, format_block_commitment,
    };

    let hash = [0x5au8; 32];
    let mut payload = Vec::new();
    payload.extend_from_slice(&111_137u64.to_le_bytes()); // blue score
    payload.extend_from_slice(&500_000_000u64.to_le_bytes()); // subsidy
    payload.extend_from_slice(&0u16.to_le_bytes()); // script version
    let mut script = vec![0x20u8];
    script.extend_from_slice(&[0x9f; 32]);
    script.push(0xac); // OP_CHECKSIG — invalid UTF-8 on its own
    payload.push(script.len() as u8);
    payload.extend_from_slice(&script);
    payload.extend_from_slice(format_block_commitment(&hash).as_bytes());

    assert_eq!(
        find_block_commitment(&payload),
        Some(hash),
        "at and above the fix height the commitment is found"
    );
    assert_eq!(
        find_block_commitment_legacy_utf8(&payload),
        None,
        "below it the payload is refused, which is the bug being fixed"
    );
}
