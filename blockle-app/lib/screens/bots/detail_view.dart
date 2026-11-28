// detail_view.dart — BOT DETAIL: the active deal as a vertical stepper (base ->
// safety fills -> next armed -> take-profit), the bot's numbers as labelled
// tabular rows, and its controls. Everything reads the real persisted deal
// state; the controls call only the BotRunner's gated lifecycle methods.
//
// Built on the shared kit. The ONE primary action (Pause / Resume) lives in
// `BkScaffold(footer:)` where a thumb reaches it; everything that edits or
// removes the bot sits in a labelled "Manage this bot" group further up the
// page, with Delete marked destructive and routed through
// `bkConfirmDestructive` — so the irreversible control is never the one under
// your thumb.
//
// BLOCK/FIAT RULE: when a bot settles in BLOCK or a BLOCK-20 token, every
// dollar figure on this page would be a BLOCK→USD value, which this app never
// shows. Those figures render as unavailable with a one-line explanation
// instead. See `botFiatAllowed` in bots_widgets.dart.

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../agent/bots.dart' as b;
import '../../agent/notify.dart' show formatQty;
import '../../services/moonpay.dart';
import '../../services/open_url.dart';
import '../../state/bots_controller.dart';
import '../../state/multichain_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import '../accounts_screen.dart' show MoonPaySellScreen;
import 'bots_widgets.dart';

/// Coerce a persisted micro-unit value to BigInt. Deal state round-trips through
/// JSON/secure-storage, where a BigInt comes back as a String (or int) — a plain
/// `x as BigInt?` would THROW on those and crash the detail screen. This tolerates
/// BigInt / int / String / num / null.
BigInt? _big(dynamic v) {
  if (v == null) return null;
  if (v is BigInt) return v;
  if (v is int) return BigInt.from(v);
  if (v is String) return BigInt.tryParse(v.trim());
  if (v is double) return BigInt.from(v);
  return null;
}

/// The placeholder used wherever a figure exists but may not be shown in fiat.
const String _kNoFiat = 'Not shown in USD';

class DetailView extends StatelessWidget {
  const DetailView({
    super.key,
    required this.controller,
    required this.botId,
    required this.onBack,
    required this.onClonedTo,
  });
  final BotsController controller;
  final String botId;
  final VoidCallback onBack;
  final ValueChanged<String> onClonedTo;

  @override
  Widget build(BuildContext context) {
    final bot = controller.bot(botId);
    if (bot == null) {
      return BkScaffold(
        title: 'Bot',
        largeTitle: false,
        leading: BkIconButton(
          icon: Icons.arrow_back_ios_new_rounded,
          tooltip: 'Back to your bots',
          onPressed: onBack,
        ),
        child: BkEmptyState(
          icon: Icons.search_off_rounded,
          headline: 'This bot is gone',
          body: 'It was deleted, or it was never saved. Your other bots are '
              'unaffected.',
          actionLabel: 'Back to your bots',
          onAction: onBack,
        ),
      );
    }

    // Kick a throttled server-activity refresh so the card below is fresh.
    controller.refreshServerActivity();
    final d = controller.dashboard(botId) ?? const <String, dynamic>{};
    final deal = _openDeal(bot);
    final pair =
        bot.pairs().isNotEmpty ? bot.pairs().first : 'AI-chosen pairs';
    final fiatOk = botFiatAllowed(bot);
    final running = bot.enabled;
    final typeLabel = bot.type.isEmpty
        ? 'Bot'
        : bot.type[0].toUpperCase() + bot.type.substring(1);
    final halt = d['haltReason'] as String?;
    final lastError = d['lastError'] as String?;

    return BkScaffold(
      title: bot.name,
      subtitle: '$typeLabel · $pair',
      largeTitle: false,
      leading: BkIconButton(
        icon: Icons.arrow_back_ios_new_rounded,
        tooltip: 'Back to your bots',
        onPressed: onBack,
      ),
      padded: false,
      footer: running
          ? BkButton.secondary(
              label: 'Pause this bot',
              icon: Icons.pause_rounded,
              onPressed: () => controller.pause(bot.id),
            )
          : BkButton.primary(
              label: bot.mode == 'live' ? 'Resume live trading' : 'Resume',
              icon: Icons.play_arrow_rounded,
              onPressed: () => _resume(context, bot),
            ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, 0, BkSpace.page, BkSpace.xxl),
        children: [
          // ---- what state is it in -------------------------------------
          BkCard(
            padding: const EdgeInsets.all(BkSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: BkSpace.sm,
                  runSpacing: BkSpace.sm,
                  children: [
                    ModeBadge(live: bot.mode == 'live'),
                    StatusDot(status: (d['status'] as String?) ?? 'paused'),
                  ],
                ),
                BkSpace.gapSm,
                Text(_tickLabel(d), style: BkType.caption),
              ],
            ),
          ),

          if (!fiatOk) ...[
            BkSpace.gapMd,
            const BkNotice(
              message:
                  'This bot settles in BLOCK, and Blockle never shows a dollar '
                  'value for BLOCK. Its amounts are shown as quantities, and '
                  'its dollar figures are left out.',
            ),
          ],

          if (halt != null && !running) ...[
            BkSpace.gapMd,
            BkErrorBanner(
              message: 'Stopped automatically by a risk limit '
                  '(${_haltLabel(halt)})',
              fix: 'Check the amount and the risk settings below, then Resume '
                  'when you are happy with them.',
              actionLabel: 'Edit the amount',
              onAction: () => _edit(context, bot),
            ),
          ] else if (lastError != null && running) ...[
            BkSpace.gapMd,
            BkNotice(
              tone: BkTone.warn,
              message: 'Recent checks have not been able to trade: $lastError. '
                  'The bot keeps trying, and will pause itself if this carries '
                  'on.',
            ),
          ],

          // SERVER-MANAGED live bot: the autopilot executes on the server, so
          // the local engine shows zeros by design — show the server's truth.
          if (d['serverManaged'] == true) ...[
            BkSpace.gapLg,
            const BkSectionHeader(
              title: 'Running on Blockle\'s server',
              subtitle: 'So it keeps trading while the app is closed.',
              padding: EdgeInsets.only(bottom: BkSpace.sm),
            ),
            _serverCard(context, d, fiatOk),
          ],

          // ---- the deal ------------------------------------------------
          const BkSectionHeader(title: 'What it is doing'),
          if (deal != null)
            BkCard(child: _Stepper(bot: bot, deal: deal, fiatOk: fiatOk))
          else if (((d['holdings'] as List?) ?? const []).isNotEmpty)
            _holdings(
                (d['holdings'] as List).cast<Map<String, dynamic>>(), fiatOk)
          else
            _noDeal(bot, d, pair),
          // Scanner "AI picks": show the most recent worthy picks even when the
          // holdings list is empty, so an autopilot that's actively scanning
          // looks alive instead of idle.
          if (bot.type == 'scanner') _scanPicks(d),

          // ---- the numbers ---------------------------------------------
          const BkSectionHeader(title: 'How it is doing'),
          _perfCard(context, bot, d, fiatOk),

          // ---- manage --------------------------------------------------
          const BkSectionHeader(
            title: 'Manage this bot',
            subtitle: 'Deleting a bot cannot be undone.',
          ),
          BkTileGroup(children: [
            BkTile(
              icon: Icons.timer_outlined,
              title: 'How often it checks',
              subtitle: 'More often reacts faster and uses more battery.',
              value: BotsController.tickLabel(
                  (d['pollSec'] as num?)?.toInt() ?? 60),
              onTap: () => _editPollSec(context, bot, d),
            ),
            BkTile(
              icon: Icons.tune_rounded,
              title: 'Amount it can use',
              subtitle: bot.mode == 'live'
                  ? 'Changing this re-arms the bot with the new cap.'
                  : 'The size of the paper budget it trades with.',
              value: moneyUsd(bot.allocationUsd, sign: false),
              onTap: () => _edit(context, bot),
            ),
            BkTile(
              icon: Icons.copy_all_outlined,
              title: 'Duplicate this bot',
              subtitle: 'Makes a paper copy you can change freely.',
              onTap: () => _clone(context, bot),
            ),
            BkTile(
              icon: Icons.delete_outline_rounded,
              title: 'Delete this bot',
              subtitle: 'Stops it and removes it for good.',
              destructive: true,
              onTap: () => _deleteBot(context, bot),
            ),
          ]),

          BkSpace.gapXl,
          BkNotice(
            icon: Icons.notifications_active_outlined,
            message: bot.mode == 'live'
                ? 'Profit alerts are on. When a deal closes in profit into a '
                    'stablecoin you get a notification like '
                    '"+\$5.97 — sold 1.7 SOL → USDC".'
                : 'Paper results appear here and in your bot list. Once this '
                    'bot is live, a closed profit also pops a notification '
                    'like "+\$5.97 — sold 1.7 SOL → USDC".',
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ state

  Map<String, dynamic>? _openDeal(b.Bot bot) {
    final byPair = (bot.state['byPair'] as Map?) ?? const {};
    for (final k in byPair.keys) {
      final ps = byPair[k] as Map?;
      final deal = ps?['deal'];
      if (deal is Map && deal['status'] != 'closed') {
        return deal.cast<String, dynamic>();
      }
    }
    return null;
  }

  // "updated 12s ago · checks every 60s" liveness affordance. Pure UI clock —
  // the engine's determinism is unaffected (this never feeds back into a tick).
  String _tickLabel(Map<String, dynamic> d) {
    final last = (d['lastTickAt'] as num?)?.toInt() ?? 0;
    final poll = (d['pollSec'] as num?)?.toInt() ?? 60;
    final every = 'checks every ${BotsController.tickLabel(poll)}';
    if (last <= 0) return every;
    final ago = ((DateTime.now().millisecondsSinceEpoch - last) / 1000).round();
    final agoStr = ago < 2
        ? 'just now'
        : ago < 60
            ? '${ago}s ago'
            : ago < 3600
                ? '${(ago / 60).round()}m ago'
                : '${(ago / 3600).round()}h ago';
    return 'last checked $agoStr · $every';
  }

  String _haltLabel(String r) => r == 'max-drawdown'
      ? 'it lost more than you allowed'
      : r == 'loss-streak'
          ? 'too many losing deals in a row'
          : r == 'repeated-errors'
              ? 'its orders kept failing'
              : r;

  // ------------------------------------------------------------------ cards

  // ACTIVE POSITIONS — scanner (sniper) + indicator bots hold assets in the
  // planner ledger rather than a byPair deal; show them so the bot visibly
  // holds something it is trading.
  Widget _holdings(List<Map<String, dynamic>> holdings, bool fiatOk) {
    return BkTileGroup(children: [
      for (final h in holdings)
        Builder(builder: (_) {
          final sym = '${h['symbol']}';
          final dec = (h['decimals'] as num?)?.toInt();
          final units = BigInt.tryParse('${h['units'] ?? '0'}') ?? BigInt.zero;
          final value = h['valueUsd'] as num?;
          final unreal = h['unrealizedUsd'] as num?;
          final cost = h['costUsd'] as num?;
          final showFiat = fiatOk && BkFiat.allowed(symbol: sym);
          return BkTile(
            title: '${formatQty(units, decimals: dec)} $sym',
            subtitle: !showFiat
                ? 'Held — shown in $sym only'
                : value != null
                    ? 'Worth ${moneyUsd(value, sign: false)} right now'
                    : (cost != null
                        ? 'Cost ${moneyUsd(cost, sign: false)} · waiting for a '
                            'price'
                        : 'Waiting for a price'),
            chevron: false,
            trailing: showFiat && unreal != null
                ? usdAmount(unreal, label: 'Open', alignEnd: true)
                : null,
          );
        }),
    ]);
  }

  // The scanner's most recent picks, so an actively-scanning autopilot never
  // reads as idle even before it holds anything.
  Widget _scanPicks(Map<String, dynamic> d) {
    final scan = d['lastScan'] as Map?;
    if (scan == null) return const SizedBox.shrink();
    final worthy = (scan['worthy'] as List?)?.cast<dynamic>() ?? const [];
    final cands = (scan['candidates'] as List?)?.length ?? 0;
    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.md),
      child: BkCard(
        tone: BkCardTone.sunken,
        padding: const EdgeInsets.all(BkSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('LAST SCAN', style: BkType.labelSm),
            BkSpace.gapXs,
            Text(
              worthy.isEmpty
                  ? 'Looked at $cands markets — none were good enough this '
                      'round.'
                  : 'Picked ${worthy.length} of $cands: '
                      '${worthy.take(4).join(', ')}',
              style: BkType.bodySm,
            ),
          ],
        ),
      ),
    );
  }

  // DIAGNOSTIC empty state: say exactly WHY there's no position yet — paused,
  // not checked, price-skipping, scanning, or just waiting — not a dead end.
  Widget _noDeal(b.Bot bot, Map<String, dynamic> d, String pair) {
    final enabled = bot.enabled;
    final lastTick = (d['lastTickAt'] as num?)?.toInt() ?? 0;
    final poll = BotsController.tickLabel((d['pollSec'] as num?)?.toInt() ?? 60);
    final err = d['lastError'];
    final isScanner = bot.type == 'scanner';

    IconData icon;
    String headline;
    String msg;
    if (!enabled) {
      icon = Icons.pause_circle_outline;
      headline = 'Paused, nothing open';
      msg = 'Resume it below and it will start checking every $poll again.';
    } else if (lastTick <= 0) {
      icon = Icons.play_circle_outline;
      headline = 'Starting up';
      msg = 'The first ${isScanner ? 'scan' : 'check'} runs within a few '
          'seconds. Keep this screen open while it works.';
    } else {
      final ago = ((DateTime.now().millisecondsSinceEpoch - lastTick) / 1000)
          .round();
      if (err != null) {
        icon = Icons.error_outline;
        headline = 'Running, but not trading';
        msg = 'It ran ${ago}s ago and could not trade: $err. It keeps trying '
            'every $poll.';
      } else if (isScanner) {
        icon = Icons.radar;
        headline = 'Scanning for something worth buying';
        msg = 'Checking every $poll (last ${ago}s ago). It only buys when a '
            'market clears the safety and score bar — see the last scan below.';
      } else {
        icon = Icons.hourglass_empty;
        headline = 'Waiting for a good entry';
        msg = 'It ran ${ago}s ago with nothing to buy on $pair. If this stays '
            'empty, $pair may not have a usable price.';
      }
    }
    return BkCard(
      padding: EdgeInsets.zero,
      child: BkEmptyState(
          icon: icon, headline: headline, body: msg, compact: true),
    );
  }

  /// SERVER-MANAGED live bot: what the autopilot is ACTUALLY doing on the
  /// server — trades, deployed capital, last runner status — and an honest
  /// banner when live execution is disabled server-side (the reason numbers
  /// would otherwise sit at zero with no explanation).
  Widget _serverCard(BuildContext context, Map<String, dynamic> d, bool fiatOk) {
    final enabled = d['liveEnabled'] != false;
    final spent = (d['spentUsd'] as num?) ?? 0;
    final remaining = d['remainingUsd'] as num?;
    final status = '${d['lastStatus'] ?? 'no report from the server yet'}';
    final trades = (d['serverTrades'] as List?) ?? const [];

    if (!enabled) {
      return const BkNotice(
        tone: BkTone.warn,
        message: 'Live trading is switched OFF on the server right now, so '
            'this bot is armed but not trading — that is why its results are '
            'zero. It starts trading as soon as live execution is switched '
            'back on.',
      );
    }

    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkKeyValue(
            label: 'Put to work',
            value: fiatOk
                ? usdAmount(spent, label: '', signed: false, alignEnd: true)
                : const Text(_kNoFiat, style: BkType.amountSm),
          ),
          if (remaining != null) ...[
            const BkDivider(),
            BkKeyValue(
              label: 'Still available',
              hint: 'inside this bot\'s cap',
              value: fiatOk
                  ? usdAmount(remaining,
                      label: '', signed: false, alignEnd: true)
                  : const Text(_kNoFiat, style: BkType.amountSm),
            ),
          ],
          const BkDivider(),
          BkKeyValue(label: 'Server says', text: status),
          BkSpace.gapMd,
          const Text('RECENT TRADES', style: BkType.labelSm),
          BkSpace.gapXs,
          if (trades.isEmpty)
            const Text('None yet.', style: BkType.bodySm)
          else
            for (final tr in trades.take(6))
              if (tr is Map) _serverTradeRow(context, tr, fiatOk),
        ],
      ),
    );
  }

  Widget _serverTradeRow(
      BuildContext context, Map tr, bool fiatOk) {
    final txid = '${tr['txid'] ?? ''}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: BkSpace.xs),
      child: Row(children: [
        Text(
          fiatOk ? moneyUsd((tr['usd'] as num?) ?? 0, sign: false) : '—',
          style: BkType.amountSm.copyWith(color: Bk.textPrimary),
        ),
        BkSpace.hSm,
        Expanded(
          child: Text(
            '${tr['type'] ?? 'trade'}'
            '${tr['token'] != null ? ' · ${_shortTok('${tr['token']}')}' : ''}',
            overflow: TextOverflow.ellipsis,
            style: BkType.caption,
          ),
        ),
        if (txid.isNotEmpty)
          BkButton.ghost(
            label: _shortTok(txid),
            icon: Icons.open_in_new_rounded,
            onPressed: () {
              final bot = controller.bot(botId);
              if (bot == null) return;
              final u = context
                  .read<MultichainController>()
                  .explorerTxUrl(_cashOutChain(bot), txid);
              if (u != null) openExternal(u);
            },
          ),
      ]),
    );
  }

  static String _shortTok(String s) =>
      s.length <= 12 ? s : '${s.substring(0, 6)}…${s.substring(s.length - 4)}';

  Widget _perfCard(BuildContext context, b.Bot bot, Map<String, dynamic> d,
      bool fiatOk) {
    final unreal = d['unrealizedUsd'] as num?;
    final realized = (d['realizedUsd'] as num?) ?? 0;
    // `as num?)?.toInt()` not `as int?`: a value that round-tripped through JSON
    // can come back as a double (e.g. 3.0), and `3.0 as int?` THROWS — which
    // blanked the whole detail page to a grey screen.
    final totalDeals = (d['totalDeals'] as num?)?.toInt() ?? 0;
    final wins = (d['winCount'] as num?)?.toInt() ?? 0;
    final winRate = totalDeals > 0 ? (wins / totalDeals * 100).round() : null;
    final committed = (d['committedUsd'] as num?) ?? 0;
    final cap = bot.allocationUsd;
    final dd = (d['maxDrawdownUsd'] as num?) ?? 0;
    const noFiat = Text(_kNoFiat, style: BkType.amountSm);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkCard(
          padding: const EdgeInsets.symmetric(
              horizontal: BkSpace.lg, vertical: BkSpace.sm),
          child: Column(children: [
            BkKeyValue(
              label: 'Profit so far',
              hint: totalDeals > 0
                  ? 'from $totalDeals closed ${totalDeals == 1 ? 'deal' : 'deals'}'
                  : 'no closed deals yet',
              value: fiatOk
                  ? usdAmount(realized, label: '', alignEnd: true)
                  : noFiat,
            ),
            const BkDivider(),
            BkKeyValue(
              label: 'Still open',
              hint: unreal == null
                  ? 'waiting for a market price'
                  : 'at today\'s price',
              value: !fiatOk
                  ? noFiat
                  : unreal == null
                      ? const Text('—', style: BkType.amount)
                      : usdAmount(unreal, label: '', alignEnd: true),
            ),
            const BkDivider(),
            BkKeyValue(
              label: 'Amount working',
              hint: 'of ${moneyUsd(cap, sign: false)} it may ever use',
              value: fiatOk
                  ? usdAmount(committed,
                      label: '', signed: false, alignEnd: true)
                  : noFiat,
            ),
            const BkDivider(),
            BkKeyValue(
              label: 'Deals won',
              text: winRate != null ? '$winRate%' : '—',
              hint: '$wins of $totalDeals',
            ),
            const BkDivider(),
            BkKeyValue(
              label: 'Worst drop',
              hint: 'the most it was ever down',
              value: fiatOk
                  ? usdAmount(dd, label: '', signed: false, alignEnd: true)
                  : noFiat,
            ),
          ]),
        ),
        BkSpace.gapSm,
        if (cap > 0) AllocBar(fraction: committed / cap, over: committed >= cap),
        // One-tap CASH OUT of realized gains to fiat (MoonPay sell),
        // pre-filled with the realized amount. Shown only when in profit.
        if (fiatOk && realized > 0) ...[
          BkSpace.gapLg,
          BkButton.secondary(
            label: 'Cash out ${moneyUsd(realized, sign: false)}',
            icon: Icons.account_balance_outlined,
            onPressed: () => _cashOutGains(context, bot, realized),
          ),
        ],
      ],
    );
  }

  // ------------------------------------------------------------- lifecycle

  Future<void> _resume(BuildContext context, b.Bot bot) async {
    if (bot.mode == 'paper') {
      await controller.enablePaper(bot.id);
      return;
    }
    // Live resume is deliberate — a short confirm, then re-arm through the gate.
    final ok = await bkShowSheet<bool>(
      context,
      title: 'Resume live trading?',
      subtitle: '"${bot.name}" will trade real funds again, inside its '
          '${moneyUsd(bot.allocationUsd, sign: false)} cap.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkKeyValue(
            label: 'Most it can ever use',
            text: moneyUsd(bot.allocationUsd, sign: false),
            emphasize: true,
          ),
          const BkKeyValue(
            label: 'Orders inside the cap',
            text: 'Automatic',
            hint: 'no confirmation for each one',
          ),
          BkSpace.gapMd,
          const BkNotice(
            tone: BkTone.warn,
            icon: Icons.shield_outlined,
            message: 'To keep trading while the app is closed, this bot hands '
                'Blockle\'s server a limited signing key for THIS bot\'s chain '
                'and cap only. It is held only while the bot runs — pausing it '
                'or Stop every bot wipes it immediately. No other chain\'s keys '
                'ever leave this device.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(children: [
          BkButton.primary(
            label: 'Resume live trading',
            icon: Icons.bolt_rounded,
            onPressed: () => Navigator.of(sheetCtx).pop(true),
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Keep it paused',
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ]),
      ),
    );
    if (ok != true) return;
    try {
      await controller.armLive(bot.id, allocationUsd: bot.allocationUsd);
    } catch (e) {
      if (context.mounted) {
        bkSnack(context, 'Could not start live trading',
            tone: BkTone.bad, fix: _plain(e));
      }
    }
  }

  Future<void> _editPollSec(
      BuildContext context, b.Bot bot, Map<String, dynamic> d) async {
    final cur = (d['pollSec'] as num?)?.toInt() ?? 60;
    final picked = await bkShowSheet<int>(
      context,
      title: 'How often it checks',
      subtitle: 'Checking more often reacts faster but uses more battery and '
          'network.',
      builder: (ctx) => BkTileGroup(children: [
        for (final s in BotsController.pollSecChoices)
          BkTile(
            title: 'Every ${BotsController.tickLabel(s)}',
            trailing: s == cur
                ? const Icon(Icons.check_rounded, size: 20, color: Bk.brand)
                : null,
            chevron: false,
            onTap: () => Navigator.of(ctx).pop(s),
          ),
      ]),
    );
    if (picked != null) await controller.setPollSec(bot.id, picked);
  }

  Future<void> _edit(BuildContext context, b.Bot bot) async {
    final ctrl =
        TextEditingController(text: bot.allocationUsd.toStringAsFixed(0));
    final ok = await bkShowSheet<bool>(
      context,
      title: 'Amount this bot can use',
      subtitle: bot.mode == 'live'
          ? 'This is a hard cap — the bot can never spend more. Saving re-arms '
              'it with the new figure.'
          : 'The size of the paper budget it trades with.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Amount in US dollars',
            controller: ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            helper: 'To change safety orders or take-profit, duplicate the bot '
                'and set them up on the copy.',
          ),
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(children: [
          BkButton.primary(
            label: 'Save',
            onPressed: () => Navigator.of(sheetCtx).pop(true),
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Cancel',
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ]),
      ),
    );
    if (ok != true) return;
    final v = double.tryParse(ctrl.text.trim()) ?? bot.allocationUsd;
    if (bot.mode == 'live' && bot.enabled) {
      try {
        await controller.armLive(bot.id, allocationUsd: v);
      } catch (e) {
        if (context.mounted) {
          bkSnack(context, 'Could not change the amount',
              tone: BkTone.bad, fix: _plain(e));
        }
      }
    } else {
      bot.allocationUsd = v;
      controller.refresh();
    }
  }

  void _clone(BuildContext context, b.Bot bot) {
    final c = controller.clone(bot.id);
    bkSnack(context, 'Duplicated as a new paper bot',
        tone: BkTone.good,
        fix: 'The copy trades on paper until you review it and go live.');
    onClonedTo(c.id);
  }

  Future<void> _deleteBot(BuildContext context, b.Bot bot) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Delete "${bot.name}"?',
      message: 'This stops the bot and removes it, along with its history, '
          'from this device.',
      consequence: 'This cannot be undone. To stop every bot instead without '
          'deleting anything, use Stop every bot on the bots screen.',
      confirmLabel: 'Delete this bot',
      cancelLabel: 'Keep it',
    );
    if (!ok) return;
    // Halt it first (the scheduler skips it immediately), then delete + leave
    // the now-empty detail view so the UI reflects the removal.
    await controller.stop(bot.id);
    await controller.remove(bot.id);
    onBack();
  }

  /// Cash out realized gains to fiat via a MoonPay SELL of the bot's
  /// profit/quote currency (a USD stablecoin), pre-filled with [realized]. The
  /// MoonPay widget lets the user adjust the amount/chain; this wallet never
  /// sees card or banking details.
  Future<void> _cashOutGains(
      BuildContext context, b.Bot bot, num realized) async {
    final mc = context.read<MultichainController>();
    // Profit settles into the bot's profit currency (falling back to the pair's
    // quote), which is a USD stablecoin — so realized USD ≈ the crypto amount.
    var symbol = 'USDC';
    final pc = bot.config['profitCurrency'];
    if (pc is String && pc.trim().isNotEmpty) {
      symbol = pc.trim().toUpperCase();
    } else {
      try {
        symbol = b.splitPair(bot.pairs().first)[1];
      } catch (_) {}
    }
    final chain = _cashOutChain(bot);
    final acct = await mc.addressFor(chain);
    final url = await moonpayCashOutGains(
      config: mc.moonpayConfig,
      chain: chain,
      kind: 'erc20',
      symbol: symbol,
      walletAddress: acct?.address,
      gainAmount: realized,
    );
    if (!context.mounted) return;
    if (url == null) {
      bkSnack(context, 'Cashing out $symbol is not available yet',
          tone: BkTone.warn,
          fix: 'You can still send it from your wallet to an exchange.');
      return;
    }
    if (kIsWeb) {
      openExternal(url);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => MoonPaySellScreen(url: url, assetLabel: symbol)),
    );
  }

  /// Map the bot's lane to a wallet chain id for the cash-out sell (lane ids
  /// mostly match; 'bsc' is the wallet's 'bnb'). Defaults to Ethereum.
  String _cashOutChain(b.Bot bot) {
    const laneToChain = {'bsc': 'bnb'};
    final lane = bot.lane;
    if (lane != null && lane.isNotEmpty) return laneToChain[lane] ?? lane;
    return 'ethereum';
  }

  static String _plain(Object e) => e
      .toString()
      .replaceFirst('StateError: ', '')
      .replaceFirst('Exception: ', '');
}

/// The deal timeline as a vertical stepper (done fills -> next armed -> TP).
class _Stepper extends StatelessWidget {
  const _Stepper({required this.bot, required this.deal, required this.fiatOk});
  final b.Bot bot;
  final Map<String, dynamic> deal;

  /// False when this bot settles in BLOCK: the quantities still show, the
  /// dollar prices do not.
  final bool fiatOk;

  @override
  Widget build(BuildContext context) {
    // splitPair THROWS on a malformed pair (no BASE/QUOTE slash); a bad universe
    // entry must never crash the detail screen, so fall back to a neutral base.
    String base;
    try {
      base = b.splitPair(bot.pairs().isNotEmpty ? bot.pairs().first : 'X/USDC')[0];
    } catch (_) {
      base = 'X';
    }
    final bd = b.decimalsFor(base);
    final fills = (deal['fills'] as List? ?? const []).cast<Map<String, dynamic>>();
    String money(double v) => fiatOk ? '\$${v.toStringAsFixed(2)}' : '—';

    final steps = <_StepData>[];
    var soIdx = 0;
    for (final f in fills) {
      final kind = '${f['kind']}';
      final priceUsd = b.ucToUsd(_big(f['priceUc'])) ?? 0;
      final qty = _big(f['qty']) ?? BigInt.zero;
      final usd = b.ucToUsd(_big(f['costUc'] ?? f['proceedsUc'])) ?? 0;
      String label;
      if (f['side'] == 'sell') {
        label = kind == 'tp'
            ? 'Sold at the profit target'
            : kind == 'sl'
                ? 'Sold at the stop-loss'
                : 'Sold';
      } else if (kind == 'base') {
        label = 'First buy filled';
      } else {
        soIdx++;
        label = 'Extra buy $soIdx filled';
      }
      steps.add(_StepData(
        state: 'done',
        label: label,
        meta: 'at ${money(priceUsd)}${f['paper'] == true ? ' · paper' : ''}',
        amount: '${formatQty(qty, decimals: bd)} $base',
        sub: fiatOk ? moneyUsd(usd, sign: false) : '',
      ));
    }

    // Active + pending steps for an open DCA deal.
    if (bot.type == 'dca' && deal['status'] != 'closed') {
      final cfg = bot.config;
      final used = (deal['safetyOrdersUsed'] as num?)?.toInt() ?? 0;
      final maxSo = (cfg['maxSafetyOrders'] as num?)?.toInt() ?? 0;
      final tpArmed = deal['tpArmed'] == true;
      final nextTrig = b.ucToUsd(_big(deal['nextTriggerUc'])) ?? 0;
      if (!tpArmed &&
          used < maxSo &&
          (_big(deal['filledQty']) ?? BigInt.zero) > BigInt.zero) {
        steps.add(_StepData(
          state: 'active',
          label: 'Extra buy ${used + 1} ready',
          meta: 'buys at ${money(nextTrig)} '
              '(−${cfg['safetyStepPct']}% from here)',
          amount: 'waiting',
          sub: '',
        ));
      }
      final avg = b.ucToUsd(_big(deal['avgEntryUc'])) ?? 0;
      final tpPct = (cfg['takeProfitPct'] as num?)?.toDouble() ?? 0;
      final tpTarget = avg * (1 + tpPct / 100);
      steps.add(_StepData(
        state: tpArmed ? 'active' : 'pending',
        label: tpArmed ? 'Profit target armed (trailing)' : 'Profit target',
        meta: '+${tpPct.toStringAsFixed(1)}% above an average of '
            '${money(avg)}',
        amount: money(tpTarget),
        sub: 'target',
      ));
    }

    if (steps.isEmpty) {
      return const Text('No buys or sells yet.', style: BkType.bodySm);
    }

    return Column(
      children: [
        for (var i = 0; i < steps.length; i++)
          _StepRow(data: steps[i], index: i, last: i == steps.length - 1),
      ],
    );
  }
}

class _StepData {
  final String state; // done | active | pending
  final String label, meta, amount, sub;
  _StepData({
    required this.state,
    required this.label,
    required this.meta,
    required this.amount,
    required this.sub,
  });
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.data, required this.index, required this.last});
  final _StepData data;
  final int index;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final done = data.state == 'done';
    final active = data.state == 'active';
    final ring = done ? Bk.statusGood : (active ? Bk.brand : Bk.borderStrong);
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: done ? Bk.statusGoodWash : Bk.bgRaised2,
                border: Border.all(color: ring, width: 2),
              ),
              alignment: Alignment.center,
              child: done
                  ? const Icon(Icons.check_rounded,
                      size: 14, color: Bk.statusGood)
                  : Text(
                      '${index + 1}',
                      style: BkType.labelSm.copyWith(
                        color: active ? Bk.brand : Bk.textTertiary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
            ),
            if (!last)
              Expanded(
                child: Container(
                    width: 2, color: done ? Bk.statusGood : Bk.borderHair),
              ),
          ]),
          BkSpace.hMd,
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.lg),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(data.label, style: BkType.titleSm),
                      const SizedBox(height: BkSpace.xxs),
                      Text(data.meta, style: BkType.bodySm),
                    ],
                  ),
                ),
                BkSpace.hSm,
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(data.amount, style: BkType.amountSm),
                    if (data.sub.isNotEmpty)
                      Text(data.sub, style: BkType.caption),
                  ],
                ),
              ]),
            ),
          ),
        ],
      ),
    );
  }
}
