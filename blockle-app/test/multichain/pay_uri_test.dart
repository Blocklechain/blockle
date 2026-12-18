// pay_uri_test.dart — the Blockle Pay payment-request codec: round-trips,
// validation, and the safety invariant that no price is ever encoded.
import 'package:blockle_app/multichain/pay_uri.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('round-trips a native BLOCK request with amount + label', () {
    const r = PayRequest(
      chain: 'block',
      to: 'block1abc',
      symbol: 'BLOCK',
      amount: '12.5',
      label: 'Blue Bottle',
    );
    final s = PayUri.encode(r);
    expect(PayUri.looksLike(s), isTrue);
    final back = PayUri.decode(s);
    expect(back.chain, 'block');
    expect(back.to, 'block1abc');
    expect(back.symbol, 'BLOCK');
    expect(back.amount, '12.5');
    expect(back.label, 'Blue Bottle');
    expect(back.isToken, isFalse);
    expect(back.asset.kind, 'native');
    expect(back.asset.decimals, 8);
  });

  test('round-trips a token (BLOCK-20) request', () {
    const r = PayRequest(
      chain: 'block',
      to: 'block1dest',
      symbol: 'USDB',
      token: '946b4f37',
      decimals: 6,
      amount: '20',
    );
    final back = PayUri.decode(PayUri.encode(r));
    expect(back.isToken, isTrue);
    expect(back.token, '946b4f37');
    expect(back.decimals, 6);
    expect(back.asset.kind, 'block20');
    expect(back.asset.address, '946b4f37');
    expect(back.asset.decimals, 6);
  });

  test('an open request (no amount) is valid — payer types the amount', () {
    const r = PayRequest(chain: 'kaspa', to: 'kaspa:qxyz', symbol: 'KAS');
    final back = PayUri.decode(PayUri.encode(r));
    expect(back.hasAmount, isFalse);
    expect(back.amount, isNull);
  });

  test('escapes labels/memos with spaces and symbols', () {
    const r = PayRequest(
      chain: 'ethereum',
      to: '0xDEAD',
      symbol: 'ETH',
      amount: '0.01',
      label: 'Café & Co #2',
      memo: 'order 17/42',
    );
    final back = PayUri.decode(PayUri.encode(r));
    expect(back.label, 'Café & Co #2');
    expect(back.memo, 'order 17/42');
  });

  test('normalizes amounts (trailing/leading zeros, bare dot)', () {
    expect(PayUri.decode(PayUri.encode(const PayRequest(
            chain: 'block', to: 'x', symbol: 'BLOCK', amount: '0012.3400')))
        .amount, '12.34');
    expect(PayUri.decode(PayUri.encode(const PayRequest(
            chain: 'block', to: 'x', symbol: 'BLOCK', amount: '5.0')))
        .amount, '5');
  });

  test('rejects malformed requests', () {
    expect(() => PayUri.decode('https://example.com'), throwsA(isA<PayUriException>()));
    expect(() => PayUri.decode('blockle:pay'), throwsA(isA<PayUriException>()));
    expect(() => PayUri.decode('blockle:pay?v=1&to=x&sym=BLOCK'), throwsA(isA<PayUriException>())); // no chain
    expect(() => PayUri.decode('blockle:pay?v=1&chain=block&sym=BLOCK'), throwsA(isA<PayUriException>())); // no to
    expect(() => PayUri.decode('blockle:pay?v=1&chain=block&to=x'), throwsA(isA<PayUriException>())); // no sym
    expect(() => PayUri.decode('blockle:pay?v=9&chain=block&to=x&sym=BLOCK'), throwsA(isA<PayUriException>())); // bad version
    expect(() => PayUri.decode('blockle:pay?v=1&chain=block&to=x&sym=BLOCK&amount=-1'), throwsA(isA<PayUriException>()));
    expect(() => PayUri.decode('blockle:pay?v=1&chain=block&to=x&sym=BLOCK&amount=abc'), throwsA(isA<PayUriException>()));
  });

  test('tryDecode returns null (not throws) on junk — for a scan loop', () {
    expect(PayUri.tryDecode('not a uri'), isNull);
    expect(PayUri.tryDecode('bitcoin:bc1qxyz'), isNull);
    expect(PayUri.tryDecode(PayUri.encode(const PayRequest(
            chain: 'zkas', to: 'zkas1abc', symbol: 'ZKAS', amount: '3'))), isNotNull);
  });

  test('SAFETY: no price/fiat field is ever encoded', () {
    const r = PayRequest(
      chain: 'block', to: 'block1x', symbol: 'BLOCK', amount: '100', label: '\$5 coffee');
    final s = PayUri.encode(r).toLowerCase();
    // The label may contain a $, but there must be no price/fiat/usd PARAMETER.
    expect(s.contains('price='), isFalse);
    expect(s.contains('fiat='), isFalse);
    expect(s.contains('usd='), isFalse);
  });
}
