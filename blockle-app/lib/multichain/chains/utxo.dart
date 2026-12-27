// chains/utxo.dart — the UTXO ChainAdapter shared by Bitcoin, Litecoin and
// Dogecoin. One base implementation parameterized by network (address prefixes,
// bech32 HRP, BIP44/84 path, segwit on/off).
//
// • BTC/LTC: BIP84 P2WPKH (native segwit, bech32), BIP143 sighash
// • DOGE:    BIP44 P2PKH (legacy base58), legacy sighash
// • UTXO fetch / fee / broadcast via a configurable Esplora-style endpoint
// • coin selection + change; keys never leave the adapter
//
// NOT post-quantum: ECDSA / secp256k1, exactly like Bitcoin itself.
// Ported from the extension's chains/utxo.js.
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../crypto/address.dart' as addr;
import '../crypto/crypto_core.dart' as c;
import '../crypto/hd.dart' as hd;
import '../crypto/secp256k1.dart' as s;
import 'chain_adapter.dart';
import '../swap/htlc.dart';

class UtxoNetwork {
  const UtxoNetwork({
    required this.id,
    required this.symbol,
    required this.decimals,
    required this.hrp,
    required this.p2pkh,
    required this.p2sh,
    required this.wif,
    required this.segwit,
    required this.path,
    required this.explorer,
    required this.esplora,
    this.forkId = false,
    this.cashaddr,
    this.apiStyle = 'esplora',
    this.pathAlternates = const [],
  });

  final String id;
  final String symbol;
  final int decimals;
  final String? hrp;
  final int p2pkh;
  final int p2sh;
  final int wif;
  final bool segwit;
  final String path;
  final String explorer;
  final String? esplora;

  /// Bitcoin Cash uses BIP143 (segwit-style) preimage + SIGHASH_FORKID (0x41)
  /// while NOT being segwit — this flag selects that dedicated signing branch.
  final bool forkId;

  /// CashAddr prefix (e.g. 'bitcoincash'); when set, receive + display use
  /// CashAddr and `addressToScript` accepts CashAddr destinations.
  final String? cashaddr;

  /// Indexer REST dialect. 'esplora' (Blockstream/mempool.space shape:
  /// /address/{a} → chain_stats, /address/{a}/utxo, POST /tx) is the default.
  /// 'haskoin' (api.haskoin.com shape: /address/{a}/balance → {confirmed},
  /// /address/{a}/unspent → [{txid,index,value}], POST /transactions) is used
  /// for Bitcoin Cash, where no public Esplora/Fulcrum host is reliable.
  final String apiStyle;

  /// Other derivation paths this coin's holders may already be using.
  ///
  /// `path` is only the PREFERRED one. Where a project's own wallet disagrees
  /// with the SLIP-44 registry (RTM) or has no BIP44 path at all (PEP, DINGO),
  /// any single choice strands somebody's seed: the funds stay on-chain at
  /// addresses this wallet would never derive, which to the holder is
  /// indistinguishable from losing them. Account discovery scans these too and
  /// shows the union; `path` decides only where a NEW account starts and where
  /// change goes.
  final List<String> pathAlternates;
}

const Map<String, UtxoNetwork> networks = {
  'bitcoin': UtxoNetwork(
    id: 'bitcoin',
    symbol: 'BTC',
    decimals: 8,
    hrp: 'bc',
    p2pkh: 0x00,
    p2sh: 0x05,
    wif: 0x80,
    segwit: true,
    path: "m/84'/0'/0'/0",
    explorer: 'https://mempool.space/tx/',
    esplora: 'https://blockstream.info/api',
  ),
  'litecoin': UtxoNetwork(
    id: 'litecoin',
    symbol: 'LTC',
    decimals: 8,
    hrp: 'ltc',
    p2pkh: 0x30,
    p2sh: 0x32,
    wif: 0xb0,
    segwit: true,
    path: "m/84'/2'/0'/0",
    explorer: 'https://blockchair.com/litecoin/transaction/',
    esplora: 'https://litecoinspace.org/api',
  ),
  'dogecoin': UtxoNetwork(
    id: 'dogecoin',
    symbol: 'DOGE',
    decimals: 8,
    hrp: null,
    p2pkh: 0x1e,
    p2sh: 0x16,
    wif: 0x9e,
    segwit: false,
    path: "m/44'/3'/0'/0",
    explorer: 'https://blockchair.com/dogecoin/transaction/',
    esplora: null,
  ),
  /*
   * THE BLOCKLE-LISTED SMALL PoW COINS.
   *
   * Every byte below was verified TWICE: an address minted by that coin's own
   * daemon (base58-decoded, checksum checked) and then cross-checked against
   * the project's chainparams.cpp. Both agreed in every case. Full provenance,
   * including the derivation-path evidence, is in
   * deploy/exchange/nodes/address-params.json — read it before changing a
   * number here.
   *
   * `path` IS THE WEAKEST LINK, not the bytes. A coin type that does not match
   * what the holder's existing wallet used shows them an empty wallet with
   * their funds still on-chain. Checking each project rather than trusting the
   * SLIP-44 registry found a direct conflict on RTM (its own wallet derives
   * under 200; the registry says 10226) and two coins whose wallets are not
   * BIP44 at all. `path` here is the PREFERRED one; `pathAlternates` carries
   * the others, and discovery must scan all of them — see UtxoNetwork.
   *
   * Meowcoin is deliberately absent: its daemon was mid initial-block-download
   * and could not mint an address to verify against. It is held in the
   * exchange account only until that is done.
   */
  'raptoreum': UtxoNetwork(
    id: 'raptoreum',
    symbol: 'RTM',
    decimals: 8,
    hrp: null,
    p2pkh: 0x3c,
    p2sh: 0x10,
    wif: 0x80,
    segwit: false,
    // Raptoreum Core's own nExtCoinType. The SLIP-44 registration (10226)
    // disagrees, so both are scanned.
    path: "m/44'/200'/0'/0",
    pathAlternates: ["m/44'/10226'/0'/0"],
    explorer: 'https://explorer.raptoreum.com/tx/',
    esplora: 'https://coin.blockle.org/rtm',
  ),
  'pepecoin': UtxoNetwork(
    id: 'pepecoin',
    symbol: 'PEP',
    decimals: 8,
    hrp: null,
    p2pkh: 0x38,
    p2sh: 0x16,
    wif: 0x9e,
    segwit: false,
    // Pepecoin Core is not a BIP44 wallet, so there is no official path. 3434
    // is its SLIP-44 registration; coin type 3 is included because it kept
    // Dogecoin's extended-key bytes and a Doge-lineage wallet may use it.
    path: "m/44'/3434'/0'/0",
    pathAlternates: ["m/44'/3'/0'/0"],
    explorer: 'https://pepeblocks.com/tx/',
    esplora: 'https://coin.blockle.org/pep',
  ),
  'neoxa': UtxoNetwork(
    id: 'neoxa',
    symbol: 'NEOX',
    decimals: 8,
    hrp: null,
    p2pkh: 0x26,
    p2sh: 0x7a,
    wif: 0x70,
    segwit: false,
    // The cleanest of the set: stated in chainparams.cpp AND in a comment
    // there, and unregistered in SLIP-44 so nothing competes.
    path: "m/44'/1668'/0'/0",
    explorer: 'https://explorer.neoxa.net/tx/',
    esplora: 'https://coin.blockle.org/neox',
  ),
  'dingocoin': UtxoNetwork(
    id: 'dingocoin',
    symbol: 'DINGO',
    decimals: 8,
    hrp: null,
    // IDENTICAL TO DOGECOIN'S, because it is a Dogecoin fork that kept them.
    // That also means a DOGE address passes Dingocoin's validation: these two
    // must never be treated as interchangeable, or someone sends DOGE to a
    // Dingo address and it is gone.
    p2pkh: 0x1e,
    p2sh: 0x16,
    wif: 0x9e,
    segwit: false,
    // No nExtCoinType and no SLIP-44 entry, so there is NO authoritative path.
    // Dogecoin's 3 is preferred on lineage; this is the weakest path evidence
    // in the set and is why discovery scans alternates.
    path: "m/44'/3'/0'/0",
    pathAlternates: ["m/44'/1'/0'/0"],
    explorer: 'https://explorer.dingocoin.org/tx/',
    esplora: 'https://coin.blockle.org/dingo',
  ),
  'meowcoin': UtxoNetwork(
    id: 'meowcoin',
    symbol: 'MEWC',
    decimals: 8,
    // Its source sets bech32_hrp = "mewc", but segwit activation is not
    // implied by an hrp being present and its daemon has never been free
    // enough to mint one to check. Legacy P2PKH is valid on this chain either
    // way, so that is what is used until a bech32 address can be verified.
    hrp: null,
    p2pkh: 0x32,
    p2sh: 0x7a,
    wif: 0x70,
    segwit: false,
    // nExtCoinType = 1669 in its own chainparams, AND 1669 in SLIP-44 — the
    // only coin of this set where the project and the registry agree, so
    // there is nothing to scan as an alternate.
    path: "m/44'/1669'/0'/0",
    explorer: 'https://explorer.mewccrypto.com/tx/',
    esplora: 'https://coin.blockle.org/mewc',
  ),
  'perbug': UtxoNetwork(
    id: 'perbug',
    symbol: 'PERBUG',
    decimals: 8,
    // OURS, and the only segwit chain here: its node issues bech32 pb1q...
    hrp: 'pb',
    p2pkh: 0x37,
    p2sh: 0x3f,
    wif: 0xb7,
    segwit: true,
    // Asked of its own node with listdescriptors, which reported 44h/0h/0h,
    // 49h/0h/0h, 84h/0h/0h and 86h/0h/0h — coin type 0, Bitcoin's, because it
    // is an unpatched Bitcoin Core fork.
    path: "m/84'/0'/0'/0",
    pathAlternates: ["m/44'/0'/0'/0", "m/49'/0'/0'/0"],
    explorer: 'https://explorer.perbug.com/tx/',
    esplora: 'https://coin.blockle.org/perbug',
  ),
  // Bitcoin Cash — BIP44 P2PKH (coin type 145), CashAddr display, BIP143+FORKID
  // sighash (0x41). NOT segwit; `forkId` selects the BCH signing branch.
  'bitcoincash': UtxoNetwork(
    id: 'bitcoincash',
    symbol: 'BCH',
    decimals: 8,
    hrp: null,
    p2pkh: 0x00,
    p2sh: 0x05,
    wif: 0x80,
    segwit: false,
    forkId: true,
    cashaddr: 'bitcoincash',
    path: "m/44'/145'/0'/0",
    explorer: 'https://blockchair.com/bitcoin-cash/transaction/',
    // Haskoin REST — the public BCH Esplora/Fulcrum hosts are all dead or
    // bot-walled; Haskoin is the reliable community indexer. See `apiStyle`.
    esplora: 'https://api.haskoin.com/bch',
    apiStyle: 'haskoin',
  ),
};

// ---- little-endian + varint helpers ----------------------------------------
Uint8List u32le(int n) {
  final b = Uint8List(4);
  ByteData.view(b.buffer).setUint32(0, n & 0xffffffff, Endian.little);
  return b;
}

Uint8List u64le(dynamic v) {
  var x = v is BigInt ? v : BigInt.parse(v.toString());
  final b = Uint8List(8);
  for (var i = 0; i < 8; i++) {
    b[i] = (x & BigInt.from(0xff)).toInt();
    x >>= 8;
  }
  return b;
}

Uint8List varint(int n) {
  if (n < 0xfd) return Uint8List.fromList([n]);
  if (n <= 0xffff) {
    return c.concatBytes([
      Uint8List.fromList([0xfd]),
      u32le(n).sublist(0, 2),
    ]);
  }
  if (n <= 0xffffffff) {
    return c.concatBytes([
      Uint8List.fromList([0xfe]),
      u32le(n),
    ]);
  }
  return c.concatBytes([
    Uint8List.fromList([0xff]),
    u64le(BigInt.from(n)),
  ]);
}

Uint8List pushData(List<int> data) {
  final d = c.toBytes(data);
  if (d.length < 0x4c) {
    return c.concatBytes([
      Uint8List.fromList([d.length]),
      d,
    ]);
  }
  if (d.length <= 0xff) {
    return c.concatBytes([
      Uint8List.fromList([0x4c, d.length]),
      d,
    ]);
  }
  return c.concatBytes([
    Uint8List.fromList([0x4d]),
    u32le(d.length).sublist(0, 2),
    d,
  ]);
}

Uint8List _revHex(String txidHex) =>
    Uint8List.fromList(c.hexToBytes(txidHex).reversed.toList());

// ---- HTLC (BIP-199-style hash-timelock) — pure, golden-testable ------------
//
//   OP_IF   OP_SHA256 <H> OP_EQUALVERIFY <receiverPub> OP_CHECKSIG
//   OP_ELSE <locktime> OP_CHECKLOCKTIMEVERIFY OP_DROP <refundPub> OP_CHECKSIG
//   OP_ENDIF
//
// Deliberately OP_SHA256 (NOT OP_HASH160) so the hashlock is the canonical
// sha256(preimage) every other chain's leg uses (see exchange relay legHints).
// Spend (receiver): witness [sig, preimage, 0x01, script]. Refund: witness
// [sig, <empty>, script] with nLockTime >= locktime and sequence < 0xffffffff.

/// Minimal CScriptNum encoding of a non-negative integer (little-endian, with a
/// trailing 0x00 when the high bit is set so it stays positive). Used for the
/// CLTV locktime push.
Uint8List encodeScriptNum(int n) {
  if (n <= 0) return Uint8List(0);
  final out = <int>[];
  var v = n;
  while (v > 0) {
    out.add(v & 0xff);
    v >>= 8;
  }
  if ((out.last & 0x80) != 0) out.add(0x00);
  return Uint8List.fromList(out);
}

/// Build the HTLC witness/redeem script.
Uint8List htlcWitnessScript({
  required Uint8List hash, // 32-byte sha256(preimage)
  required Uint8List receiverPub, // 33-byte compressed secp256k1
  required Uint8List refundPub,
  required int locktime, // unix seconds (or height for height-locked chains)
}) {
  return c.concatBytes([
    Uint8List.fromList([0x63, 0xa8]), // OP_IF OP_SHA256
    pushData(hash),
    Uint8List.fromList([0x88]), // OP_EQUALVERIFY
    pushData(receiverPub),
    Uint8List.fromList([0xac, 0x67]), // OP_CHECKSIG OP_ELSE
    pushData(encodeScriptNum(locktime)),
    Uint8List.fromList([0xb1, 0x75]), // OP_CHECKLOCKTIMEVERIFY OP_DROP
    pushData(refundPub),
    Uint8List.fromList([0xac, 0x68]), // OP_CHECKSIG OP_ENDIF
  ]);
}

/// The HTLC deposit address for a script: P2WSH (bech32) on segwit chains, else
/// P2SH (base58check). This is the lockRef the swap counterparty pays into.
String htlcAddress(Uint8List script, UtxoNetwork net) {
  if (net.segwit && net.hrp != null) {
    return addr.segwitEncode(net.hrp!, 0, c.sha256(script));
  }
  return c.base58checkEncode(c.concatBytes([
    Uint8List.fromList([net.p2sh]),
    c.hash160(script),
  ]));
}

// scriptPubKey builders
Uint8List p2wpkhScript(List<int> h160) => c.concatBytes([
      Uint8List.fromList([0x00, 0x14]),
      c.toBytes(h160),
    ]);

Uint8List p2pkhScript(List<int> h160) => c.concatBytes([
      Uint8List.fromList([0x76, 0xa9, 0x14]),
      c.toBytes(h160),
      Uint8List.fromList([0x88, 0xac]),
    ]);

/// Address -> scriptPubKey (for building outputs to arbitrary recipients).
Uint8List addressToScript(String address, UtxoNetwork net) {
  // CashAddr (BCH): accept both 'bitcoincash:q...' and bare 'q...'. Legacy
  // base58 destinations still fall through to the base58 branch below.
  if (net.cashaddr != null &&
      (address.startsWith('${net.cashaddr}:') || addr.looksLikeCashAddr(address))) {
    final dec = addr.cashAddrDecode(address, net.cashaddr!);
    if (dec.type == 0) return p2pkhScript(dec.hash);
    if (dec.type == 1) {
      return c.concatBytes([
        Uint8List.fromList([0xa9, 0x14]),
        dec.hash,
        Uint8List.fromList([0x87]),
      ]); // P2SH
    }
    throw const FormatException('unsupported cashaddr type');
  }
  if (net.segwit &&
      net.hrp != null &&
      address.toLowerCase().startsWith('${net.hrp}1')) {
    final dec = addr.segwitDecode(net.hrp!, address);
    if (dec.version == 0 && dec.program.length == 20) {
      return p2wpkhScript(dec.program);
    }
    if (dec.version == 0 && dec.program.length == 32) {
      return c.concatBytes([
        Uint8List.fromList([0x00, 0x20]),
        dec.program,
      ]); // P2WSH
    }
    throw const FormatException('unsupported segwit output');
  }
  final dec = c.base58checkDecode(address);
  final ver = dec[0];
  final h160 = dec.sublist(1);
  if (ver == net.p2pkh) return p2pkhScript(h160);
  if (ver == net.p2sh) {
    return c.concatBytes([
      Uint8List.fromList([0xa9, 0x14]),
      h160,
      Uint8List.fromList([0x87]),
    ]); // P2SH
  }
  throw FormatException('unknown address version for ${net.id}');
}

class UtxoInput {
  UtxoInput(this.txid, this.vout, this.sequence, [this.value]);
  final String txid;
  final int vout;
  final int sequence;
  final BigInt? value;
}

class UtxoOutput {
  UtxoOutput(this.script, this.value);
  final Uint8List script;
  final BigInt value;
}

// ---- BIP143 (segwit) sighash for a P2WPKH input ----------------------------
Uint8List sighashSegwit(
    int version,
    List<UtxoInput> inputs,
    List<UtxoOutput> outputs,
    int index,
    List<int> scriptCode,
    BigInt amount,
    int sequence,
    int locktime,
    int hashType) {
  final prevouts =
      c.concatBytes([for (final i in inputs) c.concatBytes([_revHex(i.txid), u32le(i.vout)])]);
  final sequences = c.concatBytes([for (final i in inputs) u32le(i.sequence)]);
  final outs = c.concatBytes([
    for (final o in outputs)
      c.concatBytes([u64le(o.value), varint(o.script.length), o.script])
  ]);
  final hashPrevouts = c.hash256(prevouts);
  final hashSequence = c.hash256(sequences);
  final hashOutputs = c.hash256(outs);
  final thisIn = inputs[index];
  final preimage = c.concatBytes([
    u32le(version),
    hashPrevouts,
    hashSequence,
    _revHex(thisIn.txid),
    u32le(thisIn.vout),
    varint(scriptCode.length),
    scriptCode,
    u64le(amount),
    u32le(sequence),
    hashOutputs,
    u32le(locktime),
    u32le(hashType),
  ]);
  return c.hash256(preimage);
}

// ---- legacy sighash for a P2PKH input --------------------------------------
Uint8List sighashLegacy(int version, List<UtxoInput> inputs,
    List<UtxoOutput> outputs, int index, List<int> subScript, int locktime, int hashType) {
  final parts = <List<int>>[u32le(version), varint(inputs.length)];
  for (var i = 0; i < inputs.length; i++) {
    final inp = inputs[i];
    parts.add(_revHex(inp.txid));
    parts.add(u32le(inp.vout));
    if (i == index) {
      parts.add(varint(subScript.length));
      parts.add(c.toBytes(subScript));
    } else {
      parts.add(varint(0));
    }
    parts.add(u32le(inp.sequence));
  }
  parts.add(varint(outputs.length));
  for (final o in outputs) {
    parts.add(u64le(o.value));
    parts.add(varint(o.script.length));
    parts.add(o.script);
  }
  parts.add(u32le(locktime));
  parts.add(u32le(hashType));
  return c.hash256(c.concatBytes(parts));
}

class SignedUtxoInput {
  SignedUtxoInput(this.txid, this.vout, this.sequence, this.scriptSig, this.witness,
      this.sighash, this.sig);
  final String txid;
  final int vout;
  final int sequence;
  final Uint8List scriptSig;
  final List<Uint8List>? witness;
  final Uint8List sighash;
  final s.EcdsaSignature sig;
}

// ---- full tx serializer ----------------------------------------------------
Uint8List serializeTx(int version, List<SignedUtxoInput> signedInputs,
    List<UtxoOutput> outputs, int locktime, bool hasWitness) {
  final parts = <List<int>>[u32le(version)];
  if (hasWitness) parts.add(Uint8List.fromList([0x00, 0x01]));
  parts.add(varint(signedInputs.length));
  for (final inp in signedInputs) {
    parts.add(_revHex(inp.txid));
    parts.add(u32le(inp.vout));
    final ss = inp.scriptSig;
    parts.add(varint(ss.length));
    parts.add(ss);
    parts.add(u32le(inp.sequence));
  }
  parts.add(varint(outputs.length));
  for (final o in outputs) {
    parts.add(u64le(o.value));
    parts.add(varint(o.script.length));
    parts.add(o.script);
  }
  if (hasWitness) {
    for (final inp in signedInputs) {
      final w = inp.witness ?? const <Uint8List>[];
      parts.add(varint(w.length));
      for (final item in w) {
        parts.add(varint(item.length));
        parts.add(item);
      }
    }
  }
  parts.add(u32le(locktime));
  return c.concatBytes(parts);
}

String txidOf(int version, List<SignedUtxoInput> signedInputs,
    List<UtxoOutput> outputs, int locktime) {
  final nonWit = serializeTx(version, signedInputs, outputs, locktime, false);
  return c.bytesToHex(c.hash256(nonWit).reversed.toList());
}

// ---- per-chain minimum-relay fee floor -------------------------------------
//
// The fee is otherwise `vbytes * feeRate` with a default feeRate of 10 base
// units/vByte — fine for Bitcoin-class chains (min relay ~1 sat/vB) but FAR
// below the min-relay / dust-relay policy of the Dogecoin family, whose nodes
// reject such a transaction outright ("min relay fee not met") so the send
// never propagates. This floor clamps the computed fee UP to a safe per-chain
// minimum total fee (in the coin's base units) so a standard send is always
// relayable. Values (conservative — clears min-relay for any standard-size tx,
// i.e. up to ~10 kB — not tuned for mining priority):
//
//  • Dogecoin — Dogecoin Core (post-1.14.5): min relay 0.001 DOGE/kB,
//    recommended 0.01 DOGE/kB. 0.01 DOGE (1,000,000 koinu) is the de-facto
//    network minimum and clears min-relay for any standard tx.
//  • Dingocoin / Pepecoin — Dogecoin forks that kept its fee schedule → same.
//  • Raptoreum (Dash-derived) / Neoxa, Meowcoin (Ravencoin-derived) — min relay
//    unverified but non-trivial; a conservative 0.001-coin floor stays safely
//    above a Bitcoin-class min relay without overpaying.
//  • Perbug / Bitcoin / Litecoin / BCH — Bitcoin-class (min relay ~1 sat/vB);
//    the 10-unit/vByte default already clears it, so the small floor only guards
//    a pathologically low feeRate override.
const Map<String, int> minRelayFeeFloor = {
  'dogecoin': 1000000, // 0.01 DOGE
  'dingocoin': 1000000, // 0.01 DINGO (Dogecoin fork)
  'pepecoin': 1000000, // 0.01 PEP (Dogecoin lineage)
  'raptoreum': 100000, // 0.001 RTM
  'neoxa': 100000, // 0.001 NEOX
  'meowcoin': 100000, // 0.001 MEWC
  'perbug': 1000, // Bitcoin-class
  'bitcoin': 1000, // Bitcoin-class
  'litecoin': 1000, // Litecoin (Bitcoin-class min relay)
  'bitcoincash': 1000, // Bitcoin-class
};

/// The minimum total fee (base units) a relayable [net] tx must pay.
BigInt feeFloorFor(UtxoNetwork net) =>
    BigInt.from(minRelayFeeFloor[net.id] ?? 0);

/// Clamp a feeRate-derived [fee] UP to [net]'s min-relay floor.
BigInt clampFeeToFloor(BigInt fee, UtxoNetwork net) {
  final floor = feeFloorFor(net);
  return fee < floor ? floor : fee;
}

// ---- coin selection (accumulative) -----------------------------------------
class CoinSelection {
  CoinSelection(this.chosen, this.fee, this.sum);
  final List<Map<String, dynamic>> chosen;
  final BigInt fee;
  final BigInt sum;
}

CoinSelection selectCoins(List<Map<String, dynamic>> utxos, BigInt target,
    double feeRate, UtxoNetwork net) {
  final sorted = utxos.toList()
    ..sort((a, b) => BigInt.parse(b['value'].toString())
        .compareTo(BigInt.parse(a['value'].toString())));
  final chosen = <Map<String, dynamic>>[];
  var sum = BigInt.zero;
  final inVbytes = net.segwit ? 68 : 148;
  const base = 10 + 34;
  for (final u in sorted) {
    chosen.add(u);
    sum += BigInt.parse(u['value'].toString());
    final vbytes = base + chosen.length * inVbytes + 34;
    // Clamp UP to the chain's min-relay floor so selection covers the fee that
    // will actually be paid (a Dogecoin-family tx at the default feeRate is
    // otherwise below min relay and rejected).
    final fee = clampFeeToFloor(BigInt.from((vbytes * feeRate).ceil()), net);
    if (sum >= target + fee) return CoinSelection(chosen, fee, sum);
  }
  final vbytes = base + chosen.length * inVbytes;
  final fee = clampFeeToFloor(BigInt.from((vbytes * feeRate).ceil()), net);
  if (sum >= target + fee) return CoinSelection(chosen, fee, sum);
  throw StateError('insufficient funds');
}

/// A fully built + signed UTXO transaction, with per-input sighashes + sigs
/// exposed for verification/tests.
class BuiltUtxoTx {
  BuiltUtxoTx(this.raw, this.txid, this.fee, this.change, this.signedInputs,
      {BigInt? amount})
      : amount = amount ?? BigInt.zero;
  final String raw;
  final String txid;
  final String fee;
  final String change;
  final List<SignedUtxoInput> signedInputs;
  /// The recipient output amount actually sent (for a drain = inputs − fee).
  final BigInt amount;

  List<String> get sighashes =>
      signedInputs.map((s2) => c.bytesToHex(s2.sighash)).toList();
}

/// Build + sign a full send. `node` carries the private + public key; `req`
/// provides {to, amount, feeRate, utxos:[{txid,vout,value}]}.
BuiltUtxoTx buildAndSign(UtxoNetwork net, hd.HdNode node, String fromAddress,
    Map<String, dynamic> req) {
  const sighashAll = 0x01;
  final pub = node.publicKey;
  final ownH160 = c.hash160(pub);
  final feeRate = (req['feeRate'] ?? 10) is num
      ? (req['feeRate'] ?? 10).toDouble()
      : double.parse(req['feeRate'].toString());
  final utxos = (req['utxos'] as List).cast<Map<String, dynamic>>();
  final BigInt amount;
  final List<Map<String, dynamic>> chosen;
  final BigInt feeAmt;
  final BigInt change;
  if (req['sendMax'] == true) {
    // DRAIN: spend EVERY input into a SINGLE recipient output (no change), so the
    // amount is total inputs minus the fee for that exact shape — "Max" leaves
    // exactly enough to pay the network fee and never over-/under-spends.
    chosen = utxos;
    final inSum = chosen.fold<BigInt>(
        BigInt.zero, (a, u) => a + BigInt.parse(u['value'].toString()));
    final inVbytes = net.segwit ? 68 : 148;
    final vbytes = 10 + 34 + chosen.length * inVbytes; // overhead + 1 output + inputs
    // Same min-relay floor as a normal send — a Dogecoin-family drain at the
    // default feeRate is otherwise below min relay and rejected.
    feeAmt = clampFeeToFloor(BigInt.from((vbytes * feeRate).ceil()), net);
    amount = inSum - feeAmt;
    if (amount <= BigInt.zero) {
      throw StateError('Balance too low to cover the network fee.');
    }
    change = BigInt.zero;
  } else {
    amount = BigInt.parse(req['amount'].toString());
    final sel = selectCoins(utxos, amount, feeRate, net);
    chosen = sel.chosen;
    feeAmt = sel.fee;
    final inSum = chosen.fold<BigInt>(
        BigInt.zero, (a, u) => a + BigInt.parse(u['value'].toString()));
    change = inSum - amount - feeAmt;
  }

  final outputs = <UtxoOutput>[
    UtxoOutput(addressToScript(req['to'] as String, net), amount),
  ];
  if (change > BigInt.from(546)) {
    outputs.add(UtxoOutput(addressToScript(fromAddress, net), change));
  }

  final inputs = chosen
      .map((u) => UtxoInput(u['txid'] as String, u['vout'] as int, 0xffffffff,
          BigInt.parse(u['value'].toString())))
      .toList();
  const version = 1, locktime = 0;
  final signedInputs = <SignedUtxoInput>[];

  if (net.forkId) {
    // Bitcoin Cash: BIP143 preimage (like segwit) but hashType = SIGHASH_ALL |
    // SIGHASH_FORKID = 0x41 (forkID 0 folds into the 4-byte nHashType word), a
    // P2PKH-style scriptSig, NO witness and NO segwit marker on serialize.
    const forkIdAll = 0x41;
    final scriptCode = p2pkhScript(ownH160);
    for (var i = 0; i < chosen.length; i++) {
      final u = chosen[i];
      final sh = sighashSegwit(version, inputs, outputs, i, scriptCode,
          BigInt.parse(u['value'].toString()), 0xffffffff, locktime, forkIdAll);
      final sig = s.sign(sh, node.privateKey!);
      final sigPlusType = c.concatBytes([
        sig.der,
        Uint8List.fromList([forkIdAll]),
      ]);
      final scriptSig = c.concatBytes([pushData(sigPlusType), pushData(pub)]);
      signedInputs.add(SignedUtxoInput(u['txid'] as String, u['vout'] as int,
          0xffffffff, scriptSig, null, sh, sig));
    }
  } else if (net.segwit) {
    final scriptCode = p2pkhScript(ownH160); // BIP143 scriptCode for P2WPKH
    for (var i = 0; i < chosen.length; i++) {
      final u = chosen[i];
      final sh = sighashSegwit(version, inputs, outputs, i, scriptCode,
          BigInt.parse(u['value'].toString()), 0xffffffff, locktime, sighashAll);
      final sig = s.sign(sh, node.privateKey!);
      final sigPlusType = c.concatBytes([
        sig.der,
        Uint8List.fromList([sighashAll]),
      ]);
      signedInputs.add(SignedUtxoInput(u['txid'] as String, u['vout'] as int,
          0xffffffff, Uint8List(0), [sigPlusType, pub], sh, sig));
    }
  } else {
    final subScript = p2pkhScript(ownH160);
    for (var i = 0; i < chosen.length; i++) {
      final u = chosen[i];
      final sh = sighashLegacy(
          version, inputs, outputs, i, subScript, locktime, sighashAll);
      final sig = s.sign(sh, node.privateKey!);
      final sigPlusType = c.concatBytes([
        sig.der,
        Uint8List.fromList([sighashAll]),
      ]);
      final scriptSig = c.concatBytes([pushData(sigPlusType), pushData(pub)]);
      signedInputs.add(SignedUtxoInput(u['txid'] as String, u['vout'] as int,
          0xffffffff, scriptSig, null, sh, sig));
    }
  }
  final rawBytes = serializeTx(version, signedInputs, outputs, locktime, net.segwit);
  final txid = txidOf(version, signedInputs, outputs, locktime);
  return BuiltUtxoTx(c.bytesToHex(rawBytes), txid, feeAmt.toString(),
      change.toString(), signedInputs, amount: amount);
}

String _fmt(String baseStr, int decimals) {
  final s2 = BigInt.parse(baseStr).toString().padLeft(decimals + 1, '0');
  final i = s2.substring(0, s2.length - decimals);
  final f = s2.substring(s2.length - decimals).replaceFirst(RegExp(r'0+$'), '');
  return f.isNotEmpty ? '$i.$f' : i;
}

class UtxoAdapter extends ChainAdapter with HtlcCapable implements TxHistorySource {
  UtxoAdapter(dynamic netOrId, {String? esplora, HttpGetFn? httpGet, HttpPostFn? httpPost})
      : net = netOrId is String ? networks[netOrId]! : netOrId as UtxoNetwork,
        _esploraOverride = esplora,
        _httpGet = httpGet,
        _httpPost = httpPost {
    native =
        AssetRef(chain: net.id, kind: 'native', symbol: net.symbol, decimals: net.decimals);
  }

  final UtxoNetwork net;
  final String? _esploraOverride;
  final HttpGetFn? _httpGet;
  final HttpPostFn? _httpPost;

  @override
  ChainId get id => net.id;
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

  String get _base {
    final b = _esploraOverride ?? net.esplora;
    if (b == null) throw StateError('${net.id}: no endpoint configured');
    return b;
  }

  Future<String> _apiGet(String path) async {
    if (_httpGet != null) return _httpGet(path);
    final r = await http.get(Uri.parse(_base + path));
    if (r.statusCode >= 400) throw StateError('${net.id} api ${r.statusCode}');
    return r.body;
  }

  Future<String> _apiPost(String path, String body) async {
    if (_httpPost != null) return _httpPost(path, body);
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

  String _addressOf(hd.HdNode node) => net.cashaddr != null
      ? addr.cashAddrP2pkh(node.publicKey, net.cashaddr!)
      : net.segwit
          ? addr.p2wpkh(node.publicKey, net.hrp!)
          : addr.p2pkh(node.publicKey, net.p2pkh);

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final imp = root.importedSecp ?? _impSecp;
    final seed = root.seed ?? _rootSeed;
    if (imp == null && seed == null) throw StateError('no root seed');
    final node =
        imp != null ? hd.nodeFromPrivateKey(imp) : hd.derivePath(seed, '${net.path}/$index');
    return DerivedAccount(
      chain: net.id,
      index: index,
      address: _addressOf(node),
      publicKey: c.bytesToHex(node.publicKey),
      scheme: 'secp256k1',
      path: imp != null ? 'imported' : '${net.path}/$index',
    );
  }

  bool get _haskoin => net.apiStyle == 'haskoin';

  /// Esplora/Fulcrum REST rejects the 'bitcoincash:' scheme prefix (400/404), so
  /// CashAddr chains are queried with the BARE address there. Haskoin is the
  /// opposite — it REQUIRES the full 'bitcoincash:…' CashAddr. Non-cashaddr
  /// chains pass through unchanged.
  String _apiAddr(String address) {
    if (net.cashaddr == null) return address;
    if (_haskoin) {
      return address.contains(':') ? address : '${net.cashaddr}:$address';
    }
    return address.contains(':') ? address.split(':').last : address;
  }

  /// An indexer "not found" for an address it has never seen means an UNFUNDED
  /// account (zero balance), not a failure — distinguish it from real outages.
  static bool _isNotFound(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('404') || s.contains('not found') || s.contains('no such');
  }

  @override
  Future<List<Balance>> getBalance(String address,
      {List<AssetRef>? tokens}) async {
    try {
      final String confirmed;
      if (_haskoin) {
        // Haskoin: /address/{a}/balance → {confirmed,unconfirmed,…} in satoshis.
        final j = jsonDecode(await _apiGet('/address/${_apiAddr(address)}/balance'))
            as Map<String, dynamic>;
        confirmed = BigInt.parse((j['confirmed'] ?? 0).toString()).toString();
      } else {
        final j = jsonDecode(await _apiGet('/address/${_apiAddr(address)}'))
            as Map<String, dynamic>;
        final cs = (j['chain_stats'] ?? {}) as Map<String, dynamic>;
        confirmed = (BigInt.parse((cs['funded_txo_sum'] ?? 0).toString()) -
                BigInt.parse((cs['spent_txo_sum'] ?? 0).toString()))
            .toString();
      }
      return [
        Balance(
            asset: native,
            confirmed: confirmed,
            spendable: confirmed,
            display: _fmt(confirmed, net.decimals)),
      ];
    } catch (e) {
      // Unfunded (never-seen) address -> zero balance, not "unavailable".
      if (_isNotFound(e)) {
        return [
          Balance(
              asset: native,
              confirmed: '0',
              spendable: '0',
              display: _fmt('0', net.decimals)),
        ];
      }
      return [
        Balance(
            asset: native, confirmed: '0', display: '—', error: e.toString()),
      ];
    }
  }

  /// Bitcoin/Litecoin/Dogecoin have no native token model — nothing to detect.
  @override
  Future<List<Balance>> discoverTokens(String address) async => const [];

  Future<List<Map<String, dynamic>>> utxos(String address) async {
    // Haskoin: /address/{a}/unspent → [{txid,index,value,…}] (vout == `index`).
    // Esplora: /address/{a}/utxo    → [{txid,vout,value,…}].
    final path = _haskoin
        ? '/address/${_apiAddr(address)}/unspent'
        : '/address/${_apiAddr(address)}/utxo';
    final j = jsonDecode(await _apiGet(path)) as List;
    return j
        .map((u) => {
              'txid': u['txid'],
              'vout': _haskoin ? u['index'] : u['vout'],
              'value': u['value'].toString(),
            })
        .toList();
  }

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    if (_rootSeed == null && _impSecp == null) throw StateError('locked');
    final node = _nodeFor(account.index);
    final from = account.address;
    final us = req.utxos ?? await utxos(from);
    final built = buildAndSign(net, node, from, {
      'to': req.to,
      'amount': req.amount,
      if (req.feeRate != null) 'feeRate': req.feeRate,
      'utxos': us,
      if (req.sendMax) 'sendMax': true,
    });
    // For a drain the actual sent amount = inputs − fee; reflect it in the
    // summary so the review screen shows what really leaves the wallet.
    final summary = req.sendMax
        ? req.copyWith(amount: built.amount.toString(), sendMax: false)
        : req;
    return BuiltTx(
        chain: net.id, raw: built.raw, txid: built.txid, fee: built.fee, summary: summary);
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    if (_haskoin) {
      // Haskoin: POST /transactions with raw hex → {"txid":"…"}.
      final body = await _apiPost('/transactions', tx.raw);
      String txid = tx.txid;
      try {
        final d = jsonDecode(body);
        if (d is Map && d['txid'] != null) txid = d['txid'].toString();
      } catch (_) {/* non-JSON: fall back to the locally-computed txid */}
      return BroadcastResult(txid, true);
    }
    final txid = (await _apiPost('/tx', tx.raw)).trim();
    return BroadcastResult(txid, true);
  }

  @override
  String explorerTx(String txid) => net.explorer + txid;

  @override
  String explorerAddress(String address) {
    // net.explorer is a `.../tx/` (or `/transaction/`) base — swap to the address
    // page on the same explorer host.
    final base =
        net.explorer.replaceFirst(RegExp(r'/(tx|transaction)/?$'), '/address/');
    return '$base${_apiAddr(address)}';
  }

  @override
  Future<List<Map<String, dynamic>>> history(String address) async {
    // Esplora (Blockstream/mempool/coin.blockle.org) and Haskoin (BCH) only.
    if (net.esplora == null) return const [];
    try {
      final addr = _apiAddr(address);
      final isHaskoin = net.apiStyle == 'haskoin';
      final raw = isHaskoin
          ? await _apiGet('/address/$addr/transactions/full?limit=25')
          : await _apiGet('/address/$addr/txs');
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final rows = <Map<String, dynamic>>[];
      for (final tx in list.take(25)) {
        if (tx is! Map) continue;
        final txid = '${tx['txid'] ?? tx['hash'] ?? ''}';
        if (txid.isEmpty) continue;
        // Timestamp (ms). Esplora: status.block_time (s). Haskoin: time (s).
        num tsec = 0;
        final st = tx['status'];
        if (st is Map && st['block_time'] is num) tsec = st['block_time'] as num;
        if (tsec == 0 && tx['time'] is num) tsec = tx['time'] as num;
        final own = {address, addr};
        final outs = <Map<String, dynamic>>[];
        var ownOut = BigInt.zero;
        String? counterparty;
        for (final o in (tx['vout'] as List? ?? tx['outputs'] as List? ?? const [])) {
          if (o is! Map) continue;
          final a = o['scriptpubkey_address'] ?? o['address'];
          final v = BigInt.tryParse('${o['value'] ?? 0}') ?? BigInt.zero;
          if (a != null) outs.add({'address': '$a', 'value': '$v'});
          if (a != null && own.contains('$a')) ownOut += v;
          if (a != null && !own.contains('$a')) counterparty ??= '$a';
        }
        final ins = <Map<String, dynamic>>[];
        var ownIn = BigInt.zero;
        for (final i in (tx['vin'] as List? ?? tx['inputs'] as List? ?? const [])) {
          if (i is! Map) continue;
          final pv = i['prevout'] ?? i;
          final a = (pv is Map) ? (pv['scriptpubkey_address'] ?? pv['address']) : null;
          final v = (pv is Map) ? BigInt.tryParse('${pv['value'] ?? 0}') ?? BigInt.zero : BigInt.zero;
          if (a != null) ins.add({'address': '$a'});
          if (a != null && own.contains('$a')) ownIn += v;
        }
        final net = ownOut - ownIn; // >0 received, <0 sent (approx when vin values absent)
        final dir = ownIn > BigInt.zero ? 'out' : 'in';
        final amount = (net.isNegative ? -net : net);
        rows.add({
          'txid': txid,
          'ts': (tsec * 1000).round(),
          'amount': (dir == 'in' ? ownOut : (amount == BigInt.zero ? ownOut : amount)).toString(),
          'direction': dir,
          if (counterparty != null) 'counterparty': counterparty,
          'outputs': outs,
          'inputs': ins,
          'ownAddresses': [address, addr],
          'asset': native.toJson(),
          'status': 'confirmed',
        });
      }
      return rows;
    } catch (_) {
      return const []; // best-effort: engine shows "unavailable", never throws
    }
  }

  // ---- HTLC (trustless atomic swap) ----------------------------------------

  @override
  int get htlcLockConfirmations => net.segwit ? 1 : 2;

  @override
  Future<HtlcLock> buildHtlcLock(DerivedAccount account, HtlcLockRequest req) async {
    final recvPubHex = req.receiverPubKeyHex;
    if (recvPubHex == null) {
      throw StateError('${net.id} HTLC: missing counterparty public key');
    }
    final script = htlcWitnessScript(
      hash: req.hashlock,
      receiverPub: c.hexToBytes(recvPubHex),
      refundPub: c.hexToBytes(account.publicKey),
      locktime: req.timelock.value,
    );
    final address = htlcAddress(script, net);
    // The lock is a normal send into the per-swap HTLC script address.
    final lockTx = await buildSend(
        account, SendRequest(to: address, amount: req.amount, asset: native));
    return HtlcLock(
      lockTx: lockTx,
      lockRef: address,
      extra: {
        'witnessScript': c.bytesToHex(script),
        'locktime': req.timelock.value,
        'isHeight': req.timelock.isHeight,
        'segwit': net.segwit,
      },
    );
  }

  // The P2WSH/P2SH address is deterministic from the script, known at build.
  @override
  Future<String?> resolveLockRef(String provisionalRef, String broadcastTxid,
          {Map<String, dynamic>? extra}) async =>
      provisionalRef;

  @override
  Future<HtlcStatus> watchHtlc(String lockRef, {Map<String, dynamic>? extra}) async {
    try {
      final us = await utxos(lockRef);
      // Funded + unspent → locked; funded then emptied → withdrawn/refunded.
      return us.isNotEmpty
          ? const HtlcStatus(state: HtlcState.locked, confirmations: 1)
          : const HtlcStatus(state: HtlcState.withdrawn, confirmations: 1);
    } catch (e) {
      return HtlcStatus(state: HtlcState.none, confirmations: 0, error: e.toString());
    }
  }

  @override
  Future<BuiltTx> buildHtlcWithdraw(
          DerivedAccount account, String lockRef, Uint8List preimage,
          {Map<String, dynamic>? extra}) =>
      _spendHtlc(account, lockRef, extra, preimage: preimage);

  @override
  Future<BuiltTx> buildHtlcRefund(DerivedAccount account, String lockRef,
          {Map<String, dynamic>? extra}) =>
      _spendHtlc(account, lockRef, extra, preimage: null);

  /// Spend every output at the HTLC [htlcAddr] to our own address, with the
  /// custom HTLC witness. [preimage] != null → the receiver (IF) branch; null →
  /// the refund (ELSE) branch (sets nLockTime = the HTLC locktime, sequence <
  /// 0xffffffff so CLTV is enforced). Segwit (P2WSH) only in this build.
  Future<BuiltTx> _spendHtlc(DerivedAccount account, String htlcAddr,
      Map<String, dynamic>? extra, {Uint8List? preimage}) async {
    if (!net.segwit) {
      throw UnsupportedError(
          '${net.id}: non-segwit HTLC claim/refund is not implemented in this '
          'build (the lock works; claim/refund lands with the P2SH spend path).');
    }
    final scriptHex = extra?['witnessScript'] as String?;
    if (scriptHex == null) throw StateError('${net.id} HTLC spend: missing witnessScript');
    final script = c.hexToBytes(scriptHex);
    final isRefund = preimage == null;
    final locktime = isRefund ? ((extra?['locktime'] as int?) ?? 0) : 0;
    final node = _nodeFor(account.index);
    final us = await utxos(htlcAddr);
    if (us.isEmpty) throw StateError('${net.id} HTLC: no funding UTXO at $htlcAddr');

    final inputs = <UtxoInput>[];
    var inSum = BigInt.zero;
    for (final u in us) {
      inputs.add(UtxoInput(u['txid'] as String, u['vout'] as int,
          isRefund ? 0xfffffffe : 0xffffffff, BigInt.parse(u['value'].toString())));
      inSum += BigInt.parse(u['value'].toString());
    }
    // Fee: HTLC witness is heavy (sig + preimage + full script) — budget ~160
    // vbytes per input + ~40 overhead/output.
    const feeRate = 10.0;
    final vbytes = 40 + inputs.length * 160;
    final fee = BigInt.from((vbytes * feeRate).ceil());
    final outValue = inSum - fee;
    if (outValue <= BigInt.from(546)) {
      throw StateError('${net.id} HTLC: value too low to cover the spend fee');
    }
    final outputs = [UtxoOutput(addressToScript(account.address, net), outValue)];

    final signed = <SignedUtxoInput>[];
    for (var i = 0; i < inputs.length; i++) {
      final sh = sighashSegwit(1, inputs, outputs, i, script, inputs[i].value!,
          inputs[i].sequence, locktime, 0x01);
      final sig = s.sign(sh, node.privateKey!);
      final sigPlus = c.concatBytes([sig.der, Uint8List.fromList([0x01])]);
      final witness = isRefund
          ? <Uint8List>[sigPlus, Uint8List(0), script] // ELSE (refund)
          : <Uint8List>[sigPlus, preimage, Uint8List.fromList([0x01]), script]; // IF (claim)
      signed.add(SignedUtxoInput(inputs[i].txid, inputs[i].vout, inputs[i].sequence,
          Uint8List(0), witness, sh, sig));
    }
    final raw = serializeTx(1, signed, outputs, locktime, true);
    final txid = c.bytesToHex(
        c.hash256(serializeTx(1, signed, outputs, locktime, false)).reversed.toList());
    return BuiltTx(
      chain: net.id,
      raw: c.bytesToHex(raw),
      txid: txid,
      fee: fee.toString(),
      summary: SendRequest(to: account.address, amount: outValue.toString(), asset: native),
    );
  }
}
