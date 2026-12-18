// services/price_history.dart — REAL historical USD price series for the asset
// detail pages. One source of truth, one cache, one rate-limit policy.
//
// WHERE THE NUMBERS COME FROM. CoinGecko's keyless public API is the only free
// history source the wallet can reach:
//
//   native coin  GET /api/v3/coins/<id>/market_chart?vs_currency=usd&days=<d>
//   token        GET /api/v3/coins/<platform>/contract/<addr>/market_chart?…
//
// The id/platform maps are the SAME ones the spot-price path already uses
// (multichain/prices.dart `kCoingeckoIds` / `kCoingeckoPlatforms`), so an asset
// that can be priced can also be charted — and an asset that cannot is reported
// as unsupported instead of being drawn from nothing.
//
// WHAT THIS FILE WILL NOT DO:
//   • It never SYNTHESISES a series. No interpolation across a gap, no
//     extrapolation to "now", no smoothing, no filling a missing day with the
//     previous one. A series with fewer than two real points is a failure
//     ([PriceHistoryFailure.empty]), not a flat line.
//   • It never prices a BLOCK-denominated asset. There is no BLOCK/USD oracle;
//     [supports] returns false and [load] throws for native BLOCK, every
//     BLOCK-20 / BLOCK-20S (USDB included) and wBLOCK. The rule is enforced
//     HERE as well as in the UI, so no caller can route around it.
//   • It never reports a cached series as fresh: a last-good series served
//     after a failure comes back with `fromCache: true` and its own
//     `fetchedAtMs`, so the UI can say "as of …" honestly.
//
// RATE LIMITS ARE THE NORMAL CASE, NOT THE EDGE CASE. The keyless endpoint
// rate-limits hard (HTTP 429) and the detail page can ask for five ranges in
// five taps. So:
//   • every (asset, range) pair is cached in memory with a per-range TTL, which
//     makes re-selecting a range instant and silent;
//   • identical concurrent requests share ONE in-flight future;
//   • outbound calls are spaced by [minSpacing] so a fast scrub through the
//     range chips cannot burst the API;
//   • a 429 starts an exponential cooldown (15s → 30s → … → 5min, reset by the
//     next success) during which we do not touch the network at all: callers
//     get the last-good series, or an honest rate-limited failure;
//   • when nothing is cached a 429 is retried a couple of times with jittered
//     backoff before giving up.
//
// PRICES BECOME DOUBLES HERE, AND ONLY HERE. Everywhere else in this wallet a
// price is the decimal string the API sent, because an 18-decimal amount does
// not survive a float. A chart coordinate IS a double and nothing is settled
// from it — the same documented exception the exchange's trade chart takes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../multichain/chains/chain_adapter.dart' show AssetRef;
import '../multichain/denomination.dart' show isBlockDenominated;
import '../multichain/prices.dart'
    show kCoingeckoIds, kCoingeckoPlatforms, priceKey;

/// Injection point for tests: fetch a URL, return the body, throw on failure.
/// A thrown [PriceHttpStatus] carries the status code so 429 can be told apart
/// from "the phone is offline".
typedef HistoryGet = Future<String> Function(String url);

/// An upstream HTTP failure with its status code preserved.
class PriceHttpStatus implements Exception {
  const PriceHttpStatus(this.code);
  final int code;
  @override
  String toString() => 'price history http $code';
}

// ---------------------------------------------------------------------------
// RANGES — the five the detail page offers. Labels are the user's words.
// ---------------------------------------------------------------------------
enum PriceRange {
  /// 24 hours (5-minute granularity upstream).
  day,

  /// 7 days (hourly upstream).
  week,

  /// 30 days (hourly upstream).
  month,

  /// 90 days (daily upstream).
  quarter,

  /// 1 year (daily upstream).
  year,
}

extension PriceRangeInfo on PriceRange {
  /// The chip label. Short, tabular-friendly, no jargon.
  String get label => switch (this) {
        PriceRange.day => '24h',
        PriceRange.week => '7d',
        PriceRange.month => '30d',
        PriceRange.quarter => '90d',
        PriceRange.year => '1y',
      };

  /// A sentence fragment for prose: "Change over **the last 7 days**".
  String get phrase => switch (this) {
        PriceRange.day => 'the last 24 hours',
        PriceRange.week => 'the last 7 days',
        PriceRange.month => 'the last 30 days',
        PriceRange.quarter => 'the last 90 days',
        PriceRange.year => 'the last year',
      };

  /// The `days` query value CoinGecko expects.
  String get days => switch (this) {
        PriceRange.day => '1',
        PriceRange.week => '7',
        PriceRange.month => '30',
        PriceRange.quarter => '90',
        PriceRange.year => '365',
      };

  /// How long a fetched series stays fresh. A 24h chart moves; a 1-year chart
  /// does not, so re-asking for it is pure rate-limit waste.
  Duration get ttl => switch (this) {
        PriceRange.day => const Duration(minutes: 3),
        PriceRange.week => const Duration(minutes: 10),
        PriceRange.month => const Duration(minutes: 30),
        PriceRange.quarter => const Duration(hours: 1),
        PriceRange.year => const Duration(hours: 3),
      };

  /// True when points are a day apart or more, so the scrub readout should say
  /// a date rather than a time.
  bool get isDaily => this == PriceRange.quarter || this == PriceRange.year;
}

/// The five ranges in display order.
const List<PriceRange> kPriceRanges = PriceRange.values;

// ---------------------------------------------------------------------------
// A SERIES
// ---------------------------------------------------------------------------

/// One reported price at one reported time. Both values came from the API; no
/// point in a [PriceSeries] was computed by this wallet.
class PricePoint {
  const PricePoint(this.ts, this.usd);

  /// Epoch milliseconds, as reported.
  final int ts;

  /// USD per whole unit, as reported.
  final double usd;
}

/// A fetched price history plus the statistics the UI reads off it. Every
/// statistic is derived from the points — nothing here is an estimate.
class PriceSeries {
  PriceSeries({
    required this.assetKey,
    required this.range,
    required this.points,
    required this.fetchedAtMs,
    this.fromCache = false,
  }) : assert(points.length >= 2, 'a series needs two real points to be one');

  /// The asset this series belongs to ([PriceHistoryService.keyFor]).
  final String assetKey;
  final PriceRange range;

  /// Oldest → newest. Never padded, never interpolated.
  final List<PricePoint> points;

  /// When this series was actually fetched (epoch ms) — not when it was read.
  final int fetchedAtMs;

  /// True when this is a LAST-GOOD series handed back after a failed refresh.
  /// The UI must label it rather than pass it off as current.
  final bool fromCache;

  /// High/low + their indices, computed once on first read.
  late final _Stats _stats = _Stats.of(points);

  int get length => points.length;
  double get firstUsd => points.first.usd;
  double get lastUsd => points.last.usd;
  double get highUsd => _stats.high;
  double get lowUsd => _stats.low;
  int get highIndex => _stats.highIndex;
  int get lowIndex => _stats.lowIndex;
  int get startTs => points.first.ts;
  int get endTs => points.last.ts;

  /// Absolute move across the whole series, last − first.
  double get changeUsd => lastUsd - firstUsd;

  /// Percent move across the whole series. Null when the first price is zero
  /// (a percentage of nothing is not a number we will print).
  double? get changePct =>
      firstUsd == 0 ? null : (lastUsd - firstUsd) / firstUsd * 100;

  /// +1 up, -1 down, 0 unchanged. Drives colour AND the written word, so the
  /// direction never depends on colour alone.
  int get direction =>
      changeUsd > 0 ? 1 : (changeUsd < 0 ? -1 : 0);

  /// A market that never moved across the range. Real on thin assets, and not
  /// a divide-by-zero: the chart draws it as a centre line.
  bool get isFlat => (highUsd - lowUsd).abs() < 1e-18;

  PriceSeries asCached() => fromCache
      ? this
      : PriceSeries(
          assetKey: assetKey,
          range: range,
          points: points,
          fetchedAtMs: fetchedAtMs,
          fromCache: true,
        );
}

class _Stats {
  const _Stats(this.high, this.low, this.highIndex, this.lowIndex);
  final double high;
  final double low;
  final int highIndex;
  final int lowIndex;

  factory _Stats.of(List<PricePoint> pts) {
    var hi = pts.first.usd, lo = pts.first.usd;
    var hiI = 0, loI = 0;
    for (var i = 1; i < pts.length; i++) {
      final v = pts[i].usd;
      if (v > hi) {
        hi = v;
        hiI = i;
      }
      if (v < lo) {
        lo = v;
        loI = i;
      }
    }
    return _Stats(hi, lo, hiI, loI);
  }
}

// ---------------------------------------------------------------------------
// FAILURES — each one carries what to tell the user AND what they can do.
// ---------------------------------------------------------------------------
enum PriceHistoryFailure {
  /// No price feed exists for this asset (BLOCK-denominated, or a token the
  /// price source does not list). Not an error — a fact about the asset.
  unsupported,

  /// The free API is rate-limiting us right now.
  rateLimited,

  /// The request did not complete (offline, DNS, timeout, 5xx).
  offline,

  /// The API answered, but with fewer than two usable points.
  empty,
}

/// A history read that could not produce a real series. [message] is the
/// headline in the user's terms and [fix] is the next action — the pair the
/// design system's error banner requires.
class PriceHistoryException implements Exception {
  const PriceHistoryException(this.reason, {this.detail, this.retryAfter});

  final PriceHistoryFailure reason;

  /// The technical line, for the collapsed "Details" row only.
  final String? detail;

  /// For [PriceHistoryFailure.rateLimited]: how long the cooldown still has.
  final Duration? retryAfter;

  String get message => switch (reason) {
        PriceHistoryFailure.unsupported => 'No price history for this asset',
        PriceHistoryFailure.rateLimited => 'Price history is rate-limited',
        PriceHistoryFailure.offline => "Couldn't load price history",
        PriceHistoryFailure.empty => 'No price history reported',
      };

  String get fix => switch (reason) {
        PriceHistoryFailure.unsupported =>
          'This asset has no public price feed, so the wallet will not draw '
              'one. Your balance above is read from the chain and is exact.',
        PriceHistoryFailure.rateLimited => retryAfter == null
            ? 'The free price service is busy. Try again in a moment.'
            : 'The free price service is busy. Try again in '
                '${retryAfter!.inSeconds < 60 ? '${retryAfter!.inSeconds}s' : '${retryAfter!.inMinutes} min'}.',
        PriceHistoryFailure.offline =>
          'Check your connection, then try again.',
        PriceHistoryFailure.empty =>
          'The price service has no history for this range yet. Try a longer '
              'range.',
      };

  @override
  String toString() => 'PriceHistoryException(${reason.name}): $message';
}

// ---------------------------------------------------------------------------
// THE SERVICE
// ---------------------------------------------------------------------------

/// Fetches, caches and rate-limit-protects real price series.
///
/// Use [instance] from the UI so one cache is shared by every surface; build
/// your own (injecting [get]) in tests.
class PriceHistoryService {
  PriceHistoryService({
    HistoryGet? get,
    this.minSpacing = const Duration(milliseconds: 1200),
    this.timeout = const Duration(seconds: 12),
    this.maxAttempts = 3,
    this.serverBase = 'https://blockle.org',
  }) : _get = get ?? _httpGet;

  /// The accounts-server origin that proxies CoinGecko's market_chart
  /// (`/account/api/price-history`). Tried FIRST so a phone never hits the
  /// keyless public CoinGecko API directly — that path 429s hard across devices
  /// and blanked every coin's chart. Empty disables the proxy (tests). Direct
  /// CoinGecko remains the fallback.
  final String serverBase;

  /// The app-wide instance. Its cache is what makes switching ranges instant.
  static final PriceHistoryService instance = PriceHistoryService();

  static const String _base = 'https://api.coingecko.com/api/v3';

  final HistoryGet _get;

  /// Minimum gap between two outbound calls. Protects the keyless quota when
  /// the user taps through the range chips quickly.
  final Duration minSpacing;
  final Duration timeout;

  /// Attempts (including the first) before a 429 gives up. Only used when
  /// there is no cached series to fall back on.
  final int maxAttempts;

  final Map<String, PriceSeries> _cache = {};
  final Map<String, Future<PriceSeries>> _inflight = {};

  int _lastCallMs = 0;
  int _cooldownUntilMs = 0;
  int _backoffMs = 15000;

  static const int _maxBackoffMs = 300000; // 5 min

  static Future<String> _httpGet(String url) async {
    final r = await http.get(Uri.parse(url), headers: const {
      'accept': 'application/json',
    });
    if (r.statusCode >= 400) throw PriceHttpStatus(r.statusCode);
    return r.body;
  }

  // ---- asset → feed resolution --------------------------------------------

  /// The stable cache/lookup key for an asset. Shared with the spot-price path
  /// so both layers agree on what "the same asset" means.
  static String keyFor(AssetRef a) => priceKey(a);

  static bool _isNative(AssetRef a) =>
      a.kind == 'native' || a.address == null || a.address!.isEmpty;

  /// The CoinGecko coin id for a NATIVE coin, or null.
  static String? coingeckoIdFor(AssetRef a) =>
      _isNative(a) ? kCoingeckoIds[a.symbol.toUpperCase()] : null;

  /// The CoinGecko asset-platform id for a token's chain, or null.
  static String? coingeckoPlatformFor(AssetRef a) =>
      _isNative(a) ? null : kCoingeckoPlatforms[a.chain];

  /// Whether a real series can be fetched for [a].
  ///
  /// False for every BLOCK-denominated asset (there is no BLOCK/USD oracle and
  /// showing one is prohibited) and for anything the price source does not
  /// list. A false here is the UI's cue to render the honest
  /// "no price history" state — never a drawn curve.
  static bool supports(AssetRef a) {
    if (isBlockDenominated(chain: a.chain, symbol: a.symbol)) return false;
    if (_isNative(a)) return coingeckoIdFor(a) != null;
    return coingeckoPlatformFor(a) != null &&
        (a.address ?? '').isNotEmpty;
  }

  String _urlFor(AssetRef a, PriceRange r) {
    if (_isNative(a)) {
      final id = coingeckoIdFor(a)!;
      return '$_base/coins/$id/market_chart?vs_currency=usd&days=${r.days}';
    }
    final platform = coingeckoPlatformFor(a)!;
    final addr = a.address!;
    return '$_base/coins/$platform/contract/$addr/market_chart'
        '?vs_currency=usd&days=${r.days}';
  }

  /// The blockle.org proxy URL for [a]'s series, or null when the proxy is
  /// disabled. The proxy fetches CoinGecko server-side (not rate-limited per
  /// device) and caches, returning the same `{prices:[[ms,usd],…]}` shape.
  String? _proxyUrlFor(AssetRef a, PriceRange r) {
    final base = serverBase.trim();
    if (base.isEmpty) return null;
    if (_isNative(a)) {
      final id = coingeckoIdFor(a)!;
      return '$base/account/api/price-history?id=$id&days=${r.days}';
    }
    final platform = coingeckoPlatformFor(a)!;
    final addr = a.address!;
    return '$base/account/api/price-history?platform=$platform'
        '&contract=$addr&days=${r.days}';
  }

  // ---- cache --------------------------------------------------------------

  String _cacheKey(AssetRef a, PriceRange r) => '${keyFor(a)}|${r.days}';

  /// The cached series for (asset, range), if any.
  ///
  /// With [allowStale] false this returns only a series still inside the
  /// range's TTL — i.e. one that can be shown without a network call.
  PriceSeries? cached(AssetRef a, PriceRange r, {bool allowStale = true}) {
    final s = _cache[_cacheKey(a, r)];
    if (s == null) return null;
    if (allowStale) return s;
    final age = DateTime.now().millisecondsSinceEpoch - s.fetchedAtMs;
    return age < r.ttl.inMilliseconds ? s : null;
  }

  /// Whether a cached series is still fresh (so a range switch is instant).
  bool isFresh(AssetRef a, PriceRange r) =>
      cached(a, r, allowStale: false) != null;

  /// Drop everything. Used when the wallet locks.
  void clear() {
    _cache.clear();
    _inflight.clear();
  }

  // ---- rate-limit state (read-only, for the UI) ---------------------------

  /// True while the 429 cooldown is active — no network call will be made.
  bool get isRateLimited =>
      DateTime.now().millisecondsSinceEpoch < _cooldownUntilMs;

  /// How much of the cooldown is left (zero when not rate-limited).
  Duration get rateLimitRemaining {
    final ms = _cooldownUntilMs - DateTime.now().millisecondsSinceEpoch;
    return ms > 0 ? Duration(milliseconds: ms) : Duration.zero;
  }

  // ---- the one read -------------------------------------------------------

  /// Load the series for [a] over [r].
  ///
  /// Order of resolution:
  ///   1. a fresh cached series (instant, no network);
  ///   2. the in-flight request for the same pair, if one is running;
  ///   3. a real fetch — spaced, retried on 429, timed out;
  ///   4. on failure, the LAST-GOOD cached series marked `fromCache: true`;
  ///   5. otherwise a [PriceHistoryException] saying what happened and what
  ///      the user can do.
  ///
  /// Set [forceRefresh] for an explicit pull-to-refresh; it still respects the
  /// 429 cooldown, because ignoring that is how an app gets itself blocked.
  Future<PriceSeries> load(
    AssetRef a,
    PriceRange r, {
    bool forceRefresh = false,
  }) {
    if (!supports(a)) {
      return Future.error(const PriceHistoryException(
        PriceHistoryFailure.unsupported,
      ));
    }
    final key = _cacheKey(a, r);
    if (!forceRefresh) {
      final fresh = cached(a, r, allowStale: false);
      if (fresh != null) return Future.value(fresh);
    }
    final running = _inflight[key];
    if (running != null) return running;

    final fut = _fetch(a, r, key);
    _inflight[key] = fut;
    return fut.whenComplete(() => _inflight.remove(key));
  }

  Future<PriceSeries> _fetch(AssetRef a, PriceRange r, String key) async {
    final last = _cache[key];

    // Hard cooldown: do not touch the network at all.
    if (isRateLimited) {
      if (last != null) return last.asCached();
      throw PriceHistoryException(
        PriceHistoryFailure.rateLimited,
        retryAfter: rateLimitRemaining,
        detail: 'cooldown active after HTTP 429',
      );
    }

    // PROXY FIRST: the blockle.org server fetches CoinGecko for us (one upstream
    // hit per id+range across all devices, server-cached), so the phone never
    // trips the keyless 429 that blanked every chart. One best-effort attempt; on
    // any failure we fall through to the direct CoinGecko path below. A proxy hit
    // does NOT touch the 429 cooldown — that guards only the direct quota.
    final proxyUrl = _proxyUrlFor(a, r);
    if (proxyUrl != null) {
      try {
        await _space();
        final body = await _get(proxyUrl).timeout(timeout);
        final pts = _parse(body);
        if (pts.length >= 2) {
          final series = PriceSeries(
            assetKey: keyFor(a),
            range: r,
            points: pts,
            fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
          _cache[key] = series;
          return series;
        }
      } catch (_) {
        // Fall through to direct CoinGecko.
      }
    }

    final url = _urlFor(a, r);
    Object? lastErr;

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        await _space();
        final body = await _get(url).timeout(timeout);
        final pts = _parse(body);
        if (pts.length < 2) {
          // A real answer with nothing in it. Not retryable, not drawable.
          if (last != null) return last.asCached();
          throw const PriceHistoryException(
            PriceHistoryFailure.empty,
            detail: 'market_chart returned fewer than two usable points',
          );
        }
        _backoffMs = 15000; // a success resets the ladder
        _cooldownUntilMs = 0;
        final series = PriceSeries(
          assetKey: keyFor(a),
          range: r,
          points: pts,
          fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        _cache[key] = series;
        return series;
      } on PriceHistoryException {
        rethrow;
      } on PriceHttpStatus catch (e) {
        lastErr = e;
        if (e.code == 429) {
          _enterCooldown();
          // Retry only when we have nothing to show; a cached series is a
          // better answer than another request into a closed door.
          if (last != null) return last.asCached();
          if (attempt == maxAttempts - 1) {
            throw PriceHistoryException(
              PriceHistoryFailure.rateLimited,
              retryAfter: rateLimitRemaining,
              detail: 'HTTP 429 from the price service',
            );
          }
          await Future<void>.delayed(_retryDelay(attempt));
          continue;
        }
        break; // 4xx/5xx other than 429: not worth hammering
      } catch (e) {
        lastErr = e;
        if (attempt == maxAttempts - 1) break;
        await Future<void>.delayed(_retryDelay(attempt));
      }
    }

    if (last != null) return last.asCached();
    throw PriceHistoryException(
      PriceHistoryFailure.offline,
      detail: lastErr?.toString(),
    );
  }

  void _enterCooldown() {
    _cooldownUntilMs = DateTime.now().millisecondsSinceEpoch + _backoffMs;
    _backoffMs = math.min(_backoffMs * 2, _maxBackoffMs);
  }

  /// Jittered backoff between attempts — a fixed delay from every device at
  /// once is how a shared free quota stays exhausted.
  Duration _retryDelay(int attempt) {
    final base = 900 * (1 << attempt);
    final jitter = _rng.nextInt(400);
    return Duration(milliseconds: base + jitter);
  }

  static final math.Random _rng = math.Random();

  /// Hold the floor between outbound calls.
  Future<void> _space() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final wait = _lastCallMs + minSpacing.inMilliseconds - now;
    if (wait > 0) {
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    _lastCallMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// `{"prices":[[ms, usd], …]}` → points. A row we cannot read is DROPPED,
  /// never counted as zero: a zero would drag the low to 0 and flatten every
  /// real price against the top of the plot — a wrong shape drawn with
  /// confidence.
  static List<PricePoint> _parse(String body) {
    final j = jsonDecode(body);
    final raw = (j is Map) ? j['prices'] : null;
    if (raw is! List) return const [];
    final out = <PricePoint>[];
    for (final row in raw) {
      if (row is! List || row.length < 2) continue;
      final ts = row[0];
      final px = row[1];
      final tsMs = ts is num ? ts.toInt() : int.tryParse('$ts');
      final usd = px is num ? px.toDouble() : double.tryParse('$px');
      if (tsMs == null || usd == null) continue;
      if (!usd.isFinite || usd <= 0) continue;
      out.add(PricePoint(tsMs, usd));
    }
    out.sort((x, y) => x.ts.compareTo(y.ts));
    return out;
  }
}
