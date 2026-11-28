// cockpit_view.dart — COCKPIT: the bots' home surface. Aggregate P&L hero +
// curve, the headline numbers as labelled tabular rows, the portfolio live-cap
// meter, a Paper/Live filter, and one card per bot. Every figure comes from
// BotRunner.aggregate()/dashboard() — the real persisted deal state, never mock
// data; an empty cockpit invites creating the first bot.
//
// Built entirely on the shared kit (`lib/ui/components.dart` on
// `lib/ui/tokens.dart` + `Bk`'s colour roles): one `BkAmountSize.hero` (the
// portfolio P&L), everything else quiet, labelled and tabular. The screen's one
// primary action ("Create a bot") lives in the hosting `BkScaffold(footer:)`.
//
// BLOCK/FIAT RULE: a bot that settles in BLOCK or a BLOCK-20 token must never
// show a USD figure, so its cards render the number as unavailable and the
// combined hero is withheld with an explanation rather than quietly mixing a
// BLOCK-derived fiat value into the total. See `botFiatAllowed`.

import 'package:flutter/material.dart';

import '../../agent/bots.dart' as b;
import '../../state/bots_controller.dart';
import '../../theme.dart';
import '../../ui/charts/sparkline.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import 'bots_widgets.dart';

enum BotFilter { all, paper, live }

/// Coerce a persisted micro-unit value to BigInt. Deal state round-trips through
/// JSON/secure-storage, where a BigInt comes back as a String (or int) — a plain
/// `x as BigInt?` would THROW and grey out the cockpit. Tolerates all shapes.
BigInt? _big(dynamic v) {
  if (v == null) return null;
  if (v is BigInt) return v;
  if (v is int) return BigInt.from(v);
  if (v is String) return BigInt.tryParse(v.trim());
  if (v is double) return BigInt.from(v);
  return null;
}

int _int0(dynamic v) =>
    (v is num) ? v.toInt() : (v is String ? (int.tryParse(v) ?? 0) : 0);

/// This bot's cumulative realized-P&L curve from its own closed deals, in
/// close-time order (starts at 0). Empty/short until deals close.
List<double> _series(b.Bot bot) {
  final deals = <Map<String, dynamic>>[];
  for (final d in (bot.state['closedDeals'] as List? ?? const [])) {
    if (d is Map) deals.add(d.cast<String, dynamic>());
  }
  deals.sort((a, c) => _int0(a['closedAt']).compareTo(_int0(c['closedAt'])));
  final out = <double>[0];
  var cum = 0.0;
  for (final d in deals) {
    cum += (b.ucToUsd(_big(d['realizedUc'])) ?? 0);
    out.add(cum);
  }
  return out;
}

class CockpitView extends StatelessWidget {
  const CockpitView({
    super.key,
    required this.controller,
    required this.filter,
    required this.onFilter,
    required this.onOpenBot,
    required this.onCreate,
    required this.onRefresh,
    this.error,
    this.onDismissError,
  });

  final BotsController controller;
  final BotFilter filter;
  final ValueChanged<BotFilter> onFilter;
  final ValueChanged<String> onOpenBot;
  final VoidCallback onCreate;

  /// Pull-to-refresh: runs one tick of every enabled bot.
  final Future<void> Function() onRefresh;

  /// What went wrong the last time we asked the bots to run, in the user's
  /// terms. Rendered as a designed [BkErrorBanner] with a retry.
  final String? error;
  final VoidCallback? onDismissError;

  List<b.Bot> _filtered() {
    final all = controller.bots();
    switch (filter) {
      case BotFilter.paper:
        return all.where((x) => x.mode == 'paper').toList();
      case BotFilter.live:
        return all.where((x) => x.mode == 'live').toList();
      case BotFilter.all:
        return all;
    }
  }

  // Cumulative realized across every bot's CLOSED deals, ordered by close time —
  // the real P&L curve (empty when nothing has closed yet).
  List<double> _heroSeries() {
    final deals = <Map<String, dynamic>>[];
    for (final bot in controller.bots()) {
      for (final d in (bot.state['closedDeals'] as List? ?? const [])) {
        if (d is Map) deals.add(d.cast<String, dynamic>());
      }
    }
    deals.sort((a, c) => _int0(a['closedAt']).compareTo(_int0(c['closedAt'])));
    final out = <double>[0];
    var cum = 0.0;
    for (final d in deals) {
      cum += (b.ucToUsd(_big(d['realizedUc'])) ?? 0);
      out.add(cum);
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final all = controller.bots();
    final bots = _filtered();

    num realized = 0, unrealized = 0, allocLive = 0, committedLive = 0;
    int paperCount = 0, liveCount = 0, totalDeals = 0, wins = 0, today = 0;
    final cutoff = DateTime.now().millisecondsSinceEpoch - 24 * 3600 * 1000;
    num todayUsd = 0;
    var anyBlockDenominated = false;
    for (final bot in all) {
      if (!botFiatAllowed(bot)) anyBlockDenominated = true;
      final d = controller.dashboard(bot.id);
      if (d == null) continue;
      realized += (d['realizedUsd'] as num?) ?? 0;
      unrealized += (d['unrealizedUsd'] as num?) ?? 0;
      totalDeals += _int0(d['totalDeals']);
      wins += _int0(d['winCount']);
      if (bot.mode == 'live') {
        liveCount++;
        allocLive += bot.allocationUsd;
        committedLive += (d['committedUsd'] as num?) ?? 0;
      } else {
        paperCount++;
      }
      for (final cd in (bot.state['closedDeals'] as List? ?? const [])) {
        if (cd is Map && _int0(cd['closedAt']) >= cutoff) {
          todayUsd += (b.ucToUsd(_big(cd['realizedUc'])) ?? 0);
          today++;
        }
      }
    }
    final totalPnl = realized + unrealized;
    final winRate = totalDeals > 0 ? (wins / totalDeals * 100).round() : null;

    return BkPullToRefresh(
      onRefresh: onRefresh,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, 0, BkSpace.page, BkSpace.xxl),
        children: [
          if (error != null) ...[
            BkErrorBanner(
              message: "Your bots couldn't be checked just now",
              fix: 'Pull down to try again. Nothing was traded, and no bot was '
                  'changed.',
              detail: error,
              onRetry: onRefresh,
              onDismiss: onDismissError,
            ),
            BkSpace.gapLg,
          ],
          if (liveCount > 0 && !controller.serverLiveEnabled) ...[
            const BkNotice(
              tone: BkTone.warn,
              message: 'Live trading is switched off on Blockle\'s server right '
                  'now, so your live bots are armed but not trading. That is '
                  'why their numbers are not moving.',
            ),
            BkSpace.gapLg,
          ],
          BkFadeIn(
            child: _HeroPnl(
              totalPnl: totalPnl,
              realized: realized,
              unrealized: unrealized,
              series: _heroSeries(),
              fiatWithheld: anyBlockDenominated,
            ),
          ),
          BkSpace.gapLg,

          // The headline numbers as labelled, tabular rows — no value can be
          // mistaken for its neighbour, and nothing clips at any text size.
          BkCard(
            padding: const EdgeInsets.symmetric(
                horizontal: BkSpace.lg, vertical: BkSpace.sm),
            child: Column(
              children: [
                BkKeyValue(
                  label: 'Bots running',
                  text: '${paperCount + liveCount}',
                  hint: '$paperCount on paper · $liveCount live',
                ),
                const BkDivider(),
                BkKeyValue(
                  label: 'Live allocation in use',
                  // The hint has to agree with the value beside it: a withheld
                  // figure under "of $2,000 capped" still states a dollar
                  // total that includes a BLOCK bot's allocation.
                  hint: anyBlockDenominated
                      ? 'capped in US dollars'
                      : 'of ${moneyUsd(allocLive, sign: false)} capped',
                  value: anyBlockDenominated
                      ? const Text('Not shown in USD', style: BkType.amountSm)
                      : usdAmount(committedLive,
                          label: '', signed: false, alignEnd: true),
                ),
                const BkDivider(),
                BkKeyValue(
                  label: 'Last 24 hours',
                  hint: 'across $today ${today == 1 ? 'deal' : 'deals'}',
                  value: anyBlockDenominated
                      ? const Text('Not shown in USD', style: BkType.amountSm)
                      : usdAmount(todayUsd, label: '', alignEnd: true),
                ),
                const BkDivider(),
                BkKeyValue(
                  label: 'Deals won',
                  text: winRate != null ? '$winRate%' : '—',
                  hint: totalDeals > 0
                      ? '$wins of $totalDeals closed deals'
                      : 'no closed deals yet',
                ),
              ],
            ),
          ),
          BkSpace.gapMd,
          _CapCard(
            controller: controller,
            inUse: committedLive,
            fiatWithheld: anyBlockDenominated,
          ),

          const BkSectionHeader(
            title: 'Your bots',
            subtitle: 'Tap one to see its deal, its numbers and its controls.',
          ),
          if (all.isNotEmpty) ...[
            BkSegmented<BotFilter>(
              value: filter,
              onChanged: onFilter,
              segments: const [
                BkSegment(value: BotFilter.all, label: 'All'),
                BkSegment(value: BotFilter.paper, label: 'Paper'),
                BkSegment(value: BotFilter.live, label: 'Live'),
              ],
            ),
            BkSpace.gapMd,
          ],

          if (all.isEmpty)
            BkCard(
              padding: EdgeInsets.zero,
              child: BkEmptyState(
                iconName: 'bot',
                headline: 'Create your first bot',
                body: 'Pick a starting point, choose what to trade, set one '
                    'amount. Every bot starts on paper, so you can watch it '
                    'work before any real money is involved.',
                actionLabel: 'Create a bot',
                onAction: onCreate,
                compact: true,
              ),
            )
          else if (bots.isEmpty)
            BkCard(
              padding: EdgeInsets.zero,
              child: BkEmptyState(
                icon: Icons.filter_alt_off_rounded,
                headline: filter == BotFilter.live
                    ? 'No live bots yet'
                    : 'No paper bots yet',
                body: filter == BotFilter.live
                    ? 'You have ${all.length} '
                        '${all.length == 1 ? 'bot' : 'bots'} on paper. Open one '
                        'and review it to go live.'
                    : 'All of your bots are live. Switch the filter to All to '
                        'see them.',
                actionLabel: 'Show all bots',
                onAction: () => onFilter(BotFilter.all),
                compact: true,
              ),
            )
          else
            for (final bot in bots)
              Padding(
                padding: const EdgeInsets.only(bottom: BkSpace.md),
                child: _BotCard(
                  bot: bot,
                  controller: controller,
                  onOpen: () => onOpenBot(bot.id),
                ),
              ),

          BkSpace.gapLg,
          const BkNotice(
            tone: BkTone.neutral,
            icon: Icons.shield_outlined,
            message:
                'Non-custodial. Your main wallet keys never leave this device. '
                'A live bot trades from its own allocation-capped sub-account '
                'key that you can revoke at any time — held only while the bot '
                'runs, and wiped on stop, kill or restart. Inside its cap a '
                'live bot trades without asking again, but every order still '
                'passes your session caps, the allowlist, the audit log, the '
                '0.05% fee and the kill switch. Mainnet stays off until you '
                'turn it on.',
          ),
        ],
      ),
    );
  }
}

/// The one bold moment on this screen: combined P&L across every bot.
class _HeroPnl extends StatelessWidget {
  const _HeroPnl({
    required this.totalPnl,
    required this.realized,
    required this.unrealized,
    required this.series,
    required this.fiatWithheld,
  });
  final num totalPnl, realized, unrealized;
  final List<double> series;

  /// True when at least one bot settles in BLOCK, so a combined fiat total
  /// would be a BLOCK→USD figure the app must never show.
  final bool fiatWithheld;

  @override
  Widget build(BuildContext context) {
    if (fiatWithheld) {
      return const BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Combined profit & loss', style: BkType.labelSm),
            BkSpace.gapSm,
            Text('Not shown in USD', style: BkType.amountTitle),
            BkSpace.gapSm,
            Text(
              'One or more of your bots settles in BLOCK. Blockle never shows '
              'a dollar value for BLOCK, so there is no combined dollar total '
              '— open each bot to see its own figures.',
              style: BkType.bodySm,
            ),
          ],
        ),
      );
    }
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          usdAmount(totalPnl,
              label: 'Combined profit & loss · all bots',
              size: BkAmountSize.hero),
          BkSpace.gapMd,
          Row(children: [
            Expanded(
              child: usdAmount(realized,
                  label: 'Realized', size: BkAmountSize.caption),
            ),
            Expanded(
              child: usdAmount(unrealized,
                  label: 'Still open', size: BkAmountSize.caption),
            ),
          ]),
          BkSpace.gapLg,
          if (series.length >= 2)
            BkSparkline(
              values: series,
              height: 72,
              semanticsLabel: 'Profit curve across every closed deal, '
                  '${totalPnl >= 0 ? 'up' : 'down'} overall',
            )
          else
            const SizedBox(
              height: 72,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'No closed deals yet — the profit curve appears here as soon '
                  'as a deal closes.',
                  style: BkType.caption,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Opt-in PORTFOLIO live-exposure ceiling: aggregate committed live allocation
/// against the cap, with a meter, and a tap to set or clear it. The engine
/// enforces it at arm time — this is the surface for it.
class _CapCard extends StatelessWidget {
  const _CapCard({
    required this.controller,
    required this.inUse,
    required this.fiatWithheld,
  });
  final BotsController controller;
  final num inUse;

  /// At least one live bot settles in BLOCK, so [inUse] — the sum of every
  /// live bot's committed USD — is partly a BLOCK→USD valuation and cannot be
  /// shown. The LIMIT is still a figure the user typed in dollars, so it
  /// stays; only the committed side and the bar derived from it are withheld.
  final bool fiatWithheld;

  Future<void> _edit(BuildContext context) async {
    final cur = controller.portfolioLiveCapUsd;
    final ctl =
        TextEditingController(text: cur == null ? '' : cur.toStringAsFixed(0));
    final v = await bkShowSheet<Object?>(
      context,
      title: 'Total limit for live bots',
      subtitle: 'A ceiling on everything your live bots can commit at once.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Limit in US dollars',
            controller: ctl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            helper: 'Starting a bot that would push the total over this is '
                'refused. Leave empty for no limit.',
            hintText: '2000',
          ),
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(
          children: [
            BkButton.primary(
              label: 'Save limit',
              onPressed: () =>
                  Navigator.of(sheetCtx).pop(num.tryParse(ctl.text.trim())),
            ),
            if (cur != null) ...[
              BkSpace.gapSm,
              BkButton.secondary(
                label: 'Remove the limit',
                onPressed: () => Navigator.of(sheetCtx).pop('clear'),
              ),
            ],
          ],
        ),
      ),
    );
    if (v == 'clear') {
      await controller.setPortfolioLiveCap(null);
    } else if (v is num) {
      await controller.setPortfolioLiveCap(v);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cap = controller.portfolioLiveCapUsd;
    final frac = (cap != null && cap > 0)
        ? (inUse / cap).clamp(0.0, 1.0).toDouble()
        : 0.0;
    final over = cap != null && inUse >= cap;
    return BkCard(
      onTap: () => _edit(context),
      semanticLabel: 'Total limit for live bots',
      padding: const EdgeInsets.all(BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            BkIconBadge(
              icon: Icons.account_balance_outlined,
              size: 34,
              color: cap == null ? Bk.textTertiary : Bk.brand,
              fill: cap == null ? Bk.bgRaised2 : Bk.brandWash,
            ),
            BkSpace.hMd,
            const Expanded(
              child: Text('Total limit for live bots',
                  style: BkType.titleSm, maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            ),
            BkSpace.hSm,
            Flexible(
              child: Text(
                cap == null
                    ? 'Off'
                    : fiatWithheld
                        ? '${moneyUsd(cap, sign: false)} limit'
                        : '${moneyUsd(inUse, sign: false)} / ${moneyUsd(cap, sign: false)}',
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: BkType.amountSm
                    .copyWith(color: over ? Bk.statusBad : Bk.textSecondary),
              ),
            ),
            const Icon(Icons.chevron_right_rounded,
                size: 20, color: Bk.textTertiary),
          ]),
          BkSpace.gapSm,
          if (cap == null)
            const Text(
              'Not set. Tap to cap how much all of your live bots can commit '
              'between them.',
              style: BkType.caption,
            )
          else if (fiatWithheld)
            const Text(
              'Committed is not shown in US dollars — one or more of your live '
              'bots settles in BLOCK. The limit itself is still enforced '
              'across all of them.',
              style: BkType.caption,
            )
          else ...[
            AllocBar(fraction: frac, over: over),
            BkSpace.gapXs,
            Text(
              over
                  ? 'At the limit — no live bot can commit more until something '
                      'closes.'
                  : '${(frac * 100).round()}% of your limit is committed.',
              style: BkType.caption.copyWith(
                  color: over ? Bk.statusBad : Bk.textTertiary),
            ),
          ],
        ],
      ),
    );
  }
}

/// One bot, as a tappable card: what it is, whether it is paper or live, how
/// much of its cap is working, and how it is doing.
class _BotCard extends StatelessWidget {
  const _BotCard({
    required this.bot,
    required this.controller,
    required this.onOpen,
  });
  final b.Bot bot;
  final BotsController controller;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final d = controller.dashboard(bot.id) ?? const {};
    final pair = bot.pairs().isNotEmpty ? bot.pairs().first : 'AI-chosen pairs';
    final pnl = ((d['realizedUsd'] as num?) ?? 0) +
        ((d['unrealizedUsd'] as num?) ?? 0);
    final used = (d['committedUsd'] as num?) ?? 0;
    final cap = bot.allocationUsd;
    final status = (d['status'] as String?) ?? 'paused';
    final typeLabel = bot.type.isEmpty
        ? 'Bot'
        : bot.type[0].toUpperCase() + bot.type.substring(1);
    final fiatOk = botFiatAllowed(bot);
    final series = _series(bot);

    return BkCard(
      onTap: onOpen,
      semanticLabel: '${bot.name}, ${bot.mode == 'live' ? 'live' : 'paper'}',
      padding: const EdgeInsets.all(BkSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(bot.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BkType.titleSm),
                    const SizedBox(height: BkSpace.xxs),
                    Text(pair, style: BkType.mono.copyWith(fontSize: 12)),
                  ],
                ),
              ),
              BkSpace.hSm,
              ModeBadge(live: bot.mode == 'live'),
            ],
          ),
          BkSpace.gapMd,
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              BkBadge(label: typeLabel, tone: BkTone.brand),
              StatusDot(status: status),
            ],
          ),
          BkSpace.gapLg,
          // THE SAME GATE AS THE P&L BLOCK BELOW. `used` is
          // ucToUsd(committedUc) — a BLOCK→USD valuation for a bot trading a
          // BLOCK pair — so a card cannot withhold the P&L as "settles in
          // BLOCK" and then print the committed figure in dollars two rows up.
          // With no USD figure the bar's fraction has nothing honest to show
          // either, so it goes with it.
          Row(children: [
            const Expanded(child: Text('Working', style: BkType.labelSm)),
            BkSpace.hSm,
            Flexible(
              child: Text(
                fiatOk
                    ? '${moneyUsd(used, sign: false)} of '
                        '${moneyUsd(cap, sign: false)}'
                    : 'Not shown in USD — settles in BLOCK',
                textAlign: TextAlign.right,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: BkType.amountSm,
              ),
            ),
          ]),
          if (fiatOk) ...[
            BkSpace.gapSm,
            AllocBar(fraction: cap > 0 ? used / cap : 0),
          ],
          BkSpace.gapLg,
          const BkDivider(),
          BkSpace.gapMd,
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: fiatOk
                    ? usdAmount(pnl, label: 'Profit & loss')
                    : const Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Profit & loss', style: BkType.labelSm),
                          SizedBox(height: BkSpace.xxs),
                          Text('Not shown in USD — settles in BLOCK',
                              style: BkType.amountSm),
                        ],
                      ),
              ),
              if (fiatOk && series.length >= 2)
                SizedBox(
                  width: 76,
                  child: BkSparkline(
                    values: series,
                    height: 30,
                    strokeWidth: 1.5,
                    semanticsLabel: '${bot.name} profit trend, '
                        '${pnl >= 0 ? 'up' : 'down'} overall',
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The Paper / Live (+ All) filter, as the kit's segmented control. Kept as a
/// named widget because it is the one piece of cockpit chrome other surfaces
/// (and the widget tests) address directly.
class BotFilterSeg extends StatelessWidget {
  const BotFilterSeg({super.key, required this.filter, required this.onFilter});
  final BotFilter filter;
  final ValueChanged<BotFilter> onFilter;

  @override
  Widget build(BuildContext context) => BkSegmented<BotFilter>(
        value: filter,
        onChanged: onFilter,
        segments: const [
          BkSegment(value: BotFilter.all, label: 'All'),
          BkSegment(value: BotFilter.paper, label: 'Paper'),
          BkSegment(value: BotFilter.live, label: 'Live'),
        ],
      );
}
