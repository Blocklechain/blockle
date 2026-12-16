// Golden-vector tests for the EVM HTLC calldata builders. Selectors are verified
// against keccak (the "self-consistent with the bug" guard) and the ABI layout
// is asserted word-by-word for a known input.
import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/evm.dart';

void main() {
  test('selectors match keccak256(signature)[:4]', () {
    expect(evmSelector('lock(bytes32,uint256,address,address,uint256)'), '91644b2b');
    expect(evmSelector('withdraw(bytes32,bytes)'), '4a2e35ba');
    expect(evmSelector('refund(bytes32)'), '7249fbb6');
  });

  test('htlcLockData: native ETH lock encodes 5 words after the selector', () {
    final h = 'ab' * 32; // hashlock
    final data = htlcLockData(
      h,
      BigInt.from(1700000000),
      '0x1111111111111111111111111111111111111111', // receiver
      evmZeroAddress, // native ETH
      BigInt.from(1000000000000000000), // 1 ETH
    );
    final body = data.substring(2); // strip 0x
    expect(body.substring(0, 8), '91644b2b'); // selector
    final words = <String>[];
    for (var i = 8; i < body.length; i += 64) {
      words.add(body.substring(i, i + 64));
    }
    expect(words.length, 5);
    expect(words[0], h); // hashlock
    expect(BigInt.parse(words[1], radix: 16), BigInt.from(1700000000)); // timelock
    expect(words[2], '0' * 24 + '1' * 40); // receiver left-padded
    expect(words[3], '0' * 64); // token == 0 (native)
    expect(BigInt.parse(words[4], radix: 16), BigInt.from(1000000000000000000));
  });

  test('htlcWithdrawData: bytes32 id + dynamic bytes preimage (offset/len/body)', () {
    final id = 'cd' * 32;
    final pre = '11' * 32; // 32-byte preimage
    final data = htlcWithdrawData(id, pre);
    final body = data.substring(2);
    expect(body.substring(0, 8), '4a2e35ba'); // selector
    final rest = body.substring(8);
    // word0 = id, word1 = offset 0x40, word2 = length 32, word3 = preimage body
    expect(rest.substring(0, 64), id);
    expect(BigInt.parse(rest.substring(64, 128), radix: 16), BigInt.from(0x40));
    expect(BigInt.parse(rest.substring(128, 192), radix: 16), BigInt.from(32));
    expect(rest.substring(192, 256), pre);
  });

  test('htlcRefundData: just the bytes32 id', () {
    final id = 'ef' * 32;
    final data = htlcRefundData(id);
    expect(data, '0x7249fbb6$id');
  });
}
