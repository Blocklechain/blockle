import 'dart:convert';

import 'package:blockle_app/controllers/order_tracker_controller.dart';
import 'package:blockle_app/models/order.dart';
import 'package:blockle_app/services/order_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A canned order endpoint whose status/body can be swapped between polls, and
/// which can be flipped to fail to exercise the transient-error path.
class _Fake {
  Map<String, dynamic> body = {
    'status': 'preparing',
    'fulfilment': 'delivery',
    'asset': 'BLOCK',
    'amountAsset': '5',
    'payAddress': 'block1dest',
  };
  bool fail = false;
  int calls = 0;

  OrderService service() {
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/api/market/order/')) {
        calls++;
        if (fail) return http.Response('boom', 500);
        return http.Response(jsonEncode(body), 200,
            headers: {'content-type': 'application/json'});
      }
      return http.Response('not found', 404);
    });
    return OrderService(base: 'https://blockle.org', client: client);
  }
}

void main() {
  test('pollNow loads the order and leaves it live while non-terminal',
      () async {
    final fake = _Fake();
    final c = OrderTrackerController(
        orderId: 'o1', token: 't', service: fake.service());

    await c.pollNow();

    expect(c.view, isNotNull);
    expect(c.view!.status, OrderStatus.preparing);
    expect(c.loading, false);
    expect(c.stopped, false);
    expect(c.isTerminal, false);
    expect(c.pollCount, 1);
    c.dispose();
  });

  test('a terminal status stops polling', () async {
    final fake = _Fake();
    final c = OrderTrackerController(
        orderId: 'o1', token: 't', service: fake.service());

    await c.pollNow(); // preparing
    expect(c.stopped, false);

    fake.body = {
      'status': 'delivered',
      'fulfilment': 'delivery',
      'asset': 'BLOCK',
      'amountAsset': '5',
    };
    await c.pollNow(); // delivered → stop

    expect(c.view!.status, OrderStatus.delivered);
    expect(c.isTerminal, true);
    expect(c.stopped, true);
    c.dispose();
  });

  test('start() on an already-terminal order does not begin polling', () async {
    final fake = _Fake()
      ..body = {
        'status': 'picked_up',
        'fulfilment': 'pickup',
        'asset': 'BLOCK',
        'amountAsset': '5',
      };
    final c = OrderTrackerController(
        orderId: 'o1', token: 't', service: fake.service());

    await c.pollNow(); // picked_up → terminal, stop
    final callsAfterFirst = fake.calls;
    expect(c.stopped, true);

    c.start(); // must be a no-op (no timer, no extra poll) for a terminal order
    expect(fake.calls, callsAfterFirst);
    expect(c.stopped, true);
    c.dispose();
  });

  test('a transient failure keeps the last view and records the error',
      () async {
    final fake = _Fake();
    final c = OrderTrackerController(
        orderId: 'o1', token: 't', service: fake.service());

    await c.pollNow(); // ok
    expect(c.view, isNotNull);
    expect(c.error, isNull);

    fake.fail = true;
    await c.pollNow(); // fails

    expect(c.view, isNotNull); // last good view retained
    expect(c.error, isNotNull);
    expect(c.stopped, false); // still live — it will retry
    c.dispose();
  });
}
