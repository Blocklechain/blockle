// chains/xeris.dart — Xeris (XRS) ChainAdapter.
//
// Xeris is a non-EVM Layer 1. XRS is its NATIVE coin — there is NO token
// contract (distinct from the separate Solana SPL token "XERIS"). The chain uses
// Ed25519 keys, base58 addresses, and the Solana transaction wire format, so this
// adapter reuses the Solana adapter's SLIP-0010 ed25519 derivation and legacy-tx
// compiler/signer (solana.dart) — only the instruction payload, the balance RPC,
// and the submit endpoint are Xeris-specific.
//
//   • address  = base58 of the 32-byte ed25519 public key
//   • balance  = JSON-RPC getBalance -> result.value lamports (explorer port 50008)
//   • send     = NativeTransfer (bincode variant 11) wrapped in a legacy Solana tx
//                (programId = 32 zero bytes, single signer), ed25519-signed, then
//                POST {host}:56001/submit {"tx_base64"}.
//   • 9 decimals; 1 XRS = 1e9 lamports; flat 0.001 XRS (1_000_000 lamport) fee.
//
// Instruction encoding is taken byte-for-byte from the Xeris SDK
// (xeris-sdk/src/instructions/core.js, nativeTransfer -> `u32le(variant) ++
// bincodeString(fromBase58) ++ bincodeString(toBase58) ++ u64le(amount)`;
// bincode String = `u64le(len) ++ utf8`). The `from`/`to` are the BASE58 ADDRESS
// STRINGS, not raw pubkeys — this is the Xeris wire format, verified from source.
//
// Xeris has no mnemonic/BIP44 HD scheme (its CLI uses standalone keypairs), so the
// wallet derives a dedicated ed25519 key from the seed at [xerisDefaultPath].
// Recovery of this key is via the raw-key Export (not by importing the mnemonic
// into the Xeris CLI). NOT post-quantum — Ed25519 is classical EC crypto.
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../crypto/crypto_core.dart' as c;
import '../crypto/ed25519.dart' as ed;
import 'chain_adapter.dart';
import 'solana.dart'
    show
        deriveSlip10,
        compileSolanaMessage,
        unsignedSolanaTx,
        signSerializedTx,
        SolIx,
        SolKey;

/// 1 XRS = 1e9 lamports (9 decimals). `token.rs:901` / `bin/wallet.rs:113`.
const int xrsLamportsPerCoin = 1000000000;

/// Flat per-transaction fee in lamports (0.001 XRS). `ledger.rs:58` BASE_TX_FEE.
const int xrsBaseFeeLamports = 1000000;

/// XerisInstruction::NativeTransfer variant index (`token.rs:152`).
const int _nativeTransferVariant = 11;

/// Dedicated ed25519 derivation path for XRS (Xeris defines no SLIP-44 coin type;
/// its keys are standalone). Fixed forever — changing it changes every address.
const String xerisDefaultPath = "m/44'/9001'/0'/0'";

Uint8List _u32le(int v) {
  final b = Uint8List(4);
  ByteData.view(b.buffer).setUint32(0, v & 0xffffffff, Endian.little);
  return b;
}

Uint8List _u64le(BigInt v) {
  final b = Uint8List(8);
  final mask = BigInt.from(0xff);
  var x = v;
  for (var i = 0; i < 8; i++) {
    b[i] = (x & mask).toInt();
    x = x >> 8;
  }
  return b;
}

/// bincode `String`: u64le(byte length) followed by the UTF-8 bytes.
List<int> _bincodeString(String s) {
  final bytes = utf8.encode(s);
  return [..._u64le(BigInt.from(bytes.length)), ...bytes];
}

Uint8List _hexToBytes(String hex) {
  final h = hex.startsWith('0x') ? hex.substring(2) : hex;
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Plausibility check for a Xeris (base58 ed25519) address: 32–44 base58 chars,
/// no 0/O/I/l. Real validation is the node's; this only guards obvious junk.
bool isXerisAddress(String s) =>
    RegExp(r'^[1-9A-HJ-NP-Za-km-z]{32,44}$').hasMatch(s);

class XerisAdapter implements ChainAdapter {
  XerisAdapter({
    this.host = 'http://rpc.xerisweb.com',
    this.rpcPort = 56001,
    this.explorerPort = 50008,
    this.path = xerisDefaultPath,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  /// Node host WITH protocol, e.g. `http://rpc.xerisweb.com`. The read RPC lives
  /// on [explorerPort]; tx submission on [rpcPort].
  final String host;
  final int rpcPort;
  final int explorerPort;
  final String path;
  final http.Client _http;

  String get _explorerUrl => '$host:$explorerPort';
  String get _submitUrl => '$host:$rpcPort/submit';

  @override
  ChainId get id => 'xeris';

  @override
  AssetRef get native =>
      const AssetRef(chain: 'xeris', kind: 'native', symbol: 'XRS', decimals: 9);

  Uint8List? _seed;
  Uint8List? _impEd; // imported single ed25519 seed (bypasses HD)

  @override
  void unlock(RootSecret root) {
    _seed = root.seed;
    _impEd = root.importedEd25519;
  }

  @override
  void lock() {
    _seed = null;
    _impEd = null;
  }

  String _pathWithIndex(int index) =>
      index == 0 ? path : path.replaceFirst(RegExp(r"/0'$"), "/$index'");

  /// The 32-byte ed25519 seed-key for [index], from the unlocked session.
  Uint8List _sessionKey(int index) {
    if (_impEd != null) return _impEd!;
    if (_seed == null) throw StateError('Unlock your wallet to use XRS');
    return deriveSlip10(_seed!, _pathWithIndex(index)).key;
  }

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final imp = root.importedEd25519 ?? _impEd;
    final seed = root.seed ?? _seed;
    if (imp == null && seed == null) throw StateError('no root seed');
    final key = imp ?? deriveSlip10(seed!, _pathWithIndex(index)).key;
    final pub = ed.publicKey(key);
    return DerivedAccount(
      chain: 'xeris',
      index: index,
      address: c.base58encode(pub),
      publicKey: c.bytesToHex(pub),
      scheme: 'ed25519',
      path: imp != null ? 'imported' : _pathWithIndex(index),
    );
  }

  Future<dynamic> _jsonRpc(String method, List<dynamic> params) async {
    final r = await _http.post(
      Uri.parse(_explorerUrl),
      headers: const {'content-type': 'application/json'},
      body: jsonEncode(
          {'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}),
    );
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final res = j['result'];
    // The node returns errors either at the top level or inside `result`.
    if (j['error'] != null) throw StateError('${j['error']}');
    if (res is Map && res['error'] != null) throw StateError('${res['error']}');
    return res;
  }

  @override
  Future<List<Balance>> getBalance(String address,
      {List<AssetRef>? tokens}) async {
    try {
      // getBalance -> {context, value: <lamports>} (Solana-compatible).
      final res = await _jsonRpc('getBalance', [address]);
      final v = res is Map ? res['value'] : res;
      final lamports = (v is int ? v : (int.tryParse('$v') ?? 0)).toString();
      return [
        Balance(
            asset: native,
            confirmed: lamports,
            display: formatUnits(lamports, 9)),
      ];
    } catch (_) {
      return [
        Balance(
            asset: native,
            confirmed: '0',
            display: '—',
            error: 'Xeris balance read failed'),
      ];
    }
  }

  @override
  Future<List<Balance>> discoverTokens(String address) async => const [];

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    if (_seed == null && _impEd == null) {
      throw StateError('Unlock your wallet to send XRS');
    }
    if (req.asset != null && req.asset!.kind != 'native') {
      throw UnsupportedError('Xeris sends the native XRS coin only');
    }
    final amount = BigInt.tryParse(req.amount);
    if (amount == null || amount <= BigInt.zero) {
      throw ArgumentError('Invalid amount');
    }
    if (!isXerisAddress(req.to)) {
      throw StateError('That does not look like a Xeris address.');
    }

    final key = _sessionKey(account.index);
    final pub = ed.publicKey(key);
    final fromB58 = c.base58encode(pub);

    // Recent blockhash: {context, value: {blockhash, lastValidBlockHeight}}.
    // The node may return hex(64) or base58; decode to the raw 32 bytes.
    final bh = await _jsonRpc('getLatestBlockhash', const []);
    final rawBh = (bh is Map && bh['value'] is Map)
        ? '${(bh['value'] as Map)['blockhash']}'
        : (bh is Map ? '${bh['blockhash']}' : '$bh');
    final blockhashBytes = RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(rawBh)
        ? _hexToBytes(rawBh)
        : Uint8List.fromList(c.base58decode(rawBh));

    // NativeTransfer instruction data (bincode): variant(11) + from + to + amount.
    final data = Uint8List.fromList([
      ..._u32le(_nativeTransferVariant),
      ..._bincodeString(fromB58),
      ..._bincodeString(req.to),
      ..._u64le(amount),
    ]);
    // programId = the all-zero pubkey (native instruction); one signer: the sender.
    final ix = SolIx(Uint8List(32), [SolKey(pub, true, true)], data);

    final message = compileSolanaMessage(pub, [ix], blockhashBytes);
    final signed = signSerializedTx(unsignedSolanaTx(message), key, pub);
    final txB64 = base64.encode(signed);
    // txid = base58 of the first signature (after the 1-byte shortvec sig count).
    final txid = c.base58encode(signed.sublist(1, 65));

    return BuiltTx(
      chain: id,
      raw: txB64,
      txid: txid,
      fee: xrsBaseFeeLamports.toString(),
      summary: SendRequest(to: req.to, amount: amount.toString()),
    );
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    final r = await _http.post(
      Uri.parse(_submitUrl),
      headers: const {'content-type': 'application/json'},
      body: jsonEncode({'tx_base64': tx.raw}),
    );
    dynamic j;
    try {
      j = jsonDecode(r.body);
    } catch (_) {
      j = null;
    }
    if (j is Map && j['error'] != null) {
      throw StateError('Xeris node rejected the transaction: ${j['error']}');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw StateError('Xeris submit failed (HTTP ${r.statusCode})');
    }
    final sig = j is Map ? (j['signature'] ?? j['txid'] ?? j['result']) : null;
    return BroadcastResult('${sig ?? tx.txid}', true);
  }

  @override
  String explorerTx(String txid) => 'https://explorer.xerisweb.com/tx/$txid';

  @override
  String explorerAddress(String address) =>
      'https://explorer.xerisweb.com/address/$address';
}
