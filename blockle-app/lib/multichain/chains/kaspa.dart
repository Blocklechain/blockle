// kaspa.dart — ChainAdapter for Kaspa (KAS), the transparent parent chain.
//
// Unlike ZKas, Kaspa is NOT shielded — standard BIP32 secp256k1 + a kaspa:
// bech32 address. Address derivation runs through the SAME native lib as ZKas
// (see zkas_ffi.dart) so it's byte-identical to rusty-kaspa; balance is read
// from the public Kaspa REST indexer. Send (Kaspa tx build+sign) lands in a
// later phase — gated, not faked.
import 'dart:convert';
import 'dart:typed_data';

import 'chain_adapter.dart';
import 'zkas_ffi.dart';

class KaspaAdapter implements ChainAdapter, TxHistorySource {
  KaspaAdapter({ZkasFfi? ffi, HttpGetFn? httpGet})
      : _ffiOverride = ffi,
        _httpGet = httpGet;

  // LAZY: never open the native lib at construction (see ZkasAdapter) — the
  // registry builds every adapter at startup, so a load failure here would
  // white-screen every registry-backed page.
  final ZkasFfi? _ffiOverride;
  ZkasFfi get _ffi => _ffiOverride ?? ZkasFfi.instance;
  final HttpGetFn? _httpGet;

  @override
  ChainId get id => 'kaspa';

  @override
  AssetRef get native => const AssetRef(
        chain: 'kaspa',
        kind: 'native',
        symbol: 'KAS',
        decimals: 8, // 1 KAS = 100_000_000 sompi
      );

  @override
  void unlock(RootSecret root) {}

  @override
  void lock() {}

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final seed = root.seed;
    if (seed == null || seed.isEmpty) {
      throw UnsupportedError(
          'Kaspa requires a mnemonic wallet (no root seed available)');
    }
    final address = _ffi.kaspaAddressFromRootSeed(Uint8List.fromList(seed));
    return DerivedAccount(
      chain: id,
      index: 0,
      address: address,
      publicKey: address,
      scheme: 'secp256k1-schnorr',
      path: "m/44'/111111'/0'/0/0",
    );
  }

  @override
  Future<List<Balance>> getBalance(String address, {List<AssetRef>? tokens}) async {
    // Public Kaspa REST: GET /addresses/{addr}/balance -> { "balance": <sompi> }.
    // Best-effort; never throws into the UI.
    final get = _httpGet;
    if (get == null) {
      return [Balance(asset: native, confirmed: '0', display: '0', error: 'no Kaspa endpoint configured')];
    }
    try {
      final body = await get('/addresses/$address/balance');
      final sompi = (jsonDecode(body) as Map<String, dynamic>)['balance'];
      final confirmed = (sompi is int ? sompi : int.tryParse('$sompi') ?? 0).toString();
      return [
        Balance(
          asset: native,
          confirmed: confirmed,
          display: _toKas(confirmed),
        ),
      ];
    } catch (e) {
      return [Balance(asset: native, confirmed: '0', display: '0', error: 'Kaspa balance read failed')];
    }
  }

  @override
  Future<List<Balance>> discoverTokens(String address) async => const [];

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    throw StateError('Kaspa sending is not enabled yet (tx build+sign lands in a later build)');
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    throw StateError('Kaspa broadcast is not enabled yet');
  }

  @override
  String explorerTx(String txid) => 'https://explorer.kaspa.org/txs/$txid';

  @override
  String explorerAddress(String address) => 'https://explorer.kaspa.org/addresses/$address';

  @override
  Future<List<Map<String, dynamic>>> history(String address) async {
    final get = _httpGet;
    if (get == null) return const [];
    try {
      // Public Kaspa REST: newest-first transactions touching the address.
      // PAGINATE — a single limit=25 call silently dropped older transactions
      // (reported as "missing transactions"). Walk pages via offset up to a bound
      // so a busy address shows its full recent history, not just the last 25.
      const pageSize = 100;
      const maxTotal = 1000;
      final list = <dynamic>[];
      for (var offset = 0; offset < maxTotal; offset += pageSize) {
        final body = await get(
            '/addresses/$address/full-transactions?limit=$pageSize&offset=$offset&resolve_previous_outpoints=light');
        final page = jsonDecode(body);
        if (page is! List || page.isEmpty) break;
        list.addAll(page);
        if (page.length < pageSize) break; // last page
      }
      if (list.isEmpty) return const [];
      final rows = <Map<String, dynamic>>[];
      for (final tx in list) {
        if (tx is! Map) continue;
        final txid = '${tx['transaction_id'] ?? tx['txid'] ?? ''}';
        if (txid.isEmpty) continue;
        final bt = tx['block_time']; // ms since epoch on api.kaspa.org
        final outs = <Map<String, dynamic>>[];
        var ownOut = BigInt.zero;
        String? counterparty;
        for (final o in (tx['outputs'] as List? ?? const [])) {
          if (o is! Map) continue;
          final a = o['script_public_key_address'] ?? o['address'];
          final v = BigInt.tryParse('${o['amount'] ?? 0}') ?? BigInt.zero;
          if (a != null) outs.add({'address': '$a', 'value': '$v'});
          if (a == address) ownOut += v;
          if (a != null && a != address) counterparty ??= '$a';
        }
        final ins = <Map<String, dynamic>>[];
        var ownIn = BigInt.zero;
        for (final i in (tx['inputs'] as List? ?? const [])) {
          if (i is! Map) continue;
          final a = i['previous_outpoint_address'] ?? i['address'];
          final v = BigInt.tryParse('${i['previous_outpoint_amount'] ?? 0}') ?? BigInt.zero;
          if (a != null) ins.add({'address': '$a'});
          if (a == address) ownIn += v;
        }
        final dir = ownIn > BigInt.zero ? 'out' : 'in';
        final net = ownOut - ownIn;
        final amount = net.isNegative ? -net : net;
        rows.add({
          'txid': txid,
          'ts': (bt is num) ? bt.round() : 0,
          'amount': (dir == 'in' ? ownOut : (amount == BigInt.zero ? ownOut : amount)).toString(),
          'direction': dir,
          if (counterparty != null) 'counterparty': counterparty,
          'outputs': outs,
          'inputs': ins,
          'ownAddresses': [address],
          'asset': native.toJson(),
          'status': 'confirmed',
        });
      }
      return rows;
    } catch (_) {
      return const [];
    }
  }

  static String _toKas(String sompi) {
    final v = BigInt.tryParse(sompi) ?? BigInt.zero;
    final whole = v ~/ BigInt.from(100000000);
    final frac = (v % BigInt.from(100000000)).toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
    return frac.isEmpty ? '$whole' : '$whole.$frac';
  }
}
