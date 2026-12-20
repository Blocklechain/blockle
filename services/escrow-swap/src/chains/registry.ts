// buildSigners — assemble the per-chain ChainSigner registry from the environment.
// A chain is LIVE only when it has both a hot key and its endpoint; everything
// else is left out and stays fail-closed (HotKeyChainOps refuses to send). No key
// is ever logged — only the chain names and derived public addresses.
import type { ChainSigner } from "../chainops";
import { EvmHotSigner, HttpEvmRpc, deriveEvmKey, type SettledTag } from "./evm";
import { SolanaHotSigner } from "./solana";
import { UtxoHotSigner } from "./utxo";
import { EVM_CHAINS } from "./families";
import { blockChainEnv, makeBlockHotSigner } from "./block";
import { kaspaChainEnv, makeKaspaHotSigner } from "./kaspa";
import { zkasChainEnv, makeZkasHotSigner } from "./zkas";

/** Native symbol per EVM chain (the family list lives in families.ts, the single
 *  source of truth also used to key the shared deposit-index sequence). One hot
 *  key may be shared across them (same float address) via ESCROW_HOTKEY_EVM; the
 *  per-swap deposit addresses are globally unique via the shared "evm" index. */
const EVM_SYMBOL: Record<string, string> = {
  ethereum: "ETH",
  base: "ETH",
  arbitrum: "ETH",
  optimism: "ETH",
  polygon: "POL",
  bnb: "BNB",
  avalanche: "AVAX",
  hyperevm: "HYPE",
};

const UTXO_CHAINS: Record<string, string> = {
  bitcoin: "BTC",
  litecoin: "LTC",
  dogecoin: "DOGE",
};

function env(k: string): string {
  return (process.env[k] ?? "").trim();
}
function hotKey(chain: string, family?: string): string {
  return env(`ESCROW_HOTKEY_${chain.toUpperCase()}`) || (family ? env(`ESCROW_HOTKEY_${family}`) : "");
}

/** Parse ESCROW_SETTLED_<CHAIN> into a SettledTag: 'finalized' | 'safe' | a bare
 *  integer N → tip−N (for chains without finalized/safe tags). Default
 *  'finalized' (the most conservative reorg-safe choice). */
function parseSettled(raw: string): SettledTag {
  const v = raw.trim().toLowerCase();
  if (v === "safe") return "safe";
  if (v === "finalized" || v === "") return "finalized";
  const n = Number(v);
  if (Number.isInteger(n) && n >= 0) return { tipMinus: n };
  return "finalized";
}

export interface BuildResult {
  signers: Map<string, ChainSigner>;
  live: string[];
  addresses: Record<string, string>; // chain → hot address (public; safe to log)
}

export function buildSigners(): BuildResult {
  const signers = new Map<string, ChainSigner>();
  const addresses: Record<string, string> = {};

  // --- EVM (per-swap HD custody; the hot key is a BIP32 SEED) ---
  for (const chain of EVM_CHAINS) {
    const key = hotKey(chain, "EVM");
    const rpcUrl = env(`ESCROW_RPC_${chain.toUpperCase()}`);
    if (!key || !rpcUrl) continue;
    try {
      const settled = parseSettled(env(`ESCROW_SETTLED_${chain.toUpperCase()}`));
      const s = new EvmHotSigner({ seedHex: key, rpc: new HttpEvmRpc(rpcUrl), settled });
      signers.set(chain, s);
      // The index-0 primary/float address — public, safe to log. Per-swap deposit
      // addresses are derived on demand at index >= 1 and never logged here.
      addresses[chain] = deriveEvmKey(key, 0).address;
    } catch (e) {
      console.error(`[escrow-swap] evm(${chain}) signer init failed: ${(e as Error).message}`);
    }
  }

  // --- Solana ---
  {
    const key = hotKey("solana");
    const rpcUrl = env("ESCROW_RPC_SOLANA");
    if (key && rpcUrl) {
      try {
        const s = new SolanaHotSigner({ rpcUrl, privateKeyHex: key });
        signers.set("solana", s);
        addresses["solana"] = s.address;
      } catch (e) {
        console.error(`[escrow-swap] solana signer init failed: ${(e as Error).message}`);
      }
    }
  }

  // --- UTXO family ---
  for (const [chain, nativeSymbol] of Object.entries(UTXO_CHAINS)) {
    const key = hotKey(chain);
    const apiUrl = env(`ESCROW_UTXO_URL_${chain.toUpperCase()}`);
    if (!key || !apiUrl) continue;
    try {
      const feeEnv = env(`ESCROW_UTXO_FEERATE_${chain.toUpperCase()}`);
      const s = new UtxoHotSigner({
        chain,
        apiUrl,
        nativeSymbol,
        privateKeyHex: key,
        feeRateSatPerVByte: feeEnv ? Number(feeEnv) : undefined,
      });
      signers.set(chain, s);
      addresses[chain] = s.address;
    } catch (e) {
      console.error(`[escrow-swap] utxo(${chain}) signer init failed: ${(e as Error).message}`);
    }
  }

  // --- BLOCK (ML-DSA, single shared hot address; signer wraps @blockle/agent-sdk) ---
  {
    const blockEnv = blockChainEnv(process.env);
    if (blockEnv) {
      try {
        const s = makeBlockHotSigner(blockEnv, { siteUrl: env("ESCROW_SITE_BLOCK") });
        signers.set("block", s);
        addresses["block"] = s.address();
      } catch (e) {
        console.error(`[escrow-swap] block signer init failed: ${(e as Error).message}`);
      }
    }
  }

  // --- KASPA (secp256k1 Schnorr, single shared hot address; via kaspa-wasm) ---
  {
    const kaspaEnv = kaspaChainEnv(process.env);
    if (kaspaEnv) {
      try {
        const s = makeKaspaHotSigner(kaspaEnv);
        signers.set("kaspa", s);
        addresses["kaspa"] = s.address();
      } catch (e) {
        console.error(`[escrow-swap] kaspa signer init failed: ${(e as Error).message}`);
      }
    }
  }

  // --- ZKAS (shielded Orchard; thin client to a loopback zkas-walletd that holds
  //     the seed + proves — this process never sees the key) ---
  {
    const zkasEnv = zkasChainEnv(process.env);
    if (zkasEnv) {
      try {
        signers.set("zkas", makeZkasHotSigner(zkasEnv));
        // address is resolved lazily from walletd on first use; not logged here.
      } catch (e) {
        console.error(`[escrow-swap] zkas signer init failed: ${(e as Error).message}`);
      }
    }
  }

  return { signers, live: [...signers.keys()], addresses };
}
