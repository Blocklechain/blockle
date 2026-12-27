// screens/market/order_tracker_screen.dart — the live customer order tracker.
//
// Polls GET /api/market/order/<id> every few seconds via
// [OrderTrackerController], shows the status timeline, and — while the order is
// out_for_delivery — a live OSM map of the driver moving toward the customer's
// dropoff. Pickup orders show a "ready for pickup" state instead of a map.
// Polling stops automatically on a terminal state (the controller enforces it).
library;

import 'package:flutter/material.dart';

import '../../models/order.dart';
import '../../controllers/order_tracker_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'order_driver_map.dart';
import 'order_pay_route.dart';
import 'order_status_timeline.dart';

class OrderTrackerScreen extends StatefulWidget {
  const OrderTrackerScreen({
    super.key,
    required this.orderId,
    required this.token,
    this.storeName = '',
  });

  final String orderId;
  final String token;
  final String storeName;

  @override
  State<OrderTrackerScreen> createState() => _OrderTrackerScreenState();
}

class _OrderTrackerScreenState extends State<OrderTrackerScreen> {
  late final OrderTrackerController _c;

  @override
  void initState() {
    super.initState();
    _c = OrderTrackerController(orderId: widget.orderId, token: widget.token);
    _c.start();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _c,
      builder: (context, _) {
        final v = _c.view;
        return BkScaffold(
          title: 'Your order',
          subtitle: widget.storeName.isEmpty ? null : widget.storeName,
          largeTitle: true,
          scrollable: true,
          actions: [
            BkIconButton(
              icon: Icons.refresh_rounded,
              tooltip: 'Refresh',
              onPressed: _c.pollNow,
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (v == null && _c.loading)
                const Padding(
                  padding: EdgeInsets.only(top: BkSpace.xl),
                  child: BkSkeleton(height: 160),
                )
              else if (v == null)
                BkErrorBanner(
                  message: 'Couldn’t load your order',
                  fix: _c.error ??
                      'We couldn’t reach the order service. Pull to retry.',
                  onRetry: _c.pollNow,
                )
              else
                _Loaded(view: v, controller: _c, storeName: widget.storeName),
            ],
          ),
        );
      },
    );
  }
}

class _Loaded extends StatelessWidget {
  const _Loaded({
    required this.view,
    required this.controller,
    required this.storeName,
  });
  final OrderView view;
  final OrderTrackerController controller;
  final String storeName;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Status header.
        BkCard(
          tone: view.isAborted ? BkCardTone.bad : BkCardTone.raised,
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(orderStatusLabel(view.status), style: BkType.title),
                    const SizedBox(height: BkSpace.xxs),
                    Text(
                      view.fulfilment == Fulfilment.pickup
                          ? 'Pickup order'
                          : 'Delivery order',
                      style: BkType.bodySm,
                    ),
                  ],
                ),
              ),
              if (!controller.stopped)
                const BkBadge(label: 'Live', tone: BkTone.good, dot: true)
              else if (view.isTerminal)
                const BkBadge(label: 'Complete', tone: BkTone.neutral),
            ],
          ),
        ),

        // Out-for-delivery → live driver map. Pickup-ready → a clear notice.
        if (showsDriver(view.status) && view.driver != null) ...[
          const BkSectionHeader(title: 'On the way'),
          OrderDriverMap(driver: view.driver!.point, dropoff: view.dropoff),
          const SizedBox(height: BkSpace.sm),
          const Text('Your driver’s location updates live.',
              style: BkType.caption),
        ] else if (view.status == OrderStatus.readyForPickup) ...[
          const SizedBox(height: BkSpace.lg),
          BkCard(
            tone: BkCardTone.brand,
            child: Row(
              children: [
                const BkIconBadge(
                  icon: Icons.storefront_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Ready for pickup', style: BkType.titleSm),
                      const SizedBox(height: BkSpace.xxs),
                      Text(
                        storeName.isEmpty
                            ? 'Head to the store to collect your order.'
                            : 'Head to $storeName to collect your order.',
                        style: BkType.bodySm,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],

        const BkSectionHeader(title: 'Progress'),
        OrderStatusTimeline(fulfilment: view.fulfilment, status: view.status),

        // Amount + re-offer the pay route (handy if it was skipped earlier).
        if (view.pay != null) ...[
          const BkSectionHeader(title: 'Payment'),
          _PayRow(view: view, storeName: storeName),
        ],

        if (controller.error != null && view.isTerminal == false) ...[
          const SizedBox(height: BkSpace.md),
          Text('Last refresh failed — retrying… (${controller.error})',
              style: BkType.caption.copyWith(color: Bk.textTertiary)),
        ],
        const SizedBox(height: BkSpace.xl),
      ],
    );
  }
}

class _PayRow extends StatelessWidget {
  const _PayRow({required this.view, required this.storeName});
  final OrderView view;
  final String storeName;

  @override
  Widget build(BuildContext context) {
    final pay = view.pay!;
    final amt = double.tryParse(pay.amountAsset);
    return BkCard(
      tone: BkCardTone.sunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: amt != null
                    ? BkAmount.value(
                        amt,
                        symbol: pay.asset,
                        chain: pay.asset.toUpperCase() == 'BLOCK' ? 'block' : null,
                        size: BkAmountSize.body,
                        label: 'Amount',
                      )
                    : Text('${pay.amountAsset} ${pay.asset}',
                        style: BkType.amount),
              ),
            ],
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Pay with Blockle Pay',
            icon: Icons.qr_code_2_rounded,
            onPressed: () => routeOrderPayment(context, pay,
                orderId: null, storeName: storeName),
          ),
        ],
      ),
    );
  }
}
