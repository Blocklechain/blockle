// models/market.dart — the Marketplace domain, kept PURE so it is unit-testable
// with no Flutter bindings: the API parsing, the haversine coverage filter, the
// coarse lat/lng → US-state resolver, and the cannabis legality gate all live
// here as plain Dart.
//
// The screens/controller consume these; latlong2 / flutter_map / geolocator are
// only imported at the UI edges, never here.
library;

import 'dart:math' as math;

/// A bare geographic point. The model deliberately does not depend on
/// latlong2 — the UI converts to `LatLng` when it draws the map.
class GeoPoint {
  final double lat;
  final double lng;
  const GeoPoint(this.lat, this.lng);

  static GeoPoint? tryParse(dynamic v) {
    if (v is! Map) return null;
    final lat = _d(v['lat'] ?? v['latitude']);
    final lng = _d(v['lng'] ?? v['lon'] ?? v['long'] ?? v['longitude']);
    if (lat == null || lng == null) return null;
    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return GeoPoint(lat, lng);
  }
}

double? _d(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  return double.tryParse(v.toString());
}

bool _b(dynamic v, {bool orElse = false}) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.toLowerCase().trim();
    if (s == 'true' || s == 'yes' || s == '1') return true;
    if (s == 'false' || s == 'no' || s == '0') return false;
  }
  return orElse;
}

String _s(dynamic v) => v == null ? '' : v.toString();

List<String> _symList(dynamic v) {
  if (v is! List) return const [];
  final out = <String>[];
  for (final e in v) {
    final s = _s(e).trim().toUpperCase();
    if (s.isNotEmpty && !out.contains(s)) out.add(s);
  }
  return out;
}

/// Great-circle distance in miles between two points.
double haversineMiles(GeoPoint a, GeoPoint b) {
  const earthMi = 3958.7613; // mean Earth radius, miles
  final dLat = _rad(b.lat - a.lat);
  final dLng = _rad(b.lng - a.lng);
  final la1 = _rad(a.lat);
  final la2 = _rad(b.lat);
  final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(la1) * math.cos(la2) * math.sin(dLng / 2) * math.sin(dLng / 2);
  return earthMi * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
}

double _rad(double deg) => deg * math.pi / 180.0;

// ===========================================================================
// Category
// ===========================================================================

/// One browsable storefront category. The server owns the list; cannabis is
/// just one of several, and is flagged [ageRestricted] either by an explicit
/// server field or by a slug/name match (so an older server still gates it).
class MarketCategory {
  final String slug;
  final String name;
  final String? description;

  /// A hint for a leading glyph. Optional; the UI falls back to a default.
  final String? icon;

  /// True when the category is age/jurisdiction restricted (cannabis). It is
  /// only SHOWN where [cannabisVisible] (or the server) allows it.
  final bool ageRestricted;

  const MarketCategory({
    required this.slug,
    required this.name,
    this.description,
    this.icon,
    this.ageRestricted = false,
  });

  bool get isCannabis => _looksCannabis(slug) || _looksCannabis(name);

  /// Parses an element that may be a bare string or an object. Returns null
  /// only when there is not even a usable slug/name.
  static MarketCategory? tryParse(dynamic v) {
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return null;
      final cann = _looksCannabis(s);
      return MarketCategory(
        slug: _slugify(s),
        name: _titleize(s),
        ageRestricted: cann,
      );
    }
    if (v is Map) {
      final slugRaw = _s(v['slug'] ?? v['id'] ?? v['key']).trim();
      final nameRaw = _s(v['name'] ?? v['title'] ?? v['label']).trim();
      final slug = slugRaw.isNotEmpty ? _slugify(slugRaw) : _slugify(nameRaw);
      final name = nameRaw.isNotEmpty ? nameRaw : _titleize(slugRaw);
      if (slug.isEmpty && name.isEmpty) return null;
      final restricted = _b(v['ageRestricted'] ?? v['restricted'] ?? v['ageGated']) ||
          _looksCannabis(slug) ||
          _looksCannabis(name);
      return MarketCategory(
        slug: slug.isEmpty ? _slugify(name) : slug,
        name: name.isEmpty ? _titleize(slug) : name,
        description: (v['description'] ?? v['desc'])?.toString(),
        icon: (v['icon'] ?? v['glyph'])?.toString(),
        ageRestricted: restricted,
      );
    }
    return null;
  }

  static List<MarketCategory> listFrom(dynamic json) {
    final list = json is Map ? json['categories'] : json;
    if (list is! List) return const [];
    final out = <MarketCategory>[];
    final seen = <String>{};
    for (final e in list) {
      final c = tryParse(e);
      if (c == null || c.slug.isEmpty) continue;
      if (seen.add(c.slug)) out.add(c);
    }
    return out;
  }
}

bool _looksCannabis(String s) {
  final t = s.toLowerCase();
  return t.contains('cannabis') ||
      t.contains('dispensar') ||
      t.contains('marijuana') ||
      t.contains('weed') ||
      t == 'thc' ||
      t.contains('cbd-thc');
}

String _slugify(String s) => s
    .toLowerCase()
    .trim()
    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-+|-+$'), '');

String _titleize(String s) {
  final cleaned = s.replaceAll(RegExp(r'[-_]+'), ' ').trim();
  if (cleaned.isEmpty) return '';
  return cleaned
      .split(RegExp(r'\s+'))
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
}

// ===========================================================================
// Product
// ===========================================================================

/// A product in a store catalog. The directory API's store shape does not yet
/// define a catalog, so this is parsed defensively from a `products` array if a
/// store carries one, and the store detail degrades to a friendly "no catalog
/// yet" state otherwise.
class MarketProduct {
  final String id;
  final String name;
  final String? description;

  /// Crypto prices as SYMBOL → amount (e.g. {'USDC': 12.5, 'BLOCK': 300}).
  final Map<String, double> prices;

  final bool available;

  const MarketProduct({
    required this.id,
    required this.name,
    this.description,
    this.prices = const {},
    this.available = true,
  });

  /// The price in [symbol], or null when the catalog does not quote it.
  double? priceIn(String symbol) => prices[symbol.toUpperCase()];

  static MarketProduct? tryParse(dynamic v) {
    if (v is! Map) return null;
    final name = _s(v['name'] ?? v['title']).trim();
    if (name.isEmpty) return null;
    final prices = <String, double>{};
    final p = v['prices'] ?? v['cryptoPrices'] ?? v['price'];
    if (p is Map) {
      p.forEach((k, val) {
        final d = _d(val);
        if (d != null) prices[_s(k).toUpperCase()] = d;
      });
    }
    return MarketProduct(
      id: _s(v['id'] ?? v['sku'] ?? name),
      name: name,
      description: (v['description'] ?? v['desc'])?.toString(),
      prices: prices,
      available: _b(v['available'] ?? v['inStock'], orElse: true),
    );
  }
}

// ===========================================================================
// Store
// ===========================================================================

/// Assets that are shielded / private by nature. Membership earns the store a
/// "Private" badge beside the asset. A server may also mark extra assets
/// private per store (see [shieldedAssets]); the two are unioned.
const Set<String> kShieldedSymbols = {'ZKAS', 'ZEC', 'BLOCK'};

class MarketStore {
  final String slug;
  final String name;
  final String category;

  /// The published LOCATION this row represents. The directory now returns ONE
  /// row per location, so a business with several branches appears as several
  /// [MarketStore] rows that share a [slug] but differ in [locationId].
  ///
  /// Both are null on the OLD single-location shape (a server that has not yet
  /// shipped per-location rows): such a row is treated as one implicit location
  /// keyed by its [slug]. Never crash on a missing field.
  final String? locationId;

  /// A human label for this location (e.g. "Downtown"). Null when the server
  /// does not name the location. The [name] may already fold this in as
  /// "<store> — <locationLabel>"; [locationLabel] is the bare label.
  final String? locationLabel;

  final List<String> acceptedAssets;
  final List<String> shieldedAssets;
  final GeoPoint? location;

  /// Delivery radius in miles, clamped to [0, 30].
  final double deliveryRadiusMi;
  final bool delivery;
  final bool pickup;
  final String? storeUrl;
  final String? city;
  final String? state;
  final List<MarketProduct> products;

  const MarketStore({
    required this.slug,
    required this.name,
    required this.category,
    this.locationId,
    this.locationLabel,
    this.acceptedAssets = const [],
    this.shieldedAssets = const [],
    this.location,
    this.deliveryRadiusMi = 0,
    this.delivery = false,
    this.pickup = false,
    this.storeUrl,
    this.city,
    this.state,
    this.products = const [],
  });

  /// True when the server tagged this row with a concrete location id (the new
  /// per-location shape). False for an old single-location row.
  bool get hasLocation => (locationId ?? '').isNotEmpty;

  /// A stable key for THIS location: the server's [locationId] when present,
  /// else the [slug] (the old single-location row is its own only location).
  String get locationKey => hasLocation ? locationId! : slug;

  /// True when [symbol] should carry the private/shielded badge for this store.
  bool isShielded(String symbol) {
    final s = symbol.toUpperCase();
    return kShieldedSymbols.contains(s) || shieldedAssets.contains(s);
  }

  bool acceptsAsset(String symbol) =>
      acceptedAssets.contains(symbol.toUpperCase());

  /// Distance from [from] to this store, or null when the store has no pin.
  double? distanceMiFrom(GeoPoint? from) {
    if (from == null || location == null) return null;
    return haversineMiles(location!, from);
  }

  /// Whether this store can serve [addr]:
  ///  • pickup-only stores (no delivery) are always considered reachable — the
  ///    resident goes to them;
  ///  • a delivery store reaches [addr] when it is within its radius.
  /// With no address set, everything is reachable (no filtering yet).
  bool coversAddress(GeoPoint? addr) {
    if (addr == null) return true;
    if (!delivery) return true; // pickup — the customer travels
    if (location == null) return false; // delivery but unlocatable → can't confirm
    return haversineMiles(location!, addr) <= deliveryRadiusMi;
  }

  static MarketStore? tryParse(dynamic v) {
    if (v is! Map) return null;
    final name = _s(v['name'] ?? v['title']).trim();
    final slug = _s(v['slug'] ?? v['id']).trim();
    if (name.isEmpty && slug.isEmpty) return null;
    final rawRadius = _d(v['deliveryRadiusMi'] ?? v['radiusMi'] ?? v['radius']) ?? 0;
    final products = <MarketProduct>[];
    if (v['products'] is List) {
      for (final p in v['products'] as List) {
        final mp = MarketProduct.tryParse(p);
        if (mp != null) products.add(mp);
      }
    }
    final locId = _s(v['locationId'] ?? v['locId']).trim();
    final locLabel = _s(v['locationLabel'] ?? v['locLabel']).trim();
    return MarketStore(
      slug: slug.isEmpty ? _slugify(name) : slug,
      name: name.isEmpty ? _titleize(slug) : name,
      locationId: locId.isEmpty ? null : locId,
      locationLabel: locLabel.isEmpty ? null : locLabel,
      category: _s(v['category'] ?? v['categorySlug']).trim(),
      acceptedAssets: _symList(v['acceptedAssets'] ?? v['assets'] ?? v['accepts']),
      shieldedAssets: _symList(v['shieldedAssets'] ?? v['privateAssets']),
      location: GeoPoint.tryParse(v['location'] ?? v['geo'] ?? v['coords']),
      deliveryRadiusMi: rawRadius.isNaN ? 0 : rawRadius.clamp(0.0, 30.0),
      delivery: _b(v['delivery']),
      pickup: _b(v['pickup']),
      storeUrl: (v['storeUrl'] ?? v['url'] ?? v['website'])?.toString(),
      city: (v['city'])?.toString(),
      state: (v['state'])?.toString(),
      products: products,
    );
  }

  static List<MarketStore> listFrom(dynamic json) {
    final list = json is Map ? json['stores'] : json;
    if (list is! List) return const [];
    final out = <MarketStore>[];
    for (final e in list) {
      final s = tryParse(e);
      if (s != null) out.add(s);
    }
    return out;
  }
}

// ===========================================================================
// Multi-location helpers (PURE) — one business can now publish several location
// rows that share a [MarketStore.slug]. These let a browse list treat each
// location as its own listing while the store detail groups siblings so the
// user can pick which location to order from.
// ===========================================================================

/// All rows that belong to the SAME business as [store] — matched by [slug]
/// (case-insensitive) — including [store] itself. Deduped by [locationKey] so a
/// row that appears twice collapses to one. Sorted nearest-first from [from]
/// when given (rows without a pin sink to the end); otherwise insertion order.
///
/// On the old single-location shape every slug is its own business, so this
/// returns just [store] and the detail screen shows no location picker.
List<MarketStore> businessLocations(
  List<MarketStore> all,
  MarketStore store, {
  GeoPoint? from,
}) {
  final slug = store.slug.toLowerCase();
  final seen = <String>{};
  final rows = <MarketStore>[];
  // Ensure the tapped row is represented even if it is not in [all].
  for (final s in [store, ...all]) {
    if (s.slug.toLowerCase() != slug) continue;
    if (seen.add(s.locationKey)) rows.add(s);
  }
  return sortLocationsByDistance(rows, from);
}

/// Returns [rows] sorted nearest-first from [from]. Rows without a pin keep a
/// stable position after the located ones. With [from] null, order is
/// preserved (a stable copy). Never mutates the input.
List<MarketStore> sortLocationsByDistance(
    List<MarketStore> rows, GeoPoint? from) {
  final copy = List<MarketStore>.of(rows);
  if (from == null) return copy;
  // Decorate-sort for stability: keep original index to break ties.
  final indexed = [
    for (var i = 0; i < copy.length; i++) (i, copy[i]),
  ];
  indexed.sort((a, b) {
    final da = a.$2.distanceMiFrom(from);
    final db = b.$2.distanceMiFrom(from);
    if (da == null && db == null) return a.$1.compareTo(b.$1);
    if (da == null) return 1;
    if (db == null) return -1;
    final c = da.compareTo(db);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  return [for (final e in indexed) e.$2];
}

// ===========================================================================
// Cannabis legality gate (device-state driven, fail-closed)
// ===========================================================================

/// US states + DC where adult-use (recreational) cannabis is legal.
///
/// This is deliberately a CONFIG-like constant, not a hard rule baked into
/// logic: the authoritative check is SERVER-SIDE (the directory API is also
/// passed the resolved state and enforces it). This list only decides whether
/// the app bothers to SHOW the cannabis category; an out-of-date entry can at
/// most show an empty category, never sell anything. Conservative as of 2025.
const Set<String> kAdultUseCannabisStates = {
  'AK', 'AZ', 'CA', 'CO', 'CT', 'DE', 'IL', 'ME', 'MD', 'MA', 'MI', 'MN',
  'MO', 'MT', 'NV', 'NJ', 'NM', 'NY', 'OH', 'OR', 'RI', 'VT', 'VA', 'WA',
  'DC',
};

/// The cannabis category is visible only when the phone resolves to one of the
/// legal states. Unknown / unavailable / denied location → false (fail-closed).
bool cannabisVisible(String? resolvedStateCode) {
  if (resolvedStateCode == null) return false;
  return kAdultUseCannabisStates.contains(resolvedStateCode.toUpperCase());
}

/// Coarse bounding box for a US state (minLat, maxLat, minLng, maxLng).
class _Bbox {
  final double minLat, maxLat, minLng, maxLng;
  const _Bbox(this.minLat, this.maxLat, this.minLng, this.maxLng);
  bool contains(double lat, double lng) =>
      lat >= minLat && lat <= maxLat && lng >= minLng && lng <= maxLng;
  double get area => (maxLat - minLat) * (maxLng - minLng);
}

/// Approximate state bounding boxes. Coarse ON PURPOSE — we only need a
/// jurisdiction, and boxes overlap, so [usStateForPoint] picks the SMALLEST box
/// that contains the point to break ties. No external geocoder is used (privacy
/// + offline), matching the app's no-Google-SDK stance.
const Map<String, _Bbox> _stateBoxes = {
  'AL': _Bbox(30.1, 35.0, -88.5, -84.9),
  'AK': _Bbox(51.0, 71.5, -179.9, -129.0),
  'AZ': _Bbox(31.3, 37.0, -114.8, -109.0),
  'AR': _Bbox(33.0, 36.5, -94.6, -89.6),
  'CA': _Bbox(32.5, 42.0, -124.5, -114.1),
  'CO': _Bbox(37.0, 41.0, -109.1, -102.0),
  'CT': _Bbox(40.9, 42.1, -73.8, -71.8),
  'DE': _Bbox(38.4, 39.9, -75.8, -75.0),
  'DC': _Bbox(38.79, 39.0, -77.12, -76.9),
  'FL': _Bbox(24.4, 31.0, -87.6, -80.0),
  'GA': _Bbox(30.3, 35.0, -85.6, -80.8),
  'HI': _Bbox(18.9, 22.3, -160.3, -154.8),
  'ID': _Bbox(42.0, 49.0, -117.3, -111.0),
  'IL': _Bbox(36.9, 42.5, -91.5, -87.0),
  'IN': _Bbox(37.8, 41.8, -88.1, -84.8),
  'IA': _Bbox(40.4, 43.5, -96.6, -90.1),
  'KS': _Bbox(37.0, 40.0, -102.1, -94.6),
  'KY': _Bbox(36.5, 39.2, -89.6, -81.9),
  'LA': _Bbox(28.9, 33.0, -94.0, -88.8),
  'ME': _Bbox(43.0, 47.5, -71.1, -66.9),
  'MD': _Bbox(37.9, 39.73, -79.5, -75.0),
  'MA': _Bbox(41.2, 42.9, -73.5, -69.9),
  'MI': _Bbox(41.7, 48.3, -90.4, -82.4),
  'MN': _Bbox(43.5, 49.4, -97.2, -89.5),
  'MS': _Bbox(30.1, 35.0, -91.7, -88.1),
  'MO': _Bbox(36.0, 40.6, -95.8, -89.1),
  'MT': _Bbox(44.4, 49.0, -116.1, -104.0),
  'NE': _Bbox(40.0, 43.0, -104.1, -95.3),
  'NV': _Bbox(35.0, 42.0, -120.0, -114.0),
  'NH': _Bbox(42.7, 45.3, -72.6, -70.6),
  'NJ': _Bbox(38.9, 41.4, -75.6, -73.9),
  'NM': _Bbox(31.3, 37.0, -109.1, -103.0),
  'NY': _Bbox(40.5, 45.0, -79.8, -71.8),
  'NC': _Bbox(33.8, 36.6, -84.4, -75.4),
  'ND': _Bbox(45.9, 49.0, -104.1, -96.5),
  'OH': _Bbox(38.4, 42.0, -84.9, -80.5),
  'OK': _Bbox(33.6, 37.0, -103.0, -94.4),
  'OR': _Bbox(42.0, 46.3, -124.6, -116.4),
  'PA': _Bbox(39.7, 42.3, -80.6, -74.7),
  'RI': _Bbox(41.1, 42.1, -71.9, -71.1),
  'SC': _Bbox(32.0, 35.3, -83.4, -78.5),
  'SD': _Bbox(42.5, 45.95, -104.1, -96.4),
  'TN': _Bbox(35.0, 36.7, -90.4, -81.6),
  'TX': _Bbox(25.8, 36.5, -106.7, -93.5),
  'UT': _Bbox(37.0, 42.0, -114.1, -109.0),
  'VT': _Bbox(42.7, 45.1, -73.5, -71.5),
  'VA': _Bbox(36.5, 39.5, -83.7, -75.2),
  'WA': _Bbox(45.5, 49.0, -124.8, -116.9),
  'WV': _Bbox(37.1, 40.7, -82.7, -77.7),
  'WI': _Bbox(42.4, 47.1, -92.9, -86.8),
  'WY': _Bbox(41.0, 45.0, -111.1, -104.0),
};

/// Coarsely resolve a point to a US state code, or null when it lands in no US
/// state box (e.g. outside the country). Ties (overlapping boxes) resolve to
/// the smallest-area box, which is the better guess for a specific point.
String? usStateForPoint(double lat, double lng) {
  String? best;
  double bestArea = double.infinity;
  _stateBoxes.forEach((code, box) {
    if (box.contains(lat, lng) && box.area < bestArea) {
      best = code;
      bestArea = box.area;
    }
  });
  return best;
}
