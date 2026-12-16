// swap_models.dart — the chain-agnostic record the orchestrator persists and
// drives. Deliberately free of any network / adapter type so it serializes
// cleanly and the crash-safe store can round-trip it.
import '../chains/chain_adapter.dart';

/// How a swap settles. `htlc` = trustless on-chain hash-timelock on both legs.
/// `escrow` = a separate custodial escrow service holds funds mid-swap (used for
/// chains that can't express an HTLC). The UI MUST disclose `escrow` as custodial.
enum SwapModel { htlc, escrow }

/// Which side we are. The maker locks/deposits first and (HTLC) owns the secret.
enum SwapRole { maker, taker }

/// Local orchestration phase — a single ladder covering both models.
enum SwapPhase {
  created, // matched, nothing on-chain yet
  awaitingOurLock, // htlc: build+broadcast our lock · escrow: our deposit
  ourLockPending, // broadcast, waiting for confirmations
  awaitingCounterparty, // our side confirmed; waiting for theirs
  claimable, // htlc: we can withdraw · escrow: service is paying out
  claiming, // withdraw broadcast, waiting
  done,
  refundable, // our timelock passed without completion
  refunding,
  refunded,
  failed,
}

SwapPhase swapPhaseFromName(String s) =>
    SwapPhase.values.firstWhere((p) => p.name == s, orElse: () => SwapPhase.created);

/// One side of a swap: an asset+amount on a chain, paying a counterparty address.
class SwapLeg {
  const SwapLeg({
    required this.chain,
    required this.asset,
    required this.amount,
    required this.counterparty,
  });

  final ChainId chain;
  final AssetRef asset;
  final String amount; // base units, decimal string
  final String counterparty; // their address that receives this leg

  Map<String, dynamic> toJson() => {
        'chain': chain,
        'asset': asset.toJson(),
        'amount': amount,
        'counterparty': counterparty,
      };

  static SwapLeg fromJson(Map<String, dynamic> j) => SwapLeg(
        chain: j['chain'] as String,
        asset: _assetFromJson((j['asset'] as Map).cast<String, dynamic>()),
        amount: j['amount'] as String,
        counterparty: j['counterparty'] as String,
      );
}

AssetRef _assetFromJson(Map<String, dynamic> j) => AssetRef(
      chain: j['chain'] as String,
      kind: j['kind'] as String,
      symbol: j['symbol'] as String,
      decimals: j['decimals'] as int,
      address: j['address'] as String?,
      name: j['name'] as String?,
      logo: j['logo'] as String?,
    );

/// The full persisted state of one in-flight swap. The preimage is NOT stored
/// here — it lives in a sealed secret store keyed by [swapId] (see SwapSecrets).
class SwapRecord {
  SwapRecord({
    required this.swapId,
    required this.model,
    required this.role,
    required this.ourLeg,
    required this.theirLeg,
    required this.phase,
    required this.createdAt,
    this.hashlockHex,
    this.ourTimelock, // absolute: unix seconds, or block height (see isHeightTimelock)
    this.theirTimelock,
    this.isHeightTimelock = false,
    this.ourLockRef,
    this.ourLockExtra,
    this.theirLockRef,
    this.theirLockExtra,
    this.ourBroadcastTxid,
    this.claimTxid,
    this.escrowDepositAddress,
    this.escrowMemo,
    this.lastError,
    this.updatedAt,
  });

  final String swapId;
  final SwapModel model;
  final SwapRole role;
  final SwapLeg ourLeg;
  final SwapLeg theirLeg;
  SwapPhase phase;
  final int createdAt; // unix seconds

  // ---- HTLC fields ----
  String? hashlockHex; // canonical H = hash(preimage)
  int? ourTimelock;
  int? theirTimelock;
  bool isHeightTimelock;
  String? ourLockRef;
  Map<String, dynamic>? ourLockExtra;
  String? theirLockRef;
  Map<String, dynamic>? theirLockExtra;

  // ---- bookkeeping ----
  String? ourBroadcastTxid;
  String? claimTxid;

  // ---- escrow fields ----
  final String? escrowDepositAddress;
  final String? escrowMemo;

  String? lastError;
  int? updatedAt;

  Map<String, dynamic> toJson() => {
        'swapId': swapId,
        'model': model.name,
        'role': role.name,
        'ourLeg': ourLeg.toJson(),
        'theirLeg': theirLeg.toJson(),
        'phase': phase.name,
        'createdAt': createdAt,
        if (hashlockHex != null) 'hashlockHex': hashlockHex,
        if (ourTimelock != null) 'ourTimelock': ourTimelock,
        if (theirTimelock != null) 'theirTimelock': theirTimelock,
        'isHeightTimelock': isHeightTimelock,
        if (ourLockRef != null) 'ourLockRef': ourLockRef,
        if (ourLockExtra != null) 'ourLockExtra': ourLockExtra,
        if (theirLockRef != null) 'theirLockRef': theirLockRef,
        if (theirLockExtra != null) 'theirLockExtra': theirLockExtra,
        if (ourBroadcastTxid != null) 'ourBroadcastTxid': ourBroadcastTxid,
        if (claimTxid != null) 'claimTxid': claimTxid,
        if (escrowDepositAddress != null) 'escrowDepositAddress': escrowDepositAddress,
        if (escrowMemo != null) 'escrowMemo': escrowMemo,
        if (lastError != null) 'lastError': lastError,
        if (updatedAt != null) 'updatedAt': updatedAt,
      };

  static SwapRecord fromJson(Map<String, dynamic> j) => SwapRecord(
        swapId: j['swapId'] as String,
        model: SwapModel.values.firstWhere((m) => m.name == j['model'],
            orElse: () => SwapModel.htlc),
        role: SwapRole.values.firstWhere((r) => r.name == j['role'],
            orElse: () => SwapRole.maker),
        ourLeg: SwapLeg.fromJson((j['ourLeg'] as Map).cast<String, dynamic>()),
        theirLeg: SwapLeg.fromJson((j['theirLeg'] as Map).cast<String, dynamic>()),
        phase: swapPhaseFromName(j['phase'] as String? ?? 'created'),
        createdAt: j['createdAt'] as int,
        hashlockHex: j['hashlockHex'] as String?,
        ourTimelock: j['ourTimelock'] as int?,
        theirTimelock: j['theirTimelock'] as int?,
        isHeightTimelock: j['isHeightTimelock'] as bool? ?? false,
        ourLockRef: j['ourLockRef'] as String?,
        ourLockExtra: (j['ourLockExtra'] as Map?)?.cast<String, dynamic>(),
        theirLockRef: j['theirLockRef'] as String?,
        theirLockExtra: (j['theirLockExtra'] as Map?)?.cast<String, dynamic>(),
        ourBroadcastTxid: j['ourBroadcastTxid'] as String?,
        claimTxid: j['claimTxid'] as String?,
        escrowDepositAddress: j['escrowDepositAddress'] as String?,
        escrowMemo: j['escrowMemo'] as String?,
        lastError: j['lastError'] as String?,
        updatedAt: j['updatedAt'] as int?,
      );

  /// A swap in a non-terminal phase that the watcher must keep driving.
  bool get isActive =>
      phase != SwapPhase.done &&
      phase != SwapPhase.refunded &&
      phase != SwapPhase.failed;
}
