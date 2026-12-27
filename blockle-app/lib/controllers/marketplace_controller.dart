// controllers/marketplace_controller.dart — the Marketplace's brain.
//
// Owns: the live category/store lists, the loading & error flags, the active
// category + accepted-crypto filters, the resolved US state (for the cannabis
// gate), and the resident's delivery pin. Pulls from [MarketplaceService] and
// re-pulls on refresh so new business sign-ups appear with no app release.
//
// The device-location step is behind a [LocationResolver] seam so the gate
// logic is unit-testable without a device: tests inject a fixed point (or a
// null to simulate denied/unavailable) and assert the cannabis category hides
// fail-closed.
library;

import 'package:flutter/foundation.dart';

import '../models/market.dart';
import '../services/device_location.dart';
import '../services/marketplace_service.dart';

/// Resolves the device's coarse position, or null when location is
/// unavailable / denied / off. Injected so the controller is testable.
typedef LocationResolver = Future<GeoPoint?> Function();

enum LocationStatus { unknown, resolving, resolved, denied, unavailable }

class MarketplaceController extends ChangeNotifier {
  MarketplaceController({
    MarketplaceService? service,
    LocationResolver? locationResolver,
  })  : _service = service ?? MarketplaceService(),
        _resolve = locationResolver ?? resolveDeviceLocation;

  final MarketplaceService _service;
  final LocationResolver _resolve;

  // ---- data ----
  List<MarketCategory> _categories = const [];
  List<MarketStore> _stores = const [];
  List<MarketCategory> get categories => _categories;

  // ---- flags ----
  bool _loadedOnce = false;
  bool get loadedOnce => _loadedOnce;
  bool loadingCategories = false;
  bool loadingStores = false;
  bool get loading => loadingCategories || loadingStores;

  /// True when the last stores fetch could not reach the server (as opposed to
  /// reaching it and getting an empty area). Drives error-vs-empty UI.
  bool storesFailed = false;

  // ---- filters ----
  String? selectedCategorySlug; // null → all
  String? cryptoFilter; // null → any accepted asset

  // ---- location / cannabis gate ----
  LocationStatus locationStatus = LocationStatus.unknown;
  String? resolvedState;
  GeoPoint? devicePoint;

  // ---- delivery address (the resident's pin) ----
  GeoPoint? deliveryAddress;
  String deliveryLabel = '';

  bool get cannabisAllowed => cannabisVisible(resolvedState);

  /// Categories to show. Cannabis-flagged ones appear only where the gate is
  /// open; everything else always shows.
  List<MarketCategory> get visibleCategories => _categories
      .where((c) => !(c.isCannabis || c.ageRestricted) || cannabisAllowed)
      .toList();

  /// The active category object, if any (and still visible).
  MarketCategory? get activeCategory {
    if (selectedCategorySlug == null) return null;
    for (final c in visibleCategories) {
      if (c.slug == selectedCategorySlug) return c;
    }
    return null;
  }

  /// Stores after the client-side crypto filter and delivery-coverage filter,
  /// sorted by distance from the delivery pin when one is set. (The server is
  /// also asked to filter; this makes the result correct even if it does not.)
  List<MarketStore> get filteredStores {
    final crypto = cryptoFilter?.toUpperCase();
    final out = _stores.where((s) {
      // Never surface cannabis stores when the gate is closed, even if the
      // server returned some.
      final cann = _looksCannabisCategory(s.category);
      if (cann && !cannabisAllowed) return false;
      if (crypto != null && crypto.isNotEmpty && !s.acceptsAsset(crypto)) {
        return false;
      }
      if (!s.coversAddress(deliveryAddress)) return false;
      return true;
    }).toList();

    if (deliveryAddress != null) {
      out.sort((a, b) {
        final da = a.distanceMiFrom(deliveryAddress);
        final db = b.distanceMiFrom(deliveryAddress);
        if (da == null && db == null) return 0;
        if (da == null) return 1;
        if (db == null) return -1;
        return da.compareTo(db);
      });
    }
    return out;
  }

  bool _looksCannabisCategory(String cat) {
    final t = cat.toLowerCase();
    return t.contains('cannabis') ||
        t.contains('dispensar') ||
        t.contains('marijuana') ||
        t.contains('weed');
  }

  /// First load: resolve location (for the gate), then categories + stores.
  Future<void> init() async {
    if (_loadedOnce) return;
    await ensureLocation();
    await Future.wait([loadCategories(), loadStores()]);
    _loadedOnce = true;
    notifyListeners();
  }

  /// Resolve the device's coarse location once, fail-closed. Safe to call
  /// repeatedly — it only re-runs while still unknown.
  Future<void> ensureLocation() async {
    if (locationStatus == LocationStatus.resolving) return;
    if (locationStatus == LocationStatus.resolved ||
        locationStatus == LocationStatus.denied) {
      return;
    }
    locationStatus = LocationStatus.resolving;
    notifyListeners();
    try {
      final p = await _resolve();
      if (p == null) {
        // Denied / off / unavailable — gate stays closed.
        locationStatus = LocationStatus.denied;
        resolvedState = null;
      } else {
        devicePoint = p;
        resolvedState = usStateForPoint(p.lat, p.lng);
        locationStatus = LocationStatus.resolved;
      }
    } catch (_) {
      locationStatus = LocationStatus.unavailable;
      resolvedState = null;
    }
    // If the active category was cannabis and the gate is now closed, drop it.
    if (!cannabisAllowed &&
        activeCategory == null &&
        selectedCategorySlug != null) {
      selectedCategorySlug = null;
    }
    notifyListeners();
  }

  Future<void> loadCategories() async {
    loadingCategories = true;
    notifyListeners();
    final res = await _service.categories();
    if (res.ok) _categories = res.data;
    loadingCategories = false;
    notifyListeners();
  }

  Future<void> loadStores() async {
    loadingStores = true;
    notifyListeners();
    // Never ask the server for cannabis stores when the gate is closed.
    final cat = selectedCategorySlug;
    final askCat = (cat != null &&
            !(_looksCannabisCategory(cat) && !cannabisAllowed))
        ? cat
        : null;
    final res = await _service.stores(
      category: askCat,
      state: resolvedState,
      crypto: cryptoFilter,
      lat: deliveryAddress?.lat ?? devicePoint?.lat,
      lng: deliveryAddress?.lng ?? devicePoint?.lng,
    );
    storesFailed = !res.ok;
    if (res.ok) _stores = res.data;
    loadingStores = false;
    notifyListeners();
  }

  /// Pull-to-refresh: re-resolve nothing, just re-pull the live directory.
  Future<void> refresh() async {
    await Future.wait([loadCategories(), loadStores()]);
  }

  void setCategory(String? slug) {
    if (selectedCategorySlug == slug) return;
    selectedCategorySlug = slug;
    notifyListeners();
    loadStores();
  }

  void setCryptoFilter(String? symbol) {
    final v = (symbol == null || symbol.isEmpty) ? null : symbol.toUpperCase();
    if (cryptoFilter == v) return;
    cryptoFilter = v;
    notifyListeners();
    loadStores();
  }

  /// Set the resident's delivery pin (and a human label for it). Passing null
  /// clears it (shows everything again).
  void setDeliveryAddress(GeoPoint? point, {String label = ''}) {
    deliveryAddress = point;
    deliveryLabel = label;
    notifyListeners();
    loadStores();
  }

  /// Use the device's coarse location as the delivery pin. Returns true on
  /// success. Also refreshes the resolved state (so the gate can open if the
  /// user just granted permission).
  Future<bool> useDeviceLocationForAddress() async {
    try {
      final p = await _resolve();
      if (p == null) {
        if (locationStatus != LocationStatus.resolved) {
          locationStatus = LocationStatus.denied;
        }
        notifyListeners();
        return false;
      }
      devicePoint = p;
      resolvedState = usStateForPoint(p.lat, p.lng);
      locationStatus = LocationStatus.resolved;
      setDeliveryAddress(p, label: 'My current location');
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }
}
