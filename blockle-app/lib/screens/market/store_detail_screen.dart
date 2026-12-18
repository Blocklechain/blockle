// screens/market/store_detail_screen.dart — one store: who they are, what they
// take, where they are, and their catalog.
//
// The "Pay" affordance deliberately does NOT build a new payment path — it
// routes into the existing Blockle Pay tab, where the resident scans the
// store's Blockle Pay code and reviews + signs in the normal Send flow.
//
// In-app ordering/checkout is not live yet (the server selling side is still
// being built), so the catalog is browse-only and checkout is marked as the
// next step rather than faked. Cannabis stores additionally carry an age/
// compliance note.
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/market.dart';
import '../../state/app_state.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'market_map.dart';
import 'store_widgets.dart';

class StoreDetailScreen extends StatelessWidget {
  const StoreDetailScreen({super.key, required this.store});
  final MarketStore store;

  bool get _isCannabis {
    final t = '${store.category} ${store.name}'.toLowerCase();
    return t.contains('cannabis') ||
        t.contains('dispensar') ||
        t.contains('marijuana') ||
        t.contains('weed');
  }

  @override
  Widget build(BuildContext context) {
    final where = [
      if ((store.city ?? '').isNotEmpty) store.city!,
      if ((store.state ?? '').isNotEmpty) store.state!,
    ].join(', ');

    return BkScaffold(
      title: store.name,
      largeTitle: false,
      footer: _PayBar(store: store, cannabis: _isCannabis),
      child: ListView(
        padding: const EdgeInsets.only(top: BkSpace.sm, bottom: BkSpace.xxl),
        children: [
          // Fulfilment + location.
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              if (store.delivery)
                BkBadge(
                  label: store.deliveryRadiusMi > 0
                      ? 'Delivery · ${store.deliveryRadiusMi.toStringAsFixed(0)} mi'
                      : 'Delivery',
                  tone: BkTone.info,
                  icon: Icons.local_shipping_outlined,
                ),
              if (store.pickup)
                const BkBadge(
                    label: 'Pickup',
                    tone: BkTone.neutral,
                    icon: Icons.storefront_outlined),
              if (where.isNotEmpty)
                BkBadge(label: where, icon: Icons.place_outlined),
            ],
          ),
          const SizedBox(height: BkSpace.lg),

          if (_isCannabis) ...[
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.verified_user_outlined,
              message:
                  'Cannabis is shown only in states where adult-use is legal. '
                  'Purchases require age and ID verification in person — in-app '
                  'checkout is coming soon.',
            ),
            const SizedBox(height: BkSpace.lg),
          ],

          // Accepted crypto.
          const BkSectionHeader(
              title: 'Accepted crypto',
              subtitle: 'Shielded assets keep your payment private'),
          if (store.acceptedAssets.isEmpty)
            const Text('This store hasn’t listed which assets it takes yet.',
                style: BkType.bodySm)
          else
            Wrap(
              spacing: BkSpace.sm,
              runSpacing: BkSpace.sm,
              children: AssetPills.build(store),
            ),
          const SizedBox(height: BkSpace.lg),

          // Map, when we know where they are.
          if (store.location != null) ...[
            const BkSectionHeader(title: 'Location'),
            SizedBox(
              height: 220,
              child: MarketMap(
                stores: [store],
                onTapStore: (_) {},
              ),
            ),
            const SizedBox(height: BkSpace.lg),
          ],

          // Catalog.
          const BkSectionHeader(title: 'Products'),
          _Catalog(store: store),

          const SizedBox(height: BkSpace.xl),

          if ((store.storeUrl ?? '').isNotEmpty)
            BkButton.secondary(
              label: 'Visit website',
              icon: Icons.open_in_new_rounded,
              onPressed: () =>
                  context.read<AppState>().openBrowser(store.storeUrl!),
            ),
        ],
      ),
    );
  }
}

class _Catalog extends StatelessWidget {
  const _Catalog({required this.store});
  final MarketStore store;

  @override
  Widget build(BuildContext context) {
    if (store.products.isEmpty) {
      return const BkCard(
        tone: BkCardTone.sunken,
        child: BkEmptyState(
          compact: true,
          icon: Icons.inventory_2_outlined,
          headline: 'No catalog yet',
          body:
              'This store hasn’t published a product list. Visit their website '
              'or pay them directly with Blockle Pay.',
        ),
      );
    }
    return Column(
      children: [
        for (final p in store.products)
          Padding(
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
            child: _ProductRow(store: store, product: p),
          ),
      ],
    );
  }
}

class _ProductRow extends StatelessWidget {
  const _ProductRow({required this.store, required this.product});
  final MarketStore store;
  final MarketProduct product;

  /// Pick a representative price: prefer a shielded/private asset the store
  /// takes, else the first priced asset.
  (String, double)? get _price {
    if (product.prices.isEmpty) return null;
    for (final sym in product.prices.keys) {
      if (store.isShielded(sym)) return (sym, product.prices[sym]!);
    }
    final first = product.prices.entries.first;
    return (first.key, first.value);
  }

  @override
  Widget build(BuildContext context) {
    final price = _price;
    return BkCard(
      tone: BkCardTone.nested,
      padding: const EdgeInsets.all(BkSpace.md),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(product.name, style: BkType.titleSm),
                if ((product.description ?? '').isNotEmpty) ...[
                  const SizedBox(height: BkSpace.xxs),
                  Text(product.description!,
                      style: BkType.bodySm,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis),
                ],
                if (!product.available) ...[
                  const SizedBox(height: BkSpace.xs),
                  const BkBadge(label: 'Out of stock', tone: BkTone.warn),
                ],
              ],
            ),
          ),
          if (price != null) ...[
            BkSpace.hMd,
            BkAmount.value(
              price.$2,
              symbol: price.$1,
              chain: price.$1.toUpperCase() == 'BLOCK' ? 'block' : null,
              size: BkAmountSize.body,
              alignEnd: true,
            ),
          ],
        ],
      ),
    );
  }
}

/// The sticky "Pay with Blockle Pay" bar. Routes into the existing Pay tab;
/// does not fake an order.
class _PayBar extends StatelessWidget {
  const _PayBar({required this.store, required this.cannabis});
  final MarketStore store;
  final bool cannabis;

  @override
  Widget build(BuildContext context) {
    return BkButton(
      label: cannabis ? 'Pay in person with Blockle Pay' : 'Pay with Blockle Pay',
      icon: Icons.qr_code_2_rounded,
      onPressed: () {
        bkSnack(
          context,
          'Opening Blockle Pay',
          tone: BkTone.brand,
          fix: 'Scan ${store.name}’s Blockle Pay code to review and sign the payment.',
        );
        final app = context.read<AppState>();
        Navigator.of(context).popUntil((r) => r.isFirst);
        app.setTab(AppState.payTabIndex);
      },
    );
  }
}
