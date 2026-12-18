// swap_price_logic.dart — pure, widget-free helpers for the cross-chain swap
// maker form: the "Set market price" math and the relayer-settlement gate.
//
// Kept out of the screen so it can be unit-tested without a Flutter binding and
// so the two rules it encodes stay honest:
//   • a "want" is only ever computed from two REAL USD prices — never a
//     fabricated rate. BLOCK (which has NO USD oracle) is priced off the app's
//     bonding curve, passed in here as a plain number by the caller.
//   • the chain pickers OFFER the Blockle-family coins even when the relayer
//     can't settle them yet, but POSTING is gated on the live settleable set —
//     the UI must guide the user to Send instead, never fake a settlement.
library;

/// Resolve the USD price to use for one leg of the market-price calc.
///
/// [isBlock] marks a BLOCK-denominated asset (BLOCK / WBLOCK / any BLOCK-20):
/// there is no BLOCK/USD oracle, so its price comes from the bonding curve,
/// supplied as [blockUsd]. Everything else uses [oracleUsd] (the PriceService
/// result), which is null when the asset can't be priced. Returns null when the
/// chosen source is missing or non-positive — the caller then disables the
/// button rather than inventing a rate.
double? resolveUsd({
  required bool isBlock,
  required double blockUsd,
  required double? oracleUsd,
}) {
  if (isBlock) return blockUsd > 0 ? blockUsd : null;
  return (oracleUsd != null && oracleUsd > 0) ? oracleUsd : null;
}

/// The maker "want" amount at the live market rate: give × (fromUsd / toUsd),
/// all in whole (human) units. Returns null — meaning "no market price, keep
/// the field manual" — when the give is non-positive or either side is
/// unpriceable. Never returns a guessed value.
double? marketWant({
  required double giveAmount,
  required double? fromUsd,
  required double? toUsd,
}) {
  if (giveAmount <= 0) return null;
  if (fromUsd == null || fromUsd <= 0) return null;
  if (toUsd == null || toUsd <= 0) return null;
  return giveAmount * (fromUsd / toUsd);
}

/// Whether the "Set market price" button can do anything yet: a positive give
/// and both sides priceable. Pure mirror of [marketWant] != null, but takes the
/// already-resolved USD prices so the screen can compute it synchronously for
/// the enabled/disabled state.
bool canSetMarketPrice({
  required double giveAmount,
  required double? fromUsd,
  required double? toUsd,
}) =>
    marketWant(giveAmount: giveAmount, fromUsd: fromUsd, toUsd: toUsd) != null;

/// The relayer can settle [chain] right now.
///
/// An EMPTY [liveChains] means the live set hasn't loaded (or a transient fetch
/// failure) — treated as settleable so a blip never blocks a real swap. Once
/// loaded, only its members settle; everything else is gated.
bool chainSettleable(Set<String> liveChains, String? chain) {
  if (chain == null) return false;
  if (liveChains.isEmpty) return true;
  return liveChains.contains(chain);
}

/// Both legs of the pair are settleable (post-order is allowed).
bool pairSettleable(Set<String> liveChains, String? from, String? to) =>
    chainSettleable(liveChains, from) && chainSettleable(liveChains, to);

/// The chains to OFFER in the pickers.
///
/// Before the live set loads ([liveChains] empty) everything shows. Once it
/// loads we show the settleable chains PLUS [alwaysOffer] (the Blockle-family
/// coins — BLOCK/ZKAS/KAS/ZEC): they stay selectable so the user can see the
/// market rate and get pointed at Send, rather than being silently hidden.
/// Other non-settleable chains remain filtered out (unchanged behaviour).
List<String> offeredChains(
  List<String> allChains,
  Set<String> liveChains,
  Set<String> alwaysOffer,
) {
  if (liveChains.isEmpty) return allChains;
  return allChains
      .where((c) => liveChains.contains(c) || alwaysOffer.contains(c))
      .toList();
}

/// The Blockle-family coins always offered in the pickers even when the relayer
/// can't settle them yet. (Chain ids, matching kDisplayChains / the registry.)
const Set<String> kAlwaysOfferChains = {'block', 'zkas', 'kaspa', 'zcash'};
