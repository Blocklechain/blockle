import 'package:blockle_app/models/order.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('happyPath', () {
    test('delivery path ends in delivered', () {
      expect(happyPath(Fulfilment.delivery), [
        OrderStatus.placed,
        OrderStatus.accepted,
        OrderStatus.preparing,
        OrderStatus.outForDelivery,
        OrderStatus.delivered,
      ]);
    });

    test('pickup path ends in pickedUp', () {
      expect(happyPath(Fulfilment.pickup), [
        OrderStatus.placed,
        OrderStatus.accepted,
        OrderStatus.preparing,
        OrderStatus.readyForPickup,
        OrderStatus.pickedUp,
      ]);
    });
  });

  group('buildTimeline', () {
    List<StageState> states(Fulfilment f, OrderStatus s) =>
        buildTimeline(f, s).map((e) => e.state).toList();

    test('first stage current, rest upcoming at placed', () {
      expect(states(Fulfilment.delivery, OrderStatus.placed), [
        StageState.current,
        StageState.upcoming,
        StageState.upcoming,
        StageState.upcoming,
        StageState.upcoming,
      ]);
    });

    test('mid-path marks earlier done, current, later upcoming', () {
      expect(states(Fulfilment.delivery, OrderStatus.outForDelivery), [
        StageState.done,
        StageState.done,
        StageState.done,
        StageState.current,
        StageState.upcoming,
      ]);
    });

    test('final stage marks everything else done', () {
      expect(states(Fulfilment.pickup, OrderStatus.pickedUp), [
        StageState.done,
        StageState.done,
        StageState.done,
        StageState.done,
        StageState.current,
      ]);
    });

    test('a status not on the path (aborted/unknown) leaves all upcoming', () {
      expect(
        states(Fulfilment.delivery, OrderStatus.cancelled),
        everyElement(StageState.upcoming),
      );
      // Pickup status on a delivery timeline is also off-path.
      expect(
        states(Fulfilment.delivery, OrderStatus.readyForPickup),
        everyElement(StageState.upcoming),
      );
    });

    test('the stage ladder always matches the fulfilment path', () {
      final stages = buildTimeline(Fulfilment.pickup, OrderStatus.preparing);
      expect(stages.map((e) => e.status).toList(), happyPath(Fulfilment.pickup));
    });
  });
}
