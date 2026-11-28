// screens/exchange/sections/ladders_section.dart — maker ladders.
//
// "Adding liquidity" on an order book is a LADDER OF RESTING ORDERS, not a
// pool. Nothing is swapped against a reserve, nothing earns a share of fees,
// and there is no LP token. It is a set of limit orders placed in one go.
//
// AND THE MAKER PAYS THE SAME FEE AS THE TAKER. There is no rebate on this
// venue, so a round trip costs the maker fee twice and a spread tighter than
// maker bps x 2 loses money on every fill pair. The venue computes that
// break-even and reports `loses: true`; this screen shows it before the builder
// rather than after, and the acknowledgement is only ever ticked by the user —
// `acceptLoss` is never defaulted true.
//
// DELIBERATELY NOT CALLED "LIQUIDITY", and deliberately not given the water
// drop: that word and that glyph are the app's own top-level Blockle Liquidity
// tab (nav index 6), which is a different product — a fee-funded treasury AMM.
// Reusing either here would tell the user they were looking at the other one.
//
// THE FORM IS THE APP'S FORM: kit fields with the label above (so the label is
// still readable while a number is being typed), kit steppers with 44pt
// targets, a kit notice for the break-even warning, and the ladder's own
// numbers in tabular figures. Closing a ladder is confirmed, because the fills
// it already took are real trades that closing does not reverse.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../exchange_ui.dart';
import 'panel_kit.dart';

class LaddersSection extends StatelessWidget {
  const LaddersSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    final f = c.fees;
    return ExBody(children: [
      const ExHeader(
        title: 'Maker ladders',
        note: 'Resting bids and asks either side of a price, placed in one go.',
      ),
      ExAdvice(
        f == null
            ? 'A maker here pays the same fee as a taker — there is no rebate '
                'for resting an order, so a tight spread loses money on every '
                'round trip. The venue prices the exact break-even when you '
                'build a ladder below.'
            : 'A maker pays the same ${f.makerPct} as a taker. There is no '
                'rebate, so a ladder only breaks even at ${f.breakEvenBps} bps '
                'of spread — anything tighter loses money on every round trip, '
                'whatever the ladder fills.',
        tone: ExTone.warn,
        icon: Icons.warning_amber_rounded,
      ),
      BkSpace.gapLg,
      _LadderBuilder(c: c),
      BkSpace.gapXl,
      _LadderPositions(c: c),
    ]);
  }
}

class _LadderBuilder extends StatefulWidget {
  const _LadderBuilder({required this.c});
  final ExchangeController c;

  @override
  State<_LadderBuilder> createState() => _LadderBuilderState();
}

class _LadderBuilderState extends State<_LadderBuilder> {
  final _mid = TextEditingController();
  final _base = TextEditingController(text: '0');
  final _quote = TextEditingController(text: '0');
  int _spreadBps = 100;
  int _rungs = 3;

  String? _market;
  LadderQuote? _preview;
  String? _quoteError;
  Timer? _debounce;
  int _seq = 0;

  bool _accepted = false;
  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  void dispose() {
    _debounce?.cancel();
    _mid.dispose();
    _base.dispose();
    _quote.dispose();
    super.dispose();
  }

  void _requote(String market) {
    _debounce?.cancel();
    final mid = _mid.text.trim();
    if (mid.isEmpty || num.tryParse(mid) == null) {
      setState(() {
        _preview = null;
        _quoteError = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final seq = ++_seq;
      try {
        final q = await widget.c.client.ladderQuote(
          market: market,
          mid: mid,
          spreadBps: _spreadBps,
          rungs: _rungs,
          baseCapital: _base.text.trim().isEmpty ? '0' : _base.text.trim(),
          quoteCapital: _quote.text.trim().isEmpty ? '0' : _quote.text.trim(),
        );
        if (!mounted || seq != _seq) return;
        setState(() {
          _preview = q;
          _quoteError = null;
          // A NEW QUOTE RESETS THE ACKNOWLEDGEMENT. A box ticked against one
          // spread must not carry over to a tighter one the user has not read.
          _accepted = false;
        });
      } catch (e) {
        if (!mounted || seq != _seq) return;
        setState(() {
          _quoteError = exSay(e);
          _preview = null;
          _accepted = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final markets = widget.c.visibleMarkets;
    if (markets.isEmpty) {
      return widget.c.marketsError != null
          ? ExError(
              what: 'the market list',
              message: widget.c.marketsError!,
              onRetry: widget.c.loadMarkets,
            )
          : BkEmptyState(
              compact: true,
              icon: Icons.storefront_outlined,
              headline: 'No markets are listed yet.',
              body: 'A ladder needs a market to rest on. None are listed '
                  'right now.',
              actionLabel: 'Try again',
              onAction: widget.c.loadMarkets,
            );
    }
    final sel = _market ?? widget.c.selected ?? markets.first.id;
    final m =
        markets.firstWhere((x) => x.id == sel, orElse: () => markets.first);

    return ExCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Build a ladder', style: BkType.titleSm),
          const SizedBox(height: BkSpace.xs),
          const Text(
            'One tap places every rung. Nothing is sent until you press the '
            'button at the bottom.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
          const Padding(
            padding:
                EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
            child: Text('Market', style: BkType.labelSm),
          ),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: m.id,
            decoration: const InputDecoration(isDense: true),
            items: [
              for (final x in markets)
                DropdownMenuItem(value: x.id, child: Text(x.pair)),
            ],
            onChanged: (v) {
              if (v == null) return;
              setState(() => _market = v);
              _requote(v);
            },
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Centre price (${m.quote})',
            controller: _mid,
            mono: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            helper: m.lastText == null
                // NULL IS NOT ZERO. A market that has never traded has no
                // price to suggest, and suggesting one would be an invention.
                ? 'This market has never traded, so there is no last price to '
                    'centre on. Pick one deliberately.'
                : 'Last traded at ${m.lastText} ${m.quote}.',
            onChanged: (_) => _requote(m.id),
          ),
          BkSpace.gapLg,
          Row(children: [
            Expanded(
              child: _Stepper(
                label: 'Spread',
                suffix: 'bps',
                help: '100 bps is 1%',
                value: _spreadBps,
                min: 1,
                max: 10000,
                step: 10,
                onChanged: (v) {
                  setState(() => _spreadBps = v);
                  _requote(m.id);
                },
              ),
            ),
            BkSpace.hMd,
            Expanded(
              child: _Stepper(
                label: 'Rungs',
                help: 'orders a side',
                value: _rungs,
                min: 1,
                max: 20,
                step: 1,
                onChanged: (v) {
                  setState(() => _rungs = v);
                  _requote(m.id);
                },
              ),
            ),
          ]),
          BkSpace.gapLg,
          // The labels rename themselves to the pair's own assets: "base
          // capital" means nothing until it says which coin it is.
          BkField(
            label: '${m.base} to sell (asks)',
            controller: _base,
            mono: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            helper: 'Spread across the rungs above the centre price.',
            onChanged: (_) => _requote(m.id),
          ),
          BkSpace.gapLg,
          BkField(
            label: '${m.quote} to spend (bids)',
            controller: _quote,
            mono: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            helper: 'Spread across the rungs below the centre price.',
            onChanged: (_) => _requote(m.id),
          ),
          BkSpace.gapLg,
          if (_quoteError != null)
            ExAdvice(_quoteError!, tone: ExTone.warn, icon: Icons.info_outline),
          if (_preview != null) _Preview(q: _preview!, market: m),
          if (_preview != null && _preview!.loses) ...[
            BkSpace.gapSm,
            BkCard(
              tone: BkCardTone.bad,
              padding: const EdgeInsets.symmetric(horizontal: BkSpace.sm),
              child: CheckboxListTile(
                value: _accepted,
                onChanged: (v) => setState(() => _accepted = v ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  'I understand this spread is below break-even and loses '
                  'money on every round trip.',
                  style: BkType.bodySm.copyWith(color: Bk.textPrimary),
                ),
              ),
            ),
          ],
          if (_error != null) ...[
            BkSpace.gapMd,
            ExAdvice(_error!, tone: ExTone.bad, icon: Icons.error_outline),
          ],
          if (_notice != null) ...[
            BkSpace.gapMd,
            ExAdvice(_notice!,
                tone: ExTone.good, icon: Icons.check_circle_outline),
          ],
          BkSpace.gapLg,
          if (_preview == null)
            const Padding(
              padding: EdgeInsets.only(bottom: BkSpace.sm),
              child: Text(
                'Enter a centre price to price the ladder first.',
                style: BkType.caption,
              ),
            )
          else if (_preview!.loses && !_accepted)
            const Padding(
              padding: EdgeInsets.only(bottom: BkSpace.sm),
              child: Text(
                'Tick the box above to place a ladder the venue prices as '
                'below break-even.',
                style: BkType.caption,
              ),
            ),
          // KEPT AS A FilledButton: the app theme gives it the primary
          // button's exact fill, height, radius and label weight, and this is
          // the control the ladder review harness asserts by type.
          FilledButton(
            onPressed:
                _busy || _preview == null || (_preview!.loses && !_accepted)
                    ? null
                    : () => _place(m.id),
            child: Text(_busy ? 'Placing…' : 'Place the ladder'),
          ),
        ],
      ),
    );
  }

  Future<void> _place(String market) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final r = await widget.c.client.openLadder(
        market: market,
        mid: _mid.text.trim(),
        spreadBps: _spreadBps,
        rungs: _rungs,
        baseCapital: _base.text.trim().isEmpty ? '0' : _base.text.trim(),
        quoteCapital: _quote.text.trim().isEmpty ? '0' : _quote.text.trim(),
        // ONLY ever the box the user ticked.
        acceptLoss: _accepted,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = 'Placed ${fig(r['orders'])} orders.'
            '${r['loses'] == true ? ' The venue still reports this spread as below break-even.' : ''}'
            '${r['note'] == null ? '' : ' ${r['note']}'}';
      });
      widget.c.refreshTick.value++;
      await widget.c.loadAccount();
      await widget.c.loadBadges();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }
}

class _Preview extends StatelessWidget {
  const _Preview({required this.q, required this.market});
  final LadderQuote q;
  final ExchangeMarket market;

  @override
  Widget build(BuildContext context) {
    return BkCard(
      tone: q.loses ? BkCardTone.bad : BkCardTone.sunken,
      padding: const EdgeInsets.all(BkSpace.md),
      radius: BkRadius.sm,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            const Expanded(
              child: Text('What this ladder commits', style: BkType.labelSm),
            ),
            if (q.loses) const ExPill('BELOW BREAK-EVEN', tone: ExTone.bad),
          ]),
          const SizedBox(height: BkSpace.sm),
          // The same label/value row the rest of the tab uses, so this card
          // reads as part of the pane it sits in.
          BkKeyValue(label: 'Bids', value: ExText('${q.bidCount}')),
          BkKeyValue(label: 'Asks', value: ExText('${q.askCount}')),
          BkKeyValue(
              label: '${market.base} committed', value: ExText(q.baseNeeded)),
          BkKeyValue(
              label: '${market.quote} committed', value: ExText(q.quoteNeeded)),
          BkKeyValue(
              label: 'Break-even', value: ExText('${q.breakEvenBps} bps')),
          if (q.note.isNotEmpty) ...[
            const SizedBox(height: BkSpace.sm),
            Text(
              q.note,
              style: q.loses
                  ? BkType.bodySm.copyWith(color: Bk.statusBad)
                  : BkType.bodySm,
            ),
          ],
        ],
      ),
    );
  }
}

/// A number you nudge. Both targets are a full 44pt — a stepper you have to
/// aim at is a stepper people fight.
class _Stepper extends StatelessWidget {
  const _Stepper({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.onChanged,
    this.suffix,
    this.help,
  });
  final String label;
  final int value;
  final int min;
  final int max;
  final int step;
  final ValueChanged<int> onChanged;

  /// The unit, in the label rather than inside the figure.
  final String? suffix;

  /// One short line saying what the unit means.
  final String? help;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
          child: Text(
            suffix == null ? label : '$label ($suffix)',
            style: BkType.labelSm,
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: Bk.bgRaised2,
            borderRadius: BkRadius.brMd,
            border: Border.all(color: Bk.borderStrong),
          ),
          child: Row(children: [
            BkIconButton(
              icon: Icons.remove_rounded,
              tooltip: 'Less $label',
              color: Bk.textSecondary,
              onPressed: value <= min
                  ? null
                  : () => onChanged((value - step).clamp(min, max)),
            ),
            Expanded(
              child: Text('$value',
                  textAlign: TextAlign.center, style: BkType.amount),
            ),
            BkIconButton(
              icon: Icons.add_rounded,
              tooltip: 'More $label',
              color: Bk.textSecondary,
              onPressed: value >= max
                  ? null
                  : () => onChanged((value + step).clamp(min, max)),
            ),
          ]),
        ),
        if (help != null)
          Padding(
            padding: const EdgeInsets.only(left: BkSpace.xs, top: BkSpace.xs),
            child: Text(help!, style: BkType.caption),
          ),
      ],
    );
  }
}

class _LadderPositions extends StatelessWidget {
  const _LadderPositions({required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<List<LadderPosition>>(
      what: 'your ladders',
      reloadOn: c.refreshTick,
      load: c.client.ladders,
      builder: (context, rows, reload) {
        final open = rows.where((p) => p.open).length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExHeader(
              title: 'Your ladders',
              note: rows.isEmpty
                  ? 'None placed.'
                  : '$open open of ${rows.length}.',
            ),
            ExRows(
              emptyHeadline: 'None placed.',
              emptyBody: 'A ladder you place appears here with its spread, '
                  'what is still resting and what has filled.',
              rows: [
                for (final p in rows)
                  ExRow(
                    title: p.market,
                    closed: !p.open,
                    subtitle: '${p.rungs} rungs · centre ${fig(p.mid)}'
                        ' · ${exWhen(p.createdAt)}',
                    fields: [
                      (
                        'Spread',
                        ExText('${(p.spreadBps / 100).toStringAsFixed(2)}%')
                      ),
                      ('Resting', ExNum(p.resting)),
                      ('Filled', ExNum(p.filled)),
                    ],
                    trailing: p.open
                        ? BkIconButton(
                            icon: Icons.close_rounded,
                            tooltip: 'Close this ladder',
                            destructive: true,
                            onPressed: () => _close(context, p, reload),
                          )
                        : ExPill(p.state),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// CLOSING IS CONFIRMED, because it is two different things at once: the
  /// resting orders are cancelled, and the rungs that already filled are real
  /// trades that closing does not reverse.
  Future<void> _close(BuildContext context, LadderPosition p,
      Future<void> Function() reload) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Close this ladder?',
      message: 'Every order of this ladder still resting on ${p.market} is '
          'cancelled.',
      consequence: 'Rungs that have already filled were real trades. Closing '
          'the ladder does not reverse them.',
      confirmLabel: 'Close the ladder',
      cancelLabel: 'Leave it resting',
    );
    if (!ok || !context.mounted) return;
    try {
      final r = await c.client.closeLadder(p.id);
      if (!context.mounted) return;
      bkSnack(
        context,
        'Cancelled ${r.cancelled} resting order'
        '${r.cancelled == 1 ? '' : 's'}.',
        tone: BkTone.good,
        // NAMED, NOT HIDDEN: a ladder that did its job is mostly filled, and
        // those fills were real trades that are not reversed by closing it.
        fix: r.alreadyFilledOrGone == 0
            ? null
            : '${r.alreadyFilledOrGone} rung'
                '${r.alreadyFilledOrGone == 1 ? '' : 's'} had already filled '
                'or gone — those were real trades and are not reversed.',
      );
      await reload();
      await c.loadAccount();
      await c.loadBadges();
    } catch (e) {
      if (!context.mounted) return;
      bkSnack(context, 'Could not close: ${exSay(e)}',
          tone: BkTone.bad,
          fix: 'The ladder is unchanged — its orders are still resting.');
    }
  }
}
