// Blockle Liquidity treasury — ONE BLOCK price across currencies, fee intake, swap.

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/liquidity/liquidity_pool.dart';

// Put a REAL reserve on the books the only way one can now exist: book the fee
// as a claim, then collect it. accrueFee alone credits no reserve, because an
// in-app bot fee transfers no coin at the time it is charged.
double _seed(LiquidityPool p, String coin, double usd, [double coinUsd = 1.0]) {
  p.accrueFee(coin, usd, coinUsd);
  return p.settleFee(coin, usd / coinUsd, coinUsd);
}

void main() {
  group('booked vs collected fees', () {
    test('a BOOKED fee moves no price and fabricates no reserve', () {
      final p = LiquidityPool();
      final before = p.blockPriceUsd;
      p.accrueFee('USDC', 500, 1.0);
      expect(p.blockPriceUsd, closeTo(before, 1e-12)); // unbacked: prices nothing
      expect(p.reserves['USDC'], isNull); // no coin arrived, so no reserve
      expect(p.totalFeesUsd, 500.0); // still charged
      expect(p.totalFeesSettledUsd, 0.0); // but not collected
      expect(p.totalFeesOutstandingUsd, closeTo(500.0, 1e-9)); // outstanding
      expect(p.feesOwed['USDC'], closeTo(500.0, 1e-9)); // in coin units
    });

    test('a COLLECTED fee lifts the floor and credits the reserve', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 500);
      expect(p.blockPriceUsd, closeTo(0.001 + 500 / 50000, 1e-12));
      expect(p.reserves['USDC'], closeTo(500, 1e-9));
      expect(p.totalFeesSettledUsd, closeTo(500, 1e-9));
      expect(p.totalFeesOutstandingUsd, closeTo(0, 1e-9));
    });

    test('collecting never exceeds what was booked', () {
      final p = LiquidityPool();
      p.accrueFee('USDC', 10, 1.0);
      expect(p.settleFee('USDC', 25, 1.0), closeTo(10, 1e-9)); // clamped to owed
      expect(p.totalFeesSettledUsd, closeTo(10, 1e-9));
      expect(p.settleFee('USDC', 5, 1.0), 0.0); // nothing left to collect
    });
  });

  group('write-off', () {
    test('an abandoned fee stops being outstanding, and prices nothing', () {
      final p = LiquidityPool();
      p.accrueFee('USDC', 10, 1.0);
      final before = p.blockPriceUsd;
      // The server decides write-offs; the client mirrors the figure. Simulate
      // the synced state rather than inventing a client-side write-off path.
      final synced = LiquidityPool(
        feesUsd: {'USDC': 10},
        feesWrittenOffUsd: {'USDC': 10},
      );
      expect(synced.totalFeesUsd, 10.0); // history kept
      expect(synced.totalFeesWrittenOffUsd, 10.0);
      expect(synced.totalFeesOutstandingUsd, closeTo(0, 1e-9)); // not chased
      expect(synced.totalFeesSettledUsd, 0.0); // no coin arrived
      expect(synced.blockPriceUsd, closeTo(before, 1e-12)); // and no price move
    });
  });

  group('single BLOCK price', () {
    test('opens at \$0.001 with a 50k-BLOCK treasury', () {
      final p = LiquidityPool();
      expect(p.blockTreasury, 50000.0);
      expect(p.blockPriceUsd, closeTo(0.001, 1e-12));
    });

    test('fees lift the ONE price uniformly across every currency', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 500); // $500 of COLLECTED fees => +$0.01 over 50k
      expect(p.blockPriceUsd, closeTo(0.001 + 500 / 50000, 1e-12));
      // BLOCK is worth the SAME in USDC and SOL (no per-pool divergence).
      _seed(p, 'SOL', 90, 90.0);
      final qU = p.quote('BLOCK', 'USDC', 100, 1.0);
      final qS = p.quote('BLOCK', 'SOL', 100, 90.0);
      expect(qU.amountOut * 1.0, closeTo(qS.amountOut * 90.0, 1e-6)); // equal USD value
      expect(qU.blockPriceUsd, closeTo(qS.blockPriceUsd, 1e-12)); // same price
    });
  });

  group('fees + liquidity', () {
    test('a COLLECTED fee adds coin-side reserve; liquidity reported in USD', () {
      final p = LiquidityPool();
      _seed(p, 'SOL', 9, 90.0); // $9 @ $90 => 0.1 SOL, once collected
      expect(p.reserves['SOL'], closeTo(0.1, 1e-9));
      expect(p.availableLiquidityUsd('SOL', 90.0), closeTo(9.0, 1e-6));
      expect(p.totalFeesUsd, 9.0);
    });
  });

  group('bonding curve', () {
    test('buying BLOCK pushes the price UP (~+10% per 1% of treasury)', () {
      final p = LiquidityPool();
      final before = p.blockPriceUsd; // 0.001, treasury 50000 (d0=0)
      // At $0.001/BLOCK, $0.525 buys ~500 BLOCK (1% of the 50k seed).
      final q = p.swap('USDC', 'BLOCK', 0.525, 1.0);
      expect(q.ok, isTrue);
      expect(q.amountOut, closeTo(500, 1e-6)); // walks the curve, not fixed price
      expect(p.blockTreasury, closeTo(49500, 1e-6)); // BLOCK left the treasury
      final after = p.blockPriceUsd;
      expect(after, greaterThan(before));
      expect(after / before, closeTo(1.10, 1e-6)); // steep: +10%
    });

    test('selling BLOCK pushes the price DOWN', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 100); // reserve to sell into
      final before = p.blockPriceUsd;
      final q = p.swap('BLOCK', 'USDC', 500, 1.0);
      expect(q.ok, isTrue);
      expect(p.blockTreasury, closeTo(50500, 1e-6)); // BLOCK returned
      expect(p.blockPriceUsd, lessThan(before));
    });

    test('symmetric: a same-size round-trip returns to the start price', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 5000);
      final start = p.blockPriceUsd;
      final bought = p.swap('USDC', 'BLOCK', 1.0, 1.0).amountOut; // buy BLOCK
      expect(p.blockPriceUsd, greaterThan(start)); // moved up mid-trade
      final back = p.swap('BLOCK', 'USDC', bought, 1.0).amountOut; // sell it back
      expect(back, closeTo(1.0, 1e-6)); // neutral (no swap fee); fees still ratchet the floor
      expect(p.blockPriceUsd, closeTo(start, 1e-9)); // price returned
    });

    test('swapping a coin with no reserve is refused', () {
      final p = LiquidityPool();
      final q = p.quote('BLOCK', 'DOGE', 10, 0.1);
      expect(q.ok, isFalse);
    });

    test('one side must be BLOCK', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 100);
      expect(p.quote('USDC', 'ETH', 10, 1.0).ok, isFalse);
    });
  });

  group('persistence', () {
    test('encode/decode round-trips reserves + treasury + fees', () {
      final p = LiquidityPool();
      _seed(p, 'USDC', 250);       // collected: reserve + settled total
      p.accrueFee('ETH', 7, 3000); // booked only: a receivable
      final r = LiquidityPool.decode(p.encode());
      expect(r.blockTreasury, closeTo(p.blockTreasury, 1e-9));
      expect(r.reserves['USDC'], closeTo(p.reserves['USDC']!, 1e-9));
      expect(r.totalFeesUsd, closeTo(p.totalFeesUsd, 1e-9));
      // Booked, collected AND owed must all survive the round-trip: a dropped
      // feesSettled would silently reset the price floor on next launch.
      expect(r.totalFeesSettledUsd, closeTo(p.totalFeesSettledUsd, 1e-9));
      expect(r.feesOwed['ETH'], closeTo(p.feesOwed['ETH']!, 1e-12));
      expect(r.blockPriceUsd, closeTo(p.blockPriceUsd, 1e-12));
    });

    test('junk/empty decodes to a fresh 50k treasury', () {
      expect(LiquidityPool.decode(null).blockTreasury, 50000.0);
      expect(LiquidityPool.decode('nope').blockTreasury, 50000.0);
    });
  });
}
