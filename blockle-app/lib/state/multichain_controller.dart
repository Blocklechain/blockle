// multichain_controller.dart — the PASS 2 glue that makes the audited Dart core
// usable from the UI. It wires:
//
//   • the existing BLOCK engine (AppState.store / AppState.chain) into the
//     multichain BLOCK adapter via AppBlockSignerBridge;
//   • a MultichainVaultStore (HD seed for ETH/Base/BTC/LTC/DOGE/SOL + the agent
//     LLM credential) sealed under the user's password;
//   • a ChainRegistry with real package:http transports + config endpoints;
//   • the Accounts facade (derive + balances, lock/kill fan-out);
//   • the VenueRegistry + AgentService (multi-channel AI agent);
//
// SAFETY: this controller provides the agent's REQUIRED confirm handler (a real
// modal rendered through the app navigator) and the global KILL fan-out. It is
// ADDITIVE — it never touches the existing BLOCK-only screens/engine.
//
// HARD RULE: no seed / BLOCK key / LLM key is ever logged or persisted in the
// clear. The HD seed + agent key live only in the unlocked vault session; the
// exchange token lives in memory only.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../agent/channels.dart' show providerGuides;
import '../agent/providers.dart' show localPresets;
import 'package:http/http.dart' as http;

import '../multichain/accounts.dart';
import '../multichain/backup_client.dart' show kDefaultOrigin;
import '../multichain/chains/shielded_block_service.dart';
import '../multichain/chains/chain_adapter.dart';
import '../multichain/chains/registry.dart';
import '../multichain/chains/zkas.dart' show ZkasAdapter;
import '../multichain/crypto/hd.dart' as hd;
import '../multichain/crypto/crypto_core.dart' as cc;
import '../multichain/wallet_import.dart' as wi;
import '../multichain/telemetry.dart' show Telemetry;
import '../multichain/vault_store.dart';
import '../multichain/venues.dart' show VenueRegistry;
import '../services/agent_service.dart';
import '../services/block_signer_bridge.dart';
import '../services/moonpay.dart';
import '../services/transports.dart';
import '../state/app_state.dart';

/// The chains the Accounts screen renders, in display order. BLOCK first (it is
/// the only post-quantum chain) then the HD-derived chains.
const List<String> kDisplayChains = [
  'block',
  // The Blockle-family coins sit directly under BLOCK: ZKas (the shielded
  // coin) and Kaspa (its parent chain).
  'zkas',
  'kaspa',
  'xeris',
  'ethereum',
  'base',
  'arbitrum',
  'optimism',
  'polygon',
  'bnb',
  'avalanche',
  'hyperevm',
  'bitcoin',
  'litecoin',
  'dogecoin',
  'bitcoincash',
  'zcash',
  'solana',
  'tron',
  'ton',
  'xrp',
  'stellar',
  'tezos',
  'cardano',
];

/// The EVM networks — all share one secp256k1 address (m/44'/60') + the same
/// EvmAdapter; auto-detect via Alchemy on the first five.
const Set<String> kEvmChains = {
  'ethereum',
  'base',
  'arbitrum',
  'optimism',
  'polygon',
  'bnb',
  'avalanche',
  'hyperevm',
};

/// EVM chains Alchemy's getTokenBalances enhanced API covers — the ones where
/// ERC-20 auto-detect can be switched on with a read-only indexer key.
const Set<String> kAlchemyChains = {
  'ethereum',
  'base',
  'arbitrum',
  'optimism',
  'polygon',
};

const Map<String, String> kChainLabels = {
  'block': 'Blockle',
  'ethereum': 'Ethereum',
  'base': 'Base',
  'arbitrum': 'Arbitrum One',
  'optimism': 'Optimism',
  'polygon': 'Polygon',
  'bnb': 'BNB Chain',
  'avalanche': 'Avalanche C-Chain',
  'hyperevm': 'HyperEVM',
  'bitcoin': 'Bitcoin',
  'litecoin': 'Litecoin',
  'dogecoin': 'Dogecoin',
  'bitcoincash': 'Bitcoin Cash',
  'zcash': 'Zcash',
  'solana': 'Solana',
  'tron': 'Tron',
  'ton': 'TON',
  'xrp': 'XRP',
  'stellar': 'Stellar',
  'tezos': 'Tezos',
  'cardano': 'Cardano',
  'kaspa': 'Kaspa',
  'zkas': 'ZKas',
  'xeris': 'Xeris',
};

const Map<String, String> kChainTickers = {
  'block': 'BLOCK',
  'ethereum': 'ETH',
  'base': 'ETH',
  'arbitrum': 'ETH',
  'optimism': 'ETH',
  'polygon': 'POL',
  'bnb': 'BNB',
  'avalanche': 'AVAX',
  'hyperevm': 'HYPE',
  'bitcoin': 'BTC',
  'litecoin': 'LTC',
  'dogecoin': 'DOGE',
  'bitcoincash': 'BCH',
  'zcash': 'ZEC',
  'solana': 'SOL',
  'tron': 'TRX',
  'ton': 'TON',
  'xrp': 'XRP',
  'stellar': 'XLM',
  'tezos': 'XTZ',
  'cardano': 'ADA',
  'kaspa': 'KAS',
  'zkas': 'ZKAS',
  'xeris': 'XRS',
};

class MultichainController extends ChangeNotifier {
  MultichainController(this._app, this._navKey);

  final AppState _app;
  final GlobalKey<NavigatorState> _navKey;

  static const _kEndpoints = 'bk_mc_endpoints';
  static const _kTokens = 'bk_mc_tokens';
  static const _kCustomNets = 'bk_mc_custom_nets';
  static const _kMoonpayApiKey = 'bk_mc_moonpay_apikey';
  static const _kMoonpaySigner = 'bk_mc_moonpay_signer';
  final _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  late final MultichainVaultStore vault;
  late ChainRegistry registry;
  late Accounts accounts;
  late VenueRegistry venues;
  /// The agent service, available only after [init].
  ///
  /// PRIVATE AND NULLABLE ON PURPOSE. This used to be `late AgentService
  /// agent;`, and reading it before init threw LateInitializationError — which
  /// is not hypothetical: `BotsController.canGoLive` reads `moonpayBearer`
  /// (i.e. `agent.acctToken`) to decide whether a LIVE bot can be armed, so
  /// rendering a live bot before init finished crashed the Bots tab. A widget
  /// test caught it; a user opening that tab early would have hit the same
  /// thing. The getter keeps every existing `agent.` call site unchanged while
  /// letting the few paths that run early check instead of throwing.
  AgentService? _agent;

  /// The agent service. Throws if read before [init] — use [agentReady] when
  /// that is possible.
  AgentService get agent => _agent!;

  /// Whether [agent] is safe to read yet.
  bool get agentReady => _agent != null;
  late final AppBlockSignerBridge _bridge;

  bool ready = false;
  bool vaultExists = false;
  String? lastAgentError;

  Map<String, EndpointCfg> _endpoints = {};
  Map<String, List<AssetRef>> _customTokens = {};
  List<CustomNetwork> _customNets = [];

  // MoonPay fiat on-ramp config. The publishable key is CLIENT-side (safe);
  // the optional signer URL points at a SERVER-SIDE signing endpoint. Neither
  // the MoonPay secret key nor any card/PII ever touches this wallet.
  String? _moonpayApiKey; // null -> use the built-in default (pk_test_…)
  String? _moonpaySignerUrl;

  // The live /config snapshot (publishable + commerce PUBLIC keys + feature
  // flags + authed proxy endpoints). Hydrated once at startup via
  // [hydrateMoonpayFromServer]; null until then (offline → sandbox fallback).
  MoonPayConfig? _moonpayRemote;

  /// The effective MoonPay config. Precedence: the live /config snapshot (the
  /// source of truth for the pk_live_ key + commerce key + feature flags), with
  /// a user-set publishable-key override still winning for the key itself. Falls
  /// back to the built-in sandbox default before /config has loaded.
  MoonPayConfig get moonpayConfig {
    final remote = _moonpayRemote;
    if (remote != null) {
      if (hasMoonpayApiKeyOverride) {
        return remote.copyWith(
          apiKey: _moonpayApiKey,
          signerUrl: _moonpaySignerUrl ?? remote.signerUrl,
        );
      }
      return remote;
    }
    return MoonPayConfig(
      apiKey: (_moonpayApiKey != null && _moonpayApiKey!.isNotEmpty)
          ? _moonpayApiKey!
          : kMoonPayDefaultApiKey,
      signerUrl: _moonpaySignerUrl,
    );
  }

  /// The accounts session bearer for the AUTHED MoonPay proxies (swap/commerce).
  /// Null when no blockle.org account is linked — callers gate those behind a
  /// sign-in prompt (buy/sell via /sign need no account).
  /// Null before [init], rather than throwing: callers already treat a null
  /// bearer as "not signed in", which is the right answer at that point.
  String? get moonpayBearer => _agent?.acctToken;

  /// Load the live MoonPay /config (pk_live_ key + commerce key + feature flags)
  /// and cache it as the source of truth. Fire-and-forget at startup; failures
  /// leave the sandbox fallback in place. Notifies listeners on success so any
  /// feature-gated buttons appear/hide once the real flags arrive.
  Future<void> hydrateMoonpayFromServer() async {
    try {
      final cfg = await MoonPayConfig.fromServer();
      _moonpayRemote = cfg;
      // REPAIR: a stored pk_live_ override that differs from the live /config key
      // is guaranteed-broken — the server only signs URLs carrying ITS publishable
      // key, so a stale live override would always fall back to an unsigned URL
      // (and this account requires signed, IP-pinned URLs). Drop it. A pk_test_
      // override (forcing the sandbox) is a legitimate choice and is kept.
      final o = _moonpayApiKey;
      if (o != null && o.startsWith('pk_live_') && o != cfg.apiKey) {
        await setMoonpayApiKey(null);
      }
      notifyListeners();
    } catch (_) {
      // keep the fallback
    }
  }

  /// Whether the user has overridden the built-in publishable key.
  bool get hasMoonpayApiKeyOverride =>
      _moonpayApiKey != null && _moonpayApiKey!.isNotEmpty;

  bool get vaultUnlocked => vault.isUnlocked && accounts.isUnlocked();

  // ---- lifecycle -----------------------------------------------------------

  Future<void> init() async {
    _bridge = AppBlockSignerBridge(_app.store, _app.chain);
    vault = MultichainVaultStore();
    await _loadEndpoints();
    await _loadTokens();
    await _loadCustomNets();
    await _loadMoonpay();
    _buildRegistryAndAccounts();
    // Agent-fee treasury = the Blockle LIQUIDITY custodial hot wallets (mirrors
    // exchange/treasury.json + web/extension wiring.js DEFAULT_TREASURY), so the
    // mandatory 0.05% fee leg on every live agent/bot trade is a REAL on-chain
    // transfer that funds the swap pools. Public receiving addresses only.
    venues = VenueRegistry.create(treasury: const {
      'agentTradeFeeBps': 5,
      'mainnet': {
        'solana': '8k9eVZhG9GMqneQWpo6jsigh36DLsZkqQndjwHQmYcwd',
        'ethereum': '0x03AfB9B250e61b0F573c00625B2b549C14E2247B',
        'base': '0x03AfB9B250e61b0F573c00625B2b549C14E2247B',
        'erc20': '0x03AfB9B250e61b0F573c00625B2b549C14E2247B',
        'block':
            'block1xq2rkzx0jh842nwqw6u40ly8tnh4j3z8rjr2kame4tsmnvjnp7ks4fs0p5',
      },
      // Testnet/dev: BLOCK fee sink only (genesis dev wallet, never mainnet).
      'testnet': {
        'block':
            'block17t50a0059gkm7dhrmxv3qn00ewvneayz43njy3lwxe5sc9hqsweqgq6cm0',
      },
    });
    _agent = AgentService(
      accounts: accounts,
      venues: venues,
      telemetry: Telemetry(),
      confirm: _confirm,
      estimateUsd: _estimateUsd,
      hostedSign: _hostedSign,
      defaults: const {
        'system':
            'You are the Blockle in-wallet trading agent. You operate ONE channel bound '
                'to a specific account. Every value-moving action is capped, confirmed, and '
                'audited. Never attempt to move funds beyond the session caps.',
      },
    );
    try {
      await agent.load();
    } catch (_) {}
    vaultExists = await vault.exists();
    ready = true;
    notifyListeners();
    // Pull the live MoonPay /config (pk_live_ + commerce key + feature flags)
    // in the background — the single highest-leverage change so buy/sell/swap/
    // commerce point at production instead of the sandbox default.
    hydrateMoonpayFromServer();
  }

  void _buildRegistryAndAccounts() {
    final merged = <String, List<AssetRef>>{};
    for (final chain in defaultTokens.keys) {
      merged[chain] = [...defaultTokens[chain]!];
    }
    _customTokens.forEach((chain, list) {
      merged[chain] = [...(merged[chain] ?? const []), ...list];
    });
    registry = buildWiredRegistry(
        endpoints: _endpoints,
        tokens: merged,
        customNetworks: _customNets,
        block: _bridge);
    accounts = Accounts(vault: vault, registry: registry, block: _bridge);
  }

  Future<void> _loadTokens() async {
    _customTokens = {};
    try {
      final raw = await _storage.read(key: _kTokens);
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      for (final t in list) {
        final chain = '${t['chain']}';
        (_customTokens[chain] ??= []).add(AssetRef(
          chain: chain,
          kind: '${t['kind'] ?? 'erc20'}',
          symbol: '${t['symbol']}',
          decimals: (t['decimals'] as num?)?.toInt() ?? 18,
          address: t['address'] as String?,
        ));
      }
    } catch (_) {
      _customTokens = {};
    }
  }

  List<AssetRef> customTokens(String chain) => _customTokens[chain] ?? const [];

  Future<void> addToken(AssetRef token) async {
    (_customTokens[token.chain] ??= []).add(token);
    await _persistTokens();
    _rebuildPreservingSession();
  }

  Future<void> removeToken(String chain, String address) async {
    _customTokens[chain]?.removeWhere((t) => t.address == address);
    await _persistTokens();
    _rebuildPreservingSession();
  }

  Future<void> _persistTokens() async {
    final list = <Map<String, dynamic>>[];
    _customTokens.forEach((chain, toks) {
      for (final t in toks) {
        list.add(t.toJson());
      }
    });
    await _storage.write(key: _kTokens, value: jsonEncode(list));
  }

  // ---- custom networks (user-added EVM chains; CONFIG, never the vault) -----

  /// The user-added custom networks, in display order (unmodifiable copy).
  List<CustomNetwork> get customNetworks => List.unmodifiable(_customNets);

  Future<void> _loadCustomNets() async {
    try {
      _customNets = decodeCustomNetworks(await _storage.read(key: _kCustomNets));
    } catch (_) {
      _customNets = [];
    }
  }

  Future<void> _persistCustomNets() async {
    await _storage.write(
        key: _kCustomNets, value: encodeCustomNetworks(_customNets));
  }

  /// Probe an RPC endpoint's `eth_chainId`. Returns the chain id it reports, or
  /// null if the endpoint is unreachable / not EVM. Best-effort, non-blocking —
  /// callers use it only to WARN on a chainId mismatch, never to block an add.
  Future<int?> probeChainId(String rpcUrl) async {
    final url = rpcUrl.trim();
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      return null;
    }
    try {
      final fn = jsonRpc(url);
      final res = await fn('eth_chainId', const []);
      final s = res.toString();
      if (s.startsWith('0x')) return int.parse(s.substring(2), radix: 16);
      return int.tryParse(s);
    } catch (_) {
      return null;
    }
  }

  /// Add (or, when [replacingId] names an existing row, replace) a custom
  /// network. Validates first; throws on an invalid definition or a duplicate
  /// chainId/id. Rebuilds the registry preserving the unlocked session.
  Future<void> addCustomNetwork(CustomNetwork net, {String? replacingId}) async {
    final others =
        _customNets.where((n) => n.id != (replacingId ?? net.id)).toList();
    final err = validateCustomNetwork(net, existing: others);
    if (err != null) throw Exception(err);
    if (replacingId != null) {
      final i = _customNets.indexWhere((n) => n.id == replacingId);
      if (i >= 0) {
        _customNets[i] = net;
      } else {
        _customNets.add(net);
      }
    } else {
      _customNets.add(net);
    }
    await _persistCustomNets();
    _rebuildPreservingSession();
  }

  Future<void> removeCustomNetwork(String id) async {
    _customNets.removeWhere((n) => n.id == id);
    // Drop any custom tokens keyed to that network too.
    _customTokens.remove(id);
    await _persistCustomNets();
    await _persistTokens();
    _rebuildPreservingSession();
  }

  Future<void> _loadEndpoints() async {
    _endpoints = {};
    try {
      final raw = await _storage.read(key: _kEndpoints);
      if (raw == null || raw.isEmpty) return;
      final m = (jsonDecode(raw) as Map).cast<String, dynamic>();
      m.forEach((chain, v) {
        if (v is Map) {
          _endpoints[chain] = EndpointCfg(
            rpcUrl: v['rpcUrl'] as String?,
            esplora: v['esplora'] as String?,
            chainId: (v['chainId'] as num?)?.toInt(),
            alchemyUrl: v['alchemyUrl'] as String?,
          );
        }
      });
    } catch (_) {
      _endpoints = {};
    }
  }

  /// Resolve the effective endpoint for display/editing (config override or the
  /// built-in public default).
  EndpointCfg effectiveEndpoint(String chain) =>
      _endpoints[chain] ?? defaultEndpoints[chain] ?? const EndpointCfg();

  bool hasEndpointOverride(String chain) => _endpoints.containsKey(chain);

  Future<void> setEndpoint(String chain,
      {String? rpcUrl, String? esplora, int? chainId}) async {
    final cur = effectiveEndpoint(chain);
    _endpoints[chain] = EndpointCfg(
      rpcUrl: (rpcUrl != null && rpcUrl.isNotEmpty) ? rpcUrl : cur.rpcUrl,
      esplora: (esplora != null && esplora.isNotEmpty) ? esplora : cur.esplora,
      chainId: chainId ?? cur.chainId,
      alchemyUrl: cur.alchemyUrl,
    );
    await _persistEndpoints();
    _rebuildPreservingSession();
  }

  /// Configure (or clear) the per-chain Alchemy indexer URL used for ERC-20
  /// auto-detect. The URL embeds a READ-ONLY indexer key — stored in settings,
  /// never logged. Pass null/empty to turn auto-detect back OFF for the chain.
  Future<void> setAlchemy(String chain, String? url) async {
    final cur = effectiveEndpoint(chain);
    _endpoints[chain] = EndpointCfg(
      rpcUrl: cur.rpcUrl,
      esplora: cur.esplora,
      chainId: cur.chainId,
      alchemyUrl: (url != null && url.trim().isNotEmpty) ? url.trim() : null,
    );
    await _persistEndpoints();
    _rebuildPreservingSession();
  }

  bool alchemyEnabled(String chain) =>
      (effectiveEndpoint(chain).alchemyUrl ?? '').isNotEmpty;

  /// Apply a full endpoint config override for [chain] (every field), persist, and
  /// rebuild the registry preserving the unlocked session. Used by Developer mode
  /// to switch a chain to its testnet.
  Future<void> applyEndpoint(String chain, EndpointCfg cfg) async {
    _endpoints[chain] = cfg;
    await _persistEndpoints();
    _rebuildPreservingSession();
  }

  /// Remove any endpoint override for [chain] (back to the built-in mainnet
  /// default) + rebuild. No-op when there is no override.
  Future<void> clearEndpoint(String chain) async {
    if (_endpoints.remove(chain) != null) {
      await _persistEndpoints();
      _rebuildPreservingSession();
    }
  }

  /// Developer mode: switch [chain] to its testnet (true) or back to mainnet
  /// (false). Returns false when the chain has no supported testnet.
  Future<bool> setChainTestnet(String chain, bool testnet) async {
    if (!testnet) {
      await clearEndpoint(chain);
      return true;
    }
    final cfg = kTestnetEndpoints[chain];
    if (cfg == null) return false;
    await applyEndpoint(chain, cfg);
    return true;
  }

  /// True when [chain]'s active endpoint is its testnet (the override matches the
  /// known testnet rpc/esplora/horizon/api).
  bool isChainTestnet(String chain) {
    final t = kTestnetEndpoints[chain];
    if (t == null || !_endpoints.containsKey(chain)) return false;
    final e = _endpoints[chain]!;
    return (t.rpcUrl != null && e.rpcUrl == t.rpcUrl) ||
        (t.esplora != null && e.esplora == t.esplora) ||
        (t.horizon != null && e.horizon == t.horizon) ||
        (t.api != null && e.api == t.api) ||
        (t.koios != null && e.koios == t.koios);
  }

  /// Chains that have a supported testnet (for the Developer networks list).
  List<String> get testnetCapableChains =>
      kTestnetEndpoints.keys.where((c) => registry.adapters.containsKey(c)).toList();

  /// Return every testnet-switched chain to mainnet (called when Developer mode
  /// is turned OFF, so a normal user is never left on a testnet).
  Future<void> clearAllTestnets() async {
    var changed = false;
    for (final c in kTestnetEndpoints.keys.toList()) {
      if (isChainTestnet(c)) {
        _endpoints.remove(c);
        changed = true;
      }
    }
    if (changed) {
      await _persistEndpoints();
      _rebuildPreservingSession();
    }
  }

  // ---- MoonPay on-ramp config ----------------------------------------------

  Future<void> _loadMoonpay() async {
    try {
      _moonpayApiKey = await _storage.read(key: _kMoonpayApiKey);
      _moonpaySignerUrl = await _storage.read(key: _kMoonpaySigner);
    } catch (_) {
      _moonpayApiKey = null;
      _moonpaySignerUrl = null;
    }
  }

  /// Override (or clear) the MoonPay publishable key. Pass null/empty to fall
  /// back to the built-in default. The publishable key is CLIENT-side and safe;
  /// swap in a pk_live_… key here on approval.
  Future<void> setMoonpayApiKey(String? key) async {
    final v = key?.trim();
    _moonpayApiKey = (v == null || v.isEmpty) ? null : v;
    if (_moonpayApiKey == null) {
      await _storage.delete(key: _kMoonpayApiKey);
    } else {
      await _storage.write(key: _kMoonpayApiKey, value: _moonpayApiKey!);
    }
    notifyListeners();
  }

  /// Set (or clear) the optional SERVER-SIDE MoonPay signing endpoint. This is
  /// a plain URL (no secret) — the secret key lives only on that server.
  Future<void> setMoonpaySignerUrl(String? url) async {
    final v = url?.trim();
    _moonpaySignerUrl = (v == null || v.isEmpty) ? null : v;
    if (_moonpaySignerUrl == null) {
      await _storage.delete(key: _kMoonpaySigner);
    } else {
      await _storage.write(key: _kMoonpaySigner, value: _moonpaySignerUrl!);
    }
    notifyListeners();
  }

  Future<void> resetEndpoint(String chain) async {
    _endpoints.remove(chain);
    await _persistEndpoints();
    _rebuildPreservingSession();
  }

  Future<void> _persistEndpoints() async {
    final m = <String, dynamic>{};
    _endpoints.forEach((chain, cfg) {
      m[chain] = {
        if (cfg.rpcUrl != null) 'rpcUrl': cfg.rpcUrl,
        if (cfg.esplora != null) 'esplora': cfg.esplora,
        if (cfg.chainId != null) 'chainId': cfg.chainId,
        if (cfg.alchemyUrl != null) 'alchemyUrl': cfg.alchemyUrl,
      };
    });
    await _storage.write(key: _kEndpoints, value: jsonEncode(m));
  }

  /// Rebuild the registry (new endpoints) while keeping the unlocked HD root, so
  /// a settings change doesn't force a re-unlock.
  void _rebuildPreservingSession() {
    final wasUnlocked = vault.isUnlocked;
    final pt = wasUnlocked ? vault.plaintext : null;
    _buildRegistryAndAccounts();
    // Rewire the agent's registry reference through its Accounts facade.
    _agent = AgentService(
      accounts: accounts,
      venues: venues,
      telemetry: Telemetry(),
      confirm: _confirm,
      estimateUsd: _estimateUsd,
      hostedSign: _hostedSign,
    );
    agent.load();
    if (pt != null) accounts.applyPlaintext(pt);
    notifyListeners();
  }

  // ---- vault setup / unlock ------------------------------------------------

  /// First-time multi-chain setup: generate (or import) a BIP39 mnemonic and
  /// seal it under [password]. BLOCK stays on its own engine; this adds the HD
  /// chains + the home for the agent credential.
  Future<void> setupVault(String password,
      {String? mnemonic, DateTime? fundedSince}) async {
    final isNewWallet = mnemonic == null || mnemonic.trim().isEmpty;
    final mn = isNewWallet ? hd.generateMnemonic() : mnemonic.trim();
    if (!hd.validateMnemonic(mn)) {
      throw Exception('that recovery phrase is not valid BIP39');
    }
    final pt = VaultPlaintext(mnemonic: mn);
    await vault.create(pt, password);
    accounts.applyPlaintext(pt);
    vaultExists = true;
    await _resumeAgent();
    notifyListeners();
    // ZKas fast-sync birthday (off the critical path). A brand-new wallet cannot
    // own any shielded note from before now → birthday = chain tip, so its first
    // scan skips the whole ~2.5 GB history. A restored phrase may hold old funds,
    // so it keeps a full scan unless the user supplied a "funded since" date.
    unawaited(
        _applyZkasBirthday(isNewWallet: isNewWallet, fundedSince: fundedSince));
  }

  Future<void> _applyZkasBirthday(
      {required bool isNewWallet, DateTime? fundedSince}) async {
    try {
      final acct = await accounts.accountFor('zkas');
      final z = ZkasAdapter();
      if (isNewWallet) {
        await z.setFreshBirthdayToTip(acct.address);
      } else if (fundedSince != null) {
        await z.setBirthdayAtDate(acct.address, fundedSince);
      }
    } catch (_) {
      // ZKas unavailable / not a mnemonic wallet — a full first scan still works.
    }
  }

  /// The wallet's ZKas (shielded) receiving address, or null if unavailable
  /// (locked, or a single-key import that can't derive ZKas).
  Future<String?> zkasAddress() async {
    try {
      return (await accounts.accountFor('zkas')).address;
    } catch (_) {
      return null;
    }
  }

  /// The wallet's shielded-BLOCK (`zblockpk…`) receiving address, or null if
  /// unavailable (locked, a single-key import with no HD seed, or the native
  /// engine didn't ship on this platform). Deterministic from the mnemonic, so
  /// shielded BLOCK is recoverable from the seed phrase alone (non-custodial).
  String? shieldedBlockAddress() => accounts.shieldedBlockAddress();

  /// Build a [ShieldedBlockService] for the current wallet, or null when
  /// shielded BLOCK is unavailable (locked, single-key import, or the native
  /// engine didn't ship). [origin] is the node/API origin (defaults to
  /// blockle.org); the feed is `GET $origin/api/explorer/shielded/sync` and
  /// sends submit to `$origin/api/submit`. Owned/spent state persists in the
  /// wallet's secure storage. Build a fresh one per use — it closes over the
  /// just-derived keys and is cheap.
  ShieldedBlockService? shieldedBlockService({String origin = kDefaultOrigin}) {
    final keys = accounts.shieldedBlockKeys();
    if (keys == null) return null;
    final base = origin.replaceFirst(RegExp(r'/+$'), '');
    return ShieldedBlockService(
      keys: keys,
      store: CallbackNoteStore(
        reader: (k) => _storage.read(key: k),
        writer: (k, v) => _storage.write(key: k, value: v),
      ),
      fetchFeed: () async {
        final r = await http.get(Uri.parse('$base/api/explorer/shielded/sync'));
        if (r.statusCode >= 400) {
          throw Exception('shielded sync feed failed: HTTP ${r.statusCode}');
        }
        return ShieldedSyncFeed.fromJson(
            jsonDecode(r.body) as Map<String, dynamic>);
      },
      submitRaw: (rawHex) async {
        final r = await http.post(
          Uri.parse('$base/api/submit'),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({'raw': rawHex}),
        );
        Map<String, dynamic> j = {};
        try {
          j = jsonDecode(r.body) as Map<String, dynamic>;
        } catch (_) {}
        if (r.statusCode >= 400 || j['error'] != null) {
          final e = j['error'];
          final msg = e is Map
              ? (e['message'] ?? e.toString())
              : (e ?? 'shielded submit failed');
          throw Exception(msg.toString());
        }
        final res = j['result'] ?? j;
        if (res is Map && res['txid'] is String) return res['txid'] as String;
        return '';
      },
      // Transparent→shielded funding for one-tap private send: spend the
      // wallet's transparent BLOCK into the self-note [commitmentHex], signed by
      // the ML-DSA BLOCK key (the signature covers the shielded output). Submits
      // and returns the shield txid. Null-safe: throws if the BLOCK signer is
      // locked/unavailable.
      shieldFunder: ({
        required String commitmentHex,
        required int value,
        required int fee,
      }) async {
        final addr = _app.store.address;
        if (addr == null || addr.isEmpty) {
          throw Exception('BLOCK wallet is locked — cannot shield');
        }
        final u = await _app.chain.utxos(addr);
        final utxos = (u?['utxos'] is List) ? u!['utxos'] as List : const [];
        // WalletStore runs the WASM signer against the in-session ML-DSA secret;
        // the signature covers the shielded output (build_shield_transfer).
        final built = await _app.store.buildShieldTransfer(
            jsonEncode(utxos), commitmentHex, value.toString(), fee.toString());
        final raw = built['raw'];
        if (raw is! String || raw.isEmpty) {
          throw Exception('shield build returned no raw transaction');
        }
        await _app.chain.submit(raw); // broadcast the transparent shield tx
        final txid = built['txid'];
        return txid is String ? txid : '';
      },
    );
  }

  /// Speed up ZKas sync for the CURRENT wallet by scanning only from the earliest
  /// date it could hold shielded funds. The date is mapped conservatively (biased
  /// earlier) so it can never skip a real note. Returns false if ZKas is
  /// unavailable. Use [clearZkasBirthday] to go back to scanning everything.
  Future<bool> setZkasFundedSince(DateTime fundedSince) async {
    final addr = await zkasAddress();
    if (addr == null) return false;
    await ZkasAdapter().setBirthdayAtDate(addr, fundedSince);
    return true;
  }

  /// Drop the ZKas birthday for the current wallet → the next scan covers the
  /// whole chain again.
  Future<bool> clearZkasBirthday() async {
    final addr = await zkasAddress();
    if (addr == null) return false;
    await ZkasAdapter().clearBirthday(addr);
    return true;
  }

  /// Create a multi-chain wallet from a SINGLE imported private key (no
  /// mnemonic). Parses [input] (any supported native format, or [kind]-forced),
  /// seals the raw key under [password], and opens the session. The wallet then
  /// serves every chain of the key's scheme (a secp256k1 key → EVM + BTC/LTC/
  /// DOGE/BCH + Tron + XRP; an ed25519 seed → Solana/TON/Stellar/Tezos; a
  /// Cardano account xprv → Cardano). Throws on an unparseable/out-of-range key.
  Future<List<String>> importKeyVault(String password, String input,
      {wi.ImportKind kind = wi.ImportKind.auto}) async {
    final res = wi.parseImportedKey(input, kind: kind);
    final scheme = switch (res.scheme) {
      wi.ImportScheme.secp256k1 => 'secp256k1',
      wi.ImportScheme.ed25519 => 'ed25519',
      wi.ImportScheme.cardano => 'cardano',
    };
    final pt = VaultPlaintext(
      importedKey: cc.bytesToHex(res.bytes),
      importedScheme: scheme,
    );
    await vault.create(pt, password);
    accounts.applyPlaintext(pt);
    vaultExists = true;
    notifyListeners();
    return res.chains;
  }

  /// Unlock the multi-chain vault (HD chains + agent). Best-effort: BLOCK works
  /// without it. Call after the BLOCK wallet is unlocked (common: same password).
  Future<bool> unlockVault(String password) async {
    if (!await vault.exists()) {
      vaultExists = false;
      notifyListeners();
      return false;
    }
    try {
      await accounts.unlock(password);
      vaultExists = true;
      await _resumeAgent();
      notifyListeners();
      return true;
    } catch (e) {
      lastAgentError = e.toString();
      notifyListeners();
      return false;
    }
  }

  /// Hook the UnlockScreen calls after the BLOCK wallet unlocks — tries the same
  /// password on the multi-chain vault so everything comes back in one step.
  Future<void> onAppUnlock(String password) async {
    if (await vault.exists()) {
      await unlockVault(password);
    }
  }

  Future<void> _resumeAgent() async {
    try {
      final r = await agent.resume();
      final skipped = (r['skipped'] as List?) ?? const [];
      lastAgentError = skipped.isEmpty ? null : 'some channels did not resume';
    } catch (e) {
      lastAgentError = e.toString();
    }
  }

  // ---- agent credential (stored in the vault, never in the clear) ----------

  bool get agentConnected {
    final a = vault.isUnlocked ? vault.plaintext?.agent : null;
    if (a == null) return false;
    // HOSTED (keyless): connected when a gateway session is present (no apiKey).
    if (a['provider'] == 'hosted') {
      return (a['gatewayUrl'] as String?)?.isNotEmpty == true &&
          (a['sessionToken'] as String?)?.isNotEmpty == true;
    }
    // LOCAL (keyless): connected when a base URL to the user's own server is set.
    if (a['provider'] == 'local') {
      return (a['baseUrl'] as String?)?.isNotEmpty == true;
    }
    return (a['apiKey'] as String?)?.isNotEmpty == true;
  }

  /// One-line HOSTED-mode privacy disclosure shown in the connect UI. In hosted
  /// mode the agent conversation (including any balances the agent is shown)
  /// transits Blockle's server + the model provider; no private keys or seeds
  /// are ever sent, and every trade is still gated on THIS device. Mirrors
  /// blockle-extension/agent-ui.js.
  static const String hostedPrivacyDisclosure =
      'You sign a one-time challenge with your wallet (proves your address, not a '
      'spend). Blockle runs the model for you. In hosted mode your agent '
      'conversation — which can include balances the agent is shown — transits '
      "Blockle's server and the model provider. No private keys or seeds are ever "
      'sent. Every trade is still gated on THIS device.';

  String? get agentProvider =>
      vault.isUnlocked ? (vault.plaintext?.agent?['provider'] as String?) : null;

  /// Connect an LLM provider: store {provider, apiKey, model, baseUrl} in the
  /// unlocked vault and re-seal. Requires the vault password to persist.
  Future<void> connectProvider({
    required String provider,
    required String apiKey,
    String? model,
    String? baseUrl,
    required String password,
  }) async {
    if (!vault.isUnlocked) {
      throw Exception('unlock the multi-chain vault first');
    }
    final pt = vault.plaintext!;
    final guide = providerGuides[provider];
    pt.agent = {
      'provider': (guide?['provider'] as String?) ?? provider,
      'apiKey': apiKey,
      if (model != null && model.isNotEmpty) 'model': model,
      if (baseUrl != null && baseUrl.isNotEmpty) 'baseUrl': baseUrl,
      'label': provider,
    };
    await vault.reseal(password);
    await _resumeAgent();
    notifyListeners();
  }

  /// Connect a KEYLESS LOCAL LLM: store {provider:'local', baseUrl, model} in the
  /// unlocked vault and re-seal — NO apiKey (the server runs on the user's own
  /// machine, so nothing leaves the device). This is the local-first default that
  /// removes all reliance on Blockle's hosted brain. Requires the vault password
  /// to persist. [baseUrl] defaults to Ollama (http://localhost:11434).
  Future<void> connectLocalAgent({
    String? baseUrl,
    String? model,
    required String password,
  }) async {
    if (!vault.isUnlocked) {
      throw Exception('unlock the multi-chain vault first');
    }
    final pt = vault.plaintext!;
    final url = (baseUrl == null || baseUrl.trim().isEmpty)
        ? localPresets['ollama']!['baseUrl'] as String
        : baseUrl.trim();
    final mdl = (model == null || model.trim().isEmpty)
        ? localPresets['ollama']!['model'] as String
        : model.trim();
    pt.agent = {
      'provider': 'local',
      'baseUrl': url,
      'model': mdl,
      'label': 'Local LLM',
    };
    await vault.reseal(password);
    await _resumeAgent();
    notifyListeners();
  }

  /// Connect the KEYLESS Blockle-hosted agent: run the gateway signature
  /// handshake (challenge -> sign -> verify -> sessionToken) and seal a hosted
  /// connection record into the vault — gatewayUrl + short-lived sessionToken,
  /// NO apiKey. Persists until the user disconnects; the token is transparently
  /// re-signed on expiry. Hosted is opt-in ALONGSIDE the BYO-key providers.
  ///
  /// [gatewayUrl] defaults to the operator-overridable Blockle gateway. With no
  /// signer wired the gateway's anonymous (rate-limited) fallback is used; no
  /// private key/seed ever leaves the device either way. Mirrors
  /// blockle-extension/agent-ui.js:connectHosted.
  Future<void> connectHostedAgent({
    String? gatewayUrl,
    required String password,
    Future<dynamic> Function(String challenge)? sign,
    bool anon = false,
  }) async {
    if (!vault.isUnlocked) {
      throw Exception('unlock the multi-chain vault first');
    }
    // PREFER a real per-address session signed with the wallet's EVM key via
    // EIP-191 personal_sign (chain "evm" + the 0x address + signature) — the
    // scheme the gateway VERIFIES, so the connect NEVER 401s. BLOCK's
    // post-quantum signature is NOT yet verifiable gateway-side, so we never
    // sign the challenge with chain "block" (that path always 401'd). If no EVM
    // signer is available (or the caller forced anon), FALL BACK to the
    // anonymous (rate-limited) session — no signature, no 401 either way.
    String? chain;
    String? address;
    String? publicKey;
    var signer = sign;
    if (!anon && signer == null) {
      final evmSigner = accounts.evmHostedSigner();
      if (evmSigner != null) {
        chain = 'evm';
        address = evmSigner.address;
        signer = evmSigner.sign;
      }
    }
    final useAnon = anon || signer == null;
    final sess = await agent.connectHosted(
      gatewayUrl: gatewayUrl,
      address: useAnon ? null : address,
      chain: useAnon ? null : chain,
      publicKey: useAnon ? null : publicKey,
      sign: useAnon ? null : signer,
      anon: useAnon,
    );
    final pt = vault.plaintext!;
    pt.agent = {
      'provider': 'hosted',
      'gatewayUrl': sess['gatewayUrl'],
      'sessionToken': sess['sessionToken'],
      if (sess['expiresAt'] != null) 'expiresAt': sess['expiresAt'],
      if (sess['address'] != null) 'address': sess['address'],
      if (sess['chain'] != null) 'chain': sess['chain'],
      if (sess['publicKey'] != null) 'publicKey': sess['publicKey'],
      'label': (sess['label'] as String?) ?? 'Blockle hosted agent',
    };
    await vault.reseal(password);
    await _resumeAgent();
    notifyListeners();
  }

  /// The wallet's own signer for the KEYLESS hosted handshake + the transparent
  /// refresh re-sign: EIP-191 personal_sign with the EVM key (chain "evm"),
  /// returning `{ signature, publicKey }`. Null when no EVM key is available
  /// (locked / BLOCK-only) so the refresh falls back to the anon path instead of
  /// re-signing with an unverifiable chain. No private key/seed ever leaves here.
  Future<dynamic> _hostedSign(String challenge) async {
    final evmSigner = accounts.evmHostedSigner();
    if (evmSigner == null) return null;
    final sig = await evmSigner.sign(challenge);
    return {'signature': sig, 'address': evmSigner.address};
  }

  Future<void> disconnectProvider(String password) async {
    if (!vault.isUnlocked) return;
    // Stop every channel first (drops the live decrypted key), then clear cred.
    for (final ch in agent.manager.channels.values.toList()) {
      try {
        await agent.manager.stop(ch.id);
      } catch (_) {}
    }
    vault.plaintext!.agent = null;
    await vault.reseal(password);
    notifyListeners();
  }

  // ---- global KILL + lock --------------------------------------------------

  /// The always-visible KILL switch: stop every channel, wipe the agent key,
  /// AND fan out to lock the HD seed + BLOCK key + vault session.
  Future<void> killAll([String? reason]) async {
    try {
      await agent.manager.killAll(reason ?? 'user kill switch');
    } catch (_) {}
    try {
      accounts.kill();
    } catch (_) {}
    _app.store.lock();
    _app.refresh();
    notifyListeners();
  }

  // ---- agent confirm modal (REQUIRED, non-bypassable) ----------------------

  Future<bool> _confirm(Map<String, dynamic> summary) async {
    final ctx = _navKey.currentContext;
    if (ctx == null) return false; // fail-closed: no UI -> deny
    final ok = await showDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      builder: (dctx) => AgentConfirmDialog(summary: summary),
    );
    return ok == true;
  }

  Future<num?> _estimateUsd(String asset, String amount) async {
    // No oracle wired yet — return null so the policy requires an explicit
    // confirm (it only auto-approves when a USD value is known AND under cap).
    return null;
  }

  // ---- read helpers for the UI ---------------------------------------------

  /// The chains to render, in display order: the built-ins followed by any
  /// genuinely-new user-added networks (custom nets that merely overrode a
  /// built-in's chainId are not repeated — they ARE the built-in row).
  List<String> displayChains() {
    final all = [...kDisplayChains, ...registry.customNetworkIds()];
    // A single-key imported wallet only controls its scheme's chains — show
    // just those (BLOCK stays, it's on its own key) so the Accounts list isn't
    // cluttered with chains the imported key can't serve.
    final ic = accounts.importedChains;
    if (ic != null) {
      return all.where((c) => c == 'block' || ic.contains(c)).toList();
    }
    return all;
  }

  /// Human label for [chain] — built-in label, else the custom network's name.
  String chainLabel(String chain) =>
      kChainLabels[chain] ?? registry.customNetwork(chain)?.name ?? chain;

  /// Native ticker for [chain] — built-in ticker, else the custom net's symbol.
  String chainTicker(String chain) =>
      kChainTickers[chain] ?? registry.customNetwork(chain)?.nativeSymbol ?? '';

  /// Whether [chain] is an EVM network (built-in or custom) — i.e. supports
  /// ERC-20 tokens / the "Add token" affordance.
  bool isEvmChain(String chain) =>
      kEvmChains.contains(chain) || registry.customNetwork(chain) != null;

  /// Explorer URL for [txid] on [chain] — each chain adapter knows its own
  /// explorer (custom networks included). Null when unknown/empty.
  String? explorerTxUrl(String chain, String txid) {
    if (txid.isEmpty) return null;
    try {
      return registry.get(chain).explorerTx(txid);
    } catch (_) {
      return null;
    }
  }

  Future<DerivedAccount?> addressFor(String chain) async {
    try {
      return await accounts.accountFor(chain);
    } catch (_) {
      return null;
    }
  }

  Future<List<Balance>> balancesFor(String chain) async {
    try {
      return await accounts.balances(chain);
    } catch (e) {
      return [
        Balance(
            asset: registry.get(chain).native,
            confirmed: '0',
            display: '—',
            error: e.toString()),
      ];
    }
  }

}

/// The REQUIRED confirmation modal the agent must clear before any value-moving
/// action. Renders the built tx / swap summary and the 0.05% fee leg.
class AgentConfirmDialog extends StatelessWidget {
  const AgentConfirmDialog({super.key, required this.summary});
  final Map<String, dynamic> summary;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    void add(String k, dynamic v) {
      if (v == null) return;
      rows.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 92,
                child: Text(k,
                    style: const TextStyle(color: Color(0xFF9A9AB5), fontSize: 12))),
            Expanded(
                child: Text('$v',
                    style: const TextStyle(
                        fontFamily: 'monospace', fontSize: 12))),
          ],
        ),
      ));
    }

    summary.forEach((k, v) {
      if (v is Map || v is List) {
        add(k, jsonEncode(v));
      } else {
        add(k, v);
      }
    });

    return AlertDialog(
      backgroundColor: const Color(0xFF17172B),
      title: const Row(
        children: [
          Icon(Icons.verified_user, color: Color(0xFF7C5CFF), size: 20),
          SizedBox(width: 8),
          Text('Confirm agent action'),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                  'The agent prepared this value-moving action. Review it — nothing '
                  'is broadcast until you approve.',
                  style: TextStyle(color: Color(0xFF9A9AB5), fontSize: 12)),
              const SizedBox(height: 12),
              ...rows,
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Reject', style: TextStyle(color: Color(0xFFFB7185))),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Approve & broadcast'),
        ),
      ],
    );
  }
}
