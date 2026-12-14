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
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _AddrFromSeedC = Pointer<Utf8> Function(Pointer<Uint8>, IntPtr);
typedef _AddrFromSeedDart = Pointer<Utf8> Function(Pointer<Uint8>, int);
typedef _StringFreeC = Void Function(Pointer<Utf8>);
typedef _StringFreeDart = void Function(Pointer<Utf8>);

// On-device shielded balance scanner (opaque handle). The viewing key is
// derived natively from the root seed — it never enters Dart and never leaves
// the device, so scanning stays fully non-custodial.
typedef _ScannerNewC = Pointer<Void> Function(Pointer<Uint8>, IntPtr);
typedef _ScannerNewDart = Pointer<Void> Function(Pointer<Uint8>, int);
typedef _IngestSegmentC = Int32 Function(Pointer<Void>, Pointer<Uint8>, IntPtr, Uint64);
typedef _IngestSegmentDart = int Function(Pointer<Void>, Pointer<Uint8>, int, int);
typedef _ScannerBalanceC = Uint64 Function(Pointer<Void>);
typedef _ScannerBalanceDart = int Function(Pointer<Void>);
typedef _ScannerFreeC = Void Function(Pointer<Void>);
typedef _ScannerFreeDart = void Function(Pointer<Void>);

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
        _scannerNewFromRoot =
            lib.lookupFunction<_ScannerNewC, _ScannerNewDart>(
                'zkas_scanner_new_from_root'),
        _scannerIngestSegment =
            lib.lookupFunction<_IngestSegmentC, _IngestSegmentDart>(
                'zkas_scanner_ingest_segment'),
        _scannerBalance =
            lib.lookupFunction<_ScannerBalanceC, _ScannerBalanceDart>(
                'zkas_scanner_balance'),
        _scannerFree = lib.lookupFunction<_ScannerFreeC, _ScannerFreeDart>(
            'zkas_scanner_free');

  final _AddrFromSeedDart _addressFromSeed;
  final _AddrFromSeedDart _addressFromRootSeed;
  final _AddrFromSeedDart _kaspaAddressFromRootSeed;
  final _StringFreeDart _stringFree;
  final _ScannerNewDart _scannerNewFromRoot;
  final _IngestSegmentDart _scannerIngestSegment;
  final _ScannerBalanceDart _scannerBalance;
  final _ScannerFreeDart _scannerFree;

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

  /// The confirmed balance (sompi) accumulated so far by [handle].
  int scannerBalance(Pointer<Void> handle) => _scannerBalance(handle);

  /// Release a scanner created by [newScanner]. Safe to call once.
  void freeScanner(Pointer<Void> handle) => _scannerFree(handle);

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
}
