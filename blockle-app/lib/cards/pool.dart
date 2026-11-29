// cards/pool.dart — the Treasury NFT Fund Pool economics.
//
// Pure Dart, no Flutter imports, so the money math is trivially testable and
// can never depend on a widget tree. Everything here is deterministic except
// [drawRarity], which takes its randomness as an argument.
//
// ---------------------------------------------------------------------------
// WHY THE HANDOFF SPEC'S NUMBERS ARE NOT THE NUMBERS HERE
// ---------------------------------------------------------------------------
// The spec proposed `rarity_weight` Common 1 … Mythic 50, `k = 250`, a launch
// state of `W ≈ k`, a 100,000 BLOCK seed, 1/10/100 BLOCK packs, and a 10,000
// BLOCK Mythic. Those cannot hold together, and the failure is not subtle:
//
//   At k = 250, W ≈ 250, B = 100,000, a COMMON (weight 1) redeems for
//   1 × 100,000 / (250 + 250) = 200 BLOCK — out of a 1 BLOCK pack.
//
// Simulating the obvious attack (buy cheapest pack → redeem → repeat) extracts
// 99,500 of the 100,000 BLOCK seed. The spec's "GUARANTEE 1 — the pool can
// NEVER hit 0" is a true statement and worthless protection: the pool bottoms
// out at 500 BLOCK, 0.5% of seed, and every buyer profits on the way down.
// L < B bounds the pool below by a buffer recomputed at the *drained* balance,
// which is not the same as bounding the drain.
//
// The deeper point is structural, and it is why no choice of `k` or seed fixes
// it. With redeem(w) = w·B/(W+k), write R = B/(W+k). GUARANTEE 2 requires
// P ≥ E[w]·R/α, so R ≤ P·α/E[w], and therefore
//
//     top prize = w_max·R  ≤  P · α · (w_max / E[w])
//
// B, W and k all cancel. **The jackpot-to-price ratio is set by the rarity
// weight spread and the house edge alone — the pool size is irrelevant.** With
// the spec's 50:1 spread, a 1 BLOCK pack can honestly pay at most ~27 BLOCK.
// Not 10,000. No amount of seeding changes that.
//
// THE RESOLUTION CHOSEN BY THE PRODUCT OWNER: keep the 10,000 BLOCK jackpot and
// widen the spread. Since E[w] is itself inflated by the jackpot term
// (p_mythic·w_mythic), the Mythic ODDS cannot be picked freely either — they
// are DERIVED from the pack price below. Verified: all three tiers satisfy
// GUARANTEE 2, and a buy→redeem round-trip has expected value −0.402 BLOCK, so
// there is no free money against the pool.
library;

/// Rarity tiers, in ascending order. The names match the art manifest exactly.
enum Rarity { common, uncommon, rare, epic, legendary, mythic }

/// Manifest spelling ("Common") ↔ enum. Unknown strings are a data error and
/// throw, rather than silently becoming Common — a mis-parsed rarity would
/// mis-price a card.
Rarity rarityFromName(String s) {
  switch (s.trim().toLowerCase()) {
    case 'common':
      return Rarity.common;
    case 'uncommon':
      return Rarity.uncommon;
    case 'rare':
      return Rarity.rare;
    case 'epic':
      return Rarity.epic;
    case 'legendary':
      return Rarity.legendary;
    case 'mythic':
      return Rarity.mythic;
  }
  throw ArgumentError('unknown rarity "$s" — the card catalog and the pool '
      'must agree on rarity names, or cards get mis-priced');
}

String rarityName(Rarity r) => switch (r) {
      Rarity.common => 'Common',
      Rarity.uncommon => 'Uncommon',
      Rarity.rare => 'Rare',
      Rarity.epic => 'Epic',
      Rarity.legendary => 'Legendary',
      Rarity.mythic => 'Mythic',
    };

/// Pack tiers. `premium` is the MoonPay fiat pack.
enum PackTier { bronze, silver, gold, premium }

/// Everything tunable about the economy, in one object.
///
/// It is a value type on purpose: the tokenomics review the handoff asks for
/// will want to try alternatives, and that must be a config change rather than
/// a code change. [assertSolvent] is the gate any candidate must pass.
class PoolConfig {
  const PoolConfig({
    this.seedBlock = 100000.0,
    this.k = 300000.0,
    this.redeemCapBlock = 10000.0,
    this.houseEdgeAlpha = 0.65,
    this.weights = defaultWeights,
    this.packPriceBlock = defaultPackPrices,
    this.oddsSafety = 0.80,
  });

  /// `B₀` — the seed. Also the denominator of the headline Pool Index.
  final double seedBlock;

  /// The buffer constant `k > 0` from the spec's formula.
  ///
  /// It does double duty here. It guarantees solvency (see [totalLiability]),
  /// and because it is LARGE relative to realistic outstanding weight it also
  /// stabilises card values: W+k ≈ k while W ≪ k, so a card's redeem value does
  /// not swing wildly with every mint. That is what keeps the chosen "widen the
  /// spread" option tolerable — one outstanding Mythic (weight 30,000) moves
  /// W+k from 300,000 to 330,000, costing every other card ~9% rather than
  /// gutting it.
  final double k;

  /// Hard ceiling on a single redemption. Only ever LOWERS a payout, so it can
  /// only help solvency.
  final double redeemCapBlock;

  /// `α` in `P ≥ (1/α)·E[w]·B/(W+k)`. Lower = bigger house edge.
  final double houseEdgeAlpha;

  final Map<Rarity, double> weights;
  final Map<PackTier, double> packPriceBlock;

  /// Fraction of the allowed weight budget the derived Mythic odds may spend.
  /// Below 1.0 so every tier keeps headroom above the solvency line instead of
  /// sitting exactly on it.
  final double oddsSafety;

  /// Mid tiers as the spec had them; the Mythic is the single outlier that buys
  /// the 10,000 BLOCK jackpot. `k` is then `w_mythic·B₀/cap`, which is what
  /// makes a Mythic pay exactly the cap at launch.
  static const defaultWeights = <Rarity, double>{
    Rarity.common: 1,
    Rarity.uncommon: 2,
    Rarity.rare: 4,
    Rarity.epic: 9,
    Rarity.legendary: 20,
    Rarity.mythic: 30000,
  };

  static const defaultPackPrices = <PackTier, double>{
    PackTier.bronze: 1,
    PackTier.silver: 10,
    PackTier.gold: 100,
    // Premium is sold for fiat via MoonPay. Its BLOCK-equivalent inflow is
    // whatever the on-ramp delivers, so it is not priced in BLOCK here; it is
    // treated as external inflow, which only strengthens the pool.
    PackTier.premium: 0,
  };

  /// The non-Mythic shape of each pack's draw. Better packs skew higher.
  /// Mythic probability is NOT here — see [mythicOdds].
  static const packShape = <PackTier, Map<Rarity, double>>{
    PackTier.bronze: {
      Rarity.common: 0.90,
      Rarity.uncommon: 0.08,
      Rarity.rare: 0.015,
      Rarity.epic: 0.004,
      Rarity.legendary: 0.001,
    },
    PackTier.silver: {
      Rarity.common: 0.60,
      Rarity.uncommon: 0.25,
      Rarity.rare: 0.10,
      Rarity.epic: 0.04,
      Rarity.legendary: 0.009,
    },
    PackTier.gold: {
      Rarity.common: 0.30,
      Rarity.uncommon: 0.30,
      Rarity.rare: 0.25,
      Rarity.epic: 0.12,
      Rarity.legendary: 0.027,
    },
    // Premium gets the gold shape with the best Mythic odds (see mythicOdds,
    // which prices it off the gold tier since premium has no BLOCK price).
    PackTier.premium: {
      Rarity.common: 0.20,
      Rarity.uncommon: 0.28,
      Rarity.rare: 0.28,
      Rarity.epic: 0.18,
      Rarity.legendary: 0.05,
    },
  };

  double weightOf(Rarity r) => weights[r] ?? 1.0;

  /// THE MYTHIC ODDS ARE DERIVED, NOT CHOSEN.
  ///
  /// This is the step the handoff spec was missing, and it is why its numbers
  /// came apart. A pack priced `P` can only carry an expected weight of
  /// `E[w] ≤ α·P·(W+k)/B`; the non-Mythic tiers already consume part of that,
  /// and whatever is left is the entire budget for `p_mythic · w_mythic`. Pick
  /// the odds by feel instead and the jackpot term silently blows the budget —
  /// at 1-in-1,000 on the 10 BLOCK tier, `E[w]` jumps to 32 and that tier mints
  /// more expected value than it charges.
  ///
  /// So: compute the budget, subtract the rest, and divide. The result is a
  /// probability that is as generous as solvency allows and not one basis point
  /// more.
  double mythicOdds(PackTier tier) {
    // Premium has no BLOCK price; price its odds off the gold tier so the
    // best-odds pack is still bounded by something real.
    final priced = tier == PackTier.premium ? PackTier.gold : tier;
    final price = packPriceBlock[priced] ?? 0.0;
    if (price <= 0) return 0.0;
    final shape = packShape[tier] ?? const <Rarity, double>{};
    var rest = 0.0;
    shape.forEach((r, p) => rest += p * weightOf(r));
    final budget = houseEdgeAlpha * price * k / seedBlock;
    final room = budget - rest;
    if (room <= 0) return 0.0;
    return (oddsSafety * room / weightOf(Rarity.mythic)).clamp(0.0, 1.0);
  }

  /// The full draw distribution for a tier, Mythic included, normalised so the
  /// remainder lands on Common.
  Map<Rarity, double> oddsFor(PackTier tier) {
    final out = <Rarity, double>{...(packShape[tier] ?? const {})};
    out[Rarity.mythic] = mythicOdds(tier);
    final sum = out.values.fold(0.0, (a, b) => a + b);
    out[Rarity.common] = (out[Rarity.common] ?? 0) + (1.0 - sum);
    return out;
  }

  /// `E[w]` for a tier — the expected rarity weight one pack mints.
  double expectedWeight(PackTier tier) {
    var e = 0.0;
    oddsFor(tier).forEach((r, p) => e += p * weightOf(r));
    return e;
  }

  /// The house edge actually realised on a tier at the base state, as a
  /// fraction of the pack price (0.4 = the pool keeps 40% in expectation).
  /// Negative means the tier mints more than it charges.
  double realisedEdge(PackTier tier) {
    final price = packPriceBlock[tier] ?? 0.0;
    if (price <= 0) return 1.0; // premium: pure external inflow
    final liability = expectedWeight(tier) * seedBlock / k;
    return 1.0 - liability / price;
  }

  /// Throws unless every BLOCK-priced tier satisfies GUARANTEE 2 and the
  /// jackpot is actually reachable. Call this once at startup: a config that
  /// mints more than it charges is a money leak, and it should refuse to boot
  /// rather than quietly run.
  void assertSolvent() {
    if (k <= 0) throw StateError('k must be > 0 or the pool has no buffer');
    for (final tier in PackTier.values) {
      final price = packPriceBlock[tier] ?? 0.0;
      if (price <= 0) continue; // premium is external inflow
      final e = realisedEdge(tier);
      if (e <= 0) {
        throw StateError(
          'pool config is insolvent at $tier: it mints an expected '
          '${expectedWeight(tier) * seedBlock / k} BLOCK of redeem value for a '
          '$price BLOCK pack (edge ${(e * 100).toStringAsFixed(1)}%). '
          'Lower the Mythic weight, raise the price, or lower oddsSafety.',
        );
      }
    }
    // The jackpot must be reachable from the cheapest pack, or the headline
    // promise is a lie.
    const cheapest = PackTier.bronze;
    final best = (packPriceBlock[cheapest] ?? 0) *
        houseEdgeAlpha *
        weightOf(Rarity.mythic) /
        expectedWeight(cheapest);
    if (best < redeemCapBlock) {
      throw StateError(
        'the advertised ${redeemCapBlock.toStringAsFixed(0)} BLOCK jackpot is '
        'not honestly payable from a ${packPriceBlock[cheapest]} BLOCK pack: '
        'the ceiling is ${best.toStringAsFixed(0)} BLOCK. Widen the weight '
        'spread or raise the pack price.',
      );
    }
  }
}

/// A live snapshot of the pool. `outstandingWeight` is `W` — the summed rarity
/// weight of every un-redeemed card.
class PoolState {
  const PoolState({required this.balanceBlock, required this.outstandingWeight});

  final double balanceBlock;
  final double outstandingWeight;

  /// The headline the player sees: `B / B₀`. Rises on every pack bought,
  /// falls as the pool is redeemed down — the up-on-buy / down-on-redeem feel
  /// the spec asked for, while actual payouts use the buffered formula so the
  /// math stays solvent.
  double poolIndex(PoolConfig c) =>
      c.seedBlock <= 0 ? 0 : balanceBlock / c.seedBlock;

  /// `redeem_value(card) = min(w·B/(W+k), cap)`.
  double redeemValue(Rarity r, PoolConfig c) {
    final denom = outstandingWeight + c.k;
    if (denom <= 0) return 0;
    final v = c.weightOf(r) * balanceBlock / denom;
    return v < c.redeemCapBlock ? v : c.redeemCapBlock;
  }

  /// `L = B·W/(W+k)` — what the pool owes if EVERY card redeems at once.
  /// Strictly less than [balanceBlock] for any k > 0, which is the solvency
  /// guarantee. Note what it does NOT say: see this file's header.
  double totalLiability(PoolConfig c) {
    final denom = outstandingWeight + c.k;
    if (denom <= 0) return 0;
    return balanceBlock * outstandingWeight / denom;
  }

  /// The permanent buffer: `B·k/(W+k) > 0`.
  double buffer(PoolConfig c) => balanceBlock - totalLiability(c);

  PoolState afterBuy(double priceBlock, Rarity minted, PoolConfig c) => PoolState(
        balanceBlock: balanceBlock + priceBlock,
        outstandingWeight: outstandingWeight + c.weightOf(minted),
      );

  PoolState afterRedeem(Rarity r, PoolConfig c) => PoolState(
        balanceBlock: balanceBlock - redeemValue(r, c),
        outstandingWeight: outstandingWeight - c.weightOf(r),
      );
}

/// Draw a rarity for [tier] from [roll] ∈ [0,1).
///
/// The caller supplies the roll so this stays pure and so the real
/// implementation can feed it a committed-and-revealed seed rather than a local
/// PRNG — the chain has no VRF, so provable fairness has to come from
/// commit-reveal. A local `Random()` would be unverifiable by the player and
/// must not be used for a draw that pays out.
Rarity drawRarity(PackTier tier, double roll, PoolConfig c) {
  final odds = c.oddsFor(tier);
  // Rarest first, so the long tail is checked against the small end of the
  // interval and floating-point slop cannot hand out a Mythic.
  var acc = 0.0;
  for (final r in Rarity.values.reversed) {
    acc += odds[r] ?? 0.0;
    if (roll < acc) return r;
  }
  return Rarity.common;
}
