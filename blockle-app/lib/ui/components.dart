// ui/components.dart — the Blockle component kit.
//
// Every repeated shape in the wallet lives here exactly once. If a screen needs
// a card, a row, a button, an amount, a sheet, a loading state, an empty state
// or an error state, it imports this file instead of hand-rolling one. That is
// the whole point: 58 surfaces, one visual language.
//
// Built only from `Bk` (colour, lib/theme.dart) and `tokens.dart` /
// `motion.dart`. No raw hex, no raw numbers, no new dependencies.
//
// HOUSE RULES these widgets enforce for you:
//   • 44pt minimum tap target on everything tappable.
//   • Haptics on press, reduced-motion honoured, SafeArea honoured.
//   • Numbers render with tabular figures and a label.
//   • A BLOCK / BLOCK-20 amount can never show a fiat value — [BkAmount] drops
//     the fiat argument on the floor (and asserts in debug) when the asset is
//     BLOCK-denominated. The rule is structural; callers cannot forget it.
//
// See lib/ui/README.md.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../multichain/denomination.dart';
import '../theme.dart';
import 'app_icons.dart';
import 'motion.dart';
import 'tokens.dart';

// ===========================================================================
// internal helpers
// ===========================================================================

/// Resolves a Blockle vector-icon name to a widget, or null when the name is
/// not in the set. Callers pass `iconName:` for brand icons and `icon:` for a
/// Material glyph (chevrons, close, paste) — we never use emoji as iconography.
Widget? _icon(String? name, {double size = 20, Color? color}) {
  if (name == null) return null;
  final n = AppIcons.resolveName(name) ?? name;
  if (!AppIcons.has(n)) return null;
  return AppIcons.icon(n, size: size, color: color);
}

/// Groups the integer part of a number string with thin separators.
/// Display formatting only — it never touches the value.
String _group(String intDigits) {
  if (intDigits.length <= 3) return intDigits;
  final b = StringBuffer();
  for (var i = 0; i < intDigits.length; i++) {
    if (i > 0 && (intDigits.length - i) % 3 == 0) b.write(',');
    b.write(intDigits[i]);
  }
  return b.toString();
}

// ===========================================================================
// BkScaffold
// ===========================================================================

/// The page frame every screen uses.
///
/// Gives you: SafeArea, the one page gutter ([BkSpace.page]), an optional large
/// title with an automatic back affordance, an optional sticky [footer] for the
/// primary action (so it is always reachable one-handed), and optional
/// pull-to-refresh.
///
/// Use `BkScaffold(child: …)` for a form or a short page, and
/// `BkScaffold.slivers(slivers: […])` for a long list.
///
/// When NOT to use it: inside a bottom sheet or a dialog (use [BkSheet]), and
/// for the root tab shell, which owns its own navigation chrome.
class BkScaffold extends StatelessWidget {
  /// Page title. Rendered as a large title unless [largeTitle] is false.
  final String? title;

  /// One short line under the title. Say what the page is for in plain words.
  final String? subtitle;

  /// Trailing header controls. Keep to two; more belongs in a menu.
  final List<Widget> actions;

  /// Replaces the automatic back button.
  final Widget? leading;

  /// Hide the automatic back button even when the route can pop.
  final bool showBack;

  final bool largeTitle;

  /// Body for the box variant. Exactly one of [child] / [slivers] is set.
  final Widget? child;

  /// Body for the list variant.
  final List<Widget>? slivers;

  /// Sticky bottom bar. Put the single primary action here.
  final Widget? footer;

  /// Apply the standard page gutter to [child]. Turn off for full-bleed pages.
  final bool padded;

  /// Wrap [child] in a scroll view. Leave false when [child] scrolls itself.
  final bool scrollable;

  /// Pull-to-refresh. Only meaningful with [scrollable] or [slivers].
  final Future<void> Function()? onRefresh;

  final Color? background;

  const BkScaffold({
    super.key,
    this.title,
    this.subtitle,
    this.actions = const [],
    this.leading,
    this.showBack = true,
    this.largeTitle = true,
    required Widget this.child,
    this.footer,
    this.padded = true,
    this.scrollable = false,
    this.onRefresh,
    this.background,
  }) : slivers = null;

  const BkScaffold.slivers({
    super.key,
    this.title,
    this.subtitle,
    this.actions = const [],
    this.leading,
    this.showBack = true,
    this.largeTitle = true,
    required List<Widget> this.slivers,
    this.footer,
    this.padded = true,
    this.onRefresh,
    this.background,
  })  : child = null,
        scrollable = true;

  bool _canPop(BuildContext context) =>
      showBack && leading == null && Navigator.of(context).canPop();

  Widget? _header(BuildContext context) {
    final back = _canPop(context);
    final hasTopRow = back || leading != null || actions.isNotEmpty;
    final hasTitle = (title ?? '').isNotEmpty;
    if (!hasTopRow && !hasTitle) return null;

    final compactTitle = hasTitle && !largeTitle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hasTopRow || compactTitle)
          Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: BkSpace.sm, vertical: BkSpace.xs),
            child: Row(
              children: [
                if (leading != null)
                  leading!
                else if (back)
                  BkIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  )
                else
                  const SizedBox(width: BkSpace.sm),
                if (compactTitle)
                  Expanded(
                    child: Text(
                      title!,
                      style: BkType.titleSm,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                else
                  const Spacer(),
                ...actions,
              ],
            ),
          ),
        if (hasTitle && largeTitle)
          Padding(
            padding: const EdgeInsets.only(
              left: BkSpace.page,
              right: BkSpace.page,
              top: BkSpace.xs,
              bottom: BkSpace.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title!, style: BkType.display),
                if ((subtitle ?? '').isNotEmpty) ...[
                  BkSpace.gapXs,
                  Text(subtitle!, style: BkType.bodySm),
                ],
              ],
            ),
          )
        else if ((subtitle ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, 0, BkSpace.page, BkSpace.md),
            child: Text(subtitle!, style: BkType.bodySm),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget content;
    if (slivers != null) {
      content = CustomScrollView(
        slivers: [
          if (padded)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, 0, BkSpace.page, BkSpace.xl),
              sliver: SliverMainAxisGroup(slivers: slivers!),
            )
          else
            SliverMainAxisGroup(slivers: slivers!),
        ],
      );
    } else {
      content = padded
          ? Padding(
              padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
              child: child!,
            )
          : child!;
      if (scrollable) {
        content = SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: BkSpace.xl),
          child: content,
        );
      }
    }

    if (onRefresh != null) {
      content = BkPullToRefresh(onRefresh: onRefresh!, child: content);
    }

    final head = _header(context);

    return Scaffold(
      backgroundColor: background ?? Bk.bgBase,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (head != null) head,
            Expanded(child: content),
          ],
        ),
      ),
      bottomNavigationBar: footer == null ? null : BkFooterBar(child: footer!),
    );
  }
}

/// Sticky bottom action bar: hairline, page gutter, bottom safe area.
///
/// Use for the ONE primary action of a page. When NOT to use it: for two
/// competing primary actions — pick one, demote the other to a link.
class BkFooterBar extends StatelessWidget {
  final Widget child;
  const BkFooterBar({super.key, required this.child});

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: const BoxDecoration(
          color: Bk.bgBase,
          border: Border(top: BorderSide(color: Bk.borderHair)),
          boxShadow: BkElev.overlay,
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.md),
            child: child,
          ),
        ),
      );
}

// ===========================================================================
// BkCard
// ===========================================================================

enum BkCardTone {
  /// Default: raised surface, hairline border.
  raised,

  /// Nested inside another card.
  nested,

  /// Recessed well — read-only detail, quoted content.
  sunken,

  /// Brand-washed: the one selected/active card on a screen.
  brand,

  /// Caution content (unconfirmed, needs attention).
  warn,

  /// Problem content (failed, blocked).
  bad,
}

/// A surface that groups related content.
///
/// Use for: a block of related rows, a form section, a summary.
/// When NOT to use it: do not wrap every single widget on a page in one. A
/// page of identical rounded rectangles has no hierarchy — prefer a
/// [BkSectionHeader] plus plain content, and reserve cards for things that
/// genuinely belong in one box.
class BkCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final BkCardTone tone;
  final bool shadow;
  final double radius;
  final String? semanticLabel;

  const BkCard({
    super.key,
    required this.child,
    this.padding = BkSpace.cardInsets,
    this.onTap,
    this.tone = BkCardTone.raised,
    this.shadow = false,
    this.radius = BkRadius.lg,
    this.semanticLabel,
  });

  (Color, Color) get _colors => switch (tone) {
        BkCardTone.raised => (Bk.bgRaised, Bk.borderHair),
        BkCardTone.nested => (Bk.bgRaised2, Bk.borderHair),
        BkCardTone.sunken => (Bk.bgSunken, Bk.borderHair),
        BkCardTone.brand => (Bk.brandWash, Bk.brandWash2),
        BkCardTone.warn => (Bk.statusWarnWash, Bk.statusWarn),
        BkCardTone.bad => (Bk.statusBadWash, Bk.statusBad),
      };

  @override
  Widget build(BuildContext context) {
    final (fill, line) = _colors;
    final box = DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: line),
        boxShadow: shadow ? BkElev.card : BkElev.flat,
      ),
      child: Padding(padding: padding, child: child),
    );
    if (onTap == null) return box;
    return BkPressable(
      onTap: onTap,
      semanticLabel: semanticLabel,
      child: box,
    );
  }
}

// ===========================================================================
// BkSectionHeader / BkDivider
// ===========================================================================

/// The label above a group of content. Cheaper than a card and it creates real
/// hierarchy.
///
/// When NOT to use it: as a page title (that is [BkScaffold.title]).
class BkSectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;

  /// Optional trailing text action ("See all", "Manage").
  final String? actionLabel;
  final VoidCallback? onAction;

  /// A trailing widget instead of a text action.
  final Widget? trailing;

  final EdgeInsetsGeometry padding;

  const BkSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.actionLabel,
    this.onAction,
    this.trailing,
    this.padding =
        const EdgeInsets.only(top: BkSpace.xl, bottom: BkSpace.sm),
  });

  @override
  Widget build(BuildContext context) => Padding(
        padding: padding,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: BkType.titleSm),
                  if ((subtitle ?? '').isNotEmpty) ...[
                    const SizedBox(height: BkSpace.xxs),
                    Text(subtitle!, style: BkType.caption),
                  ],
                ],
              ),
            ),
            if (trailing != null)
              trailing!
            else if (actionLabel != null && onAction != null)
              BkButton(
                label: actionLabel!,
                variant: BkButtonVariant.ghost,
                size: BkButtonSize.compact,
                onPressed: onAction,
              ),
          ],
        ),
      );
}

/// A hairline. Use between rows of the same group; never between sections (use
/// space instead).
class BkDivider extends StatelessWidget {
  final double indent;
  const BkDivider({super.key, this.indent = 0});

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(left: indent),
        child: const Divider(height: 1, thickness: 1, color: Bk.borderHair),
      );
}

// ===========================================================================
// BkMeter — one row's share of a total
// ===========================================================================

/// A thin single-hue magnitude bar. Length encodes the share, so the colour
/// carries no meaning and stays constant across rows (no rainbow legend).
///
/// Use for: a holding's or a chain's share of a portfolio, beside the
/// percentage that carries the absolute figure. When NOT to use it: as a
/// progress indicator for work in flight (that is [BkSkeleton] or a button's
/// own loading state), and never as the only reading of a value — the number
/// stays on screen next to it.
class BkMeter extends StatelessWidget {
  const BkMeter({
    super.key,
    required this.fraction,
    this.color,
    this.height = 6,
  });

  /// 0…1. Clamped, and never drawn thinner than a visible sliver.
  final double fraction;
  final Color? color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final f = fraction.isFinite ? fraction.clamp(0.0, 1.0) : 0.0;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: Stack(
          children: [
            const Positioned.fill(child: ColoredBox(color: Bk.bgRaised3)),
            FractionallySizedBox(
              widthFactor: f <= 0 ? 0.0 : (f < 0.015 ? 0.015 : f),
              alignment: Alignment.centerLeft,
              child: ColoredBox(color: color ?? Bk.brand),
            ),
          ],
        ),
      ),
    );
  }
}

// ===========================================================================
// BkIconBadge
// ===========================================================================

/// The rounded icon container used as a leading element on rows and empty
/// states. Keeps every leading icon the same size and optical weight.
class BkIconBadge extends StatelessWidget {
  final String? iconName;
  final IconData? icon;
  final Widget? custom;
  final Color? color;
  final Color? fill;
  final double size;

  const BkIconBadge({
    super.key,
    this.iconName,
    this.icon,
    this.custom,
    this.color,
    this.fill,
    this.size = 38,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? Bk.textSecondary;
    final glyph = custom ??
        _icon(iconName, size: size * 0.52, color: c) ??
        Icon(icon ?? Icons.circle_outlined, size: size * 0.52, color: c);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: fill ?? Bk.bgRaised2,
        borderRadius: BorderRadius.circular(size * 0.32),
        border: Border.all(color: Bk.borderHair),
      ),
      child: glyph,
    );
  }
}

// ===========================================================================
// BkTile / BkListRow / BkTileGroup
// ===========================================================================

/// One row of a list: leading icon, title, subtitle, trailing value/chevron.
///
/// This is the workhorse — balances, settings, activity, address book, bots.
/// `BkListRow` is the same widget under a second name.
///
/// When NOT to use it: for a tappable block with its own internal layout (use
/// [BkCard] with `onTap`), and never for a destructive action unless
/// `destructive: true`, which recolours it and demands a confirm step.
class BkTile extends StatelessWidget {
  final String title;
  final String? subtitle;

  /// Brand vector icon name (see AppIcons).
  final String? iconName;

  /// Material glyph, when no brand icon fits.
  final IconData? icon;

  /// Fully custom leading widget (asset logo, avatar).
  final Widget? leading;

  /// Trailing content. Prefer a [BkAmount] for numbers so figures stay tabular.
  final Widget? trailing;

  /// Plain trailing text (right-aligned, secondary). Ignored if [trailing] set.
  final String? value;

  /// Small line under [value].
  final String? valueSub;

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// Show the disclosure chevron. Defaults to true when [onTap] is set and
  /// there is no [trailing].
  final bool? chevron;

  /// Recolours the row and its icon as destructive. Pair with
  /// [bkConfirmDestructive] — never fire straight from the tap.
  final bool destructive;

  final bool enabled;
  final EdgeInsetsGeometry padding;

  const BkTile({
    super.key,
    required this.title,
    this.subtitle,
    this.iconName,
    this.icon,
    this.leading,
    this.trailing,
    this.value,
    this.valueSub,
    this.onTap,
    this.onLongPress,
    this.chevron,
    this.destructive = false,
    this.enabled = true,
    this.padding = BkSpace.rowInsets,
  });

  @override
  Widget build(BuildContext context) {
    final titleColor = !enabled
        ? Bk.textTertiary
        : destructive
            ? Bk.statusBad
            : Bk.textPrimary;
    final showChevron =
        chevron ?? (onTap != null && trailing == null && value == null);

    final lead = leading ??
        (iconName != null || icon != null
            ? BkIconBadge(
                iconName: iconName,
                icon: icon,
                color: destructive ? Bk.statusBad : Bk.textSecondary,
                fill: destructive ? Bk.statusBadWash : Bk.bgRaised2,
              )
            : null);

    Widget? tail = trailing;
    if (tail == null && (value != null || valueSub != null)) {
      tail = Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (value != null) Text(value!, style: BkType.amount),
          if (valueSub != null) ...[
            const SizedBox(height: BkSpace.xxs),
            Text(valueSub!, style: BkType.caption),
          ],
        ],
      );
    }

    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: BkSpace.tap),
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            if (lead != null) ...[lead, BkSpace.hMd],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: BkType.titleSm.copyWith(color: titleColor),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if ((subtitle ?? '').isNotEmpty) ...[
                    const SizedBox(height: BkSpace.xxs),
                    Text(
                      subtitle!,
                      style: BkType.bodySm,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            if (tail != null) ...[BkSpace.hMd, tail],
            if (showChevron) ...[
              const SizedBox(width: BkSpace.xs),
              const Icon(Icons.chevron_right_rounded,
                  size: 20, color: Bk.textTertiary),
            ],
          ],
        ),
      ),
    );

    if (onTap == null && onLongPress == null) return row;
    return BkPressable(
      onTap: enabled ? onTap : null,
      onLongPress: enabled ? onLongPress : null,
      pressedScale: 0.995,
      child: row,
    );
  }
}

/// [BkTile] under the name that reads better in list code.
typedef BkListRow = BkTile;

/// A grouped list: one card, hairline-separated rows, no double borders.
///
/// Use for settings and any set of rows that belong together. When NOT to use
/// it: for a long scrolling feed (use plain [BkTile]s in a sliver list — a
/// 200-row card looks like a mistake).
class BkTileGroup extends StatelessWidget {
  final List<Widget> children;

  /// Optional label above the group.
  final String? header;
  final String? footer;
  final double indent;

  const BkTileGroup({
    super.key,
    required this.children,
    this.header,
    this.footer,
    this.indent = 0,
  });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) rows.add(BkDivider(indent: indent + BkSpace.lg));
      rows.add(children[i]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if ((header ?? '').isNotEmpty) BkSectionHeader(title: header!),
        ClipRRect(
          borderRadius: BkRadius.brLg,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Bk.bgRaised,
              borderRadius: BkRadius.brLg,
              border: Border.all(color: Bk.borderHair),
            ),
            child: Column(children: rows),
          ),
        ),
        if ((footer ?? '').isNotEmpty) ...[
          const SizedBox(height: BkSpace.sm),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: BkSpace.xs),
            child: Text(footer!, style: BkType.caption),
          ),
        ],
      ],
    );
  }
}

// ===========================================================================
// BkButton / BkIconButton
// ===========================================================================

enum BkButtonVariant {
  /// The single most important action on the surface. One per screen.
  primary,

  /// A real alternative to primary (Cancel, Back, secondary path).
  secondary,

  /// A low-weight inline action ("See all", "Edit").
  ghost,

  /// Irreversible or money-losing. Always confirm it.
  destructive,
}

enum BkButtonSize {
  /// 52pt — full-width page actions.
  regular,

  /// 44pt — inline actions. Still meets the iOS minimum.
  compact,
}

/// The app's only button.
///
/// Handles loading and disabled states, a 44pt floor, a haptic on press, and
/// keeps label weight consistent. A loading button stays the same width so the
/// layout does not jump.
///
/// When NOT to use it: for a whole tappable row (that is [BkTile]) or for an
/// icon-only control (that is [BkIconButton]).
class BkButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final BkButtonVariant variant;
  final BkButtonSize size;

  /// Brand vector icon name, drawn before the label.
  final String? iconName;

  /// Material glyph, drawn before the label when [iconName] does not resolve.
  final IconData? icon;

  /// Shows a spinner and blocks taps. Keep the label — a spinner alone tells
  /// the user nothing about what is happening.
  final bool loading;

  /// Stretch to the available width. Primary page actions should.
  final bool expand;

  /// Why the button is unavailable. Shown via tooltip + semantics, so a
  /// disabled button is never a dead end.
  final String? disabledReason;

  const BkButton({
    super.key,
    required this.label,
    this.onPressed,
    this.variant = BkButtonVariant.primary,
    this.size = BkButtonSize.regular,
    this.iconName,
    this.icon,
    this.loading = false,
    this.expand = true,
    this.disabledReason,
  });

  const BkButton.primary({
    super.key,
    required this.label,
    this.onPressed,
    this.size = BkButtonSize.regular,
    this.iconName,
    this.icon,
    this.loading = false,
    this.expand = true,
    this.disabledReason,
  }) : variant = BkButtonVariant.primary;

  const BkButton.secondary({
    super.key,
    required this.label,
    this.onPressed,
    this.size = BkButtonSize.regular,
    this.iconName,
    this.icon,
    this.loading = false,
    this.expand = true,
    this.disabledReason,
  }) : variant = BkButtonVariant.secondary;

  const BkButton.ghost({
    super.key,
    required this.label,
    this.onPressed,
    this.size = BkButtonSize.compact,
    this.iconName,
    this.icon,
    this.loading = false,
    this.expand = false,
    this.disabledReason,
  }) : variant = BkButtonVariant.ghost;

  const BkButton.destructive({
    super.key,
    required this.label,
    this.onPressed,
    this.size = BkButtonSize.regular,
    this.iconName,
    this.icon,
    this.loading = false,
    this.expand = true,
    this.disabledReason,
  }) : variant = BkButtonVariant.destructive;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null && !loading;
    final height =
        size == BkButtonSize.regular ? BkSpace.control : BkSpace.tap;

    Color fill;
    Color fg;
    Color? line;
    switch (variant) {
      case BkButtonVariant.primary:
        fill = enabled ? Bk.brand : Bk.bgRaised3;
        fg = enabled ? Bk.textOnAccent : Bk.textTertiary;
        line = null;
      case BkButtonVariant.secondary:
        fill = Bk.bgRaised2;
        fg = enabled ? Bk.textPrimary : Bk.textTertiary;
        line = Bk.borderStrong;
      case BkButtonVariant.ghost:
        fill = Colors.transparent;
        fg = enabled ? Bk.brand : Bk.textTertiary;
        line = null;
      case BkButtonVariant.destructive:
        fill = enabled ? Bk.statusBadWash : Bk.bgRaised3;
        fg = enabled ? Bk.statusBad : Bk.textTertiary;
        line = enabled ? Bk.statusBad : Bk.borderHair;
    }

    final glyph = _icon(iconName, size: 18, color: fg) ??
        (icon != null ? Icon(icon, size: 18, color: fg) : null);

    final body = Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (loading) ...[
          SizedBox(
            width: 15,
            height: 15,
            child: CircularProgressIndicator(strokeWidth: 2, color: fg),
          ),
          BkSpace.hSm,
        ] else if (glyph != null) ...[
          glyph,
          BkSpace.hSm,
        ],
        Flexible(
          child: Text(
            label,
            style: BkType.label.copyWith(color: fg),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );

    Widget btn = AnimatedContainer(
      duration: bkDur(context, BkDur.fast),
      curve: BkCurve.standard,
      height: height,
      padding: EdgeInsets.symmetric(
          horizontal: variant == BkButtonVariant.ghost
              ? BkSpace.md
              : BkSpace.lg),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(BkRadius.md),
        border: line == null ? null : Border.all(color: line),
      ),
      child: Center(child: body),
    );

    if (expand) btn = SizedBox(width: double.infinity, child: btn);

    btn = Semantics(
      button: true,
      enabled: enabled,
      label: label,
      hint: enabled ? null : disabledReason,
      child: BkPressable(
        onTap: enabled ? onPressed : null,
        pressedScale: 0.975,
        haptic: variant != BkButtonVariant.destructive,
        child: btn,
      ),
    );

    // A destructive press gets the heavier knock so the body notices.
    if (variant == BkButtonVariant.destructive && enabled) {
      btn = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapDown: (_) => BkHaptics.warn(),
        child: btn,
      );
    }

    if (!enabled && (disabledReason ?? '').isNotEmpty) {
      btn = Tooltip(message: disabledReason!, child: btn);
    }
    return btn;
  }
}

/// A 44pt icon-only control. Used for header actions, close, copy, paste.
///
/// Always give it a [tooltip] — it doubles as the screen-reader label.
class BkIconButton extends StatelessWidget {
  final IconData? icon;
  final String? iconName;
  final VoidCallback? onPressed;
  final String tooltip;
  final Color? color;
  final bool destructive;

  const BkIconButton({
    super.key,
    this.icon,
    this.iconName,
    this.onPressed,
    required this.tooltip,
    this.color,
    this.destructive = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final c = !enabled
        ? Bk.textTertiary
        : destructive
            ? Bk.statusBad
            : (color ?? Bk.textPrimary);
    final glyph = _icon(iconName, size: 20, color: c) ??
        Icon(icon ?? Icons.more_horiz_rounded, size: 20, color: c);
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: tooltip,
        child: BkPressable(
          onTap: onPressed,
          pressedScale: 0.9,
          child: SizedBox(
            width: BkSpace.tap,
            height: BkSpace.tap,
            child: Center(child: glyph),
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// BkField
// ===========================================================================

/// A labelled text input with helper text, error text, and optional
/// paste / scan affordances.
///
/// Labels go ABOVE the field (not floating) so they stay readable while
/// typing — this matters for addresses and amounts. Error text replaces helper
/// text and says what to do next.
///
/// When NOT to use it: for a choice between a few options (use [BkSegmented]),
/// or for a toggle.
class BkField extends StatelessWidget {
  /// Plain-language label. "Recipient address", not "to".
  final String label;

  final TextEditingController? controller;
  final String? initialValue;
  final String? hintText;

  /// Persistent guidance under the field. Keep it short and concrete.
  final String? helper;

  /// What went wrong AND what to do. Replaces [helper] when non-null.
  final String? errorText;

  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final bool obscureText;
  final bool enabled;
  final bool autofocus;
  final int maxLines;
  final int minLines;

  /// Render the value in the mono/tabular style. Use for addresses, hashes,
  /// seed words — anything the user compares character by character.
  final bool mono;

  /// Show a "Paste" affordance. Requires [controller].
  final bool showPaste;

  /// Show a scan affordance. The kit does not own a camera — pass the handler.
  final VoidCallback? onScan;

  /// An extra trailing control (e.g. "Max" on an amount field).
  final Widget? trailing;

  /// Leading glyph inside the field.
  final IconData? icon;
  final String? iconName;

  final List<TextInputFormatter>? inputFormatters;
  final FocusNode? focusNode;

  const BkField({
    super.key,
    required this.label,
    this.controller,
    this.initialValue,
    this.hintText,
    this.helper,
    this.errorText,
    this.onChanged,
    this.onSubmitted,
    this.keyboardType,
    this.textInputAction,
    this.obscureText = false,
    this.enabled = true,
    this.autofocus = false,
    this.maxLines = 1,
    this.minLines = 1,
    this.mono = false,
    this.showPaste = false,
    this.onScan,
    this.trailing,
    this.icon,
    this.iconName,
    this.inputFormatters,
    this.focusNode,
  }) : assert(!showPaste || controller != null,
            'BkField(showPaste: true) needs a controller to paste into.');

  Future<void> _paste(BuildContext context) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final t = (data?.text ?? '').trim();
    if (t.isEmpty) {
      if (context.mounted) {
        bkSnack(context, 'Clipboard is empty',
            tone: BkTone.warn, fix: 'Copy the address first, then paste.');
      }
      return;
    }
    controller!
      ..text = t
      ..selection = TextSelection.collapsed(offset: t.length);
    onChanged?.call(t);
    BkHaptics.success();
  }

  @override
  Widget build(BuildContext context) {
    final hasError = (errorText ?? '').isNotEmpty;
    final lead = _icon(iconName, size: 18, color: Bk.textTertiary) ??
        (icon != null
            ? Icon(icon, size: 18, color: Bk.textTertiary)
            : null);

    final affordances = <Widget>[
      if (showPaste)
        BkButton(
          label: 'Paste',
          variant: BkButtonVariant.ghost,
          size: BkButtonSize.compact,
          expand: false,
          onPressed: enabled ? () => _paste(context) : null,
        ),
      if (onScan != null)
        BkIconButton(
          icon: Icons.qr_code_scanner_rounded,
          tooltip: 'Scan a QR code',
          onPressed: enabled ? onScan : null,
        ),
      if (trailing != null) trailing!,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
          child: Text(label, style: BkType.labelSm),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: enabled ? Bk.bgRaised2 : Bk.bgSunken,
            borderRadius: BorderRadius.circular(BkRadius.md),
            border: Border.all(
              color: hasError ? Bk.statusBad : Bk.borderStrong,
              width: hasError ? 1.4 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (lead != null)
                Padding(
                  padding: const EdgeInsets.only(left: BkSpace.md),
                  child: lead,
                ),
              Expanded(
                child: TextField(
                  controller: controller,
                  focusNode: focusNode,
                  autofocus: autofocus,
                  enabled: enabled,
                  obscureText: obscureText,
                  keyboardType: keyboardType,
                  textInputAction: textInputAction,
                  maxLines: obscureText ? 1 : maxLines,
                  minLines: obscureText ? 1 : minLines,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted,
                  inputFormatters: inputFormatters,
                  style: mono ? BkType.mono : BkType.body,
                  cursorColor: Bk.brand,
                  decoration: InputDecoration(
                    isDense: true,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    hintText: hintText,
                    hintStyle: (mono ? BkType.mono : BkType.body)
                        .copyWith(color: Bk.textTertiary),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: BkSpace.lg, vertical: BkSpace.md),
                  ),
                ),
              ),
              if (affordances.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: BkSpace.xs),
                  child: Row(mainAxisSize: MainAxisSize.min, children: affordances),
                ),
            ],
          ),
        ),
        if (hasError)
          Padding(
            padding: const EdgeInsets.only(
                left: BkSpace.xs, top: BkSpace.sm, right: BkSpace.xs),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(Icons.error_outline_rounded,
                      size: 14, color: Bk.statusBad),
                ),
                BkSpace.hXs,
                Expanded(
                  child: Text(errorText!,
                      style: BkType.bodySm.copyWith(color: Bk.statusBad)),
                ),
              ],
            ),
          )
        else if ((helper ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(
                left: BkSpace.xs, top: BkSpace.sm, right: BkSpace.xs),
            child: Text(helper!, style: BkType.caption),
          ),
      ],
    );
  }
}

// ===========================================================================
// BkSheet
// ===========================================================================

/// Bottom-sheet content frame: drag handle, optional title row with a close
/// button, scrollable body, keyboard-aware and safe-area padding, and a sticky
/// action slot.
///
/// Use for a focused decision or a short form. When NOT to use it: for a full
/// workflow with several steps (push a [BkScaffold] route instead), or to show
/// an error (use [BkErrorBanner] or [bkSnack]).
class BkSheet extends StatelessWidget {
  final String? title;
  final String? subtitle;
  final Widget child;

  /// Sticky bottom actions, bottom-most first in the thumb zone. Put the SAFE
  /// option closest to the thumb.
  final Widget? actions;

  final bool scrollable;
  final bool showClose;

  const BkSheet({
    super.key,
    this.title,
    this.subtitle,
    required this.child,
    this.actions,
    this.scrollable = true,
    this.showClose = true,
  });

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.sizeOf(context).height * 0.9;
    final kb = MediaQuery.viewInsetsOf(context).bottom;

    Widget body = Padding(
      padding: const EdgeInsets.symmetric(horizontal: BkSpace.page),
      child: child,
    );
    if (scrollable) {
      body = SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: BkSpace.md),
        child: body,
      );
    }

    return Container(
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: const BoxDecoration(
        color: Bk.bgRaised,
        borderRadius: BkRadius.brSheet,
        border: Border(top: BorderSide(color: Bk.borderStrong)),
        boxShadow: BkElev.overlay,
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: kb),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Drag handle.
              Padding(
                padding: const EdgeInsets.only(
                    top: BkSpace.md, bottom: BkSpace.sm),
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Bk.bgRaised3,
                    borderRadius: BorderRadius.circular(BkRadius.full),
                  ),
                ),
              ),
              if ((title ?? '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      BkSpace.page, 0, BkSpace.sm, BkSpace.md),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title!, style: BkType.title),
                            if ((subtitle ?? '').isNotEmpty) ...[
                              const SizedBox(height: BkSpace.xs),
                              Text(subtitle!, style: BkType.bodySm),
                            ],
                          ],
                        ),
                      ),
                      if (showClose)
                        BkIconButton(
                          icon: Icons.close_rounded,
                          tooltip: 'Close',
                          color: Bk.textSecondary,
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                    ],
                  ),
                ),
              Flexible(child: body),
              if (actions != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.sm),
                  child: actions!,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Presents a [BkSheet]. Use this instead of `showModalBottomSheet` so every
/// sheet in the app has the same scrim, radius, handle and insets.
Future<T?> bkShowSheet<T>(
  BuildContext context, {
  String? title,
  String? subtitle,
  required Widget Function(BuildContext) builder,
  Widget? actions,
  bool scrollable = true,
  bool dismissible = true,
  bool showClose = true,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    isDismissible: dismissible,
    enableDrag: dismissible,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: Bk.scrim,
    builder: (ctx) => BkSheet(
      title: title,
      subtitle: subtitle,
      actions: actions,
      scrollable: scrollable,
      showClose: showClose && dismissible,
      child: builder(ctx),
    ),
  );
}

/// Confirms a destructive or irreversible action.
///
/// Layout is deliberate: the SAFE option (Cancel) sits bottom-most, where the
/// thumb rests. The destructive button sits above it and is the only red thing
/// on screen. Returns true only on explicit confirmation.
///
/// Use for: erasing a wallet, revealing a seed, revoking an approval, anything
/// that cannot be undone. When NOT to use it: for ordinary sends — those go
/// through the app's own signing gate, which is not a presentation concern.
Future<bool> bkConfirmDestructive(
  BuildContext context, {
  required String title,

  /// What will happen, in plain words, including what cannot be undone.
  required String message,
  required String confirmLabel,
  String cancelLabel = 'Cancel',

  /// One extra line for the irreversible consequence.
  String? consequence,
  String iconName = 'warning',
}) async {
  BkHaptics.warn();
  final ok = await bkShowSheet<bool>(
    context,
    title: title,
    builder: (ctx) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkIconBadge(
              iconName: iconName,
              icon: Icons.warning_amber_rounded,
              color: Bk.statusBad,
              fill: Bk.statusBadWash,
            ),
            BkSpace.hMd,
            Expanded(child: Text(message, style: BkType.body)),
          ],
        ),
        if ((consequence ?? '').isNotEmpty) ...[
          BkSpace.gapMd,
          BkCard(
            tone: BkCardTone.bad,
            padding: const EdgeInsets.all(BkSpace.md),
            child: Text(
              consequence!,
              style: BkType.bodySm.copyWith(color: Bk.statusBad),
            ),
          ),
        ],
        BkSpace.gapSm,
      ],
    ),
    actions: Builder(
      // Use the sheet's own context so we pop the sheet route, never the page.
      builder: (sheetCtx) => Column(
        children: [
          BkButton.destructive(
            label: confirmLabel,
            onPressed: () => Navigator.of(sheetCtx).pop(true),
          ),
          BkSpace.gapSm,
          // The SAFE option sits bottom-most, where the thumb rests.
          BkButton.secondary(
            label: cancelLabel,
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ],
      ),
    ),
  );
  return ok ?? false;
}

// ===========================================================================
// BkEmptyState
// ===========================================================================

/// The designed "there is nothing here yet" state.
///
/// Always says why it is empty and what to do about it. Use it instead of a
/// blank area or a bare "No data". When NOT to use it: when the data failed to
/// load — that is [BkErrorBanner]; empty and broken are different stories.
class BkEmptyState extends StatelessWidget {
  final String headline;

  /// One or two sentences: why it is empty, what will fill it.
  final String? body;

  final String? iconName;
  final IconData? icon;

  final String? actionLabel;
  final VoidCallback? onAction;

  /// A quieter second action (a link, "Learn how").
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  /// Tighter layout for use inside a card.
  final bool compact;

  const BkEmptyState({
    super.key,
    required this.headline,
    this.body,
    this.iconName,
    this.icon,
    this.actionLabel,
    this.onAction,
    this.secondaryLabel,
    this.onSecondary,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.symmetric(
          horizontal: BkSpace.lg,
          vertical: compact ? BkSpace.lg : BkSpace.xxxl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkIconBadge(
              iconName: iconName,
              icon: icon ?? Icons.inbox_rounded,
              size: compact ? 38 : 46,
              color: Bk.textSecondary,
            ),
            SizedBox(height: compact ? BkSpace.md : BkSpace.lg),
            Text(headline, style: BkType.title),
            if ((body ?? '').isNotEmpty) ...[
              BkSpace.gapSm,
              Text(body!, style: BkType.bodySm),
            ],
            if (actionLabel != null && onAction != null) ...[
              BkSpace.gapLg,
              BkButton(
                label: actionLabel!,
                onPressed: onAction,
                expand: false,
                size: BkButtonSize.compact,
              ),
            ],
            if (secondaryLabel != null && onSecondary != null) ...[
              BkSpace.gapXs,
              BkButton.ghost(label: secondaryLabel!, onPressed: onSecondary),
            ],
          ],
        ),
      );
}

// ===========================================================================
// BkSkeleton
// ===========================================================================

/// Shimmer placeholder for content that is loading.
///
/// Honours reduced motion: with Reduce Motion on it renders as a still block
/// instead of a sweeping gradient.
///
/// Use it when you know the SHAPE of what is coming (a balance, a row, a list)
/// — it makes a load feel half as long. When NOT to use it: for an action in
/// progress (that is `BkButton(loading: true)`), or for an unknown-length wait
/// with no known shape (show a labelled progress line instead).
class BkSkeleton extends StatefulWidget {
  final double? width;
  final double height;
  final double radius;

  const BkSkeleton({
    super.key,
    this.width,
    this.height = 14,
    this.radius = BkRadius.sm,
  });

  /// A block of fake text lines, last one short — reads as a paragraph.
  static Widget text({int lines = 3, double lineHeight = 13}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < lines; i++)
            Padding(
              padding: EdgeInsets.only(bottom: i == lines - 1 ? 0 : BkSpace.sm),
              child: FractionallySizedBox(
                widthFactor: i == lines - 1 ? 0.55 : 1.0,
                child: BkSkeleton(height: lineHeight),
              ),
            ),
        ],
      );

  /// Placeholder rows matching [BkTile]'s shape.
  static Widget tiles({int count = 4}) => Column(
        children: [
          for (var i = 0; i < count; i++)
            const Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: BkSpace.lg, vertical: BkSpace.md),
              child: Row(
                children: [
                  BkSkeleton(width: 38, height: 38, radius: 12),
                  BkSpace.hMd,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        BkSkeleton(width: 120, height: 13),
                        SizedBox(height: BkSpace.sm),
                        BkSkeleton(width: 72, height: 11),
                      ],
                    ),
                  ),
                  BkSkeleton(width: 64, height: 14),
                ],
              ),
            ),
        ],
      );

  @override
  State<BkSkeleton> createState() => _BkSkeletonState();
}

class _BkSkeletonState extends State<BkSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: BkDur.shimmer,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduce Motion can change while the app is running.
    if (bkReducedMotion(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = bkReducedMotion(context);

    final base = BoxDecoration(
      color: Bk.bgRaised2,
      borderRadius: BorderRadius.circular(widget.radius),
    );

    final box = SizedBox(width: widget.width, height: widget.height);

    if (reduced) {
      return DecoratedBox(decoration: base, child: box);
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, __) {
          final t = _c.value * 2 - 1; // -1 … 1
          return DecoratedBox(
            decoration: base.copyWith(
              gradient: LinearGradient(
                begin: Alignment(t - 0.6, 0),
                end: Alignment(t + 0.6, 0),
                colors: const [Bk.bgRaised2, Bk.bgRaised3, Bk.bgRaised2],
              ),
            ),
            child: box,
          );
        },
      ),
    );
  }
}

// ===========================================================================
// BkAmount — and the structural BLOCK/USD rule
// ===========================================================================

/// Whether a fiat figure may EVER be shown for an asset.
///
/// There is no BLOCK/USD oracle, and showing one (even derived via another
/// coin) is a standing product prohibition. This is the one place the rule is
/// evaluated for presentation; it delegates to `multichain/denomination.dart`,
/// which the other three wallets share verbatim.
class BkFiat {
  BkFiat._();

  /// True when a USD/fiat figure is permitted for this asset.
  static bool allowed({String? chain, String? symbol}) =>
      !isBlockDenominated(chain: chain, symbol: symbol);

  /// Returns [usd] for assets that may show fiat, and null for BLOCK /
  /// BLOCK-20 / wBLOCK. Asserts in debug so the mistake is loud in development
  /// and harmless in production.
  static double? guard(double? usd, {String? chain, String? symbol}) {
    final blocked = isBlockDenominated(chain: chain, symbol: symbol);
    assert(
      !(blocked && usd != null),
      'BLOCK and BLOCK-20 assets must never show a fiat value '
      '(symbol: $symbol, chain: $chain). Show the BLOCK amount instead.',
    );
    return blocked ? null : usd;
  }

  /// Formats a USD figure for display. Returns null when the asset may not
  /// show fiat, so `if (s != null)` is the only guard a caller needs.
  static String? label(double? usd, {String? chain, String? symbol}) {
    final v = guard(usd, chain: chain, symbol: symbol);
    if (v == null) return null;
    final neg = v < 0;
    final a = v.abs();
    // ROUND ONCE, TO CENTS, THEN SPLIT.
    //
    // This used to format the integer and fractional halves independently:
    //   '${_group(a.truncate())}.${(a - a.truncate()).toStringAsFixed(2).substring(2)}'
    // When the cents rounded up to 1.00 the carry was dropped on the floor, so
    // the error was a WHOLE DOLLAR rather than a cent — 1999.999 rendered as
    // "$1,999.00" (should be $2,000.00) and 12345.999 as "$12,345.00". It hit
    // every figure >= $1,000 whose cents rounded up, portfolio totals included.
    //
    // Rounding to an integer number of cents first makes the carry structural:
    // there is only one rounding step, and the split cannot disagree with it.
    // ROUND ONCE, THEN DECIDE HOW TO PRESENT THE RESULT. Both halves of this
    // used to be decided on the UNROUNDED value, and each got it wrong:
    //
    //  - the fraction was formatted independently of the integer, so a carry
    //    into the next dollar was dropped on the floor. The error was a WHOLE
    //    DOLLAR, not a cent: 1999.999 rendered "$1,999.00" (should be
    //    $2,000.00), 12345.999 rendered "$12,345.00". Every figure >= $1,000
    //    whose cents rounded up was affected, portfolio totals included.
    //  - the >= 1000 grouping test also read the unrounded value, so 999.999
    //    rounded up to 1000 and then printed "$1000.00" without a separator.
    //
    // Rounding to an integer number of cents first makes the carry structural,
    // and choosing the grouping from the rounded whole keeps the two decisions
    // from disagreeing.
    final String s;
    if (a < 1) {
      s = a.toStringAsFixed(4);
    } else {
      final cents = (a * 100).round();
      final whole = cents ~/ 100;
      s = '${whole >= 1000 ? _group(whole.toString()) : whole}'
          '.${(cents % 100).toString().padLeft(2, '0')}';
    }
    return '${neg ? '-' : ''}\$$s';
  }
}

enum BkAmountSize {
  /// The balance. One per screen — this is where the design spends its boldness.
  hero,

  /// A prominent amount (confirm sheet, asset detail header).
  title,

  /// A list row's trailing amount.
  body,

  /// A fee, a sub-line, a count.
  caption,
}

/// Renders an asset amount: tabular digits, a de-emphasised fractional part, a
/// ticker, an optional label, and — only where it is allowed — a fiat line.
///
/// THE RULE, ENFORCED HERE: pass [usd] freely; for BLOCK, any BLOCK-20 /
/// BLOCK-20S token (including USDB) and wBLOCK the value is dropped and never
/// rendered. You cannot forget the rule, because the widget applies it.
///
/// Use for every number that represents money. When NOT to use it: for
/// non-money numbers (block height, a count) — those are [BkType.amount] text
/// with a label.
class BkAmount extends StatelessWidget {
  /// Pre-formatted digits, e.g. `"12,345.6789"`. Build it with your existing
  /// formatter, or use [BkAmount.value] which only applies `toStringAsFixed`
  /// and digit grouping — the kit never does amount math.
  final String amount;

  /// Ticker shown after the amount ("BLOCK", "ETH", "USDC").
  final String symbol;

  /// Chain id as the app uses it elsewhere ('block', 'ethereum', 'solana'…).
  /// Pass it whenever you have it: it is how the fiat rule is decided for
  /// BLOCK-20 tokens whose symbol is not "BLOCK".
  final String? chain;

  /// Requested fiat value. Ignored for BLOCK-denominated assets. See [BkFiat].
  final double? usd;

  final BkAmountSize size;

  /// Small label above the amount. Give every ambiguous number one
  /// ("You send", "Network fee", "Available").
  final String? label;

  /// '+' / '-' prefix for deltas. Colours the amount good/bad.
  final int? sign;

  final Color? color;
  final bool showTicker;

  /// Right-align (for list trailing slots).
  final bool alignEnd;

  /// Prefix the amount with "≈" when it is an estimate.
  final bool approximate;

  const BkAmount({
    super.key,
    required this.amount,
    required this.symbol,
    this.chain,
    this.usd,
    this.size = BkAmountSize.body,
    this.label,
    this.sign,
    this.color,
    this.showTicker = true,
    this.alignEnd = false,
    this.approximate = false,
  });

  /// Convenience: formats [value] to [decimals] places (trailing zeros trimmed
  /// unless [trimZeros] is false) and groups the integer digits. Display
  /// formatting only — no rounding policy, no unit conversion.
  factory BkAmount.value(
    double value, {
    Key? key,
    required String symbol,
    String? chain,
    int decimals = 8,
    bool trimZeros = true,
    double? usd,
    BkAmountSize size = BkAmountSize.body,
    String? label,
    int? sign,
    Color? color,
    bool showTicker = true,
    bool alignEnd = false,
    bool approximate = false,
  }) {
    var s = value.abs().toStringAsFixed(decimals);
    if (trimZeros && s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '');
      if (s.endsWith('.')) s = s.substring(0, s.length - 1);
    }
    final dot = s.indexOf('.');
    final ip = dot < 0 ? s : s.substring(0, dot);
    final fp = dot < 0 ? '' : s.substring(dot);
    return BkAmount(
      key: key,
      amount: '${_group(ip)}$fp',
      symbol: symbol,
      chain: chain,
      usd: usd,
      size: size,
      label: label,
      sign: sign ?? (value < 0 ? -1 : null),
      color: color,
      showTicker: showTicker,
      alignEnd: alignEnd,
      approximate: approximate,
    );
  }

  TextStyle get _style => switch (size) {
        BkAmountSize.hero => BkType.amountHero,
        BkAmountSize.title => BkType.amountTitle,
        BkAmountSize.body => BkType.amount,
        BkAmountSize.caption => BkType.amountSm,
      };

  double get _tickerSize => switch (size) {
        BkAmountSize.hero => 17,
        BkAmountSize.title => 14,
        BkAmountSize.body => 12.5,
        BkAmountSize.caption => 11,
      };

  @override
  Widget build(BuildContext context) {
    final fiat = BkFiat.label(usd, chain: chain, symbol: symbol);

    final signColor = sign == null
        ? null
        : (sign! < 0 ? Bk.statusBad : Bk.statusGood);
    final c = color ?? signColor ?? _style.color ?? Bk.textPrimary;
    final style = _style.copyWith(color: c);

    final dot = amount.indexOf('.');
    final whole = dot < 0 ? amount : amount.substring(0, dot);
    final frac = dot < 0 ? '' : amount.substring(dot);

    final prefix = <String>[
      if (approximate) '≈',
      if (sign != null) (sign! < 0 ? '-' : '+'),
    ].join();

    // The hero treatment: full-weight integer part, quieter decimals, ticker
    // riding the baseline. This is the one deliberately bold element.
    final amountRow = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Flexible(
          child: Text.rich(
            TextSpan(
              children: [
                if (prefix.isNotEmpty) TextSpan(text: prefix, style: style),
                TextSpan(text: whole, style: style),
                if (frac.isNotEmpty)
                  TextSpan(
                    text: frac,
                    style: style.copyWith(
                      color: c.withValues(
                          alpha: size == BkAmountSize.hero ? 0.55 : 0.75),
                    ),
                  ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (showTicker && symbol.isNotEmpty) ...[
          const SizedBox(width: BkSpace.xs),
          Text(
            symbol.toUpperCase(),
            style: BkType.ticker.copyWith(fontSize: _tickerSize),
          ),
        ],
      ],
    );

    final cross = alignEnd ? CrossAxisAlignment.end : CrossAxisAlignment.start;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: cross,
      children: [
        if ((label ?? '').isNotEmpty) ...[
          Text(label!, style: BkType.labelSm),
          SizedBox(height: size == BkAmountSize.hero ? BkSpace.sm : BkSpace.xxs),
        ],
        amountRow,
        if (fiat != null) ...[
          SizedBox(height: size == BkAmountSize.hero ? BkSpace.sm : BkSpace.xxs),
          Text(
            approximate ? '≈ $fiat' : fiat,
            style: BkType.amountSm.copyWith(color: Bk.textTertiary),
          ),
        ],
      ],
    );
  }
}

/// A standalone fiat figure. Renders NOTHING for BLOCK-denominated assets, so
/// it is safe to drop into a layout without an `if` around it.
///
/// Use when a fiat value needs its own slot (a portfolio total for a non-BLOCK
/// chain). When NOT to use it: next to a [BkAmount] that already shows fiat.
class BkUsd extends StatelessWidget {
  final double? usd;
  final String? symbol;
  final String? chain;
  final TextStyle? style;
  final String? label;

  const BkUsd({
    super.key,
    required this.usd,
    this.symbol,
    this.chain,
    this.style,
    this.label,
  });

  @override
  Widget build(BuildContext context) {
    final s = BkFiat.label(usd, chain: chain, symbol: symbol);
    if (s == null) return const SizedBox.shrink();
    final txt = Text(s, style: style ?? BkType.amountSm);
    if ((label ?? '').isNotEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label!, style: BkType.labelSm),
          const SizedBox(height: BkSpace.xxs),
          txt,
        ],
      );
    }
    return txt;
  }
}

/// A labelled value pair — the shape every confirm screen and detail panel
/// needs. The value gets tabular figures by default so columns line up.
///
/// Use for: network fee, total, recipient, status. When NOT to use it: for a
/// tappable row (that is [BkTile]).
class BkKeyValue extends StatelessWidget {
  final String label;

  /// Plain value text. Ignored when [value] is supplied.
  final String? text;

  /// A widget value (e.g. a [BkAmount] or a [BkBadge]).
  final Widget? value;

  /// Render [text] in the mono/tabular style (addresses, hashes).
  final bool mono;

  /// A short explanation under the label, for jargon you had to keep.
  final String? hint;

  final Color? valueColor;
  final bool emphasize;

  const BkKeyValue({
    super.key,
    required this.label,
    this.text,
    this.value,
    this.mono = false,
    this.hint,
    this.valueColor,
    this.emphasize = false,
  });

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: emphasize
                        ? BkType.labelSm.copyWith(color: Bk.textPrimary)
                        : BkType.labelSm,
                  ),
                  if ((hint ?? '').isNotEmpty) ...[
                    const SizedBox(height: BkSpace.xxs),
                    Text(hint!, style: BkType.caption),
                  ],
                ],
              ),
            ),
            BkSpace.hMd,
            Flexible(
              child: Align(
                alignment: Alignment.centerRight,
                child: value ??
                    Text(
                      text ?? '—',
                      textAlign: TextAlign.right,
                      style: (mono ? BkType.mono : BkType.amount).copyWith(
                        color: valueColor ?? Bk.textPrimary,
                        fontWeight: emphasize ? FontWeight.w800 : null,
                      ),
                    ),
              ),
            ),
          ],
        ),
      );
}

// ===========================================================================
// BkSegmented
// ===========================================================================

class BkSegment<T> {
  final T value;
  final String label;
  final String? iconName;
  final IconData? icon;
  const BkSegment({
    required this.value,
    required this.label,
    this.iconName,
    this.icon,
  });
}

/// Segmented control: 2–4 mutually exclusive views of the SAME content.
///
/// Use for: Tokens / NFTs / Activity, 24h / 7d / 30d, Paper / Live.
/// When NOT to use it: for more than four options (use a sheet picker), or for
/// navigation to a different task (use a route).
class BkSegmented<T> extends StatelessWidget {
  final List<BkSegment<T>> segments;
  final T value;
  final ValueChanged<T> onChanged;

  /// Optional label above the control.
  final String? label;

  const BkSegmented({
    super.key,
    required this.segments,
    required this.value,
    required this.onChanged,
    this.label,
  }) : assert(segments.length >= 2, 'A segmented control needs 2+ segments.');

  @override
  Widget build(BuildContext context) {
    final n = segments.length;
    var index = segments.indexWhere((s) => s.value == value);
    if (index < 0) index = 0;
    final align = n == 1 ? 0.0 : (index / (n - 1)) * 2 - 1;

    final control = Container(
      height: BkSpace.tap,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Bk.bgSunken,
        borderRadius: BorderRadius.circular(BkRadius.md),
        border: Border.all(color: Bk.borderHair),
      ),
      child: Stack(
        children: [
          AnimatedAlign(
            alignment: Alignment(align, 0),
            duration: bkDur(context, BkDur.base),
            curve: BkCurve.emphasized,
            child: FractionallySizedBox(
              widthFactor: 1 / n,
              heightFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Bk.bgRaised2,
                  borderRadius: BorderRadius.circular(BkRadius.sm),
                  border: Border.all(color: Bk.borderStrong),
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (var i = 0; i < n; i++)
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: i == index,
                    label: segments[i].label,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (i == index) return;
                        BkHaptics.select();
                        onChanged(segments[i].value);
                      },
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_icon(segments[i].iconName,
                                    size: 15,
                                    color: i == index
                                        ? Bk.textPrimary
                                        : Bk.textSecondary) !=
                                null) ...[
                              _icon(segments[i].iconName,
                                  size: 15,
                                  color: i == index
                                      ? Bk.textPrimary
                                      : Bk.textSecondary)!,
                              const SizedBox(width: BkSpace.xs),
                            ] else if (segments[i].icon != null) ...[
                              Icon(segments[i].icon,
                                  size: 15,
                                  color: i == index
                                      ? Bk.textPrimary
                                      : Bk.textSecondary),
                              const SizedBox(width: BkSpace.xs),
                            ],
                            Flexible(
                              child: AnimatedDefaultTextStyle(
                                duration: bkDur(context, BkDur.fast),
                                style: BkType.labelSm.copyWith(
                                  fontSize: 13,
                                  fontWeight: i == index
                                      ? FontWeight.w700
                                      : FontWeight.w600,
                                  color: i == index
                                      ? Bk.textPrimary
                                      : Bk.textSecondary,
                                ),
                                child: Text(
                                  segments[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );

    if ((label ?? '').isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
            child: Text(label!, style: BkType.labelSm),
          ),
          control,
        ],
      );
    }
    return control;
  }
}

// ===========================================================================
// BkBadge / BkChip
// ===========================================================================

/// Semantic tone shared by badges, notices and snackbars.
enum BkTone { neutral, brand, good, warn, bad, info }

({Color fg, Color bg, Color line}) _toneColors(BkTone t) => switch (t) {
      BkTone.neutral => (
          fg: Bk.textSecondary,
          bg: Bk.bgRaised2,
          line: Bk.borderHair
        ),
      BkTone.brand => (fg: Bk.brand, bg: Bk.brandWash, line: Bk.brandWash2),
      BkTone.good => (
          fg: Bk.statusGood,
          bg: Bk.statusGoodWash,
          line: Bk.statusGoodWash
        ),
      BkTone.warn => (
          fg: Bk.statusWarn,
          bg: Bk.statusWarnWash,
          line: Bk.statusWarnWash
        ),
      BkTone.bad =>
        (fg: Bk.statusBad, bg: Bk.statusBadWash, line: Bk.statusBadWash),
      BkTone.info => (
          fg: Bk.statusInfo,
          bg: Bk.statusInfoWash,
          line: Bk.statusInfoWash
        ),
    };

/// A small non-interactive status label: "Pending", "Live", "Paper", "Testnet".
///
/// When NOT to use it: as a button (use [BkChip] or [BkButton]), and never
/// more than two per row — a wall of badges says nothing.
class BkBadge extends StatelessWidget {
  final String label;
  final BkTone tone;
  final String? iconName;
  final IconData? icon;

  /// Show a filled dot instead of an icon — good for live/offline state.
  final bool dot;

  const BkBadge({
    super.key,
    required this.label,
    this.tone = BkTone.neutral,
    this.iconName,
    this.icon,
    this.dot = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = _toneColors(tone);
    final glyph = _icon(iconName, size: 12, color: c.fg) ??
        (icon != null ? Icon(icon, size: 12, color: c.fg) : null);
    return Container(
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.sm, vertical: BkSpace.xs),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(BkRadius.sm),
        border: Border.all(color: c.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: c.fg, shape: BoxShape.circle),
            ),
            const SizedBox(width: BkSpace.xs + 1),
          ] else if (glyph != null) ...[
            glyph,
            const SizedBox(width: BkSpace.xs),
          ],
          Text(
            label,
            style: BkType.labelSm.copyWith(
                color: c.fg, fontSize: 11.5, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

/// A tappable filter / option pill. Selected state is a brand wash, never a
/// different shape.
///
/// When NOT to use it: for a one-off action (use `BkButton.ghost`).
class BkChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final String? iconName;
  final IconData? icon;

  /// A trailing count ("12"), rendered tabular.
  final String? count;

  const BkChip({
    super.key,
    required this.label,
    this.selected = false,
    this.onTap,
    this.iconName,
    this.icon,
    this.count,
  });

  @override
  Widget build(BuildContext context) {
    final fg = selected ? Bk.brand : Bk.textSecondary;
    final glyph = _icon(iconName, size: 14, color: fg) ??
        (icon != null ? Icon(icon, size: 14, color: fg) : null);
    return Semantics(
      button: onTap != null,
      selected: selected,
      label: label,
      child: BkPressable(
        onTap: onTap == null
            ? null
            : () {
                BkHaptics.select();
                onTap!();
              },
        haptic: false,
        pressedScale: 0.96,
        child: AnimatedContainer(
          duration: bkDur(context, BkDur.fast),
          curve: BkCurve.standard,
          constraints: const BoxConstraints(minHeight: 34),
          padding: const EdgeInsets.symmetric(
              horizontal: BkSpace.md, vertical: BkSpace.sm),
          decoration: BoxDecoration(
            color: selected ? Bk.brandWash : Bk.bgRaised2,
            borderRadius: BorderRadius.circular(BkRadius.sm),
            border:
                Border.all(color: selected ? Bk.brandWash2 : Bk.borderHair),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (glyph != null) ...[glyph, const SizedBox(width: BkSpace.xs)],
              Text(
                label,
                style: BkType.labelSm.copyWith(
                  color: selected ? Bk.textPrimary : Bk.textSecondary,
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
              if ((count ?? '').isNotEmpty) ...[
                const SizedBox(width: BkSpace.sm),
                Text(count!,
                    style: BkType.amountSm.copyWith(
                        fontSize: 12, color: selected ? Bk.brand : Bk.textTertiary)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// BkPullToRefresh
// ===========================================================================

/// Pull-to-refresh, themed and platform-adaptive (Cupertino spinner on iOS).
///
/// Use on any screen whose data can go stale. When NOT to use it: when the
/// screen already updates itself live — a refresh control that does nothing
/// teaches users to distrust it.
class BkPullToRefresh extends StatelessWidget {
  final Future<void> Function() onRefresh;
  final Widget child;

  const BkPullToRefresh({
    super.key,
    required this.onRefresh,
    required this.child,
  });

  @override
  Widget build(BuildContext context) => RefreshIndicator.adaptive(
        onRefresh: () async {
          BkHaptics.tap();
          await onRefresh();
        },
        color: Bk.brand,
        backgroundColor: Bk.bgRaised,
        edgeOffset: 0,
        displacement: 32,
        child: child,
      );
}

// ===========================================================================
// BkErrorBanner / BkNotice
// ===========================================================================

/// An inline message strip: info, caution, or success.
///
/// Use for state the user needs to know about while they work (testnet active,
/// sync behind, read-only wallet). When NOT to use it: for a transient
/// confirmation (use [bkSnack]) or for a blocking failure (use
/// [BkErrorBanner]).
class BkNotice extends StatelessWidget {
  final String message;
  final BkTone tone;
  final String? iconName;
  final IconData? icon;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback? onDismiss;

  const BkNotice({
    super.key,
    required this.message,
    this.tone = BkTone.info,
    this.iconName,
    this.icon,
    this.actionLabel,
    this.onAction,
    this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final c = _toneColors(tone);
    final glyph = _icon(iconName, size: 18, color: c.fg) ??
        Icon(icon ?? Icons.info_outline_rounded, size: 18, color: c.fg);
    return Container(
      padding: const EdgeInsets.all(BkSpace.md),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(BkRadius.md),
        border: Border.all(color: c.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 1), child: glyph),
          BkSpace.hMd,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message, style: BkType.bodySm.copyWith(color: Bk.textPrimary)),
                if (actionLabel != null && onAction != null) ...[
                  const SizedBox(height: BkSpace.xs),
                  BkButton(
                    label: actionLabel!,
                    variant: BkButtonVariant.ghost,
                    size: BkButtonSize.compact,
                    expand: false,
                    onPressed: onAction,
                  ),
                ],
              ],
            ),
          ),
          if (onDismiss != null)
            BkIconButton(
              icon: Icons.close_rounded,
              tooltip: 'Dismiss',
              color: c.fg,
              onPressed: onDismiss,
            ),
        ],
      ),
    );
  }
}

/// The designed error state for a surface.
///
/// It is impossible to construct one that only complains: you must supply
/// either [fix] (what the user should do next, in plain words) or an action.
/// "Couldn't load balances" is half a message; "Couldn't load balances — check
/// your connection, then retry" is a whole one.
///
/// Use at the top of the affected surface, or in place of its content when
/// nothing can be shown. When NOT to use it: for a validation problem on a
/// single input (that is `BkField(errorText: …)`).
class BkErrorBanner extends StatelessWidget {
  /// What went wrong, in the user's terms. No error codes in this string.
  final String message;

  /// What to do next. Required unless an action button is supplied.
  final String? fix;

  final String? actionLabel;
  final VoidCallback? onAction;

  /// Retry shorthand: shows a "Try again" action.
  final Future<void> Function()? onRetry;

  final VoidCallback? onDismiss;

  /// The raw technical detail, collapsed behind "Details". Never the headline.
  final String? detail;

  const BkErrorBanner({
    super.key,
    required this.message,
    this.fix,
    this.actionLabel,
    this.onAction,
    this.onRetry,
    this.onDismiss,
    this.detail,
  }) : assert(
          fix != null || onAction != null || onRetry != null,
          'An error must tell the user what to do next: pass `fix`, '
          '`onAction` or `onRetry`.',
        );

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(BkSpace.lg),
      decoration: BoxDecoration(
        color: Bk.statusBadWash,
        borderRadius: BorderRadius.circular(BkRadius.md),
        border: Border.all(color: Bk.statusBad),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.error_outline_rounded,
                    size: 20, color: Bk.statusBad),
              ),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(message,
                        style: BkType.titleSm.copyWith(fontSize: 15)),
                    if ((fix ?? '').isNotEmpty) ...[
                      const SizedBox(height: BkSpace.xs),
                      Text(fix!, style: BkType.bodySm),
                    ],
                  ],
                ),
              ),
              if (onDismiss != null)
                BkIconButton(
                  icon: Icons.close_rounded,
                  tooltip: 'Dismiss',
                  color: Bk.textSecondary,
                  onPressed: onDismiss,
                ),
            ],
          ),
          if ((detail ?? '').isNotEmpty) ...[
            BkSpace.gapSm,
            _ErrorDetail(detail!),
          ],
          if (onAction != null || onRetry != null) ...[
            BkSpace.gapMd,
            Row(
              children: [
                if (onRetry != null)
                  _RetryButton(onRetry: onRetry!)
                else
                  BkButton(
                    label: actionLabel ?? 'Fix this',
                    variant: BkButtonVariant.secondary,
                    size: BkButtonSize.compact,
                    expand: false,
                    onPressed: onAction,
                  ),
                if (onRetry != null && onAction != null) ...[
                  BkSpace.hSm,
                  BkButton(
                    label: actionLabel ?? 'More options',
                    variant: BkButtonVariant.ghost,
                    size: BkButtonSize.compact,
                    expand: false,
                    onPressed: onAction,
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _RetryButton extends StatefulWidget {
  final Future<void> Function() onRetry;
  const _RetryButton({required this.onRetry});

  @override
  State<_RetryButton> createState() => _RetryButtonState();
}

class _RetryButtonState extends State<_RetryButton> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) => BkButton(
        label: 'Try again',
        variant: BkButtonVariant.secondary,
        size: BkButtonSize.compact,
        expand: false,
        loading: _busy,
        icon: Icons.refresh_rounded,
        onPressed: () async {
          setState(() => _busy = true);
          try {
            await widget.onRetry();
          } finally {
            if (mounted) setState(() => _busy = false);
          }
        },
      );
}

class _ErrorDetail extends StatefulWidget {
  final String detail;
  const _ErrorDetail(this.detail);

  @override
  State<_ErrorDetail> createState() => _ErrorDetailState();
}

class _ErrorDetailState extends State<_ErrorDetail> {
  bool _open = false;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkButton(
            label: _open ? 'Hide details' : 'Details',
            variant: BkButtonVariant.ghost,
            size: BkButtonSize.compact,
            expand: false,
            onPressed: () => setState(() => _open = !_open),
          ),
          AnimatedCrossFade(
            duration: bkDur(context, BkDur.base),
            crossFadeState:
                _open ? CrossFadeState.showFirst : CrossFadeState.showSecond,
            firstChild: BkCard(
              tone: BkCardTone.sunken,
              padding: const EdgeInsets.all(BkSpace.md),
              radius: BkRadius.sm,
              child: SelectableText(widget.detail, style: BkType.mono),
            ),
            secondChild: const SizedBox(width: double.infinity),
          ),
        ],
      );
}

/// The app's one transient message. Keeps tone, radius and placement constant.
///
/// Pass [fix] for anything the user may need to act on — a snackbar that only
/// says "Failed" is a dead end.
void bkSnack(
  BuildContext context,
  String message, {
  BkTone tone = BkTone.neutral,
  String? fix,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final c = _toneColors(tone);
  if (tone == BkTone.bad) {
    BkHaptics.failure();
  } else if (tone == BkTone.good) {
    BkHaptics.success();
  }
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        backgroundColor: Bk.bgRaised2,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(BkSpace.md),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(BkRadius.md),
          side: BorderSide(color: c.line),
        ),
        duration: Duration(seconds: fix == null ? 3 : 5),
        content: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(width: 3, height: 28, color: c.fg),
            BkSpace.hMd,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(message,
                      style: BkType.body.copyWith(
                          fontWeight: FontWeight.w600, fontSize: 14)),
                  if ((fix ?? '').isNotEmpty) ...[
                    const SizedBox(height: BkSpace.xxs),
                    Text(fix!, style: BkType.caption),
                  ],
                ],
              ),
            ),
          ],
        ),
        action: (actionLabel != null && onAction != null)
            ? SnackBarAction(
                label: actionLabel,
                textColor: Bk.brand,
                onPressed: onAction,
              )
            : null,
      ),
    );
}
