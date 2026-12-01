// moonpay_swap.dart — crypto↔crypto SWAP via the MoonPay Trade API (the hosted
// buy/sell widgets don't cover swaps, so this is a native screen over the authed
// /account/api/moonpay/swap proxy). It is GATED behind a signed-in blockle.org
// account — the server's trade key is only released to logged-in users. The
// wallet never holds the trade key; it only relays quote/execute calls and shows
// MoonPay's deposit instructions (MoonPay custodies the swap leg, like its
// buy/sell flows). No new on-chain money path — funding the deposit uses the
// wallet's existing, gated Send.
//
// PRESENTATION ONLY below the quote/execute calls: the tolerant numeric reads,
// the debounce, the payout-address lookup and the hand-off to the gated Send are
// unchanged. BLOCK is not a MoonPay asset (see _kAssets), so nothing here can
// put a fiat figure next to a BLOCK amount; the fee/rate lines carry only the
// units MoonPay itself returns, never an invented one.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../services/moonpay.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'account_auth_screen.dart';
import 'accounts_screen.dart' show MultiSendScreen;

/// A MoonPay-swappable asset: the Trade-API currency code + a display label and
/// the wallet chain used to fund a deposit (null = fund manually).
class _SwapAsset {
  const _SwapAsset(this.code, this.symbol, this.name, {this.chain});
  final String code;
  final String symbol;
  final String name;
  final String? chain;
}

// A curated set of widely-supported MoonPay assets. Codes match MoonPay's
// currency list; `chain` ties the sell asset back to a wallet chain so the
// deposit can be funded through the gated Send.
const List<_SwapAsset> _kAssets = [
  _SwapAsset('eth', 'ETH', 'Ethereum', chain: 'ethereum'),
  _SwapAsset('usdc', 'USDC', 'USD Coin (Ethereum)', chain: 'ethereum'),
  _SwapAsset('usdt', 'USDT', 'Tether (Ethereum)', chain: 'ethereum'),
  _SwapAsset('btc', 'BTC', 'Bitcoin', chain: 'bitcoin'),
  _SwapAsset('sol', 'SOL', 'Solana', chain: 'solana'),
  _SwapAsset('usdc_sol', 'USDC', 'USD Coin (Solana)', chain: 'solana'),
  _SwapAsset('ltc', 'LTC', 'Litecoin', chain: 'litecoin'),
  _SwapAsset('bch', 'BCH', 'Bitcoin Cash', chain: 'bitcoincash'),
  _SwapAsset('doge', 'DOGE', 'Dogecoin', chain: 'dogecoin'),
  _SwapAsset('xrp', 'XRP', 'XRP', chain: 'xrp'),
  _SwapAsset('ada', 'ADA', 'Cardano', chain: 'cardano'),
  _SwapAsset('trx', 'TRX', 'Tron', chain: 'tron'),
  _SwapAsset('avax_cchain', 'AVAX', 'Avalanche', chain: 'avalanche'),
  _SwapAsset('bnb_bsc', 'BNB', 'BNB Chain', chain: 'bnb'),
  _SwapAsset('pol_polygon', 'POL', 'Polygon', chain: 'polygon'),
];

class MoonPaySwapScreen extends StatefulWidget {
  const MoonPaySwapScreen({super.key});
  @override
  State<MoonPaySwapScreen> createState() => _MoonPaySwapScreenState();
}

class _MoonPaySwapScreenState extends State<MoonPaySwapScreen> {
  _SwapAsset _sell = _kAssets[0]; // ETH
  _SwapAsset _buy = _kAssets[1]; // USDC
  final _amt = TextEditingController();
  Timer? _debounce;

  bool _quoting = false;
  bool _busy = false;
  String? _error;
  Map<String, dynamic>? _quote;

  @override
  void initState() {
    super.initState();
    _amt.addListener(_onAmtChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _amt.dispose();
    super.dispose();
  }

  void _onAmtChanged() {
    _debounce?.cancel();
    setState(() => _quote = null);
    _debounce = Timer(const Duration(milliseconds: 550), _fetchQuote);
  }

  double get _amount => double.tryParse(_amt.text.trim()) ?? 0;

  /// Tolerant numeric read — the Trade API shapes vary across fields/versions.
  static double? _num(Map m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is num) return v.toDouble();
      if (v is String) {
        final p = double.tryParse(v);
        if (p != null) return p;
      }
    }
    return null;
  }

  Future<void> _fetchQuote() async {
    if (!mounted || _amount <= 0 || _sell.code == _buy.code) return;
    final mc = context.read<MultichainController>();
    setState(() {
      _quoting = true;
      _error = null;
    });
    try {
      final q = await moonpaySwapQuote(
        config: mc.moonpayConfig,
        sellAsset: _sell.code,
        buyAsset: _buy.code,
        amount: _amount,
        bearer: mc.moonpayBearer,
      );
      if (!mounted) return;
      setState(() => _quote = q);
    } on MoonPayServerException catch (e) {
      if (!mounted) return;
      setState(() => _error = _friendly(e.status, e.body));
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Couldn’t fetch a quote. Try again in a moment.');
    } finally {
      if (mounted) setState(() => _quoting = false);
    }
  }

  String _friendly(int status, String body) {
    if (status == 401 || status == 403) {
      return 'Sign in to your Blockle account to swap with MoonPay.';
    }
    if (status == 400 && body.toLowerCase().contains('pair')) {
      return 'MoonPay can’t swap this pair. Pick different assets.';
    }
    return 'MoonPay returned an error (HTTP $status).';
  }

  /// What the user should do about [_error], in plain words.
  String get _errorFix {
    final e = _error ?? '';
    if (e.startsWith('Sign in')) return 'Sign in, then ask for the quote again.';
    if (e.startsWith('MoonPay can’t swap')) {
      return 'Change the "From" or "To" asset and the quote will refresh.';
    }
    return 'Nothing has been swapped. Check your connection, then try again.';
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final mc = context.watch<MultichainController>();
    final signedIn = (mc.moonpayBearer ?? '').isNotEmpty;
    final receive = _quote == null
        ? null
        : _num(_quote!,
            ['quoteCurrencyAmount', 'buyAmount', 'amountOut', 'baseCurrencyAmount']);
    final canReview =
        _amount > 0 && _sell.code != _buy.code && _quote != null && !_busy;

    return BkScaffold(
      title: 'Swap',
      subtitle: 'Trade one coin for another. Powered by MoonPay.',
      footer: signedIn
          ? BkButton.primary(
              label: 'Review swap',
              icon: Icons.swap_vert_rounded,
              loading: _busy,
              onPressed: canReview ? _review : null,
              disabledReason: _amount > 0
                  ? 'Waiting for MoonPay to quote this pair.'
                  : 'Enter how much ${_sell.symbol} you want to swap.',
            )
          : null,
      scrollable: true,
      child: signedIn ? _swapForm(receive) : _signInGate(),
    );
  }

  Widget _signInGate() => BkEmptyState(
        icon: Icons.lock_outline_rounded,
        headline: 'Sign in to swap',
        body: 'Swaps run through MoonPay’s Trade service, which needs a linked '
            'Blockle account. Your wallet keys never leave this device.',
        actionLabel: 'Sign in / Create account',
        onAction: () async {
          final ok = await requireAccount(context,
              reason: 'Sign in to swap tokens with MoonPay.');
          if (ok && mounted) setState(() {}); // re-render the swap form
        },
      );

  Widget _swapForm(double? receive) {
    final q = _quote;
    final rate = q == null ? null : _num(q, ['exchangeRate', 'rate', 'price']);
    final fee = q == null ? null : _num(q, ['feeAmount', 'totalFee', 'feeUsd']);
    final network = q == null ? null : _num(q, ['networkFeeAmount', 'networkFee']);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _assetRow('From', _sell, (a) {
          setState(() {
            _sell = a;
            if (_buy.code == a.code) {
              _buy = _kAssets.firstWhere((x) => x.code != a.code);
            }
          });
          _onAmtChanged();
        }),
        BkSpace.gapMd,
        BkField(
          label: 'You pay',
          controller: _amt,
          hintText: '0.0',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          trailing: Padding(
            padding: const EdgeInsets.only(right: BkSpace.md),
            child: Text(_sell.symbol.toUpperCase(), style: BkType.ticker),
          ),
        ),
        BkSpace.gapMd,
        Center(
          child: BkIconButton(
            icon: Icons.swap_vert_rounded,
            tooltip: 'Swap the two assets around',
            color: Bk.brand,
            onPressed: () {
              setState(() {
                final s = _sell;
                _sell = _buy;
                _buy = s;
              });
              _onAmtChanged();
            },
          ),
        ),
        BkSpace.gapMd,
        _assetRow('To', _buy, (a) {
          setState(() {
            _buy = a;
            if (_sell.code == a.code) {
              _sell = _kAssets.firstWhere((x) => x.code != a.code);
            }
          });
          _onAmtChanged();
        }),
        const BkSectionHeader(
          title: 'Quote',
          subtitle: 'MoonPay prices the swap. The final amount is confirmed '
              'when the trade settles.',
        ),
        _quoteCard(receive, rate, fee, network),
        if (_error != null) ...[
          BkSpace.gapLg,
          BkErrorBanner(
            message: _error!,
            fix: _errorFix,
            onRetry: _amount > 0 ? _fetchQuote : null,
            onDismiss: () => setState(() => _error = null),
          ),
        ],
        BkSpace.gapXl,
        const BkNotice(
          tone: BkTone.info,
          icon: Icons.info_outline_rounded,
          message:
              'MoonPay handles the swap, the identity checks and settlement. '
              'You will be shown a deposit address to fund from this wallet — '
              'you sign that send — and MoonPay delivers the bought asset to '
              'your address. BLOCK is not on MoonPay; use the in-wallet DEX for '
              'BLOCK.',
        ),
      ],
    );
  }

  Widget _assetRow(
      String label, _SwapAsset sel, ValueChanged<_SwapAsset> onPick) {
    return BkTileGroup(
      children: [
        BkTile(
          title: sel.symbol,
          subtitle: sel.name,
          leading: BkIconBadge(
            custom: Text(
              sel.symbol.substring(0, 1),
              style: BkType.label.copyWith(color: Bk.textSecondary),
            ),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(label, style: BkType.labelSm),
              BkSpace.hXs,
              const Icon(Icons.expand_more_rounded,
                  size: 20, color: Bk.textTertiary),
            ],
          ),
          onTap: () => _pickAsset(sel, onPick),
        ),
      ],
    );
  }

  Future<void> _pickAsset(
      _SwapAsset current, ValueChanged<_SwapAsset> onPick) async {
    final picked = await bkShowSheet<_SwapAsset>(
      context,
      title: 'Choose an asset',
      subtitle: 'Assets MoonPay can trade for you.',
      builder: (sheetCtx) => BkTileGroup(
        children: [
          for (final a in _kAssets)
            BkTile(
              title: a.symbol,
              subtitle: a.name,
              trailing: a.code == current.code
                  ? const Icon(Icons.check_rounded, size: 20, color: Bk.brand)
                  : null,
              onTap: () => Navigator.of(sheetCtx).pop(a),
            ),
        ],
      ),
    );
    if (picked != null) onPick(picked);
  }

  Widget _quoteCard(
      double? receive, double? rate, double? fee, double? network) {
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSwap(
            showFirst: _quoting,
            first: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('You receive (estimated)', style: BkType.labelSm),
                SizedBox(height: BkSpace.sm),
                BkSkeleton(width: 180, height: 34),
              ],
            ),
            second: BkAmount(
              amount: receive == null ? '—' : _fmt(receive),
              symbol: _buy.symbol,
              size: BkAmountSize.hero,
              label: 'You receive (estimated)',
              approximate: receive != null,
            ),
          ),
          if (rate != null) ...[
            BkSpace.gapLg,
            const BkDivider(),
            BkKeyValue(
              label: 'Rate',
              text: '1 ${_sell.symbol} ≈ ${_fmt(rate)} ${_buy.symbol}',
            ),
          ],
          if (fee != null) ...[
            const BkDivider(),
            BkKeyValue(
              label: 'MoonPay fee',
              hint: 'As quoted by MoonPay',
              text: _fmt(fee),
            ),
          ],
          if (network != null) ...[
            const BkDivider(),
            BkKeyValue(
              label: 'Network fee',
              hint: 'Paid to the blockchain, as quoted by MoonPay',
              text: _fmt(network),
            ),
          ],
          if (receive == null && !_quoting) ...[
            BkSpace.gapMd,
            Text(
              _amount > 0
                  ? 'Waiting for MoonPay to quote ${_sell.symbol} → ${_buy.symbol}.'
                  : 'Enter an amount above and the quote will appear here.',
              style: BkType.caption,
            ),
          ],
        ],
      ),
    );
  }

  static String _fmt(double v) {
    if (v == 0) return '0';
    if (v >= 1000) return v.toStringAsFixed(2);
    if (v >= 1) return v.toStringAsFixed(4);
    return v.toStringAsFixed(8).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  }

  Future<void> _review() async {
    final mc = context.read<MultichainController>();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // The deposit must land at a MoonPay-provided address; give MoonPay the
      // wallet's receive address for the BOUGHT asset so settlement comes home.
      String? payoutAddr;
      final buyChain = _buy.chain;
      if (buyChain != null) {
        payoutAddr = (await mc.addressFor(buyChain))?.address;
      }
      final quoteId = (_quote?['id'] ?? _quote?['quoteId'] ?? '').toString();
      final trade = await moonpaySwapExecute(
        config: mc.moonpayConfig,
        quoteId: quoteId,
        bearer: mc.moonpayBearer,
        extra: {
          if (payoutAddr != null && payoutAddr.isNotEmpty) 'payoutWalletAddress': payoutAddr,
        },
      );
      if (!mounted) return;
      await _showDepositSheet(trade);
    } on MoonPayServerException catch (e) {
      if (!mounted) return;
      setState(() => _error = _friendly(e.status, e.body));
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Couldn’t start the swap. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Show MoonPay's deposit instructions. If the trade response carries a deposit
  /// address + amount, offer to fund it from the wallet through the gated Send
  /// (the user signs). Otherwise show whatever status MoonPay returned.
  Future<void> _showDepositSheet(Map<String, dynamic> trade) async {
    final deposit = (trade['depositWalletAddress'] ??
            trade['depositAddress'] ??
            (trade['depositWallet'] is Map ? trade['depositWallet']['address'] : null))
        ?.toString();
    final amount = _num(trade, ['baseCurrencyAmount', 'depositAmount', 'sellAmount']) ?? _amount;
    final status = (trade['status'] ?? 'created').toString();
    final dep = deposit ?? '';
    final hasDeposit = dep.isNotEmpty;
    final sellChain = _sell.chain;

    await bkShowSheet<void>(
      context,
      title: 'Swap started',
      subtitle: 'MoonPay says: $status',
      actions: Builder(
        builder: (sheetCtx) => Column(
          children: [
            if (hasDeposit && sellChain != null)
              BkButton.primary(
                label: 'Send ${_sell.symbol} now',
                icon: Icons.north_east_rounded,
                onPressed: () {
                  Navigator.of(sheetCtx).pop();
                  // The deposit address is pre-filled; the user enters the shown
                  // amount and signs through the wallet's existing gated Send.
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          MultiSendScreen(chain: sellChain, prefillTo: dep),
                    ),
                  );
                },
              ),
            if (hasDeposit && sellChain != null) BkSpace.gapSm,
            BkButton.secondary(
              label: 'Done',
              onPressed: () => Navigator.of(sheetCtx).pop(),
            ),
          ],
        ),
      ),
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasDeposit) ...[
            BkCard(
              tone: BkCardTone.sunken,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkAmount(
                    amount: _fmt(amount),
                    symbol: _sell.symbol,
                    size: BkAmountSize.title,
                    label: 'Send exactly',
                  ),
                  BkSpace.gapMd,
                  const BkDivider(),
                  BkSpace.gapMd,
                  const Text('To this MoonPay deposit address',
                      style: BkType.labelSm),
                  BkSpace.gapSm,
                  SelectableText(dep, style: BkType.mono),
                  BkSpace.gapMd,
                  BkButton(
                    label: 'Copy deposit address',
                    variant: BkButtonVariant.secondary,
                    size: BkButtonSize.compact,
                    icon: Icons.copy_rounded,
                    expand: false,
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: dep));
                      BkHaptics.success();
                      bkSnack(sheetCtx, 'Deposit address copied',
                          tone: BkTone.good);
                    },
                  ),
                ],
              ),
            ),
            BkSpace.gapLg,
            if (sellChain == null)
              const BkNotice(
                tone: BkTone.warn,
                iconName: 'warning',
                message: 'This wallet does not hold that asset, so fund the '
                    'deposit address from wherever you do hold it. Send the '
                    'exact amount shown.',
              )
            else
              const BkNotice(
                tone: BkTone.info,
                icon: Icons.info_outline_rounded,
                message: 'Tap "Send now" to pay the deposit from this wallet. '
                    'You still review and sign that send yourself.',
              ),
          ] else
            const BkNotice(
              tone: BkTone.info,
              icon: Icons.info_outline_rounded,
              message: 'MoonPay has created your swap but has not returned a '
                  'deposit address yet. Open MoonPay from your account to see '
                  'the deposit instructions and track settlement.',
            ),
          BkSpace.gapSm,
        ],
      ),
    );
  }
}
