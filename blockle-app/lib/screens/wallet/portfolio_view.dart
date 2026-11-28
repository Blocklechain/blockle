// portfolio_view.dart — the PORTFOLIO home (docs/design/wallet "PORTFOLIO").
// Net-worth hero + the daily-snapshot trend line, a by-chain breakdown (one
// value axis, one hue — share is encoded by bar LENGTH, not by a generated
// colour), and the holdings list with unpriced tokens shown but NOT counted.
// Every row taps through to that asset's detail surface.
//
// All data is the REAL portfolio engine (portfolio.dart) over the live mark
// source — nothing mocked, nothing guessed. BLOCK-denominated holdings never
// show a fiat figure: `BkAmount` drops it structurally.
//
// Built entirely on the shared kit (lib/ui) — see lib/ui/README.md.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../multichain/chains/chain_adapter.dart' show formatUnits;
import '../../multichain/denomination.dart' show isBlockDenominated;
import '../../multichain/portfolio.dart' as pf;
import '../../state/app_state.dart';
import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/charts/sparkline.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import '../../widgets/chain_icon.dart';
import '../moonpay_swap.dart';
import 'wallet_widgets.dart';

class PortfolioView extends StatefulWidget {
  const PortfolioView({super.key, required this.onSend});

  /// Opens the real send flow. Pass [chain] to skip the "which chain?" step —
  /// an asset row already knows the answer.
  final void Function({String? chain}) onSend;

  @override
  State<PortfolioView> createState() => _PortfolioViewState();
}

class _PortfolioViewState extends State<PortfolioView> {
  late Future<pf.Portfolio> _future;

  @override
  void initState() {
    super.initState();
    _future = context.read<WalletController>().loadPortfolio();
  }

  void _reload() => setState(() {
        _future = context.read<WalletController>().loadPortfolio();
      });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: BkPullToRefresh(
            onRefresh: () async => _reload(),
            child: FutureBuilder<pf.Portfolio>(
              future: _future,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return _loading();
                }
                if (snap.hasError || snap.data == null) {
                  return _errorState('${snap.error ?? 'no portfolio returned'}');
                }
                return BkFadeIn(child: _body(snap.data!));
              },
            ),
          ),
        ),
        BkFooterBar(
          child: BkButton.primary(
            label: 'Send',
            icon: Icons.north_east_rounded,
            onPressed: () => widget.onSend(),
          ),
        ),
      ],
    );
  }

  // ---- the page ------------------------------------------------------------

  Widget _body(pf.Portfolio p) {
    final wc = context.read<WalletController>();
    final spark = wc.nwSpark();
    // BLOCK-denominated holdings (native BLOCK + BLOCK-20/USDB + WBLOCK) are not
    // "unpriced" — they are priced in BLOCK, never USD. Count them separately so
    // they are not mislabeled as unpriced in the net-worth footnote.
    final blockCount = p.unpriced
        .where((u) => isBlockDenominated(
            chain: '${u['chain']}', symbol: '${u['symbol']}'))
        .length;
    final unpricedCount = p.unpriced.length - blockCount;

    return ListView(
      padding: const EdgeInsets.fromLTRB(
          BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
      children: [
        _hero(p, spark, unpricedCount),
        BkSpace.gapXl,
        _byChain(p),
        BkSectionHeader(
          title: 'Holdings',
          subtitle: p.holdings.isEmpty
              ? null
              : '${p.holdings.length} ${p.holdings.length == 1 ? 'asset' : 'assets'} · tap one for details',
        ),
        if (p.holdings.isEmpty)
          BkCard(
            padding: EdgeInsets.zero,
            child: BkEmptyState(
              compact: true,
              icon: Icons.account_balance_wallet_outlined,
              headline: 'Nothing here yet',
              body: 'Your coins and tokens appear here once you hold some — '
                  'or once the multi-chain vault is unlocked.',
              actionLabel: 'Open accounts',
              onAction: () => context.read<AppState>().setTab(1),
            ),
          )
        else
          BkTileGroup(
            children: [
              for (final h in p.holdings) _holdingTile(h),
            ],
          ),
        BkSpace.gapLg,
        _footnotes(unpricedCount, blockCount),
      ],
    );
  }

  Widget _hero(pf.Portfolio p, List<double> spark, int unpriced) {
    return BkCard(
      padding: const EdgeInsets.fromLTRB(
          BkSpace.lg, BkSpace.xl, BkSpace.lg, BkSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The one hero amount on this screen.
          BkAmount(
            amount: walletFormatUsd(p.totalUsd),
            symbol: '',
            showTicker: false,
            size: BkAmountSize.hero,
            label: 'Net worth · all chains',
          ),
          BkSpace.gapMd,
          _changeLine(spark, unpriced),
          BkSpace.gapLg,
          if (spark.length >= 2) ...[
            BkSparkline(
              values: spark,
              height: 72,
              // The shape IN WORDS. A trend carried only by up-green /
              // down-red is a trend some people cannot read at all.
              semanticsLabel: 'Net worth, '
                  '${spark.last >= spark.first ? 'up' : 'down'} over the last '
                  '${spark.length} daily snapshots',
            ),
            BkSpace.gapXs,
            Text(
              '${spark.length} daily snapshots, oldest to newest',
              style: BkType.caption,
            ),
          ] else
            const BkCard(
              tone: BkCardTone.sunken,
              padding: EdgeInsets.all(BkSpace.md),
              child: Text(
                'The trend line needs a few days of snapshots. One is taken '
                'automatically each day you open the wallet.',
                style: BkType.caption,
              ),
            ),
          BkSpace.gapLg,
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Receive',
                  icon: Icons.south_west_rounded,
                  size: BkButtonSize.compact,
                  onPressed: () => context.read<AppState>().setTab(1),
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: BkButton.secondary(
                  label: 'Swap',
                  icon: Icons.swap_horiz_rounded,
                  size: BkButtonSize.compact,
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                          builder: (_) => const MoonPaySwapScreen())),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Today's change, from the last two daily snapshots. Honest: when there is
  /// only one snapshot it says so instead of showing 0.00%.
  Widget _changeLine(List<double> spark, int unpriced) {
    final bits = <Widget>[];
    if (spark.length >= 2) {
      final prev = spark[spark.length - 2];
      final now = spark.last;
      final d = now - prev;
      final pct = prev != 0 ? d / prev * 100 : 0;
      final color =
          d > 0 ? Bk.statusGood : (d < 0 ? Bk.statusBad : Bk.textSecondary);
      bits.addAll([
        Icon(
          d > 0
              ? Icons.trending_up_rounded
              : (d < 0 ? Icons.trending_down_rounded : Icons.trending_flat_rounded),
          size: 15,
          color: color,
        ),
        BkSpace.hXs,
        Text(
          '${d >= 0 ? '+' : '-'}${pct.abs().toStringAsFixed(2)}%',
          style: BkType.amountSm.copyWith(color: color),
        ),
        BkSpace.hSm,
        Flexible(
          child: Text(
            '${d >= 0 ? '+' : '-'}${walletFormatUsd(d.abs())} today',
            style: BkType.caption,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ]);
    } else {
      bits.add(const Flexible(
        child: Text('First snapshot taken — no change to show yet.',
            style: BkType.caption, overflow: TextOverflow.ellipsis),
      ));
    }
    if (unpriced > 0) {
      bits.addAll([
        BkSpace.hSm,
        BkBadge(
          label: '$unpriced not counted',
          tone: BkTone.warn,
          icon: Icons.info_outline_rounded,
        ),
      ]);
    }
    return Row(children: bits);
  }

  // ---- by chain ------------------------------------------------------------

  Widget _byChain(pf.Portfolio p) {
    final chains = p.byChain.where((c) => (c['usd'] as num) > 0).toList();
    final wc = context.read<WalletController>();
    if (chains.isEmpty) {
      return const BkCard(
        tone: BkCardTone.sunken,
        child: Row(
          children: [
            Icon(Icons.pie_chart_outline_rounded,
                size: 18, color: Bk.textTertiary),
            BkSpace.hMd,
            Expanded(
              child: Text(
                'Nothing priced yet, so there is no split to show. Priced '
                'assets appear here by chain.',
                style: BkType.bodySm,
              ),
            ),
          ],
        ),
      );
    }
    final top = (chains.first['pct'] as num).toDouble();
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Where your money is', style: BkType.titleSm),
          BkSpace.gapXs,
          const Text('Share of net worth, largest first.',
              style: BkType.caption),
          BkSpace.gapLg,
          for (var i = 0; i < chains.length; i++) ...[
            if (i > 0) BkSpace.gapMd,
            _chainRow(chains[i], wc, top),
          ],
        ],
      ),
    );
  }

  Widget _chainRow(Map<String, dynamic> c, WalletController wc, double topPct) {
    final pct = (c['pct'] as num).toDouble();
    final usd = (c['usd'] as num).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            ChainIcon('${c['chain']}', radius: 9),
            BkSpace.hSm,
            Expanded(
              child: Text(wc.chainLabel('${c['chain']}'),
                  style: BkType.bodySm.copyWith(color: Bk.textPrimary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            ),
            BkSpace.hSm,
            Text(walletFormatUsd(usd), style: BkType.amountSm),
            BkSpace.hSm,
            SizedBox(
              width: 52,
              child: Text('${pct.toStringAsFixed(1)}%',
                  textAlign: TextAlign.right,
                  style: BkType.amountSm.copyWith(color: Bk.textTertiary)),
            ),
          ],
        ),
        BkSpace.gapSm,
        // Length against the LARGEST chain, so the smallest slice is still
        // visible — the percentage beside it carries the absolute share.
        BkMeter(fraction: topPct <= 0 ? 0 : pct / topPct),
      ],
    );
  }

  // ---- holdings ------------------------------------------------------------

  Widget _holdingTile(Map<String, dynamic> h) {
    final wc = context.read<WalletController>();
    final symbol = '${h['symbol']}';
    final chain = '${h['chain']}';
    final asset = (h['asset'] is Map)
        ? (h['asset'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final decimals = (h['decimals'] as num?)?.toInt() ?? 0;
    final amount = _amount('${h['amountBase']}', decimals);
    final priced = h['pricedOk'] == true;
    final usd = priced ? (h['usd'] as num?)?.toDouble() : null;
    // BLOCK-denominated rows (native BLOCK, BLOCK-20/USDB, WBLOCK) are priced in
    // BLOCK, never USD — BkAmount drops the fiat value for them structurally.
    final blockDenom = isBlockDenominated(chain: chain, symbol: symbol);
    final contract = asset['address']?.toString();

    return BkTile(
      leading: AssetIcon(
        chainId: chain,
        symbol: symbol,
        isToken: '${asset['kind'] ?? 'native'}' != 'native',
        logoUri: asset['logo']?.toString(),
        address: contract,
        radius: 17,
      ),
      title: symbol,
      subtitle: wc.chainLabel(chain),
      chevron: false,
      trailing: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          BkAmount(
            amount: amount,
            symbol: symbol,
            chain: chain,
            usd: usd,
            alignEnd: true,
            showTicker: false,
          ),
          if (blockDenom) ...[
            const SizedBox(height: BkSpace.xxs),
            const Text('in BLOCK only', style: BkType.caption),
          ] else if (!priced) ...[
            const SizedBox(height: BkSpace.xs),
            const BkBadge(label: 'No price', tone: BkTone.warn),
          ],
        ],
      ),
      onTap: () {
        final ref = WalletAsset(
          chain: chain,
          symbol: symbol,
          name: asset['name']?.toString(),
          contract: contract,
          decimals: decimals,
          logoUri: asset['logo']?.toString(),
          amount: amount,
        );
        openWalletAsset(context, ref,
            fallback: () => _assetSheet(h, ref, usd: usd, priced: priced));
      },
    );
  }

  /// The fallback detail view for one holding, built only from the numbers
  /// already on this screen. Its one action is the real send flow, with the
  /// chain already chosen — one tap instead of three.
  Future<void> _assetSheet(
    Map<String, dynamic> h,
    WalletAsset ref, {
    double? usd,
    required bool priced,
  }) async {
    final wc = context.read<WalletController>();
    final price = priced ? (h['priceUsd'] as num?)?.toDouble() : null;
    final priceLabel =
        BkFiat.label(price, chain: ref.chain, symbol: ref.symbol);
    final valueLabel = BkFiat.label(usd, chain: ref.chain, symbol: ref.symbol);
    await bkShowSheet<void>(
      context,
      title: ref.name?.isNotEmpty == true ? ref.name! : ref.symbol,
      subtitle: wc.chainLabel(ref.chain),
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkAmount(
            amount: ref.amount ?? '0',
            symbol: ref.symbol,
            chain: ref.chain,
            size: BkAmountSize.title,
            label: 'You hold',
          ),
          BkSpace.gapLg,
          BkKeyValue(label: 'Network', text: wc.chainLabel(ref.chain)),
          if (priceLabel != null)
            BkKeyValue(label: 'Price per ${ref.symbol}', text: priceLabel),
          if (valueLabel != null)
            BkKeyValue(label: 'Value', text: valueLabel, emphasize: true),
          if (priceLabel == null && valueLabel == null)
            BkKeyValue(
              label: 'Value',
              text: '—',
              hint: isBlockDenominated(chain: ref.chain, symbol: ref.symbol)
                  ? 'BLOCK assets are shown in BLOCK — there is no BLOCK/USD rate.'
                  : 'No price source covers this token, so it is not counted.',
            ),
          if ((ref.contract ?? '').isNotEmpty) ...[
            BkSpace.gapSm,
            BkKeyValue(
                label: 'Contract', text: shortAddr(ref.contract!), mono: true),
          ],
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Send ${ref.symbol}',
          icon: Icons.north_east_rounded,
          onPressed: () {
            Navigator.of(sheetCtx).pop();
            widget.onSend(chain: ref.chain);
          },
        ),
      ),
    );
  }

  // ---- footnotes, loading, error ------------------------------------------

  Widget _footnotes(int unpriced, int blockCount) {
    final lines = <String>[
      'Unpriced tokens are shown but never counted in net worth — a balance is '
          'never guessed.${unpriced > 0 ? ' Right now: $unpriced.' : ''}',
      if (blockCount > 0)
        'BLOCK-chain assets are shown in BLOCK. There is no BLOCK/US-dollar '
            'rate, so they are not part of the dollar figure above.',
    ];
    return BkCard(
      tone: BkCardTone.sunken,
      padding: const EdgeInsets.all(BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < lines.length; i++) ...[
            if (i > 0) BkSpace.gapSm,
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(Icons.info_outline_rounded,
                      size: 14, color: Bk.textTertiary),
                ),
                BkSpace.hSm,
                Expanded(child: Text(lines[i], style: BkType.caption)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _loading() => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
        children: [
          const BkCard(
            padding: EdgeInsets.fromLTRB(
                BkSpace.lg, BkSpace.xl, BkSpace.lg, BkSpace.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BkSkeleton(width: 150, height: 11),
                SizedBox(height: BkSpace.md),
                BkSkeleton(width: 220, height: 38, radius: BkRadius.md),
                SizedBox(height: BkSpace.lg),
                BkSkeleton(height: 72, radius: BkRadius.md),
              ],
            ),
          ),
          const BkSectionHeader(title: 'Holdings', subtitle: 'Loading…'),
          BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 4)),
        ],
      );

  Widget _errorState(String detail) => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
        children: [
          BkErrorBanner(
            message: "Couldn't load your portfolio",
            fix: 'Check your connection, then try again. Your coins are safe '
                'either way — this screen only reads balances.',
            detail: detail,
            onRetry: () async => _reload(),
          ),
        ],
      );

  /// Whole-unit display amount from a base-unit string. Exact: the value never
  /// passes through a double on the way to the screen.
  static String _amount(String base, int decimals) {
    try {
      return walletFormatAmount(formatUnits(base, decimals));
    } catch (_) {
      return base;
    }
  }
}
