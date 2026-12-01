// Regression tests for the two money-handling bugs found by the post-overhaul
// audit. Both were silent: the figures looked plausible and were wrong.
import 'package:flutter_test/flutter_test.dart';

import 'package:blockle_app/ui/components.dart';

void main() {
  group('BkFiat.label carries the rounding', () {
    // THE BUG: the integer and fractional halves were formatted independently —
    //   '${_group(a.truncate())}.${(a - a.truncate()).toStringAsFixed(2).substring(2)}'
    // so when the cents rounded up to 1.00 the carry was dropped and the error
    // was a WHOLE DOLLAR, not a cent. It applied to every figure >= $1,000,
    // which includes portfolio totals.
    test('a figure whose cents round up gains the dollar, not loses it', () {
      expect(BkFiat.label(1999.999, symbol: 'BTC'), r'$2,000.00');
      expect(BkFiat.label(1000.996, symbol: 'BTC'), r'$1,001.00');
      expect(BkFiat.label(12345.999, symbol: 'BTC'), r'$12,346.00');
    });

    test('a figure that rounds up only to the next cent still carries', () {
      expect(BkFiat.label(4999.995, symbol: 'BTC'), r'$5,000.00');
    });

    test('figures that need no carry are unchanged', () {
      expect(BkFiat.label(1234.56, symbol: 'BTC'), r'$1,234.56');
      expect(BkFiat.label(999.999, symbol: 'BTC'), r'$1,000.00');
      expect(BkFiat.label(0.1234, symbol: 'BTC'), r'$0.1234');
      expect(BkFiat.label(12.5, symbol: 'BTC'), r'$12.50');
    });

    test('thousands separators survive the fix', () {
      expect(BkFiat.label(1000000.01, symbol: 'BTC'), r'$1,000,000.01');
    });

    test('negatives keep their sign and their carry', () {
      expect(BkFiat.label(-1999.999, symbol: 'BTC'), r'-$2,000.00');
    });

    test('BLOCK is refused, and refused LOUDLY in debug', () {
      // The standing rule, pinned here so a formatting change cannot quietly
      // reopen it. Handing BkFiat a usd figure for a BLOCK-denominated asset is
      // a programming error, and `guard` asserts — so in debug (tests included)
      // it THROWS rather than silently returning null. That is the structural
      // enforcement: a caller cannot ship this mistake without tripping over it.
      expect(() => BkFiat.label(1999.999, symbol: 'BLOCK'),
          throwsA(isA<AssertionError>()));
      expect(() => BkFiat.label(1999.999, chain: 'block', symbol: 'USDB'),
          throwsA(isA<AssertionError>()));
      expect(() => BkFiat.label(1999.999, symbol: 'WBLOCK'),
          throwsA(isA<AssertionError>()));
    });

    test('BLOCK with no figure to show is simply null, not a crash', () {
      // The ordinary path: a caller that correctly has no fiat value for BLOCK.
      expect(BkFiat.label(null, symbol: 'BLOCK'), isNull);
      expect(BkFiat.allowed(symbol: 'BLOCK'), isFalse);
      expect(BkFiat.allowed(chain: 'block', symbol: 'USDB'), isFalse);
      expect(BkFiat.allowed(symbol: 'BTC'), isTrue);
    });
  });
}
