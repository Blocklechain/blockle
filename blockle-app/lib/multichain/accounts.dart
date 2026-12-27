// accounts.dart — the Accounts facade (§5 of docs/MULTICHAIN-WALLET.md). Sits
// between the unlocked vault and the ChainRegistry:
//
//   - unlock the vault -> derive the HD root (BIP39 seed) for secp256k1/ed25519
//     chains, and fan the root into every adapter session;
//   - lazily derive + CACHE one DerivedAccount per (chain,index);
//   - expose the active account + balances to the UI / exchange / agent;
//   - lock / kill FAN-OUT: wipe the cache, drop the root, lock the registry
//     adapters AND the vault session in one call — nothing spendable survives.
//
// BLOCK is special: its identity is the ML-DSA-44 keypair held in the engine
// session (reached through the BlockAdapter's BlockSignerBridge), NOT the HD
// seed. accountFor('block') therefore works even when the vault has no mnemonic.
//
// HARD RULE: the decrypted seed / BLOCK key / agent credential live only in the
// vault session's memory; this facade never logs, persists, or copies them. The
// RootSecret it hands to adapters carries the seed bytes in-memory only.

import 'dart:typed_data';

import 'chains/block.dart' show BlockSignerBridge;
import 'chains/chain_adapter.dart';
import 'chains/shielded_ffi.dart' show ShieldedFfi, ShieldedKeys;
import 'chains/eip712.dart' show eip712Digest;
import 'chains/evm.dart' as evm;
import 'chains/registry.dart';
import 'crypto/address.dart' as addr;
import 'crypto/crypto_core.dart' as cc;
import 'crypto/hd.dart' as hd;
import 'vault_store.dart';
import 'wallet_import.dart' as wi;

/// A keyless-handshake signer: the 0x [address] it controls plus a [sign]
/// closure that EIP-191 personal_signs a challenge. The private key stays
/// captured inside the closure — it is NEVER returned or copied out.
typedef EvmHostedSigner = ({
  String address,
  Future<String> Function(String challenge) sign,
});

/// Derives a BIP39 seed from a mnemonic. Injectable so tests stay deterministic
/// and offline; defaults to the audited [hd.mnemonicToSeed].
typedef SeedFromMnemonic = Uint8List Function(String mnemonic);

class Accounts {
  Accounts({
    required this.vault,
    required this.registry,
    this.block,
    SeedFromMnemonic? seedFromMnemonic,
  }) : _seedFromMnemonic = seedFromMnemonic ?? hd.mnemonicToSeed;

  final VaultSession vault;
  final ChainRegistry registry;

  /// The app's BLOCK signer bridge, for the synchronous BLOCK-address compat
  /// shim. Optional (omitted in pure-Dart tests).
  final BlockSignerBridge? block;
  final SeedFromMnemonic _seedFromMnemonic;

  RootSecret? _root;
  final Map<String, DerivedAccount> _cache = {};

  bool isUnlocked() => vault.isUnlocked && _root != null;

  /// Unlock the vault, derive the HD root from its mnemonic, and fan the root
  /// into every adapter session. Throws whatever the vault throws on a bad
  /// password.
  Future<void> unlock(String password) async {
    final pt = await vault.unlock(password);
    _applyRoot(pt);
  }

  /// Apply an already-unlocked plaintext (e.g. a vault unlocked elsewhere in the
  /// app). Idempotent; resets the derived-account cache.
  void applyPlaintext(VaultPlaintext pt) => _applyRoot(pt);

  /// Non-null when the wallet was created from a single imported private key:
  /// the ONLY chains it can serve accounts for (its scheme's chain set). Null
  /// for a normal mnemonic wallet (every registry chain).
  List<String>? importedChains;

  void _applyRoot(VaultPlaintext pt) {
    importedChains = null;
    // SINGLE-KEY IMPORT: a raw key (no mnemonic) → RootSecret with the matching
    // imported field; only the scheme's chains are served.
    final ik = pt.importedKey;
    if (ik != null && ik.isNotEmpty) {
      final bytes = cc.hexToBytes(ik);
      switch (pt.importedScheme) {
        case 'ed25519':
          _root = RootSecret(importedEd25519: bytes);
          importedChains = wi.kEd25519ImportChains;
          break;
        case 'cardano':
          _root = RootSecret(importedCardano: bytes);
          importedChains = wi.kCardanoImportChains;
          break;
        case 'secp256k1':
        default:
          _root = RootSecret(importedSecp: bytes);
          importedChains = wi.kSecpImportChains;
          break;
      }
      _cache.clear();
      registry.unlock(_root!);
      return;
    }
    final mn = pt.mnemonic;
    final hasMn = mn != null && mn.isNotEmpty;
    final seed = hasMn ? _seedFromMnemonic(mn) : null;
    // Cardano's Icarus (CIP-3) HD root needs the BIP39 ENTROPY, not the 64-byte
    // seed. Recover it from the mnemonic when present (best-effort — a malformed
    // phrase leaves entropy null and Cardano simply can't derive, rather than
    // throwing here).
    Uint8List? entropy;
    if (hasMn) {
      try {
        entropy = hd.mnemonicToEntropy(mn);
      } catch (_) {
        entropy = null;
      }
    }
    _root = RootSecret(seed: seed, entropy: entropy);
    _cache.clear();
    registry.unlock(_root!);
  }

  /// The enabled chains this facade can serve accounts for. For an imported
  /// single-key wallet this is restricted to the key's scheme's chains.
  List<String> chains() {
    final ic = importedChains;
    if (ic != null) return registry.enabled().where(ic.contains).toList();
    return registry.enabled();
  }

  /// Lazily derive + cache the account for [chain] at [index]. BLOCK resolves
  /// via its engine-session bridge; secp256k1/ed25519 chains require an unlocked
  /// HD seed.
  Future<DerivedAccount> accountFor(String chain, {int index = 0}) async {
    final key = '$chain/$index';
    final cached = _cache[key];
    if (cached != null) return cached;
    if (chain != 'block' &&
        _root?.seed == null &&
        !(_root?.isImported ?? false)) {
      throw StateError('locked: no HD seed for $chain');
    }
    final acct = await registry
        .get(chain)
        .deriveAccount(_root ?? RootSecret(), index: index);
    _cache[key] = acct;
    return acct;
  }

  /// Derive the wallet's shielded-BLOCK keypair from the HD seed. Returns null
  /// when shielded BLOCK is unavailable: the wallet is locked, is a single-key
  /// import (no mnemonic → no HD seed), or the native engine didn't ship on this
  /// platform. Deterministic — the same mnemonic always yields the same
  /// `zblockpk…` address and spend key, so shielded funds are recoverable from
  /// the seed phrase (non-custodial). The seed is copied into native memory for
  /// the call only; the returned `dk` is spend-critical and is NEVER logged.
  ShieldedKeys? shieldedBlockKeys() {
    final seed = _root?.seed;
    if (seed == null) return null; // locked, or single-key import
    if (!ShieldedFfi.isAvailable) return null;
    try {
      return ShieldedFfi.instance.keygenFromRoot(seed);
    } catch (_) {
      return null;
    }
  }

  /// The wallet's shielded-BLOCK (`zblockpk…`) receiving address, or null when
  /// unavailable (see [shieldedBlockKeys]). Safe to show in the UI — it reveals
  /// only the public encapsulation key, never the spend key.
  String? shieldedBlockAddress() => shieldedBlockKeys()?.address;

  /// Best-effort balances for [chain] via its adapter. Returns the native coin +
  /// the curated/default token list, MERGED with auto-detected holdings
  /// (Solana SPL, BLOCK-20, EVM ERC-20 via Alchemy when configured), deduped by
  /// (chain, contract), non-zero balances first. Set [discover] false to skip
  /// auto-detect. Never throws into the UI — adapters flag read errors.
  Future<List<Balance>> balances(String chain,
      {int index = 0, bool discover = true}) async {
    final acct = await accountFor(chain, index: index);
    final adapter = registry.get(chain);
    final known =
        await adapter.getBalance(acct.address, tokens: registry.tokensFor(chain));
    if (!discover) return known;
    List<Balance> found = const [];
    try {
      found = await adapter.discoverTokens(acct.address);
    } catch (_) {
      found = const [];
    }
    return mergeBalances(known, found);
  }

  /// The active BLOCK address (compat shim for the existing BLOCK-centric UI /
  /// dApp provider). Empty string when the BLOCK bridge is not wired/unlocked.
  String get address =>
      block?.address ?? _cache['block/0']?.address ?? '';

  /// An EIP-191 personal_sign signer for the EVM account at [index] (same
  /// secp256k1 key across every EVM chain), or null when no HD seed is available
  /// (BLOCK-only / locked wallet). The returned closure proves control of the 0x
  /// address — an IDENTITY proof, never a spend — which is exactly what the
  /// keyless hosted-agent gateway verifies (chain "evm"). The private key is
  /// derived here and kept inside the closure; it is never returned or persisted.
  EvmHostedSigner? evmHostedSigner({int index = 0}) {
    final seed = _root?.seed;
    if (seed == null) return null;
    final node = hd.derivePath(seed, "m/44'/60'/0'/0/$index");
    final priv = node.privateKey;
    if (priv == null) return null;
    final address = addr.evmAddress(node.publicKey);
    return (
      address: address,
      sign: (String challenge) async => evm.personalSign(challenge, priv),
    );
  }

  /// Sign an EIP-712 typed-data object (eth_signTypedData_v4 — e.g. Uniswap
  /// Permit2) with the EVM key. Returns the 0x r||s||v signature, or null if
  /// locked. The digest is computed per EIP-712; no funds move.
  String? evmSignTypedData(Map<String, dynamic> typedData, {int index = 0}) {
    final seed = _root?.seed;
    if (seed == null) return null;
    final node = hd.derivePath(seed, "m/44'/60'/0'/0/$index");
    final priv = node.privateKey;
    if (priv == null) return null;
    return evm.signDigest(eip712Digest(typedData), priv);
  }

  /// Lock / kill FAN-OUT: wipe derived accounts + the HD root, lock every
  /// adapter, and lock the vault session. Nothing spendable survives.
  void lock() {
    _cache.clear();
    _root = null;
    registry.lock();
    vault.lock();
  }

  /// Alias used by the global kill switch.
  void kill() => lock();
}
