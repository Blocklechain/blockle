// htlc.dart — the hash-time-locked-contract capability a chain adapter opts into
// to support TRUSTLESS cross-chain atomic swaps. A chain that can express a
// hashlock + timelock (EVM contract, Bitcoin-Script P2WSH/P2SH, Kaspa script,
// Solana program, BLOCK VM contract) mixes in [HtlcCapable]; chains that can't
// simply don't, and the orchestrator routes them through escrow instead.
//
// The model (see exchange/contracts/PROTOCOL.md): one 32-byte preimage `s`,
// hashlock `H = hash(s)` (sha256 for every SHA-256 chain; blake2b for BLOCK),
// paired timelocks T2 < T1. EVERY leg of a swap commits to the SAME H — the
// counterparty only ever learns H, never s, so it could not build a
// differently-hashed leg. Build+sign stays separate from broadcast (same as the
// base adapter) so the confirm screen + agent gate inspect every leg first.
import 'dart:typed_data';

import '../chains/chain_adapter.dart';

/// What a leg's timelock encodes. Absolute, never a duration.
class HtlcTimelock {
  const HtlcTimelock.unixSeconds(this.value) : isHeight = false;
  const HtlcTimelock.blockHeight(this.value) : isHeight = true;

  /// true ⇒ [value] is an absolute block height (Kaspa, BLOCK); false ⇒ absolute
  /// unix time in seconds (EVM, Solana, BTC and the Script forks).
  final bool isHeight;
  final int value;

  Map<String, dynamic> toJson() => {'isHeight': isHeight, 'value': value};
  static HtlcTimelock fromJson(Map<String, dynamic> j) => (j['isHeight'] == true)
      ? HtlcTimelock.blockHeight(j['value'] as int)
      : HtlcTimelock.unixSeconds(j['value'] as int);
}

/// Everything an adapter needs to build the LOCK leg of a swap.
class HtlcLockRequest {
  const HtlcLockRequest({
    required this.hashlock,
    required this.timelock,
    required this.receiver,
    required this.asset,
    required this.amount,
    required this.refundAddress,
    this.contractAddress,
    this.receiverPubKeyHex,
  });

  /// For contract-based chains (EVM, Solana program, BLOCK), the deployed HTLC
  /// contract/program address for this chain+network, supplied by the relay.
  /// Null for UTXO/Kaspa, where the lock is a per-swap script address.
  final String? contractAddress;

  /// For Bitcoin-Script HTLC legs (UTXO/Kaspa), the counterparty's COMPRESSED
  /// secp256k1 public key (hex) — the script's OP_CHECKSIG needs the receiver's
  /// pubkey, which an address (a hash) can't supply. The relay exchanges these.
  final String? receiverPubKeyHex;

  /// 32-byte H = hash(preimage). sha256 for SHA-256 chains, blake2b-256 for BLOCK.
  final Uint8List hashlock;

  /// When the LOCKER may reclaim after no withdrawal (this leg's T).
  final HtlcTimelock timelock;

  /// The counterparty address that can claim this leg by revealing the preimage.
  final String receiver;

  /// The asset + amount being locked (native coin or a token on this chain).
  final AssetRef asset;
  final String amount; // base units, decimal string

  /// Our own address the refund branch pays back to.
  final String refundAddress;
}

/// A built, broadcast-ready LOCK plus the opaque handle the orchestrator persists
/// to drive the rest of the swap (withdraw/refund/watch).
class HtlcLock {
  const HtlcLock({required this.lockTx, required this.lockRef, this.extra});

  /// Signed lock transaction — inspect in the confirm screen, then broadcast().
  final BuiltTx lockTx;

  /// Chain-specific, persisted across app restarts. EVM: the per-swap id
  /// (keccak of params). UTXO/Kaspa: the P2WSH/P2SH address. BLOCK: the deployed
  /// contract id. The funding outpoint/txid is added once the lock confirms.
  final String lockRef;

  /// Chain-specific material the later legs need and that isn't recoverable from
  /// the chain alone — e.g. the UTXO witnessScript, the EVM resolved HTLC address.
  final Map<String, dynamic>? extra;
}

enum HtlcState { none, locked, withdrawn, refunded, expired }

/// On-chain status of a lock, used by the orchestrator + the background refund
/// watcher. Best-effort; MUST NOT throw into the UI.
class HtlcStatus {
  const HtlcStatus({
    required this.state,
    required this.confirmations,
    this.revealedPreimage,
    this.error,
  });

  final HtlcState state;
  final int confirmations;

  /// The 32-byte secret, present once the counterparty's withdrawal has revealed
  /// it on-chain. This is how the taker learns `s` to claim the other leg.
  final Uint8List? revealedPreimage;

  final String? error;

  static const HtlcStatus none =
      HtlcStatus(state: HtlcState.none, confirmations: 0);
}

/// A chain opts into trustless atomic swaps by mixing this in. Throwing
/// [UnsupportedError] is NOT how you decline — you simply don't mix it in, and
/// the orchestrator uses `adapter is HtlcCapable` to decide the route.
mixin HtlcCapable on ChainAdapter {
  /// Minimum confirmations before a lock is safe to act on (reorg guard). Chains
  /// override per their finality; the orchestrator never proceeds below this.
  int get htlcLockConfirmations => 1;

  /// Build + SIGN the lock. Does NOT broadcast.
  Future<HtlcLock> buildHtlcLock(DerivedAccount account, HtlcLockRequest req);

  /// Resolve the canonical, counterparty-usable lockRef once the lock tx is
  /// broadcast. For UTXO/Kaspa/Solana the provisional ref (the P2WSH/P2SH address
  /// or chosen PDA seed) IS canonical and known at build time, so the default
  /// returns it unchanged. EVM/BLOCK compute the id on-chain (keccak of params +
  /// an internal nonce / a deployed address), so they override this to read it
  /// from the mined receipt — returning null while the receipt isn't available
  /// yet, which tells the orchestrator to wait and retry.
  Future<String?> resolveLockRef(
    String provisionalRef,
    String broadcastTxid, {
    Map<String, dynamic>? extra,
  }) async =>
      provisionalRef;

  /// Build + SIGN the withdraw (claim) leg, revealing [preimage]. Does NOT
  /// broadcast. [lockRef]/[extra] come from the counterparty's confirmed lock.
  Future<BuiltTx> buildHtlcWithdraw(
    DerivedAccount account,
    String lockRef,
    Uint8List preimage, {
    Map<String, dynamic>? extra,
  });

  /// Build + SIGN the refund leg (after our own timelock passes). Does NOT
  /// broadcast. Drives the crash-safe auto-refund watcher.
  Future<BuiltTx> buildHtlcRefund(
    DerivedAccount account,
    String lockRef, {
    Map<String, dynamic>? extra,
  });

  /// Read a lock's on-chain state + confirmations, and the revealed preimage once
  /// the counterparty has claimed. Best-effort — returns an error-flagged status
  /// rather than throwing.
  Future<HtlcStatus> watchHtlc(String lockRef, {Map<String, dynamic>? extra});
}
