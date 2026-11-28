// ui/tokens.dart — the measurement half of the Blockle design system.
//
// `Bk` (lib/theme.dart) owns COLOUR and the Material theme. This file owns
// SPACE, RADIUS, TIME, DEPTH and TYPE ROLES. Together they are the only token
// sources in the app; `lib/ui/components.dart` is built entirely out of them.
//
// Rules of thumb:
//   • Never type a raw number into a padding/SizedBox — reach for BkSpace.
//   • Never type a raw Duration into an animation — reach for BkDur.
//   • Never build a TextStyle for a NUMBER — reach for BkType.amount*, which
//     carries tabular figures so digits never jitter between frames and 1.11
//     cannot be mistaken for 1.ll.
library;

import 'package:flutter/material.dart';

import '../theme.dart';

// ---------------------------------------------------------------------------
// SPACE — an 8pt rhythm with 4pt half-steps. Seven values, no more.
// ---------------------------------------------------------------------------
class BkSpace {
  BkSpace._();

  /// 2 — optical nudges only (icon baselines, badge insets).
  static const xxs = 2.0;

  /// 4 — inside a single control.
  static const xs = 4.0;

  /// 8 — between tightly-related things (label → value).
  static const sm = 8.0;

  /// 12 — inside a card, between rows of a group.
  static const md = 12.0;

  /// 16 — the default. Card padding, page gutter, gap between cards.
  static const lg = 16.0;

  /// 24 — between sections of a page.
  static const xl = 24.0;

  /// 32 — around a hero/balance block.
  static const xxl = 32.0;

  /// 48 — empty-state breathing room.
  static const xxxl = 48.0;

  /// Horizontal page gutter. Every screen uses this, so screens line up when
  /// the user swipes between them.
  static const page = lg;

  /// Minimum iOS tap target. Nothing tappable may be shorter.
  static const tap = 44.0;

  /// Height of a full-width primary control.
  static const control = 52.0;

  /// Height of a compact (inline) control. Still >= [tap].
  static const controlCompact = 44.0;

  /// Standard page padding: gutters on the sides, a little air at the top.
  static const pageInsets =
      EdgeInsets.symmetric(horizontal: page, vertical: md);

  /// Padding inside a [BkCard].
  static const cardInsets = EdgeInsets.all(lg);

  /// Padding inside a list row.
  static const rowInsets = EdgeInsets.symmetric(horizontal: lg, vertical: md);

  /// Vertical gap helpers — `BkSpace.gapLg` reads better than a bare SizedBox.
  static const gapXs = SizedBox(height: xs);
  static const gapSm = SizedBox(height: sm);
  static const gapMd = SizedBox(height: md);
  static const gapLg = SizedBox(height: lg);
  static const gapXl = SizedBox(height: xl);
  static const gapXxl = SizedBox(height: xxl);

  /// Horizontal gap helpers.
  static const hXs = SizedBox(width: xs);
  static const hSm = SizedBox(width: sm);
  static const hMd = SizedBox(width: md);
  static const hLg = SizedBox(width: lg);
}

// ---------------------------------------------------------------------------
// RADIUS — aliases of the scale already in `Bk`, plus ready-made BorderRadius.
// ---------------------------------------------------------------------------
class BkRadius {
  BkRadius._();

  /// 10 — chips, badges, small buttons.
  static const sm = Bk.rSm;

  /// 14 — buttons, inputs, inner cards.
  static const md = Bk.rMd;

  /// 18 — cards.
  static const lg = Bk.rLg;

  /// 22 — sheets, dialogs, the balance block.
  static const xl = Bk.rXl;

  /// Pill.
  static const full = Bk.rFull;

  static const brSm = BorderRadius.all(Radius.circular(sm));
  static const brMd = BorderRadius.all(Radius.circular(md));
  static const brLg = BorderRadius.all(Radius.circular(lg));
  static const brXl = BorderRadius.all(Radius.circular(xl));
  static const brFull = BorderRadius.all(Radius.circular(full));

  /// Top-only rounding for bottom sheets.
  static const brSheet = BorderRadius.vertical(top: Radius.circular(xl));
}

// ---------------------------------------------------------------------------
// TIME — short and purposeful. If an animation is longer than [slow], it is
// probably decoration and should be deleted.
// ---------------------------------------------------------------------------
class BkDur {
  BkDur._();

  /// 90ms — state flips the finger is already on (toggle, chip select).
  static const xfast = Duration(milliseconds: 90);

  /// 140ms — press feedback, hover, colour changes.
  static const fast = Duration(milliseconds: 140);

  /// 200ms — the default. Fades, small slides, segmented pill travel.
  static const base = Duration(milliseconds: 200);

  /// 320ms — sheets, expanding sections, anything that changes layout.
  static const slow = Duration(milliseconds: 320);

  /// 1400ms — the skeleton shimmer loop. Not for transitions.
  static const shimmer = Duration(milliseconds: 1400);
}

class BkCurve {
  BkCurve._();

  /// Default in/out. Decelerates into place — feels native on iOS.
  static const standard = Curves.easeOutCubic;

  /// For things entering with intent (sheets, the primary action appearing).
  static const emphasized = Cubic(0.2, 0.0, 0.0, 1.0);

  /// For things leaving. Accelerate away, don't linger.
  static const exit = Curves.easeInCubic;

  /// Gentle overshoot — use once, on the balance, never on a list.
  static const settle = Curves.easeOutBack;
}

// ---------------------------------------------------------------------------
// DEPTH — three levels. Everything else is flat with a hairline border.
// ---------------------------------------------------------------------------
class BkElev {
  BkElev._();

  /// Inline content. Separate it with [Bk.borderHair], not a shadow.
  static const List<BoxShadow> flat = <BoxShadow>[];

  /// A card the user can lift/tap.
  static const List<BoxShadow> card = Bk.softShadow;

  /// Sheets, sticky footers, menus — things above the page.
  static const List<BoxShadow> overlay = Bk.liftShadow;
}

// ---------------------------------------------------------------------------
// TYPE ROLES — named by job, not by size. Sizes are unscaled on purpose:
// Flutter applies the user's Dynamic Type setting on top, so never clamp a
// text widget inside a fixed-height box.
// ---------------------------------------------------------------------------
class BkType {
  BkType._();

  /// Tabular (monospaced-width) figures. Mandatory on every number a user
  /// might compare, copy, or mistake for another number.
  static const List<FontFeature> tabular = [FontFeature.tabularFigures()];

  /// Slashed zero + tabular, for addresses and hashes.
  static const List<FontFeature> code = [
    FontFeature.tabularFigures(),
    FontFeature.slashedZero(),
  ];

  // ---- headings -----------------------------------------------------------

  /// One per screen, at most: the page's large title.
  static const display = TextStyle(
    fontSize: 32,
    fontWeight: FontWeight.w800,
    letterSpacing: -0.9,
    height: 1.1,
    color: Bk.textPrimary,
  );

  /// Card headline / sheet title.
  static const title = TextStyle(
    fontSize: 20,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.35,
    height: 1.2,
    color: Bk.textPrimary,
  );

  /// List-row title, inline heading.
  static const titleSm = TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.15,
    height: 1.25,
    color: Bk.textPrimary,
  );

  // ---- body ---------------------------------------------------------------

  /// Default reading copy.
  static const body = TextStyle(
    fontSize: 15,
    height: 1.45,
    color: Bk.textPrimary,
  );

  /// Secondary copy: subtitles, helper text, explanations.
  static const bodySm = TextStyle(
    fontSize: 13.5,
    height: 1.4,
    color: Bk.textSecondary,
  );

  // ---- utility ------------------------------------------------------------

  /// Button and tab labels.
  static const label = TextStyle(
    fontSize: 15,
    fontWeight: FontWeight.w700,
    letterSpacing: 0.1,
    height: 1.2,
    color: Bk.textPrimary,
  );

  /// Small label above a value, section eyebrow. Uppercase it yourself only
  /// for section eyebrows — never for a field label a person must read fast.
  static const labelSm = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.3,
    height: 1.2,
    color: Bk.textSecondary,
  );

  /// Timestamps, footnotes, counts. Never load-bearing.
  static const caption = TextStyle(
    fontSize: 12,
    height: 1.35,
    color: Bk.textTertiary,
  );

  /// Addresses, hashes, seed words, JSON. Tabular + slashed zero.
  static const mono = TextStyle(
    fontFamily: 'monospace',
    fontSize: 13,
    letterSpacing: 0.1,
    height: 1.4,
    color: Bk.textPrimary,
    fontFeatures: code,
  );

  // ---- numbers ------------------------------------------------------------
  // Every one of these carries [tabular]. There is no non-tabular number
  // style in this system, by design.

  /// The one bold moment in the app: the wallet balance.
  static const amountHero = TextStyle(
    fontSize: 40,
    fontWeight: FontWeight.w800,
    letterSpacing: -1.4,
    height: 1.0,
    color: Bk.textPrimary,
    fontFeatures: tabular,
  );

  /// A prominent amount that is not the hero (sheet confirm, asset detail).
  static const amountTitle = TextStyle(
    fontSize: 24,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.6,
    height: 1.1,
    color: Bk.textPrimary,
    fontFeatures: tabular,
  );

  /// Amount in a list row's trailing slot.
  static const amount = TextStyle(
    fontSize: 15.5,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.1,
    height: 1.2,
    color: Bk.textPrimary,
    fontFeatures: tabular,
  );

  /// Secondary number: a fee, a count, a sub-line under an amount.
  static const amountSm = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w600,
    height: 1.25,
    color: Bk.textSecondary,
    fontFeatures: tabular,
  );

  /// Ticker / unit suffix that trails an amount ("BLOCK", "ETH").
  static const ticker = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w700,
    letterSpacing: 0.4,
    height: 1.2,
    color: Bk.textSecondary,
  );
}
