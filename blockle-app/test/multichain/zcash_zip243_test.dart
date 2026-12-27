// Golden gate for the ZIP-243 (Sapling v4) transparent signature digest.
//
// WHY THIS IS A REAL VECTOR, NOT A SELF-CONSISTENT ONE. The numbers below are
// ZIP-243 "Test vector 1" verbatim from https://zips.z.cash/zip-0243 — its
// transaction fields, its published intermediate hashes (hashPrevouts, …,
// hashShieldedOutputs), and its expected SignatureHash. If our field ordering,
// little-endian encodings, or the "ZcashSigHash"||branchId personalization were
// wrong by a single byte, the computed digest would not equal the spec's
// 63d18534… value. The vector uses nIn = NOT_AN_INPUT (no transparent input),
// so it exercises the common digest body — the part unique to Zcash and most
// error-prone — directly against the published answer.
//
// The branch id is the Sapling epoch (0x76b809bb): ZIP-243's examples were
// generated under Sapling, and this test is what pins that down.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/zcash.dart';
import 'package:blockle_app/multichain/crypto/crypto_core.dart' as c;

Uint8List _h(String hex) => c.hexToBytes(hex);

void main() {
  test('ZIP-243 test vector 1: signature digest matches the published value', () {
    final digest = zip243DigestFromParts(
      header: zcashV4Header, // 0x80000004 -> LE bytes 04 00 00 80
      versionGroupId: zcashSaplingVersionGroupId, // 0x892f2085 -> 85 20 2f 89
      hashPrevouts:
          _h('d53a633bbecf82fe9e9484d8a0e727c73bb9e68c96e72dec30144f6a84afa136'),
      hashSequence:
          _h('a5f25f01959361ee6eb56a7401210ee268226f6ce764a4f10b7f29e54db37272'),
      hashOutputs:
          _h('ab6f7f6c5ad6b56357b5f37e16981723db6c32411753e28c175e15589172194a'),
      hashJoinSplits: Uint8List(32),
      hashShieldedSpends:
          _h('3fd9edb96dccf5b9aeb71e3db3710e74be4f1dfb19234c1217af26181f494a36'),
      hashShieldedOutputs:
          _h('dafece799f638ba7268bf8fe43f02a5112f0bb32a84c4a8c2f508c41ff1c78b5'),
      lockTime: 0x86dd1c48, // serializes LE to 48 1c dd 86
      expiryHeight: 0x1843ccb3, // serializes LE to b3 cc 43 18
      valueBalance: BigInt.parse('0005eb3c62172144', radix: 16), // LE 44 21 17 62 3c eb 05 00
      hashType: 1, // SIGHASH_ALL
      branchId: zcashSaplingBranchId, // 0x76b809bb
    );
    expect(c.bytesToHex(digest),
        '63d18534de5f2d1c9e169b73f9c783718adbef5c8a7d55b5e7a37affa1dd3ff3');
  });

  test('a different branch id yields a different digest (personalization binds it)',
      () {
    Uint8List d(int branchId) => zip243DigestFromParts(
          header: zcashV4Header,
          versionGroupId: zcashSaplingVersionGroupId,
          hashPrevouts: Uint8List(32),
          hashSequence: Uint8List(32),
          hashOutputs: Uint8List(32),
          hashJoinSplits: Uint8List(32),
          hashShieldedSpends: Uint8List(32),
          hashShieldedOutputs: Uint8List(32),
          lockTime: 0,
          expiryHeight: 0,
          valueBalance: BigInt.zero,
          hashType: 1,
          branchId: branchId,
        );
    // NU6 vs NU5 must not collide — a stale branch id must change the digest,
    // which is exactly why a wrong epoch makes a send get rejected, not spent.
    expect(c.bytesToHex(d(0xc8e71055)), isNot(c.bytesToHex(d(0xc2d6d0b4))));
  });

  test('consensus branch id resolves from chain height (newest-activated wins)', () {
    expect(zcashBranchIdForHeight(419200), 0x76b809bb); // Sapling activation
    expect(zcashBranchIdForHeight(1687104), 0xc2d6d0b4); // NU5 activation
    expect(zcashBranchIdForHeight(2726400), 0xc8e71055); // NU6 activation
    expect(zcashBranchIdForHeight(3428143), 0x37a5165b); // NU6.3 (Ironwood)
    expect(zcashBranchIdForHeight(5000000), 0x37a5165b); // beyond: latest known
    expect(zcashBranchIdForHeight(500000), 0x76b809bb); // between Sapling+Blossom
    expect(zcashDefaultBranchId, 0x37a5165b);
  });
}
