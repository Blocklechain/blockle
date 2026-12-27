// zkas_ffi.dart — Dart binding to the native ZKas shielded engine
// (`zkas-mobile-ffi`, a Rust static lib over `kaspa-shielded-core`).
//
// ZKas is a shielded-by-default (Orchard / Halo 2) coin: its address
// derivation, note scanning, and spend proving CANNOT be done in Dart. So —
// uniquely among this wallet's chains — ZKas runs its crypto on-device through
// this FFI, the Zashi/librustzcash model. The seed never leaves the device;
// this is fully non-custodial.
//
// Loading:
//   * iOS      — the static lib is linked into Runner, so symbols live in the
//                process image → DynamicLibrary.process().
//   * Android  — libzkas_mobile_ffi.so bundled in the APK.
//   * Tests    — ZKAS_FFI_DYLIB points at the host-built dylib.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _AddrFromSeedC = Pointer<Utf8> Function(Pointer<Uint8>, IntPtr);
typedef _AddrFromSeedDart = Pointer<Utf8> Function(Pointer<Uint8>, int);
typedef _StringFreeC = Void Function(Pointer<Utf8>);
typedef _StringFreeDart = void Function(Pointer<Utf8>);
// KAS transparent send: (root, root_len, request_json) -> submit JSON (or null).
typedef _KaspaSendC = Pointer<Utf8> Function(Pointer<Uint8>, IntPtr, Pointer<Utf8>);
typedef _KaspaSendDart = Pointer<Utf8> Function(Pointer<Uint8>, int, Pointer<Utf8>);

// On-device shielded balance scanner (opaque handle). The viewing key is
// derived natively from the root seed — it never enters Dart and never leaves
// the device, so scanning stays fully non-custodial.
typedef _ScannerNewC = Pointer<Void> Function(Pointer<Uint8>, IntPtr);
typedef _ScannerNewDart = Pointer<Void> Function(Pointer<Uint8>, int);
typedef _IngestSegmentC = Int32 Function(Pointer<Void>, Pointer<Uint8>, IntPtr, Uint64);
typedef _IngestSegmentDart = int Function(Pointer<Void>, Pointer<Uint8>, int, int);
typedef _IngestPageC = Int32 Function(Pointer<Void>, Pointer<Uint8>, IntPtr);
typedef _IngestPageDart = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _ScannerBalanceC = Uint64 Function(Pointer<Void>);
typedef _ScannerBalanceDart = int Function(Pointer<Void>);
typedef _ScannerFreeC = Void Function(Pointer<Void>);
typedef _ScannerFreeDart = void Function(Pointer<Void>);

// Resume: restore a scanner from a persisted checkpoint blob, serialize the
// current state back out, and read the tree position for verification against
// the manifest frontier. See the "streaming scan API" docs below.
typedef _ScannerFromCpC = Pointer<Void> Function(
    Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr);
typedef _ScannerFromCpDart = Pointer<Void> Function(
    Pointer<Uint8>, int, Pointer<Uint8>, int);
typedef _ScannerCheckpointC = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<IntPtr>);
typedef _ScannerCheckpointDart = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<IntPtr>);
typedef _BytesFreeC = Void Function(Pointer<Uint8>, IntPtr);
typedef _BytesFreeDart = void Function(Pointer<Uint8>, int);
typedef _ScannerTreeSizeC = Uint64 Function(Pointer<Void>);
typedef _ScannerTreeSizeDart = int Function(Pointer<Void>);
typedef _ScannerFrontierLeafC = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _ScannerFrontierLeafDart = int Function(Pointer<Void>, Pointer<Uint8>);

// Watch-only (full viewing key) — for BACKGROUND balance sync. Derive the 96-
// byte FVK once from the root (foreground), store only that, and scan with it
// while the device is locked. The FVK can see the balance but cannot spend.
typedef _FvkFromRootC = Int32 Function(Pointer<Uint8>, IntPtr, Pointer<Uint8>);
typedef _FvkFromRootDart = int Function(Pointer<Uint8>, int, Pointer<Uint8>);
typedef _ScannerFromFvkC = Pointer<Void> Function(Pointer<Uint8>, IntPtr);
typedef _ScannerFromFvkDart = Pointer<Void> Function(Pointer<Uint8>, int);
typedef _ScannerFromFvkCpC = Pointer<Void> Function(
    Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr);
typedef _ScannerFromFvkCpDart = Pointer<Void> Function(
    Pointer<Uint8>, int, Pointer<Uint8>, int);

// Wallet BIRTHDAY: start a scanner at a signed manifest frontier (size + 32-byte
// leaf + flattened 32-byte ommers), skipping all history before it. Same arg
// shape for the seed and the watch-only (FVK) paths: (cred, credLen, size, leaf,
// ommers, ommersCount).
typedef _ScannerFromFrontierC = Pointer<Void> Function(
    Pointer<Uint8>, IntPtr, Uint64, Pointer<Uint8>, Pointer<Uint8>, IntPtr);
typedef _ScannerFromFrontierDart = Pointer<Void> Function(
    Pointer<Uint8>, int, int, Pointer<Uint8>, Pointer<Uint8>, int);

// Read a segment's last-block (daa, timestamp_ms) — two anchors map a "funded
// since" date to a birthday start segment with no assumed block rate.
typedef _SegAnchorC = Int32 Function(
    Pointer<Uint8>, IntPtr, Uint64, Pointer<Uint64>, Pointer<Uint64>);
typedef _SegAnchorDart = int Function(
    Pointer<Uint8>, int, int, Pointer<Uint64>, Pointer<Uint64>);

// ---- shielded SEND (piece A, circuit build only) --------------------------
// All OPTIONAL: an engine build without the `circuit` feature exports none of
// them, so each binds null and `hasShieldedSend` reads false (the UI then hides
// shielded send rather than the whole adapter failing).
typedef _ProvingWarmC = Int32 Function();
typedef _ProvingWarmDart = int Function();
// (handle, matured_leaves) -> JSON [{position,value}]
typedef _SpendableNotesC = Pointer<Utf8> Function(Pointer<Void>, Uint64);
typedef _SpendableNotesDart = Pointer<Utf8> Function(Pointer<Void>, int);
// (handle) -> JSON {tree_size,frontier_leaf,root}
typedef _AnchorInfoC = Pointer<Utf8> Function(Pointer<Void>);
typedef _AnchorInfoDart = Pointer<Utf8> Function(Pointer<Void>);
// (handle, request_json) -> JSON {selected_positions,fee,change,total_in,enough} | {error}
typedef _EstimateC = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _EstimateDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
// (handle, root, root_len, request_json) -> JSON {bundle_hex,txid,positions,fee,outflow} | {error}
typedef _BuildSendC = Pointer<Utf8> Function(
    Pointer<Void>, Pointer<Uint8>, IntPtr, Pointer<Utf8>);
typedef _BuildSendDart = Pointer<Utf8> Function(
    Pointer<Void>, Pointer<Uint8>, int, Pointer<Utf8>);
// (handle, positions_json, txid_hex, submitted_daa, outflow) -> parked count | neg err
typedef _MarkSpentC = Int32 Function(
    Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Uint64, Uint64);
typedef _MarkSpentDart = int Function(
    Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int, int);
// ---- park-reclaim lifecycle -----------------------------------------------
typedef _LastDaaC = Uint64 Function(Pointer<Void>);
typedef _LastDaaDart = int Function(Pointer<Void>);
// (handle, now_daa, max_age_daa) -> JSON (expiring: [txid]; settle/reclaim: see below)
typedef _ReclaimReadC = Pointer<Utf8> Function(Pointer<Void>, Uint64, Uint64);
typedef _ReclaimReadDart = Pointer<Utf8> Function(Pointer<Void>, int, int);
// (handle, txid_hex, since_daa) -> renewed count | neg err
typedef _RenewC = Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint64);
typedef _RenewDart = int Function(Pointer<Void>, Pointer<Utf8>, int);

/// One hash-checked segment to feed the scanner, in manifest order.
class ZkasSegment {
  const ZkasSegment(this.index, this.bytes);
  final int index;
  final Uint8List bytes;
}

/// Thin, safe wrapper over the native engine. Phase 1 exposes address
/// derivation; scan + prove bind here in later phases.
class ZkasFfi {
  ZkasFfi(DynamicLibrary lib)
      : _addressFromSeed = lib.lookupFunction<_AddrFromSeedC, _AddrFromSeedDart>(
            'zkas_address_from_seed'),
        _addressFromRootSeed =
            lib.lookupFunction<_AddrFromSeedC, _AddrFromSeedDart>(
                'zkas_address_from_root_seed'),
        _kaspaAddressFromRootSeed =
            lib.lookupFunction<_AddrFromSeedC, _AddrFromSeedDart>(
                'zkas_kaspa_address_from_root_seed'),
        _stringFree =
            lib.lookupFunction<_StringFreeC, _StringFreeDart>('zkas_string_free'),
        // OPTIONAL: KAS transparent send (absent on engine builds before it).
        _kaspaBuildSignedTx = lib.providesSymbol('zkas_kaspa_build_signed_tx')
            ? lib.lookupFunction<_KaspaSendC, _KaspaSendDart>('zkas_kaspa_build_signed_tx')
            : null,
        _scannerNewFromRoot =
            lib.lookupFunction<_ScannerNewC, _ScannerNewDart>(
                'zkas_scanner_new_from_root'),
        _scannerIngestSegment =
            lib.lookupFunction<_IngestSegmentC, _IngestSegmentDart>(
                'zkas_scanner_ingest_segment'),
        _scannerIngestPage = lib.providesSymbol('zkas_scanner_ingest_page')
            ? lib.lookupFunction<_IngestPageC, _IngestPageDart>(
                'zkas_scanner_ingest_page')
            : null,
        _scannerBalance =
            lib.lookupFunction<_ScannerBalanceC, _ScannerBalanceDart>(
                'zkas_scanner_balance'),
        _scannerFree = lib.lookupFunction<_ScannerFreeC, _ScannerFreeDart>(
            'zkas_scanner_free'),
        _scannerFromCheckpoint =
            lib.lookupFunction<_ScannerFromCpC, _ScannerFromCpDart>(
                'zkas_scanner_new_from_root_checkpoint'),
        _scannerCheckpoint =
            lib.lookupFunction<_ScannerCheckpointC, _ScannerCheckpointDart>(
                'zkas_scanner_checkpoint'),
        // OPTIONAL: on-device history is a non-critical add-on. If the linked
        // engine build doesn't export it, bind null rather than throwing from the
        // constructor — otherwise a missing history symbol would break the ENTIRE
        // adapter (address derivation included) and make ZKas AND Kaspa read as
        // "not available". Degrade to "no history", never to "no wallet".
        _scannerHistory = lib.providesSymbol('zkas_scanner_history')
            ? lib.lookupFunction<_ScannerCheckpointC, _ScannerCheckpointDart>(
                'zkas_scanner_history')
            : null,
        _bytesFree =
            lib.lookupFunction<_BytesFreeC, _BytesFreeDart>('zkas_bytes_free'),
        _scannerTreeSize =
            lib.lookupFunction<_ScannerTreeSizeC, _ScannerTreeSizeDart>(
                'zkas_scanner_tree_size'),
        _scannerFrontierLeaf =
            lib.lookupFunction<_ScannerFrontierLeafC, _ScannerFrontierLeafDart>(
                'zkas_scanner_frontier_leaf'),
        _fvkFromRoot = lib.lookupFunction<_FvkFromRootC, _FvkFromRootDart>(
            'zkas_fvk_from_root'),
        _scannerFromFvk =
            lib.lookupFunction<_ScannerFromFvkC, _ScannerFromFvkDart>(
                'zkas_scanner_new_from_fvk'),
        _scannerFromFvkCheckpoint =
            lib.lookupFunction<_ScannerFromFvkCpC, _ScannerFromFvkCpDart>(
                'zkas_scanner_new_from_fvk_checkpoint'),
        _scannerFromRootFrontier =
            lib.lookupFunction<_ScannerFromFrontierC, _ScannerFromFrontierDart>(
                'zkas_scanner_new_from_root_frontier'),
        _scannerFromFvkFrontier =
            lib.lookupFunction<_ScannerFromFrontierC, _ScannerFromFrontierDart>(
                'zkas_scanner_new_from_fvk_frontier'),
        _segAnchor = lib.lookupFunction<_SegAnchorC, _SegAnchorDart>(
            'zkas_segment_time_anchor'),
        // OPTIONAL shielded-send group (circuit build only). Bound null-safe so a
        // scan-only engine build keeps address derivation + balance working.
        _provingWarm = lib.providesSymbol('zkas_proving_warm')
            ? lib.lookupFunction<_ProvingWarmC, _ProvingWarmDart>('zkas_proving_warm')
            : null,
        _spendableNotes = lib.providesSymbol('zkas_scanner_spendable_notes')
            ? lib.lookupFunction<_SpendableNotesC, _SpendableNotesDart>(
                'zkas_scanner_spendable_notes')
            : null,
        _anchorInfo = lib.providesSymbol('zkas_scanner_anchor_info')
            ? lib.lookupFunction<_AnchorInfoC, _AnchorInfoDart>('zkas_scanner_anchor_info')
            : null,
        _estimateSend = lib.providesSymbol('zkas_estimate_send')
            ? lib.lookupFunction<_EstimateC, _EstimateDart>('zkas_estimate_send')
            : null,
        _buildSend = lib.providesSymbol('zkas_build_send')
            ? lib.lookupFunction<_BuildSendC, _BuildSendDart>('zkas_build_send')
            : null,
        _markSpent = lib.providesSymbol('zkas_scanner_mark_spent')
            ? lib.lookupFunction<_MarkSpentC, _MarkSpentDart>('zkas_scanner_mark_spent')
            : null,
        _lastDaa = lib.providesSymbol('zkas_scanner_last_daa')
            ? lib.lookupFunction<_LastDaaC, _LastDaaDart>('zkas_scanner_last_daa')
            : null,
        _expiringSpends = lib.providesSymbol('zkas_scanner_expiring_spends')
            ? lib.lookupFunction<_ReclaimReadC, _ReclaimReadDart>('zkas_scanner_expiring_spends')
            : null,
        _renewSpend = lib.providesSymbol('zkas_scanner_renew_spend')
            ? lib.lookupFunction<_RenewC, _RenewDart>('zkas_scanner_renew_spend')
            : null,
        _settleSeen = lib.providesSymbol('zkas_scanner_settle_seen')
            ? lib.lookupFunction<_ReclaimReadC, _ReclaimReadDart>('zkas_scanner_settle_seen')
            : null,
        _reclaimExpired = lib.providesSymbol('zkas_scanner_reclaim_expired')
            ? lib.lookupFunction<_ReclaimReadC, _ReclaimReadDart>('zkas_scanner_reclaim_expired')
            : null;

  final _AddrFromSeedDart _addressFromSeed;
  final _AddrFromSeedDart _addressFromRootSeed;
  final _AddrFromSeedDart _kaspaAddressFromRootSeed;
  final _StringFreeDart _stringFree;
  final _KaspaSendDart? _kaspaBuildSignedTx;
  final _ScannerNewDart _scannerNewFromRoot;
  final _IngestSegmentDart _scannerIngestSegment;
  final _IngestPageDart? _scannerIngestPage;
  final _ScannerBalanceDart _scannerBalance;
  final _ScannerFreeDart _scannerFree;
  final _ScannerFromCpDart _scannerFromCheckpoint;
  final _ScannerCheckpointDart _scannerCheckpoint;
  final _ScannerCheckpointDart? _scannerHistory;
  final _BytesFreeDart _bytesFree;
  final _ScannerTreeSizeDart _scannerTreeSize;
  final _ScannerFrontierLeafDart _scannerFrontierLeaf;
  final _FvkFromRootDart _fvkFromRoot;
  final _ScannerFromFvkDart _scannerFromFvk;
  final _ScannerFromFvkCpDart _scannerFromFvkCheckpoint;
  final _ScannerFromFrontierDart _scannerFromRootFrontier;
  final _ScannerFromFrontierDart _scannerFromFvkFrontier;
  final _SegAnchorDart _segAnchor;
  final _ProvingWarmDart? _provingWarm;
  final _SpendableNotesDart? _spendableNotes;
  final _AnchorInfoDart? _anchorInfo;
  final _EstimateDart? _estimateSend;
  final _BuildSendDart? _buildSend;
  final _MarkSpentDart? _markSpent;
  final _LastDaaDart? _lastDaa;
  final _ReclaimReadDart? _expiringSpends;
  final _RenewDart? _renewSpend;
  final _ReclaimReadDart? _settleSeen;
  final _ReclaimReadDart? _reclaimExpired;

  /// Whether the linked engine exports on-device history (zkas_scanner_history).
  /// False on an engine build that predates it — history degrades to empty.
  bool get hasHistory => _scannerHistory != null;

  static ZkasFfi? _instance;

  /// Process-wide instance, opened lazily. Throws only if the native lib is
  /// absent (misconfigured build) — callers treat that as "ZKas unavailable".
  static ZkasFfi get instance => _instance ??= ZkasFfi(_open());

  static DynamicLibrary _open() {
    final override = Platform.environment['ZKAS_FFI_DYLIB'];
    if (override != null && override.isNotEmpty) {
      return DynamicLibrary.open(override);
    }
    if (Platform.isAndroid) return DynamicLibrary.open('libzkas_mobile_ffi.so');
    if (Platform.isIOS) {
      // The engine is a LINKED dynamic framework, so its symbols are in the
      // process image from launch. Prefer process() — it is isolate-safe (the
      // balance scan runs on a spawned isolate, where resolving the @rpath
      // framework PATH is unreliable, so loading by path there fails and the
      // scan showed "unavailable"). Fall back to the path only if process()
      // somehow lacks the symbols.
      final p = DynamicLibrary.process();
      if (p.providesSymbol('zkas_address_from_root_seed')) return p;
      return DynamicLibrary.open('ZkasMobile.framework/ZkasMobile');
    }
    // macOS host tests / desktop: symbols in the process image.
    return DynamicLibrary.process();
  }

  /// Derive the mainnet `zkas:` address from a raw 32-byte Orchard seed.
  /// (Low-level; wallets use [addressFromRootSeed].)
  String addressFromSeed(Uint8List seed) {
    if (seed.length != 32) {
      throw ArgumentError('ZKas seed must be exactly 32 bytes');
    }
    return _derive(_addressFromSeed, seed);
  }

  /// Derive the mainnet `zkas:` receiving address from the wallet's BIP39 root
  /// seed (Derivation A, defined once in the native lib). This is what the
  /// wallet calls — non-custodial: the root is copied into native memory for
  /// the call only and is never persisted or transmitted.
  String addressFromRootSeed(Uint8List rootSeed) {
    if (rootSeed.isEmpty) {
      throw ArgumentError('ZKas root seed must not be empty');
    }
    return _derive(_addressFromRootSeed, rootSeed);
  }

  /// Derive the mainnet `kaspa:` (KAS) receiving address from the wallet's
  /// BIP39 root seed. Kaspa is transparent (standard BIP32 secp256k1); same
  /// native lib, no Halo 2.
  String kaspaAddressFromRootSeed(Uint8List rootSeed) {
    if (rootSeed.isEmpty) {
      throw ArgumentError('Kaspa root seed must not be empty');
    }
    return _derive(_kaspaAddressFromRootSeed, rootSeed);
  }

  /// Whether the linked engine exports the KAS transparent send.
  bool get hasKaspaSend => _kaspaBuildSignedTx != null;

  /// Build + sign a transparent KAS transaction on-device. [requestJson] is
  /// `{"recipient","amount","fee","utxos":[{txid,index,amount,daa,isCoinbase}]}`.
  /// Returns the submit-ready RpcTransaction JSON, or null on any failure
  /// (unsupported engine build, bad request, insufficient funds, bad recipient).
  String? kaspaBuildSignedTx(Uint8List rootSeed, String requestJson) {
    final fn = _kaspaBuildSignedTx;
    if (fn == null || rootSeed.isEmpty) return null;
    final buf = malloc<Uint8>(rootSeed.length);
    final req = requestJson.toNativeUtf8();
    try {
      buf.asTypedList(rootSeed.length).setAll(0, rootSeed);
      final out = fn(buf, rootSeed.length, req);
      if (out == nullptr) return null;
      try {
        return out.toDartString();
      } finally {
        _stringFree(out);
      }
    } finally {
      malloc.free(buf);
      malloc.free(req);
    }
  }

  String _derive(_AddrFromSeedDart fn, Uint8List input) {
    final buf = malloc<Uint8>(input.length);
    try {
      buf.asTypedList(input.length).setAll(0, input);
      final out = fn(buf, input.length);
      if (out == nullptr) {
        throw StateError('ZKas address derivation failed');
      }
      try {
        return out.toDartString();
      } finally {
        _stringFree(out);
      }
    } finally {
      malloc.free(buf);
    }
  }

  // ---- streaming scan API --------------------------------------------------
  //
  // The scan is INCREMENTAL by design so the device never holds the whole
  // shielded chain in memory at once (that was the OOM/crash on long chains):
  //   newScanner → ingestSegment × N (each native buffer freed immediately)
  //            → scannerBalance → freeScanner.
  // The caller streams one hash-checked segment at a time into a background
  // isolate, so peak memory is ~one segment plus the scanner's own note set —
  // not O(chain). The viewing key is derived inside the native lib from the
  // root; it never surfaces in Dart.

  /// Create a native scanner for the wallet whose viewing key derives from
  /// [rootSeed]. The caller MUST pair this with [freeScanner]. CPU/memory-heavy
  /// work happens in [ingestSegment]; run the whole lifecycle on a background
  /// isolate. Throws if the seed is rejected.
  Pointer<Void> newScanner(Uint8List rootSeed) {
    final rootBuf = malloc<Uint8>(rootSeed.length);
    try {
      rootBuf.asTypedList(rootSeed.length).setAll(0, rootSeed);
      final handle = _scannerNewFromRoot(rootBuf, rootSeed.length);
      if (handle == nullptr) {
        throw StateError('ZKas scanner init failed (invalid root seed)');
      }
      return handle;
    } finally {
      malloc.free(rootBuf);
    }
  }

  /// Feed ONE hash-checked segment (manifest order) into [handle]. The native
  /// copy is freed the instant the native call returns, so Dart holds at most
  /// one segment's ciphertext at a time — this is what keeps a long-chain scan
  /// from exhausting device memory. Throws on a non-zero native rc.
  void ingestSegment(Pointer<Void> handle, Uint8List bytes, int index) {
    final buf = malloc<Uint8>(bytes.length);
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      final rc = _scannerIngestSegment(handle, buf, bytes.length, index);
      if (rc != 0) {
        // -1 null handle, -2 decode/network/index mismatch.
        throw StateError('ZKas segment $index rejected (rc=$rc)');
      }
    } finally {
      malloc.free(buf);
    }
  }

  /// Whether the linked engine exports the gateway page-ingest entrypoint.
  bool get hasIngestPage => _scannerIngestPage != null;

  /// Ingest ONE recent gateway page (the `chain_files::encode_page` bytes the
  /// chain gateway serves at `/blocks?after=<hash>`) — the live blocks past the
  /// manifest tip that advance the tree toward the chain tip so a matured anchor
  /// lands inside the consensus maturity window. Returns the native rc:
  /// 0 = clean ingest, 1 = the page was REORGED (nothing ingested; resync from the
  /// signed manifest). Throws on a null handle (-1) or a decode error (-2), or if
  /// the engine build lacks the symbol.
  int ingestPage(Pointer<Void> handle, Uint8List bytes) {
    final fn = _scannerIngestPage;
    if (fn == null) {
      throw StateError('this engine build lacks shielded page ingest');
    }
    final buf = malloc<Uint8>(bytes.length);
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      final rc = fn(handle, buf, bytes.length);
      if (rc < 0) throw StateError('ZKas page rejected (rc=$rc)');
      return rc;
    } finally {
      malloc.free(buf);
    }
  }

  /// The confirmed balance (sompi) accumulated so far by [handle].
  int scannerBalance(Pointer<Void> handle) => _scannerBalance(handle);

  /// Release a scanner created by [newScanner]. Safe to call once.
  void freeScanner(Pointer<Void> handle) => _scannerFree(handle);

  // ---- resume (checkpoint) API ---------------------------------------------
  //
  // A balance refresh used to re-ingest the WHOLE chain from segment 0 — trial-
  // decrypting every historical note again. These let the caller persist the
  // scanner's state after a scan and resume from it next time, ingesting only
  // the new segments. The restore re-hashes the tree from the blob (cheap, no
  // decryption, no network); the caller verifies the restored position against
  // the manifest's signed frontier ([scannerTreeSize]/[scannerFrontierLeaf])
  // before trusting it, and falls back to a full rescan on any mismatch.

  /// Restore a scanner for [rootSeed] from a [checkpoint] blob produced by
  /// [checkpointScanner]. Returns null when the blob is malformed or an
  /// incompatible format version — the caller MUST then do a full rescan, never
  /// trust a partial result. Pair a non-null result with [freeScanner].
  Pointer<Void>? newScannerFromCheckpoint(
      Uint8List rootSeed, Uint8List checkpoint) {
    final rootBuf = malloc<Uint8>(rootSeed.length);
    final cpBuf = malloc<Uint8>(checkpoint.isEmpty ? 1 : checkpoint.length);
    try {
      rootBuf.asTypedList(rootSeed.length).setAll(0, rootSeed);
      if (checkpoint.isNotEmpty) {
        cpBuf.asTypedList(checkpoint.length).setAll(0, checkpoint);
      }
      final h = _scannerFromCheckpoint(
          rootBuf, rootSeed.length, cpBuf, checkpoint.length);
      return h == nullptr ? null : h;
    } finally {
      malloc.free(rootBuf);
      malloc.free(cpBuf);
    }
  }

  /// Serialize [handle]'s full state to a self-contained checkpoint blob (copied
  /// into Dart memory; the native buffer is freed before returning).
  Uint8List checkpointScanner(Pointer<Void> handle) {
    final lenOut = malloc<IntPtr>();
    try {
      final ptr = _scannerCheckpoint(handle, lenOut);
      if (ptr == nullptr) {
        throw StateError('ZKas checkpoint serialization failed');
      }
      final len = lenOut.value;
      try {
        // Copy out of native memory before freeing it.
        return Uint8List.fromList(ptr.asTypedList(len));
      } finally {
        _bytesFree(ptr, len);
      }
    } finally {
      malloc.free(lenOut);
    }
  }

  /// Dump the scanner's recorded shielded history blob (see `zkas_scanner_history`
  /// / `Scanner::history_blob`). Returns the raw bytes (u32 count + fixed 65-byte
  /// records); an empty/`[0,0,0,0]` result just means no history this session.
  Uint8List scannerHistory(Pointer<Void> handle) {
    final fn = _scannerHistory;
    if (fn == null) return Uint8List(0); // engine build without history support
    final lenOut = malloc<IntPtr>();
    try {
      final ptr = fn(handle, lenOut);
      if (ptr == nullptr) return Uint8List(0);
      final len = lenOut.value;
      try {
        return Uint8List.fromList(ptr.asTypedList(len));
      } finally {
        _bytesFree(ptr, len);
      }
    } finally {
      malloc.free(lenOut);
    }
  }

  /// The note-commitment tree size (leaf count) folded into [handle] so far.
  /// Compare with the manifest segment's `to.size` to verify a resumed scanner.
  int scannerTreeSize(Pointer<Void> handle) => _scannerTreeSize(handle);

  /// The rightmost appended leaf (32 bytes), or null when the tree is empty.
  /// Compare with the manifest segment's `to.leaf` to verify a resumed scanner.
  Uint8List? scannerFrontierLeaf(Pointer<Void> handle) {
    final out = malloc<Uint8>(32);
    try {
      final rc = _scannerFrontierLeaf(handle, out);
      if (rc != 0) return null;
      return Uint8List.fromList(out.asTypedList(32));
    } finally {
      malloc.free(out);
    }
  }

  // ---- watch-only (full viewing key) for background sync -------------------

  /// Derive the wallet's 96-byte full viewing key from the BIP39 [rootSeed]. A
  /// WATCH-ONLY credential: it sees the shielded balance but cannot spend, so it
  /// can be stored for background sync without exposing the spending seed.
  Uint8List fvkFromRoot(Uint8List rootSeed) {
    final rootBuf = malloc<Uint8>(rootSeed.length);
    final out = malloc<Uint8>(96);
    try {
      rootBuf.asTypedList(rootSeed.length).setAll(0, rootSeed);
      final rc = _fvkFromRoot(rootBuf, rootSeed.length, out);
      if (rc != 0) throw StateError('ZKas FVK derivation failed');
      return Uint8List.fromList(out.asTypedList(96));
    } finally {
      malloc.free(rootBuf);
      malloc.free(out);
    }
  }

  /// Build a WATCH-ONLY scanner from a 96-byte full viewing key. null on an
  /// invalid FVK. Pair a non-null result with [freeScanner].
  Pointer<Void>? newScannerFromFvk(Uint8List fvk) {
    final buf = malloc<Uint8>(fvk.isEmpty ? 1 : fvk.length);
    try {
      if (fvk.isNotEmpty) buf.asTypedList(fvk.length).setAll(0, fvk);
      final h = _scannerFromFvk(buf, fvk.length);
      return h == nullptr ? null : h;
    } finally {
      malloc.free(buf);
    }
  }

  /// Resume a WATCH-ONLY scan from a 96-byte full viewing key + a [checkpoint]
  /// blob. null when the blob is malformed/incompatible (caller → full rescan).
  Pointer<Void>? newScannerFromFvkCheckpoint(Uint8List fvk, Uint8List checkpoint) {
    final fvkBuf = malloc<Uint8>(fvk.isEmpty ? 1 : fvk.length);
    final cpBuf = malloc<Uint8>(checkpoint.isEmpty ? 1 : checkpoint.length);
    try {
      if (fvk.isNotEmpty) fvkBuf.asTypedList(fvk.length).setAll(0, fvk);
      if (checkpoint.isNotEmpty) {
        cpBuf.asTypedList(checkpoint.length).setAll(0, checkpoint);
      }
      final h = _scannerFromFvkCheckpoint(
          fvkBuf, fvk.length, cpBuf, checkpoint.length);
      return h == nullptr ? null : h;
    } finally {
      malloc.free(fvkBuf);
      malloc.free(cpBuf);
    }
  }

  // ---- wallet birthday (fast-sync start) -----------------------------------
  //
  // Begin a scan at a signed manifest frontier instead of genesis, so the device
  // never downloads/decrypts/hashes the history before it. For a brand-new wallet
  // the birthday is the current tip (→ instant); for a restore it is the frontier
  // of the segment covering the user's "funded from" date. Balance built from a
  // birthday equals a full genesis scan (engine-guaranteed: witnesses root to the
  // tip from the birthday frontier's left siblings).

  /// Build a scanner for [rootSeed] starting at the birthday frontier
  /// ([size]/[leaf]/[ommers] from the manifest segment's signed `to`). [size] 0
  /// means genesis (no birthday). Returns null on an inconsistent frontier — the
  /// caller MUST then full-scan from genesis, never trust a wrong balance. Pair a
  /// non-null result with [freeScanner].
  Pointer<Void>? newScannerFromRootFrontier(
          Uint8List rootSeed, int size, Uint8List? leaf, List<Uint8List> ommers) =>
      _fromFrontier(_scannerFromRootFrontier, rootSeed, size, leaf, ommers);

  /// Watch-only ([fvk]) birthday start — the background-sync form of
  /// [newScannerFromRootFrontier].
  Pointer<Void>? newScannerFromFvkFrontier(
          Uint8List fvk, int size, Uint8List? leaf, List<Uint8List> ommers) =>
      _fromFrontier(_scannerFromFvkFrontier, fvk, size, leaf, ommers);

  Pointer<Void>? _fromFrontier(_ScannerFromFrontierDart fn, Uint8List cred,
      int size, Uint8List? leaf, List<Uint8List> ommers) {
    if (size > 0 && (leaf == null || leaf.length != 32)) return null;
    final credBuf = malloc<Uint8>(cred.isEmpty ? 1 : cred.length);
    final leafBuf = malloc<Uint8>(32);
    final omBuf = malloc<Uint8>(ommers.isEmpty ? 1 : ommers.length * 32);
    try {
      if (cred.isNotEmpty) credBuf.asTypedList(cred.length).setAll(0, cred);
      if (size > 0) leafBuf.asTypedList(32).setAll(0, leaf!);
      if (ommers.isNotEmpty) {
        final omView = omBuf.asTypedList(ommers.length * 32);
        for (var i = 0; i < ommers.length; i++) {
          if (ommers[i].length != 32) return null;
          omView.setAll(i * 32, ommers[i]);
        }
      }
      final h = fn(
        credBuf,
        cred.length,
        size,
        size > 0 ? leafBuf : nullptr,
        ommers.isEmpty ? nullptr : omBuf,
        ommers.length,
      );
      return h == nullptr ? null : h;
    } finally {
      malloc.free(credBuf);
      malloc.free(leafBuf);
      malloc.free(omBuf);
    }
  }

  /// The `(daa, timestampMs)` of the last block of hash-checked segment [index],
  /// or null on a decode failure. Two anchors (segment 0 + the tip segment) give
  /// an exact daa↔time line for mapping a "funded since" date to a start segment.
  ({int daa, int tsMs})? segmentTimeAnchor(Uint8List bytes, int index) {
    final outDaa = malloc<Uint64>();
    final outTs = malloc<Uint64>();
    final buf = malloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    try {
      if (bytes.isNotEmpty) buf.asTypedList(bytes.length).setAll(0, bytes);
      final rc = _segAnchor(buf, bytes.length, index, outDaa, outTs);
      if (rc != 0) return null;
      return (daa: outDaa.value, tsMs: outTs.value);
    } finally {
      malloc.free(outDaa);
      malloc.free(outTs);
      malloc.free(buf);
    }
  }

  /// Scan the shielded chain for the wallet whose ZKas address derives from
  /// [rootSeed], returning the confirmed balance in sompi (1 ZKAS = 1e8).
  ///
  /// Convenience wrapper over the streaming API for callers that already hold
  /// every segment in memory (host tests). SYNCHRONOUS and CPU-heavy
  /// (trial-decrypts every note; O(chain)) — run it on a background isolate.
  int scanConfirmedBalanceSompi(Uint8List rootSeed, List<ZkasSegment> segments) {
    final handle = newScanner(rootSeed);
    try {
      for (final seg in segments) {
        ingestSegment(handle, seg.bytes, seg.index);
      }
      return scannerBalance(handle);
    } finally {
      freeScanner(handle);
    }
  }

  // ---- shielded SEND (piece A) ---------------------------------------------
  //
  // Non-custodial, the Zashi/librustzcash model: the device selects its own
  // notes, builds their matured-anchor witnesses, and Halo 2-proves the spend
  // locally. buildSend PROVES and returns the wire bytes + txid but moves no
  // coins and changes no wallet state; the caller submits the bundle itself,
  // then markSpent parks the inputs so a second send can't re-select them. If
  // the submit never lands, the periodic reclaim pass returns them to spendable.
  //
  // CONCURRENCY: the scanner handle is a single mutable pointer. buildSend /
  // markSpent / reclaim must be serialized per wallet (a lock in the caller),
  // never run against a handle another isolate is mutating.

  /// Whether the linked engine ships the on-device shielded-send + reclaim API
  /// (the `circuit` build). False on a scan-only build — the UI hides send.
  bool get hasShieldedSend =>
      _buildSend != null &&
      _markSpent != null &&
      _spendableNotes != null &&
      _reclaimExpired != null &&
      _lastDaa != null;

  /// Warm the process-wide Orchard proving key (multi-second Halo 2 keygen) off
  /// the UI thread at unlock, so the first real send doesn't pay for it. No-op
  /// on a scan-only build.
  void provingWarm() => _provingWarm?.call();

  /// `(position, value)` of every note spendable against a matured anchor of
  /// [maturedLeaves]. Empty on a scan-only build.
  List<({int position, int value})> spendableNotes(
      Pointer<Void> handle, int maturedLeaves) {
    final fn = _spendableNotes;
    if (fn == null) return const [];
    final list = _readJson(fn(handle, maturedLeaves));
    if (list is! List) return const [];
    return [
      for (final e in list)
        (position: (e['position'] as num).toInt(), value: (e['value'] as num).toInt()),
    ];
  }

  /// The scanner's current tip tree `{tree_size, frontier_leaf, root}`, so the
  /// send flow can cross-check its signed-manifest anchor before proving. Null on
  /// a scan-only build or a null result.
  Map<String, dynamic>? anchorInfo(Pointer<Void> handle) {
    final fn = _anchorInfo;
    if (fn == null) return null;
    final v = _readJson(fn(handle));
    return v is Map<String, dynamic> ? v : null;
  }

  /// Estimate a send without proving. Returns the parsed JSON map — either
  /// `{selected_positions, fee, change, total_in, enough}` or `{error}` (the real
  /// reason). `{error:'shielded send unavailable'}` on a scan-only build.
  Map<String, dynamic> estimateSend(Pointer<Void> handle, String requestJson) {
    final fn = _estimateSend;
    if (fn == null) return {'error': 'shielded send unavailable in this build'};
    final req = requestJson.toNativeUtf8();
    try {
      final v = _readJson(fn(handle, req));
      return v is Map<String, dynamic> ? v : {'error': 'malformed estimate result'};
    } finally {
      malloc.free(req);
    }
  }

  /// Prove + sign a shielded send. [rootSeed] is the BIP39 root (the spending
  /// key source, copied into native memory for the call only). Returns the parsed
  /// JSON map — `{bundle_hex, txid, positions, fee, outflow}` on success, or
  /// `{error}` with the real reason. Moves no coins; the caller submits then parks.
  Map<String, dynamic> buildSend(
      Pointer<Void> handle, Uint8List rootSeed, String requestJson) {
    final fn = _buildSend;
    if (fn == null) return {'error': 'shielded send unavailable in this build'};
    final rootBuf = malloc<Uint8>(rootSeed.isEmpty ? 1 : rootSeed.length);
    final req = requestJson.toNativeUtf8();
    try {
      if (rootSeed.isNotEmpty) rootBuf.asTypedList(rootSeed.length).setAll(0, rootSeed);
      // Native order: (handle, root, root_len, request_json).
      final v = _readJson(fn(handle, rootBuf, rootSeed.length, req));
      return v is Map<String, dynamic> ? v : {'error': 'malformed build result'};
    } finally {
      // Wipe the copied root before freeing (defence in depth).
      final n = rootSeed.isEmpty ? 1 : rootSeed.length;
      rootBuf.asTypedList(n).fillRange(0, n, 0);
      malloc.free(rootBuf);
      malloc.free(req);
    }
  }

  /// Park [positions] as spent under [txidHex], expiry clock starting at
  /// [submittedDaa] (MUST be > 0 — a real tip/anchor DAA), recording [outflow]
  /// (amount + fee) so the input remainder returns as change. Returns the number
  /// of notes actually parked (compare to positions.length to catch a mismatch),
  /// or negative on error (-1 null handle, -2 bad arg, -3 DAA 0). -99 on a
  /// scan-only build.
  int markSpent(Pointer<Void> handle, List<int> positions, String txidHex,
      int submittedDaa, int outflow) {
    final fn = _markSpent;
    if (fn == null) return -99;
    final pj = jsonEncode(positions).toNativeUtf8();
    final tj = txidHex.toNativeUtf8();
    try {
      return fn(handle, pj, tj, submittedDaa, outflow);
    } finally {
      malloc.free(pj);
      malloc.free(tj);
    }
  }

  /// The wallet's DAA clock (highest folded block score), used as `now_daa` for
  /// the reclaim pass. 0 on a scan-only build or a wallet that saw no dated meta.
  int lastDaa(Pointer<Void> handle) => _lastDaa?.call(handle) ?? 0;

  /// Txid hex of pending spends older than [maxAgeDaa] (against [nowDaa]) that a
  /// reclaim would hand back. Ask the node about each before reclaiming.
  List<String> expiringSpends(Pointer<Void> handle, int nowDaa, int maxAgeDaa) {
    final fn = _expiringSpends;
    if (fn == null) return const [];
    final v = _readJson(fn(handle, nowDaa, maxAgeDaa));
    return v is List ? [for (final e in v) e as String] : const [];
  }

  /// Restart the expiry clock of pending spends of [txidHex] at [sinceDaa] (a tx
  /// the node still holds in its mempool). Returns how many renewed, or negative.
  int renewSpend(Pointer<Void> handle, String txidHex, int sinceDaa) {
    final fn = _renewSpend;
    if (fn == null) return -99;
    final tj = txidHex.toNativeUtf8();
    try {
      return fn(handle, tj, sinceDaa);
    } finally {
      malloc.free(tj);
    }
  }

  /// Drop (as truly spent, NOT reclaimed) expired spends the chain already
  /// claimed. Call right before [reclaimExpired]. Returns `(txid, value)` list.
  List<({String txid, int value})> settleSeen(
      Pointer<Void> handle, int nowDaa, int maxAgeDaa) {
    final fn = _settleSeen;
    if (fn == null) return const [];
    return _txidValueList(fn(handle, nowDaa, maxAgeDaa));
  }

  /// Return expired pending spends to the spendable set. Call ONLY when caught up
  /// to tip, and AFTER [settleSeen] + renewing any tx still in a mempool. Returns
  /// the reclaimed `(txid, value)` list and the current pending-change total.
  ({List<({String txid, int value})> reclaimed, int pendingChange}) reclaimExpired(
      Pointer<Void> handle, int nowDaa, int maxAgeDaa) {
    final fn = _reclaimExpired;
    if (fn == null) return (reclaimed: const [], pendingChange: 0);
    final v = _readJson(fn(handle, nowDaa, maxAgeDaa));
    if (v is! Map) return (reclaimed: const [], pendingChange: 0);
    final rec = v['reclaimed'];
    final list = rec is List
        ? [
            for (final e in rec)
              (txid: e['txid'] as String, value: (e['value'] as num).toInt()),
          ]
        : <({String txid, int value})>[];
    return (reclaimed: list, pendingChange: (v['pending_change'] as num?)?.toInt() ?? 0);
  }

  /// Run the full park-reclaim pass in the fund-safe order, given [stillInMempool]
  /// — the subset of [expiringSpends] the node confirms it still holds (the caller
  /// does that network check). Order: settle chain-spent → renew in-mempool →
  /// reclaim the rest. Returns the reclaimed `(txid, value)` list. Caller MUST
  /// hold the per-wallet lock and only call this when caught up to tip.
  List<({String txid, int value})> reclaimPass(
    Pointer<Void> handle, {
    required int nowDaa,
    required int maxAgeDaa,
    required Set<String> stillInMempool,
  }) {
    if (!hasShieldedSend) return const [];
    // 1) notes the chain already spent but our scan missed → dropped, not reclaimed.
    settleSeen(handle, nowDaa, maxAgeDaa);
    // 2) a tx still in a mempool is NOT lost → restart its clock so it's skipped.
    for (final txid in stillInMempool) {
      renewSpend(handle, txid, nowDaa);
    }
    // 3) everything else that's expired → back to spendable.
    return reclaimExpired(handle, nowDaa, maxAgeDaa).reclaimed;
  }

  /// Parse a native JSON C string (freed here) into a Dart value; null → null.
  dynamic _readJson(Pointer<Utf8> p) {
    if (p == nullptr) return null;
    try {
      return jsonDecode(p.toDartString());
    } catch (_) {
      return null;
    } finally {
      _stringFree(p);
    }
  }

  List<({String txid, int value})> _txidValueList(Pointer<Utf8> p) {
    final v = _readJson(p);
    return v is List
        ? [
            for (final e in v)
              (txid: e['txid'] as String, value: (e['value'] as num).toInt()),
          ]
        : const [];
  }
}
