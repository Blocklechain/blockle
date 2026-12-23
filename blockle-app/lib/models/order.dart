// models/order.dart — the in-app ORDER domain, kept PURE (no Flutter bindings)
// so the status-timeline logic, the pay-instruction mapping, the response
// parsing and the driver/dropoff map fit are all unit-testable without a device.
//
// The server order API is the source of truth for amounts and status; this file
// only MODELS what it returns and derives presentation state (which timeline
// stage is current, whether to keep polling, where to pay). It never computes a
// price — `amountAsset` / `amountBaseUnits` arrive server-resolved.
//
// Shapes mirror blockle.org's live API (see market_ops section of AGENTS.md):
//   POST /api/market/order         → PlacedOrder
//   GET  /api/market/order/<id>    → OrderView  (customer-facing)
//   GET  /api/business/orders      → MerchantOrder  (merchant/driver view)
library;

import 'market.dart' show GeoPoint;

double? _d(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  return double.tryParse(v.toString());
}

int? _i(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse(v.toString());
}

String _s(dynamic v) => v == null ? '' : v.toString();

// ===========================================================================
// Fulfilment
// ===========================================================================

enum Fulfilment { delivery, pickup }

Fulfilment fulfilmentFrom(dynamic v, {Fulfilment orElse = Fulfilment.delivery}) {
  final s = _s(v).toLowerCase().trim();
  if (s == 'pickup' || s == 'pick-up' || s == 'collection') return Fulfilment.pickup;
  if (s == 'delivery' || s == 'deliver') return Fulfilment.delivery;
  return orElse;
}

String fulfilmentWire(Fulfilment f) =>
    f == Fulfilment.pickup ? 'pickup' : 'delivery';

// ===========================================================================
// Status
// ===========================================================================

/// The order lifecycle. `unknown` is a forward-compatible catch-all so a server
/// that adds a status never crashes the app — it just shows the raw label.
enum OrderStatus {
  placed,
  accepted,
  preparing,
  outForDelivery,
  readyForPickup,
  delivered,
  pickedUp,
  cancelled,
  refunded,
  unknown,
}

OrderStatus orderStatusFrom(dynamic v) {
  switch (_s(v).toLowerCase().trim()) {
    case 'placed':
      return OrderStatus.placed;
    case 'accepted':
      return OrderStatus.accepted;
    case 'preparing':
      return OrderStatus.preparing;
    case 'out_for_delivery':
    case 'out-for-delivery':
    case 'outfordelivery':
      return OrderStatus.outForDelivery;
    case 'ready_for_pickup':
    case 'ready-for-pickup':
    case 'readyforpickup':
      return OrderStatus.readyForPickup;
    case 'delivered':
      return OrderStatus.delivered;
    case 'picked_up':
    case 'picked-up':
    case 'pickedup':
      return OrderStatus.pickedUp;
    case 'cancelled':
    case 'canceled':
      return OrderStatus.cancelled;
    case 'refunded':
      return OrderStatus.refunded;
    default:
      return OrderStatus.unknown;
  }
}

/// The wire string the server expects on a status transition.
String orderStatusWire(OrderStatus s) => switch (s) {
      OrderStatus.placed => 'placed',
      OrderStatus.accepted => 'accepted',
      OrderStatus.preparing => 'preparing',
      OrderStatus.outForDelivery => 'out_for_delivery',
      OrderStatus.readyForPickup => 'ready_for_pickup',
      OrderStatus.delivered => 'delivered',
      OrderStatus.pickedUp => 'picked_up',
      OrderStatus.cancelled => 'cancelled',
      OrderStatus.refunded => 'refunded',
      OrderStatus.unknown => 'unknown',
    };

/// A short human label for a status (for badges / timelines).
String orderStatusLabel(OrderStatus s) => switch (s) {
      OrderStatus.placed => 'Order placed',
      OrderStatus.accepted => 'Accepted',
      OrderStatus.preparing => 'Preparing',
      OrderStatus.outForDelivery => 'Out for delivery',
      OrderStatus.readyForPickup => 'Ready for pickup',
      OrderStatus.delivered => 'Delivered',
      OrderStatus.pickedUp => 'Picked up',
      OrderStatus.cancelled => 'Cancelled',
      OrderStatus.refunded => 'Refunded',
      OrderStatus.unknown => 'Updating…',
    };

/// Terminal states: nothing more happens, so the tracker STOPS polling.
bool isTerminalStatus(OrderStatus s) =>
    s == OrderStatus.delivered ||
    s == OrderStatus.pickedUp ||
    s == OrderStatus.cancelled ||
    s == OrderStatus.refunded;

/// A cancelled / refunded order is "ended badly" — the timeline renders it as a
/// stopped state rather than a completed journey.
bool isAbortedStatus(OrderStatus s) =>
    s == OrderStatus.cancelled || s == OrderStatus.refunded;

/// True only while a driver's live location is meaningful to the customer.
bool showsDriver(OrderStatus s) => s == OrderStatus.outForDelivery;

// ===========================================================================
// Status timeline
// ===========================================================================

/// One stage's place in the timeline relative to the order's current status.
enum StageState { done, current, upcoming }

class OrderStage {
  final OrderStatus status;
  final StageState state;
  const OrderStage(this.status, this.state);
}

/// The ordered happy-path stages for a fulfilment type. Terminal "bad" states
/// (cancelled / refunded) are not in the ladder — they replace the timeline.
List<OrderStatus> happyPath(Fulfilment f) => f == Fulfilment.pickup
    ? const [
        OrderStatus.placed,
        OrderStatus.accepted,
        OrderStatus.preparing,
        OrderStatus.readyForPickup,
        OrderStatus.pickedUp,
      ]
    : const [
        OrderStatus.placed,
        OrderStatus.accepted,
        OrderStatus.preparing,
        OrderStatus.outForDelivery,
        OrderStatus.delivered,
      ];

/// Builds the timeline for [current] on [fulfilment]: every stage up to and
/// including the current one is `done`/`current`, the rest `upcoming`. An
/// unknown or aborted status leaves the ladder all-upcoming (the caller shows
/// the aborted banner instead).
List<OrderStage> buildTimeline(Fulfilment fulfilment, OrderStatus current) {
  final path = happyPath(fulfilment);
  final idx = path.indexOf(current);
  return [
    for (var i = 0; i < path.length; i++)
      OrderStage(
        path[i],
        idx < 0
            ? StageState.upcoming
            : i < idx
                ? StageState.done
                : i == idx
                    ? StageState.current
                    : StageState.upcoming,
      ),
  ];
}

// ===========================================================================
// Pay block + the Pay-flow instruction mapping
// ===========================================================================

/// The server-resolved payment instruction attached to a placed order. Amounts
/// are authoritative (resolved server-side); the app never prices anything.
class OrderPay {
  final String asset; // ticker: BLOCK / ETH / SOL / USDC / USDT / …
  final String amountAsset; // human-decimal amount in [asset] (as sent by server)
  final int? amountBaseUnits; // base units, when the server provides them
  final String address; // the merchant's receiving address for [asset]
  final double? subtotalUsd;
  final int? feeBps;

  const OrderPay({
    required this.asset,
    required this.amountAsset,
    required this.address,
    this.amountBaseUnits,
    this.subtotalUsd,
    this.feeBps,
  });

  static OrderPay? tryParse(dynamic v) {
    if (v is! Map) return null;
    final asset = _s(v['asset']).trim().toUpperCase();
    final address = _s(v['address']).trim();
    if (asset.isEmpty || address.isEmpty) return null;
    // amountAsset may arrive as a number or a string; keep it as a clean
    // human-decimal string either way (never reformat the value).
    final rawAmt = v['amountAsset'];
    final amountAsset = rawAmt == null ? '' : _s(rawAmt).trim();
    return OrderPay(
      asset: asset,
      amountAsset: amountAsset,
      amountBaseUnits: _i(v['amountBaseUnits']),
      address: address,
      subtotalUsd: _d(v['subtotalUsd']),
      feeBps: _i(v['feeBps']),
    );
  }
}

/// Asset ticker → the wallet chain id its native coin lives on. Only the assets
/// the app can hand to the Blockle Pay/Send flow as a NATIVE-coin request are
/// mapped; a token (USDC/USDT) has no single chain and no contract in the order
/// payload, so it is left unmapped and the UI shows a copy-and-pay instruction.
const Map<String, String> kOrderPayNativeChain = {
  'BLOCK': 'block',
  'ETH': 'ethereum',
  'SOL': 'solana',
  'KAS': 'kaspa',
  'ZKAS': 'zkas',
  'ZEC': 'zcash',
  'BTC': 'bitcoin',
};

/// A resolved, display-ready payment instruction for an order. [routable] is
/// true when the asset maps to a native coin we can pre-fill into the existing
/// Blockle Pay path; false for tokens we can only instruct manually.
class OrderPayInstruction {
  final String asset;
  final String amount; // human-decimal string ('' when open)
  final String address;
  final String? chain; // wallet chain id, null when not auto-routable
  const OrderPayInstruction({
    required this.asset,
    required this.amount,
    required this.address,
    required this.chain,
  });

  bool get routable => chain != null && chain!.isNotEmpty;
  bool get hasAmount => amount.isNotEmpty && (double.tryParse(amount) ?? 0) > 0;
}

/// Maps an [OrderPay] to a Blockle Pay/Send instruction. PURE — no network, no
/// chain registry — so it is fully unit-testable.
OrderPayInstruction orderPayInstruction(OrderPay pay) {
  final sym = pay.asset.toUpperCase();
  return OrderPayInstruction(
    asset: sym,
    amount: pay.amountAsset,
    address: pay.address,
    chain: kOrderPayNativeChain[sym],
  );
}

// ===========================================================================
// Items / dropoff
// ===========================================================================

class OrderItem {
  final String productRef;
  final int qty;
  final String? name;
  const OrderItem({required this.productRef, required this.qty, this.name});

  Map<String, dynamic> toWire() => {'productRef': productRef, 'qty': qty};

  static OrderItem? tryParse(dynamic v) {
    if (v is! Map) return null;
    final ref = _s(v['productRef'] ?? v['ref'] ?? v['id'] ?? v['sku']).trim();
    final qty = _i(v['qty'] ?? v['quantity']) ?? 0;
    if (ref.isEmpty || qty <= 0) return null;
    return OrderItem(
      productRef: ref,
      qty: qty,
      name: (v['name'] ?? v['title'])?.toString(),
    );
  }

  static List<OrderItem> listFrom(dynamic v) {
    if (v is! List) return const [];
    final out = <OrderItem>[];
    for (final e in v) {
      final it = tryParse(e);
      if (it != null) out.add(it);
    }
    return out;
  }
}

/// The customer's delivery destination, required for delivery orders.
class OrderCustomer {
  final String label;
  final String address;
  final GeoPoint? point;
  const OrderCustomer({
    required this.label,
    this.address = '',
    this.point,
  });

  Map<String, dynamic> toWire() => {
        'label': label,
        if (address.isNotEmpty) 'address': address,
        if (point != null) 'lat': point!.lat,
        if (point != null) 'lng': point!.lng,
      };
}

class DriverLocation {
  final GeoPoint point;
  final int? updatedAt;
  const DriverLocation({required this.point, this.updatedAt});

  static DriverLocation? tryParse(dynamic v) {
    if (v is! Map) return null;
    final p = GeoPoint.tryParse(v);
    if (p == null) return null;
    return DriverLocation(point: p, updatedAt: _i(v['updatedAt'] ?? v['ts']));
  }
}

// ===========================================================================
// PlacedOrder — POST /api/market/order response
// ===========================================================================

class PlacedOrder {
  final String orderId;
  final String customerToken;
  final OrderStatus status;
  final String? trackUrl;
  final OrderPay? pay;
  final String? paymentCapture;

  const PlacedOrder({
    required this.orderId,
    required this.customerToken,
    required this.status,
    this.trackUrl,
    this.pay,
    this.paymentCapture,
  });

  bool get paymentComingSoon =>
      (paymentCapture ?? '').toLowerCase().contains('coming');

  static PlacedOrder? tryParse(dynamic v) {
    if (v is! Map) return null;
    final id = _s(v['orderId'] ?? v['id']).trim();
    final token = _s(v['customerToken'] ?? v['token']).trim();
    if (id.isEmpty || token.isEmpty) return null;
    return PlacedOrder(
      orderId: id,
      customerToken: token,
      status: orderStatusFrom(v['status']),
      trackUrl: (v['trackUrl'] ?? v['track'])?.toString(),
      pay: OrderPay.tryParse(v['pay']),
      paymentCapture: (v['paymentCapture'])?.toString(),
    );
  }
}

// ===========================================================================
// OrderView — GET /api/market/order/<id> (customer-facing)
// ===========================================================================

class OrderView {
  final OrderStatus status;
  final Fulfilment fulfilment;
  final String asset;
  final String amountAsset;
  final int? amountBaseUnits;
  final String? payAddress;
  final double? subtotalUsd;
  final int? createdAt;
  final int? updatedAt;

  /// Present ONLY while status == out_for_delivery.
  final DriverLocation? driver;

  /// Present only with the customer token: the delivery destination.
  final GeoPoint? dropoff;
  final List<OrderItem> items;

  const OrderView({
    required this.status,
    required this.fulfilment,
    required this.asset,
    required this.amountAsset,
    this.amountBaseUnits,
    this.payAddress,
    this.subtotalUsd,
    this.createdAt,
    this.updatedAt,
    this.driver,
    this.dropoff,
    this.items = const [],
  });

  bool get isTerminal => isTerminalStatus(status);
  bool get isAborted => isAbortedStatus(status);

  /// The pay block, reconstructed for the Pay-flow mapping (so the tracker can
  /// re-offer payment if it was skipped on the Next Steps screen).
  OrderPay? get pay => (payAddress == null || payAddress!.isEmpty)
      ? null
      : OrderPay(
          asset: asset,
          amountAsset: amountAsset,
          amountBaseUnits: amountBaseUnits,
          address: payAddress!,
          subtotalUsd: subtotalUsd,
        );

  static OrderView? tryParse(dynamic v) {
    if (v is! Map) return null;
    final status = orderStatusFrom(v['status']);
    // A payload with no recognisable status and no asset is not an order.
    if (status == OrderStatus.unknown &&
        _s(v['asset']).isEmpty &&
        v['fulfilment'] == null) {
      return null;
    }
    // Driver is only trusted while out_for_delivery (the server also gates it).
    final driver = status == OrderStatus.outForDelivery
        ? DriverLocation.tryParse(v['driver'])
        : null;
    GeoPoint? dropoff;
    final cust = v['customer'];
    if (cust is Map) {
      dropoff = GeoPoint.tryParse(cust['dropoff'] ?? cust['point'] ?? cust);
    }
    return OrderView(
      status: status,
      fulfilment: fulfilmentFrom(v['fulfilment']),
      asset: _s(v['asset']).trim().toUpperCase(),
      amountAsset: v['amountAsset'] == null ? '' : _s(v['amountAsset']).trim(),
      amountBaseUnits: _i(v['amountBaseUnits']),
      payAddress: (v['payAddress'] ?? v['address'])?.toString(),
      subtotalUsd: _d(v['subtotalUsd']),
      createdAt: _i(v['createdAt']),
      updatedAt: _i(v['updatedAt']),
      driver: driver,
      dropoff: dropoff,
      items: OrderItem.listFrom(v['items']),
    );
  }
}

// ===========================================================================
// MerchantOrder — GET /api/business/orders (merchant + driver view)
// ===========================================================================

class MerchantOrder {
  final String orderId;
  final OrderStatus status;
  final Fulfilment fulfilment;
  final String asset;
  final String amountAsset;
  final double? subtotalUsd;
  final int? createdAt;
  final int? updatedAt;

  /// Which published location this order is for. Both null on the old
  /// single-location shape (an order from a server that does not yet scope by
  /// location) — such an order simply shows no location chip.
  final String? locationId;
  final String? locationLabel;

  /// The per-order secret the merchant hands to their own driver to share
  /// location while out_for_delivery. Sensitive — never logged.
  final String? driverToken;

  /// The private delivery destination (merchant-only).
  final GeoPoint? dropoff;
  final String? customerLabel;
  final List<OrderItem> items;

  const MerchantOrder({
    required this.orderId,
    required this.status,
    required this.fulfilment,
    required this.asset,
    required this.amountAsset,
    this.subtotalUsd,
    this.createdAt,
    this.updatedAt,
    this.locationId,
    this.locationLabel,
    this.driverToken,
    this.dropoff,
    this.customerLabel,
    this.items = const [],
  });

  bool get hasLocation => (locationId ?? '').isNotEmpty;

  /// A stable key for this order's location: the [locationId] when present,
  /// else '' (one implicit location on the old shape).
  String get locationKey => locationId ?? '';

  /// The legal NEXT status(es) the merchant can move this order to, given its
  /// fulfilment. The server enforces this too (and may 409); this drives which
  /// buttons we even show.
  List<OrderStatus> get nextStatuses {
    switch (status) {
      case OrderStatus.placed:
        return const [OrderStatus.accepted, OrderStatus.cancelled];
      case OrderStatus.accepted:
        return const [OrderStatus.preparing, OrderStatus.cancelled];
      case OrderStatus.preparing:
        return [
          fulfilment == Fulfilment.pickup
              ? OrderStatus.readyForPickup
              : OrderStatus.outForDelivery,
          OrderStatus.cancelled,
        ];
      case OrderStatus.outForDelivery:
        return const [OrderStatus.delivered];
      case OrderStatus.readyForPickup:
        return const [OrderStatus.pickedUp];
      default:
        return const [];
    }
  }

  static MerchantOrder? tryParse(dynamic v) {
    if (v is! Map) return null;
    final id = _s(v['orderId'] ?? v['id']).trim();
    if (id.isEmpty) return null;
    GeoPoint? dropoff;
    String? custLabel;
    final cust = v['customer'];
    if (cust is Map) {
      dropoff = GeoPoint.tryParse(cust['dropoff'] ?? cust['point'] ?? cust);
      custLabel = (cust['label'] ?? cust['name'])?.toString();
    }
    dropoff ??= GeoPoint.tryParse(v['dropoff']);
    // Location may arrive flat (locationId/locationLabel) or nested under a
    // `location` object. Tolerate both and a total absence.
    var locId = _s(v['locationId'] ?? v['locId']).trim();
    var locLabel = _s(v['locationLabel'] ?? v['locLabel']).trim();
    final locObj = v['location'];
    if (locObj is Map) {
      if (locId.isEmpty) locId = _s(locObj['id'] ?? locObj['locationId']).trim();
      if (locLabel.isEmpty) {
        locLabel = _s(locObj['label'] ?? locObj['name']).trim();
      }
    }
    return MerchantOrder(
      orderId: id,
      status: orderStatusFrom(v['status']),
      fulfilment: fulfilmentFrom(v['fulfilment']),
      asset: _s(v['asset']).trim().toUpperCase(),
      amountAsset: v['amountAsset'] == null ? '' : _s(v['amountAsset']).trim(),
      subtotalUsd: _d(v['subtotalUsd']),
      createdAt: _i(v['createdAt']),
      updatedAt: _i(v['updatedAt']),
      locationId: locId.isEmpty ? null : locId,
      locationLabel: locLabel.isEmpty ? null : locLabel,
      driverToken: (v['driverToken'])?.toString(),
      dropoff: dropoff,
      customerLabel: custLabel,
      items: OrderItem.listFrom(v['items']),
    );
  }

  static List<MerchantOrder> listFrom(dynamic json) {
    final list = json is Map ? (json['orders'] ?? json['queue']) : json;
    if (list is! List) return const [];
    final out = <MerchantOrder>[];
    for (final e in list) {
      final o = tryParse(e);
      if (o != null) out.add(o);
    }
    return out;
  }
}

/// A merchant location the queue can be scoped by. Managed in the web
/// /business admin — the app only READs/filters by it.
class MerchantLocation {
  final String id;
  final String label;
  const MerchantLocation({required this.id, required this.label});

  @override
  bool operator ==(Object other) =>
      other is MerchantLocation && other.id == id && other.label == label;

  @override
  int get hashCode => Object.hash(id, label);
}

// ===========================================================================
// Map fit (driver + dropoff) — coverage/geometry helpers, PURE
// ===========================================================================

/// A center + zoom that frames all [points] (e.g. the driver and the dropoff)
/// on an OSM map. Coarse on purpose — the live map re-centers as the driver
/// moves; this just gives a sane initial frame. Empty input → the US center.
class MapFit {
  final GeoPoint center;
  final double zoom;
  const MapFit(this.center, this.zoom);
}

MapFit fitPoints(List<GeoPoint> points) {
  if (points.isEmpty) return const MapFit(GeoPoint(39.5, -98.35), 4);
  if (points.length == 1) return MapFit(points.first, 14);
  var minLat = points.first.lat, maxLat = points.first.lat;
  var minLng = points.first.lng, maxLng = points.first.lng;
  for (final p in points) {
    if (p.lat < minLat) minLat = p.lat;
    if (p.lat > maxLat) maxLat = p.lat;
    if (p.lng < minLng) minLng = p.lng;
    if (p.lng > maxLng) maxLng = p.lng;
  }
  final center = GeoPoint((minLat + maxLat) / 2, (minLng + maxLng) / 2);
  final span = ((maxLat - minLat).abs() > (maxLng - minLng).abs())
      ? (maxLat - minLat).abs()
      : (maxLng - minLng).abs();
  // Coarse span → zoom ladder. Tighter spans zoom in more.
  final double zoom;
  if (span < 0.01) {
    zoom = 15;
  } else if (span < 0.05) {
    zoom = 13;
  } else if (span < 0.15) {
    zoom = 12;
  } else if (span < 0.5) {
    zoom = 10;
  } else if (span < 2) {
    zoom = 8;
  } else {
    zoom = 5;
  }
  return MapFit(center, zoom);
}
