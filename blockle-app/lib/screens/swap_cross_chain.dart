// swap_cross_chain.dart — the cross-chain atomic-swap surface.
//
// This is DISTINCT from the same-chain AMM swap (swap.dart), the treasury
// Liquidity screen, and the MoonPay swap. It drives the non-custodial HTLC relay
// (and, for chains without an HTLC, a separate escrow service). Until the relay +
// HTLC contracts are deployed it is fail-closed and shows a "preview" state — it
// can never move funds before then.
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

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
          if (!swap.available)
            const BkNotice(
              tone: BkTone.info,
              icon: Icons.hourglass_empty_rounded,
              message:
                  'Cross-chain swaps are in PREVIEW. The Blockle relayer isn’t live '
                  'yet, so swaps can’t run — this screen can’t move funds. It lights '
                  'up automatically once the relayer wallets are funded and online.',
            ),
          BkSpace.gapLg,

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
                BkField(label: 'Amount', controller: _amount, keyboardType: TextInputType.number),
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
            label: swap.available ? 'Review swap' : 'Preview — not yet available',
            expand: true,
            onPressed: swap.available
                ? () => _notYet(context)
                : null,
          ),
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

  void _notYet(BuildContext context) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text('Cross-chain swaps are not enabled on this wallet yet.'),
    ));
  }
}
