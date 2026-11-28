// receive.dart — the "pay me" surface. One job: hand someone your BLOCK
// address, in a form they can scan OR read back to you character by character.
//
// Presentation only: the address comes from the wallet store exactly as it is
// stored, and the QR encodes that same string. Nothing here derives a value,
// and no fiat figure is shown (BLOCK never shows one).

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

class ReceiveScreen extends StatelessWidget {
  const ReceiveScreen({super.key});

  void _copy(BuildContext context, String addr) {
    Clipboard.setData(ClipboardData(text: addr));
    bkSnack(
      context,
      'Address copied',
      tone: BkTone.good,
      fix: 'Paste it into the wallet or app that is paying you.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final addr = context.read<AppState>().store.address ?? '';
    final hasAddr = addr.isNotEmpty;

    return BkScaffold(
      title: 'Receive',
      subtitle: 'Share this address to be paid in BLOCK or any BLOCK-20 token.',
      actions: [
        if (hasAddr)
          BkIconButton(
            icon: Icons.copy_rounded,
            tooltip: 'Copy address',
            onPressed: () => _copy(context, addr),
          ),
      ],
      footer: hasAddr
          ? BkButton.primary(
              label: 'Copy address',
              icon: Icons.copy_rounded,
              onPressed: () => _copy(context, addr),
            )
          : null,
      scrollable: true,
      child: hasAddr
          ? _Address(addr: addr)
          : BkEmptyState(
              icon: Icons.account_balance_wallet_outlined,
              headline: 'No address yet',
              body: 'Your wallet has no BLOCK address on this device yet. '
                  'Create or restore a wallet first, then come back here.',
              actionLabel: 'Go back',
              onAction: () => Navigator.of(context).maybePop(),
            ),
    );
  }
}

class _Address extends StatelessWidget {
  const _Address({required this.addr});

  final String addr;

  @override
  Widget build(BuildContext context) {
    // The QR has to sit on white to stay scannable under any theme — that is a
    // scanner requirement, not a palette choice.
    final width = MediaQuery.sizeOf(context).width;
    final side =
        (width - (BkSpace.page * 2) - (BkSpace.lg * 2)).clamp(160.0, 272.0);

    final head = addr.length > 10 ? addr.substring(0, 10) : addr;
    final tail = addr.length > 16 ? addr.substring(addr.length - 6) : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Container(
            padding: const EdgeInsets.all(BkSpace.lg),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BkRadius.brXl,
              border: Border.all(color: Bk.borderHair),
            ),
            child: QrImageView(
              data: addr,
              version: QrVersions.auto,
              size: side,
              backgroundColor: Colors.white,
              semanticsLabel: 'QR code for your BLOCK address',
            ),
          ),
        ),
        BkSpace.gapXl,
        BkCard(
          tone: BkCardTone.sunken,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Expanded(
                    child: Text('Your BLOCK address', style: BkType.labelSm),
                  ),
                  BkSpace.hSm,
                  BkBadge(label: 'Blockle network', iconName: 'block'),
                ],
              ),
              BkSpace.gapSm,
              SelectableText(addr, style: BkType.mono),
              if (tail.isNotEmpty) ...[
                BkSpace.gapMd,
                const BkDivider(),
                BkSpace.gapMd,
                const Text('Read the ends back to whoever is paying you',
                    style: BkType.caption),
                BkSpace.gapXs,
                Row(
                  children: [
                    Expanded(
                      child: BkKeyValue(
                          label: 'Starts', text: head, mono: true),
                    ),
                    BkSpace.hMd,
                    Expanded(
                      child:
                          BkKeyValue(label: 'Ends', text: tail, mono: true),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        BkSpace.gapLg,
        const BkNotice(
          tone: BkTone.warn,
          iconName: 'warning',
          message:
              'Only BLOCK and BLOCK-20 tokens can arrive here. Coins sent from '
              'another network are lost and cannot be recovered.',
        ),
      ],
    );
  }
}
