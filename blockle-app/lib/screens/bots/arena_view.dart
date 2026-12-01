// arena_view.dart — ARENA / PLAY: a play balance, a scenario picker, Run, the
// play P&L + score + XP/level, a mission, badges, a local leaderboard, the
// standing "simulation — not financial advice" disclaimer, and the one honest
// "use this for real" on-ramp (which imports as paper + switched off).
//
// Everything is PURE sim driven by ArenaProfile.run — no keys, no vault, no
// gate, no broadcast. Play funds are labelled PLAY and can never become real.
//
// NOTE ON REACHABILITY: the Arena is deliberately NOT wired into the app's
// navigation (commit b527b4e2 "remove Exchange + conversational Agent + AI Chat
// + Arena"). This file is kept, and kept on the shared design kit, so that if
// the Arena is ever switched back on it matches the rest of the app — nothing
// here adds a route or a tab.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../agent/arena.dart' as a;
import '../../agent/bots.dart' as b;
import '../../state/bots_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'bots_widgets.dart';
import 'charts.dart';

const Map<int, String> _levelNames = {
  1: 'Rookie', 2: 'Apprentice', 3: 'Trader', 4: 'Tactician', 5: 'Strategist',
};

const Map<String, String> _scenIcon = {
  'bull': 'chart-up', 'crab': 'crab', 'bear': 'chart-down', 'crash': 'boom',
  'pump': 'launch',
};
const Map<String, String> _scenName = {
  'bull': 'Rising', 'crab': 'Sideways', 'bear': 'Falling',
  'crash': 'Flash crash', 'pump': 'Pump and fade',
};
const Map<String, String> _badgeIcon = {
  'first_run': 'learn', 'green_run': 'fire', 'high_score': 'target',
  'diamond_hands': 'shield', 'all_scenarios': 'globe', 'veteran': 'gem',
};

// The Arena strategy the sandbox runs (a careful buy-the-dip on SOL by default).
const Map<String, dynamic> _arenaConfig = {
  'baseOrderUsd': 200, 'safetyOrderUsd': 200, 'maxSafetyOrders': 3,
  'safetyStepPct': 2, 'safetyVolumeScale': 1.4, 'takeProfitPct': 2,
};

// The pair the Arena strategy trades (its base is what the live feed samples).
const String _arenaPair = 'SOL/USDC';
const String _arenaBase = 'SOL';

class ArenaView extends StatefulWidget {
  const ArenaView({
    super.key,
    required this.controller,
    required this.onDesign,
    required this.onUseForReal,
  });
  final BotsController controller;
  final VoidCallback onDesign;
  final ValueChanged<String> onUseForReal;

  @override
  State<ArenaView> createState() => _ArenaViewState();
}

class _ArenaViewState extends State<ArenaView>
    with SingleTickerProviderStateMixin {
  // Arena market mode: 'live' (play money on REAL marks) is the DEFAULT; 'demo'
  // is the fixed-fixture scenario replay (the cross-wallet parity contract).
  String _mode = 'live';

  String _scen = 'bull';
  List<double> _path = const [];
  List<Map<String, dynamic>> _fills = const [];
  a.ArenaResult? _result;
  late final AnimationController _anim;
  int _upto = 0;
  bool _running = false;
  bool _ranOnce = false;

  // LIVE MARKET state — accumulated REAL marks (null = no data that tick,
  // skipped), the running PLAY result, and the 5s poll timer. Never broadcasts.
  final List<num?> _liveMarks = [];
  a.ArenaResult? _liveResult;
  Timer? _livePoll;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 1500))
      ..addListener(() {
        if (_path.isEmpty) return;
        setState(() => _upto = (_anim.value * (_path.length - 1)).round());
      })
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed) setState(() => _running = false);
      });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_mode == 'demo') {
        _load();
      } else {
        _startLivePoll();
      }
    });
  }

  void _load() {
    setState(() {
      _path = widget.controller.scenarioPath(_scen);
      _fills = const [];
      _result = null;
      _upto = _path.isEmpty ? 0 : _path.length - 1;
      _running = false;
      _ranOnce = false;
    });
  }

  void _setMode(String m) {
    if (m == _mode) return;
    _anim.stop();
    _stopLivePoll();
    setState(() => _mode = m);
    if (m == 'demo') {
      _load();
    } else {
      _startLivePoll();
    }
  }

  // --- LIVE MARKET (play money on REAL marks) -------------------------------
  void _startLivePoll() {
    _stopLivePoll();
    _liveTick();
    _livePoll = Timer.periodic(const Duration(seconds: 5), (_) => _liveTick());
  }

  void _stopLivePoll() {
    _livePoll?.cancel();
    _livePoll = null;
  }

  void _resetLive() {
    setState(() {
      _liveMarks.clear();
      _liveResult = null;
    });
  }

  // Sample the CURRENT real mark for the arena pair base from the SAME live feed
  // the real bots + scanner use, append it (or null when NO data — never a
  // fabricated price), re-run the PURE play-money engine, and redraw.
  Future<void> _liveTick() async {
    if (!mounted || _mode == 'demo') return;
    num? mark;
    try {
      mark = await widget.controller.liveMark(_arenaBase);
    } catch (_) {
      mark = null;
    }
    if (!mounted || _mode == 'demo') return;
    _liveMarks.add(mark); // null => awaiting data this tick (never fabricated)
    if (_liveMarks.length > 600) _liveMarks.removeAt(0);
    a.ArenaResult? res;
    try {
      res = widget.controller.runArenaLive(
        type: 'dca',
        config: Map<String, dynamic>.from(_arenaConfig),
        pair: _arenaPair,
        marks: _liveMarks,
        name: 'Arena DCA',
      );
    } catch (_) {
      res = null;
    }
    setState(() => _liveResult = res);
  }

  List<double> get _liveSeries => [
        for (final m in _liveMarks)
          if (m != null && m.isFinite && m > 0) m.toDouble()
      ];

  @override
  void dispose() {
    _stopLivePoll();
    _anim.dispose();
    super.dispose();
  }

  void _run() {
    final summary = widget.controller.runArena(
      type: 'dca',
      config: Map<String, dynamic>.from(_arenaConfig),
      pair: _arenaPair,
      scenario: _scen,
      name: 'Arena DCA',
    );
    final res = summary['result'] as a.ArenaResult;
    _result = res;
    _path = widget.controller.scenarioPath(_scen);
    _fills = [
      for (final f in res.fills)
        {
          't': f['t'] as int,
          'side': f['side'],
          'priceUsd': (b.ucToUsd(BigInt.parse('${f['priceUc']}')) ?? 0),
        }
    ];
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    setState(() {
      _running = true;
      _ranOnce = true;
    });
    if (reduceMotion || _path.length < 2) {
      setState(() {
        _upto = _path.length - 1;
        _running = false;
      });
    } else {
      _anim.forward(from: 0);
    }
  }

  double _pnlAt(int i) {
    final r = _result;
    if (r == null || r.equityCurveUc.isEmpty) return 0;
    final idx = i.clamp(0, r.equityCurveUc.length - 1);
    return b.ucToUsd(r.equityCurveUc[idx]) ?? 0;
  }

  String _signed(num v) => (v >= 0 ? '+' : '') + v.toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final prof = widget.controller.arena;
    final lvl = prof.level();
    final playBal = b.ucToUsd(prof.playBalance.balanceUc) ?? 0;

    return BkScaffold(
      title: 'Practice arena',
      subtitle: 'Play money only. Nothing here can ever become real.',
      largeTitle: false,
      padded: false,
      footer: BkButton.primary(
        label: 'Use this setup for real (starts on paper)',
        icon: Icons.check_rounded,
        onPressed: _useForReal,
      ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, 0, BkSpace.page, BkSpace.xl),
        children: [
          _playBalanceCard(playBal, lvl),
          BkSpace.gapLg,
          BkSegmented<String>(
            value: _mode,
            onChanged: _setMode,
            label: 'Which market to practise on',
            segments: const [
              BkSegment(value: 'live', label: 'Real prices'),
              BkSegment(value: 'demo', label: 'Set scenario'),
            ],
          ),
          BkSpace.gapLg,
          if (_mode == 'demo') _demoCard() else _liveCard(),
          BkSpace.gapXl,
          _missionCard(),
          BkSpace.gapXl,
          const BkSectionHeader(
            title: 'Badges',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              for (final badge in a.kBadges)
                _badge(badge, prof.badges.contains(badge.id)),
            ],
          ),
          BkSpace.gapXl,
          BkSectionHeader(
            title: 'Best runs · ${_scenName[_scen] ?? _scen}',
            subtitle: 'Saved on this device only.',
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
          ),
          _leaderboard(),
          BkSpace.gapLg,
          BkNotice(
            icon: Icons.info_outline_rounded,
            message: widget.controller.arenaDisclaimer,
          ),
        ],
      ),
    );
  }

  void _useForReal() {
    final bot = widget.controller.useForReal(
      type: 'dca',
      config: Map<String, dynamic>.from(_arenaConfig),
      pair: _arenaPair,
      name: 'Arena DCA',
    );
    bkSnack(context, 'Added as a paper bot, switched off',
        tone: BkTone.good,
        fix: 'Open it, review the amount, and arm it when you are ready.');
    widget.onUseForReal(bot.id);
  }

  Widget _playBalanceCard(double playBal, a.LevelInfo lvl) {
    final name = _levelNames[lvl.level] ?? 'Trader';
    final nextMin = lvl.xp + lvl.xpToNext;
    final frac =
        lvl.nextLevel != null && nextMin > 0 ? (lvl.xp / nextMin) : 1.0;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const BkBadge(
                label: 'Play money',
                tone: BkTone.warn,
                icon: Icons.toys_outlined),
            BkSpace.hSm,
            Expanded(
              child: Text(
                'Level ${lvl.level} · $name',
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: BkType.labelSm,
              ),
            ),
          ]),
          BkSpace.gapMd,
          usdAmount(playBal,
              label: 'Practice balance',
              size: BkAmountSize.hero,
              signed: false),
          BkSpace.gapLg,
          AllocBar(fraction: frac),
          BkSpace.gapXs,
          Text(
            lvl.nextLevel != null
                ? '${lvl.xp} of $nextMin XP — next unlock at level '
                    '${lvl.nextLevel}'
                : '${lvl.xp} XP — everything is unlocked',
            style: BkType.caption,
          ),
        ],
      ),
    );
  }

  Widget _liveCard() {
    final r = _liveResult;
    final series = _liveSeries;
    final hasData = r != null && !r.awaitingData && series.isNotEmpty;
    final pnl = (hasData && r.equityCurveUc.isNotEmpty)
        ? (b.ucToUsd(r.equityCurveUc.last) ?? 0)
        : 0.0;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Expanded(
              child: Text('Careful buy-the-dip on SOL', style: BkType.titleSm),
            ),
            BkBadge(
              label: hasData ? 'Running' : 'Waiting for prices',
              tone: hasData ? BkTone.good : BkTone.neutral,
              dot: true,
            ),
          ]),
          BkSpace.gapSm,
          const Text(
            'Runs your strategy on the SAME live prices the real bots use, with '
            'play money. It never broadcasts and never touches real funds. A '
            'market with no price is skipped — prices are never invented.',
            style: BkType.bodySm,
          ),
          BkSpace.gapLg,
          if (series.length >= 2)
            SimChart(path: series, fills: const [], upto: series.length - 1)
          else
            const SizedBox(
              height: 280,
              child: Center(
                child: BkSkeleton(height: 60, radius: BkRadius.md),
              ),
            ),
          BkSpace.gapLg,
          const BkDivider(),
          BkKeyValue(
            label: 'Practice profit & loss',
            value: hasData
                ? usdAmount(pnl, label: '', alignEnd: true)
                : const Text('—', style: BkType.amount),
          ),
          BkKeyValue(
              label: 'Score', text: hasData ? _signed(r.score) : '—'),
          BkKeyValue(
            label: 'Worst drop',
            text: hasData
                ? '−${(r.ddTenthPct.toDouble() / 10).toStringAsFixed(1)}%'
                : '—',
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Start the practice run again',
            icon: Icons.refresh_rounded,
            onPressed: _resetLive,
          ),
        ],
      ),
    );
  }

  Widget _demoCard() {
    final pnl = _pnlAt(_upto);
    final r = _result;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Expanded(
              child: Text('Careful buy-the-dip on SOL', style: BkType.titleSm),
            ),
            BkBadge(
              label: _running ? 'Running' : (_ranOnce ? 'Done' : 'Ready'),
              tone: _running ? BkTone.brand : BkTone.neutral,
              dot: true,
            ),
          ]),
          BkSpace.gapSm,
          const Text(
            'A fixed, repeatable market so the same strategy always gets the '
            'same result.',
            style: BkType.bodySm,
          ),
          BkSpace.gapMd,
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              for (final s in widget.controller.arenaScenarios)
                BkChip(
                  label: _scenName[s] ?? s,
                  iconName: _scenIcon[s] ?? 'bars',
                  selected: _scen == s,
                  onTap: () {
                    _anim.stop();
                    setState(() => _scen = s);
                    _load();
                  },
                ),
            ],
          ),
          BkSpace.gapLg,
          if (_path.length >= 2)
            SimChart(path: _path, fills: _fills, upto: _upto)
          else
            const SizedBox(
              height: 280,
              child: Center(
                child: BkSkeleton(height: 60, radius: BkRadius.md),
              ),
            ),
          BkSpace.gapLg,
          const BkDivider(),
          BkKeyValue(
            label: 'Practice profit & loss',
            value: usdAmount(pnl, label: '', alignEnd: true),
          ),
          BkKeyValue(
              label: 'Score', text: r == null ? '—' : _signed(r.score)),
          BkKeyValue(
            label: 'Worst drop',
            text: r == null
                ? '—'
                : '−${(r.ddTenthPct.toDouble() / 10).toStringAsFixed(1)}%',
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Run this scenario',
            icon: Icons.play_arrow_rounded,
            onPressed: _run,
          ),
          if (!widget.controller.hasCanonicalVectors) ...[
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.warn,
              message: 'Using the live generator because the fixed market data '
                  'is not bundled — scores from this run are not comparable '
                  'with anyone else\'s.',
            ),
          ],
        ],
      ),
    );
  }

  Widget _missionCard() {
    final prof = widget.controller.arena;
    final mission = a.kMissions.firstWhere(
      (m) => m.scenario == _scen,
      orElse: () => a.kMissions.last,
    );
    final done = prof.missionsCompleted.contains(mission.id);
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Expanded(child: Text('Mission', style: BkType.titleSm)),
            BkBadge(
              label: done ? 'Done · +${mission.rewardXp} XP' : '+${mission.rewardXp} XP',
              tone: done ? BkTone.good : BkTone.neutral,
              icon: done ? Icons.check_rounded : null,
            ),
          ]),
          BkSpace.gapSm,
          Text(mission.desc, style: BkType.bodySm),
          BkSpace.gapLg,
          BkButton.secondary(
            label: 'Design your own strategy',
            onPressed: widget.onDesign,
          ),
        ],
      ),
    );
  }

  Widget _badge(a.Badge badge, bool earned) {
    final iconName = _badgeIcon[badge.id] ?? 'award';
    return Tooltip(
      message: earned ? '${badge.name}: ${badge.desc}' : 'Locked — ${badge.desc}',
      child: Semantics(
        label: '${badge.name}, ${earned ? 'earned' : 'locked'}',
        child: Opacity(
          opacity: earned ? 1 : 0.32,
          child: BkIconBadge(
            iconName: iconName,
            size: BkSpace.tap,
            color: earned ? Bk.brand : Bk.textTertiary,
            fill: earned ? Bk.brandWash : Bk.bgRaised2,
          ),
        ),
      ),
    );
  }

  Widget _leaderboard() {
    final board = widget.controller.arena.leaderboard.top(_scen, 5);
    if (board.isEmpty) {
      return const BkCard(
        padding: EdgeInsets.zero,
        child: BkEmptyState(
          icon: Icons.emoji_events_outlined,
          headline: 'No runs yet',
          body: 'Run this scenario to set your first personal best.',
          compact: true,
        ),
      );
    }
    return BkTileGroup(
      footer: 'A worldwide leaderboard and shareable runs are coming later.',
      children: [
        for (var i = 0; i < board.length; i++)
          BkTile(
            title: '${board[i]['name'] ?? 'You'}',
            leading: BkIconBadge(
              custom: Text('${i + 1}', style: BkType.amountSm),
              size: 32,
            ),
            chevron: false,
            value: _signed(
                (int.tryParse('${board[i]['scoreTenths']}') ?? 0) / 10),
          ),
      ],
    );
  }
}
