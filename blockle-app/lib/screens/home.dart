import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'cards/cards_tab.dart';
import 'wallet_tab.dart';
import 'accounts_screen.dart';
import 'bots_screen.dart';
import 'browser_tab.dart';
import 'settings.dart';
import 'wallet/wallet_screen.dart';
import 'liquidity_screen.dart';
import 'blockshot_screen.dart';
import 'alien_chat_screen.dart';
import 'exchange_screen.dart';

/// A single navigation destination, the one source of truth for both the
/// collapsible side menu and the bottom bar.
///
/// [hint] exists for ease of use: a label alone ("Liquidity", "Blockshot")
/// does not tell a newcomer where their money lives or what a page does, so
/// every destination carries one plain-language line that the menu shows.
class _Dest {
  const _Dest(this.icon, this.selectedIcon, this.label, this.hint);
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final String hint;
}

/// A labelled run of destinations in the side menu. Grouping is the whole
/// point: "Your money" first, so the money is never something you have to go
/// hunting for.
class _Group {
  const _Group(this.title, this.indices);
  final String title;
  final List<int> indices;
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  // IMPORTANT: order must stay in lock-step with AppState's indices
  // (e.g. browserTabIndex == 3) so deep-links still land on the right page.
  static const _pages = [
    WalletTab(), // 0
    AccountsScreen(), // 1
    BotsScreen(), // 2
    BrowserTab(), // 3
    SettingsScreen(), // 4
    WalletScreen(), // 5  (Portfolio)
    LiquidityScreen(), // 6  (Blockle Liquidity)
    BlockshotScreen(), // 7  (Blockshot — launch + trade BLOCK-20s)
    AlienChatScreen(), // 8  (Blockle Alien chat — on-device/hosted AI)
    ExchangeScreen(), // 9  (Exchange — the Blockle venue, in the app)
    // APPENDED at 10, never inserted. AppState hardcodes browserTabIndex == 3
    // against this list, so putting Cards anywhere but the end would silently
    // route every browser deep-link to the wrong page.
    CardsTab(), // 10 (NFT Cards — collection, packs, market)
  ];

  static const _dests = <_Dest>[
    _Dest(Icons.account_balance_wallet_outlined, Icons.account_balance_wallet,
        'Wallet', 'Your BLOCK balance, send and receive'),
    _Dest(Icons.layers_outlined, Icons.layers, 'Accounts',
        'Every chain’s address and balance'),
    _Dest(Icons.auto_graph_outlined, Icons.auto_graph, 'Bots',
        'Automated strategies, paper or live'),
    _Dest(Icons.public_outlined, Icons.public, 'Browser',
        'Open dApps inside the wallet'),
    _Dest(Icons.settings_outlined, Icons.settings, 'Settings',
        'Wallets, security, backups, account'),
    _Dest(Icons.diamond_outlined, Icons.diamond, 'Portfolio',
        'Everything you hold, in one list'),
    _Dest(Icons.water_drop_outlined, Icons.water_drop, 'Liquidity',
        'Swap BLOCK against the treasury pools'),
    _Dest(Icons.rocket_launch_outlined, Icons.rocket_launch, 'Blockshot',
        'Launch and trade BLOCK-20 tokens'),
    _Dest(Icons.auto_awesome_outlined, Icons.auto_awesome, 'Alien',
        'Ask the in-app AI about anything here'),
    _Dest(Icons.candlestick_chart_outlined, Icons.candlestick_chart,
        'Exchange', 'Trade listed coins on the Blockle venue'),
    _Dest(Icons.style_outlined, Icons.style, 'Cards',
        'Collect card NFTs, open packs, trade'),
  ];

  /// The menu, grouped by what a person is trying to DO. Every destination
  /// appears exactly once, and all ten are always reachable here.
  static const _groups = <_Group>[
    _Group('Your money', [0, 5, 9, 6]),
    _Group('Trade & build', [2, 7, 8, 10]),
    _Group('Explore', [3, 1]),
    _Group('This app', [4]),
  ];

  /// The destinations that get a button on the bottom bar; the full set always
  /// lives in the side menu.
  ///
  /// EXCHANGE LEADS, in the slot the Shop used to hold. Trading the listed
  /// coins is what this app is now for, with a very good wallet underneath.
  ///
  /// It is index 9 rather than 0 ON PURPOSE, and the Shop was too: AppState
  /// hardcodes browserTabIndex == 3 against this list, so inserting at the
  /// front would silently send every browser deep-link to the wrong page.
  /// Replacing the page in place and reordering only the BAR gets the exchange
  /// first with no renumbering — and is why swapping Shop for Exchange here
  /// needed no index changes anywhere else.
  static const _bottomPrimary = <int>[9, 0, 2, 3]; // Exchange, Wallet, Bots, Browser

  @override
  Widget build(BuildContext context) {
    final i = context.watch<AppState>().tabIndex;
    return Scaffold(
      backgroundColor: Bk.bgBase,
      drawer: _SideMenu(current: i),
      body: IndexedStack(index: i, children: _pages),
      bottomNavigationBar: _BottomBar(current: i),
    );
  }
}

/// The collapsible side menu: every destination, grouped and described, with
/// the active one washed in brand colour. Opens from the bottom bar's "More"
/// button or an edge swipe.
class _SideMenu extends StatelessWidget {
  const _SideMenu({required this.current});
  final int current;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (final g in HomeScreen._groups) {
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(
            BkSpace.lg, BkSpace.lg, BkSpace.lg, BkSpace.xs),
        child: Text(g.title.toUpperCase(), style: BkType.labelSm),
      ));
      for (final idx in g.indices) {
        rows.add(_MenuRow(
          dest: HomeScreen._dests[idx],
          active: idx == current,
          onTap: () {
            final app = context.read<AppState>();
            if (app.tabIndex != idx) {
              BkHaptics.select();
              app.setTab(idx);
            }
            Navigator.of(context).pop();
          },
        ));
      }
    }

    return Drawer(
      backgroundColor: Bk.bgSunken,
      width: 300,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(right: Radius.circular(BkRadius.xl)),
      ),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.lg, BkSpace.md, BkSpace.sm, BkSpace.md),
              child: Row(
                children: [
                  const BkIconBadge(
                    iconName: 'block',
                    color: Bk.brand,
                    fill: Bk.brandWash,
                  ),
                  BkSpace.hMd,
                  const Expanded(child: Text('Blockle', style: BkType.titleSm)),
                  BkIconButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Close menu',
                    color: Bk.textSecondary,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const BkDivider(),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: BkSpace.lg),
                children: rows,
              ),
            ),
            const BkDivider(),
            const Padding(
              padding: EdgeInsets.fromLTRB(
                  BkSpace.lg, BkSpace.md, BkSpace.lg, BkSpace.md),
              child: Text('Non-custodial — your keys never leave this device.',
                  style: BkType.caption),
            ),
          ],
        ),
      ),
    );
  }
}

/// One menu row: icon, label, plain-language hint, brand wash when active.
class _MenuRow extends StatelessWidget {
  const _MenuRow(
      {required this.dest, required this.active, required this.onTap});
  final _Dest dest;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: BkSpace.sm, vertical: BkSpace.xxs),
      child: AnimatedContainer(
        duration: bkDur(context, BkDur.fast),
        curve: BkCurve.standard,
        decoration: BoxDecoration(
          color: active ? Bk.brandWash : Colors.transparent,
          borderRadius: BkRadius.brMd,
          border: Border.all(
              color: active ? Bk.brandWash2 : Colors.transparent),
        ),
        child: BkTile(
          title: dest.label,
          subtitle: dest.hint,
          padding: const EdgeInsets.symmetric(
              horizontal: BkSpace.md, vertical: BkSpace.sm),
          leading: SizedBox(
            width: 26,
            child: Icon(active ? dest.selectedIcon : dest.icon,
                size: 22, color: active ? Bk.brand : Bk.textSecondary),
          ),
          chevron: false,
          onTap: onTap,
        ),
      ),
    );
  }
}

/// The bottom bar: the primary destinations with WORDS under the icons, plus a
/// "More" button for everything else.
///
/// The labels are not decoration. This bar used to be icon-only, which left a
/// first-time user guessing which glyph held their money; a five-slot bar with
/// short labels is still quiet and is unambiguous. Nothing is clamped to a
/// fixed height, so it grows with the user's Dynamic Type setting.
class _BottomBar extends StatelessWidget {
  const _BottomBar({required this.current});
  final int current;

  @override
  Widget build(BuildContext context) {
    final onPrimary = HomeScreen._bottomPrimary.contains(current);
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: Bk.bgBase,
        border: Border(top: BorderSide(color: Bk.borderHair)),
        boxShadow: BkElev.overlay,
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final idx in HomeScreen._bottomPrimary)
                _BarItem(
                  icon: current == idx
                      ? HomeScreen._dests[idx].selectedIcon
                      : HomeScreen._dests[idx].icon,
                  label: HomeScreen._dests[idx].label,
                  active: current == idx,
                  semantics: HomeScreen._dests[idx].hint,
                  onTap: () {
                    final app = context.read<AppState>();
                    if (app.tabIndex == idx) return;
                    BkHaptics.select();
                    app.setTab(idx);
                  },
                ),
              _BarItem(
                icon: Icons.menu_rounded,
                label: 'More',
                // Light "More" up when the active page lives in the menu.
                active: !onPrimary,
                semantics: 'All destinations',
                onTap: () {
                  BkHaptics.tap();
                  Scaffold.of(context).openDrawer();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BarItem extends StatelessWidget {
  const _BarItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.semantics,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final bool active;
  final String semantics;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = active ? Bk.brand : Bk.textSecondary;
    return Expanded(
      child: Semantics(
        button: true,
        selected: active,
        label: '$label. $semantics',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: BkSpace.tap),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: bkDur(context, BkDur.fast),
                  curve: BkCurve.standard,
                  padding: const EdgeInsets.symmetric(
                      horizontal: BkSpace.md, vertical: BkSpace.xs),
                  decoration: BoxDecoration(
                    color: active ? Bk.brandWash : Colors.transparent,
                    borderRadius: BkRadius.brFull,
                  ),
                  child: Icon(icon, size: 22, color: color),
                ),
                const SizedBox(height: BkSpace.xxs),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: BkSpace.xxs),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: BkType.labelSm.copyWith(
                      color: color,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                      letterSpacing: 0.1,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
