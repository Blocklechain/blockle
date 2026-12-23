import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'state/app_state.dart';
import 'services/dapp_link.dart';
import 'services/open_url.dart' as ou;
import 'state/bots_controller.dart';
import 'state/multichain_controller.dart';
import 'state/swap_controller.dart';
import 'state/wallet_controller.dart';
import 'state/liquidity_controller.dart';
import 'state/dev_settings.dart';
import 'controllers/marketplace_controller.dart';
import 'services/local_notifications.dart';
import 'services/background_sync.dart';
import 'theme.dart';
import 'ui/components.dart';
import 'ui/tokens.dart';
import 'multichain/chains/chain_adapter.dart' show AssetRef;
import 'screens/asset_detail_screen.dart';
import 'screens/onboarding.dart';
import 'screens/home.dart';
import 'screens/pay/pay_inbox.dart';
import 'multichain/pay_uri.dart';
import 'screens/wallet/wallet_widgets.dart' show WalletAssetDetail;
import 'widgets/blockle_3d_logo.dart';

/// App-wide navigator key — lets the AgentService render its REQUIRED confirm
/// modal from outside the widget tree (it runs in a background service).
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Initialize OS notifications (bot profit banners). Fire-and-forget + fail-soft:
  // never blocks startup and never throws if permission is denied or unavailable.
  LocalNotifications.instance.init().then((_) => LocalNotifications.instance.requestPermission());
  // The Blockle Liquidity treasury: load persisted reserves + refresh coin prices.
  LiquidityService.instance.init();
  // Background refresh of the shielded ZKas balance (watch-only; resume-scan).
  // Fire-and-forget + fail-soft — a platform that refuses it just syncs in the
  // foreground as before.
  initZkasBackgroundSync();
  // Developer mode (off by default) — gates the Developer Tools + per-chain testnets.
  DevSettings.instance.init();
  final app = AppState()..bootstrap();
  // "View on explorer" (and every other external link) opens in the app's own
  // in-app browser on native — without this hook openExternal was a no-op.
  ou.openExternalHandler = app.openBrowser;
  // `blockle://dapp?req=…` deep-link handshake (CONNECT/MINT from the Blockle
  // Idle game). Routes BOTH the cold-start initial link and links received
  // while running; only our scheme+host is acted on, everything else ignored.
  _initDappDeepLinks(app);
  // WIRE THE ASSET-DETAIL PAGE TO EVERY ASSET ROW IN THE WALLET.
  //
  // The wallet surfaces route through `openWalletAsset`, which runs the
  // caller's fallback until a page registers here. Nothing ever registered, so
  // every "tap one for details" row quietly did its fallback instead — on the
  // Assets list that meant switching to the Accounts tab with no asset
  // context. Registered once, at startup, because the hook exists so the
  // wallet views need not import a 1,600-line screen.
  //
  // No `amountBase` is passed: `WalletAsset.amount` is a formatted DISPLAY
  // string, and the page re-reads the authoritative balance itself.
  WalletAssetDetail.register((ctx, a) => AssetDetailScreen(
        asset: AssetRef(
          chain: a.chain,
          kind: a.isToken ? 'token' : 'native',
          symbol: a.symbol,
          decimals: a.decimals ?? 0,
          address: a.contract,
          name: a.name,
          logo: a.logoUri,
        ),
      ));
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<MultichainController>(
          create: (_) {
            final mc = MultichainController(app, appNavigatorKey)..init();
            // The liquidity singleton needs the account session for the one
            // call that writes to the shared treasury. Read lazily through a
            // closure rather than captured, so signing in or out takes effect
            // without rebuilding the provider. This used to live in the
            // exchange provider; it moved here when the custodial exchange was
            // removed, because the session has always come from here.
            LiquidityService.instance.accountToken = () => mc.moonpayBearer;
            return mc;
          },
        ),
        // The Blockle Bots view-model: a thin adapter over the real engine
        // (bots / bot_runner / arena / pnl / notify). It binds live orders to a
        // running agent channel's gate via the MultichainController.
        ChangeNotifierProvider<BotsController>(
          create: (ctx) => BotsController(ctx.read<MultichainController>()),
        ),
        // Cross-chain swap suite (preview; fail-closed). Custodial /
        // relayer-settled: a Blockle relayer escrows both deposits and pays
        // both sides out — NOT a trustless on-chain atomic swap. Drives
        // refunds of any expired/unfilled orders on resume.
        ChangeNotifierProvider<SwapController>(
          create: (ctx) => SwapController(ctx.read<MultichainController>())..init(),
        ),
        // The multi-chain WALLET view-model: a thin adapter over the real engines
        // (portfolio / activity / nft / walletconnect / addressbook / security).
        // It routes every dApp signing request through the shared security sheet
        // via the app navigator — no mock data, no new money path.
        ChangeNotifierProvider<WalletController>(
          create: (ctx) =>
              WalletController(ctx.read<MultichainController>(), appNavigatorKey)..init(),
        ),
        // The Blockle Liquidity treasury (app-wide singleton). The Liquidity
        // SCREEN is gone, but this service stays: it is where the bot engine
        // books its 0.05% fees, and it supplies the one BLOCK price the bots and
        // Developer Tools read. Deleting it would take the price feed and the
        // fee ledger with it.
        ChangeNotifierProvider<LiquidityService>.value(value: LiquidityService.instance),
        // Developer mode gate (off by default) — Developer Tools + testnets.
        ChangeNotifierProvider<DevSettings>.value(value: DevSettings.instance),
        // The in-app Marketplace: live business directory (categories + stores)
        // from blockle.org/api/market/*. Created lazily and left unloaded until
        // the user opens the Market tab, so it never touches device location at
        // app launch (IndexedStack builds every tab up front).
        ChangeNotifierProvider<MarketplaceController>(
          create: (_) => MarketplaceController(),
        ),
      ],
      child: const BlockleApp(),
    ),
  );
}

/// Subscribe to `blockle://dapp` deep links. [AppLinks] delivers both the
/// link that cold-started the app and every link that arrives while it runs;
/// each is handed to [DappLink], which ignores anything that is not our
/// scheme+host and drives the approval → resolve handshake.
void _initDappDeepLinks(AppState app) {
  final link = DappLink(app, appNavigatorKey);
  final appLinks = AppLinks();
  void route(Uri uri) {
    // `blockle:pay?…` / `blockle://pay?…` — a Blockle Pay payment request. Drop
    // the raw string in the Pay inbox and jump to the Pay tab (index 10), which
    // decodes it, shows the amount + live fiat, and routes into the pre-filled
    // Send review the payer signs. Anything else falls through to the dApp
    // handshake, which ignores non-dapp links.
    final s = uri.toString();
    if (PayUri.looksLike(s)) {
      PayInbox.instance.deliver(s);
      app.setTab(10);
      return;
    }
    link.handleUri(uri);
  }

  // Links received while the app is already running.
  appLinks.uriLinkStream.listen(route, onError: (_) {});
  // The link that launched the app from cold start (if any).
  appLinks.getInitialLink().then((uri) {
    if (uri != null) route(uri);
  }).catchError((_) {});
}

class BlockleApp extends StatelessWidget {
  const BlockleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Blockle',
      debugShowCheckedModeBanner: false,
      navigatorKey: appNavigatorKey,
      theme: Bk.theme(),
      // App-wide keyboard "Done" bar: whenever ANY keyboard is open (including the
      // numeric keypads that have no return key on iOS), a Done button floats just
      // above it and dismisses it. One place, every field — no per-field wiring.
      builder: (context, child) => _KeyboardDoneBar(child: child ?? const SizedBox()),
      home: const _Gate(),
    );
  }
}

/// Floats a "Done" button above the on-screen keyboard whenever one is visible,
/// so every text/number field in the app can minimize the keypad with one tap.
class _KeyboardDoneBar extends StatelessWidget {
  const _KeyboardDoneBar({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    final open = insets > 0;
    return Stack(children: [
      child,
      if (open)
        Positioned(
          left: 0,
          right: 0,
          bottom: insets,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              color: Bk.bgRaised2,
              border: Border(top: BorderSide(color: Bk.borderHair)),
              boxShadow: BkElev.overlay,
            ),
            child: Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: BkSpace.sm),
                child: BkButton.ghost(
                  label: 'Done',
                  onPressed: () =>
                      FocusManager.instance.primaryFocus?.unfocus(),
                ),
              ),
            ),
          ),
        ),
    ]);
  }
}

/// Routes between splash / onboarding / unlock / home based on wallet state.
class _Gate extends StatelessWidget {
  const _Gate();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (app.booting) return const _Splash();
    if (app.bootError != null) return _BootError(message: app.bootError!);
    if (!app.hasWallet) return const OnboardingScreen();
    if (!app.unlocked) return const UnlockScreen();
    return const HomeScreen();
  }
}

/// First frame of the app: the mark, the name, and an honest line about what is
/// happening. The skeleton bar is the loading affordance (it stills itself under
/// Reduce Motion) — no fake progress percentage, because nothing measures one.
class _Splash extends StatelessWidget {
  const _Splash();
  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      backgroundColor: Bk.bgBase,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: BkSpace.page),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Blockle3DLogo(size: 220),
                BkSpace.gapXl,
                Text('Blockle', style: BkType.title),
                BkSpace.gapSm,
                Text('Starting your wallet…', style: BkType.bodySm),
                BkSpace.gapLg,
                BkSkeleton(width: 132, height: 6, radius: BkRadius.full),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The wallet engine could not start. A designed failure: what happened, what
/// to do about it, the technical detail folded away, and the retry one tap
/// from the thumb.
class _BootError extends StatelessWidget {
  const _BootError({required this.message});
  final String message;
  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Blockle could not start',
      subtitle: 'Your wallets and keys are untouched — nothing was lost.',
      footer: BkButton.primary(
        label: 'Try again',
        icon: Icons.refresh_rounded,
        onPressed: () => context.read<AppState>().bootstrap(),
      ),
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkErrorBanner(
            message: 'The wallet engine failed to start',
            fix: 'Close Blockle completely and reopen it. If it keeps '
                'failing, restart your phone — your wallet files stay where '
                'they are.',
            detail: message,
          ),
          BkSpace.gapLg,
          const BkNotice(
            message: 'Nothing on this screen can touch your funds. Keys are '
                'only ever unlocked by your password.',
            icon: Icons.lock_outline_rounded,
          ),
        ],
      ),
    );
  }
}
