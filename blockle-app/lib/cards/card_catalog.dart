// cards/card_catalog.dart — the card catalog, loaded from the art side's
// manifest, plus the on-disk image cache the gallery draws from.
//
// ---------------------------------------------------------------------------
// WHY NOTHING HERE IS A BUNDLED ASSET
// ---------------------------------------------------------------------------
// The art is 512x640 PNGs averaging 491 KB. At the 10,000+ cards the handoff
// promises that is ~4.9 GB. Adding `assets/cards/` to pubspec.yaml would put
// every byte of it inside the app binary.
//
// This project has already paid for that mistake once: bundling the item art
// took the Android build from 41 MB to 1.6 GB, and the fix was deleting the
// asset entry. So the catalog and the art are SERVED and CACHED, never bundled.
// Only the four pack models (60 KB each) are small enough to ship in the app.
//
// The manifest is also the art side's live output — it grows as generation
// continues (351 cards at the time of writing, against a target of 10,000+).
// Baking a snapshot into the binary would mean a release to add a card.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'pool.dart';

/// Where the catalog and art live. Same origin the rest of the app already
/// uses, so there is no new host to trust.
const String kCardsOrigin = 'https://blockle.org/cards';

/// One card in the catalog — the art side's manifest record.
///
/// `prompt` is deliberately kept: it is the provenance of the art, and showing
/// it on the card detail page is more honest than hiding how the image was
/// made. It is NOT part of the on-chain metadata (see [onChainMeta]).
class CardDef {
  const CardDef({
    required this.id,
    required this.type,
    required this.rarity,
    required this.element,
    required this.subject,
    this.prompt = '',
  });

  final String id;
  final String type;
  final Rarity rarity;
  final String element;
  final String subject;
  final String prompt;

  /// Full-size art. 512x640.
  String get imageUrl => '$kCardsOrigin/img/$id.png';

  /// A human name for the card. The manifest has no `name` field, so it is
  /// derived from the subject rather than invented.
  String get name {
    if (subject.trim().isEmpty) return id;
    return subject
        .split(RegExp(r'\s+'))
        .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
  }

  static CardDef fromJson(Map<String, dynamic> j) => CardDef(
        id: (j['id'] ?? '').toString(),
        type: (j['type'] ?? '').toString(),
        rarity: rarityFromName((j['rarity'] ?? 'Common').toString()),
        element: (j['element'] ?? '').toString(),
        subject: (j['subject'] ?? '').toString(),
        prompt: (j['prompt'] ?? '').toString(),
      );

  /// What gets embedded ON-CHAIN at mint.
  ///
  /// BLOCK-721 embeds metadata in the contract at mint time and `block721.dart`
  /// throws if it exceeds `kMaxMetaBytes`. So this is deliberately the minimum
  /// that identifies the card and its economic weight — the prompt (often 200+
  /// characters) is left off, and the art is referenced by id rather than by a
  /// URL, so a CDN move does not orphan a minted NFT.
  Map<String, dynamic> onChainMeta() => {
        'uid': id,
        'name': name,
        'type': type,
        'rarity': rarityName(rarity),
        'element': element,
      };
}

/// The loaded catalog, indexed for the filters the gallery needs.
class CardCatalog {
  CardCatalog(this.cards)
      : byId = {for (final c in cards) c.id: c},
        byRarity = _group(cards, (c) => rarityName(c.rarity)),
        byType = _group(cards, (c) => c.type),
        byElement = _group(cards, (c) => c.element);

  final List<CardDef> cards;
  final Map<String, CardDef> byId;
  final Map<String, List<CardDef>> byRarity;
  final Map<String, List<CardDef>> byType;
  final Map<String, List<CardDef>> byElement;

  bool get isEmpty => cards.isEmpty;
  int get length => cards.length;

  static Map<String, List<CardDef>> _group(
      List<CardDef> cards, String Function(CardDef) key) {
    final out = <String, List<CardDef>>{};
    for (final c in cards) {
      (out[key(c)] ??= <CardDef>[]).add(c);
    }
    return out;
  }

  /// Every card of a rarity, for the pack draw to pick from once the rarity is
  /// decided. Returns an empty list rather than throwing: a rarity the art side
  /// has not generated yet is a legitimate transient state, and the caller
  /// reports it rather than minting something it cannot show.
  List<CardDef> ofRarity(Rarity r) => byRarity[rarityName(r)] ?? const [];
}

/// Loads the manifest, caches it on disk, and serves the art through a disk
/// cache so a scrolled gallery is not re-downloading 491 KB per thumbnail.
///
/// There is no `cached_network_image` dependency in this project and this does
/// not add one — `http` + `path_provider` are already here, and an image cache
/// is a hundred lines, not a reason to take on a package.
class CardCatalogLoader {
  CardCatalogLoader({http.Client? client, this.origin = kCardsOrigin})
      : _http = client ?? http.Client();

  final http.Client _http;
  final String origin;

  CardCatalog? _memo;
  Future<CardCatalog>? _inflight;

  /// The catalog, from memory, then disk, then network. Never throws for a
  /// cold cache plus a dead network — it returns the empty catalog and lets the
  /// UI say so, because an exception here would take down the whole tab.
  Future<CardCatalog> load({bool forceRefresh = false}) {
    if (!forceRefresh && _memo != null) return Future.value(_memo!);
    // Coalesce concurrent callers: four widgets asking at once should be one
    // request, not four.
    return _inflight ??= _load(forceRefresh).whenComplete(() {
      _inflight = null;
    });
  }

  Future<CardCatalog> _load(bool forceRefresh) async {
    final file = await _manifestFile();
    if (!forceRefresh && file != null && await file.exists()) {
      final cached = await _parse(await file.readAsString());
      if (cached.isNotEmpty) {
        _memo = CardCatalog(cached);
        // Refresh in the background; a stale catalog shows instantly and the
        // new cards appear on the next build.
        unawaited(_fetchAndStore(file).then((fresh) {
          if (fresh != null && fresh.length != cached.length) {
            _memo = CardCatalog(fresh);
          }
        }).catchError((_) {}));
        return _memo!;
      }
    }
    final fresh = await _fetchAndStore(file);
    _memo = CardCatalog(fresh ?? const []);
    return _memo!;
  }

  Future<List<CardDef>?> _fetchAndStore(File? file) async {
    try {
      final r = await _http
          .get(Uri.parse('$origin/manifest.jsonl'))
          .timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) return null;
      final parsed = await _parse(r.body);
      if (parsed.isEmpty) return null;
      if (file != null) {
        await file.parent.create(recursive: true);
        await file.writeAsString(r.body, flush: true);
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  /// JSONL: one card per line. A malformed line is SKIPPED, not fatal — the
  /// manifest is generated output and one bad record must not hide 10,000 good
  /// ones. A line with an unknown rarity is also skipped, because minting it
  /// would mean pricing it, and we will not guess a weight.
  Future<List<CardDef>> _parse(String body) async {
    final out = <CardDef>[];
    for (final line in body.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        final j = jsonDecode(t);
        if (j is Map<String, dynamic>) out.add(CardDef.fromJson(j));
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  Future<File?> _manifestFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      return File('${dir.path}/cards/manifest.jsonl');
    } catch (_) {
      return null; // no writable dir (tests/web) — run from network only
    }
  }

  // ------------------------------------------------------------------ art
  /// A local file for [card]'s art, downloading it once and reusing it after.
  /// Returns null if it cannot be fetched, so the caller shows a placeholder
  /// instead of a broken image.
  Future<File?> artFile(CardDef card) async {
    try {
      final dir = await getApplicationSupportDirectory();
      // SANITISE THE ID RATHER THAN HASH IT. A hash would need `package:crypto`,
      // which is only a transitive dependency here — importing it directly would
      // mean relying on someone else's dependency tree for our cache paths.
      // Ids are catalog-controlled (`c00000`), so all this has to do is refuse
      // anything that could climb out of the cache directory.
      final key = _cacheKey(card.id);
      if (key.isEmpty) return null;
      final f = File('${dir.path}/cards/art/$key.png');
      if (await f.exists() && await f.length() > 0) return f;
      final r = await _http
          .get(Uri.parse(card.imageUrl))
          .timeout(const Duration(seconds: 30));
      if (r.statusCode != 200 || r.bodyBytes.isEmpty) return null;
      await f.parent.create(recursive: true);
      await f.writeAsBytes(r.bodyBytes, flush: true);
      return f;
    } catch (_) {
      return null;
    }
  }

  /// Total bytes the art cache is holding, for the settings screen to show and
  /// for [clearArtCache] to act on. A gallery of 10,000 cards would otherwise
  /// quietly accumulate gigabytes on the device.
  Future<int> artCacheBytes() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final d = Directory('${dir.path}/cards/art');
      if (!await d.exists()) return 0;
      var total = 0;
      await for (final e in d.list()) {
        if (e is File) total += await e.length();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// A filesystem-safe cache key for a card id: lowercase alphanumerics, dash
  /// and underscore only. Anything else — a dot, a slash, a `..` — is dropped,
  /// so a hostile or malformed manifest id cannot write outside the art cache.
  /// Returns '' when nothing usable survives, which the caller treats as
  /// "uncacheable" rather than guessing a filename.
  static String _cacheKey(String id) {
    final cleaned =
        id.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]'), '');
    return cleaned.length > 64 ? cleaned.substring(0, 64) : cleaned;
  }

  Future<void> clearArtCache() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final d = Directory('${dir.path}/cards/art');
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {/* nothing to clear */}
  }
}
