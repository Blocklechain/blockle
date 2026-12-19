// for_business_screen.dart — the merchant "For Business" surface in the wallet.
//
// A business account is an ORGANIZATION on the accounts service (see
// services/accounts/src/orgs.js): the owner creates it, invites teammates with
// roles (owner / admin / fulfillment / driver), and submits a fail-closed KYB
// that gates going live. The accounts service owns all RBAC (capability strings)
// and the AI-KYB triage; this screen is the client, reusing the signed-in
// Blockle account (bearer = MultichainController.moonpayBearer) and the shared
// UI kit. Member role-change/remove/leave are not offered because the live
// backend does not expose them yet.
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../multichain/org_client.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'account_auth_screen.dart';

BkTone _roleTone(String role) => role == 'owner' ? BkTone.good : BkTone.neutral;

/// Map a publish-eligibility blob to a tone + short label for a status chip.
(BkTone, String) _publishChip(Map? publish, Map? kyb) {
  final can = publish?['canPublish'] == true;
  if (can) return (BkTone.good, 'Live-eligible');
  final status = (kyb?['status'] as String?) ?? 'pending';
  if (status == 'rejected') return (BkTone.bad, 'KYB rejected');
  if (status == 'needs_review' || status == 'approved') {
    return (BkTone.warn, 'KYB in review');
  }
  if (publish?['cannabisGate'] == true) return (BkTone.warn, 'Operator review');
  return (BkTone.neutral, 'Verify to go live');
}

class ForBusinessScreen extends StatefulWidget {
  const ForBusinessScreen({super.key});
  @override
  State<ForBusinessScreen> createState() => _ForBusinessScreenState();
}

class _ForBusinessScreenState extends State<ForBusinessScreen> {
  final _org = OrgClient();
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _orgs = const [];

  String? get _token => context.read<MultichainController>().moonpayBearer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final token = _token;
    if ((token ?? '').isEmpty) {
      setState(() {
        _loading = false;
        _orgs = const [];
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final orgs = await _org.myOrgs(token!);
      if (!mounted) return;
      setState(() {
        _orgs = orgs;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _signInThenLoad() async {
    final ok = await requireAccount(context,
        reason: 'Sign in to manage your business team on Blockle.');
    if (ok) _load();
  }

  Future<void> _createOrg() async {
    final token = _token;
    if ((token ?? '').isEmpty) return _signInThenLoad();
    final created = await bkShowSheet<bool>(context,
        title: 'Create a business',
        builder: (ctx) => _CreateOrgSheet(org: _org, token: token!));
    if (created == true) _load();
  }

  Future<void> _acceptInvite() async {
    final token = _token;
    if ((token ?? '').isEmpty) return _signInThenLoad();
    final joined = await bkShowSheet<bool>(context,
        title: 'Join a team',
        subtitle: 'Paste the invite link or code from your email.',
        builder: (ctx) => _AcceptInviteSheet(org: _org, token: token!));
    if (joined == true) _load();
  }

  void _openOrg(Map<String, dynamic> org) {
    Navigator.of(context)
        .push(MaterialPageRoute(
            builder: (_) => OrgDetailScreen(
                orgId: org['id'] as String,
                orgName: (org['name'] as String?) ?? 'Business',
                myRole: (org['myRole'] as String?) ?? '')))
        .then((_) => _load());
  }

  @override
  Widget build(BuildContext context) {
    final signedIn = (_token ?? '').isNotEmpty;
    return BkScaffold(
      title: 'For Business',
      subtitle: 'Your business team on Blockle — invite staff, verify, go live.',
      scrollable: true,
      footer: signedIn
          ? BkButton.primary(
              label: 'Create a business',
              icon: Icons.add_business_outlined,
              onPressed: _createOrg)
          : null,
      child: _body(signedIn),
    );
  }

  Widget _body(bool signedIn) {
    if (!signedIn) {
      return BkEmptyState(
        headline: 'Sign in to get started',
        body:
            'A Blockle account holds your business team. Your wallet keys stay on this device.',
        icon: Icons.storefront_outlined,
        actionLabel: 'Sign in',
        onAction: _signInThenLoad,
        secondaryLabel: 'I have an invite',
        onSecondary: _acceptInvite,
      );
    }
    if (_loading) {
      return const Padding(
          padding: EdgeInsets.only(top: BkSpace.xl),
          child: Center(child: BkSkeleton(height: 72)));
    }
    if (_error != null) {
      return BkErrorBanner(
          message: "Couldn't load your businesses",
          fix: _error,
          onDismiss: _load);
    }
    if (_orgs.isEmpty) {
      return BkEmptyState(
        headline: 'No business yet',
        body:
            'Create a business to list a store and build your team, or join one you were invited to.',
        icon: Icons.storefront_outlined,
        actionLabel: 'Create a business',
        onAction: _createOrg,
        secondaryLabel: 'I have an invite',
        onSecondary: _acceptInvite,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(title: 'Your businesses'),
        BkTileGroup(children: [
          for (final org in _orgs)
            Builder(builder: (_) {
              final role = (org['myRole'] as String?) ?? '';
              final (_, label) = _publishChip(
                  (org['publish'] as Map?), (org['kyb'] as Map?));
              return BkTile(
                title: (org['name'] as String?) ?? 'Business',
                subtitle: '${orgRoleLabel(role)} · $label',
                icon: Icons.storefront_outlined,
                trailing: BkBadge(
                    label: orgRoleLabel(role), tone: _roleTone(role)),
                onTap: () => _openOrg(org),
              );
            }),
        ]),
        BkSpace.gapLg,
        BkButton.ghost(
            label: 'Join a team with an invite',
            icon: Icons.mail_outline_rounded,
            onPressed: _acceptInvite),
      ],
    );
  }
}

// ── Org detail: go-live status + KYB + roster + invites ─────────────────────
class OrgDetailScreen extends StatefulWidget {
  const OrgDetailScreen(
      {super.key,
      required this.orgId,
      required this.orgName,
      required this.myRole});
  final String orgId;
  final String orgName;
  final String myRole;
  @override
  State<OrgDetailScreen> createState() => _OrgDetailScreenState();
}

class _OrgDetailScreenState extends State<OrgDetailScreen> {
  final _org = OrgClient();
  bool _loading = true;
  String? _error;
  Map<String, dynamic>? _data;

  String get _token => context.read<MultichainController>().moonpayBearer ?? '';
  String get _myEmail =>
      context.read<MultichainController>().agent.copilotEmail ?? '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final d = await _org.detail(_token, widget.orgId);
      if (!mounted) return;
      setState(() {
        _data = d;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  Map<String, dynamic>? get _org0 =>
      (_data?['org'] as Map?)?.cast<String, dynamic>();
  List? get _caps => _data?['caps'] as List?;
  String get _role => (_org0?['myRole'] as String?) ?? widget.myRole;
  Map? get _kyb => (_data?['kyb'] as Map?) ?? (_org0?['kyb'] as Map?);
  Map? get _publish => _org0?['publish'] as Map?;

  List<Map<String, dynamic>> get _members =>
      ((_data?['members'] as List?) ?? const [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList();

  Future<void> _invite() async {
    final done = await bkShowSheet<bool>(context,
        title: 'Invite a teammate',
        subtitle: 'They get an email link to join ${widget.orgName}.',
        builder: (ctx) =>
            _InviteSheet(org: _org, token: _token, orgId: widget.orgId, myRole: _role));
    if (done == true) _load();
  }

  Future<void> _doKyb() async {
    final done = await bkShowSheet<bool>(context,
        title: 'Verify your business',
        subtitle: 'Required before your store can go live.',
        builder: (ctx) => _KybSheet(
            org: _org,
            token: _token,
            orgId: widget.orgId,
            contactEmail: _myEmail));
    if (done == true) _load();
  }

  Future<void> _manageInvites() async {
    await bkShowSheet<void>(context,
        title: 'Pending invites',
        builder: (ctx) =>
            _InviteListSheet(org: _org, token: _token, orgId: widget.orgId));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: widget.orgName,
      subtitle: 'Your role: ${orgRoleLabel(_role)}',
      scrollable: true,
      footer: hasCap(_caps, 'org:invite')
          ? BkButton.primary(
              label: 'Invite a teammate',
              icon: Icons.person_add_alt_1_outlined,
              onPressed: _invite)
          : null,
      child: _body(),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Padding(
          padding: EdgeInsets.only(top: BkSpace.xl),
          child: Center(child: BkSkeleton(height: 72)));
    }
    if (_error != null) {
      return BkErrorBanner(
          message: "Couldn't load this business", fix: _error, onDismiss: _load);
    }
    final children = <Widget>[];

    // Go-live / KYB status.
    final (tone, label) = _publishChip(_publish, _kyb);
    final reason = (_publish?['reason'] as String?) ?? '';
    children.add(BkNotice(
      message: '$label${reason.isNotEmpty ? ' — $reason' : ''}',
      tone: tone,
      icon: tone == BkTone.good
          ? Icons.verified_outlined
          : Icons.gpp_maybe_outlined,
    ));
    children.add(BkSpace.gapLg);

    if (hasCap(_caps, 'kyb:submit')) {
      final status = (_kyb?['status'] as String?) ?? 'pending';
      final submitted = _kyb?['submittedAt'] != null;
      children.add(BkSectionHeader(
        title: 'Business verification (KYB)',
        subtitle: submitted ? 'Status: ${_statusLabel(status)}' : 'Not submitted',
      ));
      children.add(BkButton.secondary(
        label: submitted ? 'Update verification details' : 'Complete verification',
        icon: Icons.verified_user_outlined,
        onPressed: _doKyb,
      ));
      children.add(BkSpace.gapLg);
    }

    if (hasCap(_caps, 'org:members:view')) {
      children.add(BkSectionHeader(
          title: 'Team',
          subtitle:
              '${_members.length} member${_members.length == 1 ? '' : 's'}'));
      children.add(BkTileGroup(children: [
        for (final m in _members)
          BkTile(
            title: (m['email'] as String?) ?? (m['username'] as String?) ?? '—',
            subtitle: (m['email'] as String?) == _myEmail
                ? 'You'
                : orgRoleBlurb((m['role'] as String?) ?? ''),
            icon: Icons.person_outline_rounded,
            trailing: BkBadge(
                label: orgRoleLabel((m['role'] as String?) ?? ''),
                tone: _roleTone((m['role'] as String?) ?? '')),
          ),
      ]));
    }

    if (hasCap(_caps, 'org:invite')) {
      children.add(BkSpace.gapLg);
      children.add(BkButton.ghost(
          label: 'Manage pending invites',
          icon: Icons.outgoing_mail,
          onPressed: _manageInvites));
    }

    children.add(BkSpace.gapXl);
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: children);
  }

  String _statusLabel(String s) {
    switch (s) {
      case 'approved':
        return 'Approved';
      case 'rejected':
        return 'Rejected';
      case 'needs_review':
        return 'In review';
      default:
        return 'Pending';
    }
  }
}

// ── A tappable attestation row (no kit checkbox exists) ─────────────────────
class _CheckRow extends StatelessWidget {
  const _CheckRow(
      {required this.label, required this.value, required this.onChanged});
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(BkRadius.md),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(value ? Icons.check_box_rounded : Icons.check_box_outline_blank,
              color: value ? Bk.brand : Bk.textSecondary, size: 22),
          const SizedBox(width: BkSpace.sm),
          Expanded(child: Text(label, style: BkType.body)),
        ]),
      ),
    );
  }
}

// ── Sheets ──────────────────────────────────────────────────────────────────
class _CreateOrgSheet extends StatefulWidget {
  const _CreateOrgSheet({required this.org, required this.token});
  final OrgClient org;
  final String token;
  @override
  State<_CreateOrgSheet> createState() => _CreateOrgSheetState();
}

class _CreateOrgSheetState extends State<_CreateOrgSheet> {
  final _name = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.org.createOrg(widget.token, _name.text.trim());
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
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
              message: "Couldn't create it",
              fix: _error,
              onDismiss: () => setState(() => _error = null)),
          BkSpace.gapLg,
        ],
        BkField(
          label: 'Business name',
          controller: _name,
          hintText: 'e.g. Green Leaf Dispensary',
          icon: Icons.storefront_outlined,
          autofocus: true,
          onChanged: (_) => setState(() {}),
        ),
        BkSpace.gapLg,
        BkButton.primary(
          label: 'Create',
          loading: _busy,
          onPressed: _name.text.trim().length < 2 ? null : _submit,
          disabledReason: 'Enter a business name (2+ characters).',
        ),
        BkSpace.gapLg,
      ],
    );
  }
}

class _InviteSheet extends StatefulWidget {
  const _InviteSheet(
      {required this.org,
      required this.token,
      required this.orgId,
      required this.myRole});
  final OrgClient org;
  final String token;
  final String orgId;
  final String myRole;
  @override
  State<_InviteSheet> createState() => _InviteSheetState();
}

class _InviteSheetState extends State<_InviteSheet> {
  final _email = TextEditingController();
  String _role = 'fulfillment';
  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final res =
          await widget.org.invite(widget.token, widget.orgId, _email.text.trim(), _role);
      if (!mounted) return;
      final emailed = res['emailed'] == true;
      if (emailed) {
        Navigator.of(context).pop(true);
      } else {
        // Delivery failed — show the accept link to share manually.
        setState(() {
          _busy = false;
          _notice = 'Invite created, but the email didn\'t send. Share this link: '
              '${res['acceptUrl'] ?? ''}';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = _email.text.trim().contains('@');
    // Only the owner can invite an admin (server-enforced; reflect it in the UI).
    final roles = widget.myRole == 'owner'
        ? kInvitableRoles
        : kInvitableRoles.where((r) => r != 'admin').toList();
    if (!roles.contains(_role)) _role = roles.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) ...[
          BkErrorBanner(
              message: "Couldn't send the invite",
              fix: _error,
              onDismiss: () => setState(() => _error = null)),
          BkSpace.gapLg,
        ],
        if (_notice != null) ...[
          BkNotice(
              message: _notice!,
              tone: BkTone.warn,
              icon: Icons.link_rounded),
          BkSpace.gapLg,
          BkButton.secondary(
              label: 'Done', onPressed: () => Navigator.of(context).pop(true)),
          BkSpace.gapLg,
        ] else ...[
          BkField(
            label: 'Their email',
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            hintText: 'teammate@example.com',
            icon: Icons.alternate_email_rounded,
            autofocus: true,
            onChanged: (_) => setState(() {}),
          ),
          BkSpace.gapLg,
          const Text('Role', style: BkType.labelSm),
          BkSpace.gapXs,
          BkSegmented<String>(
            value: _role,
            onChanged: (v) => setState(() => _role = v),
            segments: [
              for (final r in roles) BkSegment(value: r, label: orgRoleLabel(r)),
            ],
          ),
          BkSpace.gapXs,
          Text(orgRoleBlurb(_role), style: BkType.caption),
          BkSpace.gapLg,
          BkButton.primary(
            label: 'Send invite',
            loading: _busy,
            onPressed: ready ? _submit : null,
            disabledReason: 'Enter a valid email first.',
          ),
          BkSpace.gapLg,
        ],
      ],
    );
  }
}

class _InviteListSheet extends StatefulWidget {
  const _InviteListSheet(
      {required this.org, required this.token, required this.orgId});
  final OrgClient org;
  final String token;
  final String orgId;
  @override
  State<_InviteListSheet> createState() => _InviteListSheetState();
}

class _InviteListSheetState extends State<_InviteListSheet> {
  bool _loading = true;
  List<Map<String, dynamic>> _invites = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final all = await widget.org.invites(widget.token, widget.orgId);
      if (!mounted) return;
      setState(() {
        _invites = all.where((i) => i['status'] == 'pending').toList();
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _revoke(Map<String, dynamic> inv) async {
    try {
      await widget.org.revokeInvite(widget.token, widget.orgId, inv['id'] as String);
      _load();
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
          padding: EdgeInsets.all(BkSpace.lg), child: BkSkeleton(height: 56));
    }
    if (_invites.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: BkSpace.lg),
        child: BkEmptyState(
            headline: 'No pending invites',
            icon: Icons.mark_email_read_outlined,
            compact: true),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BkTileGroup(children: [
          for (final inv in _invites)
            BkTile(
              title: (inv['email'] as String?) ?? '—',
              subtitle: 'Invited as ${orgRoleLabel((inv['role'] as String?) ?? '')}',
              icon: Icons.mark_email_unread_outlined,
              trailing:
                  BkButton.ghost(label: 'Revoke', onPressed: () => _revoke(inv)),
            ),
        ]),
        BkSpace.gapLg,
      ],
    );
  }
}

class _AcceptInviteSheet extends StatefulWidget {
  const _AcceptInviteSheet({required this.org, required this.token});
  final OrgClient org;
  final String token;
  @override
  State<_AcceptInviteSheet> createState() => _AcceptInviteSheetState();
}

class _AcceptInviteSheetState extends State<_AcceptInviteSheet> {
  final _link = TextEditingController();
  bool _busy = false;
  String? _error;
  Map<String, dynamic>? _preview;

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  Future<void> _lookup() async {
    final code = parseInviteCode(_link.text);
    if (code.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _preview = null;
    });
    try {
      final p = await widget.org.previewInvite(code);
      if (!mounted) return;
      setState(() {
        _preview = p;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _accept() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.org.acceptInvite(widget.token, parseInviteCode(_link.text));
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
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
              message: "That invite didn't work",
              fix: _error,
              onDismiss: () => setState(() => _error = null)),
          BkSpace.gapLg,
        ],
        BkField(
          label: 'Invite link or code',
          controller: _link,
          hintText: 'Paste from your email',
          icon: Icons.link_rounded,
          autofocus: true,
          onChanged: (_) => setState(() => _preview = null),
        ),
        BkSpace.gapLg,
        if (_preview != null) ...[
          BkNotice(
            message:
                'Join ${_preview!['orgName']} as ${orgRoleLabel((_preview!['role'] as String?) ?? '')}. Sign in with ${_preview!['email']} to accept.',
            tone: BkTone.good,
            icon: Icons.verified_outlined,
          ),
          BkSpace.gapLg,
          BkButton.primary(label: 'Join', loading: _busy, onPressed: _accept),
        ] else
          BkButton.secondary(
            label: 'Look up invite',
            loading: _busy,
            onPressed: parseInviteCode(_link.text).isEmpty ? null : _lookup,
            disabledReason: 'Paste your invite link or code first.',
          ),
        BkSpace.gapLg,
      ],
    );
  }
}

class _KybSheet extends StatefulWidget {
  const _KybSheet(
      {required this.org,
      required this.token,
      required this.orgId,
      required this.contactEmail});
  final OrgClient org;
  final String token;
  final String orgId;
  final String contactEmail;
  @override
  State<_KybSheet> createState() => _KybSheetState();
}

class _KybSheetState extends State<_KybSheet> {
  final _legalName = TextEditingController();
  final _registrationId = TextEditingController();
  final _address = TextEditingController();
  final _contactName = TextEditingController();
  late final _contactEmail = TextEditingController(text: widget.contactEmail);
  final _licenseNumber = TextEditingController();
  final _licenseState = TextEditingController();
  bool _cannabis = false;
  bool _ownerAttested = false;
  bool _age21 = false;
  bool _cannabisTerms = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _legalName.dispose();
    _registrationId.dispose();
    _address.dispose();
    _contactName.dispose();
    _contactEmail.dispose();
    _licenseNumber.dispose();
    _licenseState.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.org.submitKyb(widget.token, widget.orgId, {
        'legalName': _legalName.text.trim(),
        'registrationId': _registrationId.text.trim(),
        'address': _address.text.trim(),
        'contactName': _contactName.text.trim(),
        'contactEmail': _contactEmail.text.trim(),
        'ownerAttested': _ownerAttested,
        'ageAttested21': _age21,
        'cannabis': _cannabis,
        if (_cannabis) 'licenseNumber': _licenseNumber.text.trim(),
        if (_cannabis) 'licenseState': _licenseState.text.trim(),
        if (_cannabis) 'cannabisTermsAccepted': _cannabisTerms,
      });
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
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
              message: "Couldn't submit verification",
              fix: _error,
              onDismiss: () => setState(() => _error = null)),
          BkSpace.gapLg,
        ],
        BkField(
            label: 'Legal business name',
            controller: _legalName,
            icon: Icons.business_outlined,
            onChanged: (_) => setState(() {})),
        BkSpace.gapMd,
        BkField(
            label: 'Registration / EIN',
            controller: _registrationId,
            onChanged: (_) => setState(() {})),
        BkSpace.gapMd,
        BkField(
            label: 'Business address',
            controller: _address,
            onChanged: (_) => setState(() {})),
        BkSpace.gapMd,
        BkField(
            label: 'Contact name',
            controller: _contactName,
            onChanged: (_) => setState(() {})),
        BkSpace.gapMd,
        BkField(
            label: 'Contact email',
            controller: _contactEmail,
            keyboardType: TextInputType.emailAddress,
            onChanged: (_) => setState(() {})),
        BkSpace.gapMd,
        BkSegmented<bool>(
          value: _cannabis,
          onChanged: (v) => setState(() => _cannabis = v),
          segments: const [
            BkSegment(value: false, label: 'Standard business'),
            BkSegment(value: true, label: 'Cannabis'),
          ],
        ),
        if (_cannabis) ...[
          BkSpace.gapMd,
          BkField(
              label: 'State cannabis license #',
              controller: _licenseNumber,
              onChanged: (_) => setState(() {})),
          BkSpace.gapMd,
          BkField(
              label: 'License state (2-letter)',
              controller: _licenseState,
              hintText: 'MN',
              onChanged: (_) => setState(() {})),
          _CheckRow(
              label:
                  'I accept the Blockle Cannabis Merchant Terms & Agreements.',
              value: _cannabisTerms,
              onChanged: (v) => setState(() => _cannabisTerms = v)),
        ],
        BkSpace.gapSm,
        _CheckRow(
            label: 'I am 21 or older.',
            value: _age21,
            onChanged: (v) => setState(() => _age21 = v)),
        _CheckRow(
            label:
                'As an owner, I attest this information is accurate and I am authorized to submit it.',
            value: _ownerAttested,
            onChanged: (v) => setState(() => _ownerAttested = v)),
        BkSpace.gapMd,
        Text(
          _cannabis
              ? 'Cannabis verification requires operator review and a recorded license — your store will not go live automatically.'
              : 'We review your details to approve your business for the marketplace.',
          style: BkType.caption,
        ),
        BkSpace.gapLg,
        BkButton.primary(
          label: 'Submit verification',
          loading: _busy,
          onPressed: _ownerAttested ? _submit : null,
          disabledReason: 'Complete the required fields and the owner attestation.',
        ),
        BkSpace.gapLg,
      ],
    );
  }
}
