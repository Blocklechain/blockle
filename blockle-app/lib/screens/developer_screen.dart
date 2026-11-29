// screens/developer_screen.dart — the Developer Tools suite (gated behind the
// Developer-mode switch, which is OFF by default). None of this bypasses the
// money gates; it is read/inspect/testnet tooling for builders.
//
// Utilitarian on purpose, but built from the same kit as every other surface:
// `BkScaffold` + `BkCard` + `BkField` + `BkButton`, tokens only, no local
// one-off styling.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../multichain/prices.dart';
import '../multichain/chains/chain_adapter.dart' show AssetRef;
import '../multichain/chains/registry.dart' show kTestnetEndpoints, defaultEndpoints;
import '../cards/cards_service.dart';
import '../state/dev_settings.dart';
import 'cards/cards_tab.dart';
import '../state/liquidity_controller.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';

class DeveloperScreen extends StatelessWidget {
  const DeveloperScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return const BkScaffold(
      title: 'Developer tools',
      subtitle: 'Inspect, probe and switch to testnets. Nothing here can move '
          'money or bypass a signing gate.',
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _EnvCard(),
          BkSpace.gapLg,
          _TestnetCard(),
          BkSpace.gapLg,
          _RpcConsole(),
          BkSpace.gapLg,
          _PriceProbe(),
          BkSpace.gapLg,
          _AddressInspector(),
          BkSpace.gapLg,
          _LiquidityCard(),
          BkSpace.gapLg,
          _FlagsCard(),
          BkSpace.gapLg,
          _DiagnosticsCard(),
          BkSpace.gapXl,
        ],
      ),
    );
  }
}

/// One titled section. A card plus its heading, so every panel on the page has
/// the same rhythm.
class _Section extends StatelessWidget {
  const _Section({required this.title, this.subtitle, required this.children});
  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSectionHeader(
            title: title,
            subtitle: subtitle,
            padding: const EdgeInsets.only(bottom: BkSpace.sm),
          ),
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: children,
            ),
          ),
        ],
      );
}

/// A switch row that keeps the 44pt tap target and the kit's type roles.
class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.subtitleColor,
  });
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Color? subtitleColor;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: const BoxConstraints(minHeight: BkSpace.tap),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, style: BkType.titleSm),
                  if ((subtitle ?? '').isNotEmpty) ...[
                    const SizedBox(height: BkSpace.xxs),
                    Text(subtitle!,
                        style: subtitleColor == null
                            ? BkType.bodySm
                            : BkType.bodySm.copyWith(color: subtitleColor)),
                  ],
                ],
              ),
            ),
            BkSpace.hMd,
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      );
}

class _EnvCard extends StatelessWidget {
  const _EnvCard();
  @override
  Widget build(BuildContext context) {
    const hasAlchemy = bool.hasEnvironment('BLOCKLE_ALCHEMY_KEY');
    const hasTon = bool.hasEnvironment('TONCENTER_API_KEY');
    const hasBlockfrost = bool.hasEnvironment('BLOCKFROST_PROJECT_ID');
    return _Section(
      title: 'Environment',
      subtitle: 'What this build was compiled with.',
      children: [
        BkKeyValue(label: 'Platform', text: defaultTargetPlatform.name),
        const BkKeyValue(
            label: 'Debug build', text: kDebugMode ? 'Yes' : 'No'),
        const BkKeyValue(
            label: 'Alchemy key', text: hasAlchemy ? 'Configured' : 'Not set'),
        const BkKeyValue(
            label: 'TON key', text: hasTon ? 'Configured' : 'Not set'),
        const BkKeyValue(
            label: 'Blockfrost key',
            text: hasBlockfrost ? 'Configured' : 'Not set'),
        BkKeyValue(
            label: 'Testnets available',
            text: '${kTestnetEndpoints.length} chains'),
      ],
    );
  }
}

class _TestnetCard extends StatelessWidget {
  const _TestnetCard();
  @override
  Widget build(BuildContext context) {
    final mc = context.watch<MultichainController>();
    final chains = mc.testnetCapableChains;
    return _Section(
      title: 'Test networks',
      subtitle: 'Turning Developer mode off returns every chain to mainnet.',
      children: [
        const Text(
          'Switch a chain to its public testnet (Sepolia, devnet, …). Balances '
          'and sends then use test coins, never real ones.',
          style: BkType.bodySm,
        ),
        BkSpace.gapMd,
        for (var i = 0; i < chains.length; i++) ...[
          if (i > 0) const BkDivider(),
          _ToggleRow(
            title: mc.chainLabel(chains[i]),
            subtitle: mc.isChainTestnet(chains[i]) ? 'Testnet' : 'Mainnet',
            subtitleColor:
                mc.isChainTestnet(chains[i]) ? Bk.statusWarn : Bk.textTertiary,
            value: mc.isChainTestnet(chains[i]),
            onChanged: (v) => mc.setChainTestnet(chains[i], v),
          ),
        ],
      ],
    );
  }
}

class _RpcConsole extends StatefulWidget {
  const _RpcConsole();
  @override
  State<_RpcConsole> createState() => _RpcConsoleState();
}

class _RpcConsoleState extends State<_RpcConsole> {
  final _url = TextEditingController();
  final _method = TextEditingController(text: 'eth_blockNumber');
  final _params = TextEditingController(text: '[]');
  String _out = '';
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final mc = context.read<MultichainController>();
    _url.text = mc.effectiveEndpoint('ethereum').rpcUrl ?? defaultEndpoints['ethereum']!.rpcUrl ?? '';
  }

  @override
  void dispose() {
    _url.dispose();
    _method.dispose();
    _params.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() { _busy = true; _out = ''; _error = null; });
    try {
      final params = jsonDecode(_params.text.trim().isEmpty ? '[]' : _params.text);
      final r = await http
          .post(Uri.parse(_url.text.trim()),
              headers: const {'content-type': 'application/json'},
              body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': _method.text.trim(), 'params': params}))
          .timeout(const Duration(seconds: 15));
      final pretty = const JsonEncoder.withIndent('  ').convert(jsonDecode(r.body));
      setState(() => _out = pretty);
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _Section(
      title: 'JSON-RPC console',
      subtitle: 'Send a raw call to any node.',
      children: [
        BkField(
          label: 'Node URL',
          controller: _url,
          mono: true,
          keyboardType: TextInputType.url,
          hintText: 'https://…',
        ),
        BkSpace.gapMd,
        BkField(
          label: 'Method',
          controller: _method,
          mono: true,
          hintText: 'eth_blockNumber',
        ),
        BkSpace.gapMd,
        BkField(
          label: 'Parameters (JSON array)',
          controller: _params,
          mono: true,
          hintText: '[]',
          helper: 'Leave as [] when the method takes no parameters.',
        ),
        BkSpace.gapMd,
        BkButton.secondary(
          label: 'Send call',
          icon: Icons.send_rounded,
          loading: _busy,
          onPressed: _busy ? null : _send,
        ),
        if (_error != null) ...[
          BkSpace.gapMd,
          BkErrorBanner(
            message: 'The call did not go through',
            fix: 'Check the node URL, the method name and the parameter JSON, '
                'then send it again.',
            detail: _error,
            onRetry: _send,
          ),
        ],
        if (_out.isNotEmpty) ...[
          BkSpace.gapMd,
          BkCard(
            tone: BkCardTone.sunken,
            padding: const EdgeInsets.all(BkSpace.md),
            radius: BkRadius.sm,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: SelectableText(_out, style: BkType.mono),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _PriceProbe extends StatefulWidget {
  const _PriceProbe();
  @override
  State<_PriceProbe> createState() => _PriceProbeState();
}

class _PriceProbeState extends State<_PriceProbe> {
  final _sym = TextEditingController(text: 'SOL');
  final _svc = PriceService(serverBase: 'https://blockle.org');
  String _out = '';
  bool _busy = false;

  @override
  void dispose() { _sym.dispose(); super.dispose(); }

  Future<void> _probe() async {
    setState(() { _busy = true; _out = ''; });
    final sym = _sym.text.trim().toUpperCase();
    // BLOCK and BLOCK-20 assets have no fiat mark anywhere in this app — say so
    // rather than probing for one.
    if (!BkFiat.allowed(symbol: sym)) {
      setState(() {
        _busy = false;
        _out = '$sym is priced in BLOCK only — this app never shows a fiat '
            'value for it.';
      });
      return;
    }
    try {
      final ref = AssetRef(chain: '', kind: 'native', symbol: sym, decimals: 18);
      final usd = await _svc.fetchUsd([ref]);
      final p = usd[priceKey(ref)];
      setState(() => _out = p != null
          ? '1 $sym = ${BkFiat.label(p, symbol: sym) ?? '—'}'
          : 'No price source answered for $sym.');
    } catch (e) {
      setState(() => _out = 'Probe failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _Section(
      title: 'Price probe',
      subtitle: 'Resolve one asset through the live price chain.',
      children: [
        BkField(
          label: 'Ticker',
          controller: _sym,
          hintText: 'SOL, ETH, BTC…',
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _probe(),
        ),
        BkSpace.gapMd,
        BkButton.secondary(
          label: 'Probe price',
          icon: Icons.search_rounded,
          loading: _busy,
          onPressed: _busy ? null : _probe,
        ),
        if (_out.isNotEmpty) ...[
          BkSpace.gapMd,
          SelectableText(_out, style: BkType.body),
        ],
      ],
    );
  }
}

class _AddressInspector extends StatelessWidget {
  const _AddressInspector();
  @override
  Widget build(BuildContext context) {
    final mc = context.read<MultichainController>();
    final chains = mc.registry.adapters.keys.toList()..sort();
    return _Section(
      title: 'Your addresses',
      subtitle: 'Public addresses only — no key material is shown.',
      children: [
        for (var i = 0; i < chains.length; i++) ...[
          if (i > 0) const BkDivider(),
          FutureBuilder(
            future: mc.addressFor(chains[i]),
            builder: (ctx, snap) => BkKeyValue(
              label: mc.chainLabel(chains[i]),
              value: snap.connectionState == ConnectionState.waiting
                  ? const BkSkeleton(width: 140, height: 12)
                  : SelectableText(
                      snap.data?.address ?? 'Not available',
                      textAlign: TextAlign.right,
                      style: BkType.mono,
                    ),
            ),
          ),
        ],
      ],
    );
  }
}

class _LiquidityCard extends StatelessWidget {
  const _LiquidityCard();
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<LiquidityService>();
    final dev = context.read<DevSettings>();
    return _Section(
      title: 'Liquidity treasury',
      subtitle: 'The raw treasury state this device holds.',
      children: [
        BkCard(
          tone: BkCardTone.sunken,
          padding: const EdgeInsets.all(BkSpace.md),
          radius: BkRadius.sm,
          child: SelectableText(
            const JsonEncoder.withIndent('  ').convert(svc.pool.toJson()),
            style: BkType.mono,
          ),
        ),
        BkSpace.gapMd,
        if (dev.flag('fakeFees')) ...[
          BkButton.secondary(
            label: 'Seed sample fees',
            icon: Icons.science_outlined,
            onPressed: () {
              for (final c in const ['USDC', 'SOL', 'ETH']) {
                svc.takeFee(c, 25);
              }
              bkSnack(context, 'Sample fees added to the local treasury',
                  tone: BkTone.good);
            },
          ),
          BkSpace.gapSm,
        ],
        BkButton.destructive(
          label: 'Reset treasury',
          icon: Icons.restart_alt_rounded,
          onPressed: () async {
            final ok = await bkConfirmDestructive(
              context,
              title: 'Reset the treasury?',
              message: 'This clears every reserve and fee figure stored on this '
                  'device and starts the local treasury model from scratch.',
              consequence: 'The local treasury state cannot be recovered.',
              confirmLabel: 'Reset treasury',
            );
            if (!ok || !context.mounted) return;
            svc.reset();
            bkSnack(context, 'Treasury reset', tone: BkTone.warn);
          },
        ),
      ],
    );
  }
}

class _FlagsCard extends StatelessWidget {
  const _FlagsCard();
  @override
  Widget build(BuildContext context) {
    final dev = context.watch<DevSettings>();
    return _Section(
      title: 'Feature flags',
      subtitle: 'Local to this device, off by default.',
      children: [
        for (var i = 0; i < kDevFlags.length; i++) ...[
          if (i > 0) const BkDivider(),
          _ToggleRow(
            title: kDevFlags[i].label,
            subtitle: kDevFlags[i].desc,
            value: dev.flags[kDevFlags[i].key] ?? false,
            onChanged: (v) => dev.setFlag(kDevFlags[i].key, v),
          ),
        ],
        // NFT Cards is reached from HERE rather than from the main navigation,
        // and deliberately so. HomeScreen's destinations are a `static const`
        // list addressed BY INDEX (`setTab(idx)`, `_bottomPrimary`), so slipping
        // a conditional destination into the middle would renumber every tab —
        // breaking deep links and restored tab state for a feature that is
        // paper-mode, dev-only, and still waiting on legal review. A pushed
        // route costs nothing and moves no existing index.
        if (dev.flag('nftCards')) ...[
          const BkDivider(),
          BkTile(
            title: 'Open NFT Cards',
            subtitle: 'Simulated collection, packs and market.',
            leading: const BkIconBadge(icon: Icons.style_outlined),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => CardsTab(service: cardsService),
            )),
          ),
        ],
      ],
    );
  }
}

class _DiagnosticsCard extends StatelessWidget {
  const _DiagnosticsCard();
  @override
  Widget build(BuildContext context) {
    return _Section(
      title: 'Diagnostics',
      subtitle: 'Copy a short report to paste into a bug write-up.',
      children: [
        BkButton.secondary(
          label: 'Copy diagnostics',
          icon: Icons.copy_rounded,
          onPressed: () {
            final mc = context.read<MultichainController>();
            final diag = {
              'platform': defaultTargetPlatform.name,
              'testnets': {for (final c in mc.testnetCapableChains) c: mc.isChainTestnet(c)},
            };
            Clipboard.setData(ClipboardData(text: const JsonEncoder.withIndent('  ').convert(diag)));
            bkSnack(context, 'Diagnostics copied',
                tone: BkTone.good, fix: 'Paste them into your bug report.');
          },
        ),
      ],
    );
  }
}
