// shielded_block_service.dart — the app-level orchestration for shielded BLOCK,
// tying the native primitives (shielded_ffi.dart) to a note feed and the node.
//
// Flow:
//   * SCAN  — fetch the node's /shielded/sync feed, trial-decrypt every note
//             memo with the wallet's dk, and keep the ones addressed to us that
//             are not yet spent. Owned-note set + balance follow. No funds move.
//   * SEND  — pick one owned note that covers amount+fee, assemble the transfer
//             natively (STARK prove_transfer — run off the UI isolate), submit
//             the raw tx, mark the note spent, and persist the change note.
//
// Everything consensus-critical happens in Rust (shielded_ffi); this layer only
// chooses notes, persists state, and talks to the node. The decryption key `dk`
// is handled in-memory for scan/send and is otherwise the caller's to persist
// encrypted (it derives deterministically from the seed — see keygenFromRoot).
import 'dart:convert';

import 'shielded_ffi.dart';

/// A page of the node's shielded light-client feed (`GET /shielded/sync`).
class ShieldedSyncFeed {
  const ShieldedSyncFeed({
    required this.height,
    required this.anchor,
    required this.leaves,
    required this.notes,
  });

  final int height;

  /// Current note-tree root (hex).
  final String anchor;

  /// Every note commitment in the tree, in tree order (hex, 64 chars each).
  final List<String> leaves;

  /// Every on-chain note: its commitment (hex) and encrypted memo (hex).
  final List<({String commitment, String memo})> notes;

  /// The concatenated-leaves blob the native prover wants (`leavesHex`).
  String get leavesHex => leaves.join();

  static ShieldedSyncFeed fromJson(Map<String, dynamic> j) {
    final notes = <({String commitment, String memo})>[];
    for (final n in (j['notes'] as List? ?? const [])) {
      final m = n as Map<String, dynamic>;
      notes.add((
        commitment: m['commitment'] as String,
        memo: (m['memo'] ?? '') as String,
      ));
    }
    return ShieldedSyncFeed(
      height: (j['height'] as num?)?.toInt() ?? 0,
      anchor: (j['anchor'] ?? '') as String,
      leaves: ((j['leaves'] as List?) ?? const [])
          .map((e) => e as String)
          .toList(growable: false),
      notes: notes,
    );
  }
}

/// Minimal persistence for shielded state (owned notes + spent nullifiers).
/// Injectable so unit tests stay off the platform secure-storage channel; the
/// app backs it with FlutterSecureStorage.
abstract class ShieldedNoteStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// An in-memory [ShieldedNoteStore] (tests, or a non-persisted session).
class MemoryNoteStore implements ShieldedNoteStore {
  final Map<String, String> _m = {};
  @override
  Future<String?> read(String key) async => _m[key];
  @override
  Future<void> write(String key, String value) async => _m[key] = value;
}

/// A [ShieldedNoteStore] delegating to read/write callbacks — lets the app back
/// it with FlutterSecureStorage without this library importing it.
class CallbackNoteStore implements ShieldedNoteStore {
  CallbackNoteStore({required this.reader, required this.writer});
  final Future<String?> Function(String key) reader;
  final Future<void> Function(String key, String value) writer;
  @override
  Future<String?> read(String key) => reader(key);
  @override
  Future<void> write(String key, String value) => writer(key, value);
}

/// The result of a scan: the spendable notes and the total balance (base units).
class ShieldedBalance {
  const ShieldedBalance({required this.notes, required this.total});
  final List<ShieldedNote> notes;
  final int total;
}

/// Thrown when a send cannot be assembled (no single note covers amount+fee).
class ShieldedSendException implements Exception {
  ShieldedSendException(this.message);
  final String message;
  @override
  String toString() => 'ShieldedSendException: $message';
}

/// What a one-tap private send did: either it sent privately right away (we
/// already held a confirmed shielded note), or it SHIELDED transparent BLOCK
/// and the private transfer is queued to fire automatically once the shield
/// confirms (~1 block / ~10 min on BLOCK). `txid` is the private-transfer txid
/// when [isSent], otherwise the shield txid.
enum PrivateSendState { sentPrivately, shielding }

class PrivateSendResult {
  const PrivateSendResult(this.state, this.txid);
  final PrivateSendState state;
  final String txid;
  bool get isSent => state == PrivateSendState.sentPrivately;
}

class ShieldedBlockService {
  ShieldedBlockService({
    required this.keys,
    required this.store,
    required this.fetchFeed,
    required this.submitRaw,
    this.shieldFunder,
    ShieldedFfi? ffi,
  }) : _ffi = ffi ?? ShieldedFfi.instance;

  /// The wallet's shielded keypair (from Accounts.shieldedBlockKeys()).
  final ShieldedKeys keys;
  final ShieldedNoteStore store;

  /// Fetch the current `/shielded/sync` page from the node.
  final Future<ShieldedSyncFeed> Function() fetchFeed;

  /// Submit a raw (hex bincode) transaction; returns the node's txid.
  final Future<String> Function(String rawHex) submitRaw;

  /// Build + sign + submit a transparent→shielded SHIELD tx: spends the wallet's
  /// transparent BLOCK into one shielded note output [commitmentHex] worth
  /// [value], paying [fee] transparently. Returns the shield txid. Null when the
  /// wallet has no transparent BLOCK signer wired (then one-tap send can only
  /// spend an existing shielded balance). Supplied by the controller, which owns
  /// the BLOCK signer bridge.
  final Future<String> Function(
      {required String commitmentHex,
      required int value,
      required int fee})? shieldFunder;

  final ShieldedFfi _ffi;

  String get _spentKey => 'shielded_block_spent_nullifiers';
  String get _pendingKey => 'shielded_block_pending_send';

  /// Durable record of notes we own that carry NO on-chain memo — shield-to-self
  /// outputs (t→z) and transfer/unshield change. [scan] can never recover these
  /// by trial-decryption, so we persist each one here and count it by commitment.
  /// Secrets are DETERMINISTIC from (dk, index) (see [_nextIndex]), so the stored
  /// `index`+`value` alone are enough to rebuild and spend the note from the seed
  /// — the record is a convenience, not the only copy. Never pruned on spend (the
  /// spent-nullifier set excludes spent notes).
  String get _selfNotesKey => 'shielded_block_self_notes';

  /// Monotonic per-note index counter (durable). Every self/change note consumes
  /// one, so its deterministic secrets (dk, index) are unique and reproducible.
  String get _noteIndexKey => 'shielded_block_note_index';

  Future<int> _nextIndex() async {
    final raw = await store.read(_noteIndexKey);
    final cur = int.tryParse(raw ?? '') ?? 0;
    await store.write(_noteIndexKey, '${cur + 1}');
    return cur;
  }

  Future<Set<String>> _spent() async {
    final raw = await store.read(_spentKey);
    if (raw == null || raw.isEmpty) return <String>{};
    return (jsonDecode(raw) as List).map((e) => e as String).toSet();
  }

  Future<void> _markSpent(String nullifier) async {
    final s = await _spent()..add(nullifier);
    await store.write(_spentKey, jsonEncode(s.toList()));
  }

  /// Notes we minted when shielding to ourselves (see [_selfNotesKey]).
  Future<List<ShieldedNote>> _selfNotes() async {
    final raw = await store.read(_selfNotesKey);
    if (raw == null || raw.isEmpty) return <ShieldedNote>[];
    try {
      return (jsonDecode(raw) as List).map((e) {
        final m = e as Map<String, dynamic>;
        return ShieldedNote(
          commitment: m['commitment'] as String,
          nullifier: m['nullifier'] as String,
          blinding: m['blinding'] as String,
          value: (m['value'] as num).toInt(),
        );
      }).toList();
    } catch (_) {
      return <ShieldedNote>[];
    }
  }

  /// Persist a shielded-to-self note (idempotent by commitment). Called the
  /// instant a self-note is minted — BEFORE the shield tx is submitted — so its
  /// spend secrets survive even if the app dies between mint and confirm.
  Future<void> _addSelfNote(ShieldedNote n, {int? index}) async {
    final raw = await store.read(_selfNotesKey);
    final list = (raw == null || raw.isEmpty)
        ? <Map<String, dynamic>>[]
        : (jsonDecode(raw) as List).map((e) => e as Map<String, dynamic>).toList();
    if (list.any((e) => e['commitment'] == n.commitment)) return;
    list.add({
      'commitment': n.commitment,
      'nullifier': n.nullifier,
      'blinding': n.blinding,
      'value': n.value,
      if (index != null) 'index': index, // for seed-only re-derivation
    });
    await store.write(_selfNotesKey, jsonEncode(list));
  }

  /// Scan [feed] with our dk: recover every note addressed to us whose nullifier
  /// is not already spent. Returns the spendable set + total. Pure/no side
  /// effects beyond reading the spent-set; safe to call repeatedly.
  Future<ShieldedBalance> scan(ShieldedSyncFeed feed) async {
    // Recover any note still parked in the single-slot pending record into the
    // durable self-note store (migration + belt-and-suspenders for funds shielded
    // before this store existed, and for a shield whose transfer never fired).
    final pend = await _loadPending();
    if (pend != null) await _addSelfNote(pend.note);

    final spent = await _spent();
    final owned = <ShieldedNote>[];
    final seen = <String>{};
    var total = 0;

    // (a) Notes recovered by trial-decrypting on-chain memos (received payments,
    //     transfer change, unshield change).
    for (final n in feed.notes) {
      if (n.memo.isEmpty) continue;
      final note = _ffi.tryDecrypt(
        dk: keys.dk,
        memo: n.memo,
        commitment: n.commitment,
      );
      if (note == null) continue; // not ours
      if (spent.contains(note.nullifier)) continue; // already spent
      if (!seen.add(note.commitment)) continue; // de-dup
      owned.add(note);
      total += note.value;
    }

    // (b) Notes we SHIELDED to ourselves (t→z). A shield output has no on-chain
    //     memo, so (a) can never see it — count it by matching our locally-stored
    //     commitment against the tree's confirmed leaves.
    final leafSet = feed.leaves.toSet();
    for (final n in await _selfNotes()) {
      if (!leafSet.contains(n.commitment)) continue; // shield not confirmed yet
      if (spent.contains(n.nullifier)) continue; // already spent
      if (!seen.add(n.commitment)) continue; // de-dup
      owned.add(n);
      total += n.value;
    }

    return ShieldedBalance(notes: owned, total: total);
  }

  /// One-tap PRIVATE SEND of [amount] base units to [recipient] (`zblockpk…`),
  /// paying [fee]. If we already hold a confirmed shielded note that covers
  /// amount+fee, it transfers privately immediately. Otherwise it SHIELDS that
  /// much transparent BLOCK into a fresh self-note and QUEUES the private
  /// transfer to fire automatically once the shield confirms (~1 block / ~10
  /// min). Call [resumePending] after that — the screen does so on open/refresh.
  ///
  /// [fee] is the shielded-transfer fee; the shield tx pays the same amount
  /// transparently, so the self-note is minted worth amount+fee.
  ///
  /// NOTE: the transfer assembly includes a CPU-heavy STARK proof — run on a
  /// background isolate so the UI stays responsive.
  Future<PrivateSendResult> sendPrivate({
    required String recipient,
    required int amount,
    required int fee,
    ShieldedSyncFeed? feed,
  }) async {
    final f = feed ?? await fetchFeed();
    final need = amount + fee;

    // If a prior one-tap send is still queued, try to complete it first (its
    // shield may have confirmed since). Only refuse the new send while that
    // shield is genuinely still unconfirmed — a stuck queue no longer blocks
    // forever, because scan() has already migrated the note into the spendable
    // self-note set above.
    if (await _loadPending() != null) {
      final r = await resumePending(feed: f);
      if (r != null && !r.isSent) {
        throw ShieldedSendException(
            'a private send is already in progress — wait for it to confirm');
      }
    }

    // Fast path: we already hold a confirmed note big enough → transfer now.
    final bal = await scan(f);
    final usable = bal.notes.where((n) => n.value >= need).toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    if (usable.isNotEmpty) {
      final txid = await _transfer(usable.first, recipient, amount, fee, f);
      return PrivateSendResult(PrivateSendState.sentPrivately, txid);
    }

    // Slow path: shield transparent BLOCK into a self-note, then queue the
    // transfer. Needs the transparent BLOCK signer (shieldFunder).
    final fund = shieldFunder;
    if (fund == null) {
      throw ShieldedSendException(
          'no shielded balance yet, and transparent BLOCK shielding is '
          'unavailable on this wallet');
    }
    // Mint the shield's self-note with DETERMINISTIC secrets (dk, index) rather
    // than a random, un-recoverable note. Persist (index) before submitting so
    // the memo-less shield output can always be re-derived from the seed.
    final idx = await _nextIndex();
    final self = _ffi.selfNote(dk: keys.dk, index: idx, value: need);
    await _addSelfNote(self, index: idx);
    final shieldTxid =
        await fund(commitmentHex: self.commitment, value: need, fee: fee);
    await _savePending(_PendingSend(
      recipient: recipient,
      amount: amount,
      fee: fee,
      note: self,
      shieldTxid: shieldTxid,
    ));
    return PrivateSendResult(PrivateSendState.shielding, shieldTxid);
  }

  /// Complete a queued private send once its shield note has confirmed (its
  /// commitment is now a leaf in [feed]). Returns the transfer result when it
  /// fires, a still-shielding result while it waits, or null if nothing queued.
  Future<PrivateSendResult?> resumePending({ShieldedSyncFeed? feed}) async {
    final p = await _loadPending();
    if (p == null) return null;
    final f = feed ?? await fetchFeed();
    if (!f.leaves.contains(p.note.commitment)) {
      return PrivateSendResult(PrivateSendState.shielding, p.shieldTxid);
    }
    final txid = await _transfer(p.note, p.recipient, p.amount, p.fee, f);
    await _clearPending();
    return PrivateSendResult(PrivateSendState.sentPrivately, txid);
  }

  /// The z→z transfer itself: assemble natively, submit, mark the note spent.
  Future<String> _transfer(ShieldedNote note, String recipient, int amount,
      int fee, ShieldedSyncFeed f) async {
    final idx = await _nextIndex();
    final built = _ffi.buildTransfer(
      note: note,
      recipient: recipient,
      payValue: amount,
      fee: fee,
      leavesHex: f.leavesHex,
      dk: keys.dk,
      changeIndex: idx,
    );
    // Persist the CHANGE note BEFORE submitting. It has deterministic (dk, idx)
    // secrets and no on-chain memo, so recording (index, value) keeps the
    // remainder both visible (by commitment) and re-derivable from the seed —
    // never stranded. A change note whose tx never lands is harmless (its
    // commitment just won't appear as a leaf).
    if (built.change.value > 0) await _addSelfNote(built.change, index: idx);
    await submitRaw(built.txHex);
    await _markSpent(note.nullifier);
    return built.txid;
  }

  /// UNSHIELD (z→t): withdraw [amount] base units from the shielded balance to a
  /// transparent [recipient] (`block1…`), paying [fee]. Returns the node's txid.
  ///
  /// Needs a single CONFIRMED shielded note that covers amount+fee (the protocol
  /// spends one note; remainder returns as a private change note). Unlike a
  /// private send there is no auto-shield — you must already hold a shielded
  /// balance. This LEAVES the pool, so the spent note's value and the
  /// destination are public on-chain; only the link to your other notes stays
  /// hidden.
  Future<String> unshieldTo({
    required String recipient,
    required int amount,
    required int fee,
    ShieldedSyncFeed? feed,
  }) async {
    final f = feed ?? await fetchFeed();
    final bal = await scan(f);
    final need = amount + fee;
    final usable = bal.notes.where((n) => n.value >= need).toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    if (usable.isEmpty) {
      throw ShieldedSendException(
          'no single shielded note covers $amount + $fee fee — you need a '
          'confirmed shielded balance to withdraw (shield some BLOCK first)');
    }
    final note = usable.first;
    final idx = await _nextIndex();
    final built = _ffi.buildUnshield(
      note: note,
      recipient: recipient,
      amount: amount,
      fee: fee,
      leavesHex: f.leavesHex,
      dk: keys.dk,
      changeIndex: idx,
    );
    // Persist the private CHANGE note BEFORE submitting — deterministic (dk, idx)
    // secrets + no on-chain memo, so recording (index, value) keeps the remainder
    // visible and re-derivable from the seed (this is the 1.0666→0.0666 bug fix).
    if (built.change.value > 0) await _addSelfNote(built.change, index: idx);
    await submitRaw(built.txHex);
    await _markSpent(note.nullifier);
    return built.txid;
  }

  // ---- queued-send persistence (survives restarts; secure storage) ---------

  /// The private send currently waiting on its shield to confirm, or null.
  Future<_PendingSend?> _loadPending() async {
    final raw = await store.read(_pendingKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return _PendingSend.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> _savePending(_PendingSend p) async {
    await _addSelfNote(p.note); // keep the spend secrets even if the queue is lost
    await store.write(_pendingKey, jsonEncode(p.toJson()));
  }

  Future<void> _clearPending() => store.write(_pendingKey, '');
}

/// A private send that has shielded and is waiting for the shield to confirm
/// before the z→z transfer fires. Persisted locally — the shield note has no
/// on-chain memo, so losing this record would strand the shielded funds.
class _PendingSend {
  const _PendingSend({
    required this.recipient,
    required this.amount,
    required this.fee,
    required this.note,
    required this.shieldTxid,
  });
  final String recipient;
  final int amount;
  final int fee;
  final ShieldedNote note;
  final String shieldTxid;

  Map<String, dynamic> toJson() => {
        'recipient': recipient,
        'amount': amount,
        'fee': fee,
        'note': {
          'commitment': note.commitment,
          'nullifier': note.nullifier,
          'blinding': note.blinding,
          'value': note.value,
        },
        'shieldTxid': shieldTxid,
      };

  static _PendingSend fromJson(Map<String, dynamic> j) {
    final n = j['note'] as Map<String, dynamic>;
    return _PendingSend(
      recipient: j['recipient'] as String,
      amount: (j['amount'] as num).toInt(),
      fee: (j['fee'] as num).toInt(),
      note: ShieldedNote(
        commitment: n['commitment'] as String,
        nullifier: n['nullifier'] as String,
        blinding: n['blinding'] as String,
        value: (n['value'] as num).toInt(),
      ),
      shieldTxid: j['shieldTxid'] as String,
    );
  }
}
