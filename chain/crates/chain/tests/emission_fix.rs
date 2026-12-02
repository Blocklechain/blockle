//! The two emission fixes that activate at `emission_fix_height`.
//!
//! The chain emitted ~32x too fast — flat at ~19 s against a 600 s target for
//! 20,000 blocks, never converging. The cause was not the energy coefficients,
//! which is what it looked like and what was first tried: dividing native's
//! across ten orders of magnitude moves the simulated spacing 122 s to 110 s.
//!
//! It was two things, and both are checked here.

use blockle_chain::{ChainParams, U256};
use blockle_pow::difficulty::{
    compact_to_target, decayed_next_bits, denormalize_target, lwma_coupled_next_bits,
    lwma_coupled_next_bits_median, normalize_target, target_to_compact,
};
use blockle_pow::{energy_coeff, ENERGY_COEFF_SCALE as SC};

/// THE DEFECT, pinned: one decay-eased block saturating at `pow_limit` moved
/// the arithmetic mean by eight orders of magnitude. The median does not move
/// at all until such blocks are the majority.
#[test]
fn one_poisoned_block_cannot_move_the_median_base() {
    let p = ChainParams::mainnet();
    let lim = p.pow_limit;
    let nat = energy_coeff("native");
    let sha = energy_coeff("sha256d");

    let base_t = compact_to_target(0x1d00ffff).unwrap();
    let nat_eq = target_to_compact(denormalize_target(base_t, nat, SC, lim));

    let window = |poisoned: usize| -> Vec<(u32, i64, u64)> {
        let mut h: Vec<(u32, i64, u64)> = (0..=p.lwma_window)
            .map(|i| (nat_eq, (i as i64) * (p.target_spacing as i64), nat))
            .collect();
        // Index 1 upward: the loop reads recent[i] for i in 1..=window, so a
        // block parked at index 0 contributes only its timestamp and the test
        // would prove nothing.
        for k in 1..=poisoned {
            h[k] = (target_to_compact(lim), h[k].1, sha);
        }
        h
    };

    // Measured on SHA256D, not native. Native's equilibrium target is already
    // within one bit of pow_limit, so its final target can only ever double —
    // the eight-order blow-up lives in the shared base and is only visible on a
    // lane that has headroom. Asserting on native would have "passed" at 2x and
    // proved nothing.
    let sha_eq_t = denormalize_target(base_t, sha, SC, lim);
    let eq = sha_eq_t;
    for poisoned in [1usize, 4, 8] {
        let h = window(poisoned);
        let mean = compact_to_target(lwma_coupled_next_bits(
            p.target_spacing, p.lwma_window, lim, SC, &h, sha,
        ))
        .unwrap();
        let med = compact_to_target(lwma_coupled_next_bits_median(
            p.target_spacing, p.lwma_window, lim, SC, &h, sha,
        ))
        .unwrap();

        // Divide rather than multiply: `eq` is ~2^254 and `eq * 1e6` overflows
        // U256, which is the test panicking at its own arithmetic rather than
        // measuring anything.
        let blowup = mean / eq.max(U256::one());
        assert!(
            blowup > U256::from(1_000_000u64),
            "{poisoned} poisoned block(s) must wreck the MEAN — that is the bug \
             being fixed (got {blowup}x); if this stops holding the defect has \
             changed shape"
        );
        assert!(
            med <= eq + eq / U256::from(256u64),
            "{poisoned} of {} poisoned moved the MEDIAN base (got {med}, \
             equilibrium {eq}) — a minority must not be able to ease the chain",
            p.lwma_window
        );
    }
}

/// Above half the window, following the outliers is correct: the window really
/// is mostly quiet lanes.
#[test]
fn a_majority_of_poisoned_blocks_does_move_the_median() {
    let p = ChainParams::mainnet();
    let lim = p.pow_limit;
    let nat = energy_coeff("native");
    let sha = energy_coeff("sha256d");
    let base_t = compact_to_target(0x1d00ffff).unwrap();
    let nat_eq = target_to_compact(denormalize_target(base_t, nat, SC, lim));

    let mut h: Vec<(u32, i64, u64)> = (0..=p.lwma_window)
        .map(|i| (nat_eq, (i as i64) * (p.target_spacing as i64), nat))
        .collect();
    for k in 1..=(p.lwma_window / 2 + 1) {
        h[k] = (target_to_compact(lim), h[k].1, sha);
    }
    let med = compact_to_target(lwma_coupled_next_bits_median(
        p.target_spacing, p.lwma_window, lim, SC, &h, nat,
    ))
    .unwrap();
    assert!(
        med > compact_to_target(nat_eq).unwrap(),
        "a majority of eased blocks should ease the base"
    );
}

/// The decay grace was the second defect: v2's grace is SHORTER than the
/// interval a healthy lane has by construction, so every lane decayed forever.
#[test]
fn the_grace_is_longer_than_a_healthy_lane_is_quiet() {
    let p = ChainParams::mainnet();
    let lanes = 10u64; // Chain::lanes() on mainnet
    let per_lane_spacing = p.target_spacing * lanes;

    // v3, the rule from the fix height: 2x per-lane spacing.
    let v3_grace = 2 * per_lane_spacing;
    assert!(
        v3_grace > per_lane_spacing,
        "a lane producing exactly on schedule must NOT be decaying"
    );
    assert_eq!(v3_grace, 12_000);

    // v2, what the chain has been running: one whole-chain spacing.
    assert!(
        p.target_spacing < per_lane_spacing,
        "v2's grace of {} s is shorter than the {} s a healthy lane is quiet — \
         which is why every lane decayed permanently",
        p.target_spacing,
        per_lane_spacing
    );
}

/// A lane on schedule is not eased at all under v3, and is eased 45 times
/// under v2. This is the regression in one assertion.
#[test]
fn a_lane_on_schedule_is_not_decayed_under_v3() {
    let p = ChainParams::mainnet();
    let lim = p.pow_limit;
    let on_schedule = (p.target_spacing * 10) as i64; // 6,000 s
    let halflife = (p.target_spacing / 5).max(1);
    let bits = 0x1d00ffff;

    let v3 = decayed_next_bits(bits, lim, on_schedule, 2 * p.target_spacing * 10, halflife);
    assert_eq!(v3, bits, "on-schedule lane must not be eased under v3");

    let v2 = decayed_next_bits(bits, lim, on_schedule, p.target_spacing, halflife);
    let eased = compact_to_target(v2).unwrap() / compact_to_target(bits).unwrap();
    assert!(
        eased > U256::from(1_000_000u64),
        "under v2 an on-schedule lane was eased {eased}x — the regression"
    );
}

/// Both fixes land together, at v1.1.6's flag day, so operators upgrade once.
#[test]
fn both_fixes_share_the_kaspa_flag_day() {
    let p = ChainParams::mainnet();
    assert_eq!(p.emission_fix_height, 115_000);
    assert_eq!(p.emission_fix_height, p.kaspa_commitment_fix_height);
    assert_eq!(ChainParams::regtest().emission_fix_height, 0);
}

/// Normalising is what saturates: a low-coefficient lane MULTIPLIES, so an
/// eased target hits the ceiling and stops carrying information.
#[test]
fn a_low_coefficient_lane_saturates_when_eased() {
    let p = ChainParams::mainnet();
    let lim = p.pow_limit;
    let sha = energy_coeff("sha256d");
    assert!(sha < SC, "sha256d's coefficient is below the scale, so it multiplies");
    assert_eq!(
        normalize_target(lim, sha, SC, lim),
        lim,
        "pow_limit normalised for sha256d saturates — that is the entry that \
         used to drag the mean"
    );
}
