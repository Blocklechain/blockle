// screens/market/order_next_steps_screen.dart — shown immediately after an
// order is placed. It confirms the order, shows the status stages as a
// progress timeline, and presents the PAY instruction routed into the EXISTING
// Blockle Pay/Send flow. Payment CAPTURE is coming-soon, so this screen is
// honest: it shows the exact amount + address to pay and says we will confirm
// the payment once it lands — it never claims the order is paid.
library;

import 'package:flutter/material.dart';

import '../../models/order.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'order_pay_route.dart';
import 'order_status_timeline.dart';
import 'order_tracker_screen.dart';

class OrderNextStepsScreen extends StatelessWidget {
  const OrderNextStepsScreen({
    super.key,
    required this.placed,
    required this.fulfilment,
    required this.storeName,
    required this.slug,
  });

  final PlacedOrder placed;
  final Fulfilment fulfilment;
  final String storeName;
  final String slug;

  @override
  Widget build(BuildContext context) {
    final pay = placed.pay;
    final inst = pay == null ? null : orderPayInstruction(pay);

    return BkScaffold(
      title: 'Order placed',
      subtitle: storeName.isEmpty ? null : 'with $storeName',
      largeTitle: true,
      scrollable: true,
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (pay != null)
            BkButton.primary(
              label: inst != null && inst.routable
                  ? 'Pay with Blockle Pay'
                  : 'Pay — copy address',
              icon: Icons.qr_code_2_rounded,
              onPressed: () => routeOrderPayment(
                context,
                pay,
                orderId: placed.orderId,
                storeName: storeName,
              ),
            ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Track your order',
            icon: Icons.local_shipping_outlined,
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => OrderTrackerScreen(
                  orderId: placed.orderId,
                  token: placed.customerToken,
                  storeName: storeName,
                ),
              ),
            ),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            tone: BkCardTone.brand,
            child: Row(
              children: [
                const BkIconBadge(
                  icon: Icons.check_circle_outline_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Your order is in', style: BkType.titleSm),
                      const SizedBox(height: BkSpace.xxs),
                      Text('Order ${_shortId(placed.orderId)}',
                          style: BkType.bodySm),
                    ],
                  ),
                ),
                BkBadge(
                  label: fulfilment == Fulfilment.pickup ? 'Pickup' : 'Delivery',
                  tone: BkTone.neutral,
                  icon: fulfilment == Fulfilment.pickup
                      ? Icons.storefront_outlined
                      : Icons.local_shipping_outlined,
                ),
              ],
            ),
          ),
          const BkSectionHeader(title: 'What happens next'),
          OrderStatusTimeline(fulfilment: fulfilment, status: placed.status),
          if (pay != null) ...[
            const BkSectionHeader(
              title: 'Pay the store',
              subtitle: 'The amount is set by the store — you review and sign',
            ),
            _PayInstructionCard(pay: pay),
            const SizedBox(height: BkSpace.md),
            BkNotice(
              tone: BkTone.info,
              icon: Icons.schedule_rounded,
              message: placed.paymentComingSoon
                  ? 'Automatic payment confirmation is coming soon. For now, pay '
                      'with Blockle Pay and we’ll confirm your payment once it lands.'
                  : 'Pay with Blockle Pay — we’ll confirm your payment once it lands.',
            ),
          ],
          const SizedBox(height: BkSpace.xl),
        ],
      ),
    );
  }

  static String _shortId(String id) =>
      id.length > 8 ? '…${id.substring(id.length - 8)}' : id;
}

class _PayInstructionCard extends StatelessWidget {
  const _PayInstructionCard({required this.pay});
  final OrderPay pay;

  @override
  Widget build(BuildContext context) {
    final amt = double.tryParse(pay.amountAsset);
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (amt != null)
            BkAmount.value(
              amt,
              symbol: pay.asset,
              chain: pay.asset.toUpperCase() == 'BLOCK' ? 'block' : null,
              size: BkAmountSize.title,
              label: 'Amount due',
            )
          else
            Text('${pay.amountAsset} ${pay.asset}', style: BkType.amountTitle),
          BkSpace.gapMd,
          const BkDivider(),
          BkKeyValue(label: 'Pay to', text: _short(pay.address), mono: true),
          if (pay.feeBps != null) ...[
            const BkDivider(),
            BkKeyValue(
                label: 'Network / service fee',
                text: '${(pay.feeBps! / 100).toStringAsFixed(2)}%'),
          ],
        ],
      ),
    );
  }

  static String _short(String s) =>
      s.length <= 18 ? s : '${s.substring(0, 10)}…${s.substring(s.length - 6)}';
}
