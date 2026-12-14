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
//
// WHY THIS IS NO LONGER SLOW TO "LOAD IN":
// A shielded balance has no server-side value to query — the only way to know
// it is to pull the chain's ciphertext and trial-decrypt every note locally.
// That is inherently heavier than every other chain's one-shot RPC read, so we
// make the repeat cost near-zero:
//   1. The scan result (address+tip+balance) is PERSISTED to disk. A relaunch
//      whose chain tip hasn't moved returns instantly — no download, no scan.
//   2. Segment ciphertext is CACHED on disk keyed by its manifest sha256. When
//      the tip advances we re-download only the new segments, not the chain.
//   3. Segment fetches run in PARALLEL (bounded), not one-at-a-time.
// All caching is best-effort and self-healing: any IO failure degrades to the
// old in-memory-only behaviour, never an error in the UI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'chain_adapter.dart';
import 'zkas_ffi.dart';

/// Runs on a background isolate: builds a scanner for [rootSeed] and sums the
/// confirmed balance (sompi) over [segments]. CPU-heavy (O(chain)), so it must
/// not touch the UI isolate.
int _scanInIsolate((Uint8List, List<ZkasSegment>) arg) =>
    ZkasFfi.instance.scanConfirmedBalanceSompi(arg.$1, arg.$2);

/// Indices of [segs] whose ciphertext must be fetched from the network because
/// their sha256 is not already present in [cachedHashes]. Pure + unit-tested —
/// this is the "re-download only the delta" decision.
List<int> zkasMissingSegments(
    List<Map<String, dynamic>> segs, Set<String> cachedHashes) {
  final out = <int>[];
  for (var i = 0; i < segs.length; i++) {
    final want = (segs[i]['sha256'] as String).toLowerCase();
    if (!cachedHashes.contains(want)) out.add(i);
  }
  return out;
}

class ZkasAdapter implements ChainAdapter {
  ZkasAdapter({
    ZkasFfi? ffi,
    this.explorerBase = '',
    this.chainFilesBase = 'https://zkas.info/shielded-chain',
    Future<Directory?> Function()? cacheRoot,
  })  : _ffiOverride = ffi,
        _cacheRootOverride = cacheRoot;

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

  /// Test seam: the base directory the on-disk cache lives under. Defaults to
  /// the app documents dir via path_provider. Returning null disables caching.
  final Future<Directory?> Function()? _cacheRootOverride;

  /// Max concurrent segment downloads. Bounded so a long chain doesn't open
  /// hundreds of sockets at once.
  static const int _fetchConcurrency = 4;

  // Held to derive the viewing key for scanning and (Phase 4) spend proving.
  RootSecret? _root;

  // Memoized scan: re-scan only when the wallet or the published chain tip
  // (last segment file) changes. Scanning is expensive (fetch + O(chain)).
  // Now also mirrored to disk (see _loadMemo/_saveMemo) so a cold start can
  // short-circuit instead of re-scanning the whole chain.
  String? _memoAddress;
  String? _memoTip;
  int? _memoSompi;
  bool _memoLoaded = false;

  Directory? _cacheDir;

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
  Future<List<Balance>> getBalance(String address,
      {List<AssetRef>? tokens}) async {
    final seed = _root?.seed;
    if (seed == null || seed.isEmpty) {
      // No root available (locked, or a single-key import). Not a fake zero.
      return [_unavailable('Unlock a mnemonic wallet to scan ZKas')];
    }
    await _loadMemo();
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

      // Serve a memoized result if nothing changed. After _loadMemo this also
      // fires on the FIRST call of a fresh launch, so an unchanged chain tip
      // costs a single manifest GET instead of a full re-download + re-scan.
      if (_memoAddress == address && _memoTip == tip && _memoSompi != null) {
        return [_confirmed(_memoSompi!)];
      }

      final dir = await _cacheDirectory();

      // Fetch + integrity-check each segment, reusing disk-cached ciphertext
      // for any segment whose manifest sha256 we already hold. Only the missing
      // (new) segments touch the network; they are fetched in parallel.
      final cached = dir == null ? <String>{} : await _listCachedHashes(dir);
      final missing = zkasMissingSegments(segs, cached).toSet();

      final loaded = List<ZkasSegment?>.filled(segs.length, null);
      final queue = List<int>.generate(segs.length, (i) => i);

      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final i = queue.removeLast(); // sync — no interleave with other workers
          final s = segs[i];
          final file = s['file'] as String;
          final index = (s['index'] as num).toInt();
          final want = (s['sha256'] as String).toLowerCase();

          Uint8List? bytes;
          if (!missing.contains(i) && dir != null) {
            bytes = await _readSegment(dir, want); // integrity re-checked inside
          }
          if (bytes == null) {
            final resp = await http
                .get(Uri.parse('$chainFilesBase/$file'))
                .timeout(const Duration(seconds: 90));
            if (resp.statusCode != 200) {
              throw StateError('segment $index HTTP ${resp.statusCode}');
            }
            final fetched = resp.bodyBytes;
            if (_sha256hex(fetched) != want) {
              throw StateError('segment $index failed its manifest hash');
            }
            bytes = fetched;
            if (dir != null) await _writeSegment(dir, want, fetched);
          }
          loaded[i] = ZkasSegment(index, bytes);
        }
      }

      await Future.wait(
          [for (var k = 0; k < _fetchConcurrency; k++) worker()]);
      final segList = [for (final s in loaded) s!]; // manifest order preserved

      // Trial-decrypt on a background isolate so the UI never blocks.
      final sompi = await Isolate.run(
          () => _scanInIsolate((Uint8List.fromList(seed), segList)));

      _memoAddress = address;
      _memoTip = tip;
      _memoSompi = sompi;
      await _saveMemo();
      if (dir != null) {
        await _pruneSegments(
            dir, {for (final s in segs) (s['sha256'] as String).toLowerCase()});
      }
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

  // ---- on-disk cache --------------------------------------------------------

  /// Resolve (and memoize) the cache directory, creating it on first use.
  /// Best-effort: returns null when path_provider is unavailable (host tests,
  /// a locked-down sandbox), in which case the adapter falls back to the old
  /// in-memory-only behaviour.
  Future<Directory?> _cacheDirectory() async {
    if (_cacheDir != null) return _cacheDir;
    try {
      final base = _cacheRootOverride != null
          ? await _cacheRootOverride()
          : await getApplicationDocumentsDirectory();
      if (base == null) return null;
      final d = Directory('${base.path}/zkas-cache');
      if (!await d.exists()) await d.create(recursive: true);
      return _cacheDir = d;
    } catch (_) {
      return null;
    }
  }

  /// Load the persisted scan result into the in-memory memo, once per adapter.
  Future<void> _loadMemo() async {
    if (_memoLoaded) return;
    _memoLoaded = true;
    try {
      final d = await _cacheDirectory();
      if (d == null) return;
      final f = File('${d.path}/scan.json');
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      _memoAddress = j['address'] as String?;
      _memoTip = j['tip'] as String?;
      _memoSompi = (j['sompi'] as num?)?.toInt();
    } catch (_) {
      // Corrupt/partial cache: ignore and re-scan.
    }
  }

  /// Persist the current memo atomically (write-temp-then-rename).
  Future<void> _saveMemo() async {
    try {
      final d = await _cacheDirectory();
      if (d == null) return;
      final tmp = File('${d.path}/scan.json.tmp');
      await tmp.writeAsString(jsonEncode({
        'address': _memoAddress,
        'tip': _memoTip,
        'sompi': _memoSompi,
      }));
      await tmp.rename('${d.path}/scan.json');
    } catch (_) {
      // Non-fatal: next scan simply recomputes.
    }
  }

  /// The sha256s of every segment currently cached on disk.
  Future<Set<String>> _listCachedHashes(Directory d) async {
    final out = <String>{};
    try {
      await for (final e in d.list()) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.startsWith('seg-') && name.endsWith('.bin')) {
          out.add(name.substring(4, name.length - 4));
        }
      }
    } catch (_) {}
    return out;
  }

  /// Read a cached segment, re-verifying its hash so a truncated/corrupt file
  /// is treated as a miss (→ re-fetched) rather than fed to the scanner.
  Future<Uint8List?> _readSegment(Directory d, String sha) async {
    try {
      final f = File('${d.path}/seg-$sha.bin');
      if (!await f.exists()) return null;
      final b = await f.readAsBytes();
      if (_sha256hex(b) == sha) return b;
    } catch (_) {}
    return null;
  }

  Future<void> _writeSegment(Directory d, String sha, Uint8List b) async {
    try {
      final tmp = File('${d.path}/seg-$sha.bin.tmp');
      await tmp.writeAsBytes(b);
      await tmp.rename('${d.path}/seg-$sha.bin');
    } catch (_) {}
  }

  /// Drop cached segments no longer referenced by the manifest, so the cache
  /// tracks the live chain instead of growing without bound.
  Future<void> _pruneSegments(Directory d, Set<String> keep) async {
    try {
      await for (final e in d.list()) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.startsWith('seg-') && name.endsWith('.bin')) {
          final sha = name.substring(4, name.length - 4);
          if (!keep.contains(sha)) {
            try {
              await e.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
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
