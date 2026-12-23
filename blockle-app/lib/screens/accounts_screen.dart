// accounts_screen.dart — the multi-chain ACCOUNTS screen.
//
// Lists every chain's address + live balances (incl. ERC-20 USDC/USDT), a
// per-chain Send flow (adapter.buildSend -> review fee/txid -> confirm ->
// broadcast), add-token, and an endpoints settings panel. BLOCK is the only
// chain labelled post-quantum; every other chain is honestly labelled classical
// (secp256k1 / ed25519).
//
// Presentation is built entirely on the shared kit (lib/ui/*): tokens for
// space/colour/type, `BkScaffold` for the page frame, `BkAmount` for every
// number — which is also what structurally enforces the rule that BLOCK and
// BLOCK-20 assets never show a fiat value.

import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';

import '../multichain/chains/chain_adapter.dart';
import '../multichain/chains/registry.dart'
    show CustomNetwork, slugifyNetworkName;
import '../multichain/chains/zkas.dart' show ZkasAdapter, ZkasScanProgress;
import '../multichain/prices.dart';
import '../multichain/security.dart' as sec;
import '../services/moonpay.dart';
import '../services/open_url.dart';
import '../state/multichain_controller.dart';
import '../state/wallet_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import '../widgets/chain_icon.dart';
import 'asset_detail_screen.dart' show AssetDetailScreen;
import 'wallet/security_sheet.dart';

class AccountsScreen extends StatefulWidget {
  const AccountsScreen({super.key});
  @override
  State<AccountsScreen> createState() => _AccountsScreenState();
}

class _AccountsScreenState extends State<AccountsScreen> {
  final Map<String, DerivedAccount?> _accts = {};
  final Map<String, List<Balance>> _bals = {};
  final Set<String> _loading = {};
  // Live USD spot prices (per whole unit), keyed by [priceKey]. Non-BLOCK assets
  // only — BLOCK/BLOCK-20 are never USD-priced. Resolves server-proxy first
  // (cached, rate-limit-safe), then falls back to CoinGecko → DeFiLlama →
  // Coinbase. Populated best-effort per chain.
  final PriceService _priceSvc =
      PriceService(serverBase: 'https://blockle.org');
  final Map<String, double> _usd = {};

  // Quick asset search (matches chain name or ticker).
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadAll());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    final c = context.read<MultichainController>();
    for (final chain in c.displayChains()) {
      // BLOCK always resolvable; HD chains need the vault unlocked.
      if (chain != 'block' && !c.vaultUnlocked) continue;
      _loadChain(c, chain);
    }
  }

  Future<void> _loadChain(MultichainController c, String chain) async {
    if (_loading.contains(chain)) return;
    setState(() => _loading.add(chain));
    final acct = await c.addressFor(chain);
    final bals = await c.balancesFor(chain);
    if (!mounted) return;
    setState(() {
      _accts[chain] = acct;
      _bals[chain] = bals;
      _loading.remove(chain);
    });
    // Pull live USD prices for this chain's assets (best-effort, non-blocking for
    // the balance render). BLOCK-denominated assets are skipped by the service.
    try {
      final usd = await _priceSvc.fetchUsd([for (final b in bals) b.asset]);
      if (!mounted || usd.isEmpty) return;
      setState(() => _usd.addAll(usd));
    } catch (_) {/* prices are decorative; a failure never blocks balances */}
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<MultichainController>();
    final q = _query.trim().toLowerCase();
    final visible = [
      for (final chain in c.displayChains())
        if (chain == 'block' || c.vaultUnlocked) chain,
    ];
    final chains = q.isEmpty
        ? visible
        : [
            for (final chain in visible)
              if (c.chainLabel(chain).toLowerCase().contains(q) ||
                  c.chainTicker(chain).toLowerCase().contains(q))
                chain,
          ];
    // Show the search box once there's enough to scroll through.
    final showSearch = visible.length > 6;
    return BkScaffold.slivers(
      title: 'Accounts',
      subtitle: 'Every chain you hold, with its address and balance.',
      actions: [
        BkIconButton(
          icon: Icons.dns_outlined,
          tooltip: 'Networks and endpoints',
          color: Bk.textSecondary,
          onPressed: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const EndpointsScreen())),
        ),
      ],
      onRefresh: _loadAll,
      slivers: [
        if (!c.vaultUnlocked)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.lg),
              child: _vaultCard(c),
            ),
          ),
        if (showSearch)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.lg),
              child: BkField(
                label: 'Search assets',
                hintText: 'Search by name or ticker — e.g. ZKas, SOL',
                icon: Icons.search_rounded,
                controller: _search,
                textInputAction: TextInputAction.search,
                trailing: _query.isEmpty
                    ? null
                    : BkIconButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Clear search',
                        color: Bk.textSecondary,
                        onPressed: () {
                          _search.clear();
                          setState(() => _query = '');
                        },
                      ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          ),
        if (chains.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: BkSpace.xl),
              child: Text(
                'No asset matches “${_query.trim()}”.',
                style: BkType.bodySm,
                textAlign: TextAlign.center,
              ),
            ),
          )
        else
          SliverList.separated(
            itemCount: chains.length,
            separatorBuilder: (_, __) => BkSpace.gapLg,
            itemBuilder: (_, i) => _chainCard(c, chains[i]),
          ),
        const SliverToBoxAdapter(child: BkSpace.gapXl),
      ],
    );
  }

  /// The locked / not-yet-created multi-chain vault. Two clear ways forward,
  /// never a dead end.
  Widget _vaultCard(MultichainController c) {
    final exists = c.vaultExists;
    return BkCard(
      tone: BkCardTone.brand,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const BkIconBadge(
                  iconName: 'lock', icon: Icons.lock_outline_rounded),
              BkSpace.hMd,
              Expanded(
                child: Text(
                  exists
                      ? 'Your other chains are locked'
                      : 'Add your other chains',
                  style: BkType.titleSm,
                ),
              ),
            ],
          ),
          BkSpace.gapMd,
          Text(
            exists
                ? 'Unlock to show your Ethereum, Base, Bitcoin, Litecoin, Dogecoin '
                    'and Solana accounts. BLOCK stays available on its own '
                    'post-quantum key.'
                : 'Add a single recovery phrase to derive your ETH / Base / BTC / '
                    'LTC / DOGE / SOL accounts. BLOCK remains post-quantum and '
                    'separate.',
            style: BkType.bodySm,
          ),
          BkSpace.gapLg,
          BkButton.primary(
            label: exists ? 'Unlock' : 'Set up',
            icon: exists ? Icons.lock_open_rounded : Icons.add_rounded,
            onPressed: () =>
                exists ? _unlockVaultSheet(c) : _setupVaultSheet(c),
          ),
          if (!exists) ...[
            BkSpace.gapSm,
            BkButton.secondary(
              label: 'Import a private key instead',
              icon: Icons.vpn_key_outlined,
              onPressed: () => _importKeySheet(c),
            ),
          ],
        ],
      ),
    );
  }

  /// Import a wallet from a SINGLE private key in any supported native format
  /// (EVM 0x-hex, WIF, Solana base58, Stellar S…, Tezos edsk…, XRP, Cardano
  /// xprv). One key unlocks every chain of its scheme.
  Future<void> _importKeySheet(MultichainController c) async {
    final pw = TextEditingController();
    final keyCtrl = TextEditingController();
    final res = await bkShowSheet<bool>(
      context,
      title: 'Import a private key',
      subtitle: 'The format is detected automatically. The key is sealed under '
          'your password and never leaves this device.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Private key',
            controller: keyCtrl,
            mono: true,
            minLines: 2,
            maxLines: 3,
            showPaste: true,
            hintText: '0x… · 5J… · S… · edsk… · …',
            helper: 'EVM, WIF (BTC/LTC/DOGE/BCH), Solana, Stellar, Tezos, XRP '
                'or a Cardano account key.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'New password for this wallet',
            controller: pw,
            obscureText: true,
            helper: 'You will need it every time you unlock these chains.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Import key',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    if (pw.text.isEmpty || keyCtrl.text.trim().isEmpty) {
      _snack('Enter the key and a password.',
          tone: BkTone.warn, fix: 'Both are needed to seal the key on-device.');
      return;
    }
    try {
      final chains = await c.importKeyVault(pw.text, keyCtrl.text.trim());
      await _loadAll();
      _snack('Imported — ${chains.length} chains enabled.', tone: BkTone.good);
    } catch (e) {
      _snack(e.toString().replaceFirst('Exception: ', ''),
          tone: BkTone.bad, fix: 'Check the key format and try again.');
    }
  }

  /// Open the full details page for a specific holding [b] on [chain] — its
  /// address history, price-over-time graph (priced coins only) and links.
  /// Hands over the spot price we already resolved so the page need not re-fetch.
  void _openAssetDetail(String chain, Balance b) {
    AssetDetailScreen.openBalance(
      context,
      b,
      priceUsd: _usd[priceKey(b.asset)],
    );
  }

  /// Open the details page for the chain's NATIVE coin (tapping the card's
  /// identity header). Prefers the already-loaded native balance so the page
  /// starts with real data; otherwise builds a native [AssetRef] so even a chain
  /// whose balance has not loaded yet still opens — the detail page re-reads the
  /// chain itself on open.
  void _openNativeDetail(
      MultichainController c, String chain, List<Balance> bals) {
    for (final b in bals) {
      if (b.asset.kind == 'native') {
        _openAssetDetail(chain, b);
        return;
      }
    }
    AssetRef ref;
    try {
      ref = c.registry.get(chain).native;
    } catch (_) {
      ref = AssetRef(
        chain: chain,
        kind: 'native',
        symbol: c.chainTicker(chain),
        decimals: 8,
      );
    }
    AssetDetailScreen.open(context, asset: ref);
  }

  Widget _chainCard(MultichainController c, String chain) {
    final label = c.chainLabel(chain);
    final ticker = c.chainTicker(chain);
    final acct = _accts[chain];
    final bals = _bals[chain] ?? const [];
    final isPq = chain == 'block';
    final loading = _loading.contains(chain);
    final addr = acct?.address ?? '';

    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: BkPressable(
                  semanticLabel: 'Open $label details',
                  onTap: () => _openNativeDetail(c, chain, bals),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: BkSpace.tap),
                    child: Row(
                      children: [
                        ChainIcon(chain, symbol: ticker, radius: 16),
                        BkSpace.hMd,
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(label, style: BkType.titleSm),
                              const SizedBox(height: BkSpace.xxs),
                              Text(ticker, style: BkType.caption),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              BkSpace.hXs,
              BkBadge(
                label: isPq ? 'Post-quantum' : 'Classical',
                tone: isPq ? BkTone.good : BkTone.neutral,
              ),
              BkSpace.hXs,
              if (loading)
                const SizedBox(
                  width: BkSpace.tap,
                  height: BkSpace.tap,
                  child: Center(
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                )
              else
                BkIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: 'Refresh $label',
                  color: Bk.textSecondary,
                  onPressed: () => _loadChain(c, chain),
                ),
            ],
          ),
          // ZKas is shielded: its balance can only be computed by downloading
          // the chain's ciphertext and trial-decrypting every note on-device,
          // which is slow the first time. Show a real progress bar + percentage
          // instead of an opaque spinner so the wait reads as progress.
          if (loading && chain == 'zkas') ...[
            BkSpace.gapSm,
            const _ZkasScanBar(),
          ],
          // Shielded sync is slow the first time; let the user scan only from
          // when they were funded. Right here next to the sync bar so it's
          // findable exactly when the wait is happening.
          if (chain == 'zkas') ...[
            BkSpace.gapSm,
            Align(
              alignment: Alignment.centerLeft,
              child: BkButton.ghost(
                label: 'Speed up ZKas sync',
                icon: Icons.bolt_outlined,
                onPressed: () => _zkasFundedSinceSheet(c),
              ),
            ),
          ],
          BkSpace.gapMd,
          if (addr.isEmpty)
            Text(
                c.vaultUnlocked
                    ? 'Address unavailable — tap refresh to try again.'
                    : 'Unlock the wallet to see this address.',
                style: BkType.bodySm)
          else
            BkPressable(
              semanticLabel: 'Copy $label address',
              onTap: () {
                Clipboard.setData(ClipboardData(text: addr));
                _snack('$label address copied',
                    tone: BkTone.good,
                    fix: 'Paste it wherever you want to receive $ticker.');
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: BkSpace.tap),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Text('Your address', style: BkType.labelSm),
                          const SizedBox(height: BkSpace.xxs),
                          Text(addr,
                              style: BkType.mono,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                        ],
                      ),
                    ),
                    BkSpace.hSm,
                    const Icon(Icons.copy_rounded,
                        size: 16, color: Bk.textTertiary),
                  ],
                ),
              ),
            ),
          BkSpace.gapMd,
          // Primary actions FIRST — right under the address — so Send is ALWAYS
          // visible, even on EVM chains whose auto-discovered token list below
          // can be long (it used to push Send off the bottom).
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Send',
                  icon: Icons.north_east_rounded,
                  size: BkButtonSize.compact,
                  onPressed: addr.isEmpty
                      ? null
                      : () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) =>
                                      MultiSendScreen(chain: chain)))
                          .then((_) => _loadChain(c, chain)),
                  disabledReason: 'Unlock this wallet to send $ticker.',
                ),
              ),
              if (c.isEvmChain(chain)) ...[
                BkSpace.hSm,
                Expanded(
                  child: BkButton.secondary(
                    label: 'Add token',
                    icon: Icons.add_rounded,
                    size: BkButtonSize.compact,
                    onPressed: () => _addTokenSheet(c, chain),
                  ),
                ),
              ],
            ],
          ),
          if (bals.isEmpty && loading) ...[
            BkSpace.gapMd,
            BkSkeleton.text(lines: 2),
          ],
          ...bals.map((b) => _balanceRow(c, chain, addr, b)),
          if (isPq) ...[
            BkSpace.gapMd,
            _blockBuyNote(),
          ],
        ],
      ),
    );
  }

  // 10^n as a double (small n: token decimals), without importing dart:math here.
  static double _pow10(int n) {
    var p = 1.0;
    for (var i = 0; i < n; i++) {
      p *= 10;
    }
    return p;
  }

  /// The holding's USD value, or null when the asset has no resolved price
  /// (BLOCK-denominated, or an unpriced token) — never a guessed value.
  /// [BkAmount] applies the BLOCK rule again on the way out, so a BLOCK figure
  /// cannot gain a dollar line by accident.
  double? _fiatValue(Balance b) {
    final p = _usd[priceKey(b.asset)];
    if (p == null) return null;
    final base = BigInt.tryParse(b.confirmed) ?? BigInt.zero;
    final whole = base.toDouble() / _pow10(b.asset.decimals);
    return whole * p;
  }

  /// The unit spot price (e.g. "$2,232.97") for the asset, or null if unpriced
  /// or BLOCK-denominated.
  String? _unitPrice(AssetRef a, String chain) => BkFiat.label(
        _usd[priceKey(a)],
        chain: a.chain.isEmpty ? chain : a.chain,
        symbol: a.symbol,
      );

  Widget _balanceRow(
      MultichainController c, String chain, String addr, Balance b) {
    final err = b.error != null;
    final logo = b.asset.logo;
    final isToken = b.asset.kind != 'native';
    final unit = err ? null : _unitPrice(b.asset, chain);
    // "Buy with card" is offered per asset that MoonPay supports — never for
    // BLOCK, and only when we have a receive address to deliver to.
    final moonpaySupported = !moonpayIsBlock(chain) &&
        moonpayCurrencyCode(chain,
                kind: b.asset.kind, symbol: b.asset.symbol) !=
            null;
    final canBuy = addr.isNotEmpty && moonpaySupported;
    // "Sell for cash" (off-ramp) is offered for the same supported asset set;
    // the address is the source/refund address MoonPay shows the user.
    final canSell = addr.isNotEmpty && moonpaySupported;

    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkDivider(),
          BkSpace.gapMd,
          BkPressable(
            semanticLabel: 'Open ${b.asset.symbol} details',
            onTap: () => _openAssetDetail(chain, b),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isToken) ...[
                  AssetIcon(
                    chainId: chain,
                    symbol: b.asset.symbol,
                    isToken: true,
                    logoUri: logo,
                    address: b.asset.address,
                    radius: 11,
                  ),
                  BkSpace.hSm,
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                          child: Text(b.asset.symbol,
                              overflow: TextOverflow.ellipsis,
                              style: BkType.titleSm),
                        ),
                        if (isToken) ...[
                          BkSpace.hXs,
                          const Text('token', style: BkType.caption),
                        ],
                      ]),
                      if (unit != null) ...[
                        const SizedBox(height: BkSpace.xxs),
                        Text('$unit each', style: BkType.caption),
                      ],
                    ],
                  ),
                ),
                BkSpace.hMd,
                // The balance is never truncated: it sizes to its content, with a
                // label so a token amount can't be mistaken for a fiat figure.
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: err
                      ? Text('Unavailable',
                          style: BkType.bodySm.copyWith(color: Bk.statusBad))
                      : BkAmount(
                          amount: b.display,
                          symbol: b.asset.symbol,
                          chain: b.asset.chain.isEmpty ? chain : b.asset.chain,
                          usd: _fiatValue(b),
                          label: 'Balance',
                          alignEnd: true,
                        ),
                ),
                BkSpace.hSm,
                const Icon(Icons.chevron_right_rounded,
                    size: 18, color: Bk.textTertiary),
              ],
            ),
          ),
          // Per-asset actions on their OWN line (right-aligned Wrap) so the
          // chips never squeeze or overflow the balance — every asset, incl.
          // EVM tokens, gets a one-tap Send (+ Buy/Sell where supported).
          if (addr.isNotEmpty) ...[
            BkSpace.gapSm,
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: BkSpace.sm,
                runSpacing: BkSpace.xs,
                children: [
                  BkButton.ghost(
                    label: 'Send ${b.asset.symbol}',
                    icon: Icons.north_east_rounded,
                    onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => MultiSendScreen(
                                    chain: chain, initialAsset: b.asset)))
                        .then((_) => _loadChain(c, chain)),
                  ),
                  if (canBuy)
                    BkButton.ghost(
                      label: 'Buy with card',
                      icon: Icons.credit_card_rounded,
                      onPressed: () => _buyWithCard(c, chain, addr, b.asset),
                    ),
                  if (canSell)
                    BkButton.ghost(
                      label: 'Sell for cash',
                      icon: Icons.account_balance_outlined,
                      onPressed: () =>
                          _sellForCash(c, chain, addr, b.asset, b.display),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// BLOCK is not on MoonPay (no card purchase), but Blockle Liquidity is back,
  /// so there IS an in-app swap: convert BLOCK to/from the MoonPay coins on the
  /// Liquidity page. You can also mine it or receive it.
  Widget _blockBuyNote() => const BkNotice(
        message:
            'BLOCK can’t be bought with a card, but you can swap it in-app '
            '— convert BLOCK to or from other coins on the Liquidity page. You '
            'can also mine it or receive it from someone.',
        icon: Icons.info_outline_rounded,
      );

  /// Build the MoonPay widget URL for [asset] on [chain] and open it — the
  /// in-app webview on mobile/desktop, a new browser tab on web. MoonPay hosts
  /// the KYC + payment flow; this wallet never sees card data.
  Future<void> _buyWithCard(
      MultichainController c, String chain, String addr, AssetRef asset) async {
    final url = await moonpayBuyUrl(
      config: c.moonpayConfig,
      chain: chain,
      walletAddress: addr,
      kind: asset.kind,
      symbol: asset.symbol,
      baseCurrencyCode: 'usd',
      theme: 'dark',
      colorCode: '#7C5CFF',
    );
    if (url == null) {
      _snack('Buying ${asset.symbol} with a card isn’t available yet.',
          tone: BkTone.warn,
          fix: 'Receive it from elsewhere, or buy a supported asset and swap.');
      return;
    }
    if (!mounted) return;
    if (kIsWeb) {
      openExternal(url);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => MoonPayBuyScreen(url: url, assetLabel: asset.symbol)),
    );
  }

  /// Build the MoonPay SELL (off-ramp) widget URL for [asset] on [chain] and
  /// open it — the in-app webview on mobile/desktop, a new browser tab on web.
  /// MoonPay hosts the KYC + payout flow and shows the user a deposit address;
  /// this wallet never handles PII or banking details.
  Future<void> _sellForCash(MultichainController c, String chain, String addr,
      AssetRef asset, String display) async {
    // Pre-fill the sell amount with the user's current HELD BALANCE for this
    // asset (human units, trimmed). A zero/unknown balance yields null and the
    // widget opens blank — we never pass 0 or junk to MoonPay.
    final url = await moonpaySellUrl(
      config: c.moonpayConfig,
      chain: chain,
      walletAddress: addr,
      kind: asset.kind,
      symbol: asset.symbol,
      quoteCurrencyCode: 'usd',
      baseCurrencyAmount: moonpaySellAmount(display),
      theme: 'dark',
      colorCode: '#7C5CFF',
    );
    if (url == null) {
      _snack('Selling ${asset.symbol} for cash isn’t available yet.',
          tone: BkTone.warn, fix: 'Try a different asset.');
      return;
    }
    if (!mounted) return;
    if (kIsWeb) {
      openExternal(url);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) =>
              MoonPaySellScreen(url: url, assetLabel: asset.symbol)),
    );
  }

  // ---- sheets --------------------------------------------------------------

  Future<void> _setupVaultSheet(MultichainController c) async {
    final pw = TextEditingController();
    final mnemonic = TextEditingController();
    DateTime? fundedSince;
    final res = await bkShowSheet<bool>(
      context,
      title: 'Add your other chains',
      subtitle:
          'One recovery phrase derives your ETH, Base, BTC, LTC, DOGE and '
          'SOL accounts.',
      builder: (_) => StatefulBuilder(
        builder: (sheetCtx, setSheet) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkField(
              label: 'Recovery phrase (optional)',
              controller: mnemonic,
              mono: true,
              minLines: 2,
              maxLines: 3,
              showPaste: true,
              hintText: 'word word word …',
              helper: 'Leave blank to generate a brand-new 12-word phrase.',
              onChanged: (_) => setSheet(() {}),
            ),
            // Only a RESTORE needs this — a brand-new wallet syncs instantly
            // because it can't hold funds from before it existed.
            if (mnemonic.text.trim().isNotEmpty) ...[
              BkSpace.gapLg,
              BkTile(
                title: 'Funded since (optional)',
                subtitle: fundedSince == null
                    ? 'Faster first sync: scan shielded (ZKas) history only from '
                        'when you first received funds. Leave off to scan it all.'
                    : 'ZKas scans from ${_fmtDate(fundedSince!)} — much faster.',
                trailing: BkButton.ghost(
                  label: fundedSince == null ? 'Pick date' : 'Change',
                  onPressed: () async {
                    final now = DateTime.now();
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: fundedSince ?? now,
                      firstDate: DateTime(2024),
                      lastDate: now,
                    );
                    if (picked != null) setSheet(() => fundedSince = picked);
                  },
                ),
              ),
            ],
            BkSpace.gapLg,
            BkField(
              label: 'Password for these chains',
              controller: pw,
              obscureText: true,
              helper: 'Needed each time you unlock them on this device.',
            ),
            BkSpace.gapSm,
          ],
        ),
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Create',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    try {
      final phrase = mnemonic.text.trim();
      await c.setupVault(pw.text,
          mnemonic: phrase.isEmpty ? null : phrase,
          fundedSince: phrase.isEmpty ? null : fundedSince);
      await _loadAll();
      _snack('Multi-chain accounts enabled', tone: BkTone.good);
    } catch (e) {
      _snack(e.toString().replaceFirst('Exception: ', ''),
          tone: BkTone.bad, fix: 'Check the phrase and password, then retry.');
    }
  }

  static String _fmtDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// Existing-wallet action: set (or clear) the ZKas "funded since" date so the
  /// shielded scan skips history before the wallet could hold funds — the fast
  /// path for a wallet that was set up before this feature existed.
  Future<void> _zkasFundedSinceSheet(MultichainController c) async {
    // picked is a ValueNotifier (not a plain local) so BOTH the body and the
    // Apply button — which lives in `actions`, a sibling of the body, not a
    // descendant — rebuild when a date is chosen. (A StatefulBuilder here only
    // rebuilds the body, which left Apply stuck disabled.)
    final picked = ValueNotifier<DateTime?>(null);
    final res = await bkShowSheet<String>(
      context,
      title: 'Speed up ZKas sync',
      subtitle:
          'ZKas is shielded, so the balance is scanned on-device. If you only '
          'received ZKAS recently, scanning from that date is much faster. Only pick a '
          'date you are SURE is before your first ZKAS was received.',
      builder: (_) => ValueListenableBuilder<DateTime?>(
        valueListenable: picked,
        builder: (_, date, __) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.shield_outlined,
              message:
                  'A date LATER than your first ZKAS will temporarily hide the earlier '
                  'balance until you rescan — your funds are never lost (they live on-chain '
                  'with your seed). Unsure? Leave the date and tap “Scan everything”.',
            ),
            BkSpace.gapSm,
            BkTile(
              title: 'Funded since',
              subtitle: date == null ? 'No date chosen' : _fmtDate(date),
              trailing: BkButton.ghost(
                label: date == null ? 'Pick date' : 'Change',
                onPressed: () async {
                  final now = DateTime.now();
                  final d = await showDatePicker(
                    context: context,
                    initialDate: date ?? now,
                    firstDate: DateTime(2024),
                    lastDate: now,
                  );
                  if (d != null) picked.value = d;
                },
              ),
            ),
            BkSpace.gapSm,
          ],
        ),
      ),
      actions: ValueListenableBuilder<DateTime?>(
        valueListenable: picked,
        builder: (sheetCtx, date, __) => Row(
          children: [
            Expanded(
              child: BkButton.secondary(
                label: 'Scan everything',
                onPressed: () => Navigator.of(sheetCtx).pop('clear'),
              ),
            ),
            BkSpace.gapSm,
            Expanded(
              child: BkButton.primary(
                label: 'Apply',
                onPressed: date == null
                    ? null
                    : () => Navigator.of(sheetCtx).pop('apply'),
              ),
            ),
          ],
        ),
      ),
    );
    final chosen = picked.value;
    picked.dispose();
    if (res == 'apply' && chosen != null) {
      final ok = await c.setZkasFundedSince(chosen);
      _snack(
          ok
              ? 'ZKas will scan from ${_fmtDate(chosen)} on the next refresh.'
              : 'ZKas is not available on this wallet.',
          tone: ok ? BkTone.good : BkTone.bad);
    } else if (res == 'clear') {
      final ok = await c.clearZkasBirthday();
      _snack(
          ok
              ? 'ZKas will scan the full chain on the next refresh.'
              : 'ZKas is not available on this wallet.',
          tone: ok ? BkTone.good : BkTone.bad);
    }
  }

  Future<void> _unlockVaultSheet(MultichainController c) async {
    final pw = TextEditingController();
    final res = await bkShowSheet<bool>(
      context,
      title: 'Unlock your chains',
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Password',
            controller: pw,
            obscureText: true,
            autofocus: true,
            onSubmitted: (_) => Navigator.of(sheetCtx).pop(true),
            helper: 'The password you set when you added these chains.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Unlock',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    final ok = await c.unlockVault(pw.text);
    if (ok) {
      await _loadAll();
    } else {
      _snack('That password did not unlock the wallet',
          tone: BkTone.bad, fix: 'Check for typos and try again.');
    }
  }

  Future<void> _addTokenSheet(MultichainController c, String chain) async {
    final addr = TextEditingController();
    final sym = TextEditingController();
    final dec = TextEditingController(text: '6');
    final res = await bkShowSheet<bool>(
      context,
      title: 'Add a ${c.chainLabel(chain)} token',
      subtitle: 'Most tokens are found automatically — add one by hand only if '
          'it is missing.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Contract address',
            controller: addr,
            mono: true,
            showPaste: true,
            hintText: '0x…',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Ticker',
            controller: sym,
            hintText: 'USDC',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Decimals',
            controller: dec,
            keyboardType: TextInputType.number,
            mono: true,
            helper: 'Usually 6 for stablecoins, 18 for most other tokens.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Add token',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    final a = addr.text.trim();
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(a)) {
      _snack('That is not a valid contract address',
          tone: BkTone.bad,
          fix: 'It should start with 0x and be 42 characters long.');
      return;
    }
    await c.addToken(AssetRef(
      chain: chain,
      kind: 'erc20',
      symbol: sym.text.trim().isEmpty ? 'TOKEN' : sym.text.trim(),
      decimals: int.tryParse(dec.text.trim()) ?? 6,
      address: a,
    ));
    await _loadChain(c, chain);
  }

  void _snack(String m, {BkTone tone = BkTone.neutral, String? fix}) {
    if (mounted) bkSnack(context, m, tone: tone, fix: fix);
  }
}

/// A real loading bar + percentage for the ZKas shielded scan. Subscribes to
/// [ZkasAdapter.scanProgressStream] so it advances live as segments download
/// then decrypt, independent of the card's own refresh future. Falls back to a
/// slim indeterminate bar before the first progress event lands.
class _ZkasScanBar extends StatelessWidget {
  const _ZkasScanBar();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<ZkasScanProgress?>(
      stream: ZkasAdapter.scanProgressStream,
      initialData: ZkasAdapter.scanProgress,
      builder: (context, snap) {
        final p = snap.data;
        final label = p == null ? 'Preparing…' : '${p.phase}…';
        final pct = p == null ? null : '${p.percent}%';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(label, style: BkType.labelSm),
                if (pct != null)
                  Text(
                    pct,
                    style: BkType.labelSm.copyWith(
                      color: Bk.accent2,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: BkSpace.xs),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                // Null value => indeterminate (only until the first event).
                value: p?.fraction,
                minHeight: 6,
                backgroundColor: Bk.border,
                valueColor: const AlwaysStoppedAnimation<Color>(Bk.accent2),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Base-unit conversion helpers (decimal human string <-> base-unit integer).
String humanToBase(String human, int decimals) {
  final s = human.trim();
  if (s.isEmpty) return '0';
  final neg = s.startsWith('-');
  final body = neg ? s.substring(1) : s;
  final parts = body.split('.');
  final intPart = parts[0].isEmpty ? '0' : parts[0];
  var frac = parts.length > 1 ? parts[1] : '';
  if (frac.length > decimals) frac = frac.substring(0, decimals);
  frac = frac.padRight(decimals, '0');
  final combined = BigInt.parse('$intPart$frac');
  return (neg ? -combined : combined).toString();
}

/// Per-chain Send flow: buildSend -> review (fee + txid) -> confirm -> broadcast.
class MultiSendScreen extends StatefulWidget {
  const MultiSendScreen(
      {super.key,
      required this.chain,
      this.prefillTo,
      this.initialAsset,
      this.prefillAmount});
  final String chain;

  /// Optional recipient pre-fill (e.g. opened from the address book / a holding).
  final String? prefillTo;

  /// Optional asset to PRE-SELECT (opened from a specific holding row so the
  /// send screen starts on that token, not the chain's native coin). Merged into
  /// the asset picker if it isn't already a registry token (e.g. a discovered one).
  final AssetRef? initialAsset;

  /// Optional amount to PRE-FILL (human decimal string), e.g. opened from a
  /// scanned Blockle Pay request that carried a requested amount. The payer still
  /// reviews, can edit, and must sign — nothing is auto-sent. Null leaves the
  /// amount blank (an "open" request the payer types in).
  final String? prefillAmount;
  @override
  State<MultiSendScreen> createState() => _MultiSendScreenState();
}

class _MultiSendScreenState extends State<MultiSendScreen> {
  final _to = TextEditingController();
  final _amt = TextEditingController();
  final _feeRate = TextEditingController();
  AssetRef? _asset; // null = native
  bool _busy = false;
  String? _error;
  String? _okTxid;
  BuiltTx? _built;

  // Name-resolution state: the address a typed name/label/raw input resolved to,
  // shown for confirmation (anti-spoofing) before anything is signed.
  String? _resolvedAddress;
  String? _resolvedName; // the typed name when it wasn't already a raw address
  String? _resolvedSource; // 'ens' | 'sns' | 'book' | 'raw'

  // The chain's live balances, loaded once — backs the 25% / 50% / Max buttons.
  List<Balance> _bals = const [];
  bool _didLoadBals = false;

  @override
  void initState() {
    super.initState();
    if (widget.prefillTo != null) _to.text = widget.prefillTo!;
    // Pre-fill a requested amount (e.g. from a scanned Blockle Pay request). The
    // payer still edits/reviews/signs — this only saves them retyping it.
    if (widget.prefillAmount != null &&
        widget.prefillAmount!.trim().isNotEmpty) {
      _amt.text = widget.prefillAmount!.trim();
    }
    // Pre-select a specific holding when opened from its row (native stays null).
    final ia = widget.initialAsset;
    if (ia != null && ia.kind != 'native') _asset = ia;
  }

  @override
  void dispose() {
    _to.dispose();
    _amt.dispose();
    _feeRate.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_didLoadBals) return;
    _didLoadBals = true;
    final c = context.read<MultichainController>();
    c.balancesFor(widget.chain).then((b) {
      if (mounted) setState(() => _bals = b);
    }).catchError((_) {});
  }

  /// Confirmed balance (base units) of the currently-selected asset, from the
  /// loaded balances — 0 if not loaded/held yet.
  BigInt _selectedBase(MultichainController c) {
    final sel = _asset ?? c.registry.get(widget.chain).native;
    for (final b in _bals) {
      final same = (sel.kind == 'native' || sel.address == null)
          ? b.asset.kind == 'native'
          : b.asset.address == sel.address;
      if (same) return BigInt.tryParse(b.confirmed) ?? BigInt.zero;
    }
    return BigInt.zero;
  }

  /// When true, the NATIVE-coin send drains the whole balance MINUS the network
  /// fee (set by tapping "Max" on the native coin). The adapter computes the
  /// exact amount at build time; cleared the moment the amount is edited.
  bool _sendMax = false;

  /// Fill the amount field with [pct]% of the selected asset's balance. "Max"
  /// (100%) on the NATIVE coin arms sendMax so the review reserves the network
  /// fee (100% minus gas) — a token send pays gas in the native coin, so its
  /// Max is the full token balance.
  void _setPct(MultichainController c, int pct) {
    final sel = _asset ?? c.registry.get(widget.chain).native;
    final base = _selectedBase(c);
    if (base <= BigInt.zero) return;
    final amt = base * BigInt.from(pct) ~/ BigInt.from(100);
    setState(() {
      _amt.text = formatUnits(amt.toString(), sel.decimals);
      // Max of the native coin → reserve gas at build time.
      _sendMax = pct == 100 && sel.kind == 'native';
      _error = null;
    });
  }

  List<AssetRef> _assets(MultichainController c) {
    final native = c.registry.get(widget.chain).native;
    final toks = [native, ...c.registry.tokensFor(widget.chain)];
    // A holding opened from the Accounts list may be an auto-DISCOVERED token
    // that isn't in the static registry — merge it so the picker can show (and
    // the dropdown value can match) the pre-selected asset.
    final ia = widget.initialAsset;
    if (ia != null &&
        ia.kind != 'native' &&
        !toks.any((a) => a.address == ia.address)) {
      toks.add(ia);
    }
    return toks;
  }

  Future<void> _review() async {
    final c = context.read<MultichainController>();
    final wallet = context.read<WalletController>();
    final typed = _to.text.trim();
    if (typed.isEmpty) {
      setState(() => _error = 'Enter a recipient address or name.');
      return;
    }
    final asset = _asset ?? c.registry.get(widget.chain).native;
    final amount = humanToBase(_amt.text, asset.decimals);
    if (BigInt.tryParse(amount) == null ||
        BigInt.parse(amount) <= BigInt.zero) {
      setState(() => _error = 'Enter a valid amount.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _okTxid = null;
      _built = null;
      _resolvedAddress = null;
      _resolvedName = null;
      _resolvedSource = null;
    });
    try {
      // NAME RESOLUTION (docs/WALLET-PORTFOLIO.md §3): resolve a typed name
      // (alice.eth / toly.sol / a saved book label) OR a raw address to the
      // actual on-chain address. resolveName NEVER guesses — an unresolvable
      // name returns null. We SHOW the resolved address for confirmation
      // (anti-spoofing) and run the security pre-sign on the RESOLVED address.
      final resolved = await wallet.resolveName(typed, widget.chain);
      if (resolved == null) {
        setState(() {
          _busy = false;
          _error =
              "Could not resolve '$typed' to a ${c.chainLabel(widget.chain)} address.";
        });
        return;
      }
      final to = '${resolved['address']}';
      final source = '${resolved['source']}';
      setState(() {
        _resolvedAddress = to;
        _resolvedSource = source;
        _resolvedName = source == 'raw' ? null : typed;
      });

      // WALLET SECURITY SUITE pre-sign gate on the RESOLVED address: decode the
      // outgoing tx (read-only) and present the SHARED security confirm sheet.
      // A danger severity swaps Approve for the explicit "I understand the risk"
      // button; a reject aborts WITHOUT signing. The suite never signs.
      final inspectTx = sec.buildInspectTx(widget.chain, {
        'to': to,
        'amount': amount,
        'asset': asset.toJson(),
      });
      final insp = await sec.inspectTransaction(
        inspectTx,
        sec.SecCtx(chain: widget.chain, config: sec.defaultSecurityConfig()),
      );
      if (!mounted) return;
      final ok = await _presentReview(insp, to, source, typed);
      if (!ok) {
        setState(() {
          _busy = false;
          _error = 'Send cancelled — nothing was signed.';
        });
        return;
      }
      final acct = await c.accounts.accountFor(widget.chain);
      final adapter = c.registry.get(widget.chain);
      final isNative = asset.kind == 'native';
      final built = await adapter.buildSend(
        acct,
        SendRequest(
          to: to,
          amount: amount,
          asset: isNative ? null : asset,
          feeRate: _feeRate.text.trim().isEmpty ? null : _feeRate.text.trim(),
          sendMax: _sendMax && isNative,
        ),
      );
      setState(() {
        _built = built;
        // On a native Max the adapter drained balance − fee; show the ACTUAL
        // amount in the field so the review reflects what really leaves.
        if (_sendMax && isNative) {
          _amt.text = formatUnits(built.summary.amount, asset.decimals);
        }
        _busy = false;
      });
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  /// Present the SHARED security confirm sheet for the resolved send: the decoded
  /// preview + warnings by severity + the "N checks ran" transparency line + the
  /// resolved-address confirmation. A DANGER severity requires the explicit
  /// "I understand the risk" button. Returns true iff the user approves.
  Future<bool> _presentReview(
      sec.Inspection insp, String address, String source, String typed) {
    final label = context.read<MultichainController>().chainLabel(widget.chain);
    return showSecuritySheet(
      context,
      SecuritySheetConfig.fromInspection(
        insp,
        title: 'Review send',
        resolvedName: source == 'raw' ? null : typed,
        resolvedAddress: _shortAddr(address),
        previewHeader: 'Send on $label',
      ),
    );
  }

  static String _shortAddr(String a) =>
      a.length > 16 ? '${a.substring(0, 8)}…${a.substring(a.length - 4)}' : a;

  Future<void> _broadcast() async {
    final c = context.read<MultichainController>();
    final built = _built;
    if (built == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await c.registry.get(widget.chain).broadcast(built);
      // CLEAR THE AMOUNT ON SUCCESS, so a sent transaction cannot be sent twice
      // by a stray tap. Clearing `_built` alone only removed the Broadcast
      // button: the recipient and the amount stayed filled in, directly below a
      // green "Sent. The network has your transaction." notice, with a live
      // "Review send" beneath them. The screen simultaneously said the money had
      // gone and offered to send the same amount again.
      //
      // The RECIPIENT is deliberately kept — paying the same person twice in a
      // row is a normal thing to want, and retyping an address is where people
      // make mistakes. The amount is the part that must be stated again on
      // purpose, which is also why the Review button goes inert until it is.
      _amt.clear();
      setState(() {
        _busy = false;
        _okTxid = res.txid;
        _built = null;
      });
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  /// Heuristic: does the send error read like a native-gas / insufficient-funds
  /// shortfall (so we can offer a card top-up)? Conservative keyword match.
  static bool _looksLikeGasShortfall(String err) {
    final e = err.toLowerCase();
    return e.contains('gas') ||
        e.contains('insufficient') ||
        e.contains('not enough') ||
        e.contains('balance too low') ||
        e.contains('fee');
  }

  /// C3 — buy a minimal amount of the chain's native gas token with a card and
  /// deliver it to the user's own address, then they retry the send.
  Future<void> _buyGasWithCard(MultichainController c) async {
    final acct = await c.addressFor(widget.chain);
    final addr = acct?.address ?? '';
    if (!mounted) return;
    if (addr.isEmpty) {
      setState(() =>
          _error = 'Unlock the wallet to receive the network coin first.');
      return;
    }
    // A small, practical minimum for a handful of transactions.
    final url = await moonpayTopUpShortfall(
      config: c.moonpayConfig,
      chain: widget.chain,
      kind: 'native',
      walletAddress: addr,
      shortfallUsd: 25,
    );
    if (!mounted) return;
    if (url == null) {
      setState(() => _error =
          'Buying ${c.chainTicker(widget.chain)} with a card isn’t available.');
      return;
    }
    if (kIsWeb) {
      openExternal(url);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => MoonPayBuyScreen(
              url: url, assetLabel: c.chainTicker(widget.chain))),
    );
  }

  Future<void> _pickAsset(List<AssetRef> assets) async {
    final picked = await bkShowSheet<String>(
      context,
      title: 'What are you sending?',
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkTileGroup(children: [
            for (final a in assets)
              BkTile(
                title: a.symbol,
                subtitle: a.kind == 'native'
                    ? 'The network’s own coin'
                    : 'Token on this network',
                onTap: () => Navigator.of(sheetCtx).pop(a.address ?? '@native'),
              ),
          ]),
          BkSpace.gapSm,
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _asset = assets.firstWhere((a) => (a.address ?? '@native') == picked,
          orElse: () => assets.first);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<MultichainController>();
    final assets = _assets(c);
    _asset ??= assets.first;
    final label = c.chainLabel(widget.chain);
    final sel = _asset ?? c.registry.get(widget.chain).native;
    final reviewing = _built != null;

    return BkScaffold(
      title: 'Send on $label',
      subtitle: reviewing
          ? 'Check the details below — a sent transfer cannot be reversed.'
          : 'Double-check the recipient. Transfers cannot be reversed.',
      scrollable: true,
      footer: reviewing
          ? Row(
              children: [
                Expanded(
                  child: BkButton.secondary(
                    label: 'Back',
                    onPressed:
                        _busy ? null : () => setState(() => _built = null),
                  ),
                ),
                BkSpace.hMd,
                Expanded(
                  child: BkButton.primary(
                    label: 'Confirm & send',
                    loading: _busy,
                    onPressed: _busy ? null : _broadcast,
                  ),
                ),
              ],
            )
          : BkButton.primary(
              label: 'Review send',
              loading: _busy,
              onPressed: _busy ? null : _review,
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ZKas builds a shielded send on-device (scan → catch-up to tip →
          // Halo2 proof), which can take a bit. Surface the live PHASE instead of
          // a blank spinner so a long step reads as progress, not a hang.
          if (_busy && widget.chain == 'zkas') ...[
            StreamBuilder<ZkasScanProgress?>(
              stream: ZkasAdapter.scanProgressStream,
              initialData: ZkasAdapter.scanProgress,
              builder: (context, snap) {
                final p = snap.data;
                final label = p == null
                    ? 'Preparing…'
                    : (p.total > 1 ? '${p.phase}… ${p.done}/${p.total}' : '${p.phase}…');
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2)),
                        const SizedBox(width: 10),
                        Expanded(child: Text(label)),
                      ]),
                      if (p != null && p.total > 1) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(value: p.fraction),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ],
          if (_error != null) ...[
            BkErrorBanner(
              message: _error!,
              fix: _looksLikeGasShortfall(_error!)
                  ? 'You need a little ${c.chainTicker(widget.chain)} to pay the '
                      'network fee.'
                  : 'Check the recipient and the amount, then review again.',
              actionLabel: (_looksLikeGasShortfall(_error!) &&
                      !moonpayIsBlock(widget.chain) &&
                      moonpayCurrencyCode(widget.chain) != null &&
                      c.moonpayConfig.featureBuy)
                  ? 'Buy ${c.chainTicker(widget.chain)} with a card'
                  : null,
              onAction: (_looksLikeGasShortfall(_error!) &&
                      !moonpayIsBlock(widget.chain) &&
                      moonpayCurrencyCode(widget.chain) != null &&
                      c.moonpayConfig.featureBuy)
                  ? () => _buyGasWithCard(c)
                  : null,
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          if (_okTxid != null) ...[
            const BkNotice(
              message: 'Sent. The network has your transaction.',
              tone: BkTone.good,
              icon: Icons.check_circle_outline_rounded,
            ),
            BkSpace.gapSm,
            BkKeyValue(
              label: 'Transaction id',
              text: _okTxid,
              mono: true,
            ),
            BkSpace.gapLg,
          ],
          BkTileGroup(children: [
            BkTile(
              title: 'Sending',
              subtitle: sel.kind == 'native'
                  ? 'The network’s own coin'
                  : 'Token on $label',
              value: sel.symbol,
              onTap: assets.length > 1 ? () => _pickAsset(assets) : null,
              chevron: assets.length > 1,
            ),
          ]),
          BkSpace.gapLg,
          BkField(
            label: 'Send to',
            controller: _to,
            mono: true,
            showPaste: true,
            hintText: 'alice.eth · toly.sol · a saved label · 0x…',
            helper: 'A name, a saved contact, or a full address.',
          ),
          if (_resolvedAddress != null) ...[
            BkSpace.gapSm,
            BkNotice(
              message: _resolvedName != null
                  ? '$_resolvedName (${_resolvedSource?.toUpperCase()}) resolves to '
                      '${_shortAddr(_resolvedAddress!)}'
                  : 'Sending to ${_shortAddr(_resolvedAddress!)}',
              tone: BkTone.brand,
              icon: Icons.check_circle_outline_rounded,
            ),
          ],
          BkSpace.gapLg,
          BkField(
            label: 'Amount (${sel.symbol})',
            controller: _amt,
            mono: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            hintText: '0.0',
            // Typing an exact amount cancels the gas-reserving Max mode.
            onChanged: (_) {
              if (_sendMax) setState(() => _sendMax = false);
            },
          ),
          BkSpace.gapSm,
          Row(
            children: [
              for (final p in const [25, 50, 100])
                Padding(
                  padding: const EdgeInsets.only(right: BkSpace.sm),
                  child: BkChip(
                    label: p == 100 ? 'Max' : '$p%',
                    onTap: () => _setPct(c, p),
                  ),
                ),
              const Spacer(),
              Flexible(
                child: BkAmount(
                  amount:
                      formatUnits(_selectedBase(c).toString(), sel.decimals),
                  symbol: sel.symbol,
                  chain: sel.chain.isEmpty ? widget.chain : sel.chain,
                  size: BkAmountSize.caption,
                  label: 'Balance',
                  alignEnd: true,
                ),
              ),
            ],
          ),
          if (_sendMax) ...[
            BkSpace.gapSm,
            const Text(
              'Max sends everything except the network fee, which is worked out '
              'when you review.',
              style: BkType.caption,
            ),
          ],
          if (widget.chain == 'xrp' || widget.chain == 'stellar') ...[
            BkSpace.gapLg,
            BkNotice(
              message: widget.chain == 'xrp'
                  ? 'XRP keeps a 10 XRP base reserve — the account cannot drop '
                      'below it, and the destination must already exist (or be '
                      'funded with at least 10 XRP).'
                  : 'Stellar keeps a 1 XLM base reserve per account — the balance '
                      'cannot drop below it, and the destination must already exist.',
              tone: BkTone.warn,
            ),
          ],
          BkSpace.gapLg,
          BkField(
            label: 'Network fee (optional)',
            controller: _feeRate,
            keyboardType: TextInputType.number,
            mono: true,
            helper: 'Leave blank and the wallet picks a sensible fee. '
                '${_feeHint(widget.chain, c.isEvmChain(widget.chain))}',
          ),
          BkSpace.gapSm,
          BkButton.ghost(
            label: 'Use default fee',
            icon: Icons.restart_alt_rounded,
            onPressed: () => setState(() {
              _feeRate.clear();
              _error = null;
            }),
          ),
          if (_built != null) ...[
            BkSpace.gapXl,
            const BkSectionHeader(
              title: 'Review',
              padding: EdgeInsets.only(bottom: BkSpace.sm),
            ),
            BkCard(
              child: Column(
                children: [
                  BkKeyValue(label: 'To', text: _built!.summary.to, mono: true),
                  const BkDivider(),
                  BkKeyValue(
                    label: 'Amount',
                    value: BkAmount(
                      amount: formatUnits(_built!.summary.amount, sel.decimals),
                      symbol: sel.symbol,
                      chain: sel.chain.isEmpty ? widget.chain : sel.chain,
                      alignEnd: true,
                    ),
                    emphasize: true,
                  ),
                  const BkDivider(),
                  BkKeyValue(
                    label: 'Network fee',
                    hint: 'Paid to the network, not to Blockle',
                    text: _built!.fee,
                  ),
                  const BkDivider(),
                  BkKeyValue(
                      label: 'Transaction id', text: _built!.txid, mono: true),
                ],
              ),
            ),
          ],
          BkSpace.gapXl,
        ],
      ),
    );
  }

  /// The chain-specific fee unit, kept as a plain-language hint under the
  /// "Network fee" field instead of as its jargon label.
  String _feeHint(String chain, bool isEvm) {
    switch (chain) {
      case 'bitcoin':
      case 'litecoin':
      case 'dogecoin':
        return 'Advanced: a fee rate in sat/vB.';
      case 'block':
        return 'Advanced: a fee in base units.';
      case 'xrp':
        return 'Advanced: a fee in drops (default 10).';
      case 'stellar':
        return 'Advanced: a base fee in stroops (default 100).';
      default:
        return isEvm
            ? 'Advanced: max fee per gas, in wei.'
            : 'Advanced: a custom fee.';
    }
  }
}

/// RPC / Esplora endpoint editor (Accounts settings panel #1).
class EndpointsScreen extends StatefulWidget {
  const EndpointsScreen({super.key});
  @override
  State<EndpointsScreen> createState() => _EndpointsScreenState();
}

class _EndpointsScreenState extends State<EndpointsScreen> {
  @override
  Widget build(BuildContext context) {
    final c = context.watch<MultichainController>();
    return BkScaffold(
      title: 'Networks',
      subtitle: 'Where this wallet reads each chain from. Configuration only — '
          'no keys are stored here.',
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSectionHeader(
            title: 'Node addresses',
            subtitle: 'Override the public defaults if you run your own node.',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkTileGroup(children: [
            for (final chain in kDisplayChains)
              if (chain != 'block') _endpointTile(c, chain),
          ]),
          BkSectionHeader(
            title: 'Custom networks',
            subtitle: 'Any EVM network, by chain ID and node address.',
            actionLabel: 'Add',
            onAction: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const CustomNetworkEditScreen())),
          ),
          if (c.customNetworks.isEmpty)
            const BkCard(
              child: BkEmptyState(
                compact: true,
                icon: Icons.lan_outlined,
                headline: 'No custom networks',
                body:
                    'Add one and it uses the same account and address as your '
                    'other EVM chains.',
              ),
            )
          else
            BkTileGroup(children: [
              for (final n in c.customNetworks) _customNetTile(c, n),
            ]),
          const BkSectionHeader(
            title: 'Tokens',
            padding: EdgeInsets.only(top: BkSpace.xl, bottom: BkSpace.sm),
          ),
          const BkCard(
            tone: BkCardTone.nested,
            child: Text(
              'Every ERC-20 you hold on Ethereum, Base, Arbitrum, Optimism and '
              'Polygon is listed automatically — Blockle supplies the indexer, '
              'there is nothing to configure. BNB Chain and Avalanche use the '
              'built-in known-token list.',
              style: BkType.bodySm,
            ),
          ),
          const BkSectionHeader(
            title: 'Buy and sell with a card',
            subtitle: 'Handled by MoonPay.',
            padding: EdgeInsets.only(top: BkSpace.xl, bottom: BkSpace.sm),
          ),
          const BkCard(
            tone: BkCardTone.nested,
            child: Text(
              'MoonPay handles identity checks, payment and payout — this wallet '
              'never sees card or banking data. BLOCK is not on MoonPay: buy a '
              'supported asset and swap to or from BLOCK.',
              style: BkType.bodySm,
            ),
          ),
          BkSpace.gapLg,
          BkTileGroup(children: [
            _moonpayTile(c),
            _moonpaySignerTile(c),
          ]),
          BkSpace.gapXl,
        ],
      ),
    );
  }

  Widget _moonpayTile(MultichainController c) {
    final cfg = c.moonpayConfig;
    final live = cfg.isLive;
    return BkTile(
      title: 'MoonPay key',
      subtitle:
          '${c.hasMoonpayApiKeyOverride ? 'Custom' : 'Default'} · ${cfg.apiKey}',
      onTap: () => _editMoonpayKeySheet(c),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkBadge(
            label: live ? 'Live' : 'Sandbox',
            tone: live ? BkTone.good : BkTone.neutral,
            dot: true,
          ),
          if (c.hasMoonpayApiKeyOverride)
            BkIconButton(
              icon: Icons.restore_rounded,
              tooltip: 'Use the default key',
              color: Bk.textSecondary,
              onPressed: () => c.setMoonpayApiKey(null),
            ),
          const Icon(Icons.chevron_right_rounded,
              size: 20, color: Bk.textTertiary),
        ],
      ),
    );
  }

  Widget _moonpaySignerTile(MultichainController c) {
    final signer = c.moonpayConfig.signerUrl ?? '';
    return BkTile(
      title: 'MoonPay URL signer',
      subtitle:
          signer.isEmpty ? 'Not set — unsigned sandbox links only' : signer,
      onTap: () => _editMoonpaySignerSheet(c),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (signer.isNotEmpty)
            BkIconButton(
              icon: Icons.clear_rounded,
              tooltip: 'Clear the signer',
              color: Bk.textSecondary,
              onPressed: () => c.setMoonpaySignerUrl(null),
            ),
          const Icon(Icons.chevron_right_rounded,
              size: 20, color: Bk.textTertiary),
        ],
      ),
    );
  }

  Future<void> _editMoonpayKeySheet(MultichainController c) async {
    final ctrl = TextEditingController(
        text: c.hasMoonpayApiKeyOverride ? c.moonpayConfig.apiKey : '');
    final res = await bkShowSheet<bool>(
      context,
      title: 'MoonPay key',
      subtitle: 'The publishable key is client-side and safe to store here.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Publishable key',
            controller: ctrl,
            mono: true,
            showPaste: true,
            hintText: 'pk_test_… or pk_live_…',
            helper: 'Leave blank to use the built-in default.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Save',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    await c.setMoonpayApiKey(ctrl.text.trim());
  }

  Future<void> _editMoonpaySignerSheet(MultichainController c) async {
    final ctrl = TextEditingController(text: c.moonpayConfig.signerUrl ?? '');
    final res = await bkShowSheet<bool>(
      context,
      title: 'MoonPay URL signer',
      subtitle: 'Production links must be signed by your own endpoint.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Signer address',
            controller: ctrl,
            mono: true,
            showPaste: true,
            keyboardType: TextInputType.url,
            hintText: 'https://…/moonpay/sign',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Save',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    await c.setMoonpaySignerUrl(ctrl.text.trim());
  }

  Widget _customNetTile(MultichainController c, CustomNetwork n) {
    return BkTile(
      title: n.name,
      subtitle: 'Chain ${n.chainId} · ${n.nativeSymbol}\n${n.rpcUrl}',
      onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => CustomNetworkEditScreen(existing: n))),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkIconButton(
            icon: Icons.delete_outline_rounded,
            tooltip: 'Remove ${n.name}',
            destructive: true,
            onPressed: () async {
              final ok = await bkConfirmDestructive(
                context,
                title: 'Remove ${n.name}?',
                message:
                    'This removes the network from this wallet. Your funds '
                    'are not affected and you can add it again later.',
                confirmLabel: 'Remove network',
              );
              if (!ok || !mounted) return;
              await c.removeCustomNetwork(n.id);
            },
          ),
          const Icon(Icons.chevron_right_rounded,
              size: 20, color: Bk.textTertiary),
        ],
      ),
    );
  }

  Widget _endpointTile(MultichainController c, String chain) {
    final cfg = c.effectiveEndpoint(chain);
    final isUtxo =
        chain == 'bitcoin' || chain == 'litecoin' || chain == 'dogecoin';
    final value = isUtxo ? (cfg.esplora ?? '') : (cfg.rpcUrl ?? '');
    return BkTile(
      title: kChainLabels[chain] ?? chain,
      subtitle: value.isEmpty ? 'Not configured' : value,
      onTap: () => _editEndpointSheet(c, chain, isUtxo, value),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (c.hasEndpointOverride(chain))
            BkIconButton(
              icon: Icons.restore_rounded,
              tooltip: 'Use the default for ${kChainLabels[chain] ?? chain}',
              color: Bk.textSecondary,
              onPressed: () => c.resetEndpoint(chain),
            ),
          const Icon(Icons.chevron_right_rounded,
              size: 20, color: Bk.textTertiary),
        ],
      ),
    );
  }

  Future<void> _editEndpointSheet(
      MultichainController c, String chain, bool isUtxo, String current) async {
    final ctrl = TextEditingController(text: current);
    final res = await bkShowSheet<bool>(
      context,
      title: '${kChainLabels[chain] ?? chain} node',
      subtitle: isUtxo
          ? 'A block-explorer API this wallet reads balances from.'
          : 'A JSON-RPC node this wallet reads balances from.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: isUtxo ? 'Explorer address' : 'Node address',
            controller: ctrl,
            mono: true,
            showPaste: true,
            keyboardType: TextInputType.url,
            hintText: 'https://…',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.primary(
          label: 'Save',
          onPressed: () => Navigator.of(sheetCtx).pop(true),
        ),
      ),
    );
    if (res != true) return;
    if (isUtxo) {
      await c.setEndpoint(chain, esplora: ctrl.text.trim());
    } else {
      await c.setEndpoint(chain, rpcUrl: ctrl.text.trim());
    }
  }
}

/// Add / edit a user-added EVM network (MetaMask-style). Validates inputs and,
/// on save, optionally probes `eth_chainId` to WARN (non-blocking) on a chainId
/// mismatch before persisting.
class CustomNetworkEditScreen extends StatefulWidget {
  const CustomNetworkEditScreen({super.key, this.existing});
  final CustomNetwork? existing;
  @override
  State<CustomNetworkEditScreen> createState() =>
      _CustomNetworkEditScreenState();
}

class _CustomNetworkEditScreenState extends State<CustomNetworkEditScreen> {
  late final TextEditingController _name;
  late final TextEditingController _chainId;
  late final TextEditingController _rpc;
  late final TextEditingController _symbol;
  late final TextEditingController _decimals;
  late final TextEditingController _explorer;
  late final TextEditingController _indexer;

  bool _busy = false;
  String? _error;
  String? _warn;

  bool get _isEdit => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _name = TextEditingController(text: e?.name ?? '');
    _chainId = TextEditingController(text: e?.chainId.toString() ?? '');
    _rpc = TextEditingController(text: e?.rpcUrl ?? '');
    _symbol = TextEditingController(text: e?.nativeSymbol ?? 'ETH');
    _decimals = TextEditingController(text: (e?.decimals ?? 18).toString());
    _explorer = TextEditingController(text: e?.explorerUrl ?? '');
    _indexer = TextEditingController(text: e?.tokenIndexerUrl ?? '');
  }

  @override
  void dispose() {
    for (final c in [
      _name,
      _chainId,
      _rpc,
      _symbol,
      _decimals,
      _explorer,
      _indexer
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  CustomNetwork _draft() {
    final indexer = _indexer.text.trim();
    return CustomNetwork(
      id: _isEdit ? widget.existing!.id : slugifyNetworkName(_name.text),
      name: _name.text.trim(),
      chainId: int.tryParse(_chainId.text.trim()) ?? -1,
      rpcUrl: _rpc.text.trim(),
      nativeSymbol: _symbol.text.trim().isEmpty ? 'ETH' : _symbol.text.trim(),
      decimals: int.tryParse(_decimals.text.trim()) ?? 18,
      explorerUrl: _explorer.text.trim(),
      tokenIndexerUrl: indexer.isEmpty ? null : indexer,
    );
  }

  Future<void> _save() async {
    final c = context.read<MultichainController>();
    setState(() {
      _busy = true;
      _error = null;
      _warn = null;
    });
    final net = _draft();
    // Non-blocking chainId probe: WARN only, never prevents the add.
    final probed = await c.probeChainId(net.rpcUrl);
    if (probed != null && probed != net.chainId) {
      setState(() => _warn =
          'The node reports chain ID $probed, but you entered ${net.chainId}. '
              'It was saved anyway — double-check the chain ID.');
    }
    try {
      await c.addCustomNetwork(net,
          replacingId: _isEdit ? widget.existing!.id : null);
      if (!mounted) return;
      if (_warn == null) {
        Navigator.pop(context);
      } else {
        // Keep the screen up so the user sees the mismatch warning; it is
        // already persisted. Offer an explicit done.
        setState(() => _busy = false);
      }
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: _isEdit ? 'Edit network' : 'Add a network',
      subtitle:
          'Any EVM network. It reuses the account and address you already '
          'have for your other EVM chains.',
      scrollable: true,
      footer: _warn == null
          ? BkButton.primary(
              label: _isEdit ? 'Save network' : 'Add network',
              loading: _busy,
              onPressed: _busy ? null : _save,
            )
          : BkButton.primary(
              label: 'Done',
              onPressed: () => Navigator.pop(context),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: _error!,
              fix:
                  'Check the name, chain ID and node address, then save again.',
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          if (_warn != null) ...[
            BkNotice(message: _warn!, tone: BkTone.warn),
            BkSpace.gapLg,
          ],
          BkField(
            label: 'Network name',
            controller: _name,
            hintText: 'My EVM Network',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Chain ID',
            controller: _chainId,
            keyboardType: TextInputType.number,
            mono: true,
            hintText: '1',
            helper: 'The number the network identifies itself by.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Node address',
            controller: _rpc,
            keyboardType: TextInputType.url,
            mono: true,
            showPaste: true,
            hintText: 'https://…',
          ),
          BkSpace.gapLg,
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: BkField(
                  label: 'Coin ticker',
                  controller: _symbol,
                  hintText: 'ETH',
                ),
              ),
              BkSpace.hMd,
              Expanded(
                child: BkField(
                  label: 'Decimals',
                  controller: _decimals,
                  keyboardType: TextInputType.number,
                  mono: true,
                ),
              ),
            ],
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Explorer link base (optional)',
            controller: _explorer,
            keyboardType: TextInputType.url,
            mono: true,
            hintText: 'https://etherscan.io/tx/',
            helper: 'Used for the "view transaction" links.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Token indexer (optional)',
            controller: _indexer,
            keyboardType: TextInputType.url,
            mono: true,
            showPaste: true,
            hintText: 'https://<net>.g.alchemy.com/v2/<key>',
            helper: 'An Alchemy-style address turns on automatic token '
                'detection. It may embed a read-only key; it is stored in '
                'settings and never logged.',
          ),
          BkSpace.gapXl,
        ],
      ),
    );
  }
}

/// Hosts the MoonPay hosted buy widget in an in-app webview (mobile/desktop).
/// MoonPay runs the entire KYC + card/bank payment flow inside this webview and
/// delivers the purchased crypto to the wallet address baked into the URL — the
/// wallet itself never sees card numbers or PII.
/// Pops a [MoonPayTxn] when the SERVER (verified webhook) confirmed an
/// outcome, so a caller driving a multi-step flow can advance on fact rather
/// than asking the user to self-report. Pops null when the user left before
/// any authoritative status arrived — which is normal, since a payout can
/// land days later.
class MoonPayBuyScreen extends StatelessWidget {
  const MoonPayBuyScreen(
      {super.key, required this.url, required this.assetLabel});
  final String url;
  final String assetLabel;
  @override
  Widget build(BuildContext context) =>
      _MoonPayRampScreen(url: url, assetLabel: assetLabel, isSell: false);
}

/// Hosts the MoonPay hosted SELL (off-ramp) widget in an in-app webview
/// (mobile/desktop). MoonPay runs the entire KYC + payout flow inside this
/// webview: it shows the user a deposit address to send the crypto to and pays
/// fiat out to their bank — this wallet never handles PII or banking details.
class MoonPaySellScreen extends StatelessWidget {
  const MoonPaySellScreen(
      {super.key, required this.url, required this.assetLabel});
  final String url;
  final String assetLabel;
  @override
  Widget build(BuildContext context) =>
      _MoonPayRampScreen(url: url, assetLabel: assetLabel, isSell: true);
}

/// Shared on/off-ramp webview host. When MoonPay finishes and redirects back to
/// OUR origin (blockle.org/…) it carries the transactionId; we capture ONLY that
/// id and then poll the SERVER for the authoritative status — the status the
/// VERIFIED MoonPay webhook recorded, never the redirect URL's own
/// transactionStatus (which the user's browser controls). A banner reflects the
/// real state (processing / complete / failed).
class _MoonPayRampScreen extends StatefulWidget {
  const _MoonPayRampScreen(
      {required this.url, required this.assetLabel, required this.isSell});
  final String url;
  final String assetLabel;
  final bool isSell;
  @override
  State<_MoonPayRampScreen> createState() => _MoonPayRampScreenState();
}

class _MoonPayRampScreenState extends State<_MoonPayRampScreen> {
  String? _txId;
  MoonPayTxn? _status;
  Timer? _poll;
  bool _done = false;

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  // Capture the transaction id off the redirect back to our origin, then begin
  // polling the server. We read only the id — the status comes from the webhook.
  void _onNav(Uri? uri) {
    if (uri == null || _txId != null) return;
    if (!uri.host.toLowerCase().contains('blockle.org')) return;
    final q = uri.queryParameters;
    final id = q['transactionId'] ?? q['transactionid'] ?? q['id'];
    if (id == null || id.isEmpty) return;
    _txId = id;
    var tries = 0;
    _poll = Timer.periodic(const Duration(seconds: 4), (t) async {
      tries++;
      final s = await moonpayServerTxnStatus(id);
      if (!mounted) {
        t.cancel();
        return;
      }
      if (s != null) {
        final st = s.status.toLowerCase();
        setState(() => _status = s);
        if (st == 'completed' || st.contains('fail')) {
          setState(() => _done = true);
          t.cancel();
        }
      }
      if (tries >= 60) {
        t.cancel(); // ~4 min cap; the webhook may still arrive later
      }
    });
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.isSell
        ? 'Sell ${widget.assetLabel} for cash'
        : 'Buy ${widget.assetLabel} with a card';
    return BkScaffold(
      title: label,
      largeTitle: false,
      padded: false,
      child: Stack(children: [
        InAppWebView(
          initialUrlRequest: URLRequest(url: WebUri(widget.url)),
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            useOnLoadResource: false,
            // KYC identity capture (selfie / document) runs in the page — the
            // camera must play inline without a user gesture, and the iframe
            // MoonPay embeds needs camera/microphone/payment permission. Without
            // this the BUY flow silently stalls at verification (sell rarely hits
            // the document step, which is why it looked like only buy was broken).
            mediaPlaybackRequiresUserGesture: false,
            allowsInlineMediaPlayback: true,
            iframeAllow: 'camera; microphone; payment; geolocation',
            iframeAllowFullscreen: true,
            // 3-D Secure / Apple Pay / bank-link steps open popups.
            supportMultipleWindows: true,
            javaScriptCanOpenWindowsAutomatically: true,
          ),
          // GRANT the camera/microphone the KYC step requests (there is no card
          // data here — MoonPay hosts the whole flow; we just host the view).
          onPermissionRequest: (c, req) async => PermissionResponse(
            resources: req.resources,
            action: PermissionResponseAction.GRANT,
          ),
          // A popup (3DS / Apple Pay / Plaid) — load it in THIS webview so the
          // payment step completes instead of dead-ending on a blank window.
          onCreateWindow: (c, win) async {
            final u = win.request.url;
            if (u != null) c.loadUrl(urlRequest: URLRequest(url: u));
            return false;
          },
          onLoadStart: (c, u) => _onNav(u),
          onUpdateVisitedHistory: (c, u, _) => _onNav(u),
        ),
        if (_txId != null) _banner(),
      ]),
    );
  }

  Widget _banner() {
    final s = _status;
    final st = (s?.status ?? 'pending').toLowerCase();
    final failed = st.contains('fail');
    final completed = st == 'completed';
    final text = s == null
        ? 'Confirming your transaction…'
        : failed
            ? 'The transaction failed — a failed order is never charged.'
            : completed
                ? (widget.isSell
                    ? 'Sold — cash is on its way to your bank.'
                    : 'Complete — the crypto is in your wallet.')
                : 'Processing… this can take a few minutes.';
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(BkSpace.md),
          child: BkNotice(
            message: text,
            tone: failed
                ? BkTone.bad
                : completed
                    ? BkTone.good
                    : BkTone.info,
            icon: failed
                ? Icons.error_outline_rounded
                : completed
                    ? Icons.check_circle_outline_rounded
                    : Icons.sync_rounded,
            actionLabel: _done ? 'Done' : null,
            // Hand the authoritative status back. A caller running a checkout
            // flow uses it to complete the step itself.
            onAction: _done
                ? () => Navigator.of(context).maybePop<MoonPayTxn?>(_status)
                : null,
          ),
        ),
      ),
    );
  }
}
