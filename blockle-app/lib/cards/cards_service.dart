// cards/cards_service.dart — collection state, pack opening, redemption and
// marketplace listings for the NFT Cards feature.
//
// ---------------------------------------------------------------------------
// THIS IS PAPER MODE AND ONLY PAPER MODE
// ---------------------------------------------------------------------------
// Nothing here moves BLOCK, signs anything, or touches the chain. Balances,
// mints, burns and listings are local simulation, persisted to a JSON file so a
// collection survives a restart. [isPaper] is hardcoded true and the UI states
// it on every surface that shows a number.
//
// That is deliberate, and it is what the handoff itself asks for ("Testnet
// first with a faucet BLOCK pool before touching real treasury funds"). Three
// things must land before a single real BLOCK is at stake:
//
//  1. A commit-reveal draw. The chain has no VRF, so [openPack] takes its roll
//     from [DrawSeed], which in paper mode is local and therefore NOT provably
//     fair — the UI says so. Real mode needs the server's seed committed before
//     the buy and revealed after, so a player can verify the roll was not
//     chosen after seeing what they would win.
//  2. Atomic buy→mint and redeem→burn against the pool, with a rate limit on
//     round-trips. Without it the mint/redeem pair is a sandwich target even
//     with a positive house edge.
//  3. Counsel on loot-box / securities exposure, and published odds.
//
// The economics in cards/pool.dart are already verified and solvent; this file
// is the part that is intentionally not wired to money yet.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'card_catalog.dart';
import 'pool.dart';

/// One owned card. `mintedAt` and `serial` exist so two copies of the same
/// catalog card are distinguishable in the gallery and in a listing.
class OwnedCard {
  const OwnedCard({
    required this.tokenId,
    required this.cardId,
    required this.rarity,
    required this.mintedAtMs,
    required this.fromTier,
  });

  final String tokenId;
  final String cardId;
  final Rarity rarity;
  final int mintedAtMs;
  final PackTier fromTier;

  Map<String, dynamic> toJson() => {
        'tokenId': tokenId,
        'cardId': cardId,
        'rarity': rarityName(rarity),
        'mintedAtMs': mintedAtMs,
        'fromTier': fromTier.name,
      };

  static OwnedCard fromJson(Map<String, dynamic> j) => OwnedCard(
        tokenId: (j['tokenId'] ?? '').toString(),
        cardId: (j['cardId'] ?? '').toString(),
        rarity: rarityFromName((j['rarity'] ?? 'Common').toString()),
        mintedAtMs: (j['mintedAtMs'] as num?)?.toInt() ?? 0,
        fromTier: PackTier.values.firstWhere(
          (t) => t.name == (j['fromTier'] ?? 'bronze'),
          orElse: () => PackTier.bronze,
        ),
      );
}

/// A marketplace listing, priced in BLOCK.
class CardListing {
  const CardListing({
    required this.listingId,
    required this.card,
    required this.priceBlock,
    required this.seller,
    required this.listedAtMs,
  });

  final String listingId;
  final OwnedCard card;
  final double priceBlock;

  /// 'me' for the local player's listings; anything else is a simulated peer.
  final String seller;
  final int listedAtMs;

  bool get isMine => seller == 'me';

  Map<String, dynamic> toJson() => {
        'listingId': listingId,
        'card': card.toJson(),
        'priceBlock': priceBlock,
        'seller': seller,
        'listedAtMs': listedAtMs,
      };

  static CardListing fromJson(Map<String, dynamic> j) => CardListing(
        listingId: (j['listingId'] ?? '').toString(),
        card: OwnedCard.fromJson(
            (j['card'] as Map?)?.cast<String, dynamic>() ?? const {}),
        priceBlock: (j['priceBlock'] as num?)?.toDouble() ?? 0,
        seller: (j['seller'] ?? '').toString(),
        listedAtMs: (j['listedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// The roll that decides a pack.
///
/// Separated out so the draw is never a bare `Random()` call buried in a
/// handler. In paper mode [provablyFair] is false and the UI must say so; real
/// mode supplies a server seed that was committed before the purchase.
class DrawSeed {
  const DrawSeed({
    required this.roll,
    required this.provablyFair,
    this.commitment,
    this.serverSeed,
  });

  final double roll;
  final bool provablyFair;
  final String? commitment;
  final String? serverSeed;
}

/// Result of opening one pack.
class PackResult {
  const PackResult({
    required this.card,
    required this.def,
    required this.redeemValueBlock,
    required this.seed,
  });

  final OwnedCard card;
  final CardDef def;
  final double redeemValueBlock;
  final DrawSeed seed;
}

class CardsService extends ChangeNotifier {
  CardsService({
    PoolConfig? config,
    CardCatalogLoader? loader,
    Random? random,
  })  : config = config ?? const PoolConfig(),
        _loader = loader ?? CardCatalogLoader(),
        _rng = random ?? Random() {
    // A config that mints more than it charges must not run, even in paper
    // mode — paper is where the numbers get believed before they get shipped.
    this.config.assertSolvent();
  }

  /// Hardcoded. There is no setter and no flag that flips it; turning this
  /// feature into something that spends real BLOCK is a deliberate code change
  /// reviewed on its own, not a runtime toggle someone can find.
  static const bool isPaper = true;

  final PoolConfig config;
  final CardCatalogLoader _loader;
  final Random _rng;

  CardCatalog? _catalog;
  CardCatalog? get catalog => _catalog;

  final List<OwnedCard> _owned = [];
  List<OwnedCard> get owned => List.unmodifiable(_owned);

  final List<CardListing> _listings = [];
  List<CardListing> get listings => List.unmodifiable(_listings);

  /// Simulated spendable BLOCK, so packs can be bought in paper mode without a
  /// wallet balance. NOT the player's real balance.
  double paperBalanceBlock = 500.0;

  double _poolBalance = 0;
  double _outstandingWeight = 0;
  bool _loaded = false;
  bool get loaded => _loaded;
  String? lastError;

  PoolState get pool => PoolState(
        balanceBlock: _poolBalance,
        outstandingWeight: _outstandingWeight,
      );

  double redeemValueOf(OwnedCard c) => pool.redeemValue(c.rarity, config);

  /// Load the catalog and any persisted paper collection.
  Future<void> init() async {
    try {
      _catalog = await _loader.load();
      await _restore();
      if (_poolBalance <= 0) _poolBalance = config.seedBlock;
      lastError = _catalog == null || _catalog!.isEmpty
          ? 'The card catalog is empty — the art side publishes it to '
              '$kCardsOrigin/manifest.jsonl.'
          : null;
    } catch (e) {
      lastError = e.toString();
    } finally {
      _loaded = true;
      notifyListeners();
    }
  }

  // ------------------------------------------------------------- pack open
  /// Buy and open one pack.
  ///
  /// Order matters: the price goes INTO the pool before the draw is priced, so
  /// the card's value reflects the pool it was actually minted from. Paying out
  /// against a pre-buy pool would be a (small) free lunch.
  Future<PackResult?> openPack(PackTier tier) async {
    final cat = _catalog;
    if (cat == null || cat.isEmpty) {
      lastError = 'No catalog loaded, so there is nothing to mint.';
      notifyListeners();
      return null;
    }
    final price = config.packPriceBlock[tier] ?? 0;
    if (price > 0 && paperBalanceBlock < price) {
      lastError = 'Not enough simulated BLOCK for this pack.';
      notifyListeners();
      return null;
    }

    final seed = _drawSeed();
    final rarity = drawRarity(tier, seed.roll, config);

    // The art side generates progressively, so a rarity may have no cards yet.
    // Fall back DOWNWARD to the nearest rarity that exists rather than minting
    // a card we cannot display — and never silently upgrade the player.
    var pick = cat.ofRarity(rarity);
    var actual = rarity;
    if (pick.isEmpty) {
      for (final r in Rarity.values.reversed) {
        if (r.index <= rarity.index && cat.ofRarity(r).isNotEmpty) {
          pick = cat.ofRarity(r);
          actual = r;
          break;
        }
      }
    }
    if (pick.isEmpty) {
      lastError = 'The catalog has no cards to mint yet.';
      notifyListeners();
      return null;
    }

    final def = pick[_rng.nextInt(pick.length)];
    final now = DateTime.now().millisecondsSinceEpoch;
    final card = OwnedCard(
      tokenId: 'paper-$now-${_rng.nextInt(1 << 32)}',
      cardId: def.id,
      rarity: actual,
      mintedAtMs: now,
      fromTier: tier,
    );

    paperBalanceBlock -= price;
    _poolBalance += price;
    _outstandingWeight += config.weightOf(actual);
    _owned.insert(0, card); // newest first: it auto-appears in My Cards
    lastError = null;
    await _persist();
    notifyListeners();

    return PackResult(
      card: card,
      def: def,
      redeemValueBlock: pool.redeemValue(actual, config),
      seed: seed,
    );
  }

  /// In paper mode the roll is local, which is NOT provably fair. Real mode
  /// must replace this with a seed the server committed to before the buy.
  DrawSeed _drawSeed() =>
      DrawSeed(roll: _rng.nextDouble(), provablyFair: false);

  // ---------------------------------------------------------------- redeem
  /// Burn a card back to BLOCK at the pool's current fair-share value.
  Future<double?> redeem(OwnedCard card) async {
    final i = _owned.indexWhere((c) => c.tokenId == card.tokenId);
    if (i < 0) return null;
    final payout = pool.redeemValue(card.rarity, config);
    _owned.removeAt(i);
    _listings.removeWhere((l) => l.card.tokenId == card.tokenId);
    _poolBalance -= payout;
    _outstandingWeight -= config.weightOf(card.rarity);
    if (_outstandingWeight < 0) _outstandingWeight = 0;
    paperBalanceBlock += payout;
    await _persist();
    notifyListeners();
    return payout;
  }

  // ----------------------------------------------------------- marketplace
  Future<void> list(OwnedCard card, double priceBlock) async {
    if (priceBlock <= 0) return;
    if (_listings.any((l) => l.card.tokenId == card.tokenId)) return;
    _listings.insert(
      0,
      CardListing(
        listingId: 'l-${DateTime.now().millisecondsSinceEpoch}',
        card: card,
        priceBlock: priceBlock,
        seller: 'me',
        listedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _persist();
    notifyListeners();
  }

  Future<void> cancelListing(String listingId) async {
    _listings.removeWhere((l) => l.listingId == listingId && l.isMine);
    await _persist();
    notifyListeners();
  }

  /// The floor price per rarity across live listings — what the Marketplace
  /// header shows. Absent rarities are simply missing from the map rather than
  /// reported as a zero floor, which would read as "free".
  Map<Rarity, double> floorByRarity() {
    final out = <Rarity, double>{};
    for (final l in _listings) {
      final cur = out[l.card.rarity];
      if (cur == null || l.priceBlock < cur) out[l.card.rarity] = l.priceBlock;
    }
    return out;
  }

  bool isListed(OwnedCard c) =>
      _listings.any((l) => l.card.tokenId == c.tokenId);

  // ------------------------------------------------------------ persistence
  Future<File?> _file() async {
    try {
      final d = await getApplicationSupportDirectory();
      return File('${d.path}/cards/paper_collection.json');
    } catch (_) {
      return null;
    }
  }

  Future<void> _persist() async {
    try {
      final f = await _file();
      if (f == null) return;
      await f.parent.create(recursive: true);
      await f.writeAsString(
        jsonEncode({
          'owned': _owned.map((c) => c.toJson()).toList(),
          'listings': _listings.map((l) => l.toJson()).toList(),
          'poolBalance': _poolBalance,
          'outstandingWeight': _outstandingWeight,
          'paperBalance': paperBalanceBlock,
        }),
        flush: true,
      );
    } catch (_) {/* paper state is not worth crashing over */}
  }

  Future<void> _restore() async {
    try {
      final f = await _file();
      if (f == null || !await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return;
      _owned
        ..clear()
        ..addAll(((j['owned'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => OwnedCard.fromJson(m.cast<String, dynamic>())));
      _listings
        ..clear()
        ..addAll(((j['listings'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => CardListing.fromJson(m.cast<String, dynamic>())));
      _poolBalance = (j['poolBalance'] as num?)?.toDouble() ?? config.seedBlock;
      _outstandingWeight =
          (j['outstandingWeight'] as num?)?.toDouble() ?? 0;
      paperBalanceBlock = (j['paperBalance'] as num?)?.toDouble() ?? 500.0;
    } catch (_) {/* a corrupt paper file starts fresh */}
  }

  /// Wipe the paper collection — the only honest "reset" for a simulation.
  Future<void> resetPaper() async {
    _owned.clear();
    _listings.clear();
    _poolBalance = config.seedBlock;
    _outstandingWeight = 0;
    paperBalanceBlock = 500.0;
    await _persist();
    notifyListeners();
  }

  Future<File?> artFor(CardDef d) => _loader.artFile(d);
}

/// The one paper-mode service instance.
///
/// Top-level `final` is lazily initialised in Dart, so [PoolConfig.assertSolvent]
/// runs on first access rather than at import — the feature refuses to open at
/// all if someone edits the economy into an insolvent state, instead of opening
/// and quietly leaking.
///
/// A singleton because the collection must survive navigating away and back;
/// when this stops being paper it should become a provider scoped to the signed-in
/// account instead.
final CardsService cardsService = CardsService();
