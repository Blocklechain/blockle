// controllers/merchant_controller.dart — the "For Business" brain.
//
// Owns the merchant's admin-token session (persisted in the secure store), the
// live order queue, the status-transition calls (409-aware), and the driver
// location-sharing loop. The admin token and per-order driverToken are secrets:
// they live only here and in the secure store, and are NEVER logged.
//
// Location sharing is behind a [LocationSource] seam so the loop is testable
// without a device, and it only runs while an order is out_for_delivery.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/market.dart' show GeoPoint;
import '../models/order.dart';
import '../services/device_location.dart';
import '../services/order_service.dart';
import '../services/order_store.dart';

typedef LocationSource = Future<GeoPoint?> Function();

enum MerchantAuthState { unknown, signedOut, signedIn }

class MerchantController extends ChangeNotifier {
  MerchantController({
    OrderService? service,
    MerchantAuthStore? authStore,
    LocationSource? locationSource,
  })  : _service = service ?? OrderService(),
        _authStore = authStore ?? MerchantAuthStore(),
        _location = locationSource ?? resolveDeviceLocationPrecise;

  final OrderService _service;
  final MerchantAuthStore _authStore;
  final LocationSource _location;

  // ---- auth ----
  MerchantAuthState authState = MerchantAuthState.unknown;
  MerchantAuth? _auth;
  String? get merchantLabel => _auth?.label;
  String? get merchantId => _auth?.merchantId;
  bool get signedIn => authState == MerchantAuthState.signedIn && _auth != null;

  // ---- queue ----
  List<MerchantOrder> orders = const [];
  bool loadingOrders = false;
  String? ordersError;
  bool _loadedOnce = false;
  bool get loadedOnce => _loadedOnce;

  // ---- location scoping (read-only; locations are managed in the web admin) ---
  /// The active location filter (a [MerchantOrder.locationKey]); null = all.
  String? locationFilter;

  /// Distinct locations present in the current queue, in first-seen order.
  /// Orders on the old single-location shape carry no location, so an all-old
  /// queue yields an empty list and the filter UI stays hidden.
  List<MerchantLocation> get knownLocations {
    final seen = <String>{};
    final out = <MerchantLocation>[];
    for (final o in orders) {
      if (!o.hasLocation) continue;
      if (seen.add(o.locationKey)) {
        out.add(MerchantLocation(
          id: o.locationKey,
          label: (o.locationLabel ?? '').isEmpty ? o.locationKey : o.locationLabel!,
        ));
      }
    }
    return out;
  }

  /// The queue after the active location filter. An unknown filter (e.g. a
  /// location that left the queue) falls back to showing everything.
  List<MerchantOrder> get filteredOrders {
    final f = locationFilter;
    if (f == null || f.isEmpty) return orders;
    final narrowed = [for (final o in orders) if (o.locationKey == f) o];
    return narrowed.isEmpty && !knownLocations.any((l) => l.id == f)
        ? orders
        : narrowed;
  }

  /// Set (or clear with null) the location filter.
  void setLocationFilter(String? locationId) {
    final v = (locationId == null || locationId.isEmpty) ? null : locationId;
    if (locationFilter == v) return;
    locationFilter = v;
    _notify();
  }

  // ---- per-order action state ----
  String? busyOrderId; // an order with a status change in flight
  String? actionError;

  // ---- driver sharing ----
  String? sharingOrderId; // the order whose location we are sharing
  bool get isSharing => sharingOrderId != null;
  int shareTicks = 0;
  String? shareError;
  Timer? _shareTimer;
  Duration shareInterval = const Duration(seconds: 5);

  bool _disposed = false;

  /// Restore a persisted session, if any.
  Future<void> restore() async {
    final a = await _authStore.load();
    _auth = a;
    authState =
        a == null ? MerchantAuthState.signedOut : MerchantAuthState.signedIn;
    _notify();
    if (signedIn) await loadOrders();
  }

  /// Sign in with the store's per-merchant admin token. Verifies by attempting
  /// to load the queue — a rejected token does not get persisted.
  Future<bool> signIn({
    required String merchantId,
    required String token,
    String label = '',
  }) async {
    final res = await _service.merchantOrders(
        merchantId: merchantId.trim(), token: token.trim());
    if (!res.ok) {
      actionError = res.message ?? 'Sign-in failed.';
      _notify();
      return false;
    }
    _auth = MerchantAuth(
        merchantId: merchantId.trim(), token: token.trim(), label: label.trim());
    await _authStore.save(_auth!);
    authState = MerchantAuthState.signedIn;
    orders = res.data ?? const [];
    _loadedOnce = true;
    ordersError = null;
    actionError = null;
    _notify();
    return true;
  }

  Future<void> signOut() async {
    _stopSharing();
    await _authStore.clear();
    _auth = null;
    orders = const [];
    locationFilter = null;
    _loadedOnce = false;
    authState = MerchantAuthState.signedOut;
    _notify();
  }

  Future<void> loadOrders() async {
    final a = _auth;
    if (a == null) return;
    loadingOrders = true;
    _notify();
    final res =
        await _service.merchantOrders(merchantId: a.merchantId, token: a.token);
    loadingOrders = false;
    _loadedOnce = true;
    if (res.ok) {
      orders = res.data ?? const [];
      ordersError = null;
    } else {
      ordersError = res.message ?? 'Could not load orders.';
      // A rejected token ends the session so the UI returns to sign-in.
      if (res.status == 401 || res.status == 403) {
        await signOut();
        return;
      }
    }
    _notify();
  }

  MerchantOrder? orderById(String id) {
    for (final o in orders) {
      if (o.orderId == id) return o;
    }
    return null;
  }

  /// Move an order to [status]. Returns true on success. A 409 (illegal
  /// transition) refreshes the queue and surfaces a gentle message rather than
  /// an error wall.
  Future<bool> transition(String orderId, OrderStatus status) async {
    final a = _auth;
    if (a == null) return false;
    busyOrderId = orderId;
    actionError = null;
    _notify();
    final res = await _service.setOrderStatus(
      orderId,
      merchantId: a.merchantId,
      token: a.token,
      status: status,
    );
    busyOrderId = null;
    if (res.ok) {
      actionError = null;
      await loadOrders(); // reflect the authoritative state
      return true;
    }
    if (res.conflict) {
      actionError =
          'That order already moved on. Here is its latest state.';
      await loadOrders();
      _notify();
      return false;
    }
    if (res.status == 401 || res.status == 403) {
      await signOut();
      return false;
    }
    actionError = res.message ?? 'Could not update the order.';
    _notify();
    return false;
  }

  // -------------------------------------------------------------------------
  // Driver location sharing (foreground, store-run delivery only)
  // -------------------------------------------------------------------------

  /// Start sharing this device's location for [order] (must be
  /// out_for_delivery and carry a driverToken). Returns false if it cannot.
  bool startSharing(MerchantOrder order) {
    if (order.status != OrderStatus.outForDelivery) return false;
    final dt = order.driverToken;
    if (dt == null || dt.isEmpty) return false;
    _stopSharing();
    sharingOrderId = order.orderId;
    shareTicks = 0;
    shareError = null;
    _notify();
    _shareTimer = Timer.periodic(shareInterval, (_) => shareOnce(order, dt));
    shareOnce(order, dt); // push one immediately
    return true;
  }

  void stopSharing() => _stopSharing(notify: true);

  void _stopSharing({bool notify = false}) {
    _shareTimer?.cancel();
    _shareTimer = null;
    sharingOrderId = null;
    if (notify) _notify();
  }

  /// One location read + POST. Public for testing. A failed read/post is
  /// recorded and skipped — the next tick tries again.
  Future<void> shareOnce(MerchantOrder order, String driverToken) async {
    if (_disposed) return;
    final p = await _location();
    if (_disposed) return;
    if (p == null) {
      shareError = 'Location unavailable — check location permission.';
      _notify();
      return;
    }
    final res = await _service.postDriverLocation(
      order.orderId,
      driverToken: driverToken,
      point: p,
    );
    if (_disposed) return;
    if (res.ok) {
      shareTicks++;
      shareError = null;
    } else {
      shareError = res.message ?? 'Could not share location.';
      // If the order is no longer out for delivery, stop sharing.
      if (res.conflict) _stopSharing();
    }
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _shareTimer?.cancel();
    _service.dispose();
    super.dispose();
  }
}
