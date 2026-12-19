import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'wallet_tab.dart';
import 'accounts_screen.dart';
import 'bots_screen.dart';
import 'liquidity_screen.dart';
import 'swap_cross_chain.dart';
import 'browser_tab.dart';
import 'settings.dart';
import 'wallet/wallet_screen.dart';
import 'blockshot_screen.dart';
import 'for_business_screen.dart';
import 'shielded_block_screen.dart';
import 'alien_chat_screen.dart';
import 'pay/pay_screen.dart';
import 'market/marketplace_screen.dart';
import 'business/business_screen.dart';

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
    BlockshotScreen(), // 6  (Blockshot — launch + trade BLOCK-20s)
    AlienChatScreen(), // 7  (Blockle Alien chat — on-device/hosted AI)
    LiquidityScreen(), // 8  (Blockle Liquidity — swap BLOCK vs the treasury pools)
    SwapCrossChainScreen(), // 9  (Cross-chain swap — relayer, any coin across chains)
    PayScreen(), // 10 (Blockle Pay — request a payment QR, pay one, prove ownership)
    MarketplaceScreen(), // 11 (Marketplace — shop local businesses that take crypto)
    ForBusinessScreen(), // 12 (For Business — merchant org team-admin: orgs, invites, roles, KYB)
    ShieldedBlockScreen(), // 13 (Shielded BLOCK — private ML-KEM+STARK transfers)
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
    _Dest(Icons.rocket_launch_outlined, Icons.rocket_launch, 'Blockshot',
        'Launch and trade BLOCK-20 tokens'),
    _Dest(Icons.auto_awesome_outlined, Icons.auto_awesome, 'Alien',
        'Ask the in-app AI about anything here'),
    _Dest(Icons.water_drop_outlined, Icons.water_drop, 'Liquidity',
        'Swap BLOCK against the treasury pools'),
    _Dest(Icons.swap_horiz_outlined, Icons.swap_horiz, 'Swap',
        'Trade any coin across chains'),
    _Dest(Icons.qr_code_2_outlined, Icons.qr_code_2, 'Pay',
        'Request a payment, pay a code, prove ownership'),
    _Dest(Icons.storefront_outlined, Icons.storefront, 'Market',
        'Shop local businesses that take crypto'),
    _Dest(Icons.business_center_outlined, Icons.business_center, 'Business Team',
        'Your business team, invites, roles and KYB'),
    _Dest(Icons.shield_outlined, Icons.shield, 'Shielded',
        'Private, post-quantum BLOCK transfers'),
  ];

  /// The menu, grouped by what a person is trying to DO. Every destination
  /// appears exactly once, and all eight are always reachable here.
  ///
  /// RENUMBERED when Liquidity was removed. Unlike Exchange and Cards — which
  /// sat at the END of `_pages`, so deleting them left every other index
  /// untouched — Liquidity was index 6 with Blockshot and Alien behind it, so
  /// both shifted down one. Any index written here or in `_bottomPrimary` that
  /// was 7 or 8 had to move with them; getting that wrong is how a menu entry
  /// silently opens the wrong page, or an out-of-range index crashes the app.
  static const _groups = <_Group>[
    _Group('Your money', [0, 5, 10, 8, 9, 13]),
    _Group('Shop & build', [11, 2, 6, 7]),
    _Group('Explore', [3, 1]),
    _Group('Business', [12]),
    _Group('This app', [4]),
  ];

  /// The destinations that get a button on the bottom bar; the full set always
  /// lives in the side menu.
  ///
  /// THE WALLET LEADS. With the custodial exchange removed this is a
  /// self-custody wallet again, so the bar opens on the thing the app is for
  /// rather than on a venue.
  ///
  /// Indices still matter: AppState hardcodes browserTabIndex == 3 against
  /// `_pages`, so nothing may be inserted ahead of it. Exchange and Cards were
  /// both at the END of that list (9 and 10), which is why removing them left
  /// every remaining index exactly where it was.
  static const _bottomPrimary = <int>[0, 5, 2, 3]; // Wallet, Portfolio, Bots, Browser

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

    // "For Business" is a PUSHED section, not an IndexedStack tab: it owns its
    // own merchant-session controller and lives above the tab shell, so it does
    // not disturb the hardcoded tab indices (browserTabIndex, payTabIndex…).
    rows.add(const Padding(
      padding: EdgeInsets.fromLTRB(
          BkSpace.lg, BkSpace.lg, BkSpace.lg, BkSpace.xs),
      child: Text('FOR BUSINESS', style: BkType.labelSm),
    ));
    rows.add(_MenuRow(
      dest: const _Dest(Icons.store_mall_directory_outlined,
          Icons.store_mall_directory, 'For Business',
          'Manage your store’s orders & deliveries'),
      active: false,
      onTap: () {
        BkHaptics.select();
        Navigator.of(context).pop(); // close the drawer first
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const BusinessScreen()),
        );
      },
    ));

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
              // Left of the raised center button: Wallet + Portfolio.
              for (final idx in const [0, 5])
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
              // The custom, larger center action: the Marketplace (index 11).
              // Swap used to live here; it now lives in the side menu under
              // "Your money" and the flagship center slot is the storefront.
              _CenterMarketButton(
                active: current == AppState.marketTabIndex,
                onTap: () {
                  final app = context.read<AppState>();
                  if (app.tabIndex == AppState.marketTabIndex) return;
                  BkHaptics.select();
                  app.setTab(AppState.marketTabIndex);
                },
              ),
              // Right of it: Bots, then More.
              _BarItem(
                icon: current == 2
                    ? HomeScreen._dests[2].selectedIcon
                    : HomeScreen._dests[2].icon,
                label: HomeScreen._dests[2].label,
                active: current == 2,
                semantics: HomeScreen._dests[2].hint,
                onTap: () {
                  final app = context.read<AppState>();
                  if (app.tabIndex == 2) return;
                  BkHaptics.select();
                  app.setTab(2);
                },
              ),
              _BarItem(
                icon: Icons.menu_rounded,
                label: 'More',
                // Light "More" up when the active page lives in the menu
                // (Browser, Accounts, Settings, Liquidity, Blockshot, Swap…).
                active: !onPrimary && current != AppState.marketTabIndex,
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

/// The raised, larger center action on the bottom bar — the flagship
/// Marketplace. Lifts above the bar (FAB-style) with a brand-filled circle so
/// it reads as the primary thing to do, while the flat bar items stay quiet.
class _CenterMarketButton extends StatelessWidget {
  const _CenterMarketButton({required this.active, required this.onTap});
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: active,
      label: 'Market. Shop local businesses that take crypto',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: 76,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: bkDur(context, BkDur.fast),
                curve: BkCurve.standard,
                width: 54,
                height: 54,
                // Lift it above the bar so it pops as the primary action.
                transform: Matrix4.translationValues(0, -10, 0),
                decoration: BoxDecoration(
                  color: Bk.brand,
                  shape: BoxShape.circle,
                  boxShadow: BkElev.overlay,
                  border: Border.all(color: Bk.bgBase, width: 3),
                ),
                child: const Icon(Icons.storefront_rounded, size: 28, color: Colors.white),
              ),
              Transform.translate(
                offset: const Offset(0, -6),
                child: Text(
                  'Market',
                  style: BkType.labelSm.copyWith(
                    color: active ? Bk.brand : Bk.textSecondary,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                    letterSpacing: 0.1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
