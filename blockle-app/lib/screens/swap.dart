// swap.dart — in-wallet DEX swap against native AMM pools (BLOCK <-> BLOCK-20).
//
// PRESENTATION ONLY: the constant-product quote, the slippage floor, the amount
// -> base-unit conversion, the security gate and the build/broadcast path are
// untouched. This file only decides how those numbers are shown.
//
// Everything on this screen is priced in BLOCK or in the pool's token. There is
// no fiat figure anywhere, and there cannot be: BLOCK and BLOCK-20 assets never
// show one (BkAmount enforces it, and every amount here passes chain: 'block').

import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../services/token_list.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'queue.dart';
import 'wallet/send_gate.dart';

/// In-wallet DEX swap against native AMM pools (BLOCK ↔ BLOCK-20 token).
class SwapScreen extends StatefulWidget {
  const SwapScreen({super.key});
  @override
  State<SwapScreen> createState() => _SwapScreenState();
}

class _SwapScreenState extends State<SwapScreen> {
  static const _coin = 100000000;
  static const _fee = 0.003; // 0.30% swap fee
  static const _slip = 0.01; // 1% slippage tolerance

  final _amt = TextEditingController();
  List<Map<String, dynamic>> _pools = [];
  Map<String, dynamic>? _pool;
  bool _buy = true; // true = BLOCK→token, false = token→BLOCK
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _amt.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _amt.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    if (mounted) setState(() => _loadError = null);
    try {
      final pools = await app.chain.pools();
      if (!mounted) return;
      setState(() {
        _pools = pools;
        _pool = pools.isNotEmpty ? pools.first : null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  int get _dec => (_pool?['decimals'] as num?)?.toInt() ?? 0;
  double get _blockRes => ((_pool?['blockReserve'] as num?) ?? 0) / _coin;
  double get _tokRes => ((_pool?['tokenReserve'] as num?) ?? 0) / pow(10, _dec);
  String get _sym => (_pool?['symbol'] as String?) ?? 'token';

  /// What the user pays in, and what they get out.
  String get _payUnit => _buy ? 'BLOCK' : _sym;
  String get _getUnit => _buy ? _sym : 'BLOCK';

  double _out(double amt, double inRes, double outRes) {
    if (amt <= 0 || inRes <= 0 || outRes <= 0) return 0;
    final ain = amt * (1 - _fee);
    return outRes * ain / (inRes + ain);
  }

  double get _amountIn => double.tryParse(_amt.text.trim()) ?? 0;
  double get _estOut =>
      _buy ? _out(_amountIn, _blockRes, _tokRes) : _out(_amountIn, _tokRes, _blockRes);

  String _fmt(double n) => n == 0
      ? '—'
      : n.toStringAsFixed(6).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');

  Future<void> _swap() async {
    final app = context.read<AppState>();
    if (_pool == null || _amountIn <= 0) {
      BkHaptics.failure();
      setState(() => _error = 'Enter an amount.');
      return;
    }
    if (!app.store.isUnlocked) {
      BkHaptics.failure();
      setState(() => _error = 'Wallet is locked — unlock it first.');
      return;
    }

    final token = _pool!['token'] as String;
    final out = _estOut;
    final BigInt amountIn = _buy
        ? BigInt.from((_amountIn * _coin).round())
        : BigInt.from((_amountIn * pow(10, _dec)).round());
    final BigInt minOut = _buy
        ? BigInt.from((out * (1 - _slip) * pow(10, _dec)).floor())
        : BigInt.from((out * (1 - _slip) * _coin).floor());

    // SECURITY GATE (docs/WALLET-SECURITY.md §4): an AMM swap is a value-moving
    // on-chain action, so it clears security.inspectTransaction + the SHARED
    // confirm sheet BEFORE anything is built or broadcast. The pool token is the
    // inspected recipient, so a denylisted/flagged pool is caught (DANGER forces
    // the explicit confirm); a clean, trusted pool simply shows no warnings. A
    // reject aborts WITHOUT signing. The signer below still broadcasts, only
    // after this returns true. The gate runs INSIDE the try so a failure there
    // surfaces as an on-screen error instead of a button that silently does
    // nothing.
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final approved = await reviewSend(
        context,
        chain: 'block',
        to: token,
        amount: amountIn.toString(),
        asset: _buy
            ? const {'chain': 'block', 'kind': 'native', 'symbol': 'BLOCK', 'decimals': 8}
            : {'chain': 'block', 'kind': 'block20', 'symbol': _sym, 'address': token, 'decimals': _dec},
        title: 'Review swap',
        previewHeader: _buy ? 'Buy $_sym with BLOCK' : 'Sell $_sym for BLOCK',
        resolvedAddress: shortSendAddr(token),
      );
      if (!mounted) return;
      if (!approved) {
        setState(() {
          _busy = false;
          _error = 'Swap cancelled — nothing was signed.';
        });
        return;
      }

      final addr = app.store.address!;
      final u = await app.chain.utxos(addr);
      final utxos = (u?['utxos'] as List?) ?? [];
      if (utxos.isEmpty) throw Exception('no spendable UTXOs for gas');
      Map<String, dynamic> built;
      if (_buy) {
        built = await app.store.buildPoolSwapBuy(
            jsonEncode(utxos), token, amountIn.toString(), minOut.toString(), 200000, 10);
      } else {
        built = await app.store.buildPoolSwapSell(
            jsonEncode(utxos), token, amountIn.toString(), minOut.toString(), 200000, 10);
      }
      final raw = built['raw'] as String?;
      if (raw == null) throw Exception('could not build swap');
      final res = await app.chain.submit(raw);
      final txid = (res is Map ? (res['txid'] ?? built['txid']) : built['txid']).toString();
      await app.addPending(txid, _buy ? 'Buy $_sym' : 'Sell $_sym');
      // A bought token is listed on the Wallet tab right away (its balance
      // fills in once the swap confirms) — otherwise the purchase is invisible
      // until the user manually imports the contract id.
      if (_buy) await rememberBlockToken(token);
      if (!mounted) return;
      BkHaptics.success();
      Navigator.pushReplacement(
          context, MaterialPageRoute(builder: (_) => const QueueScreen()));
    } catch (e) {
      if (!mounted) return;
      BkHaptics.failure();
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  // ---- pool picker ---------------------------------------------------------

  String _poolLabel(Map<String, dynamic> p) {
    final sym = (p['symbol'] ?? '?').toString();
    final name = p['name']?.toString();
    if (name != null && name.isNotEmpty) return '$sym · $name';
    final tok = (p['token'] as String?) ?? '';
    return tok.length > 10 ? '$sym · ${tok.substring(0, 10)}…' : sym;
  }

  Future<void> _pickPool() async {
    final picked = await bkShowSheet<Map<String, dynamic>>(
      context,
      title: 'Choose a market',
      subtitle: 'Each market is a native AMM pool paired with BLOCK.',
      builder: (sheetCtx) => BkTileGroup(
        children: [
          for (final p in _pools)
            BkTile(
              title: (p['symbol'] ?? '?').toString(),
              subtitle: _poolLabel(p),
              iconName: 'coin',
              trailing: p['token'] == _pool?['token']
                  ? const Icon(Icons.check_rounded,
                      size: 20, color: Bk.brand)
                  : null,
              onTap: () => Navigator.of(sheetCtx).pop(p),
            ),
        ],
      ),
    );
    if (picked != null && mounted) setState(() => _pool = picked);
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Swap',
      subtitle: 'Trade BLOCK for a BLOCK-20 token against the native AMM.',
      footer: (_loading || _pools.isEmpty)
          ? null
          : BkButton.primary(
              label: 'Review swap',
              icon: Icons.swap_vert_rounded,
              loading: _busy,
              onPressed: (_amountIn > 0 && _estOut > 0 && !_busy) ? _swap : null,
              disabledReason: _amountIn > 0
                  ? 'This pool does not have enough liquidity for that amount.'
                  : 'Enter how much $_payUnit you want to swap.',
            ),
      scrollable: true,
      onRefresh: _loading ? null : _load,
      child: _body(),
    );
  }

  Widget _body() {
    if (_loading) return const _SwapSkeleton();

    if (_loadError != null) {
      return BkErrorBanner(
        message: "Couldn't load the markets",
        fix: 'Check your connection, then try again.',
        detail: _loadError,
        onRetry: _load,
      );
    }

    if (_pools.isEmpty) {
      return BkEmptyState(
        iconName: 'coin',
        headline: 'No markets yet',
        body: 'A swap needs a liquidity pool. Launch a token with a pool at '
            'blockle.org/launch and it will appear here.',
        actionLabel: 'Check again',
        onAction: _load,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkTileGroup(
          children: [
            BkTile(
              title: _poolLabel(_pool ?? const <String, dynamic>{}),
              subtitle: 'Market · tap to change',
              iconName: 'coin',
              onTap: _pickPool,
            ),
          ],
        ),
        BkSpace.gapLg,
        BkSegmented<bool>(
          value: _buy,
          onChanged: (v) => setState(() => _buy = v),
          segments: [
            BkSegment(value: true, label: 'Buy $_sym'),
            BkSegment(value: false, label: 'Sell $_sym'),
          ],
        ),
        BkSpace.gapLg,
        BkField(
          label: 'You pay',
          controller: _amt,
          hintText: '0.0',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          helper: _buy
              ? 'The amount of BLOCK to spend on $_sym.'
              : 'The amount of $_sym to sell for BLOCK.',
          trailing: Padding(
            padding: const EdgeInsets.only(right: BkSpace.md),
            child: Text(_payUnit.toUpperCase(), style: BkType.ticker),
          ),
        ),
        const BkSectionHeader(
          title: 'Quote',
          subtitle: 'Prices move with the pool, so this is an estimate until '
              'the block confirms.',
        ),
        BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BkAmount(
                amount: _fmt(_estOut),
                symbol: _getUnit,
                chain: 'block',
                size: BkAmountSize.hero,
                label: 'You receive (estimated)',
                approximate: _estOut > 0,
              ),
              BkSpace.gapLg,
              const BkDivider(),
              BkKeyValue(
                label: 'Rate',
                text: _buy
                    ? '1 BLOCK ≈ ${_fmt(_out(1, _blockRes, _tokRes))} $_sym'
                    : '1 $_sym ≈ ${_fmt(_out(1, _tokRes, _blockRes))} BLOCK',
              ),
              const BkDivider(),
              BkKeyValue(
                label: 'Least you will accept',
                hint: 'If the price moves more than 1%, the swap fails instead '
                    'of filling at a worse price',
                value: BkAmount(
                  amount: _fmt(_estOut * (1 - _slip)),
                  symbol: _getUnit,
                  chain: 'block',
                  alignEnd: true,
                ),
              ),
              const BkDivider(),
              const BkKeyValue(
                label: 'Pool fee',
                hint: 'Paid to the pool, already included above',
                text: '0.30%',
              ),
            ],
          ),
        ),
        if (_error != null) ...[
          BkSpace.gapLg,
          _error == 'Swap cancelled — nothing was signed.'
              ? BkNotice(
                  tone: BkTone.info,
                  icon: Icons.shield_outlined,
                  message: 'Swap cancelled at the review step — nothing was '
                      'signed and nothing left your wallet.',
                  onDismiss: () => setState(() => _error = null),
                )
              : BkErrorBanner(
                  message: "Couldn't start that swap",
                  fix: 'Nothing was signed. Check your connection and the '
                      'amount, then try again.',
                  detail: _error,
                  onDismiss: () => setState(() => _error = null),
                ),
        ],
        BkSpace.gapLg,
        const Text(
          'Swaps settle against the native AMM. A block (about ten minutes) '
          'must confirm it — you can follow it under Transactions.',
          style: BkType.caption,
        ),
      ],
    );
  }
}

/// The loading shape of this screen: market row, sides, amount, quote.
class _SwapSkeleton extends StatelessWidget {
  const _SwapSkeleton();

  @override
  Widget build(BuildContext context) => const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSkeleton(height: 64, radius: BkRadius.lg),
          BkSpace.gapLg,
          BkSkeleton(height: BkSpace.tap, radius: BkRadius.md),
          BkSpace.gapLg,
          BkSkeleton(width: 80, height: 12),
          BkSpace.gapSm,
          BkSkeleton(height: BkSpace.control, radius: BkRadius.md),
          BkSpace.gapXl,
          BkSkeleton(height: 180, radius: BkRadius.lg),
        ],
      );
}
