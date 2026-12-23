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

    test('keygenFromRoot is deterministic and recoverable', () {
      final ffi = ShieldedFfi.instance;
      final root = List<int>.generate(32, (i) => (i * 7 + 1) & 0xff);

      // Same seed → same address AND same dk (mnemonic recovers funds).
      final a = ffi.keygenFromRoot(root);
      final b = ffi.keygenFromRoot(root);
      expect(a.address, startsWith('zblockpk'));
      expect(a.address, b.address);
      expect(a.dk, b.dk);

      // A different seed → a different address.
      final c = ffi.keygenFromRoot(List<int>.filled(32, 9));
      expect(c.address, isNot(a.address));

      // The derived key is usable: a note to its address is recovered by its dk.
      final out = ffi.encryptNoteTo(a.address, 500);
      final note = ffi.tryDecrypt(
          dk: a.dk, memo: out.memo, commitment: out.note.commitment);
      expect(note?.value, 500);
    }, skip: skip);

    test('buildTransfer assembles a submittable tx + recoverable change', () {
      final ffi = ShieldedFfi.instance;

      // Sender owns a 1000-unit note (its commitment is the only tree leaf).
      final sender = ffi.keygenFromRoot(List<int>.filled(32, 3));
      final owned = ffi.encryptNoteTo(sender.address, 1000);
      final spend = ffi.tryDecrypt(
          dk: sender.dk, memo: owned.memo, commitment: owned.note.commitment)!;
      final leavesHex = spend.commitment; // one 32-byte leaf

      // Recipient.
      final recip = ffi.keygenFromRoot(List<int>.filled(32, 4));

      // Pay 600, fee 100 → change 300.
      final built = ffi.buildTransfer(
        note: spend,
        recipient: recip.address,
        payValue: 600,
        fee: 100,
        leavesHex: leavesHex,
      );
      expect(built.txHex, isNotEmpty);
      expect(built.txid, isNotEmpty);
      expect(built.change.value, 300);

      // The recipient recovers the 600 payment from the on-chain memo (pulled
      // from the raw tx would need decoding; here we assert the pay commitment
      // is well-formed and distinct from the change).
      expect(built.payCommitment, isNotEmpty);
      expect(built.payCommitment, isNot(built.change.commitment));
    }, skip: skip);
  });
}
