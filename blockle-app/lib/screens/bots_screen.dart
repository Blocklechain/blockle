// bots_screen.dart — the native Blockle Bots surface for the Flutter wallet.
//
// NAVIGATION: the COCKPIT is this tab's root page. "Create a bot" and a bot's
// DETAIL are pushed routes rather than tabs, because they are different tasks,
// not different views of the same content — which is what the old three-tab bar
// (one of whose tabs was empty until you had selected a bot) got wrong. Each
// surface now owns one unmistakable primary action in its own
// `BkScaffold(footer:)`, reachable with a thumb.
//
// Everything is driven by [BotsController], a thin adapter over the real engine
// (bots / bot_runner / arena / pnl / notify) — no mock data, no new money path.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/bots_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'bots/cockpit_view.dart';
import 'bots/create_view.dart';
import 'bots/detail_view.dart';

class BotsScreen extends StatefulWidget {
  const BotsScreen({super.key});
  @override
  State<BotsScreen> createState() => _BotsScreenState();
}

class _BotsScreenState extends State<BotsScreen> {
  BotFilter _filter = BotFilter.all;
  int _shownNotifs = 0;
  bool _didInit = false;
  bool _syncing = false;
  String? _syncError;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_didInit) return;
    _didInit = true;
    // Kick off the controller's engine load exactly once.
    final c = context.read<BotsController>();
    if (!c.ready) c.init();
    _shownNotifs = c.notifications.length;

    // DEEP-LINKS (?strategy=<name> / ?copyBot=<id>): captured once from the
    // launch URL (Flutter web; harmless on mobile where Uri.base is the app
    // scheme). When present we open the CREATE page straight away with the
    // strategy preselected / the shared CONFIG cloned. Consumed once.
    try {
      final q = Uri.base.queryParameters;
      final s = q['strategy']?.trim();
      final cp = q['copyBot']?.trim();
      if ((s ?? '').isNotEmpty || (cp ?? '').isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _openCreate(
            strategy: (s ?? '').isEmpty ? null : s,
            copyBotId: (cp ?? '').isEmpty ? null : cp,
          );
        });
      }
    } catch (_) {}
  }

  // ---- navigation ----------------------------------------------------------

  Future<void> _openCreate({String? strategy, String? copyBotId}) async {
    final c = context.read<BotsController>();
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => CreateView(
        controller: c,
        initialStrategy: strategy,
        copyBotId: copyBotId,
        onCreated: (id, live) {
          Navigator.of(context).pop();
          setState(() => _filter = live ? BotFilter.live : BotFilter.paper);
          bkSnack(
            context,
            live ? 'Your bot is live' : 'Your bot is running on paper',
            tone: live ? BkTone.good : BkTone.info,
            fix: live
                ? 'It trades on its own inside its cap. Kill all stops every '
                    'bot at once.'
                : 'No real money is involved — watch how it does, then go live '
                    'when you are ready.',
            actionLabel: 'Open it',
            onAction: () => _openBot(id),
          );
        },
      ),
    ));
  }

  Future<void> _openBot(String id) async {
    final c = context.read<BotsController>();
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _BotDetailPage(controller: c, botId: id),
    ));
  }

  // ---- actions -------------------------------------------------------------

  Future<void> _killAll(BotsController c) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Stop every bot now?',
      message: 'This stops every bot immediately, cancels their open orders '
          'where it can, and locks the vault — wiping the decrypted keys. A '
          'bot caught mid-trade has that trade blocked.',
      consequence: 'Your bots will not restart on their own. You will have to '
          'resume each one you still want running.',
      confirmLabel: 'Stop every bot',
      cancelLabel: 'Leave them running',
    );
    if (!ok) return;
    await c.killAll('user kill-all');
    if (!mounted) return;
    bkSnack(context, 'Every bot is stopped and the vault is locked',
        tone: BkTone.good,
        fix: 'Open a bot and tap Resume when you want it trading again.');
  }

  Future<void> _sync(BotsController c) async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _syncError = null;
    });
    List<Map<String, dynamic>> out;
    try {
      out = await c.tick();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _syncing = false;
        _syncError = e.toString();
      });
      return;
    }
    if (!mounted) return;
    setState(() => _syncing = false);

    if (out.isEmpty) {
      bkSnack(context, 'No bots are switched on',
          tone: BkTone.neutral,
          fix: 'Create a bot, or open one and tap Resume.');
      return;
    }
    // Report exactly WHAT happened so a non-trading bot explains itself: a fill,
    // or the precise reason it didn't (no price, allocation cap, waiting on a
    // start condition, blocked tool, or delegated to the server runner).
    var traded = 0;
    final reasons = <String>{};
    for (final r in out) {
      if (r['serverManaged'] == true) {
        reasons.add('your live bot runs on the server');
        continue;
      }
      if (r['error'] != null) {
        reasons.add('${r['error']}');
        continue;
      }
      final evs = (r['events'] as List?) ?? const [];
      var botTraded = false;
      for (final e in evs) {
        if (e is! Map) continue;
        if (e['action'] != null ||
            e['side'] != null ||
            e['executed'] == true ||
            e['paper'] == true) {
          botTraded = true;
        } else if (e['skipped'] == 'price') {
          reasons.add('no live price for the pair');
        } else if (e['skipped'] != null) {
          reasons.add('${e['skipped']}');
        } else if (e['blocked'] == true) {
          reasons.add('a tool was blocked');
        } else if (e['rejected'] != null) {
          reasons.add('rejected: ${e['rejected']}');
        } else if (e['waiting'] == true) {
          reasons.add('waiting for its start condition');
        }
      }
      if (botTraded) {
        traded++;
      } else if (evs.isEmpty) {
        reasons.add('nothing worth doing right now');
      }
    }
    final n = out.length;
    if (traded > 0) {
      bkSnack(context, 'Checked $n ${n == 1 ? 'bot' : 'bots'}',
          tone: BkTone.good,
          fix: '$traded ${traded == 1 ? 'bot' : 'bots'} traded.');
    } else {
      bkSnack(context, 'Checked $n ${n == 1 ? 'bot' : 'bots'} — none traded',
          tone: BkTone.neutral,
          fix: reasons.isEmpty
              ? 'There was nothing worth doing right now.'
              : 'Why: ${reasons.take(2).join('; ')}.');
    }
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.watch<BotsController>();

    // Surface any new realized-profit pop-up from the notify module.
    if (c.notifications.length > _shownNotifs) {
      final n = c.notifications.first;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        bkSnack(context, n.title, tone: BkTone.good, fix: n.subtitle);
      });
      _shownNotifs = c.notifications.length;
    }

    return BkScaffold(
      title: 'Bots',
      subtitle: 'Strategies that trade for you, inside a cap you set.',
      largeTitle: false,
      showBack: false,
      padded: false,
      actions: [
        BkIconButton(
          icon: _syncing ? Icons.hourglass_top_rounded : Icons.refresh_rounded,
          tooltip: 'Check every bot now',
          color: Bk.textSecondary,
          onPressed: _syncing ? null : () => _sync(c),
        ),
        BkIconButton(
          icon: Icons.power_settings_new_rounded,
          tooltip: 'Stop every bot',
          destructive: true,
          onPressed: c.ready ? () => _killAll(c) : null,
        ),
      ],
      footer: BkButton.primary(
        label: 'Create a bot',
        icon: Icons.add_rounded,
        onPressed: c.ready ? _openCreate : null,
        disabledReason: 'Still loading your bots — one moment.',
      ),
      child: c.ready
          ? CockpitView(
              controller: c,
              filter: _filter,
              onFilter: (f) => setState(() => _filter = f),
              onOpenBot: _openBot,
              onCreate: _openCreate,
              onRefresh: () => _sync(c),
              error: _syncError,
              onDismissError: () => setState(() => _syncError = null),
            )
          : const _CockpitSkeleton(),
    );
  }
}

/// The cockpit's loading state: the real shape of what is coming, so the wait
/// reads as "nearly there" instead of "nothing happened". Still a static block
/// under Reduce Motion (the kit's skeleton handles that).
class _CockpitSkeleton extends StatelessWidget {
  const _CockpitSkeleton();

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, 0, BkSpace.page, BkSpace.xxl),
        children: const [
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BkSkeleton(width: 150, height: 11),
                BkSpace.gapMd,
                BkSkeleton(width: 210, height: 34),
                BkSpace.gapLg,
                BkSkeleton(height: 60, radius: BkRadius.md),
              ],
            ),
          ),
          BkSpace.gapLg,
          BkCard(padding: EdgeInsets.zero, child: _SkeletonTiles()),
          BkSectionHeader(title: 'Your bots'),
          BkCard(padding: EdgeInsets.zero, child: _SkeletonTiles()),
        ],
      );
}

/// `BkSkeleton.tiles()` as a const-constructible widget so the skeleton tree
/// above stays declarative.
class _SkeletonTiles extends StatelessWidget {
  const _SkeletonTiles();

  @override
  Widget build(BuildContext context) => BkSkeleton.tiles(count: 3);
}

/// A bot's DETAIL as its own page. Kept here (rather than inside DetailView) so
/// DetailView stays a plain body widget that the regression tests can pump
/// directly into a Scaffold.
class _BotDetailPage extends StatelessWidget {
  const _BotDetailPage({required this.controller, required this.botId});
  final BotsController controller;
  final String botId;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: controller,
        builder: (ctx, _) => DetailView(
          controller: controller,
          botId: botId,
          onBack: () => Navigator.of(ctx).maybePop(),
          onClonedTo: (id) {
            Navigator.of(ctx).pushReplacement(MaterialPageRoute<void>(
              builder: (_) => _BotDetailPage(controller: controller, botId: id),
            ));
          },
        ),
      );
}
