// pay_fiat_test.dart — the LIVE fiat-at-scan logic, exercised end-to-end through
// the real codec (decode a Blockle Pay string → PayRequest → quote). Proves the
// one invariant that matters: a BLOCK-denominated request is NEVER given a USD
// value, and a real-oracle asset gets amount × server-resolved price — never a
// price taken from the request.
import 'package:blockle_app/multichain/pay_fiat.dart';
import 'package:blockle_app/multichain/pay_uri.dart';
import 'package:blockle_app/multichain/prices.dart' show priceKey;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('payFiatQuote — the BLOCK rule', () {
    test('native BLOCK is never given a USD value, even with a price in the map',
        () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
          chain: 'block', to: 'block1abc', symbol: 'BLOCK', amount: '100')));
      // Even if some caller mistakenly supplies a BLOCK price, it is ignored.
      final q = payFiatQuote(r, {priceKey(r.asset): 3.5});
      expect(q.blockDenominated, isTrue);
      expect(q.amountUsd, isNull);
      expect(q.unitUsd, isNull);
      expect(q.showsFiat, isFalse);
    });

    test('a BLOCK-20 token (chain=block) is also BLOCK-denominated', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
        chain: 'block',
        to: 'block1dest',
        symbol: 'USDB',
        token: '946b4f37',
        decimals: 6,
        amount: '20',
      )));
      final q = payFiatQuote(r, {priceKey(r.asset): 1.0});
      expect(q.blockDenominated, isTrue);
      expect(q.showsFiat, isFalse);
    });

    test('WBLOCK is BLOCK-denominated by symbol even off the block chain', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
          chain: 'solana', to: 'sol1', symbol: 'WBLOCK', amount: '5')));
      final q = payFiatQuote(r, {priceKey(r.asset): 2.0});
      expect(q.blockDenominated, isTrue);
      expect(q.showsFiat, isFalse);
    });
  });

  group('payFiatQuote — real-oracle assets', () {
    test('amount × server price, keyed by priceKey(asset)', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
          chain: 'ethereum', to: '0xDEAD', symbol: 'ETH', amount: '0.5')));
      final q = payFiatQuote(r, {priceKey(r.asset): 4000.0});
      expect(q.blockDenominated, isFalse);
      expect(q.unitUsd, 4000.0);
      expect(q.amountUsd, 2000.0);
      expect(q.showsFiat, isTrue);
    });

    test('a token request uses the contract-keyed price', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
        chain: 'ethereum',
        to: '0xDEAD',
        symbol: 'USDC',
        token: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
        decimals: 6,
        amount: '12.5',
      )));
      final q = payFiatQuote(r, {priceKey(r.asset): 1.0});
      expect(q.amountUsd, 12.5);
      expect(q.showsFiat, isTrue);
    });

    test('an open request (no amount) has no amountUsd but keeps the unit price',
        () {
      final r = PayUri.decode(PayUri.encode(
          const PayRequest(chain: 'ethereum', to: '0x1', symbol: 'ETH')));
      final q = payFiatQuote(r, {priceKey(r.asset): 4000.0});
      expect(q.hasAmount, isFalse);
      expect(q.unitUsd, 4000.0);
      expect(q.amountUsd, isNull);
      expect(q.showsFiat, isFalse);
    });

    test('never fabricates: an unresolved price yields null USD, not zero', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
          chain: 'solana', to: 'sol1', symbol: 'SOL', amount: '3')));
      final q = payFiatQuote(r, const {}); // nothing resolved
      expect(q.blockDenominated, isFalse);
      expect(q.unitUsd, isNull);
      expect(q.amountUsd, isNull);
      expect(q.showsFiat, isFalse);
    });

    test('a zero/negative price is treated as unresolved (never shown)', () {
      final r = PayUri.decode(PayUri.encode(const PayRequest(
          chain: 'solana', to: 'sol1', symbol: 'SOL', amount: '3')));
      final q = payFiatQuote(r, {priceKey(r.asset): 0.0});
      expect(q.amountUsd, isNull);
      expect(q.showsFiat, isFalse);
    });
  });
}
