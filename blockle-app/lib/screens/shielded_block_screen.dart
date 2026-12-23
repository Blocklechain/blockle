// shielded_block_screen.dart — the shielded-BLOCK ("z" / zblockpk…) surface.
//
// Shielded BLOCK is on-device, non-custodial, post-quantum (ML-KEM-768 + STARK)
// private value transfer. This screen shows:
//   • the receiving address (derived from the wallet seed — recoverable);
//   • the shielded balance (scanned from the node's /shielded/sync feed);
//   • send, which is GATED to Developer mode until the on-device devnet
//     roundtrip has validated it against a live node (never ship fund-moving
//     shielded crypto unverified).
//
// All crypto runs through MultichainController.shieldedBlockService() →
// ShieldedBlockService → the native engine; this screen is a thin client.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../state/multichain_controller.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

String _fmtBlock(int baseUnits) {
  final whole = baseUnits ~/ 100000000;
  final frac = baseUnits % 100000000;
  if (frac == 0) return '$whole';
  final s = frac.toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
  return '$whole.$s';
}

class ShieldedBlockScreen extends StatefulWidget {
  const ShieldedBlockScreen({super.key});
  @override
  State<ShieldedBlockScreen> createState() => _ShieldedBlockScreenState();
}

class _ShieldedBlockScreenState extends State<ShieldedBlockScreen> {
  bool _loading = true;
  String? _error;
  String? _address;
  int? _balance;
  int _noteCount = 0;
  String? _pendingMsg; // a queued one-tap send that's still shielding

  MultichainController get _ctl => context.read<MultichainController>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final addr = _ctl.shieldedBlockAddress();
    if (addr == null) {
      setState(() {
        _loading = false;
        _address = null;
        _error = 'Shielded BLOCK is unavailable on this wallet '
            '(unlock a seed-phrase wallet; single-key imports can’t derive it).';
      });
      return;
    }
    _address = addr;
    // Scan the feed for balance. The feed is empty until the node ships the
    // /shielded/sync endpoint, and unreachable offline — both are soft states,
    // not errors: the address above is still valid for receiving.
    try {
      final svc = _ctl.shieldedBlockService();
      final feed = await svc!.fetchFeed();
      final bal = await svc.scan(feed);
      // Auto-complete a queued one-tap private send if its shield has now
      // confirmed; otherwise surface that it's still shielding.
      String? pendingMsg;
      try {
        final res = await svc.resumePending(feed: feed);
        if (res != null && !res.isSent) {
          pendingMsg = 'Private send in progress — shielding (tx ${res.txid}). '
              'It sends automatically once confirmed.';
        } else if (res != null && res.isSent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Private send completed')),
          );
        }
      } catch (_) {/* a transient resume failure just leaves it queued */}
      if (!mounted) return;
      setState(() {
        _balance = bal.total;
        _noteCount = bal.notes.length;
        _pendingMsg = pendingMsg;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _balance = null; // feed not reachable yet
        _loading = false;
      });
    }
  }

  void _copy() {
    if (_address == null) return;
    Clipboard.setData(ClipboardData(text: _address!));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Shielded address copied')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Shielded BLOCK',
      subtitle: 'Private, post-quantum value transfer',
      scrollable: true,
      onRefresh: _load,
      child: _loading
          ? const Padding(
              padding: EdgeInsets.only(top: 48),
              child: Center(child: CircularProgressIndicator()))
          : _address == null
              ? BkEmptyState(
                  iconName: 'shield',
                  headline: 'Shielded BLOCK unavailable',
                  body: _error ?? '')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_pendingMsg != null) ...[
                      BkNotice(
                          tone: BkTone.info,
                          iconName: 'shield',
                          message: _pendingMsg!),
                      BkSpace.gapLg,
                    ],
                    _balanceCard(),
                    BkSpace.gapLg,
                    _receiveCard(),
                    BkSpace.gapLg,
                    _sendSection(),
                    BkSpace.gapLg,
                    _withdrawSection(),
                  ],
                ),
    );
  }

  Widget _balanceCard() {
    final b = _balance;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Shielded balance', style: TextStyle(fontSize: 13)),
          BkSpace.gapXs,
          Text(
            b == null ? '—' : '${_fmtBlock(b)} BLOCK',
            style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w700),
          ),
          BkSpace.gapXs,
          Text(
            b == null
                ? 'Balance feed not reachable yet (the node’s shielded sync '
                    'endpoint may not be live). Your address below still works.'
                : '$_noteCount shielded note${_noteCount == 1 ? '' : 's'}',
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _receiveCard() {
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSectionHeader(title: 'Receive'),
          const Text(
            'Share this shielded address to receive private BLOCK. It is derived '
            'from your seed phrase, so it is recoverable on any device.',
            style: TextStyle(fontSize: 13),
          ),
          BkSpace.gapMd,
          SelectableText(
            _address!,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Copy address',
            iconName: 'copy',
            onPressed: _copy,
          ),
        ],
      ),
    );
  }

  Widget _sendSection() {
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSectionHeader(title: 'Send'),
          const BkNotice(
            tone: BkTone.warn,
            iconName: 'shield',
            message:
                'Shielded transfers are private and irreversible. This send path '
                'is newly live — send a small amount first to confirm it arrives. '
                'Your balance appears once the node’s shielded feed is live.',
          ),
          BkSpace.gapMd,
          BkButton.primary(
            label: 'New shielded send',
            iconName: 'send',
            onPressed: () => _openSendSheet(),
          ),
        ],
      ),
    );
  }

  void _openSendSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _SendSheet(controller: _ctl, onSent: _load),
    );
  }

  Widget _withdrawSection() {
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSectionHeader(title: 'Convert to transparent'),
          const BkNotice(
            tone: BkTone.warn,
            iconName: 'shield',
            message:
                'Withdraw shielded BLOCK to a public block1… address. The amount '
                'and destination become PUBLIC on-chain — only the link to your '
                'other private notes stays hidden. Needs a confirmed shielded '
                'balance.',
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Convert to transparent',
            iconName: 'send',
            onPressed: () => _openWithdrawSheet(),
          ),
        ],
      ),
    );
  }

  void _openWithdrawSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _WithdrawSheet(controller: _ctl, onSent: _load),
    );
  }
}

/// A minimal shielded-send form (Developer/testnet only). Proving runs on the
/// main isolate for now — acceptable for a dev-gated path; the on-device perf
/// pass (isolate offload) is part of the pre-mainnet work.
class _SendSheet extends StatefulWidget {
  const _SendSheet({required this.controller, required this.onSent});
  final MultichainController controller;
  final VoidCallback onSent;
  @override
  State<_SendSheet> createState() => _SendSheetState();
}

class _SendSheetState extends State<_SendSheet> {
  final _to = TextEditingController();
  final _amount = TextEditingController();
  final _fee = TextEditingController(text: '0.001');
  bool _busy = false;
  bool _shielding = false;
  String? _error;
  String? _txid;

  int? _toBaseUnits(String s) {
    final v = double.tryParse(s.trim());
    if (v == null || v < 0) return null;
    return (v * 100000000).round();
  }

  Future<void> _submit() async {
    final to = _to.text.trim();
    final amount = _toBaseUnits(_amount.text);
    final fee = _toBaseUnits(_fee.text);
    if (!to.startsWith('zblockpk') || amount == null || fee == null) {
      setState(() => _error = 'Enter a zblockpk… address and valid amounts.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final svc = widget.controller.shieldedBlockService();
      if (svc == null) throw Exception('shielded BLOCK unavailable');
      final res =
          await svc.sendPrivate(recipient: to, amount: amount, fee: fee);
      if (!mounted) return;
      setState(() {
        _txid = res.txid;
        _shielding = !res.isSent;
        _busy = false;
      });
      widget.onSent();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BkSectionHeader(title: 'Send privately'),
          if (_txid != null) ...[
            BkNotice(
                tone: _shielding ? BkTone.info : BkTone.good,
                iconName: _shielding ? 'shield' : 'check',
                message: _shielding
                    ? 'Shielding your BLOCK (tx $_txid). Once it confirms '
                        '(~10 min), the private transfer sends automatically — '
                        'reopen this screen to check progress.'
                    : 'Sent privately. txid: $_txid'),
            BkSpace.gapMd,
            BkButton.primary(
                label: 'Done', onPressed: () => Navigator.pop(context)),
          ] else ...[
            BkField(
                label: 'To (zblockpk… address)',
                controller: _to,
                mono: true),
            BkSpace.gapMd,
            BkField(
                label: 'Amount (BLOCK)',
                controller: _amount,
                keyboardType: TextInputType.number),
            BkSpace.gapMd,
            BkField(
                label: 'Fee (BLOCK)',
                controller: _fee,
                keyboardType: TextInputType.number),
            if (_error != null) ...[
              BkSpace.gapMd,
              BkNotice(tone: BkTone.bad, iconName: 'warn', message: _error!),
            ],
            BkSpace.gapLg,
            BkButton.primary(
              label: _busy ? 'Sending…' : 'Send privately',
              loading: _busy,
              onPressed: _busy ? null : _submit,
            ),
          ],
        ],
      ),
    );
  }
}

/// Withdraw (unshield, z→t) shielded BLOCK to a public `block1…` address. The
/// destination defaults to the wallet's own transparent BLOCK address, so the
/// common case — "move my private BLOCK back to my public balance" — is one tap.
class _WithdrawSheet extends StatefulWidget {
  const _WithdrawSheet({required this.controller, required this.onSent});
  final MultichainController controller;
  final VoidCallback onSent;
  @override
  State<_WithdrawSheet> createState() => _WithdrawSheetState();
}

class _WithdrawSheetState extends State<_WithdrawSheet> {
  final _to = TextEditingController();
  final _amount = TextEditingController();
  final _fee = TextEditingController(text: '0.001');
  bool _busy = false;
  bool _confirming = false;
  String? _error;
  String? _txid;

  @override
  void initState() {
    super.initState();
    // Prefill the destination with the wallet's own transparent BLOCK address.
    widget.controller.addressFor('block').then((acct) {
      if (!mounted || acct == null) return;
      if (_to.text.trim().isEmpty) _to.text = acct.address;
    });
  }

  int? _toBaseUnits(String s) {
    final v = double.tryParse(s.trim());
    if (v == null || v < 0) return null;
    return (v * 100000000).round();
  }

  Future<void> _submit() async {
    final to = _to.text.trim();
    final amount = _toBaseUnits(_amount.text);
    final fee = _toBaseUnits(_fee.text);
    if (!to.startsWith('block1') || amount == null || amount <= 0 || fee == null) {
      setState(() => _error = 'Enter a block1… address and valid amounts.');
      return;
    }
    // First press: show the "becomes public" confirmation. Second press: send.
    if (!_confirming) {
      setState(() {
        _confirming = true;
        _error = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final svc = widget.controller.shieldedBlockService();
      if (svc == null) throw Exception('shielded BLOCK unavailable');
      final txid =
          await svc.unshieldTo(recipient: to, amount: amount, fee: fee);
      if (!mounted) return;
      setState(() {
        _txid = txid;
        _busy = false;
      });
      widget.onSent();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _busy = false;
        _confirming = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BkSectionHeader(title: 'Convert to transparent'),
          if (_txid != null) ...[
            BkNotice(
                tone: BkTone.good,
                iconName: 'check',
                message: 'Withdrawal submitted. txid: $_txid\n\n'
                    'It becomes spendable public BLOCK once it confirms (~10 min).'),
            BkSpace.gapMd,
            BkButton.primary(
                label: 'Done', onPressed: () => Navigator.pop(context)),
          ] else ...[
            const Text(
              'Withdraw private BLOCK to a public address. The amount and '
              'destination will be visible on-chain.',
              style: TextStyle(fontSize: 13),
            ),
            BkSpace.gapMd,
            BkField(
                label: 'To (block1… address)', controller: _to, mono: true),
            BkSpace.gapMd,
            BkField(
                label: 'Amount (BLOCK)',
                controller: _amount,
                keyboardType: TextInputType.number),
            BkSpace.gapMd,
            BkField(
                label: 'Fee (BLOCK)',
                controller: _fee,
                keyboardType: TextInputType.number),
            if (_confirming) ...[
              BkSpace.gapMd,
              const BkNotice(
                tone: BkTone.warn,
                iconName: 'warn',
                message:
                    'This leaves the shielded pool: the amount and destination '
                    'become PUBLIC on-chain and the withdrawal is irreversible. '
                    'Press again to confirm.',
              ),
            ],
            if (_error != null) ...[
              BkSpace.gapMd,
              BkNotice(tone: BkTone.bad, iconName: 'warn', message: _error!),
            ],
            BkSpace.gapLg,
            BkButton.primary(
              label: _busy
                  ? 'Withdrawing…'
                  : (_confirming ? 'Confirm withdrawal' : 'Review withdrawal'),
              loading: _busy,
              onPressed: _busy ? null : _submit,
            ),
          ],
        ],
      ),
    );
  }
}
