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
            lib.lookupFunction<_StringFreeC, _StringFreeDart>('zkas_string_free');

  final _AddrFromSeedDart _addressFromSeed;
  final _AddrFromSeedDart _addressFromRootSeed;
  final _AddrFromSeedDart _kaspaAddressFromRootSeed;
  final _StringFreeDart _stringFree;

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
    // iOS/macOS: statically linked into the executable image.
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
}
