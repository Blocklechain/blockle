// wallet_screen.dart — the native multi-chain WALLET surface for the Flutter app.
// Hosts the five surfaces from the shared visual contract (docs/design/wallet):
// ASSETS (portfolio), ACTIVITY, NFTS, CONNECT, CONTACTS (address book) under one
// segmented control. Everything is driven by [WalletController], a thin adapter
// over the real engines (portfolio / activity / nft / walletconnect /
// addressbook / security) — no mock data, no new money path.
//
// Built entirely on the shared kit (lib/ui) — see lib/ui/README.md. The
// `BotTheme` wrapper is a compatibility net only: every sub-surface now reads
// its colours from `Bk`, and it can be deleted with the last `BotTokens` caller.
//
// The app ships ONE dark theme, so the old per-screen light/dark switch is gone:
// it only ever restyled the three sub-surfaces that are now on the kit, which
// left it with nothing to change.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/app_state.dart';
import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import '../../widgets/chain_icon.dart';
import '../accounts_screen.dart' show MultiSendScreen;
import '../bots/bots_tokens.dart';
import 'activity_view.dart';
import 'addressbook_view.dart';
import 'connect_view.dart';
import 'nfts_view.dart';
import 'portfolio_view.dart';

class WalletScreen extends StatefulWidget {
  const WalletScreen({super.key});
  @override
  State<WalletScreen> createState() => _WalletScreenState();
}

class _WalletScreenState extends State<WalletScreen> {
  int _tab = 0; // 0 assets · 1 activity · 2 nfts · 3 connect · 4 contacts
  bool _didInit = false;

  /// Short, plain-language names — five views of the same wallet.
  static const _segments = <BkSegment<int>>[
    BkSegment(value: 0, label: 'Assets'),
    BkSegment(value: 1, label: 'Activity'),
    BkSegment(value: 2, label: 'NFTs'),
    BkSegment(value: 3, label: 'Connect'),
    BkSegment(value: 4, label: 'Contacts'),
  ];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_didInit) {
      _didInit = true;
      final c = context.read<WalletController>();
      if (!c.ready) c.init();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<WalletController>();
    return BotTheme(
      // Compatibility net for any surface not yet moved to the kit.
      tokens: BotTokens.of(Theme.of(context).brightness),
      child: Scaffold(
        backgroundColor: Bk.bgBase,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              _header(),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    BkSpace.page, 0, BkSpace.page, BkSpace.md),
                child: BkSegmented<int>(
                  segments: _segments,
                  value: _tab,
                  onChanged: (v) => setState(() => _tab = v),
                ),
              ),
              Expanded(child: c.ready ? _body() : _loading()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header() => const Padding(
        padding: EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.sm, BkSpace.sm, BkSpace.md),
        child: Row(
          children: [
            BkIconBadge(iconName: 'block', icon: Icons.diamond_outlined),
            BkSpace.hMd,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Wallet', style: BkType.title),
                  Text('Every chain in one place', style: BkType.caption),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _body() {
    switch (_tab) {
      case 1:
        return const ActivityView();
      case 2:
        return const NftsView();
      case 3:
        return const ConnectView();
      case 4:
        return AddressBookView(
            onSend: (chain, address) =>
                _openSend(chain: chain, prefillTo: address));
      case 0:
      default:
        return PortfolioView(onSend: ({String? chain}) => _openSend(chain: chain));
    }
  }

  /// The designed first-run state: the shape of what is coming, not a spinner.
  Widget _loading() => ListView(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
        children: [
          const BkCard(
            padding: EdgeInsets.fromLTRB(
                BkSpace.lg, BkSpace.xl, BkSpace.lg, BkSpace.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BkSkeleton(width: 140, height: 11),
                SizedBox(height: BkSpace.md),
                BkSkeleton(width: 210, height: 38, radius: BkRadius.md),
                SizedBox(height: BkSpace.lg),
                BkSkeleton(height: 72, radius: BkRadius.md),
              ],
            ),
          ),
          BkSpace.gapXl,
          BkCard(padding: EdgeInsets.zero, child: BkSkeleton.tiles(count: 4)),
        ],
      );

  // ---- Send: pick a chain (only when it is genuinely a choice) -------------

  Future<void> _openSend({String? chain, String? prefillTo}) async {
    final c = context.read<WalletController>();
    var target = chain;
    if (target == null) {
      final accounts = await c.accountsList();
      if (!mounted) return;
      if (accounts.isEmpty) {
        bkSnack(
          context,
          'Your multi-chain accounts are locked',
          tone: BkTone.warn,
          fix: 'Unlock them on the Accounts tab, then come back to send.',
          actionLabel: 'Open accounts',
          onAction: () => context.read<AppState>().setTab(1),
        );
        return;
      }
      final chains = accounts.map((a) => '${a['chain']}').toList();
      // One account is not a choice — go straight to the send flow.
      target = chains.length == 1 ? chains.first : await _pickChain(chains);
      if (target == null) return;
    }
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => MultiSendScreen(chain: target!, prefillTo: prefillTo),
    ));
  }

  Future<String?> _pickChain(List<String> chains) {
    final c = context.read<WalletController>();
    return bkShowSheet<String>(
      context,
      title: 'Send from which network?',
      subtitle: 'Pick the network the coins are on.',
      builder: (ctx) => BkTileGroup(
        children: [
          for (final chain in chains)
            BkTile(
              leading: ChainIcon(chain, radius: 17),
              title: c.chainLabel(chain),
              onTap: () => Navigator.of(ctx).pop(chain),
            ),
        ],
      ),
    );
  }
}
