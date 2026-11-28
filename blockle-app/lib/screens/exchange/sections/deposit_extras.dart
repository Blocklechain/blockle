// screens/exchange/sections/deposit_extras.dart — the three deposit panels the
// app has never had, and which the live WEB deposit screen does not actually
// show either.
//
// THE WEB BUG NOT TO PORT. `RENDER.deposit` calls `fillAssetSelect($('f-asset'))`
// (exchange.js:691) on a faucet element that was deleted from app.html when the
// faucet was removed. `fillAssetSelect` dereferences `sel.options` on null, so
// it throws on every deposit render — and the two statements after it,
// `depositNets()` and `drawInflight()`, never run. On the live site the
// per-chain picker and the deposits-in-flight table never initialise at all.
// The app is therefore the first surface where either works.
//
// THE NATIVE-CHAIN CALLING CONVENTION, which is the one thing here that is easy
// to get wrong and expensive when you do. `/v1/withdrawal-options` marks a
// single-chain asset's only entry `native: true`, and for that entry `network`
// is a LABEL, not a chain id. A caller that sends the label back as
// `network=<SYMBOL>` 400s every single-chain asset — which is exactly what
// broke deposit-address issuance for all of them. [ChainDepth.param] is empty
// for a native chain and the client omits the parameter.
//
// A CLOSED CHAIN IS RECESSED, NOT FADED. The rows use the kit's sunken tone and
// keep their text at full contrast, because the venue's REASON is the most
// useful thing on a closed row and a half-transparent reason is one nobody
// reads. "Closed" and "broken" must never look the same.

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

/// EVERY asset × chain address this account has, provisioned on sight.
///
/// Loaded without being asked, because a customer should not have to discover
/// that their account HAS a Bitcoin address by finding the right dropdown.
/// Three row states, never collapsed into two: an address; `closed` with the
/// venue's full reason; or an error that names itself. A closed chain is
/// REPORTED rather than skipped — "no address shown" and "this chain is shut
/// until we can pay its network fee" look identical on a screen, and only one
/// of them is worth waiting out.
class DepositAddressBook extends StatelessWidget {
  const DepositAddressBook({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<DepositAddresses>(
      what: 'your deposit addresses',
      reloadOn: c.refreshTick,
      load: c.client.depositAddresses,
      builder: (context, v, reload) {
        final rows = v.rows;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BkSectionHeader(
              title: 'Your deposit addresses',
              subtitle: rows.isEmpty
                  ? 'The venue returned no chains for this account.'
                  : '${v.openCount} of ${rows.length} chains open. ${v.note}',
              padding: const EdgeInsets.only(bottom: BkSpace.md),
            ),
            ExRows(
              emptyHeadline: 'No chains open for this account yet',
              emptyBody: 'An address is issued per asset and chain the moment '
                  'the venue can accept it. Nothing is hidden behind a setting.',
              emptyIconName: 'network',
              rows: [
                for (final r in rows)
                  ExRow(
                    leading: ChainIcon(r.asset, symbol: r.asset, radius: 13),
                    title: r.asset,
                    subtitle: r.network == null
                        ? '${coinName(r.asset)} · native chain'
                        : '${coinName(r.asset)} · ${networkLabel(r.network!)}',
                    closed: !r.ready,
                    fields: [
                      (
                        'Address',
                        r.ready ? exMono(exShortAddress(r.address!)) : exText(null),
                      ),
                      (
                        'Memo needed',
                        r.memoRequired
                            // A memo that EXISTS is never optional: the chains
                            // that use one cannot credit a deposit without it.
                            ? const BkBadge(label: 'Required', tone: BkTone.warn)
                            : exText(null),
                      ),
                    ],
                    trailing: r.ready
                        ? null
                        : BkBadge(
                            label: r.open ? 'No address yet' : 'Closed',
                            tone: r.open ? BkTone.warn : BkTone.bad,
                          ),
                    // The reason gets a full-width line. A reason truncated into
                    // a table cell is a reason nobody reads.
                    footer: r.ready
                        ? null
                        : exNote(
                            r.reason ??
                                'The venue did not say why there is no address '
                                    'here. It will not show one it is not '
                                    'certain of.',
                          ),
                    onTap: r.ready ? () => _showAddress(context, r) : null,
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  void _showAddress(BuildContext context, DepositAddressRow r) {
    final net = r.network == null ? null : networkLabel(r.network!);
    bkShowSheet<void>(
      context,
      title: 'Deposit ${r.asset}',
      subtitle: net == null
          ? 'On the ${r.asset} native chain.'
          : 'On $net, and on no other chain.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkKeyValue(
              label: 'Network', text: net ?? '${r.asset} native chain'),
          BkKeyValue(label: 'Asset accepted', text: r.asset),
          BkSpace.gapSm,
          ExCopyBox(
            r.address!,
            label: 'Deposit address',
            copyLabel: 'Copy address',
            primary: true,
            verify: 'Check every character against this screen after you '
                'paste it.',
          ),
          if (r.memoRequired) ...[
            BkSpace.gapLg,
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.label_important_outline_rounded,
              message: 'This chain REQUIRES the memo below. A transfer without '
                  'it arrives with nothing to say whose it is, and crediting it '
                  'then needs a human.',
            ),
            if (r.memo != null) ...[
              BkSpace.gapMd,
              ExCopyBox(r.memo!, label: 'Memo / tag', copyLabel: 'Copy memo'),
            ],
          ],
          BkSpace.gapLg,
          BkNotice(
            tone: BkTone.bad,
            iconName: 'warning',
            message: 'Only ${r.asset}${net == null ? '' : ' on $net'}. Anything '
                'else sent here is lost — not recoverable by us, not by the '
                'chain.',
          ),
        ],
      ),
    );
  }
}

/// The per-asset, per-CHAIN picker.
///
/// The app's deposit flow could take a network string but could never list the
/// chains, so it could not offer the choice at all. `/v1/withdrawal-options` is
/// the only route that enumerates them — it is named for withdrawals but the
/// chain list is the same one — and it also carries `native`, which decides
/// whether the network parameter is sent or omitted.
class DepositChainPicker extends StatefulWidget {
  const DepositChainPicker({super.key, required this.c, required this.asset});
  final ExchangeController c;
  final String asset;

  @override
  State<DepositChainPicker> createState() => _DepositChainPickerState();
}

class _DepositChainPickerState extends State<DepositChainPicker> {
  String? _chain; // the chain id, or '' for a native (single-chain) asset
  DepositTarget? _target;
  String? _error;
  bool _busy = false;

  @override
  void didUpdateWidget(DepositChainPicker old) {
    super.didUpdateWidget(old);
    if (old.asset != widget.asset) {
      setState(() {
        _chain = null;
        _target = null;
        _error = null;
      });
    }
  }

  Future<void> _fetch(ChainDepth n) async {
    setState(() {
      _busy = true;
      _error = null;
      _target = null;
    });
    try {
      // `param` is EMPTY for a native chain, and the client omits the
      // parameter entirely in that case. See the file header.
      final t = await widget.c.client.depositAddress(
        widget.asset,
        network: n.param.isEmpty ? null : n.param,
      );
      if (!mounted) return;
      setState(() {
        _target = t;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }

  String _label(ChainDepth n) =>
      n.native ? '${widget.asset} native chain' : networkLabel(n.network);

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<AssetDepth>(
      key: ValueKey('chains-${widget.asset}'),
      what: 'the chains ${widget.asset} can arrive on',
      load: () => widget.c.client.withdrawalOptions(widget.asset),
      builder: (context, d, reload) {
        final nets = d.networks;
        if (nets.isEmpty) {
          return BkEmptyState(
            compact: true,
            headline: 'No chain listed for ${widget.asset}',
            body: 'That is the venue\'s answer, not a blank screen — nothing '
                'is being hidden. Deposits for this asset open again by '
                'themselves when a chain does.',
            iconName: 'network',
            icon: Icons.hub_outlined,
          );
        }
        final selected = _chain ?? nets.first.param;
        final chosen = nets.firstWhere((n) => n.param == selected,
            orElse: () => nets.first);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const BkSectionHeader(
              title: 'Arriving on a different chain?',
              subtitle: 'The same coin on a different chain is a different '
                  'deposit. Send on the chain you pick here and no other.',
              padding: EdgeInsets.only(bottom: BkSpace.md),
            ),
            ExChoiceRow(
              label: 'Network',
              value: _label(chosen),
              sub: chosen.open
                  ? 'Accepting deposits'
                  : 'Closed — the venue will not take coins it cannot send back',
              leading:
                  ChainIcon(widget.asset, symbol: widget.asset, radius: 13),
              badge: chosen.open
                  ? null
                  : const BkBadge(label: 'Closed', tone: BkTone.bad),
              onTap: () async {
                final picked = await exPick(
                  context,
                  title: 'Choose a chain',
                  subtitle: 'Availability is the venue\'s, live. A closed chain '
                      'is shown so you know it exists.',
                  selected: chosen.param,
                  options: [
                    for (final n in nets)
                      ExPickOption(
                        value: n.param,
                        title: _label(n),
                        subtitle: n.open
                            ? 'Open'
                            : (n.note ?? 'Closed right now'),
                        enabled: true,
                        trailing: n.open
                            ? null
                            : const BkBadge(
                                label: 'Closed', tone: BkTone.bad),
                      ),
                  ],
                );
                if (picked != null && mounted) {
                  setState(() {
                    _chain = picked;
                    _target = null;
                    _error = null;
                  });
                }
              },
            ),
            if (!chosen.open) ...[
              BkSpace.gapMd,
              BkNotice(
                tone: BkTone.warn,
                icon: Icons.block_rounded,
                message: chosen.note ??
                    'This chain is closed. The venue will not take coins it '
                        'cannot send back. Another chain for the same asset '
                        'may be open.',
              ),
            ],
            BkSpace.gapMd,
            BkButton.secondary(
              label: 'Show my ${widget.asset} address on ${_label(chosen)}',
              loading: _busy,
              icon: Icons.call_received_rounded,
              onPressed: _busy ? null : () => _fetch(chosen),
            ),
            if (_error != null) ...[
              BkSpace.gapMd,
              BkErrorBanner(
                message: "Couldn't get your ${widget.asset} address on "
                    '${_label(chosen)}',
                fix: 'Nothing has been sent anywhere. Try again, or pick '
                    'another chain.',
                detail: _error,
                onRetry: () => _fetch(chosen),
              ),
            ],
            if (_target != null) ...[
              BkSpace.gapMd,
              if (!_target!.ready)
                // THE VENUE'S REASON, never a fabricated address.
                BkNotice(
                  tone: BkTone.warn,
                  icon: Icons.info_outline_rounded,
                  message: _target!.reason ??
                      'No address is provisioned here, and the venue will not '
                          'show one it is not certain of.',
                )
              else
                BkCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      BkKeyValue(label: 'Network', text: _label(chosen)),
                      BkKeyValue(
                          label: 'Asset accepted', text: widget.asset),
                      BkSpace.gapSm,
                      ExCopyBox(
                        _target!.address!,
                        label: 'Deposit address',
                        copyLabel: 'Copy address',
                        verify: 'Check every character against this screen '
                            'after you paste it.',
                      ),
                      // THE MEMO, ON THE CHAINS THAT CANNOT CREDIT WITHOUT IT.
                      if (_target!.memoRequired) ...[
                        BkSpace.gapLg,
                        const BkNotice(
                          tone: BkTone.warn,
                          icon: Icons.label_important_outline_rounded,
                          message: 'This chain REQUIRES the memo below. A '
                              'transfer without it cannot be credited.',
                        ),
                        if (_target!.memo != null) ...[
                          BkSpace.gapMd,
                          ExCopyBox(_target!.memo!,
                              label: 'Memo / tag', copyLabel: 'Copy memo'),
                        ],
                      ],
                      BkSpace.gapMd,
                      Text(
                        'Only ${widget.asset} on ${_label(chosen)} arrives '
                        'here. Anything else sent to this address is lost.',
                        style: BkType.caption,
                      ),
                    ],
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

/// Deposits the chain has shown but that are not necessarily credited yet.
///
/// This is the panel that makes "where is my deposit" answerable without a
/// support ticket: a row exists from the first time the custodian mentions the
/// transfer, carrying how many confirmations it still needs.
class DepositsInFlight extends StatelessWidget {
  const DepositsInFlight({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<List<DepositInFlight>>(
      what: 'your deposits in flight',
      reloadOn: c.refreshTick,
      load: c.client.deposits,
      builder: (context, rows, reload) {
        final waiting = rows.where((d) => d.waiting).length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BkSectionHeader(
              title: 'Deposits on their way in',
              // The EXACT figure lives here. The rail only ever draws a dot.
              subtitle: rows.isEmpty
                  ? 'Nothing arriving.'
                  : waiting == 0
                      ? 'All ${rows.length} accounted for.'
                      : '$waiting waiting to confirm.',
              padding: const EdgeInsets.only(bottom: BkSpace.md),
            ),
            ExRows(
              emptyHeadline: 'Nothing arriving',
              emptyBody: 'A transfer appears here the first time the chain '
                  'shows it, with how many confirmations it still needs.',
              emptyIconName: 'download',
              rows: [
                for (final d in rows)
                  ExRow(
                    leading: ChainIcon(d.asset, symbol: d.asset, radius: 13),
                    title: d.asset,
                    subtitle: d.network == null
                        ? 'native chain'
                        : networkLabel(d.network!),
                    fields: [
                      (
                        'Amount',
                        BkAmount(
                          amount: figStr(d.amount),
                          symbol: d.asset,
                          alignEnd: true,
                        ),
                      ),
                      (
                        'Confirmations',
                        // The detail string carries "N of M", which is more use
                        // than the bare count.
                        exText(d.waiting && d.detail != null
                            ? d.detail
                            : '${d.confirmations}'),
                      ),
                    ],
                    trailing: _badge(d.outcome),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// The venue's outcomes are `credited` / `pending` / `unattributed` /
  /// `unreadable`. An outcome added later renders AS ITSELF rather than being
  /// bucketed into something it is not.
  static Widget _badge(String outcome) => switch (outcome) {
        'credited' => const BkBadge(label: 'Credited', tone: BkTone.good),
        'pending' => const BkBadge(label: 'Confirming', tone: BkTone.warn),
        'unattributed' =>
          const BkBadge(label: 'Needs review', tone: BkTone.warn),
        'unreadable' =>
          const BkBadge(label: 'Needs review', tone: BkTone.warn),
        _ => BkBadge(label: outcome, tone: BkTone.warn),
      };
}
