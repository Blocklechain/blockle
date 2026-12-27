// shielded_ffi.dart — Dart binding to the native shielded-BLOCK engine
// (`blockle-shielded-ffi`, a Rust C-ABI lib over `blockle-shielded-wallet`).
//
// Shielded BLOCK is a ML-KEM-768 (FIPS 203) + STARK note system: address
// derivation, note scanning, and spend proving CANNOT be done in Dart. So —
// like ZKas — shielded BLOCK runs its crypto on-device through this FFI. The
// decryption key (`dk`) never leaves the device; this is fully non-custodial.
//
// The engine is chain-state-independent: it has NO network or storage. The Dart
// layer supplies the note leaves (from the node's /shielded/sync feed) and
// persists `dk`. See chain/crates/shielded-ffi/src/lib.rs for the contract.
//
// Loading:
//   * Android  — libblockle_shielded_ffi.so bundled in the APK (jniLibs).
//   * iOS      — BlockleShielded.framework linked dylib → symbols in the
//                process image → DynamicLibrary.process(), path fallback.
//   * Tests    — BLOCKLE_SHIELDED_FFI_DYLIB points at the host-built dylib.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

// ---- C signatures ----------------------------------------------------------

typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

typedef _KeygenC = Pointer<Utf8> Function();
typedef _KeygenDart = Pointer<Utf8> Function();

typedef _KeygenFromRootC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _KeygenFromRootDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _AddressC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _AddressDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _EncryptC = Pointer<Utf8> Function(Pointer<Utf8>, Uint64);
typedef _EncryptDart = Pointer<Utf8> Function(Pointer<Utf8>, int);

typedef _TryDecryptC = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _TryDecryptDart = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _ProveSpendC = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Uint64, Pointer<Utf8>, Pointer<Utf8>);
typedef _ProveSpendDart = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, int, Pointer<Utf8>, Pointer<Utf8>);

typedef _BuildTransferC = Pointer<Utf8> Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Uint64,
    Pointer<Utf8>,
    Uint64,
    Uint64,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Uint64);
typedef _BuildTransferDart = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, int, Pointer<Utf8>, int, int, Pointer<Utf8>, Pointer<Utf8>, int);

typedef _SelfNoteC = Pointer<Utf8> Function(Pointer<Utf8>, Uint64, Uint64);
typedef _SelfNoteDart = Pointer<Utf8> Function(Pointer<Utf8>, int, int);

/// A shielded keypair. `address` is the public `zblockpk…` string; `ek` is its
/// hex; `dk` is the spend-critical decryption key the wallet MUST persist
/// encrypted and never transmit.
class ShieldedKeys {
  const ShieldedKeys({required this.address, required this.ek, required this.dk});
  final String address;
  final String ek;
  final String dk;
}

/// A note the wallet owns (recovered by scanning, or just created). `value` is
/// in base units (1 BLOCK = 1e8). `nullifier`/`blinding`/`commitment` are hex.
class ShieldedNote {
  const ShieldedNote({
    required this.commitment,
    required this.nullifier,
    required this.blinding,
    required this.value,
  });
  final String commitment;
  final String nullifier;
  final String blinding;
  final int value;
}

/// A freshly encrypted note output: the on-chain `memo` plus the note the
/// recipient will later recover. The SENDER keeps nothing from this (the memo
/// goes on-chain); it is returned whole so callers can assert the commitment.
class ShieldedOutput {
  const ShieldedOutput({required this.memo, required this.note});
  final String memo;
  final ShieldedNote note;
}

/// A STARK spend proof binding a note to a transaction sighash. `anchor` is the
/// note-tree root the proof was built against; `proof` is the opaque STARK.
class ShieldedSpendProof {
  const ShieldedSpendProof({
    required this.anchor,
    required this.nullifier,
    required this.value,
    required this.proof,
  });
  final String anchor;
  final String nullifier;
  final int value;
  final String proof;
}

/// A fully-assembled, ready-to-submit shielded transfer. Submit [txHex] via the
/// node's `submitrawtransaction`; persist [change] (the sender's new note).
class BuiltShieldedTransfer {
  const BuiltShieldedTransfer({
    required this.txHex,
    required this.txid,
    required this.payCommitment,
    required this.change,
  });
  final String txHex;
  final String txid;
  final String payCommitment;

  /// The sender's change note to persist. `change.value == 0` means the payment
  /// consumed the whole note (no spendable change).
  final ShieldedNote change;
}

/// A fully-assembled, ready-to-submit UNSHIELD (z→t). Submit [txHex] via the
/// node's `submitrawtransaction`; persist [change] (the private remainder).
class BuiltShieldedUnshield {
  const BuiltShieldedUnshield({
    required this.txHex,
    required this.txid,
    required this.change,
  });
  final String txHex;
  final String txid;

  /// The private remainder kept as a new note. `change.value == 0` means the
  /// whole note left the pool.
  final ShieldedNote change;
}

/// Thrown when the native engine returns `{"ok":false,"error":…}`.
class ShieldedFfiException implements Exception {
  ShieldedFfiException(this.message);
  final String message;
  @override
  String toString() => 'ShieldedFfiException: $message';
}

/// Dart handle to the native shielded-BLOCK engine.
class ShieldedFfi {
  ShieldedFfi(DynamicLibrary lib)
      : _free = lib.lookupFunction<_FreeC, _FreeDart>('blockle_shielded_free'),
        _keygen =
            lib.lookupFunction<_KeygenC, _KeygenDart>('blockle_shielded_keygen'),
        _keygenFromRoot = lib.lookupFunction<_KeygenFromRootC,
            _KeygenFromRootDart>('blockle_shielded_keygen_from_root'),
        _address = lib
            .lookupFunction<_AddressC, _AddressDart>('blockle_shielded_address'),
        _encrypt = lib.lookupFunction<_EncryptC, _EncryptDart>(
            'blockle_shielded_encrypt_note'),
        _tryDecrypt = lib.lookupFunction<_TryDecryptC, _TryDecryptDart>(
            'blockle_shielded_try_decrypt'),
        _proveSpend = lib.lookupFunction<_ProveSpendC, _ProveSpendDart>(
            'blockle_shielded_prove_spend'),
        _buildTransfer = lib.lookupFunction<_BuildTransferC, _BuildTransferDart>(
            'blockle_shielded_build_transfer'),
        _buildUnshield = lib.lookupFunction<_BuildTransferC, _BuildTransferDart>(
            'blockle_shielded_build_unshield'),
        _selfNote = lib.lookupFunction<_SelfNoteC, _SelfNoteDart>(
            'blockle_shielded_self_note');

  final _FreeDart _free;
  final _KeygenDart _keygen;
  final _KeygenFromRootDart _keygenFromRoot;
  final _AddressDart _address;
  final _EncryptDart _encrypt;
  final _TryDecryptDart _tryDecrypt;
  final _ProveSpendDart _proveSpend;
  final _BuildTransferDart _buildTransfer;
  // Unshield (z→t) shares build_transfer's C signature (3 hex ptrs, u64, ptr,
  // u64, u64, ptr, dk ptr, u64 change_index), so it reuses the same Dart typedef.
  final _BuildTransferDart _buildUnshield;
  final _SelfNoteDart _selfNote;

  // ---- lifecycle ----------------------------------------------------------

  static ShieldedFfi? _instance;

  /// Whether the native engine is present in this build. False on a platform
  /// where the lib didn't ship (callers then hide shielded BLOCK).
  static bool get isAvailable {
    try {
      instance;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Process-wide instance, opened lazily.
  static ShieldedFfi get instance => _instance ??= ShieldedFfi(_open());

  static DynamicLibrary _open() {
    final override = Platform.environment['BLOCKLE_SHIELDED_FFI_DYLIB'];
    if (override != null && override.isNotEmpty) {
      return DynamicLibrary.open(override);
    }
    if (Platform.isAndroid) {
      return DynamicLibrary.open('libblockle_shielded_ffi.so');
    }
    if (Platform.isIOS) {
      // Linked dynamic framework → symbols are in the process image from
      // launch; prefer process() (isolate-safe), fall back to the @rpath path.
      final p = DynamicLibrary.process();
      if (p.providesSymbol('blockle_shielded_keygen')) return p;
      return DynamicLibrary.open('BlockleShielded.framework/BlockleShielded');
    }
    // macOS host tests / desktop: symbols in the process image.
    return DynamicLibrary.process();
  }

  // ---- call helpers -------------------------------------------------------

  /// Consume a char* result: decode it, free it, return the parsed map or
  /// throw [ShieldedFfiException] on `{"ok":false}`.
  Map<String, dynamic> _consume(Pointer<Utf8> p) {
    if (p == nullptr) throw ShieldedFfiException('null result');
    try {
      final json = p.toDartString();
      final map = jsonDecode(json) as Map<String, dynamic>;
      if (map['ok'] != true) {
        throw ShieldedFfiException((map['error'] ?? 'unknown').toString());
      }
      return map;
    } finally {
      _free(p);
    }
  }

  ShieldedNote _noteFrom(Map<String, dynamic> m) => ShieldedNote(
        commitment: m['commitment'] as String,
        nullifier: m['nullifier'] as String,
        blinding: m['blinding'] as String,
        value: (m['value'] as num).toInt(),
      );

  // ---- public API ---------------------------------------------------------

  /// Generate a fresh shielded keypair. The wallet MUST persist [ShieldedKeys.dk]
  /// encrypted — it is the spend-critical secret.
  ShieldedKeys keygen() {
    final m = _consume(_keygen());
    return ShieldedKeys(
      address: m['address'] as String,
      ek: m['ek'] as String,
      dk: m['dk'] as String,
    );
  }

  /// Deterministically derive the shielded keypair from the wallet's [root]
  /// seed. The SAME mnemonic always yields the same address and [ShieldedKeys.dk],
  /// so shielded BLOCK is recoverable from the seed phrase alone (non-custodial).
  /// This is what the wallet uses; [keygen] (random) is for ephemeral/testing.
  ///
  /// [root] is copied into native memory for the call only — never persisted or
  /// transmitted. The wallet still persists the returned [dk] encrypted so scans
  /// don't need the root each time.
  ShieldedKeys keygenFromRoot(List<int> root) {
    final hex = _toHex(root);
    final c = hex.toNativeUtf8();
    try {
      final m = _consume(_keygenFromRoot(c));
      return ShieldedKeys(
        address: m['address'] as String,
        ek: m['ek'] as String,
        dk: m['dk'] as String,
      );
    } finally {
      malloc.free(c);
    }
  }

  static String _toHex(List<int> bytes) {
    const digits = '0123456789abcdef';
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(digits[(b >> 4) & 0xf]);
      sb.write(digits[b & 0xf]);
    }
    return sb.toString();
  }

  /// Re-derive the `zblockpk…` receiving address from an encapsulation key (hex).
  String addressForEk(String ekHex) {
    final c = ekHex.toNativeUtf8();
    try {
      return _consume(_address(c))['address'] as String;
    } finally {
      malloc.free(c);
    }
  }

  /// Encrypt a note of [value] base units to a recipient [address]. Returns the
  /// on-chain [ShieldedOutput.memo] and the note the recipient recovers.
  ShieldedOutput encryptNoteTo(String address, int value) {
    final c = address.toNativeUtf8();
    try {
      final m = _consume(_encrypt(c, value));
      return ShieldedOutput(memo: m['memo'] as String, note: _noteFrom(m));
    } finally {
      malloc.free(c);
    }
  }

  /// Trial-decrypt one on-chain [memo] (given its [commitment]) with this
  /// wallet's [dk]. Returns the recovered note, or null if not addressed to us.
  ShieldedNote? tryDecrypt({
    required String dk,
    required String memo,
    required String commitment,
  }) {
    final cdk = dk.toNativeUtf8();
    final cmemo = memo.toNativeUtf8();
    final ccom = commitment.toNativeUtf8();
    try {
      final m = _consume(_tryDecrypt(cdk, cmemo, ccom));
      if (m['found'] != true) return null;
      return _noteFrom(m);
    } finally {
      malloc.free(cdk);
      malloc.free(cmemo);
      malloc.free(ccom);
    }
  }

  /// Build a STARK spend proof for [note] against the note tree [leavesHex]
  /// (concatenated 32-byte commitments, 64 hex chars each) and [sighashHex].
  ///
  /// NOTE: proving is CPU-heavy (winterfell STARK) — call off the UI isolate.
  ShieldedSpendProof proveSpend({
    required ShieldedNote note,
    required String leavesHex,
    required String sighashHex,
  }) {
    final cnf = note.nullifier.toNativeUtf8();
    final cbl = note.blinding.toNativeUtf8();
    final ccm = note.commitment.toNativeUtf8();
    final clv = leavesHex.toNativeUtf8();
    final csh = sighashHex.toNativeUtf8();
    try {
      final m = _consume(
          _proveSpend(cnf, cbl, ccm, note.value, clv, csh));
      return ShieldedSpendProof(
        anchor: m['anchor'] as String,
        nullifier: m['nullifier'] as String,
        value: (m['value'] as num).toInt(),
        proof: m['proof'] as String,
      );
    } finally {
      malloc.free(cnf);
      malloc.free(cbl);
      malloc.free(ccm);
      malloc.free(clv);
      malloc.free(csh);
    }
  }

  /// Assemble a complete hidden-amount shielded transfer: spend [note] into a
  /// [payValue] payment to [recipient] (a `zblockpk…` address) plus change back
  /// to the sender, paying public [fee]. [leavesHex] is the current note tree
  /// (concatenated 32-byte commitments). Returns the raw tx to submit and the
  /// change note to persist. Throws [ShieldedFfiException] if the note can't
  /// cover amount+fee or isn't in the tree.
  ///
  /// NOTE: STARK proving is CPU-heavy — call on a background isolate.
  BuiltShieldedTransfer buildTransfer({
    required ShieldedNote note,
    required String recipient,
    required int payValue,
    required int fee,
    required String leavesHex,
    required String dk,
    required int changeIndex,
  }) {
    final cnf = note.nullifier.toNativeUtf8();
    final cbl = note.blinding.toNativeUtf8();
    final ccm = note.commitment.toNativeUtf8();
    final crc = recipient.toNativeUtf8();
    final clv = leavesHex.toNativeUtf8();
    final cdk = dk.toNativeUtf8();
    try {
      final m = _consume(_buildTransfer(cnf, cbl, ccm, note.value, crc, payValue,
          fee, clv, cdk, changeIndex));
      final change = m['change'] as Map<String, dynamic>;
      return BuiltShieldedTransfer(
        txHex: m['txHex'] as String,
        txid: m['txid'] as String,
        payCommitment: m['payCommitment'] as String,
        change: _noteFrom(change),
      );
    } finally {
      malloc.free(cnf);
      malloc.free(cbl);
      malloc.free(ccm);
      malloc.free(crc);
      malloc.free(clv);
      malloc.free(cdk);
    }
  }

  /// Deterministically derive a self-owned note from the wallet's [dk] and a
  /// per-note [index] — the shield-to-self output and all change notes use this.
  /// The secrets are reproducible from the seed, so persisting only (index,
  /// value) is enough to rebuild and spend the note later (no raw-secret record
  /// is the sole copy).
  ShieldedNote selfNote({
    required String dk,
    required int index,
    required int value,
  }) {
    final cdk = dk.toNativeUtf8();
    try {
      return _noteFrom(_consume(_selfNote(cdk, index, value)));
    } finally {
      malloc.free(cdk);
    }
  }

  /// Build an UNSHIELD (z→t): spend [note] into [amount] base units to the
  /// transparent [recipient] (`block1…`), keeping any remainder private, paying
  /// [fee]. Submit [txHex]; persist the returned change note.
  ///
  /// NOTE: STARK proving is CPU-heavy — call on a background isolate.
  BuiltShieldedUnshield buildUnshield({
    required ShieldedNote note,
    required String recipient,
    required int amount,
    required int fee,
    required String leavesHex,
    required String dk,
    required int changeIndex,
  }) {
    final cnf = note.nullifier.toNativeUtf8();
    final cbl = note.blinding.toNativeUtf8();
    final ccm = note.commitment.toNativeUtf8();
    final crc = recipient.toNativeUtf8();
    final clv = leavesHex.toNativeUtf8();
    final cdk = dk.toNativeUtf8();
    try {
      final m = _consume(_buildUnshield(
          cnf, cbl, ccm, note.value, crc, amount, fee, clv, cdk, changeIndex));
      return BuiltShieldedUnshield(
        txHex: m['txHex'] as String,
        txid: m['txid'] as String,
        change: _noteFrom(m['change'] as Map<String, dynamic>),
      );
    } finally {
      malloc.free(cnf);
      malloc.free(cbl);
      malloc.free(ccm);
      malloc.free(crc);
      malloc.free(clv);
      malloc.free(cdk);
    }
  }
}
