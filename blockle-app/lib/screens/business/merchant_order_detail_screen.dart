// screens/business/merchant_order_detail_screen.dart — one order in the
// merchant queue: its items, fulfilment and customer, the legal next-status
// actions (the server is authoritative; 409s are reflected via the controller),
// and — while out_for_delivery — the per-order driverToken the merchant hands
// to their own driver, plus a "Share my location" mode that POSTs this device's
// position so the customer's tracker updates live.
//
// Store-run delivery only: the app shares THIS device's location; the token is
// surfaced so the merchant can give it to whoever is actually driving.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/merchant_controller.dart';
import '../../models/order.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

class MerchantOrderDetailScreen extends StatelessWidget {
  const MerchantOrderDetailScreen({
    super.key,
    required this.controller,
    required this.orderId,
  });

  final MerchantController controller;
  final String orderId;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final order = controller.orderById(orderId);
        if (order == null) {
          return const BkScaffold(
            title: 'Order',
            largeTitle: false,
            child: Padding(
              padding: EdgeInsets.only(top: BkSpace.xl),
              child: BkEmptyState(
                icon: Icons.inbox_outlined,
                headline: 'Order not in the queue',
                body: 'It may have been completed or removed. Go back and refresh.',
              ),
            ),
          );
        }
        return _Detail(controller: controller, order: order);
      },
    );
  }
}

class _Detail extends StatelessWidget {
  const _Detail({required this.controller, required this.order});
  final MerchantController controller;
  final MerchantOrder order;

  bool get _busy => controller.busyOrderId == order.orderId;

  @override
  Widget build(BuildContext context) {
    final itemCount = order.items.fold<int>(0, (a, b) => a + b.qty);
    return BkScaffold(
      title: 'Order ${_short(order.orderId)}',
      largeTitle: false,
      child: ListView(
        padding: const EdgeInsets.only(top: BkSpace.sm, bottom: BkSpace.xxl),
        children: [
          // Status + fulfilment.
          BkCard(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(orderStatusLabel(order.status), style: BkType.title),
                      const SizedBox(height: BkSpace.xxs),
                      Text(
                        [
                          order.fulfilment == Fulfilment.pickup
                              ? 'Pickup'
                              : 'Delivery',
                          if (order.hasLocation)
                            (order.locationLabel ?? '').isEmpty
                                ? order.locationId!
                                : order.locationLabel!,
                        ].join(' · '),
                        style: BkType.bodySm,
                      ),
                    ],
                  ),
                ),
                if (order.amountAsset.isNotEmpty)
                  BkBadge(label: '${order.amountAsset} ${order.asset}'),
              ],
            ),
          ),

          if (controller.actionError != null) ...[
            const SizedBox(height: BkSpace.md),
            BkNotice(
              tone: BkTone.warn,
              icon: Icons.sync_problem_rounded,
              message: controller.actionError!,
            ),
          ],

          // Items.
          const BkSectionHeader(title: 'Items'),
          BkCard(
            tone: BkCardTone.sunken,
            child: order.items.isEmpty
                ? const Text('No itemised products on this order.',
                    style: BkType.bodySm)
                : Column(
                    children: [
                      for (final it in order.items)
                        Padding(
                          padding:
                              const EdgeInsets.symmetric(vertical: BkSpace.xs),
                          child: Row(
                            children: [
                              Text('${it.qty}×', style: BkType.amountSm),
                              BkSpace.hMd,
                              Expanded(
                                child: Text(it.name ?? it.productRef,
                                    style: BkType.body),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
          if (itemCount > 0)
            Padding(
              padding: const EdgeInsets.only(top: BkSpace.xs, left: BkSpace.xs),
              child: Text('$itemCount item${itemCount == 1 ? '' : 's'} total',
                  style: BkType.caption),
            ),

          // Delivery destination (merchant-only).
          if (order.fulfilment == Fulfilment.delivery &&
              order.dropoff != null) ...[
            const BkSectionHeader(title: 'Deliver to'),
            BkCard(
              tone: BkCardTone.nested,
              child: Row(
                children: [
                  const Icon(Icons.place_outlined, size: 18),
                  BkSpace.hMd,
                  Expanded(
                    child: SelectableText(
                      '${order.dropoff!.lat.toStringAsFixed(5)}, '
                      '${order.dropoff!.lng.toStringAsFixed(5)}',
                      style: BkType.mono,
                    ),
                  ),
                ],
              ),
            ),
          ],

          // Driver sharing (only meaningful out-for-delivery).
          if (order.status == OrderStatus.outForDelivery)
            _DriverSection(controller: controller, order: order),

          // Status actions.
          const BkSectionHeader(title: 'Update status'),
          _Actions(controller: controller, order: order, busy: _busy),
        ],
      ),
    );
  }

  static String _short(String id) =>
      id.length > 6 ? id.substring(id.length - 6) : id;
}

class _Actions extends StatelessWidget {
  const _Actions(
      {required this.controller, required this.order, required this.busy});
  final MerchantController controller;
  final MerchantOrder order;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final next = order.nextStatuses;
    if (next.isEmpty) {
      return BkCard(
        tone: BkCardTone.sunken,
        child: Row(
          children: [
            const Icon(Icons.check_circle_outline_rounded,
                size: 18, color: Bk.statusGood),
            BkSpace.hMd,
            Expanded(
              child: Text(
                isTerminalStatus(order.status)
                    ? 'This order is complete — no further action.'
                    : 'No actions available for this status.',
                style: BkType.bodySm,
              ),
            ),
          ],
        ),
      );
    }
    return Column(
      children: [
        for (final s in next)
          Padding(
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
            child: _isCancel(s)
                ? BkButton.destructive(
                    label: _actionLabel(s, order.fulfilment),
                    icon: Icons.close_rounded,
                    loading: busy,
                    onPressed: busy
                        ? null
                        : () => _confirmCancel(context, controller, order),
                  )
                : BkButton.primary(
                    label: _actionLabel(s, order.fulfilment),
                    icon: _actionIcon(s),
                    loading: busy,
                    onPressed:
                        busy ? null : () => controller.transition(order.orderId, s),
                  ),
          ),
      ],
    );
  }

  bool _isCancel(OrderStatus s) => s == OrderStatus.cancelled;

  Future<void> _confirmCancel(BuildContext context, MerchantController c,
      MerchantOrder order) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Cancel this order?',
      message: 'The customer will see it as cancelled. This cannot be undone.',
      confirmLabel: 'Cancel order',
      cancelLabel: 'Keep order',
    );
    if (ok) await c.transition(order.orderId, OrderStatus.cancelled);
  }

  static String _actionLabel(OrderStatus s, Fulfilment f) => switch (s) {
        OrderStatus.accepted => 'Accept order',
        OrderStatus.preparing => 'Start preparing',
        OrderStatus.outForDelivery => 'Out for delivery',
        OrderStatus.readyForPickup => 'Ready for pickup',
        OrderStatus.delivered => 'Mark delivered',
        OrderStatus.pickedUp => 'Mark picked up',
        OrderStatus.cancelled => 'Cancel order',
        _ => orderStatusLabel(s),
      };

  static IconData _actionIcon(OrderStatus s) => switch (s) {
        OrderStatus.accepted => Icons.check_rounded,
        OrderStatus.preparing => Icons.restaurant_rounded,
        OrderStatus.outForDelivery => Icons.local_shipping_rounded,
        OrderStatus.readyForPickup => Icons.storefront_rounded,
        OrderStatus.delivered => Icons.done_all_rounded,
        OrderStatus.pickedUp => Icons.done_all_rounded,
        _ => Icons.arrow_forward_rounded,
      };
}

class _DriverSection extends StatelessWidget {
  const _DriverSection({required this.controller, required this.order});
  final MerchantController controller;
  final MerchantOrder order;

  bool get _sharingThis => controller.sharingOrderId == order.orderId;

  @override
  Widget build(BuildContext context) {
    final token = order.driverToken;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BkSectionHeader(
          title: 'Delivery tracking',
          subtitle: 'Share your location so the customer can follow along',
        ),
        if (token != null && token.isNotEmpty) ...[
          BkCard(
            tone: BkCardTone.nested,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Driver token', style: BkType.labelSm),
                const SizedBox(height: BkSpace.xs),
                Row(
                  children: [
                    Expanded(
                      child: SelectableText(token, style: BkType.mono),
                    ),
                    BkIconButton(
                      icon: Icons.copy_rounded,
                      tooltip: 'Copy driver token',
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: token));
                        bkSnack(context, 'Driver token copied',
                            tone: BkTone.good,
                            fix: 'Give it to your driver to share their location.');
                      },
                    ),
                  ],
                ),
                const SizedBox(height: BkSpace.xs),
                const Text(
                  'Hand this to your own driver. Store-run delivery only — the '
                  'app shares this device’s location.',
                  style: BkType.caption,
                ),
              ],
            ),
          ),
          const SizedBox(height: BkSpace.md),
        ],
        if (_sharingThis) ...[
          BkCard(
            tone: BkCardTone.brand,
            child: Row(
              children: [
                const BkIconBadge(
                  icon: Icons.my_location_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Sharing your location', style: BkType.titleSm),
                      const SizedBox(height: BkSpace.xxs),
                      Text(
                        controller.shareError ??
                            'Sent ${controller.shareTicks} update'
                                '${controller.shareTicks == 1 ? '' : 's'} so far.',
                        style: BkType.caption.copyWith(
                          color: controller.shareError != null
                              ? Bk.statusWarn
                              : Bk.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                const BkBadge(label: 'Live', tone: BkTone.good, dot: true),
              ],
            ),
          ),
          const SizedBox(height: BkSpace.sm),
          BkButton.secondary(
            label: 'Stop sharing',
            icon: Icons.stop_circle_outlined,
            onPressed: controller.stopSharing,
          ),
        ] else
          BkButton.primary(
            label: 'Share my location',
            icon: Icons.my_location_rounded,
            onPressed: (token == null || token.isEmpty)
                ? null
                : () {
                    final ok = controller.startSharing(order);
                    if (!ok) {
                      bkSnack(context, 'Can’t share right now',
                          tone: BkTone.warn,
                          fix:
                              'Sharing works only while the order is out for delivery.');
                    }
                  },
            disabledReason: (token == null || token.isEmpty)
                ? 'No driver token on this order yet.'
                : null,
          ),
        const SizedBox(height: BkSpace.sm),
      ],
    );
  }
}
