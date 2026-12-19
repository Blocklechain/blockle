// End-to-end test of the shielded-BLOCK FFI binding against the host dylib.
//
// Build the dylib first (release), then point the test at it:
//   (cd ../chain && CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_STRIP=false \
//      cargo build -p blockle-shielded-ffi --release)
//   BLOCKLE_SHIELDED_FFI_DYLIB=../chain/target/release/libblockle_shielded_ffi.dylib \
//      flutter test test/shielded_ffi_test.dart
//
// It exercises the exact flow the wallet uses: keygen → address re-derive →
// encrypt a note to the address → scan (trial-decrypt) → build a spend proof.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/shielded_ffi.dart';

void main() {
  final dylib = Platform.environment['BLOCKLE_SHIELDED_FFI_DYLIB'];
  final skip = (dylib == null || dylib.isEmpty)
      ? 'set BLOCKLE_SHIELDED_FFI_DYLIB to the host dylib to run'
      : false;

  group('ShieldedFfi', () {
    test('full flow: keygen → encrypt → scan → prove', () {
      final ffi = ShieldedFfi.instance;

      // keygen
      final keys = ffi.keygen();
      expect(keys.address, startsWith('zblockpk'));
      expect(keys.ek, isNotEmpty);
      expect(keys.dk, isNotEmpty);

      // address re-derives from ek
      expect(ffi.addressForEk(keys.ek), keys.address);

      // encrypt a note to the address
      final out = ffi.encryptNoteTo(keys.address, 777);
      expect(out.memo, isNotEmpty);
      expect(out.note.value, 777);

      // scan: the dk holder recovers the note
      final found = ffi.tryDecrypt(
        dk: keys.dk,
        memo: out.memo,
        commitment: out.note.commitment,
      );
      expect(found, isNotNull);
      expect(found!.value, 777);
      expect(found.commitment, out.note.commitment);

      // a different wallet's dk does NOT recover it
      final other = ffi.keygen();
      final miss = ffi.tryDecrypt(
        dk: other.dk,
        memo: out.memo,
        commitment: out.note.commitment,
      );
      expect(miss, isNull);

      // build a spend proof (tree = just this note)
      final proof = ffi.proveSpend(
        note: found,
        leavesHex: found.commitment, // one 32-byte leaf
        sighashHex: '07' * 32,
      );
      expect(proof.value, 777);
      expect(proof.proof, isNotEmpty);
      expect(proof.anchor, isNotEmpty);
      expect(proof.nullifier, found.nullifier);
    }, skip: skip);
  });
}
