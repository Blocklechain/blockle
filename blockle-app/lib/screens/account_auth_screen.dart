// account_auth_screen.dart — the shared Blockle-account SIGN IN / SIGN UP screen
// and the [requireAccount] gate. Any page that needs a signed-in account calls
// `await requireAccount(context)`; if the user isn't signed in it pushes this
// screen (not a dead end), and returns whether they ended up signed in.
//
// Presentation is built entirely on the shared kit (lib/ui/*): one segmented
// control picks the mode, the fields are labelled above, and the single primary
// action lives in the scaffold footer where a thumb reaches it.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

/// True if a Blockle account session is active; otherwise push the sign-in /
/// sign-up screen and return whether the user signed in. [reason] is shown at
/// the top so the user knows why sign-in is needed.
Future<bool> requireAccount(BuildContext context, {String? reason}) async {
  final mc = context.read<MultichainController>();
  if ((mc.moonpayBearer ?? '').isNotEmpty) return true;
  final ok = await Navigator.of(context).push<bool>(
    MaterialPageRoute(builder: (_) => AccountAuthScreen(reason: reason)),
  );
  return ok == true && (mc.moonpayBearer ?? '').isNotEmpty;
}

class AccountAuthScreen extends StatefulWidget {
  const AccountAuthScreen({super.key, this.reason});
  final String? reason;
  @override
  State<AccountAuthScreen> createState() => _AccountAuthScreenState();
}

class _AccountAuthScreenState extends State<AccountAuthScreen> {
  bool _signUp = false;
  bool _busy = false;
  bool _showPassword = false;
  String? _error;
  String? _notice;
  String? _emailError;
  String? _passwordError;
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _username = TextEditingController();
  final _totp = TextEditingController();

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _username.dispose();
    _totp.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final mc = context.read<MultichainController>();
    final email = _email.text.trim();
    final pw = _password.text;
    if (!email.contains('@') || pw.isEmpty) {
      setState(() {
        _error = null;
        _emailError = email.contains('@')
            ? null
            : 'Enter the email address you use for Blockle.';
        _passwordError = pw.isEmpty ? 'Enter your password.' : null;
      });
      return;
    }
    if (_signUp && pw.length < 10) {
      setState(() {
        _error = null;
        _emailError = null;
        _passwordError = 'Use at least 10 characters.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _emailError = null;
      _passwordError = null;
    });
    try {
      if (_signUp) {
        final msg = await mc.agent.createCopilotAccount(email, pw,
            username: _username.text.trim().isEmpty ? null : _username.text.trim());
        if (!mounted) return;
        // Sign-up needs email verification before a session — flip to sign-in.
        setState(() {
          _busy = false;
          _signUp = false;
          _notice = msg;
        });
      } else {
        await mc.agent.connectCopilotAccount(email, pw,
            totp: _totp.text.trim().isEmpty ? null : _totp.text.trim());
        if (!mounted) return;
        // The caller (requireAccount) re-reads moonpayBearer after we pop.
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  bool get _ready =>
      _email.text.trim().contains('@') && _password.text.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final reason = widget.reason;
    return BkScaffold(
      title: _signUp ? 'Create your account' : 'Sign in',
      subtitle: _signUp
          ? 'An account syncs your plan and bot settings. Your wallet keys never leave this device.'
          : 'Sign in to your Blockle account. Your wallet keys stay on this device.',
      scrollable: true,
      footer: BkButton.primary(
        label: _signUp ? 'Create account' : 'Sign in',
        loading: _busy,
        onPressed: _ready ? _submit : null,
        disabledReason: 'Enter your email and password first.',
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if ((reason ?? '').isNotEmpty) ...[
            BkNotice(message: reason!, icon: Icons.lock_outline_rounded),
            BkSpace.gapLg,
          ],
          BkSegmented<bool>(
            value: _signUp,
            onChanged: (v) => setState(() {
              _signUp = v;
              _error = null;
              _notice = null;
              _emailError = null;
              _passwordError = null;
            }),
            segments: const [
              BkSegment(value: false, label: 'Sign in'),
              BkSegment(value: true, label: 'Create account'),
            ],
          ),
          BkSpace.gapLg,
          if (_notice != null) ...[
            BkNotice(
              message: _notice!,
              tone: BkTone.good,
              icon: Icons.mark_email_read_outlined,
              onDismiss: () => setState(() => _notice = null),
            ),
            BkSpace.gapLg,
          ],
          if (_error != null) ...[
            BkErrorBanner(
              message: _signUp
                  ? "Couldn't create your account"
                  : "Couldn't sign you in",
              fix: _error,
              onDismiss: () => setState(() => _error = null),
            ),
            BkSpace.gapLg,
          ],
          BkField(
            label: 'Email',
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.next,
            enabled: !_busy,
            autofocus: true,
            hintText: 'you@example.com',
            errorText: _emailError,
            icon: Icons.alternate_email_rounded,
            onChanged: (_) => setState(() => _emailError = null),
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Password',
            controller: _password,
            obscureText: !_showPassword,
            enabled: !_busy,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) {
              if (_ready && !_busy) _submit();
            },
            helper: _signUp ? 'At least 10 characters.' : null,
            errorText: _passwordError,
            icon: Icons.lock_outline_rounded,
            onChanged: (_) => setState(() => _passwordError = null),
            trailing: BkIconButton(
              icon: _showPassword
                  ? Icons.visibility_off_outlined
                  : Icons.visibility_outlined,
              tooltip: _showPassword ? 'Hide password' : 'Show password',
              color: Bk.textSecondary,
              onPressed: () => setState(() => _showPassword = !_showPassword),
            ),
          ),
          BkSpace.gapLg,
          if (_signUp)
            BkField(
              label: 'Public handle (optional)',
              controller: _username,
              enabled: !_busy,
              hintText: 'How others see you on leaderboards',
              helper: 'You can add or change this later.',
            )
          else
            BkField(
              label: 'Two-factor code (optional)',
              controller: _totp,
              keyboardType: TextInputType.number,
              enabled: !_busy,
              hintText: '000000',
              mono: true,
              helper: 'Only needed if you turned on two-factor authentication.',
            ),
          BkSpace.gapXl,
          Text(
            _signUp
                ? 'Creating an account sends you a verification email. Once you '
                    'confirm it, come back here and sign in.'
                : 'No account yet? Switch to Create account above — it is free.',
            style: BkType.caption,
          ),
          BkSpace.gapLg,
        ],
      ),
    );
  }
}
