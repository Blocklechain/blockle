// zkas_checkpoint_file_test.dart — guards the SELF-DESCRIBING checkpoint file
// format the ZkasAdapter uses for crash-safe resume. The blob and its boundary
// identity (address, segment index, note-commitment frontier) are written in
// ONE atomic file, so an app kill mid-scan can never leave the blob and its
// recorded position out of sync — the bug that would otherwise double-count or
// drop notes and report a WRONG balance on resume. A corrupt/truncated/foreign
// file must decode to null so the adapter falls back to a full rescan rather
// than ever trusting a bad resume point. Pure Dart — no native engine, no net.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/zkas.dart';

void main() {
  final a = ZkasAdapter();
  final blob = Uint8List.fromList(List<int>.generate(1024, (i) => i & 0xff));
  const addr = 'zkas:qztestaddressfortheroundtrip000000000000000000';
  const leaf = '3e2c2d64e17e8f8cae41e536f061cfaecf87a8b43e530f3a1dcc695533e70d0a';

  test('round-trips address, index, frontier, and the exact blob bytes', () {
    final file = a.encodeCheckpointForTest(addr, 142, 62269, leaf, blob);
    final d = a.decodeCheckpointForTest(file)!;
    expect(d['address'], addr);
    expect(d['uptoIndex'], 142);
    expect(d['treeSize'], 62269);
    expect(d['leaf'], leaf);
    expect(d['blob'], blob); // byte-exact — a shifted blob is a wrong balance
  });

  test('leaf is normalised to lower-case on decode', () {
    final file = a.encodeCheckpointForTest(addr, 1, 2, leaf.toUpperCase(), blob);
    expect(a.decodeCheckpointForTest(file)!['leaf'], leaf);
  });

  test('a truncated file decodes to null (→ full rescan, never a bad resume)', () {
    final file = a.encodeCheckpointForTest(addr, 1, 2, leaf, blob);
    // Cut into the declared-length body: header says more than is present.
    expect(a.decodeCheckpointForTest(file.sublist(0, 12)), isNull);
  });

  test('a foreign / garbage file decodes to null', () {
    expect(a.decodeCheckpointForTest(Uint8List.fromList([0xff, 0xff])), isNull);
    expect(
        a.decodeCheckpointForTest(
            Uint8List.fromList(utf8.encode('definitely not a checkpoint file'))),
        isNull);
    // Right magic, but the header is not valid JSON.
    final bad = BytesBuilder()
      ..add(ascii.encode('ZCP1'))
      ..add((ByteData(4)..setUint32(0, 3, Endian.big)).buffer.asUint8List())
      ..add(utf8.encode('{{{'));
    expect(a.decodeCheckpointForTest(bad.toBytes()), isNull);
  });

  test('an empty blob is still a valid checkpoint (fresh wallet, nothing found)',
      () {
    final file = a.encodeCheckpointForTest(addr, 0, 0, leaf, Uint8List(0));
    final d = a.decodeCheckpointForTest(file)!;
    expect(d['uptoIndex'], 0);
    expect((d['blob'] as Uint8List).isEmpty, isTrue);
  });
}
