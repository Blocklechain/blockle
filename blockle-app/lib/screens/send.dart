// send.dart — the BLOCK / BLOCK-20 send surface.
//
// Highest-stakes screen in the wallet, so the layout is ordered the way a
// person checks a payment: WHO it goes to, HOW MUCH, what the NETWORK FEE is,
// and what the TOTAL leaving the wallet comes to. Every number carries a label
// and tabular figures, and the address is shown with both ends readable so it
// can be verified character by character before anything is signed.
//
// The primary action is "Review send" — it opens the shared pre-sign security
// gate (reviewSend). Nothing is built, signed or broadcast from the footer tap
// itself, so the easiest tap on the screen is never the irreversible one.
//
// PRESENTATION ONLY: the signing path, the amount→base-units conversion, the
// fee strings and the gate call are untouched. The summary rows below only
// re-display values this screen already computes. BLOCK amounts never show a
// fiat value (BkAmount enforces that structurally).

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../services/open_url.dart';
import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'queue.dart';
import 'wallet/send_gate.dart';

class SendScreen extends StatefulWidget {
  /// When [token] is non-null it is a BLOCK-20 token send:
  /// {contract, decimals, symbol}. Null => native BLOCK.
  final Map<String, dynamic>? token;
  const SendScreen({super.key, this.token});
  @override
  State<SendScreen> createState() => _SendScreenState();
}

class _SendScreenState extends State<SendScreen> {
  final _to = TextEditingController();
  final _amt = TextEditingController();
  final _fee = TextEditingController(text: '0.001'); // native BLOCK network fee
  final _gasLimit = TextEditingController(text: '200000'); // token gas
  final _gasPrice = TextEditingController(text: '10');
  bool _busy = false;
  String? _error;
  String? _ok;

  // Presentation state: validation messages land on the field they belong to,
  // and a cancelled gate is a notice (nothing went wrong), not an error.
  String? _toError;
  String? _amtError;
  bool _cancelled = false;
  bool _feeOpen = false;

  // Privacy filter (native BLOCK only). Transparent is the ordinary public
  // send; Private routes through BLOCK's native post-quantum shielded pool so
  // the amount is hidden on-chain. The shielded pool, its STARK circuits and
  // in-consensus verification already exist; the on-device prover
  // (blockle-shielded-ffi) that this build needs to BROADCAST a shielded send
  // is still being wired (docs/shielded-block.md Phase 1), so Private is a real,
  // selectable option that explains + validates a shielded address but gates
  // the send honestly rather than faking it.
  bool _shielded = false;
  bool _shieldPending = false; // the private send shielded + is queued to auto-fire

  static const _coin = 100000000;

  /// A shielded address — an ML-KEM-768 encapsulation key (see `blockle
  /// zaddress`). Used only to validate the recipient field in Private mode.
  static const _zaddrPrefix = 'zblockpk';

  bool get _isShieldedAddr {
    final to = _to.text.trim();
    // 1184-byte ML-KEM-768 key = 2368 hex chars after the prefix.
    return to.startsWith(_zaddrPrefix) &&
        to.length == _zaddrPrefix.length + 1184 * 2 &&
        RegExp(r'^[0-9a-fA-F]+$').hasMatch(to.substring(_zaddrPrefix.length));
  }

  bool get _isToken => widget.token != null;
  int get _decimals => _isToken ? (widget.token!['decimals'] as int? ?? 0) : 8;
  String get _symbol => _isToken ? (widget.token!['symbol'] as String? ?? 'TOKEN') : 'BLOCK';
  String get _contract => (widget.token!['contract'] ?? widget.token!['address'] ?? '').toString().toLowerCase();

  @override
  void initState() {
    super.initState();
    // Keep the summary and the footer button in step with what is typed.
    _to.addListener(_onEdit);
    _amt.addListener(_onEdit);
    _fee.addListener(_onEdit);
    _gasLimit.addListener(_onEdit);
    _gasPrice.addListener(_onEdit);
  }

  @override
  void dispose() {
    _to.dispose();
    _amt.dispose();
    _fee.dispose();
    _gasLimit.dispose();
    _gasPrice.dispose();
    super.dispose();
  }

  void _onEdit() {
    if (mounted) setState(() {});
  }

  // Exact decimal string -> base units (no float rounding; safe for big amounts).
  String _toBase(String decStr, int decimals) {
    var s = decStr.trim().replaceAll(',', '');
    if (s.isEmpty || s == '.' || !RegExp(r'^\d*(\.\d*)?$').hasMatch(s)) return '0';
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? '0' : parts[0];
    var frac = parts.length > 1 ? parts[1] : '';
    frac = (frac + '00000000000000000000').substring(0, decimals);
    final bi = BigInt.parse(whole) * BigInt.from(10).pow(decimals) +
        BigInt.parse(frac.isEmpty ? '0' : frac);
    return bi.toString();
  }

  // ---- display-only reads of the values the signer already uses -------------

  double get _amount => double.tryParse(_amt.text.trim().replaceAll(',', '')) ?? 0;

  int get _gasLimitValue {
    final v = int.tryParse(_gasLimit.text.trim()) ?? 200000;
    return v < 1 ? 200000 : v;
  }

  int get _gasPriceValue {
    final v = int.tryParse(_gasPrice.text.trim()) ?? 10;
    return v < 1 ? 10 : v;
  }

  /// The network fee, in BLOCK, exactly as it will be submitted: a token send
  /// pays gas limit x gas price (in base units); a native send pays the fee
  /// field directly.
  double get _feeBlock => _isToken
      ? (_gasLimitValue * _gasPriceValue) / _coin
      : (double.tryParse(_fee.text.trim()) ?? 0.001);

  bool get _ready => _to.text.trim().isNotEmpty && _amount > 0 && !_busy;

  Future<void> _send() async {
    if (_shielded) {
      await _sendPrivate();
      return;
    }
    final app = context.read<AppState>();
    final to = _to.text.trim();
    final amt = double.tryParse(_amt.text.trim().replaceAll(',', ''));
    setState(() {
      _toError = null;
      _amtError = null;
      _cancelled = false;
    });
    if (!to.startsWith('block1')) {
      BkHaptics.failure();
      setState(() => _toError =
          'Blockle addresses start with "block1". Check the address you were given.');
      return;
    }
    if (amt == null || amt <= 0) {
      BkHaptics.failure();
      setState(() =>
          _amtError = 'Enter how much $_symbol to send, for example 1.5.');
      return;
    }
    if (!app.store.isUnlocked) {
      BkHaptics.failure();
      setState(() => _error = 'Wallet is locked');
      return;
    }

    final amountBase = _toBase(_amt.text.trim(), _decimals);
    int gasLimit = int.tryParse(_gasLimit.text.trim()) ?? 200000;
    int gasPrice = int.tryParse(_gasPrice.text.trim()) ?? 10;
    if (gasLimit < 1) gasLimit = 200000;
    if (gasPrice < 1) gasPrice = 10;
    final feeStr = _isToken
        ? (BigInt.from(gasLimit) * BigInt.from(gasPrice)).toString()
        : (((double.tryParse(_fee.text.trim()) ?? 0.001) * _coin).round()).toString();

    // SECURITY GATE: every send clears inspect + the shared confirm sheet first.
    final approved = await reviewSend(
      context,
      chain: 'block',
      to: to,
      amount: amountBase,
      fee: feeStr,
      asset: _isToken
          ? {'chain': 'block', 'kind': 'block20', 'symbol': _symbol, 'decimals': _decimals, 'address': _contract}
          : const {'chain': 'block', 'kind': 'native', 'symbol': 'BLOCK', 'decimals': 8},
      title: 'Review send',
      previewHeader: 'Send $_symbol',
      resolvedAddress: shortSendAddr(to),
    );
    if (!mounted) return;
    if (!approved) {
      setState(() => _cancelled = true);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _ok = null;
    });
    try {
      final addr = app.store.address!;
      final u = await app.chain.utxos(addr);
      final utxos = (u?['utxos'] as List?) ?? [];
      if (utxos.isEmpty) {
        throw Exception(_isToken
            ? 'need a little BLOCK for gas — balance may be unconfirmed'
            : 'no spendable UTXOs — balance may be unconfirmed');
      }
      final built = _isToken
          ? await app.store.buildTokenTransfer(
              jsonEncode(utxos), _contract, to, amountBase, gasLimit.toString(), gasPrice.toString())
          : await app.store.buildTransfer(
              jsonEncode(utxos), to, amountBase, feeStr);
      final raw = built['raw'] as String?;
      if (raw == null) throw Exception('could not build transaction');
      final res = await app.chain.submit(raw);
      final txid = (res is Map ? (res['txid'] ?? built['txid']) : built['txid']).toString();
      await app.addPending(txid, _isToken ? 'Send $_symbol' : 'Send');
      BkHaptics.success();
      setState(() {
        _busy = false;
        _ok = txid;
      });
    } catch (e) {
      BkHaptics.failure();
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  /// One-tap PRIVATE send (Privacy = Private). Routes through the shielded-BLOCK
  /// service: if we already hold a confirmed shielded note it transfers at once;
  /// otherwise it shields transparent BLOCK and queues the private transfer to
  /// fire automatically once the shield confirms (~10 min). The Shielded screen
  /// (or reopening this send) resumes a queued transfer.
  Future<void> _sendPrivate() async {
    final app = context.read<AppState>();
    final to = _to.text.trim();
    final amt = double.tryParse(_amt.text.trim().replaceAll(',', ''));
    setState(() {
      _toError = null;
      _amtError = null;
      _cancelled = false;
    });
    final toShielded = _isShieldedAddr;
    final toPublic = !toShielded && to.startsWith('block1');
    if (!toShielded && !toPublic) {
      BkHaptics.failure();
      setState(() => _toError =
          'Enter a shielded address ("zblockpk…") for a fully private send, or a '
          '"block1…" address to withdraw from the shielded pool.');
      return;
    }
    if (amt == null || amt <= 0) {
      BkHaptics.failure();
      setState(() => _amtError = 'Enter how much BLOCK to send, for example 1.5.');
      return;
    }
    if (!app.store.isUnlocked) {
      BkHaptics.failure();
      setState(() => _error = 'Wallet is locked');
      return;
    }

    final amountBase = _toBase(_amt.text.trim(), 8);
    final feeBase =
        (((double.tryParse(_fee.text.trim()) ?? 0.001) * _coin).round());

    // SECURITY GATE: the shared confirm sheet, same as a transparent send.
    final approved = await reviewSend(
      context,
      chain: 'block',
      to: to,
      amount: amountBase,
      fee: feeBase.toString(),
      asset: const {
        'chain': 'block',
        'kind': 'shielded',
        'symbol': 'BLOCK',
        'decimals': 8,
      },
      title: toPublic ? 'Review withdrawal' : 'Review private send',
      previewHeader: toPublic
          ? 'Withdraw BLOCK to a public address'
          : 'Send BLOCK privately',
      resolvedAddress: toPublic
          ? shortSendAddr(to)
          : '${to.substring(0, _zaddrPrefix.length + 10)}…',
    );
    if (!mounted) return;
    if (!approved) {
      setState(() => _cancelled = true);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _ok = null;
    });
    try {
      final svc = context.read<MultichainController>().shieldedBlockService();
      if (svc == null) {
        throw Exception('shielded BLOCK is unavailable — unlock a seed-phrase '
            'wallet (single-key imports can’t derive it)');
      }
      if (toPublic) {
        // UNSHIELD (z→t): withdraw to a public address from the shielded balance.
        final txid = await svc.unshieldTo(
          recipient: to,
          amount: int.parse(amountBase),
          fee: feeBase,
        );
        if (!mounted) return;
        await app.addPending(txid, 'Withdraw from shielded');
        BkHaptics.success();
        setState(() {
          _busy = false;
          _ok = txid;
          _shieldPending = false;
        });
        return;
      }
      final res = await svc.sendPrivate(
        recipient: to,
        amount: int.parse(amountBase),
        fee: feeBase,
      );
      if (!mounted) return;
      await app.addPending(
          res.txid, res.isSent ? 'Private send' : 'Private send (shielding)');
      BkHaptics.success();
      setState(() {
        _busy = false;
        _ok = res.txid;
        _shieldPending = !res.isSent;
      });
    } catch (e) {
      BkHaptics.failure();
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final sent = _ok;
    return BkScaffold(
      title: 'Send $_symbol',
      subtitle: sent == null
          ? 'Check the address before you confirm — a sent transfer cannot be reversed.'
          : (_shieldPending
              ? 'Shielding now — the private transfer sends automatically once it confirms.'
              : 'Your transfer is on its way.'),
      footer: sent == null
          ? BkButton.primary(
              label: _shielded ? 'Review private send' : 'Review send',
              icon: _shielded ? Icons.lock_rounded : Icons.north_east_rounded,
              loading: _busy,
              onPressed: _ready ? _send : null,
              disabledReason: _shielded
                  ? 'Enter a shielded address (zblockpk…) and an amount first.'
                  : 'Enter a recipient address and an amount of $_symbol first.',
            )
          : BkButton.primary(
              label: 'Done',
              onPressed: () => Navigator.of(context).maybePop(),
            ),
      scrollable: true,
      child: sent == null
          ? _form()
          : (_shieldPending ? _shieldingReceipt(sent) : _receipt(sent)),
    );
  }

  /// Receipt for a queued private send: the BLOCK was shielded and the private
  /// transfer will fire automatically once the shield confirms.
  Widget _shieldingReceipt(String txid) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkNotice(
            tone: BkTone.info,
            icon: Icons.lock_clock_rounded,
            message:
                'Shielding your BLOCK (tx $txid). Once it confirms (~10 min), the '
                'private transfer to the recipient sends automatically. Open the '
                'Shielded screen to watch progress and let it complete.',
          ),
        ],
      );

  Widget _form() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) ...[
          BkErrorBanner(
            message: _error == 'Wallet is locked'
                ? 'Your wallet is locked'
                : "Couldn't send that transfer",
            fix: _error == 'Wallet is locked'
                ? 'Go back and unlock your wallet, then try the send again.'
                : 'Nothing was sent and your coins were not spent. Check your '
                    'connection and try again.',
            detail: _error == 'Wallet is locked' ? null : _error,
            onDismiss: () => setState(() => _error = null),
          ),
          BkSpace.gapLg,
        ],
        if (_cancelled) ...[
          BkNotice(
            tone: BkTone.info,
            icon: Icons.shield_outlined,
            message: 'Send cancelled at the review step — nothing was signed '
                'and nothing left your wallet.',
            onDismiss: () => setState(() => _cancelled = false),
          ),
          BkSpace.gapLg,
        ],
        if (_isToken) ...[
          BkNotice(
            tone: BkTone.info,
            iconName: 'coin',
            message:
                '$_symbol is a BLOCK-20 token. The network fee is paid in BLOCK, '
                'so keep a little BLOCK in this wallet.',
          ),
          BkSpace.gapLg,
        ],
        // Privacy filter — native BLOCK only (the shielded pool is BLOCK-native).
        if (!_isToken) ...[
          BkSegmented<bool>(
            label: 'Privacy',
            value: _shielded,
            onChanged: (v) => setState(() {
              _shielded = v;
              _toError = null;
            }),
            segments: const [
              BkSegment(value: false, label: 'Transparent', icon: Icons.visibility_outlined),
              BkSegment(value: true, label: 'Private', icon: Icons.lock_outline_rounded),
            ],
          ),
          BkSpace.gapMd,
          BkNotice(
            tone: _shielded ? BkTone.warn : BkTone.info,
            icon: _shielded ? Icons.lock_rounded : Icons.visibility_outlined,
            message: _shielded
                ? 'Private send routes through BLOCK’s native post-quantum '
                    'shielded pool, so the amount is hidden on-chain. It needs a '
                    'shielded address ("zblockpk…", from the recipient’s '
                    'wallet). If your shielded balance is empty, it first shields '
                    'your BLOCK and the private transfer completes automatically '
                    'once that confirms (~10 min). It is irreversible — send a '
                    'small amount first.'
                : 'A transparent send is public: the amount and both addresses are '
                    'visible on-chain. Switch to Private to use the shielded pool.',
          ),
          BkSpace.gapLg,
        ],
        BkField(
          label: _shielded ? 'Recipient shielded address' : 'Recipient address',
          controller: _to,
          mono: true,
          showPaste: true,
          hintText: _shielded ? 'zblockpk…' : 'block1…',
          autofocus: true,
          textInputAction: TextInputAction.next,
          errorText: _toError,
          helper: _toError == null
              ? (_shielded
                  ? 'Paste the recipient’s shielded address. These start with '
                      '"zblockpk" and are longer than a normal address.'
                  : 'Paste the address you were given. Blockle addresses start with "block1".')
              : null,
          onChanged: (_) {
            if (_toError != null) setState(() => _toError = null);
          },
        ),
        if (_shielded && _to.text.trim().isNotEmpty && !_isShieldedAddr) ...[
          BkSpace.gapSm,
          BkNotice(
            tone: BkTone.warn,
            icon: Icons.error_outline_rounded,
            message: _to.text.trim().startsWith('block1')
                ? 'This is a public (block1…) address, so this WITHDRAWS from the '
                    'shielded pool: the amount and this destination become public '
                    'on-chain (only the link to your other shielded funds stays '
                    'hidden). For a fully private send, use a "zblockpk…" address.'
                : 'That is not a valid address. A shielded address starts with '
                    '"zblockpk"; a public address starts with "block1".',
          ),
        ],
        if (!_shielded && _to.text.trim().length > 20) ...[
          BkSpace.gapMd,
          _AddressCheck(address: _to.text.trim()),
        ],
        BkSpace.gapXl,
        BkField(
          label: 'Amount',
          controller: _amt,
          hintText: '0.0',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]'))],
          errorText: _amtError,
          helper: _amtError == null ? 'How much $_symbol to send.' : null,
          trailing: Padding(
            padding: const EdgeInsets.only(right: BkSpace.md),
            child: Text(_symbol.toUpperCase(), style: BkType.ticker),
          ),
          onChanged: (_) {
            if (_amtError != null) setState(() => _amtError = null);
          },
        ),
        BkSectionHeader(
          title: 'Before you confirm',
          subtitle: 'A sent transfer cannot be undone.',
          // `trailing:` rather than `actionLabel:` — a BkSectionHeader text
          // action is a full-width BkButton, which cannot live in a Row.
          trailing: BkButton.ghost(
            label: _feeOpen ? 'Done' : 'Change fee',
            onPressed: () => setState(() => _feeOpen = !_feeOpen),
          ),
        ),
        BkCard(
          tone: BkCardTone.sunken,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BkKeyValue(
                label: 'You send',
                value: BkAmount.value(
                  _amount,
                  symbol: _symbol,
                  chain: 'block',
                  decimals: _decimals,
                  alignEnd: true,
                ),
              ),
              const BkDivider(),
              BkKeyValue(
                label: 'Goes to',
                hint: 'The recipient address above',
                text: _to.text.trim().isEmpty
                    ? '—'
                    : shortSendAddr(_to.text.trim()),
                mono: true,
              ),
              const BkDivider(),
              BkKeyValue(
                label: 'Network fee',
                hint: _isToken
                    ? 'Paid in BLOCK, not in $_symbol'
                    : 'Paid to the miners who include your transfer',
                value: BkAmount.value(
                  _feeBlock,
                  symbol: 'BLOCK',
                  chain: 'block',
                  alignEnd: true,
                ),
              ),
              if (_feeOpen) ...[
                BkSpace.gapSm,
                if (_isToken)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: BkField(
                          label: 'Fee limit',
                          controller: _gasLimit,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly
                          ],
                          helper: 'Gas units. 200,000 fits most transfers.',
                        ),
                      ),
                      BkSpace.hMd,
                      Expanded(
                        child: BkField(
                          label: 'Fee per unit',
                          controller: _gasPrice,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly
                          ],
                          helper: 'Gas price. Higher gets included sooner.',
                        ),
                      ),
                    ],
                  )
                else
                  BkField(
                    label: 'Network fee (BLOCK)',
                    controller: _fee,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
                    ],
                    helper: 'Lower is cheaper but can take longer to confirm.',
                  ),
                BkSpace.gapSm,
              ],
              if (!_isToken) ...[
                const BkDivider(),
                BkKeyValue(
                  label: 'Total leaving your wallet',
                  hint: 'Amount plus the network fee',
                  emphasize: true,
                  value: BkAmount.value(
                    _amount + _feeBlock,
                    symbol: 'BLOCK',
                    chain: 'block',
                    alignEnd: true,
                  ),
                ),
              ],
            ],
          ),
        ),
        BkSpace.gapLg,
        const Text(
          'A block takes about ten minutes. Once it is submitted you can follow '
          'it under Transactions.',
          style: BkType.caption,
        ),
      ],
    );
  }

  Widget _receipt(String txid) => SendReceipt(
        amount: _amount,
        symbol: _symbol,
        decimals: _decimals,
        to: _to.text.trim(),
        txid: txid,
      );
}

/// What a completed send looks like: the amount, who got it, the id, and the
/// two things a person wants next (follow it, or open it in the explorer).
///
/// Extracted so this state can be rendered and checked on its own — it is the
/// screen a user sees after an irreversible action, and it must never be the
/// surface that breaks.
class SendReceipt extends StatelessWidget {
  const SendReceipt({
    super.key,
    required this.amount,
    required this.symbol,
    required this.decimals,
    required this.to,
    required this.txid,
  });

  final double amount;
  final String symbol;
  final int decimals;
  final String to;
  final String txid;

  @override
  Widget build(BuildContext context) {
    return BkFadeIn(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const BkBadge(
                    label: 'Sent', tone: BkTone.good, iconName: 'check'),
                BkSpace.gapMd,
                BkAmount.value(
                  amount,
                  symbol: symbol,
                  chain: 'block',
                  decimals: decimals,
                  size: BkAmountSize.title,
                  label: 'You sent',
                ),
                BkSpace.gapMd,
                const BkDivider(),
                BkKeyValue(
                  label: 'To',
                  text: shortSendAddr(to),
                  mono: true,
                ),
                const BkDivider(),
                BkKeyValue(
                  label: 'Transaction ID',
                  hint: 'Tap Explorer to follow it',
                  text: shortSendAddr(txid),
                  mono: true,
                ),
              ],
            ),
          ),
          BkSpace.gapLg,
          const BkNotice(
            tone: BkTone.info,
            icon: Icons.schedule_rounded,
            message:
                'It stays pending until a block includes it — usually about ten '
                'minutes. You can close this screen; it will still confirm.',
          ),
          BkSpace.gapLg,
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Track it',
                  icon: Icons.list_alt_rounded,
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const QueueScreen()),
                  ),
                ),
              ),
              BkSpace.hMd,
              Expanded(
                child: BkButton.secondary(
                  label: 'Explorer',
                  icon: Icons.open_in_new_rounded,
                  onPressed: () => openExternal('https://blockle.org/tx/$txid'),
                ),
              ),
            ],
          ),
          BkSpace.gapMd,
          SelectableText(txid, style: BkType.mono),
        ],
      ),
    );
  }
}

/// Shows an entered address with BOTH ENDS readable, so a person can verify it
/// against the one they were given instead of trusting a middle they cannot see.
class _AddressCheck extends StatelessWidget {
  const _AddressCheck({required this.address});

  final String address;

  @override
  Widget build(BuildContext context) {
    final head = address.substring(0, 12);
    final tail = address.substring(address.length - 8);
    final hidden = address.length - 20;
    return BkCard(
      tone: BkCardTone.nested,
      padding: const EdgeInsets.all(BkSpace.md),
      radius: BkRadius.md,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Does this match the address you were given?',
              style: BkType.labelSm),
          BkSpace.gapSm,
          Text.rich(
            TextSpan(
              style: BkType.mono,
              children: [
                TextSpan(text: head),
                TextSpan(
                  text: hidden > 0 ? ' …$hidden more… ' : '',
                  style: BkType.mono.copyWith(color: Bk.textTertiary),
                ),
                TextSpan(text: tail),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
