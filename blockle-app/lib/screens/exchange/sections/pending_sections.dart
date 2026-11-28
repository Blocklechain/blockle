// screens/exchange/sections/pending_sections.dart — the routing names the shell
// uses, the venue's gate card, and THE SHARED KIT BRIDGE the money sections are
// built out of.
//
// NOTHING IN HERE IS A PLACEHOLDER ANY MORE. Each of these classes is the name
// the rail's content switch routes to, and each now renders the real screen
// from its own file: withdraw_section.dart, ladders_section.dart,
// fees_section.dart, account_section.dart, and — for the venue's disclosures —
// venue_extras.dart.
//
// THE NAMES ARE KEPT ON PURPOSE rather than renamed at the call site. They are
// the seam between the shell and the sections, and a rename would be a change
// to the shell's switch for no behavioural gain.
//
// WHY THE SHARED BRIDGE LIVES HERE. The money sections (balances, deposit,
// withdraw, fees, orders, account, venue) are PANES inside the exchange shell,
// not pages: the shell owns the app bar, the rail and the status strip, so they
// cannot use `BkScaffold`. Everything else they draw comes from
// `lib/ui/components.dart` — but a pane still needs a heading, a label/value row
// list, a copyable address and a picker, and six files hand-rolling those four
// shapes is exactly what the design system exists to prevent. They are
// assembled out of kit components and kit tokens only, and imported by the
// sections. There is no new palette, no new spacing scale and no restyled kit
// widget anywhere in this file.
//
// THE ROW LIST ITSELF NOW LIVES IN panel_kit.dart, with the loader — one
// sub-kit file, one row list ([ExRows]), so the ladders pane and the six panes
// around it cannot drift into two visual languages again. What is left here is
// the value formatters, the state-word tone, the copy box and the picker.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../exchange_ui.dart';
import 'account_section.dart';
import 'fees_section.dart';
import 'ladders_section.dart';
import 'venue_extras.dart';
import 'withdraw_section.dart';

// ===========================================================================
// THE SHARED KIT BRIDGE
// ===========================================================================

/// A pane's heading: what this screen is, and one line of what it is for.
///
/// The pane's equivalent of `BkScaffold(title:, subtitle:)` — the shell owns the
/// app bar, so the title has to live in the content. [BkSectionHeader] is the
/// smaller sibling for a group INSIDE a pane.
class ExPaneTitle extends StatelessWidget {
  const ExPaneTitle({
    super.key,
    required this.title,
    this.note,
    this.trailing,
  });

  final String title;

  /// One short line, in plain words, saying what the pane is for.
  final String? note;

  /// A badge or a count. Keep it to one.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: BkSpace.xs, bottom: BkSpace.lg),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: BkType.title),
                  if ((note ?? '').isNotEmpty) ...[
                    BkSpace.gapXs,
                    Text(note!, style: BkType.bodySm),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[BkSpace.hMd, trailing!],
          ],
        ),
      );
}

/// A figure in a row's value slot: tabular, right-aligned, em dash when the
/// venue did not say.
Widget exText(Object? v, {Color? color, bool emphasize = false}) => Text(
      fig(v),
      textAlign: TextAlign.right,
      style: BkType.amount.copyWith(
        color: color,
        fontWeight: emphasize ? FontWeight.w800 : null,
      ),
    );

/// A short address / id in a row's value slot.
Widget exMono(Object? v) => Text(
      fig(v),
      textAlign: TextAlign.right,
      style: BkType.mono,
    );

/// A reason, a caveat or a footnote under a row.
Widget exNote(String text, {Color? color}) => Text(
      text,
      style: BkType.caption.copyWith(color: color),
    );

/// The tone a venue state word deserves. Unknown states are reported AS
/// THEMSELVES in a neutral-caution tone rather than bucketed into something
/// they are not.
BkTone exStateTone(String state) => switch (state.toLowerCase()) {
      'credited' || 'confirmed' || 'filled' || 'open' || 'matched' => BkTone.good,
      'pending' || 'confirming' || 'sending' || 'queued' => BkTone.warn,
      'rejected' || 'failed' || 'closed' || 'cancelled' => BkTone.bad,
      _ => BkTone.warn,
    };

/// A long value a person has to copy, and check character by character before
/// they send money to it.
///
/// Wrapping and selectable, never ellipsised: a 95-character address that is
/// cut off is an address nobody can check against their own wallet, and checking
/// it is the only defence against a clipboard-swapping attack.
class ExCopyBox extends StatelessWidget {
  const ExCopyBox(
    this.value, {
    super.key,
    this.label,
    this.copyLabel = 'Copy',
    this.primary = false,
    this.verify,
  });

  final String value;

  /// Plain-language label above the box ("Deposit address", "Memo / tag").
  final String? label;
  final String copyLabel;

  /// Make copying the pane's primary action. One per pane.
  final bool primary;

  /// One line telling the reader what to check before they use it.
  final String? verify;

  @override
  Widget build(BuildContext context) {
    void copy() {
      Clipboard.setData(ClipboardData(text: value));
      bkSnack(
        context,
        '${label ?? 'Value'} copied',
        tone: BkTone.good,
        fix: 'Paste it into the app you are sending from, then check it matches '
            'what is on this screen.',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if ((label ?? '').isNotEmpty) ...[
          Text(label!, style: BkType.labelSm),
          BkSpace.gapSm,
        ],
        BkCard(
          tone: BkCardTone.sunken,
          radius: BkRadius.md,
          padding: const EdgeInsets.all(BkSpace.md),
          child: SelectableText(value, style: BkType.mono),
        ),
        if ((verify ?? '').isNotEmpty) ...[
          BkSpace.gapSm,
          Text(verify!, style: BkType.caption),
        ],
        BkSpace.gapSm,
        if (primary)
          BkButton.primary(
            label: copyLabel,
            icon: Icons.copy_rounded,
            onPressed: copy,
          )
        else
          Align(
            alignment: Alignment.centerLeft,
            child: BkButton.secondary(
              label: copyLabel,
              size: BkButtonSize.compact,
              expand: false,
              icon: Icons.copy_rounded,
              onPressed: copy,
            ),
          ),
      ],
    );
  }
}

/// One option in an [exPick] sheet.
class ExPickOption {
  const ExPickOption({
    required this.value,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.enabled = true,
  });

  final String value;
  final String title;
  final String? subtitle;
  final Widget? leading;

  /// A badge saying why this one cannot be chosen ("Closed").
  final Widget? trailing;

  /// A choice that cannot be made is SHOWN and disabled, with its reason —
  /// hiding it looks like the chain does not exist.
  final bool enabled;
}

/// Pick one value from a list, in a sheet.
///
/// Replaces a `DropdownButtonFormField`: a dropdown on a 299pt pane either
/// overflows or ellipsises the one thing being chosen, and it cannot carry a
/// logo, a second line or a "closed" badge next to the option it applies to.
Future<String?> exPick(
  BuildContext context, {
  required String title,
  String? subtitle,
  required List<ExPickOption> options,
  String? selected,
}) =>
    bkShowSheet<String>(
      context,
      title: title,
      subtitle: subtitle,
      builder: (ctx) => BkTileGroup(
        children: [
          for (final o in options)
            BkTile(
              title: o.title,
              subtitle: o.subtitle,
              leading: o.leading,
              enabled: o.enabled,
              trailing: o.trailing ??
                  (o.value == selected
                      ? const Icon(Icons.check_rounded,
                          size: 20, color: Bk.brand)
                      : null),
              chevron: false,
              onTap: o.enabled ? () => Navigator.of(ctx).pop(o.value) : null,
            ),
        ],
      ),
    );

/// The labelled row that opens an [exPick] sheet. 52pt tall, so it clears the
/// iOS minimum with room to spare.
class ExChoiceRow extends StatelessWidget {
  const ExChoiceRow({
    super.key,
    required this.label,
    required this.value,
    this.sub,
    this.leading,
    this.badge,
    this.onTap,
  });

  /// Plain-language label above the control ("Asset", "Network").
  final String label;
  final String value;
  final String? sub;
  final Widget? leading;
  final Widget? badge;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding:
                const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
            child: Text(label, style: BkType.labelSm),
          ),
          BkCard(
            tone: BkCardTone.nested,
            radius: BkRadius.md,
            onTap: onTap,
            semanticLabel: '$label: $value',
            padding: const EdgeInsets.symmetric(
                horizontal: BkSpace.md, vertical: BkSpace.md),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: BkSpace.tap - 24),
              child: Row(
                children: [
                  if (leading != null) ...[leading!, BkSpace.hSm],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(value,
                            style: BkType.titleSm,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        if ((sub ?? '').isNotEmpty) ...[
                          const SizedBox(height: BkSpace.xxs),
                          Text(sub!,
                              style: BkType.caption,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                        ],
                      ],
                    ),
                  ),
                  if (badge != null) ...[BkSpace.hSm, badge!],
                  if (onTap != null) ...[
                    const SizedBox(width: BkSpace.xs),
                    const Icon(Icons.expand_more_rounded,
                        size: 20, color: Bk.textTertiary),
                  ],
                ],
              ),
            ),
          ),
        ],
      );
}

/// The six-digit authenticator code.
///
/// THE ONE INPUT IN THESE PANES THAT IS NOT [BkField], and only for a reason
/// that matters on a phone: it needs `autofillHints: [oneTimeCode]` so iOS can
/// offer the code straight from the keyboard instead of making someone switch
/// apps, memorise six digits and switch back — and the kit's field does not
/// expose that argument yet. Everything about how it LOOKS is the kit's own
/// tokens (same fill, border, radius, label, helper and error treatment), so it
/// is indistinguishable from a [BkField] on screen. If `autofillHints` is ever
/// added to `BkField`, this should be deleted in favour of it.
class ExCodeField extends StatelessWidget {
  const ExCodeField({
    super.key,
    required this.controller,
    this.label = 'Authenticator code',
    this.helper,
    this.errorText,
    this.enabled = true,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final String? helper;
  final String? errorText;
  final bool enabled;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final hasError = (errorText ?? '').isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
          child: Text(label, style: BkType.labelSm),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: enabled ? Bk.bgRaised2 : Bk.bgSunken,
            borderRadius: BorderRadius.circular(BkRadius.md),
            border: Border.all(
              color: hasError ? Bk.statusBad : Bk.borderStrong,
              width: hasError ? 1.4 : 1,
            ),
          ),
          child: TextField(
            controller: controller,
            enabled: enabled,
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.done,
            autofillHints: const [AutofillHints.oneTimeCode],
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            onChanged: onChanged,
            style: BkType.amount,
            cursorColor: Bk.brand,
            decoration: const InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              errorBorder: InputBorder.none,
              hintText: '000000',
              hintStyle: TextStyle(color: Bk.textTertiary),
              counterText: '',
              contentPadding: EdgeInsets.symmetric(
                  horizontal: BkSpace.lg, vertical: BkSpace.md),
            ),
          ),
        ),
        if (hasError)
          Padding(
            padding: const EdgeInsets.only(
                left: BkSpace.xs, top: BkSpace.sm, right: BkSpace.xs),
            child: Row(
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
                      style: BkType.bodySm.copyWith(color: Bk.statusBad)),
                ),
              ],
            ),
          )
        else if ((helper ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(
                left: BkSpace.xs, top: BkSpace.sm, right: BkSpace.xs),
            child: Text(helper!, style: BkType.caption),
          ),
      ],
    );
  }
}

/// A quiet explainer card: a heading and a short paragraph. Reaches for a card
/// rather than a notice because it is standing context, not a state.
class ExExplainer extends StatelessWidget {
  const ExExplainer({super.key, required this.title, required this.body});
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) => BkCard(
        tone: BkCardTone.nested,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: BkType.titleSm),
            BkSpace.gapSm,
            Text(body, style: BkType.bodySm),
          ],
        ),
      );
}

// ===========================================================================
// THE SHELL'S ROUTING NAMES
// ===========================================================================

/// WITHDRAW. See withdraw_section.dart for the flow, the quote, the per-request
/// code and the allowlist panel — which ship together, because the venue
/// refuses a destination that is not on the list and no other client can add
/// one.
class WithdrawPending extends StatelessWidget {
  const WithdrawPending({super.key, this.c});

  /// Optional so the shell may pass the controller it already holds, or not.
  final ExchangeController? c;

  @override
  Widget build(BuildContext context) =>
      WithdrawSection(c: c ?? context.read<ExchangeController>());
}

/// LADDERS — the web's liquidity screen. Deliberately not called "Liquidity":
/// that word and the water-drop glyph are the app's own top-level Blockle
/// Liquidity tab, and reusing either here would read as the other product.
class LaddersPending extends StatelessWidget {
  const LaddersPending({super.key, this.c});
  final ExchangeController? c;

  @override
  Widget build(BuildContext context) =>
      LaddersSection(c: c ?? context.read<ExchangeController>());
}

/// The maker/taker tiles plus the published per-asset, per-chain withdrawal
/// schedule with the asset the network fee is paid in.
class FeesPending extends StatelessWidget {
  const FeesPending({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) => FeesSection(c: c);
}

/// The session panel, the authenticator enrolment WITHDRAW depends on, and the
/// venue's own disclosures.
class AccountPending extends StatelessWidget {
  const AccountPending({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) => AccountSection(c: c);
}

/// LIST A COIN — its own screen, as on the web. The form is the SERVER'S: the
/// questions come from /public/listing-questions, so the app never invents a
/// field the venue does not ask for. No account needed, which is also the
/// web's rule.
class ListingSection extends StatelessWidget {
  const ListingSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) => ExBody(children: [
        const ExPaneTitle(
          title: 'List a coin',
          note: 'Ask the venue to add a market. The questions are the '
              "venue's own, and anyone may apply.",
        ),
        ListingApplication(c: c),
      ]);
}

/// API — programmatic keys: list, create, revoke. NO KEY CAN EVER WITHDRAW,
/// which is the first thing the panel says.
class ApiSection extends StatelessWidget {
  const ApiSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) => ExBody(children: [
        const ExPaneTitle(
          title: 'API',
          note: 'Keys for reading your account and placing orders from your '
              'own code. None of them can withdraw.',
        ),
        ApiKeysPanel(c: c),
      ]);
}

/// THE VENUE'S GATES, as the venue itself reports them.
///
/// Retained as a widget because the Account screen composes it, and because a
/// `blockle://exchange/venue` deep link still resolves (to Account) rather
/// than dropping someone on Markets.
class VenueStatusCard extends StatelessWidget {
  const VenueStatusCard({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    final s = c.status;
    if (s == null) {
      return BkErrorBanner(
        message: c.marketsError == null
            ? "The venue has not said whether it is open"
            : "Couldn't reach the exchange",
        fix: c.marketsError == null
            ? 'Pull to refresh, or try again in a moment. Nothing here says '
                'anything about your funds.'
            : 'Check your connection, then try again. Nothing here says '
                'anything about your funds.',
        detail: c.marketsError,
        onRetry: () async => c.loadMarkets(),
      );
    }
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // NO SECOND LIVE/TESTNET PILL HERE. The tab's persistent status row
          // already carries it on EVERY section, and saying it twice on one
          // screen invites the reading that they are two different facts.
          Text(s.network, style: BkType.titleSm),
          BkSpace.gapMd,
          _Flag('Open for trading', s.live),
          _Flag('Mainnet enabled', s.mainnetEnabled),
          _Flag('Legal review complete', s.legalReviewCompleted),
          if (!s.tradable) ...[
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.warn,
              iconName: 'lock',
              message: 'Until every line above is yes, the order form stays '
                  'switched off. A trading screen that looks operational on a '
                  'venue that is not is the kind of thing people lose money to.',
            ),
          ],
        ],
      ),
    );
  }
}

class _Flag extends StatelessWidget {
  const _Flag(this.label, this.on);
  final String label;
  final bool on;

  @override
  Widget build(BuildContext context) => BkKeyValue(
        label: label,
        value: BkBadge(
          label: on ? 'Yes' : 'No',
          tone: on ? BkTone.good : BkTone.bad,
          iconName: on ? 'check' : 'x',
        ),
      );
}

/// The "more here in a later step" card, for a section that already has
/// something real above it.
class ExPlaceholderBody extends StatelessWidget {
  const ExPlaceholderBody({super.key, required this.willInclude});
  final List<String> willInclude;

  @override
  Widget build(BuildContext context) {
    return BkCard(
      tone: BkCardTone.nested,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              BkIconBadge(
                  iconName: 'construction', icon: Icons.construction_outlined),
              BkSpace.hMd,
              Expanded(
                child: Text('More here in a later step',
                    style: BkType.titleSm),
              ),
            ],
          ),
          BkSpace.gapMd,
          for (final w in willInclude)
            Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.xs),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 5),
                    child: Icon(Icons.circle,
                        size: 4, color: Bk.textTertiary),
                  ),
                  BkSpace.hSm,
                  Expanded(child: Text(w, style: BkType.bodySm)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
