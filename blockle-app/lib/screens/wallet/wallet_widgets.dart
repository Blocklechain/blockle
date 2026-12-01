// wallet_widgets.dart — the small shared pieces the wallet surfaces need that
// the component kit does not own: the ASSET-DETAIL routing hook and the display
// formatters for amounts / addresses / timestamps.
//
// NOTHING `Bk*`-PREFIXED IS DECLARED HERE. A `Bk` name means "the kit owns
// this" (lib/ui), and a screen file that declares one shadows the kit's own and
// silently drops its guarantees — which is exactly what happened: a local
// `BkSparkline` here had no `semanticsLabel`, so the Portfolio trend line was
// colour-only. The sparkline now comes from `lib/ui/charts/sparkline.dart` and
// the magnitude bar from `lib/ui/components.dart` (`BkMeter`).
//
// Everything new here is built on `Bk`'s semantic colour roles plus
// `BkSpace` / `BkRadius` / `BkType` (lib/ui). Pure presentation: no engine
// calls, no money path, no amount math — the formatters only re-shape a string
// that was already computed upstream.
//
// The second half of the file is a COMPATIBILITY LAYER: `WCard`, `SectionHead`,
// `TokenBubble` and `WTag` on the legacy `BotTokens` palette. No wallet surface
// uses them any more (they all use `BkCard` / `BkSectionHeader` / `BkTile` /
// `BkBadge`), but `test/wallet_ui_test.dart` still renders them, so they stay
// until that test is updated. Do not use them in new code.

import 'package:flutter/material.dart';

import '../bots/bots_tokens.dart';

// ===========================================================================
// ASSET DETAIL — the one place an asset row routes to
// ===========================================================================

/// A pointer to one asset the wallet holds, carried into its detail surface.
///
/// Only values the caller already has on screen: nothing here is derived or
/// guessed, and [amount] is a pre-formatted display string, never re-computed.
@immutable
class WalletAsset {
  /// Chain id as the app uses it elsewhere ('block', 'ethereum', 'solana'…).
  final String chain;

  /// Ticker, e.g. 'ETH', 'USDC', 'BLOCK'.
  final String symbol;

  /// Human name when known ("USD Coin").
  final String? name;

  /// Token contract / mint / BLOCK-20 contract id. Null for a native coin.
  final String? contract;

  final int? decimals;
  final String? logoUri;

  /// The holding, already formatted for display (e.g. "1,204.5").
  final String? amount;

  const WalletAsset({
    required this.chain,
    required this.symbol,
    this.name,
    this.contract,
    this.decimals,
    this.logoUri,
    this.amount,
  });

  bool get isToken => (contract ?? '').isNotEmpty;
}

/// The hook the asset detail page registers itself through.
///
/// The detail surface is owned by another screen. Routing through a hook rather
/// than importing it keeps the wallet surfaces independent of it: until a
/// builder is registered, [openWalletAsset] runs the caller's own fallback, so
/// an asset row is never a dead tap.
///
/// The detail surface registers once, at startup:
/// ```dart
/// WalletAssetDetail.register((ctx, asset) => AssetDetailPage(asset: asset));
/// ```
class WalletAssetDetail {
  WalletAssetDetail._();

  static Widget Function(BuildContext context, WalletAsset asset)? _builder;

  /// Point every asset row in the wallet at [builder].
  static void register(
          Widget Function(BuildContext context, WalletAsset asset) builder) =>
      _builder = builder;

  /// True once a detail surface has registered itself.
  static bool get registered => _builder != null;
}

/// Opens [asset]'s detail surface, or runs [fallback] when none is registered.
Future<void> openWalletAsset(
  BuildContext context,
  WalletAsset asset, {
  required VoidCallback fallback,
}) async {
  final builder = WalletAssetDetail._builder;
  if (builder == null) {
    fallback();
    return;
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (ctx) => builder(ctx, asset)),
  );
}

// ===========================================================================
// DISPLAY FORMATTERS
// ===========================================================================

/// Groups the integer digits of an already-exact decimal string and trims the
/// fraction to [maxFrac] places.
///
/// String-only on purpose: the value never passes through a double, so a large
/// token balance cannot lose precision on the way to the screen. The fraction
/// is TRUNCATED, never rounded up, so a balance is never overstated.
String walletFormatAmount(String decimal, {int maxFrac = 6}) {
  var s = decimal.trim();
  if (s.isEmpty) return s;
  final neg = s.startsWith('-') || s.startsWith('−');
  if (neg || s.startsWith('+')) s = s.substring(1);
  s = s.replaceAll(',', '');
  final dot = s.indexOf('.');
  var intPart = dot < 0 ? s : s.substring(0, dot);
  var frac = dot < 0 ? '' : s.substring(dot + 1);
  if (intPart.isEmpty) intPart = '0';
  if (frac.length > maxFrac) frac = frac.substring(0, maxFrac);
  frac = frac.replaceFirst(RegExp(r'0+$'), '');
  final b = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) b.write(',');
    b.write(intPart[i]);
  }
  final out = frac.isEmpty ? b.toString() : '${b.toString()}.$frac';
  return neg ? '-$out' : out;
}

/// Groups a US-dollar figure for display: `$1,204.50`.
///
/// The cents are always kept, zeros included — a money column reads wrong
/// without them.
String walletFormatUsd(double v, {int decimals = 2}) {
  final neg = v < 0;
  final fixed = v.abs().toStringAsFixed(decimals);
  final dot = fixed.indexOf('.');
  final intPart = dot < 0 ? fixed : fixed.substring(0, dot);
  final frac = dot < 0 ? '' : fixed.substring(dot); // includes the '.'
  final b = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) b.write(',');
    b.write(intPart[i]);
  }
  return '${neg ? '-' : ''}\$${b.toString()}$frac';
}

/// "just now" / "14m ago" / "3d ago" / "12 Mar 2026" from a unix timestamp in
/// seconds OR milliseconds (both are in the wild; the magnitude decides).
String walletRelativeTime(num? ts, {DateTime? now}) {
  if (ts == null || ts <= 0) return '';
  final ms = ts > 100000000000 ? ts.toInt() : (ts * 1000).toInt();
  final then = DateTime.fromMillisecondsSinceEpoch(ms);
  final ref = now ?? DateTime.now();
  final d = ref.difference(then);
  if (d.isNegative) return 'just now';
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes}m ago';
  if (d.inHours < 24) return '${d.inHours}h ago';
  if (d.inDays < 7) return '${d.inDays}d ago';
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${then.day} ${months[then.month - 1]} ${then.year}';
}

/// Truncate an address for display (keep head + tail).
String shortAddr(String a) =>
    a.length > 16 ? '${a.substring(0, 8)}…${a.substring(a.length - 4)}' : a;

/// A longer head for the one address the user is asked to recognise (their own).
String shortAddrWide(String a) =>
    a.length > 22 ? '${a.substring(0, 12)}…${a.substring(a.length - 6)}' : a;

// ===========================================================================
// COMPATIBILITY LAYER — legacy BotTokens pieces, still used by the NFTs /
// Connect / Address-book surfaces. Do not use in new code; use the kit.
// ===========================================================================

/// A surface card matching the reference `.card` (surface + line + radius).
///
/// Superseded by `BkCard`. Kept for the surfaces not yet on the kit.
class WCard extends StatelessWidget {
  const WCard({super.key, required this.child, this.padding});
  final Widget child;
  final EdgeInsets? padding;
  @override
  Widget build(BuildContext context) {
    final t = BotTheme.of(context);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: t.surface,
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(BotTokens.radius),
      ),
      child: child,
    );
  }
}

/// The `.sec-head` section header: a title + an optional count pill + trailing.
///
/// Superseded by `BkSectionHeader`.
class SectionHead extends StatelessWidget {
  const SectionHead({super.key, required this.title, this.count, this.trailing});
  final String title;
  final String? count;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) {
    final t = BotTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 24, 2, 11),
      child: Row(children: [
        Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: t.ink)),
        if (count != null) ...[
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
            decoration: BoxDecoration(
              color: t.elevated,
              border: Border.all(color: t.line),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(count!,
                style: TextStyle(fontSize: 12, color: t.inkFaint, fontFamily: kMonoFamily)),
          ),
        ],
        if (trailing != null) ...[const Spacer(), trailing!],
      ]),
    );
  }
}

/// A round token/initials bubble (the `.token` mark).
///
/// Superseded by `AssetIcon` (real brand marks) + `BkIconBadge`.
class TokenBubble extends StatelessWidget {
  const TokenBubble({super.key, required this.label, this.color, this.size = 32});
  final String label;
  final Color? color;
  final double size;
  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color ?? colorForSymbol(label),
        shape: BoxShape.circle,
      ),
      child: Text(
        label.length >= 2 ? label.substring(0, 2).toUpperCase() : label.toUpperCase(),
        style: TextStyle(
            fontSize: size * 0.36, fontWeight: FontWeight.w800, color: Colors.white),
      ),
    );
  }
}

/// A small inline tag/chip (e.g. UNPRICED, ENS, SNS, mchips).
///
/// Superseded by `BkBadge`.
class WTag extends StatelessWidget {
  const WTag(this.label, {super.key, this.color, this.bordered = false, this.mono = false});
  final String label;
  final Color? color;
  final bool bordered;
  final bool mono;
  @override
  Widget build(BuildContext context) {
    final t = BotTheme.of(context);
    final c = color ?? t.inkFaint;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bordered ? null : t.elevated,
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label,
          style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
              fontFamily: mono ? kMonoFamily : null,
              color: c)),
    );
  }
}

/// Deterministic brand-ish color per chain (categorical, from the token set).
///
/// Not used by the kit-based surfaces: a chain's share of the portfolio is
/// encoded by BAR LENGTH in one hue (the kit's `BkMeter`) rather than by a
/// generated hue,
/// so there is no cycled palette and no colour-only legend.
Color colorForChain(String chain, BotTokens t) {
  switch (chain) {
    case 'ethereum':
      return t.kBase;
    case 'solana':
      return t.kTp;
    case 'base':
    case 'arbitrum':
      return t.accent;
    case 'block':
      return t.kSafety;
    default:
      return colorForSymbol(chain);
  }
}

/// A stable pastel from a symbol's hash (used when no brand color applies).
Color colorForSymbol(String s) {
  var h = 0;
  for (final c in s.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  final hue = (h % 360).toDouble();
  return HSLColor.fromAHSL(1, hue, 0.52, 0.55).toColor();
}
