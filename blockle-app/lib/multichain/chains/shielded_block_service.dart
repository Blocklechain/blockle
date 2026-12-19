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

class ShieldedBlockService {
  ShieldedBlockService({
    required this.keys,
    required this.store,
    required this.fetchFeed,
    required this.submitRaw,
    ShieldedFfi? ffi,
  }) : _ffi = ffi ?? ShieldedFfi.instance;

  /// The wallet's shielded keypair (from Accounts.shieldedBlockKeys()).
  final ShieldedKeys keys;
  final ShieldedNoteStore store;

  /// Fetch the current `/shielded/sync` page from the node.
  final Future<ShieldedSyncFeed> Function() fetchFeed;

  /// Submit a raw (hex bincode) transaction; returns the node's txid.
  final Future<String> Function(String rawHex) submitRaw;

  final ShieldedFfi _ffi;

  String get _spentKey => 'shielded_block_spent_nullifiers';

  Future<Set<String>> _spent() async {
    final raw = await store.read(_spentKey);
    if (raw == null || raw.isEmpty) return <String>{};
    return (jsonDecode(raw) as List).map((e) => e as String).toSet();
  }

  Future<void> _markSpent(String nullifier) async {
    final s = await _spent()..add(nullifier);
    await store.write(_spentKey, jsonEncode(s.toList()));
  }

  /// Scan [feed] with our dk: recover every note addressed to us whose nullifier
  /// is not already spent. Returns the spendable set + total. Pure/no side
  /// effects beyond reading the spent-set; safe to call repeatedly.
  Future<ShieldedBalance> scan(ShieldedSyncFeed feed) async {
    final spent = await _spent();
    final owned = <ShieldedNote>[];
    var total = 0;
    for (final n in feed.notes) {
      if (n.memo.isEmpty) continue;
      final note = _ffi.tryDecrypt(
        dk: keys.dk,
        memo: n.memo,
        commitment: n.commitment,
      );
      if (note == null) continue; // not ours
      if (spent.contains(note.nullifier)) continue; // already spent
      owned.add(note);
      total += note.value;
    }
    return ShieldedBalance(notes: owned, total: total);
  }

  /// Send [amount] base units to [recipient] (`zblockpk…`), paying [fee].
  ///
  /// v1 spends ONE note (the protocol's transfer takes a single input), so it
  /// needs a single owned note worth ≥ amount+fee; it picks the smallest such
  /// note to limit change fragmentation. Assembles the transfer natively,
  /// submits it, marks the note spent, and persists the change note. Returns the
  /// built transfer (its txid is the node's).
  ///
  /// NOTE: assembly includes a CPU-heavy STARK proof — the caller should run
  /// this on a background isolate so the UI stays responsive.
  Future<BuiltShieldedTransfer> send({
    required String recipient,
    required int amount,
    required int fee,
    ShieldedSyncFeed? feed,
  }) async {
    final f = feed ?? await fetchFeed();
    final bal = await scan(f);
    final need = amount + fee;
    // Smallest single note that covers amount+fee (least change churn).
    final usable = bal.notes.where((n) => n.value >= need).toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    if (usable.isEmpty) {
      throw ShieldedSendException(
          'no single shielded note covers $amount + $fee fee '
          '(largest is ${bal.notes.isEmpty ? 0 : bal.notes.map((n) => n.value).reduce((a, b) => a > b ? a : b)})');
    }
    final note = usable.first;

    final built = _ffi.buildTransfer(
      note: note,
      recipient: recipient,
      payValue: amount,
      fee: fee,
      leavesHex: f.leavesHex,
    );

    // Submit first; only persist state after the node accepts it.
    await submitRaw(built.txHex);
    await _markSpent(note.nullifier);
    return built;
  }
}
