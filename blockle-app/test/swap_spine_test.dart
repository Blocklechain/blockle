// Unit tests for the chain-agnostic swap spine: the crash-safe store envelope
// and the refund-on-expiry path (the single most important safety behaviour —
// a locked swap past its timelock must auto-refund even headless/offline-relay).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:blockle_app/multichain/chains/chain_adapter.dart';
import 'package:blockle_app/multichain/swap/htlc.dart';
import 'package:blockle_app/multichain/swap/escrow.dart';
import 'package:blockle_app/multichain/swap/escrow_client.dart';
import 'package:blockle_app/multichain/swap/relay_client.dart';
import 'package:blockle_app/multichain/swap/swap_models.dart';
import 'package:blockle_app/multichain/swap/swap_orchestrator.dart';
import 'package:blockle_app/multichain/swap/swap_store.dart';
import 'package:blockle_app/services/transports.dart';

AssetRef _native(String chain, String sym) =>
    AssetRef(chain: chain, kind: 'native', symbol: sym, decimals: 8);

SwapRecord _lockedSwap(String id, {required int timelock}) => SwapRecord(
      swapId: id,
      model: SwapModel.htlc,
      role: SwapRole.maker,
      ourLeg: SwapLeg(
          chain: 'bitcoin', asset: _native('bitcoin', 'BTC'), amount: '100000', counterparty: 'bc1qthem'),
      theirLeg: SwapLeg(
          chain: 'ethereum', asset: _native('ethereum', 'ETH'), amount: '5000000', counterparty: '0xus'),
      phase: SwapPhase.awaitingCounterparty,
      createdAt: 1000,
      hashlockHex: 'ab' * 32,
      ourTimelock: timelock,
      ourLockRef: 'btc:p2wsh:lockaddr',
      ourLockExtra: {'witnessScript': 'deadbeef'},
      ourBroadcastTxid: 'lockedtxid',
    );

/// A fake HTLC-capable adapter that records calls and returns canned BuiltTx.
class _FakeAdapter extends ChainAdapter with HtlcCapable, EscrowCapable {
  _FakeAdapter(this._id);
  final String _id;
  final List<String> calls = [];

  @override
  ChainId get id => _id;
  @override
  AssetRef get native => _native(_id, _id == 'bitcoin' ? 'BTC' : 'ETH');
  @override
  void unlock(RootSecret root) {}
  @override
  void lock() {}
  @override
  Future<DerivedAccount> deriveAccount(RootSecret root, {int index = 0}) async =>
      DerivedAccount(chain: _id, index: 0, address: 'us-$_id', publicKey: 'pk', scheme: 'secp256k1');
  @override
  Future<List<Balance>> getBalance(String a, {List<AssetRef>? tokens}) async => [];
  @override
  Future<List<Balance>> discoverTokens(String a) async => [];
  @override
  Future<BuiltTx> buildSend(DerivedAccount a, SendRequest r) async =>
      BuiltTx(chain: _id, raw: 'raw', txid: 'sendtx', fee: '1', summary: r);
  @override
  Future<BroadcastResult> broadcast(BuiltTx tx) async {
    calls.add('broadcast:${tx.txid}');
    return BroadcastResult(tx.txid, true);
  }
  @override
  String explorerTx(String txid) => 'https://x/$txid';

  @override
  Future<HtlcLock> buildHtlcLock(DerivedAccount a, HtlcLockRequest req) async {
    calls.add('lock');
    return HtlcLock(
      lockTx: BuiltTx(chain: _id, raw: 'lockraw', txid: 'locktx', fee: '1', summary: SendRequest(to: req.receiver, amount: req.amount)),
      lockRef: '$_id:lock',
    );
  }
  @override
  Future<BuiltTx> buildHtlcWithdraw(DerivedAccount a, String lockRef, Uint8List preimage, {Map<String, dynamic>? extra}) async {
    calls.add('withdraw');
    return BuiltTx(chain: _id, raw: 'wraw', txid: 'withdrawtx', fee: '1', summary: SendRequest(to: 'us', amount: '0'));
  }
  @override
  Future<BuiltTx> buildHtlcRefund(DerivedAccount a, String lockRef, {Map<String, dynamic>? extra}) async {
    calls.add('refund:$lockRef');
    return BuiltTx(chain: _id, raw: 'refraw', txid: 'refundtx', fee: '1', summary: SendRequest(to: 'us', amount: '0'));
  }
  @override
  Future<HtlcStatus> watchHtlc(String lockRef, {Map<String, dynamic>? extra}) async => HtlcStatus.none;
}

/// Scripted HttpSend: answers /auth/* and records /step bodies, replying from a
/// queue of canned step responses.
class _ScriptedRelay {
  final List<String> stepActions;
  int _i = 0;
  final List<Map<String, dynamic>> steps = [];
  _ScriptedRelay(this.stepActions);

  Future<HttpReply> send(HttpReq req) async {
    if (req.url.endsWith('/auth/nonce')) return HttpReply(200, '{"nonce":"n"}');
    if (req.url.endsWith('/auth/verify')) return HttpReply(200, '{"token":"t"}');
    if (req.url.contains('/step')) {
      steps.add({'url': req.url, 'body': req.body});
      final a = _i < stepActions.length ? stepActions[_i++] : 'wait';
      return HttpReply(200, '{"action":"$a"}');
    }
    return HttpReply(404, '{"error":"no"}');
  }
}

RelayClient _relay(_ScriptedRelay s) => RelayClient(
      baseUrl: 'https://relay.test',
      authChain: 'ethereum',
      authAddress: '0xus',
      signer: (c, a, n) async => const AuthSignature(signature: 'sig'),
      send: s.send,
    );

EscrowClient _escrow(_ScriptedRelay s) => EscrowClient(
      baseUrl: 'https://escrow.test',
      authChain: 'ethereum',
      authAddress: '0xus',
      signer: (c, a, n) async => const AuthSignature(signature: 'sig'),
      send: s.send,
    );

void main() {
  group('SwapStore envelope', () {
    test('round-trips records', () {
      final r = _lockedSwap('s1', timelock: 2000);
      final bytes = SwapStore.encodeForTest([r]);
      final back = SwapStore.decodeForTest(bytes);
      expect(back.length, 1);
      expect(back.first.swapId, 's1');
      expect(back.first.ourLockRef, 'btc:p2wsh:lockaddr');
      expect(back.first.ourLockExtra!['witnessScript'], 'deadbeef');
      expect(back.first.model, SwapModel.htlc);
    });

    test('atomic persist + reload from disk', () async {
      final dir = await Directory.systemTemp.createTemp('swapstore');
      final store = SwapStore(File('${dir.path}/swaps.bin'));
      await store.load();
      await store.put(_lockedSwap('s2', timelock: 2000));
      final store2 = SwapStore(File('${dir.path}/swaps.bin'));
      await store2.load();
      expect(store2.get('s2')?.ourLockRef, 'btc:p2wsh:lockaddr');
      expect(store2.active().length, 1);
      await dir.delete(recursive: true);
    });

    test('corrupt file yields empty store (never crashes)', () async {
      final dir = await Directory.systemTemp.createTemp('swapstore');
      final f = File('${dir.path}/swaps.bin');
      await f.writeAsBytes(Uint8List.fromList([1, 2, 3, 4, 5]));
      final store = SwapStore(f);
      await store.load();
      expect(store.all(), isEmpty);
      await dir.delete(recursive: true);
    });
  });

  group('refund-on-expiry', () {
    test('a locked HTLC swap past its timelock auto-refunds', () async {
      final dir = await Directory.systemTemp.createTemp('swaprefund');
      final store = SwapStore(File('${dir.path}/swaps.bin'));
      await store.load();
      await store.put(_lockedSwap('expired', timelock: 1500));

      final btc = _FakeAdapter('bitcoin');
      final relayScript = _ScriptedRelay(['wait']);
      final orch = SwapOrchestrator(
        store: store,
        secrets: MemorySwapSecrets(),
        relay: _relay(relayScript),
        escrow: _escrow(relayScript),
        resolve: (chain) => chain == 'bitcoin'
            ? AdapterAccount(btc, DerivedAccount(chain: 'bitcoin', index: 0, address: 'us-bitcoin', publicKey: 'pk', scheme: 'secp256k1'))
            : null,
        now: () => 2000, // past the 1500 timelock
      );

      await orch.refundExpired();

      expect(btc.calls, contains('refund:btc:p2wsh:lockaddr'));
      expect(store.get('expired')?.phase, SwapPhase.refunded);
      // reported the refund to the relay
      expect(relayScript.steps.any((s) => (s['body'] as String).contains('refunded')), isTrue);
      await dir.delete(recursive: true);
    });

    test('a not-yet-expired locked swap is NOT refunded', () async {
      final dir = await Directory.systemTemp.createTemp('swapnorefund');
      final store = SwapStore(File('${dir.path}/swaps.bin'));
      await store.load();
      await store.put(_lockedSwap('live', timelock: 5000));
      final btc = _FakeAdapter('bitcoin');
      final s = _ScriptedRelay([]);
      final orch = SwapOrchestrator(
        store: store,
        secrets: MemorySwapSecrets(),
        relay: _relay(s),
        escrow: _escrow(s),
        resolve: (c) => AdapterAccount(btc, DerivedAccount(chain: 'bitcoin', index: 0, address: 'u', publicKey: 'p', scheme: 'secp256k1')),
        now: () => 2000, // before the 5000 timelock
      );
      await orch.refundExpired();
      expect(btc.calls, isEmpty);
      expect(store.get('live')?.phase, SwapPhase.awaitingCounterparty);
      await dir.delete(recursive: true);
    });
  });
}
