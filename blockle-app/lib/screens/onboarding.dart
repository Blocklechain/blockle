import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../services/device_auth.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import '../widgets/blockle_3d_logo.dart';

void _toRoot(BuildContext c) => Navigator.of(c).popUntil((r) => r.isFirst);

/// First run. One obvious primary path (create), one quiet alternative
/// (import), and three honest lines about what this app is — no marketing, no
/// numbers, nothing that could be mistaken for a balance.
class OnboardingScreen extends StatelessWidget {
  const OnboardingScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      scrollable: true,
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkButton.primary(
            label: 'Create a new wallet',
            icon: Icons.add_rounded,
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const CreateWalletScreen())),
          ),
          BkSpace.gapSm,
          BkButton.ghost(
            label: 'I already have a wallet — import it',
            expand: true,
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const ImportWalletScreen())),
          ),
        ],
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(child: Blockle3DLogo(size: 168)),
          BkSpace.gapMd,
          Text('Blockle', style: BkType.display),
          BkSpace.gapSm,
          Text(
            'A self-custody wallet for the BLOCK chain, with a dApp browser, '
            'an exchange and trading built in.',
            style: BkType.body,
          ),
          BkSpace.gapXl,
          BkTileGroup(
            children: [
              BkTile(
                iconName: 'key',
                title: 'Your keys stay on this phone',
                subtitle:
                    'Created on-device and sealed with a password you choose. '
                    'No account, no server holding your funds.',
              ),
              BkTile(
                iconName: 'shield',
                title: 'Post-quantum signatures',
                subtitle:
                    'BLOCK transactions are signed with ML-DSA-44 (FIPS 204).',
              ),
              BkTile(
                iconName: 'block',
                title: 'One app for the whole chain',
                subtitle:
                    'Balances, send and receive, dApps, trading and the '
                    'exchange — in one place.',
              ),
            ],
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }
}

class CreateWalletScreen extends StatefulWidget {
  const CreateWalletScreen({super.key});
  @override
  State<CreateWalletScreen> createState() => _CreateWalletScreenState();
}

class _CreateWalletScreenState extends State<CreateWalletScreen> {
  final _label = TextEditingController();
  final _pw = TextEditingController();
  final _pw2 = TextEditingController();
  bool _busy = false;

  /// A failure from the engine — shown as a banner with what to do next.
  String? _error;

  /// Per-field problems, so the message sits next to the thing to fix.
  String? _pwError;
  String? _pw2Error;

  bool get _ready => _pw.text.length >= 8 && _pw.text == _pw2.text;

  @override
  void dispose() {
    _label.dispose();
    _pw.dispose();
    _pw2.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    if (_pw.text.length < 8) {
      setState(() => _pwError = 'Use at least 8 characters.');
      return;
    }
    if (_pw.text != _pw2.text) {
      setState(() => _pw2Error = 'These two do not match — retype them.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _pwError = null;
      _pw2Error = null;
    });
    final app = context.read<AppState>();
    try {
      await app.store.create(_pw.text, label: _label.text.trim());
      await app.syncWalletFlag();
      if (mounted) {
        _toRoot(context);
        bkSnack(context, 'Wallet created',
            tone: BkTone.good,
            fix: 'Back it up now: Settings → Back up & export keys.');
      }
    } catch (e) {
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Create wallet',
      subtitle:
          'Your keys are generated on this device and sealed with the password '
          'you choose here.',
      scrollable: true,
      footer: BkButton.primary(
        label: 'Create wallet',
        loading: _busy,
        onPressed: _ready && !_busy ? _create : null,
        disabledReason:
            'Choose a password of at least 8 characters and type it twice.',
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: "That wallet couldn't be created",
              fix: 'Try again. If it keeps failing, restart Blockle — nothing '
                  'has been saved yet.',
              detail: _error,
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          const BkNotice(
            message: 'Back this wallet up as soon as it exists. Without a '
                'backup file, losing this phone loses the wallet — nobody can '
                'restore it for you.',
            tone: BkTone.warn,
            iconName: 'warning',
          ),
          BkSpace.gapXl,
          BkField(
            label: 'Wallet name (optional)',
            controller: _label,
            hintText: 'Main wallet',
            textInputAction: TextInputAction.next,
            helper: 'Only you see this. It keeps several wallets apart.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Password',
            controller: _pw,
            obscureText: true,
            errorText: _pwError,
            helper: 'At least 8 characters. This password unlocks the wallet '
                'on this device — it cannot be reset.',
            textInputAction: TextInputAction.next,
            onChanged: (_) => setState(() => _pwError = null),
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Confirm password',
            controller: _pw2,
            obscureText: true,
            errorText: _pw2Error,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() => _pw2Error = null),
            onSubmitted: (_) {
              if (_ready && !_busy) _create();
            },
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }
}

class ImportWalletScreen extends StatefulWidget {
  const ImportWalletScreen({super.key});
  @override
  State<ImportWalletScreen> createState() => _ImportWalletScreenState();
}

class _ImportWalletScreenState extends State<ImportWalletScreen> {
  Map<String, dynamic>? _file;
  String _fileName = '';
  final _filePw = TextEditingController();
  final _newPw = TextEditingController();
  final _label = TextEditingController();
  bool _busy = false;
  String? _error;
  String? _pwError;

  bool get _needsFilePw =>
      _file != null && _file!['format'] == 'blockle-wallet' && _file!['crypto'] != null;

  bool get _ready => _file != null && _newPw.text.length >= 8;

  @override
  void dispose() {
    _filePw.dispose();
    _newPw.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    final res = await FilePicker.platform.pickFiles(withData: true, type: FileType.any);
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;
    try {
      final text = utf8.decode(f.bytes!);
      setState(() {
        _file = jsonDecode(text) as Map<String, dynamic>;
        _fileName = f.name;
        _error = null;
      });
    } catch (_) {
      setState(() => _error = 'That file is not a valid wallet JSON.');
    }
  }

  Future<void> _import() async {
    if (_file == null) {
      setState(() => _error = 'Pick a wallet file first.');
      return;
    }
    if (_newPw.text.length < 8) {
      setState(() => _pwError = 'Use at least 8 characters.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _pwError = null;
    });
    final app = context.read<AppState>();
    try {
      final res = await app.store.importFile(_file!,
          filePassword: _needsFilePw ? _filePw.text : null,
          newPassword: _newPw.text,
          label: _label.text.trim());
      await app.syncWalletFlag();
      if (mounted) {
        _toRoot(context);
        bkSnack(context, 'Imported ${res['mode']} wallet', tone: BkTone.good);
      }
    } catch (e) {
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final picked = _file != null;
    return BkScaffold(
      title: 'Import wallet',
      subtitle: 'Bring in a Blockle wallet file, a desktop wallet.json, or raw '
          'ML-DSA key material.',
      scrollable: true,
      footer: BkButton.primary(
        label: 'Import wallet',
        loading: _busy,
        onPressed: _ready && !_busy ? _import : null,
        disabledReason: picked
            ? 'Set a password of at least 8 characters for this device.'
            : 'Choose a wallet file first.',
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            BkErrorBanner(
              message: "That wallet couldn't be imported",
              fix: 'Check you picked the right file and that the file password '
                  'is correct, then try again.',
              detail: _error,
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          const BkSectionHeader(
            title: 'Wallet file',
            subtitle: 'A file that holds a secret key imports with full '
                'signing control; a public-only file imports as watch-only.',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkCard(
            padding: EdgeInsets.zero,
            tone: picked ? BkCardTone.brand : BkCardTone.raised,
            child: BkTile(
              iconName: picked ? 'check-circle' : 'download',
              title: picked ? _fileName : 'Choose wallet file',
              subtitle: picked
                  ? 'Tap to choose a different file'
                  : 'Pick the .json file you backed up or exported',
              onTap: _pick,
            ),
          ),
          if (_needsFilePw) ...[
            BkSpace.gapLg,
            BkField(
              label: "This file's current password",
              controller: _filePw,
              obscureText: true,
              helper: 'The password the file was sealed with on the other '
                  'device.',
              textInputAction: TextInputAction.next,
            ),
          ],
          BkSpace.gapXl,
          const BkSectionHeader(
            title: 'On this device',
            padding: EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkField(
            label: 'Wallet name (optional)',
            controller: _label,
            hintText: 'Imported wallet',
            textInputAction: TextInputAction.next,
          ),
          BkSpace.gapLg,
          BkField(
            label: 'New password for this device',
            controller: _newPw,
            obscureText: true,
            errorText: _pwError,
            helper: 'At least 8 characters. It unlocks the wallet here and '
                'does not change the original file.',
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() => _pwError = null),
            onSubmitted: (_) {
              if (_ready && !_busy) _import();
            },
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }
}

class UnlockScreen extends StatefulWidget {
  const UnlockScreen({super.key});
  @override
  State<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<UnlockScreen> {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    setState(() { _busy = true; _error = null; });
    final app = context.read<AppState>();
    final mc = context.read<MultichainController>();
    try {
      await app.store.unlock(_pw.text);
      // Best-effort: bring the multi-chain vault + AI agent back with the same
      // password (auto-reconnects enabled channels). BLOCK works regardless.
      await mc.onAppUnlock(_pw.text);
      app.refresh();
    } catch (_) {
      setState(() {
        _error = 'That password did not match. Check caps lock, then try '
            'again.';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.read<AppState>();
    return BkScaffold(
      title: 'Welcome back',
      subtitle: 'Enter your password to unlock the wallets on this device.',
      // The ONE destructive control on this screen lives up here, as far from
      // a resting thumb as the layout allows. See [_confirmReset].
      actions: [
        BkButton.ghost(
          label: 'Reset app',
          onPressed: () => _confirmReset(context, app),
        ),
      ],
      scrollable: true,
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BkButton.primary(
            label: 'Unlock',
            iconName: 'unlock',
            loading: _busy,
            onPressed: _busy ? null : _unlock,
          ),
          BkSpace.gapSm,
          BkButton.ghost(
            label: 'Import another wallet',
            expand: true,
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const ImportWalletScreen())),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Center(child: Blockle3DLogo(size: 148)),
          BkSpace.gapXl,
          BkField(
            label: 'Password',
            controller: _pw,
            obscureText: true,
            autofocus: true,
            errorText: _error,
            icon: Icons.lock_outline_rounded,
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) {
              if (!_busy) _unlock();
            },
          ),
          BkSpace.gapLg,
          const BkNotice(
            message: 'Blockle cannot reset this password for you — it is what '
                'your keys are sealed with.',
            iconName: 'lock',
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }

  /// Erase everything — behind the phone's own lock.
  ///
  /// THIS IS THE MOST DESTRUCTIVE ACTION IN THE APP and it sits on the
  /// UNLOCK screen, so before this gate existed it did not even require the
  /// wallet to be unlocked: anyone holding the phone could wipe every wallet
  /// in two taps. If the seed is not backed up, that is the funds gone.
  ///
  /// Order matters. The warning is shown FIRST, so the user knows what they
  /// are authenticating for before the system sheet appears — a passcode
  /// prompt with no context invites a reflexive thumb.
  Future<void> _confirmReset(BuildContext context, AppState app) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Reset the app?',
      message: 'This erases every wallet stored on this device. Only do it if '
          'you have backed up your wallet files.',
      consequence: 'Without a backup file the funds cannot be recovered — not '
          'by you, and not by Blockle.',
      confirmLabel: 'Continue — ask for my passcode',
      cancelLabel: 'Keep my wallets',
    );
    if (!ok || !context.mounted) return;

    final auth = await DeviceAuth.instance
        .confirm('Confirm it is you before erasing every wallet on this '
            'device. This cannot be undone.');
    if (!context.mounted) return;

    switch (auth) {
      case DeviceAuthResult.ok:
        break;
      case DeviceAuthResult.denied:
        // Say nothing more. A denied check is the gate working.
        bkSnack(context, 'Nothing was erased',
            tone: BkTone.warn,
            fix: 'The device check did not pass. Your wallets are untouched.');
        return;
      case DeviceAuthResult.unavailable:
        // No passcode on the phone, so there is nothing to check against.
        // Neither silently allowing nor permanently refusing is right, so
        // fall back to something deliberate enough that it cannot be a
        // mis-tap.
        final typed = await _typeToErase(context);
        if (typed != true) return;
    }
    if (!context.mounted) return;

    await app.store.reset();
    await app.syncWalletFlag();
  }

  /// The no-device-lock fallback: type the word, in full.
  Future<bool?> _typeToErase(BuildContext context) {
    final c = TextEditingController();
    return bkShowSheet<bool>(
      context,
      title: 'No passcode on this phone',
      subtitle: 'Blockle cannot check that it is you, so this takes a '
          'deliberate step instead.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkNotice(
            message: 'Setting a passcode or Face ID protects your wallet from '
                'anyone who picks up your phone.',
            tone: BkTone.warn,
            iconName: 'warning',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Type ERASE to confirm',
            controller: c,
            hintText: 'ERASE',
            autofocus: true,
            mono: true,
            helper: 'This erases every wallet on this device.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: ValueListenableBuilder<TextEditingValue>(
        valueListenable: c,
        builder: (ctx, v, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BkButton.destructive(
              label: 'Erase every wallet',
              onPressed: v.text.trim().toUpperCase() == 'ERASE'
                  ? () => Navigator.of(ctx).pop(true)
                  : null,
              disabledReason: 'Type ERASE in the box above first.',
            ),
            BkSpace.gapSm,
            // The SAFE option sits bottom-most, where the thumb rests.
            BkButton.secondary(
              label: 'Keep my wallets',
              onPressed: () => Navigator.of(ctx).pop(false),
            ),
          ],
        ),
      ),
    );
  }
}
