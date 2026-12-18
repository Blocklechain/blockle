// screens/market/store_detail_screen.dart — one store: who they are, what they
// take, where they are, their catalog, and — when they publish products — an
// in-app ORDER flow (add to cart → checkout → place order → pay + track).
//
// Ordering is only offered when the store has a catalog AND lists an accepted
// crypto; otherwise the screen keeps the browse-only experience and routes the
// resident into the existing Blockle Pay tab to pay the store directly. The
// "Pay" affordances never build a new payment path.
//
// Cannabis stores additionally carry an age/compliance note and pay in person.
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/market.dart';
import '../../models/order.dart';
import '../../state/app_state.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'market_map.dart';
import 'order_checkout_screen.dart';
import 'store_widgets.dart';

class StoreDetailScreen extends StatefulWidget {
  const StoreDetailScreen({super.key, required this.store});
  final MarketStore store;

  @override
  State<StoreDetailScreen> createState() => _StoreDetailScreenState();
}

class _StoreDetailScreenState extends State<StoreDetailScreen> {
  // productRef → quantity in the cart.
  final Map<String, int> _cart = {};

  MarketStore get store => widget.store;

  bool get _isCannabis {
    final t = '${store.category} ${store.name}'.toLowerCase();
    return t.contains('cannabis') ||
        t.contains('dispensar') ||
        t.contains('marijuana') ||
        t.contains('weed');
  }

  /// Ordering is possible when the store publishes a catalog, accepts at least
  /// one crypto, and is not an in-person-only (cannabis) store.
  bool get _canOrder =>
      store.products.isNotEmpty &&
      store.acceptedAssets.isNotEmpty &&
      !_isCannabis;

  int get _cartCount => _cart.values.fold(0, (a, b) => a + b);

  void _setQty(MarketProduct p, int qty) {
    setState(() {
      if (qty <= 0) {
        _cart.remove(p.id);
      } else {
        _cart[p.id] = qty;
      }
    });
  }

  List<OrderItem> _cartItems() {
    final items = <OrderItem>[];
    for (final p in store.products) {
      final qty = _cart[p.id] ?? 0;
      if (qty > 0) {
        items.add(OrderItem(productRef: p.id, qty: qty, name: p.name));
      }
    }
    return items;
  }

  void _checkout() {
    final items = _cartItems();
    if (items.isEmpty) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => OrderCheckoutScreen(store: store, items: items),
    ));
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
      footer: _Footer(
        store: store,
        cannabis: _isCannabis,
        canOrder: _canOrder,
        cartCount: _cartCount,
        onCheckout: _checkout,
      ),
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
                  'checkout is not available.',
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
          BkSectionHeader(
            title: 'Products',
            subtitle: _canOrder ? 'Add items, then check out' : null,
          ),
          _Catalog(
            store: store,
            canOrder: _canOrder,
            cart: _cart,
            onQty: _setQty,
          ),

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
  const _Catalog({
    required this.store,
    required this.canOrder,
    required this.cart,
    required this.onQty,
  });
  final MarketStore store;
  final bool canOrder;
  final Map<String, int> cart;
  final void Function(MarketProduct, int) onQty;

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
            child: _ProductRow(
              store: store,
              product: p,
              canOrder: canOrder && p.available,
              qty: cart[p.id] ?? 0,
              onQty: (q) => onQty(p, q),
            ),
          ),
      ],
    );
  }
}

class _ProductRow extends StatelessWidget {
  const _ProductRow({
    required this.store,
    required this.product,
    required this.canOrder,
    required this.qty,
    required this.onQty,
  });
  final MarketStore store;
  final MarketProduct product;
  final bool canOrder;
  final int qty;
  final ValueChanged<int> onQty;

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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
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
          if (canOrder) ...[
            const SizedBox(height: BkSpace.sm),
            Align(
              alignment: Alignment.centerRight,
              child: _QtyStepper(qty: qty, onQty: onQty),
            ),
          ],
        ],
      ),
    );
  }
}

/// A compact add / +- quantity control. Before anything is added it shows a
/// single "Add" button; once in the cart it becomes a −  n  + stepper.
class _QtyStepper extends StatelessWidget {
  const _QtyStepper({required this.qty, required this.onQty});
  final int qty;
  final ValueChanged<int> onQty;

  @override
  Widget build(BuildContext context) {
    if (qty <= 0) {
      return BkButton(
        label: 'Add',
        icon: Icons.add_rounded,
        size: BkButtonSize.compact,
        variant: BkButtonVariant.secondary,
        expand: false,
        onPressed: () => onQty(1),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: Bk.brandWash,
        borderRadius: BkRadius.brMd,
        border: Border.all(color: Bk.brandWash2),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkIconButton(
            icon: Icons.remove_rounded,
            tooltip: 'Remove one',
            color: Bk.brand,
            onPressed: () => onQty(qty - 1),
          ),
          Text('$qty', style: BkType.amount.copyWith(color: Bk.brand)),
          BkIconButton(
            icon: Icons.add_rounded,
            tooltip: 'Add one',
            color: Bk.brand,
            onPressed: () => onQty(qty + 1),
          ),
        ],
      ),
    );
  }
}

/// The sticky footer. With a cart it offers "Review order (n)"; otherwise it
/// routes into the existing Blockle Pay tab to pay the store directly.
class _Footer extends StatelessWidget {
  const _Footer({
    required this.store,
    required this.cannabis,
    required this.canOrder,
    required this.cartCount,
    required this.onCheckout,
  });
  final MarketStore store;
  final bool cannabis;
  final bool canOrder;
  final int cartCount;
  final VoidCallback onCheckout;

  @override
  Widget build(BuildContext context) {
    if (canOrder && cartCount > 0) {
      return BkButton.primary(
        label: 'Review order ($cartCount)',
        icon: Icons.shopping_bag_outlined,
        onPressed: onCheckout,
      );
    }
    // No cart (or no catalog): direct Blockle Pay.
    return BkButton(
      label:
          cannabis ? 'Pay in person with Blockle Pay' : 'Pay with Blockle Pay',
      icon: Icons.qr_code_2_rounded,
      variant: canOrder ? BkButtonVariant.secondary : BkButtonVariant.primary,
      onPressed: () {
        bkSnack(
          context,
          'Opening Blockle Pay',
          tone: BkTone.brand,
          fix:
              'Scan ${store.name}’s Blockle Pay code to review and sign the payment.',
        );
        final app = context.read<AppState>();
        Navigator.of(context).popUntil((r) => r.isFirst);
        app.setTab(AppState.payTabIndex);
      },
    );
  }
}
