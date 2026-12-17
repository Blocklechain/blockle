// families.ts — which chains share a relayer hot SEED.
//
// Chains that share a seed MUST share a deposit-index sequence: a per-swap
// address is a pure function of (seed, index), so two chains on the SAME seed
// that each allocate index N derive the SAME address — funds could land for the
// wrong swap. The EVM chains all share one seed (ESCROW_HOTKEY_EVM) and the
// address `m/44'/60'/0'/0/<index>` is chain-independent, so a per-chain index
// collides across EVM chains. Allocating EVERY EVM chain from a single "evm"
// index sequence makes each per-swap address globally unique.
//
// This is always safe: even if an operator sets DISTINCT per-chain EVM seeds,
// distinct seeds can't collide at the same index anyway — sharing the sequence
// only "skips" some index numbers, which is harmless. Lightweight on purpose
// (no signer imports) so the order book can depend on it without pulling in
// ethers/bitcoinjs.

/** Every EVM chain this service can sign for. The single source of truth for the
 *  EVM family; registry.ts builds its signer map from this list. */
export const EVM_CHAINS = [
  "ethereum",
  "base",
  "arbitrum",
  "optimism",
  "polygon",
  "bnb",
  "avalanche",
  "hyperevm",
] as const;

const EVM_SET: ReadonlySet<string> = new Set<string>(EVM_CHAINS);

export function isEvmChain(chain: string): boolean {
  return EVM_SET.has(chain);
}

/** The deposit-index sequence key for a chain. EVM chains share the "evm"
 *  sequence (one hot seed → one global index space → globally-unique deposit
 *  addresses). Every other chain uses its own name (its own seed). */
export function depositIndexKey(chain: string): string {
  return isEvmChain(chain) ? "evm" : chain;
}
