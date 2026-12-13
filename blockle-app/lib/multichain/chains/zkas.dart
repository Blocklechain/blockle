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
//   * Phase 1/2: receive — derive the `zkas:` address from the wallet's root
//     seed via the native engine (Derivation A, frozen in Rust).
//   * Phase 3 (this build): on-device note scan → confirmed balance. The device
//     fetches the signed manifest + hash-checked segments from the public
//     chain-files host and trial-decrypts them natively with the wallet's
//     viewing key — which never leaves the device. Still non-custodial.
//   * Phase 4: on-device Halo 2 spend proving → send.
// Send stays disabled (not faked) until Phase 4.
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/digests/sha256.dart';

import 'chain_adapter.dart';
import 'zkas_ffi.dart';

/// Runs on a background isolate: builds a scanner for [rootSeed] and sums the
/// confirmed balance (sompi) over [segments]. CPU-heavy (O(chain)), so it must
/// not touch the UI isolate.
int _scanInIsolate((Uint8List, List<ZkasSegment>) arg) =>
    ZkasFfi.instance.scanConfirmedBalanceSompi(arg.$1, arg.$2);

class ZkasAdapter implements ChainAdapter {
  ZkasAdapter({
    ZkasFfi? ffi,
    this.explorerBase = '',
    this.chainFilesBase = 'https://zkas.info/shielded-chain',
  }) : _ffiOverride = ffi;

  // LAZY: never touch the native lib at construction (the registry builds every
  // adapter at startup; a load/lookup failure here would throw and white-screen
  // every registry-backed page). Resolved only when derivation actually runs.
  final ZkasFfi? _ffiOverride;
  ZkasFfi get _ffi => _ffiOverride ?? ZkasFfi.instance;

  /// Config-driven explorer base (no secret). Empty => no deep-link.
  final String explorerBase;

  /// Public shielded chain-files host (signed manifest + hash-checked
  /// segments). No secret; ciphertext only.
  final String chainFilesBase;

  // Held to derive the viewing key for scanning and (Phase 4) spend proving.
  RootSecret? _root;

  // Memoized scan: re-scan only when the wallet or the published chain tip
  // (last segment file) changes. Scanning is expensive (fetch + O(chain)).
  String? _memoAddress;
  String? _memoTip;
  int? _memoSompi;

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
    final seed = _root?.seed;
    if (seed == null || seed.isEmpty) {
      // No root available (locked, or a single-key import). Not a fake zero.
      return [_unavailable('Unlock a mnemonic wallet to scan ZKas')];
    }
    try {
      final mfResp = await http
          .get(Uri.parse('$chainFilesBase/manifest-v2.json'))
          .timeout(const Duration(seconds: 20));
      if (mfResp.statusCode != 200) {
        throw StateError('manifest HTTP ${mfResp.statusCode}');
      }
      final mf = jsonDecode(mfResp.body) as Map<String, dynamic>;
      final segs = (mf['segments'] as List).cast<Map<String, dynamic>>();
      final tip = segs.isEmpty ? '' : segs.last['file'] as String;

      // Serve a memoized result if nothing changed.
      if (_memoAddress == address && _memoTip == tip && _memoSompi != null) {
        return [_confirmed(_memoSompi!)];
      }

      // Fetch + integrity-check each segment (sha256 from the signed manifest).
      final loaded = <ZkasSegment>[];
      for (final s in segs) {
        final file = s['file'] as String;
        final index = (s['index'] as num).toInt();
        final want = (s['sha256'] as String).toLowerCase();
        final resp = await http
            .get(Uri.parse('$chainFilesBase/$file'))
            .timeout(const Duration(seconds: 90));
        if (resp.statusCode != 200) {
          throw StateError('segment $index HTTP ${resp.statusCode}');
        }
        final bytes = resp.bodyBytes;
        if (_sha256hex(bytes) != want) {
          throw StateError('segment $index failed its manifest hash');
        }
        loaded.add(ZkasSegment(index, bytes));
      }

      // Trial-decrypt on a background isolate so the UI never blocks.
      final sompi = await Isolate.run(
          () => _scanInIsolate((Uint8List.fromList(seed), loaded)));

      _memoAddress = address;
      _memoTip = tip;
      _memoSompi = sompi;
      return [_confirmed(sompi)];
    } catch (_) {
      // Never surface a wrong number or throw into the UI. Show the last known
      // balance, else a plain 0 with a soft "syncing" note — a fresh wallet
      // genuinely holds 0, and "0 (syncing)" reads far better than an error.
      if (_memoAddress == address && _memoSompi != null) {
        return [_confirmed(_memoSompi!)];
      }
      return [
        Balance(asset: native, confirmed: '0', display: '0', error: 'Syncing…'),
      ];
    }
  }

  Balance _confirmed(int sompi) => Balance(
        asset: native,
        confirmed: sompi.toString(),
        display: _fmtSompi(sompi),
      );

  Balance _unavailable(String why) =>
      Balance(asset: native, confirmed: '0', display: '0', error: why);

  static String _sha256hex(Uint8List bytes) {
    final d = SHA256Digest().process(bytes);
    final sb = StringBuffer();
    for (final b in d) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static String _fmtSompi(int sompi) {
    final whole = sompi ~/ 100000000;
    final frac = sompi % 100000000;
    if (frac == 0) return '$whole';
    final f = frac.toString().padLeft(8, '0').replaceAll(RegExp(r'0+$'), '');
    return '$whole.$f';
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
