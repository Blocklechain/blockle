// screens/cards/cards_tab.dart — the NFT Cards surface: collection, packs,
// market, and the card detail page.
//
// Gated behind the `nftCards` dev flag and running on PAPER state only (see
// cards/cards_service.dart). Every surface that shows a BLOCK figure says so,
// because a simulated balance that looks real is worse than no balance at all.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:model_viewer_plus/model_viewer_plus.dart';

import '../../cards/card_catalog.dart';
import '../../cards/cards_service.dart';
import '../../cards/pool.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';

/// Rarity → the border/glow colour the gallery reads at a glance.
Color rarityColor(Rarity r) => switch (r) {
      Rarity.common => Bk.faint,
      Rarity.uncommon => Bk.statusGood,
      Rarity.rare => Bk.accent2,
      Rarity.epic => Bk.accent,
      Rarity.legendary => Bk.statusWarn,
      Rarity.mythic => Bk.statusBad,
    };

/// The baked `rip` clip is 2.000s in all four pack GLBs (TopSeal detaches,
/// Body tears, eight shards burst, the Card flies out and flips). Read off the
/// animation samplers rather than eyeballed, so the reveal hands over exactly
/// when the clip ends instead of cutting it short or sitting on a dead frame.
const Duration kRipDuration = Duration(milliseconds: 2000);

/// Longest we will wait for the viewer to report the model LOADED before giving
/// up and showing the card anyway.
///
/// The clip length is not a safe schedule on its own. Between mounting the
/// widget and the clip's first frame the viewer has to bind a loopback
/// `HttpServer`, build a `WKWebView`, fetch and parse `model-viewer.min.js`,
/// pull the 109 KB GLB back over that proxy, then decode it and compile
/// shaders. On a cold mid-range device that is most of a second or more, so a
/// bare 2s timer expires at roughly the moment the animation would begin — the
/// pack appears never to load or animate. The reveal is therefore driven by the
/// viewer's own `load` and `finished` events, and these timeouts exist only so
/// a viewer that never reports anything cannot trap the user in "Opening…".
const Duration kRipLoadTimeout = Duration(seconds: 9);

/// Once LOADED has arrived the clip is actually running, so this only has to
/// cover a missed `finished` event.
const Duration kRipPlayTimeout = Duration(milliseconds: 2000 + 1200);

/// Injected after `</model-viewer>`, so it runs at parse time — before the
/// deferred module upgrades the element, which is why the listeners are
/// attached rather than the state read.
///
/// It does two things Dart cannot. It reports `load`/`finished`/`error` back
/// over the [JavascriptChannel], and it starts the clip with an explicit
/// `repetitions: 1`: the `autoplay` attribute alone plays it an INFINITE number
/// of times, and an animation that never ends never fires `finished`, so there
/// would be no event to hand the reveal over on. The play call is deferred a
/// frame so it lands after model-viewer's own autoplay handling rather than
/// racing it.
const String _kRipJs = r'''
(function () {
  var mv = document.querySelector('model-viewer');
  function say(m) { try { BkRip.postMessage(String(m)); } catch (e) {} }
  if (!mv) { say('error:no-model-viewer-element'); return; }
  mv.addEventListener('error', function (e) {
    say('error:' + ((e && e.detail && e.detail.type) || 'load-failed'));
  });
  mv.addEventListener('load', function () {
    requestAnimationFrame(function () {
      try {
        var have = mv.availableAnimations || [];
        if (have.indexOf('rip') < 0) { say('error:no-rip-clip:' + have.join('|')); return; }
        mv.animationName = 'rip';
        mv.currentTime = 0;
        mv.play({ repetitions: 1 });
        say('loaded');
      } catch (err) { say('error:play:' + err); }
    });
  });
  mv.addEventListener('finished', function () { say('finished'); });
})();
''';

enum _Pane { collection, packs, market }

class CardsTab extends StatefulWidget {
  /// [service] is optional so this stays `const`-constructible and can live in
  /// HomeScreen's `static const _pages` list. The shared [cardsService]
  /// singleton is resolved at build time instead; a test can still inject its
  /// own. (A const constructor cannot take a non-const default, which is why
  /// this is nullable rather than defaulted.)
  const CardsTab({super.key, this.service});
  final CardsService? service;

  @override
  State<CardsTab> createState() => _CardsTabState();
}

class _CardsTabState extends State<CardsTab> {
  _Pane _pane = _Pane.collection;

  CardsService get _svc => widget.service ?? cardsService;

  @override
  void initState() {
    super.initState();
    _svc.addListener(_onChange);
    if (!_svc.loaded) _svc.init();
  }

  @override
  void dispose() {
    _svc.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = _svc;
    return BkScaffold(
      title: 'Cards',
      subtitle: 'Collect, open packs, trade',
      showBack: false,
      scrollable: true,
      onRefresh: () => s.init(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // THE SIMULATION NOTICE IS FIRST AND IS NOT DISMISSIBLE. Every number
          // below it is made up; a player must not be able to scroll past that
          // fact or mistake this for their wallet.
          const BkNotice(
            tone: BkTone.warn,
            icon: Icons.science_outlined,
            message: 'Simulation. These cards, the pool and the balance are '
                'local test data — no BLOCK moves, nothing is minted on chain, '
                'and the draw is not yet provably fair.',
          ),
          BkSpace.gapLg,
          _PoolHeader(service: s),
          BkSpace.gapLg,
          BkSegmented<_Pane>(
            value: _pane,
            onChanged: (p) => setState(() => _pane = p),
            segments: const [
              BkSegment(value: _Pane.collection, label: 'My cards'),
              BkSegment(value: _Pane.packs, label: 'Open packs'),
              BkSegment(value: _Pane.market, label: 'Market'),
            ],
          ),
          BkSpace.gapLg,
          if (!s.loaded)
            const _LoadingGrid()
          else
            switch (_pane) {
              _Pane.collection => _Collection(service: s),
              _Pane.packs => _Packs(service: s),
              _Pane.market => _Market(service: s),
            },
          BkSpace.gapXxl,
        ],
      ),
    );
  }
}

/// Pool balance + the headline Pool Index.
class _PoolHeader extends StatelessWidget {
  const _PoolHeader({required this.service});
  final CardsService service;

  @override
  Widget build(BuildContext context) {
    final p = service.pool;
    final c = service.config;
    final idx = p.poolIndex(c);
    final up = idx >= 1.0;
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Pool Index', style: BkType.label),
                    BkSpace.gapXs,
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(idx.toStringAsFixed(3),
                            style: BkType.amountTitle
                                .copyWith(color: up ? Bk.statusGood : Bk.statusBad)),
                        BkSpace.hXs,
                        Icon(
                          up ? Icons.trending_up_rounded : Icons.trending_down_rounded,
                          size: 18,
                          color: up ? Bk.statusGood : Bk.statusBad,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              // The pool is BLOCK-denominated, so no fiat figure here — that is
              // the standing rule, and BkAmount enforces it with chain:'block'.
              BkAmount.value(
                p.balanceBlock,
                symbol: 'BLOCK',
                chain: 'block',
                label: 'In the pool',
                alignEnd: true,
              ),
            ],
          ),
          BkSpace.gapMd,
          const BkDivider(),
          BkSpace.gapMd,
          Text(
            'The index rises as packs are bought and falls as cards are '
            'redeemed. What a card actually pays uses a buffered fair-share '
            'formula, so the pool always keeps a reserve.',
            style: BkType.caption,
          ),
        ],
      ),
    );
  }
}

class _LoadingGrid extends StatelessWidget {
  const _LoadingGrid();
  @override
  Widget build(BuildContext context) => GridView.count(
        crossAxisCount: 3,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: BkSpace.sm,
        crossAxisSpacing: BkSpace.sm,
        childAspectRatio: 0.8,
        children: List.generate(
            6, (_) => BkSkeleton(height: 140, radius: BkRadius.md)),
      );
}

// ------------------------------------------------------------------ collection
class _Collection extends StatefulWidget {
  const _Collection({required this.service});
  final CardsService service;
  @override
  State<_Collection> createState() => _CollectionState();
}

class _CollectionState extends State<_Collection> {
  Rarity? _rarity;
  String? _type;

  @override
  Widget build(BuildContext context) {
    final s = widget.service;
    var cards = s.owned;
    if (_rarity != null) {
      cards = cards.where((c) => c.rarity == _rarity).toList();
    }
    if (_type != null) {
      cards = cards
          .where((c) => s.catalog?.byId[c.cardId]?.type == _type)
          .toList();
    }

    if (s.owned.isEmpty) {
      return BkEmptyState(
        headline: 'No cards yet',
        body: 'Open a pack to mint your first card. It appears here the moment '
            'it is drawn.',
        icon: Icons.style_outlined,
        actionLabel: 'Open a pack',
        onAction: () {
          // Handing the player to the pane that resolves the empty state is
          // the whole job of an empty state.
          final tab = context.findAncestorStateOfType<_CardsTabState>();
          tab?.setState(() => tab._pane = _Pane.packs);
        },
      );
    }

    final types = {
      for (final c in s.owned) s.catalog?.byId[c.cardId]?.type ?? '',
    }..removeWhere((t) => t.isEmpty);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              BkChip(
                label: 'All',
                selected: _rarity == null && _type == null,
                onTap: () => setState(() {
                  _rarity = null;
                  _type = null;
                }),
              ),
              for (final r in Rarity.values.reversed) ...[
                BkSpace.hXs,
                BkChip(
                  label: rarityName(r),
                  selected: _rarity == r,
                  onTap: () => setState(() => _rarity = _rarity == r ? null : r),
                ),
              ],
              for (final t in types) ...[
                BkSpace.hXs,
                BkChip(
                  label: t,
                  selected: _type == t,
                  onTap: () => setState(() => _type = _type == t ? null : t),
                ),
              ],
            ],
          ),
        ),
        BkSpace.gapLg,
        if (cards.isEmpty)
          const BkEmptyState(
            headline: 'Nothing matches that filter',
            body: 'Clear the filters to see your whole collection.',
            icon: Icons.filter_alt_off_outlined,
            compact: true,
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: cards.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: BkSpace.sm,
              crossAxisSpacing: BkSpace.sm,
              childAspectRatio: 0.72,
            ),
            itemBuilder: (_, i) => _CardThumb(
              service: s,
              card: cards[i],
              onTap: () => _openDetail(context, s, cards[i]),
            ),
          ),
      ],
    );
  }

  void _openDetail(BuildContext context, CardsService s, OwnedCard c) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CardDetailScreen(service: s, card: c),
    ));
  }
}

/// A single card in the grid: art, rarity-coloured border, live redeem value.
class _CardThumb extends StatelessWidget {
  const _CardThumb({
    required this.service,
    required this.card,
    required this.onTap,
  });

  final CardsService service;
  final OwnedCard card;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final def = service.catalog?.byId[card.cardId];
    final col = rarityColor(card.rarity);
    return Semantics(
      button: true,
      label: '${def?.name ?? card.cardId}, ${rarityName(card.rarity)}',
      child: GestureDetector(
        onTap: () {
          BkHaptics.tap();
          onTap();
        },
        child: Container(
          decoration: BoxDecoration(
            color: Bk.bgRaised,
            borderRadius: BkRadius.brMd,
            border: Border.all(color: col.withValues(alpha: 0.55), width: 1.5),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _CardArt(service: service, def: def)),
              Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: BkSpace.sm, vertical: BkSpace.xs),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      def?.name ?? card.cardId,
                      style: BkType.labelSm,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      rarityName(card.rarity),
                      style: BkType.caption.copyWith(color: col),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Art from the disk cache, with an honest placeholder while it loads and a
/// labelled fallback if it cannot be fetched — never a broken-image glyph.
class _CardArt extends StatelessWidget {
  const _CardArt({required this.service, required this.def});
  final CardsService service;
  final CardDef? def;

  @override
  Widget build(BuildContext context) {
    final d = def;
    if (d == null) {
      return const ColoredBox(color: Bk.bgSunken);
    }
    return FutureBuilder<File?>(
      future: service.artFor(d),
      builder: (_, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const BkSkeleton(height: double.infinity, radius: 0);
        }
        final f = snap.data;
        if (f == null) {
          return ColoredBox(
            color: Bk.bgSunken,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(BkSpace.sm),
                child: Text('Art unavailable',
                    textAlign: TextAlign.center, style: BkType.caption),
              ),
            ),
          );
        }
        return Image.file(f, fit: BoxFit.cover, gaplessPlayback: true);
      },
    );
  }
}

// ----------------------------------------------------------------- open packs
class _Packs extends StatefulWidget {
  const _Packs({required this.service});
  final CardsService service;
  @override
  State<_Packs> createState() => _PacksState();
}

class _PacksState extends State<_Packs> {
  bool _busy = false;

  static const _models = {
    PackTier.bronze: 'assets/cards/pack_1block.glb',
    PackTier.silver: 'assets/cards/pack_10block.glb',
    PackTier.gold: 'assets/cards/pack_100block.glb',
    PackTier.premium: 'assets/cards/pack_premium.glb',
  };

  static const _labels = {
    PackTier.bronze: 'Bronze',
    PackTier.silver: 'Chrome',
    PackTier.gold: 'Gold',
    PackTier.premium: 'Prismatic',
  };

  @override
  Widget build(BuildContext context) {
    final s = widget.service;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BkCard(
          tone: BkCardTone.sunken,
          child: Row(
            children: [
              Expanded(
                child: Text('Simulated balance', style: BkType.label),
              ),
              BkAmount.value(
                s.paperBalanceBlock,
                symbol: 'BLOCK',
                chain: 'block',
                alignEnd: true,
              ),
            ],
          ),
        ),
        BkSpace.gapLg,
        for (final tier in PackTier.values) ...[
          _PackCard(
            tier: tier,
            label: _labels[tier] ?? tier.name,
            model: _models[tier],
            service: s,
            busy: _busy,
            onBuy: () => _buy(tier),
          ),
          BkSpace.gapMd,
        ],
        BkSpace.gapSm,
        // PUBLISHED ODDS. Required by App Store 3.1.1 for a paid random draw,
        // and the right thing to do regardless — these are the real numbers the
        // draw uses, read straight off the config rather than retyped.
        BkSectionHeader(
          title: 'Odds',
          subtitle: 'The actual draw probabilities, per pack.',
        ),
        for (final tier in PackTier.values)
          _OddsTable(tier: tier, config: s.config, label: _labels[tier] ?? ''),
      ],
    );
  }

  Future<void> _buy(PackTier tier) async {
    setState(() => _busy = true);
    final res = await widget.service.openPack(tier);
    if (!mounted) return;
    setState(() => _busy = false);
    if (res == null) {
      final msg = widget.service.lastError ?? 'That pack could not be opened.';
      bkSnack(context, msg);
      return;
    }
    await showDialog<void>(
      context: context,
      barrierColor: Bk.scrim,
      builder: (_) => _RevealDialog(
        service: widget.service,
        result: res,
        packModel: _PacksState._models[tier]!,
      ),
    );
  }
}

class _PackCard extends StatelessWidget {
  const _PackCard({
    required this.tier,
    required this.label,
    required this.model,
    required this.service,
    required this.busy,
    required this.onBuy,
  });

  final PackTier tier;
  final String label;
  final String? model;
  final CardsService service;
  final bool busy;
  final VoidCallback onBuy;

  @override
  Widget build(BuildContext context) {
    final price = service.config.packPriceBlock[tier] ?? 0;
    final mythic = service.config.mythicOdds(tier);
    return BkCard(
      child: Row(
        children: [
          // The GLB packs are the only bundled card asset (107 KB each, ~428 KB
          // total — the card ART is CDN-served, see card_catalog.dart).
          //
          // A STILL ON THE SHELF, THE REAL MODEL ON OPEN. model_viewer_plus
          // renders through a WebView, so four of them side by side would mean
          // four web views idling on a list screen. The baked `rip` clip plays
          // in the reveal instead, where exactly one is on screen.
          Container(
            width: 64,
            height: 84,
            decoration: BoxDecoration(
              color: Bk.bgSunken,
              borderRadius: BkRadius.brSm,
              border: Border.all(color: Bk.borderHair),
            ),
            child: Center(
              child: Icon(Icons.inventory_2_outlined,
                  color: rarityColor(tier == PackTier.premium
                      ? Rarity.mythic
                      : tier == PackTier.gold
                          ? Rarity.epic
                          : tier == PackTier.silver
                              ? Rarity.rare
                              : Rarity.common)),
            ),
          ),
          BkSpace.hMd,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('$label pack', style: BkType.titleSm),
                BkSpace.gapXs,
                Text(
                  mythic > 0
                      ? 'Mythic: about 1 in ${(1 / mythic).round()}'
                      : 'Fiat pack — best odds',
                  style: BkType.caption,
                ),
              ],
            ),
          ),
          BkSpace.hMd,
          if (price > 0)
            BkButton.secondary(
              label: '${price.toStringAsFixed(0)} BLOCK',
              size: BkButtonSize.compact,
              expand: false,
              loading: busy,
              onPressed: busy ? null : onBuy,
            )
          else
            BkButton.ghost(
              label: 'Fiat',
              size: BkButtonSize.compact,
              expand: false,
              // Premium is a MoonPay purchase. It is NOT wired: selling a
              // random-draw pack for fiat inside an iOS app is exactly the
              // loot-box / IAP question that needs answering first.
              onPressed: () => bkSnack(
                  context,
                  'The fiat pack is not enabled. Buying a random pack with '
                  'real money needs the loot-box and IAP questions settled '
                  'first.'),
            ),
        ],
      ),
    );
  }
}

class _OddsTable extends StatelessWidget {
  const _OddsTable(
      {required this.tier, required this.config, required this.label});
  final PackTier tier;
  final PoolConfig config;
  final String label;

  @override
  Widget build(BuildContext context) {
    final odds = config.oddsFor(tier);
    return BkCard(
      tone: BkCardTone.sunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: BkType.labelSm),
          BkSpace.gapSm,
          for (final r in Rarity.values.reversed)
            Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.xxs),
              child: Row(
                children: [
                  Expanded(
                      child: Text(rarityName(r),
                          style: BkType.caption
                              .copyWith(color: rarityColor(r)))),
                  Text(
                    _pct(odds[r] ?? 0),
                    style: BkType.caption.copyWith(
                        fontFeatures: BkType.tabular, color: Bk.textSecondary),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Rare events read better as "1 in N" than as "0.002%".
  static String _pct(double p) {
    if (p <= 0) return '—';
    if (p < 0.001) return '1 in ${(1 / p).round()}';
    return '${(p * 100).toStringAsFixed(p < 0.01 ? 3 : 1)}%';
  }
}

/// The reveal. The spec's rip animation wants per-mesh control the renderer
/// cannot give, so this is the part that IS achievable natively: a flip into
/// the drawn card with a rarity-coloured glow and haptics.
class _RevealDialog extends StatefulWidget {
  const _RevealDialog({
    required this.service,
    required this.result,
    required this.packModel,
  });
  final CardsService service;
  final PackResult result;
  final String packModel;
  @override
  State<_RevealDialog> createState() => _RevealDialogState();
}

class _RevealDialogState extends State<_RevealDialog>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: BkDur.slow,
  );

  /// True while the GLB's `rip` clip is playing. The card is not shown — and
  /// crucially its RARITY is not shown — until the clip ends, or the reveal
  /// would be spoiled before the pack finished opening.
  bool _ripping = true;
  Timer? _ripTimer;

  @override
  void initState() {
    super.initState();
    final reduced =
        WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
            .disableAnimations;
    if (reduced) {
      // Reduced motion means no 2s animation and no spinning card: go straight
      // to the result.
      _ripping = false;
      _c.value = 1;
    } else {
      // Only a watchdog — the handover itself comes from `finished`.
      _ripTimer = Timer(kRipLoadTimeout, () => _endRip('load timed out'));
    }
  }

  /// Handles one message from the injected JS. Anything other than a clean
  /// `finished` still ends the rip: a pack that will not animate must never
  /// hold the card hostage, because the card has already been bought and the
  /// draw was already decided server-side.
  void _onRipMessage(String message) {
    if (!mounted || !_ripping) return;
    if (message == 'loaded') {
      // The clip is genuinely running now, so swap the generous load watchdog
      // for one just longer than the clip.
      _ripTimer?.cancel();
      _ripTimer = Timer(kRipPlayTimeout, () => _endRip('clip never finished'));
      return;
    }
    if (message == 'finished') {
      _endRip(null);
      return;
    }
    if (message.startsWith('error')) {
      debugPrint('[cards] pack model failed: $message');
      _endRip(message);
    }
  }

  /// Idempotent: the watchdog and `finished` race by design, and whichever
  /// arrives first wins.
  void _endRip(String? why) {
    if (!mounted || !_ripping) return;
    if (why != null) debugPrint('[cards] rip ended early: $why');
    _ripTimer?.cancel();
    _ripTimer = null;
    BkHaptics.success();
    setState(() => _ripping = false);
    _c.forward();
  }

  @override
  void dispose() {
    _ripTimer?.cancel();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.result;
    final col = rarityColor(r.card.rarity);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(BkSpace.xl),
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, __) {
          final t = Curves.easeOutBack.transform(_c.value.clamp(0.0, 1.0));
          return Transform.scale(
            scale: 0.85 + 0.15 * t,
            child: Opacity(
              opacity: _c.value.clamp(0.0, 1.0),
              child: BkCard(
                shadow: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                        child: Text(
                            _ripping ? 'Opening…' : rarityName(r.card.rarity),
                            style: BkType.title.copyWith(
                                color: _ripping ? Bk.textSecondary : col))),
                    BkSpace.gapMd,
                    AspectRatio(
                      aspectRatio: 0.8,
                      child: _ripping
                          // The baked clip does the work the spec described:
                          // TopSeal detaches, Body tears, eight shards burst,
                          // and the Card flies out and flips.
                          ? ModelViewer(
                              key: const ValueKey('rip'),
                              src: widget.packModel,
                              alt: 'Opening the pack',
                              // autoPlay stays on as a fallback: if the channel
                              // is somehow unavailable the pack still visibly
                              // moves and the watchdog ends the rip, rather
                              // than sitting on a dead frame 0.
                              autoPlay: true,
                              animationName: 'rip',
                              cameraControls: false,
                              disableZoom: true,
                              backgroundColor: Colors.transparent,
                              relatedJs: _kRipJs,
                              javascriptChannels: {
                                JavascriptChannel(
                                  'BkRip',
                                  onMessageReceived: (m) =>
                                      _onRipMessage(m.message),
                                ),
                              },
                            )
                          : DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: BkRadius.brMd,
                                border: Border.all(color: col, width: 2),
                                boxShadow: [
                                  BoxShadow(
                                      color: col.withValues(alpha: 0.35),
                                      blurRadius: 24),
                                ],
                              ),
                              child: ClipRRect(
                                borderRadius: BkRadius.brMd,
                                child: _CardArt(
                                    service: widget.service, def: r.def),
                              ),
                            ),
                    ),
                    BkSpace.gapMd,
                    if (_ripping)
                      Text('Ripping the seal…',
                          style: BkType.caption, textAlign: TextAlign.center)
                    else ...[
                    Text(r.def.name, style: BkType.titleSm),
                    BkSpace.gapXs,
                    BkAmount.value(
                      r.redeemValueBlock,
                      symbol: 'BLOCK',
                      chain: 'block',
                      label: 'Redeems for',
                    ),
                    if (!r.seed.provablyFair) ...[
                      BkSpace.gapMd,
                      const BkNotice(
                        tone: BkTone.warn,
                        message: 'This roll was generated locally, so it is not '
                            'provably fair yet.',
                      ),
                    ],
                    BkSpace.gapLg,
                    BkButton.primary(
                      label: 'Add to my cards',
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ----------------------------------------------------------------- market
class _Market extends StatelessWidget {
  const _Market({required this.service});
  final CardsService service;

  @override
  Widget build(BuildContext context) {
    final listings = service.listings;
    final floors = service.floorByRarity();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (floors.isNotEmpty) ...[
          BkCard(
            tone: BkCardTone.sunken,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Floor price', style: BkType.labelSm),
                BkSpace.gapSm,
                for (final e in floors.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: BkSpace.xxs),
                    child: Row(
                      children: [
                        Expanded(
                            child: Text(rarityName(e.key),
                                style: BkType.caption
                                    .copyWith(color: rarityColor(e.key)))),
                        BkAmount.value(
                          e.value,
                          symbol: 'BLOCK',
                          chain: 'block',
                          size: BkAmountSize.caption,
                          alignEnd: true,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          BkSpace.gapLg,
        ],
        if (listings.isEmpty)
          const BkEmptyState(
            headline: 'Nothing listed',
            body: 'Open a card from your collection and list it to see it here. '
                'Listings are priced in BLOCK.',
            icon: Icons.storefront_outlined,
          )
        else
          BkTileGroup(children: [
            for (final l in listings)
              BkTile(
                title: service.catalog?.byId[l.card.cardId]?.name ??
                    l.card.cardId,
                subtitle:
                    '${rarityName(l.card.rarity)} · ${l.isMine ? 'your listing' : l.seller}',
                trailing: BkAmount.value(
                  l.priceBlock,
                  symbol: 'BLOCK',
                  chain: 'block',
                  size: BkAmountSize.caption,
                  alignEnd: true,
                ),
                chevron: false,
                onTap: l.isMine
                    ? () => service.cancelListing(l.listingId)
                    : null,
              ),
          ]),
      ],
    );
  }
}

// ----------------------------------------------------------------- detail
class CardDetailScreen extends StatelessWidget {
  const CardDetailScreen({
    super.key,
    required this.service,
    required this.card,
  });

  final CardsService service;
  final OwnedCard card;

  @override
  Widget build(BuildContext context) {
    final def = service.catalog?.byId[card.cardId];
    final col = rarityColor(card.rarity);
    final value = service.redeemValueOf(card);
    final listed = service.isListed(card);

    return BkScaffold(
      title: def?.name ?? card.cardId,
      subtitle: rarityName(card.rarity),
      scrollable: true,
      footer: BkFooterBar(
        child: Row(children: [
          Expanded(
            child: BkButton.secondary(
              label: listed ? 'Cancel listing' : 'List for sale',
              onPressed: () => _list(context, listed),
            ),
          ),
          BkSpace.hSm,
          Expanded(
            child: BkButton.destructive(
              label: 'Redeem',
              onPressed: () => _redeem(context, value),
            ),
          ),
        ]),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 0.8,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BkRadius.brLg,
                border: Border.all(color: col, width: 2),
              ),
              child: ClipRRect(
                borderRadius: BkRadius.brLg,
                child: _CardArt(service: service, def: def),
              ),
            ),
          ),
          BkSpace.gapLg,
          BkCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                BkAmount.value(
                  value,
                  symbol: 'BLOCK',
                  chain: 'block',
                  size: BkAmountSize.hero,
                  label: 'Redeems for, right now',
                ),
                BkSpace.gapSm,
                Text(
                  'This moves with the pool: it falls as cards are redeemed and '
                  'rises as packs are bought. Redeeming burns the card.',
                  style: BkType.caption,
                ),
              ],
            ),
          ),
          BkSpace.gapLg,
          BkTileGroup(children: [
            BkKeyValue(label: 'Rarity', text: rarityName(card.rarity)),
            if (def != null) BkKeyValue(label: 'Type', text: def.type),
            if (def != null) BkKeyValue(label: 'Element', text: def.element),
            BkKeyValue(label: 'Token', text: card.tokenId, mono: true),
          ]),
          if (def != null && def.prompt.isNotEmpty) ...[
            BkSpace.gapLg,
            BkSectionHeader(
              title: 'How the art was made',
              subtitle: 'The generation prompt, kept as provenance.',
            ),
            BkCard(
              tone: BkCardTone.sunken,
              child: Text(def.prompt, style: BkType.caption),
            ),
          ],
          BkSpace.gapXxl,
        ],
      ),
    );
  }

  Future<void> _list(BuildContext context, bool listed) async {
    if (listed) {
      final l = service.listings
          .firstWhere((x) => x.card.tokenId == card.tokenId);
      await service.cancelListing(l.listingId);
      if (context.mounted) bkSnack(context, 'Listing cancelled.');
      return;
    }
    final ctrl = TextEditingController(
        text: service.redeemValueOf(card).toStringAsFixed(4));
    final price = await bkShowSheet<double>(
      context,
      title: 'List for sale',
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BkField(
            controller: ctrl,
            label: 'Price in BLOCK',
            keyboardType: TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            helper: 'Buyers pay in BLOCK. Redeem value is only a reference.',
          ),
          BkSpace.gapLg,
          BkButton.primary(
            label: 'List it',
            onPressed: () =>
                Navigator.of(ctx).pop(double.tryParse(ctrl.text.trim())),
          ),
        ],
      ),
    );
    if (price == null || price <= 0) return;
    await service.list(card, price);
    if (context.mounted) bkSnack(context, 'Listed for $price BLOCK.');
  }

  Future<void> _redeem(BuildContext context, double value) async {
    // Burning is irreversible, so it is confirmed with the number stated.
    final ok = await bkConfirmDestructive(
      context,
      title: 'Redeem this card?',
      message: 'It will be burned and the pool will pay you about '
          '${value.toStringAsFixed(4)} BLOCK.',
      confirmLabel: 'Redeem and burn',
      consequence: 'The card is destroyed. There is no way to get it back.',
    );
    if (!ok) return;
    final paid = await service.redeem(card);
    if (!context.mounted) return;
    Navigator.of(context).pop();
    bkSnack(context,
        paid == null ? 'That card is gone.' : 'Redeemed for $paid BLOCK.');
  }
}
