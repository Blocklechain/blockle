// wallet_tab.dart — the WALLET HOME: the BLOCK balance, the chains this wallet
// holds, its BLOCK-20 tokens, and recent BLOCK activity.
//
// This is where the design spends its boldness: ONE hero amount (the BLOCK
// balance) and ONE primary action (Send, pinned in the footer where a thumb
// reaches it). Everything else is quiet, labelled and tabular.
//
// A BLOCK amount is never shown in dollars — there is no BLOCK/USD oracle and
// the rule is structural: `BkAmount(chain: 'block')` drops any fiat value it is
// given. Token prices on this screen are quoted in BLOCK.
//
// Built entirely on the shared kit (lib/ui) — see lib/ui/README.md.

import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../multichain/chains/chain_adapter.dart' show Balance;
import '../services/chain.dart';
import '../services/open_url.dart';
import '../services/token_list.dart';
import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';

import '../widgets/chain_icon.dart';
import 'blockshot_screen.dart';
import 'send.dart';
import 'receive.dart';
import 'moonpay_swap.dart';
import 'swap_cross_chain.dart';
import 'queue.dart';
import 'wallet/wallet_widgets.dart';

class WalletTab extends StatefulWidget {
  const WalletTab({super.key});
  @override
  State<WalletTab> createState() => _WalletTabState();
}

class _WalletTabState extends State<WalletTab> {
  Map<String, dynamic>? _account;
  List<Map<String, dynamic>> _tokens = [];
  List<Map<String, dynamic>> _pools = const [];
  bool _loading = true;

  /// Set when a refresh failed, so the screen can say what went wrong AND what
  /// to do next instead of silently showing dashes.
  String? _error;

  // The other chains shown (with live native balances) on the home page so it's
  // a true multi-currency wallet, not BLOCK-only. The full set + per-asset
  // buy/sell lives on the Accounts tab.
  static const _homeChains = [
    'ethereum',
    'base',
    'bitcoin',
    'solana',
    'polygon',
    'arbitrum',
  ];
  Map<String, Balance?> _native = {};
  // Owned NON-native tokens per chain (balance > 0), for the by-chain section.
  Map<String, List<Balance>> _chainTokens = {};
  bool _vaultLocked = false;
  Timer? _poll;
  Map<String, List<Balance>> _chainTokensTmp = {};

  @override
  void initState() {
    super.initState();
    _refresh();
    // Balances settle a block after a buy/sell — poll while the tab is open so
    // they update on their own once the tx confirms (silent: no spinner).
    _poll = Timer.periodic(const Duration(seconds: 25), (_) {
      if (mounted) _refresh(silent: true);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    final app = context.read<AppState>();
    final mc = context.read<MultichainController>();
    try {
      final addr = app.store.address;
      final acct = await app.chain.account(addr);
      final toks = await _loadTokens(app.chain, addr);
      final native = await _loadNative(mc); // also fills _chainTokensTmp
      final pools = await app.chain.pools();
      if (!mounted) return;
      setState(() {
        _account = acct;
        _tokens = toks;
        _pools = pools;
        _native = native;
        _chainTokens = _chainTokensTmp;
        _vaultLocked = !mc.vaultUnlocked;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  /// Load each home chain's native-coin balance in parallel. A locked vault or a
  /// read error just yields null for that chain (rendered as "Unavailable"),
  /// never a crash and never a fabricated zero.
  Future<Map<String, Balance?>> _loadNative(MultichainController mc) async {
    if (!mc.vaultUnlocked) return {};
    final out = <String, Balance?>{};
    _chainTokensTmp = {};
    await Future.wait(_homeChains.map((ch) async {
      try {
        final bals = await mc.balancesFor(ch);
        final ticker = mc.chainTicker(ch).toUpperCase();
        Balance? nat;
        for (final b in bals) {
          if (b.asset.symbol.toUpperCase() == ticker) {
            nat = b;
            break;
          }
        }
        out[ch] = nat ?? (bals.isNotEmpty ? bals.first : null);
        // Non-native rows with a positive balance = tokens this address holds
        // on that chain (the adapter auto-discovers them).
        final toks = bals.where((b) {
          if (b.asset.symbol.toUpperCase() == ticker) return false;
          if (b.asset.kind == 'native') return false;
          final v = double.tryParse(b.display.replaceAll(',', '')) ?? 0;
          return v > 0;
        }).toList();
        _chainTokensTmp[ch] = toks;
      } catch (_) {
        out[ch] = null;
      }
    }));
    return out;
  }

  /// Tokens to list: every BLOCK-20 this address HOLDS (auto-detected through
  /// the node's holder read — parity with the web wallet, so a token bought on
  /// the DEX shows up by itself) merged with the user's imported watch-list
  /// (listed even at zero balance, e.g. right after a buy that is still
  /// pending). Imported ids are read with the holder so their balance fills in.
  Future<List<Map<String, dynamic>>> _loadTokens(Chain chain, String? holder) async {
    final imported = await listBlockTokens();
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    if (holder != null && holder.isNotEmpty) {
      for (final h in await chain.addressTokens(holder, extraContracts: imported)) {
        final id = '${h['id']}'.toLowerCase();
        if (id.isEmpty || !seen.add(id)) continue;
        out.add({'imported': imported.any((e) => e.toLowerCase() == id), ...h});
      }
    }
    for (final id in imported) {
      if (!seen.add(id.toLowerCase())) continue;
      final info = await chain.token(id, holder: holder);
      out.add({
        'id': id,
        'imported': true,
        ...?info,
        if (info != null && info['balance'] == null) 'balance': 0,
      });
    }
    return out;
  }

  // =========================================================================
  // BUILD
  // =========================================================================

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final addr = app.store.address ?? '';
    final txs = (_account?['txs'] as List?) ?? const [];

    return BkScaffold.slivers(
      title: 'Wallet',
      subtitle: 'Your BLOCK balance and every chain you hold.',
      actions: [
        BkIconButton(
          icon: Icons.swap_horiz_rounded,
          tooltip: 'Switch wallet',
          color: Bk.textSecondary,
          onPressed: () => _walletSwitcher(app),
        ),
      ],
      onRefresh: _refresh,
      footer: Row(
        children: [
          Expanded(
            child: BkButton.secondary(
              label: 'Receive',
              icon: Icons.south_west_rounded,
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => const ReceiveScreen())),
            ),
          ),
          BkSpace.hMd,
          Expanded(
            child: BkButton.primary(
              label: 'Send',
              icon: Icons.north_east_rounded,
              onPressed: () => Navigator.push(context,
                      MaterialPageRoute<void>(builder: (_) => const SendScreen()))
                  .then((_) => _refresh()),
            ),
          ),
        ],
      ),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_error != null) ...[
                BkErrorBanner(
                  message: "Couldn't refresh your wallet",
                  fix: 'Check your connection, then try again. Your coins are '
                      'untouched — this screen only reads balances.',
                  detail: _error,
                  onRetry: _refresh,
                  onDismiss: () => setState(() => _error = null),
                ),
                BkSpace.gapLg,
              ],
              _balanceCard(addr),
              BkSpace.gapXl,
              _quickActions(),
              _assetsSection(),
              ..._ownedTokensByChain(),
              _blockTokensSection(),
              _activitySection(txs),
            ],
          ),
        ),
      ],
    );
  }

  // ---- the one bold moment ------------------------------------------------

  Widget _balanceCard(String addr) {
    final balFmt = (_account?['balanceFmt'] ?? '').toString();
    final hasBalance = balFmt.isNotEmpty;
    return BkFadeIn(
      child: BkCard(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.lg, BkSpace.xl, BkSpace.lg, BkSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkSwap(
              showFirst: hasBalance || !_loading,
              first: BkAmount(
                // BLOCK is shown in BLOCK. There is no BLOCK/USD rate, and the
                // widget would drop one if it were passed.
                amount: hasBalance ? balFmt : '—',
                symbol: 'BLOCK',
                chain: 'block',
                size: BkAmountSize.hero,
                label: 'Total balance',
              ),
              second: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkSkeleton(width: 96, height: 11),
                  SizedBox(height: BkSpace.sm),
                  BkSkeleton(width: 210, height: 38, radius: BkRadius.md),
                ],
              ),
            ),
            BkSpace.gapLg,
            const Text('Your BLOCK address', style: BkType.labelSm),
            BkSpace.gapSm,
            BkCard(
              tone: BkCardTone.nested,
              padding: const EdgeInsets.all(BkSpace.md),
              radius: BkRadius.md,
              semanticLabel: 'Copy your BLOCK address',
              onTap: addr.isEmpty ? null : () => _copyAddress(addr),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 20),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        addr.isEmpty ? 'No wallet selected' : shortAddrWide(addr),
                        style: BkType.mono,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    BkSpace.hSm,
                    Icon(
                      addr.isEmpty
                          ? Icons.error_outline_rounded
                          : Icons.copy_rounded,
                      size: 16,
                      color: Bk.textSecondary,
                    ),
                  ],
                ),
              ),
            ),
            BkSpace.gapSm,
            Text(
              addr.isEmpty
                  ? 'Create or import a wallet to get an address.'
                  : 'Tap to copy. Share it to be paid in BLOCK.',
              style: BkType.caption,
            ),
          ],
        ),
      ),
    );
  }

  void _copyAddress(String addr) {
    Clipboard.setData(ClipboardData(text: addr));
    bkSnack(context, 'Address copied', tone: BkTone.good);
  }

  // ---- everything else is quiet -------------------------------------------

  Widget _quickActions() => BkTileGroup(
        header: 'Move money',
        children: [
          BkTile(
            icon: Icons.swap_horiz_rounded,
            title: 'Swap',
            subtitle: 'Trade one coin for another',
            onTap: () => Navigator.push(context,
                    MaterialPageRoute<void>(builder: (_) => const MoonPaySwapScreen()))
                .then((_) => _refresh()),
          ),
          BkTile(
            icon: Icons.sync_alt_rounded,
            title: 'Cross-chain swap',
            subtitle: 'Custodial, relayer-settled swaps between chains (preview)',
            onTap: () => Navigator.push(context,
                MaterialPageRoute<void>(builder: (_) => const SwapCrossChainScreen())),
          ),
          BkTile(
            icon: Icons.add_card_rounded,
            title: 'Buy with a card',
            subtitle: 'Top up from your bank or card',
            onTap: () => context.read<AppState>().setTab(1),
          ),
          BkTile(
            icon: Icons.sell_outlined,
            title: 'Sell for cash',
            subtitle: 'Cash out to your bank or card',
            onTap: () => context.read<AppState>().setTab(1),
          ),
          BkTile(
            icon: Icons.receipt_long_rounded,
            title: 'Transaction queue',
            subtitle: 'Anything still waiting to confirm',
            onTap: () => Navigator.push(context,
                MaterialPageRoute<void>(builder: (_) => const QueueScreen())),
          ),
        ],
      );

  Widget _assetsSection() {
    final loadingChains = _loading && _native.isEmpty && !_vaultLocked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'Assets',
          subtitle: 'Live balances · tap one for details',
          // `trailing:` rather than `actionLabel:` — see the note in the
          // report: BkSectionHeader's own text action renders an expanding
          // button inside a Row.
          trailing: BkButton.ghost(
            label: 'All chains',
            onPressed: () => context.read<AppState>().setTab(1),
          ),
        ),
        if (_vaultLocked)
          BkNotice(
            message: 'Your other chains are locked. Unlock your multi-chain '
                'accounts to see ETH, BTC, SOL and the rest here.',
            tone: BkTone.info,
            icon: Icons.lock_outline_rounded,
            actionLabel: 'Unlock accounts',
            onAction: () => context.read<AppState>().setTab(1),
          )
        else if (loadingChains)
          BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 4))
        else
          BkTileGroup(
            children: [for (final ch in _homeChains) _nativeTile(ch)],
          ),
      ],
    );
  }

  Widget _nativeTile(String chain) {
    final mc = context.read<MultichainController>();
    final ticker = mc.chainTicker(chain);
    final label = mc.chainLabel(chain);
    final bal = _native[chain];
    final unavailable = bal == null || bal.error != null;
    return BkTile(
      leading: ChainIcon(chain, symbol: ticker, radius: 17),
      title: ticker.toUpperCase(),
      subtitle: label,
      chevron: false,
      trailing: unavailable
          ? const BkBadge(label: 'Unavailable', tone: BkTone.warn)
          : BkAmount(
              amount: walletFormatAmount(bal.display),
              symbol: ticker,
              chain: chain,
              alignEnd: true,
              showTicker: false,
            ),
      onTap: () => openWalletAsset(
        context,
        WalletAsset(
          chain: chain,
          symbol: ticker,
          name: label,
          decimals: bal?.asset.decimals,
          amount: unavailable ? null : bal.display,
        ),
        // Only reached if no detail page is registered at all (main.dart
        // registers one at startup) — then the per-chain account view is the
        // nearest thing to an asset's own page.
        fallback: () => context.read<AppState>().setTab(1),
      ),
    );
  }

  /// One labelled group per chain that holds at least one non-native token.
  List<Widget> _ownedTokensByChain() {
    final mc = context.read<MultichainController>();
    final out = <Widget>[];
    for (final ch in _homeChains) {
      final toks = _chainTokens[ch] ?? const <Balance>[];
      if (toks.isEmpty) continue;
      out.add(BkTileGroup(
        header: '${mc.chainLabel(ch)} tokens',
        children: [for (final b in toks) _chainTokenTile(ch, b)],
      ));
    }
    return out;
  }

  Widget _chainTokenTile(String chain, Balance b) {
    final sym = b.asset.symbol.toUpperCase();
    final name = b.asset.name?.isNotEmpty == true ? b.asset.name! : sym;
    return BkTile(
      leading: AssetIcon(
        chainId: chain,
        symbol: sym,
        isToken: true,
        logoUri: b.asset.logo,
        address: b.asset.address,
        radius: 17,
      ),
      title: sym,
      subtitle: name,
      chevron: false,
      trailing: b.error != null
          ? const BkBadge(label: 'Unavailable', tone: BkTone.warn)
          : BkAmount(
              amount: walletFormatAmount(b.display),
              symbol: sym,
              chain: chain,
              alignEnd: true,
              showTicker: false,
            ),
      onTap: () => openWalletAsset(
        context,
        WalletAsset(
          chain: chain,
          symbol: sym,
          name: b.asset.name,
          contract: b.asset.address,
          logoUri: b.asset.logo,
          decimals: b.asset.decimals,
          amount: b.error != null ? null : b.display,
        ),
        // Only reached if no detail page is registered at all — see
        // main.dart, which registers one at startup.
        fallback: () => context.read<AppState>().setTab(1),
      ),
    );
  }

  // ---- BLOCK-20 tokens ----------------------------------------------------

  Widget _blockTokensSection() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSectionHeader(
            title: 'BLOCK-20 tokens',
            subtitle: 'Priced in BLOCK · tap one to trade or send',
            trailing: BkButton.ghost(
              label: 'Import',
              icon: Icons.add_rounded,
              onPressed: _importToken,
            ),
          ),
          if (_tokens.isEmpty)
            BkCard(
              padding: EdgeInsets.zero,
              child: BkEmptyState(
                compact: true,
                iconName: 'coin',
                icon: Icons.toll_outlined,
                headline: 'No BLOCK-20 tokens yet',
                body: 'Tokens you buy on the Blockle DEX show up here on their '
                    'own. You can also add one by its contract ID.',
                actionLabel: 'Import a token',
                onAction: _importToken,
              ),
            )
          else
            BkTileGroup(
              footer: 'Token prices are quoted in BLOCK — there is no '
                  'BLOCK-to-dollar rate.',
              children: [for (final t in _tokens) _tokenTile(t)],
            ),
        ],
      );

  Widget _tokenTile(Map<String, dynamic> t) {
    final sym = (t['symbol'] ?? '?').toString();
    final name = (t['name'] ?? 'Unknown token').toString();
    final dec = (t['decimals'] as num?)?.toInt() ?? 0;
    final cid = _contractOf(t);
    final px = blockshotPriceOf(_pools, cid);
    final balRaw = t['balance'];
    String? bal;
    if (balRaw is num) {
      bal = dec > 0
          ? (balRaw / _pow10(dec)).toStringAsFixed(dec > 6 ? 6 : dec)
          : balRaw.toString();
    }
    return BkTile(
      leading: AssetIcon(
        chainId: (t['chain'] ?? 'block').toString(),
        symbol: sym,
        isToken: true,
        logoUri: (t['logoURI'] ?? t['logo'] ?? t['image'])?.toString(),
        address: cid.isEmpty ? null : cid,
        radius: 17,
      ),
      title: sym,
      subtitle: name,
      chevron: false,
      trailing: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (bal == null)
            const BkBadge(label: 'Unavailable', tone: BkTone.warn)
          else
            BkAmount(
              amount: walletFormatAmount(bal),
              symbol: sym,
              chain: 'block',
              alignEnd: true,
              showTicker: false,
            ),
          if (px > 0) ...[
            const SizedBox(height: BkSpace.xxs),
            Text('${_fmtPx(px)} BLOCK each', style: BkType.caption),
          ],
        ],
      ),
      onTap: () => openWalletAsset(
        context,
        WalletAsset(
          chain: 'block',
          symbol: sym,
          name: name,
          contract: cid.isEmpty ? null : cid,
          decimals: dec,
          logoUri: (t['logoURI'] ?? t['logo'] ?? t['image'])?.toString(),
          amount: bal == null ? null : walletFormatAmount(bal),
        ),
        fallback: () => _tokenActions(sym, name, cid, dec, px),
      ),
      // Trade / send stay one gesture away even once the asset page is wired.
      onLongPress: () => _tokenActions(sym, name, cid, dec, px),
    );
  }

  /// The per-token actions that used to be two cramped buttons inside the row.
  Future<void> _tokenActions(
      String sym, String name, String cid, int dec, double px) async {
    if (cid.isEmpty) {
      bkSnack(context, 'This token has no contract ID',
          tone: BkTone.warn,
          fix: 'Re-import it from the token page to trade or send it.');
      return;
    }
    await bkShowSheet<void>(
      context,
      title: sym,
      subtitle: name,
      builder: (ctx) => BkTileGroup(
        children: [
          if (px > 0)
            BkTile(
              icon: Icons.swap_vert_rounded,
              title: 'Buy or sell',
              subtitle: '${_fmtPx(px)} BLOCK each right now',
              onTap: () {
                Navigator.of(ctx).pop();
                openBlockshotTrade(context, cid, onTraded: _refresh);
              },
            )
          else
            const BkTile(
              icon: Icons.swap_vert_rounded,
              title: 'Buy or sell',
              subtitle: 'No trading pool for this token yet',
              enabled: false,
            ),
          BkTile(
            icon: Icons.north_east_rounded,
            title: 'Send $sym',
            subtitle: 'Transfer to another BLOCK address',
            onTap: () {
              Navigator.of(ctx).pop();
              Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => SendScreen(
                      token: {'contract': cid, 'decimals': dec, 'symbol': sym}),
                ),
              ).then((_) => _refresh());
            },
          ),
          BkTile(
            icon: Icons.content_copy_rounded,
            title: 'Copy contract ID',
            subtitle: shortAddr(cid),
            onTap: () {
              Navigator.of(ctx).pop();
              Clipboard.setData(ClipboardData(text: cid));
              bkSnack(context, 'Contract ID copied', tone: BkTone.good);
            },
          ),
        ],
      ),
    );
  }

  Future<void> _importToken() async {
    final ctrl = TextEditingController();
    final id = await bkShowSheet<String>(
      context,
      title: 'Import a token',
      subtitle: 'Add a BLOCK-20 token by its contract ID so it shows in your '
          'wallet.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Token contract ID',
            controller: ctrl,
            autofocus: true,
            mono: true,
            showPaste: true,
            hintText: '64 characters',
            helper: 'Copy it from the token\'s page on the explorer or the DEX.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => ValueListenableBuilder<TextEditingValue>(
          valueListenable: ctrl,
          builder: (_, value, __) {
            final ready = value.text.trim().isNotEmpty;
            return BkButton.primary(
              label: 'Import token',
              onPressed: ready
                  ? () => Navigator.of(sheetCtx).pop(value.text.trim())
                  : null,
              disabledReason: 'Paste the token\'s contract ID first.',
            );
          },
        ),
      ),
    );
    if (id == null || id.isEmpty) return;
    // Verify it really is a token before saving it to the watch-list.
    try {
      final r = await http.get(Uri.parse('https://blockle.org/api/token/$id'));
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      final res = (j['result'] ?? j) as Map<String, dynamic>;
      if (res['isToken'] != true) {
        if (!mounted) return;
        bkSnack(context, 'That is not a BLOCK-20 token',
            tone: BkTone.bad,
            fix: 'Check the contract ID on the token\'s page and try again.');
        return;
      }
    } catch (_) {
      if (!mounted) return;
      bkSnack(context, "Couldn't reach the token",
          tone: BkTone.bad,
          fix: 'Check your connection and the contract ID, then try again.');
      return;
    }
    await rememberBlockToken(id);
    if (!mounted) return;
    bkSnack(context, 'Token imported', tone: BkTone.good);
    await _refresh();
  }

  // ---- BLOCK activity -----------------------------------------------------

  Widget _activitySection(List<dynamic> txs) {
    final rows = txs.take(15).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'Recent BLOCK activity',
          subtitle: rows.isEmpty ? null : 'Tap one to open it in the explorer',
        ),
        if (_loading && rows.isEmpty)
          BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 3))
        else if (rows.isEmpty)
          BkCard(
            padding: EdgeInsets.zero,
            child: BkEmptyState(
              compact: true,
              icon: Icons.history_rounded,
              headline: 'No BLOCK transactions yet',
              body: 'Payments in and out of this address will be listed here, '
                  'newest first.',
              actionLabel: 'Show my address',
              onAction: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => const ReceiveScreen())),
            ),
          )
        else
          BkCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0) const BkDivider(indent: BkSpace.lg),
                  _txTile(rows[i] as Map<String, dynamic>),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _txTile(Map<String, dynamic> t) {
    final txid = (t['txid'] ?? '').toString();
    final net = t['net'] as num?;
    final inc = net != null
        ? net > 0
        : (t['incoming'] == true || t['direction'] == 'in');
    final val = net != null
        ? historyAmountLabel(t)
        : (t['valueFmt'] ?? t['value'] ?? '').toString();
    return BkTile(
      leading: BkIconBadge(
        icon: inc ? Icons.south_west_rounded : Icons.north_east_rounded,
        color: inc ? Bk.statusGood : Bk.textSecondary,
      ),
      title: inc ? 'Received' : 'Sent',
      subtitle: txid.isEmpty ? 'Transaction' : shortAddr(txid),
      chevron: false,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (val.isNotEmpty)
            Text(val, style: BkType.amount.copyWith(
                color: inc ? Bk.statusGood : Bk.textPrimary)),
          if (txid.isNotEmpty) ...[
            BkSpace.hSm,
            const Icon(Icons.open_in_new_rounded,
                size: 14, color: Bk.textTertiary),
          ],
        ],
      ),
      onTap: txid.isEmpty
          ? null
          : () => openExternal('https://blockle.org/tx/$txid'),
      onLongPress: txid.isEmpty
          ? null
          : () {
              Clipboard.setData(ClipboardData(text: txid));
              bkSnack(context, 'Transaction ID copied', tone: BkTone.good);
            },
    );
  }

  // ---- wallet switcher ----------------------------------------------------

  Future<void> _walletSwitcher(AppState app) async {
    final wallets = await app.store.list();
    if (!mounted) return;
    await bkShowSheet<void>(
      context,
      title: 'Your wallets',
      subtitle: 'The selected wallet is the one this screen shows.',
      builder: (ctx) => BkTileGroup(
        children: [
          for (final w in wallets)
            BkTile(
              leading: BkIconBadge(
                icon: w.active
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_off_rounded,
                color: w.active ? Bk.brand : Bk.textSecondary,
                fill: w.active ? Bk.brandWash : Bk.bgRaised2,
              ),
              title: w.label,
              subtitle: shortAddrWide(w.address),
              chevron: false,
              trailing: w.watchOnly
                  ? const BkBadge(label: 'Watch only', tone: BkTone.neutral)
                  : (w.active
                      ? const BkBadge(label: 'In use', tone: BkTone.brand)
                      : null),
              onTap: w.active
                  ? null
                  : () async {
                      final nav = Navigator.of(ctx);
                      await app.store.select(w.id);
                      app.refresh();
                      nav.pop();
                      _refresh();
                    },
            ),
        ],
      ),
    );
  }

  // ---- small display helpers ---------------------------------------------

  static String _contractOf(Map<String, dynamic> t) =>
      (t['contract'] ?? t['address'] ?? t['id'] ?? '').toString();

  /// A token's BLOCK price, trimmed for display (never rounded up to zero).
  static String _fmtPx(double n) {
    if (n >= 1) return n.toStringAsFixed(2);
    var s = n.toStringAsFixed(8);
    s = s.replaceFirst(RegExp(r'0+$'), '');
    if (s.endsWith('.')) s = s.substring(0, s.length - 1);
    return s;
  }

  static double _pow10(int n) {
    var r = 1.0;
    for (var i = 0; i < n; i++) {
      r *= 10;
    }
    return r;
  }
}
