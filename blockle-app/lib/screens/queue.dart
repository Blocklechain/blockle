import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../services/chain.dart';
import '../services/open_url.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

/// Transaction queue — submitted BLOCK txs sit here with a live status until a
/// block includes them. Status comes from the explorer's /tx read (normalised
/// by Chain.tx): mined → confirmed · N; known but unmined → pending (in the
/// mempool); unknown → it was never accepted or was dropped, which is shown
/// honestly (after a short grace period for propagation) instead of spinning
/// as "pending" forever. Entries can be removed; the list auto-refreshes.
///
/// A second view, History, lists the address's on-chain transactions from the
/// explorer (`/address/<addr>` history: {txid, height, time, kind, net}). The
/// two views are the same content at different ages, so they sit behind one
/// segmented control rather than a tab bar.
class QueueScreen extends StatefulWidget {
  const QueueScreen({super.key});
  @override
  State<QueueScreen> createState() => _QueueScreenState();
}

/// Resolved queue status for one txid.
enum TxQueueStatus { pending, confirmed, notFound }

/// Pure decision used by the screen (and tests): what a queue row should say
/// given the explorer read for a tx submitted at [submittedMs].
///
/// `null` tx (unknown to the node) is "pending" only within the first
/// [graceMs] after submission (propagation / explorer lag); after that it is
/// reported as not found — the wallet never saw it enter the mempool, so it
/// will not confirm on its own.
TxQueueStatus resolveQueueStatus(Map<String, dynamic>? tx, int submittedMs, int nowMs,
    {int graceMs = 3 * 60 * 1000}) {
  if (tx == null) {
    return (nowMs - submittedMs) < graceMs ? TxQueueStatus.pending : TxQueueStatus.notFound;
  }
  final mined = tx['mined'] == true || tx['block_hash'] != null || tx['height'] != null;
  return mined ? TxQueueStatus.confirmed : TxQueueStatus.pending;
}

class _QueueScreenState extends State<QueueScreen> {
  final Map<String, TxQueueStatus> _status = {};
  final Map<String, int?> _confs = {};
  bool _refreshing = false;
  Timer? _timer;
  List<Map<String, dynamic>> _history = [];
  bool _historyLoading = true;
  String? _historyAddr;

  /// Which of the two views is showing. false = Queue, true = History.
  bool _showHistory = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _loadHistory();
    // Blocks land every minute or so; keep the status live while the screen
    // is open (the manual refresh button still works).
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final app = context.read<AppState>();
    final addr = app.store.address;
    _historyAddr = addr;
    final acct = await app.chain.account(addr);
    if (!mounted) return;
    setState(() {
      _history = ((acct?['txs'] as List?) ?? const [])
          .whereType<Map>()
          .map((m) => m.cast<String, dynamic>())
          .toList();
      _historyLoading = false;
    });
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    final app = context.read<AppState>();
    if (mounted) setState(() => _refreshing = true);
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final p in List<Map<String, dynamic>>.from(app.pending)) {
      final txid = p['txid'] as String;
      final t = await app.chain.tx(txid);
      final st = resolveQueueStatus(t, (p['time'] as num?)?.toInt() ?? now, now);
      _status[txid] = st;
      _confs[txid] = st == TxQueueStatus.confirmed ? (t?['confirmations'] as num?)?.toInt() : null;
    }
    if (!mounted) return;
    setState(() => _refreshing = false);
  }

  Future<void> _refreshBoth() async {
    await Future.wait([_refresh(), _loadHistory()]);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final pending = app.pending;
    final waiting = pending
        .where((p) => (_status[p['txid']] ?? TxQueueStatus.pending) ==
            TxQueueStatus.pending)
        .length;

    return BkScaffold(
      title: 'Transactions',
      subtitle: _showHistory
          ? 'Everything this address has done on-chain.'
          : 'What you have submitted and what is still waiting for a block.',
      actions: [
        BkIconButton(
          icon: Icons.refresh_rounded,
          tooltip: 'Refresh now',
          onPressed: _refreshing ? null : _refreshBoth,
        ),
      ],
      scrollable: true,
      onRefresh: _refreshBoth,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSegmented<bool>(
            value: _showHistory,
            onChanged: (v) => setState(() => _showHistory = v),
            segments: [
              BkSegment(
                value: false,
                label: waiting > 0 ? 'Waiting · $waiting' : 'Waiting',
              ),
              const BkSegment(value: true, label: 'History'),
            ],
          ),
          BkSpace.gapLg,
          if (_showHistory) _historyView() else _queueView(app, pending),
        ],
      ),
    );
  }

  // ---- queue ---------------------------------------------------------------

  Widget _queueView(AppState app, List<Map<String, dynamic>> pending) {
    if (pending.isEmpty) {
      return BkEmptyState(
        icon: Icons.schedule_rounded,
        headline: 'Nothing waiting',
        body: 'Transactions you submit from this wallet appear here until a '
            'block includes them — usually about ten minutes.',
        actionLabel: 'See your history',
        onAction: () => setState(() => _showHistory = true),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkNotice(
          tone: BkTone.info,
          icon: Icons.info_outline_rounded,
          message: 'A submitted transaction stays pending until a block '
              'includes it. Swipe an entry left to stop tracking it.',
        ),
        BkSpace.gapLg,
        for (final p in pending) _row(app, p),
      ],
    );
  }

  Widget _row(AppState app, Map<String, dynamic> p) {
    final txid = p['txid'] as String;
    final st = _status[txid] ?? TxQueueStatus.pending;
    final confN = _confs[txid];

    final (BkTone tone, String label) = switch (st) {
      TxQueueStatus.confirmed => (
          BkTone.good,
          confN != null ? 'Confirmed · $confN' : 'Confirmed'
        ),
      TxQueueStatus.notFound => (BkTone.bad, 'Not found'),
      TxQueueStatus.pending => (BkTone.warn, 'Pending'),
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: BkSpace.md),
      child: Dismissible(
        key: ValueKey('q:$txid'),
        direction: DismissDirection.endToStart,
        // Removing a pending entry means losing the only place this wallet
        // tracks it, so that one asks first. A settled entry just goes.
        confirmDismiss: (_) async {
          if (st != TxQueueStatus.pending) return true;
          return bkConfirmDestructive(
            context,
            title: 'Stop tracking this transaction?',
            message: 'It is still waiting for a block. Removing it only clears '
                'it from this list — the transaction itself is unaffected and '
                'will still confirm.',
            confirmLabel: 'Stop tracking',
            cancelLabel: 'Keep tracking',
          );
        },
        onDismissed: (_) => app.removePending(txid),
        background: DecoratedBox(
          decoration: BoxDecoration(
            color: Bk.statusBadWash,
            borderRadius: BkRadius.brLg,
            border: Border.all(color: Bk.statusBad),
          ),
          child: const Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: EdgeInsets.only(right: BkSpace.lg),
              child: Icon(Icons.delete_outline_rounded, color: Bk.statusBad),
            ),
          ),
        ),
        child: BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      p['kind']?.toString() ?? 'Transaction',
                      style: BkType.titleSm,
                    ),
                  ),
                  BkSpace.hMd,
                  BkBadge(
                    label: label,
                    tone: tone,
                    dot: st == TxQueueStatus.pending,
                  ),
                ],
              ),
              BkSpace.gapSm,
              _TxIdRow(txid: txid),
              if (st == TxQueueStatus.notFound) ...[
                BkSpace.gapMd,
                const BkNotice(
                  tone: BkTone.bad,
                  iconName: 'warning',
                  message: 'The node does not know this transaction — it never '
                      'entered the mempool, so nothing was sent. Your coins '
                      'were not spent and you can safely try again.',
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // ---- history -------------------------------------------------------------

  Widget _historyView() {
    if (_historyLoading) {
      return BkCard(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: SizedBox(
            width: double.infinity, child: BkSkeleton.tiles(count: 4)),
      );
    }
    if (_historyAddr == null || _historyAddr!.isEmpty) {
      return BkEmptyState(
        icon: Icons.account_balance_wallet_outlined,
        headline: 'No wallet address yet',
        body: 'Create or restore a wallet and its on-chain history will show '
            'up here.',
        actionLabel: 'Go back',
        onAction: () => Navigator.of(context).maybePop(),
      );
    }
    if (_history.isEmpty) {
      return BkEmptyState(
        icon: Icons.history_rounded,
        headline: 'No on-chain history yet',
        body: 'Nothing has arrived at or left this address. Once a transfer '
            'confirms it will be listed here.',
        actionLabel: 'Check again',
        onAction: _loadHistory,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [for (final t in _history) historyRow(t)],
    );
  }
}

/// A txid with the only two things anyone wants from one: copy it, or open it
/// in the explorer. Both ends are shown so it can be matched by eye, and both
/// actions are full 44pt targets.
class _TxIdRow extends StatelessWidget {
  const _TxIdRow({required this.txid});

  final String txid;

  @override
  Widget build(BuildContext context) {
    final short = txid.length > 20
        ? '${txid.substring(0, 10)}…${txid.substring(txid.length - 6)}'
        : txid;
    return Row(
      children: [
        Expanded(
          child: Text(
            short,
            style: BkType.mono.copyWith(color: Bk.textSecondary),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        BkIconButton(
          icon: Icons.copy_rounded,
          tooltip: 'Copy the transaction ID',
          color: Bk.textSecondary,
          onPressed: txid.isEmpty
              ? null
              : () {
                  Clipboard.setData(ClipboardData(text: txid));
                  bkSnack(context, 'Transaction ID copied',
                      tone: BkTone.good);
                },
        ),
        BkIconButton(
          icon: Icons.open_in_new_rounded,
          tooltip: 'View on the explorer',
          color: Bk.brandAlt,
          onPressed: txid.isEmpty
              ? null
              : () => openExternal('https://blockle.org/tx/$txid'),
        ),
      ],
    );
  }
}

/// Human label for an explorer history entry.
String historyKindLabel(Map<String, dynamic> t) {
  final net = (t['net'] as num?) ?? 0;
  final kind = (t['kind'] ?? '').toString();
  if (kind == 'coinbase') return 'Mined reward';
  if (kind == 'contract') return 'Contract / swap';
  return net >= 0 ? 'Received' : 'Sent';
}

/// Signed BLOCK amount for an explorer history entry, e.g. "+1.5 BLOCK".
String historyAmountLabel(Map<String, dynamic> t) {
  final net = (t['net'] as num?) ?? 0;
  final sign = net > 0 ? '+' : (net < 0 ? '−' : '');
  return '$sign${Chain.fmt(net.abs())} BLOCK';
}

String _historyWhen(Map<String, dynamic> t) {
  final secs = (t['time'] as num?)?.toInt();
  final h = t['height'];
  if (secs == null) return h != null ? 'block $h' : '';
  final d = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
  final diff = DateTime.now().difference(d);
  String ago;
  if (diff.inMinutes < 1) {
    ago = 'just now';
  } else if (diff.inHours < 1) {
    ago = '${diff.inMinutes} min ago';
  } else if (diff.inDays < 1) {
    ago = '${diff.inHours} h ago';
  } else {
    ago = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }
  return h != null ? '$ago · block $h' : ago;
}

/// One on-chain history row (explorer `/address/<addr>` history item).
///
/// BLOCK only — never a fiat equivalent, derived or otherwise.
Widget historyRow(Map<String, dynamic> t) {
  final txid = (t['txid'] ?? '').toString();
  final net = (t['net'] as num?) ?? 0;
  final inc = net > 0;
  return Padding(
    padding: const EdgeInsets.only(bottom: BkSpace.md),
    child: BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BkIconBadge(
                icon: inc
                    ? Icons.south_west_rounded
                    : Icons.north_east_rounded,
                color: inc ? Bk.statusGood : Bk.textSecondary,
                fill: inc ? Bk.statusGoodWash : Bk.bgRaised2,
              ),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(historyKindLabel(t), style: BkType.titleSm),
                    const SizedBox(height: BkSpace.xxs),
                    Text(_historyWhen(t), style: BkType.caption),
                  ],
                ),
              ),
              BkSpace.hMd,
              // No label: the row title above it already says Received /
              // Sent, and the sign + colour carry the direction.
              BkAmount(
                amount: Chain.fmt(net.abs()),
                symbol: 'BLOCK',
                chain: 'block',
                sign: net == 0 ? null : (inc ? 1 : -1),
                alignEnd: true,
              ),
            ],
          ),
          if (txid.isNotEmpty) ...[
            BkSpace.gapSm,
            const BkDivider(),
            BkSpace.gapSm,
            _TxIdRow(txid: txid),
          ],
        ],
      ),
    ),
  );
}
