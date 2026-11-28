// screens/exchange/exchange_ui.dart — the pieces every exchange section shares.
//
// THE INVARIANTS THESE WIDGETS EXIST TO ENFORCE are the ones exchange.js is
// built around (exchange.js:8-28), and they are all about a custodial venue
// that holds real money:
//
//   * unknown renders as an EM DASH, never as 0;
//   * a failed list prints its error INSIDE the list — an empty table reads as
//     "you have nothing", which is a lie about someone's money;
//   * a closed chain or a refused action shows the server's REASON, never a
//     blank;
//   * the LIVE badge fails closed: TESTNET unless /public/status says live.
//
// They are widgets rather than conventions so a later section cannot forget.
//
// WHAT THEY ARE MADE OF, SINCE THE DESIGN SYSTEM LANDED. Every one of these is
// now a thin adapter over `lib/ui/components.dart`: ExCard is a BkCard, ExPill
// is a BkBadge, ExError is a BkErrorBanner, the auth gate is a BkEmptyState.
// The names stay because eleven sections call them and because they carry the
// venue's rules in their signatures — but there is no second visual language
// behind them any more, and no raw hex or raw padding anywhere in this file.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/exchange_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import '../account_auth_screen.dart';
import 'section_table.dart';

/// Unknown. Not zero, not blank, not "0.00".
const String kEmDash = '—';

/// Render a figure the venue may not have: null becomes an em dash.
String fig(Object? v) {
  if (v == null) return kEmDash;
  final s = v.toString().trim();
  return s.isEmpty ? kEmDash : s;
}

/// A PRICE OR SIZE AS THE VENUE WROTE IT, falling back to the parsed number
/// only when the string is missing.
///
/// THIS IS NOT COSMETIC. `Object.toString()` on a Dart double goes exponential
/// below 1e-6, so a venue price of `0.00000012` — the live quote on every
/// BLOCK-quoted cheap coin, all of which carry 8 decimal places — rendered as
/// `1.2e-7`, and `1234567.00000000` rendered as `1234567.0`. The tape printed
/// the venue's string while the header two lines above printed the exponential
/// for the SAME price. Every display of a price or a size goes through here or
/// through [exFixed]; nothing renders a bare `num`.
String figStr(String? text, [Object? numeric]) {
  final t = text?.trim();
  if (t != null && t.isNotEmpty) return t;
  if (numeric is num) return exFixed(numeric, 8);
  return fig(numeric);
}

/// A COMPUTED figure — a mid, an order value, a fee estimate — as fixed point.
///
/// Never exponential and never a float's full 17 digits: `(a + b) / 2` on two
/// 8-place prices produces `1.2000000000000002e-7`, which is not a price anyone
/// can read or check. [decimals] is the market's own scale, so the figure comes
/// out in the same shape the venue publishes.
String exFixed(num? v, int decimals) {
  if (v == null) return kEmDash;
  final d = decimals < 0 ? 0 : (decimals > 18 ? 18 : decimals);
  final s = v.toDouble();
  if (s.isNaN || s.isInfinite) return kEmDash;
  return s.toStringAsFixed(d);
}

/// How loud a piece of venue state is. Four levels, mapped straight onto the
/// design system's semantic status roles — there is no exchange-only palette.
enum ExTone { plain, good, warn, bad }

/// The kit tone an [ExTone] is.
BkTone exBkTone(ExTone t) => switch (t) {
      ExTone.good => BkTone.good,
      ExTone.warn => BkTone.warn,
      ExTone.bad => BkTone.bad,
      ExTone.plain => BkTone.neutral,
    };

Color toneColor(ExTone t) => switch (t) {
      ExTone.good => Bk.statusGood,
      ExTone.warn => Bk.statusWarn,
      ExTone.bad => Bk.statusBad,
      ExTone.plain => Bk.textSecondary,
    };

/// The section-content card: a [BkCard] under the name eleven sections call.
///
/// Full width on purpose — callers put these in plain `Column`s whose default
/// cross-axis alignment would otherwise shrink-wrap them.
class ExCard extends StatelessWidget {
  const ExCard(
      {super.key, required this.child, this.tone = ExTone.plain, this.padding});
  final Widget child;
  final ExTone tone;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final pad = padding ?? BkSpace.cardInsets;
    // KIT GAP, stated rather than worked around: BkCardTone has raised /
    // nested / sunken / brand / warn / bad but no `good`. A venue that just
    // said yes ("withdrawal submitted", "ladder placed") needs one, so this
    // builds the same shape out of the same tokens until the kit grows it.
    if (tone == ExTone.good) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: Bk.statusGoodWash,
          borderRadius: BkRadius.brLg,
          border: Border.all(color: Bk.statusGood),
        ),
        child: Padding(
          padding: pad,
          child: SizedBox(width: double.infinity, child: child),
        ),
      );
    }
    return SizedBox(
      width: double.infinity,
      child: BkCard(
        tone: switch (tone) {
          ExTone.warn => BkCardTone.warn,
          ExTone.bad => BkCardTone.bad,
          _ => BkCardTone.raised,
        },
        padding: pad,
        child: child,
      ),
    );
  }
}

/// A small state pill: open / filled / confirming / closed.
class ExPill extends StatelessWidget {
  const ExPill(this.text, {super.key, this.tone = ExTone.plain});
  final String text;
  final ExTone tone;

  @override
  Widget build(BuildContext context) =>
      BkBadge(label: text, tone: exBkTone(tone));
}

/// The content pane's own header. The rail's 8-glyph label is a locator; THIS
/// is the title, and it is also where an exact count belongs ("3 waiting to
/// confirm") because the rail only ever draws a dot.
class ExHeader extends StatelessWidget {
  const ExHeader({super.key, required this.title, this.note, this.trailing});
  final String title;
  final String? note;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: BkSpace.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: BkType.title),
                if (note != null) ...[
                  const SizedBox(height: BkSpace.xs),
                  Text(note!, style: BkType.bodySm),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[BkSpace.hSm, trailing!],
        ],
      ),
    );
  }
}

/// A section's scrolling body.
///
/// A half-gutter on the left, not the full page gutter: the rail and its
/// divider already supply the visual inset, which leaves 299pt of usable
/// content width on a 390pt phone. Every layout in this tab is designed against
/// that number.
class ExBody extends StatelessWidget {
  const ExBody({super.key, required this.children, this.controller});
  final List<Widget> children;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(
          BkSpace.md, BkSpace.md, BkSpace.lg, BkSpace.xxxl),
      children: children,
    );
  }
}

/// A section whose content a later step fills in.
///
/// It names the feature, says plainly that it is not in this build, and lists
/// what will be there — including the gates, where the section moves money. A
/// placeholder that implied the feature was broken, or that a gate might be
/// skippable, would be worse than no placeholder at all.
class ExPlaceholder extends StatelessWidget {
  const ExPlaceholder({
    super.key,
    required this.title,
    required this.summary,
    this.willInclude = const <String>[],
    this.caution,
  });

  final String title;
  final String summary;
  final List<String> willInclude;

  /// A money-moving section's gates, stated here so the absence of the screen
  /// is never read as the absence of the rule.
  final String? caution;

  @override
  Widget build(BuildContext context) {
    return ExBody(children: [
      ExHeader(title: title, note: summary),
      const BkEmptyState(
        icon: Icons.construction_outlined,
        compact: true,
        headline: 'Not in this build yet',
        body: 'The rail is wired and this section has its place in it; the '
            'screen itself lands in a later step. Nothing here is hidden '
            'behind a paywall or a switch — it simply is not built.',
      ),
      if (willInclude.isNotEmpty) ...[
        const BkSectionHeader(title: 'What will be here'),
        BkTileGroup(
          children: [
            for (final w in willInclude)
              BkTile(title: w, icon: Icons.circle_outlined, chevron: false),
          ],
        ),
      ],
      if (caution != null) ...[
        BkSpace.gapLg,
        BkNotice(
          message: caution!,
          tone: BkTone.warn,
          icon: Icons.lock_outline,
        ),
      ],
    ]);
  }
}

/// The signed-out treatment, PER SECTION rather than as the web's full-screen
/// curtain — precisely so the rail stays usable. Markets, Trade (read-only),
/// Fees and Venue work signed out; the account sections show this.
class ExAuthGate extends StatelessWidget {
  const ExAuthGate({super.key, required this.section});
  final ExchangeSection section;

  @override
  Widget build(BuildContext context) {
    return ExBody(children: [
      ExHeader(title: section.name),
      BkEmptyState(
        icon: Icons.lock_outline,
        headline: 'This part needs your Blockle account',
        body: 'Markets, prices and reserves are public; balances, orders and '
            'withdrawals need your account. The exchange has no separate '
            'login — it uses the Blockle account this app already signs in to.',
        actionLabel: 'Sign in',
        onAction: () async {
          final c = context.read<ExchangeController>();
          final ok = await requireAccount(context,
              reason: 'Sign in to use ${section.name.toLowerCase()} '
                  'on the Blockle exchange.');
          if (ok) await c.loadAccount();
        },
      ),
    ]);
  }
}

/// An error that must never degrade to an empty list.
///
/// A [BkErrorBanner], which cannot be built without a next step — so every
/// failed read on this tab either offers a retry or says in words what to do.
class ExError extends StatelessWidget {
  const ExError({
    super.key,
    required this.what,
    required this.message,
    this.onRetry,
  });

  /// What failed, in the user's terms ("your balance", "the order book").
  final String what;
  final String message;

  /// Re-run the read that failed. Supplied wherever the caller holds the
  /// loader; a retry the user can press beats a screen they have to leave.
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    return BkErrorBanner(
      message: 'Could not read $what',
      // The venue's own sentence first, then the reassurance — a display
      // failure says nothing about the money, and a customer reading
      // "could not read your balance" needs to be told that in the same breath.
      fix: '$message\n\nThis is a display problem — it says nothing about '
          'your funds.',
      onRetry: onRetry,
    );
  }
}
