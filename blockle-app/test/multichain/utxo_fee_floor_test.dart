// utxo_fee_floor_test.dart — the per-chain min-relay fee floor (Fix 2).
//
// Dogecoin's default fee (10 base units/vByte) is BELOW Dogecoin's min relay
// fee, so a send computed at the raw feeRate would be rejected by the network
// ("min relay fee not met") and never propagate. buildAndSign / selectCoins
// must clamp the computed fee UP to a per-chain floor. These tests assert the
// floor is enforced for a real signed send, for both a normal send and a
// sendMax drain, and that a Bitcoin-class chain is NOT over-floored when its
// feeRate already clears the floor. No signing / coin-selection strategy change
// is exercised — only the fee figure.
import 'package:blockle_app/multichain/chains/chain_adapter.dart';
import 'package:blockle_app/multichain/chains/utxo.dart' as utxo;
import 'package:blockle_app/multichain/crypto/crypto_core.dart' as c;
import 'package:flutter_test/flutter_test.dart';

void main() {
  // A deterministic 32-byte secp256k1 key so every build is reproducible and
  // offline (no HD seed, no network). Used only to produce a valid signed tx.
  final impKey = c.hexToBytes(
      '1111111111111111111111111111111111111111111111111111111111111111');
  RootSecret rootFor() => RootSecret(importedSecp: impKey);

  // A fat single UTXO so coin-selection always succeeds and the fee is the only
  // variable under test.
  List<Map<String, dynamic>> oneBigUtxo(String value) => [
        {
          'txid':
              '0000000000000000000000000000000000000000000000000000000000000001',
          'vout': 0,
          'value': value,
        }
      ];

  Future<BuiltTx> buildOn(String chain, {bool sendMax = false}) async {
    final adapter = utxo.UtxoAdapter(chain);
    final root = rootFor();
    adapter.unlock(root);
    final acct = await adapter.deriveAccount(root);
    return adapter.buildSend(
      acct,
      SendRequest(
        to: acct.address, // send to self — a valid, in-network destination
        amount: sendMax ? '1' : '100000', // 0.001 coin normal send
        sendMax: sendMax,
        utxos: oneBigUtxo('5000000000'), // 50 coin — plenty to cover any floor
      ),
    );
  }

  group('feeFloorFor / clampFeeToFloor', () {
    test('Dogecoin floor is 0.01 DOGE (1,000,000 koinu)', () {
      final doge = utxo.networks['dogecoin']!;
      expect(utxo.feeFloorFor(doge), BigInt.from(1000000));
      // A tiny feeRate-derived fee is clamped UP to the floor…
      expect(utxo.clampFeeToFloor(BigInt.from(2260), doge), BigInt.from(1000000));
      // …but a fee already above the floor is left untouched.
      expect(
          utxo.clampFeeToFloor(BigInt.from(2000000), doge), BigInt.from(2000000));
    });

    test('Dogecoin forks (dingocoin/pepecoin) inherit the high floor', () {
      expect(utxo.feeFloorFor(utxo.networks['dingocoin']!), BigInt.from(1000000));
      expect(utxo.feeFloorFor(utxo.networks['pepecoin']!), BigInt.from(1000000));
    });

    test('Bitcoin-class chains carry only a tiny guard floor', () {
      expect(utxo.feeFloorFor(utxo.networks['bitcoin']!), BigInt.from(1000));
      expect(utxo.feeFloorFor(utxo.networks['litecoin']!), BigInt.from(1000));
    });
  });

  group('the signed send never pays below the chain floor', () {
    for (final chain in const [
      'dogecoin',
      'dingocoin',
      'pepecoin',
      'raptoreum',
      'neoxa',
      'meowcoin',
    ]) {
      test('$chain normal send fee >= floor', () async {
        final built = await buildOn(chain);
        final floor = utxo.feeFloorFor(utxo.networks[chain]!);
        expect(BigInt.parse(built.fee) >= floor, isTrue,
            reason: '$chain fee ${built.fee} below floor $floor');
      });

      test('$chain sendMax drain fee >= floor', () async {
        final built = await buildOn(chain, sendMax: true);
        final floor = utxo.feeFloorFor(utxo.networks[chain]!);
        expect(BigInt.parse(built.fee) >= floor, isTrue,
            reason: '$chain drain fee ${built.fee} below floor $floor');
      });
    }

    test('Dogecoin at the default feeRate is clamped to exactly the floor', () async {
      // Default feeRate (10/vB) on a 1-in/2-out legacy DOGE tx is ~2k koinu —
      // far below the 1,000,000 floor — so the paid fee IS the floor.
      final built = await buildOn('dogecoin');
      expect(built.fee, '1000000');
    });

    test('a Bitcoin send is NOT over-floored (feeRate already clears it)', () async {
      // 10/vB on a ~110-vByte segwit BTC tx is ~1.1k sat, above the 1k guard
      // floor, so the fee is the feeRate-derived value, not the floor.
      final built = await buildOn('bitcoin');
      expect(BigInt.parse(built.fee) > utxo.feeFloorFor(utxo.networks['bitcoin']!),
          isTrue);
    });
  });
}
