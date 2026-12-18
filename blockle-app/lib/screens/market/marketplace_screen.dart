// screens/market/marketplace_screen.dart — the in-app Marketplace: shop local
// with crypto.
//
// Browse the LIVE business directory (categories + stores) pulled from
// blockle.org/api/market/*; nothing is hardcoded, and pull-to-refresh surfaces
// new business sign-ups with no app release. Filter by category and by accepted
// crypto, flip between a list and an OpenStreetMap map, and set a delivery
// address so the list narrows to stores that actually reach you.
//
// The cannabis category only appears when the phone resolves to a US state
// where adult-use is legal (fail-closed); every other category always shows.
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../controllers/marketplace_controller.dart';
import '../../models/market.dart';
import '../../state/app_state.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import 'market_map.dart';
import 'my_orders_screen.dart';
import 'store_detail_screen.dart';
import 'store_widgets.dart';

/// The base tradable set (AGENTS.md) the crypto filter always offers, unioned
/// with whatever accepted assets the live stores actually carry.
const List<String> _baseAssets = [
  'BLOCK',
  'ZKAS',
  'ZEC',
  'ETH',
  'SOL',
  'USDC',
  'USDT',
];

enum _View { list, map }

class MarketplaceScreen extends StatefulWidget {
  const MarketplaceScreen({super.key});

  @override
  State<MarketplaceScreen> createState() => _MarketplaceScreenState();
}

class _MarketplaceScreenState extends State<MarketplaceScreen> {
  _View _view = _View.list;
  bool _initKicked = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // IndexedStack builds every tab up front, so we must NOT touch location at
    // app launch. Kick the first load (which resolves coarse location) only
    // once the user has actually opened the Marketplace tab.
    final onTab = context.watch<AppState>().tabIndex == AppState.marketTabIndex;
    if (onTab && !_initKicked) {
      _initKicked = true;
      final c = context.read<MarketplaceController>();
      WidgetsBinding.instance.addPostFrameCallback((_) => c.init());
    }
  }

  List<String> _assetOptions(MarketplaceController c) {
    // Union the base tradable set with whatever the loaded stores actually
    // accept, so the filter reflects reality rather than a fixed list.
    final set = <String>{..._baseAssets};
    for (final s in c.filteredStores) {
      set.addAll(s.acceptedAssets);
    }
    return set.toList();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<MarketplaceController>();

    return BkScaffold(
      title: 'Marketplace',
      subtitle: 'Shop local businesses that take crypto',
      showBack: false,
      padded: false,
      actions: [
        BkIconButton(
          icon: Icons.receipt_long_outlined,
          tooltip: 'My orders',
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const MyOrdersScreen()),
          ),
        ),
      ],
      child: Column(
        children: [
          _Filters(
            controller: c,
            assetOptions: _assetOptions(c),
            view: _view,
            onView: (v) => setState(() => _view = v),
          ),
          Expanded(
            child: BkPullToRefresh(
              onRefresh: c.refresh,
              child: _Body(controller: c, view: _view),
            ),
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// Filters: category chips, crypto filter, delivery address, list/map toggle
// ===========================================================================

class _Filters extends StatelessWidget {
  const _Filters({
    required this.controller,
    required this.assetOptions,
    required this.view,
    required this.onView,
  });

  final MarketplaceController controller;
  final List<String> assetOptions;
  final _View view;
  final ValueChanged<_View> onView;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cats = c.visibleCategories;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Category chips.
        SizedBox(
          height: 46,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
            children: [
              BkChip(
                label: 'All',
                selected: c.selectedCategorySlug == null,
                onTap: () => c.setCategory(null),
              ),
              for (final cat in cats) ...[
                const SizedBox(width: BkSpace.sm),
                BkChip(
                  label: cat.name,
                  iconName: _categoryIcon(cat),
                  selected: c.selectedCategorySlug == cat.slug,
                  onTap: () => c.setCategory(cat.slug),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: BkSpace.sm),
        // Crypto filter.
        SizedBox(
          height: 42,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
            children: [
              BkChip(
                label: 'Any crypto',
                iconName: 'coin',
                selected: c.cryptoFilter == null,
                onTap: () => c.setCryptoFilter(null),
              ),
              for (final sym in assetOptions) ...[
                const SizedBox(width: BkSpace.sm),
                BkChip(
                  label: sym,
                  iconName: kShieldedSymbols.contains(sym) ? 'shield' : null,
                  selected: c.cryptoFilter == sym,
                  onTap: () => c.setCryptoFilter(sym),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: BkSpace.md),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
          child: Row(
            children: [
              Expanded(child: _AddressButton(controller: c)),
              const SizedBox(width: BkSpace.sm),
              SizedBox(
                width: 132,
                child: BkSegmented<_View>(
                  value: view,
                  onChanged: onView,
                  segments: const [
                    BkSegment(value: _View.list, label: 'List', icon: Icons.view_list_rounded),
                    BkSegment(value: _View.map, label: 'Map', icon: Icons.map_outlined),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: BkSpace.sm),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: BkSpace.page),
          child: BkDivider(),
        ),
      ],
    );
  }
}

/// The "set delivery address" affordance. Shows the active pin or a prompt.
class _AddressButton extends StatelessWidget {
  const _AddressButton({required this.controller});
  final MarketplaceController controller;

  @override
  Widget build(BuildContext context) {
    final set = controller.deliveryAddress != null;
    final label = set
        ? (controller.deliveryLabel.isEmpty
            ? 'Delivering here'
            : controller.deliveryLabel)
        : 'Set delivery address';
    return BkPressable(
      onTap: () => _openAddressSheet(context, controller),
      child: Container(
        height: BkSpace.tap,
        padding: const EdgeInsets.symmetric(horizontal: BkSpace.md),
        decoration: BoxDecoration(
          color: set ? Bk.brandWash : Bk.bgRaised2,
          borderRadius: BorderRadius.circular(BkRadius.md),
          border: Border.all(color: set ? Bk.brandWash2 : Bk.borderHair),
        ),
        child: Row(
          children: [
            Icon(set ? Icons.home_rounded : Icons.add_location_alt_outlined,
                size: 18, color: set ? Bk.brand : Bk.textSecondary),
            const SizedBox(width: BkSpace.sm),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BkType.labelSm.copyWith(
                      color: set ? Bk.textPrimary : Bk.textSecondary,
                      fontSize: 13)),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _openAddressSheet(
    BuildContext context, MarketplaceController c) async {
  final latCtl = TextEditingController(
      text: c.deliveryAddress?.lat.toStringAsFixed(5) ?? '');
  final lngCtl = TextEditingController(
      text: c.deliveryAddress?.lng.toStringAsFixed(5) ?? '');
  await bkShowSheet(
    context,
    title: 'Delivery address',
    subtitle:
        'We filter stores to the ones that deliver to you, and drop a pin on the map.',
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkButton(
              label: 'Use my current location',
              icon: Icons.my_location_rounded,
              onPressed: () async {
                final ok = await c.useDeviceLocationForAddress();
                if (!ctx.mounted) return;
                if (ok) {
                  Navigator.of(ctx).maybePop();
                } else {
                  bkSnack(ctx, 'Location unavailable',
                      tone: BkTone.warn,
                      fix:
                          'Enable location for Blockle, or enter coordinates below.');
                }
              },
            ),
            const SizedBox(height: BkSpace.md),
            const Row(
              children: [
                Expanded(child: BkDivider()),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: BkSpace.sm),
                  child: Text('or enter coordinates', style: BkType.caption),
                ),
                Expanded(child: BkDivider()),
              ],
            ),
            const SizedBox(height: BkSpace.md),
            Row(
              children: [
                Expanded(
                  child: BkField(
                    label: 'Latitude',
                    controller: latCtl,
                    hintText: '37.77',
                    keyboardType:
                        const TextInputType.numberWithOptions(signed: true, decimal: true),
                    mono: true,
                  ),
                ),
                const SizedBox(width: BkSpace.md),
                Expanded(
                  child: BkField(
                    label: 'Longitude',
                    controller: lngCtl,
                    hintText: '-122.42',
                    keyboardType:
                        const TextInputType.numberWithOptions(signed: true, decimal: true),
                    mono: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: BkSpace.sm),
            const Text(
              'Typing a street address needs a geocoder we deliberately do not '
              'ship (privacy). Use your location, or paste coordinates.',
              style: BkType.caption,
            ),
          ],
        );
      },
    ),
    actions: Builder(
      builder: (sheetCtx) => Column(
        children: [
          BkButton(
            label: 'Save address',
            onPressed: () {
              final lat = double.tryParse(latCtl.text.trim());
              final lng = double.tryParse(lngCtl.text.trim());
              if (lat == null ||
                  lng == null ||
                  lat.abs() > 90 ||
                  lng.abs() > 180) {
                bkSnack(sheetCtx, 'Enter a valid latitude and longitude',
                    tone: BkTone.warn);
                return;
              }
              c.setDeliveryAddress(GeoPoint(lat, lng),
                  label: 'Delivering to a set pin');
              Navigator.of(sheetCtx).maybePop();
            },
          ),
          if (c.deliveryAddress != null) ...[
            const SizedBox(height: BkSpace.sm),
            BkButton.secondary(
              label: 'Clear address',
              onPressed: () {
                c.setDeliveryAddress(null);
                Navigator.of(sheetCtx).maybePop();
              },
            ),
          ],
        ],
      ),
    ),
  );
}

// ===========================================================================
// Body: loading / error / empty / list / map
// ===========================================================================

class _Body extends StatelessWidget {
  const _Body({required this.controller, required this.view});
  final MarketplaceController controller;
  final _View view;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final stores = c.filteredStores;

    // Loading (first load, nothing yet).
    if (c.loadingStores && stores.isEmpty && !c.loadedOnce) {
      return ListView(
        children: const [SizedBox(height: BkSpace.lg), BkSkeleton(), _Loading()],
      );
    }

    // Reached the server but it failed.
    if (c.storesFailed && stores.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(BkSpace.page),
        children: [
          BkErrorBanner(
            message: 'Couldn’t load the marketplace',
            fix:
                'We couldn’t reach the Blockle business directory. Check your connection and try again.',
            onRetry: c.refresh,
          ),
        ],
      );
    }

    // Reached the server, genuinely empty for this area/filters.
    if (stores.isEmpty) {
      return ListView(
        children: const [_EmptyArea()],
      );
    }

    if (view == _View.map) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.page),
        child: MarketMap(
          stores: stores,
          deliveryAddress: c.deliveryAddress,
          devicePoint: c.devicePoint,
          onTapStore: (s) => _openStore(context, c, s),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(
          BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xxl),
      itemCount: stores.length + 1,
      itemBuilder: (ctx, i) {
        if (i == stores.length) return const _InviteFooter();
        final s = stores[i];
        return Padding(
          padding: const EdgeInsets.only(bottom: BkSpace.md),
          child: _StoreCard(
            store: s,
            distanceMi: s.distanceMiFrom(c.deliveryAddress ?? c.devicePoint),
            onTap: () => _openStore(ctx, c, s),
          ),
        );
      },
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();
  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.all(BkSpace.page),
        child: BkSkeleton(height: 120),
      );
}

void _openStore(
    BuildContext context, MarketplaceController c, MarketStore s) {
  // Gather every COVERING location of the same business (same slug) so the
  // detail screen can let the user pick which branch to order from, nearest
  // first. On the old single-location shape this is just [s].
  final origin = c.deliveryAddress ?? c.devicePoint;
  final siblings = businessLocations(c.filteredStores, s, from: origin);
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => StoreDetailScreen(
        store: s,
        locations: siblings,
        origin: origin,
      ),
    ),
  );
}

// ===========================================================================
// Store card
// ===========================================================================

class _StoreCard extends StatelessWidget {
  const _StoreCard({
    required this.store,
    required this.distanceMi,
    required this.onTap,
  });
  final MarketStore store;
  final double? distanceMi;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final where = [
      if ((store.city ?? '').isNotEmpty) store.city!,
      if ((store.state ?? '').isNotEmpty) store.state!,
    ].join(', ');
    // Each directory row is one LOCATION; show its label so a multi-location
    // business reads clearly as separate branches in the list.
    final locLabel = (store.locationLabel ?? '').trim();

    return BkCard(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const BkIconBadge(
                iconName: 'block',
                icon: Icons.storefront_outlined,
                color: Bk.brand,
                fill: Bk.brandWash,
              ),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(store.name,
                        style: BkType.titleSm,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    if (locLabel.isNotEmpty || where.isNotEmpty || distanceMi != null) ...[
                      const SizedBox(height: BkSpace.xxs),
                      Text(
                        [
                          if (locLabel.isNotEmpty) locLabel,
                          if (where.isNotEmpty) where,
                          if (distanceMi != null)
                            '${distanceMi!.toStringAsFixed(distanceMi! < 10 ? 1 : 0)} mi',
                        ].join(' · '),
                        style: BkType.bodySm,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded,
                  size: 20, color: Bk.textTertiary),
            ],
          ),
          const SizedBox(height: BkSpace.md),
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              if (store.delivery)
                const BkBadge(
                    label: 'Delivery',
                    tone: BkTone.info,
                    icon: Icons.local_shipping_outlined),
              if (store.pickup)
                const BkBadge(
                    label: 'Pickup',
                    tone: BkTone.neutral,
                    icon: Icons.storefront_outlined),
              ...AssetPills.build(store, max: 4),
            ],
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// Empty-area state + invite footer
// ===========================================================================

class _EmptyArea extends StatelessWidget {
  const _EmptyArea();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
      child: Column(
        children: [
          const SizedBox(height: BkSpace.lg),
          BkEmptyState(
            icon: Icons.storefront_outlined,
            headline: 'No stores here yet',
            body:
                'No crypto-accepting businesses are listed for your area or filters yet. '
                'Know a shop that should be here? Invite them to sign up — new '
                'listings appear automatically, no app update needed.',
            actionLabel: 'Invite a store',
            onAction: () => inviteAStore(context),
          ),
          const _InviteDetails(),
        ],
      ),
    );
  }
}

class _InviteFooter extends StatelessWidget {
  const _InviteFooter();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.sm, bottom: BkSpace.lg),
      child: BkCard(
        tone: BkCardTone.sunken,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Missing your favorite store?', style: BkType.titleSm),
            const SizedBox(height: BkSpace.xs),
            const Text(
              'Ask them to list on Blockle so you can pay in crypto. It takes '
              'minutes and they show up here automatically.',
              style: BkType.bodySm,
            ),
            const SizedBox(height: BkSpace.md),
            BkButton(
              label: 'Invite a store',
              icon: Icons.ios_share_rounded,
              expand: false,
              size: BkButtonSize.compact,
              onPressed: () => inviteAStore(context),
            ),
          ],
        ),
      ),
    );
  }
}

class _InviteDetails extends StatelessWidget {
  const _InviteDetails();
  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.only(top: BkSpace.md),
        child: Column(
          children: [
            Text('Sign up at blockle.org/business',
                style: BkType.bodySm, textAlign: TextAlign.center),
            SizedBox(height: BkSpace.xxs),
            Text('Questions? reach us at alex@blockle.org for any inquiries',
                style: BkType.caption, textAlign: TextAlign.center),
          ],
        ),
      );
}

/// Opens a prefilled share sheet inviting a business to list — the easiest path
/// to grow the directory from inside the app.
void inviteAStore(BuildContext context) {
  shareInvite();
}

/// Prefilled "invite a store" share text. Carries the sign-up URL and the
/// inquiries contact so the recipient has everything to get listed.
void shareInvite() {
  Share.share(
    'I shop with crypto on Blockle — you can list your business so I can pay '
    'you in crypto. Sign up at https://blockle.org/business\n\n'
    'Questions? reach us at alex@blockle.org for any inquiries.',
    subject: 'List your business on Blockle',
  );
}

String _categoryIcon(MarketCategory c) {
  if (c.isCannabis || c.ageRestricted) return 'flask';
  final t = '${c.slug} ${c.name}'.toLowerCase();
  if (t.contains('food') || t.contains('restaurant') || t.contains('cafe')) {
    return 'fire';
  }
  if (t.contains('art') || t.contains('craft')) return 'image';
  if (t.contains('tech') || t.contains('electron')) return 'tools';
  if (t.contains('health') || t.contains('wellness')) return 'heart';
  return 'globe';
}
