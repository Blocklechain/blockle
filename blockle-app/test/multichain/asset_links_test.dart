// Unit tests for the per-chain "Links" registry (lib/multichain/asset_links.dart).
//
// The registry backs the asset detail screen's Links section. These tests pin
// the two guarantees the UI relies on:
//   1. every supported native chain resolves to a well-formed https entry, and
//   2. the URL validator only ever admits absolute http(s) URLs.

import 'package:blockle_app/multichain/asset_links.dart';
import 'package:blockle_app/state/multichain_controller.dart'
    show kDisplayChains;
import 'package:flutter_test/flutter_test.dart';

void main() {
  // The display list carries a couple of intentional duplicates (ZKas / Kaspa
  // appear both under BLOCK and again lower down). De-dupe for coverage checks.
  final chains = kDisplayChains.toSet();

  group('chainLinksFor — coverage', () {
    test('every supported chain has a links entry', () {
      for (final chain in chains) {
        expect(chainLinksFor(chain), isNotNull,
            reason: 'no Links registry entry for "$chain"');
      }
    });

    test('official site and explorer home are valid https URLs', () {
      for (final chain in chains) {
        final links = chainLinksFor(chain)!;
        expect(isSafeHttpUrl(links.officialSite), isTrue,
            reason: '$chain officialSite is not a valid URL: '
                '${links.officialSite}');
        expect(links.officialSite, startsWith('https://'),
            reason: '$chain officialSite should be https');
        expect(isSafeHttpUrl(links.explorerHome), isTrue,
            reason: '$chain explorerHome is not a valid URL: '
                '${links.explorerHome}');
        expect(links.explorerHome, startsWith('https://'),
            reason: '$chain explorerHome should be https');
      }
    });

    test('a CoinGecko link, when present, is a valid coingecko.com URL', () {
      for (final chain in chains) {
        final cg = chainLinksFor(chain)!.coingecko;
        if (cg == null) continue;
        expect(isSafeHttpUrl(cg), isTrue,
            reason: '$chain coingecko is not a valid URL: $cg');
        expect(Uri.parse(cg).host, 'www.coingecko.com',
            reason: '$chain coingecko should point at coingecko.com');
      }
    });

    test('case-insensitive lookup', () {
      expect(chainLinksFor('BITCOIN'), isNotNull);
      expect(chainLinksFor('Ethereum'), isNotNull);
    });

    test('an unknown chain resolves to null (custom EVM networks)', () {
      expect(chainLinksFor('my-custom-net'), isNull);
    });
  });

  group('BLOCK-denominated has no CoinGecko page', () {
    test('BLOCK itself carries no coingecko link (no BLOCK/USD oracle)', () {
      expect(chainLinksFor('block'), isNotNull);
      expect(chainLinksFor('block')!.coingecko, isNull);
    });
  });

  group('isSafeHttpUrl', () {
    test('accepts absolute http and https URLs with a host', () {
      expect(isSafeHttpUrl('https://blockle.org'), isTrue);
      expect(isSafeHttpUrl('http://example.com/path?x=1'), isTrue);
      expect(isSafeHttpUrl('https://explorer.kaspa.org/addresses/kaspa:abc'),
          isTrue);
    });

    test('rejects null, empty, non-http schemes and host-less inputs', () {
      expect(isSafeHttpUrl(null), isFalse);
      expect(isSafeHttpUrl(''), isFalse);
      expect(isSafeHttpUrl('javascript:alert(1)'), isFalse);
      expect(isSafeHttpUrl('data:text/html,hi'), isFalse);
      expect(isSafeHttpUrl('ftp://files.example.com'), isFalse);
      expect(isSafeHttpUrl('//scheme-relative.example.com'), isFalse);
      expect(isSafeHttpUrl('not a url'), isFalse);
      expect(isSafeHttpUrl('mailto:a@b.com'), isFalse);
    });
  });
}
