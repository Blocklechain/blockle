// screens/market/order_checkout_screen.dart — review the cart, choose
// fulfilment (delivery / pickup, constrained to what the store offers), choose
// the crypto to pay in (from the store's accepted assets), set the delivery
// destination for delivery orders, and place the order via POST
// /api/market/order. On success the returned orderId + customerToken are saved
// locally so the tracker can be reopened, and we route to the Next Steps screen.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../controllers/marketplace_controller.dart';
import '../../models/market.dart';
import '../../models/order.dart';
import '../../services/order_service.dart';
import '../../services/order_store.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'order_next_steps_screen.dart';

class OrderCheckoutScreen extends StatefulWidget {
  const OrderCheckoutScreen({
    super.key,
    required this.store,
    required this.items,
  });

  final MarketStore store;
  final List<OrderItem> items;

  @override
  State<OrderCheckoutScreen> createState() => _OrderCheckoutScreenState();
}

class _OrderCheckoutScreenState extends State<OrderCheckoutScreen> {
  final OrderService _service = OrderService();
  final SavedOrderStore _saved = SavedOrderStore();

  late Fulfilment _fulfilment;
  String? _asset;
  final _label = TextEditingController();
  GeoPoint? _dropoff;
  String _dropoffLabel = '';

  bool _placing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Default fulfilment to whatever the store supports (prefer delivery).
    _fulfilment = widget.store.delivery
        ? Fulfilment.delivery
        : widget.store.pickup
            ? Fulfilment.pickup
            : Fulfilment.delivery;
    final assets = widget.store.acceptedAssets;
    if (assets.isNotEmpty) _asset = assets.first;
    // Seed the dropoff from the marketplace controller's pin, if one is set.
    final c = context.read<MarketplaceController>();
    if (c.deliveryAddress != null) {
      _dropoff = c.deliveryAddress;
      _dropoffLabel = c.deliveryLabel.isEmpty ? 'My delivery pin' : c.deliveryLabel;
    }
  }

  @override
  void dispose() {
    _label.dispose();
    _service.dispose();
    super.dispose();
  }

  bool get _supportsBoth => widget.store.delivery && widget.store.pickup;

  bool get _ready {
    if (_asset == null) return false;
    if (_fulfilment == Fulfilment.delivery && _dropoff == null) return false;
    return widget.items.isNotEmpty;
  }

  Future<void> _place() async {
    if (!_ready || _placing) return;
    setState(() {
      _placing = true;
      _error = null;
    });
    OrderCustomer? customer;
    if (_fulfilment == Fulfilment.delivery) {
      customer = OrderCustomer(
        label: _label.text.trim().isEmpty
            ? (_dropoffLabel.isEmpty ? 'Delivery' : _dropoffLabel)
            : _label.text.trim(),
        point: _dropoff,
      );
    }
    final res = await _service.placeOrder(
      slug: widget.store.slug,
      // The chosen location (store detail resolves which branch); omitted on
      // the old single-location shape so the server picks the sole location.
      locationId: widget.store.locationId,
      asset: _asset!,
      fulfilment: _fulfilment,
      items: widget.items,
      customer: customer,
    );
    if (!mounted) return;
    setState(() => _placing = false);
    if (!res.ok || res.data == null) {
      setState(() => _error = res.message ?? 'Could not place your order.');
      return;
    }
    final placed = res.data!;
    // Persist so the customer can reopen the tracker later (fail-soft).
    await _saved.add(SavedOrder(
      orderId: placed.orderId,
      customerToken: placed.customerToken,
      slug: widget.store.slug,
      storeName: widget.store.name,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    ));
    if (!mounted) return;
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => OrderNextStepsScreen(
        placed: placed,
        fulfilment: _fulfilment,
        storeName: widget.store.name,
        slug: widget.store.slug,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final totalItems =
        widget.items.fold<int>(0, (a, b) => a + b.qty);

    return BkScaffold(
      title: 'Checkout',
      subtitle: store.name,
      largeTitle: true,
      scrollable: true,
      footer: BkButton.primary(
        label: _placing ? 'Placing order…' : 'Place order',
        icon: Icons.shopping_bag_outlined,
        loading: _placing,
        onPressed: _ready && !_placing ? _place : null,
        disabledReason: _asset == null
            ? 'This store hasn’t listed a crypto to pay in.'
            : (_fulfilment == Fulfilment.delivery && _dropoff == null)
                ? 'Set a delivery address first.'
                : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: 'Order not placed',
              fix: _error!,
              onDismiss: () => setState(() => _error = null),
            ),
            const SizedBox(height: BkSpace.md),
          ],

          // Cart.
          const BkSectionHeader(title: 'Your cart'),
          BkCard(
            tone: BkCardTone.sunken,
            child: Column(
              children: [
                for (final it in widget.items)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: BkSpace.xs),
                    child: Row(
                      children: [
                        Text('${it.qty}×', style: BkType.amountSm),
                        BkSpace.hMd,
                        Expanded(
                          child: Text(it.name ?? it.productRef,
                              style: BkType.body,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                        ),
                      ],
                    ),
                  ),
                const BkDivider(),
                Padding(
                  padding: const EdgeInsets.only(top: BkSpace.sm),
                  child: Row(
                    children: [
                      const Expanded(
                          child: Text('Items', style: BkType.labelSm)),
                      Text('$totalItems', style: BkType.amount),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Fulfilment.
          const BkSectionHeader(title: 'How do you want it'),
          if (_supportsBoth)
            BkSegmented<Fulfilment>(
              value: _fulfilment,
              onChanged: (f) => setState(() => _fulfilment = f),
              segments: const [
                BkSegment(
                    value: Fulfilment.delivery,
                    label: 'Delivery',
                    icon: Icons.local_shipping_outlined),
                BkSegment(
                    value: Fulfilment.pickup,
                    label: 'Pickup',
                    icon: Icons.storefront_outlined),
              ],
            )
          else
            BkCard(
              tone: BkCardTone.nested,
              child: Row(
                children: [
                  Icon(
                      _fulfilment == Fulfilment.pickup
                          ? Icons.storefront_outlined
                          : Icons.local_shipping_outlined,
                      size: 18),
                  BkSpace.hMd,
                  Text(
                      _fulfilment == Fulfilment.pickup
                          ? 'Pickup only'
                          : 'Delivery only',
                      style: BkType.body),
                ],
              ),
            ),

          if (_fulfilment == Fulfilment.delivery) ...[
            const SizedBox(height: BkSpace.md),
            _DeliveryAddress(
              dropoff: _dropoff,
              label: _dropoffLabel,
              onPick: _pickAddress,
            ),
            const SizedBox(height: BkSpace.md),
            BkField(
              label: 'Delivery note (optional)',
              controller: _label,
              hintText: 'Apartment, gate code, drop at door…',
              maxLines: 1,
            ),
          ],

          // Pay-in asset.
          const BkSectionHeader(
              title: 'Pay in', subtitle: 'The store sets the amount'),
          if (store.acceptedAssets.isEmpty)
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.info_outline_rounded,
              message:
                  'This store hasn’t listed which crypto it accepts yet, so an '
                  'order can’t be placed. Pay them directly with Blockle Pay instead.',
            )
          else
            Wrap(
              spacing: BkSpace.sm,
              runSpacing: BkSpace.sm,
              children: [
                for (final a in store.acceptedAssets)
                  BkChip(
                    label: a,
                    iconName: store.isShielded(a) ? 'shield' : 'coin',
                    selected: _asset == a,
                    onTap: () => setState(() => _asset = a),
                  ),
              ],
            ),
          const SizedBox(height: BkSpace.md),
          const BkNotice(
            tone: BkTone.info,
            icon: Icons.lock_outline_rounded,
            message:
                'You’ll review and sign the payment in Blockle Pay. Nothing is '
                'charged automatically — payment confirmation is coming soon.',
          ),
          const SizedBox(height: BkSpace.xl),
        ],
      ),
    );
  }

  Future<void> _pickAddress() async {
    final c = context.read<MarketplaceController>();
    final latCtl = TextEditingController(
        text: _dropoff?.lat.toStringAsFixed(5) ?? '');
    final lngCtl = TextEditingController(
        text: _dropoff?.lng.toStringAsFixed(5) ?? '');
    await bkShowSheet(
      context,
      title: 'Delivery address',
      subtitle: 'Where should the store deliver your order?',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkButton(
            label: 'Use my current location',
            icon: Icons.my_location_rounded,
            onPressed: () async {
              final ok = await c.useDeviceLocationForAddress();
              if (!ctx.mounted) return;
              if (ok && c.deliveryAddress != null) {
                setState(() {
                  _dropoff = c.deliveryAddress;
                  _dropoffLabel = 'My current location';
                });
                Navigator.of(ctx).maybePop();
              } else {
                bkSnack(ctx, 'Location unavailable',
                    tone: BkTone.warn,
                    fix: 'Enable location, or enter coordinates below.');
              }
            },
          ),
          const SizedBox(height: BkSpace.md),
          Row(
            children: [
              Expanded(
                child: BkField(
                  label: 'Latitude',
                  controller: latCtl,
                  hintText: '37.77',
                  mono: true,
                  keyboardType: const TextInputType.numberWithOptions(
                      signed: true, decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.\-]'))
                  ],
                ),
              ),
              const SizedBox(width: BkSpace.md),
              Expanded(
                child: BkField(
                  label: 'Longitude',
                  controller: lngCtl,
                  hintText: '-122.42',
                  mono: true,
                  keyboardType: const TextInputType.numberWithOptions(
                      signed: true, decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.\-]'))
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton(
          label: 'Save address',
          onPressed: () {
            final lat = double.tryParse(latCtl.text.trim());
            final lng = double.tryParse(lngCtl.text.trim());
            if (lat == null || lng == null || lat.abs() > 90 || lng.abs() > 180) {
              bkSnack(sheetCtx, 'Enter a valid latitude and longitude',
                  tone: BkTone.warn);
              return;
            }
            setState(() {
              _dropoff = GeoPoint(lat, lng);
              _dropoffLabel = 'Delivering to a set pin';
            });
            // Also update the marketplace pin for consistency.
            c.setDeliveryAddress(GeoPoint(lat, lng),
                label: 'Delivering to a set pin');
            Navigator.of(sheetCtx).maybePop();
          },
        ),
      ),
    );
  }
}

class _DeliveryAddress extends StatelessWidget {
  const _DeliveryAddress({
    required this.dropoff,
    required this.label,
    required this.onPick,
  });
  final GeoPoint? dropoff;
  final String label;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final set = dropoff != null;
    return BkTile(
      iconName: null,
      icon: set ? Icons.home_rounded : Icons.add_location_alt_outlined,
      title: set
          ? (label.isEmpty ? 'Delivery address set' : label)
          : 'Set delivery address',
      subtitle: set
          ? '${dropoff!.lat.toStringAsFixed(4)}, ${dropoff!.lng.toStringAsFixed(4)}'
          : 'Required for delivery',
      onTap: onPick,
      chevron: true,
    );
  }
}
