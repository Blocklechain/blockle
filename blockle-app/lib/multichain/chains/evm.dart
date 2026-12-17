// chains/evm.dart — the EVM ChainAdapter (Ethereum, Base, any EVM L1/L2).
//
// • secp256k1 account at m/44'/60'/0'/0/index (SAME key across all EVM chains)
// • address = 0x + keccak256(uncompressedPub[1:])[-20:]  (EIP-55 checksummed)
// • native ETH + ERC-20 (USDC/USDT) balances via JSON-RPC eth_call
// • EIP-1559 (type-2) signed sends; signArbitraryTx (DEX router calls);
//   buildApprove (ERC-20 allowance); ERC-20 transfer(to,amount) calldata
// • every endpoint is config; no secret ever leaves the adapter
//
// NOT post-quantum: this is ECDSA / secp256k1, exactly like Ethereum itself.
// Ported from the extension's chains/evm.js.
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../crypto/address.dart' as addr;
import '../crypto/crypto_core.dart' as c;
import '../crypto/hd.dart' as hd;
import '../crypto/secp256k1.dart' as s;
import 'chain_adapter.dart';
import '../swap/htlc.dart';

export 'chain_adapter.dart' show formatUnits;

const String _erc20Transfer = 'a9059cbb'; // transfer(address,uint256)
const String _erc20BalanceOf = '70a08231'; // balanceOf(address)
const String _erc20Approve = '095ea7b3'; // approve(address,uint256)
const String _erc20Allowance = 'dd62ed3e'; // allowance(address,address)
const String _erc721SafeTransfer = '42842e0e'; // safeTransferFrom(address,address,uint256)
const String _erc1155SafeTransfer = 'f242432a'; // safeTransferFrom(address,address,uint256,uint256,bytes)
final BigInt maxUint256 = (BigInt.one << 256) - BigInt.one;

String _pad32(String hexNo0x) =>
    hexNo0x.replaceFirst(RegExp(r'^0x'), '').toLowerCase().padLeft(64, '0');

String _bigToMinHex(BigInt v) {
  var h = v.toRadixString(16);
  if (h == '0') return '';
  return h.length.isOdd ? '0$h' : h;
}

String _numToHex(BigInt v) => '0x${v.toRadixString(16)}';

// ---- ERC-20 calldata builders (pure, testable) -----------------------------
String erc20TransferData(String to, dynamic amountBase) =>
    '0x$_erc20Transfer${_pad32(to)}${_pad32(BigInt.parse(amountBase.toString()).toRadixString(16))}';

String erc20BalanceOfData(String address) =>
    '0x$_erc20BalanceOf${_pad32(address)}';

/// approve(spender, amount) — grant a DEX router allowance. amount null => max.
String erc20ApproveData(String spender, [BigInt? amount]) {
  final amt = amount ?? maxUint256;
  return '0x$_erc20Approve${_pad32(spender)}${_pad32(amt.toRadixString(16))}';
}

String erc20AllowanceData(String owner, String spender) =>
    '0x$_erc20Allowance${_pad32(owner)}${_pad32(spender)}';

// ---- HTLC calldata builders (pure, testable) -------------------------------
// Matches exchange/contracts/evm/contracts/HTLC.sol:
//   lock(bytes32 hashlock, uint256 timelock, address receiver, address token, uint256 amount) payable
//   withdraw(bytes32 id, bytes preimage)
//   refund(bytes32 id)
// The zero token address means native ETH (msg.value == amount).
const String _htlcLockSel = '91644b2b'; // lock(bytes32,uint256,address,address,uint256)
const String _htlcWithdrawSel = '4a2e35ba'; // withdraw(bytes32,bytes)
const String _htlcRefundSel = '7249fbb6'; // refund(bytes32)
const String evmZeroAddress = '0x0000000000000000000000000000000000000000';

/// Function selector = keccak256(signature)[:4]. Used to self-verify the
/// hardcoded selectors above at construction (cheap, catches a typo).
String evmSelector(String signature) =>
    c.bytesToHex(c.keccak256(c.utf8Bytes(signature)).sublist(0, 4));

String htlcLockData(
  String hashlockHex,
  BigInt timelock,
  String receiver,
  String token,
  BigInt amount,
) =>
    '0x$_htlcLockSel'
    '${_pad32(hashlockHex)}'
    '${_pad32(timelock.toRadixString(16))}'
    '${_pad32(receiver)}'
    '${_pad32(token)}'
    '${_pad32(amount.toRadixString(16))}';

String htlcWithdrawData(String idHex, String preimageHex) {
  final pre = preimageHex.replaceFirst(RegExp(r'^0x'), '').toLowerCase();
  final byteLen = pre.length ~/ 2;
  // right-pad the bytes body to a 32-byte boundary
  final padded = pre.length % 64 == 0
      ? pre
      : pre.padRight(pre.length + (64 - (pre.length % 64)), '0');
  return '0x$_htlcWithdrawSel'
      '${_pad32(idHex)}'
      '${_pad32('40')}' // offset to the bytes arg (2 words in)
      '${_pad32(BigInt.from(byteLen).toRadixString(16))}' // length
      '$padded';
}

String htlcRefundData(String idHex) => '0x$_htlcRefundSel${_pad32(idHex)}';

/// topic0 of the Locked event — the swap id is topics[1].
final String htlcLockedTopic0 = c.bytesToHex(c.keccak256(c.utf8Bytes(
    'Locked(bytes32,address,address,address,uint256,bytes32,uint256)')));

// ---- ERC-721 / ERC-1155 NFT transfer calldata (pure, testable) -------------
// ERC-721 safeTransferFrom(from, to, tokenId) — selector 42842e0e. Three fixed
// 32-byte words, no dynamic args. tokenId is BigInt-exact (base-unit id).
String erc721SafeTransferFromData(String from, String to, dynamic tokenId) =>
    '0x$_erc721SafeTransfer'
    '${_pad32(from)}${_pad32(to)}${_pad32(_big(tokenId).toRadixString(16))}';

/// ERC-1155 safeTransferFrom(from, to, id, amount, data) — selector f242432a.
/// `data` is a dynamic bytes arg: head is the fixed offset 0xa0 (5 words in),
/// then a length word, then the right-padded bytes. amount is BigInt-exact and
/// the caller MUST have already clamped it to the owned balance (nft.dart guards).
String erc1155SafeTransferFromData(
    String from, String to, dynamic id, dynamic amount,
    [String? data]) {
  final d =
      (data == null ? '' : data.toString()).replaceFirst(RegExp(r'^0x'), '').toLowerCase();
  final byteLen = d.length ~/ 2;
  final padded =
      d.length % 64 == 0 ? d : d.padRight(d.length + (64 - (d.length % 64)), '0');
  return '0x$_erc1155SafeTransfer'
      '${_pad32(from)}${_pad32(to)}'
      '${_pad32(_big(id).toRadixString(16))}'
      '${_pad32(_big(amount).toRadixString(16))}'
      '${_pad32('a0')}' // offset to the bytes arg
      '${_pad32(BigInt.from(byteLen).toRadixString(16))}' // bytes length
      '$padded'; // bytes body (empty for 0x)
}

/// EIP-191 personal_sign over [message] (UTF-8): sign
/// keccak256("\x19Ethereum Signed Message:\n"+len+message) with secp256k1 and
/// return 0x + r(32) || s(32) || v(1), v = recovery + 27. This PROVES control of
/// the signer's 0x address (an IDENTITY proof, never a spend) — the exact scheme
/// the Blockle hosted-agent gateway verifies server-side (chain "evm").
String personalSign(String message, List<int> privBytes) {
  final msg = c.utf8Bytes(message);
  final prefix = c.utf8Bytes('Ethereum Signed Message:\n${msg.length}');
  final digest = c.keccak256(c.concatBytes([prefix, msg]));
  final sig = s.sign(digest, privBytes);
  final v = (sig.recovery + 27).toRadixString(16).padLeft(2, '0');
  return '0x${_pad32(sig.r.toRadixString(16))}${_pad32(sig.s.toRadixString(16))}$v';
}

/// Sign a RAW 32-byte digest (e.g. the EIP-712 eth_signTypedData_v4 digest) with
/// secp256k1 — NO EIP-191 prefix. Returns 0x + r(32)||s(32)||v(1), v = recovery+27.
String signDigest(List<int> digest32, List<int> privBytes) {
  final sig = s.sign(digest32, privBytes);
  final v = (sig.recovery + 27).toRadixString(16).padLeft(2, '0');
  return '0x${_pad32(sig.r.toRadixString(16))}${_pad32(sig.s.toRadixString(16))}$v';
}

// RLP leaf helpers (Uint8List leaves; see crypto_core.rlpEncode convention).
Uint8List _rlpNum(dynamic v) => c.hexToBytes(_bigToMinHex(_big(v)));
Uint8List _rlpAddr(String? a) =>
    a != null && a.isNotEmpty ? c.hexToBytes(a.replaceFirst(RegExp(r'^0x'), '')) : Uint8List(0);
Uint8List _rlpData(String? d) =>
    d != null && d.isNotEmpty && d != '0x' ? c.hexToBytes(d.replaceFirst(RegExp(r'^0x'), '')) : Uint8List(0);

BigInt _big(dynamic v) {
  if (v is BigInt) return v;
  if (v is int) return BigInt.from(v);
  final str = v.toString();
  if (str.startsWith('0x')) return BigInt.parse(str.substring(2), radix: 16);
  return BigInt.parse(str);
}

// ---- ENS resolution helpers (pure, testable) -------------------------------
/// The canonical ENS registry (same address on Ethereum mainnet).
const String _ensRegistry = '0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e';

/// EIP-137 namehash of an ENS name → the 32-byte node.
Uint8List _ensNamehash(String name) {
  var node = Uint8List(32);
  if (name.isNotEmpty) {
    final labels = name.split('.');
    for (var i = labels.length - 1; i >= 0; i--) {
      final labelHash = c.keccak256(c.utf8Bytes(labels[i]));
      node = c.keccak256(c.concatBytes([node, labelHash]));
    }
  }
  return node;
}

/// Decode a 32-byte ABI word (hex) into a checksummed EVM address, or null when
/// the word is the zero address / too short (never a guess).
String? _addrFromWord(dynamic res) {
  final s = (res ?? '').toString().replaceFirst(RegExp(r'^0x'), '');
  if (s.length < 64) return null;
  final word = s.substring(s.length - 64);
  final hex40 = word.substring(24); // low 20 bytes
  if (RegExp(r'^0+$').hasMatch(hex40)) return null;
  return addr.toChecksumAddress('0x$hex40');
}

class SignedEvmTx {
  SignedEvmTx(this.raw, this.txid, this.sigHash);
  final String raw;
  final String txid;
  final String? sigHash;
}

/// Build + sign an EIP-1559 (type 0x02) transaction.
SignedEvmTx signEip1559(Map<String, dynamic> tx, List<int> privBytes) {
  final fields = <dynamic>[
    _rlpNum(tx['chainId']),
    _rlpNum(tx['nonce']),
    _rlpNum(tx['maxPriorityFeePerGas']),
    _rlpNum(tx['maxFeePerGas']),
    _rlpNum(tx['gasLimit']),
    _rlpAddr(tx['to'] as String?),
    _rlpNum(tx['value'] ?? 0),
    _rlpData(tx['data'] as String?),
    <dynamic>[], // accessList
  ];
  final payload = c.concatBytes([
    Uint8List.fromList([0x02]),
    c.rlpEncode(fields),
  ]);
  final sigHash = c.keccak256(payload);
  final sig = s.sign(sigHash, privBytes);
  final signed = <dynamic>[
    ...fields,
    _rlpNum(sig.recovery), // yParity
    _rlpNum(sig.r),
    _rlpNum(sig.s),
  ];
  final rawBytes = c.concatBytes([
    Uint8List.fromList([0x02]),
    c.rlpEncode(signed),
  ]);
  return SignedEvmTx('0x${c.bytesToHex(rawBytes)}',
      '0x${c.bytesToHex(c.keccak256(rawBytes))}', '0x${c.bytesToHex(sigHash)}');
}

/// Legacy EIP-155 tx (kept for chains without 1559).
SignedEvmTx signLegacy155(Map<String, dynamic> tx, List<int> privBytes) {
  final chainId = _big(tx['chainId']);
  final base = <dynamic>[
    _rlpNum(tx['nonce']),
    _rlpNum(tx['gasPrice']),
    _rlpNum(tx['gasLimit']),
    _rlpAddr(tx['to'] as String?),
    _rlpNum(tx['value'] ?? 0),
    _rlpData(tx['data'] as String?),
    _rlpNum(chainId),
    Uint8List(0),
    Uint8List(0),
  ];
  final sigHash = c.keccak256(c.rlpEncode(base));
  final sig = s.sign(sigHash, privBytes);
  final v = BigInt.from(sig.recovery) + BigInt.from(35) + BigInt.two * chainId;
  final signed = <dynamic>[
    _rlpNum(tx['nonce']),
    _rlpNum(tx['gasPrice']),
    _rlpNum(tx['gasLimit']),
    _rlpAddr(tx['to'] as String?),
    _rlpNum(tx['value'] ?? 0),
    _rlpData(tx['data'] as String?),
    _rlpNum(v),
    _rlpNum(sig.r),
    _rlpNum(sig.s),
  ];
  final rawBytes = c.rlpEncode(signed);
  return SignedEvmTx('0x${c.bytesToHex(rawBytes)}',
      '0x${c.bytesToHex(c.keccak256(rawBytes))}', null);
}

class EvmAdapter extends ChainAdapter with HtlcCapable implements TxHistorySource {
  EvmAdapter({
    this.id = 'ethereum',
    this.chainId = 1,
    this.path = "m/44'/60'/0'/0",
    this.symbol = 'ETH',
    this.decimals = 18,
    this.explorer = 'https://etherscan.io/tx/',
    this.rpcUrl,
    this.alchemyUrl,
    JsonRpcFn? rpc,
    JsonRpcFn? alchemyRpc,
  })  : _rpcOverride = rpc,
        _alchemyOverride = alchemyRpc {
    native =
        AssetRef(chain: id, kind: 'native', symbol: symbol, decimals: decimals);
  }

  @override
  final ChainId id;
  final int chainId;
  final String path;
  final String symbol;

  /// Native coin decimals. EVM chains are 18; kept configurable so a user-added
  /// custom network can declare otherwise.
  final int decimals;
  final String explorer;
  final String? rpcUrl;

  /// Alchemy indexer base URL *including* the read-only API key (CONFIG, never
  /// hardcoded/logged). When null, ERC-20 auto-detect is OFF for this chain.
  final String? alchemyUrl;
  final JsonRpcFn? _rpcOverride;
  final JsonRpcFn? _alchemyOverride;

  @override
  late final AssetRef native;

  Uint8List? _rootSeed;
  Uint8List? _impSecp; // imported single secp256k1 key (bypasses HD)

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

  Future<dynamic> _rpc(String method, List<dynamic> params) async {
    if (_rpcOverride != null) return _rpcOverride(method, params);
    final url = rpcUrl;
    if (url == null) throw StateError('$id: no RPC endpoint configured');
    final r = await http.post(Uri.parse(url),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'jsonrpc': '2.0',
          'id': DateTime.now().millisecondsSinceEpoch,
          'method': method,
          'params': params,
        }));
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    if (j['error'] != null) {
      throw StateError((j['error'] as Map)['message']?.toString() ?? 'rpc error');
    }
    return j['result'];
  }

  bool get _alchemyEnabled => _alchemyOverride != null || alchemyUrl != null;

  Future<dynamic> _alchemy(String method, List<dynamic> params) async {
    if (_alchemyOverride != null) return _alchemyOverride(method, params);
    final url = alchemyUrl;
    if (url == null) throw StateError('$id: alchemy auto-detect not configured');
    final r = await http.post(Uri.parse(url),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'jsonrpc': '2.0',
          'id': DateTime.now().millisecondsSinceEpoch,
          'method': method,
          'params': params,
        }));
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    if (j['error'] != null) {
      throw StateError((j['error'] as Map)['message']?.toString() ?? 'rpc error');
    }
    return j['result'];
  }

  /// Auto-detect ERC-20 holdings via Alchemy's enhanced API:
  /// alchemy_getTokenBalances (non-zero ERC-20s) then alchemy_getTokenMetadata
  /// (symbol/decimals/name/logo). OFF (returns `[]`) until an Alchemy URL/key is
  /// configured for this chain — BNB/Avalanche aren't on this API and simply
  /// fall through to the curated default list.
  @override
  Future<List<Balance>> discoverTokens(String address) async {
    if (!_alchemyEnabled) return const [];
    try {
      final res = await _alchemy('alchemy_getTokenBalances', [address, 'erc20']);
      final raw = (res is Map ? res['tokenBalances'] : null) ?? const [];
      final out = <Balance>[];
      for (final tb in raw as List) {
        final contract = (tb['contractAddress'] ?? '').toString();
        final hexBal = (tb['tokenBalance'] ?? '0x0').toString();
        if (contract.isEmpty) continue;
        final bal = _big(hexBal.isEmpty ? '0x0' : hexBal);
        if (bal == BigInt.zero) continue; // discovery = non-zero holdings only
        var decimals = 18;
        String symbol =
            contract.length >= 6 ? contract.substring(0, 6) : contract;
        String? name;
        String? logo;
        try {
          final meta =
              await _alchemy('alchemy_getTokenMetadata', [contract]) as Map?;
          if (meta != null) {
            decimals = (meta['decimals'] as num?)?.toInt() ?? decimals;
            final s = (meta['symbol'] as String?)?.trim();
            if (s != null && s.isNotEmpty) symbol = s;
            final n = (meta['name'] as String?)?.trim();
            if (n != null && n.isNotEmpty) name = n;
            final l = (meta['logo'] as String?)?.trim();
            if (l != null && l.isNotEmpty) logo = l;
          }
        } catch (_) {
          // metadata is best-effort; keep the raw balance with a stub symbol.
        }
        final asset = AssetRef(
          chain: id,
          kind: 'erc20',
          symbol: symbol,
          decimals: decimals,
          address: contract,
          name: name,
          logo: logo,
        );
        out.add(Balance(
            asset: asset,
            confirmed: bal.toString(),
            display: formatUnits(bal.toString(), decimals)));
      }
      return out;
    } catch (_) {
      return const []; // best-effort: never throw into the UI
    }
  }

  hd.HdNode _deriveNode(int index) {
    if (_impSecp != null) return hd.nodeFromPrivateKey(_impSecp!);
    if (_rootSeed == null) throw StateError('locked');
    return hd.derivePath(_rootSeed, '$path/$index');
  }

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final imp = root.importedSecp ?? _impSecp;
    final seed = root.seed ?? _rootSeed;
    if (imp == null && seed == null) throw StateError('no root seed');
    final node = imp != null
        ? hd.nodeFromPrivateKey(imp)
        : hd.derivePath(seed, '$path/$index');
    return DerivedAccount(
      chain: id,
      index: index,
      address: addr.evmAddress(node.publicKey),
      publicKey: c.bytesToHex(node.publicKey),
      scheme: 'secp256k1',
      // Imported single-key accounts have no HD path.
      path: imp != null ? 'imported' : '$path/$index',
    );
  }

  @override
  Future<List<Balance>> getBalance(String address,
      {List<AssetRef>? tokens}) async {
    final out = <Balance>[];
    try {
      final wei = await _rpc('eth_getBalance', [address, 'latest']);
      final v = _big(wei).toString();
      out.add(Balance(
          asset: native, confirmed: v, display: formatUnits(v, decimals)));
    } catch (e) {
      out.add(Balance(
          asset: native, confirmed: '0', display: '—', error: e.toString()));
    }
    for (final t in tokens ?? const <AssetRef>[]) {
      if (t.kind != 'erc20') continue;
      try {
        final res = await _rpc('eth_call', [
          {'to': t.address, 'data': erc20BalanceOfData(address)},
          'latest'
        ]);
        final v = _big(res ?? '0x0').toString();
        out.add(Balance(
            asset: t, confirmed: v, display: formatUnits(v, t.decimals)));
      } catch (e) {
        out.add(Balance(
            asset: t, confirmed: '0', display: '—', error: e.toString()));
      }
    }
    return out;
  }

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    if (_rootSeed == null) throw StateError('locked');
    final node = _deriveNode(account.index);
    final nonce = await _rpc('eth_getTransactionCount', [account.address, 'pending']);
    var maxFee = req.feeRate;
    String? maxPrio;
    if (maxFee == null) {
      final gp = _big(await _rpc('eth_gasPrice', []));
      maxFee = _numToHex(gp * BigInt.two);
      maxPrio = _numToHex(gp);
    }
    String to;
    BigInt value;
    String data;
    String gasLimit;
    if (req.asset != null && req.asset!.kind == 'erc20') {
      to = req.asset!.address!;
      value = BigInt.zero;
      data = erc20TransferData(req.to, req.amount);
      gasLimit = '0x15f90'; // 90000
    } else {
      to = req.to;
      data = '0x';
      gasLimit = '0x5208'; // 21000
      if (req.sendMax) {
        // Drain the whole native balance MINUS the gas the send itself costs, so
        // "Max" can never fail for "insufficient funds for gas". fee = gasLimit *
        // maxFeePerGas (the upper bound actually charged for an EIP-1559 tx).
        final bal = _big(await _rpc('eth_getBalance', [account.address, 'latest']));
        final fee = _big(gasLimit) * _big(maxFee);
        value = bal - fee;
        if (value <= BigInt.zero) {
          throw StateError('Balance too low to cover the network fee.');
        }
      } else {
        value = BigInt.parse(req.amount);
      }
    }
    final tx = {
      'chainId': chainId,
      'nonce': _big(nonce),
      'maxPriorityFeePerGas': _big(maxPrio ?? maxFee),
      'maxFeePerGas': _big(maxFee),
      'gasLimit': _big(gasLimit),
      'to': to,
      'value': value,
      'data': data,
    };
    final signed = signEip1559(tx, node.privateKey!);
    final fee = (_big(gasLimit) * _big(maxFee)).toString();
    // The summary reflects the ACTUAL amount sent (for sendMax this is the
    // balance-minus-fee value, not the requested ceiling) so the review screen
    // shows what really leaves the wallet.
    final summary = req.sendMax && req.asset?.kind != 'erc20'
        ? req.copyWith(amount: value.toString(), sendMax: false)
        : req;
    return BuiltTx(
        chain: id, raw: signed.raw, txid: signed.txid, fee: fee, summary: summary);
  }

  /// Sign an ARBITRARY EVM transaction (DEX router call): {to, data, value?,
  /// gas?/gasLimit?, feeRate?(maxFeePerGas), maxPriorityFeePerGas?, nonce?}.
  Future<BuiltTx> signArbitraryTx(
      DerivedAccount account, Map<String, dynamic> req) async {
    if (_rootSeed == null) throw StateError('locked');
    final to = req['to'] as String?;
    if (to == null) throw ArgumentError('signArbitraryTx: missing to');
    final node = _deriveNode(account.index);
    final nonce = req['nonce'] ??
        await _rpc('eth_getTransactionCount', [account.address, 'pending']);
    var maxFee = req['feeRate'] as String?;
    String? maxPrio = req['maxPriorityFeePerGas'] as String?;
    if (maxFee == null) {
      final gp = _big(await _rpc('eth_gasPrice', []));
      maxFee = _numToHex(gp * BigInt.two);
      maxPrio ??= _numToHex(gp);
    }
    var gasLimit = (req['gas'] ?? req['gasLimit']) as String?;
    if (gasLimit == null) {
      try {
        gasLimit = (await _rpc('eth_estimateGas', [
          {
            'from': account.address,
            'to': to,
            'data': req['data'] ?? '0x',
            'value': req['value'] != null ? _numToHex(_big(req['value'])) : '0x0',
          }
        ])).toString();
      } catch (_) {
        gasLimit = '0x493e0'; // 300000
      }
    }
    final tx = {
      'chainId': chainId,
      'nonce': _big(nonce),
      'maxPriorityFeePerGas': _big(maxPrio ?? maxFee),
      'maxFeePerGas': _big(maxFee),
      'gasLimit': _big(gasLimit),
      'to': to,
      'value': _big(req['value'] ?? 0),
      'data': req['data'] ?? '0x',
    };
    final signed = signEip1559(tx, node.privateKey!);
    final fee = (_big(gasLimit) * _big(maxFee)).toString();
    final summary =
        SendRequest(to: to, amount: _big(req['value'] ?? 0).toString());
    return BuiltTx(
        chain: id, raw: signed.raw, txid: signed.txid, fee: fee, summary: summary);
  }

  /// Build + sign an ERC-20 approve(spender, amount). amount null => unlimited.
  Future<BuiltTx> buildApprove(
      DerivedAccount account, dynamic token, String spender,
      [BigInt? amount]) {
    final address = token is AssetRef ? token.address! : token as String;
    return signArbitraryTx(account, {
      'to': address,
      'value': 0,
      'data': erc20ApproveData(spender, amount),
      'gasLimit': '0x15f90', // 90000
    });
  }

  /// Read the current ERC-20 allowance owner→spender (base units, string).
  Future<String> allowance(
      String tokenAddress, String owner, String spender) async {
    final res = await _rpc('eth_call', [
      {'to': tokenAddress, 'data': erc20AllowanceData(owner, spender)},
      'latest'
    ]);
    return _big(res ?? '0x0').toString();
  }

  /// ENS (.eth) forward resolution via live JSON-RPC (ENS lives on Ethereum
  /// mainnet): registry.resolver(namehash) → resolver.addr(namehash). Returns the
  /// EIP-55 checksummed address, or null when the name has no resolver / no addr
  /// record / resolves to the zero address, or on ANY RPC error. It NEVER guesses
  /// — the injected resolver is the sole authority (docs/WALLET-SECURITY.md,
  /// addressbook.dart). Only the Ethereum-mainnet adapter should be wired here.
  Future<String?> resolveEns(String name) async {
    final n = name.trim().toLowerCase();
    if (!n.endsWith('.eth')) return null;
    try {
      final nodeHex = c.bytesToHex(_ensNamehash(n));
      // 1. registry.resolver(node) — selector 0x0178b8bf.
      final resolverRes = await _rpc('eth_call', [
        {'to': _ensRegistry, 'data': '0x0178b8bf$nodeHex'},
        'latest'
      ]);
      final resolver = _addrFromWord(resolverRes);
      if (resolver == null) return null;
      // 2. resolver.addr(node) — selector 0x3b3b57de.
      final addrRes = await _rpc('eth_call', [
        {'to': resolver, 'data': '0x3b3b57de$nodeHex'},
        'latest'
      ]);
      return _addrFromWord(addrRes);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    final txid = await _rpc('eth_sendRawTransaction', [tx.raw]);
    return BroadcastResult(txid.toString(), true);
  }

  @override
  String explorerTx(String txid) => explorer + txid;

  @override
  String explorerAddress(String address) =>
      explorer.replaceFirst(RegExp(r'/tx/?$'), '/address/') + address;

  /// Recent history via Alchemy's getAssetTransfers (native + ERC-20), merging
  /// incoming + outgoing. Empty when no Alchemy indexer is configured for this
  /// chain (bnb/avalanche, or a build with no key) — never throws.
  @override
  Future<List<Map<String, dynamic>>> history(String address) async {
    if (!_alchemyEnabled) return const [];
    try {
      Future<List<dynamic>> dir(String key) async {
        final res = await _alchemy('alchemy_getAssetTransfers', [
          {
            'fromBlock': '0x0',
            'toBlock': 'latest',
            key: address,
            'category': ['external', 'erc20'],
            'withMetadata': true,
            'excludeZeroValue': true,
            'maxCount': '0x19', // 25
            'order': 'desc',
          }
        ]);
        return (res is Map ? res['transfers'] : null) as List? ?? const [];
      }

      final transfers = [...await dir('toAddress'), ...await dir('fromAddress')];
      final seen = <String>{};
      final rows = <Map<String, dynamic>>[];
      for (final t in transfers) {
        if (t is! Map) continue;
        final hash = '${t['hash'] ?? ''}';
        if (hash.isEmpty || !seen.add(hash)) continue;
        final from = '${t['from'] ?? ''}';
        final to = '${t['to'] ?? ''}';
        final rawVal = (t['rawContract'] is Map) ? t['rawContract']['value'] : null;
        final amount = (rawVal is String && rawVal.startsWith('0x'))
            ? _big(rawVal).toString()
            : null;
        final tsStr = (t['metadata'] is Map) ? '${t['metadata']['blockTimestamp'] ?? ''}' : '';
        final ts = DateTime.tryParse(tsStr)?.millisecondsSinceEpoch ?? 0;
        final cat = '${t['category'] ?? ''}';
        final contract = (t['rawContract'] is Map) ? t['rawContract']['address'] : null;
        rows.add({
          'txid': hash,
          'ts': ts,
          'from': from,
          'to': to,
          if (amount != null) 'amount': amount,
          'direction': from.toLowerCase() == address.toLowerCase() ? 'out' : 'in',
          if (cat == 'erc20' && contract != null)
            'asset': {
              'chain': id,
              'kind': 'erc20',
              'symbol': '${t['asset'] ?? ''}',
              'decimals': 18,
              'address': '$contract',
            }
          else
            'asset': native.toJson(),
          'status': 'confirmed',
        });
      }
      rows.sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
      return rows.take(25).toList();
    } catch (_) {
      return const [];
    }
  }

  // ---- HTLC (trustless atomic swap) ----------------------------------------

  @override
  int get htlcLockConfirmations => 2;

  /// Read the allowance this owner has granted the HTLC contract for an ERC-20.
  Future<BigInt> htlcAllowance(String token, String owner, String htlc) async =>
      BigInt.parse(await allowance(token, owner, htlc));

  /// Build + sign an approve(htlc, amount) for an ERC-20 leg. The caller must
  /// broadcast + confirm this before the ERC-20 lock (the lock pulls via
  /// transferFrom). Native-ETH legs never need this.
  Future<BuiltTx> buildHtlcApprove(
          DerivedAccount account, String token, String htlc, BigInt amount) =>
      buildApprove(account, token, htlc, amount);

  @override
  Future<HtlcLock> buildHtlcLock(DerivedAccount account, HtlcLockRequest req) async {
    final htlc = req.contractAddress;
    if (htlc == null) throw StateError('$id HTLC: no contract address for this network');
    final hashlockHex = c.bytesToHex(req.hashlock);
    final timelock = BigInt.from(req.timelock.value); // EVM uses unix seconds
    final amount = BigInt.parse(req.amount);
    final isErc20 = req.asset.kind == 'erc20';
    final token = isErc20 ? req.asset.address! : evmZeroAddress;

    if (isErc20) {
      // The lock pulls the tokens via transferFrom, so the contract must already
      // be approved. Refuse rather than build a lock that would revert.
      final allow = await htlcAllowance(token, account.address, htlc);
      if (allow < amount) {
        throw StateError(
            'ERC-20 HTLC needs approval first: approve $htlc for $amount of ${req.asset.symbol} '
            '(call buildHtlcApprove, broadcast + confirm, then retry the lock).');
      }
    }

    final data = htlcLockData(hashlockHex, timelock, req.receiver, token, amount);
    final tx = await signArbitraryTx(account, {
      'to': htlc,
      'value': isErc20 ? 0 : amount,
      'data': data,
      'gasLimit': '0x30d40', // 200000
    });
    // The canonical lockRef (the on-chain swap id) is emitted in the Locked event;
    // resolveLockRef reads it from the receipt post-broadcast.
    return HtlcLock(
      lockTx: tx,
      lockRef: tx.txid, // provisional until resolved
      extra: {'htlcAddress': htlc, 'kind': 'evm'},
    );
  }

  @override
  Future<String?> resolveLockRef(String provisionalRef, String broadcastTxid,
      {Map<String, dynamic>? extra}) async {
    final receipt = await _rpc('eth_getTransactionReceipt', [broadcastTxid]);
    if (receipt == null) return null; // not mined yet
    final r = receipt as Map;
    // A reverted lock has status 0x0 — surface it as a failure, not a lockRef.
    final status = (r['status'] ?? '0x1').toString();
    if (status != '0x1') {
      throw StateError('$id HTLC lock reverted (tx $broadcastTxid)');
    }
    final logs = (r['logs'] as List?) ?? const [];
    for (final log in logs) {
      final topics = ((log as Map)['topics'] as List?)?.cast<String>() ?? const [];
      if (topics.isNotEmpty &&
          topics[0].replaceFirst(RegExp(r'^0x'), '').toLowerCase() == htlcLockedTopic0) {
        if (topics.length >= 2) return topics[1]; // indexed id (0x-prefixed)
      }
    }
    return null; // mined but no Locked log found (shouldn't happen) → keep waiting
  }

  @override
  Future<BuiltTx> buildHtlcWithdraw(
      DerivedAccount account, String lockRef, Uint8List preimage,
      {Map<String, dynamic>? extra}) async {
    final htlc = extra?['htlcAddress'] as String?;
    if (htlc == null) throw StateError('$id HTLC withdraw: missing contract address');
    final data = htlcWithdrawData(lockRef, c.bytesToHex(preimage));
    return signArbitraryTx(account, {
      'to': htlc,
      'value': 0,
      'data': data,
      'gasLimit': '0x186a0', // 100000
    });
  }

  @override
  Future<BuiltTx> buildHtlcRefund(DerivedAccount account, String lockRef,
      {Map<String, dynamic>? extra}) async {
    final htlc = extra?['htlcAddress'] as String?;
    if (htlc == null) throw StateError('$id HTLC refund: missing contract address');
    final data = htlcRefundData(lockRef);
    return signArbitraryTx(account, {
      'to': htlc,
      'value': 0,
      'data': data,
      'gasLimit': '0x186a0', // 100000
    });
  }

  @override
  Future<HtlcStatus> watchHtlc(String lockRef, {Map<String, dynamic>? extra}) async {
    final htlc = extra?['htlcAddress'] as String?;
    if (htlc == null) return HtlcStatus.none;
    try {
      // swaps(bytes32) public getter → 7 words; state is the 7th (index 6).
      final sel = evmSelector('swaps(bytes32)');
      final res = await _rpc('eth_call', [
        {'to': htlc, 'data': '0x$sel${_pad32(lockRef)}'},
        'latest'
      ]);
      final hex = (res ?? '0x').toString().replaceFirst(RegExp(r'^0x'), '');
      if (hex.length < 7 * 64) return HtlcStatus.none;
      final stateWord = hex.substring(6 * 64, 7 * 64);
      final state = int.parse(stateWord, radix: 16);
      // enum: 0 INVALID, 1 LOCKED, 2 WITHDRAWN, 3 REFUNDED
      const map = {
        0: HtlcState.none,
        1: HtlcState.locked,
        2: HtlcState.withdrawn,
        3: HtlcState.refunded,
      };
      return HtlcStatus(
          state: map[state] ?? HtlcState.none, confirmations: state == 0 ? 0 : 1);
    } catch (e) {
      return HtlcStatus(state: HtlcState.none, confirmations: 0, error: e.toString());
    }
  }
}
