// buildSigners — assemble the per-chain ChainSigner registry from the environment.
// A chain is LIVE only when it has both a hot key and its endpoint; everything
// else is left out and stays fail-closed (HotKeyChainOps refuses to send). No key
// is ever logged — only the chain names and derived public addresses.
import type { ChainSigner } from "../chainops";
import { EvmHotSigner, type Erc20 } from "./evm";
import { SolanaHotSigner, type SplToken } from "./solana";
import { UtxoHotSigner } from "./utxo";

/** EVM chains this service knows how to sign for: native symbol per chain. One
 *  hot key may be shared across them (same address) via ESCROW_HOTKEY_EVM. */
const EVM_CHAINS: Record<string, string> = {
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
function jsonEnv<T>(k: string): T | undefined {
  const v = env(k);
  if (!v) return undefined;
  try {
    return JSON.parse(v) as T;
  } catch {
    return undefined;
  }
}

export interface BuildResult {
  signers: Map<string, ChainSigner>;
  live: string[];
  addresses: Record<string, string>; // chain → hot address (public; safe to log)
}

export function buildSigners(): BuildResult {
  const signers = new Map<string, ChainSigner>();
  const addresses: Record<string, string> = {};

  // --- EVM ---
  for (const [chain, nativeSymbol] of Object.entries(EVM_CHAINS)) {
    const key = hotKey(chain, "EVM");
    const rpcUrl = env(`ESCROW_RPC_${chain.toUpperCase()}`);
    if (!key || !rpcUrl) continue;
    try {
      const s = new EvmHotSigner({
        chain,
        rpcUrl,
        nativeSymbol,
        privateKeyHex: key,
        tokens: jsonEnv<Record<string, Erc20>>(`ESCROW_TOKENS_${chain.toUpperCase()}`),
      });
      signers.set(chain, s);
      addresses[chain] = s.address;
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
        const s = new SolanaHotSigner({
          rpcUrl,
          privateKeyHex: key,
          tokens: jsonEnv<Record<string, SplToken>>("ESCROW_TOKENS_SOLANA"),
        });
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

  return { signers, live: [...signers.keys()], addresses };
}
