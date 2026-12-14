// zkas_cache_test.dart — the pure "re-download only the delta" decision that
// backs the on-disk segment cache in ZkasAdapter.getBalance. Keeping this logic
// pure lets us test it without the native lib, a network, or path_provider.
import 'package:blockle_app/multichain/chains/zkas.dart';
import 'package:flutter_test/flutter_test.dart';

List<Map<String, dynamic>> _segs(List<String> shas) => [
      for (var i = 0; i < shas.length; i++)
        {'file': 'seg-$i.bin', 'index': i, 'sha256': shas[i]},
    ];

void main() {
  test('nothing cached → every segment is fetched', () {
    final segs = _segs(['aa', 'bb', 'cc']);
    expect(zkasMissingSegments(segs, <String>{}), [0, 1, 2]);
  });

  test('all cached → nothing is fetched', () {
    final segs = _segs(['aa', 'bb', 'cc']);
    expect(zkasMissingSegments(segs, {'aa', 'bb', 'cc'}), isEmpty);
  });

  test('tip advanced → only the new (uncached) segment is fetched', () {
    // Old segments aa,bb are cached; the manifest grew a new tip segment dd.
    final segs = _segs(['aa', 'bb', 'dd']);
    expect(zkasMissingSegments(segs, {'aa', 'bb'}), [2]);
  });

  test('a changed segment (new hash) is refetched even mid-chain', () {
    final segs = _segs(['aa', 'XX', 'cc']); // middle segment rewritten
    expect(zkasMissingSegments(segs, {'aa', 'bb', 'cc'}), [1]);
  });

  test('hash match is case-insensitive (manifest hex normalized to lower)', () {
    final segs = _segs(['AA', 'Bb']);
    expect(zkasMissingSegments(segs, {'aa', 'bb'}), isEmpty);
  });
}
