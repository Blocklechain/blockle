// screens/exchange/sections/deposit_section.dart — where to send coins.
//
// THE ONLY BRIDGE between the two pots, and the user drives it: the app shows
// the address and they send to it from their wallet exactly as they would to
// any other venue. Nothing here moves anything.
//
// THE THREE THINGS THIS SCREEN OWES A PERSON ABOUT TO SEND REAL MONEY, and the
// reason the layout is shaped the way it is: the ASSET and the NETWORK are
// stated in words next to the address rather than implied by a dropdown two
// scrolls up; the ADDRESS is selectable, wrapped in full, and copied by the
// pane's one primary button; and a chain with no address shows the venue's
// REASON, so "closed until we can pay its network fee" never looks like a bug.
//
// THREE PANELS LIVE IN deposit_extras.dart, and the reason they are not here is
// that each is a whole screen's worth of rules: the whole-account "your deposit
// addresses" table, the per-chain picker enumerated from
// /v1/withdrawal-options honouring the native-chain convention, and "deposits
// in flight" with its N-of-M-confirmations detail.
//
// WHAT WILL NEVER BE ADDED: a faucet. It was deleted server-side (not gated)
// after an authenticated scanner minted 1.39e12 base units of USDT the venue
// did not hold, and /public/status reports faucetAvailable:false permanently.

import 'package:flutter/material.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../../../widgets/chain_icon.dart';
import '../coin_names.dart';
import '../exchange_ui.dart';
import 'deposit_extras.dart';
import 'pending_sections.dart';

/// Every asset the venue trades, from the live market list — base AND quote, so
/// a quote-only asset (USDT today, BTC/ETH/SOL tomorrow) is still depositable.
List<String> depositableAssets(ExchangeController c) {
  final out = <String>{};
  for (final m in c.markets) {
    if (m.base.isNotEmpty) out.add(m.base);
    if (m.quote.isNotEmpty) out.add(m.quote);
  }
  for (final b in c.balances) {
    if (b.asset.isNotEmpty) out.add(b.asset);
  }
  final list = out.toList()..sort();
  return list;
}

/// The asset chooser both DEPOSIT and WITHDRAW use: a sheet of real rows with
/// the coin's logo and its full name, rather than a dropdown that ellipsises
/// the one thing being chosen.
Future<String?> pickExchangeAsset(
  BuildContext context, {
  required List<String> assets,
  String? selected,
  required String purpose,
}) =>
    exPick(
      context,
      title: 'Choose an asset',
      subtitle: purpose,
      selected: selected,
      options: [
        for (final a in assets)
          ExPickOption(
            value: a,
            title: a,
            subtitle: coinName(a),
            leading: ChainIcon(a, symbol: a, radius: 14),
          ),
      ],
    );

class DepositSection extends StatefulWidget {
  const DepositSection({super.key, required this.c});
  final ExchangeController c;

  @override
  State<DepositSection> createState() => _DepositSectionState();
}

class _DepositSectionState extends State<DepositSection> {
  String? _asset;

  @override
  Widget build(BuildContext context) {
    final assets = depositableAssets(widget.c);
    // Non-nullable so every use below reads plainly; empty means "the venue has
    // not published an asset list", which is its own designed state.
    final asset = assets.isEmpty ? '' : (_asset ?? assets.first);

    return ExBody(children: [
      const ExPaneTitle(
        title: 'Deposit',
        note: 'Send the coin from your wallet to the address below. Nothing is '
            'moved for you.',
      ),
      const BkNotice(
        tone: BkTone.warn,
        iconName: 'warning',
        message: 'Check the asset and the network before you send. A deposit '
            'to the wrong address, or on the wrong chain, cannot be recovered '
            'by anyone — not by us, not by the chain.',
      ),
      BkSpace.gapLg,
      if (assets.isEmpty)
        if (widget.c.marketsError != null)
          BkErrorBanner(
            message: "Couldn't read the venue's asset list",
            fix: 'Check your connection, then try again. Your deposit '
                'addresses are unaffected.',
            detail: widget.c.marketsError,
            onRetry: () async => widget.c.loadMarkets(),
          )
        else
          const BkEmptyState(
            headline: 'No assets published yet',
            body: 'The venue has not published its asset list, so there is '
                'nothing to issue an address for. This screen fills in by '
                'itself once it does.',
            iconName: 'coin',
            icon: Icons.layers_outlined,
          )
      else ...[
        ExChoiceRow(
          label: 'Asset',
          value: asset,
          sub: coinName(asset),
          leading: ChainIcon(asset, symbol: asset, radius: 14),
          onTap: () async {
            final picked = await pickExchangeAsset(
              context,
              assets: assets,
              selected: asset,
              purpose: 'The coin you are sending in. Each one has its own '
                  'address.',
            );
            if (picked != null && mounted) setState(() => _asset = picked);
          },
        ),
        BkSpace.gapLg,
        _AddressCard(key: ValueKey(asset), c: widget.c, asset: asset),
        BkSpace.gapXl,
        // THE PER-CHAIN CHOICE the single-asset card above cannot offer: the
        // same coin on a different chain is a different deposit, and
        // /v1/withdrawal-options is the only route that enumerates them.
        DepositChainPicker(key: ValueKey('nets-$asset'), c: widget.c, asset: asset),
      ],
      BkSpace.gapXl,
      const ExExplainer(
        title: 'A deposit address is yours forever',
        body: 'Reuse it as often as you like. It credits the Blockle account '
            'you are signed in to, and only the asset it was issued for — '
            'anything else sent to it is lost.',
      ),
      BkSpace.gapXl,
      // EVERY chain this account has an address on, asked for without being
      // prompted. A closed chain is reported with its reason rather than
      // skipped — see deposit_extras.dart.
      DepositAddressBook(c: widget.c),
      BkSpace.gapXl,
      // "Where is my deposit", answered without a support ticket.
      DepositsInFlight(c: widget.c),
    ]);
  }
}

/// One asset's deposit target: the address, or the venue's REASON there isn't
/// one. Never a fabricated address and never a blank.
class _AddressCard extends StatefulWidget {
  const _AddressCard({super.key, required this.c, required this.asset});
  final ExchangeController c;
  final String asset;

  @override
  State<_AddressCard> createState() => _AddressCardState();
}

class _AddressCardState extends State<_AddressCard> {
  DepositTarget? _target;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final t = await widget.c.depositAddress(widget.asset);
      if (!mounted) return;
      setState(() {
        _target = t;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e is ExchangeException ? e.message : e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return BkCard(
        tone: BkCardTone.nested,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const BkSkeleton(width: 140, height: 13),
            BkSpace.gapMd,
            const BkSkeleton(height: 54, radius: BkRadius.md),
            BkSpace.gapMd,
            BkSkeleton.text(lines: 2),
          ],
        ),
      );
    }
    if (_error != null) {
      return BkErrorBanner(
        message: "Couldn't get your ${widget.asset} deposit address",
        fix: 'Nothing has been sent anywhere. Try again, and do not send '
            'anything until an address is on screen.',
        detail: _error,
        onRetry: _load,
      );
    }

    final t = _target;
    if (t == null || !t.ready) {
      return BkCard(
        tone: BkCardTone.warn,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const BkIconBadge(
                  iconName: 'lock',
                  icon: Icons.lock_outline_rounded,
                  color: Bk.statusWarn,
                  fill: Bk.statusWarnWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Text('${widget.asset} deposits are closed right now',
                      style: BkType.titleSm),
                ),
              ],
            ),
            BkSpace.gapMd,
            Text(
              t?.reason ??
                  'The exchange is not issuing ${widget.asset} deposit '
                      'addresses at the moment, and it will not show one it is '
                      'not certain of. This is deliberate, not a fault.',
              style: BkType.bodySm,
            ),
            if ((t?.alternatives ?? const []).isNotEmpty) ...[
              BkSpace.gapSm,
              Text(
                'Open for the same asset: ${t!.alternatives.map(networkLabel).join(', ')}.',
                style: BkType.caption,
              ),
            ],
          ],
        ),
      );
    }

    final net = t.network == null ? null : networkLabel(t.network!);

    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ChainIcon(widget.asset, symbol: widget.asset, radius: 15),
              BkSpace.hMd,
              Expanded(
                child: Text('Your ${widget.asset} address',
                    style: BkType.titleSm),
              ),
            ],
          ),

          // THE NETWORK IN WORDS, next to the address rather than implied by a
          // control somewhere above it. Sending on the wrong chain is the
          // single most common way a deposit is lost.
          BkKeyValue(
            label: 'Network',
            text: net ?? '${widget.asset} native chain',
          ),
          BkKeyValue(label: 'Asset accepted', text: widget.asset),
          BkSpace.gapSm,

          ExCopyBox(
            t.address!,
            label: 'Deposit address',
            copyLabel: 'Copy address',
            primary: true,
            verify: 'Paste it, then check every character against this screen. '
                'Clipboard-swapping malware is real and the chain cannot undo '
                'a transfer.',
          ),

          // THE MEMO, WHEN THE CHAIN HAS ONE. On XRP the tag is what tells the
          // venue whose deposit this is: the pooled address is shared, and
          // `Deposits.ownerOfAddress` never looks at the memo, so a transfer
          // without it is unattributable.
          if (t.memoRequired) ...[
            BkSpace.gapLg,
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.label_important_outline_rounded,
              message: 'This chain REQUIRES the memo below. A transfer without '
                  'it arrives with nothing to say whose it is, and crediting it '
                  'then needs a human.',
            ),
            if (t.memo != null) ...[
              BkSpace.gapMd,
              ExCopyBox(t.memo!, label: 'Memo / tag', copyLabel: 'Copy memo'),
            ],
          ],

          BkSpace.gapMd,
          Text(
            'Only ${widget.asset}${net == null ? '' : ' on $net'} arrives here. '
            'Anything else sent to this address is lost.',
            style: BkType.caption,
          ),
        ],
      ),
    );
  }
}

/// The deposit sheet, raised from a balance row.
///
/// A BOTTOM SHEET, which is the app's established convention for this flow and
/// is also the answer to the rail's 60pt: at 390pt the sheet covers the rail
/// entirely, so the address gets the whole width exactly when it is being read
/// and copied.
Future<void> showDepositSheet(
    BuildContext context, ExchangeController c, String asset) {
  return bkShowSheet<void>(
    context,
    title: 'Deposit $asset',
    subtitle: 'Send only $asset, and only on the network named below.',
    builder: (ctx) => _AddressCard(c: c, asset: asset),
  );
}
