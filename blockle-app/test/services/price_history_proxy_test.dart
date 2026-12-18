// price_history_proxy_test.dart — the asset-detail chart must fetch its series
// through the blockle.org proxy FIRST, never hitting CoinGecko directly from the
// phone (that keyless path 429s across devices and blanked KAS/ZKAS charts). The
// direct CoinGecko URL is only a fallback when the proxy fails.
import 'dart:convert';

import 'package:blockle_app/multichain/chains/chain_adapter.dart';
import 'package:blockle_app/services/price_history.dart';
import 'package:flutter_test/flutter_test.dart';

const _kas = AssetRef(chain: 'kaspa', kind: 'native', symbol: 'KAS', decimals: 8);

String _series() => jsonEncode({
      'prices': [
        [1700000000000, 0.02],
        [1700000300000, 0.021],
        [1700000600000, 0.022],
      ],
    });

void main() {
  test('hits the blockle.org proxy first, not CoinGecko', () async {
    final urls = <String>[];
    final svc = PriceHistoryService(
      minSpacing: Duration.zero,
      get: (url) async {
        urls.add(url);
        return _series();
      },
    );
    final s = await svc.load(_kas, PriceRange.day);
    expect(s.points.length, 3);
    expect(urls.length, 1, reason: 'proxy hit should satisfy the request alone');
    expect(urls.single, contains('blockle.org/account/api/price-history'));
    expect(urls.single, contains('id=kaspa'));
    expect(urls.single, isNot(contains('api.coingecko.com')));
  });

  test('falls back to direct CoinGecko when the proxy fails', () async {
    final urls = <String>[];
    final svc = PriceHistoryService(
      minSpacing: Duration.zero,
      get: (url) async {
        urls.add(url);
        if (url.contains('price-history')) throw Exception('proxy down');
        return _series();
      },
    );
    final s = await svc.load(_kas, PriceRange.day);
    expect(s.points.length, 3);
    expect(urls.length, 2);
    expect(urls.first, contains('price-history'));
    expect(urls.last, contains('api.coingecko.com'));
  });

  test('empty serverBase disables the proxy and goes straight to CoinGecko', () async {
    final urls = <String>[];
    final svc = PriceHistoryService(
      minSpacing: Duration.zero,
      serverBase: '',
      get: (url) async {
        urls.add(url);
        return _series();
      },
    );
    await svc.load(_kas, PriceRange.day);
    expect(urls.single, contains('api.coingecko.com'));
  });
}
