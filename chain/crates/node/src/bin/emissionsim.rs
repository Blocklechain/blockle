//! Why is BLOCK emitting ~32x too fast, and what fixes it?
//!
//! The chain has sat at ~19 s/block against a 600 s target for 20,000 blocks —
//! flat, not converging — while the native lane's target sits within a few bits
//! of `pow_limit`. That is not something to fix by adjusting a constant and
//! hoping: an energy coefficient is a consensus parameter, and the last time a
//! number was changed on reasoning alone (v1.1.4's checkpoints) every node on
//! the network stopped syncing.
//!
//! So this replays the REAL difficulty functions — `lwma_coupled_next_bits` and
//! `decayed_next_bits`, imported, not reimplemented — against per-lane hashrate
//! inferred from the real chain, and reports the spacing a candidate parameter
//! set would actually produce.
//!
//! THE TEST THAT MAKES IT TRUSTWORTHY IS THE FIRST ONE: run it with the
//! parameters the chain is running now and it must reproduce the ~19 s that is
//! actually happening. A simulator that cannot predict the present has no
//! business predicting a fork.
//!
//!   emissionsim <blocks.jsonl> [sample_blocks] [sim_blocks]

use std::collections::HashMap;
use std::io::{BufRead, BufReader};

use blockle_chain::{Chain, ChainParams};
use blockle_core::Block;
use blockle_pow::difficulty::{
    compact_to_target, decayed_next_bits, lwma_coupled_next_bits,
    lwma_coupled_next_bits_median,
};
use blockle_pow::{energy_coeff, ENERGY_COEFF_SCALE};
use blockle_chain::U256;

const LANES: &[&str] = &[
    "native", "sha256d", "scrypt", "x11", "blake2b", "blake2s", "blake3", "eaglesong",
    "kheavyhash", "equihash",
];

/// Work a target implies: 2^256 / (target+1), as f64 — the simulation only ever
/// uses ratios of these, so the precision loss is irrelevant and the dynamic
/// range (up to 2^256) is not representable any other way.
fn work_of(target: U256) -> f64 {
    let mut bits = 0f64;
    // log2 of the target, from its bit length plus the top mantissa bits.
    let len = target.bits();
    if len == 0 {
        return f64::MAX;
    }
    bits += (len - 1) as f64;
    // refine with the next 20 bits so the estimate is smooth rather than stepped
    let shift = (len as i64 - 21).max(0) as usize;
    let mant = (target >> shift).low_u64() as f64;
    let top = 1u64 << (len - 1 - shift).min(63);
    bits += (mant / top as f64).log2();
    (256.0 - bits).exp2()
}

fn lane_of(b: &Block) -> &'static str {
    Chain::lane_of(b)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let path = args.get(1).cloned().unwrap_or_else(|| {
        eprintln!("usage: emissionsim <blocks.jsonl> [sample] [sim]");
        std::process::exit(2);
    });
    let sample: usize = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(4000);
    let sim_blocks: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(5000);

    let params = ChainParams::mainnet();
    let pow_limit = params.pow_limit;

    // ---- load the tail of the real chain ----------------------------------
    let f = std::fs::File::open(&path).expect("open blocks.jsonl");
    let mut all: Vec<(String, i64, u32)> = Vec::new();
    for line in BufReader::new(f).lines() {
        let Ok(line) = line else { continue };
        if line.trim().is_empty() {
            continue;
        }
        let Ok(b) = serde_json::from_str::<Block>(&line) else { continue };
        all.push((lane_of(&b).to_string(), b.header.time as i64, b.header.bits));
    }
    let tail: Vec<_> = all[all.len().saturating_sub(sample)..].to_vec();
    let observed_spacing =
        (tail[tail.len() - 1].1 - tail[0].1) as f64 / (tail.len() - 1) as f64;
    println!(
        "loaded {} blocks; last {} span {:.1} h, OBSERVED {:.1} s/block (target {})",
        all.len(),
        tail.len(),
        (tail[tail.len() - 1].1 - tail[0].1) as f64 / 3600.0,
        observed_spacing,
        params.target_spacing
    );

    // ---- infer each lane's hashrate from its own blocks --------------------
    // A lane that solved a block of target T in t seconds was running at about
    // work(T)/t hashes per second. Averaged over the sample, that is the best
    // estimate available without asking the miners.
    let mut per_lane_work: HashMap<&str, f64> = HashMap::new();
    let mut per_lane_time: HashMap<&str, f64> = HashMap::new();
    let mut last_seen: HashMap<&str, i64> = HashMap::new();
    for (lane, t, bits) in &tail {
        let lane: &str = LANES.iter().find(|l| **l == lane).copied().unwrap_or("native");
        let target = compact_to_target(*bits).unwrap_or(pow_limit);
        if let Some(prev) = last_seen.get(lane) {
            let dt = (t - prev).max(1) as f64;
            *per_lane_work.entry(lane).or_default() += work_of(target);
            *per_lane_time.entry(lane).or_default() += dt;
        }
        last_seen.insert(lane, *t);
    }
    let mut hashrate: HashMap<&str, f64> = HashMap::new();
    println!("\ninferred hashrate (work/s), from the chain's own blocks:");
    for lane in LANES {
        let w = per_lane_work.get(lane).copied().unwrap_or(0.0);
        let t = per_lane_time.get(lane).copied().unwrap_or(0.0);
        let hr = if t > 0.0 { w / t } else { 0.0 };
        hashrate.insert(lane, hr);
        println!("  {:<11} {:>12.3e}", lane, hr);
    }

    // ---- simulate ----------------------------------------------------------
    let run = |coeff: &dyn Fn(&str) -> u64, grace_mul: u64, median: bool, label: &str| {
        // Seed with the real recent history so the LWMA window starts from
        // reality rather than from an invented steady state.
        let mut hist: Vec<(u32, i64, u64)> = tail
            .iter()
            .rev()
            .take(params.lwma_window + 1)
            .rev()
            .map(|(l, t, b)| (*b, *t, coeff(l)))
            .collect();
        let mut clock = hist[hist.len() - 1].1;
        let mut lane_last: HashMap<&str, i64> = HashMap::new();
        for lane in LANES {
            lane_last.insert(lane, clock);
        }
        let mut counts: HashMap<&str, usize> = HashMap::new();
        let start = clock;
        // Deterministic pseudo-random exponential draws: a fixed LCG, because a
        // consensus decision must not depend on which run you happened to get.
        let mut rng: u64 = 0x2545_F491_4F6C_DD1D;
        let mut next_u = || {
            rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((rng >> 11) as f64 / (1u64 << 53) as f64).max(1e-12)
        };

        for _ in 0..sim_blocks {
            let mut best: Option<(f64, &str, u32)> = None;
            for lane in LANES {
                let hr = hashrate[lane];
                if hr <= 0.0 {
                    continue;
                }
                let f = if median { lwma_coupled_next_bits_median } else { lwma_coupled_next_bits };
                let base_bits = f(
                    params.target_spacing,
                    params.lwma_window,
                    pow_limit,
                    ENERGY_COEFF_SCALE,
                    &hist,
                    coeff(lane),
                );
                // Decay keys off how long THIS lane has been quiet.
                let gap = clock - lane_last[lane];
                let grace = params.target_spacing * grace_mul;
                let halflife = (params.target_spacing / 5).max(1);
                let bits = decayed_next_bits(base_bits, pow_limit, gap, grace, halflife);
                let target = compact_to_target(bits).unwrap_or(pow_limit);
                // Expected seconds for this lane to find it, exponentially drawn.
                let secs = (work_of(target) / hr) * -next_u().ln();
                if best.map_or(true, |(s, _, _)| secs < s) {
                    best = Some((secs, lane, bits));
                }
            }
            let Some((secs, lane, bits)) = best else { break };
            clock += secs.max(1.0) as i64;
            lane_last.insert(lane, clock);
            *counts.entry(lane).or_default() += 1;
            hist.push((bits, clock, coeff(lane)));
            let keep = params.lwma_window + 1;
            if hist.len() > keep {
                hist.drain(0..hist.len() - keep);
            }
        }
        let spacing = (clock - start) as f64 / sim_blocks as f64;
        println!(
            "\n=== {label}\n    spacing {:.1} s/block  (target {}, so {:.1}x {})",
            spacing,
            params.target_spacing,
            if spacing > 0.0 { params.target_spacing as f64 / spacing } else { 0.0 },
            if spacing < params.target_spacing as f64 { "TOO FAST" } else { "too slow" }
        );
        let mut rows: Vec<_> = counts.iter().collect();
        rows.sort_by_key(|(_, n)| std::cmp::Reverse(**n));
        for (lane, n) in rows {
            let n = *n;
            println!(
                "      {:<11} {:>6} {:>6.1}%  (even share would be 10.0%)",
                lane,
                n,
                100.0 * n as f64 / sim_blocks as f64
            );
        }
        spacing
    };

    // 1. THE CONTROL: today's parameters must reproduce today's chain.
    let now = run(&|l: &str| energy_coeff(l), 1, false, "CONTROL — mean base, the rule in consensus now");
    let _ = run(&|l: &str| energy_coeff(l), 1, true,
                "FIX — median base, same coefficients, nothing else changed");
    println!(
        "\n    control check: simulated {:.1} s vs observed {:.1} s  -> {}",
        now,
        observed_spacing,
        if (now - observed_spacing).abs() / observed_spacing < 0.5 {
            "WITHIN 50%, the model tracks reality"
        } else {
            "DOES NOT MATCH — do not trust any candidate below"
        }
    );

    // 2. CANDIDATES: a JSON file of {lane: coefficient} and an optional grace
    //    multiplier, so a parameter set can be swept from the shell instead of
    //    recompiled — and so the table that ends up in consensus is one that
    //    was actually run, not one that was reasoned about.
    if let Some(cand_path) = args.get(4) {
        let raw = std::fs::read_to_string(cand_path).expect("read candidate json");
        let map: HashMap<String, u64> = serde_json::from_str(&raw).expect("candidate json");
        let grace_mul: u64 = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(1);
        let got = run(
            &|l: &str| *map.get(l).unwrap_or(&energy_coeff(l)),
            grace_mul,
            true,
            &format!("CANDIDATE {cand_path} (median base, grace = {grace_mul} x spacing)"),
        );
        println!(
            "\n    candidate gives {:.1} s/block; target {}. {}",
            got,
            params.target_spacing,
            if (got - params.target_spacing as f64).abs() / params.target_spacing as f64 <= 0.25 {
                "WITHIN 25% OF TARGET"
            } else {
                "not yet at target"
            }
        );
    }
}
