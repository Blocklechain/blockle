// screens/exchange/sections/balance_section.dart — what the VENUE holds for you.
//
// THE TWO-POTS EXPLAINER LIVES HERE, and that is the single clearest win from
// the rail. It used to sit at the top of the tab's one scrolling column, so
// every visit — including every order placement — paid for it. It is an
// explanation of THIS screen, so this is where it belongs.
//
// RESERVED IS SHOWN BESIDE AVAILABLE because "available" alone cannot explain
// why a visible balance will not place an order, and a customer who thinks
// their money has gone missing is a support ticket at best. It is shown as its
// OWN LABELLED LINE and only when there is something reserved — a row that said
// "reserved —" was one more figure to read on every asset that had none.
//
// NO PORTFOLIO TOTAL, AND NO FIAT. There is no BLOCK/USD oracle and BLOCK
// amounts are never priced in fiat, so a single headline figure across these
// assets would have to be invented. Each asset carries its own labelled amount
// instead.

import 'package:flutter/material.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../../../widgets/chain_icon.dart';
import '../coin_names.dart';
import '../exchange_ui.dart';
import 'deposit_section.dart';
import 'pending_sections.dart';

class BalanceSection extends StatelessWidget {
  const BalanceSection({
    super.key,
    required this.c,
    required this.onDeposit,
    required this.onWithdraw,
    required this.onTrade,
  });

  final ExchangeController c;
  final VoidCallback onDeposit;
  final VoidCallback onWithdraw;
  final void Function(String market) onTrade;

  @override
  Widget build(BuildContext context) {
    final loading =
        c.loadingAccount && c.balances.isEmpty && c.accountError == null;
    final held = c.balances.where((b) => _nz(b.total)).toList();

    // Held assets first, then the rest alphabetically: presentation order only,
    // so the coins you actually own are not below nine you do not.
    final rows = [...c.balances]..sort((a, b) {
        final ah = _nz(a.total) ? 0 : 1;
        final bh = _nz(b.total) ? 0 : 1;
        return ah != bh ? ah - bh : a.asset.compareTo(b.asset);
      });

    return ExBody(children: [
      ExPaneTitle(
        title: 'Exchange balance',
        note: c.balances.isEmpty
            ? 'Held by the venue for your Blockle account — not in your wallet.'
            : '${held.length} of ${c.balances.length} with a balance. Held by '
                'the venue for your Blockle account — not in your wallet.',
      ),

      // The two ways money moves, side by side, with the one that brings money
      // IN as the primary. Both are full-height controls within thumb reach.
      Row(children: [
        Expanded(
          child: BkButton.primary(
            label: 'Deposit',
            icon: Icons.call_received_rounded,
            onPressed: onDeposit,
          ),
        ),
        BkSpace.hSm,
        Expanded(
          child: BkButton.secondary(
            label: 'Withdraw',
            icon: Icons.call_made_rounded,
            onPressed: onWithdraw,
          ),
        ),
      ]),
      BkSpace.gapLg,

      // An error here NEVER renders as "you have nothing".
      if (c.accountError != null) ...[
        BkErrorBanner(
          message: "Couldn't read your balance",
          fix: 'This is a display problem — it says nothing about your funds. '
              'Try again, or pull down to refresh.',
          detail: c.accountError,
          onRetry: () async => c.loadAccount(),
        ),
        BkSpace.gapLg,
      ],

      if (loading)
        BkCard(
          tone: BkCardTone.nested,
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: BkSkeleton.tiles(count: 3),
        )
      else if (c.accountError == null && c.balances.isEmpty)
        BkEmptyState(
          headline: 'Nothing deposited yet',
          body: 'Coins you send from your wallet to an exchange deposit '
              'address appear here, usually within a few confirmations.',
          iconName: 'money-bag',
          icon: Icons.account_balance_wallet_outlined,
          actionLabel: 'Get a deposit address',
          onAction: onDeposit,
        )
      else
        for (final b in rows)
          Padding(
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
            child: _BalanceCard(b: b, c: c, onTrade: onTrade),
          ),

      BkSpace.gapXl,
      const BkSectionHeader(
        title: 'How this works',
        padding: EdgeInsets.only(bottom: BkSpace.sm),
      ),
      const ExExplainer(
        title: 'Reserved is committed to your resting orders',
        body: 'It is still yours — cancel the order and it comes straight '
            'back — but a new order cannot use it.',
      ),
      BkSpace.gapSm,
      const ExExplainer(
        title: 'Your wallet and your exchange balance are separate',
        body: 'The Wallet tab holds coins only you have the keys for. To trade '
            'a coin here, send it from your wallet to your exchange deposit '
            'address. Nothing is moved for you.',
      ),
    ]);
  }

  static bool _nz(String v) {
    final n = num.tryParse(v);
    return n != null && n > 0;
  }
}

class _BalanceCard extends StatelessWidget {
  const _BalanceCard({required this.b, required this.c, required this.onTrade});
  final ExchangeBalance b;
  final ExchangeController c;
  final void Function(String market) onTrade;

  @override
  Widget build(BuildContext context) {
    final reserved = num.tryParse(b.reserved) ?? 0;
    final market = _firstMarketFor(b.asset);

    return BkCard(
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.lg, vertical: BkSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ChainIcon(b.asset, symbol: b.asset, radius: 15),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(b.asset, style: BkType.titleSm),
                    const SizedBox(height: BkSpace.xxs),
                    Text(coinName(b.asset),
                        style: BkType.caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              BkSpace.hSm,
              Flexible(
                child: BkAmount(
                  amount: figStr(b.available),
                  symbol: b.asset,
                  label: 'Available',
                  alignEnd: true,
                ),
              ),
            ],
          ),

          // THE SECOND AND THIRD FIGURES, each with its own label. Reserved
          // appears only when there IS something reserved.
          BkKeyValue(label: 'Total held', value: exText(figStr(b.total))),
          if (reserved > 0)
            BkKeyValue(
              label: 'Reserved for open orders',
              hint: 'Still yours. Cancel the order to free it.',
              value: exText(figStr(b.reserved)),
            ),

          BkSpace.gapSm,
          // WRAP, NOT ROW. Two labelled controls plus the gap between them do
          // not fit the card's inner width on a narrow phone or at a large
          // text size — a Row clipped "Trade" off the right edge, which is a
          // control the user cannot reach. Wrapping puts it on its own line
          // instead, which is slower to read and never unreachable.
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              BkButton.secondary(
                label: 'Deposit',
                size: BkButtonSize.compact,
                expand: false,
                icon: Icons.call_received_rounded,
                onPressed: () => showDepositSheet(context, c, b.asset),
              ),
              if (market != null)
                BkButton.ghost(
                  label: 'Trade',
                  onPressed: () => onTrade(market),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// The first LISTED market for the asset, taken from the live market list
  /// rather than assembled as "<ASSET>-USDT" — the web's guess breaks the
  /// moment an asset is listed against something else, and the quote set is
  /// being expanded.
  String? _firstMarketFor(String asset) {
    // visibleMarkets, so a Trade link can never land on the market the
    // never-price-BLOCK-in-USD rule withholds from every other surface.
    for (final m in c.visibleMarkets) {
      if (m.base == asset || m.quote == asset) return m.id;
    }
    return null;
  }
}
