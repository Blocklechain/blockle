// ShieldedBlockService: scan a synthetic /shielded/sync feed into a balance,
// and send (assemble + submit) against it. Uses the real native engine via the
// host dylib (set BLOCKLE_SHIELDED_FFI_DYLIB) so the whole path is exercised.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/shielded_ffi.dart';
import 'package:blockle_app/multichain/chains/shielded_block_service.dart';

void main() {
  final dylib = Platform.environment['BLOCKLE_SHIELDED_FFI_DYLIB'];
  final skip = (dylib == null || dylib.isEmpty)
      ? 'set BLOCKLE_SHIELDED_FFI_DYLIB to the host dylib to run'
      : false;

  group('ShieldedBlockService', () {
    test('scan recovers our notes + balance; send assembles and submits', () async {
      final ffi = ShieldedFfi.instance;

      // Wallet (us) + a stranger whose notes we must NOT see.
      final me = ffi.keygenFromRoot(List<int>.filled(32, 1));
      final stranger = ffi.keygenFromRoot(List<int>.filled(32, 2));
      final recipient = ffi.keygenFromRoot(List<int>.filled(32, 5));

      // Build a feed: two notes to us (700, 300) + one to the stranger (999).
      final mine1 = ffi.encryptNoteTo(me.address, 700);
      final mine2 = ffi.encryptNoteTo(me.address, 300);
      final theirs = ffi.encryptNoteTo(stranger.address, 999);
      final leaves = [
        mine1.note.commitment,
        theirs.note.commitment,
        mine2.note.commitment,
      ];
      final feed = ShieldedSyncFeed(
        height: 10,
        anchor: 'deadbeef',
        leaves: leaves,
        notes: [
          (commitment: mine1.note.commitment, memo: mine1.memo),
          (commitment: theirs.note.commitment, memo: theirs.memo),
          (commitment: mine2.note.commitment, memo: mine2.memo),
        ],
      );

      final submitted = <String>[];
      final svc = ShieldedBlockService(
        keys: me,
        store: MemoryNoteStore(),
        fetchFeed: () async => feed,
        submitRaw: (raw) async {
          submitted.add(raw);
          return 'txid-from-node';
        },
      );

      // SCAN: sees only our two notes (700 + 300 = 1000), never the stranger's.
      final bal = await svc.scan(feed);
      expect(bal.total, 1000);
      expect(bal.notes.length, 2);

      // SEND 250 (+50 fee = 300): picks the SMALLEST covering note (the 300),
      // assembles, submits once.
      final built = await svc.send(
        recipient: recipient.address,
        amount: 250,
        fee: 50,
        feed: feed,
      );
      expect(submitted.length, 1);
      expect(submitted.first, built.txHex);
      expect(built.change.value, 0); // 300 - 250 - 50 = 0, no change

      // The spent note is now excluded from the balance on a re-scan.
      final after = await svc.scan(feed);
      expect(after.total, 700);
      expect(after.notes.length, 1);
      expect(after.notes.first.value, 700);
    }, skip: skip);

    test('send fails cleanly when no single note covers amount+fee', () async {
      final ffi = ShieldedFfi.instance;
      final me = ffi.keygenFromRoot(List<int>.filled(32, 7));
      final recipient = ffi.keygenFromRoot(List<int>.filled(32, 8));

      // Two small notes (100, 100); a 150 send can't be met by one note.
      final a = ffi.encryptNoteTo(me.address, 100);
      final b = ffi.encryptNoteTo(me.address, 100);
      final feed = ShieldedSyncFeed(
        height: 1,
        anchor: 'aa',
        leaves: [a.note.commitment, b.note.commitment],
        notes: [
          (commitment: a.note.commitment, memo: a.memo),
          (commitment: b.note.commitment, memo: b.memo),
        ],
      );

      var submitted = false;
      final svc = ShieldedBlockService(
        keys: me,
        store: MemoryNoteStore(),
        fetchFeed: () async => feed,
        submitRaw: (raw) async {
          submitted = true;
          return 'x';
        },
      );

      expect(
        () => svc.send(recipient: recipient.address, amount: 150, fee: 10, feed: feed),
        throwsA(isA<ShieldedSendException>()),
      );
      expect(submitted, isFalse, reason: 'must not submit when it cannot assemble');
    }, skip: skip);
  });
}
