// blockshot_screen.dart — BLOCKSHOT: launch + trade BLOCK-20 tokens on the
// native AMM, pump-style. Fully non-custodial: a launch is ONE user-signed
// LaunchToken transaction (deploy + mint + seed pool); every trade is the SAME
// gated AMM swap the Swap screen uses (security inspection + confirm sheet,
// then a user-signed pool swap). Nothing custodial, no server in the money path.
//
// Token metadata (logo image, description, links) is OFF-chain cosmetics,
// registered with /api/dex/register after the launch confirms and shown on the
// token page — it can never affect funds.
//
// RULES HONORED: BLOCK-20 prices are shown in BLOCK ONLY (never USD) — every
// amount goes through [BkAmount], which drops a fiat value for BLOCK-denominated
// assets structurally. No emoji in product UI. Presentation is entirely the
// shared kit (lib/ui): BkScaffold + BkSheet + BkCard/BkTile/BkAmount/BkKeyValue,
// on BkSpace/BkRadius/BkDur and `Bk`'s semantic roles.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../services/open_url.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'queue.dart';
import 'wallet/send_gate.dart';

const int _coin = 100000000; // BLOCK base units
const double _ammFee = 0.003; // 0.30% pool swap fee
const double _slip = 0.02; // 2% slippage tolerance for quick taps

/// Session price history per token (price in BLOCK), for sparklines + flashes.
final Map<String, List<double>> _spark = {};

double _poolPrice(Map<String, dynamic> p) {
  final dec = (p['decimals'] as num?)?.toInt() ?? 0;
  final br = ((p['blockReserve'] as num?) ?? 0) / _coin;
  final tr = ((p['tokenReserve'] as num?) ?? 0) / math.pow(10, dec);
  if (br <= 0 || tr <= 0) return 0;
  return br / tr; // BLOCK per token
}

String _fmtB(double n, {int max = 8}) {
  if (n == 0) return '0';
  if (n >= 1000) return n.toStringAsFixed(0);
  if (n >= 1) return n.toStringAsFixed(2);
  var s = n.toStringAsFixed(max);
  s = s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  return s;
}

/// Brand detection for token links — the right glyph and a human label per
/// destination. (Material ships telegram/discord glyphs; everything else gets
/// the generic link glyph and is named by its label instead.)
({IconData icon, String label}) _linkBrand(String url) {
  final u = url.toLowerCase();
  if (u.contains('x.com') || u.contains('twitter.com')) {
    return (icon: Icons.alternate_email_rounded, label: 'X');
  }
  if (u.contains('t.me') || u.contains('telegram')) {
    return (icon: Icons.telegram, label: 'Telegram');
  }
  if (u.contains('discord.gg') || u.contains('discord.com')) {
    return (icon: Icons.discord, label: 'Discord');
  }
  final host = Uri.tryParse(url)?.host ?? '';
  return (
    icon: Icons.language_rounded,
    label: host.isEmpty ? 'Website' : host,
  );
}

/// Present one of this screen's sheets. Same configuration `bkShowSheet` uses
/// (transparent background, the kit scrim, safe area) — these bodies are
/// stateful AND own their action row, so they build their own [BkSheet].
Future<T?> _showBlockshotSheet<T>(BuildContext context, Widget sheet) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: Bk.scrim,
    builder: (_) => sheet,
  );
}

class BlockshotScreen extends StatefulWidget {
  const BlockshotScreen({super.key});
  @override
  State<BlockshotScreen> createState() => _BlockshotScreenState();
}

class _BlockshotScreenState extends State<BlockshotScreen> {
  List<Map<String, dynamic>> _pools = [];
  Set<String> _hidden = {};
  Map<String, Map<String, dynamic>> _meta = {}; // token -> {logo, description, links}
  final Map<String, double> _lastPrice = {};
  final Map<String, int> _flash = {}; // token -> +1 up / -1 down, cleared after paint
  bool _loading = true;
  String? _error;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _load();
    _loadMeta();
    _poll = Timer.periodic(const Duration(seconds: 8), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    List<Map<String, dynamic>> pools;
    Set<String> hidden;
    try {
      pools = await app.chain.pools();
      hidden = await _BlockshotModeration.hidden();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
      return;
    }
    if (!mounted) return;
    _hidden = hidden;
    for (final p in pools) {
      final id = '${p['token']}';
      final px = _poolPrice(p);
      final prev = _lastPrice[id];
      if (prev != null && px != prev) _flash[id] = px > prev ? 1 : -1;
      _lastPrice[id] = px;
      final h = _spark.putIfAbsent(id, () => []);
      if (h.isEmpty || h.last != px) h.add(px);
      if (h.length > 60) h.removeAt(0);
    }
    setState(() {
      _pools = pools;
      _loading = false;
      _error = null;
    });
    if (_flash.isNotEmpty) {
      Future.delayed(const Duration(milliseconds: 900), () {
        if (mounted) setState(_flash.clear);
      });
    }
  }

  Future<void> _loadMeta() async {
    try {
      final app = context.read<AppState>();
      final base = app.chain.apiBase.replaceFirst(RegExp(r'/explorer$'), '');
      final r = await http
          .get(Uri.parse('$base/dex/tokens'))
          .timeout(const Duration(seconds: 8));
      if (r.statusCode != 200 || !mounted) return;
      final j = (jsonDecode(r.body) as Map).cast<String, dynamic>();
      setState(() {
        _meta = {
          for (final e in j.entries)
            if (e.value is Map) e.key: (e.value as Map).cast<String, dynamic>(),
        };
      });
    } catch (_) {/* monograms are fine */}
  }

  int get _tip => _pools.isEmpty ? 0 : ((_pools.first['height'] as num?)?.toInt() ?? 0);
  double get _totalLiqBlock =>
      _pools.fold(0.0, (a, p) => a + ((p['blockReserve'] as num?) ?? 0) / _coin * 2);

  // Tokens the user reported/hid are filtered out of every board list.
  Iterable<Map<String, dynamic>> get _visible =>
      _pools.where((p) => !_hidden.contains('${p['token']}'));

  List<Map<String, dynamic>> get _trending {
    final l = _visible.toList();
    l.sort((a, b) => ((b['blockReserve'] as num?) ?? 0).compareTo((a['blockReserve'] as num?) ?? 0));
    return l;
  }

  List<Map<String, dynamic>> get _fresh {
    final l = _visible.toList();
    l.sort((a, b) => ((b['createdHeight'] as num?) ?? 0).compareTo((a['createdHeight'] as num?) ?? 0));
    return l;
  }

  void _refreshAll() {
    _load();
    _loadMeta();
  }

  void _openLaunch() {
    BkHaptics.tap();
    _showBlockshotSheet<void>(context, _LaunchSheet(onLaunched: _refreshAll));
  }

  void _openToken(Map<String, dynamic> p) {
    BkHaptics.select();
    _showBlockshotSheet<void>(
      context,
      _TokenSheet(
        pool: p,
        meta: _meta['${p['token']}'],
        onTraded: _refreshAll,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Blockshot',
      subtitle: 'Launch a BLOCK-20 token in one signed transaction, and trade '
          'every launch against its own pool.',
      showBack: false,
      scrollable: true,
      onRefresh: () async => _refreshAll(),
      // The one primary action on the board, pinned where the thumb is.
      footer: BkButton.primary(
        label: 'Launch a token',
        iconName: 'launch',
        icon: Icons.rocket_launch_rounded,
        onPressed: _openLaunch,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: "Couldn't reach the Blockle chain",
              fix: 'The board shows the last data it had. Pull down to try '
                  'again.',
              detail: _error,
              onRetry: () async => _refreshAll(),
            ),
            BkSpace.gapLg,
          ],
          _boardSummary(),
          const BkSectionHeader(
            title: 'Trending',
            subtitle: 'Deepest pools first — the easiest to trade in and out of',
          ),
          if (_loading && _pools.isEmpty)
            _loadingRows()
          else if (_visible.isEmpty)
            BkEmptyState(
              iconName: 'launch',
              icon: Icons.rocket_launch_outlined,
              headline: 'No tokens on the board yet',
              body: 'Nothing has been launched here. The first launch gets the '
                  'whole board to itself.',
              actionLabel: 'Launch the first one',
              onAction: _openLaunch,
            )
          else
            BkTileGroup(
              children: [
                for (final p in _trending.take(10)) _TokenRow(
                      pool: p,
                      logo: _meta['${p['token']}']?['logo'] as String?,
                      flash: _flash['${p['token']}'] ?? 0,
                      onTap: () => _openToken(p),
                    ),
              ],
            ),
          if (_fresh.isNotEmpty) ...[
            const BkSectionHeader(
              title: 'Just launched',
              subtitle: 'Newest first. New pools are thin — expect big price '
                  'moves',
            ),
            BkTileGroup(
              children: [
                for (final p in _fresh.take(6)) _TokenRow(
                      pool: p,
                      logo: _meta['${p['token']}']?['logo'] as String?,
                      flash: _flash['${p['token']}'] ?? 0,
                      fresh: true,
                      onTap: () => _openToken(p),
                    ),
              ],
            ),
          ],
          BkSpace.gapXl,
          const Text(
            'Anyone can launch a token here and nobody vets them. Treat every '
            'launch as unproven, and never put in more than you would walk '
            'away from.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }

  /// The board's one bold moment: how much BLOCK is actually locked in these
  /// pools — the only number here that tells you whether the board is real.
  Widget _boardSummary() => BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Expanded(
                  child: Text('Pool liquidity', style: BkType.labelSm),
                ),
                BkBadge(label: 'Live', tone: BkTone.good, dot: true),
              ],
            ),
            BkSpace.gapSm,
            BkSwap(
              showFirst: !_loading || _pools.isNotEmpty,
              first: BkAmount(
                amount: _fmtB(_totalLiqBlock, max: 2),
                symbol: 'BLOCK',
                chain: 'block',
                size: BkAmountSize.hero,
              ),
              second: const BkSkeleton(width: 180, height: 38),
            ),
            BkSpace.gapLg,
            const BkDivider(),
            BkSpace.gapMd,
            Row(
              children: [
                Expanded(
                  child: _Stat(
                    label: 'Tokens live',
                    value: '${_visible.length}',
                  ),
                ),
                Expanded(
                  child: _Stat(
                    label: 'Chain height',
                    value: _tip > 0 ? '$_tip' : '—',
                  ),
                ),
                const Expanded(
                  child: _Stat(
                    label: 'Pool fee',
                    value: '0.30%',
                    hint: 'Paid to liquidity providers',
                  ),
                ),
              ],
            ),
          ],
        ),
      );

  Widget _loadingRows() => DecoratedBox(
        decoration: BoxDecoration(
          color: Bk.bgRaised,
          borderRadius: BkRadius.brLg,
          border: Border.all(color: Bk.borderHair),
        ),
        child: BkSkeleton.tiles(count: 4),
      );
}

/// A labelled non-money number. Not a [BkAmount] on purpose — a count or a
/// block height is not money — but still tabular so columns line up.
class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value, this.hint});
  final String label;
  final String value;
  final String? hint;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: BkType.labelSm),
          const SizedBox(height: BkSpace.xxs),
          Text(value, style: BkType.amount),
          if ((hint ?? '').isNotEmpty) ...[
            const SizedBox(height: BkSpace.xxs),
            Text(hint!, style: BkType.caption),
          ],
        ],
      );
}

/// One row of the board. The price is the only coloured thing: it goes green
/// or red for ~1s when the pool price moves, instead of tinting the whole row.
class _TokenRow extends StatelessWidget {
  const _TokenRow({
    required this.pool,
    required this.logo,
    required this.flash,
    required this.onTap,
    this.fresh = false,
  });

  final Map<String, dynamic> pool;
  final String? logo;
  final int flash;
  final VoidCallback onTap;
  final bool fresh;

  @override
  Widget build(BuildContext context) {
    final sym = '${pool['symbol'] ?? '?'}';
    final name = '${pool['name'] ?? ''}';
    final px = _poolPrice(pool);
    final liq = ((pool['blockReserve'] as num?) ?? 0) / _coin * 2;
    final tip = (pool['height'] as num?)?.toInt() ?? 0;
    final created = (pool['createdHeight'] as num?)?.toInt() ?? 0;
    final locked = ((pool['lockedUntil'] as num?)?.toInt() ?? 0) > tip;
    final ageBlocks = tip - created;
    final isNew = ageBlocks >= 0 && ageBlocks < 144; // < ~24h at 10-min blocks

    final priceColor = flash == 1
        ? Bk.statusGood
        : flash == -1
            ? Bk.statusBad
            : null;

    return BkTile(
      onTap: onTap,
      chevron: true,
      leading: _TokenAvatar(symbol: sym, logo: logo),
      title: sym,
      subtitle: name.isEmpty ? 'BLOCK-20 token' : name,
      trailing: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          BkAmount(
            amount: _fmtB(px),
            symbol: 'BLOCK',
            chain: 'block',
            color: priceColor,
            alignEnd: true,
          ),
          const SizedBox(height: BkSpace.xxs),
          Text('${_fmtB(liq, max: 2)} BLOCK pooled',
              style: BkType.caption),
          if (isNew || fresh || locked) ...[
            const SizedBox(height: BkSpace.sm),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: BkSpace.xs,
              runSpacing: BkSpace.xs,
              children: [
                if (isNew || fresh)
                  const BkBadge(label: 'New', tone: BkTone.brand),
                if (locked)
                  const BkBadge(label: 'LP locked', tone: BkTone.good),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// The token's logo, or its initial in the kit's standard icon container when
/// no logo has been registered (or the image fails to load).
class _TokenAvatar extends StatelessWidget {
  const _TokenAvatar({required this.symbol, required this.logo, this.size = 38});
  final String symbol;
  final String? logo;
  final double size;

  @override
  Widget build(BuildContext context) {
    final monogram = BkIconBadge(
      size: size,
      color: Bk.brand,
      fill: Bk.brandWash,
      custom: Text(
        symbol.isEmpty ? '?' : symbol[0].toUpperCase(),
        style: BkType.titleSm.copyWith(color: Bk.brand),
      ),
    );
    if (logo == null || logo!.isEmpty) return monogram;
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.32),
      child: Image.network(
        logo!,
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => monogram,
      ),
    );
  }
}

/// Content moderation for launched tokens (user-generated content): a server
/// REPORT endpoint plus a local HIDE/block list so a user never sees a token
/// they've flagged again. Required by App Store Guideline 1.2 (UGC).
class _BlockshotModeration {
  static const _store = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true));
  static const _key = 'blockshot_hidden_v1';
  static Set<String> _cache = {};
  static bool _loaded = false;

  static Future<Set<String>> hidden() async {
    if (_loaded) return _cache;
    try {
      final raw = await _store.read(key: _key);
      if (raw != null) {
        _cache = (jsonDecode(raw) as List).map((e) => '$e').toSet();
      }
    } catch (_) {}
    _loaded = true;
    return _cache;
  }

  static Future<void> hide(String contractId) async {
    _cache.add(contractId);
    _loaded = true;
    try {
      await _store.write(key: _key, value: jsonEncode(_cache.toList()));
    } catch (_) {}
  }

  /// Flag a token to Blockle for review. Best-effort — a dropped report must not
  /// block the user from also hiding it locally.
  static Future<void> report(
      String origin, String contractId, String symbol, String reason) async {
    try {
      await http
          .post(Uri.parse('$origin/account/api/blockshot/report'),
              headers: {'content-type': 'application/json'},
              body: jsonEncode({
                'token': contractId,
                'symbol': symbol,
                'reason': reason,
              }))
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }
}

/// Open the Blockshot buy/sell sheet for a token by its contract id — used
/// from the wallet page's owned-token rows. Fetches the live pool + metadata;
/// shows a short notice if the token has no AMM pool yet.
Future<void> openBlockshotTrade(BuildContext context, String contractId,
    {VoidCallback? onTraded}) async {
  final app = context.read<AppState>();
  final pools = await app.chain.pools();
  Map<String, dynamic>? pool;
  for (final p in pools) {
    if ('${p['token']}' == contractId) { pool = p; break; }
  }
  if (pool == null) {
    if (context.mounted) {
      bkSnack(
        context,
        'This token has no trading pool yet',
        tone: BkTone.warn,
        fix: 'It can only be sent, not traded, until someone opens a pool.',
      );
    }
    return;
  }
  Map<String, dynamic>? meta;
  try {
    final base = app.chain.apiBase.replaceFirst(RegExp(r'/explorer$'), '');
    final r = await http.get(Uri.parse('$base/dex/tokens')).timeout(const Duration(seconds: 8));
    if (r.statusCode == 200) {
      final j = (jsonDecode(r.body) as Map).cast<String, dynamic>();
      if (j[contractId] is Map) meta = (j[contractId] as Map).cast<String, dynamic>();
    }
  } catch (_) {}
  if (!context.mounted) return;
  _showBlockshotSheet<void>(
    context,
    _TokenSheet(pool: pool, meta: meta, onTraded: onTraded ?? () {}),
  );
}

/// The live BLOCK price of a token by contract id, from its pool (0 if none).
double blockshotPriceOf(List<Map<String, dynamic>> pools, String contractId) {
  for (final p in pools) {
    if ('${p['token']}' == contractId) return _poolPrice(p);
  }
  return 0;
}

/* ========================= TOKEN DETAIL + TRADE ========================= */

class _TokenSheet extends StatefulWidget {
  const _TokenSheet({required this.pool, this.meta, required this.onTraded});
  final Map<String, dynamic> pool;
  final Map<String, dynamic>? meta;
  final VoidCallback onTraded;
  @override
  State<_TokenSheet> createState() => _TokenSheetState();
}

class _TokenSheetState extends State<_TokenSheet> {
  bool _buy = true;
  bool _busy = false;
  String? _error;
  String? _errorFix;
  String? _okTxid;
  double _okAmount = 0;
  final _amt = TextEditingController();
  bool _confetti = false;
  double? _tokBal; // the user's REAL WORLD/token balance (whole units)

  @override
  void initState() {
    super.initState();
    _loadBalance();
  }

  @override
  void dispose() {
    _amt.dispose();
    super.dispose();
  }

  Future<void> _loadBalance() async {
    final app = context.read<AppState>();
    final addr = app.store.address;
    if (addr == null) return;
    final info = await app.chain.token(_token, holder: addr);
    final raw = info?['balance'];
    if (!mounted || raw == null) return;
    final n = (raw is num) ? raw.toDouble() : (double.tryParse('$raw') ?? 0);
    setState(() => _tokBal = n / math.pow(10, _dec));
  }

  // ---- UGC moderation (App Store Guideline 1.2) --------------------------
  Future<void> _report() async {
    const reasons = ['Spam or scam', 'Hateful or abusive', 'Sexual content',
      'Impersonation', 'Other'];
    final reason = await bkShowSheet<String>(
      context,
      title: 'Report $_sym',
      subtitle: 'Tell Blockle what is wrong and it goes to review. You can '
          'also hide it just for yourself.',
      builder: (sheetCtx) => BkTileGroup(
        children: [
          for (final r in reasons)
            BkTile(
              title: r,
              onTap: () => Navigator.of(sheetCtx).pop(r),
            ),
        ],
      ),
    );
    if (reason == null || !mounted) return;
    final origin = Uri.parse(context.read<AppState>().chain.apiBase).origin;
    await _BlockshotModeration.report(origin, _token, _sym, reason);
    if (!mounted) return;
    bkSnack(context, 'Reported to Blockle for review',
        tone: BkTone.good, fix: 'Thanks — we look at every report.');
  }

  Future<void> _hide() async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Hide $_sym?',
      message: '$_sym disappears from the Blockshot board on this device and '
          'stops showing up in any list here.',
      consequence: 'Hiding is permanent on this device — there is no un-hide '
          'screen.',
      confirmLabel: 'Hide $_sym',
      cancelLabel: 'Keep showing it',
    );
    if (!ok) return;
    await _BlockshotModeration.hide(_token);
    if (!mounted) return;
    widget.onTraded(); // board re-filters hidden tokens on refresh
    Navigator.of(context).pop();
  }

  Map<String, dynamic> get p => widget.pool;
  String get _sym => '${p['symbol'] ?? '?'}';
  String get _token => '${p['token']}';
  int get _dec => (p['decimals'] as num?)?.toInt() ?? 0;
  double get _blockRes => ((p['blockReserve'] as num?) ?? 0) / _coin;
  double get _tokRes => ((p['tokenReserve'] as num?) ?? 0) / math.pow(10, _dec);
  double get _px => _poolPrice(p);
  String? get _logo => widget.meta?['logo'] as String?;
  String get _description => '${widget.meta?['description'] ?? ''}';
  List<String> get _links =>
      ((widget.meta?['links'] as List?) ?? const []).map((e) => '$e').toList();
  bool get _lpLocked =>
      (((p['lockedUntil'] as num?)?.toInt() ?? 0) >
          ((p['height'] as num?)?.toInt() ?? 0));

  double _out(double amt, double inRes, double outRes) {
    if (amt <= 0 || inRes <= 0 || outRes <= 0) return 0;
    final ain = amt * (1 - _ammFee);
    return outRes * ain / (inRes + ain);
  }

  double get _amountIn => double.tryParse(_amt.text.trim()) ?? 0;
  double get _estOut =>
      _buy ? _out(_amountIn, _blockRes, _tokRes) : _out(_amountIn, _tokRes, _blockRes);

  void _fail(String message, String fix) {
    setState(() {
      _busy = false;
      _error = message;
      _errorFix = fix;
    });
  }

  Future<void> _trade() async {
    final app = context.read<AppState>();
    if (_amountIn <= 0) {
      _fail('Enter an amount first',
          'Type how much you want to ${_buy ? 'spend' : 'sell'}, or tap one '
          'of the shortcuts.');
      return;
    }
    if (!app.store.isUnlocked) {
      _fail('Your wallet is locked',
          'Unlock it on the Wallet tab, then come back — nothing was signed.');
      return;
    }
    // Guard: selling more than you hold would SILENTLY no-op on-chain (the
    // pool contract refunds nothing and burns the gas) — refuse up front.
    if (!_buy && _tokBal != null && _amountIn > _tokBal! + 1e-9) {
      _fail('That is more $_sym than you hold',
          'You hold ${_fmtB(_tokBal!, max: 6)} $_sym — lower the amount or '
          'tap 100%.');
      return;
    }
    final out = _estOut;
    final BigInt amountIn = _buy
        ? BigInt.from((_amountIn * _coin).round())
        : BigInt.from((_amountIn * math.pow(10, _dec)).round());
    final BigInt minOut = _buy
        ? BigInt.from((out * (1 - _slip) * math.pow(10, _dec)).floor())
        : BigInt.from((out * (1 - _slip) * _coin).floor());
    setState(() {
      _busy = true;
      _error = null;
      _errorFix = null;
      _okTxid = null;
    });
    try {
      // SAME one security gate as every value move (inspection + confirm sheet).
      final approved = await reviewSend(
        context,
        chain: 'block',
        to: _token,
        amount: amountIn.toString(),
        asset: _buy
            ? const {'chain': 'block', 'kind': 'native', 'symbol': 'BLOCK', 'decimals': 8}
            : {'chain': 'block', 'kind': 'block20', 'symbol': _sym, 'address': _token, 'decimals': _dec},
        title: 'Review swap',
        previewHeader: _buy ? 'Buy $_sym with BLOCK' : 'Sell $_sym for BLOCK',
        resolvedAddress: shortSendAddr(_token),
      );
      if (!mounted) return;
      if (!approved) {
        _fail('Cancelled — nothing was signed',
            'Your funds did not move. Change the amount and review again when '
            'you are ready.');
        return;
      }
      final addr = app.store.address!;
      final u = await app.chain.utxos(addr);
      final utxos = (u?['utxos'] as List?) ?? [];
      if (utxos.isEmpty) throw Exception('no spendable UTXOs for gas');
      final built = _buy
          ? await app.store.buildPoolSwapBuy(
              jsonEncode(utxos), _token, amountIn.toString(), minOut.toString(), 200000, 10)
          : await app.store.buildPoolSwapSell(
              jsonEncode(utxos), _token, amountIn.toString(), minOut.toString(), 200000, 10);
      final raw = built['raw'] as String?;
      if (raw == null) throw Exception('could not build swap');
      final res = await app.chain.submit(raw);
      final txid = (res is Map ? (res['txid'] ?? built['txid']) : built['txid']).toString();
      await app.addPending(txid, _buy ? 'Buy $_sym' : 'Sell $_sym');
      BkHaptics.success();
      setState(() {
        _busy = false;
        _okTxid = txid;
        _okAmount = out;
        _confetti = true;
        _amt.clear();
      });
      widget.onTraded();
      Future.delayed(const Duration(seconds: 12), _loadBalance); // refresh after it confirms
      Future.delayed(const Duration(milliseconds: 1800), () {
        if (mounted) setState(() => _confetti = false);
      });
    } catch (e) {
      if (!mounted) return;
      _fail(
        _buy ? "The buy didn't go through" : "The sell didn't go through",
        'Nothing left your wallet. '
            '${e.toString().replaceFirst('Exception: ', '')}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final hist = _spark[_token] ?? const <double>[];
    final up = hist.length >= 2 && hist.last >= hist.first;
    final unit = _buy ? 'BLOCK' : _sym;

    return Stack(children: [
      BkSheet(
        title: _sym,
        subtitle: '${p['name'] ?? 'BLOCK-20 token'} · traded against BLOCK',
        actions: BkButton.primary(
          label: _buy ? 'Review buy' : 'Review sell',
          loading: _busy,
          onPressed: _busy ? null : _trade,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // PRICE — the sheet's prominent number, in BLOCK only. There is no
            // BLOCK/USD oracle and BkAmount would drop a fiat value anyway.
            BkCard(
              child: Row(
                children: [
                  _TokenAvatar(symbol: _sym, logo: _logo, size: 46),
                  BkSpace.hLg,
                  Expanded(
                    child: BkAmount(
                      amount: _fmtB(_px),
                      symbol: 'BLOCK',
                      chain: 'block',
                      size: BkAmountSize.title,
                      label: 'Price per $_sym',
                      color: hist.length >= 2
                          ? (up ? Bk.statusGood : Bk.statusBad)
                          : null,
                    ),
                  ),
                ],
              ),
            ),

            if (_description.isNotEmpty) ...[
              BkSpace.gapMd,
              Text(_description, style: BkType.bodySm),
            ],
            if (_links.isNotEmpty) ...[
              BkSpace.gapMd,
              Wrap(
                spacing: BkSpace.sm,
                runSpacing: BkSpace.sm,
                children: [
                  for (final l in _links)
                    BkChip(
                      label: _linkBrand(l).label,
                      icon: _linkBrand(l).icon,
                      onTap: () => openExternal(l),
                    ),
                ],
              ),
            ],

            const BkSectionHeader(
              title: 'Price this session',
              padding: EdgeInsets.only(top: BkSpace.xl, bottom: BkSpace.sm),
            ),
            if (hist.length >= 2)
              SizedBox(
                height: 64,
                child: CustomPaint(
                  size: Size.infinite,
                  painter: _SparkPainter(
                      hist, up ? Bk.statusGood : Bk.statusBad),
                ),
              )
            else
              // Honest: there is no stored history, only what this session saw.
              const BkCard(
                tone: BkCardTone.sunken,
                padding: EdgeInsets.all(BkSpace.md),
                child: Text(
                  'No price moves recorded yet. A line appears here once the '
                  'pool price changes while the app is open.',
                  style: BkType.caption,
                ),
              ),

            const BkSectionHeader(title: 'The pool'),
            BkCard(
              child: Column(
                children: [
                  BkKeyValue(
                    label: 'Liquidity',
                    hint: 'Deeper pools move less when you trade',
                    value: BkAmount(
                      amount: _fmtB(_blockRes * 2, max: 2),
                      symbol: 'BLOCK',
                      chain: 'block',
                      alignEnd: true,
                    ),
                  ),
                  BkKeyValue(
                    label: '$_sym in the pool',
                    text: _fmtB(_tokRes, max: 2),
                  ),
                  BkKeyValue(
                    label: 'LP lock',
                    hint: _lpLocked
                        ? 'The launcher cannot pull the pool yet'
                        : 'The launcher can withdraw the pool at any time',
                    value: BkBadge(
                      label: _lpLocked ? 'Locked' : 'Open',
                      tone: _lpLocked ? BkTone.good : BkTone.warn,
                    ),
                  ),
                  const BkKeyValue(
                    label: 'Trading fee',
                    text: '0.30%',
                    hint: 'Taken by the pool on every swap',
                  ),
                ],
              ),
            ),

            const BkSectionHeader(title: 'Trade'),
            BkSegmented<bool>(
              value: _buy,
              onChanged: (v) => setState(() {
                _buy = v;
                _error = null;
                _errorFix = null;
              }),
              segments: [
                BkSegment(
                    value: true,
                    label: 'Buy $_sym',
                    icon: Icons.south_west_rounded),
                BkSegment(
                    value: false,
                    label: 'Sell $_sym',
                    icon: Icons.north_east_rounded),
              ],
            ),
            BkSpace.gapLg,
            BkField(
              label: _buy ? 'BLOCK to spend' : '$_sym to sell',
              controller: _amt,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              hintText: '0.0',
              onChanged: (_) => setState(() {}),
              trailing: Padding(
                padding: const EdgeInsets.only(right: BkSpace.md),
                child: Text(unit, style: BkType.ticker),
              ),
            ),
            BkSpace.gapMd,
            Wrap(
              spacing: BkSpace.sm,
              runSpacing: BkSpace.sm,
              children: [
                for (final v in _buy ? const [10, 50, 250] : const [25, 50, 100])
                  BkChip(
                    label: _buy ? '$v BLOCK' : '$v%',
                    onTap: () {
                      if (_buy) {
                        _amt.text = '$v';
                      } else {
                        // % of YOUR balance (minus a hair at 100% so rounding
                        // can't exceed it) — never the pool reserve.
                        final bal = _tokBal ?? 0;
                        final amt = v >= 100 ? bal * 0.999 : bal * v / 100;
                        _amt.text = _fmtB(amt, max: 6);
                      }
                      setState(() {});
                    },
                  ),
              ],
            ),
            BkSpace.gapLg,
            BkCard(
              tone: BkCardTone.nested,
              padding: const EdgeInsets.symmetric(
                  horizontal: BkSpace.lg, vertical: BkSpace.sm),
              child: Column(
                children: [
                  if (!_buy)
                    BkKeyValue(
                      label: 'Your $_sym balance',
                      value: _tokBal == null
                          ? const BkSkeleton(width: 70, height: 13)
                          : BkAmount(
                              amount: _fmtB(_tokBal!, max: 6),
                              symbol: _sym,
                              chain: 'block',
                              alignEnd: true,
                            ),
                    ),
                  BkKeyValue(
                    label: 'You receive',
                    emphasize: true,
                    hint: 'Walks the live pool curve — a big order moves the '
                        'price against you',
                    value: _amountIn > 0
                        ? BkAmount(
                            amount: _fmtB(_estOut),
                            symbol: _buy ? _sym : 'BLOCK',
                            chain: 'block',
                            approximate: true,
                            alignEnd: true,
                          )
                        : const Text('—', style: BkType.amount),
                  ),
                  const BkKeyValue(
                    label: 'Price protection',
                    text: '2%',
                    hint: 'The swap fails rather than fill worse than this',
                  ),
                ],
              ),
            ),

            if (_okTxid != null) ...[
              BkSpace.gapLg,
              BkNotice(
                tone: BkTone.good,
                icon: Icons.check_circle_outline_rounded,
                message:
                    '${_buy ? "Bought" : "Sold"} — about ${_fmtB(_okAmount)} '
                    '${_buy ? _sym : "BLOCK"} arrives once the block confirms.',
              ),
              BkSpace.gapSm,
              Row(
                children: [
                  BkButton.ghost(
                    label: 'Track in queue',
                    icon: Icons.schedule_rounded,
                    onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const QueueScreen())),
                  ),
                  BkButton.ghost(
                    label: 'View on explorer',
                    icon: Icons.open_in_new_rounded,
                    onPressed: () =>
                        openExternal('https://blockle.org/tx/$_okTxid'),
                  ),
                ],
              ),
            ],

            if (_error != null) ...[
              BkSpace.gapLg,
              BkErrorBanner(
                message: _error!,
                fix: _errorFix ?? 'Try again.',
                onDismiss: () => setState(() {
                  _error = null;
                  _errorFix = null;
                }),
              ),
            ],

            // UGC moderation, moved out of a three-dot popup into the body so
            // both actions have a real 44pt target and a plain description.
            const BkSectionHeader(title: 'Something wrong with this token?'),
            Row(
              children: [
                BkButton.secondary(
                  label: 'Report it',
                  icon: Icons.flag_outlined,
                  size: BkButtonSize.compact,
                  expand: false,
                  onPressed: _report,
                ),
                BkSpace.hSm,
                BkButton(
                  label: 'Hide it',
                  variant: BkButtonVariant.destructive,
                  size: BkButtonSize.compact,
                  expand: false,
                  icon: Icons.visibility_off_outlined,
                  onPressed: _hide,
                ),
              ],
            ),
            BkSpace.gapSm,
            const Text(
              'Reports go to Blockle for review. Hiding only affects this '
              'device.',
              style: BkType.caption,
            ),
            BkSpace.gapSm,
          ],
        ),
      ),
      if (_confetti) const Positioned.fill(child: IgnorePointer(child: _Confetti())),
    ]);
  }
}

/* ============================= LAUNCH SHEET ============================= */

class _LaunchSheet extends StatefulWidget {
  const _LaunchSheet({required this.onLaunched});
  final VoidCallback onLaunched;
  @override
  State<_LaunchSheet> createState() => _LaunchSheetState();
}

class _LaunchSheetState extends State<_LaunchSheet> {
  final _name = TextEditingController();
  final _sym = TextEditingController();
  final _supply = TextEditingController(text: '1000000');
  final _desc = TextEditingController();
  final List<TextEditingController> _links = [TextEditingController()];
  // Pool seed in BLOCK — LOG-scale slider from the 0.1 BLOCK minimum to 500.
  double _seedT = 0.65; // slider position 0..1
  double get _seedBlock => 0.1 * math.pow(5000, _seedT).toDouble();
  int get _seedBlockBase => (_seedBlock * _coin).round();
  double _seedPct = 50; // % of supply into the pool
  bool _busy = false;
  String? _error;
  String? _errorFix;
  String? _okTxid;
  bool _confetti = false;
  Uint8List? _imageBytes;
  String? _imageMime;

  int get _supplyN => int.tryParse(_supply.text.trim()) ?? 0;
  int get _seedTok => (_supplyN * _seedPct / 100).floor();
  double get _startPx => _seedTok > 0 ? _seedBlock / _seedTok : 0;

  /// What stops the launch button, in the user's words. Null when ready.
  String? get _blocker {
    if (_name.text.trim().isEmpty) return 'Give your token a name first.';
    if (_sym.text.trim().isEmpty) return 'Choose a ticker, like MOON.';
    if (_sym.text.trim().length > 8) {
      return 'A ticker can be at most 8 characters.';
    }
    if (_supplyN <= 0) return 'Total supply has to be above zero.';
    if (_seedTok <= 0) return 'Put at least some supply into the pool.';
    return null;
  }

  @override
  void dispose() {
    _name.dispose();
    _sym.dispose();
    _supply.dispose();
    _desc.dispose();
    for (final c in _links) {
      c.dispose();
    }
    super.dispose();
  }

  void _fail(String message, String fix) {
    setState(() {
      _busy = false;
      _error = message;
      _errorFix = fix;
    });
  }

  Future<void> _pickImage() async {
    try {
      final x = await ImagePicker().pickImage(
          source: ImageSource.gallery, maxWidth: 512, maxHeight: 512, imageQuality: 82);
      if (x == null) return;
      final bytes = await x.readAsBytes();
      if (bytes.length > 300 * 1024) {
        _fail('That image is too large',
            'Pick something under 300 KB — a square logo works best.');
        return;
      }
      setState(() {
        _imageBytes = bytes;
        _imageMime = (x.name.toLowerCase().endsWith('.png')) ? 'image/png' : 'image/jpeg';
        _error = null;
        _errorFix = null;
      });
    } catch (e) {
      _fail("Couldn't open that image",
          'Check photo permissions for Blockle and try again. '
          '${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  List<String> get _cleanLinks => _links
      .map((c) => c.text.trim())
      .where((l) => l.isNotEmpty)
      .map((l) => l.startsWith('http') ? l : 'https://$l')
      .where((l) => l.startsWith('https://'))
      .take(8)
      .toList();

  /// After the launch broadcasts, find the new token id (by symbol, newest
  /// pool) and register its off-chain metadata. Polls fail-soft for ~4 min.
  Future<void> _registerMeta(AppState app, String sym) async {
    final base = app.chain.apiBase.replaceFirst(RegExp(r'/explorer$'), '');
    final body = <String, dynamic>{
      if (_imageBytes != null)
        'logoData': 'data:$_imageMime;base64,${base64Encode(_imageBytes!)}',
      'description': _desc.text.trim(),
      'links': _cleanLinks,
    };
    for (var i = 0; i < 12; i++) {
      await Future.delayed(const Duration(seconds: 20));
      try {
        final pools = await app.chain.pools();
        Map<String, dynamic>? match;
        for (final p in pools) {
          if ('${p['symbol']}'.toUpperCase() == sym) {
            if (match == null ||
                ((p['createdHeight'] as num?) ?? 0) >
                    ((match['createdHeight'] as num?) ?? 0)) {
              match = p;
            }
          }
        }
        if (match == null) continue;
        await http
            .post(Uri.parse('$base/dex/register'),
                headers: {'content-type': 'application/json'},
                body: jsonEncode({'token': match['token'], ...body}))
            .timeout(const Duration(seconds: 15));
        widget.onLaunched();
        return;
      } catch (_) {/* retry */}
    }
  }

  Future<void> _launch() async {
    final app = context.read<AppState>();
    final name = _name.text.trim();
    final sym = _sym.text.trim().toUpperCase();
    final blocker = _blocker;
    if (blocker != null) {
      _fail('Not ready to launch yet', blocker);
      return;
    }
    if (!app.store.isUnlocked) {
      _fail('Your wallet is locked',
          'Unlock it on the Wallet tab, then come back — nothing was signed.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _errorFix = null;
    });
    try {
      final seedBase = BigInt.from(_seedBlockBase);
      final approved = await reviewSend(
        context,
        chain: 'block',
        to: app.store.address!,
        amount: seedBase.toString(),
        asset: const {'chain': 'block', 'kind': 'native', 'symbol': 'BLOCK', 'decimals': 8},
        title: 'Review launch',
        previewHeader:
            'Launch $sym — seed ${_fmtB(_seedBlock, max: 2)} BLOCK + $_seedTok $sym into its pool',
        resolvedAddress: 'new $sym pool (atomic launch)',
      );
      if (!mounted) return;
      if (!approved) {
        _fail('Cancelled — nothing was signed',
            'No BLOCK left your wallet and no token was created.');
        return;
      }
      final addr = app.store.address!;
      final u = await app.chain.utxos(addr);
      final utxos = (u?['utxos'] as List?) ?? [];
      if (utxos.isEmpty) throw Exception('no spendable UTXOs — fund your BLOCK address first');
      final built = await app.store.buildLaunchToken(
          jsonEncode(utxos), name, sym, 8, _supplyN, _seedBlockBase, _seedTok, 2000000, 10);
      final raw = built['raw'] as String?;
      if (raw == null) throw Exception('could not build the launch');
      final res = await app.chain.submit(raw);
      final txid = (res is Map ? (res['txid'] ?? built['txid']) : built['txid']).toString();
      await app.addPending(txid, 'Launch $sym');
      BkHaptics.success();
      setState(() {
        _busy = false;
        _okTxid = txid;
        _confetti = true;
      });
      widget.onLaunched();
      // Image/description/links are cosmetics registered once the pool appears.
      if (_imageBytes != null || _desc.text.trim().isNotEmpty || _cleanLinks.isNotEmpty) {
        unawaited(_registerMeta(app, sym));
      }
      Future.delayed(const Duration(milliseconds: 2200), () {
        if (mounted) setState(() => _confetti = false);
      });
    } catch (e) {
      if (!mounted) return;
      _fail("The launch didn't go through",
          'Nothing was created and your BLOCK is untouched. '
          '${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final ticker =
        _sym.text.trim().isEmpty ? 'your token' : _sym.text.trim().toUpperCase();

    return Stack(children: [
      BkSheet(
        title: 'Launch a token',
        subtitle: 'One signed transaction creates your BLOCK-20, mints the '
            'supply and opens its trading pool.',
        actions: BkButton.primary(
          label: 'Review and launch',
          loading: _busy,
          onPressed: (_busy || _blocker != null) ? null : _launch,
          disabledReason: _blocker,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const BkSectionHeader(
              title: 'The basics',
              padding: EdgeInsets.only(bottom: BkSpace.md),
            ),
            BkField(
              label: 'Name',
              controller: _name,
              hintText: 'Moon Rocket',
              onChanged: (_) => setState(() {}),
            ),
            BkSpace.gapLg,
            BkField(
              label: 'Ticker',
              controller: _sym,
              hintText: 'MOON',
              helper: 'Up to 8 characters. Shown everywhere the token is.',
              inputFormatters: [UpperCaseFormatter()],
              onChanged: (_) => setState(() {}),
            ),
            BkSpace.gapLg,
            BkField(
              label: 'Total supply',
              controller: _supply,
              keyboardType: TextInputType.number,
              helper: 'How many tokens will ever exist. This cannot change '
                  'later.',
              onChanged: (_) => setState(() {}),
            ),

            const BkSectionHeader(
              title: 'How it looks',
              subtitle: 'Optional, and purely cosmetic — it can never affect '
                  'funds',
            ),
            BkCard(
              tone: BkCardTone.nested,
              child: Row(
                children: [
                  BkPressable(
                    onTap: _pickImage,
                    semanticLabel: 'Choose a token image',
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: Bk.bgRaised,
                        borderRadius: BkRadius.brMd,
                        border: Border.all(color: Bk.borderStrong),
                        image: _imageBytes != null
                            ? DecorationImage(
                                image: MemoryImage(_imageBytes!),
                                fit: BoxFit.cover)
                            : null,
                      ),
                      child: _imageBytes == null
                          ? const Icon(Icons.add_photo_alternate_outlined,
                              color: Bk.textSecondary)
                          : null,
                    ),
                  ),
                  BkSpace.hMd,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Token image', style: BkType.titleSm),
                        const SizedBox(height: BkSpace.xxs),
                        Text(
                          _imageBytes == null
                              ? 'Square, under 300 KB. Shown on the board and '
                                  'the token page.'
                              : 'Looks good. Tap the image to change it.',
                          style: BkType.bodySm,
                        ),
                        if (_imageBytes != null) ...[
                          BkSpace.gapSm,
                          BkButton(
                            label: 'Remove image',
                            variant: BkButtonVariant.destructive,
                            size: BkButtonSize.compact,
                            expand: false,
                            onPressed: () =>
                                setState(() => _imageBytes = null),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            BkSpace.gapLg,
            BkField(
              label: 'Description',
              controller: _desc,
              hintText: 'What is this token about?',
              maxLines: 3,
              minLines: 3,
              onChanged: (_) => setState(() {}),
            ),
            BkSpace.gapLg,
            const Text('Links', style: BkType.labelSm),
            BkSpace.gapSm,
            for (var i = 0; i < _links.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: BkSpace.sm),
                child: Row(
                  children: [
                    // The glyph auto-detects X / Telegram / Discord as they type.
                    SizedBox(
                      width: 26,
                      child: Icon(_linkBrand(_links[i].text).icon,
                          size: 18, color: Bk.textSecondary),
                    ),
                    BkSpace.hSm,
                    Expanded(
                      child: BkField(
                        label: i == 0 ? 'Website or social' : 'Another link',
                        controller: _links[i],
                        hintText:
                            i == 0 ? 'https://yourtoken.xyz' : 'https://…',
                        keyboardType: TextInputType.url,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    if (_links.length > 1)
                      BkIconButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Remove this link',
                        color: Bk.textSecondary,
                        onPressed: () => setState(() {
                          _links.removeAt(i).dispose();
                        }),
                      ),
                  ],
                ),
              ),
            if (_links.length < 8)
              BkButton.ghost(
                label: 'Add another link',
                icon: Icons.add_rounded,
                onPressed: () =>
                    setState(() => _links.add(TextEditingController())),
              ),

            const BkSectionHeader(
              title: 'The opening pool',
              subtitle: 'What people can trade against the moment it confirms',
            ),
            BkCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BkAmount(
                    amount: _fmtB(_seedBlock, max: 2),
                    symbol: 'BLOCK',
                    chain: 'block',
                    size: BkAmountSize.title,
                    label: 'BLOCK you put in',
                  ),
                  BkSpace.gapSm,
                  // Logarithmic: equal slider travel multiplies the seed, so
                  // 0.1, 1, 10 and 100 BLOCK are all easy to hit precisely.
                  Slider(
                    value: _seedT,
                    min: 0,
                    max: 1,
                    activeColor: Bk.brand,
                    onChanged: (v) => setState(() => _seedT = v),
                  ),
                  const Text('Minimum 0.1 BLOCK. More BLOCK means a steadier '
                      'price at the start.', style: BkType.caption),
                  BkSpace.gapLg,
                  const BkDivider(),
                  BkSpace.gapMd,
                  const Text('Supply into the pool', style: BkType.labelSm),
                  const SizedBox(height: BkSpace.xxs),
                  Text('${_seedPct.round()}%', style: BkType.amountTitle),
                  Slider(
                    value: _seedPct,
                    min: 10,
                    max: 100,
                    divisions: 90,
                    activeColor: Bk.brand,
                    onChanged: (v) => setState(() => _seedPct = v),
                  ),
                  Text(
                    'You keep ${100 - _seedPct.round()}% of the supply in your '
                    'own wallet.',
                    style: BkType.caption,
                  ),
                ],
              ),
            ),

            const BkSectionHeader(title: 'Before you sign'),
            BkCard(
              tone: BkCardTone.nested,
              child: Column(
                children: [
                  BkKeyValue(
                    label: 'Starting price',
                    hint: 'Set by the ratio you chose above',
                    value: BkAmount(
                      amount: _fmtB(_startPx),
                      symbol: 'BLOCK',
                      chain: 'block',
                      alignEnd: true,
                    ),
                  ),
                  BkKeyValue(
                    label: 'Tokens into the pool',
                    text: '$_seedTok $ticker',
                  ),
                  BkKeyValue(
                    label: 'Tokens you keep',
                    text: '${_supplyN - _seedTok} $ticker',
                  ),
                  BkKeyValue(
                    label: 'You pay',
                    emphasize: true,
                    hint: 'Plus a network fee, paid in BLOCK',
                    value: BkAmount(
                      amount: _fmtB(_seedBlock, max: 2),
                      symbol: 'BLOCK',
                      chain: 'block',
                      alignEnd: true,
                    ),
                  ),
                ],
              ),
            ),
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.warning_amber_rounded,
              message: 'A launch is one on-chain transaction and cannot be '
                  'undone, renamed or re-supplied. Check the name, ticker and '
                  'supply before you sign.',
            ),

            if (_okTxid != null) ...[
              BkSpace.gapLg,
              const BkNotice(
                tone: BkTone.good,
                icon: Icons.check_circle_outline_rounded,
                message: 'Launched. Your token hits the board as soon as the '
                    'next block confirms, and your image and links attach '
                    'right after.',
              ),
              BkSpace.gapSm,
              BkButton.ghost(
                label: 'View on explorer',
                icon: Icons.open_in_new_rounded,
                onPressed: () => openExternal('https://blockle.org/tx/$_okTxid'),
              ),
            ],

            if (_error != null) ...[
              BkSpace.gapLg,
              BkErrorBanner(
                message: _error!,
                fix: _errorFix ?? 'Try again.',
                onDismiss: () => setState(() {
                  _error = null;
                  _errorFix = null;
                }),
              ),
            ],
            BkSpace.gapSm,
          ],
        ),
      ),
      if (_confetti) const Positioned.fill(child: IgnorePointer(child: _Confetti())),
    ]);
  }
}

/// Keeps the ticker field upper-case as it is typed, so what the user sees is
/// what gets launched (the launch already upper-cases it).
class UpperCaseFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
          TextEditingValue oldValue, TextEditingValue newValue) =>
      TextEditingValue(
        text: newValue.text.toUpperCase(),
        selection: newValue.selection,
        composing: TextRange.empty,
      );
}

/* ============================== EYE CANDY ============================== */

class _SparkPainter extends CustomPainter {
  _SparkPainter(this.points, this.color);
  final List<double> points;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    final lo = points.reduce(math.min), hi = points.reduce(math.max);
    final span = (hi - lo) == 0 ? 1.0 : (hi - lo);
    final path = Path();
    for (var i = 0; i < points.length; i++) {
      final x = i / (points.length - 1) * size.width;
      final y = size.height - ((points[i] - lo) / span) * (size.height - 6) - 3;
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    final fill = Path.from(path)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.25), color.withValues(alpha: 0.0)],
          ).createShader(Offset.zero & size));
    canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..strokeWidth = 2
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round);
    final lastY =
        size.height - ((points.last - lo) / span) * (size.height - 6) - 3;
    canvas.drawCircle(Offset(size.width, lastY), 3.2, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_SparkPainter old) =>
      old.points.length != points.length || old.color != color;
}

/// Lightweight confetti burst — no packages, respects reduced motion.
class _Confetti extends StatefulWidget {
  const _Confetti();
  @override
  State<_Confetti> createState() => _ConfettiState();
}

class _ConfettiState extends State<_Confetti> with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  late final List<_Particle> _parts;

  @override
  void initState() {
    super.initState();
    final rnd = math.Random();
    _parts = List.generate(60, (_) => _Particle(rnd));
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))
      ..forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (bkReducedMotion(context)) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: _c,
      builder: (_, __) => CustomPaint(
        size: Size.infinite,
        painter: _ConfettiPainter(_parts, _c.value),
      ),
    );
  }
}

class _Particle {
  _Particle(math.Random r)
      : x = r.nextDouble(),
        vx = (r.nextDouble() - 0.5) * 0.6,
        vy = 0.5 + r.nextDouble() * 1.1,
        size = 4 + r.nextDouble() * 5,
        spin = r.nextDouble() * 6.3,
        color = [Bk.brand, Bk.brandAlt, Bk.statusGood, Bk.statusWarn][r.nextInt(4)];
  final double x, vx, vy, size, spin;
  final Color color;
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter(this.parts, this.t);
  final List<_Particle> parts;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    for (final p in parts) {
      final px = (p.x + p.vx * t) * size.width;
      final py = (-0.05 + p.vy * t * t) * size.height;
      if (py > size.height) continue;
      final paint = Paint()..color = p.color.withValues(alpha: (1 - t).clamp(0.0, 1.0));
      canvas.save();
      canvas.translate(px, py);
      canvas.rotate(p.spin + t * 6);
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              Rect.fromCenter(center: Offset.zero, width: p.size, height: p.size * 0.6),
              const Radius.circular(1.5)),
          paint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) => old.t != t;
}
