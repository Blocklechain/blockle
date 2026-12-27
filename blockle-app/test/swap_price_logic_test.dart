// Unit tests for the cross-chain swap maker-form logic: the "Set market price"
// math (want = give × fromUsd/toUsd, incl. a BLOCK pair priced off the bonding
// curve, and an unpriceable pair → disabled) and the relayer-settlement gate
// (a non-liveChain leg disables posting; the Blockle-family coins stay offered).
import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/liquidity/liquidity_pool.dart';
import 'package:blockle_app/screens/swap_price_logic.dart';

void main() {
  group('market-price math', () {
    test('want = give × (fromUsd / toUsd)', () {
      // 2 ETH @ $3000 → USDC @ $1  ==> 6000 USDC
      expect(marketWant(giveAmount: 2, fromUsd: 3000, toUsd: 1), 6000);
      // 1 ETH @ $3000 → BTC @ $60000 ==> 0.05 BTC
      expect(marketWant(giveAmount: 1, fromUsd: 3000, toUsd: 60000), closeTo(0.05, 1e-12));
    });

    test('BLOCK pair uses the bonding-curve price (no USD oracle)', () {
      // BLOCK's USD comes from the curve, never an oracle. Resolve it the way the
      // screen does: isBlock=true pulls blockUsd, oracleUsd is irrelevant/null.
      final curveUsd = LiquidityPool().blockPriceUsd; // seed curve, offline
      expect(curveUsd, greaterThan(0));
      final fromUsd = resolveUsd(isBlock: true, blockUsd: curveUsd, oracleUsd: null);
      final toUsd = resolveUsd(isBlock: false, blockUsd: 0, oracleUsd: 3000); // ETH
      expect(fromUsd, curveUsd);
      // 100 BLOCK → ETH@$3000  ==> 100 * curveUsd / 3000
      final want = marketWant(giveAmount: 100, fromUsd: fromUsd, toUsd: toUsd);
      expect(want, closeTo(100 * curveUsd / 3000, 1e-18));
    });

    test('resolveUsd never invents a BLOCK number and honours missing oracle', () {
      // A non-positive curve price is treated as unpriceable, not forced.
      expect(resolveUsd(isBlock: true, blockUsd: 0, oracleUsd: 123), isNull);
      // A missing oracle price for a normal coin is null (not 0, not guessed).
      expect(resolveUsd(isBlock: false, blockUsd: 0, oracleUsd: null), isNull);
      expect(resolveUsd(isBlock: false, blockUsd: 0, oracleUsd: 0), isNull);
    });

    test('unpriceable pair disables the button (returns null)', () {
      expect(marketWant(giveAmount: 1, fromUsd: null, toUsd: 3000), isNull);
      expect(marketWant(giveAmount: 1, fromUsd: 3000, toUsd: null), isNull);
      expect(canSetMarketPrice(giveAmount: 1, fromUsd: null, toUsd: 3000), isFalse);
    });

    test('zero / invalid give disables the button', () {
      expect(marketWant(giveAmount: 0, fromUsd: 3000, toUsd: 1), isNull);
      expect(marketWant(giveAmount: -5, fromUsd: 3000, toUsd: 1), isNull);
      expect(canSetMarketPrice(giveAmount: 0, fromUsd: 3000, toUsd: 1), isFalse);
      expect(canSetMarketPrice(giveAmount: 2, fromUsd: 3000, toUsd: 1), isTrue);
    });
  });

  group('relayer-settlement gate', () {
    test('empty liveChains (not loaded) never blocks', () {
      const empty = <String>{};
      expect(chainSettleable(empty, 'block'), isTrue);
      expect(pairSettleable(empty, 'block', 'ethereum'), isTrue);
    });

    test('loaded liveChains gate non-members', () {
      const live = {'ethereum', 'bitcoin'};
      expect(chainSettleable(live, 'ethereum'), isTrue);
      expect(chainSettleable(live, 'block'), isFalse);
      expect(chainSettleable(live, 'zkas'), isFalse);
      // A BLOCK (or ZKAS/KAS/ZEC) leg makes the pair non-settleable → post off.
      expect(pairSettleable(live, 'block', 'ethereum'), isFalse);
      expect(pairSettleable(live, 'zcash', 'bitcoin'), isFalse);
      // Two settleable legs post fine (no regression for EVM/BTC/etc.).
      expect(pairSettleable(live, 'ethereum', 'bitcoin'), isTrue);
    });

    test('null leg is not settleable', () {
      expect(chainSettleable(const {'ethereum'}, null), isFalse);
      expect(pairSettleable(const {'ethereum'}, 'ethereum', null), isFalse);
    });
  });

  group('offered chains', () {
    const all = [
      'block', 'zkas', 'kaspa', 'ethereum', 'bitcoin', 'zcash', 'solana',
    ];

    test('empty liveChains shows everything', () {
      expect(offeredChains(all, const {}, kAlwaysOfferChains), all);
    });

    test('loaded: settleable + Blockle-family coins, others filtered', () {
      final offered = offeredChains(all, {'ethereum', 'bitcoin'}, kAlwaysOfferChains);
      // Settleable chains stay.
      expect(offered, containsAll(<String>['ethereum', 'bitcoin']));
      // Blockle-family coins stay even though they can't settle yet.
      expect(offered, containsAll(<String>['block', 'zkas', 'kaspa', 'zcash']));
      // A non-settleable, non-family chain is still hidden (unchanged behaviour).
      expect(offered, isNot(contains('solana')));
    });

    test('kAlwaysOfferChains is exactly BLOCK/ZKAS/KAS/ZEC', () {
      expect(kAlwaysOfferChains, {'block', 'zkas', 'kaspa', 'zcash'});
    });
  });
}
