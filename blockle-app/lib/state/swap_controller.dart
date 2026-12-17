// swap_controller.dart — app wiring for the cross-chain atomic-swap suite.
// Constructs the SwapOrchestrator from the live ChainRegistry + a crash-safe
// on-disk store + a sealed secret store, drives refunds on resume (the key
// safety behaviour: a locked swap past its timelock is reclaimed even after an
// app kill), and gates the UI on whether the non-custodial relay actually has
// deployed markets. Until the relay + HTLC contracts are deployed, this stays
// fail-closed and the UI shows a "preview" state — it can never move funds.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../multichain/swap/escrow_client.dart';
import '../multichain/swap/relay_client.dart';
import '../multichain/swap/swap_models.dart';
import '../multichain/swap/swap_orchestrator.dart';
import '../multichain/swap/swap_store.dart';
import 'multichain_controller.dart';

/// FlutterSecureStorage-backed preimage store (first_unlock so a background
/// refund can read it while the screen is locked).
class _SecureSwapSecrets implements SwapSecrets {
  static const _s = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  String _k(String id) => 'swap_preimage:$id';
  @override
  Future<void> putPreimage(String id, Uint8List p) async =>
      _s.write(key: _k(id), value: base64Encode(p));
  @override
  Future<Uint8List?> getPreimage(String id) async {
    final v = await _s.read(key: _k(id));
    return v == null ? null : base64Decode(v);
  }
  @override
  Future<void> deletePreimage(String id) async => _s.delete(key: _k(id));
}

class SwapController extends ChangeNotifier {
  SwapController(this._mc);
  final MultichainController _mc;

  /// Default relay (non-custodial). Overridable later from settings.
  static const String relayBaseUrl = 'https://exchange.blockle.org';
  static const String escrowBaseUrl = 'https://the.blockle.org/escrow';

  SwapOrchestrator? _orch;
  SwapStore? _store;
  final _accountCache = <String, AdapterAccount>{};

  bool _available = false; // relay reports deployed markets?
  bool get available => _available;
  List<Map<String, dynamic>> markets = const [];

  Future<void> init() async {
    if (_orch != null) return;
    final dir = await getApplicationSupportDirectory();
    final store = SwapStore(File('${dir.path}/swaps.bin'));
    await store.load();
    _store = store;
    final relay = RelayClient(
      baseUrl: relayBaseUrl,
      authChain: 'ethereum',
      authAddress: '', // resolved before any authed call (gated anyway)
      signer: _authSigner,
    );
    final escrow = EscrowClient(
      baseUrl: escrowBaseUrl,
      authChain: 'ethereum',
      authAddress: '',
      signer: _authSigner,
    );
    _orch = SwapOrchestrator(
      store: store,
      secrets: _SecureSwapSecrets(),
      relay: relay,
      escrow: escrow,
      resolve: (chain) => _accountCache[chain],
    );
  }

  /// Signing the relay's auth nonce is NOT wired yet — cross-chain swaps light
  /// up only once the relay + HTLC contracts are deployed (operator step). This
  /// keeps the suite fail-closed: the UI is a preview; nothing can be signed or
  /// locked until this is implemented against the live relay.
  Future<AuthSignature> _authSigner(String chain, String address, String nonce) async {
    throw StateError('Cross-chain swaps are not enabled yet on this wallet.');
  }

  /// Probe the relay for deployed markets (public, no auth). Sets [available].
  /// Fail-closed: any error / empty book → preview state.
  Future<void> refreshAvailability() async {
    try {
      await init();
      final relay = RelayClient(baseUrl: relayBaseUrl, authChain: 'ethereum', authAddress: '', signer: _authSigner);
      final m = await relay.markets();
      markets = m;
      _available = m.isNotEmpty;
    } catch (_) {
      markets = const [];
      _available = false;
    }
    notifyListeners();
  }

  /// Snapshot the adapter+account for a set of chains so the (sync) orchestrator
  /// resolver can reach them. Best-effort; skips chains we can't derive.
  Future<void> _warmAccounts(Iterable<String> chains) async {
    for (final chain in chains) {
      if (_accountCache.containsKey(chain)) continue;
      try {
        final adapter = _mc.registry.adapters[chain];
        if (adapter == null) continue;
        final acct = await _mc.accounts.accountFor(chain);
        _accountCache[chain] = AdapterAccount(adapter, acct);
      } catch (_) {/* skip */}
    }
  }

  /// The active (in-flight) swaps the UI shows. Empty until swaps can be created.
  List<SwapRecord> activeSwaps() => _store?.active() ?? const [];

  /// On app resume / screen open: reclaim any expired locks and nudge in-flight
  /// swaps forward. Safe + idempotent; does nothing when there are no swaps.
  Future<void> onResume() async {
    final orch = _orch;
    if (orch == null) return;
    final active = _store?.active() ?? const [];
    if (active.isEmpty) return;
    final chains = <String>{for (final s in active) ...[s.ourLeg.chain, s.theirLeg.chain]};
    await _warmAccounts(chains);
    await orch.refundExpired(); // safety first
    await orch.driveAll();
    notifyListeners();
  }
}
