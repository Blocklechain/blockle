// swap_store.dart — crash-safe persistence for in-flight swaps. A half-locked
// swap MUST survive an app kill so the background watcher can still refund it,
// so this uses the same discipline as the ZKas checkpoint: a self-describing
// file written in ONE atomic temp→rename, never a partial in-place mutation.
//
// File format:  "BSW1" | u32 LE length | <utf8 JSON {version, swaps:[...]}>
// The length-prefixed, magic-tagged envelope makes a truncated/garbage file
// detectable (we discard and start empty) rather than silently misparsed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'swap_models.dart';

const _magic = 'BSW1';

/// Sealed storage for per-swap secrets (the HTLC preimage). Backed by
/// flutter_secure_storage in the app; tests inject an in-memory map. Kept OUT of
/// the swap record file so a plaintext state file never carries a preimage.
abstract class SwapSecrets {
  Future<void> putPreimage(String swapId, Uint8List preimage);
  Future<Uint8List?> getPreimage(String swapId);
  Future<void> deletePreimage(String swapId);
}

/// In-memory secrets, for tests and non-secure fallbacks.
class MemorySwapSecrets implements SwapSecrets {
  final _m = <String, Uint8List>{};
  @override
  Future<void> putPreimage(String id, Uint8List p) async => _m[id] = p;
  @override
  Future<Uint8List?> getPreimage(String id) async => _m[id];
  @override
  Future<void> deletePreimage(String id) async => _m.remove(id);
}

/// Persists the set of in-flight swaps to [file], atomically.
class SwapStore {
  SwapStore(this.file);

  final File file;
  final Map<String, SwapRecord> _byId = {};
  bool _loaded = false;

  /// Load from disk (idempotent). A missing/corrupt file yields an empty store.
  Future<void> load() async {
    _byId.clear();
    try {
      if (!await file.exists()) {
        _loaded = true;
        return;
      }
      final bytes = await file.readAsBytes();
      final decoded = _decode(bytes);
      for (final r in decoded) {
        _byId[r.swapId] = r;
      }
    } catch (_) {
      // Corrupt/partial file → start empty rather than crash. The watcher will
      // have nothing to resume, which is safe (no lock means nothing to refund).
      _byId.clear();
    }
    _loaded = true;
  }

  List<SwapRecord> all() {
    assert(_loaded, 'call load() before reading the SwapStore');
    return _byId.values.toList(growable: false);
  }

  List<SwapRecord> active() => all().where((r) => r.isActive).toList();

  SwapRecord? get(String swapId) => _byId[swapId];

  /// Upsert a record and flush atomically.
  Future<void> put(SwapRecord r) async {
    r.updatedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _byId[r.swapId] = r;
    await _flush();
  }

  /// Remove a (terminal) record and flush.
  Future<void> remove(String swapId) async {
    _byId.remove(swapId);
    await _flush();
  }

  Future<void> _flush() async {
    final payload = _encode(_byId.values.toList());
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(payload, flush: true);
    await tmp.rename(file.path); // atomic on the same filesystem
  }

  // ---- envelope codec (pure, testable) ----

  static Uint8List _encode(List<SwapRecord> swaps) {
    final json = utf8.encode(jsonEncode({
      'version': 1,
      'swaps': [for (final s in swaps) s.toJson()],
    }));
    final out = BytesBuilder();
    out.add(ascii.encode(_magic));
    final len = ByteData(4)..setUint32(0, json.length, Endian.little);
    out.add(len.buffer.asUint8List());
    out.add(json);
    return out.toBytes();
  }

  static List<SwapRecord> _decode(Uint8List bytes) {
    if (bytes.length < 8) throw const FormatException('swap file too short');
    final magic = ascii.decode(bytes.sublist(0, 4));
    if (magic != _magic) throw const FormatException('bad swap file magic');
    final len = ByteData.sublistView(bytes, 4, 8).getUint32(0, Endian.little);
    if (8 + len > bytes.length) throw const FormatException('swap file truncated');
    final json = jsonDecode(utf8.decode(bytes.sublist(8, 8 + len)))
        as Map<String, dynamic>;
    final list = (json['swaps'] as List).cast<Map>();
    return [for (final m in list) SwapRecord.fromJson(m.cast<String, dynamic>())];
  }

  /// Visible for tests: round-trip the envelope without touching disk.
  static Uint8List encodeForTest(List<SwapRecord> swaps) => _encode(swaps);
  static List<SwapRecord> decodeForTest(Uint8List bytes) => _decode(bytes);
}
