import 'package:blockle_app/models/market.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MarketCategory parsing', () {
    test('parses a bare string element and title-cases it', () {
      final c = MarketCategory.tryParse('home-goods')!;
      expect(c.slug, 'home-goods');
      expect(c.name, 'Home Goods');
      expect(c.isCannabis, false);
      expect(c.ageRestricted, false);
    });

    test('flags cannabis by slug even on an old server with no flag', () {
      final c = MarketCategory.tryParse('cannabis')!;
      expect(c.isCannabis, true);
      expect(c.ageRestricted, true);
    });

    test('parses an object with explicit fields and restriction', () {
      final c = MarketCategory.tryParse({
        'slug': 'coffee',
        'name': 'Coffee & Cafes',
        'description': 'Local roasters',
      })!;
      expect(c.slug, 'coffee');
      expect(c.name, 'Coffee & Cafes');
      expect(c.description, 'Local roasters');
      expect(c.ageRestricted, false);
    });

    test('listFrom tolerates junk, de-dupes, and reads the wrapper', () {
      final list = MarketCategory.listFrom({
        'categories': [
          'coffee',
          {'slug': 'coffee', 'name': 'Dup'}, // duplicate slug
          null,
          42,
          {'name': 'Dispensary'},
        ],
      });
      expect(list.map((c) => c.slug), ['coffee', 'dispensary']);
      expect(list.last.isCannabis, true);
    });

    test('empty / malformed payloads yield an empty list, never throw', () {
      expect(MarketCategory.listFrom(null), isEmpty);
      expect(MarketCategory.listFrom({'categories': 'nope'}), isEmpty);
      expect(MarketCategory.listFrom(const []), isEmpty);
    });
  });

  group('MarketStore parsing', () {
    test('reads a full store object', () {
      final s = MarketStore.tryParse({
        'slug': 'green-leaf',
        'name': 'Green Leaf',
        'category': 'cannabis',
        'acceptedAssets': ['usdc', 'BLOCK', 'zec'],
        'shieldedAssets': ['usdc'],
        'location': {'lat': 37.77, 'lng': -122.42},
        'deliveryRadiusMi': 12,
        'delivery': true,
        'pickup': true,
        'storeUrl': 'https://greenleaf.example',
        'city': 'San Francisco',
        'state': 'CA',
      })!;
      expect(s.acceptedAssets, ['USDC', 'BLOCK', 'ZEC']);
      expect(s.deliveryRadiusMi, 12);
      expect(s.delivery, true);
      expect(s.location!.lat, closeTo(37.77, 1e-6));
      // BLOCK & ZEC are shielded by nature, and USDC is server-marked private.
      expect(s.isShielded('BLOCK'), true);
      expect(s.isShielded('ZEC'), true);
      expect(s.isShielded('USDC'), true);
      expect(s.isShielded('ETH'), false);
    });

    test('clamps delivery radius to 30mi and tolerates missing fields', () {
      final s = MarketStore.tryParse({
        'name': 'Far Away',
        'deliveryRadiusMi': 999,
      })!;
      expect(s.deliveryRadiusMi, 30);
      expect(s.slug, 'far-away');
      expect(s.acceptedAssets, isEmpty);
      expect(s.location, isNull);
      expect(s.delivery, false);
    });

    test('listFrom drops entries with neither name nor slug', () {
      final list = MarketStore.listFrom({
        'stores': [
          {'name': 'A'},
          {'junk': true},
          {'slug': 'b'},
        ],
      });
      expect(list.length, 2);
    });
  });

  group('haversine + delivery coverage', () {
    test('haversine matches a known distance (SF → LA ≈ 347 mi)', () {
      const sf = GeoPoint(37.7749, -122.4194);
      const la = GeoPoint(34.0522, -118.2437);
      expect(haversineMiles(sf, la), closeTo(347, 8));
    });

    test('a delivery store covers an address within its radius', () {
      final s = MarketStore.tryParse({
        'name': 'Near',
        'delivery': true,
        'deliveryRadiusMi': 10,
        'location': {'lat': 37.7749, 'lng': -122.4194},
      })!;
      // ~2 mi away → covered; ~347 mi away → not.
      expect(s.coversAddress(const GeoPoint(37.80, -122.40)), true);
      expect(s.coversAddress(const GeoPoint(34.0522, -118.2437)), false);
    });

    test('no address → everything is reachable', () {
      final s = MarketStore.tryParse({'name': 'X', 'delivery': true})!;
      expect(s.coversAddress(null), true);
    });

    test('pickup-only store is always reachable; unlocatable delivery is not',
        () {
      final pickup =
          MarketStore.tryParse({'name': 'P', 'pickup': true, 'delivery': false})!;
      expect(pickup.coversAddress(const GeoPoint(0, 0)), true);

      final deliveryNoPin =
          MarketStore.tryParse({'name': 'D', 'delivery': true})!;
      expect(deliveryNoPin.coversAddress(const GeoPoint(0, 0)), false);
    });
  });

  group('cannabis legality gate (fail-closed)', () {
    test('legal states resolve visible, others and null do not', () {
      expect(cannabisVisible('CA'), true);
      expect(cannabisVisible('ca'), true);
      expect(cannabisVisible('TX'), false);
      expect(cannabisVisible(null), false); // location unknown → hidden
    });

    test('a few known legal states are in the set', () {
      for (final s in ['CA', 'NY', 'CO', 'MA', 'DC']) {
        expect(kAdultUseCannabisStates.contains(s), true, reason: s);
      }
    });
  });

  group('coarse state resolution', () {
    test('resolves well-known points to the right state', () {
      expect(usStateForPoint(37.7749, -122.4194), 'CA'); // San Francisco
      expect(usStateForPoint(42.6526, -73.7562), 'NY'); // Albany (clear of NJ)
      expect(usStateForPoint(39.7392, -104.9903), 'CO'); // Denver
      expect(usStateForPoint(30.2672, -97.7431), 'TX'); // Austin
    });

    test('a point outside the US resolves to null', () {
      expect(usStateForPoint(51.5074, -0.1278), isNull); // London
      expect(usStateForPoint(0, 0), isNull);
    });
  });

  group('MarketProduct parsing', () {
    test('reads crypto prices and picks them by symbol', () {
      final p = MarketProduct.tryParse({
        'name': 'Hoodie',
        'prices': {'usdc': 42.5, 'BLOCK': 300},
      })!;
      expect(p.priceIn('USDC'), 42.5);
      expect(p.priceIn('block'), 300);
      expect(p.priceIn('ETH'), isNull);
      expect(p.available, true);
    });
  });
}
