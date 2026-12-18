// Multi-location marketplace tests: per-location row parsing, backward-compat
// with the old single-location shape, per-location coverage, the location
// picker (grouping + nearest-first), the order carrying locationId, and the
// merchant queue's per-location scoping.
import 'dart:convert';

import 'package:blockle_app/controllers/merchant_controller.dart';
import 'package:blockle_app/models/market.dart';
import 'package:blockle_app/models/order.dart';
import 'package:blockle_app/services/order_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('MarketStore per-location parsing', () {
    test('parses locationId + locationLabel (new shape)', () {
      final s = MarketStore.tryParse({
        'slug': 'blue-bottle',
        'name': 'Blue Bottle — Downtown',
        'category': 'coffee',
        'locationId': 'loc_dt',
        'locationLabel': 'Downtown',
        'location': {'lat': 37.78, 'lng': -122.41},
        'deliveryRadiusMi': 5,
        'delivery': true,
      })!;
      expect(s.locationId, 'loc_dt');
      expect(s.locationLabel, 'Downtown');
      expect(s.hasLocation, true);
      expect(s.locationKey, 'loc_dt');
    });

    test('old single-location row (no locationId) is backward-compatible', () {
      final s = MarketStore.tryParse({
        'slug': 'corner-store',
        'name': 'Corner Store',
        'category': 'grocery',
        'location': {'lat': 40.0, 'lng': -74.0},
      })!;
      expect(s.locationId, isNull);
      expect(s.locationLabel, isNull);
      expect(s.hasLocation, false);
      // Falls back to the slug as its only-location key.
      expect(s.locationKey, 'corner-store');
    });

    test('blank location fields degrade to null, never crash', () {
      final s = MarketStore.tryParse({
        'slug': 'x',
        'name': 'X',
        'category': 'c',
        'locationId': '',
        'locationLabel': '   ',
      })!;
      expect(s.locationId, isNull);
      expect(s.locationLabel, isNull);
      expect(s.hasLocation, false);
    });
  });

  group('per-location coverage filter', () {
    // Two branches of the same business; the delivery radius differs so one
    // reaches the address and the other does not.
    final near = MarketStore.tryParse({
      'slug': 'biz',
      'name': 'Biz — Near',
      'locationId': 'near',
      'locationLabel': 'Near',
      'delivery': true,
      'deliveryRadiusMi': 10,
      'location': {'lat': 37.7749, 'lng': -122.4194},
    })!;
    final far = MarketStore.tryParse({
      'slug': 'biz',
      'name': 'Biz — Far',
      'locationId': 'far',
      'locationLabel': 'Far',
      'delivery': true,
      'deliveryRadiusMi': 10,
      'location': {'lat': 34.0522, 'lng': -118.2437}, // ~347 mi away
    })!;

    test('coverage is evaluated per location, keyed by that row', () {
      const addr = GeoPoint(37.80, -122.40); // ~2 mi from the "near" branch
      expect(near.coversAddress(addr), true);
      expect(far.coversAddress(addr), false);
    });
  });

  group('location picker logic (businessLocations + sort)', () {
    final dt = MarketStore.tryParse({
      'slug': 'cafe',
      'name': 'Cafe — Downtown',
      'locationId': 'dt',
      'locationLabel': 'Downtown',
      'location': {'lat': 37.7749, 'lng': -122.4194},
    })!;
    final up = MarketStore.tryParse({
      'slug': 'cafe',
      'name': 'Cafe — Uptown',
      'locationId': 'up',
      'locationLabel': 'Uptown',
      'location': {'lat': 37.80, 'lng': -122.27},
    })!;
    final other = MarketStore.tryParse({
      'slug': 'bakery',
      'name': 'Bakery',
      'locationId': 'b1',
      'location': {'lat': 37.75, 'lng': -122.45},
    })!;

    test('groups only same-slug rows, deduped, nearest-first', () {
      // A delivery pin right next to Downtown.
      const origin = GeoPoint(37.775, -122.418);
      final all = [dt, up, other, dt]; // dt duplicated on purpose
      final locs = businessLocations(all, up, from: origin);
      expect(locs.map((s) => s.locationId), ['dt', 'up']); // nearest-first, deduped
      expect(locs.contains(other), false); // different business excluded
    });

    test('old single-location business yields just itself (no picker)', () {
      final solo = MarketStore.tryParse({
        'slug': 'solo',
        'name': 'Solo Shop',
        'location': {'lat': 1.0, 'lng': 1.0},
      })!;
      final locs = businessLocations([solo, other], solo);
      expect(locs.length, 1);
      expect(locs.first.slug, 'solo');
    });

    test('sortLocationsByDistance is stable and never mutates input', () {
      final input = [up, dt];
      final sorted = sortLocationsByDistance(input, null); // no origin → stable copy
      expect(sorted.map((s) => s.locationId), ['up', 'dt']);
      expect(identical(sorted, input), false);
      // Rows without a pin sink below located ones.
      final noPin = MarketStore.tryParse({'slug': 'cafe', 'name': 'np'})!;
      final withPin = sortLocationsByDistance(
          [noPin, dt], const GeoPoint(37.775, -122.418));
      expect(withPin.first.locationId, 'dt');
      expect(withPin.last.location, isNull);
    });
  });

  group('order carries locationId (POST /api/market/order)', () {
    test('locationId is sent in the body when provided', () async {
      Map<String, dynamic>? sent;
      final client = MockClient((req) async {
        sent = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
            jsonEncode({'orderId': 'o1', 'customerToken': 't1', 'status': 'placed'}),
            200,
            headers: {'content-type': 'application/json'});
      });
      final svc = OrderService(base: 'https://blockle.org', client: client);
      final res = await svc.placeOrder(
        slug: 'cafe',
        locationId: 'dt',
        asset: 'BLOCK',
        fulfilment: Fulfilment.pickup,
        items: const [OrderItem(productRef: 'p1', qty: 1)],
      );
      expect(res.ok, true);
      expect(sent!['slug'], 'cafe');
      expect(sent!['locationId'], 'dt');
    });

    test('locationId is omitted on the old single-location shape', () async {
      Map<String, dynamic>? sent;
      final client = MockClient((req) async {
        sent = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
            jsonEncode({'orderId': 'o2', 'customerToken': 't2', 'status': 'placed'}),
            200,
            headers: {'content-type': 'application/json'});
      });
      final svc = OrderService(base: 'https://blockle.org', client: client);
      await svc.placeOrder(
        slug: 'cafe',
        locationId: null,
        asset: 'BLOCK',
        fulfilment: Fulfilment.pickup,
        items: const [OrderItem(productRef: 'p1', qty: 1)],
      );
      expect(sent!.containsKey('locationId'), false);
    });
  });

  group('merchant queue: token in POST body + per-location scoping', () {
    test('admin token is POSTed in the body, NOT on the query string',
        () async {
      http.Request? seen;
      final client = MockClient((req) async {
        seen = req;
        return http.Response(jsonEncode({'orders': []}), 200,
            headers: {'content-type': 'application/json'});
      });
      final svc = OrderService(base: 'https://blockle.org', client: client);
      final res = await svc.merchantOrders(merchantId: 'm1', token: 'secret-tok');
      expect(res.ok, true);
      // Live server auth is a POST with {merchantId, token} in the body.
      expect(seen!.method, 'POST');
      expect(seen!.url.path, '/api/business/orders');
      final body = jsonDecode(seen!.body) as Map<String, dynamic>;
      expect(body['merchantId'], 'm1');
      expect(body['token'], 'secret-tok');
      // The secret must never appear in the URL.
      expect(seen!.url.toString().contains('secret-tok'), false);
      expect(seen!.url.queryParameters.containsKey('token'), false);
    });

    test('MerchantOrder parses location flat and nested', () {
      final flat = MerchantOrder.tryParse({
        'orderId': 'a',
        'status': 'placed',
        'fulfilment': 'pickup',
        'locationId': 'dt',
        'locationLabel': 'Downtown',
      })!;
      expect(flat.locationId, 'dt');
      expect(flat.locationLabel, 'Downtown');
      expect(flat.hasLocation, true);

      final nested = MerchantOrder.tryParse({
        'orderId': 'b',
        'status': 'placed',
        'fulfilment': 'delivery',
        'location': {'id': 'up', 'label': 'Uptown'},
      })!;
      expect(nested.locationId, 'up');
      expect(nested.locationLabel, 'Uptown');

      final old = MerchantOrder.tryParse({
        'orderId': 'c',
        'status': 'placed',
        'fulfilment': 'pickup',
      })!;
      expect(old.hasLocation, false);
      expect(old.locationKey, '');
    });

    test('controller derives known locations and filters the queue', () {
      final c = MerchantController();
      c.orders = [
        MerchantOrder.tryParse({
          'orderId': 'a',
          'status': 'placed',
          'fulfilment': 'pickup',
          'locationId': 'dt',
          'locationLabel': 'Downtown',
        })!,
        MerchantOrder.tryParse({
          'orderId': 'b',
          'status': 'placed',
          'fulfilment': 'delivery',
          'locationId': 'up',
          'locationLabel': 'Uptown',
        })!,
        MerchantOrder.tryParse({
          'orderId': 'c',
          'status': 'placed',
          'fulfilment': 'pickup',
          'locationId': 'dt',
          'locationLabel': 'Downtown',
        })!,
      ];

      expect(c.knownLocations.map((l) => l.id), ['dt', 'up']);
      expect(c.filteredOrders.length, 3); // no filter → all

      c.setLocationFilter('dt');
      expect(c.filteredOrders.map((o) => o.orderId), ['a', 'c']);

      c.setLocationFilter('up');
      expect(c.filteredOrders.map((o) => o.orderId), ['b']);

      c.setLocationFilter(null);
      expect(c.filteredOrders.length, 3);
    });

    test('an all-old-shape queue exposes no locations (filter stays hidden)',
        () {
      final c = MerchantController();
      c.orders = [
        MerchantOrder.tryParse(
            {'orderId': 'a', 'status': 'placed', 'fulfilment': 'pickup'})!,
      ];
      expect(c.knownLocations, isEmpty);
      expect(c.filteredOrders.length, 1);
    });
  });
}
