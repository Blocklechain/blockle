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

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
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

/// Thrown when a persisted checkpoint cannot be restored (format changed across
/// an app update, or the blob is corrupt). The caller catches it and rescans the
/// whole chain — a resume is never allowed to degrade into a wrong balance.
class _RestoreFailed implements Exception {
  const _RestoreFailed();
}

/// Outcome of a background watch-only sync: the balance before and after, so the
/// background task can fire a local notification only when it actually changed.
class ZkasBackgroundResult {
  const ZkasBackgroundResult(
      {required this.address, required this.before, required this.after});
  final String address;
  final int? before;
  final int after;

  bool get changed => before == null || before != after;
}

// ---- streaming scan isolate -------------------------------------------------
//
// A long-lived worker isolate owns the native scanner for one scan. Segments
// are TRANSFERRED in one at a time (zero-copy, so they are never duplicated
// across the isolate boundary the way Isolate.run would copy them), ingested,
// and freed — capping memory at ~one segment. This replaces the old
// "load every segment into a list, then copy the whole list into the scan
// isolate" path that OOM-crashed the app on a long chain.
//
// RESUME: instead of re-ingesting the whole chain from segment 0 every refresh
// (the old path — it re-trial-decrypted every historical note), the worker can
// RESTORE a persisted checkpoint and ingest only the new segments. It can also
// SNAPSHOT its state mid-scan (after the complete segments, before the growing
// tail) so the next refresh resumes from there. The snapshot NEVER includes the
// last (growing) segment, so a re-cut tail can't double-count.
//
// Wire protocol (List-tagged messages, all sendable):
//   worker → main : SendPort (first), ['ready'] | ['ingested']
//                   | ['snapshot', TransferableTypedData cp, int treeSize, Uint8List? leaf]
//                   | ['balance', n] | ['error', msg]
//   main → worker : ['init', Uint8List cred, bool isFvk]
//                   | ['restore', Uint8List cred, TransferableTypedData cp, bool isFvk]
//                   | ['ingest', TransferableTypedData, int index]
//                   | ['snapshot'] | ['finish']
//
// `cred` is the wallet ROOT seed (isFvk=false, foreground — can scan + later
// spend) or the 96-byte FULL VIEWING KEY (isFvk=true, background — watch-only).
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
          final cred = m[1] as Uint8List;
          final isFvk = m[2] as bool;
          final h = isFvk ? ffi!.newScannerFromFvk(cred) : ffi!.newScanner(cred);
          if (h == null) {
            toMain.send(const ['error', 'scanner init failed']);
            fromMain.close();
          } else {
            handle = h;
            toMain.send(const ['ready']);
          }
        case 'restore':
          ffi = ZkasFfi.instance;
          final cp = (m[2] as TransferableTypedData).materialize().asUint8List();
          final isFvk = m[3] as bool;
          final h = isFvk
              ? ffi!.newScannerFromFvkCheckpoint(m[1] as Uint8List, cp)
              : ffi!.newScannerFromCheckpoint(m[1] as Uint8List, cp);
          if (h == null) {
            // Incompatible/corrupt blob — tell main so it falls back to a full
            // rescan. Not an error: a wrong balance is the only thing we refuse.
            toMain.send(const ['restore_failed']);
          } else {
            handle = h;
            toMain.send(const ['ready']);
          }
        case 'ingest':
          final bytes =
              (m[1] as TransferableTypedData).materialize().asUint8List();
          ffi!.ingestSegment(handle!, bytes, m[2] as int);
          toMain.send(const ['ingested']);
        case 'snapshot':
          final cp = ffi!.checkpointScanner(handle!);
          final ts = ffi!.scannerTreeSize(handle!);
          final leaf = ffi!.scannerFrontierLeaf(handle!);
          toMain.send(
              ['snapshot', TransferableTypedData.fromList([cp]), ts, leaf]);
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

  // Resume state. The scanner's serialized checkpoint (on disk as `scan.cp`)
  // captures every segment up to and INCLUDING [_cpUptoIndex] — never the
  // growing tail. [_cpTreeSize]/[_cpLeaf] are that boundary's note-commitment
  // frontier; we re-check them against the current manifest before resuming, so
  // a reorg or a rebuilt manifest can never resume onto a mismatched history.
  int _cpUptoIndex = -1;
  int? _cpTreeSize;
  String? _cpLeaf;

  // Conditional-GET validator for the manifest, so an unchanged chain costs a
  // 304 with no body instead of re-downloading the whole manifest.
  String? _manifestEtag;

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
    final seedBytes = Uint8List.fromList(seed);
    // Persist the WATCH-ONLY viewing key (derived from the root) so a background
    // task can refresh this balance while the device is locked, without the
    // spending seed. Best-effort, fail-soft, and off the scan's critical path.
    unawaited(_persistFvk(address, seedBytes));
    try {
      final sompi =
          await _scanToBalance(address: address, cred: seedBytes, isFvk: false);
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

  /// The core scan→balance flow, shared by the foreground (seed) and background
  /// (watch-only FVK) paths. [cred] is the root seed when [isFvk] is false, else
  /// the 96-byte full viewing key. Returns the confirmed balance in sompi and
  /// updates the persisted memo/checkpoint. Throws on a hard failure (the caller
  /// falls back to the last-known balance).
  Future<int> _scanToBalance({
    required String address,
    required Uint8List cred,
    required bool isFvk,
  }) async {
    final dir = await _cacheDirectory();
    final mf = await _fetchManifest(dir);
    final segs = (mf['segments'] as List).cast<Map<String, dynamic>>();
    final tip = segs.isEmpty ? '' : segs.last['file'] as String;

    // Serve a memoized result if nothing changed. After _loadMemo this also
    // fires on the FIRST call of a fresh launch, so an unchanged chain tip costs
    // a single (conditional) manifest GET instead of any scan.
    if (_memoAddress == address && _memoTip == tip && _memoSompi != null) {
      return _memoSompi!;
    }

    // In-memory segment fallback when there's no disk cache (host tests).
    final mem = <int, Uint8List>{};

    // ---- resume decision ----------------------------------------------------
    // Reuse the persisted checkpoint iff it is for THIS wallet AND the current
    // manifest still agrees with the frontier it captured (nothing at or before
    // the checkpoint boundary was reorged / rebuilt). Otherwise full rescan.
    Uint8List? restoreCp;
    var startIdx = 0;
    if (_memoAddress == address &&
        _cpUptoIndex >= 0 &&
        _cpUptoIndex < segs.length &&
        _cpTreeSize != null &&
        _cpLeaf != null &&
        dir != null) {
      final to = segs[_cpUptoIndex]['to'] as Map<String, dynamic>;
      final frontierMatches = (to['size'] as num).toInt() == _cpTreeSize &&
          (to['leaf'] as String).toLowerCase() == _cpLeaf;
      if (frontierMatches) {
        final cp = await _readCheckpoint(dir);
        if (cp != null) {
          restoreCp = cp;
          startIdx = _cpUptoIndex + 1;
        }
      }
    }
    // A full rescan invalidates any stale checkpoint up front; a fresh one is
    // written during the scan if the chain has any complete segments.
    if (restoreCp == null) _clearCheckpointMemo();

    // One scan pass over [from .. last]. Snapshots the scanner AFTER the last
    // COMPLETE segment and BEFORE the growing tail, so the tail is never folded
    // into the checkpoint (a re-cut tail can't double-count on the next resume).
    Future<int> scan(int from, Uint8List? cp) async {
      final positions = [for (var i = from; i < segs.length; i++) i];
      final lastCompleteIdx = segs.length - 2;
      final snapshotAt = lastCompleteIdx >= from ? lastCompleteIdx : -1;
      await _downloadMissing(segs, positions, dir, mem);
      _progress.emit(ZkasScanProgress('Scanning', 0, positions.length));
      return _runScan(
        cred: cred,
        isFvk: isFvk,
        restoreCp: cp,
        positions: positions,
        snapshotAt: snapshotAt,
        segIndexOf: (i) => (segs[i]['index'] as num).toInt(),
        bytesOf: (i) => _segBytes(segs, i, dir, mem),
        onIngest: (done) =>
            _progress.emit(ZkasScanProgress('Scanning', done, positions.length)),
        onSnapshot: (cpBytes, treeSize, leaf) =>
            _persistCheckpoint(dir, segs, snapshotAt, cpBytes, treeSize, leaf),
      );
    }

    int sompi;
    try {
      sompi = await scan(startIdx, restoreCp);
    } on _RestoreFailed {
      // Checkpoint unusable (format changed across an app update, or corrupt).
      // Discard it and rescan the whole chain — never serve a partial balance.
      mem.clear();
      _clearCheckpointMemo();
      sompi = await scan(0, null);
    }

    _memoAddress = address;
    _memoTip = tip;
    _memoSompi = sompi;
    await _saveMemo();
    if (dir != null) {
      await _pruneSegments(
          dir, {for (final s in segs) (s['sha256'] as String).toLowerCase()});
    }
    return sompi;
  }

  /// WATCH-ONLY background refresh: resume-scan the shielded balance using the
  /// stored full viewing key (no spending seed), for a background task running
  /// while the app is backgrounded/locked. Returns the new balance in sompi, or
  /// null when it can't run yet (never scanned in the foreground, so no memo /
  /// no stored FVK). Fail-soft — never throws.
  Future<int?> syncWatchOnly() async {
    await _loadMemo();
    final address = _memoAddress;
    if (address == null) return null;
    final fvk = await _readFvk(address);
    if (fvk == null) return null;
    try {
      return await _scanToBalance(address: address, cred: fvk, isFvk: true);
    } catch (_) {
      return _memoSompi; // keep the last known balance on any failure
    } finally {
      _progress.emit(null);
    }
  }

  /// Entry point for the background task: refresh the persisted ZKas balance
  /// watch-only and report what changed, so the task can notify on a change.
  /// Null when there's nothing to sync (no foreground scan has happened yet).
  static Future<ZkasBackgroundResult?> backgroundSync() async {
    final a = ZkasAdapter();
    await a._loadMemo();
    final address = a._memoAddress;
    if (address == null) return null;
    final before = a._memoSompi;
    final after = await a.syncWatchOnly();
    if (after == null) return null;
    return ZkasBackgroundResult(address: address, before: before, after: after);
  }

  /// Download the segments at [positions] whose ciphertext isn't already cached
  /// (bounded parallel). Writes to disk when [dir] is available, else into [mem].
  Future<void> _downloadMissing(List<Map<String, dynamic>> segs,
      List<int> positions, Directory? dir, Map<int, Uint8List> mem) async {
    final cached = dir == null ? <String>{} : await _listCachedHashes(dir);
    final need = [
      for (final i in positions)
        if (!cached.contains((segs[i]['sha256'] as String).toLowerCase())) i
    ];
    if (need.isEmpty) return;
    _progress.emit(ZkasScanProgress('Downloading', 0, need.length));
    final queue = List<int>.from(need);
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
        _progress.emit(ZkasScanProgress('Downloading', ++fetched, need.length));
      }
    }

    await Future.wait([for (var k = 0; k < _fetchConcurrency; k++) dl()]);
  }

  /// The ciphertext of segment position [i], from the disk cache or [mem],
  /// self-healing (re-fetch) if a cached file vanished between phases.
  Future<Uint8List> _segBytes(List<Map<String, dynamic>> segs, int i,
      Directory? dir, Map<int, Uint8List> mem) async {
    final s = segs[i];
    final want = (s['sha256'] as String).toLowerCase();
    Uint8List? b = dir != null ? await _readSegment(dir, want) : mem[i];
    if (b == null) {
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
  }

  /// Drive the scan isolate for one pass: either start fresh ([restoreCp] null)
  /// or RESUME from a checkpoint blob, then stream [positions] through the scanner
  /// one segment at a time (each TRANSFERRED zero-copy, so memory stays bounded).
  /// After ingesting the segment at position [snapshotAt] — and before the tail —
  /// it asks the worker to snapshot and hands the blob to [onSnapshot]. Finally it
  /// reads the balance. Throws [_RestoreFailed] if the checkpoint can't be restored.
  Future<int> _runScan({
    required Uint8List cred,
    required bool isFvk,
    required Uint8List? restoreCp,
    required List<int> positions,
    required int snapshotAt,
    required int Function(int i) segIndexOf,
    required Future<Uint8List> Function(int i) bytesOf,
    required void Function(int done) onIngest,
    required Future<void> Function(Uint8List cp, int treeSize, Uint8List? leaf)
        onSnapshot,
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
      if (restoreCp != null) {
        toWorker.send([
          'restore',
          cred,
          TransferableTypedData.fromList([restoreCp]),
          isFvk,
        ]);
      } else {
        toWorker.send(['init', cred, isFvk]);
      }
      final ready = await next() as List;
      if (ready[0] == 'restore_failed') throw const _RestoreFailed();
      if (ready[0] == 'error') throw StateError('${ready[1]}');

      var done = 0;
      for (final i in positions) {
        final bytes = await bytesOf(i);
        // fromList TRANSFERS ownership — `bytes` must not be reused after this
        // (it isn't: bytesOf returns a fresh buffer each call).
        toWorker.send(
            ['ingest', TransferableTypedData.fromList([bytes]), segIndexOf(i)]);
        final r = await next() as List;
        if (r[0] == 'error') throw StateError('${r[1]}');
        onIngest(++done);

        if (i == snapshotAt) {
          toWorker.send(const ['snapshot']);
          final snap = await next() as List;
          if (snap[0] == 'error') throw StateError('${snap[1]}');
          final cp =
              (snap[1] as TransferableTypedData).materialize().asUint8List();
          await onSnapshot(cp, snap[2] as int, snap[3] as Uint8List?);
        }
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
      _cpUptoIndex = (j['cpUptoIndex'] as num?)?.toInt() ?? -1;
      _cpTreeSize = (j['cpTreeSize'] as num?)?.toInt();
      _cpLeaf = (j['cpLeaf'] as String?)?.toLowerCase();
      _manifestEtag = j['manifestEtag'] as String?;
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
        'cpUptoIndex': _cpUptoIndex,
        'cpTreeSize': _cpTreeSize,
        'cpLeaf': _cpLeaf,
        'manifestEtag': _manifestEtag,
      }));
      await tmp.rename('${d.path}/scan.json');
    } catch (_) {
      // Non-fatal: next scan simply recomputes.
    }
  }

  // ---- resume: manifest conditional GET + checkpoint persistence ------------

  /// Fetch the segment manifest, using a cached copy + ETag so an unchanged chain
  /// costs a 304 (no body) instead of re-downloading it. The body is cached on
  /// disk beside the segments; on 304 (or any network failure with a cached copy)
  /// the cached body is parsed. Throws only when there is no usable manifest.
  Future<Map<String, dynamic>> _fetchManifest(Directory? dir) async {
    final url = Uri.parse('$chainFilesBase/manifest-v2.json');
    final cacheFile = dir == null ? null : File('${dir.path}/manifest.json');
    try {
      final headers = <String, String>{};
      if (_manifestEtag != null && cacheFile != null) {
        headers['If-None-Match'] = _manifestEtag!;
      }
      final resp =
          await http.get(url, headers: headers).timeout(const Duration(seconds: 20));
      if (resp.statusCode == 304 && cacheFile != null && await cacheFile.exists()) {
        return jsonDecode(await cacheFile.readAsString()) as Map<String, dynamic>;
      }
      if (resp.statusCode != 200) {
        throw StateError('manifest HTTP ${resp.statusCode}');
      }
      final mf = jsonDecode(resp.body) as Map<String, dynamic>;
      _manifestEtag = resp.headers['etag'];
      if (cacheFile != null) {
        try {
          final tmp = File('${cacheFile.path}.tmp');
          await tmp.writeAsString(resp.body);
          await tmp.rename(cacheFile.path);
        } catch (_) {}
      }
      return mf;
    } catch (e) {
      // Offline but we have a cached manifest → use it (the scan then serves the
      // memoized balance for the cached tip). Only rethrow if there's nothing.
      if (cacheFile != null && await cacheFile.exists()) {
        return jsonDecode(await cacheFile.readAsString()) as Map<String, dynamic>;
      }
      rethrow;
    }
  }

  /// Persist a checkpoint snapshot taken after segment position [uptoIndex].
  /// The blob is verified against the manifest's signed frontier first; on any
  /// mismatch (which would mean our decode disagrees with the chain) the
  /// checkpoint is dropped rather than stored, so the next refresh rescans in
  /// full instead of resuming onto a wrong position.
  Future<void> _persistCheckpoint(
      Directory? dir,
      List<Map<String, dynamic>> segs,
      int uptoIndex,
      Uint8List cp,
      int treeSize,
      Uint8List? leaf) async {
    if (dir == null || uptoIndex < 0 || uptoIndex >= segs.length) return;
    final to = segs[uptoIndex]['to'] as Map<String, dynamic>;
    final wantSize = (to['size'] as num).toInt();
    final wantLeaf = (to['leaf'] as String).toLowerCase();
    final gotLeaf = leaf == null ? null : _hex(leaf);
    if (treeSize != wantSize || gotLeaf != wantLeaf) {
      // Decode disagrees with the signed frontier — do not trust a resume from
      // here. Drop any checkpoint so the next scan rebuilds from scratch.
      _clearCheckpointMemo();
      try {
        await File('${dir.path}/scan.cp').delete();
      } catch (_) {}
      return;
    }
    try {
      final tmp = File('${dir.path}/scan.cp.tmp');
      await tmp.writeAsBytes(cp);
      await tmp.rename('${dir.path}/scan.cp');
      _cpUptoIndex = uptoIndex;
      _cpTreeSize = treeSize;
      _cpLeaf = wantLeaf;
    } catch (_) {
      // Non-fatal: next scan recomputes from the last good checkpoint (or full).
    }
  }

  /// Read the persisted checkpoint blob, or null if absent/unreadable.
  Future<Uint8List?> _readCheckpoint(Directory dir) async {
    try {
      final f = File('${dir.path}/scan.cp');
      if (!await f.exists()) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// Forget the in-memory checkpoint position (the blob on disk is overwritten
  /// or deleted by the next [_persistCheckpoint]).
  void _clearCheckpointMemo() {
    _cpUptoIndex = -1;
    _cpTreeSize = null;
    _cpLeaf = null;
  }

  // ---- watch-only viewing key for background sync ---------------------------
  //
  // The 96-byte FULL VIEWING KEY is stored in the OS keychain with
  // `first_unlock` accessibility — readable by a background task after the user
  // has unlocked the device once since boot, but never while it has not been
  // unlocked at all. It can SEE the balance, never spend. The spending seed is
  // never stored here. Keyed by address so a multi-wallet device keeps them
  // separate.

  /// Keychain/keystore for the watch-only FVK. `first_unlock` is what lets the
  /// background sync read it while the screen is locked.
  static const _fvkStore = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  String _fvkKey(String address) => 'zkas_fvk:$address';

  /// Derive the watch-only FVK from the root [seed] and persist it for [address]
  /// (idempotent, fail-soft, never throws into the caller). Does nothing if it's
  /// already stored, so the hot path doesn't re-write the keychain every refresh.
  Future<void> _persistFvk(String address, Uint8List seed) async {
    try {
      final key = _fvkKey(address);
      if (await _fvkStore.read(key: key) != null) return;
      final fvk = _ffi.fvkFromRoot(seed);
      await _fvkStore.write(key: key, value: base64Encode(fvk));
    } catch (_) {
      // Non-fatal: background sync just won't run until a later scan stores it.
    }
  }

  /// Read the stored watch-only FVK for [address], or null if absent/unreadable
  /// (e.g. the device has not been unlocked since boot).
  Future<Uint8List?> _readFvk(String address) async {
    try {
      final v = await _fvkStore.read(key: _fvkKey(address));
      if (v == null || v.isEmpty) return null;
      final b = base64Decode(v);
      return b.length == 96 ? b : null;
    } catch (_) {
      return null;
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

  static String _sha256hex(Uint8List bytes) => _hex(SHA256Digest().process(bytes));

  static String _hex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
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
