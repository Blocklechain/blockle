// activity_view.dart — the ACTIVITY surface (docs/design/wallet "ACTIVITY").
// The aggregated cross-chain feed from activity(), showing the security-decoder
// labels (the same decode as the pre-sign preview) and flagged counterparties
// inline. Honest "no history source for this chain" notices — never a fake
// empty feed, never an invented timestamp or amount. Read-only.
//
// Built entirely on the shared kit (lib/ui) — see lib/ui/README.md.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../multichain/activity.dart' as act;
import '../../multichain/chains/chain_adapter.dart' show formatUnits;
import '../../services/open_url.dart';
import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import 'wallet_widgets.dart';

class ActivityView extends StatefulWidget {
  const ActivityView({super.key});
  @override
  State<ActivityView> createState() => _ActivityViewState();
}

class _ActivityViewState extends State<ActivityView> {
  late Future<act.ActivityResult> _future;

  @override
  void initState() {
    super.initState();
    _future = context.read<WalletController>().loadActivity();
  }

  void _reload() => setState(() {
        _future = context.read<WalletController>().loadActivity();
      });

  @override
  Widget build(BuildContext context) {
    return BkPullToRefresh(
      onRefresh: () async => _reload(),
      child: FutureBuilder<act.ActivityResult>(
        future: _future,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return _loading();
          if (snap.hasError) return _errorState('${snap.error}');
          final res = snap.data;
          final items = res?.items ?? const <Map<String, dynamic>>[];
          final notes = res?.notes ?? const <Map<String, dynamic>>[];
          return BkFadeIn(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
              children: [
                if (items.isEmpty)
                  _emptyState(notes.isNotEmpty)
                else ...[
                  BkSectionHeader(
                    title: 'Recent activity',
                    subtitle:
                        '${items.length} across every chain · tap one to open it in the explorer',
                    padding: const EdgeInsets.only(bottom: BkSpace.sm),
                  ),
                  BkCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: [
                        for (var i = 0; i < items.length; i++) ...[
                          if (i > 0) const BkDivider(indent: BkSpace.lg),
                          _row(items[i]),
                        ],
                      ],
                    ),
                  ),
                ],
                if (notes.isNotEmpty) ...[
                  const BkSectionHeader(
                    title: 'Chains without a history source',
                    subtitle:
                        'These are not empty — the wallet simply has nothing to read them with yet.',
                  ),
                  for (final n in notes) ...[
                    BkNotice(
                      message: _noteText(n),
                      tone: BkTone.info,
                      icon: Icons.cloud_off_rounded,
                    ),
                    BkSpace.gapSm,
                  ],
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  // ---- one entry -----------------------------------------------------------

  Widget _row(Map<String, dynamic> a) {
    final wc = context.read<WalletController>();
    final kind = '${a['kind']}';
    final direction = '${a['direction']}';
    final flagged = a['flagged'] == true;
    final status = '${a['status'] ?? 'confirmed'}';
    final pending = status.toLowerCase() != 'confirmed';
    final counterparty = a['counterparty'];
    final txid = '${a['txid'] ?? ''}';
    final explorer = a['explorerUrl']?.toString();
    final summary =
        a['summary'] == null ? _fallbackLead(kind, direction) : '${a['summary']}';
    final amt = _amountOf(a);

    final when = walletRelativeTime(a['ts'] as num?);
    final subtitle = [
      wc.chainLabel('${a['chain']}'),
      if (when.isNotEmpty) when,
      if (counterparty != null) shortAddr('$counterparty'),
    ].join(' · ');

    return BkTile(
      leading: BkIconBadge(
        icon: _iconFor(kind, direction),
        color: flagged
            ? Bk.statusBad
            : (direction == 'in' ? Bk.statusGood : Bk.textSecondary),
        fill: flagged ? Bk.statusBadWash : Bk.bgRaised2,
      ),
      title: summary,
      subtitle: subtitle,
      chevron: false,
      trailing: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (amt != null)
            BkAmount(
              amount: amt.text,
              symbol: amt.symbol,
              chain: '${a['chain']}',
              sign: amt.sign,
              alignEnd: true,
              showTicker: amt.symbol.isNotEmpty,
            ),
          if (flagged) ...[
            const SizedBox(height: BkSpace.xs),
            const BkBadge(
              label: 'Flagged',
              tone: BkTone.bad,
              icon: Icons.warning_amber_rounded,
            ),
          ] else if (pending) ...[
            const SizedBox(height: BkSpace.xs),
            BkBadge(label: _statusWord(status), tone: BkTone.warn, dot: true),
          ],
        ],
      ),
      onTap: () => _open(explorer, txid),
      onLongPress: txid.isEmpty ? null : () => _copyId(txid),
    );
  }

  void _open(String? explorer, String txid) {
    if (explorer != null && explorer.isNotEmpty) {
      openExternal(explorer);
      return;
    }
    if (txid.isNotEmpty) {
      _copyId(txid);
      return;
    }
    bkSnack(context, 'Nothing more to show for this entry',
        fix: 'It arrived without a transaction id.');
  }

  void _copyId(String txid) {
    Clipboard.setData(ClipboardData(text: txid));
    bkSnack(context, 'Transaction ID copied', tone: BkTone.good);
  }

  // ---- states --------------------------------------------------------------

  Widget _emptyState(bool hasNotes) => BkCard(
        padding: EdgeInsets.zero,
        child: BkEmptyState(
          icon: Icons.history_rounded,
          headline: hasNotes ? 'Nothing to show yet' : 'No activity yet',
          body: hasNotes
              ? 'No chain in this wallet has a history source wired up, so '
                  'there is nothing to read. This is not a claim that your '
                  'accounts are empty — see the note below.'
              : 'Transfers, swaps and approvals appear here as soon as they '
                  'happen, newest first.',
          actionLabel: 'Check again',
          onAction: _reload,
        ),
      );

  Widget _loading() => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
        children: [
          const BkSectionHeader(
            title: 'Recent activity',
            subtitle: 'Reading every chain…',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 5)),
        ],
      );

  Widget _errorState(String detail) => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
        children: [
          BkErrorBanner(
            message: "Couldn't load your activity",
            fix: 'Check your connection, then try again. Nothing is wrong with '
                'your accounts — this screen only reads history.',
            detail: detail,
            onRetry: () async => _reload(),
          ),
        ],
      );

  // ---- presentation helpers ------------------------------------------------

  /// Human-readable amount for an entry, or null when the feed gave none.
  /// Base units are converted with the asset's own decimals — the raw base
  /// integer is never shown, because 1000000 USDC and 1 USDC look identical.
  _ActAmount? _amountOf(Map<String, dynamic> a) {
    final base = a['amountBase'];
    if (base == null) return null;
    final asset = (a['asset'] is Map)
        ? (a['asset'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final decimals = (asset['decimals'] as num?)?.toInt();
    final symbol = '${asset['symbol'] ?? ''}';
    var text = '$base';
    if (decimals != null) {
      try {
        text = walletFormatAmount(formatUnits('$base', decimals));
      } catch (_) {
        text = walletFormatAmount('$base');
      }
    } else {
      text = walletFormatAmount(text);
    }
    final dir = '${a['direction']}';
    return _ActAmount(
      text: text,
      symbol: symbol,
      sign: dir == 'in' ? 1 : (dir == 'out' ? -1 : null),
    );
  }

  static String _noteText(Map<String, dynamic> n) {
    final note = '${n['note'] ?? ''}'.trim();
    if (note.isNotEmpty) return note;
    return 'No history source for ${n['chain'] ?? 'this chain'} yet.';
  }

  static String _statusWord(String status) {
    final s = status.toLowerCase();
    if (s == 'pending' || s == 'unconfirmed') return 'Pending';
    if (s == 'failed' || s == 'error') return 'Failed';
    return status.isEmpty
        ? 'Pending'
        : status[0].toUpperCase() + status.substring(1);
  }

  static String _fallbackLead(String kind, String direction) {
    switch (kind) {
      case 'approval':
        return 'Gave a contract spending permission';
      case 'token-transfer':
        return direction == 'in' ? 'Received tokens' : 'Sent tokens';
      case 'transfer':
        return direction == 'in' ? 'Received' : 'Sent';
      case 'nft':
        return 'NFT transfer';
      default:
        return 'Interacted with a contract';
    }
  }

  static IconData _iconFor(String kind, String direction) {
    if (kind == 'approval') return Icons.verified_user_outlined;
    if (kind == 'contract') return Icons.code_rounded;
    if (kind == 'nft') return Icons.image_outlined;
    if (direction == 'in') return Icons.south_west_rounded;
    if (direction == 'out') return Icons.north_east_rounded;
    return Icons.swap_horiz_rounded;
  }
}

/// A feed entry's amount, already formatted for display.
class _ActAmount {
  const _ActAmount({required this.text, required this.symbol, this.sign});
  final String text;
  final String symbol;
  final int? sign;
}
