// screens/market/store_widgets.dart — small shared widgets for the Marketplace
// surfaces (kept here so both the browse list and the store detail render an
// asset's private/shielded badge identically).
library;

import 'package:flutter/widgets.dart';

import '../../models/market.dart';
import '../../ui/components.dart';

/// Renders accepted-asset pills for a store. Shielded assets (ZKAS / ZEC /
/// BLOCK, plus anything the server marks private for the store) carry a shield
/// icon and the brand tone so "this payment is private" reads at a glance.
class AssetPills {
  static List<Widget> build(MarketStore store, {int max = 99}) {
    final assets = store.acceptedAssets;
    final shown = assets.take(max).toList();
    final extra = assets.length - shown.length;
    return [
      for (final a in shown)
        BkBadge(
          label: a,
          tone: store.isShielded(a) ? BkTone.brand : BkTone.neutral,
          iconName: store.isShielded(a) ? 'shield' : null,
        ),
      if (extra > 0) BkBadge(label: '+$extra', tone: BkTone.neutral),
    ];
  }
}
