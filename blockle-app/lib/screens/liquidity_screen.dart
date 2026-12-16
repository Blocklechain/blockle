// screens/liquidity_screen.dart — Blockle Liquidity.
//
// The treasury that every trading bot funds: a 0.05% fee on each bot trade is
// auto-deposited here as the traded pair's base coin, deepening per-coin reserves
// ("hot wallets") paired against BLOCK. Here the user can see the pools grow and
// SWAP BLOCK ↔ any MoonPay coin against that fee-funded liquidity.
//
// THE BLOCK RULE ON THIS SURFACE: BLOCK and BLOCK-20 assets are never shown
// with a fiat value — not a price, not a treasury valuation, not a fill price.
// Every BLOCK figure here is denominated in BLOCK. Coin-side reserves (USDC,
// ETH, …) may show USD, and do.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../liquidity/liquidity_pool.dart' show SwapQuote;
import '../multichain/chains/chain_adapter.dart' show AssetRef, Balance, SendRequest;
import '../state/liquidity_controller.dart';
import '../services/open_url.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'wallet/send_gate.dart';

String _fmtUsd(double v) {
  if (v >= 1000) return '\$${v.toStringAsFixed(0)}';
  if (v >= 1) return '\$${v.toStringAsFixed(2)}';
  if (v == 0) return '\$0';
  return '\$${v.toStringAsFixed(v < 0.01 ? 6 : 4)}';
}

String _fmtAmt(double v) {
  if (v >= 1000) return v.toStringAsFixed(2);
  if (v >= 1) return v.toStringAsFixed(4);
  return v.toStringAsFixed(6);
}

/// Exact, trailing-zero-trimmed amount for inputs and deposit instructions.
String _trimAmt(double v) {
  if (v <= 0) return '0';
  var s = v.toStringAsFixed(8);
  if (s.contains('.')) s = s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  return s;
}

// Which wallet chain holds each swap coin (for the balance read + the payout
// receive address). Tokens settle on their host chain; null = not in-wallet.
String? _chainForCoin(String coin) {
  switch (coin.toUpperCase()) {
    case 'BLOCK':
      return 'block';
    case 'ETH':
    case 'USDC':
    case 'USDT':
    case 'DAI':
      return 'ethereum';
    case 'SOL':
      return 'solana';
    case 'BTC':
      return 'bitcoin';
    case 'LTC':
      return 'litecoin';
    case 'DOGE':
      return 'dogecoin';
    case 'BCH':
      return 'bitcoincash';
    case 'XRP':
      return 'xrp';
    case 'ADA':
      return 'cardano';
    case 'TRX':
      return 'tron';
    case 'BNB':
      return 'bnb';
    case 'MATIC':
    case 'POL':
      return 'polygon';
    case 'AVAX':
      return 'avalanche';
    default:
      return null; // DOT etc. — no in-wallet chain
  }
}

bool _isTokenCoin(String coin) => const {'USDC', 'USDT', 'DAI'}.contains(coin.toUpperCase());

// Conservative native-coin gas buffer kept back by the 100% (max) autofill so a
// drained balance can still pay the network fee. Tokens pay gas in the native
// coin, so their max fills the full token balance.
double _gasReserve(String coin) {
  switch (coin.toUpperCase()) {
    case 'ETH':
      return 0.0006;
    case 'BNB':
      return 0.0008;
    case 'MATIC':
    case 'POL':
      return 0.05;
    case 'AVAX':
      return 0.01;
    case 'SOL':
      return 0.00002;
    case 'BLOCK':
      return 0.001; // the chain's flat 0.001 BLOCK fee
    case 'BTC':
    case 'LTC':
    case 'BCH':
    case 'DOGE':
      return 0.0003;
    case 'XRP':
      return 0.00002;
    case 'ADA':
      return 0.2;
    case 'TRX':
      return 1.0; // bandwidth/energy headroom
    default:
      return 0;
  }
}

/// Blockle Liquidity: the treasury summary, the swap form (the page's one
/// primary action, pinned in the footer) and the per-coin hot wallets.
class LiquidityScreen extends StatefulWidget {
  const LiquidityScreen({super.key});

  @override
  State<LiquidityScreen> createState() => _LiquidityScreenState();
}

class _LiquidityScreenState extends State<LiquidityScreen> {
  final _amt = TextEditingController();
  String _coin = 'USDC';
  bool _blockToCoin = true; // BLOCK -> coin by default

  double? _fromBalance; // wallet balance of the input asset (null = loading)
  AssetRef? _fromAssetRef; // the exact asset ref (token contract/decimals) to send
  String _balFor = ''; // which asset _fromBalance currently reflects
  bool _loadingBal = false;
  // Native GAS coin balance on the input asset's chain — a token swap (USDC…)
  // still pays network fees in the native coin, so warn when it's missing.
  double? _nativeGasBal;
  String _nativeSym = '';
  bool _swapping = false;

  @override
  void initState() {
    super.initState();
    // Wait for the first frame so the BLOCK signer bridge / controller is ready;
    // reading in initState could fetch before the wallet is wired and show 0.
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadBalance());
  }

  @override
  void dispose() {
    _amt.dispose();
    super.dispose();
  }

  String get _fromAsset => _blockToCoin ? 'BLOCK' : _coin;

  // Resolve the user's balance of the current input asset from the wallet.
  Future<void> _loadBalance() async {
    final asset = _fromAsset;
    if (_loadingBal) return;
    setState(() {
      _loadingBal = true;
      if (_balFor != asset) _fromBalance = null;
    });
    double? bal;
    AssetRef? ref;
    try {
      final mc = context.read<MultichainController>();
      final chain = _chainForCoin(asset);
      if (chain != null) {
        final List<Balance> bals = await mc.balancesFor(chain);
        final want = asset.toUpperCase();
        Balance? match;
        for (final b in bals) {
          if ((b.asset.symbol).toUpperCase() == want) {
            match = b;
            break;
          }
        }
        match ??= _isTokenCoin(asset) ? null : (bals.isNotEmpty ? bals.first : null);
        if (match != null) {
          final raw = BigInt.tryParse(match.confirmed) ?? BigInt.zero;
          final dec = match.asset.decimals;
          bal = raw.toDouble() / math.pow(10, dec);
          ref = match.asset;
        } else {
          bal = 0;
        }
        // Capture the chain's NATIVE balance too — a token swap still needs it
        // for gas, and we warn when it's missing.
        for (final x in bals) {
          if (x.asset.kind == 'native') {
            final raw = BigInt.tryParse(x.confirmed) ?? BigInt.zero;
            _nativeGasBal = raw.toDouble() / math.pow(10, x.asset.decimals);
            _nativeSym = x.asset.symbol.toUpperCase();
            break;
          }
        }
      }
    } catch (_) {
      bal = null;
    }
    if (!mounted) return;
    setState(() {
      _fromBalance = bal;
      _fromAssetRef = ref;
      _balFor = asset;
      _loadingBal = false;
    });
  }

  void _fillPct(double pct) {
    final bal = _fromBalance ?? 0;
    if (bal <= 0) return;
    double amt;
    if (pct >= 0.999 && !_isTokenCoin(_fromAsset)) {
      amt = (bal - _gasReserve(_fromAsset)).clamp(0.0, bal);
    } else {
      amt = bal * pct;
    }
    _amt.text = _trimAmt(amt);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final svc = context.watch<LiquidityService>();
    if (!svc.ready) return const _LiquidityLoading();

    final amount = double.tryParse(_amt.text.trim()) ?? 0;
    final from = _blockToCoin ? 'BLOCK' : _coin;
    final to = _blockToCoin ? _coin : 'BLOCK';
    final q = amount > 0 ? svc.quote(from, to, amount) : null;
    final ready = q != null && q.ok && !_swapping;

    return BkScaffold.slivers(
      title: 'Liquidity',
      subtitle: 'Swap BLOCK against the reserves that bot fees fund.',
      actions: [
        BkIconButton(
          icon: Icons.refresh_rounded,
          tooltip: 'Refresh coin prices',
          color: Bk.textSecondary,
          onPressed: () => svc.refreshPrices(),
        ),
      ],
      onRefresh: () => svc.refreshPrices(),
      footer: BkButton.primary(
        label: amount <= 0
            ? 'Enter an amount'
            : _blockToCoin
                ? 'Swap BLOCK for $_coin'
                : 'Swap $_coin for BLOCK',
        loading: _swapping,
        onPressed: ready ? () => _doSwap(svc, from, to, amount) : null,
        disabledReason: amount <= 0
            ? 'Type how much $from you want to swap.'
            : (q?.reason ?? 'This swap cannot be filled right now.'),
      ),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _TreasuryCard(svc: svc),
              const BkSectionHeader(
                title: 'Swap',
                subtitle: 'Fills against the coin reserve, not an order book.',
              ),
              BkTileGroup(children: [
                BkTile(
                  iconName: 'coin',
                  title: 'Swap with $_coin',
                  subtitle: svc.availableLiquidityUsd(_coin) > 0.01
                      ? '${_fmtUsd(svc.availableLiquidityUsd(_coin))} of $_coin available'
                      : 'No $_coin liquidity yet — bot fees fund it',
                  onTap: _pickCoin,
                ),
              ]),
              BkSpace.gapLg,
              BkCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    BkSegmented<bool>(
                      label: 'Direction',
                      value: _blockToCoin,
                      segments: const [
                        BkSegment(value: true, label: 'Sell BLOCK'),
                        BkSegment(value: false, label: 'Buy BLOCK'),
                      ],
                      onChanged: (v) {
                        setState(() => _blockToCoin = v);
                        _loadBalance();
                      },
                    ),
                    BkSpace.gapLg,
                    BkField(
                      label: 'You pay ($from)',
                      controller: _amt,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
                      ],
                      onChanged: (_) => setState(() {}),
                      hintText: '0.0',
                      mono: true,
                      errorText: (q != null && !q.ok) ? q.reason : null,
                    ),
                    BkSpace.gapSm,
                    _balanceRow(from),
                    BkSpace.gapLg,
                    BkKeyValue(
                      label: 'You receive',
                      emphasize: true,
                      value: BkAmount(
                        amount: (q != null && q.ok) ? _fmtAmt(q.amountOut) : '0',
                        symbol: to,
                        chain: _chainForCoin(to),
                        size: BkAmountSize.title,
                        alignEnd: true,
                        approximate: true,
                        color: (q != null && q.ok) ? null : Bk.textTertiary,
                      ),
                    ),
                    if (q != null && q.ok) ...[
                      const BkDivider(),
                      _rateImpactRow(svc, q),
                    ],
                    BkSpace.gapMd,
                    BkNotice(
                      message: svc.onchainSettlement
                          ? 'Confirm once and the wallet deposits your $from and '
                              'the treasury pays out $to on-chain. Nothing moves '
                              'until you approve the deposit.'
                          : 'Preview mode — swaps run against the in-wallet '
                              'treasury model. Reserves are simulated (seeded + '
                              'fee-funded), not yet on-chain custodial liquidity.',
                      tone: svc.onchainSettlement ? BkTone.info : BkTone.warn,
                      icon: svc.onchainSettlement
                          ? Icons.verified_outlined
                          : Icons.science_outlined,
                    ),
                  ],
                ),
              ),
              const BkSectionHeader(
                title: 'Hot wallets',
                subtitle: 'Fee-funded reserves supplying BLOCK ↔ coin liquidity.',
              ),
              _PoolList(svc: svc),
              BkSpace.gapXl,
            ],
          ),
        ),
      ],
    );
  }

  /// How far this trade moves the BLOCK ↔ coin rate. Shown as a percentage
  /// only: a BLOCK fill PRICE in dollars is exactly what this app never shows.
  Widget _rateImpactRow(LiquidityService svc, SwapQuote q) {
    final spot = q.blockPriceUsd;
    final cu = svc.priceOf(_coin) > 0 ? svc.priceOf(_coin) : 1.0;
    final eff = _blockToCoin
        ? (q.amountOut * cu) / q.amountIn // BLOCK→coin: value out / BLOCK in
        : (q.amountIn * cu) / q.amountOut; // coin→BLOCK: value in / BLOCK out
    final pct = spot > 0 ? (eff / spot - 1) * 100 : 0.0;
    if (pct.abs() < 0.01) {
      return const BkKeyValue(
        label: 'Rate impact',
        hint: 'How much this trade moves the BLOCK rate',
        text: 'Under 0.01%',
      );
    }
    final up = pct > 0;
    return BkKeyValue(
      label: 'Rate impact',
      hint: up
          ? 'This trade pushes the BLOCK rate up'
          : 'This trade moves the BLOCK rate down',
      text: '${up ? '+' : '−'}${pct.abs().toStringAsFixed(pct.abs() >= 1 ? 1 : 2)}%',
      valueColor: up ? Bk.statusGood : Bk.textSecondary,
    );
  }

  Future<void> _pickCoin() async {
    final svc = context.read<LiquidityService>();
    // Sort the pickable coins by how much liquidity each pool actually has — the
    // deepest first — so the user sees where a swap will fill best.
    final coins = [...kPairableCoins]
      ..sort((a, b) => svc.availableLiquidityUsd(b).compareTo(svc.availableLiquidityUsd(a)));
    final picked = await bkShowSheet<String>(
      context,
      title: 'Swap with',
      subtitle: 'Deepest reserves first — a deeper pool fills at a better rate.',
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkTileGroup(children: [
            for (final c in coins)
              BkTile(
                title: c,
                subtitle: svc.availableLiquidityUsd(c) > 0.01
                    ? (svc.onchainBalanceOf(c) != null
                        ? '${_fmtAmt(svc.pool.reserves[c] ?? 0)} $c on the ledger · '
                            '${_fmtAmt(svc.onchainBalanceOf(c)!)} on-chain'
                        : '${_fmtAmt(svc.pool.reserves[c] ?? 0)} $c in the pool')
                    : 'No liquidity yet — bot fees fund it',
                value: svc.availableLiquidityUsd(c) > 0.01
                    ? _fmtUsd(svc.availableLiquidityUsd(c))
                    : '—',
                valueSub: 'available',
                onTap: () => Navigator.of(sheetCtx).pop(c),
              ),
          ]),
          BkSpace.gapSm,
        ],
      ),
    );
    if (picked != null && mounted) {
      setState(() => _coin = picked);
      if (!_blockToCoin) _loadBalance(); // the coin is the input asset
    }
  }

  // Balance of the input asset + gas-aware 25/50/100% autofills.
  Widget _balanceRow(String from) {
    final chainKnown = _chainForCoin(from) != null;
    final bal = _fromBalance;
    final loading = _loadingBal && _balFor != from;
    final enabled = (bal ?? 0) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('Your balance', style: BkType.labelSm),
            BkSpace.hSm,
            Flexible(
              child: loading
                  ? const BkSkeleton(width: 70, height: 12)
                  : !chainKnown || bal == null
                      ? const Text('Not in this wallet', style: BkType.bodySm)
                      : Text(
                          '${_trimAmt(bal)} $from',
                          overflow: TextOverflow.ellipsis,
                          style: BkType.amountSm
                              .copyWith(color: Bk.textPrimary),
                        ),
            ),
          ],
        ),
        BkSpace.gapSm,
        Row(
          children: [
            for (final p in const [0.25, 0.5, 1.0])
              Padding(
                padding: const EdgeInsets.only(right: BkSpace.sm),
                child: BkChip(
                  label: p >= 1.0 ? 'Max' : '${(p * 100).round()}%',
                  onTap: enabled ? () => _fillPct(p) : null,
                ),
              ),
          ],
        ),
        if (enabled && !_isTokenCoin(from) && _gasReserve(from) > 0) ...[
          BkSpace.gapXs,
          Text(
            'Max keeps ${_trimAmt(_gasReserve(from))} $from back for the network fee.',
            style: BkType.caption,
          ),
        ],
        // GAS CHECK: a token swap (USDC/USDT/DAI…) pays its network fee in the
        // chain's NATIVE coin — warn loudly when the user doesn't hold enough.
        if (_isTokenCoin(from) &&
            _balFor == from &&
            _nativeGasBal != null &&
            _nativeSym.isNotEmpty &&
            _nativeGasBal! < _gasReserve(_nativeSym)) ...[
          BkSpace.gapSm,
          BkNotice(
            message: 'Not enough $_nativeSym for the network fee. You hold '
                '${_trimAmt(_nativeGasBal!)} $_nativeSym but sending $from needs '
                'about ${_trimAmt(_gasReserve(_nativeSym))}. Top up $_nativeSym first.',
            tone: BkTone.bad,
            icon: Icons.local_gas_station_outlined,
          ),
        ],
      ],
    );
  }

  Future<void> _doSwap(
      LiquidityService svc, String from, String to, double amount) async {
    // On-chain gate live → real settlement: deposit the input asset to the
    // treasury hot wallet, then /settle pays out the output asset.
    if (svc.onchainSettlement) {
      final coin = from == 'BLOCK' ? to : from;
      if (!svc.coinSettlesOnchain(coin)) {
        bkSnack(
          context,
          '$coin does not settle on-chain yet',
          tone: BkTone.warn,
          fix: 'BLOCK ↔ ${svc.settleableLabel} settle today — pick one of those.',
        );
        return;
      }
      await _doOnchainSwap(svc, from, to, amount);
      return;
    }
    // Gate off → authoritative accounting preview (no funds move).
    setState(() => _swapping = true);
    final q = await svc.swap(from, to, amount);
    if (!mounted) return;
    setState(() => _swapping = false);
    if (q.ok) {
      _amt.clear();
      setState(() {});
      bkSnack(
        context,
        'Swapped ${_fmtAmt(q.amountIn)} $from for ${_fmtAmt(q.amountOut)} $to',
        tone: BkTone.good,
        fix: 'Preview mode — no funds moved on-chain.',
      );
    } else {
      bkSnack(context, q.reason ?? 'The swap could not be filled',
          tone: BkTone.bad, fix: 'Try a smaller amount or a deeper pool.');
    }
  }

  Future<void> _doOnchainSwap(
      LiquidityService svc, String from, String to, double amount) async {
    // Where the PAYOUT (the `to` asset) should land = the user's wallet address
    // on the output asset's chain.
    final payoutChain = _chainForCoin(to);
    if (payoutChain == null) {
      bkSnack(context, 'No wallet address for $to',
          tone: BkTone.bad, fix: 'Pick a coin this wallet holds a chain for.');
      return;
    }
    setState(() => _swapping = true);
    String? receive;
    try {
      final acct = await context.read<MultichainController>().addressFor(payoutChain);
      receive = acct?.address;
    } catch (_) {}
    if (!mounted) return;
    if (receive == null || receive.isEmpty) {
      setState(() => _swapping = false);
      bkSnack(context, 'Could not work out your $to receive address',
          tone: BkTone.bad,
          fix: 'Unlock the multi-chain vault in Accounts, then try again.');
      return;
    }
    final receiveAddr = receive;
    final rec = await svc.startOnchainSwap(from, to, amount, receiveAddr);
    if (!mounted) return;
    if (rec == null || rec['ok'] == false || rec['status'] == null) {
      setState(() => _swapping = false);
      bkSnack(context, '${rec?['reason'] ?? rec?['error'] ?? 'Swap unavailable'}',
          tone: BkTone.bad, fix: 'Nothing was sent. Try again in a moment.');
      return;
    }
    final depositAddress = '${rec['depositAddress'] ?? svc.depositAddressFor(from) ?? ''}';
    if (depositAddress.isEmpty) {
      setState(() => _swapping = false);
      bkSnack(context, 'The treasury deposit wallet is not ready',
          tone: BkTone.warn, fix: 'Nothing was sent. Try again later.');
      return;
    }
    final id = '${rec['id']}';
    final amountIn = (rec['amountIn'] as num?)?.toDouble() ?? amount;
    final amountOut = (rec['amountOut'] as num?)?.toDouble() ?? 0;
    final depositChain = _chainForCoin(from)!;

    // Resolve the exact asset to send: the one loaded for the balance (correct
    // token contract + decimals), else the chain's native coin.
    final mc = context.read<MultichainController>();
    final isNative = !_isTokenCoin(from);
    AssetRef? assetRef = (_balFor == from) ? _fromAssetRef : null;
    if (!isNative && assetRef == null) {
      // Fetch the token ref if we don't already hold it.
      try {
        final bals = await mc.balancesFor(depositChain);
        for (final b in bals) {
          if (b.asset.symbol.toUpperCase() == from.toUpperCase()) {
            assetRef = b.asset;
            break;
          }
        }
      } catch (_) {}
      if (!mounted) return;
      if (assetRef == null) {
        setState(() => _swapping = false);
        bkSnack(context, 'Could not find $from to deposit',
            tone: BkTone.bad,
            fix: 'Refresh your balances in Accounts, then try again.');
        return;
      }
    }
    // Decimals come from the resolved asset, else the deposit chain's NATIVE coin
    // (SOL = 9, BLOCK = 8, ETH = 18…) — never a hard-coded 18, which would have
    // scaled a native SOL deposit by 10^9.
    final dec = assetRef?.decimals ?? mc.registry.get(depositChain).native.decimals;
    final amountBase = _toBaseUnits(amountIn, dec);

    // THE pre-sign security gate — every value-moving send must clear it.
    final approved = await reviewSend(
      context,
      chain: depositChain,
      to: depositAddress,
      amount: amountBase,
      asset: (assetRef ?? mc.registry.get(depositChain).native).toJson(),
      title: 'Confirm swap deposit',
      previewHeader: 'Deposit $from to Blockle Liquidity',
      resolvedAddress: shortSendAddr(depositAddress),
    );
    if (!mounted) return;
    setState(() => _swapping = false);
    if (!approved) {
      bkSnack(context, 'Swap cancelled — nothing was sent',
          tone: BkTone.neutral);
      return;
    }

    // Build + broadcast the deposit automatically, then auto-settle.
    _amt.clear();
    setState(() {});
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Bk.scrim,
      builder: (_) => _AutoSettleSheet(
        svc: svc,
        mc: mc,
        id: id,
        from: from,
        to: to,
        amountIn: amountIn,
        amountOut: amountOut,
        depositChain: depositChain,
        depositAddress: depositAddress,
        assetRef: isNative ? null : assetRef,
        amountBase: amountBase,
      ),
    );
    if (mounted) _loadBalance();
  }

  // Whole units → base-unit integer string for [decimals] places.
  static String _toBaseUnits(double amount, int decimals) {
    final s = amount.toStringAsFixed(decimals);
    final parts = s.split('.');
    final whole = BigInt.parse(parts[0]);
    final frac = parts.length > 1 ? parts[1].padRight(decimals, '0').substring(0, decimals) : '';
    final scaled = whole * BigInt.from(10).pow(decimals) + (frac.isEmpty ? BigInt.zero : BigInt.parse(frac));
    return scaled.toString();
  }
}

/// The designed loading state: the shape of the page, before the treasury
/// answers.
class _LiquidityLoading extends StatelessWidget {
  const _LiquidityLoading();

  @override
  Widget build(BuildContext context) => const BkScaffold(
        title: 'Liquidity',
        subtitle: 'Swap BLOCK against the reserves that bot fees fund.',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkSkeleton(width: 110, height: 12),
                  SizedBox(height: BkSpace.md),
                  BkSkeleton(width: 180, height: 36),
                  SizedBox(height: BkSpace.lg),
                  BkSkeleton(height: 12),
                ],
              ),
            ),
            SizedBox(height: BkSpace.xl),
            BkCard(padding: EdgeInsets.zero, child: _SkeletonTiles()),
          ],
        ),
      );
}

/// `BkSkeleton.tiles()` as a const-constructible widget, so the loading page
/// above can stay a single const tree.
class _SkeletonTiles extends StatelessWidget {
  const _SkeletonTiles();
  @override
  Widget build(BuildContext context) => BkSkeleton.tiles(count: 3);
}

/// Treasury summary. The hero figure is the treasury's BLOCK holding — in
/// BLOCK. Coin-side numbers (fees collected) are USD, which is allowed; the
/// BLOCK side never is.
class _TreasuryCard extends StatelessWidget {
  const _TreasuryCard({required this.svc});
  final LiquidityService svc;

  @override
  Widget build(BuildContext context) {
    // Prefer the REAL on-chain custodial balance when the server reports it;
    // fall back to the accounting treasury figure otherwise.
    final onchainBal = svc.blockOnchainBalance;
    final treasury = onchainBal ?? svc.pool.blockTreasury;
    final pools = svc.pool.reserves.values.where((v) => v > 1e-9).length;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: BkAmount(
                  amount: _fmtAmt(treasury),
                  symbol: 'BLOCK',
                  chain: 'block',
                  size: BkAmountSize.hero,
                  label: onchainBal != null
                      ? 'Treasury BLOCK · on-chain'
                      : 'Treasury BLOCK · ledger',
                ),
              ),
              BkSpace.hSm,
              BkBadge(
                label: svc.serverBacked ? 'Shared treasury' : 'Local preview',
                tone: svc.serverBacked ? BkTone.good : BkTone.warn,
                dot: true,
              ),
            ],
          ),
          BkSpace.gapLg,
          BkKeyValue(
            label: 'Fees collected',
            hint: 'Every bot trade pays 0.05% into these reserves',
            text: _fmtUsd(svc.pool.totalFeesUsd),
          ),
          const BkDivider(),
          BkKeyValue(
            label: 'Coins with reserves',
            text: '$pools',
          ),
        ],
      ),
    );
  }
}

// Fully-automatic on-chain settlement: builds + broadcasts the deposit from the
// user's wallet (the security gate already cleared), then polls /settle until the
// payout lands. If the deposit hasn't confirmed within the window (BLOCK blocks
// are ~10 min), it's registered as a pending settlement that completes
// automatically later — the user never copies an address or a txid.
class _AutoSettleSheet extends StatefulWidget {
  const _AutoSettleSheet({
    required this.svc,
    required this.mc,
    required this.id,
    required this.from,
    required this.to,
    required this.amountIn,
    required this.amountOut,
    required this.depositChain,
    required this.depositAddress,
    required this.assetRef,
    required this.amountBase,
  });
  final LiquidityService svc;
  final MultichainController mc;
  final String id;
  final String from;
  final String to;
  final double amountIn;
  final double amountOut;
  final String depositChain;
  final String depositAddress;
  final AssetRef? assetRef; // null = native coin
  final String amountBase;

  @override
  State<_AutoSettleSheet> createState() => _AutoSettleSheetState();
}

enum _Phase { sending, settling, done, pending, error }

class _AutoSettleSheetState extends State<_AutoSettleSheet> {
  _Phase _phase = _Phase.sending;
  String _status = 'Signing and broadcasting your deposit…';
  String? _depositTxid;
  String? _payoutTxid;
  String? _error;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }

  Future<void> _run() async {
    // 1) Build + broadcast the deposit from the user's own wallet.
    String txid;
    try {
      final adapter = widget.mc.registry.get(widget.depositChain);
      final acct = await widget.mc.accounts.accountFor(widget.depositChain);
      final built = await adapter.buildSend(
        acct,
        SendRequest(
          to: widget.depositAddress,
          amount: widget.amountBase,
          asset: widget.assetRef, // null = native
        ),
      );
      final res = await adapter.broadcast(built);
      txid = res.txid;
      if (txid.isEmpty) throw Exception('no deposit txid');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.error;
        _error = 'Deposit failed: ${e.toString().replaceFirst('Exception: ', '')}';
      });
      return;
    }
    _depositTxid = txid;
    // Persist immediately so the payout completes even if the app is closed.
    await widget.svc.addPendingSettlement({
      'id': widget.id,
      'depositTxid': txid,
      'from': widget.from,
      'to': widget.to,
      'amountOut': widget.amountOut,
    });
    if (!mounted) return;
    setState(() {
      _phase = _Phase.settling;
      _status = 'Deposit sent. Waiting for confirmation, then paying out…';
    });

    // 2) Poll /settle until the payout lands or the window elapses.
    const maxTries = 10;
    for (var i = 0; i < maxTries && !_closed; i++) {
      final r = await widget.svc.settle(widget.id, txid);
      if (!mounted) return;
      final st = '${r['status'] ?? ''}';
      if (st == 'settled') {
        await widget.svc.resumePendingSettlements(); // drops it from pending
        if (!mounted) return;
        setState(() {
          _phase = _Phase.done;
          _payoutTxid = '${r['payoutTxid'] ?? ''}';
        });
        return;
      }
      if (st == 'refunded') {
        // The payout truly failed (after retries); the server sent the deposit
        // back to the depositing address and reverted the swap.
        await widget.svc.resumePendingSettlements(); // drops it from pending
        if (!mounted) return;
        setState(() {
          _phase = _Phase.error;
          _error = 'The payout could not be made, so your ${widget.from} deposit was refunded'
              '${r['refundTxid'] != null ? ' (tx ${'${r['refundTxid']}'.length > 18 ? '${r['refundTxid']}'.substring(0, 18) : r['refundTxid']}…)' : ''}. '
              'Nothing was lost.';
        });
        return;
      }
      if (st == 'unsupported' || st == 'failed' || '${r['error'] ?? ''}'.contains('unknown swap')) {
        setState(() {
          _phase = _Phase.error;
          _error = '${r['reason'] ?? r['error'] ?? 'Settlement failed'}';
        });
        return;
      }
      // still 'awaiting-deposit' / 'paying' → wait and retry. Surface the
      // server's reason (e.g. "deposit not confirmed yet", or a payout that was
      // rejected and will be retried) so a stall is never a silent spinner.
      final why = '${r['reason'] ?? r['error'] ?? ''}'.trim();
      setState(() => _status = st == 'paying'
          ? 'Deposit confirmed — paying out your ${widget.to}… (${i + 1} of $maxTries)'
          : st == 'refund-pending'
              ? 'Payout failed — refunding your ${widget.from} deposit… (${i + 1} of $maxTries)${why.isNotEmpty ? ' — $why' : ''}'
              : 'Confirming the deposit… (${i + 1} of $maxTries)${why.isNotEmpty ? ' — $why' : ''}');
      await Future<void>.delayed(const Duration(seconds: 15));
    }
    // Didn't confirm in-window — it stays pending and auto-completes later.
    if (!mounted) return;
    setState(() {
      _phase = _Phase.pending;
      _status = 'Deposit broadcast. Your ${widget.to} arrives automatically once '
          'the deposit confirms — you can close this.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final done = _phase == _Phase.done;
    final err = _phase == _Phase.error;
    final busy = _phase == _Phase.sending || _phase == _Phase.settling;
    // Closeable once the deposit is broadcast — it finishes automatically.
    final canClose = _phase != _Phase.sending;

    return BkSheet(
      title: done
          ? 'Swap complete'
          : err
              ? 'Swap failed'
              : _phase == _Phase.pending
                  ? 'Deposit sent'
                  : 'Swapping…',
      subtitle: '${_fmtAmt(widget.amountIn)} ${widget.from} → '
          '${_fmtAmt(widget.amountOut)} ${widget.to}',
      showClose: canClose,
      actions: busy
          ? null
          : BkButton.primary(
              label: done ? 'Done' : 'Close',
              onPressed: () => Navigator.of(context).pop(),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (busy)
            Row(
              children: [
                const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Bk.brand),
                ),
                BkSpace.hMd,
                Expanded(child: Text(_status, style: BkType.body)),
              ],
            )
          else if (done) ...[
            BkNotice(
              message: '${_fmtAmt(widget.amountOut)} ${widget.to} was sent to '
                  'your wallet.',
              tone: BkTone.good,
              icon: Icons.check_circle_outline_rounded,
            ),
            if ((_payoutTxid ?? '').isNotEmpty) ...[
              BkSpace.gapMd,
              _TxRow(
                label: 'Payout transaction',
                value: _payoutTxid!,
                chain: _chainForCoin(widget.to),
              ),
            ],
          ] else if (_phase == _Phase.pending) ...[
            BkNotice(
              message: _status,
              tone: BkTone.info,
              icon: Icons.schedule_rounded,
            ),
            if ((_depositTxid ?? '').isNotEmpty) ...[
              BkSpace.gapMd,
              _TxRow(
                label: 'Deposit transaction',
                value: _depositTxid!,
                chain: _chainForCoin(widget.from),
              ),
            ],
          ] else ...[
            BkErrorBanner(
              message: _error ?? 'Something went wrong',
              fix: (_depositTxid ?? '').isNotEmpty
                  ? 'Your deposit was broadcast and still settles automatically '
                      'once it confirms. Nothing else is needed from you.'
                  : 'Nothing left your wallet. You can try the swap again.',
            ),
            if ((_depositTxid ?? '').isNotEmpty) ...[
              BkSpace.gapMd,
              _TxRow(
                label: 'Deposit transaction',
                value: _depositTxid!,
                chain: _chainForCoin(widget.from),
              ),
            ],
          ],
          BkSpace.gapSm,
        ],
      ),
    );
  }
}

/// A transaction id with the two things a person wants to do with one: copy it,
/// or open it in an explorer.
class _TxRow extends StatelessWidget {
  const _TxRow({required this.label, required this.value, this.chain});
  final String label;
  final String value;
  final String? chain;

  @override
  Widget build(BuildContext context) => BkCard(
        tone: BkCardTone.nested,
        padding: const EdgeInsets.fromLTRB(
            BkSpace.md, BkSpace.sm, BkSpace.xs, BkSpace.sm),
        radius: BkRadius.md,
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: BkType.labelSm),
                  const SizedBox(height: BkSpace.xxs),
                  Text(value,
                      overflow: TextOverflow.ellipsis, style: BkType.mono),
                ],
              ),
            ),
            if (chain != null)
              BkIconButton(
                icon: Icons.open_in_new_rounded,
                tooltip: 'View on explorer',
                color: Bk.brand,
                onPressed: () {
                  final u = context
                      .read<MultichainController>()
                      .explorerTxUrl(chain!, value);
                  if (u != null) openExternal(u);
                },
              ),
            BkIconButton(
              icon: Icons.copy_rounded,
              tooltip: 'Copy $label',
              color: Bk.textSecondary,
              onPressed: () {
                Clipboard.setData(ClipboardData(text: value));
                bkSnack(context, '$label copied', tone: BkTone.good);
              },
            ),
          ],
        ),
      );
}

/// The per-coin hot wallets: what each reserve holds, and whether the real
/// on-chain balance backs the ledger figure.
class _PoolList extends StatelessWidget {
  const _PoolList({required this.svc});
  final LiquidityService svc;

  @override
  Widget build(BuildContext context) {
    final entries = svc.pool.reserves.entries.where((e) => e.value > 1e-9).toList()
      ..sort((a, b) => svc.availableLiquidityUsd(b.key).compareTo(svc.availableLiquidityUsd(a.key)));
    if (entries.isEmpty) {
      return const BkCard(
        child: BkEmptyState(
          compact: true,
          icon: Icons.water_drop_outlined,
          headline: 'No reserves yet',
          body: 'Run a trading bot and its 0.05% fees seed the first hot wallet '
              'here. Until then there is nothing to swap against.',
        ),
      );
    }
    return BkTileGroup(children: [
      for (final e in entries)
        BkTile(
          iconName: 'coin',
          title: 'BLOCK / ${e.key}',
          subtitle: _subtitleFor(e.key, e.value),
          value: _fmtUsd(svc.availableLiquidityUsd(e.key)),
          valueSub: 'fees ${_fmtUsd(svc.pool.feesUsd[e.key] ?? 0)}',
        ),
    ]);
  }

  /// Ledger reserve vs the hot wallet's REAL on-chain balance. A shortfall
  /// (real < ledger) is called out — swaps are capped by the real balance, so
  /// that is what is actually payable.
  String _subtitleFor(String coin, double ledger) {
    final real = svc.onchainBalanceOf(coin);
    if (real == null) return '${_fmtAmt(ledger)} $coin in reserve';
    final short = real < ledger;
    return '${_fmtAmt(ledger)} on the ledger · ${_fmtAmt(real)} on-chain'
        '${short ? ' — needs funding' : ''}';
  }
}
