// screens/exchange/sections/account_section.dart — the session, the second
// factor, and the programmatic keys.
//
// THE SECOND FACTOR IS THE REASON THIS SECTION MATTERS. Without an enrolled
// authenticator the venue refuses every withdrawal and refuses to add a
// withdrawal address, so a user with money on the venue and no authenticator
// cannot get it out. Enrolment lives here and WITHDRAW points at it.
//
// AND IT IS NEVER REPORTED OPTIMISTICALLY. "on" / "not set up" /
// "not reported" are three different states and the third is NOT the second: a
// failed check must never render as "off", because a user told their money is
// unprotected when it is will turn protection off and on again, and a user told
// it IS protected when the check failed will skip enrolling.
//
// WHAT THE PHONE DOES BETTER THAN THE WEB, FOR FREE. `POST /v1/2fa/begin`
// already returns an `otpauth://` URI that exchange.js throws away. Here it is
// offered as a one-tap handoff to whatever authenticator is already installed,
// which is the single biggest ergonomic win this surface has over a desktop.
// Every code field also carries the one-time-code autofill hint, so iOS can
// offer the digits from the keyboard instead of making someone app-switch.
//
// API KEYS ARE KEPT BUT SUBORDINATE. They are a legitimate feature — read or
// read+trade only, never withdrawal, and the venue says so on the route that
// lists them — and revoking one from a phone is exactly the thing you want to
// do away from your desk. What is NOT ported is the HMAC signing spec and the
// three-tab Node/Python/bash samples: reading a signing spec and pasting a
// Node snippet into a VPS on a 390pt screen is a desktop task, and the same
// document is one tap away on the venue's own site.
//
// THE TWO FORMS THAT USED TO UNFOLD IN PLACE — create a key, and (on WITHDRAW)
// add a destination — ARE SHEETS NOW. Each is two fields and one decision,
// which is what a sheet is for, and it leaves one primary button per pane
// instead of three competing ones down a scroll.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../services/exchange_client.dart';
import '../../../services/open_url.dart';
import '../../../state/exchange_controller.dart';
import '../../../state/multichain_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/motion.dart';
import '../../../ui/tokens.dart';
import '../exchange_ui.dart';
import 'panel_kit.dart';
import 'pending_sections.dart';
import 'venue_extras.dart';

class AccountSection extends StatelessWidget {
  const AccountSection({super.key, required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    return ExBody(children: [
      const ExPaneTitle(
        title: 'Account',
        note: 'The exchange has no login of its own — it uses the Blockle '
            'account this app signs in to.',
      ),
      _SessionPanel(c: c),
      BkSpace.gapXl,
      TwoFactorPanel(c: c),
      BkSpace.gapXl,
      // THE VENUE'S OWN DISCLOSURES LIVE HERE, where the web puts them
      // (app.html:782-806 — the reserves table sits inside the Account
      // screen). The gate flags come first because they qualify everything
      // under them: if the venue is not live, the reserves below are a testnet
      // statement. The LIVE/TESTNET pill itself is NOT repeated here: the tab's
      // persistent status row shows it on every section already.
      const BkSectionHeader(
        title: 'Is the venue open for business?',
        subtitle: "The venue's own answer, as it reports it.",
        padding: EdgeInsets.only(bottom: BkSpace.md),
      ),
      VenueStatusCard(c: c),
      BkSpace.gapXl,
      VenueDisclosures(c: c),
    ]);
  }
}

class _SessionPanel extends StatelessWidget {
  const _SessionPanel({required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    if (!c.signedIn) {
      return const ExExplainer(
        title: 'Not signed in',
        body: "Markets, prices, fees and the venue's own figures are public "
            'and work as they are. Balances, orders, deposits and withdrawals '
            'need your Blockle account.',
      );
    }
    return ExAsyncPanel<ExchangeMe>(
      what: 'your session',
      load: c.client.me,
      builder: (context, me, reload) => BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BkKeyValue(label: 'Signed in as', text: fig(me.email)),
            BkKeyValue(
              label: 'Account id',
              // Selectable: it is the one string support will ask for.
              value: SelectableText(fig(me.accountId), style: BkType.mono),
            ),
            BkKeyValue(
              label: 'Two-factor',
              // NULL IS "not reported", a third state. See the file header.
              value: me.twoFactor == null
                  ? const BkBadge(label: 'Not reported', tone: BkTone.warn)
                  : me.twoFactor!
                      ? const BkBadge(label: 'On', tone: BkTone.good)
                      : const BkBadge(label: 'Off', tone: BkTone.bad),
            ),
            BkSpace.gapMd,
            Row(children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'Manage',
                  size: BkButtonSize.compact,
                  icon: Icons.open_in_new_rounded,
                  onPressed: () => openExternal('https://blockle.org/account'),
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: BkButton.secondary(
                  label: 'Sign out',
                  size: BkButtonSize.compact,
                  icon: Icons.logout_rounded,
                  onPressed: () => _signOut(context),
                ),
              ),
            ]),
          ],
        ),
      ),
    );
  }

  Future<void> _signOut(BuildContext context) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Sign out of your Blockle account?',
      message: 'Your exchange balance stays exactly where it is — signing out '
          'only ends this session.',
      consequence: 'The wallet on this device is separate and is not touched.',
      confirmLabel: 'Sign out',
      cancelLabel: 'Stay signed in',
      iconName: 'lock',
    );
    if (!ok || !context.mounted) return;
    final mc = context.read<MultichainController>();
    final ex = context.read<ExchangeController>();
    // The accounts service owns the session; this drops the token the app
    // holds for it. Doing it through MultichainController rather than reaching
    // into the exchange keeps ONE place that knows how this app is signed in.
    if (mc.agentReady) mc.agent.disconnectCopilotAccount();
    await ex.loadAccount();
    await ex.loadBadges();
  }
}

/// Enrol, replace or turn off the authenticator the venue gates withdrawals on.
class TwoFactorPanel extends StatefulWidget {
  const TwoFactorPanel({super.key, required this.c});
  final ExchangeController c;

  @override
  State<TwoFactorPanel> createState() => _TwoFactorPanelState();
}

class _TwoFactorPanelState extends State<TwoFactorPanel> {
  final _confirm = TextEditingController();
  final _current = TextEditingController();

  /// The secret, held only while enrolment is in progress and never stored.
  ({String secret, String uri, String note})? _enrol;

  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  void dispose() {
    _confirm.dispose();
    _current.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.c.signedIn) return const SizedBox.shrink();
    return ExAsyncPanel<bool>(
      what: 'whether a second factor is enrolled',
      // PAUSED while a secret is on screen: a refresh tick must not rebuild
      // this panel out from under someone typing their first code.
      paused: _enrol != null,
      reloadOn: widget.c.refreshTick,
      load: widget.c.client.twoFactorEnrolled,
      builder: (context, enrolled, reload) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkSectionHeader(
            title: 'Authenticator',
            subtitle: 'The venue will not pay anything out, and will not let '
                'you add a withdrawal address, without a code from this.',
            padding: const EdgeInsets.only(bottom: BkSpace.md),
            trailing: enrolled
                ? const BkBadge(label: 'On', tone: BkTone.good, dot: true)
                : const BkBadge(label: 'Not set up', tone: BkTone.bad),
          ),
          if (_enrol != null)
            _EnrolCard(
              enrol: _enrol!,
              code: _confirm,
              busy: _busy,
              error: _error,
              onCancel: () => setState(() {
                _enrol = null;
                _error = null;
                _confirm.clear();
              }),
              onConfirm: () => _doConfirm(reload),
            )
          else
            BkCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!enrolled)
                    const BkNotice(
                      tone: BkTone.warn,
                      iconName: 'unlock',
                      message: 'Nothing is protecting withdrawals on this '
                          'account yet. Set one up and the venue starts '
                          'refusing payouts that do not carry a fresh code.',
                    )
                  else
                    const BkNotice(
                      tone: BkTone.info,
                      iconName: 'lock',
                      message: 'A code is required on EACH withdrawal, not '
                          'once per session, and is spent when used. One code '
                          'cannot buy a window in which an unattended session '
                          'keeps paying out.',
                    ),
                  if (enrolled) ...[
                    BkSpace.gapLg,
                    ExCodeField(
                      controller: _current,
                      label: 'Current code',
                      helper: 'Needed to replace or turn off the one you have '
                          '— it proves you still hold it.',
                      enabled: !_busy,
                    ),
                  ],
                  if (_error != null) ...[
                    BkSpace.gapLg,
                    BkErrorBanner(
                      message: _error!,
                      fix: 'Nothing changed. Check the code your app is '
                          'showing and try again.',
                      onDismiss: () => setState(() => _error = null),
                    ),
                  ],
                  if (_notice != null) ...[
                    BkSpace.gapLg,
                    BkNotice(
                      tone: BkTone.good,
                      iconName: 'check-circle',
                      message: _notice!,
                      onDismiss: () => setState(() => _notice = null),
                    ),
                  ],
                  BkSpace.gapLg,
                  if (!enrolled)
                    BkButton.primary(
                      label: 'Set one up',
                      loading: _busy,
                      onPressed: _busy ? null : () => _begin(null),
                    )
                  else
                    Row(children: [
                      Expanded(
                        child: BkButton.secondary(
                          label: 'Replace',
                          size: BkButtonSize.compact,
                          onPressed: _busy
                              ? null
                              : () => _begin(_current.text.trim()),
                        ),
                      ),
                      BkSpace.hSm,
                      Expanded(
                        child: BkButton.destructive(
                          label: 'Turn it off',
                          size: BkButtonSize.compact,
                          onPressed: _busy ? null : () => _disable(reload),
                        ),
                      ),
                    ]),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _begin(String? currentCode) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final r = await widget.c.client.beginTwoFactor(currentCode: currentCode);
      if (!mounted) return;
      setState(() {
        _enrol = r;
        _busy = false;
      });
      _current.clear();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }

  Future<void> _doConfirm(Future<void> Function() reload) async {
    final code = _confirm.text.trim();
    if (code.length != 6) {
      setState(() => _error = 'Enter the 6-digit code your app is showing.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.c.client.confirmTwoFactor(code);
      if (!mounted) return;
      setState(() {
        _enrol = null;
        _busy = false;
        _notice = 'Armed. Withdrawals will ask for a code from now on.';
      });
      _confirm.clear();
      BkHaptics.success();
      await reload();
      await widget.c.loadBadges();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }

  Future<void> _disable(Future<void> Function() reload) async {
    final code = _current.text.trim();
    if (code.length != 6) {
      setState(() => _error =
          'Turning it off needs a current code — otherwise anyone holding your '
              'session could remove the thing that stops them withdrawing.');
      return;
    }
    final ok = await bkConfirmDestructive(
      context,
      title: 'Turn off your authenticator?',
      message: 'The venue refuses both a withdrawal and a new withdrawal '
          'address without a code.',
      consequence: 'You will not be able to withdraw anything until you set '
          'one up again.',
      confirmLabel: 'Turn it off',
      cancelLabel: 'Keep it on',
    );
    if (!ok || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.c.client.disableTwoFactor(code);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = 'Off. Withdrawals are refused until you set one up again.';
      });
      _current.clear();
      await reload();
      await widget.c.loadBadges();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }
}

/// The secret, shown once, with the otpauth handoff the web leaves on the floor.
class _EnrolCard extends StatelessWidget {
  const _EnrolCard({
    required this.enrol,
    required this.code,
    required this.busy,
    required this.error,
    required this.onCancel,
    required this.onConfirm,
  });

  final ({String secret, String uri, String note}) enrol;
  final TextEditingController code;
  final bool busy;
  final String? error;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    return BkCard(
      tone: BkCardTone.warn,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              BkIconBadge(
                iconName: 'key',
                icon: Icons.vpn_key_outlined,
                color: Bk.statusWarn,
                fill: Bk.statusWarnWash,
              ),
              BkSpace.hMd,
              Expanded(
                child: Text('Shown once', style: BkType.titleSm),
              ),
            ],
          ),
          BkSpace.gapMd,
          Text(
            enrol.note.isEmpty
                ? 'Put this into an authenticator app, then confirm a code to '
                    'arm it. Until you confirm, it is protecting nothing.'
                : enrol.note,
            style: BkType.bodySm,
          ),
          if (enrol.uri.isNotEmpty) ...[
            BkSpace.gapLg,
            BkButton.secondary(
              // ONE TAP, instead of transcribing 32 characters. The URI is the
              // same one a QR code would encode; on a phone the app that reads
              // it is already here, so there is nothing to scan.
              label: 'Open in my authenticator app',
              icon: Icons.app_shortcut_rounded,
              onPressed: () => openExternal(enrol.uri),
            ),
          ],
          BkSpace.gapLg,
          ExCopyBox(
            enrol.secret,
            label: 'Or type this in by hand',
            copyLabel: 'Copy secret',
          ),
          BkSpace.gapLg,
          ExCodeField(
            controller: code,
            label: 'Code from the app',
            helper: 'Six digits. The first one you enter is what arms it.',
            enabled: !busy,
          ),
          if (error != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: error!,
              fix: 'Nothing is armed yet. Wait for the next code and enter '
                  'that one.',
            ),
          ],
          BkSpace.gapLg,
          Row(children: [
            Expanded(
              child: BkButton.secondary(
                label: 'Cancel',
                size: BkButtonSize.compact,
                onPressed: busy ? null : onCancel,
              ),
            ),
            BkSpace.hSm,
            Expanded(
              child: BkButton.primary(
                label: 'Arm it',
                size: BkButtonSize.compact,
                loading: busy,
                onPressed: busy ? null : onConfirm,
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

/// Programmatic keys: list, create, revoke. No key can ever withdraw.
class ApiKeysPanel extends StatefulWidget {
  const ApiKeysPanel({super.key, required this.c});
  final ExchangeController c;

  @override
  State<ApiKeysPanel> createState() => _ApiKeysPanelState();
}

class _ApiKeysPanelState extends State<ApiKeysPanel> {
  bool _busy = false;
  String? _error;

  @override
  Widget build(BuildContext context) {
    if (!widget.c.signedIn) return const SizedBox.shrink();
    return ExAsyncPanel<ApiKeyList>(
      what: 'your API keys',
      reloadOn: widget.c.refreshTick,
      load: widget.c.client.apiKeys,
      builder: (context, v, reload) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkSectionHeader(
            title: 'Your keys',
            subtitle: v.cannotWithdraw
                ? 'Read and trade only — withdrawal is not on the list and '
                    'cannot be added, so a leaked key cannot move money.'
                : null,
            padding: const EdgeInsets.only(bottom: BkSpace.md),
            trailing: BkBadge(label: '${v.liveCount} live'),
          ),
          ExRows(
            emptyHeadline: 'No keys',
            emptyBody: 'Nothing but this app can act on your account. Create '
                'one only when you have code that needs it.',
            emptyIconName: 'key',
            rows: [
              for (final k in v.keys)
                ExRow(
                  title: k.label.isEmpty ? k.keyId : k.label,
                  subtitle: k.keyId,
                  closed: k.revoked,
                  fields: [
                    ('Access', exText(k.scopes.join(', '))),
                    ('Rate limit', exText('${k.ratePerMin}/min')),
                    (
                      'Last used',
                      // "never" is the useful answer here, not an em dash: a
                      // key that has never been used is a key to revoke.
                      exText(k.lastUsedAt == null
                          ? 'never'
                          : exWhen(k.lastUsedAt)),
                    ),
                  ],
                  trailing: k.revoked
                      ? const BkBadge(label: 'Revoked')
                      : BkIconButton(
                          icon: Icons.delete_outline_rounded,
                          tooltip: 'Revoke this key',
                          destructive: true,
                          onPressed: _busy ? null : () => _revoke(k, reload),
                        ),
                ),
            ],
          ),
          if (_error != null) ...[
            BkSpace.gapMd,
            BkErrorBanner(
              message: _error!,
              fix: 'Your keys are unchanged. Try again in a moment.',
              onDismiss: () => setState(() => _error = null),
            ),
          ],
          BkSpace.gapMd,
          BkButton.primary(
            label: 'Create a key',
            icon: Icons.add_rounded,
            onPressed: _busy ? null : () => _openCreate(reload),
          ),
          BkSpace.gapLg,
          BkNotice(
            tone: BkTone.neutral,
            iconName: 'book',
            message: 'Signing a request (the HMAC headers, the string to sign, '
                "the worked examples) is documented on the venue's own site — "
                'it is a desk job, not a phone one.'
                '${v.stringToSign == null ? '' : ' The string to sign is: ${v.stringToSign}.'}',
          ),
          BkSpace.gapSm,
          Align(
            alignment: Alignment.centerLeft,
            child: BkButton.ghost(
              label: 'Open the signing docs',
              icon: Icons.open_in_new_rounded,
              onPressed: () =>
                  openExternal('https://exchange.blockle.org/app.html#/api'),
            ),
          ),
        ],
      ),
    );
  }

  /// The create form is a SHEET: three inputs and one decision.
  Future<void> _openCreate(Future<void> Function() reload) async {
    final created = await bkShowSheet<NewApiKey>(
      context,
      title: 'Create a key',
      subtitle: 'Read, or read and trade. Withdrawal is not on the list and '
          'cannot be added — that is the point of keys existing at all.',
      builder: (ctx) => _CreateKeyForm(submit: _create),
    );
    if (created == null || !mounted) return;
    // A FULL-SCREEN ROUTE, not a sheet. A sheet can be dismissed by an
    // accidental drag, and this secret does not exist anywhere else — the
    // venue will not show it again.
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _SecretScreen(newKey: created),
      fullscreenDialog: true,
    ));
    if (!mounted) return;
    await reload();
    await widget.c.loadBadges();
  }

  /// Returns the key, or the venue's message. The form shows the message.
  Future<({NewApiKey? key, String? error})> _create({
    required String label,
    required List<String> scopes,
    required int ratePerMin,
  }) async {
    try {
      final k = await widget.c.client.createApiKey(
        label: label,
        scopes: scopes,
        ratePerMin: ratePerMin,
      );
      return (key: k, error: null);
    } catch (e) {
      return (key: null, error: exSay(e));
    }
  }

  Future<void> _revoke(ApiKeyRow k, Future<void> Function() reload) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // NO CONFIRM DIALOG, deliberately, matching the web: revoking is the
      // safe direction. The only thing a mistaken revoke costs is making
      // another key, and the thing it prevents is a leaked key still trading.
      await widget.c.client.revokeApiKey(k.keyId);
      if (!mounted) return;
      setState(() => _busy = false);
      BkHaptics.success();
      await reload();
      await widget.c.loadBadges();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = exSay(e);
        _busy = false;
      });
    }
  }
}

/// Label, access, rate limit. Owns its own busy/error state so a refusal shows
/// in the sheet rather than behind it.
class _CreateKeyForm extends StatefulWidget {
  const _CreateKeyForm({required this.submit});

  final Future<({NewApiKey? key, String? error})> Function({
    required String label,
    required List<String> scopes,
    required int ratePerMin,
  }) submit;

  @override
  State<_CreateKeyForm> createState() => _CreateKeyFormState();
}

class _CreateKeyFormState extends State<_CreateKeyForm> {
  final _label = TextEditingController();
  final _rate = TextEditingController(text: '120');
  String _scopes = 'read';
  bool _busy = false;
  String? _error;
  String? _vLabel;
  String? _vRate;

  @override
  void dispose() {
    _label.dispose();
    _rate.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    final label = _label.text.trim();
    final rate = int.tryParse(_rate.text.trim()) ?? 0;
    setState(() {
      _vLabel = label.isEmpty
          ? 'Give the key a label you will recognise later.'
          : null;
      _vRate = (rate < 1 || rate > 1200)
          ? 'Pick a number between 1 and 1200.'
          : null;
      _error = null;
    });
    if (_vLabel != null || _vRate != null) {
      BkHaptics.failure();
      return;
    }
    setState(() => _busy = true);
    final r = await widget.submit(
      label: label,
      scopes: _scopes.split(','),
      ratePerMin: rate,
    );
    if (!mounted) return;
    if (r.key != null) {
      BkHaptics.success();
      Navigator.of(context).pop(r.key);
      return;
    }
    setState(() {
      _error = r.error;
      _busy = false;
    });
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkField(
            label: 'Label',
            controller: _label,
            errorText: _vLabel,
            helper: 'What this key is for — "my ladder bot", not "key 2".',
            inputFormatters: [LengthLimitingTextInputFormatter(64)],
            onChanged: (_) {
              if (_vLabel != null) setState(() => _vLabel = null);
            },
          ),
          BkSpace.gapLg,
          BkSegmented<String>(
            label: 'What it may do',
            value: _scopes,
            onChanged: (v) => setState(() => _scopes = v),
            segments: const [
              BkSegment(value: 'read', label: 'Read only'),
              BkSegment(value: 'read,trade', label: 'Read + trade'),
            ],
          ),
          BkSpace.gapSm,
          const Text(
            'Withdrawal is not on this list and cannot be added.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Requests a minute',
            controller: _rate,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(4),
            ],
            errorText: _vRate,
            helper: '1 to 1200. A per-key runaway stop, not a performance '
                'setting.',
            onChanged: (_) {
              if (_vRate != null) setState(() => _vRate = null);
            },
          ),
          if (_error != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: _error!,
              fix: 'No key was created. Try again in a moment.',
            ),
          ],
          BkSpace.gapLg,
          BkButton.primary(
            label: 'Create the key',
            loading: _busy,
            onPressed: _busy ? null : _go,
          ),
          BkSpace.gapSm,
        ],
      );
}

/// The only time the secret exists outside the venue.
class _SecretScreen extends StatelessWidget {
  const _SecretScreen({required this.newKey});
  final NewApiKey newKey;

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Your new key',
      subtitle: 'This screen is the only place the secret will ever exist.',
      // No back arrow: the one way out is the button that says you saved it.
      showBack: false,
      scrollable: true,
      footer: BkButton.primary(
        label: 'I have saved it',
        onPressed: () => Navigator.of(context).pop(),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkCard(
            tone: BkCardTone.warn,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Row(
                  children: [
                    BkIconBadge(
                      iconName: 'warning',
                      icon: Icons.warning_amber_rounded,
                      color: Bk.statusWarn,
                      fill: Bk.statusWarnWash,
                    ),
                    BkSpace.hMd,
                    Expanded(
                      child: Text('Copy the secret now',
                          style: BkType.titleSm),
                    ),
                  ],
                ),
                BkSpace.gapMd,
                Text(
                  newKey.warning.isEmpty
                      ? 'This is the only time the secret is shown. It is not '
                          'stored anywhere this app or the venue can read it '
                          'back.'
                      : newKey.warning,
                  style: BkType.bodySm,
                ),
              ],
            ),
          ),
          BkSpace.gapLg,
          ExCopyBox(newKey.keyId, label: 'Key id', copyLabel: 'Copy key id'),
          BkSpace.gapLg,
          ExCopyBox(
            newKey.secret,
            label: 'Secret',
            copyLabel: 'Copy secret',
            primary: true,
            verify: 'Paste it straight into your password manager. Nobody can '
                'show it to you again.',
          ),
          BkSpace.gapLg,
          BkCard(
            tone: BkCardTone.nested,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                BkKeyValue(
                    label: 'Access', text: newKey.scopes.join(', ')),
                BkKeyValue(
                    label: 'Rate limit', text: '${newKey.ratePerMin}/min'),
                BkSpace.gapXs,
                // A statement, not a field the venue sent: withdrawal is not a
                // scope that exists for keys, so this is not a setting that
                // could ever read differently.
                const Text('No key can withdraw. That scope does not exist.',
                    style: BkType.caption),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
