// bots_widgets.dart — the handful of BOTS-SPECIFIC compositions, built entirely
// out of the shared kit (`lib/ui/components.dart` on `lib/ui/tokens.dart` +
// `Bk`'s semantic colour roles). There are no local colours, paddings, radii or
// text styles in this file by design: anything generic (cards, rows, buttons,
// badges, notices, empty/error states) comes straight from the kit.
//
// What lives here is only what the kit cannot know about:
//   • `moneyUsd`      — the bots' signed USD string (pinned by tests).
//   • `usdAmount`     — a labelled, tabular [BkAmount] for a USD figure.
//   • `ModeBadge`     — the PAPER vs LIVE boundary, which must be impossible to
//                       misread: different word, different tone, different icon.
//   • `StatusDot`     — running / paused / stopped, in plain words.
//   • `AllocBar`      — "how much of the cap is in use" meter.
//   • `BotButton`     — a thin adapter onto [BkButton] (kept for callers/tests).
//   • `botFiatAllowed`— the BLOCK/fiat guard applied per BOT, not per asset.

import 'package:flutter/material.dart';

import '../../agent/bots.dart' as b;
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

/// Format a signed USD figure (`+$1,284.60` / `−$12.40`).
///
/// Kept for inline prose ("Capped at $500.") and for the review/confirm copy.
/// For a figure a user READS as a number, prefer [usdAmount], which carries a
/// label and tabular digits.
String moneyUsd(num n, {bool sign = true}) {
  final neg = n < 0;
  final body = '\$${_digits(n)}';
  if (!sign) return neg ? '−$body' : body;
  return neg ? '−$body' : '+$body';
}

/// The grouped, 2-decimal digits of |n| — no currency mark, no sign.
String _digits(num n) {
  final cents = (n.abs() * 100).round();
  final whole = (cents ~/ 100).toString();
  final frac = (cents % 100).toString().padLeft(2, '0');
  final buf = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) buf.write(',');
    buf.write(whole[i]);
  }
  return '$buf.$frac';
}

/// A USD figure as a kit [BkAmount]: tabular digits, a label, and a sign that
/// colours the number good/bad. `symbol: 'USD'` rather than a bare `$` so a
/// number can never be mistaken for a different currency.
///
/// `usd:` is deliberately NOT passed — these figures ARE the fiat value, so
/// there is no second fiat line to render.
BkAmount usdAmount(
  num value, {
  required String label,
  BkAmountSize size = BkAmountSize.body,
  bool signed = true,
  bool alignEnd = false,
  Color? color,
}) =>
    BkAmount(
      amount: _digits(value),
      symbol: 'USD',
      size: size,
      label: label,
      sign: signed ? (value < 0 ? -1 : 1) : null,
      color: color,
      alignEnd: alignEnd,
    );

/// Whether a FIAT figure may be shown for a bot DESCRIBED BY ITS PARTS — a
/// lane plus the tickers it touches.
///
/// THE ONE PLACE THE BOTS RULE IS DECIDED. The standing product rule is that
/// BLOCK and every BLOCK-20 token are shown in BLOCK only — never a USD value,
/// not even one derived through another coin. A bot whose lane is the BLOCK
/// chain, or whose pair has a BLOCK-denominated leg, settles in BLOCK, so any
/// dollar figure about it is exactly such a derived figure.
///
/// This parts-based form exists because the CREATE screen — the one place the
/// user decides how much real money to commit — has no [b.Bot] yet, only a
/// lane, a pair and a profit currency. It used to skip the check entirely for
/// want of a Bot to pass, and priced BLOCK pairs in dollars off a hardcoded
/// table. Any surface that can name the lane and the symbols can ask here.
bool botDraftFiatAllowed({String? lane, Iterable<String?> symbols = const []}) {
  if (!BkFiat.allowed(chain: lane)) return false;
  for (final s in symbols) {
    final t = (s ?? '').trim();
    if (t.isEmpty) continue;
    if (!BkFiat.allowed(symbol: t)) return false;
  }
  return true;
}

/// Whether a FIAT figure may be shown for [bot]. See [botDraftFiatAllowed] —
/// this is the same rule, read off a live bot (see `bots/cockpit_view.dart` and
/// `bots/detail_view.dart`).
bool botFiatAllowed(b.Bot bot) {
  final pc = bot.config['profitCurrency'];
  return botDraftFiatAllowed(
    lane: bot.lane,
    symbols: [
      for (final pair in bot.pairs()) ...pair.toUpperCase().split('/'),
      if (pc is String) pc,
    ],
  );
}

/// The PAPER / LIVE badge. The two states differ by word, tone AND icon so the
/// boundary survives colour-blindness, a greyscale screenshot and a glance.
class ModeBadge extends StatelessWidget {
  const ModeBadge({super.key, required this.live});
  final bool live;

  @override
  Widget build(BuildContext context) => Semantics(
        label: live
            ? 'Live — this bot trades real funds'
            : 'Paper — simulated, no real funds',
        child: BkBadge(
          label: live ? 'Live' : 'Paper',
          tone: live ? BkTone.good : BkTone.info,
          icon: live ? Icons.bolt_rounded : Icons.science_outlined,
        ),
      );
}

/// Run state in plain words: Running / Paused / Stopped.
class StatusDot extends StatelessWidget {
  const StatusDot({super.key, required this.status});
  final String status;

  @override
  Widget build(BuildContext context) {
    final (label, tone) = switch (status) {
      'running' => ('Running', BkTone.good),
      'killed' => ('Stopped', BkTone.bad),
      _ => ('Paused', BkTone.neutral),
    };
    return BkBadge(label: label, tone: tone, dot: true);
  }
}

/// "How much of the cap is in use" meter. One sequential hue; turns bad once
/// the cap is reached so a full bar is never mistaken for a healthy one.
class AllocBar extends StatelessWidget {
  const AllocBar({super.key, required this.fraction, this.over = false});
  final double fraction;
  final bool over;

  @override
  Widget build(BuildContext context) {
    final v = fraction.isFinite ? fraction.clamp(0.0, 1.0) : 0.0;
    return ClipRRect(
      borderRadius: BkRadius.brFull,
      child: SizedBox(
        height: BkSpace.sm - 2,
        child: Stack(children: [
          const Positioned.fill(child: ColoredBox(color: Bk.bgRaised3)),
          FractionallySizedBox(
            widthFactor: v,
            child: ColoredBox(color: over ? Bk.statusBad : Bk.brand),
          ),
        ]),
      ),
    );
  }
}

/// A thin adapter onto the kit's [BkButton], kept so the bots surfaces (and
/// their widget tests) have one short call shape. Everything about the look —
/// height, radius, haptics, tap target — comes from the kit.
class BotButton extends StatelessWidget {
  const BotButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconName,
    this.primary = false,
    this.danger = false,
    this.expand = false,
    this.loading = false,
    this.disabledReason,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final String? iconName;
  final bool primary;
  final bool danger;
  final bool expand;
  final bool loading;
  final String? disabledReason;

  @override
  Widget build(BuildContext context) => BkButton(
        label: label,
        onPressed: onPressed,
        icon: icon,
        iconName: iconName,
        loading: loading,
        expand: expand,
        disabledReason: disabledReason,
        size: expand ? BkButtonSize.regular : BkButtonSize.compact,
        variant: danger
            ? BkButtonVariant.destructive
            : primary
                ? BkButtonVariant.primary
                : BkButtonVariant.secondary,
      );
}
