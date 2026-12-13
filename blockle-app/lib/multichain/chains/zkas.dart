// zkas.dart — ChainAdapter for ZKas ($ZKAS), a shielded-by-default
// (Orchard / Halo 2) coin.
//
// ZKas is the one chain whose cryptography cannot run in Dart: addresses,
// note scanning, and spend proving happen on-device in the native
// `zkas-mobile-ffi` library (see zkas_ffi.dart) — the Zashi/librustzcash
// model. The wallet remains fully non-custodial: the seed never leaves the
// device and no viewing key is handed to a server.
//
// Phased rollout:
//   * Phase 1/2 (this build): receive — derive the `zkas:` address from the
//     wallet's root seed via the native engine (Derivation A, frozen in Rust).
//   * Phase 3: on-device note scan → spendable balance.
//   * Phase 4: on-device Halo 2 spend proving → send.
// Until Phase 3/4 land, balance reads as unknown and send is disabled rather
// than faked.
import 'dart:typed_data';

import 'chain_adapter.dart';
import 'zkas_ffi.dart';

class ZkasAdapter implements ChainAdapter {
  ZkasAdapter({ZkasFfi? ffi, this.explorerBase = ''}) : _ffiOverride = ffi;

  // LAZY: never touch the native lib at construction (the registry builds every
  // adapter at startup; a load/lookup failure here would throw and white-screen
  // every registry-backed page). Resolved only when derivation actually runs.
  final ZkasFfi? _ffiOverride;
  ZkasFfi get _ffi => _ffiOverride ?? ZkasFfi.instance;

  /// Config-driven explorer base (no secret). Empty => no deep-link.
  final String explorerBase;

  // Held for Phase 4 (on-device Halo 2 spend proving); receive/derive don't
  // need session state.
  // ignore: unused_field
  RootSecret? _root;

  @override
  ChainId get id => 'zkas';

  @override
  AssetRef get native => const AssetRef(
        chain: 'zkas',
        kind: 'native',
        symbol: 'ZKAS',
        decimals: 8, // 1 ZKAS = 100_000_000 sompi
      );

  @override
  void unlock(RootSecret root) => _root = root;

  @override
  void lock() => _root = null;

  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async {
    final seed = root.seed;
    if (seed == null || seed.isEmpty) {
      // ZKas derives from the mnemonic root; a single-key import has no root.
      throw UnsupportedError(
          'ZKas requires a mnemonic wallet (no root seed available)');
    }
    final address = _ffi.addressFromRootSeed(Uint8List.fromList(seed));
    return DerivedAccount(
      chain: id,
      index: 0, // one shielded account per wallet in this phase
      address: address,
      publicKey: address, // Orchard address is the public identifier
      scheme: 'orchard-halo2',
    );
  }

  @override
  Future<List<Balance>> getBalance(String address, {List<AssetRef>? tokens}) async {
    // Phase 3 wires on-device note scanning. Until then, report the balance as
    // not-yet-available rather than a fake zero, and never throw into the UI.
    return [
      Balance(
        asset: native,
        confirmed: '0',
        display: '0',
        error: 'ZKas balance scan arrives in a later build',
      ),
    ];
  }

  @override
  Future<List<Balance>> discoverTokens(String address) async => const [];

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    // Phase 4: on-device Halo 2 proving. Disabled (not faked) until then.
    throw StateError(
        'ZKas sending is not enabled yet — on-device Halo 2 proving lands in a later build');
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    throw StateError('ZKas broadcast is not enabled yet');
  }

  @override
  String explorerTx(String txid) =>
      explorerBase.isEmpty ? txid : '$explorerBase/tx/$txid';
}
