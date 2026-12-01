// create_view.dart — CREATE: a long form made to feel short.
//
// Only three things are ever asked for: how the bot should pick what to trade,
// what to trade, and one amount. Everything else — chain, risk profile, what
// happens to profit, how often it checks, and the DCA ladder itself — has a
// sensible default and lives behind a single "More options" disclosure, so the
// default path is three decisions and a button.
//
// The PAPER/LIVE boundary is the loudest thing on the screen: the one primary
// action in the footer is "Start on paper", it says in words that no real money
// is involved, and going live is a separate, quieter action that opens a review
// sheet restating the cap, the automatic-within-the-cap behaviour, the kill
// switch and the testnet-first rule before anything is armed.
//
// Built entirely on the shared kit; there are no local colours, radii, paddings
// or text styles here.

import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../agent/bots.dart' as b;
import '../../services/moonpay.dart';
import '../../services/open_url.dart';
import '../../state/bots_controller.dart';
import '../../state/multichain_controller.dart';
import '../../theme.dart';
import '../../ui/charts/sparkline.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import '../accounts_screen.dart' show MoonPayBuyScreen;
import 'bots_widgets.dart';
import 'charts.dart';

class _Tpl {
  final String key, name, blurb, type;
  final IconData icon;
  final double base, tp, step, vol, tr, sl;
  final int so;
  const _Tpl(this.key, this.name, this.blurb, this.type, this.icon,
      {this.base = 20,
      this.tp = 2,
      this.so = 3,
      this.step = 2,
      this.vol = 1,
      this.tr = 0,
      this.sl = 0});
}

const List<_Tpl> _templates = [
  _Tpl('conservative_dca', 'Careful buy-the-dip',
      'Small first buy, three top-ups, sells at +2%.',
      'dca', Icons.shield_outlined,
      base: 20, tp: 2, so: 3, step: 2, vol: 1.0, tr: 0, sl: 12),
  _Tpl('aggressive_dca', 'Bold buy-the-dip',
      'Bigger first buy, four growing top-ups, sells at +3%.',
      'dca', Icons.bolt_outlined,
      base: 25, tp: 3, so: 4, step: 3, vol: 1.5, tr: 1, sl: 10),
  _Tpl('wide_grid', 'Wide ladder',
      'Buy and sell orders spread across a broad price range.',
      'grid', Icons.grid_view_outlined),
  _Tpl('scalp_grid', 'Tight ladder',
      'A narrow ±3% ladder right around today\'s price.',
      'grid', Icons.grid_on_outlined),
  // The accumulator thesis is "no stop-loss, no rush" — keep sl: 0 deliberately.
  // Trades + takes profit in SOL (a real, priceable asset) — the old BLOCK pair
  // could never be priced, so that bot never traded.
  _Tpl('sol_accumulator', 'Stack SOL',
      'Buys SOL on dips and sells with a trailing target.',
      'dca', Icons.layers_outlined,
      base: 15, tp: 5, so: 5, step: 4, vol: 1.2, tr: 2, sl: 0),
];

// Reference preview prices (projection only — no oracle is wired; the ladder is
// the exact engine math at this reference, clearly labelled, not a live quote).
//
// BLOCK IS NOT IN HERE, AND NEITHER IS A FALLBACK. There is no BLOCK/USD
// oracle, so `'BLOCK': 1.0` was a made-up dollar price for BLOCK, and the old
// `?? 100` invented one for every unlisted ticker — including every BLOCK-20
// pool pair the lane offers as a one-tap pick. A missing entry now reads as
// "no reference price", and the preview says so instead of drawing $100.
const Map<String, double> _refPrice = {
  'SOL': 142.8, 'ETH': 3200, 'BTC': 64000, 'ARB': 0.9,
  'JUP': 0.8, 'USDC': 1, 'USDT': 1,
};

// Profit-currency choices (settlement/quote assets). USDC is the default.
// Stable AND base-currency profit options — "take profit in SOL/ETH/BTC" grows a
// real-asset stack (the settlement step converts proceeds into the chosen asset),
// not just a USD-pegged balance.
const List<String> _profitCurrencies = [
  'USDC', 'USDT', 'DAI', 'USD', 'SOL', 'ETH', 'BTC'
];

// LANE choices — a bot trades ONE lane (chain + base asset), never cross-chain.
// null = unconstrained (legacy; the autopilot may wander any discoverable chain).
const List<MapEntry<String?, String>> _laneChoices = [
  MapEntry(null, 'Any chain'),
  MapEntry('solana', 'Solana · SOL'),
  MapEntry('ethereum', 'Ethereum · ETH'),
  MapEntry('base', 'Base · ETH'),
  MapEntry('arbitrum', 'Arbitrum · ETH'),
  MapEntry('optimism', 'Optimism · ETH'),
  MapEntry('polygon', 'Polygon · POL'),
  MapEntry('bsc', 'BNB Chain · BNB'),
  MapEntry('avalanche', 'Avalanche · AVAX'),
  MapEntry('tron', 'Tron · TRX'),
  MapEntry('block', 'BLOCK'),
];

// PROFIT-HANDLING choices — what happens to realized profit. 'take' (default)
// skims profit to the profit currency and keeps the deploy cap at the fixed
// budget; 'compound' reinvests realized profit so gains raise the cap. Losses
// only ever draw down this bot's budget — never the wallet (the budget is a floor).
const List<MapEntry<String, String>> _profitModeChoices = [
  MapEntry('take', 'Set profit aside'),
  MapEntry('compound', 'Reinvest profit'),
];

// RISK-MODE choices — tune discovery/scanner strictness. null = engine default
// (medium). `high`/`sniper` loosen the gates and carry a warning.
const List<MapEntry<String?, String>> _riskChoices = [
  MapEntry(null, 'Balanced — let Blockle decide'),
  MapEntry('safe', 'Careful'),
  MapEntry('medium', 'Balanced'),
  MapEntry('high', 'Adventurous'),
  MapEntry('sniper', 'Brand-new launches'),
];

/// The SHORT form of a risk choice, for the trailing value of a row (the long
/// form would crowd the row's title out at phone width).
const Map<String?, String> _riskShort = {
  null: 'Balanced',
  'safe': 'Careful',
  'medium': 'Balanced',
  'high': 'Adventurous',
  'sniper': 'New launches',
};

class CreateView extends StatefulWidget {
  const CreateView({
    super.key,
    required this.controller,
    required this.onCreated,
    this.seed,
    this.initialStrategy,
    this.copyBotId,
  });
  final BotsController controller;
  final void Function(String botId, bool live) onCreated;

  /// Optional seed from the Arena "use this for real" on-ramp.
  final Map<String, dynamic>? seed;

  /// Deep-link: `?strategy=<name>` from the home board "USE THIS STRATEGY" —
  /// preselects that live strategy in the picker.
  final String? initialStrategy;

  /// Deep-link: `?copyBot=<id>` from the leaderboard/profile "Copy" — clones
  /// another trader's bot CONFIG (strategy + knobs) via POST /account/api/bots/copy.
  final String? copyBotId;

  @override
  State<CreateView> createState() => _CreateViewState();
}

class _CreateViewState extends State<CreateView> {
  int _tpl = 0;
  final _pair = TextEditingController(text: 'SOL / USDC');
  final _alloc = TextEditingController(text: '500');
  // Allocation entry mode: USD (default) or the pair's QUOTE currency — the
  // engine stays USD-internal; currency entries convert at the live mark.
  bool _allocInUsdPref = true;
  double? _allocCurrencyUsd; // live mark of the quote (1 for stables)
  String _allocCurrencyFor = '';
  bool _more = false;
  bool _advanced = false;
  double _base = 20, _tp = 2, _step = 2, _vol = 1.0, _tr = 0, _sl = 12;
  int _pollSec = 60; // adjustable tick interval (seconds)
  int _so = 3;
  bool _busyPaper = false;
  bool _busyLive = false;

  // PAIR SELECTION MODE — defaults to 'ai' ("Let the AI choose pairs": the
  // scanner/autopilot scans + picks worthy pairs). 'manual' ("I'll pick a pair")
  // is opt-in and brings back the manual pair picker.
  String _pairMode = 'ai';

  // PROFIT CURRENCY — the settlement/quote asset realized profit settles INTO (AI
  // mode: user-chosen; manual mode: derived from the pair quote).
  String _profitCurrency = 'USDC';

  // LANE + RISK MODE — both optional (null = legacy/unconstrained). A lane pins
  // the bot to one chain; the risk mode tunes discovery/scanner strictness.
  String? _lane;
  String? _riskMode;

  // PROFIT HANDLING — Take (skim, default) | Compound (reinvest realized profit).
  String _profitMode = 'take';

  // STRATEGY MODE — the indicator-planner picker (the single-market planners
  // with numeric knobs; see BotsController.plannerNames). Active when _pairMode
  // == 'strategy'. The deal-bots (dca/grid/arbitrage) keep their template flow.
  String _strategy = '';
  final Map<String, TextEditingController> _knobCtls = {};
  final _baseCtl = TextEditingController(text: 'SOL');
  final _quoteCtl = TextEditingController(text: 'USDC');
  Map<String, dynamic>? _btResult; // last backtest {pnlPct, maxDrawdownPct, curve}
  bool _btBusy = false;

  // Default keys that are NOT user knobs (market/feed/portfolio), never rendered.
  static const Set<String> _knobSkip = {'market', 'history', 'held', 'balances'};

  bool get _strategyMode => _pairMode == 'strategy';
  bool get _aiPicksPairs => _pairMode == 'ai';

  @override
  void initState() {
    super.initState();
    _applyTpl(_templates[0]);
    // A seed from the Arena on-ramp is a concrete strategy on a pair -> manual.
    if (widget.seed != null) _pairMode = 'manual';
    _profitCurrency = _quoteOf(_normPair());
    // Default strategy selection (first indicator planner). The picker only ever
    // offers the numeric-knob planners, so the default must come from that list.
    final live = widget.controller.plannerNames;
    _strategy = live.isNotEmpty ? live.first : 'rsi';
    _rebuildKnobs(_strategy);
    // DEEP-LINKS: ?strategy=<name> preselects a strategy; ?copyBot=<id> clones a
    // trader's CONFIG. Both land in the strategy picker (config only, never funds).
    final want = widget.initialStrategy?.trim().toLowerCase();
    if (want != null && want.isNotEmpty && live.contains(want)) {
      _pairMode = 'strategy';
      _strategy = want;
      _rebuildKnobs(want);
    }
    if (widget.copyBotId != null && widget.copyBotId!.trim().isNotEmpty) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _applyCopyBot(widget.copyBotId!.trim()));
    }
  }

  /// Rebuild the knob text controllers for [name] from its planner .defaults
  /// (skipping market/history/held/balances). Disposes the previous set.
  void _rebuildKnobs(String name) {
    for (final c in _knobCtls.values) {
      c.dispose();
    }
    _knobCtls.clear();
    final defs = widget.controller.strategyDefaults(name);
    for (final e in defs.entries) {
      if (_knobSkip.contains(e.key)) continue;
      if (e.value is! num) continue; // only numeric knobs get an input
      _knobCtls[e.key] = TextEditingController(text: _fmtKnob(e.value as num));
    }
    _btResult = null;
  }

  static String _fmtKnob(num v) {
    if (v == v.roundToDouble()) return v.toInt().toString();
    return '$v';
  }

  /// Collect the edited knob values (parsed as num, falling back to the default).
  Map<String, dynamic> _knobValues() {
    final defs = widget.controller.strategyDefaults(_strategy);
    final out = <String, dynamic>{};
    for (final e in _knobCtls.entries) {
      final parsed = num.tryParse(e.value.text.trim());
      out[e.key] = parsed ?? defs[e.key];
    }
    return out;
  }

  /// Fetch a cloned bot CONFIG by id (copy-trade) and prefill the strategy + knobs
  /// + pair. CONFIG ONLY — never funds or live state.
  Future<void> _applyCopyBot(String botId) async {
    try {
      final cfg = await widget.controller.copyBotConfig(botId);
      if (cfg == null || !mounted) return;
      final type = '${cfg['type'] ?? ''}'.toLowerCase();
      final live = widget.controller.plannerNames;
      final params = (cfg['params'] as Map?)?.cast<String, dynamic>() ?? const {};
      final pair = '${cfg['pair'] ?? ''}';
      setState(() {
        if (live.contains(type)) {
          _pairMode = 'strategy';
          _strategy = type;
          _rebuildKnobs(type);
          // Overlay copied knob values onto the seeded defaults.
          for (final e in _knobCtls.entries) {
            final v = params[e.key];
            if (v is num) e.value.text = _fmtKnob(v);
          }
        }
        if (pair.contains('/')) {
          final parts = pair.toUpperCase().split('/');
          _baseCtl.text = parts[0].trim();
          _quoteCtl.text = parts[1].trim();
        }
      });
      if (!mounted) return;
      bkSnack(context, 'Copied the $type setup',
          tone: BkTone.good,
          fix: 'Review the amount and the options, then start it.');
    } catch (e) {
      if (mounted) {
        bkSnack(context, "That shared bot couldn't be copied",
            tone: BkTone.bad, fix: _plain(e));
      }
    }
  }

  /// Profit currency derived from a BASE/QUOTE pair's quote (manual mode).
  String _quoteOf(String pair) {
    final parts = pair.toUpperCase().split('/');
    if (parts.length == 2 && parts[1].trim().isNotEmpty) return parts[1].trim();
    return _profitCurrency;
  }

  void _applyTpl(_Tpl t) {
    _base = t.base;
    _tp = t.tp;
    _so = t.so;
    _step = t.step;
    _vol = t.vol;
    _tr = t.tr;
    _sl = t.sl;
  }

  @override
  void dispose() {
    _pair.dispose();
    _alloc.dispose();
    _baseCtl.dispose();
    _quoteCtl.dispose();
    for (final c in _knobCtls.values) {
      c.dispose();
    }
    super.dispose();
  }

  String get _baseSym {
    if (_strategyMode) {
      final s = _baseCtl.text.trim().toUpperCase();
      return s.isNotEmpty ? s : 'SOL';
    }
    final p = _pair.text.toUpperCase().split('/');
    return p.isNotEmpty ? p.first.trim() : 'SOL';
  }

  /// The strategy-mode BASE/QUOTE market (per selected chain), normalized.
  String _stratPair() {
    final bs = _baseCtl.text.trim().toUpperCase();
    final q = _quoteCtl.text.trim().toUpperCase();
    return '${bs.isNotEmpty ? bs : 'SOL'}/${q.isNotEmpty ? q : 'USDC'}';
  }

  /// The reference price for the base asset, or NULL when there is none.
  /// Nullable on purpose: a symbol with no reference price must read as
  /// "unknown", never as a silent $100.
  double? get _refPx => _refPrice[_baseSym];

  /// The unit the ladder is computed in. When there is no reference price this
  /// is an arbitrary 1.0 and the preview renders PERCENTAGES of it — the
  /// engine's ladder maths (step %, volume scale, take-profit %) is scale-free,
  /// so the shape is exact even though the level is unknown.
  double get _priceScale => _refPx ?? 1.0;

  /// Whether this DRAFT may show any dollar figure at all. The lane, both legs
  /// of the pair, the allocation currency and the profit currency all have to
  /// pass — one BLOCK-denominated leg makes every dollar figure on the screen a
  /// BLOCK→USD valuation, and there is no BLOCK/USD price to make one from.
  bool get _fiatOk => botDraftFiatAllowed(
        lane: _lane,
        // `_allocCurrency` IS the pair's quote (or the profit currency in AI
        // mode), so the two of them plus the base cover every leg.
        symbols: [_baseSym, _allocCurrency, _profitCurrency],
      );

  /// Whether the amount field is denominated in US dollars.
  ///
  /// NOT just the toggle: the toggle is a PREFERENCE, and [_fiatOk] overrides
  /// it. A BLOCK-denominated draft is always entered in the asset it spends,
  /// whatever the segment was last left on — so no future caller can get a
  /// dollar cap onto a BLOCK bot by flipping a bool.
  bool get _allocInUsd => _fiatOk && _allocInUsdPref;

  /// Whether the preview may state a PRICE LEVEL. It needs both permission
  /// (a fiat figure is allowed for this asset) and a reference price to state.
  bool get _pricedPreview => _fiatOk && _refPx != null;

  /// An amount in the denomination this draft is allowed to use: dollars when
  /// [_fiatOk], otherwise the asset the bot actually spends.
  String _amt(double v, {bool sign = false}) => _fiatOk
      ? moneyUsd(v, sign: sign)
      : '${_trimAmt(v)} ${_allocCurrency.toUpperCase()}';

  static String _trimAmt(double v) {
    final s = v.abs() >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(2);
    return s.endsWith('.00') ? s.substring(0, s.length - 3) : s;
  }

  bool get _isDca => _templates[_tpl].type == 'dca';

  DealPreview get _preview => DealPreview.fromDca(
        baseOrderUsd: _base,
        safetyOrders: _so,
        stepPct: _step,
        volumeScale: _vol,
        takeProfitPct: _tp,
        priceUsd: _priceScale,
      );

  Map<String, dynamic> _dcaOverride() => {
        'baseOrderUsd': _base,
        'safetyOrderUsd': _base,
        'maxSafetyOrders': _so,
        'safetyStepPct': _step,
        'safetyVolumeScale': _vol,
        'takeProfitPct': _tp,
        'trailingTpPct': _tr,
        'stopLossPct': _sl,
      };

  String _normPair() {
    final parts = _pair.text.toUpperCase().split('/');
    if (parts.length == 2 &&
        parts[0].trim().isNotEmpty &&
        parts[1].trim().isNotEmpty) {
      return '${parts[0].trim()}/${parts[1].trim()}';
    }
    return 'SOL/USDC';
  }

  static const Set<String> _allocStables = {
    'USDC', 'USDT', 'DAI', 'USDB', 'USD'
  };

  /// A currency whose amount the engine takes at face value: a dollar
  /// stablecoin, or — because there is no BLOCK/USD price to convert through —
  /// any BLOCK-denominated quote. In both cases the number the user typed IS
  /// the cap; nothing is scaled, so no price is invented either way.
  bool _allocAtParity(String cur) =>
      _allocStables.contains(cur) || !BkFiat.allowed(symbol: cur);

  /// The currency the bot SPENDS (the active pair's quote) — what the
  /// allocate-in-currency mode denominates in.
  String get _allocCurrency => _aiPicksPairs
      ? _profitCurrency
      : _strategyMode
          ? _quoteOf(_stratPair())
          : _quoteOf(_normPair());

  Future<void> _refreshAllocPrice() async {
    final cur = _allocCurrency.toUpperCase();
    if (_allocAtParity(cur)) {
      _allocCurrencyFor = cur;
      _allocCurrencyUsd = 1;
      if (mounted) setState(() {});
      return;
    }
    final px = await widget.controller.markUsd(cur);
    if (!mounted) return;
    setState(() {
      _allocCurrencyFor = cur;
      _allocCurrencyUsd = px;
    });
  }

  double get _allocUsd {
    final n = double.tryParse(_alloc.text.trim()) ?? 0;
    if (_allocInUsd) return n;
    final cur = _allocCurrency.toUpperCase();
    // AT PARITY, NOTHING IS CONVERTED: the number the user typed is the cap.
    // Same arithmetic the stablecoin path always did (px == 1), extended to a
    // BLOCK-denominated quote — where converting would mean inventing a
    // BLOCK/USD price, and failing closed would mean a BLOCK bot can never be
    // given an amount at all.
    if (_allocAtParity(cur)) return n;
    final px = _allocCurrencyFor == cur ? _allocCurrencyUsd : null;
    if (px == null || px <= 0) return 0; // unpriced -> fails closed
    return n * px;
  }

  /// Build a paper + disabled bot from the create-flow state. AI mode ("Let the AI
  /// choose pairs") -> the scan-&-trade autopilot, realizing profit INTO the chosen
  /// profit currency (no pair). Manual mode -> the selected template on the pair.
  b.Bot _createBot(num alloc) {
    if (_strategyMode) {
      final pair = _stratPair();
      return widget.controller.createFromStrategy(
        _strategy,
        pair: pair,
        allocationUsd: alloc,
        knobs: _knobValues(),
        configOverride: {'profitCurrency': _quoteOf(pair)},
        lane: _lane,
        riskMode: _riskMode,
        profitMode: _profitMode,
        pollSec: _pollSec,
      );
    }
    if (_aiPicksPairs) {
      return widget.controller.createFromTemplate(
        'scan_and_trade',
        allocationUsd: alloc,
        configOverride: {'profitCurrency': _profitCurrency},
        lane: _lane,
        riskMode: _riskMode,
        profitMode: _profitMode,
        pollSec: _pollSec,
      );
    }
    final tpl = _templates[_tpl];
    return widget.controller.createFromTemplate(
      tpl.key,
      pair: _normPair(),
      allocationUsd: alloc,
      configOverride: tpl.type == 'dca' ? _dcaOverride() : null,
      lane: _lane,
      riskMode: _riskMode,
      profitMode: _profitMode,
      pollSec: _pollSec,
    );
  }

  Future<void> _startPaper() async {
    // Surface any createFromStrategy/validateConfig/enablePaper throw as a
    // designed message instead of crashing the create screen.
    setState(() => _busyPaper = true);
    try {
      final bot = _createBot(_allocUsd);
      // Pass the amount as the paper BUDGET so the sandbox is the same size as a
      // live run would be (depletes as it spends). Omitted/0 -> unbounded paper.
      await widget.controller.enablePaper(bot.id, allocationUsd: _allocUsd);
      widget.onCreated(bot.id, false);
    } catch (e) {
      if (mounted) {
        bkSnack(context, "That bot couldn't be started",
            tone: BkTone.bad, fix: _plain(e));
      }
    } finally {
      if (mounted) setState(() => _busyPaper = false);
    }
  }

  Future<void> _goLive() async {
    final alloc = _allocUsd;
    if (alloc <= 0) {
      bkSnack(context, 'Set an amount above zero first',
          tone: BkTone.warn,
          fix: 'A live bot needs a hard cap — it can never spend more than the '
              'amount you set.');
      return;
    }
    setState(() => _busyLive = true);
    try {
      // Live trading is included for everyone — no plan gate, no sign-in wall.
      // Signed IN: the bot is delegated to Blockle's server runner and keeps
      // trading while the app is closed. Signed OUT: it still goes live,
      // executed by this device's runner while the app is open.
      // FUND-A-BOT — if the live quote/settlement balance is below the hard
      // allocation cap, offer a card top-up of exactly the shortfall before we
      // arm. The arming gate itself is unchanged (this only funds the wallet).
      await _maybeTopUpShortfall(alloc);
      if (!mounted) return;
      final confirmed = await _showReviewSheet(alloc);
      if (confirmed != true || !mounted) return;
      final bot = _createBot(alloc);
      try {
        await widget.controller.armLive(bot.id, allocationUsd: alloc);
        // Background bots trade from a DEDICATED sub-account — surface it so the
        // user can fund it with the allocation (nothing drips until it's funded).
        final fundAddr = widget.controller.backgroundFundingAddress(bot.id);
        if (fundAddr != null && mounted) {
          await _showFundingSheet(fundAddr, alloc);
        }
        widget.onCreated(bot.id, true);
      } catch (e) {
        // Arming failed (cap, channel) — don't leave a stray disabled bot
        // cluttering the cockpit; remove the one we just created.
        unawaited(widget.controller.remove(bot.id));
        if (mounted) {
          bkSnack(context, "That bot couldn't go live",
              tone: BkTone.bad, fix: _plain(e));
        }
      }
    } finally {
      if (mounted) setState(() => _busyLive = false);
    }
  }

  /// Prompt the user to fund the bot's dedicated background sub-account.
  Future<void> _showFundingSheet(String address, double alloc) {
    return bkShowSheet<void>(
      context,
      title: 'Put money in your bot',
      subtitle: 'This bot has its own account, so it can keep trading while '
          'the app is closed.',
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Send up to ${_amt(alloc)} (plus a little for '
            'network fees) to the address below. The bot can only ever touch '
            'this account — never the rest of your wallet.',
            style: BkType.bodySm,
          ),
          BkSpace.gapLg,
          BkCard(
            tone: BkCardTone.sunken,
            padding: const EdgeInsets.all(BkSpace.md),
            child: Row(children: [
              Expanded(child: SelectableText(address, style: BkType.mono)),
              BkIconButton(
                icon: Icons.copy_rounded,
                tooltip: 'Copy the address',
                color: Bk.brand,
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: address));
                  BkHaptics.success();
                  bkSnack(sheetCtx, 'Address copied', tone: BkTone.good);
                },
              ),
            ]),
          ),
          BkSpace.gapMd,
          const Text(
            'Not funded yet? The bot simply waits. Pausing it or Stop every bot '
            'revokes its permission, and you can move the money back out any '
            'time by sending from that account in your wallet.',
            style: BkType.caption,
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (ctx) => BkButton.primary(
          label: 'Done',
          onPressed: () => Navigator.of(ctx).pop(),
        ),
      ),
    );
  }

  /// The quote/settlement symbol this bot funds in (AI mode → profit currency;
  /// otherwise the pair's quote).
  String _fundingQuote() {
    if (_aiPicksPairs) return _profitCurrency.toUpperCase();
    if (_strategyMode) return _quoteOf(_stratPair());
    return _quoteOf(_normPair());
  }

  /// Map the selected lane to a wallet chain id for a card top-up ('bsc' is the
  /// wallet's 'bnb'; a null lane defaults to Ethereum for a stablecoin quote).
  String _fundingChain() {
    const laneToChain = {'bsc': 'bnb'};
    final lane = _lane;
    if (lane != null && lane.isNotEmpty) return laneToChain[lane] ?? lane;
    return 'ethereum';
  }

  /// Check the live quote balance vs the allocation and, when short, offer a
  /// one-tap card top-up of the shortfall (BUY the quote stablecoin to the
  /// lane's own address). Only the stablecoin quotes (USDC/USDT/DAI) are checked
  /// 1:1 against USD; any other case just proceeds (never blocks arming).
  Future<void> _maybeTopUpShortfall(double alloc) async {
    const stables = {'USDC', 'USDT', 'DAI', 'USD'};
    final quote = _fundingQuote();
    if (!stables.contains(quote)) return; // can't value a non-stable quote 1:1
    final mc = context.read<MultichainController>();
    final chain = _fundingChain();
    double held = 0;
    try {
      final bals = await mc.balancesFor(chain);
      for (final bal in bals) {
        if (bal.asset.symbol.toUpperCase() == quote && bal.error == null) {
          held = double.tryParse(bal.display.replaceAll(',', '')) ?? 0;
          break;
        }
      }
    } catch (_) {
      return; // balance unknown → don't block
    }
    final shortfall = alloc - held;
    if (shortfall < 1) return; // funded enough
    if (!mounted) return;
    final acct = await mc.addressFor(chain);
    final addr = acct?.address ?? '';
    if (addr.isEmpty || !mc.moonpayConfig.featureBuy) return;
    if (!mounted) return;
    final topUp = await bkShowSheet<bool>(
      context,
      title: 'Add money to fund this bot?',
      subtitle: 'Your $quote balance is below the amount you set.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkKeyValue(
              label: 'You have', text: '\$${held.toStringAsFixed(2)} $quote'),
          BkKeyValue(
              label: 'This bot needs',
              text: '\$${alloc.toStringAsFixed(2)} $quote'),
          BkKeyValue(
            label: 'Short by',
            text: '\$${shortfall.ceil()}',
            emphasize: true,
          ),
          BkSpace.gapSm,
          const Text(
            'You can buy the difference with a card now. It is delivered to '
            'your own wallet, and then we carry on arming the bot.',
            style: BkType.bodySm,
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (ctx) => Column(children: [
          BkButton.primary(
            label: 'Buy \$${shortfall.ceil()} with a card',
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Skip — fund it myself',
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
        ]),
      ),
    );
    if (topUp != true || !mounted) return;
    final url = await moonpayTopUpShortfall(
      config: mc.moonpayConfig,
      chain: chain,
      kind: 'erc20',
      symbol: quote,
      walletAddress: addr,
      shortfallUsd: shortfall,
    );
    if (!mounted) return;
    if (url == null) {
      bkSnack(context, 'Card top-ups for $quote are not available on $chain',
          tone: BkTone.warn,
          fix: 'Send $quote to your wallet yourself, then arm the bot.');
      return;
    }
    if (kIsWeb) {
      openExternal(url);
    } else {
      await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => MoonPayBuyScreen(url: url, assetLabel: quote)),
      );
    }
    // On return we fall through to the review sheet → arm (auto-continue).
  }

  /// FIAT AUTO-DCA — set up a recurring MoonPay card buy that funds this DCA
  /// bot. Opens the MoonPay recurring-buy widget (buy $X of the base asset every
  /// week) and pre-fills the bot's allocation to the matching weekly amount so
  /// "invest $X every week" and the strategy are created together.
  Future<void> _setUpRecurringBuy() async {
    final weekly = await _askWeeklyUsd();
    if (weekly == null || !mounted) return;
    final mc = context.read<MultichainController>();
    final chain = _fundingChain();
    final acct = await mc.addressFor(chain);
    final addr = acct?.address ?? '';
    if (!mounted) return;
    final preset = await moonpayRecurringBuyPreset(
      config: mc.moonpayConfig,
      chain: chain,
      kind: 'native',
      symbol: _baseSym,
      walletAddress: addr,
      weeklyUsd: weekly,
    );
    if (!mounted) return;
    // Mirror the preset's DCA spec into the create form: a weekly cadence bot
    // whose allocation matches the recurring buy.
    setState(() {
      _alloc.text = (preset.botSpec['allocationUsd'] as num).toStringAsFixed(0);
    });
    if (preset.url == null) {
      bkSnack(context, 'Weekly card buys for $_baseSym are not available on $chain',
          tone: BkTone.warn,
          fix: 'The weekly bot is still set up below — start it when ready.');
      return;
    }
    if (kIsWeb) {
      openExternal(preset.url!);
    } else {
      await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) =>
                MoonPayBuyScreen(url: preset.url!, assetLabel: _baseSym)),
      );
    }
    if (!mounted) return;
    bkSnack(context, 'Weekly buy set up',
        tone: BkTone.good, fix: 'Now start the matching bot below.');
  }

  Future<double?> _askWeeklyUsd() async {
    final seed = _allocUsd > 0 ? _allocUsd.toStringAsFixed(0) : '25';
    final ctrl = TextEditingController(text: seed);
    final v = await bkShowSheet<double>(
      context,
      title: 'How much per week?',
      subtitle: 'Your card is charged this much every week, and the money goes '
          'straight into your own wallet.',
      builder: (ctx) => BkField(
        label: 'Amount per week in US dollars',
        controller: ctrl,
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
        helper: 'You can cancel it at any time with MoonPay.',
      ),
      actions: Builder(
        builder: (ctx) => Column(children: [
          BkButton.primary(
            label: 'Set it up',
            onPressed: () =>
                Navigator.of(ctx).pop(double.tryParse(ctrl.text.trim())),
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Cancel',
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ]),
      ),
    );
    if (v == null || v <= 0) return null;
    return v;
  }

  Future<bool?> _showReviewSheet(double alloc) {
    final what = _aiPicksPairs
        ? 'markets the AI picks, settling in $_profitCurrency'
        : _strategyMode
            ? '${_strategy.toUpperCase()} on ${_stratPair()}'
            : _normPair();
    return bkShowSheet<bool>(
      context,
      title: 'Go live — one last check',
      subtitle: 'This arms a REAL bot on $what. Nothing is switched on quietly.',
      builder: (ctx) => _ReviewBody(
        alloc: alloc,
        amount: _amt,
        channel: widget.controller.backingChannelLabel,
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(children: [
          BkButton.primary(
            label: 'Arm it with real money',
            icon: Icons.bolt_rounded,
            onPressed: () => Navigator.of(sheetCtx).pop(true),
          ),
          BkSpace.gapSm,
          // The safe option sits bottom-most, where the thumb rests.
          BkButton.secondary(
            label: 'Not yet — keep it on paper',
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ]),
      ),
    );
  }

  static String _plain(Object e) => e
      .toString()
      .replaceFirst('StateError: ', '')
      .replaceFirst('Exception: ', '');

  // =====================================================================
  // build
  // =====================================================================

  @override
  Widget build(BuildContext context) {
    final ready = _allocUsd > 0;
    return BkScaffold(
      title: 'New bot',
      subtitle: 'Three choices. Everything else already has a sensible default.',
      largeTitle: false,
      padded: false,
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkButton.primary(
            label: 'Start on paper',
            icon: Icons.play_arrow_rounded,
            loading: _busyPaper,
            onPressed: ready && !_busyLive ? _startPaper : null,
            disabledReason: 'Enter an amount above zero first.',
          ),
          BkSpace.gapSm,
          BkButton.ghost(
            label: 'Go live with real money instead…',
            onPressed: ready && !_busyPaper && !_busyLive ? _goLive : null,
            expand: true,
          ),
        ],
      ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, 0, BkSpace.page, BkSpace.xl),
        // The numeric keypad on iOS has no return key, so dragging the form
        // dismisses it (and every numeric field also carries a Done affordance).
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        children: [
          LayoutBuilder(builder: (ctx, c) {
            final form = _form();
            final preview = _previewPane();
            if (c.maxWidth > 760) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: form),
                  BkSpace.hLg,
                  Expanded(child: preview),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [form, BkSpace.gapXl, preview],
            );
          }),
          BkSpace.gapXl,
          const BkNotice(
            icon: Icons.science_outlined,
            message: 'Every bot starts on paper: it makes the same decisions, '
                'but with pretend money, so you can watch how it behaves first. '
                'Nothing real is traded until you choose "Go live" and confirm '
                'the review.',
          ),
        ],
      ),
    );
  }

  // ---- the form --------------------------------------------------------

  Widget _form() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSectionHeader(
            title: 'How should it pick what to trade?',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkSegmented<String>(
            value: _pairMode,
            onChanged: (m) => setState(() {
              _pairMode = m;
              if (m == 'manual') _profitCurrency = _quoteOf(_normPair());
              if (m == 'strategy') _seedPairFromLane();
            }),
            segments: const [
              BkSegment(value: 'ai', label: 'Let the AI', iconName: 'bot'),
              BkSegment(value: 'manual', label: 'One pair', iconName: 'edit'),
              BkSegment(value: 'strategy', label: 'A strategy', iconName: 'bars'),
            ],
          ),
          BkSpace.gapSm,
          Text(_modeBlurb(), style: BkType.caption),

          // ---- what to trade ------------------------------------------
          if (_aiPicksPairs) ...[
            const BkSectionHeader(title: 'Where profit should end up'),
            BkTileGroup(
              footer: 'The AI scores every market it can see and trades the '
                  'good ones inside your amount — there is no pair to pick.',
              children: [
                BkTile(
                  icon: Icons.savings_outlined,
                  title: 'Profit currency',
                  subtitle: 'What your winnings are turned into.',
                  value: _profitCurrency,
                  onTap: () => _pickString(
                    title: 'Profit currency',
                    subtitle: 'Profit from every closed deal is converted into '
                        'this.',
                    options: [for (final c in _profitCurrencies) MapEntry(c, c)],
                    current: _profitCurrency,
                    onPick: (v) => setState(() => _profitCurrency = v),
                  ),
                ),
              ],
            ),
          ] else if (_strategyMode) ...[
            const BkSectionHeader(
              title: 'Which strategy?',
              subtitle: 'One indicator, one market.',
            ),
            _strategyPicker(),
            BkSpace.gapLg,
            _pairFields(),
          ] else ...[
            const BkSectionHeader(
              title: 'Pick a starting point',
              subtitle: 'You can fine-tune it under More options.',
            ),
            BkTileGroup(children: [
              for (var i = 0; i < _templates.length; i++)
                BkTile(
                  icon: _templates[i].icon,
                  title: _templates[i].name,
                  subtitle: _templates[i].blurb,
                  chevron: false,
                  trailing: i == _tpl
                      ? const Icon(Icons.check_circle_rounded,
                          size: 22, color: Bk.brand)
                      : const Icon(Icons.circle_outlined,
                          size: 22, color: Bk.textTertiary),
                  onTap: () => setState(() {
                    _tpl = i;
                    _applyTpl(_templates[i]);
                  }),
                ),
            ]),
            const BkSectionHeader(title: 'What should it trade?'),
            BkField(
              label: 'Pair',
              controller: _pair,
              mono: true,
              helper: 'Written as BASE / QUOTE, e.g. SOL / USDC. Routed through '
                  'Jupiter and Blockle.',
              onChanged: (_) =>
                  setState(() => _profitCurrency = _quoteOf(_normPair())),
            ),
            // On the BLOCK chain, offer the live BLOCK-20 pool pairs as one-tap
            // picks — the bot then trades them with real AMM pool marks.
            if (_lane == 'block') _blockshotPicks(),
          ],

          // ---- the one amount -----------------------------------------
          const BkSectionHeader(title: 'How much may it use?'),
          BkField(
            label: _allocInUsd
                ? 'Amount in US dollars'
                : 'Amount in $_allocCurrency',
            controller: _alloc,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            onChanged: (_) => setState(() {}),
            helper: 'A hard cap. The bot can never spend more than this, and a '
                'loss can only ever draw down this amount — never the rest of '
                'your wallet.',
            trailing: MediaQuery.viewInsetsOf(context).bottom > 0
                ? BkButton.ghost(
                    label: 'Done',
                    onPressed: () =>
                        FocusManager.instance.primaryFocus?.unfocus(),
                  )
                : null,
          ),
          BkSpace.gapSm,
          // NO "US DOLLARS" SEGMENT ON A BLOCK LANE. There is no BLOCK/USD
          // price, so a dollar cap for a BLOCK-denominated bot could only ever
          // be a made-up conversion. The amount is entered — and capped — in
          // the asset the bot actually spends.
          if (_fiatOk)
            BkSegmented<bool>(
              value: _allocInUsd,
              onChanged: (usd) {
                setState(() => _allocInUsdPref = usd);
                if (!usd) unawaited(_refreshAllocPrice());
              },
              segments: [
                const BkSegment(value: true, label: 'US dollars'),
                BkSegment(value: false, label: _allocCurrency),
              ],
            )
          else
            Text('Capped in $_allocCurrency. BLOCK and BLOCK-20 tokens are '
                'never shown or capped in dollars.',
                style: BkType.caption),
          if (_allocHint() != null) ...[
            BkSpace.gapXs,
            Text(_allocHint()!, style: BkType.caption),
          ],

          // ---- plain-language preview ---------------------------------
          if (!_aiPicksPairs && !_strategyMode) ...[
            BkSpace.gapLg,
            _PlainPreview(
              isDca: _isDca,
              base: _base,
              so: _so,
              step: _step,
              tp: _tp,
              tr: _tr,
              baseSym: _baseSym,
              alloc: _allocUsd,
              amount: _amt,
            ),
            if (_isDca) ...[
              BkSpace.gapMd,
              BkTileGroup(children: [
                BkTile(
                  icon: Icons.event_repeat_outlined,
                  title: 'Invest every week with a card',
                  subtitle: 'Sets up a recurring buy that funds this bot.',
                  onTap: _setUpRecurringBuy,
                ),
              ]),
            ],
          ],

          if (_strategyMode) ...[
            const BkSectionHeader(
              title: 'Try it on the last 30 days',
              subtitle: 'Real past prices, no guarantee of the future.',
            ),
            _backtestRow(),
          ],

          // ---- everything else, folded away ---------------------------
          const BkSectionHeader(title: 'More options'),
          BkTileGroup(children: [
            BkTile(
              icon: Icons.tune_rounded,
              title: _more ? 'Hide extra options' : 'Show extra options',
              subtitle: 'Chain, risk, what happens to profit, how often it '
                  'checks${_isDca && !_aiPicksPairs && !_strategyMode ? ', the order ladder' : ''}.',
              chevron: false,
              trailing: Icon(
                _more
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.keyboard_arrow_down_rounded,
                size: 22,
                color: Bk.textSecondary,
              ),
              onTap: () => setState(() => _more = !_more),
            ),
          ]),
          if (_more) _moreOptions(),
        ],
      );

  String _modeBlurb() => switch (_pairMode) {
        'ai' =>
          'The AI scans every market it can reach and trades the ones worth '
              'trading, inside your amount.',
        'manual' => 'You choose one pair and a ready-made plan for it.',
        _ => 'You choose one indicator strategy and the market it runs on.',
      };

  String? _allocHint() {
    final cur = _allocCurrency.toUpperCase();
    // NO DOLLAR EQUIVALENT FOR A BLOCK-DENOMINATED CAP — that is the whole
    // point of the rule, and the amount already reads in its own asset.
    if (!_fiatOk) return null;
    final px = _allocCurrencyUsd;
    if (_allocInUsd) {
      if (px != null && px > 0 && !_allocStables.contains(cur)) {
        return 'About ${(_allocUsd / px).toStringAsFixed(4)} $_allocCurrency at '
            'today\'s price.';
      }
      return null;
    }
    if (_allocAtParity(cur)) return 'About \$${_allocUsd.toStringAsFixed(2)}.';
    if (px != null && px > 0) {
      return 'About \$${_allocUsd.toStringAsFixed(2)}.';
    }
    return 'Fetching the $_allocCurrency price…';
  }

  Widget _blockshotPicks() => FutureBuilder<List<String>>(
        future: widget.controller.blockshotPairs(),
        builder: (ctx, snap) {
          final pairs = snap.data ?? const <String>[];
          if (pairs.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: BkSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Live BLOCK pools — tap to use one',
                    style: BkType.labelSm),
                BkSpace.gapSm,
                Wrap(
                  spacing: BkSpace.sm,
                  runSpacing: BkSpace.sm,
                  children: [
                    for (final pr in pairs.take(8))
                      BkChip(
                        label: pr,
                        selected: _normPair() == pr.toUpperCase(),
                        onTap: () {
                          _pair.text = pr;
                          setState(
                              () => _profitCurrency = _quoteOf(_normPair()));
                        },
                      ),
                  ],
                ),
              ],
            ),
          );
        },
      );

  // Seed the strategy-mode BASE from the selected lane's held asset (quote stays
  // USDC unless the user overrides it). "Any chain" leaves the current base.
  void _seedPairFromLane() {
    final base = b.laneBase(_lane);
    if (base != null && base.isNotEmpty) _baseCtl.text = base;
  }

  // STRATEGY PICKER — the single-market INDICATOR planners as selectable rows,
  // each with its describe() help text. The deal-bots (dca/grid/arbitrage) keep
  // their own template flow and the multi-asset planners are excluded — picking
  // those here builds an invalid config that errors every tick.
  Widget _strategyPicker() {
    final names = widget.controller.plannerNames;
    return BkTileGroup(children: [
      for (final n in names)
        BkTile(
          title: n.toUpperCase(),
          subtitle: widget.controller.strategyDescribe(n),
          chevron: false,
          trailing: n == _strategy
              ? const Icon(Icons.check_circle_rounded,
                  size: 22, color: Bk.brand)
              : const Icon(Icons.circle_outlined,
                  size: 22, color: Bk.textTertiary),
          onTap: () => setState(() {
            _strategy = n;
            _rebuildKnobs(n);
          }),
        ),
    ]);
  }

  // Per-chain BASE / QUOTE market picker (bots run on every supported chain).
  // The base seeds from the selected chain; both are editable.
  Widget _pairFields() => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: BkField(
              label: 'Buy and sell',
              controller: _baseCtl,
              mono: true,
              onChanged: (_) => setState(() => _btResult = null),
            ),
          ),
          BkSpace.hMd,
          Expanded(
            child: BkField(
              label: 'Paid for in',
              controller: _quoteCtl,
              mono: true,
              helper: 'Profit settles here.',
              onChanged: (_) => setState(() => _btResult = null),
            ),
          ),
        ],
      );

  // One numeric input per planner knob (seeded from .defaults; market/history/
  // held/balances are never shown). Edited values become the bot's params.
  Widget _knobFields() {
    if (_knobCtls.isEmpty) {
      return const Text(
        'This strategy has nothing to tune — it buys once and holds.',
        style: BkType.bodySm,
      );
    }
    return Column(
      children: [
        for (final e in _knobCtls.entries)
          Padding(
            padding: const EdgeInsets.only(bottom: BkSpace.md),
            child: BkField(
              label: _knobLabel(e.key),
              controller: e.value,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
              ],
              onChanged: (_) => setState(() => _btResult = null),
            ),
          ),
      ],
    );
  }

  // Humanize a knob key for its label.
  static String _knobLabel(String key) {
    switch (key) {
      case 'budgetUsd':
        return 'Budget in US dollars';
      case 'positionPct':
        return 'How much of the budget per trade (%)';
      case 'oversold':
        return 'Buy when the indicator falls below';
      case 'overbought':
        return 'Sell when the indicator rises above';
      case 'signalP':
        return 'Signal period';
      case 'thresholdPct':
        return 'Trigger threshold (%)';
      case 'bandPct':
        return 'Band width (%)';
      case 'targetPct':
        return 'Target (%)';
      case 'driftPct':
        return 'Allowed drift (%)';
      case 'stopPct':
        return 'Stop-loss (%)';
      default:
        return key[0].toUpperCase() + key.substring(1);
    }
  }

  // "Backtest this config" — POST the configured strategy to the account service
  // and show pnl% + a sparkline from the returned equity curve.
  Future<void> _runBacktest() async {
    setState(() {
      _btBusy = true;
      _btResult = null;
    });
    try {
      final res = await widget.controller.backtest(
        type: _strategy,
        params: {..._knobValues(), 'market': _stratPair()},
        asset: _baseSym,
      );
      if (mounted) setState(() => _btResult = res);
    } catch (e) {
      if (mounted) {
        bkSnack(context, "That test couldn't be run",
            tone: BkTone.bad, fix: _plain(e));
      }
    } finally {
      if (mounted) setState(() => _btBusy = false);
    }
  }

  Widget _backtestRow() {
    final res = _btResult;
    final curve = (res?['curve'] as List?)
            ?.map((e) => (e as num).toDouble())
            .toList() ??
        const <double>[];
    final pnl = res != null ? (res['pnlPct'] as num?)?.toDouble() : null;
    final dd = res != null ? (res['maxDrawdownPct'] as num?)?.toDouble() : null;
    final trades = res != null ? (res['trades'] as num?)?.toInt() : null;
    final winRate = res != null ? (res['winRatePct'] as num?)?.toDouble() : null;
    final sharpe = res != null ? (res['sharpe'] as num?)?.toDouble() : null;
    final vsHodl = res != null ? (res['vsHodlPct'] as num?)?.toDouble() : null;
    final hodl = res != null ? (res['assetMovePct'] as num?)?.toDouble() : null;

    String pct(double v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(2)}%';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkButton.secondary(
          label: 'Test this setup on real past prices',
          icon: Icons.insights_outlined,
          loading: _btBusy,
          onPressed: _btBusy ? null : _runBacktest,
        ),
        if (res != null) ...[
          BkSpace.gapLg,
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (pnl != null)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Result over ~30 days', style: BkType.labelSm),
                      BkSpace.gapXs,
                      Text(
                        pct(pnl),
                        style: BkType.amountTitle.copyWith(
                            color: pnl >= 0 ? Bk.statusGood : Bk.statusBad),
                      ),
                    ],
                  ),
                if (curve.length > 1) ...[
                  BkSpace.gapMd,
                  BkSparkline(
                    values: curve,
                    height: 56,
                    semanticsLabel: 'Backtest equity curve over about 30 days, '
                        '${(pnl ?? 0) >= 0 ? 'up' : 'down'} overall',
                  ),
                ],
                BkSpace.gapMd,
                if (vsHodl != null)
                  BkKeyValue(
                    label: 'Versus just buying and holding',
                    text: pct(vsHodl),
                    valueColor:
                        vsHodl >= 0 ? Bk.statusGood : Bk.statusBad,
                  ),
                if (winRate != null)
                  BkKeyValue(
                      label: 'Trades that made money',
                      text: '${winRate.toStringAsFixed(0)}%'),
                if (sharpe != null)
                  BkKeyValue(
                    label: 'Return for the risk taken',
                    hint: 'Sharpe ratio — higher is better',
                    text: sharpe.toStringAsFixed(2),
                  ),
                if (dd != null)
                  BkKeyValue(
                    label: 'Worst drop along the way',
                    text: '-${dd.toStringAsFixed(1)}%',
                    valueColor: Bk.statusBad,
                  ),
                if (trades != null)
                  BkKeyValue(label: 'Trades it would have made', text: '$trades'),
                BkSpace.gapMd,
                Text(
                  'Simulated on about 30 days of real $_baseSym prices'
                  '${hodl != null ? ' (buying and holding was ${pct(hodl)})' : ''}'
                  '. Past results never guarantee future returns.',
                  style: BkType.caption,
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  // ---- the folded-away options ----------------------------------------

  Widget _moreOptions() {
    final warn = _riskMode == 'sniper'
        ? 'Brand-new launches have no track record and most go to zero. Every '
            'rug, holder and liquidity check still runs, but only risk what you '
            'can afford to lose.'
        : _riskMode == 'high'
            ? 'Adventurous relaxes the liquidity and age checks to reach '
                'smaller, younger tokens — more upside, more chance of a loss.'
            : null;

    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkTileGroup(children: [
            BkTile(
              icon: Icons.account_tree_outlined,
              title: 'Chain',
              subtitle: 'A bot trades one chain, never across chains.',
              value: _laneLabel(),
              onTap: () => _pickNullable(
                title: 'Which chain?',
                subtitle: 'Leave it on Any chain and the bot goes wherever it '
                    'finds an edge.',
                options: _laneChoices,
                current: _lane,
                onPick: (v) => setState(() {
                  _lane = v;
                  if (_strategyMode) _seedPairFromLane();
                }),
              ),
            ),
            BkTile(
              icon: Icons.speed_rounded,
              title: 'How adventurous',
              subtitle: 'How strict the safety checks are before it buys.',
              value: _riskShort[_riskMode] ?? 'Balanced',
              onTap: () => _pickNullable(
                title: 'How adventurous?',
                subtitle: 'Looser settings reach smaller, younger tokens.',
                options: _riskChoices,
                current: _riskMode,
                onPick: (v) => setState(() => _riskMode = v),
              ),
            ),
            BkTile(
              icon: Icons.savings_outlined,
              title: 'What happens to profit',
              subtitle: _profitMode == 'compound'
                  ? 'Profit is reinvested, so the bot can trade bigger.'
                  : 'Profit is set aside and the bot keeps trading your '
                      'original amount.',
              value: _profitMode == 'compound' ? 'Reinvest' : 'Set aside',
              onTap: () => _pickString(
                title: 'What happens to profit',
                subtitle: 'Either way, a loss only ever draws down this bot\'s '
                    'amount — never the rest of your wallet.',
                options: _profitModeChoices,
                current: _profitMode,
                onPick: (v) => setState(() => _profitMode = v),
              ),
            ),
            BkTile(
              icon: Icons.timer_outlined,
              title: 'How often it checks',
              subtitle: 'More often reacts faster and uses more battery.',
              value: BotsController.tickLabel(_pollSec),
              onTap: () => _pickString(
                title: 'How often it checks',
                subtitle: 'This applies to every kind of bot.',
                options: [
                  for (final s in BotsController.pollSecChoices)
                    MapEntry('$s', 'Every ${BotsController.tickLabel(s)}')
                ],
                current: '$_pollSec',
                onPick: (v) =>
                    setState(() => _pollSec = int.tryParse(v) ?? _pollSec),
              ),
            ),
          ]),
          if (warn != null) ...[
            BkSpace.gapMd,
            BkNotice(tone: BkTone.warn, message: warn),
          ],
          if (_strategyMode) ...[
            const BkSectionHeader(title: 'Strategy settings'),
            _knobFields(),
          ],
          if (_isDca && !_aiPicksPairs && !_strategyMode) ...[
            const BkSectionHeader(
              title: 'The order ladder',
              subtitle: 'How big the buys are, how far apart, and when it '
                  'sells.',
            ),
            BkTileGroup(children: [
              BkTile(
                icon: Icons.stacked_line_chart_rounded,
                title: _advanced ? 'Hide the ladder' : 'Adjust the ladder',
                chevron: false,
                trailing: Icon(
                  _advanced
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 22,
                  color: Bk.textSecondary,
                ),
                onTap: () => setState(() => _advanced = !_advanced),
              ),
            ]),
            if (_advanced) _ladderSliders(),
          ],
        ],
      ),
    );
  }

  String _laneLabel() =>
      _laneChoices.firstWhere((e) => e.key == _lane).value;

  Widget _ladderSliders() {
    Widget slider(String label, String value, String hint, double v, double min,
        double max, int divisions, ValueChanged<double> onCh) {
      return Padding(
        padding: const EdgeInsets.only(top: BkSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(child: Text(label, style: BkType.labelSm)),
              BkSpace.hSm,
              Flexible(
                child: Text(
                  value,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BkType.amountSm,
                ),
              ),
            ]),
            Slider(
              value: v,
              min: min,
              max: max,
              divisions: divisions,
              label: value,
              onChanged: (x) => setState(() => onCh(x)),
            ),
            Text(hint, style: BkType.caption),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        slider('First buy', _amt(_base),
            'How much it spends the moment the deal opens.', _base, 10, 300, 29,
            (x) => _base = x),
        slider('Sell at', '+${_tp.toStringAsFixed(1)}%',
            'How far above its average cost it takes profit.', _tp, 0.5, 8, 15,
            (x) => _tp = x),
        slider('Extra buys if the price drops', '$_so',
            'How many times it is allowed to top up.', _so.toDouble(), 0, 6, 6,
            (x) => _so = x.round()),
        slider('Gap between buys', '${_step.toStringAsFixed(1)}%',
            'How far the price must fall before the next top-up.', _step, 0.5,
            6, 11, (x) => _step = x),
        slider('Each top-up is bigger by', '${_vol.toStringAsFixed(1)}×',
            'Larger later buys pull the average cost down faster.', _vol, 1,
            2.5, 15, (x) => _vol = x),
        slider('Trailing sell', _tr <= 0 ? 'Off' : '${_tr.toStringAsFixed(1)}%',
            'Lets a winner run and sells when it turns back.', _tr, 0, 3, 15,
            (x) => _tr = x),
        slider('Cut losses at', _sl <= 0 ? 'Off' : '-${_sl.round()}%',
            'Sells if the price falls this far below the average cost.', _sl, 0,
            30, 30, (x) => _sl = x),
      ],
    );
  }

  // ---- generic sheet pickers (replace the old inline dropdowns) --------

  Future<void> _pickString({
    required String title,
    required String subtitle,
    required List<MapEntry<String, String>> options,
    required String current,
    required ValueChanged<String> onPick,
  }) async {
    final picked = await bkShowSheet<String>(
      context,
      title: title,
      subtitle: subtitle,
      builder: (ctx) => BkTileGroup(children: [
        for (final o in options)
          BkTile(
            title: o.value,
            chevron: false,
            trailing: o.key == current
                ? const Icon(Icons.check_rounded, size: 20, color: Bk.brand)
                : null,
            onTap: () => Navigator.of(ctx).pop(o.key),
          ),
      ]),
    );
    if (picked != null) onPick(picked);
  }

  Future<void> _pickNullable({
    required String title,
    required String subtitle,
    required List<MapEntry<String?, String>> options,
    required String? current,
    required ValueChanged<String?> onPick,
  }) async {
    // A sentinel keeps "null means default" expressible through a sheet result.
    const sentinel = '__bk_null__';
    final picked = await bkShowSheet<String>(
      context,
      title: title,
      subtitle: subtitle,
      builder: (ctx) => BkTileGroup(children: [
        for (final o in options)
          BkTile(
            title: o.value,
            chevron: false,
            trailing: o.key == current
                ? const Icon(Icons.check_rounded, size: 20, color: Bk.brand)
                : null,
            onTap: () => Navigator.of(ctx).pop(o.key ?? sentinel),
          ),
      ]),
    );
    if (picked == null) return;
    onPick(picked == sentinel ? null : picked);
  }

  // ---- the right-hand preview pane ------------------------------------

  Widget _previewPane() {
    if (_aiPicksPairs) return _autopilotPane();
    if (_strategyMode) return _strategyPane();
    final p = _preview;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'What it will do',
          subtitle: _normPair().replaceAll('/', ' / '),
          padding: const EdgeInsets.only(bottom: BkSpace.sm),
          trailing: BkBadge(
              label: _isDca ? 'Buy the dip' : 'Ladder', tone: BkTone.brand),
        ),
        BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_isDca)
                LadderChart(
                  preview: p,
                  priceRef: _priceScale,
                  // The chart decides its own axis from these — a BLOCK or
                  // BLOCK-20 base gets percentages, never dollars.
                  baseSymbol: _baseSym,
                  chain: _lane,
                )
              else
                const _GridPreview(),
              BkSpace.gapLg,
              // Legend — the table fallback for the chart marks.
              const Wrap(
                spacing: BkSpace.lg,
                runSpacing: BkSpace.sm,
                children: [
                  _Legend(color: kMarkBase, label: 'First buy'),
                  _Legend(color: kMarkSafety, label: 'Top-up buys'),
                  _Legend(color: kMarkTakeProfit, label: 'Sells here'),
                ],
              ),
              BkSpace.gapLg,
              const BkDivider(),
              BkKeyValue(
                label: 'Most it would ever spend on one deal',
                text: _amt(p.maxDealUsd),
              ),
              // A PRICE, so it needs a price to state. With a reference price
              // it is a level; without one — and always for a BLOCK pair —
              // it is the only honest thing left, the distance below the
              // starting price, which the engine's maths gives exactly.
              BkKeyValue(
                label: 'Average cost if every buy fills',
                text: _pricedPreview
                    ? '\$${p.avgEntryUsd.toStringAsFixed(2)}'
                    : '${((p.avgEntryUsd / _priceScale - 1) * 100).toStringAsFixed(2)}% '
                        'of the starting price',
              ),
              BkKeyValue(
                label: 'Price drop it can ride out',
                text: '−${p.dipPct.toStringAsFixed(1)}%',
              ),
              BkSpace.gapSm,
              BkNotice(
                tone: _sl > 0 ? BkTone.good : BkTone.neutral,
                icon: _sl > 0
                    ? Icons.verified_user_outlined
                    : Icons.info_outline_rounded,
                message: _sl > 0
                    ? 'It cuts the position if the price falls '
                        '${_sl.round()}% below its average cost.'
                    : 'No stop-loss: this bot holds through any drop. You can '
                        'add one under More options.',
              ),
              BkSpace.gapSm,
              Text(
                _pricedPreview
                    ? 'Drawn at a reference price of '
                        '\$${_priceScale.toStringAsFixed(2)} using the exact '
                        'engine maths — not a live quote.'
                    : _fiatOk
                        ? 'No reference price for $_baseSym, so the ladder is '
                            'drawn as percentages of the starting price. The '
                            'shape is the exact engine maths; the level is not '
                            'a quote.'
                        : '$_baseSym settles in BLOCK, and there is no '
                            'BLOCK/US-dollar price, so the ladder is drawn as '
                            'percentages of the starting price and the amounts '
                            'are in $_allocCurrency. The shape is the exact '
                            'engine maths.',
                style: BkType.caption,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _autopilotPane() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSectionHeader(
            title: 'What the AI will do',
            subtitle: 'Scan and trade',
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
            trailing: BkBadge(label: _profitCurrency, tone: BkTone.brand),
          ),
          BkTileGroup(
            footer: 'It starts on paper and switched off. Going live still '
                'passes the one gate, your amount, the allowlist and the audit '
                'log.',
            children: [
              const BkTile(
                icon: Icons.radar_rounded,
                title: 'Looks at every market it can reach, every minute',
                subtitle: 'Scoring each one for profit after network fees, '
                    'slippage and trading fees.',
                chevron: false,
              ),
              BkTile(
                icon: Icons.bolt_rounded,
                title: 'Takes an edge as small as 0.1%',
                subtitle: 'Runs up to six markets at once, about an eighth of '
                    'your amount per trade, on the '
                    '${(_riskShort[_riskMode] ?? 'balanced').toLowerCase()} '
                    'setting. Rug, honeypot and denylist checks always '
                    'hard-fail.',
                chevron: false,
              ),
              const BkTile(
                icon: Icons.trending_up_rounded,
                title: 'Skips anything without a real signal',
                subtitle: 'A market with no edge is left alone — never a '
                    'made-up trade.',
                chevron: false,
              ),
              BkTile(
                icon: Icons.savings_outlined,
                title: 'Turns profit into $_profitCurrency',
                subtitle: 'Every winning exit routes its proceeds into your '
                    'profit currency.',
                chevron: false,
              ),
            ],
          ),
        ],
      );

  // STRATEGY MODE pane — the selected planner, its describe() help, the market
  // it runs on, and the live knob values.
  Widget _strategyPane() {
    final knobs = _knobValues();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'What it will do',
          subtitle: _strategy.toUpperCase(),
          padding: const EdgeInsets.only(bottom: BkSpace.sm),
          trailing: BkBadge(
              label: _stratPair().replaceAll('/', ' / '), tone: BkTone.brand),
        ),
        BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.controller.strategyDescribe(_strategy),
                  style: BkType.body),
              BkSpace.gapLg,
              const BkDivider(),
              for (final e in knobs.entries)
                BkKeyValue(label: _knobLabel(e.key), text: '${e.value}'),
              BkSpace.gapSm,
              Text(
                'Runs on the '
                '${b.laneBase(_lane) != null ? b.laneChain(_lane) : 'selected'} '
                'chain. Starts on paper, switched off, on testnet — nothing '
                'goes live until you review and arm it.',
                style: BkType.caption,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// A chart legend swatch.
class _Legend extends StatelessWidget {
  const _Legend({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
              width: 18,
              height: 3,
              decoration: BoxDecoration(
                  color: color, borderRadius: BkRadius.brFull)),
          BkSpace.hSm,
          Text(label, style: BkType.caption),
        ],
      );
}

/// The grid bot has no ladder to draw — say what it does instead of showing an
/// empty chart.
class _GridPreview extends StatelessWidget {
  const _GridPreview();

  @override
  Widget build(BuildContext context) => const BkCard(
        tone: BkCardTone.sunken,
        child: BkEmptyState(
          icon: Icons.grid_view_rounded,
          headline: 'A ladder of orders',
          body: 'It places buy and sell orders across the price range from the '
              'starting point you chose. When a buy fills, it arms a sell one '
              'rung up — and the other way round. You can fine-tune the range '
              'on the bot itself after creating it.',
          compact: true,
        ),
      );
}

/// The plain-language summary of what the configured bot will do. This is the
/// part people actually read, so it stays visible rather than hiding behind a
/// disclosure.
class _PlainPreview extends StatelessWidget {
  const _PlainPreview({
    required this.isDca,
    required this.base,
    required this.so,
    required this.step,
    required this.tp,
    required this.tr,
    required this.baseSym,
    required this.alloc,
    required this.amount,
  });
  final bool isDca;
  final double base, step, tp, tr, alloc;
  final int so;
  final String baseSym;

  /// The draft's own money formatter — dollars only where dollars are allowed,
  /// the spent asset otherwise. Passed in rather than re-derived so this card
  /// cannot disagree with the pane beside it.
  final String Function(double value) amount;

  @override
  Widget build(BuildContext context) {
    final trailing =
        tr > 0 ? ', trailing by ${tr.toStringAsFixed(1)}%' : '';
    final text = isDca
        ? 'Buys ${amount(base)} of $baseSym straight away, then tops up up to '
            '$so more ${so == 1 ? 'time' : 'times'} if the price dips (every '
            '${step.toStringAsFixed(1)}%). Sells at +${tp.toStringAsFixed(1)}% '
            'above its average cost$trailing. It can never use more than '
            '${amount(alloc)}.'
        : 'Places a ladder of buy and sell orders across the range and flips '
            'each fill one rung. It can never use more than '
            '${amount(alloc)}.';
    return BkCard(
      tone: BkCardTone.brand,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('IN PLAIN WORDS', style: BkType.labelSm),
          BkSpace.gapSm,
          Text(text, style: BkType.body),
        ],
      ),
    );
  }
}

/// The live-arming REVIEW body — the one deliberate moment. Restates the cap,
/// automatic-within-the-cap, the kill switch and the testnet-first rule in
/// plain words. The confirm/cancel pair is supplied by the sheet.
class _ReviewBody extends StatelessWidget {
  const _ReviewBody({
    required this.alloc,
    required this.amount,
    required this.channel,
  });
  final double alloc;

  /// The draft's own money formatter. The one deliberate moment in the flow
  /// must not be the one place a BLOCK bot's cap is restated in dollars.
  final String Function(double value) amount;

  final String? channel;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            tone: BkCardTone.warn,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Starting a live bot changes your security',
                    style: BkType.titleSm.copyWith(color: Bk.statusWarn)),
                BkSpace.gapXs,
                const Text(
                  'Normally your keys never leave this device. To keep trading '
                  'while the app is closed, a live bot hands Blockle\'s server '
                  'a limited, capped, revocable signing key — enough to trade '
                  'inside the cap and nothing else:\n'
                  '• Held only WHILE the bot runs. Pausing it, or Stop every '
                  'bot, wipes it from the server at once.\n'
                  '• Only the key for THIS bot\'s chain is handed over. No '
                  'other chain\'s keys are ever uploaded.\n'
                  'Leave it off and the bot only runs while the app is open.',
                  style: BkType.bodySm,
                ),
              ],
            ),
          ),
          BkSpace.gapLg,
          BkKeyValue(
            label: 'Most it can ever spend',
            hint: 'including the 0.05% fee',
            text: amount(alloc),
            emphasize: true,
          ),
          const BkKeyValue(
            label: 'Orders inside that amount',
            hint: 'no confirmation for each one',
            text: 'Automatic',
          ),
          const BkKeyValue(
            label: 'Network',
            hint: 'mainnet needs a separate sign-off',
            text: 'Testnet',
          ),
          const BkDivider(),
          BkSpace.gapMd,
          const Text(
            'Every order still passes your session caps, the allowlist and the '
            'tamper-evident audit log, and Stop every bot halts the lot '
            'immediately, cancels open orders and locks the vault.',
            style: BkType.bodySm,
          ),
          if (channel != null) ...[
            BkSpace.gapSm,
            Text('Gated through your "$channel" agent channel.',
                style: BkType.caption),
          ],
          BkSpace.gapSm,
        ],
      );
}
