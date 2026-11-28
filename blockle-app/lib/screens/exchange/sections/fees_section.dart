// screens/exchange/sections/fees_section.dart — what the venue charges,
// published rather than estimated.
//
// FLAT AND SYMMETRIC: maker and taker are both 20bps, with no tiers and no
// maker rebate. So there is no VIP ladder to build here, and — more
// importantly — nothing on this screen may imply that providing liquidity is
// cheaper than taking it. It is not, and the maker-ladder screen's break-even
// warning depends on this being stated plainly in both places.
//
// THE WITHDRAWAL SCHEDULE IS PUBLISHED FOR A REASON. A venue that will not say
// what a withdrawal costs until you are mid-withdrawal is not being straight
// with anyone. Two columns people miss, and that are therefore labelled in
// plain words rather than in venue jargon: the asset the NETWORK FEE is paid in
// — an ERC-20 USDT transfer costs ETH, which is why a USDT chain can be shut
// while the USDT balance is untouched — and the minimum, which exists because
// below it the fee would be most of the withdrawal.
//
// NO HOVER ON A PHONE. The web hangs each row's note on a `title` tooltip,
// which a thumb cannot reach. Here the note is a full-width line under the row.

import 'package:flutter/material.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../../../widgets/chain_icon.dart';
import '../coin_names.dart';
import '../exchange_ui.dart';
import 'panel_kit.dart';
import 'pending_sections.dart';

class FeesSection extends StatelessWidget {
  const FeesSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExBody(children: [
      const ExPaneTitle(
        title: 'Fees',
        note: 'Published, not estimated. The exact figure is always shown '
            'before you confirm anything.',
      ),
      ExAsyncPanel<ExchangeFees>(
        what: 'the trading fees',
        load: c.client.fees,
        builder: (context, f, reload) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Expanded(
                child: _FeeTile(
                  label: 'Maker',
                  value: f.makerPct,
                  hint: 'You rest an order',
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: _FeeTile(
                  label: 'Taker',
                  value: f.takerPct,
                  hint: 'You hit an order',
                ),
              ),
            ]),
            BkSpace.gapMd,
            if (f.note.isNotEmpty) ...[
              BkNotice(
                tone: BkTone.neutral,
                icon: Icons.receipt_long_outlined,
                message: f.note,
              ),
              BkSpace.gapMd,
            ],
            BkNotice(
              tone: BkTone.info,
              icon: Icons.info_outline_rounded,
              message: 'A maker pays the SAME ${f.makerPct} as a taker — there '
                  'is no rebate for resting an order. That is why a maker '
                  'ladder only breaks even at ${f.breakEvenBps} bps of spread, '
                  'and loses money on every round trip inside it.',
            ),
          ],
        ),
      ),
      BkSpace.gapXl,
      const BkSectionHeader(
        title: 'Withdrawal fees',
        subtitle: 'The fee is withheld from the amount — you receive the '
            'amount minus the fee.',
        padding: EdgeInsets.only(bottom: BkSpace.md),
      ),
      ExAsyncPanel<({List<WithdrawalFee> fees, String note})>(
        what: 'the withdrawal fee schedule',
        load: c.client.withdrawalFeeSchedule,
        builder: (context, v, reload) {
          final rows = [...v.fees]..sort((a, b) {
              final byAsset = a.asset.compareTo(b.asset);
              return byAsset != 0
                  ? byAsset
                  : (a.network ?? '').compareTo(b.network ?? '');
            });
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExRows(
                emptyHeadline: 'No schedule published yet',
                emptyBody: 'The venue has not published its per-chain '
                    'withdrawal fees. Every withdrawal still quotes its own '
                    'fee before you confirm it.',
                emptyIconName: 'scales',
                rows: [
                  for (final f in rows)
                    ExRow(
                      leading: ChainIcon(f.asset, symbol: f.asset, radius: 13),
                      title: f.asset,
                      subtitle: f.network == null
                          ? '${coinName(f.asset)} · native chain'
                          : '${coinName(f.asset)} · ${networkLabel(f.network!)}',
                      // Unavailable rows are RECESSED, not dropped: a missing
                      // row reads as "this chain does not exist", which is a
                      // different and wrong answer.
                      closed: !f.available,
                      fields: [
                        (
                          'Fee',
                          BkAmount(
                              amount: figStr(f.fee),
                              symbol: f.asset,
                              alignEnd: true),
                        ),
                        (
                          'Minimum',
                          BkAmount(
                              amount: figStr(f.minimum),
                              symbol: f.asset,
                              alignEnd: true),
                        ),
                        ('Network fee paid in', exText(f.gasAsset)),
                      ],
                      trailing: f.available
                          ? (f.plusBps == null
                              ? const BkBadge(label: 'Flat')
                              : BkBadge(
                                  label: '+${f.plusBps} bps',
                                  tone: BkTone.warn))
                          : const BkBadge(
                              label: 'Closed', tone: BkTone.bad),
                      footer: f.note == null ? null : exNote(f.note!),
                    ),
                ],
              ),
              if (v.note.isNotEmpty) ...[
                BkSpace.gapMd,
                BkNotice(
                  tone: BkTone.neutral,
                  icon: Icons.receipt_long_outlined,
                  message: v.note,
                ),
              ],
            ],
          );
        },
      ),
    ]);
  }
}

class _FeeTile extends StatelessWidget {
  const _FeeTile({required this.label, required this.value, this.hint});
  final String label;
  final String value;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return BkCard(
      tone: BkCardTone.nested,
      padding: const EdgeInsets.all(BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: BkType.labelSm),
          const SizedBox(height: BkSpace.xs),
          Text(fig(value), style: BkType.amountTitle),
          if ((hint ?? '').isNotEmpty) ...[
            const SizedBox(height: BkSpace.xs),
            Text(hint!, style: BkType.caption),
          ],
          const SizedBox(height: BkSpace.xxs),
          const Text('taken from what you receive', style: BkType.caption),
        ],
      ),
    );
  }
}
