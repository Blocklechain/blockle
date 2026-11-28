// screens/exchange/sections/withdraw_section.dart — crypto out, to a chain.
//
// THE WHOLE FLOW, AND THE ALLOWLIST, BECAUSE WITHOUT THE ALLOWLIST THERE IS NO
// FLOW. `WD_REQUIRE_ALLOWLIST` is true on the live venue (publicapi.ts:107) and
// `Withdrawals.request` refuses any destination that is not on the list, with a
// 24-hour cooling-off period before a newly added one can be used
// (withdrawals.ts:691-713). There is no allowlist UI anywhere in
// deploy/exchange/frontpage — grep for "allowlist" and nothing comes back. So
// withdrawals are impossible from every shipped surface today: every attempt
// fails with "is not an allowlisted <ASSET> destination" and no screen can add
// one. A withdrawal screen without the allowlist panel would reproduce that
// exactly, which is why the two ship together or not at all.
//
// THREE GATES, NONE OF WHICH THIS SCREEN MAY OFFER A WAY AROUND, and all three
// enforced by the server rather than by this file:
//
//   1. SESSION ONLY. An API key is refused outright with an explanatory 403.
//      The app sends a Bearer session and no `x-blockle-key`, which qualifies.
//   2. A SECOND FACTOR, ON THIS REQUEST. The code rides the `x-blockle-totp`
//      header and is SPENT server-side, so one code cannot buy a window in
//      which an unattended session keeps withdrawing. The field is therefore
//      per-request and is cleared on every return.
//   3. AN ALLOWLISTED DESTINATION, 24h old. The destination field offers the
//      allowlist as a PICKER, with free text as the exception rather than the
//      default — typing an address that will be refused is not a flow worth
//      making easy.
//
// THE QUOTE IS THE SERVER'S. The fee, the minimum and the you-receive figure
// all come from `/v1/withdrawal-quote`, computed by the same function that
// prices the real withdrawal. A preview computed by different code is a preview
// that will eventually disagree with the charge.
//
// AND IT IS REVIEWED BEFORE IT IS SENT. A withdrawal cannot be undone by
// anyone, so the one primary button on this pane opens a summary — amount, fee,
// what actually arrives, chain, and the destination in full — with the
// irreversible confirm above a Cancel that sits where the thumb rests. Field
// problems are reported ON the field that has them, not as one banner that
// makes the reader hunt.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/motion.dart';
import '../../../ui/tokens.dart';
import '../../../widgets/chain_icon.dart';
import '../coin_names.dart';
import '../exchange_ui.dart';
import 'deposit_section.dart';
import 'panel_kit.dart';
import 'pending_sections.dart';

class WithdrawSection extends StatefulWidget {
  const WithdrawSection({super.key, required this.c});
  final ExchangeController c;

  @override
  State<WithdrawSection> createState() => _WithdrawSectionState();
}

class _WithdrawSectionState extends State<WithdrawSection> {
  String? _asset;

  @override
  Widget build(BuildContext context) {
    final assets = _withdrawableAssets(widget.c);
    final asset = assets.isEmpty ? '' : (_asset ?? assets.first);

    return ExBody(children: [
      const ExPaneTitle(
        title: 'Withdraw',
        note: 'The network fee is withheld from the amount, so you receive the '
            'amount minus the fee. Both figures are shown before you confirm.',
      ),
      if (widget.c.twoFactorOn == false) ...[
        const BkNotice(
          tone: BkTone.bad,
          iconName: 'lock',
          message: 'No authenticator is enrolled, so the venue will refuse '
              'every withdrawal. Set one up on the Account screen first — it '
              'takes a minute, and it is the control that stops someone who '
              'has your session from emptying the account.',
        ),
        BkSpace.gapLg,
      ],
      if (assets.isEmpty)
        if (widget.c.marketsError != null)
          BkErrorBanner(
            message: "Couldn't read the venue's asset list",
            fix: 'Check your connection, then try again. Nothing here says '
                'anything about your balance.',
            detail: widget.c.marketsError,
            onRetry: () async => widget.c.loadMarkets(),
          )
        else
          const BkEmptyState(
            headline: 'No assets published yet',
            body: 'The venue has not published its asset list, so there is '
                'nothing to withdraw from this screen yet.',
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
              purpose: 'The coin you want to send out of the venue.',
            );
            if (picked != null && mounted) setState(() => _asset = picked);
          },
        ),
        BkSpace.gapLg,
        WithdrawAllowlistGate(
            key: ValueKey('alg-$asset'), c: widget.c, asset: asset),
        _WithdrawTicket(key: ValueKey('wd-$asset'), c: widget.c, asset: asset),
        BkSpace.gapXl,
        AllowlistPanel(key: ValueKey('al-$asset'), c: widget.c, asset: asset),
      ],
      BkSpace.gapXl,
      WithdrawalsInProgress(c: widget.c),
    ]);
  }

  /// Every asset the venue trades, plus anything already held — a balance in an
  /// asset that has since been delisted still has to be able to leave.
  static List<String> _withdrawableAssets(ExchangeController c) {
    final out = <String>{};
    for (final m in c.markets) {
      if (m.base.isNotEmpty) out.add(m.base);
      if (m.quote.isNotEmpty) out.add(m.quote);
    }
    for (final b in c.balances) {
      if (b.asset.isNotEmpty) out.add(b.asset);
    }
    return out.toList()..sort();
  }
}

/// The request ticket: chain, amount, destination, code.
class _WithdrawTicket extends StatefulWidget {
  const _WithdrawTicket({super.key, required this.c, required this.asset});
  final ExchangeController c;
  final String asset;

  @override
  State<_WithdrawTicket> createState() => _WithdrawTicketState();
}

class _WithdrawTicketState extends State<_WithdrawTicket> {
  final _amount = TextEditingController();
  final _address = TextEditingController();
  final _code = TextEditingController();

  String? _chain;
  WithdrawalQuote? _quote;
  String? _quoteError;
  Timer? _debounce;

  /// SEQUENCE GUARD. A quote for 10 and a quote for 100 are in flight at once
  /// when someone types a digit; without this the slower answer lands last and
  /// the ticket shows a fee for an amount that is no longer in the field.
  int _quoteSeq = 0;

  bool _busy = false;
  String? _error;
  WithdrawalRow? _done;

  /// Per-field problems, reported on the field rather than in one banner.
  String? _vAmount;
  String? _vAddress;
  String? _vCode;

  /// THE IDEMPOTENCY KEY, HELD ACROSS RETRIES — which is the whole point of
  /// having one.
  ///
  /// This used to be minted inside the submit handler, one per tap. `_busy`
  /// does stop a double-tap, so that looked fine; the case it does not cover
  /// is the one that matters. A request that times out, or dies mid-reply,
  /// may already have created the withdrawal. `_busy` clears, the error says
  /// try again, the user taps — and a FRESH key makes the venue treat it as a
  /// new instruction. The server honours the key properly (it answers with
  /// the row it already made), so the dedupe existed and only the client
  /// defeated it. Two real withdrawals, and the only unrecoverable direction.
  ///
  /// So: minted once for a given set of withdrawal terms and reused for every
  /// retry of those terms. Change the asset, network, amount or destination
  /// and it is a different instruction, which earns a new key. Reuse is
  /// always the safe side of this — the venue only returns an existing
  /// withdrawal if one was actually made.
  ///
  /// NOT keyed on the TOTP code: that rotates every 30 seconds, so including
  /// it would mint a new key on exactly the retry this exists to protect.
  String? _requestId;
  String? _requestIdFor;

  /// The terms a request id belongs to. See [_requestId].
  String _termsKey(String amount, String address, String? network) =>
      '${widget.asset}|${network ?? ''}|$amount|$address';

  /// Free-typed destination instead of the allowlist picker. Off by default:
  /// an address that is not on the list is refused by the venue, so making it
  /// the easy path would mostly produce refusals.
  bool _manualAddress = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _amount.dispose();
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  void _requote(ChainDepth? chain) {
    _debounce?.cancel();
    final amt = _amount.text.trim();
    if (amt.isEmpty || num.tryParse(amt) == null) {
      setState(() {
        _quote = null;
        _quoteError = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final seq = ++_quoteSeq;
      try {
        final q = await widget.c.client.withdrawalQuote(
          asset: widget.asset,
          network: (chain == null || chain.param.isEmpty) ? null : chain.param,
          amount: amt,
        );
        if (!mounted || seq != _quoteSeq) return;
        setState(() {
          _quote = q;
          _quoteError = null;
        });
      } catch (e) {
        if (!mounted || seq != _quoteSeq) return;
        setState(() {
          // SHOWN, not swallowed: "below the minimum" and "this chain cannot be
          // priced" are the two most useful things the venue can say here.
          _quoteError = exSay(e);
          _quote = null;
        });
      }
    });
  }

  String _chainLabel(ChainDepth n) =>
      n.native ? '${widget.asset} native chain' : networkLabel(n.network);

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<AssetDepth>(
      what: 'the chains ${widget.asset} can leave on',
      load: () => widget.c.client.withdrawalOptions(widget.asset),
      builder: (context, d, reload) {
        final nets = d.networks;
        // The first OPEN chain, not the first chain: pre-selecting one that
        // cannot pay makes the user discover the closure by being refused.
        final fallback = d.firstOpen ?? (nets.isEmpty ? null : nets.first);
        final selected = _chain ?? fallback?.param;
        final chosen = nets.isEmpty
            ? null
            : nets.firstWhere((n) => n.param == selected,
                orElse: () => fallback ?? nets.first);

        if (chosen == null) {
          return BkEmptyState(
            compact: true,
            headline: 'No chain ${widget.asset} can leave on',
            body: 'That is the venue\'s answer, not a blank screen. A chain '
                'opens again by itself once its network-fee float is topped up.',
            iconName: 'network',
            icon: Icons.hub_outlined,
          );
        }

        final ready = chosen.open && !_busy;

        return BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExChoiceRow(
                label: 'Network',
                value: _chainLabel(chosen),
                sub: chosen.open
                    ? '${chosen.available} ${widget.asset} can leave right now'
                    : 'Closed — single-withdrawal cap ${d.maxSingleWithdrawal}',
                leading:
                    ChainIcon(widget.asset, symbol: widget.asset, radius: 13),
                badge: chosen.open
                    ? null
                    : const BkBadge(label: 'Closed', tone: BkTone.bad),
                onTap: () async {
                  final picked = await exPick(
                    context,
                    title: 'Choose a chain',
                    subtitle: 'How much can leave is the venue\'s live figure. '
                        'A closed chain is shown, and cannot be picked.',
                    selected: chosen.param,
                    options: [
                      for (final n in nets)
                        ExPickOption(
                          value: n.param,
                          title: _chainLabel(n),
                          subtitle: n.open
                              ? '${n.available} ${widget.asset} available'
                              : (n.note ?? 'Unavailable right now'),
                          // A closed chain is SHOWN and disabled, never hidden:
                          // hiding it looks like the chain does not exist.
                          enabled: n.open,
                          trailing: n.open
                              ? null
                              : const BkBadge(
                                  label: 'Closed', tone: BkTone.bad),
                        ),
                    ],
                  );
                  if (picked == null || !mounted) return;
                  setState(() => _chain = picked);
                  _requote(nets.firstWhere((n) => n.param == picked,
                      orElse: () => nets.first));
                },
              ),

              if (!chosen.open) ...[
                BkSpace.gapMd,
                BkNotice(
                  tone: BkTone.warn,
                  icon: Icons.block_rounded,
                  message: chosen.note ??
                      'This chain cannot pay right now. Another chain for the '
                          'same asset may be open.',
                ),
              ],

              BkSpace.gapLg,
              BkField(
                label: 'Amount to withdraw (${widget.asset})',
                controller: _amount,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
                ],
                errorText: _vAmount,
                helper: _quote == null
                    ? 'The venue quotes its fee as soon as you enter an amount.'
                    : 'Minimum ${_quote!.minimum} ${widget.asset}.',
                trailing: chosen.open
                    ? BkButton.ghost(
                        label: 'Max',
                        onPressed: () {
                          // MAX MEANS "THE MOST I CAN WITHDRAW", AND THAT IS THE
                          // LESSER OF TWO LIMITS.
                          //
                          // This used to copy `chosen.available` — the VENUE's
                          // hot-float capacity, the "N can leave right now"
                          // figure in the Network row above. That is a ceiling on
                          // what the venue can move, not on what you own. With a
                          // 5 RTM balance against a 50,000 RTM float, Max filled
                          // in 50,000 and the withdrawal could only ever be
                          // refused — the one control whose entire job is to be
                          // a safe amount produced an impossible one.
                          //
                          // Both figures are decimal strings and stay strings all
                          // the way to the wire (a value through a double has
                          // already lost its last digits), so the comparison is
                          // done on scaled BigInts and the ORIGINAL winning
                          // string is what gets written — no reformatting, no
                          // round-trip through a number.
                          final mine = _myAvailable(widget.c, widget.asset);
                          _amount.text =
                              _lesserAmount(mine, chosen.available) ??
                                  chosen.available;
                          setState(() => _vAmount = null);
                          _requote(chosen);
                        },
                      )
                    : null,
                // A STRING all the way to the wire. A figure that has been
                // through a double has already lost its last digits.
                onChanged: (_) {
                  if (_vAmount != null) setState(() => _vAmount = null);
                  _requote(chosen);
                },
              ),

              BkSpace.gapLg,
              _DestinationField(
                c: widget.c,
                asset: widget.asset,
                controller: _address,
                manual: _manualAddress,
                errorText: _vAddress,
                onManualChanged: (v) => setState(() {
                  _manualAddress = v;
                  _vAddress = null;
                }),
                onPicked: () => setState(() => _vAddress = null),
              ),

              if (_quoteError != null) ...[
                BkSpace.gapLg,
                BkNotice(
                  tone: BkTone.warn,
                  icon: Icons.info_outline_rounded,
                  message: _quoteError!,
                ),
              ],
              if (_quote != null) ...[
                BkSpace.gapLg,
                _QuoteBlock(q: _quote!, asset: widget.asset),
              ],

              BkSpace.gapLg,
              // LAST, immediately above the button, so the keyboard never
              // covers the one field that is typed from another device.
              ExCodeField(
                controller: _code,
                errorText: _vCode,
                helper: 'Six digits, for this one withdrawal. The code is '
                    'spent when it is used.',
                onChanged: (_) {
                  if (_vCode != null) setState(() => _vCode = null);
                },
              ),

              if (_error != null) ...[
                BkSpace.gapLg,
                BkErrorBanner(
                  message: _error!,
                  fix: 'Nothing has left your account. Fix the detail above, '
                      'then try again with a fresh code.',
                ),
              ],
              if (_done != null) ...[
                BkSpace.gapLg,
                _DoneCard(w: _done!),
              ],

              BkSpace.gapLg,
              BkButton.primary(
                label: 'Review withdrawal',
                loading: _busy,
                onPressed: ready ? () => _review(chosen) : null,
                disabledReason: chosen.open
                    ? 'A request is already on its way to the venue.'
                    : 'This chain is closed right now. Pick one that is open.',
              ),
            ],
          ),
        );
      },
    );
  }

  /// Field checks, reported on the fields. Returns true when the ticket is
  /// complete enough to show for review.
  bool _validate() {
    final amount = _amount.text.trim();
    final address = _address.text.trim();
    final code = _code.text.trim();
    setState(() {
      _error = null;
      _vAmount = amount.isEmpty ? 'Enter how much to withdraw.' : null;
      _vAddress =
          address.isEmpty ? 'Pick or enter a destination address.' : null;
      _vCode = code.length != 6
          ? 'Enter the 6-digit code from your authenticator. Every withdrawal '
              'needs one; the venue refuses the request without it.'
          : null;
    });
    return _vAmount == null && _vAddress == null && _vCode == null;
  }

  /// The summary, then the irreversible confirm. A withdrawal cannot be
  /// reversed by us or by the chain, so the figures and the destination are on
  /// screen in full — one tap away from the instruction, not two scrolls.
  Future<void> _review(ChainDepth chain) async {
    if (!_validate()) {
      BkHaptics.failure();
      return;
    }
    final amount = _amount.text.trim();
    final address = _address.text.trim();
    final q = _quote;

    final go = await bkShowSheet<bool>(
      context,
      title: 'Send this withdrawal?',
      subtitle: 'It cannot be reversed — not by us, and not by the chain.',
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkKeyValue(
            label: 'You send',
            value: BkAmount(
                amount: figStr(amount), symbol: widget.asset, alignEnd: true),
          ),
          BkKeyValue(
            label: 'Network fee',
            hint: 'Withheld from the amount',
            value: BkAmount(
                amount: figStr(q?.fee), symbol: widget.asset, alignEnd: true),
          ),
          BkKeyValue(
            label: 'You receive',
            emphasize: true,
            text: '${fig(q?.youReceive)} ${widget.asset}',
          ),
          BkKeyValue(label: 'Network', text: _chainLabel(chain)),
          const BkDivider(),
          BkSpace.gapSm,
          const Text('Destination address', style: BkType.labelSm),
          BkSpace.gapSm,
          BkCard(
            tone: BkCardTone.sunken,
            radius: BkRadius.md,
            padding: const EdgeInsets.all(BkSpace.md),
            child: SelectableText(address, style: BkType.mono),
          ),
          if (q == null) ...[
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.info_outline_rounded,
              message: 'The fee could not be quoted for this amount. The venue '
                  'still withholds its fee from what you send, so you will '
                  'receive slightly less than the amount above.',
            ),
          ],
          BkSpace.gapMd,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(
          children: [
            BkButton.destructive(
              label: 'Withdraw now',
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            ),
            BkSpace.gapSm,
            // The SAFE option sits bottom-most, where the thumb rests.
            BkButton.secondary(
              label: 'Cancel',
              onPressed: () => Navigator.of(sheetCtx).pop(false),
            ),
          ],
        ),
      ),
    );
    if (go != true || !mounted) return;
    await _submit(chain);
  }

  Future<void> _submit(ChainDepth chain) async {
    final amount = _amount.text.trim();
    final address = _address.text.trim();
    final code = _code.text.trim();
    if (!_validate()) return;
    final network = chain.param.isEmpty ? null : chain.param;
    // Reused if these exact terms were already submitted — see [_requestId].
    final terms = _termsKey(amount, address, network);
    if (_requestId == null || _requestIdFor != terms) {
      _requestId = ExchangeClient.newRequestId();
      _requestIdFor = terms;
    }
    final requestId = _requestId!;
    setState(() {
      _busy = true;
      _error = null;
      _done = null;
    });
    try {
      final r = await widget.c.client.requestWithdrawal(
        asset: widget.asset,
        network: network,
        amount: amount,
        address: address,
        totpCode: code,
        requestId: requestId,
      );
      if (!mounted) return;
      setState(() {
        _done = r;
        _busy = false;
      });
      // SPENT, SO IT IS RETIRED. The withdrawal exists; the next one the user
      // makes is a new instruction and must not collide with this key.
      _requestId = null;
      _requestIdFor = null;
      _amount.clear();
      // CLEARED BECAUSE IT IS SPENT. Leaving it in place invites a second
      // withdrawal with a code the venue has already consumed, which comes
      // back as "wrong or spent" and reads like a bug.
      _code.clear();
      BkHaptics.success();
      widget.c.refreshTick.value++;
      await widget.c.loadAccount();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
        // The code is spent either way once the venue has seen it.
      });
      _code.clear();
      BkHaptics.failure();
    }
  }
}

/// What the venue accepted, in the same shape as the review sheet so the two
/// can be compared at a glance.
class _DoneCard extends StatelessWidget {
  const _DoneCard({required this.w});
  final WithdrawalRow w;

  @override
  Widget build(BuildContext context) => BkCard(
        tone: BkCardTone.nested,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const BkIconBadge(
                  iconName: 'check-circle',
                  icon: Icons.check_circle_outline_rounded,
                  color: Bk.statusGood,
                  fill: Bk.statusGoodWash,
                ),
                BkSpace.hMd,
                const Expanded(
                  child: Text('The venue has your request',
                      style: BkType.titleSm),
                ),
                BkBadge(label: w.state, tone: exStateTone(w.state)),
              ],
            ),
            BkKeyValue(
              label: 'You sent',
              value: BkAmount(
                  amount: figStr(w.amount), symbol: w.asset, alignEnd: true),
            ),
            BkKeyValue(
              label: 'Network fee',
              value: BkAmount(
                  amount: figStr(w.fee), symbol: w.asset, alignEnd: true),
            ),
            BkKeyValue(
              label: 'You receive',
              emphasize: true,
              text: '${fig(w.youReceive)} ${w.asset}',
            ),
            BkKeyValue(
              label: 'Network',
              text: w.network == null
                  ? '${w.asset} native chain'
                  : networkLabel(w.network!),
            ),
            BkSpace.gapSm,
            const Text('It appears under "On its way out" below until the '
                'chain confirms it.', style: BkType.caption),
          ],
        ),
      );
}

/// The server's quote, as a labelled list rather than the web's four tiles —
/// four tiles in 299pt of content width are four unreadable tiles.
class _QuoteBlock extends StatelessWidget {
  const _QuoteBlock({required this.q, required this.asset});
  final WithdrawalQuote q;
  final String asset;

  @override
  Widget build(BuildContext context) {
    return BkCard(
      tone: BkCardTone.sunken,
      radius: BkRadius.md,
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.md, vertical: BkSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkKeyValue(
            label: 'Network fee',
            hint: 'Withheld from the amount',
            value: BkAmount(
                amount: figStr(q.fee), symbol: asset, alignEnd: true),
          ),
          BkKeyValue(
            label: 'You receive',
            emphasize: true,
            text: '${fig(q.youReceive)} $asset',
          ),
          BkKeyValue(
            label: 'Minimum withdrawal',
            value: BkAmount(
                amount: figStr(q.minimum), symbol: asset, alignEnd: true),
          ),
          // The gas asset is often NOT the asset being sent: an ERC-20 transfer
          // costs ETH, and that is why a USDT withdrawal can be closed while
          // the USDT balance is untouched.
          BkKeyValue(
            label: 'Network fee paid in',
            hint: 'Often not the coin you are sending',
            text: fig(q.gasAsset),
          ),
          if (q.note.isNotEmpty) ...[
            BkSpace.gapXs,
            exNote(q.note),
          ],
          if (q.priceSource != null) ...[
            BkSpace.gapXs,
            exNote('Priced at ${fig(q.pricedAt)} (${q.priceSource}).'),
          ],
          BkSpace.gapXs,
        ],
      ),
    );
  }
}

/// The destination: the allowlist as a picker, free text as the exception.
class _DestinationField extends StatelessWidget {
  const _DestinationField({
    required this.c,
    required this.asset,
    required this.controller,
    required this.manual,
    required this.onManualChanged,
    this.onPicked,
    this.errorText,
  });

  final ExchangeController c;
  final String asset;
  final TextEditingController controller;
  final bool manual;
  final ValueChanged<bool> onManualChanged;
  final VoidCallback? onPicked;
  final String? errorText;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<AllowlistView>(
      what: 'your withdrawal addresses',
      reloadOn: c.refreshTick,
      load: c.client.allowlist,
      builder: (context, v, reload) {
        final mine = v.forAsset(asset);
        final usable = mine.where((e) => e.usable).toList();

        if (manual || mine.isEmpty) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              BkField(
                label: 'Destination address',
                controller: controller,
                mono: true,
                showPaste: true,
                errorText: errorText,
                inputFormatters: [LengthLimitingTextInputFormatter(128)],
                helper: v.required
                    ? 'The venue only pays addresses on your allowlist, and '
                        'only ${v.cooldownHours}h after they are added.'
                    : 'Check it character by character. A transfer cannot be '
                        'called back.',
              ),
              if (mine.isNotEmpty) ...[
                BkSpace.gapSm,
                Align(
                  alignment: Alignment.centerLeft,
                  child: BkButton.ghost(
                    label: 'Pick from my allowlist instead',
                    onPressed: () => onManualChanged(false),
                  ),
                ),
              ],
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AnimatedBuilder(
              animation: controller,
              builder: (context, _) {
                final current = controller.text.trim();
                final entry = mine.where((e) => e.address == current).toList();
                final chosen =
                    entry.isNotEmpty ? entry.first : (usable.isEmpty ? null : usable.first);
                return ExChoiceRow(
                  label: 'Destination (on your allowlist)',
                  value: chosen == null
                      ? 'Choose a destination'
                      : exShortAddress(chosen.address),
                  sub: chosen == null
                      ? 'None of your addresses can be paid yet'
                      : chosen.usable
                          ? 'Usable now · added ${exWhen(chosen.addedAt)}'
                          : 'Usable ${exUntil(chosen.usableAt)}',
                  badge: chosen == null || chosen.usable
                      ? null
                      : const BkBadge(label: 'Waiting', tone: BkTone.warn),
                  onTap: () async {
                    final picked = await exPick(
                      context,
                      title: 'Choose a destination',
                      subtitle: 'Only an address past its cooling-off period '
                          'can be paid. The delay is the control, not a fault.',
                      selected: current.isEmpty ? chosen?.address : current,
                      options: [
                        for (final e in mine)
                          ExPickOption(
                            value: e.address,
                            title: exShortAddress(e.address),
                            subtitle: e.usable
                                ? 'Usable now · added ${exWhen(e.addedAt)}'
                                : 'Usable ${exUntil(e.usableAt)}',
                            // Shown and disabled while cooling off: hiding it
                            // would look like the address was never added.
                            enabled: e.usable,
                            trailing: e.usable
                                ? null
                                : const BkBadge(
                                    label: 'Waiting', tone: BkTone.warn),
                          ),
                      ],
                    );
                    if (picked == null) return;
                    controller.text = picked;
                    onPicked?.call();
                  },
                );
              },
            ),
            if (errorText != null) ...[
              BkSpace.gapSm,
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded,
                        size: 14, color: Bk.statusBad),
                  ),
                  BkSpace.hXs,
                  Expanded(
                    child: Text(errorText!,
                        style:
                            BkType.bodySm.copyWith(color: Bk.statusBad)),
                  ),
                ],
              ),
            ],
            if (usable.isEmpty) ...[
              BkSpace.gapSm,
              BkNotice(
                tone: BkTone.warn,
                icon: Icons.timer_outlined,
                message: 'Every address you have added is still inside its '
                    '${v.cooldownHours}-hour cooling-off period, so none of '
                    'them can be paid yet. That delay is the control, not a '
                    'fault.',
              ),
            ],
            BkSpace.gapSm,
            Align(
              alignment: Alignment.centerLeft,
              child: BkButton.ghost(
                label: 'Type an address instead',
                onPressed: () => onManualChanged(true),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Your own available balance for [asset] at the venue, as the decimal string
/// the venue gave us, or null if we have not loaded balances yet.
///
/// Null is the honest answer for "not loaded", and the Max button treats it as
/// "no second limit to apply" rather than as zero — filling in 0 because a
/// balance request had not come back yet would be its own bug.
String? _myAvailable(ExchangeController c, String asset) {
  for (final b in c.balances) {
    if (b.asset.toUpperCase() == asset.toUpperCase()) return b.available;
  }
  return null;
}

/// The smaller of two decimal-string amounts, returned as the ORIGINAL string
/// that won — never reformatted.
///
/// Compared on scaled BigInts rather than doubles: these are money figures that
/// travel to the wire as strings, and the whole point of keeping them as strings
/// is that a trip through a binary float can silently drop the last digits. An
/// unparseable input yields null so the caller can fall back rather than
/// silently treat it as zero.
String? _lesserAmount(String? a, String? b) {
  if (a == null || a.trim().isEmpty) return b;
  if (b == null || b.trim().isEmpty) return a;
  final sa = _scaled(a), sb = _scaled(b);
  if (sa == null || sb == null) return null;
  // Compare at a common scale.
  final places = sa.$2 > sb.$2 ? sa.$2 : sb.$2;
  final va = sa.$1 * BigInt.from(10).pow(places - sa.$2);
  final vb = sb.$1 * BigInt.from(10).pow(places - sb.$2);
  return va <= vb ? a : b;
}

/// A decimal string as (unscaled integer, decimal places), or null if it is not
/// a plain non-negative decimal.
(BigInt, int)? _scaled(String s) {
  final t = s.trim();
  if (t.isEmpty || !RegExp(r'^\d*\.?\d*$').hasMatch(t) || t == '.') return null;
  final dot = t.indexOf('.');
  if (dot < 0) {
    final v = BigInt.tryParse(t);
    return v == null ? null : (v, 0);
  }
  final whole = t.substring(0, dot);
  final frac = t.substring(dot + 1);
  final v = BigInt.tryParse('${whole.isEmpty ? '0' : whole}${frac.isEmpty ? '' : frac}');
  return v == null ? null : (v, frac.length);
}

/// A BLOCKING NOTICE ABOVE THE TICKET when the venue requires an allowlisted
/// destination for this asset and you have none.
///
/// WHY THE SAME WARNING EXISTS TWICE. [AllowlistPanel] already says this, but it
/// is laid out AFTER the whole withdrawal ticket, and the pane is a lazy list —
/// so on a 390x844 phone the panel is not built at all until you scroll past
/// the ticket. The redesigned ticket is taller than the old one (per-field error
/// slots, the code field, a quote block), which pushed the warning off-screen.
///
/// That combination is worse than untidy. `WD_REQUIRE_ALLOWLIST` is true for
/// every new account on the live venue, so a first-time user met a ticket that
/// looked ready, accepted an amount and an address, and could never succeed —
/// with the only explanation below the fold. A gate the user cannot see is not a
/// gate, it is a dead end. So the refusal is stated before the form it refuses.
///
/// It renders NOTHING unless it is actually blocking: no chrome, no spinner, no
/// vertical space in the common case. A failed or pending load is also silent,
/// because [AllowlistPanel] below owns reporting that — this widget's only job
/// is to not let a known blocker hide.
class WithdrawAllowlistGate extends StatefulWidget {
  const WithdrawAllowlistGate({
    super.key,
    required this.c,
    required this.asset,
  });
  final ExchangeController c;
  final String asset;

  @override
  State<WithdrawAllowlistGate> createState() => _WithdrawAllowlistGateState();
}

class _WithdrawAllowlistGateState extends State<WithdrawAllowlistGate> {
  AllowlistView? _v;
  int _loadedTick = -1;
  String _loadedAsset = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(WithdrawAllowlistGate old) {
    super.didUpdateWidget(old);
    // Re-read when the asset changes or something elsewhere refreshed the
    // venue, so the banner cannot outlive the condition it describes.
    if (old.asset != widget.asset ||
        widget.c.refreshTick.value != _loadedTick) {
      _load();
    }
  }

  Future<void> _load() async {
    final tick = widget.c.refreshTick.value;
    final asset = widget.asset;
    try {
      final v = await widget.c.client.allowlist();
      if (!mounted) return;
      setState(() {
        _v = v;
        _loadedTick = tick;
        _loadedAsset = asset;
      });
    } catch (_) {
      // Deliberately silent — see the class comment.
      if (!mounted) return;
      setState(() {
        _v = null;
        _loadedTick = tick;
        _loadedAsset = asset;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = _v;
    if (v == null || _loadedAsset != widget.asset) {
      return const SizedBox.shrink();
    }
    if (!v.required || v.forAsset(widget.asset).isNotEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: BkSpace.lg),
      child: BkNotice(
        tone: BkTone.bad,
        icon: Icons.block_rounded,
        message: 'You have no allowlisted destination for ${widget.asset}, so '
            'the venue will refuse this withdrawal whatever address you type. '
            'Add one in "Where ${widget.asset} may be sent" below, then come '
            'back once its cooling-off period is over.',
      ),
    );
  }
}

/// The withdrawal-address allowlist: list, add (with a code), remove.
///
/// REMOVE NEEDS NO CODE, deliberately. Removal only ever narrows what can be
/// paid, and a control that is hard to loosen but easy to tighten is the right
/// way round — someone who suspects trouble should not be hunting for their
/// phone to take an address OFF the list. It is still CONFIRMED, because
/// putting it back starts the cooling-off period again from zero.
class AllowlistPanel extends StatefulWidget {
  const AllowlistPanel({super.key, required this.c, required this.asset});
  final ExchangeController c;
  final String asset;

  @override
  State<AllowlistPanel> createState() => _AllowlistPanelState();
}

class _AllowlistPanelState extends State<AllowlistPanel> {
  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<AllowlistView>(
      what: 'your withdrawal addresses',
      reloadOn: widget.c.refreshTick,
      load: widget.c.client.allowlist,
      builder: (context, v, reload) {
        final mine = v.forAsset(widget.asset);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BkSectionHeader(
              title: 'Where ${widget.asset} may be sent',
              subtitle: v.note.isEmpty
                  ? 'A new address becomes usable ${v.cooldownHours} hours '
                      'after you add it.'
                  : v.note,
              padding: const EdgeInsets.only(bottom: BkSpace.md),
              trailing: v.required
                  ? const BkBadge(label: 'Required', tone: BkTone.warn)
                  : null,
            ),
            if (mine.isEmpty && v.required) ...[
              const BkNotice(
                tone: BkTone.bad,
                icon: Icons.block_rounded,
                message: 'You have no allowlisted destination for this asset, '
                    'so the venue will refuse any withdrawal of it — whatever '
                    'address you type. Add one below, then come back once its '
                    'cooling-off period is over.',
              ),
              BkSpace.gapMd,
            ],
            if (mine.isNotEmpty)
              ExRows(
                emptyHeadline: 'None for ${widget.asset}',
                rows: [
                  for (final e in mine)
                    ExRow(
                      leading: ChainIcon(e.asset, symbol: e.asset, radius: 13),
                      title: exShortAddress(e.address),
                      subtitle: '${e.asset} · added ${exWhen(e.addedAt)}',
                      fields: [
                        (
                          'Usable',
                          e.usable
                              ? const BkBadge(
                                  label: 'Now', tone: BkTone.good)
                              : BkBadge(
                                  label: exUntil(e.usableAt),
                                  tone: BkTone.warn),
                        ),
                      ],
                      trailing: BkIconButton(
                        icon: Icons.delete_outline_rounded,
                        tooltip: 'Remove this destination',
                        destructive: true,
                        onPressed: _busy ? null : () => _remove(e, v, reload),
                      ),
                      footer: Text(e.address,
                          style:
                              BkType.mono.copyWith(color: Bk.textTertiary)),
                    ),
                ],
              ),
            if (_error != null) ...[
              BkSpace.gapMd,
              BkErrorBanner(
                message: _error!,
                fix: 'Your allowlist is unchanged. Check the address and the '
                    'code, then try again.',
                onDismiss: () => setState(() => _error = null),
              ),
            ],
            if (_notice != null) ...[
              BkSpace.gapMd,
              BkNotice(
                tone: BkTone.good,
                iconName: 'check-circle',
                message: _notice!,
                onDismiss: () => setState(() => _notice = null),
              ),
            ],
            BkSpace.gapMd,
            BkButton.secondary(
              label: 'Add a ${widget.asset} destination',
              icon: Icons.add_rounded,
              onPressed: _busy ? null : () => _openAdd(v, reload),
            ),
          ],
        );
      },
    );
  }

  /// The add form is a SHEET: two fields and one decision, which is exactly
  /// what a sheet is for, and it keeps the pane's single primary button on the
  /// withdrawal itself.
  Future<void> _openAdd(
      AllowlistView v, Future<void> Function() reload) async {
    final added = await bkShowSheet<bool>(
      context,
      title: 'Add a ${widget.asset} destination',
      subtitle: 'It becomes usable ${v.cooldownHours} hours after you add it.',
      builder: (ctx) => _AddDestination(asset: widget.asset, submit: _add),
    );
    if (added != true || !mounted) return;
    await reload();
    await widget.c.loadBadges();
  }

  /// Returns null on success, or the venue's message. The caller shows it.
  Future<String?> _add(String addr, String code) async {
    try {
      final e = await widget.c.client.addToAllowlist(
        asset: widget.asset,
        address: addr,
        totpCode: code,
      );
      if (mounted) {
        setState(() {
          _error = null;
          _notice = 'Added. It becomes usable ${exUntil(e.usableAt)}.';
        });
      }
      return null;
    } catch (err) {
      return exSay(err);
    }
  }

  Future<void> _remove(AllowlistEntry e, AllowlistView v,
      Future<void> Function() reload) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Remove this destination?',
      message: 'Nothing can be paid to ${exShortAddress(e.address)} once it is '
          'off your allowlist.',
      consequence: 'Adding it back starts a new ${v.cooldownHours}-hour '
          'cooling-off period before it can be paid again.',
      confirmLabel: 'Remove it',
      cancelLabel: 'Keep it',
    );
    if (!ok || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.c.client
          .removeFromAllowlist(asset: e.asset, address: e.address);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = 'Removed. Nothing can be paid to it now.';
      });
      await reload();
      await widget.c.loadBadges();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = exSay(err);
        _busy = false;
      });
    }
  }
}

/// The add-a-destination form. Owns its own busy/error state so the sheet can
/// report a refusal without the panel behind it rebuilding.
class _AddDestination extends StatefulWidget {
  const _AddDestination({required this.asset, required this.submit});
  final String asset;

  /// Returns null on success, or the message to show.
  final Future<String?> Function(String address, String code) submit;

  @override
  State<_AddDestination> createState() => _AddDestinationState();
}

class _AddDestinationState extends State<_AddDestination> {
  final _address = TextEditingController();
  final _code = TextEditingController();
  bool _busy = false;
  String? _error;
  String? _vAddress;
  String? _vCode;

  @override
  void dispose() {
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    final addr = _address.text.trim();
    final code = _code.text.trim();
    setState(() {
      _vAddress = addr.isEmpty ? 'Enter the address money may be sent to.' : null;
      _vCode = code.length != 6
          ? 'Enter the 6-digit code from your authenticator.'
          : null;
      _error = null;
    });
    if (_vAddress != null || _vCode != null) {
      BkHaptics.failure();
      return;
    }
    setState(() => _busy = true);
    final err = await widget.submit(addr, code);
    if (!mounted) return;
    if (err == null) {
      BkHaptics.success();
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _error = err;
      _busy = false;
    });
    _code.clear();
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BkNotice(
            tone: BkTone.info,
            iconName: 'lock',
            message: 'Adding a destination needs your authenticator code. If a '
                'session alone could add one, somebody who had taken over your '
                'session would add their own and the allowlist would have cost '
                'them a single extra request.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Address',
            controller: _address,
            mono: true,
            showPaste: true,
            errorText: _vAddress,
            inputFormatters: [LengthLimitingTextInputFormatter(128)],
            helper: 'Paste it from the wallet that will receive the coins, '
                'then read it back.',
            onChanged: (_) {
              if (_vAddress != null) setState(() => _vAddress = null);
            },
          ),
          BkSpace.gapLg,
          ExCodeField(
            controller: _code,
            errorText: _vCode,
            helper: 'The venue proves you still hold the authenticator before '
                'it will pay a new address.',
            onChanged: (_) {
              if (_vCode != null) setState(() => _vCode = null);
            },
          ),
          if (_error != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: _error!,
              fix: 'Nothing was added. Check the address and use a fresh code.',
            ),
          ],
          BkSpace.gapLg,
          BkButton.primary(
            label: 'Add destination',
            loading: _busy,
            onPressed: _busy ? null : _go,
          ),
          BkSpace.gapSm,
        ],
      );
}

/// Withdrawals the venue is working on.
///
/// Renders MORE than the web does: `GET /v1/withdrawals` returns the fee, the
/// destination, the reason and the created-at, and app.html ignores all four —
/// including the reason, which is the only field that explains a stalled payout.
class WithdrawalsInProgress extends StatelessWidget {
  const WithdrawalsInProgress({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<List<WithdrawalRow>>(
      what: 'your withdrawals',
      reloadOn: c.refreshTick,
      load: c.client.withdrawals,
      builder: (context, rows, reload) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkSectionHeader(
            title: 'On its way out',
            subtitle: rows.isEmpty
                ? 'Nothing on its way out.'
                : '${rows.length} in progress.',
            padding: const EdgeInsets.only(bottom: BkSpace.md),
          ),
          ExRows(
            emptyHeadline: 'Nothing on its way out',
            emptyBody: 'A withdrawal appears here the moment the venue accepts '
                'the request, with its fee, its destination and — if it '
                'stalls — the reason.',
            emptyIconName: 'download',
            rows: [
              for (final w in rows)
                ExRow(
                  leading: ChainIcon(w.asset, symbol: w.asset, radius: 13),
                  title: w.asset,
                  subtitle: w.network == null
                      ? 'native chain · ${exWhen(w.createdAt)}'
                      : '${networkLabel(w.network!)} · ${exWhen(w.createdAt)}',
                  fields: [
                    (
                      'Amount',
                      BkAmount(
                          amount: figStr(w.amount),
                          symbol: w.asset,
                          alignEnd: true),
                    ),
                    (
                      'Network fee',
                      BkAmount(
                          amount: figStr(w.fee),
                          symbol: w.asset,
                          alignEnd: true),
                    ),
                    ('You receive', exText('${fig(w.youReceive)} ${w.asset}')),
                  ],
                  trailing:
                      BkBadge(label: w.state, tone: exStateTone(w.state)),
                  footer: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(w.address,
                          style: BkType.mono.copyWith(color: Bk.textTertiary)),
                      if (w.reason != null) ...[
                        BkSpace.gapXs,
                        exNote(w.reason!, color: Bk.statusWarn),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
