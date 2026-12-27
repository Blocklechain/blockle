// screens/market/order_status_timeline.dart — the shared status progress
// timeline used by the Next Steps screen and the live tracker. Pure
// presentation built from the pure [buildTimeline] logic in models/order.dart
// and the Bk* design system (no raw hex, no raw numbers).
library;

import 'package:flutter/material.dart';

import '../../models/order.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

class OrderStatusTimeline extends StatelessWidget {
  const OrderStatusTimeline({
    super.key,
    required this.fulfilment,
    required this.status,
  });

  final Fulfilment fulfilment;
  final OrderStatus status;

  @override
  Widget build(BuildContext context) {
    // Cancelled / refunded orders don't walk the ladder — show a stopped state.
    if (isAbortedStatus(status)) {
      return BkCard(
        tone: BkCardTone.bad,
        child: Row(
          children: [
            BkIconBadge(
              icon: status == OrderStatus.refunded
                  ? Icons.currency_exchange_rounded
                  : Icons.cancel_outlined,
              color: Bk.statusBad,
              fill: Bk.statusBadWash,
            ),
            BkSpace.hMd,
            Expanded(
              child: Text(
                status == OrderStatus.refunded
                    ? 'This order was refunded.'
                    : 'This order was cancelled.',
                style: BkType.body,
              ),
            ),
          ],
        ),
      );
    }

    final stages = buildTimeline(fulfilment, status);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < stages.length; i++)
          _StageRow(
            stage: stages[i],
            isLast: i == stages.length - 1,
          ),
      ],
    );
  }
}

class _StageRow extends StatelessWidget {
  const _StageRow({required this.stage, required this.isLast});
  final OrderStage stage;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final done = stage.state == StageState.done;
    final current = stage.state == StageState.current;
    final active = done || current;

    final lineColor = done ? Bk.brand : Bk.borderHair;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The rail: a dot + a connecting line to the next stage.
          Column(
            children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: current ? Bk.brand : (done ? Bk.brandWash : Bk.bgRaised2),
                  shape: BoxShape.circle,
                  border: Border.all(
                      color: active ? Bk.brand : Bk.borderHair, width: 2),
                ),
                child: done
                    ? const Icon(Icons.check_rounded,
                        size: 13, color: Bk.textOnAccent)
                    : current
                        ? Center(
                            child: Container(
                              width: 7,
                              height: 7,
                              decoration: const BoxDecoration(
                                  color: Bk.textOnAccent, shape: BoxShape.circle),
                            ),
                          )
                        : null,
              ),
              if (!isLast)
                Expanded(
                  child: Container(
                    width: 2,
                    margin: const EdgeInsets.symmetric(vertical: BkSpace.xxs),
                    color: lineColor,
                  ),
                ),
            ],
          ),
          BkSpace.hMd,
          Padding(
            padding: EdgeInsets.only(
                top: 1, bottom: isLast ? 0 : BkSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  orderStatusLabel(stage.status),
                  style: BkType.titleSm.copyWith(
                    color: active ? Bk.textPrimary : Bk.textTertiary,
                    fontWeight: current ? FontWeight.w700 : FontWeight.w600,
                  ),
                ),
                if (current) ...[
                  const SizedBox(height: BkSpace.xxs),
                  Text(_hint(stage.status),
                      style: BkType.caption.copyWith(color: Bk.brand)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _hint(OrderStatus s) => switch (s) {
        OrderStatus.placed => 'We’ve sent your order to the store.',
        OrderStatus.accepted => 'The store accepted your order.',
        OrderStatus.preparing => 'Your order is being prepared.',
        OrderStatus.outForDelivery => 'On the way — track it live below.',
        OrderStatus.readyForPickup => 'Ready — head to the store to collect.',
        _ => 'In progress…',
      };
}
