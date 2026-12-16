// Golden test for the ZKas history blob decoder. Locks the binary contract
// shared with the engine's `Scanner::history_blob` (u32 LE count, then fixed
// 65-byte records: kind | amount | fee | daa | ts_ms | txid).
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/zkas.dart';

Uint8List _blob(List<Map<String, dynamic>> entries) {
  final out = BytesBuilder();
  final count = ByteData(4)..setUint32(0, entries.length, Endian.little);
  out.add(count.buffer.asUint8List());
  for (final e in entries) {
    out.addByte(e['kind'] as int);
    final d = ByteData(8);
    d.setUint64(0, e['amount'] as int, Endian.little);
    out.add(d.buffer.asUint8List());
    final f = ByteData(8)..setUint64(0, e['fee'] as int, Endian.little);
    out.add(f.buffer.asUint8List());
    final daa = ByteData(8)..setUint64(0, e['daa'] as int, Endian.little);
    out.add(daa.buffer.asUint8List());
    final ts = ByteData(8)..setUint64(0, e['ts'] as int, Endian.little);
    out.add(ts.buffer.asUint8List());
    out.add(Uint8List.fromList(List<int>.generate(32, (i) => (e['txb'] as int))));
  }
  return out.toBytes();
}

void main() {
  test('empty blob decodes to no rows', () {
    expect(ZkasAdapter.decodeHistoryBlob(Uint8List.fromList([0, 0, 0, 0])), isEmpty);
    expect(ZkasAdapter.decodeHistoryBlob(Uint8List(0)), isEmpty);
  });

  test('decodes kind/amount/fee/daa/ts/txid correctly', () {
    final blob = _blob([
      {'kind': 1, 'amount': 848 * 100000000, 'fee': 0, 'daa': 12000000, 'ts': 1700000000000, 'txb': 0xab},
      {'kind': 0, 'amount': 500000000, 'fee': 0, 'daa': 50000, 'ts': 1600000000000, 'txb': 0x03},
      {'kind': 2, 'amount': 100000000, 'fee': 10000, 'daa': 12345678, 'ts': 1710000000000, 'txb': 0xcd},
    ]);
    final rows = ZkasAdapter.decodeHistoryBlob(blob);
    expect(rows.length, 3);
    expect(rows[0]['kind'], 'received');
    expect(rows[0]['amount'], 848 * 100000000);
    expect(rows[0]['daa'], 12000000);
    expect(rows[0]['txid'], 'ab' * 32);
    expect(rows[1]['kind'], 'coinbase');
    expect(rows[2]['kind'], 'sent');
    expect(rows[2]['fee'], 10000);
  });

  test('truncated trailing record is ignored, not misread', () {
    final good = _blob([
      {'kind': 1, 'amount': 1, 'fee': 0, 'daa': 1, 'ts': 1, 'txb': 0x11},
    ]);
    // Claim 2 records but only provide bytes for 1.5.
    final b = Uint8List.fromList([2, 0, 0, 0, ...good.sublist(4), 1, 2, 3]);
    final rows = ZkasAdapter.decodeHistoryBlob(b);
    expect(rows.length, 1); // only the complete record
  });
}
