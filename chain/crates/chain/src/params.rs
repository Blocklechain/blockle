//! Chain parameters.

use blockle_core::amount::COIN;
use blockle_pow::equihash;
use blockle_pow::U256;

#[derive(Clone, Debug)]
pub struct ChainParams {
    pub name: String,
    pub ticker: String,
    pub equihash: equihash::Params,
    /// Target seconds between blocks (combined across all mining lanes).
    pub target_spacing: u64,
    /// Accept merged-mining (AuxPoW) blocks from parent chains.
    pub aux_pow: bool,
    /// This chain's id in merged-mining commitment trees.
    pub aux_chain_id: u32,
    /// LWMA difficulty window (blocks).
    pub lwma_window: usize,
    /// Height from which the quiet-lane difficulty decay is enforced. Blocks
    /// below this validate with pure LWMA (preserving pre-fork history); at
    /// and above it, a lane's required difficulty decays once it goes silent
    /// past the grace window, so the chain cannot stall when hashrate leaves.
    pub decay_activation_height: u64,
    /// Height from which the faster "v2" decay schedule applies (shorter grace,
    /// quicker halving) so a quiet lane recovers in minutes rather than hours.
    /// Below it the original (v1) schedule is used — set above the live tip at
    /// fork time so already-mined blocks keep validating under the schedule
    /// they were mined with.
    pub decay_v2_height: u64,
    /// Easiest allowed target.
    pub pow_limit: U256,
    /// Subsidy for block 1 (base units). Halves every `halving_interval`.
    pub initial_subsidy: u64,
    pub halving_interval: u64,
    /// One-time allocation paid by the genesis coinbase (base units).
    pub premine: u64,
    /// Blocks before a mined coinbase is spendable. The genesis premine is
    /// exempt — it is an allocation, not a mining reward.
    pub coinbase_maturity: u64,
    pub max_block_size: usize,
    /// Larger block-size ceiling that takes effect at `block_size_v2_height`
    /// (height-gated consensus change). Below that height the limit is
    /// `max_block_size`; at/above it, this value. Lets high-input-count txs
    /// (e.g. bonding many small coinbase coins) fit under post-quantum signatures.
    pub max_block_size_v2: usize,
    /// Height at which `max_block_size_v2` replaces `max_block_size`.
    pub block_size_v2_height: u64,
    /// Max seconds a block timestamp may lead local time.
    pub max_future_drift: i64,
    pub coinbase_tag: Vec<u8>,
    /// Base units of BLOCK per unit of VM gas (prepaid via the fee).
    pub gas_price: u64,
    /// Sum of transaction gas limits allowed per block.
    pub block_gas_limit: u64,
    pub max_contract_code: usize,
    pub max_contract_input: usize,
    /// Height at which Blockle Intelligence consensus actions activate (see
    /// docs/BLOCKLE-INTELLIGENCE.md §3). Below it, `ContractAction::Intel` txs are
    /// rejected (backwards compatible — pre-H blocks validate unchanged). `u64::MAX`
    /// = disabled. Mainnet stays disabled (audit-gated); testnet target is 18888.
    pub intel_activation_height: u64,
    /// Fraction of the block subsidy (basis points) redirected from the PoW coinbase
    /// into the intelligence emission pool once intel is active (spec §3.4). The supply
    /// schedule is unchanged — this only *redirects* part of each block's subsidy.
    pub intel_alpha_bps: u32,
    /// Blocks per emission epoch. At each boundary the accrued pool is distributed to
    /// neurons by the §5 consensus over the epoch's revealed weights.
    pub intel_epoch_len: u64,
    /// Height at which `NeuronDeregister` (unbond) activates. Separate from
    /// `intel_activation_height` so unbonding can be enabled after registration has
    /// been live for a while. Below it, deregister txs are rejected. A deregister is
    /// additionally subject to a one-epoch cooldown past the neuron's registration.
    pub intel_unbond_height: u64,
    /// Height at which **cross-algorithm difficulty coupling** activates
    /// (`docs/CROSS-ALGO-COUPLING.md`). Below it, each mining lane retargets
    /// independently (pure per-lane LWMA). At and above it, all lanes are
    /// retargeted from one shared base difficulty scaled by each lane's
    /// benchmark-measured energy-per-hash coefficient, and fork-choice work is
    /// energy-weighted — so block production tracks real power draw rather than
    /// raw hashrate. Pre-fork blocks keep validating under the independent rule.
    /// `u64::MAX` = disabled.
    pub cross_algo_activation_height: u64,
    /// The two Alienbeing LLC clawback authority addresses, bech32. BOTH must
    /// sign; either alone authorises nothing. Kept as bech32 rather than raw
    /// bytes so a human reviewing a diff can actually check them.
    pub clawback_authority: [&'static str; 2],
    /// Height at which `ContractAction::Clawback` activates. Below it such a
    /// transaction is rejected, so pre-fork blocks validate unchanged.
    /// `u64::MAX` = disabled.
    ///
    /// Every mainnet node/miner/wallet MUST run a binary carrying this rule
    /// before this height or it will fork off.
    pub clawback_activation_height: u64,

    /// Height at which the Kaspa-native merged-mining lane (`parent_algo
    /// "kaspa"`) becomes valid.
    ///
    /// This is a HARD fork, not a relaxation: it makes blocks valid that older
    /// nodes reject outright (they treat an unrecognised `parent_algo` as a bad
    /// proof), so a kaspa-parented block before every node has upgraded splits
    /// the chain. Hence a height well ahead of the tip, same as the cross-algo
    /// and clawback rules.
    pub kaspa_aux_activation_height: u64,

    /// Height at which the Kaspa coinbase commitment is searched as BYTES
    /// rather than requiring the whole payload to be valid UTF-8.
    ///
    /// THE LANE COULD NOT PRODUCE A BLOCK WITHOUT THIS. `find_block_commitment`
    /// ran `from_utf8` over the entire coinbase payload and gave up if it
    /// failed — but a real Kaspa coinbase payload opens with blue score (8
    /// bytes LE), subsidy (8), script version (2), script length (1) and then
    /// the payout script, and a P2PK script ends in `0xAC`, which is not valid
    /// UTF-8 on its own. Only the trailing extra data is a protobuf string and
    /// therefore guaranteed text; the bytes in front of it never are. So every
    /// genuine submission was refused with "no BLK1 commitment in the kaspa
    /// coinbase payload", which is what the first real ones at heights 111,137
    /// and 111,141 hit.
    ///
    /// The unit tests did not catch it because they fed the function ASCII-only
    /// payloads — and one of them asserted the broken behaviour outright.
    ///
    /// A RELAXATION, so it needs a flag day: it accepts proofs an unpatched
    /// node rejects, and a Kaspa-parented block before everyone has upgraded
    /// splits the chain. Nothing is rewritten below this height, because no
    /// Kaspa-parented block has ever been accepted by any node.
    pub kaspa_commitment_fix_height: u64,

    /// Height at which the two emission fixes activate together.
    ///
    /// THE CHAIN HAS BEEN EMITTING ~32x TOO FAST SINCE GENESIS, flat at ~19 s
    /// against a 600 s target for 20,000 blocks and never converging. Two
    /// independent defects, both measured with `emissionsim`:
    ///
    /// 1. A quiet lane's next block is eased by the quiet-lane decay, and that
    ///    block enters the SHARED coupled window. Normalising it for a
    ///    low-coefficient lane multiplies (sha256d by ~185), so the eased
    ///    target saturates at `pow_limit` — and `avg_base` was a plain
    ///    arithmetic MEAN, so ONE saturated entry of seventeen made the base
    ///    126,324,519x easier and every lane then denormalised to `pow_limit`.
    ///    The whole chain mined free until the window rolled over, and sha256d
    ///    alone re-poisoned it every hundred blocks. From this height the base
    ///    is the MEDIAN, which a minority cannot move.
    ///
    /// 2. The decay grace is a regression. v1 used twice the PER-LANE spacing
    ///    (12,000 s); v2, live since height 360, cut it to one whole-chain
    ///    spacing (600 s). With ten lanes a healthy lane is quiet for 6,000 s
    ///    by construction, so under v2 every lane decays permanently. From this
    ///    height the grace returns to 2x per-lane, keeping v2's faster halflife.
    ///
    /// Measured effect, simulated against real per-lane hashrate:
    ///   now                     16.9 s/block   35.5x too fast
    ///   + median base          123.0 s          4.9x
    ///   + grace restored       480.2 s          1.2x
    ///
    /// NOT the energy coefficients — dividing native's across ten orders of
    /// magnitude moves spacing 122 s to 110 s, which is nothing.
    ///
    /// A HARD FORK in both directions: it makes blocks invalid that an older
    /// node accepts and vice versa, so every node must upgrade before this
    /// height. Shares v1.1.6's flag day deliberately, so operators upgrade once.
    pub emission_fix_height: u64,

    /// Hard-coded (height, header hash) pairs that a chain MUST match.
    ///
    /// A syncing node has no way to tell a short side branch from the real
    /// chain until it has enough work to compare — and in the meantime it will
    /// happily build on whatever its one reachable peer served it. That is not
    /// hypothetical here: an operator's node took a wrong branch around height
    /// 58,000 and ended up with `e614c72c…` at 59,999 where the network has
    /// `01e83287…`, then spent hours syncing a chain nobody else had.
    ///
    /// These are not a trust anchor for the chain's history — the work is. They
    /// are a cheap, early contradiction: a block at a checkpoint height whose
    /// hash differs is rejected at `connect_block`, so the bad branch dies at
    /// the first checkpoint instead of after thousands of blocks.
    ///
    /// Consensus-affecting, and deliberately so. Every hash here was read from
    /// the canonical chain with `getblockhash`; adding a wrong one would
    /// partition the network at that height.
    pub checkpoints: &'static [(u64, [u8; 32])],
}

/// Mainnet checkpoints, read from the canonical chain.
///
/// 53,000 and 88,888 are the cross-algo and clawback activation heights —
/// the two places a node that missed an upgrade would diverge. 59,999 is the
/// height an operator was actually forked at. 100,000 and 109,000 are recent
/// enough to cut a long wrong branch short before it costs hours.
pub const MAINNET_CHECKPOINTS: &[(u64, [u8; 32])] = &[
    (53_000, hex_hash("05e457ff9e6abbde4e0f200287138e1f83f5553ec53944ed8230730d2c381dca")),
    (59_999, hex_hash("01e83287b69ee47503fd541021341629f0268b05bec5c35c486bfe105b67096b")),
    (88_888, hex_hash("b8026864c9c5a32a1d9c5cf597d67c2861eda582c5ea82e95cc2fa2fe3d3cafc")),
    (100_000, hex_hash("753af168ecc2311c35d4ca92d6e259cb8024d26e72a6c551e318a5c93d198078")),
    (109_000, hex_hash("7f18984784fdd3290648ea7c9ee64833c73488a6fd82523007746a82b8de479c")),
];

/// `const fn` hex decode of a DISPLAY-order hash into INTERNAL byte order.
///
/// The checkpoints above are written the way `getblockhash` and the explorer
/// print them, because that is the only form anyone can check against a block
/// explorer. That form is REVERSED — `display_hash` reverses before hex, the
/// Bitcoin convention that makes low-target hashes show their leading zeros —
/// while `header.hash()` returns the internal order. So this writes the bytes
/// back to front.
///
/// v1.1.4 shipped without that reversal and every node rejected the real chain
/// at the first checkpoint, including from our own bootstrap file. The test
/// that was supposed to prevent exactly this compared `hex::encode(hash)`
/// against the same display string it had decoded, so it was consistent with
/// the bug and proved nothing. `checkpoint_decoding_round_trips_a_real_block`
/// now pins it against the embedded genesis, which is a real header the binary
/// already carries.
/// `hex_hash` exposed for the regression test that pins its byte order.
#[doc(hidden)]
pub const fn hex_hash_for_test(s: &str) -> [u8; 32] {
    hex_hash(s)
}

const fn hex_hash(s: &str) -> [u8; 32] {
    let b = s.as_bytes();
    assert!(b.len() == 64, "a checkpoint hash is 64 hex characters");
    let mut out = [0u8; 32];
    let mut i = 0;
    while i < 32 {
        // 31 - i: display order is the reverse of internal order.
        out[31 - i] = (hex_val(b[i * 2]) << 4) | hex_val(b[i * 2 + 1]);
        i += 1;
    }
    out
}

const fn hex_val(c: u8) -> u8 {
    match c {
        b'0'..=b'9' => c - b'0',
        b'a'..=b'f' => c - b'a' + 10,
        b'A'..=b'F' => c - b'A' + 10,
        _ => panic!("checkpoint hash has a non-hex character"),
    }
}

impl ChainParams {
    /// Mainnet: 10-minute blocks, Bitcoin's emission schedule (50 BLOCK
    /// halving every 210,000 blocks → ~21M mined), a 210,000 BLOCK genesis
    /// premine, and **Equihash (200, 9) with the Zcash wire construction** so
    /// existing Equihash ASICs can mine it from day 1.
    ///
    /// `pow_limit` starts generous so the chain can bootstrap on CPU; LWMA
    /// retargets every block, so real hashrate tightens difficulty within one
    /// window.
    /// The block-size ceiling in force at `height` (height-gated: the v2 limit
    /// applies at/above `block_size_v2_height`, the original below).
    pub fn max_block_size_at(&self, height: u64) -> usize {
        if height >= self.block_size_v2_height {
            self.max_block_size_v2
        } else {
            self.max_block_size
        }
    }

    pub fn mainnet() -> Self {
        ChainParams {
            name: "blockle-main".into(),
            ticker: "BLOCK".into(),
            equihash: equihash::Params::new(200, 9).expect("valid params"),
            target_spacing: 600,
            aux_pow: true,
            aux_chain_id: 16972,
            lwma_window: 17,
            // Live-chain fork point: enforced from the first block after the
            // current tip so blocks 0..=297 keep validating under pure LWMA.
            decay_activation_height: 298,
            // Faster recovery schedule, activated at the first block after the
            // live tip (359) at fork time so it takes effect immediately and
            // earlier blocks keep validating under the schedule they used.
            decay_v2_height: 360,
            pow_limit: U256::MAX >> 1,
            initial_subsidy: 50 * COIN,
            halving_interval: 210_000,
            premine: 210_000 * COIN,
            coinbase_maturity: 100,
            max_block_size: 2_000_000,
            // Height-gated block-size bump: 2 MB -> 10 MB at block 19_000, so a bond
            // (or any payment) consolidating hundreds of small coins fits in one tx
            // despite ~13 KB post-quantum signatures.
            max_block_size_v2: 10_000_000,
            block_size_v2_height: 19_000,
            max_future_drift: 2 * 60 * 60,
            coinbase_tag: b"Blockle".to_vec(),
            gas_price: 10,
            block_gas_limit: 10_000_000,
            max_contract_code: 24_576,
            max_contract_input: 8_192,
            // Mainnet activation of Blockle Intelligence (operator-approved 2026-10-31).
            // From this height the coinbase α-split + intel consensus rules are enforced;
            // every mainnet node/miner MUST run a binary with this value before height
            // 18888 or it will fork off. Chosen ~1500 blocks (~10.5 days) ahead of the
            // tip at approval (17374) to give node operators an upgrade window.
            intel_activation_height: 18_888,
            intel_alpha_bps: 1_000, // 10% of subsidy → intelligence pool (when active)
            intel_epoch_len: 360,
            // Unbonding opens ~112 blocks after intel activates, giving the registry a
            // brief settling window before bonds can be withdrawn.
            intel_unbond_height: 19_000,
            // Cross-algorithm (energy-weighted) difficulty coupling activates at
            // block 53,000 — well ahead of the tip at scheduling time, giving
            // every node/miner an upgrade window. Before this height lanes
            // retarget independently; at/after it they are coupled by real
            // power draw. Every mainnet node/miner MUST run a binary carrying
            // this rule before height 53,000 or it will fork off.
            cross_algo_activation_height: 53_000,
            // Alienbeing LLC clawback authority (generated 2026-11-27; both
            // secrets held off-host under separate passphrases, neither ever
            // written to this host's persistent storage).
            clawback_authority: [
                "block1vky3mpkfhrvf8rn8ujymeuxdsdwyxtv849ue3e5ec5yz33f8u3psqryh6r",
                "block1k4d3vs23e7cej2kxmu6lm84x8nlp2jqe6xqaf9vdlu2z9q93vvcscm8qfm",
            ],
            // Activates at 88,888 — ~1,300 blocks past the tip at authoring
            // (87,6xx, ~16.4 s/block), matching the upgrade window the intel
            // and cross-algo forks were given.
            clawback_activation_height: 88_888,
            // Kaspa-native aux lane activates at 111,111 — ~4,500 blocks past
            // the tip at authoring (106,6xx), the same upgrade window the
            // cross-algo and clawback forks were given. Kaspa ASICs cannot mine
            // the existing `kheavyhash` lane at all (it reseeds its matrix every
            // nonce; Kaspa's is per job and wired into silicon), so this lane is
            // the only way that hashrate can secure BLOCK.
            kaspa_aux_activation_height: 111_111,
            // ~3,750 blocks ahead of the tip when 1.1.6 was cut (111,250),
            // which is about a day at the rate the chain is actually running.
            kaspa_commitment_fix_height: 115_000,
            emission_fix_height: 115_000,
            checkpoints: MAINNET_CHECKPOINTS,
        }
    }

    /// Small, fast parameters for tests and local development. The 1-second
    /// spacing keeps difficulty flat under continuous CPU mining (classic
    /// regtest behavior).
    pub fn regtest() -> Self {
        ChainParams {
            name: "blockle-regtest".into(),
            equihash: equihash::Params::new(48, 5).expect("valid params"),
            coinbase_maturity: 5,
            pow_limit: U256::MAX >> 4,
            target_spacing: 1,
            aux_pow: true,
            aux_chain_id: 16972,
            // Exercise the decay (v2 schedule) from genesis in tests/dev.
            decay_activation_height: 0,
            decay_v2_height: 0,
            // Intelligence actions active from genesis in regtest, but alpha=0 by default
            // so the subsidy schedule is UNCHANGED (existing regtest tests assert exact
            // subsidies). Emission tests opt in by setting intel_alpha_bps on a clone.
            intel_activation_height: 0,
            // Active from genesis on regtest: the gate is a mainnet rollout
            // concern, and a test that cannot reach the lane cannot cover it.
            kaspa_aux_activation_height: 0,
            kaspa_commitment_fix_height: 0,
            emission_fix_height: 0,
            // A regtest chain is mined fresh in every test, so a mainnet hash at
            // height 53,000 would reject it. Tests that want the rule set their
            // own.
            checkpoints: &[],
            intel_alpha_bps: 0,
            intel_epoch_len: 4,
            // Unbonding active from genesis in regtest (gated only by the per-neuron
            // one-epoch cooldown, which here is 4 blocks).
            intel_unbond_height: 0,
            ..Self::mainnet()
        }
    }

    /// Public test network: separate chain identity, faster maturity, and
    /// CPU-mineable PoW (Equihash 48,5 + a low difficulty + short spacing) so a
    /// single node keeps producing blocks without ASICs — testnet coins move and
    /// txs confirm reliably for rehearsals. (Mainnet keeps ASIC-class 200,9.)
    pub fn testnet() -> Self {
        ChainParams {
            name: "blockle-test".into(),
            equihash: equihash::Params::new(48, 5).expect("valid params"),
            pow_limit: U256::MAX >> 4,
            target_spacing: 15,
            coinbase_maturity: 10,
            decay_activation_height: 0,
            decay_v2_height: 0,
            // Testnet target for the Blockle Intelligence consensus upgrade (spec §3.1).
            intel_activation_height: 18_888,
            ..Self::mainnet()
        }
    }

    /// Look up built-in parameters by network name.
    pub fn by_name(name: &str) -> Option<Self> {
        match name {
            "mainnet" | "main" | "blockle-main" => Some(Self::mainnet()),
            "testnet" | "test" | "blockle-test" => Some(Self::testnet()),
            "regtest" | "blockle-regtest" => Some(Self::regtest()),
            _ => None,
        }
    }

    /// Mining + premine subsidy schedule.
    pub fn block_subsidy(&self, height: u64) -> u64 {
        if height == 0 {
            return self.premine;
        }
        let halvings = height / self.halving_interval;
        if halvings >= 64 {
            0
        } else {
            self.initial_subsidy >> halvings
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bitcoin_schedule_with_premine() {
        let p = ChainParams::mainnet();
        assert_eq!(p.block_subsidy(0), 210_000 * COIN);
        assert_eq!(p.block_subsidy(1), 50 * COIN);
        assert_eq!(p.block_subsidy(209_999), 50 * COIN);
        assert_eq!(p.block_subsidy(210_000), 25 * COIN);
        assert_eq!(p.block_subsidy(420_000), 1_250_000_000);
        assert_eq!(p.block_subsidy(64 * 210_000), 0);
    }

    #[test]
    fn mainnet_is_asic_shaped() {
        let p = ChainParams::mainnet();
        assert_eq!((p.equihash.n, p.equihash.k), (200, 9));
        assert_eq!(p.equihash.solution_bytes(), 1344);
    }

    #[test]
    fn network_lookup() {
        assert!(ChainParams::by_name("mainnet").is_some());
        assert!(ChainParams::by_name("regtest").is_some());
        assert!(ChainParams::by_name("nope").is_none());
    }
}
