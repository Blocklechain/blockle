// screens/exchange/sections/panel_kit.dart — the loader and the two-shape table
// that the money sections share.
//
// exchange_ui.dart holds the LOOK (card, pill, header, tone). This holds the
// two BEHAVIOURS the money-facing sections cannot be trusted to re-implement
// one at a time:
//
//   [ExAsyncPanel] — the only loader the deposit / withdraw / ladder / account
//   panels use. Its whole job is a rule the venue's own front-end is built
//   around: a failed read prints its error and KEEPS whatever it had. Replacing
//   a list of withdrawal destinations with an empty one because a request timed
//   out would tell a customer their allowlist is gone, and someone acting on
//   that will re-add an address and wait another 24 hours for no reason.
//
//   [ExRows] — THE ONE ROW LIST of this tab. Title, subtitle, label/value
//   fields in the same order for every row, one state badge, and a full-width
//   footer for a reason (a reason truncated into a table cell is a reason
//   nobody reads). There used to be two of these — one used by six sections,
//   one used by ladders — disagreeing about the label column, the inactive
//   tone, the card padding and the chevron, so the middle of one rail read as
//   a different app. The other one is gone.
//
// EVERYTHING VISIBLE IN HERE IS THE DESIGN SYSTEM. The loader's waiting state
// is a BkSkeleton shaped like the rows that are coming, its failure is a
// BkErrorBanner with a working Try again, an empty table is a BkEmptyState,
// advice is a BkNotice and an address is a BkCard with the kit's copy button.
// No raw hex, no raw padding, no hand-built TextStyle for a number.

import 'package:flutter/material.dart';

import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../exchange_ui.dart';

/// THE ONE LOADER the money sections use.
///
/// Guarantees, each because of a specific way this goes wrong:
///
///   * A FAILURE NEVER CLEARS A GOOD VALUE — see the header.
///   * AN ERROR IS ALWAYS ON SCREEN. There is no silent catch anywhere in this
///     widget; [what] makes the message name the read that failed, so "could
///     not read your allowlist" is never mistaken for "you have no addresses".
///   * IT RE-READS ON THE SECTION'S TICK, not on a timer of its own, so the
///     open section polls and the other nine do not.
///   * A REFRESH NEVER TAKES THE SCREEN AWAY. The last value keeps rendering
///     while the next read is in flight, so a 3s tick cannot replace a panel
///     the user is reading — or mid-copy — with a spinner.
class ExAsyncPanel<T> extends StatefulWidget {
  const ExAsyncPanel({
    super.key,
    required this.load,
    required this.builder,
    required this.what,
    this.reloadOn,
    this.paused = false,
  });

  final Future<T> Function() load;

  /// [reload] re-runs [load]; panels call it after a mutation so the list and
  /// the server agree without waiting for the next tick.
  final Widget Function(
      BuildContext context, T value, Future<void> Function() reload) builder;

  /// What failed, in the user's words: "your withdrawal addresses".
  final String what;

  /// The controller's poll tick. Null loads once.
  final Listenable? reloadOn;

  /// Suspend ticking. Set while a once-only secret is on screen, so a refresh
  /// cannot pull the rug out from under someone copying it.
  final bool paused;

  @override
  State<ExAsyncPanel<T>> createState() => _ExAsyncPanelState<T>();
}

class _ExAsyncPanelState<T> extends State<ExAsyncPanel<T>> {
  T? _value;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.reloadOn?.addListener(_tick);
    _run();
  }

  @override
  void didUpdateWidget(ExAsyncPanel<T> old) {
    super.didUpdateWidget(old);
    if (old.reloadOn != widget.reloadOn) {
      old.reloadOn?.removeListener(_tick);
      widget.reloadOn?.addListener(_tick);
    }
  }

  @override
  void dispose() {
    widget.reloadOn?.removeListener(_tick);
    super.dispose();
  }

  void _tick() {
    // One read at a time: a 3s tick over an 8s request queues requests faster
    // than the venue answers them.
    if (!_busy && !widget.paused) _run();
  }

  Future<void> _run() async {
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final v = await widget.load();
      if (!mounted) return;
      setState(() {
        _value = v;
        _error = null;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // _value DELIBERATELY UNTOUCHED.
        _error = exSay(e);
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = _value;
    final err = _error;
    if (v == null) {
      // A FAILED FIRST READ OFFERS THE READ AGAIN. The panel holds the loader,
      // so it is the only place that can — a customer should not have to leave
      // the section and come back to retry a timeout.
      if (err != null) {
        return ExError(what: widget.what, message: err, onRetry: _run);
      }
      // THE SHAPE OF WHAT IS COMING, not a spinner in a box. Every one of these
      // panels is a short list of rows, and a skeleton that matches makes the
      // wait read as "loading" rather than as "stuck".
      return ExCard(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: Semantics(
          label: 'Loading',
          child: const ExSkeletonRows(),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (err != null) ...[
          ExError(what: widget.what, message: err, onRetry: _run),
          BkSpace.gapMd,
        ],
        widget.builder(context, v, _run),
      ],
    );
  }
}

/// `BkSkeleton.tiles` as a const-constructible widget, so a loading state can
/// sit inside a `const` tree. Not a new component — a call site with a name.
class ExSkeletonRows extends StatelessWidget {
  const ExSkeletonRows({super.key, this.count = 3});
  final int count;

  @override
  Widget build(BuildContext context) => BkSkeleton.tiles(count: count);
}

/// The venue's message, not a Dart exception's toString.
String exSay(Object e) {
  final s = e.toString();
  return s
      .replaceFirst('ExchangeException', '')
      .replaceFirst(RegExp(r'^\(\d*\):\s*'), '')
      .replaceFirst('Exception: ', '')
      .trim();
}

/// A figure, right-aligned, monospace, em dash when unknown.
///
/// [BkType.mono] carries tabular figures and a slashed zero, so a column of
/// these lines up digit for digit and `0` cannot be read as `O`.
class ExNum extends StatelessWidget {
  const ExNum(this.value, {super.key, this.color, this.align = TextAlign.left});
  final Object? value;
  final Color? color;
  final TextAlign align;

  @override
  Widget build(BuildContext context) => Text(
        fig(value),
        textAlign: align,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: color == null ? BkType.mono : BkType.mono.copyWith(color: color),
      );
}

/// Text in a row's value slot, tabular and tone-able.
class ExText extends StatelessWidget {
  const ExText(this.value, {super.key, this.tone, this.bold = false});
  final Object? value;
  final Color? tone;
  final bool bold;

  @override
  Widget build(BuildContext context) => Text(
        fig(value),
        style: BkType.body.copyWith(
          color: tone,
          fontWeight: bold ? FontWeight.w700 : null,
        ),
      );
}

/// One row of a money list: a title, a subtitle, label/value fields, a state
/// badge, and a full-width footer for a reason.
class ExRow {
  const ExRow({
    required this.title,
    this.leading,
    this.subtitle,
    this.fields = const <(String, Widget)>[],
    this.trailing,
    this.onTap,
    this.closed = false,
    this.footer,
  });

  final String title;
  final Widget? leading;
  final String? subtitle;

  /// Label → value, in the SAME ORDER for every row of a list so the eye can
  /// run down the column. Values keep tabular figures via [exText] / [exMono].
  final List<(String, Widget)> fields;

  /// The state badge. One per row.
  final Widget? trailing;
  final VoidCallback? onTap;

  /// Deliberately inactive — a closed chain, a revoked key. Recessed rather
  /// than faded: a closed lane must read as CLOSED, not as broken or unreadable,
  /// so the reason in [footer] stays at full contrast.
  final bool closed;

  /// A full-width line under the fields — the place a reason goes, because a
  /// reason truncated into a table cell is a reason nobody reads.
  final Widget? footer;
}

/// A list of [ExRow]s, or a designed empty state. Never a blank area, and never
/// an empty list standing in for a failed read — the panel prints that above.
class ExRows extends StatelessWidget {
  const ExRows({
    super.key,
    required this.rows,
    required this.emptyHeadline,
    this.emptyBody,
    this.emptyIcon,
    this.emptyIconName,
  });

  final List<ExRow> rows;

  /// What to say when there is genuinely nothing.
  final String emptyHeadline;
  final String? emptyBody;
  final IconData? emptyIcon;
  final String? emptyIconName;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) {
      return BkCard(
        tone: BkCardTone.nested,
        padding: EdgeInsets.zero,
        child: BkEmptyState(
          compact: true,
          headline: emptyHeadline,
          body: emptyBody,
          icon: emptyIcon,
          iconName: emptyIconName,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++)
          Padding(
            padding:
                EdgeInsets.only(bottom: i == rows.length - 1 ? 0 : BkSpace.sm),
            child: _ExRowCard(row: rows[i]),
          ),
      ],
    );
  }
}

class _ExRowCard extends StatelessWidget {
  const _ExRowCard({required this.row});
  final ExRow row;

  @override
  Widget build(BuildContext context) {
    final r = row;
    return BkCard(
      tone: r.closed ? BkCardTone.sunken : BkCardTone.raised,
      onTap: r.onTap,
      semanticLabel: r.onTap == null ? null : r.title,
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.lg, vertical: BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (r.leading != null) ...[r.leading!, BkSpace.hMd],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      r.title,
                      style: BkType.titleSm,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if ((r.subtitle ?? '').isNotEmpty) ...[
                      const SizedBox(height: BkSpace.xxs),
                      Text(r.subtitle!, style: BkType.caption, maxLines: 2),
                    ],
                  ],
                ),
              ),
              if (r.trailing != null) ...[BkSpace.hSm, r.trailing!],
              if (r.onTap != null) ...[
                const SizedBox(width: BkSpace.xs),
                const Icon(Icons.chevron_right_rounded,
                    size: 20, color: Bk.textTertiary),
              ],
            ],
          ),
          if (r.fields.isNotEmpty)
            for (final f in r.fields) BkKeyValue(label: f.$1, value: f.$2),
          if (r.footer != null) ...[
            BkSpace.gapSm,
            r.footer!,
          ],
        ],
      ),
    );
  }
}

/// A reason, a caveat, or a warning. The TEXT carries the message; the colour
/// only says how loud it is.
class ExAdvice extends StatelessWidget {
  const ExAdvice(this.text, {super.key, this.tone = ExTone.plain, this.icon});
  final String text;
  final ExTone tone;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => BkNotice(
        message: text,
        tone: exBkTone(tone),
        icon: icon ?? Icons.info_outline_rounded,
      );
}

/// A short, shoulder-safe rendering of a long address for a list row: enough of
/// both ends to recognise, never enough to retype from.
String exShortAddress(String a) =>
    a.length <= 18 ? a : '${a.substring(0, 10)}…${a.substring(a.length - 6)}';

/// An ISO timestamp as something a person reads. Unknown stays an em dash.
String exWhen(String? iso) {
  if (iso == null || iso.isEmpty) return kEmDash;
  final t = DateTime.tryParse(iso);
  if (t == null) return iso;
  final l = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
}

/// "in 23 hours", for a cooling-off period. The point of the sentence is how
/// long is LEFT, which a timestamp alone does not say.
String exUntil(String? iso) {
  if (iso == null || iso.isEmpty) return kEmDash;
  final t = DateTime.tryParse(iso);
  if (t == null) return iso;
  final d = t.difference(DateTime.now());
  if (d.isNegative) return 'now';
  if (d.inHours >= 1) return 'in ${d.inHours}h ${d.inMinutes % 60}m';
  return 'in ${d.inMinutes}m';
}
