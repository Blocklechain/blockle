// asset_detail_screen.dart — ONE page per asset, generated from whatever the
// wallet actually knows about it. Every asset gets one: the twenty built-in
// chains, every ERC-20 / SPL / BLOCK-20 in the registry, every token the
// auto-importer discovered, every coin on a user-added custom network. Nothing
// here is keyed off a hardcoded list of "supported" assets.
//
// HOW IT IS OPENED (one call, from anywhere):
//
//   AssetDetailScreen.open(context, asset: ref, amountBase: '…');
//   AssetDetailScreen.openHolding(context, portfolioHoldingRow);
//   AssetDetailScreen.openBalance(context, balance);
//
// There are two pages in here, and which one you get is decided by the asset,
// never by the caller:
//
//   PRICED ASSET (BTC/ETH/SOL/…): holding + fiat value, a range-selectable
//   price chart with a scrub readout, the change/high/low over that range, the
//   chain, the address, this asset's activity, and Send / Receive / Swap.
//
//   BLOCK-DENOMINATED ASSET (native BLOCK, every BLOCK-20 / BLOCK-20S incl.
//   USDB, and wBLOCK): NO price chart and NO fiat figure, ever. There is no
//   BLOCK/US-dollar oracle, and inventing one — even by converting through
//   another coin — is a standing product prohibition. So this page is not the
//   priced page with the chart cut out: it is built from on-chain facts
//   instead, which is what a BLOCK holder can actually use — confirmed vs
//   spendable balance, total received and sent, transaction count,
//   confirmations on the latest transaction, the chain tip and circulating
//   supply, and the real per-transaction history from the node.
//
// THE RULE IS ENFORCED HERE, NOT TRUSTED TO CALLERS:
//   • [_blockDenom] is computed from the asset (multichain/denomination.dart),
//     and the priced body is unreachable when it is true.
//   • [_loadSeries] early-returns for a BLOCK-denominated asset and asserts
//     that the history service also refuses it.
//   • every fiat string on this page goes through [_fiat], which returns null
//     for a BLOCK-denominated asset, and every amount goes through [BkAmount],
//     which drops a fiat argument for one.
//
// READ-ONLY. This screen reads existing services (chain adapters, the node's
// explorer API, the shared price service, the activity engine) and owns no
// money path: Send opens the normal gated send flow, Receive shows an address.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../multichain/chains/chain_adapter.dart'
    show AssetRef, Balance, formatUnits;
import '../multichain/asset_links.dart';
import '../multichain/denomination.dart' show isBlockDenominated;
import '../multichain/portfolio.dart' as pf;
import '../multichain/prices.dart' show PriceService, priceKey;
import '../services/open_url.dart' show openExternal;
import '../services/price_history.dart';
import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../state/wallet_controller.dart';
import '../theme.dart';
import '../ui/charts/price_chart.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import '../widgets/chain_icon.dart' show AssetIcon;
import 'accounts_screen.dart' show MultiSendScreen;
import 'moonpay_swap.dart' show MoonPaySwapScreen;

/// Whole-unit amount text for display: EXACT string conversion from base units
/// (never through a double — an 18-decimal amount does not survive a float),
/// thousands-grouped, trimmed to [maxFrac] decimals. A null/empty amount is an
/// em dash, not a zero: "we do not know" and "you have none" are different
/// statements. Public so the holdings rows that link here can render the same
/// figure the detail page does.
String assetAmountText(String? base, int decimals, {int maxFrac = 8}) {
  if (base == null || base.isEmpty) return '—';
  String s;
  try {
    s = formatUnits(base.startsWith('-') ? base.substring(1) : base, decimals);
  } catch (_) {
    return base;
  }
  final dot = s.indexOf('.');
  var ip = dot < 0 ? s : s.substring(0, dot);
  var fp = dot < 0 ? '' : s.substring(dot + 1);
  if (fp.length > maxFrac) fp = fp.substring(0, maxFrac);
  fp = fp.replaceFirst(RegExp(r'0+$'), '');
  final b = StringBuffer();
  for (var i = 0; i < ip.length; i++) {
    if (i > 0 && (ip.length - i) % 3 == 0) b.write(',');
    b.write(ip[i]);
  }
  ip = b.toString();
  return fp.isEmpty ? ip : '$ip.$fp';
}

/// The per-asset detail page.
class AssetDetailScreen extends StatefulWidget {
  const AssetDetailScreen({
    super.key,
    required this.asset,
    this.amountBase,
    this.priceUsd,
  });

  /// The asset this page is about. Everything else is looked up from it.
  final AssetRef asset;

  /// The holding in BASE UNITS, if the caller already has it (a holdings row, a
  /// balance read). Null means "go and read it".
  final String? amountBase;

  /// A spot price the caller already resolved, to avoid a second lookup.
  /// IGNORED for BLOCK-denominated assets.
  final double? priceUsd;

  /// Push the page for [asset]. The one entry point every surface should use.
  static Future<void> open(
    BuildContext context, {
    required AssetRef asset,
    String? amountBase,
    double? priceUsd,
  }) {
    return Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (_) => AssetDetailScreen(
        asset: asset,
        amountBase: amountBase,
        priceUsd: priceUsd,
      ),
    ));
  }

  /// Open from a `portfolio()` holdings/unpriced row:
  /// `{chain, asset:{…}, symbol, amountBase, decimals, priceUsd}`.
  static Future<void> openHolding(
    BuildContext context,
    Map<String, dynamic> holding,
  ) {
    final a = holding['asset'];
    final map = a is Map ? a : const <dynamic, dynamic>{};
    final chain = '${map['chain'] ?? holding['chain'] ?? ''}';
    final symbol = '${map['symbol'] ?? holding['symbol'] ?? ''}';
    final dec = (map['decimals'] as num?)?.toInt() ??
        (holding['decimals'] as num?)?.toInt() ??
        0;
    final addr = map['address']?.toString();
    final price = holding['priceUsd'];
    return open(
      context,
      asset: AssetRef(
        chain: chain,
        kind: '${map['kind'] ?? (addr == null ? 'native' : 'token')}',
        symbol: symbol,
        decimals: dec,
        address: (addr == null || addr.isEmpty) ? null : addr,
        name: map['name']?.toString(),
        logo: map['logo']?.toString(),
      ),
      amountBase: holding['amountBase']?.toString(),
      priceUsd: price is num ? price.toDouble() : null,
    );
  }

  /// Open from a chain adapter [Balance] row.
  static Future<void> openBalance(
    BuildContext context,
    Balance balance, {
    double? priceUsd,
  }) {
    return open(
      context,
      asset: balance.asset,
      amountBase: balance.confirmed,
      priceUsd: priceUsd,
    );
  }

  @override
  State<AssetDetailScreen> createState() => _AssetDetailScreenState();
}

class _AssetDetailScreenState extends State<AssetDetailScreen> {
  // ---- identity ------------------------------------------------------------
  AssetRef get _asset => widget.asset;
  String get _symbol => _asset.symbol.isEmpty ? _chainTicker : _asset.symbol;
  bool get _isToken =>
      _asset.kind != 'native' && (_asset.address ?? '').isNotEmpty;

  /// THE GATE. True for native BLOCK, every BLOCK-20 / BLOCK-20S (USDB
  /// included) and wBLOCK. No fiat and no price chart may be rendered for
  /// these, and the priced body is unreachable while it holds.
  bool get _blockDenom =>
      isBlockDenominated(chain: _asset.chain, symbol: _asset.symbol);

  String _chainTicker = '';
  String _chainName = '';

  // ---- holdings / chain reads ---------------------------------------------
  String? _amountBase;
  String? _spendableBase;
  String? _address;
  String? _balanceError;
  bool _loadingCore = true;

  // BLOCK-only reads (the node's explorer API, via the existing Chain client).
  Map<String, dynamic>? _blockAccount;
  Map<String, dynamic>? _blockStats;
  Map<String, dynamic>? _blockToken;

  // ---- price (priced assets only) -----------------------------------------
  PriceRange _range = PriceRange.day;
  PriceSeries? _series;
  PriceHistoryException? _seriesError;
  bool _loadingSeries = false;
  double? _spotUsd;

  late final PriceService _prices =
      PriceService(serverBase: 'https://blockle.org');
  PriceHistoryService get _history => PriceHistoryService.instance;

  // ---- activity ------------------------------------------------------------
  List<_ActivityRow> _activity = const [];
  String? _activityNote;

  @override
  void initState() {
    super.initState();
    _amountBase = widget.amountBase;
    _spotUsd = _blockDenom ? null : widget.priceUsd;
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadAll());
  }

  // =========================================================================
  // LOADING
  // =========================================================================

  Future<void> _loadAll() async {
    await _loadCore();
    if (!mounted) return;
    if (!_blockDenom) {
      // Fire both; neither blocks the other.
      unawaited(_loadSpot());
      unawaited(_loadSeries(_range));
    }
  }

  Future<void> _refresh() async {
    await _loadCore();
    if (!mounted) return;
    if (!_blockDenom) {
      await Future.wait([
        _loadSpot(),
        _loadSeries(_range, force: true),
      ]);
    }
  }

  Future<void> _loadCore() async {
    final mc = context.read<MultichainController>();
    final wc = context.read<WalletController>();
    final app = context.read<AppState>();

    setState(() {
      _loadingCore = true;
      _chainName = mc.chainLabel(_asset.chain);
      _chainTicker = mc.chainTicker(_asset.chain);
    });

    String? address;
    String? amount = _amountBase;
    String? spendable;
    String? error;

    try {
      final acct = await mc.addressFor(_asset.chain);
      address = acct?.address;
    } catch (_) {/* stays null; the page says so */}

    // Authoritative balance from the chain adapter, matched to THIS asset.
    try {
      final bals = await mc.balancesFor(_asset.chain);
      for (final b in bals) {
        if (!_sameAsset(b.asset)) continue;
        if (b.error != null) {
          error = b.error;
        } else {
          amount = b.confirmed;
          spendable = b.spendable;
        }
        break;
      }
    } catch (e) {
      error = e.toString();
    }

    // BLOCK: the node's explorer API is the real detail source for this page.
    Map<String, dynamic>? bAccount;
    Map<String, dynamic>? bStats;
    Map<String, dynamic>? bToken;
    if (_asset.chain.toLowerCase() == 'block') {
      final blockAddr = address ?? app.store.address;
      bStats = await app.chain.stats();
      if (blockAddr != null && blockAddr.isNotEmpty) {
        bAccount = await app.chain.account(blockAddr);
        if (_isToken) {
          bToken = await app.chain.token(_asset.address!, holder: blockAddr);
          final bal = bToken?['balance'] ?? bToken?['holderBalance'];
          if (bal != null) amount = '$bal';
        } else {
          amount = '${bAccount?['balance'] ?? amount ?? '0'}';
          final u = await app.chain.utxos(blockAddr);
          if (u?['spendable'] != null) spendable = '${u!['spendable']}';
        }
      }
    }

    final rows = await _loadActivity(wc, bAccount, bStats);

    if (!mounted) return;
    setState(() {
      _address = address;
      _amountBase = amount;
      _spendableBase = spendable;
      _balanceError = error;
      _blockAccount = bAccount;
      _blockStats = bStats;
      _blockToken = bToken;
      _activity = rows.$1;
      _activityNote = rows.$2;
      _loadingCore = false;
    });
  }

  /// Activity for THIS asset only.
  ///
  /// BLOCK has a real per-address history on the node, so those rows are real
  /// transactions with real confirmations. Every other chain goes through the
  /// shared activity engine, which reports an honest per-chain "no indexer"
  /// note rather than an empty feed that would read as "you have no history".
  Future<(List<_ActivityRow>, String?)> _loadActivity(
    WalletController wc,
    Map<String, dynamic>? blockAccount,
    Map<String, dynamic>? blockStats,
  ) async {
    if (_asset.chain.toLowerCase() == 'block') {
      // A BLOCK-20 token's per-address transfer history is not exposed by the
      // node's address endpoint (it returns native BLOCK movements), so we do
      // not pretend the native list is the token's.
      if (_isToken) {
        return (
          const <_ActivityRow>[],
          'The node does not publish a per-address history for BLOCK-20 '
              'tokens yet, so this wallet cannot list this token’s transfers. '
              'That is a gap in the data, not a statement that there are none.'
        );
      }
      final hist = blockAccount?['txs'];
      if (hist is! List) {
        return (
          const <_ActivityRow>[],
          'Could not reach the Blockle node for this address’s history. Pull '
              'down to try again.'
        );
      }
      final tip = (blockStats?['height'] as num?)?.toInt();
      final out = <_ActivityRow>[];
      for (final r in hist) {
        if (r is! Map) continue;
        final h = (r['height'] as num?)?.toInt();
        final net = r['net'];
        out.add(_ActivityRow(
          txid: '${r['txid'] ?? ''}',
          tsMs: _tsToMs(r['time']),
          amountBase: net == null ? null : '$net',
          decimals: _asset.decimals,
          outgoing: (net is num) && net < 0,
          kind: '${r['kind'] ?? 'transfer'}',
          height: h,
          confirmations:
              (tip != null && h != null && tip >= h) ? tip - h + 1 : null,
        ));
        if (out.length >= 25) break;
      }
      return (out, null);
    }

    try {
      final res = await wc.loadActivity(limit: 50);
      final rows = <_ActivityRow>[];
      for (final it in res.items) {
        if ('${it['chain']}' != _asset.chain) continue;
        if (!_itemIsThisAsset(it)) continue;
        rows.add(_ActivityRow(
          txid: '${it['txid'] ?? ''}',
          tsMs: _tsToMs(it['ts']),
          amountBase: it['amountBase']?.toString(),
          decimals: _asset.decimals,
          outgoing: '${it['direction']}' == 'out',
          kind: '${it['kind'] ?? 'transfer'}',
          status: it['status']?.toString(),
          explorerUrl: it['explorerUrl']?.toString(),
        ));
        if (rows.length >= 25) break;
      }
      if (rows.isNotEmpty) return (rows, null);
      final note = res.notes.firstWhere(
        (n) => '${n['chain']}' == _asset.chain,
        orElse: () => const <String, dynamic>{},
      );
      final text = note['note'];
      if (text != null) {
        return (
          const <_ActivityRow>[],
          'History for $_chainName is not available in this build — no '
              'transaction indexer is configured. This is not a statement that '
              'there is no activity.'
        );
      }
      return (const <_ActivityRow>[], null);
    } catch (_) {
      return (
        const <_ActivityRow>[],
        'Could not load this asset’s activity. Pull down to try again.'
      );
    }
  }

  Future<void> _loadSpot() async {
    // Belt and braces: no fiat lookup for a BLOCK-denominated asset.
    if (_blockDenom) return;
    try {
      final m = await _prices.fetchUsd([_asset]);
      final v = m[priceKey(_asset)];
      if (!mounted || v == null) return;
      setState(() => _spotUsd = v);
    } catch (_) {/* the chart's last point is still a real price */}
  }

  Future<void> _loadSeries(PriceRange r, {bool force = false}) async {
    // THE RULE, IN CODE: a BLOCK-denominated asset never gets a price series.
    if (_blockDenom) {
      assert(
        !PriceHistoryService.supports(_asset),
        'BLOCK-denominated assets must have no price history feed',
      );
      return;
    }
    final cached = _history.cached(_asset, r, allowStale: false);
    if (cached != null && !force) {
      setState(() {
        _series = cached;
        _seriesError = null;
        _loadingSeries = false;
      });
      return;
    }
    setState(() {
      _loadingSeries = true;
      _seriesError = null;
      // Keep the old curve on screen only when it is the same range.
      if (_series?.range != r) _series = null;
    });
    try {
      final s = await _history.load(_asset, r, forceRefresh: force);
      if (!mounted || _range != r) return;
      setState(() {
        _series = s;
        _seriesError = null;
        _loadingSeries = false;
      });
    } on PriceHistoryException catch (e) {
      if (!mounted || _range != r) return;
      setState(() {
        _seriesError = e;
        _loadingSeries = false;
        if (_series?.range != r) _series = null;
      });
    } catch (e) {
      if (!mounted || _range != r) return;
      setState(() {
        _seriesError = PriceHistoryException(
          PriceHistoryFailure.offline,
          detail: e.toString(),
        );
        _loadingSeries = false;
      });
    }
  }

  void _selectRange(PriceRange r) {
    if (r == _range) return;
    setState(() => _range = r);
    _loadSeries(r);
  }

  // =========================================================================
  // HELPERS
  // =========================================================================

  bool _sameAsset(AssetRef other) {
    if (other.chain != _asset.chain) return false;
    final a = (_asset.address ?? '').toLowerCase();
    final b = (other.address ?? '').toLowerCase();
    if (a.isNotEmpty || b.isNotEmpty) return a == b;
    return other.symbol.toUpperCase() == _asset.symbol.toUpperCase();
  }

  bool _itemIsThisAsset(Map<String, dynamic> item) {
    final a = item['asset'];
    if (a is Map) {
      final addr = '${a['address'] ?? ''}'.toLowerCase();
      final mine = (_asset.address ?? '').toLowerCase();
      if (addr.isNotEmpty || mine.isNotEmpty) return addr == mine;
      return '${a['symbol'] ?? ''}'.toUpperCase() ==
          _asset.symbol.toUpperCase();
    }
    // No asset on the row = the chain's native coin.
    return !_isToken;
  }

  static int? _tsToMs(dynamic ts) {
    final n = ts is num ? ts : num.tryParse('$ts');
    if (n == null) return null;
    // The node reports seconds; indexers report milliseconds.
    return n > 1e12 ? n.toInt() : (n * 1000).toInt();
  }

  /// A fiat string, or null when fiat is not permitted for this asset. EVERY
  /// dollar figure on this page goes through here or through [BkAmount].
  String? _fiat(double? usd) =>
      BkFiat.label(usd, chain: _asset.chain, symbol: _asset.symbol);

  /// A PRICE (not a holding) in dollars. Small prices keep their significant
  /// digits instead of rounding to $0.00. Null when fiat is not permitted.
  String? _price(double? usd) {
    if (_blockDenom || usd == null || !usd.isFinite) return null;
    final a = usd.abs();
    if (a >= 1000) return _fiat(usd);
    final digits = a >= 1 ? 2 : (a >= 0.01 ? 4 : 8);
    var s = a.toStringAsFixed(digits);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
    }
    return '${usd < 0 ? '-' : ''}\$$s';
  }

  /// The holding's dollar value, computed the same exact way the portfolio
  /// does (integer micro-dollars, never a float multiply). Null when there is
  /// no price, no amount, or fiat is not permitted.
  double? get _holdingUsd {
    if (_blockDenom) return null;
    final amt = _amountBase;
    final px = _spotUsd ?? _series?.lastUsd;
    if (amt == null || px == null) return null;
    try {
      final micro = pf.holdingMicro(amt, _asset.decimals, px);
      return micro == null ? null : pf.microToUsd(micro);
    } catch (_) {
      return null;
    }
  }

  static const List<String> _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  /// "4 Mar" for daily ranges, "4 Mar, 14:20" otherwise. Local time, no intl
  /// dependency (none is in this app's pubspec).
  String _timeLabel(int ms, {bool withTime = true}) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final day = '${d.day} ${_months[d.month - 1]}';
    if (!withTime) return day;
    final hh = d.hour.toString().padLeft(2, '0');
    final mm = d.minute.toString().padLeft(2, '0');
    return '$day, $hh:$mm';
  }

  String _dateTimeLabel(int? ms) =>
      ms == null ? '—' : _timeLabel(ms, withTime: true);

  String _shortAddr(String a) =>
      a.length <= 18 ? a : '${a.substring(0, 10)}…${a.substring(a.length - 6)}';

  // =========================================================================
  // ACTIONS
  // =========================================================================

  void _copy(String value, String what) {
    Clipboard.setData(ClipboardData(text: value));
    BkHaptics.success();
    bkSnack(context, '$what copied');
  }

  void _openSend() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => MultiSendScreen(
        chain: _asset.chain,
        initialAsset: _isToken ? _asset : null,
      ),
    ));
  }

  void _openSwap() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => const MoonPaySwapScreen(),
    ));
  }

  Future<void> _showReceive() async {
    final addr = _address;
    if (addr == null || addr.isEmpty) {
      bkSnack(
        context,
        'No $_chainName address yet',
        tone: BkTone.warn,
        fix: 'Unlock the wallet, then try again.',
      );
      return;
    }
    await bkShowSheet<void>(
      context,
      title: 'Receive $_symbol',
      subtitle: 'Only send $_symbol on $_chainName to this address.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              padding: const EdgeInsets.all(BkSpace.md),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BkRadius.brMd,
              ),
              child: QrImageView(
                data: addr,
                version: QrVersions.auto,
                size: 196,
                backgroundColor: Colors.white,
                semanticsLabel: 'QR code for your $_chainName address',
              ),
            ),
          ),
          BkSpace.gapLg,
          BkCard(
            tone: BkCardTone.sunken,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Your address', style: BkType.labelSm),
                BkSpace.gapXs,
                SelectableText(addr, style: BkType.mono),
              ],
            ),
          ),
          BkSpace.gapMd,
          BkButton.secondary(
            label: 'Copy address',
            icon: Icons.copy_rounded,
            onPressed: () {
              Clipboard.setData(ClipboardData(text: addr));
              BkHaptics.success();
              Navigator.of(ctx).maybePop();
            },
          ),
        ],
      ),
    );
    if (!mounted) return;
    bkSnack(context, 'Address ready to share');
  }

  void _openExplorer(String txid) {
    final url = context.read<MultichainController>().explorerTxUrl(
          _asset.chain,
          txid,
        );
    if (url == null) {
      bkSnack(
        context,
        'No explorer for $_chainName',
        tone: BkTone.warn,
        fix: 'The transaction id is on this page — copy it and look it up.',
      );
      return;
    }
    openExternal(url);
  }

  // =========================================================================
  // BUILD
  // =========================================================================

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if ((_asset.name ?? '').isNotEmpty) _asset.name!,
      _isToken ? 'Token on $_chainName' : 'Coin on $_chainName',
    ].join(' · ');

    return BkScaffold(
      title: _symbol,
      subtitle: subtitle,
      actions: [
        BkIconButton(
          icon: Icons.refresh_rounded,
          tooltip: 'Reload this asset',
          onPressed: _loadingCore ? null : _refresh,
        ),
      ],
      onRefresh: _refresh,
      scrollable: true,
      footer: _footer(),
      child: _blockDenom ? _blockBody() : _pricedBody(),
    );
  }

  Widget _footer() {
    // One primary (Send), the rest demoted. Nothing destructive lives down
    // here where the thumb rests.
    final swap = !_blockDenom;
    return Row(
      children: [
        Expanded(
          flex: 3,
          child: BkButton.primary(
            label: 'Send',
            icon: Icons.north_east_rounded,
            size: BkButtonSize.compact,
            onPressed: _openSend,
          ),
        ),
        BkSpace.hSm,
        Expanded(
          flex: 3,
          child: BkButton.secondary(
            label: 'Receive',
            icon: Icons.south_west_rounded,
            size: BkButtonSize.compact,
            onPressed: _showReceive,
          ),
        ),
        if (swap) ...[
          BkSpace.hSm,
          Expanded(
            flex: 3,
            child: BkButton.secondary(
              label: 'Swap',
              icon: Icons.swap_horiz_rounded,
              size: BkButtonSize.compact,
              onPressed: _openSwap,
            ),
          ),
        ],
      ],
    );
  }

  // -------------------------------------------------------------------------
  // PRICED ASSET
  // -------------------------------------------------------------------------
  Widget _pricedBody() {
    assert(!_blockDenom, 'the priced body must never render a BLOCK asset');
    final mc = context.read<MultichainController>();
    final testnet = mc.isChainTestnet(_asset.chain);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (testnet) ...[
          BkNotice(
            tone: BkTone.warn,
            icon: Icons.science_outlined,
            message:
                'You are on the $_chainName test network. These are test coins '
                'with no value, and the prices below are from the real market.',
          ),
          BkSpace.gapLg,
        ],
        _holdingCard(),
        BkSpace.gapXl,
        _priceSection(),
        BkSpace.gapXl,
        _activitySection(),
        BkSpace.gapXl,
        _detailsSection(),
        BkSpace.gapXl,
        _linksSection(),
      ],
    );
  }

  Widget _holdingCard() {
    if (_loadingCore && _amountBase == null) {
      return const BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkSkeleton(width: 92, height: 11),
            SizedBox(height: BkSpace.md),
            BkSkeleton(width: 190, height: 34, radius: BkRadius.sm),
            SizedBox(height: BkSpace.md),
            BkSkeleton(width: 120, height: 12),
          ],
        ),
      );
    }

    final amount = assetAmountText(_amountBase, _asset.decimals);
    final spendableDiffers = _spendableBase != null &&
        _amountBase != null &&
        _spendableBase != _amountBase;

    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AssetIcon(
                chainId: _asset.chain,
                symbol: _symbol,
                isToken: _isToken,
                logoUri: _asset.logo,
                address: _asset.address,
                radius: 16,
              ),
              BkSpace.hSm,
              Expanded(
                child: Text(
                  (_asset.name ?? '').isNotEmpty ? _asset.name! : _symbol,
                  style: BkType.titleSm,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          BkSpace.gapLg,
          BkFadeIn(
            child: BkAmount(
              amount: amount,
              symbol: _symbol,
              chain: _asset.chain,
              usd: _holdingUsd,
              size: BkAmountSize.hero,
              label: 'Your balance',
            ),
          ),
          if (spendableDiffers) ...[
            BkSpace.gapMd,
            const BkDivider(),
            BkKeyValue(
              label: 'Spendable now',
              hint: 'Very recent coins need a few confirmations first.',
              text:
                  '${assetAmountText(_spendableBase, _asset.decimals)} $_symbol',
            ),
          ],
          if (_balanceError != null) ...[
            BkSpace.gapMd,
            BkErrorBanner(
              message: "Couldn't read your balance from $_chainName",
              fix: 'Pull down to try again. The amount above may be stale.',
              detail: _balanceError,
              onRetry: _refresh,
            ),
          ],
        ],
      ),
    );
  }

  Widget _priceSection() {
    final supported = PriceHistoryService.supports(_asset);
    final priceText = _price(_spotUsd ?? _series?.lastUsd);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'Price',
          subtitle: priceText == null
              ? 'In US dollars, from the public price service.'
              : 'Market price $priceText per $_symbol — not an offer.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        if (!supported)
          BkCard(
            tone: BkCardTone.sunken,
            child: _unavailable(const PriceHistoryException(
              PriceHistoryFailure.unsupported,
            )),
          )
        else ...[
          _rangePicker(),
          BkSpace.gapLg,
          BkCard(child: _chartArea()),
          if (_series != null) ...[
            BkSpace.gapLg,
            _statsCard(_series!),
          ],
        ],
      ],
    );
  }

  /// The range selector.
  ///
  /// Five options is one more than a segmented control should carry, so these
  /// are filter chips. They size to their own labels and the ROW scrolls
  /// inside its own box — which is what keeps a 320pt phone at large Dynamic
  /// Type from either clipping a label or pushing the page sideways. Each chip
  /// gets a full 44pt tap target around it.
  Widget _rangePicker() {
    return SizedBox(
      height: BkSpace.tap,
      child: BkScrollRow(
        child: Row(
          children: [
            for (final r in kPriceRanges) ...[
              if (r != kPriceRanges.first) BkSpace.hSm,
              SizedBox(
                height: BkSpace.tap,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _selectRange(r),
                  child: Center(
                    child: BkChip(
                      label: r.label,
                      selected: r == _range,
                      onTap: () => _selectRange(r),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _chartArea() {
    final s = _series;

    if (s == null && _loadingSeries) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkSkeleton(width: 140, height: 22, radius: BkRadius.sm),
          BkSpace.gapLg,
          const BkSkeleton(height: 180, radius: BkRadius.md),
          BkSpace.gapSm,
          Text('Loading ${_range.phrase}…', style: BkType.caption),
        ],
      );
    }

    if (s == null) {
      final err = _seriesError ??
          const PriceHistoryException(PriceHistoryFailure.offline);
      if (err.reason == PriceHistoryFailure.unsupported) {
        return _unavailable(err);
      }
      return BkErrorBanner(
        message: err.message,
        fix: err.fix,
        detail: err.detail,
        onRetry: () => _loadSeries(_range, force: true),
      );
    }

    final up = s.direction;
    final pct = s.changePct;
    final word = up > 0 ? 'up' : (up < 0 ? 'down' : 'unchanged');
    final pctText = pct == null ? null : '${pct.abs().toStringAsFixed(2)}%';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (s.fromCache) ...[
          BkNotice(
            tone: BkTone.info,
            icon: Icons.history_rounded,
            message:
                'Showing the last price history we were able to load, from '
                '${_dateTimeLabel(s.fetchedAtMs)}. The price service is busy '
                'or unreachable right now.',
            actionLabel: 'Try again',
            onAction: () => _loadSeries(_range, force: true),
          ),
          BkSpace.gapLg,
        ],
        BkPriceChart(
          points: [for (final p in s.points) BkChartPoint(p.ts, p.usd)],
          formatValue: (v) => _price(v) ?? '—',
          formatTime: (ts) => _timeLabel(ts, withTime: !_range.isDaily),
          readoutLabel: 'Latest price',
          semanticsSummary: '$_symbol, $word'
              '${pctText == null ? '' : ' $pctText'} over ${_range.phrase}. '
              'High ${_price(s.highUsd) ?? '—'}, '
              'low ${_price(s.lowUsd) ?? '—'}.',
          trailing: _changeBadge(s),
        ),
      ],
    );
  }

  /// The move over the range, as a WORD plus a number plus a colour — in that
  /// order of importance, so colour is never the only reading.
  Widget _changeBadge(PriceSeries s) {
    final pct = s.changePct;
    final up = s.direction;
    final tone = up > 0 ? BkTone.good : (up < 0 ? BkTone.bad : BkTone.neutral);
    final label = up == 0
        ? 'Unchanged'
        : '${up > 0 ? 'Up' : 'Down'}'
            '${pct == null ? '' : ' ${pct.abs().toStringAsFixed(2)}%'}';
    return BkBadge(
      label: label,
      tone: tone,
      icon: up > 0
          ? Icons.trending_up_rounded
          : (up < 0
              ? Icons.trending_down_rounded
              : Icons.trending_flat_rounded),
    );
  }

  Widget _statsCard(PriceSeries s) {
    final pct = s.changePct;
    final up = s.direction;
    final changeColor =
        up > 0 ? Bk.statusGood : (up < 0 ? Bk.statusBad : Bk.textPrimary);
    final abs = _price(s.changeUsd.abs());
    final sign = up > 0 ? '+' : (up < 0 ? '−' : '');

    return BkCard(
      tone: BkCardTone.nested,
      child: Column(
        children: [
          BkKeyValue(
            label: 'Change over ${_range.label}',
            hint: up == 0
                ? 'The price ended the period where it started.'
                : 'The price went ${up > 0 ? 'up' : 'down'} over ${_range.phrase}.',
            value: Text(
              pct == null
                  ? (abs == null ? '—' : '$sign$abs')
                  : '$sign${pct.abs().toStringAsFixed(2)}%'
                      '${abs == null ? '' : '  ($sign$abs)'}',
              textAlign: TextAlign.right,
              style: BkType.amount.copyWith(color: changeColor),
            ),
          ),
          const BkDivider(),
          BkKeyValue(
            label: 'Highest in ${_range.label}',
            text: _price(s.highUsd) ?? '—',
          ),
          const BkDivider(),
          BkKeyValue(
            label: 'Lowest in ${_range.label}',
            text: _price(s.lowUsd) ?? '—',
          ),
          const BkDivider(),
          BkKeyValue(
            label: 'Price points',
            hint: 'Real reports from the price service — nothing filled in.',
            text: '${s.length}',
          ),
        ],
      ),
    );
  }

  /// The honest "there is no price history" state. Never a drawn curve.
  Widget _unavailable(PriceHistoryException err) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const BkIconBadge(
                icon: Icons.show_chart_rounded,
                color: Bk.textSecondary,
              ),
              BkSpace.hMd,
              Expanded(
                child: Text(err.message, style: BkType.titleSm),
              ),
            ],
          ),
          BkSpace.gapSm,
          Text(err.fix, style: BkType.bodySm),
        ],
      );

  // -------------------------------------------------------------------------
  // BLOCK-DENOMINATED ASSET — on-chain facts, no price, no fiat, ever.
  // -------------------------------------------------------------------------
  Widget _blockBody() {
    assert(
      _blockDenom,
      'the BLOCK body is only for BLOCK-denominated assets',
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _blockHoldingCard(),
        BkSpace.gapLg,
        const BkNotice(
          tone: BkTone.info,
          icon: Icons.info_outline_rounded,
          message: 'Blockle-chain assets are shown in BLOCK only. There is no '
              'BLOCK/US-dollar price feed, so this wallet never estimates a '
              'dollar value for them — what you see is what the chain says.',
        ),
        BkSpace.gapXl,
        _blockFactsSection(),
        BkSpace.gapXl,
        _blockChainSection(),
        BkSpace.gapXl,
        _activitySection(),
        BkSpace.gapXl,
        _detailsSection(),
        BkSpace.gapXl,
        _linksSection(),
      ],
    );
  }

  Widget _blockHoldingCard() {
    if (_loadingCore && _amountBase == null) {
      return const BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BkSkeleton(width: 92, height: 11),
            SizedBox(height: BkSpace.md),
            BkSkeleton(width: 190, height: 34, radius: BkRadius.sm),
          ],
        ),
      );
    }
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AssetIcon(
                chainId: _asset.chain,
                symbol: _symbol,
                isToken: _isToken,
                logoUri: _asset.logo,
                address: _asset.address,
                radius: 16,
              ),
              BkSpace.hSm,
              Expanded(
                child: Text(
                  (_asset.name ?? _blockToken?['name']?.toString() ?? '')
                          .isNotEmpty
                      ? (_asset.name ?? '${_blockToken?['name']}')
                      : _symbol,
                  style: BkType.titleSm,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              BkBadge(
                label: _isToken ? 'BLOCK-20' : 'Post-quantum',
                tone: BkTone.brand,
              ),
            ],
          ),
          BkSpace.gapLg,
          BkFadeIn(
            // `usd:` is deliberately NOT passed. BkAmount would drop it anyway
            // for a BLOCK-denominated asset; not computing one at all means
            // there is nothing to leak.
            child: BkAmount(
              amount: assetAmountText(_amountBase, _asset.decimals),
              symbol: _symbol,
              chain: 'block',
              size: BkAmountSize.hero,
              label: 'Your balance',
            ),
          ),
          if (_balanceError != null) ...[
            BkSpace.gapMd,
            BkErrorBanner(
              message: "Couldn't read your balance from the Blockle node",
              fix: 'Pull down to try again. The amount above may be stale.',
              detail: _balanceError,
              onRetry: _refresh,
            ),
          ],
        ],
      ),
    );
  }

  Widget _blockFactsSection() {
    final acct = _blockAccount;
    final dec = _asset.decimals;
    final spendable = _spendableBase;
    final latest = _activity.isEmpty ? null : _activity.first;

    final rows = <Widget>[
      BkKeyValue(
        label: 'Confirmed balance',
        hint: 'Accepted into a block by the network.',
        text: '${assetAmountText(_amountBase, dec)} $_symbol',
      ),
      if (spendable != null && !_isToken)
        BkKeyValue(
          label: 'Spendable now',
          hint:
              'Mining rewards and very new coins mature before they can move.',
          text: '${assetAmountText(spendable, dec)} $_symbol',
        ),
      if (!_isToken && acct?['received'] != null)
        BkKeyValue(
          label: 'Total ever received',
          text: '${assetAmountText('${acct!['received']}', dec)} $_symbol',
        ),
      if (!_isToken && acct?['sent'] != null)
        BkKeyValue(
          label: 'Total ever sent',
          text: '${assetAmountText('${acct!['sent']}', dec)} $_symbol',
        ),
      if (!_isToken && acct?['txCount'] != null)
        BkKeyValue(
          label: 'Transactions',
          hint: 'Every transaction this address has taken part in.',
          text: '${acct!['txCount']}',
        ),
      if (latest?.confirmations != null)
        BkKeyValue(
          label: 'Confirmations on your latest',
          hint: 'Blocks mined on top of it. More blocks, harder to undo.',
          text: '${latest!.confirmations}',
        ),
      if (_isToken && _blockToken?['totalSupply'] != null)
        BkKeyValue(
          label: 'Token supply',
          hint: 'Every unit of this token that exists.',
          text:
              '${assetAmountText('${_blockToken!['totalSupply']}', dec)} $_symbol',
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'On-chain facts',
          subtitle: 'Read from the Blockle node, not estimated.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        if (_loadingCore && rows.length <= 1)
          const BkCard(child: BkSkeleton(height: 96, radius: BkRadius.md))
        else if (rows.isEmpty)
          const BkCard(
            tone: BkCardTone.sunken,
            child: Text(
              'Could not reach the Blockle node for this address. Pull down to '
              'try again.',
              style: BkType.bodySm,
            ),
          )
        else
          BkCard(
            tone: BkCardTone.nested,
            child: Column(children: _interleave(rows)),
          ),
      ],
    );
  }

  Widget _blockChainSection() {
    final stats = _blockStats;
    final tip = (stats?['height'] as num?)?.toInt();
    final supply = stats?['supply'];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'The chain',
          subtitle: 'Context for the numbers above.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        BkCard(
          tone: BkCardTone.nested,
          child: Column(
            children: _interleave([
              BkKeyValue(
                label: 'Network',
                text: _chainName.isEmpty ? 'Blockle' : _chainName,
              ),
              const BkKeyValue(
                label: 'Signatures',
                hint: 'Quantum-resistant. Not an elliptic curve.',
                text: 'ML-DSA-44',
              ),
              BkKeyValue(
                label: 'Latest block',
                hint: 'The tip of the chain right now.',
                text: tip == null ? '—' : _group('$tip'),
              ),
              if (supply != null)
                BkKeyValue(
                  label: 'Coins in circulation',
                  text: '${assetAmountText('$supply', 8, maxFrac: 0)} BLOCK',
                ),
            ]),
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // SHARED SECTIONS
  // -------------------------------------------------------------------------

  Widget _activitySection() {
    final pending = _asset.chain.toLowerCase() == 'block' && !_isToken
        ? context.watch<AppState>().pending
        : const <Map<String, dynamic>>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'Activity',
          subtitle: 'This asset only, newest first.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        if (_loadingCore && _activity.isEmpty && _activityNote == null)
          const BkCard(padding: EdgeInsets.zero, child: BkSkeleton(height: 148))
        else if (_activity.isEmpty && pending.isEmpty)
          BkCard(
            tone: BkCardTone.sunken,
            child: _activityNote == null
                ? BkEmptyState(
                    compact: true,
                    icon: Icons.receipt_long_rounded,
                    headline: 'No $_symbol activity yet',
                    body: 'Transfers of this asset will appear here as soon as '
                        'the network confirms them.',
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.info_outline_rounded,
                          size: 18, color: Bk.textSecondary),
                      BkSpace.hMd,
                      Expanded(
                        child: Text(_activityNote!, style: BkType.bodySm),
                      ),
                    ],
                  ),
          )
        else
          BkTileGroup(
            children: [
              for (final p in pending) _pendingTile(p),
              for (final row in _activity) _activityTile(row),
            ],
          ),
        // Authoritative fallback: the full history on the chain's own explorer.
        // Always reachable (even when the in-app list is partial), except where
        // no address explorer exists (e.g. shielded ZKas, which returns '').
        Builder(builder: (ctx) {
          final addr = _address ?? '';
          final url = addr.isEmpty
              ? ''
              : ctx
                  .read<WalletController>()
                  .explorerAddressUrl(_asset.chain, addr);
          if (url.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: BkSpace.md),
            child: BkButton.ghost(
              label: 'View all on explorer',
              icon: Icons.open_in_new_rounded,
              onPressed: () => openExternal(url),
            ),
          );
        }),
      ],
    );
  }

  Widget _pendingTile(Map<String, dynamic> p) {
    final txid = '${p['txid'] ?? ''}';
    final ts = _tsToMs(p['time']);
    return BkTile(
      icon: Icons.schedule_rounded,
      title: 'Waiting for a block',
      subtitle: [
        if (ts != null) _dateTimeLabel(ts),
        if (txid.isNotEmpty) _shortAddr(txid),
      ].join(' · '),
      trailing: const BkBadge(label: 'Pending', tone: BkTone.warn, dot: true),
      onTap: txid.isEmpty ? null : () => _openExplorer(txid),
    );
  }

  Widget _activityTile(_ActivityRow row) {
    final out = row.outgoing;
    final amountText = row.amountBase == null
        ? null
        : assetAmountText(row.amountBase, row.decimals);
    final sub = <String>[
      if (row.tsMs != null) _dateTimeLabel(row.tsMs),
      if (row.confirmations != null)
        '${_group('${row.confirmations}')} confirmations',
      if (row.confirmations == null && (row.status ?? '').isNotEmpty)
        row.status!,
    ].join(' · ');

    return BkTile(
      icon: out ? Icons.north_east_rounded : Icons.south_west_rounded,
      title: _kindLabel(row.kind, out),
      subtitle: sub.isEmpty ? _shortAddr(row.txid) : sub,
      trailing: amountText == null
          ? const Icon(Icons.chevron_right_rounded,
              size: 20, color: Bk.textTertiary)
          : BkAmount(
              amount: amountText,
              symbol: _symbol,
              chain: _asset.chain,
              size: BkAmountSize.body,
              sign: out ? -1 : 1,
              alignEnd: true,
            ),
      onTap: row.txid.isEmpty
          ? null
          : () {
              if (row.explorerUrl != null && row.explorerUrl!.isNotEmpty) {
                openExternal(row.explorerUrl!);
              } else {
                _openExplorer(row.txid);
              }
            },
    );
  }

  static String _kindLabel(String kind, bool out) => switch (kind) {
        'approval' => 'Spending approval',
        'contract' => 'Contract interaction',
        'token-transfer' => out ? 'Sent' : 'Received',
        _ => out ? 'Sent' : 'Received',
      };

  Widget _detailsSection() {
    final addr = _address;
    final contract = _asset.address;
    final mc = context.read<MultichainController>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'Details',
          subtitle: 'Where this asset lives, and where yours is held.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        BkCard(
          tone: BkCardTone.nested,
          child: Column(
            children: _interleave([
              BkKeyValue(
                label: 'Network',
                text: _chainName.isEmpty ? _asset.chain : _chainName,
              ),
              BkKeyValue(
                label: 'Asset type',
                text: _isToken
                    ? _tokenKindLabel()
                    : 'Native coin${_chainTicker.isEmpty ? '' : ' ($_chainTicker)'}',
              ),
              if (_siblingChains(mc).isNotEmpty)
                BkKeyValue(
                  label: 'Also on',
                  hint: 'The same coin runs on these networks too, and your '
                      'balance there is counted separately.',
                  text: _siblingChains(mc).join(', '),
                ),
              if (mc.isChainTestnet(_asset.chain))
                const BkKeyValue(
                  label: 'Network mode',
                  hint: 'Test coins. They have no value.',
                  value: BkBadge(label: 'Testnet', tone: BkTone.warn),
                ),
            ]),
          ),
        ),
        if (contract != null && contract.isNotEmpty) ...[
          BkSpace.gapMd,
          _copyRow(
            label: _asset.chain.toLowerCase() == 'block'
                ? 'Contract id'
                : 'Contract address',
            hint: 'The only thing that identifies this token for certain.',
            value: contract,
          ),
        ],
        BkSpace.gapMd,
        if (addr == null || addr.isEmpty)
          const BkCard(
            tone: BkCardTone.sunken,
            child: Text(
              'No address for this network yet — unlock the wallet to derive '
              'one.',
              style: BkType.bodySm,
            ),
          )
        else
          _copyRow(
            label: 'Your address',
            hint: 'Share this to receive $_symbol on $_chainName.',
            value: addr,
            onQr: _showReceive,
          ),
      ],
    );
  }

  /// Other configured networks whose NATIVE coin is this same ticker (ETH on
  /// Base / Arbitrum / Optimism, and so on). Read from the chain registry, not
  /// a hand-written list, so a user-added network appears here the moment it
  /// is added. Tokens have no siblings — a contract lives on one chain.
  List<String> _siblingChains(MultichainController mc) {
    if (_isToken) return const [];
    final mine = _symbol.toUpperCase();
    if (mine.isEmpty) return const [];
    final out = <String>[];
    for (final c in mc.displayChains()) {
      if (c == _asset.chain) continue;
      if (mc.chainTicker(c).toUpperCase() == mine) out.add(mc.chainLabel(c));
    }
    return out;
  }

  /// Websites & references for this asset — the same for every chain the wallet
  /// supports. Four kinds of link, each shown only when it resolves to a real
  /// http(s) URL (validated by [isSafeHttpUrl], never launched otherwise):
  ///   • the user's own ADDRESS on the chain's explorer (full authoritative
  ///     history — omitted where there is no address explorer, e.g. shielded
  ///     ZKas, whose adapter returns ''),
  ///   • the coin / network's OFFICIAL website,
  ///   • the block explorer's HOME page,
  ///   • the asset's CoinGecko page — priced coins only, never for a
  ///     BLOCK-denominated asset (there is no BLOCK/USD oracle).
  /// A custom EVM network has no [kChainLinks] entry; it still gets its address
  /// explorer link, so the section is useful there too.
  Widget _linksSection() {
    final wc = context.read<WalletController>();
    final addr = _address ?? '';
    final links = chainLinksFor(_asset.chain);

    final addrExplorer =
        addr.isEmpty ? '' : wc.explorerAddressUrl(_asset.chain, addr);

    final tiles = <Widget>[
      if (isSafeHttpUrl(addrExplorer))
        _linkTile(
          icon: Icons.account_balance_wallet_outlined,
          title: 'Your address on the explorer',
          url: addrExplorer,
        ),
      if (links != null && isSafeHttpUrl(links.officialSite))
        _linkTile(
          icon: Icons.public_rounded,
          title: 'Official website',
          url: links.officialSite,
        ),
      if (links != null && isSafeHttpUrl(links.explorerHome))
        _linkTile(
          icon: Icons.travel_explore_rounded,
          title: 'Block explorer',
          url: links.explorerHome,
        ),
      if (!_blockDenom &&
          links?.coingecko != null &&
          isSafeHttpUrl(links!.coingecko))
        _linkTile(
          icon: Icons.show_chart_rounded,
          title: 'Price on CoinGecko',
          url: links.coingecko!,
        ),
    ];

    if (tiles.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'Links',
          subtitle: 'Websites and explorers for this asset — opens outside the '
              'wallet.',
          padding: EdgeInsets.zero,
        ),
        BkSpace.gapMd,
        BkTileGroup(children: tiles),
      ],
    );
  }

  /// One external-link row: a leading glyph, the human title, the bare host as
  /// a subtitle (so the destination is visible before tapping) and an
  /// open-in-new affordance. Opens via the app's shared external-URL launcher.
  Widget _linkTile({
    required IconData icon,
    required String title,
    required String url,
  }) {
    final host = Uri.tryParse(url)?.host ?? '';
    return BkTile(
      icon: icon,
      title: title,
      subtitle: host.isEmpty ? url : host,
      trailing: const Icon(Icons.open_in_new_rounded,
          size: 18, color: Bk.textTertiary),
      onTap: () => openExternal(url),
    );
  }

  String _tokenKindLabel() => switch (_asset.kind) {
        'erc20' => 'ERC-20 token',
        'spl' => 'SPL token',
        'block20' => 'BLOCK-20 token',
        'trc20' => 'TRC-20 token',
        _ => 'Token on $_chainName',
      };

  /// A long value (address, contract id) with a 44pt copy control. The value
  /// scrolls INSIDE its own box, so a 64-character id can never push the page
  /// sideways.
  Widget _copyRow({
    required String label,
    required String value,
    String? hint,
    VoidCallback? onQr,
  }) {
    return BkCard(
      tone: BkCardTone.sunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: BkType.labelSm)),
              if (onQr != null)
                BkIconButton(
                  icon: Icons.qr_code_rounded,
                  tooltip: 'Show $label as a QR code',
                  onPressed: onQr,
                ),
              BkIconButton(
                icon: Icons.copy_rounded,
                tooltip: 'Copy $label',
                onPressed: () => _copy(value, label),
              ),
            ],
          ),
          BkScrollRow(
            child: Text(value, style: BkType.mono, maxLines: 1),
          ),
          if ((hint ?? '').isNotEmpty) ...[
            BkSpace.gapXs,
            Text(hint!, style: BkType.caption),
          ],
        ],
      ),
    );
  }

  /// Hairlines between rows of one group, space between groups — the kit rule.
  static List<Widget> _interleave(List<Widget> rows) {
    final out = <Widget>[];
    for (var i = 0; i < rows.length; i++) {
      if (i > 0) out.add(const BkDivider());
      out.add(rows[i]);
    }
    return out;
  }

  /// Thousands separators for a plain integer string (block heights, counts).
  static String _group(String digits) {
    if (digits.length <= 3) return digits;
    final b = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) b.write(',');
      b.write(digits[i]);
    }
    return b.toString();
  }
}

/// One activity row, normalised from whichever source produced it.
class _ActivityRow {
  const _ActivityRow({
    required this.txid,
    required this.tsMs,
    required this.amountBase,
    required this.decimals,
    required this.outgoing,
    required this.kind,
    this.status,
    this.height,
    this.confirmations,
    this.explorerUrl,
  });

  final String txid;
  final int? tsMs;

  /// Base units, unsigned for display; [outgoing] carries the direction.
  final String? amountBase;
  final int decimals;
  final bool outgoing;
  final String kind;
  final String? status;
  final int? height;
  final int? confirmations;
  final String? explorerUrl;
}
