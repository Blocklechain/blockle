// drip_screen.dart — BLOCKLE DRIP: claim free BLOCK every 24 hours from the
// funded giveaway wallet. The server meters claims (per account AND per
// address) and sends REAL on-chain BLOCK; this screen just shows the pool,
// today's reward, the countdown, and fires the claim to YOUR block1… address.
//
// Presentation is built on the shared kit (lib/ui/*). BLOCK amounts are shown
// in BLOCK only — there is no fiat figure anywhere on this surface.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../services/open_url.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'account_auth_screen.dart';

const String _kDripBase = 'https://blockle.org';

class DripScreen extends StatefulWidget {
  const DripScreen({super.key});
  @override
  State<DripScreen> createState() => _DripScreenState();
}

class _DripScreenState extends State<DripScreen> {
  Map<String, dynamic>? _state;
  String? _myAddress;
  String? _error;
  String? _lastTxid;
  double? _lastAmount;
  bool _busy = false;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _refresh();
    // 1s tick only re-renders the countdown; no network.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _nextClaimAt > 0) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  int get _nextClaimAt => ((_state?['nextClaimAt'] as num?) ?? 0).toInt();

  Future<void> _refresh() async {
    final mc = context.read<MultichainController>();
    try {
      final acct = await mc.addressFor('block');
      if (mounted) setState(() => _myAddress = acct?.address);
    } catch (_) {}
    try {
      final token = mc.agent.acctToken;
      final r = await http.get(
        Uri.parse('$_kDripBase/account/api/drip/state'),
        headers: token != null ? {'authorization': 'Bearer $token'} : const {},
      ).timeout(const Duration(seconds: 10));
      if (r.statusCode == 200 && mounted) {
        setState(() {
          _state = (jsonDecode(r.body) as Map).cast<String, dynamic>();
          _error = null;
        });
      }
    } catch (_) {
      if (mounted && _state == null) {
        setState(() => _error = 'Could not reach the drip server — check your connection.');
      }
    }
  }

  Future<void> _claim() async {
    final mc = context.read<MultichainController>();
    if (mc.agent.acctToken == null) {
      final ok = await requireAccount(context,
          reason: 'The daily drip is one claim per Blockle account — sign in (free) '
              'so your 24-hour timer can be tracked.');
      if (!ok || !mounted) return;
    }
    final to = _myAddress;
    if (to == null || to.isEmpty) {
      setState(() => _error = 'No BLOCK address in this wallet yet.');
      return;
    }
    setState(() { _busy = true; _error = null; _lastTxid = null; });
    try {
      final token = mc.agent.acctToken;
      final r = await http.post(
        Uri.parse('$_kDripBase/account/api/drip/claim'),
        headers: {
          'content-type': 'application/json',
          if (token != null) 'authorization': 'Bearer $token',
        },
        body: jsonEncode({'address': to}),
      ).timeout(const Duration(seconds: 25));
      final j = (jsonDecode(r.body) as Map).cast<String, dynamic>();
      if (r.statusCode == 200 && j['ok'] == true) {
        setState(() {
          _lastTxid = j['txid'] as String?;
          _lastAmount = (j['amount'] as num?)?.toDouble();
        });
      } else {
        setState(() => _error = (j['error'] as String?) ?? 'Claim failed.');
      }
    } catch (e) {
      setState(() => _error = 'Claim failed: $e');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        unawaited(_refresh());
      }
    }
  }

  String _fmtBlock(num? v) {
    if (v == null) return '—';
    final d = v.toDouble();
    if (d == d.roundToDouble()) return d.toInt().toString();
    return d.toStringAsFixed(d < 0.01 ? 8 : 2).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  }

  String _countdown() {
    final left = _nextClaimAt - DateTime.now().millisecondsSinceEpoch;
    if (left <= 0) return '';
    final h = left ~/ 3600000, m = (left % 3600000) ~/ 60000, s = (left % 60000) ~/ 1000;
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _shortAddr(String a) => a.length > 22
      ? '${a.substring(0, 14)}…${a.substring(a.length - 6)}'
      : a;

  @override
  Widget build(BuildContext context) {
    final st = _state;
    final reward = (st?['reward'] as num?)?.toDouble();
    final remaining = (st?['remaining'] as num?)?.toDouble();
    final claimed = (st?['totalClaimed'] as num?)?.toDouble() ?? 0;
    final supply = (st?['supply'] as num?)?.toDouble() ?? 50000;
    final yourTotal = (st?['yourTotal'] as num?)?.toDouble();
    final active = st?['active'] == true;
    final waiting = _nextClaimAt > DateTime.now().millisecondsSinceEpoch;
    final poolEmpty = (remaining ?? 1) <= 0;
    final blocked = _busy || waiting || st == null || !active || poolEmpty;

    return BkScaffold(
      title: 'Daily drip',
      subtitle: 'Free BLOCK every 24 hours, sent on-chain to your own address.',
      scrollable: true,
      onRefresh: _refresh,
      footer: BkButton.primary(
        label: _busy
            ? 'Claiming…'
            : waiting
                ? 'Claimed — come back tomorrow'
                : poolEmpty
                    ? 'The pool is fully distributed'
                    : (!active && st != null)
                        ? 'The drip is paused'
                        : 'Claim ${_fmtBlock(reward)} BLOCK',
        loading: _busy,
        onPressed: blocked ? null : _claim,
        disabledReason: waiting
            ? 'You have already claimed today. The timer above shows when the next claim opens.'
            : poolEmpty
                ? 'Every BLOCK in the drip pool has been claimed.'
                : st == null
                    ? 'Still loading the drip pool.'
                    : 'The drip is paused right now — try again later.',
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: 'The drip could not be reached',
              fix: _error,
              onRetry: _refresh,
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          if (st == null)
            const BkCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkSkeleton(width: 120, height: 12),
                  SizedBox(height: BkSpace.md),
                  BkSkeleton(width: 190, height: 38),
                  SizedBox(height: BkSpace.lg),
                  BkSkeleton(height: 12),
                ],
              ),
            )
          else
            BkCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkAmount(
                    amount: _fmtBlock(reward),
                    symbol: 'BLOCK',
                    chain: 'block',
                    size: BkAmountSize.hero,
                    label: "Today's drip, per wallet",
                  ),
                  BkSpace.gapMd,
                  Text(
                    'The drip halves as the ${_fmtBlock(supply)}-BLOCK pool is '
                    'claimed, so early claims are the largest.',
                    style: BkType.bodySm,
                  ),
                ],
              ),
            ),
          if (waiting) ...[
            BkSpace.gapLg,
            BkCard(
              tone: BkCardTone.nested,
              child: Row(
                children: [
                  const BkIconBadge(icon: Icons.schedule_rounded),
                  BkSpace.hMd,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Next claim in', style: BkType.labelSm),
                        const SizedBox(height: BkSpace.xxs),
                        Text(_countdown(), style: BkType.amountTitle),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const BkSectionHeader(
            title: 'The pool',
            subtitle: 'Real BLOCK, held by the drip wallet.',
          ),
          BkCard(
            child: Column(
              children: [
                BkKeyValue(
                  label: 'Left in the pool',
                  value: st == null
                      ? const BkSkeleton(width: 90, height: 14)
                      : BkAmount(
                          amount: _fmtBlock(remaining),
                          symbol: 'BLOCK',
                          chain: 'block',
                          alignEnd: true,
                        ),
                ),
                const BkDivider(),
                BkKeyValue(
                  label: 'Claimed so far',
                  value: st == null
                      ? const BkSkeleton(width: 90, height: 14)
                      : BkAmount(
                          amount: _fmtBlock(claimed),
                          symbol: 'BLOCK',
                          chain: 'block',
                          alignEnd: true,
                        ),
                ),
                const BkDivider(),
                BkKeyValue(
                  label: "You've collected",
                  hint: yourTotal == null ? 'Sign in to track your claims' : null,
                  value: yourTotal == null
                      ? const Text('Not signed in', style: BkType.bodySm)
                      : BkAmount(
                          amount: _fmtBlock(yourTotal),
                          symbol: 'BLOCK',
                          chain: 'block',
                          alignEnd: true,
                        ),
                ),
                BkSpace.gapMd,
                _PoolProgress(claimed: claimed, supply: supply),
              ],
            ),
          ),
          if (_myAddress != null) ...[
            BkSpace.gapLg,
            BkKeyValue(
              label: 'Pays out to',
              text: _shortAddr(_myAddress!),
              mono: true,
              hint: 'Your BLOCK address in this wallet',
            ),
          ],
          if (_lastTxid != null) ...[
            BkSpace.gapLg,
            BkNotice(
              message: 'Sent ${_fmtBlock(_lastAmount)} BLOCK. It appears in your '
                  'wallet once the next block confirms.',
              tone: BkTone.good,
              icon: Icons.check_circle_outline_rounded,
              actionLabel: 'View on explorer',
              onAction: () => openExternal('https://blockle.org/tx/$_lastTxid'),
            ),
          ],
          BkSpace.gapXl,
          const Text(
            'One claim per Blockle account and per address every 24 hours. Claims '
            'are real on-chain transfers from the drip wallet and halve as the pool '
            'depletes: 1 BLOCK/day for the first 25,000, then 0.5, 0.25, and so on.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }
}

/// How far through the halving ladder the pool is. The kit has no progress
/// component, so this is a hairline-thin bar built only from `Bk` roles and
/// `BkSpace` / `BkRadius` tokens.
class _PoolProgress extends StatelessWidget {
  const _PoolProgress({required this.claimed, required this.supply});
  final double claimed;
  final double supply;

  @override
  Widget build(BuildContext context) {
    final pct = supply > 0 ? (claimed / supply).clamp(0.0, 1.0) : 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BkRadius.brSm,
          child: LinearProgressIndicator(
            value: pct,
            minHeight: BkSpace.sm,
            backgroundColor: Bk.bgRaised3,
            valueColor: const AlwaysStoppedAnimation(Bk.brand),
          ),
        ),
        const SizedBox(height: BkSpace.sm),
        Text(
          '${(pct * 100).toStringAsFixed(1)}% of the pool claimed · '
          'the drip halves at 25,000 / 37,500 / 43,750…',
          style: BkType.caption,
        ),
      ],
    );
  }
}
