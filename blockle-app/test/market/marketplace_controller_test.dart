import 'dart:convert';

import 'package:blockle_app/controllers/marketplace_controller.dart';
import 'package:blockle_app/models/market.dart';
import 'package:blockle_app/services/marketplace_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Builds a service whose HTTP is a canned responder keyed by path.
MarketplaceService _service({
  required List<dynamic> categories,
  required List<dynamic> stores,
  bool failStores = false,
}) {
  final client = MockClient((req) async {
    if (req.url.path == '/api/market/categories') {
      return http.Response(jsonEncode({'categories': categories}), 200,
          headers: {'content-type': 'application/json'});
    }
    if (req.url.path == '/api/market/stores') {
      if (failStores) return http.Response('boom', 500);
      return http.Response(jsonEncode({'stores': stores}), 200,
          headers: {'content-type': 'application/json'});
    }
    return http.Response('not found', 404);
  });
  return MarketplaceService(base: 'https://blockle.org', client: client);
}

final _cats = [
  'coffee',
  {'slug': 'cannabis', 'name': 'Cannabis'},
];

final _stores = [
  {
    'name': 'Bean There',
    'category': 'coffee',
    'acceptedAssets': ['BLOCK', 'USDC'],
    'delivery': true,
    'deliveryRadiusMi': 10,
    'location': {'lat': 37.78, 'lng': -122.41},
  },
  {
    'name': 'Green Leaf',
    'category': 'cannabis',
    'acceptedAssets': ['ZEC', 'USDC'],
    'delivery': true,
    'deliveryRadiusMi': 8,
    'location': {'lat': 37.77, 'lng': -122.42},
  },
];

void main() {
  test('cannabis category + stores hide when location is denied (fail-closed)',
      () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: _stores),
      locationResolver: () async => null, // denied / unavailable
    );
    await c.init();

    expect(c.locationStatus, LocationStatus.denied);
    expect(c.cannabisAllowed, false);
    // Cannabis category is filtered out of the visible list…
    expect(c.visibleCategories.map((e) => e.slug), ['coffee']);
    // …and the cannabis store never surfaces even though the API returned it.
    expect(c.filteredStores.map((s) => s.name), ['Bean There']);
  });

  test('cannabis shows when the phone resolves to a legal state', () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: _stores),
      locationResolver: () async => const GeoPoint(37.7749, -122.4194), // CA
    );
    await c.init();

    expect(c.locationStatus, LocationStatus.resolved);
    expect(c.resolvedState, 'CA');
    expect(c.cannabisAllowed, true);
    expect(c.visibleCategories.map((e) => e.slug), ['coffee', 'cannabis']);
    expect(c.filteredStores.length, 2);
  });

  test('crypto filter narrows to stores that accept the asset', () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: _stores),
      locationResolver: () async => const GeoPoint(37.7749, -122.4194),
    );
    await c.init();

    c.setCryptoFilter('ZEC');
    expect(c.filteredStores.map((s) => s.name), ['Green Leaf']);

    c.setCryptoFilter('USDC');
    expect(c.filteredStores.map((s) => s.name).toSet(),
        {'Bean There', 'Green Leaf'});

    c.setCryptoFilter(null);
    expect(c.filteredStores.length, 2);
  });

  test('delivery address filters out stores that cannot reach it', () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: _stores),
      locationResolver: () async => const GeoPoint(37.7749, -122.4194),
    );
    await c.init();

    // An address in Los Angeles is outside both SF stores' small radii.
    c.setDeliveryAddress(const GeoPoint(34.0522, -118.2437));
    expect(c.filteredStores, isEmpty);

    // An address right by the SF stores keeps both and sorts by distance.
    c.setDeliveryAddress(const GeoPoint(37.775, -122.418));
    expect(c.filteredStores.length, 2);
  });

  test('empty area (server ok, no stores) is not an error', () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: const []),
      locationResolver: () async => const GeoPoint(37.7749, -122.4194),
    );
    await c.init();

    expect(c.storesFailed, false);
    expect(c.filteredStores, isEmpty);
    expect(c.loadedOnce, true);
  });

  test('server failure is surfaced as storesFailed for the retry UI', () async {
    final c = MarketplaceController(
      service: _service(categories: _cats, stores: _stores, failStores: true),
      locationResolver: () async => const GeoPoint(37.7749, -122.4194),
    );
    await c.init();

    expect(c.storesFailed, true);
    expect(c.filteredStores, isEmpty);
  });
}
