// Verifies the Dart↔Rust FFI binding derives ZKas addresses correctly, by
// loading the host-built native lib and checking against the `shielded-pay`
// golden vectors. Run with the dylib path in ZKAS_FFI_DYLIB:
//
//   ZKAS_FFI_DYLIB=/Volumes/ExtremePro/zkas-ios/rusty/target/release/libzkas_mobile_ffi.dylib \
//     flutter test test/zkas_ffi_test.dart
//
// The same Dart code runs on-device against the iOS/Android native lib.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/zkas_ffi.dart';

Uint8List _seedHex(String h) =>
    Uint8List.fromList([for (var i = 0; i < 32; i++) int.parse(h.substring(i * 2, i * 2 + 2), radix: 16)]);

void main() {
  final hasLib = (Platform.environment['ZKAS_FFI_DYLIB'] ?? '').isNotEmpty;

  test('ZKas FFI derives addresses matching shielded-pay golden vectors', () {
    final z = ZkasFfi.instance;
    expect(
      z.addressFromSeed(_seedHex(
          '0000000000000000000000000000000000000000000000000000000000000001')),
      'zkas:pxsej0u09xz5uwk20prcq5r84cfalvz00ku407s70rmscnpu3m6h4hf92twq97wmvw9e0rqj8xd2kms',
    );
    expect(
      z.addressFromSeed(_seedHex(
          '0101010101010101010101010101010101010101010101010101010101010101')),
      'zkas:pyfjy228l6gukj2vwztyq6q88eeyggjhvcuzf2jx8u4lvla42d6x0y3dsgp0wzggcc9cytqxjnct54l',
    );
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');

  test('ZKas FFI derives from the BIP39 root seed (Derivation A, frozen)', () {
    // 64 bytes of 0x2a — matches the Rust frozen vector exactly.
    final root = Uint8List.fromList(List<int>.filled(64, 0x2a));
    expect(
      ZkasFfi.instance.addressFromRootSeed(root),
      'zkas:pyw3hc2jpptqc4uj46nxvykyg5wl4qavudvhscdj5wn4uepdhfzadvsqaglu9ewtr5rferge2tddzct',
    );
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');

  test('Kaspa FFI derives KAS address from the root seed (frozen)', () {
    final root = Uint8List.fromList(List<int>.filled(64, 0x2a));
    expect(
      ZkasFfi.instance.kaspaAddressFromRootSeed(root),
      'kaspa:qzsctk89w3ve84yxpxar0unx3dntjgh94k9y0p5dh76cnhnmumhsgff3wqgs9',
    );
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');

  test('ZKas FFI rejects a wrong-length seed', () {
    expect(() => ZkasFfi.instance.addressFromSeed(Uint8List(16)),
        throwsArgumentError);
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');
}
