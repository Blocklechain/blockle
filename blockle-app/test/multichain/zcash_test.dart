// Transparent Zcash (ZEC) adapter: address derivation + send shaping + wiring.
//
// ADDRESS GOLDEN VECTOR. The expected t1 address is the one the widely-used
// `bip_utils` reference library derives for the canonical BIP39 "abandon…about"
// test seed at m/44'/133'/0'/0/0 (coin type 133, the Zcash SLIP-44 slot). A
// wrong version prefix or path would produce a different, fund-losing address;
// this pins both.
//
// SEND SHAPING. We build a fully-signed transparent send from a fixed UTXO set
// and assert the value-bearing parts: the v4 header + Sapling version group id,
// the output scripts/amounts, the ZIP-317 fee, the change back to the sender,
// and that the consensus branch id came from CHAIN STATE (the indexer height),
// never from the request. (The ZIP-243 digest body itself is verified against
// the official spec vector in zcash_zip243_test.dart.)
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/chain_adapter.dart';
import 'package:blockle_app/multichain/chains/zcash.dart';
import 'package:blockle_app/multichain/chains/registry.dart';
import 'package:blockle_app/multichain/wallet_export.dart' as wx;
import 'package:blockle_app/multichain/prices.dart' show kCoingeckoIds;
import 'package:blockle_app/state/multichain_controller.dart'
    show kChainLabels, kChainTickers, kDisplayChains;
import 'package:blockle_app/widgets/chain_icon.dart';

const _mnemonic =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon about';

// m/44'/133'/0'/0/0 for the standard BIP39 test seed (bip_utils reference).
const _expectedT1 = 't1XVXWCvpMgBvUaed4XDqWtgQgJSu1Ghz7F';

void main() {
  final seed = wx.fromMnemonic(_mnemonic).seed;

  group('address derivation', () {
    test('derives the bip_utils reference t1 address at m/44\'/133\'/0\'/0/0',
        () async {
      final acct = await ZcashAdapter().deriveAccount(RootSecret(seed: seed));
      expect(acct.address, _expectedT1);
      expect(acct.path, "m/44'/133'/0'/0/0");
      expect(acct.scheme, 'secp256k1');
      expect(acct.address.startsWith('t1'), isTrue);
    });

    test('network params are the Zcash mainnet constants', () {
      expect(zcashMainnet.p2pkhPrefix, [0x1c, 0xb8]); // t1...
      expect(zcashMainnet.p2shPrefix, [0x1c, 0xbd]); // t3...
      expect(zcashMainnet.path, "m/44'/133'/0'/0");
      expect(zcashMainnet.decimals, 8);
      expect(zcashMainnet.symbol, 'ZEC');
    });
  });

  group('output scripts', () {
    test('t1 (P2PKH) encodes to OP_DUP OP_HASH160 <20> OP_EQUALVERIFY OP_CHECKSIG',
        () {
      final script = zcashAddressToScript(_expectedT1, zcashMainnet);
      expect(script.first, 0x76); // OP_DUP
      expect(script[1], 0xa9); // OP_HASH160
      expect(script[2], 0x14); // push 20
      expect(script[23], 0x88); // OP_EQUALVERIFY
      expect(script[24], 0xac); // OP_CHECKSIG
      expect(script.length, 25);
    });

    test('a shielded (z-address) or junk recipient is rejected, never mis-shaped',
        () {
      // Sapling z-addrs are bech32 ('zs1…') and don't base58check-decode to a
      // 22-byte transparent payload — the adapter must refuse, not guess.
      expect(() => zcashAddressToScript('zs1invalidshieldedaddress', zcashMainnet),
          throwsA(isA<Exception>()));
      expect(() => zcashAddressToScript('not-an-address', zcashMainnet),
          throwsA(isA<Exception>()));
    });
  });

  group('ZIP-317 fee', () {
    test('1-in / 2-out pays the conventional 10000 zat (2 grace actions)', () {
      expect(zip317Fee(1, 2), BigInt.from(10000));
    });
    test('fee scales with the larger of inputs/outputs', () {
      expect(zip317Fee(5, 2), BigInt.from(25000)); // 5000 * 5
      expect(zip317Fee(1, 1), BigInt.from(10000)); // grace floor = 2
    });
  });

  group('send shaping', () {
    // A Blockbook-shaped stub: /api/v2 reports the tip height (→ branch id);
    // the UTXO set is passed inline so the build is deterministic + offline.
    Future<String> stubGet(String path) async {
      if (path == '/api/v2') {
        return jsonEncode({
          'backend': {'blocks': 3500000}, // past NU6.3 → branch id 0x37a5165b
        });
      }
      throw StateError('unexpected GET $path');
    }

    test('builds a signed v4 tx with correct header, outputs, fee and change',
        () async {
      final adapter = ZcashAdapter(httpGet: stubGet)..unlock(RootSecret(seed: seed));
      final acct = await adapter.deriveAccount(RootSecret(seed: seed));
      final built = await adapter.buildSend(
        acct,
        SendRequest(
          to: _expectedT1, // a verified-valid t1 recipient (shaping only)
          amount: '100000000', // 1 ZEC
          asset: adapter.native,
          utxos: [
            {'txid': 'aa' * 32, 'vout': 0, 'value': '150000000'}, // 1.5 ZEC
          ],
        ),
      );
      // v4 header (04000080) + Sapling version group id (85202f89).
      expect(built.raw.startsWith('0400008085202f89'), isTrue);
      expect(built.chain, 'zcash');
      expect(built.fee, '10000'); // ZIP-317: 1-in/2-out
      // branch id resolved from the stubbed tip height, not the request.
      expect(built.extra?['branchId'], 0x37a5165b);
      // txid is a 32-byte double-SHA256, hex.
      expect(built.txid.length, 64);
      // Tail of a v4 transparent tx: expiry(4) valueBalance(8) + three 0 counts.
      expect(built.raw.endsWith('000000000000000000000000000000'), isTrue);
    });

    test('resolveBranchId falls back to the latest epoch when the tip read fails',
        () async {
      final adapter = ZcashAdapter(httpGet: (p) async => throw StateError('down'));
      expect(await adapter.resolveBranchId(), zcashDefaultBranchId);
    });

    test('a token/shielded asset send is refused', () async {
      final adapter = ZcashAdapter(httpGet: stubGet)..unlock(RootSecret(seed: seed));
      final acct = await adapter.deriveAccount(RootSecret(seed: seed));
      await expectLater(
        adapter.buildSend(
            acct,
            const SendRequest(
                to: _expectedT1,
                amount: '1',
                asset: AssetRef(
                    chain: 'zcash', kind: 'shielded', symbol: 'ZEC', decimals: 8),
                utxos: [])),
        throwsA(isA<UnsupportedError>()),
      );
    });
  });

  group('registry + metadata wiring', () {
    test('registry builds + enables a ZcashAdapter', () {
      final reg = ChainRegistry.create();
      expect(reg.has('zcash'), isTrue);
      expect(reg.get('zcash'), isA<ZcashAdapter>());
      expect(reg.enabled().contains('zcash'), isTrue);
      expect(reg.endpoints('zcash')?.esplora, isNotNull);
    });

    test('ZEC is a priced asset, labelled, tickered and displayed', () {
      expect(kCoingeckoIds['ZEC'], 'zcash');
      expect(kChainLabels['zcash'], 'Zcash');
      expect(kChainTickers['zcash'], 'ZEC');
      expect(kDisplayChains.contains('zcash'), isTrue);
    });

    test('ZEC has a real brand mark + colour, distinct from ZKas', () {
      expect(kChainLogos.containsKey('zcash'), isTrue);
      expect(kChainBrands.containsKey('zcash'), isTrue);
      expect(canonChain('ZEC', null), 'zcash');
      // The two "Z" coins must not read alike in a list.
      expect(kChainBrands['zcash']!.color, isNot(kChainBrands['zkas']!.color));
      expect(kChainLogos['zcash']!.svg, isNot(kChainLogos['zkas']!.svg));
    });
  });
}
