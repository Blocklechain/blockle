// swap_orchestrator.dart — the single driver that turns relay/escrow FSM
// instructions into on-chain adapter calls, persisting after every transition so
// a swap survives an app kill and can always be resumed or refunded.
//
// Routing: an HTLC swap is driven through the non-custodial relay FSM; an escrow
// swap through the custodial escrow service. The orchestrator is decoupled from
// ChainRegistry via [AdapterResolver] (testable) and routes every signed tx
// through [ApproveFn] — the confirm screen / agent gate for user-initiated legs,
// and an auto-approve for background refunds (a refund only ever returns the
// user's own money to the user, so it never needs a prompt).
import 'dart:typed_data';

import '../chains/chain_adapter.dart';
import '../crypto/crypto_core.dart' as cc;
import 'escrow.dart';
import 'escrow_client.dart';
import 'htlc.dart';
import 'relay_client.dart';
import 'swap_models.dart';
import 'swap_store.dart';

/// Resolves the adapter + our derived account for a chain. Returns null when the
/// wallet can't act on that chain (then the swap can't proceed and is surfaced).
typedef AdapterResolver = AdapterAccount? Function(ChainId chain);

class AdapterAccount {
  const AdapterAccount(this.adapter, this.account);
  final ChainAdapter adapter;
  final DerivedAccount account;
}

/// Approve (and let the UI/agent inspect) a built tx before broadcast. Return
/// false to abort this step without failing the swap (the user can retry).
typedef ApproveFn = Future<bool> Function(BuiltTx tx, SwapRecord swap, String leg);

Future<bool> _autoApprove(BuiltTx _, SwapRecord __, String ___) async => true;

/// Clock seam so tests are deterministic (no wall-clock in logic).
typedef NowFn = int Function(); // unix seconds
int _realNow() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class SwapOrchestrator {
  SwapOrchestrator({
    required this.store,
    required this.secrets,
    required this.relay,
    required this.escrow,
    required this.resolve,
    this.approve = _autoApprove,
    NowFn now = _realNow,
  }) : _now = now;

  final SwapStore store;
  final SwapSecrets secrets;
  final RelayClient relay;
  final EscrowClient escrow;
  final AdapterResolver resolve;
  final ApproveFn approve;
  final NowFn _now;

  // ---- preimage / hashlock -------------------------------------------------

  /// Compute the canonical hashlock for a chain's HTLC. sha256 for the SHA-256
  /// family (EVM/Solana/BTC + forks/Kaspa/Sui); blake2b-256 for BLOCK.
  static Uint8List hashlockFor(ChainId chain, Uint8List preimage) =>
      (chain == 'block') ? cc.blake2b(preimage, outLen: 32) : cc.sha256(preimage);

  /// Maker-side: generate a fresh 32-byte secret, store it sealed, return H. The
  /// relay is handed only H (client-owned secret, PROTOCOL.md hardening).
  Future<Uint8List> newHashlock(String swapId, ChainId counterpartyChain) async {
    final s = cc.randomBytes(32);
    await secrets.putPreimage(swapId, s);
    return hashlockFor(counterpartyChain, s);
  }

  // ---- lifecycle -----------------------------------------------------------

  Future<void> record(SwapRecord r) => store.put(r);

  /// Drive every active swap one step. Safe to call repeatedly (idempotent per
  /// phase) from the foreground poller and the background watcher.
  Future<void> driveAll() async {
    for (final r in store.active()) {
      try {
        await drive(r);
      } catch (e) {
        r.lastError = e.toString();
        await store.put(r);
      }
    }
  }

  /// Advance one swap by at most one on-chain action.
  Future<void> drive(SwapRecord r) async {
    if (!r.isActive) return;
    // Refund takes priority: if our lock is live and our timelock has passed
    // without completion, reclaim it regardless of what the relay says.
    if (r.model == SwapModel.htlc && _shouldRefund(r)) {
      await _refund(r);
      return;
    }
    if (r.model == SwapModel.htlc) {
      await _driveHtlc(r);
    } else {
      await _driveEscrow(r);
    }
  }

  bool _shouldRefund(SwapRecord r) {
    if (r.ourLockRef == null) return false; // nothing locked yet → nothing to refund
    if (r.phase == SwapPhase.done || r.phase == SwapPhase.refunded) return false;
    if (r.ourTimelock == null) return false;
    if (r.isHeightTimelock) return false; // height compared by the chain watcher, not wall-clock
    return _now() >= r.ourTimelock!;
  }

  // ---- HTLC ----------------------------------------------------------------

  Future<void> _driveHtlc(SwapRecord r) async {
    final step = await relay.step(r.swapId, 'poll');
    switch (step.action) {
      case 'lock':
        await _htlcLock(r, step);
        break;
      case 'withdraw':
        await _htlcWithdraw(r, step);
        break;
      case 'refund':
        await _refund(r);
        break;
      case 'done':
        r.phase = SwapPhase.done;
        await store.put(r);
        await secrets.deletePreimage(r.swapId);
        break;
      case 'wait':
      default:
        if (r.ourLockRef != null && r.phase.index < SwapPhase.awaitingCounterparty.index) {
          r.phase = SwapPhase.awaitingCounterparty;
          await store.put(r);
        }
        break;
    }
  }

  Future<void> _htlcLock(SwapRecord r, SwapStep step) async {
    final aa = resolve(r.ourLeg.chain);
    if (aa == null) throw StateError('no wallet account for ${r.ourLeg.chain}');
    final adapter = aa.adapter;
    if (adapter is! HtlcCapable) {
      throw StateError('${r.ourLeg.chain} is not HTLC-capable');
    }

    // Canonical lockRef already resolved → just (re)report it. Idempotent.
    if (r.ourLockRef != null) {
      await relay.step(r.swapId, 'locked',
          payload: {'lockRef': r.ourLockRef, if (r.ourLockExtra != null) 'extra': r.ourLockExtra});
      r.phase = SwapPhase.awaitingCounterparty;
      await store.put(r);
      return;
    }

    // Broadcast earlier but lockRef not yet resolvable (EVM/BLOCK receipt pending)
    // → try to resolve now; wait if still unavailable.
    if (r.ourBroadcastTxid != null) {
      final provisional = r.ourLockExtra?['provisionalRef'] as String? ?? r.ourBroadcastTxid!;
      final canonical =
          await adapter.resolveLockRef(provisional, r.ourBroadcastTxid!, extra: r.ourLockExtra);
      if (canonical == null) return; // not mined yet; retry next drive
      r.ourLockRef = canonical;
      await store.put(r);
      await relay.step(r.swapId, 'locked',
          payload: {'lockRef': canonical, 'txid': r.ourBroadcastTxid, if (r.ourLockExtra != null) 'extra': r.ourLockExtra});
      r.phase = SwapPhase.awaitingCounterparty;
      await store.put(r);
      return;
    }

    // First time: build, approve, broadcast.
    final hlHex = step.hashlock ?? r.hashlockHex;
    if (hlHex == null) throw StateError('swap ${r.swapId}: no hashlock');
    final tl = step.timelock ?? r.ourTimelock;
    if (tl == null) throw StateError('swap ${r.swapId}: no timelock');
    final isHeight =
        (step.timelockKind ?? (r.isHeightTimelock ? 'blockHeight' : 'unixTime')) == 'blockHeight';
    final contractAddr = step.htlcAddress;
    final req = HtlcLockRequest(
      hashlock: _hexToBytes(hlHex),
      timelock: isHeight ? HtlcTimelock.blockHeight(tl) : HtlcTimelock.unixSeconds(tl),
      receiver: r.ourLeg.counterparty,
      asset: r.ourLeg.asset,
      amount: r.ourLeg.amount,
      refundAddress: aa.account.address,
      contractAddress: contractAddr,
    );
    r.phase = SwapPhase.awaitingOurLock;
    await store.put(r);
    final lock = await adapter.buildHtlcLock(aa.account, req);
    if (!await approve(lock.lockTx, r, 'lock')) return; // user deferred
    final b = await adapter.broadcast(lock.lockTx);
    r
      ..ourLockExtra = {...?lock.extra, 'provisionalRef': lock.lockRef}
      ..ourBroadcastTxid = b.txid
      ..ourTimelock = tl
      ..isHeightTimelock = isHeight
      ..hashlockHex = hlHex
      ..phase = SwapPhase.ourLockPending;
    await store.put(r);

    // Resolve immediately when possible (UTXO/Kaspa/Solana): provisional == canonical.
    final canonical = await adapter.resolveLockRef(lock.lockRef, b.txid, extra: r.ourLockExtra);
    if (canonical != null) {
      r.ourLockRef = canonical;
      await store.put(r);
      await relay.step(r.swapId, 'locked',
          payload: {'lockRef': canonical, 'txid': b.txid, if (lock.extra != null) 'extra': lock.extra});
      r.phase = SwapPhase.awaitingCounterparty;
      await store.put(r);
    }
  }

  Future<void> _htlcWithdraw(SwapRecord r, SwapStep step) async {
    // We claim the counterparty's lock on THEIR chain, revealing the preimage.
    final aa = resolve(r.theirLeg.chain);
    if (aa == null) throw StateError('no wallet account for ${r.theirLeg.chain}');
    final adapter = aa.adapter;
    if (adapter is! HtlcCapable) throw StateError('${r.theirLeg.chain} not HTLC-capable');

    Uint8List? preimage = await secrets.getPreimage(r.swapId);
    preimage ??= (step.preimage != null) ? _hexToBytes(step.preimage!) : null;
    if (preimage == null) {
      // Taker before the maker has revealed on-chain: wait.
      r.phase = SwapPhase.awaitingCounterparty;
      await store.put(r);
      return;
    }
    final lockRef = step.lockRef ?? r.theirLockRef;
    if (lockRef == null) throw StateError('swap ${r.swapId}: no counterparty lockRef to withdraw');
    final extra = <String, dynamic>{
      ...?((step.payload?['extra'] as Map?)?.cast<String, dynamic>()),
      ...?r.theirLockExtra,
      if (step.htlcAddress != null) 'htlcAddress': step.htlcAddress,
    };
    r
      ..theirLockRef = lockRef
      ..theirLockExtra = extra
      ..phase = SwapPhase.claiming;
    await store.put(r);
    final tx = await adapter.buildHtlcWithdraw(aa.account, lockRef, preimage, extra: extra);
    if (!await approve(tx, r, 'withdraw')) return;
    final b = await adapter.broadcast(tx);
    r.claimTxid = b.txid;
    await store.put(r);
    await relay.step(r.swapId, 'withdrawn',
        payload: {'txid': b.txid, 'preimage': _bytesToHex(preimage)});
    r.phase = SwapPhase.done;
    await store.put(r);
    await secrets.deletePreimage(r.swapId);
  }

  Future<void> _refund(SwapRecord r) async {
    if (r.ourLockRef == null) return;
    final aa = resolve(r.ourLeg.chain);
    if (aa == null) throw StateError('no wallet account for ${r.ourLeg.chain}');
    final adapter = aa.adapter;
    if (adapter is! HtlcCapable) throw StateError('${r.ourLeg.chain} not HTLC-capable');
    r.phase = SwapPhase.refunding;
    await store.put(r);
    final tx = await adapter.buildHtlcRefund(aa.account, r.ourLockRef!, extra: r.ourLockExtra);
    if (!await approve(tx, r, 'refund')) return;
    final b = await adapter.broadcast(tx);
    await store.put(r);
    try {
      await relay.step(r.swapId, 'refunded', payload: {'txid': b.txid});
    } catch (_) {
      // Refund is on-chain truth; relay bookkeeping failing doesn't un-refund us.
    }
    r.phase = SwapPhase.refunded;
    await store.put(r);
    await secrets.deletePreimage(r.swapId);
  }

  // ---- escrow (custodial) --------------------------------------------------

  Future<void> _driveEscrow(SwapRecord r) async {
    final st = await escrow.status(r.swapId);
    if (st.isTerminal) {
      r.phase = st.state == 'refunded' ? SwapPhase.refunded : SwapPhase.done;
      await store.put(r);
      return;
    }
    if (r.escrowDepositAddress != null && r.ourBroadcastTxid == null) {
      // We have an instruction but haven't deposited yet → build + send the deposit.
      final aa = resolve(r.ourLeg.chain);
      if (aa == null) throw StateError('no wallet account for ${r.ourLeg.chain}');
      final adapter = aa.adapter;
      if (adapter is! EscrowCapable) throw StateError('${r.ourLeg.chain} not escrow-capable');
      r.phase = SwapPhase.awaitingOurLock;
      await store.put(r);
      final dep = await adapter.buildEscrowDeposit(
        aa.account,
        EscrowDepositRequest(
          depositAddress: r.escrowDepositAddress!,
          asset: r.ourLeg.asset,
          amount: r.ourLeg.amount,
          memo: r.escrowMemo,
        ),
      );
      if (!await approve(dep.depositTx, r, 'deposit')) return;
      final b = await adapter.broadcast(dep.depositTx);
      r
        ..ourBroadcastTxid = b.txid
        ..phase = SwapPhase.ourLockPending;
      await store.put(r);
      await escrow.notifyDeposited(r.swapId, b.txid);
      r.phase = SwapPhase.awaitingCounterparty;
      await store.put(r);
      return;
    }
    // Deposited; reflect service progress.
    r.phase = st.state == 'paying_out' ? SwapPhase.claimable : SwapPhase.awaitingCounterparty;
    await store.put(r);
  }

  // ---- refund sweep (background watcher entrypoint) ------------------------

  /// Build+broadcast refunds for every HTLC swap whose timelock has passed. Uses
  /// the orchestrator's approve (auto-approve in the background). Safe to call on
  /// a timer and on app resume.
  Future<void> refundExpired() async {
    for (final r in store.active()) {
      if (r.model == SwapModel.htlc && _shouldRefund(r)) {
        try {
          await _refund(r);
        } catch (e) {
          r.lastError = e.toString();
          await store.put(r);
        }
      }
    }
  }

  // ---- helpers -------------------------------------------------------------

  static Uint8List _hexToBytes(String hex) {
    final h = hex.startsWith('0x') ? hex.substring(2) : hex;
    final out = Uint8List(h.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static String _bytesToHex(Uint8List b) =>
      [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
}
