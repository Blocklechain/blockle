// chains/zcash.dart — the ChainAdapter for TRANSPARENT Zcash (ZEC).
//
// Zcash has a transparent (t-address, UTXO) layer and a shielded (Sapling /
// Orchard) layer. This adapter implements the TRANSPARENT layer END TO END:
// t1 P2PKH address derivation, balance + history + UTXO reads via a Blockbook
// indexer, and a fully-signed transparent send.
//
// It is NOT the UTXO adapter (utxo.dart) because transparent Zcash differs from
// Bitcoin in three consensus-critical ways:
//   • a TWO-byte base58check version prefix (mainnet t1 = 0x1C 0xB8), not one;
//   • the v4 (Sapling, ZIP-243 / Overwinter) transaction format, with a version
//     group id, expiry height, valueBalance and shielded-bundle counts;
//   • a BLAKE2b-256 signature digest personalized with the consensus BRANCH ID
//     of the network epoch (ZIP-243), not Bitcoin's double-SHA256 BIP143/legacy
//     sighash.
// Those live here as pure, golden-testable functions; the branch id is resolved
// from CHAIN STATE (the indexer's tip height against the activation table),
// never from the caller's request — a stale/wrong branch id makes a send get
// REJECTED by the network (fail-closed), never mis-spent.
//
// SHIELDED ZEC is NOT implemented: the app's on-device zkas_mobile_ffi engine is
// bound to the ZKas network's parameters (it derives `zkas:` addresses and scans
// the ZKas chain), so it cannot produce a valid Zcash Sapling/Orchard address or
// witness. Shielded Zcash needs librustzcash with Zcash consensus params +
// lightwalletd and is tracked as an open item — not faked here.
//
// NOT post-quantum: ECDSA / secp256k1, exactly like transparent Bitcoin.
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../crypto/address.dart' as addr;
import '../crypto/crypto_core.dart' as c;
import '../crypto/hd.dart' as hd;
import '../crypto/secp256k1.dart' as s;
import 'chain_adapter.dart';
import 'utxo.dart' show u32le, u64le, varint, pushData, p2pkhScript;

/// Zcash network parameters (mainnet). Transparent t-addresses are base58check
/// with a TWO-byte version prefix. Derivation is SLIP-44 coin type 133, BIP44
/// P2PKH, exactly as every Zcash wallet (Zashi, ZecWallet, ledger) uses.
class ZcashNetwork {
  const ZcashNetwork({
    required this.id,
    required this.symbol,
    required this.decimals,
    required this.p2pkhPrefix,
    required this.p2shPrefix,
    required this.wif,
    required this.path,
    required this.explorer,
    required this.esplora,
  });

  final String id;
  final String symbol;
  final int decimals;

  /// base58check version bytes for a t1 P2PKH address (mainnet: 0x1C 0xB8).
  final List<int> p2pkhPrefix;

  /// base58check version bytes for a t3 P2SH address (mainnet: 0x1C 0xBD).
  final List<int> p2shPrefix;
  final int wif;
  final String path;
  final String explorer;

  /// Blockbook REST base (Trezor dialect). Operator-overridable via EndpointCfg.
  final String esplora;
}

const ZcashNetwork zcashMainnet = ZcashNetwork(
  id: 'zcash',
  symbol: 'ZEC',
  decimals: 8, // 1 ZEC = 100_000_000 zatoshi
  p2pkhPrefix: [0x1c, 0xb8], // t1...
  p2shPrefix: [0x1c, 0xbd], // t3...
  wif: 0x80,
  path: "m/44'/133'/0'/0",
  explorer: 'https://mainnet.zcashexplorer.app/transactions/',
  esplora: 'https://zec1.trezor.io',
);

// ---- v4 (Sapling / Overwinter) transaction constants -----------------------

/// Header = fOverwintered (high bit of the 4-byte version) | version 4.
/// Serialized little-endian this is the bytes `04 00 00 80` (ZIP-243 vector 1).
const int zcashV4Header = 0x80000004;

/// nVersionGroupId for v4 Sapling transactions (ZIP-202). LE bytes `85 20 2f 89`.
const int zcashSaplingVersionGroupId = 0x892f2085;

// ---- consensus branch ids, newest first (ZIP-200 / zebra parameters) -------
//
// The sighash personalization is "ZcashSigHash" || <branch id, 4 bytes LE>, and
// the branch id MUST be the one active at the block height where the tx is
// mined. These are resolved from the indexer's reported tip height; the table
// is (mainnet activation height, branch id), highest-activated wins.

class _ZcashUpgrade {
  const _ZcashUpgrade(this.name, this.height, this.branchId);
  final String name;
  final int height;
  final int branchId;
}

const List<_ZcashUpgrade> _zcashUpgrades = [
  _ZcashUpgrade('NU6.3', 3428143, 0x37a5165b), // Ironwood
  _ZcashUpgrade('NU6.2', 3364600, 0x5437f330),
  _ZcashUpgrade('NU6.1', 3146400, 0x4dec4df0),
  _ZcashUpgrade('NU6', 2726400, 0xc8e71055),
  _ZcashUpgrade('NU5', 1687104, 0xc2d6d0b4),
  _ZcashUpgrade('Canopy', 1046400, 0xe9ff75a6),
  _ZcashUpgrade('Heartwood', 903000, 0xf5b9230b),
  _ZcashUpgrade('Blossom', 653600, 0x2bb40e60),
  _ZcashUpgrade('Sapling', 419200, 0x76b809bb),
  _ZcashUpgrade('Overwinter', 347500, 0x5ba81b19),
];

/// The default branch id when the tip height can't be read — the latest known
/// mainnet epoch. A wrong guess only risks REJECTION (not loss): the network
/// recomputes the sighash with its own branch id and the signature fails to
/// verify, leaving the UTXOs untouched.
const int zcashDefaultBranchId = 0x37a5165b;

/// The consensus branch id active at [height] on Zcash mainnet.
int zcashBranchIdForHeight(int height) {
  for (final u in _zcashUpgrades) {
    if (height >= u.height) return u.branchId;
  }
  return _zcashUpgrades.last.branchId; // pre-Overwinter: Sprout (unused here)
}

/// Sapling consensus branch id (0x76b809bb) — exposed for the ZIP-243 golden
/// test vector, whose personalization uses the Sapling epoch.
const int zcashSaplingBranchId = 0x76b809bb;

// ---- ZIP-243 signature digest (pure, golden-testable) ----------------------

Uint8List _personal(String tag, [int? branchId]) {
  final bytes = <int>[...c.utf8Bytes(tag)];
  if (branchId != null) {
    bytes.addAll(u32le(branchId));
  }
  // Every Zcash personalization is exactly 16 bytes (12-char tag + 4-byte
  // branch id for the sighash; 16-char tag for the sub-hashes).
  return Uint8List.fromList(bytes);
}

/// A transparent input, in the shape the digest + serializer need.
class ZTxIn {
  ZTxIn(this.txid, this.vout, this.sequence, this.value);
  final String txid; // big-endian hex (explorer order)
  final int vout;
  final int sequence;
  final BigInt value; // zatoshi
}

class ZTxOut {
  ZTxOut(this.script, this.value);
  final Uint8List script;
  final BigInt value;
}

Uint8List _revHex(String txidHex) =>
    Uint8List.fromList(c.hexToBytes(txidHex).reversed.toList());

Uint8List _prevoutsOf(List<ZTxIn> ins) => c.concatBytes(
    [for (final i in ins) c.concatBytes([_revHex(i.txid), u32le(i.vout)])]);

Uint8List _sequencesOf(List<ZTxIn> ins) =>
    c.concatBytes([for (final i in ins) u32le(i.sequence)]);

Uint8List _outputsOf(List<ZTxOut> outs) => c.concatBytes([
      for (final o in outs)
        c.concatBytes([u64le(o.value), varint(o.script.length), o.script])
    ]);

/// The ZIP-243 (Sapling v4) transparent signature digest for signing input
/// [index] with SIGHASH_ALL. All amounts are zatoshi. [scriptCode] is the
/// standard P2PKH script of the input being signed. [branchId] is the active
/// consensus branch id (resolved from chain state, never from the request).
///
/// This mirrors the ZIP-243 "Transparent Signature Digest" algorithm exactly;
/// its field layout + "ZcashSigHash"||branchId personalization are verified
/// against the official ZIP-243 test vector in zcash_zip243_test.dart.
Uint8List zip243SignatureDigest({
  required List<ZTxIn> inputs,
  required List<ZTxOut> outputs,
  required int index,
  required Uint8List scriptCode,
  required BigInt amount,
  required int lockTime,
  required int expiryHeight,
  required int branchId,
  int hashType = 0x01, // SIGHASH_ALL
}) {
  final hashPrevouts = c.blake2bPersonal(_prevoutsOf(inputs), _personal('ZcashPrevoutHash'));
  final hashSequence = c.blake2bPersonal(_sequencesOf(inputs), _personal('ZcashSequencHash'));
  final hashOutputs = c.blake2bPersonal(_outputsOf(outputs), _personal('ZcashOutputsHash'));
  return zip243DigestFromParts(
    header: zcashV4Header,
    versionGroupId: zcashSaplingVersionGroupId,
    hashPrevouts: hashPrevouts,
    hashSequence: hashSequence,
    hashOutputs: hashOutputs,
    hashJoinSplits: Uint8List(32),
    hashShieldedSpends: Uint8List(32),
    hashShieldedOutputs: Uint8List(32),
    lockTime: lockTime,
    expiryHeight: expiryHeight,
    valueBalance: BigInt.zero,
    hashType: hashType,
    branchId: branchId,
    input: ZTxIn(inputs[index].txid, inputs[index].vout, inputs[index].sequence, amount),
    scriptCode: scriptCode,
  );
}

/// The ZIP-243 digest assembled from already-computed sub-hashes. Split out so
/// the official test vector (which publishes the intermediate hashes and a tx
/// WITHOUT a transparent input) can exercise the exact field ordering, lengths,
/// little-endian encodings and the "ZcashSigHash"||branchId personalization.
/// When [input] is null the per-input tail (outpoint/scriptCode/amount/sequence)
/// is omitted — that is the `nIn = NOT_AN_INPUT` case the ZIP-243 vector uses.
Uint8List zip243DigestFromParts({
  required int header,
  required int versionGroupId,
  required Uint8List hashPrevouts,
  required Uint8List hashSequence,
  required Uint8List hashOutputs,
  required Uint8List hashJoinSplits,
  required Uint8List hashShieldedSpends,
  required Uint8List hashShieldedOutputs,
  required int lockTime,
  required int expiryHeight,
  required BigInt valueBalance,
  required int hashType,
  required int branchId,
  ZTxIn? input,
  Uint8List? scriptCode,
}) {
  final parts = <List<int>>[
    u32le(header),
    u32le(versionGroupId),
    hashPrevouts,
    hashSequence,
    hashOutputs,
    hashJoinSplits,
    hashShieldedSpends,
    hashShieldedOutputs,
    u32le(lockTime),
    u32le(expiryHeight),
    _valueBalanceLe(valueBalance),
    u32le(hashType),
  ];
  if (input != null) {
    parts.add(_revHex(input.txid));
    parts.add(u32le(input.vout));
    parts.add(varint(scriptCode!.length));
    parts.add(scriptCode);
    parts.add(u64le(input.value));
    parts.add(u32le(input.sequence));
  }
  return c.blake2bPersonal(c.concatBytes(parts), _personal('ZcashSigHash', branchId));
}

/// valueBalanceSapling is a SIGNED int64 little-endian. For transparent-only
/// sends it is 0; the signed encoding is here for the ZIP-243 test vector.
Uint8List _valueBalanceLe(BigInt v) {
  var x = v < BigInt.zero ? (BigInt.one << 64) + v : v;
  final b = Uint8List(8);
  for (var i = 0; i < 8; i++) {
    b[i] = (x & BigInt.from(0xff)).toInt();
    x >>= 8;
  }
  return b;
}

/// Serialize a signed v4 transparent transaction (no shielded data).
Uint8List _serializeZcashV4(List<_SignedZIn> ins, List<ZTxOut> outs,
    int lockTime, int expiryHeight) {
  final parts = <List<int>>[
    u32le(zcashV4Header),
    u32le(zcashSaplingVersionGroupId),
    varint(ins.length),
  ];
  for (final i in ins) {
    parts.add(_revHex(i.txid));
    parts.add(u32le(i.vout));
    parts.add(varint(i.scriptSig.length));
    parts.add(i.scriptSig);
    parts.add(u32le(i.sequence));
  }
  parts.add(varint(outs.length));
  for (final o in outs) {
    parts.add(u64le(o.value));
    parts.add(varint(o.script.length));
    parts.add(o.script);
  }
  parts.add(u32le(lockTime));
  parts.add(u32le(expiryHeight));
  parts.add(u64le(BigInt.zero)); // valueBalanceSapling = 0
  parts.add(varint(0)); // nShieldedSpend
  parts.add(varint(0)); // nShieldedOutput
  parts.add(varint(0)); // nJoinSplit
  return c.concatBytes(parts);
}

class _SignedZIn {
  _SignedZIn(this.txid, this.vout, this.sequence, this.scriptSig);
  final String txid;
  final int vout;
  final int sequence;
  final Uint8List scriptSig;
}

/// address -> scriptPubKey for a Zcash output. Transparent t1 (P2PKH) and t3
/// (P2SH) only; shielded recipients are rejected (not supported in this build).
Uint8List zcashAddressToScript(String address, ZcashNetwork net) {
  final dec = c.base58checkDecode(address);
  if (dec.length != 22) {
    throw FormatException('not a transparent Zcash address: $address');
  }
  final prefix = [dec[0], dec[1]];
  final h160 = dec.sublist(2);
  if (_eq(prefix, net.p2pkhPrefix)) return p2pkhScript(h160);
  if (_eq(prefix, net.p2shPrefix)) {
    return c.concatBytes([
      Uint8List.fromList([0xa9, 0x14]),
      h160,
      Uint8List.fromList([0x87]),
    ]); // OP_HASH160 <20> OP_EQUAL
  }
  throw FormatException('unknown Zcash address version for ${net.id}: $address');
}

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// ZIP-317 conventional fee (zatoshi) for a transparent tx with [nIn] inputs
/// and [nOut] outputs: 5000 * max(graceActions=2, logicalActions), where a
/// transparent tx's logical action count is max(nIn, nOut). This is the current
/// mempool-accepted fee; overpaying slightly is safe, underpaying risks only
/// rejection.
BigInt zip317Fee(int nIn, int nOut) {
  const marginal = 5000;
  const grace = 2;
  final logical = nIn > nOut ? nIn : nOut;
  final actions = logical > grace ? logical : grace;
  return BigInt.from(marginal * actions);
}

/// A built + signed transparent Zcash transaction (exposed fields for tests).
class BuiltZcashTx {
  BuiltZcashTx(this.raw, this.txid, this.fee, this.change, this.amount,
      this.sighashes, this.branchId, this.expiryHeight);
  final String raw;
  final String txid;
  final String fee;
  final String change;
  final BigInt amount;
  final List<String> sighashes;
  final int branchId;
  final int expiryHeight;
}

/// Build + sign a transparent Zcash send. `node` carries the key; UTXOs are
/// `[{txid, vout, value}]` (value in zatoshi, decimal string). [branchId] and
/// [expiryHeight] come from CHAIN STATE (resolved by the adapter), never the UI.
BuiltZcashTx buildAndSignZcash(
  ZcashNetwork net,
  hd.HdNode node,
  String fromAddress,
  String to,
  BigInt amount,
  List<Map<String, dynamic>> utxos, {
  required int branchId,
  int expiryHeight = 0,
  bool sendMax = false,
  BigInt? flatFee,
}) {
  const sighashAll = 0x01;
  const sequence = 0xffffffff;
  final pub = node.publicKey;
  final ownScript = p2pkhScript(c.hash160(pub));

  final sorted = utxos.toList()
    ..sort((a, b) => BigInt.parse(b['value'].toString())
        .compareTo(BigInt.parse(a['value'].toString())));

  final chosen = <Map<String, dynamic>>[];
  BigInt fee;
  BigInt sentAmount;
  BigInt change;

  if (sendMax) {
    chosen.addAll(sorted);
    final inSum = chosen.fold<BigInt>(
        BigInt.zero, (a, u) => a + BigInt.parse(u['value'].toString()));
    fee = flatFee ?? zip317Fee(chosen.length, 1);
    sentAmount = inSum - fee;
    if (sentAmount <= BigInt.zero) {
      throw StateError('Balance too low to cover the network fee.');
    }
    change = BigInt.zero;
  } else {
    sentAmount = amount;
    var sum = BigInt.zero;
    fee = BigInt.zero;
    change = BigInt.zero;
    var done = false;
    for (final u in sorted) {
      chosen.add(u);
      sum += BigInt.parse(u['value'].toString());
      // A change output is present until proven dust → budget for 2 outputs.
      final f = flatFee ?? zip317Fee(chosen.length, 2);
      if (sum >= sentAmount + f) {
        fee = f;
        change = sum - sentAmount - f;
        done = true;
        break;
      }
    }
    if (!done) throw StateError('insufficient funds');
  }

  final outputs = <ZTxOut>[ZTxOut(zcashAddressToScript(to, net), sentAmount)];
  // Dust threshold: Zcash keeps Bitcoin's 546-zat convention. Fold tiny change
  // into the fee rather than create an unspendable output.
  if (change > BigInt.from(546)) {
    outputs.add(ZTxOut(zcashAddressToScript(fromAddress, net), change));
  } else if (change > BigInt.zero) {
    fee += change;
    change = BigInt.zero;
  }

  final ins = <ZTxIn>[
    for (final u in chosen)
      ZTxIn(u['txid'] as String, (u['vout'] as num).toInt(), sequence,
          BigInt.parse(u['value'].toString()))
  ];

  final signed = <_SignedZIn>[];
  final sighashes = <String>[];
  for (var i = 0; i < ins.length; i++) {
    final digest = zip243SignatureDigest(
      inputs: ins,
      outputs: outputs,
      index: i,
      scriptCode: ownScript,
      amount: ins[i].value,
      lockTime: 0,
      expiryHeight: expiryHeight,
      branchId: branchId,
      hashType: sighashAll,
    );
    final sig = s.sign(digest, node.privateKey!);
    final sigPlusType = c.concatBytes([sig.der, Uint8List.fromList([sighashAll])]);
    final scriptSig = c.concatBytes([pushData(sigPlusType), pushData(pub)]);
    signed.add(_SignedZIn(ins[i].txid, ins[i].vout, ins[i].sequence, scriptSig));
    sighashes.add(c.bytesToHex(digest));
  }

  final rawBytes = _serializeZcashV4(signed, outputs, 0, expiryHeight);
  final txid = c.bytesToHex(c.hash256(rawBytes).reversed.toList());
  return BuiltZcashTx(c.bytesToHex(rawBytes), txid, fee.toString(),
      change.toString(), sentAmount, sighashes, branchId, expiryHeight);
}

String _fmt(String baseStr, int decimals) {
  final s2 = BigInt.parse(baseStr).toString().padLeft(decimals + 1, '0');
  final i = s2.substring(0, s2.length - decimals);
  final f = s2.substring(s2.length - decimals).replaceFirst(RegExp(r'0+$'), '');
  return f.isNotEmpty ? '$i.$f' : i;
}

class ZcashAdapter extends ChainAdapter implements TxHistorySource {
  ZcashAdapter({ZcashNetwork? net, String? esplora, HttpGetFn? httpGet, HttpPostFn? httpPost})
      : net = net ?? zcashMainnet,
        _esploraOverride = esplora,
        _httpGet = httpGet,
        _httpPost = httpPost;

  final ZcashNetwork net;
  final String? _esploraOverride;
  final HttpGetFn? _httpGet;
  final HttpPostFn? _httpPost;

  Uint8List? _rootSeed;
  Uint8List? _impSecp;

  @override
  ChainId get id => net.id;

  @override
  AssetRef get native =>
      AssetRef(chain: net.id, kind: 'native', symbol: net.symbol, decimals: net.decimals);

  @override
  void unlock(RootSecret root) {
    _rootSeed = root.seed;
    _impSecp = root.importedSecp;
  }

  @override
  void lock() {
    _rootSeed = null;
    _impSecp = null;
  }

  String get _base => _esploraOverride ?? net.esplora;

  Future<String> _apiGet(String path) async {
    if (_httpGet != null) return _httpGet(path);
    final r = await http.get(Uri.parse(_base + path));
    if (r.statusCode >= 400) throw StateError('${net.id} api ${r.statusCode}');
    return r.body;
  }

  Future<String> _apiPost(String path, String body) async {
    if (_httpPost != null) return _httpPost(path, body);
    // Blockbook's /api/v2/sendtx/ reads the raw tx hex as the request body.
    final r = await http.post(Uri.parse(_base + path),
        headers: {'content-type': 'text/plain'}, body: body);
    if (r.statusCode >= 400) throw StateError('${net.id} api ${r.statusCode}');
    return r.body;
  }

  hd.HdNode _nodeFor(int index) {
    if (_impSecp != null) return hd.nodeFromPrivateKey(_impSecp!);
    if (_rootSeed == null) throw StateError('locked');
    return hd.derivePath(_rootSeed, '${net.path}/$index');
  }

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final imp = root.importedSecp ?? _impSecp;
    final seed = root.seed ?? _rootSeed;
    if (imp == null && seed == null) throw StateError('no root seed');
    final node = imp != null
        ? hd.nodeFromPrivateKey(imp)
        : hd.derivePath(seed, '${net.path}/$index');
    return DerivedAccount(
      chain: net.id,
      index: index,
      address: addr.p2pkhVersioned(node.publicKey, net.p2pkhPrefix),
      publicKey: c.bytesToHex(node.publicKey),
      scheme: 'secp256k1',
      path: imp != null ? 'imported' : '${net.path}/$index',
    );
  }

  static bool _isNotFound(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('404') || s.contains('not found') || s.contains('no such');
  }

  @override
  Future<List<Balance>> getBalance(String address, {List<AssetRef>? tokens}) async {
    try {
      // Blockbook v2: /api/v2/address/{a}?details=basic -> {balance: "<zats>"}.
      final j = jsonDecode(await _apiGet('/api/v2/address/$address?details=basic'))
          as Map<String, dynamic>;
      final confirmed = BigInt.parse((j['balance'] ?? '0').toString()).toString();
      return [
        Balance(
            asset: native,
            confirmed: confirmed,
            spendable: confirmed,
            display: _fmt(confirmed, net.decimals)),
      ];
    } catch (e) {
      if (_isNotFound(e)) {
        return [
          Balance(
              asset: native,
              confirmed: '0',
              spendable: '0',
              display: _fmt('0', net.decimals)),
        ];
      }
      return [Balance(asset: native, confirmed: '0', display: '—', error: e.toString())];
    }
  }

  /// Transparent Zcash has no on-chain token model (shielded assets aren't here).
  @override
  Future<List<Balance>> discoverTokens(String address) async => const [];

  Future<List<Map<String, dynamic>>> utxos(String address) async {
    // Blockbook v2: /api/v2/utxo/{a} -> [{txid, vout, value, height, ...}].
    final j = jsonDecode(await _apiGet('/api/v2/utxo/$address')) as List;
    return [
      for (final u in j)
        if (u is Map)
          {'txid': '${u['txid']}', 'vout': (u['vout'] as num?)?.toInt() ?? 0, 'value': '${u['value']}'}
    ];
  }

  /// Read the current consensus branch id from CHAIN STATE (the indexer's tip
  /// height against the activation table). Never from the caller. Falls back to
  /// the latest known epoch on any failure — a stale guess only risks rejection.
  Future<int> resolveBranchId() async {
    try {
      final j = jsonDecode(await _apiGet('/api/v2')) as Map<String, dynamic>;
      final backend = j['backend'];
      final blockbook = j['blockbook'];
      final h = (backend is Map ? backend['blocks'] : null) ??
          (blockbook is Map ? blockbook['bestHeight'] : null);
      final height = (h is num) ? h.toInt() : int.tryParse('$h');
      if (height != null && height > 0) return zcashBranchIdForHeight(height);
    } catch (_) {/* fall through to the default epoch */}
    return zcashDefaultBranchId;
  }

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    if (_rootSeed == null && _impSecp == null) throw StateError('locked');
    if (req.asset != null && req.asset!.kind != 'native') {
      throw UnsupportedError('Zcash sends the native ZEC coin only');
    }
    final node = _nodeFor(account.index);
    final from = account.address;
    final us = req.utxos ?? await utxos(from);
    if (us.isEmpty) throw StateError('No spendable ZEC at this address');
    final branchId = await resolveBranchId();
    // A flat fee override (req.feeRate) is honored; otherwise ZIP-317.
    final flat = (req.feeRate != null && req.feeRate!.isNotEmpty)
        ? BigInt.tryParse(req.feeRate!)
        : null;
    final built = buildAndSignZcash(
      net,
      node,
      from,
      req.to,
      req.sendMax ? BigInt.zero : BigInt.parse(req.amount),
      us,
      branchId: branchId,
      sendMax: req.sendMax,
      flatFee: flat,
    );
    final summary = req.sendMax
        ? req.copyWith(amount: built.amount.toString(), sendMax: false)
        : req;
    return BuiltTx(
      chain: net.id,
      raw: built.raw,
      txid: built.txid,
      fee: built.fee,
      summary: summary,
      extra: {'branchId': built.branchId, 'expiryHeight': built.expiryHeight},
    );
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    // Blockbook v2: POST /api/v2/sendtx/ with the raw hex -> {"result":"<txid>"}.
    final body = await _apiPost('/api/v2/sendtx/', tx.raw);
    String txid = tx.txid;
    try {
      final d = jsonDecode(body);
      if (d is Map && d['result'] != null) txid = d['result'].toString();
      if (d is Map && d['error'] != null) {
        throw StateError('Zcash broadcast rejected: ${d['error']}');
      }
    } catch (e) {
      if (e is StateError) rethrow;
      /* non-JSON 200: fall back to the locally-computed txid */
    }
    return BroadcastResult(txid, true);
  }

  @override
  String explorerTx(String txid) => net.explorer + txid;

  @override
  String explorerAddress(String address) =>
      '${net.explorer.replaceFirst(RegExp(r'/transactions/?$'), '/accounts/')}$address';

  @override
  Future<List<Map<String, dynamic>>> history(String address) async {
    try {
      final raw = await _apiGet('/api/v2/address/$address?details=txs&pageSize=25');
      final j = jsonDecode(raw);
      if (j is! Map) return const [];
      final txs = j['transactions'];
      if (txs is! List) return const [];
      final rows = <Map<String, dynamic>>[];
      for (final tx in txs.take(25)) {
        if (tx is! Map) continue;
        final txid = '${tx['txid'] ?? ''}';
        if (txid.isEmpty) continue;
        final tsec = (tx['blockTime'] is num) ? tx['blockTime'] as num : 0;
        final outs = <Map<String, dynamic>>[];
        var ownOut = BigInt.zero;
        String? counterparty;
        for (final o in (tx['vout'] as List? ?? const [])) {
          if (o is! Map) continue;
          final addrs = o['addresses'];
          final a = (addrs is List && addrs.isNotEmpty) ? '${addrs.first}' : null;
          final v = BigInt.tryParse('${o['value'] ?? 0}') ?? BigInt.zero;
          if (a != null) outs.add({'address': a, 'value': '$v'});
          if (a == address) ownOut += v;
          if (a != null && a != address) counterparty ??= a;
        }
        final ins = <Map<String, dynamic>>[];
        var ownIn = BigInt.zero;
        for (final i in (tx['vin'] as List? ?? const [])) {
          if (i is! Map) continue;
          final addrs = i['addresses'];
          final a = (addrs is List && addrs.isNotEmpty) ? '${addrs.first}' : null;
          final v = BigInt.tryParse('${i['value'] ?? 0}') ?? BigInt.zero;
          if (a != null) ins.add({'address': a});
          if (a == address) ownIn += v;
        }
        final diff = ownOut - ownIn;
        final dir = ownIn > BigInt.zero ? 'out' : 'in';
        final amount = diff.isNegative ? -diff : diff;
        rows.add({
          'txid': txid,
          'ts': (tsec * 1000).round(),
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
}
