// screens/exchange/sections/venue_extras.dart — the venue's own disclosures.
//
// Four panels, none of which the app has ever shown:
//
//   RESERVES. Owed to customers against held in custody, per asset, with the
//   venue's disclaimer carried VERBATIM. Both figures, never a ratio: "100%"
//   invites rounding and hides a small shortfall, while two exact numbers a
//   reader can subtract do not. And it is labelled honestly as self-reported
//   from the venue's own ledger — calling that "proof of reserves" is the kind
//   of overstatement that destroys the trust it was meant to build.
//
//   WITHDRAWABLE DEPTH. What can actually leave, per asset per chain, right
//   now. index.html publishes this and the trading app never showed it, which
//   means the one figure that predicts whether a withdrawal will go through was
//   visible only to people reading the marketing page.
//
//   THE LISTING APPLICATION, generated from the server's own question list so
//   a field cannot exist in the UI and be dropped on submit — the worst failure
//   a form has, because the applicant answered and nobody received it. No
//   account needed, and there is no listing fee.
//
//   THE VENUE'S PUBLIC PAGES. Information and account destinations only — all
//   coins and the listing queue, support, terms, privacy. Nothing here is a
//   purchase, a paid signup, or an external payment path.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/exchange_client.dart';
import '../../../services/open_url.dart';
import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../../../widgets/chain_icon.dart';
import '../coin_names.dart';
import '../exchange_ui.dart';
import 'panel_kit.dart';
import 'pending_sections.dart';

class VenueDisclosures extends StatelessWidget {
  const VenueDisclosures({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    // THE LISTING FORM IS NO LONGER HERE. It has its own screen now, as on the
    // web ("List a coin"), so this is the reserves statement, the per-chain
    // withdrawable depth and the venue's own pages — which the web carries
    // inside Account (app.html:782-806), and so does this app.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Reserves(c: c),
        BkSpace.gapXl,
        _WithdrawableDepth(c: c),
        BkSpace.gapXl,
        const _VenueLinks(),
      ],
    );
  }
}

class _Reserves extends StatelessWidget {
  const _Reserves({required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<ReservesDisclosure>(
      what: 'the reserves disclosure',
      load: c.client.reserves,
      builder: (context, r, reload) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BkSectionHeader(
            title: 'Reserves',
            subtitle: 'What the venue owes its customers, against what it '
                'holds. Self-reported from its own ledger.',
            padding: EdgeInsets.only(bottom: BkSpace.md),
          ),
          // VERBATIM. Paraphrasing a disclaimer is how a disclaimer stops
          // disclaiming.
          BkNotice(
            tone: BkTone.warn,
            icon: Icons.gavel_outlined,
            message: r.disclaimer,
          ),
          BkSpace.gapMd,
          ExRows(
            emptyHeadline: 'No figures published yet',
            emptyBody: r.note ??
                'The venue has not published its per-asset reserves. It will '
                    'not show a figure it cannot stand behind.',
            emptyIconName: 'scales',
            rows: [
              for (final a in r.assets)
                ExRow(
                  leading: ChainIcon(a.asset, symbol: a.asset, radius: 13),
                  title: a.asset,
                  subtitle: coinName(a.asset),
                  fields: [
                    (
                      'Owed to customers',
                      BkAmount(
                          amount: figStr(a.owed),
                          symbol: a.asset,
                          alignEnd: true),
                    ),
                    (
                      'Held in custody',
                      BkAmount(
                          amount: figStr(a.held),
                          symbol: a.asset,
                          alignEnd: true),
                    ),
                  ],
                  trailing: a.fullyBacked
                      ? const BkBadge(label: 'Matched', tone: BkTone.good)
                      : const BkBadge(label: 'Check', tone: BkTone.bad),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _WithdrawableDepth extends StatelessWidget {
  const _WithdrawableDepth({required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExAsyncPanel<List<AssetDepth>>(
      what: 'what can be withdrawn right now',
      reloadOn: c.refreshTick,
      load: c.client.publicLiquidity,
      builder: (context, assets, reload) {
        final rows = <ExRow>[];
        for (final a in assets) {
          for (final n in a.networks) {
            rows.add(ExRow(
              leading: ChainIcon(a.asset, symbol: a.asset, radius: 13),
              title: a.asset,
              subtitle: n.native
                  ? '${coinName(a.asset)} · native chain'
                  : '${coinName(a.asset)} · ${networkLabel(n.network)}',
              closed: !n.open,
              fields: [
                (
                  'Can leave now',
                  BkAmount(
                      amount: figStr(n.available),
                      symbol: a.asset,
                      alignEnd: true),
                ),
                (
                  'Most in one go',
                  BkAmount(
                      amount: figStr(a.maxSingleWithdrawal),
                      symbol: a.asset,
                      alignEnd: true),
                ),
              ],
              trailing: n.open
                  ? const BkBadge(label: 'Open', tone: BkTone.good)
                  : const BkBadge(label: 'Closed', tone: BkTone.bad),
              footer: n.note == null ? null : exNote(n.note!),
            ));
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const BkSectionHeader(
              title: 'What you can withdraw, right now',
              subtitle: 'Per asset, per chain. A chain closes when its '
                  "network-fee float cannot pay that chain's fee, and opens "
                  'again by itself when one arrives.',
              padding: EdgeInsets.only(bottom: BkSpace.md),
            ),
            ExRows(
              rows: rows,
              emptyHeadline: 'No depth published yet',
              emptyBody: 'The venue has not published what can leave right '
                  'now. A withdrawal still quotes its own figures before you '
                  'confirm it.',
              emptyIconName: 'network',
            ),
          ],
        );
      },
    );
  }
}

/// Apply for a listing. The FORM IS THE SERVER'S — see the file header.
class ListingApplication extends StatefulWidget {
  const ListingApplication({super.key, required this.c});
  final ExchangeController c;

  @override
  State<ListingApplication> createState() => _ListingApplicationState();
}

class _ListingApplicationState extends State<ListingApplication> {
  final _answers = <String, TextEditingController>{};
  final _missing = <String>{};
  bool _open = false;
  bool _busy = false;
  String? _error;
  String? _reference;

  @override
  void dispose() {
    for (final c in _answers.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _ctrl(String id) =>
      _answers.putIfAbsent(id, TextEditingController.new);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BkSectionHeader(
          title: 'Apply for a listing',
          subtitle: 'No account needed, and there is no listing fee. The '
              'trading fee is the same one everyone pays.',
          padding: EdgeInsets.only(bottom: BkSpace.md),
        ),
        const ExExplainer(
          title: 'What happens next',
          body: 'It goes to alex@blockle.org and gets read by a person. A coin '
              'that is a Bitcoin Core or go-ethereum fork reuses an adapter '
              'that already exists, so it moves quickly; a bespoke codebase '
              'needs one written, which does not. The venue runs its own node '
              'for every chain it lists, and every asset trades against both '
              'USDT and BLOCK.',
        ),
        BkSpace.gapLg,
        if (!_open)
          BkButton.primary(
            label: 'Open the form',
            icon: Icons.edit_outlined,
            onPressed: () => setState(() => _open = true),
          )
        else
          ExAsyncPanel<List<ListingQuestion>>(
            what: 'the listing questions',
            load: widget.c.client.listingQuestions,
            builder: (context, qs, reload) {
              if (qs.isEmpty) {
                return BkErrorBanner(
                  message: "The venue's form would not load",
                  fix: 'Email alex@blockle.org directly — that is where this '
                      'was going anyway.',
                  onRetry: reload,
                );
              }
              return BkCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final q in qs) ...[
                      BkField(
                        label: q.required ? '${q.label} (required)' : q.label,
                        controller: _ctrl(q.id),
                        hintText: q.hint,
                        maxLines: q.multiline ? 4 : 1,
                        minLines: q.multiline ? 4 : 1,
                        errorText: _missing.contains(q.id)
                            ? 'The venue needs an answer here.'
                            : null,
                        inputFormatters: q.maxLength == null
                            ? null
                            : [LengthLimitingTextInputFormatter(q.maxLength!)],
                        keyboardType: q.id.toLowerCase().contains('email') ||
                                q.id.toLowerCase().contains('contact')
                            ? TextInputType.emailAddress
                            : null,
                        onChanged: (_) {
                          if (_missing.remove(q.id)) setState(() {});
                        },
                      ),
                      BkSpace.gapLg,
                    ],
                    if (_error != null) ...[
                      BkErrorBanner(
                        message: _error!,
                        fix: 'Nothing was sent. Fix the detail above, or email '
                            'alex@blockle.org directly.',
                      ),
                      BkSpace.gapLg,
                    ],
                    if (_reference != null) ...[
                      BkNotice(
                        tone: BkTone.good,
                        iconName: 'check-circle',
                        message: 'Sent. Your reference is $_reference — keep '
                            'it for any follow-up.',
                      ),
                      BkSpace.gapLg,
                    ],
                    BkButton.primary(
                      label: 'Send the application',
                      loading: _busy,
                      onPressed: _busy ? null : () => _submit(qs),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Future<void> _submit(List<ListingQuestion> qs) async {
    final missing = <String>{
      for (final q in qs)
        if (q.required && _ctrl(q.id).text.trim().isEmpty) q.id,
    };
    if (missing.isNotEmpty) {
      setState(() {
        _missing
          ..clear()
          ..addAll(missing);
        _error = missing.length == 1
            ? 'One answer is still missing.'
            : '${missing.length} answers are still missing.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _reference = null;
      _missing.clear();
    });
    try {
      // EVERY question the server defined, keyed by its own id. Nothing is
      // dropped and nothing is invented.
      final body = <String, String>{
        for (final q in qs) q.id: _ctrl(q.id).text.trim(),
      };
      final r = await widget.c.client.applyForListing(body);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _reference =
            (r['reference'] ?? r['id'] ?? r['referenceId'] ?? 'recorded')
                .toString();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '${exSay(e)} — if this keeps failing, email '
            'alex@blockle.org directly.';
        _busy = false;
      });
    }
  }
}

/// The venue's public pages. INFORMATION AND ACCOUNT MANAGEMENT ONLY: nothing
/// here is a purchase, a paid signup or an external payment path, which is what
/// would make an in-app link a review problem.
class _VenueLinks extends StatelessWidget {
  const _VenueLinks();

  static const _links = <(String, String, String)>[
    (
      'All coins + the listing queue',
      'Every market, and what is waiting to be added',
      'https://exchange.blockle.org/coins/'
    ),
    ('blockle.org', 'The project behind the venue', 'https://blockle.org/'),
    ('Support', 'Ask a person', 'https://blockle.org/support'),
    ('Terms', 'What you agree to by trading here', 'https://blockle.org/terms'),
    ('Privacy', 'What is kept, and for how long', 'https://blockle.org/privacy'),
  ];

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BkSectionHeader(
          title: "The venue's pages",
          padding: EdgeInsets.only(bottom: BkSpace.md),
        ),
        BkTileGroup(
          children: [
            for (final l in _links)
              BkTile(
                title: l.$1,
                subtitle: l.$2,
                trailing: const Icon(Icons.open_in_new_rounded,
                    size: 18, color: Bk.textTertiary),
                onTap: () => openExternal(l.$3),
              ),
          ],
        ),
      ],
    );
  }
}
