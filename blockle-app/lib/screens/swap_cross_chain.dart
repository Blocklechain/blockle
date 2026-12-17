// swap_cross_chain.dart — the cross-chain atomic-swap surface.
//
// This is DISTINCT from the same-chain AMM swap (swap.dart), the treasury
// Liquidity screen, and the MoonPay swap. It drives the non-custodial HTLC relay
// (and, for chains without an HTLC, a separate escrow service). Until the relay +
// HTLC contracts are deployed it is fail-closed and shows a "preview" state — it
// can never move funds before then.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../multichain/chains/chain_adapter.dart' show formatUnits;
import '../multichain/swap/escrow_client.dart' show InstantQuote;
import '../multichain/swap/swap_models.dart';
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
  final _amount = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = context.read<SwapController>();
      c.refreshAvailability();
      c.onResume();
    });
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mc = context.watch<MultichainController>();
    final swap = context.watch<SwapController>();
    final chains = mc.ready ? mc.displayChains() : const <String>[];
    _from ??= chains.isNotEmpty ? chains.first : null;
    _to ??= chains.length > 1 ? chains[1] : null;

    // Trust model for the selected route: trustless when BOTH legs do HTLC.
    return BkScaffold(
      title: 'Cross-chain swap',
      subtitle: 'Swap between chains through a Blockle relayer.',
      child: ListView(
        padding: const EdgeInsets.all(BkSpace.lg),
        children: [
          // ---- route ----
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('From', style: BkType.labelSm),
                _chainDropdown(chains, _from, (v) => setState(() => _from = v)),
                BkSpace.gapMd,
                const Icon(Icons.arrow_downward_rounded, color: Bk.textSecondary),
                BkSpace.gapMd,
                const Text('To', style: BkType.labelSm),
                _chainDropdown(chains, _to, (v) => setState(() => _to = v)),
                BkSpace.gapMd,
                BkField(
                  label: 'Amount',
                  controller: _amount,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  // Rebuild as the user types so "Get quote" enables/disables live
                  // (nothing else listens to this field — without it the button
                  // stays greyed out until another rebuild).
                  onChanged: (_) => setState(() {}),
                ),
              ],
            ),
          ),
          BkSpace.gapMd,

          // ---- trust badge (relayer/escrow model — custodial during the swap) ----
          const BkNotice(
            tone: BkTone.warn,
            icon: Icons.account_balance_wallet_outlined,
            message:
                'Relayer swap: a Blockle-run relayer wallet holds the funds between '
                'the two deposits and pays both out, refunding you if the other side '
                'doesn’t show. It is CUSTODIAL for the swap window — your funds are '
                'with the relayer until it completes.',
          ),
          BkSpace.gapLg,

          BkButton.primary(
            label: swap.requesting ? 'Getting quote…' : 'Get quote',
            expand: true,
            loading: swap.requesting,
            onPressed: (swap.requesting || !_canQuote(mc))
                ? null
                : () => _getQuote(context, mc),
          ),
          if (!swap.requesting && !_canQuote(mc)) ...[
            BkSpace.gapSm,
            Text(_quoteBlockReason(mc), style: BkType.caption),
          ],
          if (swap.requestError != null) ...[
            BkSpace.gapMd,
            BkNotice(
              tone: BkTone.info,
              icon: Icons.info_outline_rounded,
              message: swap.requestError!,
            ),
          ],
          if (swap.quote != null) ...[
            BkSpace.gapMd,
            _quoteCard(context, swap.quote!, mc),
          ],
          BkSpace.gapXl,

          // ---- in-flight swaps ----
          const BkSectionHeader(title: 'In progress', padding: EdgeInsets.zero),
          BkSpace.gapMd,
          if (swap.activeSwaps().isEmpty)
            const BkCard(
              tone: BkCardTone.sunken,
              child: BkEmptyState(
                compact: true,
                icon: Icons.swap_horiz_rounded,
                headline: 'No swaps in progress',
                body: 'A cross-chain swap you start will appear here with its status '
                    'and a guaranteed refund if it doesn’t complete.',
              ),
            )
          else
            BkTileGroup(children: [for (final s in swap.activeSwaps()) _swapTile(s)]),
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
        for (final c in chains)
          DropdownMenuItem(value: c, child: Text(c.toUpperCase(), style: BkType.body)),
      ],
      onChanged: onChanged,
    );
  }

  Widget _swapTile(SwapRecord s) => BkTile(
        title: '${s.ourLeg.asset.symbol} → ${s.theirLeg.asset.symbol}',
        subtitle: '${s.model == SwapModel.htlc ? 'Atomic' : 'Escrow'} · ${s.phase.name}',
      );

  bool _canQuote(MultichainController mc) {
    if (_from == null || _to == null || _from == _to) return false;
    final a = _amount.text.trim();
    return a.isNotEmpty && (double.tryParse(a) ?? 0) > 0;
  }

  /// Why "Get quote" is disabled, in plain language, so a greyed-out button never
  /// looks broken.
  String _quoteBlockReason(MultichainController mc) {
    if (_from == null || _to == null) return 'Pick the two chains to swap between.';
    if (_from == _to) return 'Choose two different chains.';
    final a = _amount.text.trim();
    if (a.isEmpty || (double.tryParse(a) ?? 0) <= 0) return 'Enter an amount to get a quote.';
    return '';
  }

  Future<void> _getQuote(BuildContext context, MultichainController mc) async {
    final fromA = mc.registry.adapters[_from!]?.native;
    final toA = mc.registry.adapters[_to!]?.native;
    if (fromA == null || toA == null) return;
    final base = _toBase(_amount.text.trim(), fromA.decimals);
    if (base == null) return;
    await context.read<SwapController>().requestQuote(
          fromChain: _from!,
          fromAsset: fromA.symbol,
          fromDecimals: fromA.decimals,
          toChain: _to!,
          toAsset: toA.symbol,
          toDecimals: toA.decimals,
          amountBaseUnits: base,
        );
  }

  /// Human amount → base units (string), clamped to the asset's decimals.
  String? _toBase(String human, int decimals) {
    if (!RegExp(r'^\d+(\.\d+)?$').hasMatch(human)) return null;
    final parts = human.split('.');
    var frac = parts.length > 1 ? parts[1] : '';
    if (frac.length > decimals) frac = frac.substring(0, decimals);
    frac = frac.padRight(decimals, '0');
    final s = (parts[0] + frac).replaceFirst(RegExp(r'^0+(?=\d)'), '');
    return s.isEmpty ? '0' : s;
  }

  Widget _quoteCard(BuildContext context, InstantQuote q, MultichainController mc) {
    final toA = mc.registry.adapters[q.receiveChain]?.native;
    final fromA = mc.registry.adapters[q.depositChain]?.native;
    final recv = toA != null ? formatUnits(q.quotedNet, toA.decimals) : q.quotedNet;
    final dep = fromA != null ? formatUnits(q.depositAmount, fromA.decimals) : q.depositAmount;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('You receive ≈ $recv ${q.receiveAsset}', style: BkType.titleSm),
          BkSpace.gapSm,
          Text('Send exactly $dep ${q.depositAsset} from your wallet to:', style: BkType.bodySm),
          BkSpace.gapXs,
          SelectableText(q.depositAddress, style: BkType.mono),
          if (q.memo != null) ...[
            BkSpace.gapXs,
            Text('Memo / tag: ${q.memo}', style: BkType.bodySm),
          ],
          BkSpace.gapMd,
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Copy address',
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: q.depositAddress));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Deposit address copied')),
                    );
                  },
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: BkButton.ghost(
                  label: 'New quote',
                  onPressed: () => context.read<SwapController>().clearQuote(),
                ),
              ),
            ],
          ),
          BkSpace.gapSm,
          Text(
            'The relayer detects your deposit on-chain and pays you automatically. '
            'If it doesn’t complete, you’re refunded to your ${q.depositChain} address. '
            'The 0.40% fee is only taken when the swap succeeds.',
            style: BkType.caption,
          ),
        ],
      ),
    );
  }
}
