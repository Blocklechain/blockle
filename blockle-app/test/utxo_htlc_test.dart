// Golden tests for the UTXO HTLC script + address builders. The script and the
// P2WSH/P2SH deposit address are the deterministic, security-critical parts of
// the Bitcoin-Script HTLC leg — verified here byte-for-byte. (The spend path is
// exercised on testnet once the relay/contracts are deployed.)
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/utxo.dart';
import 'package:blockle_app/multichain/crypto/crypto_core.dart' as c;

Uint8List _bytes(int fill, int n) => Uint8List.fromList(List.filled(n, fill));
Uint8List _pub(int fill) => Uint8List.fromList([0x02, ...List.filled(32, fill)]); // 33-byte compressed

void main() {
  test('encodeScriptNum: minimal little-endian, positive-padded', () {
    expect(encodeScriptNum(0), isEmpty);
    expect(encodeScriptNum(1), Uint8List.fromList([0x01]));
    expect(encodeScriptNum(0x7f), Uint8List.fromList([0x7f]));
    expect(encodeScriptNum(0x80), Uint8List.fromList([0x80, 0x00])); // high bit → pad
    expect(encodeScriptNum(0xff), Uint8List.fromList([0xff, 0x00]));
    // 1700000000 = 0x6553F100 → LE 00 F1 53 65
    expect(encodeScriptNum(1700000000), Uint8List.fromList([0x00, 0xf1, 0x53, 0x65]));
  });

  test('htlcWitnessScript: exact opcode layout', () {
    final hash = _bytes(0xab, 32);
    final recv = _pub(0x11);
    final refund = _pub(0x22);
    final script = htlcWitnessScript(
        hash: hash, receiverPub: recv, refundPub: refund, locktime: 1700000000);
    // OP_IF OP_SHA256 <32:hash> OP_EQUALVERIFY <33:recv> OP_CHECKSIG OP_ELSE
    //   <4:locktime> OP_CLTV OP_DROP <33:refund> OP_CHECKSIG OP_ENDIF
    final expected = <int>[
      0x63, 0xa8, 0x20, ...hash, 0x88, 0x21, ...recv, 0xac, 0x67,
      0x04, 0x00, 0xf1, 0x53, 0x65, 0xb1, 0x75, 0x21, ...refund, 0xac, 0x68,
    ];
    expect(script, Uint8List.fromList(expected));
  });

  test('htlcAddress: P2WSH (segwit) round-trips to 0x00 0x20 sha256(script)', () {
    final btc = networks['bitcoin']!;
    final script = htlcWitnessScript(
        hash: _bytes(0xcd, 32), receiverPub: _pub(0x03), refundPub: _pub(0x04), locktime: 600000);
    final address = htlcAddress(script, btc);
    expect(address.startsWith('bc1q'), isTrue, reason: 'P2WSH bech32 on bitcoin');
    final spk = addressToScript(address, btc);
    expect(spk, Uint8List.fromList([0x00, 0x20, ...c.sha256(script)]));
  });

  test('htlcAddress: P2SH (non-segwit, dogecoin) round-trips to a9 14 hash160 87', () {
    final doge = networks['dogecoin']!;
    final script = htlcWitnessScript(
        hash: _bytes(0x01, 32), receiverPub: _pub(0x05), refundPub: _pub(0x06), locktime: 500000);
    final address = htlcAddress(script, doge);
    final spk = addressToScript(address, doge);
    expect(spk, Uint8List.fromList([0xa9, 0x14, ...c.hash160(script), 0x87]));
  });
}
