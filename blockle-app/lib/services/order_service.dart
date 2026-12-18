// services/order_service.dart — the read/write client for the LIVE Blockle
// order API at blockle.org. Customer endpoints place and track an order;
// merchant endpoints (token-gated by the store's admin token) run the queue and
// post driver locations.
//
// Every call is defensive: a network error, a non-2xx, bad JSON or missing
// fields degrade to a typed failure rather than throwing, so every surface can
// render its empty / retry / conflict state. A 409 (illegal status transition)
// is surfaced DISTINCTLY so the merchant UI can reconcile gracefully instead of
// showing a generic error.
//
// SECRETS: the merchant admin token and a per-order driverToken are passed in
// request bodies/queries but are NEVER written to logs by this client.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/market.dart' show GeoPoint;
import '../models/order.dart';

/// A typed outcome. [ok] distinguishes success from failure; [status] carries
/// the HTTP code when there was one (so callers can treat 409 specially), and
/// [conflict] is a convenience for the legal-transition case.
class OrderResult<T> {
  final bool ok;
  final T? data;
  final int? status;
  final String? message;

  const OrderResult.ok(this.data, {this.status = 200})
      : ok = true,
        message = null;
  const OrderResult.fail(this.message, {this.status})
      : ok = false,
        data = null;

  bool get conflict => status == 409;
  bool get notFound => status == 404;
}

class OrderService {
  OrderService({String? base, http.Client? client})
      : base = (base ?? defaultBase).replaceFirst(RegExp(r'/+$'), ''),
        _http = client ?? http.Client();

  static const defaultBase = 'https://blockle.org';

  final String base;
  final http.Client _http;

  Duration timeout = const Duration(seconds: 12);

  Uri _uri(String path, [Map<String, String>? query]) => Uri.parse('$base$path')
      .replace(queryParameters: (query == null || query.isEmpty) ? null : query);

  Future<dynamic> _decode(http.Response r) async {
    if (r.body.isEmpty) return null;
    try {
      return jsonDecode(r.body);
    } catch (_) {
      return null;
    }
  }

  // -------------------------------------------------------------------------
  // CUSTOMER
  // -------------------------------------------------------------------------

  /// POST /api/market/order — place an order. [customer] is required for
  /// delivery. Amounts are server-resolved; we never send a price.
  Future<OrderResult<PlacedOrder>> placeOrder({
    required String slug,
    required String asset,
    required Fulfilment fulfilment,
    required List<OrderItem> items,
    OrderCustomer? customer,
    String? locationId,
  }) async {
    if (slug.trim().isEmpty) {
      return const OrderResult.fail('Missing store.');
    }
    if (items.isEmpty) {
      return const OrderResult.fail('Your cart is empty.');
    }
    if (fulfilment == Fulfilment.delivery && customer == null) {
      return const OrderResult.fail('A delivery address is required.');
    }
    final loc = locationId?.trim() ?? '';
    final body = <String, dynamic>{
      'slug': slug,
      // Which published location this order is for (new multi-location API).
      // Omitted on the old single-location shape so the server picks the one.
      if (loc.isNotEmpty) 'locationId': loc,
      'asset': asset.toUpperCase(),
      'fulfilment': fulfilmentWire(fulfilment),
      'items': [for (final it in items) it.toWire()],
      if (customer != null) 'customer': customer.toWire(),
    };
    try {
      final r = await _http
          .post(
            _uri('/api/market/order'),
            headers: const {
              'content-type': 'application/json',
              'accept': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
      final json = await _decode(r);
      if (r.statusCode < 200 || r.statusCode >= 300) {
        return OrderResult.fail(_serverMessage(json) ?? 'Order failed.',
            status: r.statusCode);
      }
      final placed = PlacedOrder.tryParse(json);
      if (placed == null) {
        return OrderResult.fail('The server returned an unreadable order.',
            status: r.statusCode);
      }
      return OrderResult.ok(placed, status: r.statusCode);
    } on TimeoutException {
      return const OrderResult.fail('The order timed out. Try again.');
    } catch (_) {
      return const OrderResult.fail('Could not reach the order service.');
    }
  }

  /// GET /api/market/order/<id>?token=<customerToken> — the customer tracker.
  Future<OrderResult<OrderView>> getOrder(String orderId, String token) async {
    if (orderId.trim().isEmpty || token.trim().isEmpty) {
      return const OrderResult.fail('Missing order id or token.');
    }
    try {
      final r = await _http.get(
        _uri('/api/market/order/${Uri.encodeComponent(orderId)}',
            {'token': token}),
        headers: const {'accept': 'application/json'},
      ).timeout(timeout);
      final json = await _decode(r);
      if (r.statusCode < 200 || r.statusCode >= 300) {
        return OrderResult.fail(_serverMessage(json) ?? 'Could not load order.',
            status: r.statusCode);
      }
      final view = OrderView.tryParse(json);
      if (view == null) {
        return OrderResult.fail('Unreadable order.', status: r.statusCode);
      }
      return OrderResult.ok(view, status: r.statusCode);
    } on TimeoutException {
      return const OrderResult.fail('Timed out loading the order.');
    } catch (_) {
      return const OrderResult.fail('Could not reach the order service.');
    }
  }

  // -------------------------------------------------------------------------
  // MERCHANT (token-gated by the per-merchant admin token)
  // -------------------------------------------------------------------------

  /// POST /api/business/orders — the merchant's queue.
  ///
  /// The admin token is sent in the POST BODY (never on the query string), so
  /// the secret never lands in a URL, a server access log or a proxy cache. The
  /// live server removed the old GET query-auth path (it 404s); auth is a POST
  /// with {merchantId, token} in the body, matching the other merchant
  /// endpoints (status / driver-location).
  Future<OrderResult<List<MerchantOrder>>> merchantOrders({
    required String merchantId,
    required String token,
  }) async {
    if (merchantId.trim().isEmpty || token.trim().isEmpty) {
      return const OrderResult.fail('Sign in to load your orders.');
    }
    try {
      final r = await _http.post(
        _uri('/api/business/orders'),
        headers: const {
          'content-type': 'application/json',
          'accept': 'application/json',
        },
        body: jsonEncode({
          'merchantId': merchantId.trim(),
          'token': token.trim(),
        }),
      ).timeout(timeout);
      final json = await _decode(r);
      if (r.statusCode == 401 || r.statusCode == 403) {
        return OrderResult.fail('That admin token was rejected.',
            status: r.statusCode);
      }
      if (r.statusCode < 200 || r.statusCode >= 300) {
        return OrderResult.fail(
            _serverMessage(json) ?? 'Could not load orders.',
            status: r.statusCode);
      }
      return OrderResult.ok(MerchantOrder.listFrom(json), status: r.statusCode);
    } on TimeoutException {
      return const OrderResult.fail('Timed out loading orders.');
    } catch (_) {
      return const OrderResult.fail('Could not reach the order service.');
    }
  }

  /// POST /api/business/order/<id>/status — move an order along. The server is
  /// authoritative about legal transitions; a 409 is surfaced as [conflict].
  Future<OrderResult<OrderStatus>> setOrderStatus(
    String orderId, {
    required String merchantId,
    required String token,
    required OrderStatus status,
  }) async {
    if (orderId.trim().isEmpty) {
      return const OrderResult.fail('Missing order id.');
    }
    try {
      final r = await _http
          .post(
            _uri('/api/business/order/${Uri.encodeComponent(orderId)}/status'),
            headers: const {
              'content-type': 'application/json',
              'accept': 'application/json',
            },
            body: jsonEncode({
              'merchantId': merchantId,
              'token': token,
              'status': orderStatusWire(status),
            }),
          )
          .timeout(timeout);
      final json = await _decode(r);
      if (r.statusCode == 409) {
        return OrderResult.fail(
            _serverMessage(json) ??
                'That status change is no longer allowed — refresh the order.',
            status: 409);
      }
      if (r.statusCode == 401 || r.statusCode == 403) {
        return OrderResult.fail('Your session was rejected. Sign in again.',
            status: r.statusCode);
      }
      if (r.statusCode < 200 || r.statusCode >= 300) {
        return OrderResult.fail(
            _serverMessage(json) ?? 'Could not update the order.',
            status: r.statusCode);
      }
      // Prefer the server's echoed status; fall back to the requested one.
      final echoed = json is Map ? orderStatusFrom(json['status']) : status;
      return OrderResult.ok(
          echoed == OrderStatus.unknown ? status : echoed,
          status: r.statusCode);
    } on TimeoutException {
      return const OrderResult.fail('Timed out updating the order.');
    } catch (_) {
      return const OrderResult.fail('Could not reach the order service.');
    }
  }

  /// POST /api/business/order/<id>/driver-location — the driver's live pin.
  /// Only valid while out_for_delivery; the server enforces that.
  Future<OrderResult<void>> postDriverLocation(
    String orderId, {
    required String driverToken,
    required GeoPoint point,
  }) async {
    if (orderId.trim().isEmpty || driverToken.trim().isEmpty) {
      return const OrderResult.fail('Missing order or driver token.');
    }
    try {
      final r = await _http
          .post(
            _uri('/api/business/order/${Uri.encodeComponent(orderId)}/driver-location'),
            headers: const {
              'content-type': 'application/json',
              'accept': 'application/json',
            },
            body: jsonEncode({
              'driverToken': driverToken,
              'lat': point.lat,
              'lng': point.lng,
            }),
          )
          .timeout(timeout);
      if (r.statusCode == 409) {
        return const OrderResult.fail(
            'This order is no longer out for delivery.',
            status: 409);
      }
      if (r.statusCode < 200 || r.statusCode >= 300) {
        return OrderResult.fail('Could not share location.',
            status: r.statusCode);
      }
      return const OrderResult.ok(null);
    } on TimeoutException {
      return const OrderResult.fail('Location update timed out.');
    } catch (_) {
      return const OrderResult.fail('Could not reach the order service.');
    }
  }

  String? _serverMessage(dynamic json) {
    if (json is Map) {
      final m = json['error'] ?? json['message'] ?? json['reason'];
      if (m is String && m.trim().isNotEmpty) return m.trim();
    }
    return null;
  }

  void dispose() => _http.close();
}
