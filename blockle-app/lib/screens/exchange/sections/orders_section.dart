// screens/exchange/sections/orders_section.dart — your orders, every market.
//
// The app only ever showed OPEN orders, and showed them with a size of zero:
// the client read `base` off GET /v1/orders where the venue returns `total`
// (publicapi.ts:779). That is fixed in the client, which is why this screen can
// show a size and a placed-at time at all.
//
// EVERY FIGURE ON A ROW IS LABELLED. "0.5 at 12.4 · filled 0.1" was three
// numbers in one line that a reader had to decode by position; size, price and
// filled now each carry their own label and tabular figures, because a price
// mistaken for a size is an order someone cancels by accident.
//
// A later step widens this to the full history with its state filter; what is
// here is every order the venue currently reports for the account, newest
// first, with the cancel each open row needs.

import 'package:flutter/material.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../exchange_ui.dart';
import 'pending_sections.dart';

class OrdersSection extends StatelessWidget {
  const OrdersSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    final rows = [...c.orders]..sort((a, b) {
        final x = _placedAt(a.createdAt), y = _placedAt(b.createdAt);
        if (x == null && y == null) return 0;
        if (x == null) return 1;
        if (y == null) return -1;
        return y.compareTo(x); // newest first
      });
    final open = rows.where((o) => o.open).length;

    return ExBody(children: [
      ExPaneTitle(
        title: 'Your orders',
        note: rows.isEmpty
            ? 'Nothing placed yet.'
            : '$open open of ${rows.length}.',
      ),
      if (c.accountError != null) ...[
        BkErrorBanner(
          message: "Couldn't read your orders",
          fix: 'This is a display problem — an order you placed is still on '
              'the venue. Try again, or pull down to refresh.',
          detail: c.accountError,
          onRetry: () async => c.loadAccount(),
        ),
        BkSpace.gapLg,
      ],
      if (c.accountError == null && rows.isEmpty)
        const BkEmptyState(
          headline: 'No orders yet',
          body: 'An order you place on the trade screen appears here, on every '
              'market, until it fills or you cancel it.',
          iconName: 'bars',
          icon: Icons.receipt_long_outlined,
        ),
      for (final o in rows)
        Padding(
          padding: const EdgeInsets.only(bottom: BkSpace.sm),
          child: _OrderCard(c: c, o: o),
        ),
    ]);
  }
}

class _OrderCard extends StatefulWidget {
  const _OrderCard({required this.c, required this.o});
  final ExchangeController c;
  final OpenOrder o;

  @override
  State<_OrderCard> createState() => _OrderCardState();
}

class _OrderCardState extends State<_OrderCard> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final o = widget.o;
    // `open` is the venue's own state, not a guess from the filled figure —
    // and it is the only state a Cancel button belongs on.
    final open = o.open;
    final status = o.status ?? (open ? 'open' : 'unknown');
    final buy = o.side.toLowerCase() == 'buy';
    final placed = _placedAt(o.createdAt);

    return BkCard(
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.lg, vertical: BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              BkBadge(
                label: buy ? 'Buy' : 'Sell',
                tone: buy ? BkTone.good : BkTone.bad,
              ),
              BkSpace.hSm,
              // Flexible, with an ellipsis: a long pair plus a state badge is
              // wider than 269pt of card at this weight, and an overflow
              // paints a striped bar over an order the user is reading.
              Flexible(
                child: Text(o.market,
                    style: BkType.titleSm,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
              ),
              const Spacer(),
              BkBadge(label: status, tone: exStateTone(status)),
            ],
          ),

          // The decimal strings the venue sent, not a round-tripped double.
          BkKeyValue(
              label: 'Size', value: exText(figStr(o.sizeText, o.size))),
          BkKeyValue(
              label: 'Price', value: exText(figStr(o.priceText, o.price))),
          BkKeyValue(
              label: 'Filled so far',
              value: exText(figStr(o.filledText, o.filled))),

          if (placed != null) ...[
            BkSpace.gapXs,
            Text(_when(placed), style: BkType.caption),
          ],

          if (open) ...[
            BkSpace.gapSm,
            Align(
              alignment: Alignment.centerLeft,
              child: BkButton.destructive(
                label: 'Cancel order',
                size: BkButtonSize.compact,
                expand: false,
                loading: _busy,
                onPressed: _busy ? null : _cancel,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _cancel() async {
    final o = widget.o;
    final ok = await bkConfirmDestructive(
      context,
      title: 'Cancel this order?',
      message: '${o.side.toUpperCase()} ${o.market} — '
          '${figStr(o.sizeText, o.size)} at ${figStr(o.priceText, o.price)}. '
          'Anything it had reserved comes straight back to your balance.',
      consequence: 'Whatever it has already filled stays filled, and it loses '
          'its place in the queue. Placing it again starts from the back.',
      confirmLabel: 'Cancel the order',
      cancelLabel: 'Leave it resting',
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    final err = await widget.c.cancelOrder(o.id);
    if (!mounted) return;
    setState(() => _busy = false);
    if (err != null) {
      bkSnack(
        context,
        "The venue wouldn't cancel it",
        tone: BkTone.bad,
        fix: '$err — the order is still resting. Try again in a moment.',
      );
    } else {
      bkSnack(context, 'Order cancelled', tone: BkTone.good);
    }
  }

  /// Local time, the way the tape renders it. A UTC timestamp on a phone is a
  /// small puzzle nobody asked to solve.
  static String _when(DateTime t) {
    final l = t.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Placed ${l.year}-${two(l.month)}-${two(l.day)} '
        '${two(l.hour)}:${two(l.minute)}';
  }
}

/// The venue's createdAt, whichever shape it arrives in: an ISO string or
/// epoch milliseconds. An unparseable value yields null and the row simply
/// omits the timestamp — a wrong date on an order is worse than no date.
DateTime? _placedAt(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final iso = DateTime.tryParse(raw);
  if (iso != null) return iso;
  final ms = int.tryParse(raw);
  if (ms == null) return null;
  return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}
