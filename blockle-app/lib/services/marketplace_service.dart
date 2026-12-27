// services/marketplace_service.dart — the read client for the LIVE Blockle
// business directory. It only GETs; it never caches a baked-in store list, so a
// business that signs up at blockle.org/business shows up on the next refresh
// with no app release.
//
// Every call is best-effort and defensive: a network error, a non-200, bad
// JSON, or missing fields all degrade to an empty list rather than throwing, so
// the UI can always render its empty / retry state. The ONE signal the UI needs
// to tell "empty area" from "request failed" is surfaced via [MarketResult.ok].
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/market.dart';

/// A fetch outcome that distinguishes "the server said there is nothing here"
/// (ok with an empty list) from "we could not reach the server" (!ok). The two
/// are different stories for the user — empty invites a store to sign up, failed
/// offers a retry.
class MarketResult<T> {
  final bool ok;
  final T data;
  const MarketResult(this.ok, this.data);
}

class MarketplaceService {
  MarketplaceService({String? base, http.Client? client})
      : base = (base ?? defaultBase).replaceFirst(RegExp(r'/+$'), ''),
        _http = client ?? http.Client();

  static const defaultBase = 'https://blockle.org';

  final String base;
  final http.Client _http;

  Duration timeout = const Duration(seconds: 10);

  Future<dynamic> _getJson(String path, [Map<String, String>? query]) async {
    final uri = Uri.parse('$base$path').replace(
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
    final r = await _http
        .get(uri, headers: const {'accept': 'application/json'}).timeout(timeout);
    if (r.statusCode != 200) {
      throw http.ClientException('HTTP ${r.statusCode} for $path', uri);
    }
    return jsonDecode(r.body);
  }

  /// `GET /api/market/categories` → the browsable categories. [ok] is false on
  /// any failure so the caller can show a retry instead of a bare "empty".
  Future<MarketResult<List<MarketCategory>>> categories() async {
    try {
      final j = await _getJson('/api/market/categories');
      return MarketResult(true, MarketCategory.listFrom(j));
    } catch (_) {
      return const MarketResult(false, <MarketCategory>[]);
    }
  }

  /// `GET /api/market/stores?category=&state=&crypto=&lat=&lng=` → the stores
  /// for the given filters. All params optional. [state] is the resolved US
  /// state (the server enforces the cannabis jurisdiction gate too). [ok] is
  /// false only when the request itself failed.
  Future<MarketResult<List<MarketStore>>> stores({
    String? category,
    String? state,
    String? crypto,
    double? lat,
    double? lng,
  }) async {
    final q = <String, String>{};
    if ((category ?? '').isNotEmpty) q['category'] = category!;
    if ((state ?? '').isNotEmpty) q['state'] = state!;
    if ((crypto ?? '').isNotEmpty) q['crypto'] = crypto!;
    if (lat != null && lng != null) {
      q['lat'] = lat.toStringAsFixed(4);
      q['lng'] = lng.toStringAsFixed(4);
    }
    try {
      final j = await _getJson('/api/market/stores', q);
      return MarketResult(true, MarketStore.listFrom(j));
    } catch (_) {
      return const MarketResult(false, <MarketStore>[]);
    }
  }

  void dispose() => _http.close();
}
