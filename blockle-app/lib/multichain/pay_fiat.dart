// pay_fiat.dart — the LIVE fiat value of a Blockle Pay request, resolved at the
// moment the payer scans it.
//
// WHY THIS IS A SEPARATE, PURE STEP. The request string carries only WHAT is
// owed (asset + amount), never a price — a figure baked into a QR would be
// stale and attacker-controllable (see pay_uri.dart). So the payer's wallet
// resolves the price itself, server-side through the hardened PriceService, and
// this helper turns that price map into the number shown next to the amount.
//
// THE ONE RULE THIS ENFORCES, IN CODE: a BLOCK-denominated asset (native BLOCK
// or any BLOCK-20 / WBLOCK) is NEVER given a USD value — there is no BLOCK/USD
// oracle (docs rule, shared with the other three wallets). Such a request yields
// a quote with `blockDenominated: true` and a null `amountUsd`, and the UI shows
// the amount in BLOCK only. This is exactly the invariant pay_uri.dart promised.
//
// PURE: no Flutter, no network, no clock. It takes the already-resolved price
// map (the key is `priceKey(asset)`) so it is fully unit-testable, and the price
// itself still comes from the SERVER-SIDE PriceService — never from the request.

import 'chains/chain_adapter.dart' show AssetRef;
import 'denomination.dart' show isBlockDenominated;
import 'pay_uri.dart' show PayRequest;
import 'prices.dart' show priceKey;

/// The fiat result of a Blockle Pay request at scan time.
class PayFiatQuote {
  const PayFiatQuote({
    required this.blockDenominated,
    this.unitUsd,
    this.amountUsd,
    this.hasAmount = false,
  });

  /// True when the asset is priced ONLY in BLOCK — the UI must show no $ value.
  final bool blockDenominated;

  /// Live USD price of ONE whole unit of the asset, or null when unresolved or
  /// BLOCK-denominated.
  final double? unitUsd;

  /// Live USD value of (amount × unitUsd), or null when the request has no
  /// amount, the price is unresolved, or the asset is BLOCK-denominated.
  final double? amountUsd;

  /// True when the request carried a concrete amount (vs an open "pay me").
  final bool hasAmount;

  /// A USD figure can be shown only for a non-BLOCK asset with a concrete,
  /// resolved value.
  bool get showsFiat => !blockDenominated && amountUsd != null;
}

/// Compute the fiat quote for [req] from an already-resolved [prices] map
/// (keyed by [priceKey]). Never fabricates a price; an unresolved asset simply
/// yields null USD fields. The caller shows [PayFiatQuote.amountUsd] next to the
/// amount — or, for a BLOCK-denominated request, shows nothing.
PayFiatQuote payFiatQuote(PayRequest req, Map<String, double> prices) {
  final AssetRef asset = req.asset;

  // THE RULE: BLOCK / BLOCK-20 / WBLOCK get no USD value, full stop.
  if (isBlockDenominated(asset: {
    'chain': asset.chain,
    'symbol': asset.symbol,
    'kind': asset.kind,
    if (asset.address != null) 'address': asset.address,
  })) {
    return PayFiatQuote(blockDenominated: true, hasAmount: req.hasAmount);
  }

  final unit = prices[priceKey(asset)];
  double? amountUsd;
  if (unit != null && unit > 0 && req.hasAmount) {
    final amt = double.tryParse(req.amount!);
    if (amt != null && amt > 0) amountUsd = amt * unit;
  }
  return PayFiatQuote(
    blockDenominated: false,
    unitUsd: unit,
    amountUsd: amountUsd,
    hasAmount: req.hasAmount,
  );
}
