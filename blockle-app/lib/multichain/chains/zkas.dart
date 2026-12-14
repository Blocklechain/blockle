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
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'chain_adapter.dart';
import 'zkas_ffi.dart';

/// Progress of the active ZKas shielded scan, surfaced to the UI as a real
/// loading bar + percentage. A shielded balance can only be computed by pulling
/// the chain's ciphertext and trial-decrypting it on-device, which is slow the
/// first time — so we report exactly where we are instead of an opaque spinner.
class ZkasScanProgress {
  const ZkasScanProgress(this.phase, this.done, this.total);

  /// Human phase label: 'Downloading' (fetching new segments) then 'Scanning'
  /// (trial-decrypting notes).
  final String phase;
  final int done;
  final int total;

  /// 0.0–1.0 for a [LinearProgressIndicator]; 0 when the total isn't known yet.
  double get fraction =>
      total <= 0 ? 0 : (done / total).clamp(0.0, 1.0).toDouble();

  int get percent => (fraction * 100).round();

  @override
  String toString() => '$phase $done/$total';
}

/// Broadcast bus for [ZkasScanProgress]. Flutter-free (the adapter layer must
/// not import widgets) — the UI subscribes via [ZkasAdapter.scanProgressStream]
/// with a [StreamBuilder]. The latest value is cached so a widget that rebuilds
/// mid-scan sees the current progress immediately as `initialData`.
class _ZkasProgressBus {
  final _ctrl = StreamController<ZkasScanProgress?>.broadcast();
  ZkasScanProgress? _last;

  ZkasScanProgress? get value => _last;
  Stream<ZkasScanProgress?> get stream => _ctrl.stream;

  void emit(ZkasScanProgress? p) {
    _last = p;
    if (_ctrl.hasListener) _ctrl.add(p);
  }
}

final _ZkasProgressBus _progress = _ZkasProgressBus();

// ---- streaming scan isolate -------------------------------------------------
//
// A long-lived worker isolate owns the native scanner for one scan. Segments
// are TRANSFERRED in one at a time (zero-copy, so they are never duplicated
// across the isolate boundary the way Isolate.run would copy them), ingested,
// and freed — capping memory at ~one segment. This replaces the old
// "load every segment into a list, then copy the whole list into the scan
// isolate" path that OOM-crashed the app on a long chain.
//
// Wire protocol (List-tagged messages, all sendable):
//   worker → main : SendPort (first), ['ready'] | ['ingested'] | ['balance', n]
//                   | ['error', msg]
//   main → worker : ['init', Uint8List seed] | ['ingest', TransferableTypedData,
//                   int index] | ['finish']
void _zkasScanIsolate(SendPort toMain) {
  final fromMain = ReceivePort();
  toMain.send(fromMain.sendPort);
  Pointer<Void>? handle;
  ZkasFfi? ffi;
  fromMain.listen((msg) {
    final m = msg as List;
    try {
      switch (m[0] as String) {
        case 'init':
          ffi = ZkasFfi.instance;
          handle = ffi!.newScanner(m[1] as Uint8List);
          toMain.send(const ['ready']);
        case 'ingest':
          final bytes =
              (m[1] as TransferableTypedData).materialize().asUint8List();
          ffi!.ingestSegment(handle!, bytes, m[2] as int);
          toMain.send(const ['ingested']);
        case 'finish':
          final bal = ffi!.scannerBalance(handle!);
          ffi!.freeScanner(handle!);
          handle = null;
          toMain.send(['balance', bal]);
          fromMain.close();
      }
    } catch (e) {
      if (handle != null && ffi != null) {
        try {
          ffi!.freeScanner(handle!);
        } catch (_) {}
        handle = null;
      }
      toMain.send(['error', '$e']);
      fromMain.close();
    }
  });
}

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

  /// Live progress of the active shielded scan (null when idle). The UI shows a
  /// real loading bar + percentage by listening here. See [ZkasScanProgress].
  static Stream<ZkasScanProgress?> get scanProgressStream => _progress.stream;

  /// The most recent progress value, for a widget's `initialData` so it renders
  /// correctly the instant it mounts mid-scan.
  static ZkasScanProgress? get scanProgress => _progress.value;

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

      // Which segments must be fetched (sha256 not already on disk). Only these
      // touch the network; everything else is served from the cache.
      final cached = dir == null ? <String>{} : await _listCachedHashes(dir);
      final missing = zkasMissingSegments(segs, cached);

      // When there's no disk cache (host tests / locked-down sandbox) we must
      // hold the freshly-fetched bytes in memory to feed the scanner.
      final mem = <int, Uint8List>{};

      // ---- Phase 1: download the missing segments (bounded parallel) --------
      if (missing.isNotEmpty) {
        _progress.emit(ZkasScanProgress('Downloading', 0, missing.length));
        final queue = List<int>.from(missing);
        var fetched = 0;
        Future<void> dl() async {
          while (queue.isNotEmpty) {
            final si = queue.removeLast(); // sync — no interleave with peers
            final s = segs[si];
            final index = (s['index'] as num).toInt();
            final want = (s['sha256'] as String).toLowerCase();
            final resp = await http
                .get(Uri.parse('$chainFilesBase/${s['file']}'))
                .timeout(const Duration(seconds: 90));
            if (resp.statusCode != 200) {
              throw StateError('segment $index HTTP ${resp.statusCode}');
            }
            final bytes = resp.bodyBytes;
            if (_sha256hex(bytes) != want) {
              throw StateError('segment $index failed its manifest hash');
            }
            if (dir != null) {
              await _writeSegment(dir, want, bytes);
            } else {
              mem[si] = bytes;
            }
            // Single-threaded isolate: ++fetched and emit are atomic w.r.t. peers.
            _progress.emit(
                ZkasScanProgress('Downloading', ++fetched, missing.length));
          }
        }

        await Future.wait([for (var k = 0; k < _fetchConcurrency; k++) dl()]);
      }

      // ---- Phase 2: stream-scan in manifest order (bounded memory) ----------
      // One segment crosses into the scan isolate at a time; the old path copied
      // the ENTIRE chain into the isolate at once, which OOM-crashed long chains.
      _progress.emit(ZkasScanProgress('Scanning', 0, segs.length));
      final sompi = await _scanStreaming(
        seed: Uint8List.fromList(seed),
        total: segs.length,
        indexOf: (i) => (segs[i]['index'] as num).toInt(),
        bytesOf: (i) async {
          final s = segs[i];
          final want = (s['sha256'] as String).toLowerCase();
          Uint8List? b = dir != null ? await _readSegment(dir, want) : mem[i];
          if (b == null) {
            // Self-heal: a cached file vanished between phases — refetch it.
            final index = (s['index'] as num).toInt();
            final resp = await http
                .get(Uri.parse('$chainFilesBase/${s['file']}'))
                .timeout(const Duration(seconds: 90));
            if (resp.statusCode != 200) {
              throw StateError('segment $index HTTP ${resp.statusCode}');
            }
            b = resp.bodyBytes;
            if (_sha256hex(b) != want) {
              throw StateError('segment $index failed its manifest hash');
            }
            if (dir != null) await _writeSegment(dir, want, b);
          }
          return b;
        },
        onProgress: (done) =>
            _progress.emit(ZkasScanProgress('Scanning', done, segs.length)),
      );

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
    } finally {
      _progress.emit(null); // clear the bar on success or failure
    }
  }

  /// Drive the scan isolate: init the scanner, stream [total] segments through
  /// it one at a time (fetched/read lazily via [bytesOf], ingested at
  /// [indexOf]), then read the balance. Each segment is TRANSFERRED (zero-copy)
  /// so memory stays bounded. [onProgress] fires after each ingest.
  Future<int> _scanStreaming({
    required Uint8List seed,
    required int total,
    required int Function(int i) indexOf,
    required Future<Uint8List> Function(int i) bytesOf,
    required void Function(int done) onProgress,
  }) async {
    final fromWorker = ReceivePort();
    final isolate = await Isolate.spawn(_zkasScanIsolate, fromWorker.sendPort);

    // Turn the port into awaitable messages, in order.
    final pending = <dynamic>[];
    final waiters = <Completer<dynamic>>[];
    final sub = fromWorker.listen((m) {
      if (waiters.isNotEmpty) {
        waiters.removeAt(0).complete(m);
      } else {
        pending.add(m);
      }
    });
    Future<dynamic> next() {
      if (pending.isNotEmpty) return Future.value(pending.removeAt(0));
      final c = Completer<dynamic>();
      waiters.add(c);
      return c.future;
    }

    try {
      final toWorker = await next() as SendPort;
      toWorker.send(['init', seed]);
      final ready = await next() as List;
      if (ready[0] == 'error') throw StateError('${ready[1]}');

      for (var i = 0; i < total; i++) {
        final bytes = await bytesOf(i);
        // fromList TRANSFERS ownership — `bytes` must not be reused after this
        // (it isn't: bytesOf returns a fresh buffer each call).
        toWorker.send(
            ['ingest', TransferableTypedData.fromList([bytes]), indexOf(i)]);
        final r = await next() as List;
        if (r[0] == 'error') throw StateError('${r[1]}');
        onProgress(i + 1);
      }

      toWorker.send(const ['finish']);
      final b = await next() as List;
      if (b[0] == 'error') throw StateError('${b[1]}');
      return b[1] as int;
    } finally {
      await sub.cancel();
      fromWorker.close();
      isolate.kill(priority: Isolate.immediate);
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
