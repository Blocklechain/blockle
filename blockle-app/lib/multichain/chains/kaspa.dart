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
  KaspaAdapter({ZkasFfi? ffi, HttpGetFn? httpGet, HttpPostFn? httpPost})
      : _ffiOverride = ffi,
        _httpGet = httpGet,
        _httpPost = httpPost;

  // LAZY: never open the native lib at construction (see ZkasAdapter) — the
  // registry builds every adapter at startup, so a load failure here would
  // white-screen every registry-backed page.
  final ZkasFfi? _ffiOverride;
  ZkasFfi get _ffi => _ffiOverride ?? ZkasFfi.instance;
  final HttpGetFn? _httpGet;
  final HttpPostFn? _httpPost;

  // The unlocked root seed (held only while the wallet is unlocked), needed to
  // sign a send. Mirrors the EVM adapter; cleared on lock().
  Uint8List? _rootSeed;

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
  void unlock(RootSecret root) {
    final s = root.seed;
    _rootSeed = (s == null || s.isEmpty) ? null : Uint8List.fromList(s);
  }

  @override
  void lock() {
    _rootSeed = null;
  }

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
    final seed = _rootSeed;
    if (seed == null) throw StateError('Unlock your wallet to send KAS');
    final get = _httpGet;
    if (get == null) throw StateError('No Kaspa endpoint configured');
    if (req.asset != null && req.asset!.kind != 'native') {
      throw UnsupportedError('Kaspa sends the native KAS coin only');
    }
    if (req.sendMax) {
      throw UnsupportedError('Max send is not supported for KAS yet');
    }
    final amount = int.tryParse(req.amount);
    if (amount == null || amount <= 0) throw ArgumentError('Invalid amount');
    // Fee is MASS-BASED and depends on how many inputs the send selects, so it is
    // computed AFTER fetching the UTXOs (see _massBasedFee below).

    // Fetch spendable UTXOs from the Kaspa REST indexer.
    final rawUtxos = await get('/addresses/${account.address}/utxos');
    final decoded = jsonDecode(rawUtxos);
    final utxos = <Map<String, dynamic>>[];
    if (decoded is List) {
      for (final u in decoded) {
        if (u is! Map) continue;
        final op = u['outpoint'];
        final ue = u['utxoEntry'];
        if (op is! Map || ue is! Map) continue;
        utxos.add({
          'txid': '${op['transactionId']}',
          'index': (op['index'] as num?)?.toInt() ?? 0,
          'amount': int.tryParse('${ue['amount']}') ?? 0,
          'daa': int.tryParse('${ue['blockDaaScore']}') ?? 0,
          'isCoinbase': ue['isCoinbase'] == true,
        });
      }
    }
    if (utxos.isEmpty) throw StateError('No spendable KAS at this address');

    // Mass-based minimum fee (sompi). Post-Crescendo Kaspa rejects any tx whose
    // fee < compute_mass * minimum_feerate, where minimum_feerate is a FIXED
    // 100 sompi/gram (minimum_relay_transaction_fee 100_000 sompi/kg / 1000) — an
    // acceptance floor, independent of congestion, not a priority bid. compute_mass
    // for a v0 P2PK tx is base(94) + inputs*1118 + outputs*412 grams (serialized
    // size*1 + scriptPubKey*10 + sigOps*1000; storage mass is NOT part of the fee
    // floor per consensus check_relay_fee). We mirror the engine's largest-first
    // coin-select + dust-fold so the input/output counts match the tx it builds,
    // iterating because a larger fee can pull in one more input. The old flat
    // 10_000 only covered ~100 grams, so it bricked EVERY real send (even a single
    // input needs ~2,036 grams ≈ 203,600 sompi). A caller may still bid higher.
    final computedFee = _massBasedFee(utxos, amount);
    final userFee = int.tryParse(req.feeRate ?? '');
    final fee = (userFee != null && userFee > computedFee) ? userFee : computedFee;

    // Build + sign ENTIRELY in the native lib (coin-select, fee, change, Schnorr
    // sign over the consensus sighash) — nothing fund-critical lives in Dart.
    final request = jsonEncode({'recipient': req.to, 'amount': amount, 'fee': fee, 'utxos': utxos});
    final built = _ffi.kaspaBuildSignedTx(seed, request);
    if (built == null) {
      throw StateError('Could not build the transaction — insufficient funds, an '
          'invalid recipient, or this app build lacks KAS send support.');
    }
    final parsed = jsonDecode(built) as Map<String, dynamic>;
    return BuiltTx(
      chain: id,
      raw: jsonEncode(parsed['submit']), // the body to POST to /transactions
      txid: '${parsed['txid']}',
      fee: '$fee',
      summary: SendRequest(to: req.to, amount: '$amount', feeRate: '$fee'),
    );
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    final post = _httpPost;
    if (post == null) throw StateError('No Kaspa endpoint configured');
    final resp = await post('/transactions', tx.raw);
    // Kaspa REST returns {"transactionId":"<hex>"} on success.
    try {
      final j = jsonDecode(resp);
      if (j is Map && j['transactionId'] != null) {
        return BroadcastResult('${j['transactionId']}', true);
      }
    } catch (_) {/* some nodes 200 with an empty body */}
    return BroadcastResult(tx.txid, true);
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

  /// Change at or below this (sompi) is folded into the fee instead of made as a
  /// dust output — matches the native engine's `DUST_THRESHOLD`.
  static const int _kDust = 1000;

  /// The mass-based minimum fee (sompi) for a send of [amount] from [utxos].
  ///
  /// Mirrors the native engine's coin selection (largest-first until the inputs
  /// cover amount+fee) and its dust-fold (change <= [_kDust] is absorbed into the
  /// fee, so there is no change output) so the input/output counts — and therefore
  /// the computed mass — match the transaction the engine will actually sign.
  /// compute_mass = base(94) + inputs*1118 + outputs*412 grams; the required fee is
  /// mass * 100 sompi/gram (the fixed consensus minimum relay feerate). A +20%
  /// margin absorbs any serialized-size slack and buys prompt inclusion. Iterates
  /// to a fixpoint because raising the fee can require one more input.
  static int _massBasedFee(List<Map<String, dynamic>> utxos, int amount) {
    const feerate = 100; // sompi per gram — fixed minimum relay feerate
    final sorted = [...utxos]
      ..sort((a, b) => (b['amount'] as int).compareTo(a['amount'] as int));
    var fee = 0;
    for (var iter = 0; iter < 16; iter++) {
      final need = amount + fee;
      var total = 0;
      var nIn = 0;
      for (final u in sorted) {
        total += u['amount'] as int;
        nIn++;
        if (total >= need) break;
      }
      if (total < need) break; // insufficient funds — the engine will report it
      final change = total - amount - fee;
      final nOut = change > _kDust ? 2 : 1; // dust change is folded into the fee
      final mass = 94 + 1118 * nIn + 412 * nOut;
      final target = (mass * feerate * 6) ~/ 5; // mass*100 + 20% margin
      if (target <= fee) break; // converged: the current fee covers this mass
      fee = target;
    }
    // Never return 0 (a 1-in/1-out floor), even if selection couldn't converge.
    return fee > 0 ? fee : (94 + 1118 + 412) * feerate * 6 ~/ 5;
  }

  static String _toKas(String sompi) {
    final v = BigInt.tryParse(sompi) ?? BigInt.zero;
    final whole = v ~/ BigInt.from(100000000);
    final frac = (v % BigInt.from(100000000)).toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
    return frac.isEmpty ? '$whole' : '$whole.$frac';
  }
}
