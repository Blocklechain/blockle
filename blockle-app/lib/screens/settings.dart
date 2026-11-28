import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/wallet.dart';
import '../state/app_state.dart';
import '../services/local_notifications.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'drip_screen.dart';
import 'onboarding.dart';
import 'wallet_export_screen.dart';
import '../state/dev_settings.dart';
import 'developer_screen.dart';

/// Settings: the wallets on this device first (that is where the keys live),
/// then security and backup, then everything else. Every group is a
/// [BkTileGroup] so the page reads as a few decisions instead of two dozen
/// loose rows.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  List<WalletInfo> _wallets = [];
  bool _loading = true;
  String? _walletsError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// Reads the wallet list. Called once from [initState] and again by
  /// pull-to-refresh; the skeleton only shows on the FIRST pass, because the
  /// refresh control is its own progress indicator.
  Future<void> _load() async {
    // `read` (never `watch`) so this is safe to call from initState.
    final store = context.read<AppState>().store;
    try {
      final w = await store.list();
      if (!mounted) return;
      setState(() {
        _wallets = w;
        _walletsError = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _walletsError = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final mc = context.watch<MultichainController>();
    final dev = context.watch<DevSettings>();

    return BkScaffold(
      title: 'Settings',
      subtitle: 'Your wallets, your keys, and how this app behaves.',
      scrollable: true,
      onRefresh: _load,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ---- wallets -------------------------------------------------
          const BkSectionHeader(
            title: 'Wallets on this device',
            subtitle: 'The active wallet is the one that signs.',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          if (_walletsError != null)
            BkErrorBanner(
              message: "Couldn't read the wallets on this device",
              fix: 'Pull down to try again. Nothing was changed.',
              detail: _walletsError,
              onRetry: _load,
            )
          else if (_loading)
            BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 2))
          else if (_wallets.isEmpty)
            const BkCard(
              padding: EdgeInsets.zero,
              child: BkEmptyState(
                compact: true,
                iconName: 'key',
                headline: 'No wallets yet',
                body: 'Create one, or import a wallet file you backed up '
                    'elsewhere.',
              ),
            )
          else
            BkTileGroup(
              children: [for (final w in _wallets) _walletTile(app, w)],
            ),
          BkSpace.gapMd,
          Row(
            children: [
              Expanded(
                child: BkButton.secondary(
                  label: 'New wallet',
                  icon: Icons.add_rounded,
                  size: BkButtonSize.compact,
                  onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const CreateWalletScreen()))
                      .then((_) => _load()),
                ),
              ),
              BkSpace.hSm,
              Expanded(
                child: BkButton.secondary(
                  label: 'Import',
                  icon: Icons.file_download_outlined,
                  size: BkButtonSize.compact,
                  onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const ImportWalletScreen()))
                      .then((_) => _load()),
                ),
              ),
            ],
          ),

          // ---- security + backup ---------------------------------------
          const BkSectionHeader(title: 'Security & backup'),
          BkTileGroup(
            footer: 'A backup is the only way to recover a wallet if this '
                'phone is lost. Blockle holds no copy of your keys.',
            children: [
              BkTile(
                iconName: 'lock',
                title: 'Lock wallet now',
                subtitle: 'Asks for your password again before anything signs',
                onTap: () {
                  app.store.lock();
                  app.refresh();
                },
              ),
              BkTile(
                iconName: 'key',
                title: 'Back up & export keys',
                subtitle: 'Recovery phrase, per-chain keys, and a BTC/LTC/DOGE '
                    'wallet.dat — behind the security gate',
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const ExportSecretsScreen()),
                ),
              ),
            ],
          ),

          // ---- Blockle account -----------------------------------------
          const BkSectionHeader(
            title: 'Blockle account',
            subtitle: 'Optional. It syncs settings, never your keys.',
          ),
          _accountSection(mc),

          // ---- free BLOCK ----------------------------------------------
          const BkSectionHeader(title: 'Free BLOCK'),
          BkTileGroup(
            children: [
              BkTile(
                iconName: 'gift',
                title: 'Blockle Drip',
                subtitle: 'Claim free BLOCK once every 24 hours',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const DripScreen()),
                ),
              ),
            ],
          ),

          // ---- notifications -------------------------------------------
          const BkSectionHeader(title: 'Notifications'),
          BkTileGroup(
            children: [
              BkTile(
                icon: Icons.notifications_active_outlined,
                title: 'Bot notifications',
                subtitle: 'Get a banner when your trading bots act',
                chevron: false,
                trailing: BkButton(
                  label: 'Allow',
                  variant: BkButtonVariant.secondary,
                  size: BkButtonSize.compact,
                  expand: false,
                  onPressed: _askNotifications,
                ),
              ),
            ],
          ),

          // ---- connected apps ------------------------------------------
          const BkSectionHeader(
            title: 'Connected apps',
            subtitle: 'Sites allowed to ask this wallet for a signature.',
          ),
          if (app.connectedOrigins.isEmpty)
            const BkCard(
              padding: EdgeInsets.zero,
              child: BkEmptyState(
                compact: true,
                iconName: 'plug',
                headline: 'No sites connected',
                body: 'When you connect a dApp in the in-app browser it will '
                    'appear here, and you can disconnect it at any time.',
              ),
            )
          else
            BkTileGroup(
              children: [
                for (final o in app.connectedOrigins)
                  BkTile(
                    iconName: 'globe',
                    title: o,
                    subtitle: 'Can ask you to approve signatures',
                    chevron: false,
                    trailing: BkButton(
                      label: 'Disconnect',
                      variant: BkButtonVariant.ghost,
                      size: BkButtonSize.compact,
                      expand: false,
                      onPressed: () {
                        app.revokeSite(o);
                        bkSnack(context, 'Disconnected $o',
                            fix: 'It must ask again before it can request a '
                                'signature.');
                      },
                    ),
                  ),
              ],
            ),

          // ---- developer -----------------------------------------------
          const BkSectionHeader(title: 'Developer'),
          BkTileGroup(
            footer: 'Off by default. Leaving developer mode puts every chain '
                'back on mainnet.',
            children: [
              BkTile(
                icon: Icons.code_rounded,
                title: 'Developer mode',
                subtitle: 'Unlocks developer tools and per-chain testnets',
                chevron: false,
                onTap: () => _setDevMode(!dev.devMode),
                trailing: Switch(
                  value: dev.devMode,
                  onChanged: _setDevMode,
                ),
              ),
              if (dev.devMode)
                BkTile(
                  icon: Icons.terminal_rounded,
                  title: 'Developer tools',
                  subtitle: 'RPC console · testnets · price probe · addresses '
                      '· liquidity',
                  onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const DeveloperScreen())),
                ),
            ],
          ),

          // ---- about ---------------------------------------------------
          const BkSectionHeader(title: 'About'),
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BkKeyValue(
                  label: 'Network',
                  hint: 'Where this app reads the BLOCK chain from',
                  text: app.chain.apiBase,
                  mono: true,
                ),
                const BkDivider(),
                const BkKeyValue(
                  label: 'Signatures',
                  hint: 'How BLOCK transactions are signed',
                  text: 'ML-DSA-44 (FIPS 204)',
                ),
                const BkDivider(),
                const BkKeyValue(
                  label: 'Custody',
                  hint: 'Who can move your funds',
                  text: 'You only',
                ),
              ],
            ),
          ),
          BkSpace.gapXl,
        ],
      ),
    );
  }

  Future<void> _setDevMode(bool v) async {
    await context.read<DevSettings>().setDevMode(v);
    // Leaving dev mode returns every chain to mainnet (never strand a normal
    // user on a testnet).
    if (!v && mounted) {
      await context.read<MultichainController>().clearAllTestnets();
    }
  }

  Future<void> _askNotifications() async {
    final ok = await LocalNotifications.instance.requestPermission();
    if (!mounted) return;
    if (ok) {
      bkSnack(context, 'Notifications are on',
          tone: BkTone.good, fix: 'Your bots will keep you posted.');
    } else {
      bkSnack(context, 'Notifications are still off',
          tone: BkTone.warn,
          fix: 'Turn them on for Blockle in your phone’s Settings → '
              'Notifications.');
    }
  }

  // =========================================================================
  // Blockle account
  // =========================================================================

  Widget _accountSection(MultichainController mc) {
    final email = mc.agent.copilotEmail;
    if (email == null) {
      return BkTileGroup(
        footer: 'Signing in syncs your plan, copy-trade configs and encrypted '
            'backup. Your keys never leave this device either way.',
        children: [
          BkTile(
            icon: Icons.login_rounded,
            title: 'Sign in to your Blockle account',
            subtitle: 'Optional — the wallet works fully without one',
            onTap: _accountSignIn,
          ),
        ],
      );
    }
    return BkTileGroup(
      children: [
        BkTile(
          iconName: 'check-circle',
          title: email,
          subtitle: 'Signed in — every feature is included free',
          chevron: false,
          trailing: BkButton(
            label: 'Sign out',
            variant: BkButtonVariant.ghost,
            size: BkButtonSize.compact,
            expand: false,
            onPressed: () {
              mc.agent.disconnectCopilotAccount();
              setState(() {});
              bkSnack(context, 'Signed out of your Blockle account');
            },
          ),
        ),
        BkTile(
          iconName: 'warning',
          title: 'Delete this account',
          subtitle: 'Removes the account and its server-side data. Your '
              'on-device wallet is not touched.',
          destructive: true,
          onTap: () => _deleteAccount(mc),
        ),
      ],
    );
  }

  /// Permanently delete the signed-in Blockle account (App Store requirement for
  /// apps with account creation). Confirms + re-authenticates with the password;
  /// the on-device self-custody wallet is NOT touched (it is never stored on the
  /// server — manage it under Wallets).
  Future<void> _deleteAccount(MultichainController mc) async {
    final done = await bkShowSheet<bool>(
      context,
      title: 'Delete account',
      subtitle: 'This cannot be undone.',
      builder: (_) => _DeleteAccountSheet(mc: mc),
    );
    if (done == true && mounted) {
      setState(() {});
      bkSnack(context, 'Your Blockle account was deleted',
          tone: BkTone.good,
          fix: 'Your on-device wallet and funds are untouched.');
    }
  }

  Future<void> _accountSignIn() async {
    final mc = context.read<MultichainController>();
    final ok = await bkShowSheet<bool>(
      context,
      title: 'Sign in',
      subtitle: 'Your Blockle account — not your wallet password.',
      builder: (_) => _SignInSheet(mc: mc),
    );
    if (ok == true && mounted) {
      setState(() {});
      bkSnack(context, 'Signed in to your Blockle account', tone: BkTone.good);
    }
  }

  // =========================================================================
  // wallet rows
  // =========================================================================

  Widget _walletTile(AppState app, WalletInfo w) {
    // One badge, never two: a watch-only wallet CANNOT sign, so that fact has
    // to survive even when the wallet is the active one.
    final tag = w.active
        ? (w.watchOnly ? 'Active · watch-only' : 'Active')
        : (w.watchOnly ? 'Watch-only' : null);
    return BkTile(
      leading: BkIconBadge(
        icon: w.active
            ? Icons.radio_button_checked_rounded
            : Icons.radio_button_unchecked_rounded,
        color: w.active ? Bk.brand : Bk.textSecondary,
        fill: w.active ? Bk.brandWash : Bk.bgRaised2,
      ),
      title: w.label,
      subtitle: w.address,
      chevron: false,
      // One tap makes a wallet active — it used to take two (menu, then
      // "Make active"). Everything else is behind the "…" sheet.
      onTap: w.active
          ? null
          : () async {
              await app.store.select(w.id);
              app.refresh();
              await _load();
              if (mounted) bkSnack(context, '${w.label} is now the active wallet');
            },
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tag != null)
            BkBadge(
              label: tag,
              tone: w.active ? BkTone.brand : BkTone.neutral,
              dot: w.active,
            ),
          BkIconButton(
            icon: Icons.more_horiz_rounded,
            tooltip: 'More options for ${w.label}',
            color: Bk.textSecondary,
            onPressed: () => _walletOptions(app, w),
          ),
        ],
      ),
    );
  }

  Future<void> _walletOptions(AppState app, WalletInfo w) async {
    await bkShowSheet<void>(
      context,
      title: w.label,
      subtitle: w.watchOnly
          ? 'Watch-only — it can receive and be viewed, but not sign.'
          : 'Can sign transactions when unlocked.',
      builder: (sheetCtx) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            tone: BkCardTone.sunken,
            child: BkKeyValue(label: 'Address', text: w.address, mono: true),
          ),
          BkSpace.gapLg,
          BkTileGroup(
            children: [
              if (!w.active)
                BkTile(
                  iconName: 'check',
                  title: 'Make this the active wallet',
                  subtitle: 'New transactions will be signed by it',
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    await app.store.select(w.id);
                    app.refresh();
                    await _load();
                  },
                ),
              BkTile(
                iconName: 'warning',
                title: 'Remove from this device',
                subtitle: 'Deletes its keys from this phone',
                destructive: true,
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await _removeWallet(app, w);
                },
              ),
            ],
          ),
          BkSpace.gapSm,
        ],
      ),
    );
  }

  Future<void> _removeWallet(AppState app, WalletInfo w) async {
    if (!mounted) return;
    final ok = await bkConfirmDestructive(
      context,
      title: 'Remove ${w.label}?',
      message: 'This deletes the wallet and its keys from this phone.',
      consequence: w.watchOnly
          ? 'It only watched an address, so nothing spendable is lost — you '
              'can add it again any time.'
          : 'Without a backup file this wallet and anything in it cannot be '
              'recovered.',
      confirmLabel: 'Remove wallet',
      cancelLabel: 'Keep it',
    );
    if (!ok) return;
    await app.store.remove(w.id);
    await app.syncWalletFlag();
    await _load();
    if (mounted) bkSnack(context, 'Removed ${w.label}');
  }
}

// ===========================================================================
// sheets
// ===========================================================================

/// Sign in to a Blockle account. Keeps its own busy/error state so the sheet's
/// primary button can show a spinner without rebuilding the page behind it.
class _SignInSheet extends StatefulWidget {
  const _SignInSheet({required this.mc});
  final MultichainController mc;
  @override
  State<_SignInSheet> createState() => _SignInSheetState();
}

class _SignInSheetState extends State<_SignInSheet> {
  final _email = TextEditingController();
  final _pw = TextEditingController();
  final _totp = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _pw.dispose();
    _totp.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.mc.agent.connectCopilotAccount(
        _email.text.trim(),
        _pw.text,
        totp: _totp.text.trim().isEmpty ? null : _totp.text.trim(),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = _email.text.trim().isNotEmpty && _pw.text.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) ...[
          BkErrorBanner(
            message: "That sign-in didn't go through",
            fix: 'Check the email and password, then try again.',
            detail: _error,
          ),
          BkSpace.gapLg,
        ],
        BkField(
          label: 'Email',
          controller: _email,
          autofocus: true,
          keyboardType: TextInputType.emailAddress,
          textInputAction: TextInputAction.next,
          onChanged: (_) => setState(() {}),
        ),
        BkSpace.gapLg,
        BkField(
          label: 'Account password',
          controller: _pw,
          obscureText: true,
          textInputAction: TextInputAction.next,
          helper: 'Not the password that unlocks your wallet.',
          onChanged: (_) => setState(() {}),
        ),
        BkSpace.gapLg,
        BkField(
          label: 'Two-factor code',
          controller: _totp,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.done,
          hintText: '000000',
          mono: true,
          helper: 'Only if you turned two-factor on for this account.',
          onSubmitted: (_) {
            if (ready && !_busy) _submit();
          },
        ),
        BkSpace.gapXl,
        BkButton.primary(
          label: 'Sign in',
          loading: _busy,
          onPressed: ready && !_busy ? _submit : null,
          disabledReason: 'Enter your email and account password first.',
        ),
        BkSpace.gapSm,
      ],
    );
  }
}

/// Permanently delete the Blockle account. Re-authenticates with the account
/// password; the destructive button is the only red thing here and it is
/// disabled until a password is typed.
class _DeleteAccountSheet extends StatefulWidget {
  const _DeleteAccountSheet({required this.mc});
  final MultichainController mc;
  @override
  State<_DeleteAccountSheet> createState() => _DeleteAccountSheetState();
}

class _DeleteAccountSheetState extends State<_DeleteAccountSheet> {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.mc.agent.deleteCopilotAccount(_pw.text);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) ...[
          BkErrorBanner(
            message: "The account wasn't deleted",
            fix: 'Check your account password and try again.',
            detail: _error,
          ),
          BkSpace.gapLg,
        ],
        const BkNotice(
          message: 'This deletes your Blockle account and its server-side data '
              '(profile, sessions, saved bots). It cannot be undone.',
          tone: BkTone.bad,
          iconName: 'warning',
        ),
        BkSpace.gapMd,
        const BkNotice(
          message: 'Your on-device wallet and funds are self-custody and are '
              'NOT deleted — remove those under Wallets if you want to.',
          iconName: 'shield',
        ),
        BkSpace.gapXl,
        BkField(
          label: 'Confirm your account password',
          controller: _pw,
          obscureText: true,
          autofocus: true,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) {
            if (_pw.text.isNotEmpty && !_busy) _submit();
          },
        ),
        BkSpace.gapXl,
        BkButton.destructive(
          label: 'Delete account forever',
          loading: _busy,
          onPressed: _pw.text.isNotEmpty && !_busy ? _submit : null,
          disabledReason: 'Type your account password first.',
        ),
        BkSpace.gapSm,
        // The SAFE option sits bottom-most, where the thumb rests.
        BkButton.secondary(
          label: 'Keep my account',
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
        ),
        BkSpace.gapSm,
      ],
    );
  }
}
