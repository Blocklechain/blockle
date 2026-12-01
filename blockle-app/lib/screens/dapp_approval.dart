// dapp_approval.dart — the explicit user-approval screen for a
// `blockle://dapp` relay request (see services/dapp_link.dart).
//
// This is the non-bypassable gate: a CONNECT or a MINT is NEVER resolved
// without the user tapping Approve here, and a MINT is NEVER signed while the
// wallet is locked — the screen prompts for the password first. Rejecting (or
// backing out) returns null, which the handler resolves as "rejected".
//
// It mirrors the in-app browser's approval sheet (browser_tab.dart): a title,
// the requesting app, a short preview, an optional unlock field, inline errors,
// and a Reject / Approve pair. On Approve it unlocks if needed, runs the
// injected [onApprove] (which performs the connect/mint), and pops with the
// approved resolve-body.
//
// PRESENTATION RULES THIS SCREEN OBEYS (it is a security decision, not a form):
//   • WHAT / WHO / WHAT IT PERMITS are legible before anything else: the
//     request kind is the page title, the requesting app is named on the first
//     card, and the permissions are an explicit list — not prose.
//   • The risky option is never the default and never under the thumb. "Not
//     now" is the bottom-most button, where the thumb rests; Approve sits
//     above it. Nothing is pre-selected and nothing auto-approves.
//   • A mint moves funds, so it is announced as irreversible before the tap.

import 'package:flutter/material.dart';

import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';

class DappApprovalScreen extends StatefulWidget {
  const DappApprovalScreen({
    super.key,
    required this.app,
    required this.kind, // 'connect' | 'mint'
    required this.appName,
    required this.payload,
    required this.onApprove,
  });

  final AppState app;
  final String kind;
  final String appName;
  final Map<String, dynamic> payload;

  /// Performs the approved action (connect/mint) and returns the resolve-body.
  /// Only ever called with an unlocked wallet.
  final Future<Map<String, dynamic>> Function() onApprove;

  @override
  State<DappApprovalScreen> createState() => _DappApprovalScreenState();
}

class _DappApprovalScreenState extends State<DappApprovalScreen> {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;
  String? _errorFix;

  bool get _isMint => widget.kind == 'mint';

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  void _fail(String message, String fix) {
    setState(() {
      _busy = false;
      _error = message;
      _errorFix = fix;
    });
    BkHaptics.failure();
  }

  Future<void> _approve() async {
    setState(() {
      _busy = true;
      _error = null;
      _errorFix = null;
    });
    try {
      // MINT signs an on-chain tx → the wallet MUST be unlocked. CONNECT only
      // needs the public address, but we still unlock if the user typed one.
      if (!widget.app.store.isUnlocked) {
        if (_pw.text.isEmpty) {
          _fail('Your wallet is locked',
              'Enter your wallet password above, then approve again.');
          return;
        }
        try {
          await widget.app.store.unlock(_pw.text);
          widget.app.refresh();
        } catch (_) {
          _fail('That password did not unlock the wallet',
              'Check for typos and try again. Nothing has been approved.');
          return;
        }
      }
      final body = await widget.onApprove();
      if (mounted) {
        BkHaptics.success();
        Navigator.pop(context, body);
      }
    } catch (e) {
      _fail(
        _isMint ? "The mint couldn't be completed" : "The connection failed",
        'Nothing was approved. ${e.toString().replaceFirst('Exception: ', '')}',
      );
    }
  }

  void _reject() {
    if (_busy) return;
    Navigator.pop(context, null);
  }

  @override
  Widget build(BuildContext context) {
    // MINT always needs an unlocked wallet to sign; CONNECT only needs the
    // public address but offers inline unlock if the wallet is locked. Either
    // way the field appears exactly when the wallet is currently locked.
    final needsUnlock = !widget.app.store.isUnlocked;
    final name = '${widget.payload['name'] ?? ''}'.trim();
    final cosmetic = '${widget.payload['cosmetic'] ?? ''}'.trim();
    final address = widget.app.store.address;

    return BkScaffold(
      title: _isMint ? 'Mint request' : 'Connect request',
      subtitle: _isMint
          ? 'An app outside the wallet is asking you to sign an on-chain mint.'
          : 'An app outside the wallet is asking for your BLOCK address.',
      // The wallet must stay closed unless the user says otherwise, so backing
      // out is a rejection — which is exactly what popping with null means.
      leading: BkIconButton(
        icon: Icons.close_rounded,
        tooltip: 'Close without approving',
        color: Bk.textSecondary,
        onPressed: _reject,
      ),
      scrollable: true,
      // ORDER IS DELIBERATE: the safe option is bottom-most, in the thumb zone.
      // mainAxisSize.min matters: a sticky footer is laid out with a LOOSE
      // height, so a default Column would stretch over the whole page.
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkButton.primary(
            label: _isMint ? 'Approve and mint' : 'Approve connection',
            loading: _busy,
            onPressed: _busy ? null : _approve,
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Not now',
            onPressed: _busy ? null : _reject,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // WHO IS ASKING.
          BkCard(
            child: Row(
              children: [
                BkIconBadge(
                  iconName: _isMint ? 'sparkle' : 'link',
                  icon: _isMint ? Icons.auto_awesome_rounded : Icons.link_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                  size: 44,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_appLabel, style: BkType.title),
                      const SizedBox(height: BkSpace.xxs),
                      Text(
                        _isMint
                            ? 'Wants to mint a Blockling into your wallet'
                            : 'Wants to connect to your wallet',
                        style: BkType.bodySm,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // WHAT IT PERMITS. A list, so nothing hides inside a paragraph.
          const BkSectionHeader(title: 'What you are allowing'),
          BkCard(
            tone: BkCardTone.nested,
            padding: const EdgeInsets.symmetric(vertical: BkSpace.xs),
            child: Column(
              children: [
                for (final p in _permissions) ...[
                  if (p != _permissions.first) const BkDivider(indent: BkSpace.lg),
                  _Permission(p),
                ],
              ],
            ),
          ),

          if (_isMint) ...[
            const BkSectionHeader(title: 'What gets minted'),
            BkCard(
              child: Column(
                children: [
                  BkKeyValue(
                    label: 'Item',
                    text: name.isEmpty ? 'Unnamed item' : name,
                  ),
                  if (cosmetic.isNotEmpty)
                    BkKeyValue(label: 'Cosmetic', text: cosmetic),
                  const BkKeyValue(
                    label: 'Collection',
                    text: 'BLKG',
                    hint: 'The Blocklings BLOCK-721 collection',
                  ),
                  const BkKeyValue(
                    label: 'Network fee',
                    text: 'Paid in BLOCK',
                    hint: 'A small fee for the Blockle chain to record it',
                  ),
                ],
              ),
            ),
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.warn,
              icon: Icons.warning_amber_rounded,
              message: 'A mint is signed and broadcast immediately. Once it is '
                  'in a block it cannot be undone or refunded.',
            ),
          ],

          // WHICH WALLET. Mono + tabular so the address can be read character
          // by character; labelled so it cannot be mistaken for anything else.
          const BkSectionHeader(title: 'Wallet being used'),
          BkCard(
            tone: BkCardTone.sunken,
            child: address == null || address.isEmpty
                ? const BkEmptyState(
                    compact: true,
                    icon: Icons.account_balance_wallet_outlined,
                    headline: 'No wallet set up yet',
                    body: 'Create or restore a BLOCK wallet first — there is no '
                        'address for this app to connect to.',
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Your BLOCK address', style: BkType.labelSm),
                      const SizedBox(height: BkSpace.sm),
                      SelectableText(address, style: BkType.mono),
                    ],
                  ),
          ),

          if (needsUnlock) ...[
            const BkSectionHeader(title: 'Unlock to continue'),
            BkField(
              label: 'Wallet password',
              controller: _pw,
              obscureText: true,
              helper: _isMint
                  ? 'Needed to sign the mint. Your keys never leave this device.'
                  : 'Your wallet is locked. Unlocking shares nothing extra.',
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _busy ? null : _approve(),
            ),
          ],

          if (_error != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: _error!,
              fix: _errorFix,
              onDismiss: () => setState(() {
                _error = null;
                _errorFix = null;
              }),
            ),
          ],

          BkSpace.gapLg,
          Text(
            _isMint
                ? 'Blockle never signs anything you have not approved on this '
                    'screen.'
                : 'Connecting shares your public address only. It can never '
                    'move funds on its own.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }

  /// The permission list, in plain words — the thing a person actually needs to
  /// read before tapping Approve.
  List<({IconData icon, String title, String body})> get _permissions => _isMint
      ? const [
          (
            icon: Icons.visibility_outlined,
            title: 'See your BLOCK address',
            body: 'So the item can be minted to you.',
          ),
          (
            icon: Icons.edit_note_rounded,
            title: 'Sign one mint transaction',
            body: 'This exact item, once. Not a standing permission.',
          ),
          (
            icon: Icons.local_gas_station_outlined,
            title: 'Spend a network fee',
            body: 'A small amount of BLOCK, paid to the chain.',
          ),
        ]
      : const [
          (
            icon: Icons.visibility_outlined,
            title: 'See your BLOCK address',
            body: 'Your public address and its balance history.',
          ),
          (
            icon: Icons.block_outlined,
            title: 'It cannot move your funds',
            body: 'Every transfer still needs your approval in this wallet.',
          ),
        ];

  String get _appLabel => widget.appName.trim().isEmpty
      ? 'An unidentified app'
      : widget.appName.trim();
}

class _Permission extends StatelessWidget {
  const _Permission(this.p);
  final ({IconData icon, String title, String body}) p;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: BkSpace.md, vertical: BkSpace.md),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: BkSpace.xxs),
              child: Icon(p.icon, size: 18, color: Bk.textSecondary),
            ),
            BkSpace.hMd,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(p.title, style: BkType.titleSm),
                  const SizedBox(height: BkSpace.xxs),
                  Text(p.body, style: BkType.bodySm),
                ],
              ),
            ),
          ],
        ),
      );
}
