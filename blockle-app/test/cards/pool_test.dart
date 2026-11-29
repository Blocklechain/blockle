// The money math for the NFT card pool. These are the tests that decide whether
// the feature is safe to point at a real treasury, so they assert the
// GUARANTEES, not just the arithmetic.
import 'package:flutter_test/flutter_test.dart';

import 'package:blockle_app/cards/pool.dart';

void main() {
  const c = PoolConfig();
  final base = PoolState(balanceBlock: c.seedBlock, outstandingWeight: 0);

  group('the shipped config is solvent', () {
    test('it boots', () => c.assertSolvent());

    test('every BLOCK-priced tier charges more than it mints', () {
      for (final t in [PackTier.bronze, PackTier.silver, PackTier.gold]) {
        final edge = c.realisedEdge(t);
        expect(edge, greaterThan(0),
            reason: '$t mints more expected value than it charges');
        // Sanity band: a tier with a ~99% edge would mean nobody ever wins.
        expect(edge, lessThan(0.95), reason: '$t edge is implausibly high');
      }
    });

    test('the advertised 10,000 BLOCK jackpot is actually payable', () {
      expect(base.redeemValue(Rarity.mythic, c), closeTo(10000, 0.01));
    });

    test('a Common from a 1 BLOCK pack is worth far LESS than the pack', () {
      // This is the single number that was wrong in the handoff spec, where a
      // Common redeemed for 199.60 BLOCK out of a 1 BLOCK pack.
      final v = base.redeemValue(Rarity.common, c);
      expect(v, lessThan(c.packPriceBlock[PackTier.bronze]!));
      expect(v, closeTo(0.3333, 0.0005));
    });
  });

  group('GUARANTEE 1 — the pool keeps a strictly positive buffer', () {
    test('total liability is always below the balance', () {
      for (final w in [0.0, 1.0, 1e3, 1e5, 1e6, 1e9]) {
        final s = PoolState(balanceBlock: 100000, outstandingWeight: w);
        expect(s.totalLiability(c), lessThan(s.balanceBlock));
        expect(s.buffer(c), greaterThan(0));
      }
    });
  });

  group('GUARANTEE 2 — no free money against the pool', () {
    test('a buy->redeem round-trip has negative expected value', () {
      for (final t in [PackTier.bronze, PackTier.silver, PackTier.gold]) {
        final price = c.packPriceBlock[t]!;
        final expectedPayout = c.expectedWeight(t) * c.seedBlock / c.k;
        expect(expectedPayout, lessThan(price),
            reason: 'round-tripping $t is profitable — that is a money leak');
      }
    });

    // The attack that extracted 99,500 of the spec's 100,000 BLOCK seed.
    test('the drain attack cannot empty the pool', () {
      var s = base;
      final price = c.packPriceBlock[PackTier.bronze]!;
      var spent = 0.0, earned = 0.0;
      // Worst realistic case for the pool: the attacker only ever draws the
      // cheapest card, and still must not come out ahead.
      for (var i = 0; i < 200000; i++) {
        s = s.afterBuy(price, Rarity.common, c);
        spent += price;
        earned += s.redeemValue(Rarity.common, c);
        s = s.afterRedeem(Rarity.common, c);
      }
      expect(earned, lessThan(spent),
          reason: 'the attacker profited; the pool is drainable');
      expect(s.balanceBlock, greaterThan(c.seedBlock),
          reason: 'the pool should GROW under this attack, not shrink');
    });

    test('even an all-Mythic attacker cannot profit in expectation', () {
      // A Mythic pays the cap, so check the odds make it unprofitable: the
      // expected cost of hitting one must exceed the cap.
      final p = c.mythicOdds(PackTier.bronze);
      expect(p, greaterThan(0));
      final expectedPacksToHit = 1 / p;
      final costToHit = expectedPacksToHit * c.packPriceBlock[PackTier.bronze]!;
      expect(costToHit, greaterThan(c.redeemCapBlock),
          reason: 'chasing the jackpot is +EV for the player: '
              '${costToHit.toStringAsFixed(0)} BLOCK to win '
              '${c.redeemCapBlock.toStringAsFixed(0)}');
    });
  });

  group('the Pool Index is the up-on-buy / down-on-redeem feel', () {
    test('it starts at 1.0 and rises when a pack is bought', () {
      expect(base.poolIndex(c), closeTo(1.0, 1e-9));
      final after = base.afterBuy(100, Rarity.common, c);
      expect(after.poolIndex(c), greaterThan(base.poolIndex(c)));
    });

    test('it falls when the pool is redeemed down', () {
      final held = PoolState(balanceBlock: c.seedBlock, outstandingWeight: 5000);
      final after = held.afterRedeem(Rarity.legendary, c);
      expect(after.poolIndex(c), lessThan(held.poolIndex(c)));
    });
  });

  group('draws', () {
    test('odds sum to 1 for every tier', () {
      for (final t in PackTier.values) {
        final sum = c.oddsFor(t).values.fold(0.0, (a, b) => a + b);
        expect(sum, closeTo(1.0, 1e-9), reason: '$t odds do not sum to 1');
      }
    });

    test('Mythic odds are derived and get better with pack price', () {
      expect(c.mythicOdds(PackTier.bronze),
          lessThan(c.mythicOdds(PackTier.silver)));
      expect(c.mythicOdds(PackTier.silver),
          lessThan(c.mythicOdds(PackTier.gold)));
    });

    test('a roll of 0 is the rarest card and ~1 is the commonest', () {
      expect(drawRarity(PackTier.gold, 0.0, c), Rarity.mythic);
      expect(drawRarity(PackTier.gold, 0.999999, c), Rarity.common);
    });

    test('the empirical distribution matches the stated odds', () {
      // Deterministic sweep rather than a PRNG, so this cannot flake.
      const n = 1000000;
      final counts = <Rarity, int>{};
      for (var i = 0; i < n; i++) {
        final r = drawRarity(PackTier.gold, i / n, c);
        counts[r] = (counts[r] ?? 0) + 1;
      }
      final odds = c.oddsFor(PackTier.gold);
      odds.forEach((r, p) {
        final seen = (counts[r] ?? 0) / n;
        expect(seen, closeTo(p, 0.002),
            reason: 'drawn ${rarityName(r)} at $seen, stated $p');
      });
    });
  });

  group('a bad config refuses to boot rather than leaking money', () {
    test("the handoff spec's own numbers are rejected", () {
      // Exactly what the handoff proposed: 50:1 spread, k=250.
      final specd = PoolConfig(
        k: 250,
        weights: const {
          Rarity.common: 1,
          Rarity.uncommon: 2,
          Rarity.rare: 4,
          Rarity.epic: 9,
          Rarity.legendary: 20,
          Rarity.mythic: 50,
        },
      );
      expect(specd.assertSolvent, throwsStateError);
    });

    test('a zero buffer is rejected', () {
      expect(const PoolConfig(k: 0).assertSolvent, throwsStateError);
    });
  });
}
