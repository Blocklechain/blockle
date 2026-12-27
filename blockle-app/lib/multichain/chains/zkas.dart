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

import 'package:flutter/foundation.dart' show visibleForTesting;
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

/// Thrown when a wallet "birthday" frontier can't seed the scanner (the manifest
/// frontier was inconsistent). The caller catches it and scans from genesis — a
/// birthday is an optimisation and is never allowed to degrade into a wrong
/// balance by starting at the wrong position.
class _BirthdayFailed implements Exception {
  const _BirthdayFailed();
}

/// A note-commitment tree frontier at a segment boundary, taken from the signed
/// manifest's `to` field. Seeds a scanner at a wallet birthday so the history
/// before it is never downloaded, decrypted, or hashed. [leaf] is null only for
/// the empty tree ([size] 0 = genesis, i.e. no birthday).
class ZkasFrontier {
  const ZkasFrontier(
      {required this.size, required this.leaf, required this.ommers});
  final int size;
  final Uint8List? leaf;
  final List<Uint8List> ommers;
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
        case 'init_frontier':
          // Start at a wallet BIRTHDAY: seed the note-commitment tree from the
          // signed manifest frontier so the device skips all history before it.
          ffi = ZkasFfi.instance;
          final cred = m[1] as Uint8List;
          final isFvk = m[2] as bool;
          final size = m[3] as int;
          final leaf = m[4] as Uint8List?;
          final ommers = (m[5] as List).cast<Uint8List>();
          final h = isFvk
              ? ffi!.newScannerFromFvkFrontier(cred, size, leaf, ommers)
              : ffi!.newScannerFromRootFrontier(cred, size, leaf, ommers);
          if (h == null) {
            // Inconsistent birthday frontier — tell main to fall back to a full
            // genesis scan rather than ever trust a wrong start / balance.
            toMain.send(const ['birthday_failed']);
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
        // ---- shielded SEND ops (piece A) — run on the live scanner at tip ----
        // The spending ROOT is passed per-op (the scanner itself may be watch-only
        // during a balance scan, but a send is always seed-backed). mark_spent /
        // reclaim park-state is persisted by the adapter in pending_sends.json,
        // independent of the fragile tree checkpoint, and RE-APPLIED on each build.
        case 'reapply_pending':
          // Re-park previously-recorded in-flight sends so a rescan (which may have
          // discarded the checkpoint) never re-selects notes a send already spent.
          // Idempotent: a note already mined is gone from `notes`, so parks nothing.
          final pend = (jsonDecode(m[1] as String) as List).cast<Map>();
          for (final p in pend) {
            final positions = (p['positions'] as List).cast<int>();
            ffi!.markSpent(handle!, positions, p['txid'] as String,
                (p['submittedDaa'] as num).toInt(), (p['outflow'] as num).toInt());
          }
          toMain.send(const ['op_ok']);
        case 'tip_info':
          toMain.send(['op_tip', ffi!.scannerTreeSize(handle!), ffi!.lastDaa(handle!)]);
        case 'ingest_page':
          // One gateway page of live blocks past the manifest tip. rc 0 = applied,
          // 1 = reorged (nothing ingested). Advances the tree toward the chain tip
          // so a matured anchor can land inside the consensus maturity window.
          final pbytes =
              (m[1] as TransferableTypedData).materialize().asUint8List();
          toMain.send(['op_int', ffi!.ingestPage(handle!, pbytes)]);
        case 'spendable':
          final notes = ffi!.spendableNotes(handle!, m[1] as int);
          toMain.send(['op_json', jsonEncode([
            for (final n in notes) {'position': n.position, 'value': n.value}
          ])]);
        case 'build_send':
          final root = m[1] as Uint8List;
          final out = ffi!.buildSend(handle!, root, m[2] as String);
          toMain.send(['op_json', jsonEncode(out)]);
        case 'mark_spent':
          final n = ffi!.markSpent(handle!, (m[1] as List).cast<int>(),
              m[2] as String, m[3] as int, m[4] as int);
          toMain.send(['op_int', n]);
        case 'expiring':
          toMain.send(['op_json',
              jsonEncode(ffi!.expiringSpends(handle!, m[1] as int, m[2] as int))]);
        case 'reclaim_pass':
          final reclaimed = ffi!.reclaimPass(handle!,
              nowDaa: m[1] as int,
              maxAgeDaa: m[2] as int,
              stillInMempool: (m[3] as List).cast<String>().toSet());
          toMain.send(['op_json', jsonEncode([
            for (final r in reclaimed) {'txid': r.txid, 'value': r.value}
          ])]);
        case 'finish':
          final bal = ffi!.scannerBalance(handle!);
          // Dump the shielded history this scan folded in (before freeing the
          // scanner) so the adapter can persist + merge it for the activity feed.
          Uint8List hist;
          try {
            hist = ffi!.scannerHistory(handle!);
          } catch (_) {
            hist = Uint8List(0); // old engine without the symbol → no history
          }
          ffi!.freeScanner(handle!);
          handle = null;
          toMain.send(['balance', bal, TransferableTypedData.fromList([hist])]);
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

/// A minimal async mutex (no extra package): serializes send/park/reclaim so the
/// single native scanner handle is never driven by two operations at once.
class _Mutex {
  Future<void> _tail = Future.value();
  Future<T> synchronized<T>(Future<T> Function() fn) {
    final done = Completer<void>();
    final prior = _tail;
    _tail = done.future;
    return prior.then((_) => fn()).whenComplete(done.complete);
  }
}

class ZkasAdapter implements ChainAdapter, TxHistorySource {
  ZkasAdapter({
    ZkasFfi? ffi,
    this.explorerBase = '',
    this.chainFilesBase = 'https://zkas.info/shielded-chain',
    this.submitRelayBase = 'https://the.blockle.org/zkas',
    this.gatewayBase = 'https://the.blockle.org/zkas-gw',
    Future<Directory?> Function()? cacheRoot,
    http.Client? httpClient,
  })  : _ffiOverride = ffi,
        _cacheRootOverride = cacheRoot,
        _http = httpClient ?? http.Client();

  /// The thin non-custodial broadcast relay (zkas-submit-relay). The device
  /// proves + signs locally and POSTs the bundle to
  /// `$submitRelayBase/api/shielded/submit`; the relay wraps + forwards it to a
  /// zkasd node. No secret; it only broadcasts already-proven bytes.
  final String submitRelayBase;

  /// The shielded chain gateway (chain_gateway) — the node's public shielded
  /// reads over HTTPS. The signed manifest/segments only reach ~12 h behind the
  /// tip, but the consensus maturity window is ~[600, 27000] blocks, so after the
  /// Oct-2026 security fork a manifest-only anchor is "out of the maturity window".
  /// The gateway closes the gap: `/tip` (live DAA), `/blocks?after=<hash>` (the
  /// recent pages the engine ingests to advance its tree), and `/tree?below=<daa>`
  /// (the node-authoritative in-window anchor {size, leaf}). Public chain data only.
  final String gatewayBase;
  final http.Client _http;

  /// A pending (parked) spend older than this many DAA with no sign of landing is
  /// reclaimed. Set well beyond mempool lifetime so "old and unseen" means dropped;
  /// reclaim is fund-safe regardless (the engine re-removes a note if its spend
  /// later mines, and the node rejects any payment that re-used it meanwhile).
  static const int _reclaimMaxAgeDaa = 7200; // ~2h at ~1 block/s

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
  /// hundreds of sockets at once, but high enough to saturate a phone's link on
  /// the multi-GB first sync (each segment is several MB).
  static const int _fetchConcurrency = 8;

  // Held to derive the viewing key for scanning and spend proving.
  RootSecret? _root;

  // Serializes shielded send/park/reclaim on the single native scanner handle.
  final _Mutex _sendLock = _Mutex();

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
      // Serialize with send/park/reclaim on this instance so two scans never
      // race scan.cp / the memo (a park scan writing a checkpoint under a balance
      // scan's feet). Cross-instance (a background-sync adapter) overlap is a
      // pre-existing property of the shared cache, unchanged by this.
      final sompi = await _sendLock.synchronized(
          () => _scanToBalance(address: address, cred: seedBytes, isFvk: false));
      // Opportunistically reclaim any in-flight send that never landed — the
      // scanner is now caught up to tip. Fired AFTER releasing the lock (it takes
      // the lock itself); no-op without the send engine or when nothing is parked.
      if (_ffi.hasShieldedSend) {
        unawaited(runReclaimPass(address));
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

  /// The core scan→balance flow, shared by the foreground (seed) and background
  /// (watch-only FVK) paths. [cred] is the root seed when [isFvk] is false, else
  /// the 96-byte full viewing key. Returns the confirmed balance in sompi and
  /// updates the persisted memo/checkpoint. Throws on a hard failure (the caller
  /// falls back to the last-known balance).
  Future<int> _scanToBalance({
    required String address,
    required Uint8List cred,
    required bool isFvk,
    Future<void> Function(SendPort toWorker, Future<dynamic> Function() next)?
        preFinishOp,
  }) async {
    final dir = await _cacheDirectory();
    final mf = await _fetchManifest(dir);
    final segs = (mf['segments'] as List).cast<Map<String, dynamic>>();
    final tip = segs.isEmpty ? '' : segs.last['file'] as String;

    // The hook that runs on the LIVE scanner after all segments, before finish.
    // SEND passes its own (anchor + build). A pure BALANCE scan gets one that
    // pages the live window past the signed-manifest tip, so notes received in
    // the manifest's ~12 h trailing lag are counted (see [_pageLiveWindow]) — the
    // segment scan alone would show 0 for funds that are on-chain but too recent
    // to be in a signed segment. Gated on the engine actually having page ingest
    // and on there genuinely being a live window; otherwise null (segment-only,
    // exactly the previous behaviour — fail-safe for old engines / offline).
    Future<void> Function(SendPort, Future<dynamic> Function())? effectiveOp =
        preFinishOp;
    if (preFinishOp == null && segs.isNotEmpty && _ffi.hasIngestPage) {
      final mfDaa = ((segs.last['to'] as Map?)?['daa'] as num?)?.toInt() ?? 0;
      final liveTip = await _gatewayTipDaa(); // 0 on any failure (offline)
      if (liveTip > mfDaa) {
        effectiveOp = (toWorker, next) => _pageLiveWindow(toWorker, next, segs);
      }
    }

    // Serve a memoized result if nothing changed. After _loadMemo this also
    // fires on the FIRST call of a fresh launch, so an unchanged chain tip costs
    // a single (conditional) manifest GET instead of any scan.
    // A SEND op — or a balance scan with a live window to page in — needs a LIVE
    // scanner, so it never takes the memo short-circuit (the memo would hide the
    // recent-receipt delta). The memo still serves the offline / at-tip case.
    if (effectiveOp == null &&
        _memoAddress == address &&
        _memoTip == tip &&
        _memoSompi != null) {
      return _memoSompi!;
    }

    // In-memory segment fallback when there's no disk cache (host tests).
    final mem = <int, Uint8List>{};

    // ---- resume decision ----------------------------------------------------
    // Resume from the persisted checkpoint iff it is for THIS wallet AND the
    // current manifest still agrees with the frontier it captured (nothing at or
    // before the checkpoint boundary was reorged / rebuilt). The checkpoint file
    // is SELF-DESCRIBING — its boundary identity (address, index, frontier) is
    // written in the same atomic file as the blob — so a crash can never leave
    // the blob and its boundary out of sync. That is what lets us snapshot often
    // and resume EXACTLY where a kill left off. Otherwise: full rescan.
    Uint8List? restoreCp;
    var startIdx = 0;
    if (dir != null) {
      final cpFile = File('${dir.path}/scan.cp');
      if (await cpFile.exists()) {
        final cp = _decodeCheckpointFile(await cpFile.readAsBytes());
        final to = (cp != null && cp.uptoIndex >= 0 && cp.uptoIndex < segs.length)
            ? segs[cp.uptoIndex]['to'] as Map<String, dynamic>?
            : null;
        final usable = cp != null &&
            cp.address == address &&
            to != null &&
            (to['size'] as num).toInt() == cp.treeSize &&
            (to['leaf'] as String).toLowerCase() == cp.leaf;
        if (usable) {
          restoreCp = cp.blob;
          startIdx = cp.uptoIndex + 1;
          _cpUptoIndex = cp.uptoIndex;
          _cpTreeSize = cp.treeSize;
          _cpLeaf = cp.leaf;
        } else {
          // Stale (reorg / rebuilt manifest) or a different wallet — the blob is
          // unusable; drop it so a fresh checkpoint is written during this scan.
          try {
            await cpFile.delete();
          } catch (_) {}
        }
      }
    }
    if (restoreCp == null) _clearCheckpointMemo();

    // ---- birthday (fast-sync start) -----------------------------------------
    // With no usable checkpoint, start at the wallet's birthday frontier (if one
    // is stored) so the device skips ALL history before it — the single biggest
    // sync cost on this ~2.5 GB / ~22 M-output chain. The birthday is persisted as
    // a DAA score; find the last COMPLETE segment whose signed end-frontier is at
    // or before it and seed there, scanning only birthday→tip. The balance is
    // identical to a full genesis scan (engine-guaranteed): the seeded frontier
    // supplies every left sibling a later witness needs.
    ZkasFrontier? birthday;
    if (restoreCp == null) {
      final bDaa = await _readBirthdayDaa(address);
      if (bDaa != null && bDaa > 0) {
        var startSeg = -1;
        for (var i = 0; i < segs.length - 1; i++) {
          // never the growing tail
          final toDaa = ((segs[i]['to'] as Map)['daa'] as num).toInt();
          if (toDaa <= bDaa) {
            startSeg = i;
          } else {
            break;
          }
        }
        if (startSeg >= 0) {
          final to = segs[startSeg]['to'] as Map<String, dynamic>;
          birthday = ZkasFrontier(
            size: (to['size'] as num).toInt(),
            leaf: _hexToBytes(to['leaf'] as String),
            ommers: ((to['ommers'] as List).cast<String>())
                .map(_hexToBytes)
                .toList(),
          );
          startIdx = startSeg + 1;
        }
      }
    }

    // One scan pass over [from .. last]. Snapshots the scanner at a ~1% cadence
    // (and always after the last COMPLETE segment) — always BEFORE the growing
    // tail, so the tail is never folded into a checkpoint (a re-cut tail can't
    // double-count on resume). Progress is reported over the WHOLE chain, so a
    // resumed scan shows the percent it left off at instead of restarting at 0%.
    Future<int> scan(int from, Uint8List? cp, ZkasFrontier? bday) async {
      final positions = [for (var i = from; i < segs.length; i++) i];
      final lastCompleteIdx = segs.length - 2;
      final snapshotAt = lastCompleteIdx >= from ? lastCompleteIdx : -1;
      // PIPELINE: prefetch segments into the cache (bounded parallel) WHILE the
      // scanner decrypts, so the multi-GB download overlaps CPU instead of
      // blocking it. bytesOf() reads the cache and self-heals (re-fetches) any
      // segment the prefetch hasn't reached yet, so a swallowed prefetch failure
      // resurfaces exactly where that segment is actually needed.
      final prefetch =
          _downloadMissing(segs, positions, dir, mem).catchError((Object _) {});
      _progress.emit(ZkasScanProgress('Scanning', from, segs.length));
      try {
        return await _runScan(
          cred: cred,
          isFvk: isFvk,
          restoreCp: cp,
          birthday: bday,
          positions: positions,
          snapshotAt: snapshotAt,
          segIndexOf: (i) => (segs[i]['index'] as num).toInt(),
          bytesOf: (i) => _segBytes(segs, i, dir, mem),
          onIngest: (done) => _progress
              .emit(ZkasScanProgress('Scanning', from + done, segs.length)),
          onSnapshot: (uptoIndex, cpBytes, treeSize, leaf) => _persistCheckpoint(
              dir, address, segs, uptoIndex, cpBytes, treeSize, leaf),
          onHistory: (blob) => _mergeHistory(dir, address, blob),
          preFinishOp: effectiveOp,
        );
      } finally {
        await prefetch; // let the prefetcher settle before the pass returns
      }
    }

    int sompi;
    try {
      sompi = await scan(startIdx, restoreCp, birthday);
    } on _RestoreFailed {
      // Checkpoint unusable (format changed across an app update, or corrupt).
      // Discard it and rescan the whole chain — never serve a partial balance.
      mem.clear();
      _clearCheckpointMemo();
      sompi = await scan(0, null, null);
    } on _BirthdayFailed {
      // The birthday frontier didn't seed (inconsistent manifest frontier).
      // Scan from genesis — correct, just slower — never a wrong balance.
      mem.clear();
      _clearCheckpointMemo();
      sompi = await scan(0, null, null);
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
    // No progress emitted here: the caller runs this prefetch concurrently with
    // the scan, and the single 'Scanning' bar (segments decrypted / whole chain)
    // is the sync signal. Download order is ascending so the scan cursor, which
    // consumes in ascending order, finds each segment already cached.
    final queue = List<int>.from(need.reversed); // removeLast() pops ascending
    Future<void> dl() async {
      while (queue.isNotEmpty) {
        final si = queue.removeLast(); // ascending — just ahead of the scan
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
    ZkasFrontier? birthday,
    required List<int> positions,
    required int snapshotAt,
    required int Function(int i) segIndexOf,
    required Future<Uint8List> Function(int i) bytesOf,
    required void Function(int done) onIngest,
    required Future<void> Function(
            int uptoIndex, Uint8List cp, int treeSize, Uint8List? leaf)
        onSnapshot,
    Future<void> Function(Uint8List historyBlob)? onHistory,
    // Runs on the LIVE scanner at tip (all segments ingested) just before it is
    // finished + freed — the shielded SEND hook. Given the worker port and an
    // awaitable `next()`, it drives the build_send / mark_spent / reclaim ops and
    // captures their results in its own closure. Errors propagate (abort the send).
    Future<void> Function(
            SendPort toWorker, Future<dynamic> Function() next)?
        preFinishOp,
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
      } else if (birthday != null) {
        toWorker.send([
          'init_frontier',
          cred,
          isFvk,
          birthday.size,
          birthday.leaf,
          birthday.ommers,
        ]);
      } else {
        toWorker.send(['init', cred, isFvk]);
      }
      final ready = await next() as List;
      if (ready[0] == 'restore_failed') throw const _RestoreFailed();
      if (ready[0] == 'birthday_failed') throw const _BirthdayFailed();
      if (ready[0] == 'error') throw StateError('${ready[1]}');

      // Snapshot every `step` complete segments (~1% of the chain, capped near
      // 100 snapshots) AND always at the last complete segment. A snapshot only
      // ever lands on a COMPLETE segment (i <= snapshotAt), never the growing
      // tail — so an interrupted scan resumes from close to where it stopped.
      final fromPos = positions.isEmpty ? 0 : positions.first;
      final completeInPass = snapshotAt < 0 ? 0 : (snapshotAt - fromPos + 1);
      final step = completeInPass <= 100 ? 1 : ((completeInPass + 99) ~/ 100);

      var done = 0;
      var sinceSnap = 0;
      for (final i in positions) {
        final bytes = await bytesOf(i);
        // fromList TRANSFERS ownership — `bytes` must not be reused after this
        // (it isn't: bytesOf returns a fresh buffer each call).
        toWorker.send(
            ['ingest', TransferableTypedData.fromList([bytes]), segIndexOf(i)]);
        final r = await next() as List;
        if (r[0] == 'error') throw StateError('${r[1]}');
        onIngest(++done);
        sinceSnap++;

        final isComplete = snapshotAt >= 0 && i <= snapshotAt;
        if (isComplete && (i == snapshotAt || sinceSnap >= step)) {
          sinceSnap = 0;
          toWorker.send(const ['snapshot']);
          final snap = await next() as List;
          if (snap[0] == 'error') throw StateError('${snap[1]}');
          final cp =
              (snap[1] as TransferableTypedData).materialize().asUint8List();
          await onSnapshot(i, cp, snap[2] as int, snap[3] as Uint8List?);
        }
      }

      // SEND hook: the scanner is now at tip. Run the shielded-send ops on the
      // live handle before it is finished + freed.
      if (preFinishOp != null) {
        await preFinishOp(toWorker, next);
      }

      toWorker.send(const ['finish']);
      final b = await next() as List;
      if (b[0] == 'error') throw StateError('${b[1]}');
      if (onHistory != null && b.length > 2 && b[2] != null) {
        try {
          final hist = (b[2] as TransferableTypedData).materialize().asUint8List();
          if (hist.isNotEmpty) await onHistory(hist);
        } catch (_) {
          // History is best-effort; never let it fail a successful balance scan.
        }
      }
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

  // The checkpoint file is SELF-DESCRIBING so the blob and its boundary identity
  // are always written together in one atomic temp+rename — resume trusts this
  // file alone (scan.json carries only the last-known balance memo). Layout:
  //   "ZCP1" | u32 headerLen (big-endian) | headerJson(utf8) | raw checkpoint blob
  static const String _cpMagic = 'ZCP1';

  Uint8List _encodeCheckpointFile(String address, int uptoIndex, int treeSize,
      String leafHex, Uint8List blob) {
    final header = utf8.encode(jsonEncode({
      'address': address,
      'uptoIndex': uptoIndex,
      'treeSize': treeSize,
      'leaf': leafHex,
    }));
    final out = BytesBuilder();
    out.add(ascii.encode(_cpMagic));
    final len = ByteData(4)..setUint32(0, header.length, Endian.big);
    out.add(len.buffer.asUint8List());
    out.add(header);
    out.add(blob);
    return out.toBytes();
  }

  ({String address, int uptoIndex, int treeSize, String leaf, Uint8List blob})?
      _decodeCheckpointFile(Uint8List bytes) {
    try {
      if (bytes.length < 8) return null;
      if (ascii.decode(bytes.sublist(0, 4)) != _cpMagic) return null;
      final hlen = ByteData.sublistView(bytes, 4, 8).getUint32(0, Endian.big);
      if (8 + hlen > bytes.length) return null;
      final h = jsonDecode(utf8.decode(bytes.sublist(8, 8 + hlen)))
          as Map<String, dynamic>;
      return (
        address: h['address'] as String,
        uptoIndex: (h['uptoIndex'] as num).toInt(),
        treeSize: (h['treeSize'] as num).toInt(),
        leaf: (h['leaf'] as String).toLowerCase(),
        blob: Uint8List.fromList(Uint8List.sublistView(bytes, 8 + hlen)),
      );
    } catch (_) {
      return null;
    }
  }

  /// Test-only thin wrappers over the self-describing checkpoint (de)serializer,
  /// so a regression in the byte format — which would corrupt resume or, worse,
  /// a balance — is caught without the native engine or a network.
  @visibleForTesting
  Uint8List encodeCheckpointForTest(
          String address, int uptoIndex, int treeSize, String leafHex, Uint8List blob) =>
      _encodeCheckpointFile(address, uptoIndex, treeSize, leafHex, blob);

  @visibleForTesting
  Map<String, Object?>? decodeCheckpointForTest(Uint8List bytes) {
    final d = _decodeCheckpointFile(bytes);
    return d == null
        ? null
        : {
            'address': d.address,
            'uptoIndex': d.uptoIndex,
            'treeSize': d.treeSize,
            'leaf': d.leaf,
            'blob': d.blob,
          };
  }

  /// Persist a checkpoint snapshot taken after segment position [uptoIndex].
  /// The blob is verified against the manifest's signed frontier first; on any
  /// mismatch (which would mean our decode disagrees with the chain) the
  /// checkpoint is dropped rather than stored, so the next refresh rescans in
  /// full instead of resuming onto a wrong position.
  Future<void> _persistCheckpoint(
      Directory? dir,
      String address,
      List<Map<String, dynamic>> segs,
      int uptoIndex,
      Uint8List cp,
      int treeSize,
      Uint8List? leaf) async {
    if (dir == null || uptoIndex < 0 || uptoIndex >= segs.length) return;
    final to = segs[uptoIndex]['to'] as Map<String, dynamic>?;
    if (to == null) return; // no signed frontier here — can't verify, skip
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
      final file =
          _encodeCheckpointFile(address, uptoIndex, treeSize, wantLeaf, cp);
      final tmp = File('${dir.path}/scan.cp.tmp');
      await tmp.writeAsBytes(file);
      await tmp.rename('${dir.path}/scan.cp');
      _cpUptoIndex = uptoIndex;
      _cpTreeSize = treeSize;
      _cpLeaf = wantLeaf;
    } catch (_) {
      // Non-fatal: next scan recomputes from the last good checkpoint (or full).
    }
  }

  /// Forget the in-memory checkpoint position (the blob on disk is overwritten
  /// or deleted by the next [_persistCheckpoint]).
  void _clearCheckpointMemo() {
    _cpUptoIndex = -1;
    _cpTreeSize = null;
    _cpLeaf = null;
  }

  static Uint8List _hexToBytes(String hex) {
    final h = hex.length.isOdd ? '0$hex' : hex;
    final out = Uint8List(h.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  // ---- wallet birthday (fast-sync start) -----------------------------------
  //
  // A "birthday" is the DAA score at/after which a wallet could first own a note.
  // Stored per address (NOT secret — a public chain position) in zkas-birthday.json.
  // On the next cold scan the adapter seeds the scanner at the manifest frontier
  // of the last segment ending at/before it, skipping everything earlier. A fresh
  // wallet's birthday is the current tip (→ near-instant first sync); a restored
  // wallet's is the user's "funded since" date mapped to a DAA via two signed
  // segment time-anchors. See [_scanToBalance]'s birthday block.

  Future<File?> _birthdayFile() async {
    final d = await _cacheDirectory();
    return d == null ? null : File('${d.path}/zkas-birthday.json');
  }

  Future<Map<String, dynamic>> _readBirthdays() async {
    try {
      final f = await _birthdayFile();
      if (f == null || !await f.exists()) return {};
      return (jsonDecode(await f.readAsString()) as Map).cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  Future<int?> _readBirthdayDaa(String address) async {
    final v = (await _readBirthdays())[address];
    return v is num ? v.toInt() : null;
  }

  Future<void> _writeBirthdayDaa(String address, int? daa) async {
    try {
      final f = await _birthdayFile();
      if (f == null) return;
      final m = await _readBirthdays();
      if (daa == null) {
        m.remove(address);
      } else {
        m[address] = daa;
      }
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode(m));
      await tmp.rename(f.path);
    } catch (_) {
      // Non-fatal: worst case the next scan starts from genesis.
    }
  }

  /// Discard the persisted scan state (checkpoint + memo) so the next scan
  /// restarts — used when the birthday changes under the wallet.
  Future<void> _resetScanState(Directory? dir) async {
    _clearCheckpointMemo();
    _memoSompi = null;
    _memoTip = null;
    if (dir != null) {
      for (final name in ['scan.cp', 'scan.json']) {
        try {
          await File('${dir.path}/$name').delete();
        } catch (_) {}
      }
    }
  }

  /// Record a freshly-CREATED wallet's birthday as the current chain tip, so its
  /// first scan skips the entire history (a new wallet cannot own anything that
  /// existed before it). Call once, right after a new mnemonic is generated.
  /// Fail-soft — on any error the wallet simply does a normal (full) first scan.
  Future<void> setFreshBirthdayToTip(String address) async {
    try {
      final dir = await _cacheDirectory();
      final mf = await _fetchManifest(dir);
      final segs = (mf['segments'] as List).cast<Map<String, dynamic>>();
      if (segs.isEmpty) return;
      final tipDaa = ((segs.last['to'] as Map)['daa'] as num).toInt();
      await _writeBirthdayDaa(address, tipDaa);
    } catch (_) {}
  }

  /// Set a RESTORED wallet's birthday from the user's "funded since" [date]: map
  /// it to a DAA via two signed segment time-anchors, biased one whole segment
  /// EARLIER so an imprecise date can NEVER skip a real note (over-scanning is
  /// safe and merely slower; under-scanning would under-report the balance).
  /// Clears the scan state so the next scan restarts at the new birthday.
  /// Fail-soft: on any uncertainty it clears the birthday (→ full scan) rather
  /// than risk a wrong start. Returns the DAA set, or null if it fell back.
  Future<int?> setBirthdayAtDate(String address, DateTime date) async {
    try {
      final dir = await _cacheDirectory();
      final mf = await _fetchManifest(dir);
      final segs = (mf['segments'] as List).cast<Map<String, dynamic>>();
      final segmentDaa = (mf['segment_daa'] as num?)?.toInt() ?? 0;
      if (segs.length < 2) {
        await _writeBirthdayDaa(address, null);
        return null;
      }
      final daa = await _daaForDate(
          segs, dir, date.millisecondsSinceEpoch, segmentDaa);
      await _writeBirthdayDaa(address, daa);
      await _resetScanState(dir);
      return daa;
    } catch (_) {
      await _writeBirthdayDaa(address, null);
      return null;
    }
  }

  /// Forget a stored birthday (→ next scan is a full genesis scan). Also resets
  /// the scan state so the fuller scan actually runs.
  Future<void> clearBirthday(String address) async {
    await _writeBirthdayDaa(address, null);
    await _resetScanState(await _cacheDirectory());
  }

  /// The wallet's 96-byte **watch-only Full Viewing Key**, derived from the BIP39
  /// [rootSeed]. It can SEE the shielded balance + full receive history but can
  /// NEVER spend. This is the credential to export for a watch-only scan or to
  /// diagnose a balance (ZKas has no per-address private key — the seed is the
  /// spending backup). Returns null when the shielded engine isn't available
  /// (e.g. web) or derivation fails — never throws into the caller.
  Uint8List? viewingKeyFromRoot(Uint8List rootSeed) {
    try {
      return _ffi.fvkFromRoot(rootSeed);
    } catch (_) {
      return null;
    }
  }

  // ---- shielded transaction history ----------------------------------------
  //
  // The engine records a HistoryEntry per shielded receive/send/coinbase during a
  // scan and exposes them via the `zkas_scanner_history` FFI. A scan only dumps
  // what IT folded in (an incremental checkpoint scan = only the new blocks), so
  // we persist + merge by (txid,kind,daa) across refreshes. Shielded history is
  // private: it lives only on-device, derived from the wallet's own notes — no
  // public explorer can produce it.

  Future<File?> _historyFile(Directory? dir) async {
    final d = dir ?? await _cacheDirectory();
    return d == null ? null : File('${d.path}/zkas-history.json');
  }

  /// Decode the engine history blob (u32 LE count, then fixed 65-byte records:
  /// kind(u8) | amount(u64 LE) | fee(u64 LE) | daa(u64 LE) | ts_ms(u64 LE) |
  /// txid(32)) into row maps. Pure + testable.
  static List<Map<String, dynamic>> decodeHistoryBlob(Uint8List b) {
    if (b.length < 4) return const [];
    final bd = ByteData.sublistView(b);
    final count = bd.getUint32(0, Endian.little);
    const rec = 65;
    const kinds = ['coinbase', 'received', 'sent'];
    final rows = <Map<String, dynamic>>[];
    var off = 4;
    for (var i = 0; i < count && off + rec <= b.length; i++) {
      final kind = b[off];
      rows.add({
        'txid': _bytesToHex(b.sublist(off + 33, off + 65)),
        'kind': kinds[kind < 0 || kind > 2 ? 1 : kind],
        'amount': bd.getUint64(off + 1, Endian.little),
        'fee': bd.getUint64(off + 9, Endian.little),
        'daa': bd.getUint64(off + 17, Endian.little),
        'ts': bd.getUint64(off + 25, Endian.little),
      });
      off += rec;
    }
    return rows;
  }

  static String _histKey(Map<String, dynamic> r) =>
      '${r['txid']}:${r['kind']}:${r['daa']}';

  static String _bytesToHex(List<int> b) =>
      [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

  /// Merge a freshly-dumped history blob into the persisted per-address store,
  /// deduped by (txid,kind,daa) and sorted newest-first. Atomic temp→rename.
  Future<void> _mergeHistory(Directory? dir, String address, Uint8List blob) async {
    try {
      final f = await _historyFile(dir);
      if (f == null) return;
      final fresh = decodeHistoryBlob(blob);
      if (fresh.isEmpty) return;
      // SINGLE read-modify-write. Reading the file twice (once for this address,
      // once for "all") let a concurrent writer's entries, added between the two
      // reads, be clobbered when we wrote a stale merged list back — dropping
      // transactions. Read once, merge fresh into it, write once.
      Map<String, dynamic> all = {};
      if (await f.exists()) {
        final existing = jsonDecode(await f.readAsString());
        if (existing is Map) all = existing.cast<String, dynamic>();
      }
      final store = <String, Map<String, dynamic>>{};
      final prior = all[address];
      if (prior is List) {
        for (final r in prior.cast<Map>()) {
          store[_histKey(r.cast<String, dynamic>())] = r.cast<String, dynamic>();
        }
      }
      for (final r in fresh) {
        store[_histKey(r)] = r;
      }
      all[address] = store.values.toList()
        ..sort((a, b) => (b['daa'] as int).compareTo(a['daa'] as int));
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode(all));
      await tmp.rename(f.path);
    } catch (_) {
      // History is best-effort — never throw into the scan/balance path.
    }
  }

  /// Shielded chains have no public per-tx explorer (notes are private), so the
  /// in-app scanned history IS the authoritative view. No address explorer URL.
  @override
  String explorerAddress(String address) => '';

  /// Activity-engine history rows for [address], mapped from the on-device
  /// scanned shielded history. ZKas has no from/to (shielded), so direction is
  /// explicit (received/coinbase → in, sent → out).
  @override
  Future<List<Map<String, dynamic>>> history(String address) async {
    final rows = await historyRows(address);
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final kind = (r['kind'] as String?) ?? 'received';
      final fee = (r['fee'] as int?) ?? 0;
      out.add({
        'txid': r['txid'],
        'ts': r['ts'] ?? 0,
        'amount': r['amount'] ?? 0,
        if (fee > 0) 'fee': fee,
        'direction': kind == 'sent' ? 'out' : 'in',
        'asset': native.toJson(),
        'status': 'confirmed',
      });
    }
    return out;
  }

  /// The persisted shielded history rows for [address], newest-first. Each row:
  /// {txid, kind: coinbase|received|sent, amount(sompi int), fee, daa, ts(ms)}.
  /// Empty when nothing has been scanned yet or the store is unavailable.
  Future<List<Map<String, dynamic>>> historyRows(String address) async {
    try {
      final f = await _historyFile(null);
      if (f == null || !await f.exists()) return const [];
      final all = jsonDecode(await f.readAsString());
      final rows = (all is Map) ? all[address] : null;
      if (rows is! List) return const [];
      return rows.cast<Map>().map((e) => e.cast<String, dynamic>()).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Map a wall-clock [whenMs] to a DAA score from two signed time-anchors
  /// (segment 0's and the tip segment's last-block (daa, timestamp)), biased
  /// [segmentDaa] (one segment) EARLIER. null when the date is at/under genesis
  /// (→ no birthday, full scan) or the anchors can't be read.
  Future<int?> _daaForDate(List<Map<String, dynamic>> segs, Directory? dir,
      int whenMs, int segmentDaa) async {
    final mem = <int, Uint8List>{};
    final last = segs.length - 1;
    final a0 = _ffi.segmentTimeAnchor(
        await _segBytes(segs, 0, dir, mem), (segs[0]['index'] as num).toInt());
    final aN = _ffi.segmentTimeAnchor(await _segBytes(segs, last, dir, mem),
        (segs[last]['index'] as num).toInt());
    if (a0 == null || aN == null || aN.tsMs <= a0.tsMs || aN.daa <= a0.daa) {
      return null;
    }
    final msPerDaa = (aN.tsMs - a0.tsMs) / (aN.daa - a0.daa);
    if (msPerDaa <= 0) return null;
    final daa = a0.daa + ((whenMs - a0.tsMs) / msPerDaa).floor();
    final biased = daa - segmentDaa; // one segment earlier — the safe direction
    if (biased <= 0) return null; // at/under genesis → scan everything
    final tipDaa = ((segs.last['to'] as Map)['daa'] as num).toInt();
    return biased >= tipDaa ? tipDaa : biased;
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

  /// The matured-anchor leaf count the node accepts for a spend. The node commits
  /// a shielded accumulator root ONLY at BLOCK boundaries, and only once it is
  /// `shielded_anchor_depth` (600, + slack) deep. An arbitrary mid-chain leaf
  /// count is a root the node never committed, so it rejects the payment as
  /// "anchor not final (non-canonical source)"; a too-recent one as "out of the
  /// maturity window". The device's known CANONICAL block boundaries are the
  /// SIGNED manifest segment frontiers, so anchor at the newest segment boundary
  /// that is both matured (its end-DAA at least anchor_depth+slack below the tip)
  /// and within the scanned tree. Returns 0 when none qualifies yet — the engine
  /// then reports a clear "could not build" instead of a rejected broadcast.
  /// INTERIM: segment granularity is coarse (~one segment back); a precise finer
  /// anchor needs the mobile engine to expose per-block boundary leaf counts
  /// (zkas-walletd keeps exactly such a map).
  /// The live tip DAA score from the chain gateway (`/tip`). 0 on any failure.
  Future<int> _gatewayTipDaa() async {
    try {
      final resp = await _http
          .get(Uri.parse('$gatewayBase/tip'))
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return 0;
      final j = jsonDecode(resp.body) as Map<String, dynamic>;
      return (j['virtual_daa_score'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// The node's shielded tree frontier at/below [belowDaa] (`/tree?below=`):
  /// `{block, daa, size, leaf, ommers}` — the matured anchor a spend roots at.
  Future<Map<String, dynamic>> _gatewayTree(int belowDaa) async {
    final resp = await _http
        .get(Uri.parse('$gatewayBase/tree?below=$belowDaa'))
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw StateError('anchor lookup failed (HTTP ${resp.statusCode})');
    }
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  /// One gateway page of live blocks after [after] (`/blocks?after=&limit=`), in
  /// the engine's `ingest_page` wire format, with the next cursor + at-tip flag
  /// the gateway names in its `x-next-after` / `x-at-tip` response headers.
  Future<({Uint8List bytes, String? nextAfter, bool atTip})> _gatewayPage(
      String after, int limit) async {
    final resp = await _http
        .get(Uri.parse('$gatewayBase/blocks?after=$after&limit=$limit'))
        .timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      throw StateError('page fetch failed (HTTP ${resp.statusCode})');
    }
    return (
      bytes: resp.bodyBytes,
      nextAfter: resp.headers['x-next-after'],
      atTip: resp.headers['x-at-tip'] == '1',
    );
  }

  /// Advance a BALANCE scanner from the signed-manifest tip to the live chain tip
  /// by paging the gateway's recent blocks (`ingest_page`) after the segment scan.
  ///
  /// WHY THIS EXISTS: the signed manifest/segments trail the live tip by up to
  /// ~12 h (one `segment_daa` window). The segment scan alone therefore stops at
  /// the manifest tip, so a note RECEIVED in that trailing window is invisible to
  /// the displayed balance — the wallet shows 0 for funds that are safely on-chain
  /// (verified: a watch-only FVK scan of just the live window surfaced a real
  /// balance the segment scan missed). This pages those recent blocks into the
  /// live scanner so recent receipts are counted. It mirrors the SEND path's
  /// catch-up, but for DISPLAY balance: the credited notes may not be spendable
  /// yet (a spend's anchor must be matured, ≥600 blocks deep) — that is expected;
  /// received-but-not-yet-spendable is still balance the user owns.
  ///
  /// Best-effort and fail-SAFE: any gateway error just stops paging and leaves the
  /// balance at the manifest tip (the previous behaviour) rather than failing the
  /// whole scan; a gateway-signalled reorg (rc 1) stops too, so the uncertain tail
  /// is never folded into the balance.
  Future<void> _pageLiveWindow(
    SendPort toWorker,
    Future<dynamic> Function() next,
    List<Map<String, dynamic>> segs,
  ) async {
    final mfTo = segs.isNotEmpty ? (segs.last['to'] as Map?) : null;
    var cursor = mfTo?['block'] as String?;
    if (cursor == null || cursor.isEmpty) return;
    _progress.emit(const ZkasScanProgress('Syncing recent', 0, 1));
    for (var i = 0; i < 400; i++) {
      ({Uint8List bytes, String? nextAfter, bool atTip}) page;
      try {
        page = await _gatewayPage(cursor!, 1000);
      } catch (_) {
        return; // offline / gateway down — keep the segment-tip balance
      }
      toWorker.send([
        'ingest_page',
        TransferableTypedData.fromList([page.bytes]),
      ]);
      final pr = await _expectOp(next, 'op_int');
      if ((pr[1] as int) == 1) return; // reorged — don't fold the uncertain tail in
      if (page.atTip || page.nextAfter == null || page.nextAfter!.isEmpty) {
        return;
      }
      cursor = page.nextAfter;
    }
  }

  @override
  Future<BuiltTx> buildSend(DerivedAccount account, SendRequest req) async {
    if (!_ffi.hasShieldedSend) {
      throw StateError('This build does not include the ZKas shielded-send engine');
    }
    final root = _root?.seed;
    if (root == null) {
      throw StateError('Unlock the wallet to send ZKas (the spending key is required)');
    }
    if (req.sendMax) {
      // Send-max needs the fee folded into note selection against the live set;
      // not wired yet. Refuse rather than silently send the wrong amount.
      throw StateError('Send-max is not supported for ZKas yet — enter an amount');
    }
    final amount = int.tryParse(req.amount) ?? 0;
    if (amount <= 0) throw StateError('Enter an amount greater than zero');

    // Signed manifest (cached / 304-cheap): its newest segment boundary is the
    // tree position the scan reached, and the starting cursor for gateway paging.
    final anchorMf = (await _fetchManifest(await _cacheDirectory()))['segments'];
    final segs = anchorMf is List
        ? anchorMf.cast<Map<String, dynamic>>()
        : const <Map<String, dynamic>>[];

    // One serialized send per wallet: the native scanner handle is a single
    // mutable pointer; concurrent build/park/reclaim would race it.
    //
    // NOTE (known, node-guarded): build does NOT durably reserve its inputs — only
    // broadcast records them to pending_sends.json. So building two sends without
    // broadcasting the first can prove two bundles over the same note. This cannot
    // lose funds: the shielded nullifier is unique, so the node accepts at most one
    // and refuses the other as a nullifier conflict (a clean "send failed", never a
    // double spend). The common build→review→broadcast flow is unaffected.
    return _sendLock.synchronized(() async {
      Map<String, dynamic>? built;
      await _scanToBalance(
        address: account.address,
        cred: root,
        isFvk: false,
        preFinishOp: (toWorker, next) async {
          // Re-park any still-in-flight sends FIRST so selection can't re-pick a
          // note an unconfirmed send already spent.
          final pending = await _loadPendingSends();
          toWorker.send(['reapply_pending', jsonEncode(pending)]);
          await _expectOp(next, 'op_ok').timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw StateError(
                'the wallet stopped responding while preparing the send; please try again'),
          );
          // ANCHOR (post Oct-2026 security fork): a shielded spend's anchor must sit
          // inside the consensus maturity window (~[600, 27000] blocks below the
          // tip) or the node rejects it as "out of the maturity window". The signed
          // manifest the segment scan built the tree from can be anywhere from fresh
          // to ~12 h behind, so:
          //   • FAST PATH — the manifest tip is already in-window: anchor there
          //     directly ({block, size} from the signed segment), no network.
          //   • CATCH-UP — the manifest tip is too deep: advance the tree to the live
          //     tip with gateway pages, then anchor on the node's own in-window state.
          //
          // SELF-ANCHOR, not a supplied root. The gateway/manifest expose a FRONTIER
          // ({size, leaf, ommers}) — `leaf` is the frontier's RIGHTMOST LEAF, NOT the
          // tree's Merkle root (the root is GlobalTree::from_state(size,leaf,ommers)
          // .root(), which only the engine can hash). Supplying `leaf` as
          // anchor_root_hex made build_send recompute its own root and reject the
          // mismatch ("this wallet's tree disagrees with the signed anchor"). So we
          // pass an EMPTY anchor_root_hex: the engine then self-anchors, deriving the
          // canonical root from its OWN matured tree at `matured_leaves`
          // (witness_path_at). That is byte-identical to the node's root at
          // `anchor_block_hex` (same WalletDb core the web wallet ships), which the
          // node validates the bundle against. We still bind the exact in-window
          // block + leaf count, so a drifted tree fails loudly rather than silently.
          final liveTip = await _gatewayTipDaa();
          if (liveTip <= 0) {
            throw StateError('could not reach the shielded network; try again in a moment');
          }
          final mfTo = segs.isNotEmpty ? (segs.last['to'] as Map?) : null;
          final mfDaa = (mfTo?['daa'] as num?)?.toInt() ?? 0;
          final mfDepth = liveTip - mfDaa;
          int maturedLeaves;
          String anchorRoot;
          String anchorBlock;
          // Stay a touch inside [600, 27000] for reorg/rounding headroom.
          if (mfTo != null && mfDaa > 0 && mfDepth >= 700 && mfDepth <= 26000) {
            maturedLeaves = (mfTo['size'] as num?)?.toInt() ?? 0;
            anchorRoot = ''; // self-anchor — engine derives the canonical root
            anchorBlock = (mfTo['block'] as String?) ?? '';
          } else {
            // Page forward from the manifest's newest segment boundary block until
            // the engine's tree reaches the tip, then take the node's in-window anchor.
            var cursor = mfTo?['block'] as String?;
            if (cursor != null && cursor.isNotEmpty) {
              // Rough page estimate (~1000 blocks/page) for a real progress bar so
              // a long catch-up isn't a blank spinner.
              final estPages = mfDaa > 0
                  ? ((liveTip - mfDaa) / 1000).ceil().clamp(1, 400)
                  : 1;
              _progress.emit(ZkasScanProgress('Catching up', 0, estPages));
              for (var i = 0; i < 400; i++) {
                final page = await _gatewayPage(cursor!, 1000);
                toWorker.send([
                  'ingest_page',
                  TransferableTypedData.fromList([page.bytes])
                ]);
                // Bound the wait on the native ingest so a stalled worker fails
                // with a clear message instead of an eternal spinner.
                final pr = await _expectOp(next, 'op_int').timeout(
                  const Duration(seconds: 90),
                  onTimeout: () => throw StateError(
                      'syncing the shielded chain stalled on this device; please try the send again'),
                );
                if ((pr[1] as int) == 1) {
                  throw StateError(
                      'the shielded chain reorged while syncing — please try the send again');
                }
                _progress.emit(ZkasScanProgress('Catching up', i + 1, estPages));
                if (page.atTip ||
                    page.nextAfter == null ||
                    page.nextAfter!.isEmpty) {
                  break;
                }
                cursor = page.nextAfter;
              }
            }
            // /tree gives {block, leaf (root), size} ~700 blocks deep; build binds
            // the block into the sighash and witnesses every input against the root.
            final anchor = await _gatewayTree(liveTip > 800 ? liveTip - 700 : liveTip);
            maturedLeaves = (anchor['size'] as num?)?.toInt() ?? 0;
            anchorRoot = ''; // self-anchor — engine derives the canonical root
            anchorBlock = (anchor['block'] as String?) ?? '';
          }
          if (maturedLeaves <= 0 || anchorBlock.isEmpty) {
            throw StateError('the network did not return a usable anchor; try again shortly');
          }
          // The engine must have ingested at least up to the anchor's leaf count.
          toWorker.send(const ['tip_info']);
          final tipMsg = await _expectOp(next, 'op_tip').timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw StateError(
                'the wallet stopped responding while syncing; please try the send again'),
          );
          final treeSize = tipMsg[1] as int;
          if (treeSize < maturedLeaves) {
            throw StateError(
                'the wallet is still catching up to the network — try again in a moment');
          }
          final reqJson = jsonEncode({
            'payees': [
              {'to': req.to, 'amount': amount, 'memo': req.memo ?? ''}
            ],
            'matured_leaves': maturedLeaves,
            'anchor_root_hex': anchorRoot,
            'anchor_block_hex': anchorBlock,
          });
          // Generating the Halo 2 zero-knowledge proof. Single-threaded on-device
          // it is seconds, not the old multicore hang — but it is the slowest step,
          // so surface it rather than leave a blank spinner, and bound it so a future
          // regression fails legibly instead of looping forever with no error.
          _progress.emit(const ZkasScanProgress('Proving payment', 0, 1));
          toWorker.send(['build_send', root, reqJson]);
          final r = await _expectOp(next, 'op_json').timeout(
            const Duration(minutes: 4),
            onTimeout: () => throw StateError(
                'proving the payment timed out on this device; please try again'),
          );
          final out = jsonDecode(r[1] as String) as Map<String, dynamic>;
          if (out['error'] != null) {
            throw StateError('could not build the payment: ${out['error']}');
          }
          out['submittedDaa'] = liveTip;
          built = out;
        },
      ).timeout(
        // Final safety net: the individual steps (scan, catch-up paging, proving)
        // each have their own bound; this guarantees the whole build can NEVER
        // spin forever with no feedback — the earlier "eternal load, no error".
        const Duration(minutes: 8),
        onTimeout: () => throw StateError(
            'the send timed out while syncing to the network; please try again'),
      );
      final b = built;
      if (b == null) throw StateError('the send could not be built');
      final feeSompi = (b['fee'] as num).toInt();
      return BuiltTx(
        chain: id,
        raw: b['bundle_hex'] as String,
        txid: b['txid'] as String,
        fee: feeSompi.toString(),
        summary: req,
        extra: {
          'positions': (b['positions'] as List).cast<int>(),
          'outflow': (b['outflow'] as num).toInt(),
          'submittedDaa': (b['submittedDaa'] as num).toInt(),
          'address': account.address,
        },
      );
    });
  }

  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    final root = _root?.seed;
    if (root == null) throw StateError('Unlock the wallet to broadcast');
    final extra = tx.extra ?? const {};
    final positions = (extra['positions'] as List?)?.cast<int>() ?? const <int>[];
    final outflow = (extra['outflow'] as num?)?.toInt() ?? 0;
    final submittedDaa = (extra['submittedDaa'] as num?)?.toInt() ?? 0;
    final address = extra['address'] as String? ?? '';
    if (positions.isEmpty || submittedDaa <= 0) {
      throw StateError('this transaction is missing its park metadata; rebuild it');
    }

    return _sendLock.synchronized(() async {
      // 1) Broadcast the already-proven bundle through the non-custodial relay.
      final resp = await _http.post(
        Uri.parse('$submitRelayBase/api/shielded/submit'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({'bundle_hex': tx.raw}),
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        String why = 'HTTP ${resp.statusCode}';
        try {
          final j = jsonDecode(resp.body);
          if (j is Map && j['error'] != null) why = '${j['error']}';
        } catch (_) {}
        throw StateError('broadcast failed: $why');
      }
      // The txid is the DETERMINISTIC, bundle-derived id the engine computed
      // (payment_tx(bundle).id()); it is what the network knows the tx by. NEVER
      // trust the relay's echoed value for local fund-safety state — a buggy or
      // hostile relay could otherwise corrupt park tracking (park under a wrong id,
      // or an unparkable one). The relay is untrusted; its reply only confirms the
      // broadcast was accepted/queued.
      final txid = tx.txid;

      // 2) Record the in-flight send to durable storage BEFORE parking, so a crash
      //    between here and the park still lets a later re-apply + reclaim find it.
      await _addPendingSend({
        'txid': txid,
        'positions': positions,
        'submittedDaa': submittedDaa,
        'outflow': outflow,
      });

      // 3) Park the spent notes on the scanner + persist (so they can't be
      //    re-selected). A fresh scan-to-tip, then mark_spent on the live handle.
      try {
        await _scanToBalance(
          address: address,
          cred: root,
          isFvk: false,
          preFinishOp: (toWorker, next) async {
            final pending = await _loadPendingSends();
            toWorker.send(['reapply_pending', jsonEncode(pending)]);
            await _expectOp(next, 'op_ok');
            toWorker.send(['mark_spent', positions, txid, submittedDaa, outflow]);
            await _expectOp(next, 'op_int');
          },
        );
      } catch (_) {
        // The broadcast succeeded and the pending record is saved; parking will be
        // re-applied on the next scan. Never fail a sent payment on a park hiccup.
      }
      // Balance changed — the memo is stale.
      _memoSompi = null;
      return BroadcastResult(txid, true);
    });
  }

  /// Reclaim the notes of any in-flight send that never landed, returning them to
  /// spendable. Safe to call opportunistically (e.g. after a balance sync) when
  /// the wallet is caught up to tip. No-op without the shielded-send engine or a
  /// spending key. Prunes reclaimed sends from durable storage.
  Future<void> runReclaimPass(String address) async {
    if (!_ffi.hasShieldedSend) return;
    final root = _root?.seed;
    if (root == null) return;
    final pending = await _loadPendingSends();
    if (pending.isEmpty) return;
    await _sendLock.synchronized(() async {
      List<String> reclaimedTxids = const [];
      try {
        await _scanToBalance(
          address: address,
          cred: root,
          isFvk: false,
          preFinishOp: (toWorker, next) async {
            final pend = await _loadPendingSends();
            toWorker.send(['reapply_pending', jsonEncode(pend)]);
            await _expectOp(next, 'op_ok');
            toWorker.send(const ['tip_info']);
            final tip = await _expectOp(next, 'op_tip');
            final tipDaa = tip[2] as int;
            if (tipDaa <= 0) return;
            // Ask the engine which parked spends are old enough to reclaim, then ask
            // the NODE (via the relay) whether each is still in a mempool. One that
            // is isn't lost — it is renewed, not reclaimed. (Reclaim is fund-safe
            // even without this: a late-mining spend is re-removed on the next scan
            // and the node rejects any re-use meanwhile — this just avoids briefly
            // un-parking a live tx.)
            toWorker.send(['expiring', tipDaa, _reclaimMaxAgeDaa]);
            final exp = await _expectOp(next, 'op_json');
            final expiring = (jsonDecode(exp[1] as String) as List).cast<String>();
            final stillInMempool = <String>[];
            for (final txid in expiring) {
              if (await _relayMempoolHas(txid)) stillInMempool.add(txid);
            }
            toWorker.send(['reclaim_pass', tipDaa, _reclaimMaxAgeDaa, stillInMempool]);
            final r = await _expectOp(next, 'op_json');
            final list = (jsonDecode(r[1] as String) as List).cast<Map>();
            reclaimedTxids = [for (final e in list) e['txid'] as String];
          },
        );
      } catch (_) {
        return; // best-effort
      }
      if (reclaimedTxids.isNotEmpty) {
        await _removePendingSends(reclaimedTxids.toSet());
        _memoSompi = null;
      }
    });
  }

  // ---- durable in-flight (parked) send record -------------------------------
  // Kept SEPARATE from the tree checkpoint: a manifest change discards the
  // checkpoint and forces a rescan, which would otherwise wipe the parked state
  // and let a sent-but-unconfirmed note be re-selected (double spend). This file
  // is re-applied (mark_spent) on every scanner build, so parking survives any
  // rescan until the send confirms (notes gone → parks nothing) or is reclaimed.

  Future<File?> _pendingFile() async {
    final dir = await _cacheDirectory();
    if (dir == null) return null;
    return File('${dir.path}/pending_sends.json');
  }

  Future<List<Map<String, dynamic>>> _loadPendingSends() async {
    try {
      final f = await _pendingFile();
      if (f == null || !await f.exists()) return [];
      final j = jsonDecode(await f.readAsString());
      return j is List ? j.cast<Map<String, dynamic>>() : [];
    } catch (_) {
      return [];
    }
  }

  Future<void> _savePendingSends(List<Map<String, dynamic>> list) async {
    final f = await _pendingFile();
    if (f == null) return;
    // ATOMIC write: this file IS the double-spend guard, so a crash mid-write must
    // never truncate it to invalid JSON (which reapply_pending would read as [] →
    // park nothing → a sent note re-selectable). Write a temp, fsync, then rename
    // over the target (rename is atomic on the same filesystem).
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(list), flush: true);
    await tmp.rename(f.path);
  }

  Future<void> _addPendingSend(Map<String, dynamic> rec) async {
    final list = await _loadPendingSends();
    if (list.any((e) => e['txid'] == rec['txid'])) return; // idempotent
    list.add(rec);
    await _savePendingSends(list);
  }

  Future<void> _removePendingSends(Set<String> txids) async {
    final list = await _loadPendingSends();
    list.removeWhere((e) => txids.contains(e['txid']));
    await _savePendingSends(list);
  }

  /// Ask the relay whether [txidHex] is still in the node's mempool. Best-effort:
  /// any failure returns false (reclaim is fund-safe when it treats a tx as not-in-
  /// mempool — see runReclaimPass). Never throws into the reclaim pass.
  Future<bool> _relayMempoolHas(String txidHex) async {
    try {
      final resp = await _http
          .get(Uri.parse('$submitRelayBase/api/shielded/mempool-has?txid=$txidHex'))
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return false;
      final j = jsonDecode(resp.body);
      return j is Map && j['present'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Await the next worker message and assert its tag, surfacing worker errors.
  Future<List> _expectOp(Future<dynamic> Function() next, String tag) async {
    final m = await next() as List;
    if (m.isNotEmpty && m[0] == 'error') throw StateError('${m[1]}');
    if (m.isEmpty || m[0] != tag) {
      throw StateError('unexpected worker reply ${m.isEmpty ? '(empty)' : m[0]} (wanted $tag)');
    }
    return m;
  }

  @override
  String explorerTx(String txid) =>
      explorerBase.isEmpty ? txid : '$explorerBase/tx/$txid';
}
