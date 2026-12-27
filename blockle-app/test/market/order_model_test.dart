import 'package:blockle_app/models/market.dart' show GeoPoint;
import 'package:blockle_app/models/order.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('status + fulfilment parsing', () {
    test('known status strings map, unknown is forward-compatible', () {
      expect(orderStatusFrom('placed'), OrderStatus.placed);
      expect(orderStatusFrom('out_for_delivery'), OrderStatus.outForDelivery);
      expect(orderStatusFrom('ready_for_pickup'), OrderStatus.readyForPickup);
      expect(orderStatusFrom('picked_up'), OrderStatus.pickedUp);
      expect(orderStatusFrom('REFUNDED'), OrderStatus.refunded);
      expect(orderStatusFrom('something-new'), OrderStatus.unknown);
    });

    test('wire round-trips', () {
      for (final s in OrderStatus.values) {
        if (s == OrderStatus.unknown) continue;
        expect(orderStatusFrom(orderStatusWire(s)), s);
      }
    });

    test('fulfilment defaults to delivery on junk', () {
      expect(fulfilmentFrom('pickup'), Fulfilment.pickup);
      expect(fulfilmentFrom('delivery'), Fulfilment.delivery);
      expect(fulfilmentFrom('???'), Fulfilment.delivery);
    });

    test('terminal + aborted classification', () {
      expect(isTerminalStatus(OrderStatus.delivered), true);
      expect(isTerminalStatus(OrderStatus.pickedUp), true);
      expect(isTerminalStatus(OrderStatus.cancelled), true);
      expect(isTerminalStatus(OrderStatus.refunded), true);
      expect(isTerminalStatus(OrderStatus.preparing), false);
      expect(isAbortedStatus(OrderStatus.cancelled), true);
      expect(isAbortedStatus(OrderStatus.delivered), false);
      expect(showsDriver(OrderStatus.outForDelivery), true);
      expect(showsDriver(OrderStatus.preparing), false);
    });
  });

  group('PlacedOrder parsing', () {
    test('parses a full POST response', () {
      final p = PlacedOrder.tryParse({
        'ok': true,
        'orderId': 'ord_123',
        'customerToken': 'tok_abc',
        'status': 'placed',
        'trackUrl': 'https://blockle.org/t/ord_123',
        'pay': {
          'asset': 'block',
          'amountAsset': '12.5',
          'amountBaseUnits': 1250000000,
          'address': 'block1q..dest',
          'subtotalUsd': 9.9,
          'feeBps': 30,
        },
        'paymentCapture': 'coming-soon',
      });
      expect(p, isNotNull);
      expect(p!.orderId, 'ord_123');
      expect(p.customerToken, 'tok_abc');
      expect(p.status, OrderStatus.placed);
      expect(p.pay!.asset, 'BLOCK');
      expect(p.pay!.amountAsset, '12.5');
      expect(p.pay!.amountBaseUnits, 1250000000);
      expect(p.paymentComingSoon, true);
    });

    test('rejects a response missing id or token', () {
      expect(PlacedOrder.tryParse({'orderId': 'x'}), isNull);
      expect(PlacedOrder.tryParse({'customerToken': 'x'}), isNull);
      expect(PlacedOrder.tryParse('nope'), isNull);
    });

    test('amountAsset given as a number becomes a clean string', () {
      final p = PlacedOrder.tryParse({
        'orderId': 'o',
        'customerToken': 't',
        'status': 'placed',
        'pay': {'asset': 'ETH', 'amountAsset': 0.25, 'address': '0xabc'},
      });
      expect(p!.pay!.amountAsset, '0.25');
    });
  });

  group('OrderView parsing', () {
    test('driver is ignored unless out_for_delivery', () {
      final preparing = OrderView.tryParse({
        'status': 'preparing',
        'fulfilment': 'delivery',
        'asset': 'BLOCK',
        'amountAsset': '5',
        'driver': {'lat': 1.0, 'lng': 2.0},
      });
      expect(preparing!.driver, isNull);

      final ofd = OrderView.tryParse({
        'status': 'out_for_delivery',
        'fulfilment': 'delivery',
        'asset': 'BLOCK',
        'amountAsset': '5',
        'driver': {'lat': 1.0, 'lng': 2.0, 'updatedAt': 99},
      });
      expect(ofd!.driver, isNotNull);
      expect(ofd.driver!.point.lat, 1.0);
      expect(ofd.driver!.updatedAt, 99);
    });

    test('dropoff + items parse from the customer-token view', () {
      final v = OrderView.tryParse({
        'status': 'accepted',
        'fulfilment': 'delivery',
        'asset': 'USDC',
        'amountAsset': '20',
        'payAddress': 'block1dest',
        'customer': {
          'dropoff': {'lat': 37.7, 'lng': -122.4}
        },
        'items': [
          {'productRef': 'sku-1', 'qty': 2, 'name': 'Latte'},
          {'productRef': 'sku-2', 'qty': 0}, // dropped: qty <= 0
          {'qty': 3}, // dropped: no ref
        ],
      });
      expect(v!.dropoff!.lat, 37.7);
      expect(v.items.length, 1);
      expect(v.items.first.productRef, 'sku-1');
      expect(v.pay!.address, 'block1dest');
    });
  });

  group('MerchantOrder parsing + transitions', () {
    MerchantOrder parse(String status, Fulfilment f) => MerchantOrder.tryParse({
          'orderId': 'o1',
          'status': status,
          'fulfilment': f == Fulfilment.pickup ? 'pickup' : 'delivery',
          'asset': 'BLOCK',
          'amountAsset': '3',
          'driverToken': 'drv_secret',
          'customer': {
            'label': 'Jane',
            'dropoff': {'lat': 1.0, 'lng': 1.0}
          },
          'items': [
            {'productRef': 'p', 'qty': 1}
          ],
        })!;

    test('carries the driver token + private dropoff', () {
      final o = parse('out_for_delivery', Fulfilment.delivery);
      expect(o.driverToken, 'drv_secret');
      expect(o.dropoff!.lat, 1.0);
      expect(o.customerLabel, 'Jane');
    });

    test('legal next statuses depend on status + fulfilment', () {
      expect(parse('placed', Fulfilment.delivery).nextStatuses,
          [OrderStatus.accepted, OrderStatus.cancelled]);
      expect(parse('preparing', Fulfilment.delivery).nextStatuses,
          [OrderStatus.outForDelivery, OrderStatus.cancelled]);
      expect(parse('preparing', Fulfilment.pickup).nextStatuses,
          [OrderStatus.readyForPickup, OrderStatus.cancelled]);
      expect(parse('out_for_delivery', Fulfilment.delivery).nextStatuses,
          [OrderStatus.delivered]);
      expect(parse('ready_for_pickup', Fulfilment.pickup).nextStatuses,
          [OrderStatus.pickedUp]);
      expect(parse('delivered', Fulfilment.delivery).nextStatuses, isEmpty);
    });

    test('listFrom reads both orders and queue keys', () {
      expect(MerchantOrder.listFrom({'orders': [
        {'orderId': 'a', 'status': 'placed', 'fulfilment': 'pickup'}
      ]}).length, 1);
      expect(MerchantOrder.listFrom({'queue': [
        {'orderId': 'b', 'status': 'placed', 'fulfilment': 'pickup'}
      ]}).length, 1);
    });
  });

  group('pay-instruction mapping', () {
    test('BLOCK is routable to the block chain as a native request', () {
      final inst = orderPayInstruction(const OrderPay(
          asset: 'BLOCK', amountAsset: '12.5', address: 'block1dest'));
      expect(inst.routable, true);
      expect(inst.chain, 'block');
      expect(inst.hasAmount, true);
      expect(inst.amount, '12.5');
    });

    test('ETH + SOL map to native chains', () {
      expect(
          orderPayInstruction(const OrderPay(
                  asset: 'ETH', amountAsset: '1', address: '0x'))
              .chain,
          'ethereum');
      expect(
          orderPayInstruction(const OrderPay(
                  asset: 'SOL', amountAsset: '1', address: 'Sol'))
              .chain,
          'solana');
    });

    test('a token (USDC) is NOT auto-routable (no chain/contract in payload)',
        () {
      final inst = orderPayInstruction(const OrderPay(
          asset: 'USDC', amountAsset: '20', address: '0xdest'));
      expect(inst.routable, false);
      expect(inst.chain, isNull);
      // Still carries the instruction so the UI can show copy-and-pay.
      expect(inst.address, '0xdest');
      expect(inst.hasAmount, true);
    });

    test('open (zero / empty) amount is not treated as payable amount', () {
      final a = orderPayInstruction(
          const OrderPay(asset: 'BLOCK', amountAsset: '', address: 'b'));
      final b = orderPayInstruction(
          const OrderPay(asset: 'BLOCK', amountAsset: '0', address: 'b'));
      expect(a.hasAmount, false);
      expect(b.hasAmount, false);
    });
  });

  group('fitPoints (map coverage)', () {
    test('empty → US center at country zoom', () {
      final f = fitPoints(const []);
      expect(f.center.lat, 39.5);
      expect(f.center.lng, -98.35);
      expect(f.zoom, 4);
    });

    test('single point frames tightly on it', () {
      final f = fitPoints(const [GeoPoint(37.0, -122.0)]);
      expect(f.center.lat, 37.0);
      expect(f.center.lng, -122.0);
      expect(f.zoom, 14);
    });

    test('two points center on their midpoint', () {
      final f = fitPoints(
          const [GeoPoint(37.0, -122.0), GeoPoint(37.1, -122.2)]);
      expect(f.center.lat, closeTo(37.05, 1e-9));
      expect(f.center.lng, closeTo(-122.1, 1e-9));
      // A modest span yields a neighbourhood-level (not country-level) zoom.
      expect(f.zoom, inInclusiveRange(8, 15));
    });
  });
}
