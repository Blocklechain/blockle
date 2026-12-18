// screens/business/business_screen.dart — the "For Business" section, reached
// from the side menu. A store signs in with the SAME per-merchant admin token
// used by the web /business/admin console (plus their merchantId / slug), then
// works their live order queue: accept → preparing → out-for-delivery /
// ready-for-pickup → delivered / picked-up, with the server enforcing legal
// transitions (409s are reflected gracefully).
//
// This is the admin-token gate only — full org / multi-user login is a later
// piece. The token is held in the secure store and never logged.
library;

import 'package:flutter/material.dart';

import '../../controllers/merchant_controller.dart';
import '../../models/order.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'merchant_order_detail_screen.dart';

class BusinessScreen extends StatefulWidget {
  const BusinessScreen({super.key});

  @override
  State<BusinessScreen> createState() => _BusinessScreenState();
}

class _BusinessScreenState extends State<BusinessScreen> {
  late final MerchantController _c;

  @override
  void initState() {
    super.initState();
    _c = MerchantController();
    _c.restore();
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
        if (_c.authState == MerchantAuthState.unknown) {
          return const BkScaffold(
            title: 'For Business',
            child: Padding(
              padding: EdgeInsets.only(top: BkSpace.xl),
              child: BkSkeleton(height: 120),
            ),
          );
        }
        if (!_c.signedIn) {
          return _SignInView(controller: _c);
        }
        return _QueueView(controller: _c);
      },
    );
  }
}

// ===========================================================================
// Sign in
// ===========================================================================

class _SignInView extends StatefulWidget {
  const _SignInView({required this.controller});
  final MerchantController controller;

  @override
  State<_SignInView> createState() => _SignInViewState();
}

class _SignInViewState extends State<_SignInView> {
  final _merchantId = TextEditingController();
  final _token = TextEditingController();
  final _label = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _merchantId.dispose();
    _token.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final id = _merchantId.text.trim();
    final token = _token.text.trim();
    if (id.isEmpty || token.isEmpty) {
      bkSnack(context, 'Enter your store ID and admin token', tone: BkTone.warn);
      return;
    }
    setState(() => _busy = true);
    final ok = await widget.controller.signIn(
      merchantId: id,
      token: token,
      label: _label.text.trim(),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      bkSnack(context, 'Couldn’t sign in',
          tone: BkTone.bad,
          fix: widget.controller.actionError ??
              'Check your store ID and admin token, then try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'For Business',
      subtitle: 'Sign in to manage your store’s orders',
      largeTitle: true,
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkCard(
            tone: BkCardTone.brand,
            child: Row(
              children: [
                BkIconBadge(
                  icon: Icons.storefront_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Text(
                    'Use the same admin token as your blockle.org/business console.',
                    style: BkType.bodySm,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: BkSpace.lg),
          BkField(
            label: 'Store ID / slug',
            controller: _merchantId,
            hintText: 'your-store',
            mono: true,
          ),
          const SizedBox(height: BkSpace.md),
          BkField(
            label: 'Admin token',
            controller: _token,
            hintText: 'paste your per-store admin token',
            obscureText: true,
            mono: true,
            showPaste: true,
            helper: 'Stored securely on this device. Never shared or logged.',
          ),
          const SizedBox(height: BkSpace.md),
          BkField(
            label: 'Display name (optional)',
            controller: _label,
            hintText: 'Blue Bottle Coffee',
          ),
          const SizedBox(height: BkSpace.xl),
          BkButton.primary(
            label: _busy ? 'Signing in…' : 'Sign in',
            icon: Icons.login_rounded,
            loading: _busy,
            onPressed: _busy ? null : _signIn,
          ),
          const SizedBox(height: BkSpace.md),
          const BkNotice(
            tone: BkTone.info,
            icon: Icons.info_outline_rounded,
            message:
                'This signs in with your store’s admin token only. Full team '
                'accounts are coming later.',
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// Order queue
// ===========================================================================

class _QueueView extends StatelessWidget {
  const _QueueView({required this.controller});
  final MerchantController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final orders = c.filteredOrders;
    final locations = c.knownLocations;

    return BkScaffold(
      title: 'Orders',
      subtitle: c.merchantLabel == null || c.merchantLabel!.isEmpty
          ? c.merchantId
          : c.merchantLabel,
      largeTitle: true,
      actions: [
        BkIconButton(
          icon: Icons.logout_rounded,
          tooltip: 'Sign out',
          onPressed: () async {
            final ok = await bkConfirmDestructive(
              context,
              title: 'Sign out?',
              message: 'You’ll need your admin token to sign back in.',
              confirmLabel: 'Sign out',
            );
            if (ok) await c.signOut();
          },
        ),
      ],
      onRefresh: c.loadOrders,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (c.actionError != null) ...[
            BkNotice(
              tone: BkTone.warn,
              icon: Icons.sync_problem_rounded,
              message: c.actionError!,
            ),
            const SizedBox(height: BkSpace.md),
          ],
          // Location filter — only when the queue spans more than one location.
          if (locations.length > 1) ...[
            _LocationFilterBar(controller: c, locations: locations),
            const SizedBox(height: BkSpace.md),
          ],
          if (c.loadingOrders && orders.isEmpty)
            const BkSkeleton(height: 100)
          else if (c.ordersError != null && orders.isEmpty)
            BkErrorBanner(
              message: 'Couldn’t load orders',
              fix: c.ordersError!,
              onRetry: c.loadOrders,
            )
          else if (orders.isEmpty)
            const BkEmptyState(
              icon: Icons.inbox_outlined,
              headline: 'No orders yet',
              body:
                  'New orders from the Marketplace show up here. Pull down to '
                  'refresh.',
            )
          else
            for (final o in orders)
              Padding(
                padding: const EdgeInsets.only(bottom: BkSpace.sm),
                child: _QueueRow(
                  order: o,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => MerchantOrderDetailScreen(
                        controller: c,
                        orderId: o.orderId,
                      ),
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

/// A horizontal chip row to scope the queue by location. "All" plus one chip
/// per distinct location found in the queue.
class _LocationFilterBar extends StatelessWidget {
  const _LocationFilterBar({required this.controller, required this.locations});
  final MerchantController controller;
  final List<MerchantLocation> locations;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 42,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        children: [
          BkChip(
            label: 'All locations',
            iconName: 'globe',
            selected: controller.locationFilter == null,
            onTap: () => controller.setLocationFilter(null),
          ),
          for (final loc in locations) ...[
            const SizedBox(width: BkSpace.sm),
            BkChip(
              label: loc.label,
              selected: controller.locationFilter == loc.id,
              onTap: () => controller.setLocationFilter(loc.id),
            ),
          ],
        ],
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({required this.order, required this.onTap});
  final MerchantOrder order;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final itemCount = order.items.fold<int>(0, (a, b) => a + b.qty);
    return BkCard(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  order.customerLabel == null || order.customerLabel!.isEmpty
                      ? 'Order ${_short(order.orderId)}'
                      : order.customerLabel!,
                  style: BkType.titleSm,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _statusBadge(order.status),
            ],
          ),
          const SizedBox(height: BkSpace.sm),
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              if (order.hasLocation)
                BkBadge(
                  label: (order.locationLabel ?? '').isEmpty
                      ? order.locationId!
                      : order.locationLabel!,
                  tone: BkTone.info,
                  icon: Icons.place_outlined,
                ),
              BkBadge(
                label: order.fulfilment == Fulfilment.pickup
                    ? 'Pickup'
                    : 'Delivery',
                tone: BkTone.neutral,
                icon: order.fulfilment == Fulfilment.pickup
                    ? Icons.storefront_outlined
                    : Icons.local_shipping_outlined,
              ),
              if (itemCount > 0)
                BkBadge(label: '$itemCount item${itemCount == 1 ? '' : 's'}'),
              if (order.amountAsset.isNotEmpty)
                BkBadge(label: '${order.amountAsset} ${order.asset}'),
            ],
          ),
        ],
      ),
    );
  }

  static String _short(String id) =>
      id.length > 6 ? id.substring(id.length - 6) : id;
}

Widget _statusBadge(OrderStatus s) {
  final tone = switch (s) {
    OrderStatus.placed => BkTone.info,
    OrderStatus.accepted || OrderStatus.preparing => BkTone.brand,
    OrderStatus.outForDelivery || OrderStatus.readyForPickup => BkTone.warn,
    OrderStatus.delivered || OrderStatus.pickedUp => BkTone.good,
    OrderStatus.cancelled || OrderStatus.refunded => BkTone.bad,
    OrderStatus.unknown => BkTone.neutral,
  };
  return BkBadge(label: orderStatusLabel(s), tone: tone);
}
