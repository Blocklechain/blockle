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
    // Conservative flat fee (sompi) unless the caller overrides via feeRate. KAS
    // fees are mass-based and tiny for a few inputs; overpaying slightly is safe,
    // underpaying risks a node rejection on broadcast (HTTP 400). The fee field
    // is in SOMPI, so a tiny manual value (e.g. "1" = 1 sompi) is far below the
    // mass-based minimum and bricks the send — FLOOR it to the sensible default
    // so a self-defeating entry can't. Blank also uses the default. At ~0.0001
    // KAS this costs a fraction of a cent; a user wanting priority can still set
    // a HIGHER value.
    const feeFloor = 10000; // sompi
    final userFee = int.tryParse(req.feeRate ?? '');
    final fee = (userFee == null || userFee < feeFloor) ? feeFloor : userFee;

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

  static String _toKas(String sompi) {
    final v = BigInt.tryParse(sompi) ?? BigInt.zero;
    final whole = v ~/ BigInt.from(100000000);
    final frac = (v % BigInt.from(100000000)).toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
    return frac.isEmpty ? '$whole' : '$whole.$frac';
  }
}
