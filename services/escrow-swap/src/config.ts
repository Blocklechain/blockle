// Config for the escrow-swap service. Everything that affects money movement is
// config, not a constant: the fee, the gas margin, per-chain confirmation depth,
// and per-chain DAILY CAPS. Mainnet is DISABLED by default and only flips true
// when a legal/compliance review is recorded (AGENTS.md) — this path is custodial
// and takes a fee, i.e. money transmission.

export interface ChainPolicy {
  /** Reorg-safe confirmations required before a deposit is credited. */
  confirmations: number;
  /** Max total base units this service will PAY OUT on this chain per UTC day. */
  dailyCapBaseUnits: string;
  /** Gas/network cost of a payout send on this chain, in that chain's base units,
   *  multiplied by [gasMarginX] and passed through to the user (subtracted from
   *  their payout) so the relayer is never out of pocket. A live estimator can
   *  override this per payout; this is the floor/default. */
  gasCostBaseUnits: string;
}

export interface EscrowConfig {
  dbPath: string;
  /** Protocol fee in basis points, taken from each payout. 40 = 0.40%. Hard cap 100. */
  feeBps: number;
  /** Multiplier applied to the estimated gas cost before passing it through. */
  gasMarginX: number;
  /** Seconds a party has to deposit before a lone deposit becomes refundable. */
  depositDeadlineSec: number;
  /** Auth nonce TTL / session TTL. */
  nonceTtlSec: number;
  sessionTtlSec: number;
  /** Shared secret the matcher/relay uses to POST matched swaps (x-escrow-secret). */
  svcSecret: string;
  /** Per-chain treasury address the fee is paid to. */
  treasury: Record<string, string>;
  /** Per-chain policy. A chain absent here is REFUSED (fail-closed). */
  chains: Record<string, ChainPolicy>;
  /** Money moves on mainnet only when this is true AND legalReview.completed. */
  mainnetEnabled: boolean;
  legalReview: { completed: boolean; ref?: string };
}

export const MAX_FEE_BPS = 100; // 1.00% hard cap

export function loadConfig(over: Partial<EscrowConfig> = {}): EscrowConfig {
  const env = process.env;
  const feeBps = clampFee(num(env.ESCROW_FEE_BPS, 40));
  const cfg: EscrowConfig = {
    dbPath: env.ESCROW_DB_PATH || "./data/escrow.db",
    feeBps,
    gasMarginX: num(env.ESCROW_GAS_MARGIN_X, 1.5),
    depositDeadlineSec: num(env.ESCROW_DEADLINE_SEC, 3600), // 1h to deposit
    nonceTtlSec: 300,
    sessionTtlSec: 86400,
    svcSecret: env.ESCROW_SVC_SECRET || "",
    treasury: parseJson<Record<string, string>>(env.ESCROW_TREASURY) ?? _loadTreasuryFile(),
    chains: parseJson(env.ESCROW_CHAINS) ?? _defaultChains(),
    mainnetEnabled: env.ESCROW_MAINNET_ENABLED === "true",
    legalReview: { completed: env.ESCROW_LEGAL_REVIEW === "completed", ref: env.ESCROW_LEGAL_REVIEW_REF },
    ...over,
  };
  return cfg;
}

export function clampFee(bps: number): number {
  if (!Number.isFinite(bps) || bps < 0) return 0;
  return Math.min(Math.floor(bps), MAX_FEE_BPS);
}

/** Money may move for [chain] only when it's policy-known AND (not mainnet OR the
 *  legal review is on file). Callers MUST gate every payout on this. */
export function mayMoveFunds(cfg: EscrowConfig, chain: string): boolean {
  if (!cfg.chains[chain]) return false; // unknown chain → refuse
  if (!cfg.mainnetEnabled) return true; // testnet/dev always ok
  return cfg.legalReview.completed; // mainnet needs the recorded review
}

function _defaultChains(): Record<string, ChainPolicy> {
  // Conservative testnet-ish defaults; operators override via ESCROW_CHAINS.
  const mk = (confirmations: number, cap: string, gas: string): ChainPolicy => ({
    confirmations,
    dailyCapBaseUnits: cap,
    gasCostBaseUnits: gas,
  });
  return {
    bitcoin: mk(2, "100000000", "2000"), // 1 BTC/day, ~2000 sat gas
    litecoin: mk(6, "10000000000", "5000"),
    dogecoin: mk(20, "1000000000000", "100000000"),
    ethereum: mk(12, "5000000000000000000", "300000000000000"), // 5 ETH/day
    base: mk(20, "5000000000000000000", "30000000000000"),
    // L2 / alt-EVM. All read at the `finalized` block tag (reorg-safe); the
    // `confirmations` floor below is tuned to each chain's finalized-depth below
    // tip (measured): arbitrum/optimism finalize deep, so 5 is trivially met;
    // polygon/bnb/avalanche finalize within ~1-3 blocks; HyperEVM's finalized tag
    // IS the tip (depth 0), so its floor MUST be 0 or a deposit never credits —
    // the finalized tag, not the depth, is what makes it reorg-safe. All EVM units
    // are wei (18 decimals). Operators override via ESCROW_CHAINS.
    arbitrum: mk(5, "5000000000000000000", "50000000000000"), // 5 ETH/day, ~0.00005 ETH gas
    optimism: mk(5, "5000000000000000000", "50000000000000"), // 5 ETH/day
    polygon: mk(1, "10000000000000000000000", "10000000000000000"), // 10k POL/day, ~0.01 POL gas
    bnb: mk(1, "20000000000000000000", "300000000000000"), // 20 BNB/day, ~0.0003 BNB gas
    avalanche: mk(1, "500000000000000000000", "1000000000000000"), // 500 AVAX/day, ~0.001 AVAX gas
    hyperevm: mk(0, "1000000000000000000000", "100000000000000"), // 1000 HYPE/day, ~0.0001 HYPE gas
    solana: mk(32, "50000000000", "5000"), // 50 SOL/day, 5000 lamports
    tron: mk(20, "100000000000", "1100000"), // 100k TRX, ~1.1 TRX gas
    ton: mk(16, "100000000000", "10000000"),
    xrp: mk(4, "100000000000", "12"),
    stellar: mk(4, "1000000000000", "100"),
    tezos: mk(5, "1000000000", "1000"),
    cardano: mk(15, "1000000000000", "180000"),
    block: mk(10, "100000000000", "100000"),
    kaspa: mk(20, "100000000000000", "2000"),
    zkas: mk(10, "100000000000", "100000"),
  };
}

/** Load the committed treasury.json (fee-sweep destinations), dropping the
 *  `_comment` key. ESCROW_TREASURY_FILE overrides the path; env JSON overrides
 *  this entirely. Returns {} (→ fail-closed per chain) if unreadable. */
function _loadTreasuryFile(): Record<string, string> {
  const fs = require("fs") as typeof import("fs");
  const path = require("path") as typeof import("path");
  const file = process.env.ESCROW_TREASURY_FILE || path.resolve(__dirname, "..", "..", "treasury.json");
  try {
    const j = JSON.parse(fs.readFileSync(file, "utf8")) as Record<string, string>;
    const out: Record<string, string> = {};
    for (const [k, v] of Object.entries(j)) if (!k.startsWith("_") && typeof v === "string") out[k] = v;
    return out;
  } catch {
    return {};
  }
}

function num(v: string | undefined, d: number): number {
  const n = v === undefined ? NaN : Number(v);
  return Number.isFinite(n) ? n : d;
}
function parseJson<T>(v: string | undefined): T | undefined {
  if (!v) return undefined;
  try {
    return JSON.parse(v) as T;
  } catch {
    return undefined;
  }
}
