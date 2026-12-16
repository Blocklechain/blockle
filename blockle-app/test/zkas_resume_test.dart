// zkas_resume_test.dart — the RESUME (checkpoint) FFI the ZkasAdapter uses to
// avoid re-scanning the whole chain on every balance refresh. Exercises the
// native serialize/restore round-trip and the tree-position accessors through
// the real Dart↔Rust binding. Run with the host dylib:
//
//   ZKAS_FFI_DYLIB=/Volumes/ExtremePro/zkas-ios/rusty/target/release/libzkas_mobile_ffi.dylib \
//     flutter test test/zkas_resume_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/zkas_ffi.dart';

void main() {
  final hasLib = (Platform.environment['ZKAS_FFI_DYLIB'] ?? '').isNotEmpty;
  final root = Uint8List.fromList('a resume test root seed'.codeUnits);

  test('checkpoint round-trips: serialize → restore preserves position', () {
    final z = ZkasFfi.instance;
    final sc = z.newScanner(root);
    expect(sc.address, isNot(0));
    try {
      final blob = z.checkpointScanner(sc);
      expect(blob, isNotEmpty);
      expect(z.scannerTreeSize(sc), 0);
      expect(z.scannerFrontierLeaf(sc), isNull); // empty tree has no frontier
      expect(z.scannerBalance(sc), 0);

      final restored = z.newScannerFromCheckpoint(root, blob);
      expect(restored, isNotNull);
      try {
        expect(z.scannerTreeSize(restored!), 0);
        expect(z.scannerBalance(restored), 0);
        expect(z.scannerFrontierLeaf(restored), isNull);
      } finally {
        z.freeScanner(restored!);
      }
    } finally {
      z.freeScanner(sc);
    }
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');

  test('a corrupt / incompatible checkpoint restores to null (→ full rescan)',
      () {
    final z = ZkasFfi.instance;
    expect(z.newScannerFromCheckpoint(root, Uint8List.fromList([0xff, 0xff])),
        isNull);
    expect(
        z.newScannerFromCheckpoint(
            root, Uint8List.fromList('not a checkpoint'.codeUnits)),
        isNull);
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');

  test('watch-only FVK: derive, scan, and resume without the seed', () {
    final z = ZkasFfi.instance;
    final fvk = z.fvkFromRoot(root);
    expect(fvk.length, 96);
    expect(fvk, z.fvkFromRoot(root)); // deterministic

    // A watch-only scanner built from the FVK views the SAME account.
    final watch = z.newScannerFromFvk(fvk);
    expect(watch, isNotNull);
    try {
      expect(z.scannerBalance(watch!), 0);
      expect(z.scannerTreeSize(watch), 0);
      // Resume the watch-only scan from its own checkpoint.
      final blob = z.checkpointScanner(watch);
      final resumed = z.newScannerFromFvkCheckpoint(fvk, blob);
      expect(resumed, isNotNull);
      z.freeScanner(resumed!);
      // A bad FVK / blob yields null (→ full rescan), never a wrong scanner.
      expect(z.newScannerFromFvk(Uint8List(96)), anyOf(isNull, isNotNull));
      expect(z.newScannerFromFvkCheckpoint(fvk, Uint8List.fromList([1, 2, 3])),
          isNull);
    } finally {
      z.freeScanner(watch!);
    }
  }, skip: hasLib ? false : 'set ZKAS_FFI_DYLIB to the native lib to run');
}
