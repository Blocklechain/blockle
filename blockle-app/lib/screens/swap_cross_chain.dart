// swap_cross_chain.dart — the cross-chain swap surface: a P2P ORDER BOOK.
//
// DISTINCT from the same-chain AMM swap (swap.dart), the treasury Liquidity
// screen, and the MoonPay swap. Model = wait-for-counterparty: a MAKER posts an
// order (deposits what they give) and sets the rate + a timer (1h–7d); TAKERS
// browse and fill it, fully or partially. The relayer escrows deposits and pays
// both sides out (minus a 0.40% fee, taken only on a successful fill); on expiry
// the unfilled remainder is refunded to the maker (minus gas). Hot wallets hold
// no float — every swap is funded by its own two deposits.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../multichain/chains/chain_adapter.dart' show formatUnits;
import '../multichain/swap/escrow_client.dart' show OrderBookEntry, OrderDeposit, FillDeposit;
import '../state/multichain_controller.dart';
import '../state/swap_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

class SwapCrossChainScreen extends StatefulWidget {
  const SwapCrossChainScreen({super.key});
  @override
  State<SwapCrossChainScreen> createState() => _SwapCrossChainScreenState();
}

class _SwapCrossChainScreenState extends State<SwapCrossChainScreen> {
  String? _from;
  String? _to;
  final _give = TextEditingController(); // maker: amount of `from` you give
  final _want = TextEditingController(); // maker: amount of `to` you want
  int _expiryHours = 24; // order timer, 1..168 (1h..7d)
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // 1 Hz tick so the countdown timers stay live.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Learn which chains the relayer can actually settle on, so the pair
      // pickers only offer fundable chains (the rest are fail-closed server-side).
      context.read<SwapController>().loadLiveChains();
      _reloadBook();
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _give.dispose();
    _want.dispose();
    super.dispose();
  }

  void _reloadBook() {
    if (_from == null || _to == null || _from == _to) return;
    final mc = context.read<MultichainController>();
    final fromA = mc.registry.adapters[_from!]?.native;
    final toA = mc.registry.adapters[_to!]?.native;
    if (fromA == null || toA == null) return;
    context.read<SwapController>().loadBookFor(_from!, fromA.symbol, _to!, toA.symbol);
  }

  @override
  Widget build(BuildContext context) {
    final mc = context.watch<MultichainController>();
    final swap = context.watch<SwapController>();
    // Only offer chains the relayer can settle on (both legs need a live signer).
    // Until GET /chains has loaded, liveChains is empty → show all (don't block).
    final allChains = mc.ready ? mc.displayChains() : const <String>[];
    final chains = swap.liveChains.isEmpty
        ? allChains
        : allChains.where((c) => swap.liveChains.contains(c)).toList();
    // The Blockle-family / native coins the relayer can't settle yet, so they are
    // (correctly, fail-closed) absent from the pair pickers. Surface WHERE to move
    // them today instead of leaving a silent gap: BLOCK has the in-wallet AMM,
    // KAS/ZKAS have native Send. Only shown once the live set has actually loaded.
    final excludedNative = swap.liveChains.isEmpty
        ? const <String>[]
        : ['block', 'kaspa', 'zkas']
            .where((c) => allChains.contains(c) && !swap.liveChains.contains(c))
            .toList();
    // Drop a previously-chosen chain that isn't fundable (e.g. default picked
    // before the live set loaded), so the dropdown value is always valid.
    if (_from != null && chains.isNotEmpty && !chains.contains(_from)) _from = null;
    if (_to != null && chains.isNotEmpty && !chains.contains(_to)) _to = null;
    _from ??= chains.isNotEmpty ? chains.first : null;
    _to ??= chains.length > 1 ? chains.firstWhere((c) => c != _from, orElse: () => chains.first) : null;
    final fromA = _from == null ? null : mc.registry.adapters[_from!]?.native;
    final toA = _to == null ? null : mc.registry.adapters[_to!]?.native;

    return BkScaffold(
      title: 'Cross-chain swap',
      subtitle: 'Peer-to-peer order book — swap with another user, no middle coin.',
      child: ListView(
        padding: const EdgeInsets.all(BkSpace.lg),
        children: [
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(child: Text('Swap pair', style: BkType.labelSm)),
                    BkButton.ghost(label: 'Browse all', onPressed: () => _browseAll(context, mc)),
                  ],
                ),
                const Text('From', style: BkType.labelSm),
                _chainDropdown(chains, _from, (v) => setState(() {
                      _from = v;
                      _reloadBook();
                    })),
                BkSpace.gapSm,
                const Icon(Icons.arrow_downward_rounded, color: Bk.textSecondary),
                BkSpace.gapSm,
                const Text('To', style: BkType.labelSm),
                _chainDropdown(chains, _to, (v) => setState(() {
                      _to = v;
                      _reloadBook();
                    })),
                if (swap.liveChains.isNotEmpty) ...[
                  BkSpace.gapSm,
                  Text(
                    'Showing the ${swap.liveChains.length} chains the relayer can '
                    'settle right now. More are being added.',
                    style: BkType.caption,
                  ),
                ],
              ],
            ),
          ),
          if (excludedNative.isNotEmpty) ...[
            BkSpace.gapMd,
            BkNotice(
              tone: BkTone.info,
              icon: Icons.info_outline_rounded,
              message: _excludedNativeMessage(excludedNative),
            ),
          ],
          BkSpace.gapMd,

          const BkNotice(
            tone: BkTone.info,
            icon: Icons.swap_horiz_rounded,
            message:
                'Peer-to-peer: you swap with another user. A Blockle relayer escrows '
                'both deposits and pays both out; if no one fills your order before '
                'its timer runs out, your deposit is refunded (minus network gas). '
                'The 0.40% fee is only charged on a completed swap.',
          ),
          BkSpace.gapLg,

          // ---- order book for this pair ----
          BkSectionHeader(
            title: (_from == null || _to == null)
                ? 'Open orders'
                : 'Open orders · ${_from!.toUpperCase()} → ${_to!.toUpperCase()}',
            padding: EdgeInsets.zero,
          ),
          BkSpace.gapMd,
          if (swap.bookLoading)
            const Padding(padding: EdgeInsets.all(BkSpace.lg), child: Center(child: CircularProgressIndicator()))
          else if (swap.bookError != null)
            BkNotice(tone: BkTone.info, icon: Icons.info_outline_rounded, message: swap.bookError!)
          else if (_from == _to)
            const BkCard(tone: BkCardTone.sunken, child: Text('Pick two different chains.', style: BkType.bodySm))
          else if (swap.book.isEmpty)
            const BkCard(
              tone: BkCardTone.sunken,
              child: BkEmptyState(
                compact: true,
                icon: Icons.inbox_outlined,
                headline: 'No open orders for this pair',
                body: 'Be the first — post an order below and it will show here for '
                    'other users to fill.',
              ),
            )
          else
            BkTileGroup(children: [for (final o in swap.book) _orderTile(context, o, mc)]),

          BkSpace.gapXl,

          // ---- post your own order (maker) ----
          const BkSectionHeader(title: 'Post an order', padding: EdgeInsets.zero),
          BkSpace.gapMd,
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BkField(
                  label: 'You give (${fromA?.symbol ?? _from?.toUpperCase() ?? ''})',
                  controller: _give,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (_) => setState(() {}),
                ),
                BkSpace.gapMd,
                BkField(
                  label: 'You want (${toA?.symbol ?? _to?.toUpperCase() ?? ''})',
                  controller: _want,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (_) => setState(() {}),
                ),
                BkSpace.gapMd,
                Text('Order expires in ${_expiryLabel(_expiryHours)}', style: BkType.labelSm),
                Slider(
                  value: _expiryHours.toDouble(),
                  min: 1,
                  max: 168,
                  divisions: 167,
                  label: _expiryLabel(_expiryHours),
                  onChanged: (v) => setState(() => _expiryHours = v.round()),
                ),
                const Text('Unfilled orders refund automatically when the timer ends.',
                    style: BkType.caption),
                BkSpace.gapMd,
                BkButton.primary(
                  label: swap.requesting ? 'Posting…' : 'Post order',
                  expand: true,
                  loading: swap.requesting,
                  onPressed: (swap.requesting || !_canPost(fromA, toA)) ? null : () => _postOrder(context, mc),
                ),
                if (!swap.requesting && !_canPost(fromA, toA)) ...[
                  BkSpace.gapSm,
                  Text(_postBlockReason(), style: BkType.caption),
                ],
              ],
            ),
          ),

          if (swap.requestError != null) ...[
            BkSpace.gapMd,
            BkNotice(tone: BkTone.warn, icon: Icons.error_outline_rounded, message: swap.requestError!),
          ],
          if (swap.postedOrder != null) ...[
            BkSpace.gapMd,
            _makerDepositCard(context, swap.postedOrder!, mc),
          ],
          if (swap.openedFill != null) ...[
            BkSpace.gapMd,
            _takerDepositCard(context, swap.openedFill!, mc),
          ],
        ],
      ),
    );
  }

  // ---- order book tile + fill flow ----
  Widget _orderTile(BuildContext context, OrderBookEntry o, MultichainController mc) {
    final giveA = mc.registry.adapters[o.giveChain]?.native;
    final remaining = giveA != null ? formatUnits(o.giveRemaining, giveA.decimals) : o.giveRemaining;
    final wantForRemaining = _wantFor(o.giveRemaining, o.giveTotal, o.wantTotal);
    final wantA = mc.registry.adapters[o.wantChain]?.native;
    final wantFmt = wantA != null ? formatUnits(wantForRemaining, wantA.decimals) : wantForRemaining;
    return BkTile(
      title: '$remaining ${o.giveAsset}  for  $wantFmt ${o.wantAsset}',
      subtitle: '1 ${o.giveAsset} ≈ ${_rate(o)} ${o.wantAsset} · ${_fmtTimer(o.liveSecsLeft)} left',
      trailing: BkButton.secondary(label: 'Fill', onPressed: () => _fillSheet(context, o, mc)),
    );
  }

  Future<void> _fillSheet(BuildContext context, OrderBookEntry o, MultichainController mc) async {
    final giveA = mc.registry.adapters[o.giveChain]?.native; // what the taker receives
    final wantA = mc.registry.adapters[o.wantChain]?.native; // what the taker deposits
    if (giveA == null || wantA == null) return;
    final ctrl = context.read<SwapController>(); // capture before the async gap
    final amount = TextEditingController();
    final maxRecv = formatUnits(o.giveRemaining, giveA.decimals);
    final ok = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Bk.bgRaised,
      isScrollControlled: true,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          left: BkSpace.lg,
          right: BkSpace.lg,
          top: BkSpace.lg,
          bottom: MediaQuery.of(sheetCtx).viewInsets.bottom + BkSpace.lg,
        ),
        child: StatefulBuilder(
          builder: (sheetCtx, setSheet) {
            final recv = _parseBase(amount.text, giveA.decimals);
            final depositBase = (recv == null || recv == BigInt.zero)
                ? '0'
                : _wantFor(recv.toString(), o.giveTotal, o.wantTotal);
            final depositFmt = formatUnits(depositBase, wantA.decimals);
            final valid = recv != null && recv > BigInt.zero && recv <= BigInt.parse(o.giveRemaining);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Fill order', style: BkType.titleSm),
                BkSpace.gapSm,
                Text('Up to $maxRecv ${o.giveAsset} available (partial fills OK).', style: BkType.bodySm),
                BkSpace.gapMd,
                BkField(
                  label: 'You receive (${o.giveAsset})',
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  autofocus: true,
                  onChanged: (_) => setSheet(() {}),
                ),
                BkSpace.gapSm,
                Text('You deposit ≈ $depositFmt ${o.wantAsset}', style: BkType.body),
                BkSpace.gapLg,
                BkButton.primary(
                  label: 'Continue',
                  expand: true,
                  onPressed: valid ? () => Navigator.of(sheetCtx).pop(true) : null,
                ),
                if (!valid) ...[
                  BkSpace.gapSm,
                  Text('Enter an amount up to $maxRecv ${o.giveAsset}.', style: BkType.caption),
                ],
              ],
            );
          },
        ),
      ),
    );
    final recv = _parseBase(amount.text, giveA.decimals);
    amount.dispose();
    if (ok == true && recv != null && recv > BigInt.zero) {
      await ctrl.takeOrder(order: o, giveAmount: recv.toString());
    }
  }

  // ---- browse all ----
  Future<void> _browseAll(BuildContext context, MultichainController mc) async {
    final swap = context.read<SwapController>();
    swap.loadAllOrders();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Bk.bgRaised,
      isScrollControlled: true,
      builder: (sheetCtx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        builder: (sheetCtx, scroll) => Consumer<SwapController>(
          builder: (sheetCtx, s, __) => Column(
            children: [
              const Padding(padding: EdgeInsets.all(BkSpace.lg), child: Text('All active swaps', style: BkType.titleSm)),
              Expanded(
                child: s.allLoading
                    ? const Center(child: CircularProgressIndicator())
                    : s.allOrders.isEmpty
                        ? const Center(child: Text('No active swaps right now.', style: BkType.bodySm))
                        : ListView(
                            controller: scroll,
                            padding: const EdgeInsets.all(BkSpace.lg),
                            children: [for (final o in s.allOrders) _orderTile(sheetCtx, o, mc)],
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---- deposit instruction cards ----
  Widget _makerDepositCard(BuildContext context, OrderDeposit d, MultichainController mc) {
    final giveA = _from == null ? null : mc.registry.adapters[_from!]?.native;
    final amt = giveA != null ? formatUnits(d.giveAmount, giveA.decimals) : d.giveAmount;
    return _depositCard(
      context,
      title: 'Order posted — fund it to go live',
      instruction: 'Send exactly $amt ${giveA?.symbol ?? ''} to:',
      address: d.depositAddress,
      memo: d.memo,
      chain: _from!,
      amountBase: d.giveAmount,
      isOrder: true,
      id: d.orderId,
      footer: 'Once your deposit confirms, your order appears in the book for other '
          'users to fill. Unfilled by ${_fmtClock(d.expiryUnix)} → refunded (minus gas).',
    );
  }

  Widget _takerDepositCard(BuildContext context, FillDeposit d, MultichainController mc) {
    final depA = mc.registry.adapters[_from!]?.native;
    final amt = depA != null ? formatUnits(d.depositAmount, depA.decimals) : d.depositAmount;
    return _depositCard(
      context,
      title: 'Fill opened — send your deposit',
      instruction: 'Send exactly $amt ${d.depositAsset} to:',
      address: d.depositAddress,
      memo: d.memo,
      chain: _from!,
      amountBase: d.depositAmount,
      isOrder: false,
      id: d.fillId,
      footer: 'As soon as your deposit confirms, the relayer pays you and the maker. '
          'Not sent by ${_fmtClock(d.expiryUnix)} → the order is released and nothing is charged.',
    );
  }

  Widget _depositCard(BuildContext context,
      {required String title,
      required String instruction,
      required String address,
      String? memo,
      required String chain,
      required String amountBase,
      required bool isOrder,
      required String id,
      required String footer}) {
    final swap = context.watch<SwapController>();
    final sent = swap.depositTxid != null;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: BkType.titleSm),
          BkSpace.gapSm,
          Text(instruction, style: BkType.bodySm),
          BkSpace.gapXs,
          SelectableText(address, style: BkType.mono),
          if (memo != null) ...[
            BkSpace.gapXs,
            Text('Memo / tag: $memo', style: BkType.bodySm),
          ],
          BkSpace.gapMd,
          // Send the deposit straight from this wallet so the app can report the
          // txid (lets EVM & other no-indexer chains settle on plain RPC).
          if (sent)
            const BkNotice(
              tone: BkTone.good,
              icon: Icons.check_circle_outline_rounded,
              message: 'Deposit broadcast. The relayer will confirm it on-chain and settle.',
            )
          else
            BkButton.primary(
              label: swap.depositSending ? 'Sending…' : 'Send deposit from my wallet',
              expand: true,
              loading: swap.depositSending,
              onPressed: swap.depositSending
                  ? null
                  : () => context.read<SwapController>().sendDepositAndReport(
                        chain: chain,
                        amountBaseUnits: amountBase,
                        toAddress: address,
                        isOrder: isOrder,
                        id: id,
                      ),
            ),
          if (swap.depositError != null) ...[
            BkSpace.gapSm,
            Text(swap.depositError!, style: BkType.caption),
          ],
          BkSpace.gapMd,
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Copy address',
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: address));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Deposit address copied')),
                    );
                  },
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: BkButton.ghost(
                  label: 'Done',
                  onPressed: () {
                    context.read<SwapController>().clearInstruction();
                    _reloadBook();
                  },
                ),
              ),
            ],
          ),
          BkSpace.gapSm,
          Text(footer, style: BkType.caption),
        ],
      ),
    );
  }

  Widget _chainDropdown(List<String> chains, String? value, ValueChanged<String?> onChanged) {
    return DropdownButton<String>(
      value: value,
      isExpanded: true,
      dropdownColor: Bk.bgRaised2,
      items: [
        for (final c in chains) DropdownMenuItem(value: c, child: Text(c.toUpperCase(), style: BkType.body)),
      ],
      onChanged: onChanged,
    );
  }

  bool _canPost(dynamic fromA, dynamic toA) {
    if (_from == null || _to == null || _from == _to || fromA == null || toA == null) return false;
    final g = _parseBase(_give.text, fromA.decimals);
    final w = _parseBase(_want.text, toA.decimals);
    return g != null && g > BigInt.zero && w != null && w > BigInt.zero;
  }

  String _postBlockReason() {
    if (_from == null || _to == null) return 'Pick the two chains.';
    if (_from == _to) return 'Choose two different chains.';
    return 'Enter how much you give and how much you want.';
  }

  Future<void> _postOrder(BuildContext context, MultichainController mc) async {
    final fromA = mc.registry.adapters[_from!]?.native;
    final toA = mc.registry.adapters[_to!]?.native;
    if (fromA == null || toA == null) return;
    final g = _parseBase(_give.text, fromA.decimals);
    final w = _parseBase(_want.text, toA.decimals);
    if (g == null || w == null) return;
    await context.read<SwapController>().postOrder(
          fromChain: _from!,
          fromAsset: fromA.symbol,
          giveAmount: g.toString(),
          toChain: _to!,
          toAsset: toA.symbol,
          wantAmount: w.toString(),
          expirySec: _expiryHours * 3600,
        );
  }

  // ---- helpers ----
  /// want for a give slice at the order's rate, rounded UP (matches the server).
  String _wantFor(String giveSlice, String giveTotal, String wantTotal) {
    final g = BigInt.parse(giveSlice);
    final gt = BigInt.parse(giveTotal);
    final wt = BigInt.parse(wantTotal);
    if (gt == BigInt.zero) return '0';
    return ((g * wt + gt - BigInt.one) ~/ gt).toString();
  }

  String _rate(OrderBookEntry o) {
    final gt = double.tryParse(o.giveTotal) ?? 0;
    final wt = double.tryParse(o.wantTotal) ?? 0;
    if (gt == 0) return '—';
    final r = wt / gt;
    return r >= 1 ? r.toStringAsFixed(4) : r.toStringAsFixed(8);
  }

  /// Human decimal → base units (BigInt), clamped to [decimals]. Null if invalid.
  BigInt? _parseBase(String human, int decimals) {
    final t = human.trim();
    if (!RegExp(r'^\d+(\.\d+)?$').hasMatch(t)) return null;
    final parts = t.split('.');
    var frac = parts.length > 1 ? parts[1] : '';
    if (frac.length > decimals) frac = frac.substring(0, decimals);
    frac = frac.padRight(decimals, '0');
    final s = (parts[0] + frac).replaceFirst(RegExp(r'^0+(?=\d)'), '');
    return BigInt.tryParse(s.isEmpty ? '0' : s);
  }

  /// Why BLOCK/KAS/ZKAS aren't in the pair pickers, and where to move them now.
  /// The cross-chain relayer has no signer for these yet, so they're fail-closed
  /// out of the order book rather than handed a dead-end deposit address.
  String _excludedNativeMessage(List<String> excluded) {
    final hasBlock = excluded.contains('block');
    final others = excluded.where((c) => c != 'block').map((c) => c.toUpperCase()).toList();
    final parts = <String>[];
    if (hasBlock) {
      parts.add('BLOCK isn’t on the cross-chain relayer yet — swap it in-wallet '
          'against the native AMM (Swap → BLOCK market).');
    }
    if (others.isNotEmpty) {
      final list = others.join(' and ');
      parts.add('$list can’t be cross-chain swapped yet — use Send to move '
          '${others.length > 1 ? 'them' : 'it'} natively for now.');
    }
    return parts.join(' ');
  }

  String _expiryLabel(int hours) {
    if (hours < 24) return '${hours}h';
    final d = hours ~/ 24;
    final h = hours % 24;
    return h == 0 ? '${d}d' : '${d}d ${h}h';
  }

  String _fmtTimer(int secs) {
    if (secs <= 0) return 'expired';
    final d = secs ~/ 86400;
    final h = (secs % 86400) ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    if (d > 0) return '${d}d ${h}h';
    if (h > 0) return '${h}h ${m}m';
    if (m > 0) return '${m}m ${s}s';
    return '${s}s';
  }

  String _fmtClock(int unix) {
    final t = DateTime.fromMillisecondsSinceEpoch(unix * 1000).toLocal();
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return '${t.month}/${t.day} $hh:$mm';
  }
}
