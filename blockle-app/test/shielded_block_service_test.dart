// ShieldedBlockService: scan a synthetic /shielded/sync feed into a balance,
// and send (assemble + submit) against it. Uses the real native engine via the
// host dylib (set BLOCKLE_SHIELDED_FFI_DYLIB) so the whole path is exercised.
import 'dart:convert';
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

      // SEND 250 (+50 fee = 300): we already hold a covering note (the 300), so
      // one-tap sends privately immediately (no shield), submitting once.
      final res = await svc.sendPrivate(
        recipient: recipient.address,
        amount: 250,
        fee: 50,
        feed: feed,
      );
      expect(res.isSent, isTrue); // sent now, not shielded-and-queued
      expect(res.txid, isNotEmpty);
      expect(submitted.length, 1);

      // The spent note is now excluded from the balance on a re-scan.
      final after = await svc.scan(feed);
      expect(after.total, 700);
      expect(after.notes.length, 1);
      expect(after.notes.first.value, 700);
    }, skip: skip);

    test('send with no shielded balance and no shielding wired throws cleanly',
        () async {
      final ffi = ShieldedFfi.instance;
      final me = ffi.keygenFromRoot(List<int>.filled(32, 7));
      final recipient = ffi.keygenFromRoot(List<int>.filled(32, 8));

      // Two small notes (100, 100); a 150 send can't be met by one note, and no
      // shieldFunder is wired, so one-tap send has no way to fund and must fail.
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

      await expectLater(
        svc.sendPrivate(
            recipient: recipient.address, amount: 150, fee: 10, feed: feed),
        throwsA(isA<ShieldedSendException>()),
      );
      expect(submitted, isFalse, reason: 'must not submit when it cannot fund');
    }, skip: skip);

    test('one-tap private send shields, queues, then auto-sends on confirm',
        () async {
      final ffi = ShieldedFfi.instance;
      final me = ffi.keygenFromRoot(List<int>.filled(32, 11));
      final recipient = ffi.keygenFromRoot(List<int>.filled(32, 12));

      // Empty shielded pool: no notes to us yet.
      var feed = const ShieldedSyncFeed(
          height: 1, anchor: '', leaves: [], notes: []);
      final submitted = <String>[];
      String? shieldCommitment;
      final svc = ShieldedBlockService(
        keys: me,
        store: MemoryNoteStore(),
        fetchFeed: () async => feed,
        submitRaw: (raw) async {
          submitted.add(raw);
          return 'node-txid';
        },
        shieldFunder: ({
          required String commitmentHex,
          required int value,
          required int fee,
        }) async {
          shieldCommitment = commitmentHex; // the self-note we're shielding into
          return 'shield-txid';
        },
      );

      // No shielded balance → one-tap SHIELDS and queues the transfer.
      final r1 = await svc.sendPrivate(
          recipient: recipient.address, amount: 200, fee: 50, feed: feed);
      expect(r1.isSent, isFalse);
      expect(r1.txid, 'shield-txid');
      expect(shieldCommitment, isNotNull);
      expect(submitted, isEmpty); // transfer hasn't fired (shield unconfirmed)

      // Shield still unconfirmed → resume keeps waiting, submits nothing.
      final still = await svc.resumePending(feed: feed);
      expect(still!.isSent, isFalse);
      expect(submitted, isEmpty);

      // The shield confirms: its commitment enters the note tree.
      feed = ShieldedSyncFeed(
          height: 2, anchor: 'bb', leaves: [shieldCommitment!], notes: const []);
      final done = await svc.resumePending(feed: feed);
      expect(done!.isSent, isTrue); // the private transfer fired
      expect(submitted.length, 1); // exactly one transfer submitted
      // Queue cleared → a further resume is a no-op.
      expect(await svc.resumePending(feed: feed), isNull);
    }, skip: skip);

    test('shielded self-note (no on-chain memo) is counted in the balance',
        () async {
      // Regression: a SHIELD output (t→z) carries no on-chain memo, so it can
      // never be recovered by trial-decryption. The balance must still count it
      // by matching the locally-minted commitment against the tree leaves — else
      // shielded funds look like they vanished (the 1.0666-shows-as-0.0666 bug).
      final ffi = ShieldedFfi.instance;
      final me = ffi.keygenFromRoot(List<int>.filled(32, 31));
      final recipient = ffi.keygenFromRoot(List<int>.filled(32, 32));

      var feed = const ShieldedSyncFeed(
          height: 1, anchor: '', leaves: [], notes: []);
      String? shieldCommitment;
      final svc = ShieldedBlockService(
        keys: me,
        store: MemoryNoteStore(),
        fetchFeed: () async => feed,
        submitRaw: (raw) async => 'txid',
        shieldFunder: ({
          required String commitmentHex,
          required int value,
          required int fee,
        }) async {
          shieldCommitment = commitmentHex;
          return 'shield-txid';
        },
      );

      // One-tap send with no balance → shields into a self-note (no memo).
      final r = await svc.sendPrivate(
          recipient: recipient.address,
          amount: 100000000,
          fee: 100000,
          feed: feed);
      expect(r.isSent, isFalse);

      // Shield not yet confirmed → not a leaf → balance 0.
      expect((await svc.scan(feed)).total, 0);

      // Shield confirms: its commitment enters the tree with NO memo entry.
      // The balance must still reflect it (amount + fee minted to the self-note).
      feed = ShieldedSyncFeed(
          height: 2, anchor: 'aa', leaves: [shieldCommitment!], notes: const []);
      final bal = await svc.scan(feed);
      expect(bal.total, 100100000);
      expect(bal.notes.length, 1);
    }, skip: skip);

    test('unshield (z→t) withdraws a shielded note to a public block1 address',
        () async {
      final ffi = ShieldedFfi.instance;
      final me = ffi.keygenFromRoot(List<int>.filled(32, 21));

      // One confirmed note to us worth 1000.
      final mine = ffi.encryptNoteTo(me.address, 1000);
      final feed = ShieldedSyncFeed(
        height: 5,
        anchor: 'cc',
        leaves: [mine.note.commitment],
        notes: [(commitment: mine.note.commitment, memo: mine.memo)],
      );

      final submitted = <String>[];
      final store = MemoryNoteStore();
      final svc = ShieldedBlockService(
        keys: me,
        store: store,
        fetchFeed: () async => feed,
        submitRaw: (raw) async {
          submitted.add(raw);
          return 'node-txid';
        },
      );

      // Withdraw 600 (+100 fee) to a real, valid transparent block1 address.
      const to =
          'block1y76d75ku575wkj7yek8746xj45gmd6p9s6gqwck6uuda58jaz8esw5scq0';
      final txid =
          await svc.unshieldTo(recipient: to, amount: 600, fee: 100, feed: feed);
      expect(submitted.length, 1);
      expect(txid, isNotEmpty);

      // The spent note drops; against the ORIGINAL feed the balance is 0 (the
      // 300 change isn't a leaf there yet).
      expect((await svc.scan(feed)).total, 0);

      // Regression (the 1.0666→0.0666 bug): the 300 private CHANGE note's secrets
      // must be persisted — not discarded — so the remainder stays spendable.
      final selfRaw = await store.read('shielded_block_self_notes');
      expect(selfRaw, isNotNull, reason: 'change note must be persisted');
      final tracked = (jsonDecode(selfRaw!) as List)
          .map((e) => e as Map<String, dynamic>)
          .toList();
      final change = tracked.firstWhere((e) => (e['value'] as num).toInt() == 300,
          orElse: () => <String, dynamic>{});
      expect(change.isNotEmpty, isTrue, reason: 'change note (300) must be kept');

      // Seed-only recovery: the change note's secrets are DETERMINISTIC, so
      // re-deriving from (dk, index, value) alone reproduces the exact same
      // commitment — a dropped local record can never strand the funds.
      final rebuilt = ffi.selfNote(
          dk: me.dk, index: (change['index'] as num).toInt(), value: 300);
      expect(rebuilt.commitment, change['commitment']);
      expect(rebuilt.nullifier, change['nullifier']);

      // Once the change commitment confirms as a leaf, the balance reflects it:
      // value conserved (1000 → 600 out + 100 fee + 300 private change).
      final feed2 = ShieldedSyncFeed(
        height: 6,
        anchor: 'dd',
        leaves: [change['commitment'] as String],
        notes: const [],
      );
      expect((await svc.scan(feed2)).total, 300);
    }, skip: skip);
  });
}
