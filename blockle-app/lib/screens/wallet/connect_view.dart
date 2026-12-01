// connect_view.dart — the CONNECT surface (docs/design/wallet "CONNECT").
// WalletConnect v2 sessions list + paste-link connect, plus the proposal review
// sheet. Every dApp signing request is gated through the SHARED security confirm
// sheet (wired in WalletController.wcRequestCtx) — a DANGER forces the explicit
// confirm and nothing auto-signs. The paste path validates through the real
// WC core (rejects v1 / malformed). Read-only; the core holds no keys.
//
// Presentation is built on lib/ui/components.dart: the link goes in a labelled
// field with Paste built in, "Connect" sits in a sticky footer within thumb
// reach, a bad link reports the problem AND the fix on the field itself, and
// disconnecting is confirmed rather than firing from a bare ✕.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

class ConnectView extends StatefulWidget {
  const ConnectView({super.key});
  @override
  State<ConnectView> createState() => _ConnectViewState();
}

class _ConnectViewState extends State<ConnectView> {
  final _uri = TextEditingController();
  late Future<List<Map<String, dynamic>>> _future;
  String? _error;
  String? _ok;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _future = context.read<WalletController>().sessions();
  }

  @override
  void dispose() {
    _uri.dispose();
    super.dispose();
  }

  void _reload() => setState(() {
        _future = context.read<WalletController>().sessions();
      });

  Future<void> _connect() async {
    final uri = _uri.text.trim();
    setState(() {
      _error = null;
      _ok = null;
    });
    if (uri.isEmpty) {
      setState(() => _error =
          'Paste the WalletConnect link first — it starts with "wc:" and ends '
          'in "@2".');
      return;
    }
    setState(() => _busy = true);
    try {
      await context.read<WalletController>().pairUri(uri);
      if (!mounted) return;
      setState(() {
        _ok = 'Pairing accepted — approve the dApp’s session request when it '
            'arrives.';
        _uri.clear();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error =
          '${'$e'.replaceFirst('Invalid argument(s): ', '')} — copy a fresh '
          'link from the dApp and paste it again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.lg),
            children: [
              const BkSectionHeader(
                title: 'Connect a dApp',
                subtitle: 'Choose “WalletConnect” on the site, then paste the '
                    'link it shows you.',
                padding: EdgeInsets.only(bottom: BkSpace.md),
              ),
              BkField(
                label: 'WalletConnect link',
                controller: _uri,
                mono: true,
                showPaste: true,
                enabled: !_busy,
                hintText: 'wc:…@2',
                errorText: _error,
                helper: 'Nothing is signed by connecting — every later request '
                    'still needs your approval.',
                textInputAction: TextInputAction.go,
                onSubmitted: (_) => _connect(),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
              if (_ok != null) ...[
                BkSpace.gapMd,
                BkNotice(
                  message: _ok!,
                  tone: BkTone.good,
                  icon: Icons.check_circle_outline_rounded,
                  onDismiss: () => setState(() => _ok = null),
                ),
              ],
              BkSpace.gapXl,
              const BkSectionHeader(
                title: 'Connected dApps',
                padding: EdgeInsets.only(bottom: BkSpace.sm),
              ),
              FutureBuilder<List<Map<String, dynamic>>>(
                future: _future,
                builder: (context, snap) {
                  if (snap.hasError) {
                    return BkErrorBanner(
                      message: "Couldn't list your connections",
                      fix: 'Try again — your existing sessions are unaffected.',
                      detail: '${snap.error}',
                      onRetry: () async => _reload(),
                    );
                  }
                  if (snap.connectionState != ConnectionState.done) {
                    return BkCard(
                      padding: EdgeInsets.zero,
                      child: BkSkeleton.tiles(count: 2),
                    );
                  }
                  final sessions = snap.data ?? const [];
                  if (sessions.isEmpty) {
                    return const BkEmptyState(
                      headline: 'Nothing connected',
                      body: 'Sites you connect appear here, with a way to cut '
                          'them off at any time.',
                      iconName: 'link',
                    );
                  }
                  return BkTileGroup(
                    children: [
                      for (final s in sessions) _sessionRow(s),
                    ],
                  );
                },
              ),
              BkSpace.gapXl,
              const BkNotice(
                message: 'dApps are untrusted. Every signing request needs '
                    'your explicit approval and runs the security check first '
                    '— nothing auto-signs.',
                tone: BkTone.neutral,
                iconName: 'shield',
              ),
            ],
          ),
        ),
        BkFooterBar(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _uri,
            builder: (_, v, __) => BkButton.primary(
              label: 'Connect',
              icon: Icons.link_rounded,
              loading: _busy,
              onPressed: v.text.trim().isEmpty ? null : _connect,
              disabledReason: 'Paste a WalletConnect link first.',
            ),
          ),
        ),
      ],
    );
  }

  Widget _sessionRow(Map<String, dynamic> s) {
    final dapp = (s['dapp'] as Map?)?.cast<String, dynamic>() ?? const {};
    final name = '${dapp['name'] ?? 'Unknown dApp'}';
    final url = '${dapp['url'] ?? ''}';
    final methods = _methodsOf(s);

    return BkTile(
      leading: const BkIconBadge(iconName: 'globe', icon: Icons.language_rounded),
      title: name,
      subtitle: url.isNotEmpty
          ? url
          : 'No website given — treat this connection with extra care.',
      trailing: BkIconButton(
        icon: Icons.link_off_rounded,
        tooltip: 'Disconnect $name',
        destructive: true,
        onPressed: () => _disconnect(s, name),
      ),
      onTap: () => _showPermissions(name, url, methods),
    );
  }

  List<String> _methodsOf(Map<String, dynamic> s) {
    final namespaces = (s['namespaces'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final methods = <String>{};
    for (final ns in namespaces.values) {
      for (final m in ((ns as Map)['methods'] as List? ?? const [])) {
        methods.add('$m');
      }
    }
    return methods.toList()..sort();
  }

  /// RPC method names are developer jargon; say what they let the site ask for.
  List<String> _plainPermissions(List<String> methods) {
    final out = <String>[];
    final lower = methods.map((m) => m.toLowerCase()).toList();
    if (lower.any((m) => m.contains('sendtransaction') ||
        m.contains('signtransaction') ||
        m.contains('signandsend'))) {
      out.add('Ask you to approve transactions');
    }
    if (lower.any((m) => m.contains('sign') && !m.contains('transaction'))) {
      out.add('Ask you to sign messages');
    }
    if (lower.any((m) => m.contains('chain') || m.contains('accounts'))) {
      out.add('See your addresses and the networks you use');
    }
    if (out.isEmpty && methods.isNotEmpty) {
      out.add('Send requests you will have to approve one by one');
    }
    return out;
  }

  Future<void> _showPermissions(
      String name, String url, List<String> methods) async {
    final plain = _plainPermissions(methods);
    await bkShowSheet<void>(
      context,
      title: name,
      subtitle: url.isNotEmpty ? url : 'No website given',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (plain.isEmpty)
            const Text(
              'This connection has not requested any capability yet.',
              style: BkType.bodySm,
            )
          else ...[
            const Text('While connected, this site can:', style: BkType.bodySm),
            BkSpace.gapMd,
            for (final p in plain)
              Padding(
                padding: const EdgeInsets.only(bottom: BkSpace.sm),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: BkSpace.xs),
                      child: Icon(Icons.circle, size: 5, color: Bk.textTertiary),
                    ),
                    BkSpace.hSm,
                    Expanded(child: Text(p, style: BkType.body)),
                  ],
                ),
              ),
          ],
          if (methods.isNotEmpty) ...[
            BkSpace.gapLg,
            BkCard(
              tone: BkCardTone.sunken,
              padding: const EdgeInsets.all(BkSpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Requested methods', style: BkType.labelSm),
                  BkSpace.gapSm,
                  Wrap(
                    spacing: BkSpace.sm,
                    runSpacing: BkSpace.sm,
                    children: [
                      for (final m in methods) BkBadge(label: m),
                    ],
                  ),
                ],
              ),
            ),
          ],
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => BkButton.secondary(
          label: 'Done',
          onPressed: () => Navigator.of(sheetCtx).pop(),
        ),
      ),
    );
  }

  Future<void> _disconnect(Map<String, dynamic> s, String name) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Disconnect $name?',
      message: 'The site loses access to your addresses straight away.',
      consequence: 'Anything in progress on that site will stop working until '
          'you connect again.',
      confirmLabel: 'Disconnect',
      cancelLabel: 'Stay connected',
      iconName: 'plug',
    );
    if (!ok || !mounted) return;
    try {
      await context
          .read<WalletController>()
          .disconnectSession('${s['topic']}');
      if (!mounted) return;
      bkSnack(context, 'Disconnected $name', tone: BkTone.good);
    } catch (e) {
      if (!mounted) return;
      bkSnack(context, "Couldn't disconnect $name",
          tone: BkTone.bad, fix: '$e');
    }
    _reload();
  }
}

/// Present the WalletConnect proposal review sheet (CLAIMED metadata + the
/// requested chains/methods + any warnings). Returns true iff the user approves
/// the session. Driven by the WC core's reviewProposal — surfaced, never trusted.
/// The relay integration calls this on an incoming session proposal.
Future<bool> showWcProposalReview(
    BuildContext context, Map<String, dynamic> review) async {
  final dapp = (review['dapp'] as Map?)?.cast<String, dynamic>() ?? const {};
  final chains = (review['chains'] as List?)?.map((e) => '$e').toList() ?? const [];
  final methods = (review['methods'] as List?)?.map((e) => '$e').toList() ?? const [];
  final warnings = (review['warnings'] as List?) ?? const [];
  final name = '${dapp['name'] ?? 'Unknown dApp'}';
  final url = '${dapp['url'] ?? ''}';

  final res = await bkShowSheet<bool>(
    context,
    title: 'Connection request',
    showClose: false,
    builder: (_) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkCard(
          tone: BkCardTone.nested,
          padding: const EdgeInsets.all(BkSpace.md),
          radius: BkRadius.md,
          child: Row(
            children: [
              const BkIconBadge(
                  iconName: 'globe', icon: Icons.language_rounded, size: 34),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Wants to connect', style: BkType.labelSm),
                    const SizedBox(height: BkSpace.xxs),
                    Text(name,
                        style: BkType.titleSm,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    if (url.isNotEmpty)
                      Text(url,
                          style: BkType.mono.copyWith(color: Bk.textTertiary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
            ],
          ),
        ),
        for (final w in warnings) ...[
          BkSpace.gapMd,
          BkNotice(
            message: w is Map ? '${w['message']}' : '$w',
            tone: BkTone.warn,
            icon: Icons.warning_amber_rounded,
          ),
        ],
        BkSpace.gapLg,
        BkCard(
          tone: BkCardTone.sunken,
          padding: const EdgeInsets.all(BkSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Networks it asked for', style: BkType.labelSm),
              BkSpace.gapSm,
              if (chains.isEmpty)
                const Text('None listed', style: BkType.caption)
              else
                Wrap(
                  spacing: BkSpace.sm,
                  runSpacing: BkSpace.sm,
                  children: [for (final c in chains) BkBadge(label: c)],
                ),
              BkSpace.gapLg,
              const Text('What it will be able to ask for', style: BkType.labelSm),
              BkSpace.gapSm,
              if (methods.isEmpty)
                const Text('None listed', style: BkType.caption)
              else
                Wrap(
                  spacing: BkSpace.sm,
                  runSpacing: BkSpace.sm,
                  children: [for (final m in methods) BkBadge(label: m)],
                ),
            ],
          ),
        ),
        BkSpace.gapMd,
        const Text(
          'Connecting shares your addresses. It does not move anything — each '
          'request still goes through the security review.',
          style: BkType.caption,
        ),
        BkSpace.gapSm,
      ],
    ),
    actions: Builder(
      builder: (sheetCtx) => Column(
        children: [
          BkButton.primary(
            label: 'Approve',
            onPressed: () => Navigator.of(sheetCtx).pop(true),
          ),
          BkSpace.gapSm,
          // The SAFE option sits bottom-most, where the thumb rests.
          BkButton.secondary(
            label: 'Reject',
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ],
      ),
    ),
  );
  return res == true;
}
