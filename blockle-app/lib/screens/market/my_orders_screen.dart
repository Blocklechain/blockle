// screens/market/my_orders_screen.dart — the customer's own placed orders,
// read from the on-device secure store, so they can reopen the live tracker for
// any order they made on this device. No account needed — the orderId +
// customerToken were saved locally when the order was placed.
library;

import 'package:flutter/material.dart';

import '../../services/order_store.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'order_tracker_screen.dart';

class MyOrdersScreen extends StatefulWidget {
  const MyOrdersScreen({super.key});

  @override
  State<MyOrdersScreen> createState() => _MyOrdersScreenState();
}

class _MyOrdersScreenState extends State<MyOrdersScreen> {
  final SavedOrderStore _store = SavedOrderStore();
  List<SavedOrder> _orders = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await _store.all();
    if (!mounted) return;
    setState(() {
      _orders = list;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'My orders',
      subtitle: 'Orders you placed on this device',
      largeTitle: true,
      scrollable: true,
      child: _loading
          ? const Padding(
              padding: EdgeInsets.only(top: BkSpace.lg),
              child: BkSkeleton(height: 90),
            )
          : _orders.isEmpty
              ? const BkEmptyState(
                  icon: Icons.receipt_long_outlined,
                  headline: 'No orders yet',
                  body:
                      'When you place an order from a store, it shows up here so '
                      'you can track it live.',
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final o in _orders)
                      Padding(
                        padding: const EdgeInsets.only(bottom: BkSpace.sm),
                        child: BkTile(
                          icon: Icons.receipt_long_outlined,
                          title: o.storeName.isEmpty
                              ? 'Order ${_short(o.orderId)}'
                              : o.storeName,
                          subtitle: 'Order ${_short(o.orderId)}',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => OrderTrackerScreen(
                                orderId: o.orderId,
                                token: o.customerToken,
                                storeName: o.storeName,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
    );
  }

  static String _short(String id) =>
      id.length > 8 ? '…${id.substring(id.length - 8)}' : id;
}
