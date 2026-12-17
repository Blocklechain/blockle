// Price feed for instant-swap quotes. Returns micro-USD (USD × 1e6) per 1 whole
// unit of an asset, as a BigInt, so quote math stays integer-exact. CoinGecko is
// the source (the rest of the wallet already prices ZKAS/KAS there); unknown
// assets return null → the swap is REFUSED (fail-closed), never mis-priced.
import type { PriceFeed } from "./escrow";

/** Asset symbol (upper) → CoinGecko id. Extend via ESCROW_PRICE_IDS (JSON). */
const DEFAULT_IDS: Record<string, string> = {
  BTC: "bitcoin",
  ETH: "ethereum",
  WETH: "weth",
  SOL: "solana",
  USDC: "usd-coin",
  USDT: "tether",
  LTC: "litecoin",
  DOGE: "dogecoin",
  BCH: "bitcoin-cash",
  MATIC: "matic-network",
  POL: "polygon-ecosystem-token",
  BNB: "binancecoin",
  AVAX: "avalanche-2",
  TRX: "tron",
  TON: "the-open-network",
  XRP: "ripple",
  XLM: "stellar",
  XTZ: "tezos",
  ADA: "cardano",
  KAS: "kaspa",
  ZKAS: "kaspa", // shielded Kaspa trades at the KAS price (same unit of account)
  HYPE: "hyperliquid",
};

/** A pinned/stablecoin override in micro-USD (skips the network for assets we can
 *  hard-peg or price locally). USD-pegged stables default to exactly 1.000000. */
const DEFAULT_STATIC_MICRO: Record<string, bigint> = {
  USDC: 1_000_000n,
  USDT: 1_000_000n,
};

export interface CoinGeckoOpts {
  baseUrl?: string; // default https://api.coingecko.com/api/v3
  apiKey?: string; // optional CoinGecko Pro key (x-cg-pro-api-key)
  ttlMs?: number; // cache TTL, default 60s
  ids?: Record<string, string>; // symbol→id overrides/additions
  staticMicro?: Record<string, bigint>; // symbol→micro-USD hard overrides
}

export class CoinGeckoPriceFeed implements PriceFeed {
  private base: string;
  private ttl: number;
  private ids: Record<string, string>;
  private staticMicro: Record<string, bigint>;
  private cache = new Map<string, { micro: bigint; at: number }>();

  constructor(private o: CoinGeckoOpts = {}) {
    this.base = o.baseUrl ?? "https://api.coingecko.com/api/v3";
    this.ttl = o.ttlMs ?? 60_000;
    this.ids = { ...DEFAULT_IDS, ...upper(o.ids ?? {}) };
    this.staticMicro = { ...DEFAULT_STATIC_MICRO, ...upperBig(o.staticMicro ?? {}) };
  }

  async priceMicro(asset: string): Promise<bigint | null> {
    const sym = asset.toUpperCase();
    if (this.staticMicro[sym] != null) return this.staticMicro[sym];
    const id = this.ids[sym];
    if (!id) return null; // unknown asset → refuse the swap

    const now = Date.now();
    const hit = this.cache.get(id);
    if (hit && now - hit.at < this.ttl) return hit.micro;

    try {
      const url = `${this.base}/simple/price?ids=${encodeURIComponent(id)}&vs_currencies=usd`;
      const headers: Record<string, string> = { accept: "application/json" };
      if (this.o.apiKey) headers["x-cg-pro-api-key"] = this.o.apiKey;
      const r = await fetch(url, { headers });
      if (!r.ok) return hit?.micro ?? null; // serve a stale price rather than nothing
      const j = (await r.json()) as Record<string, { usd?: number }>;
      const usd = j[id]?.usd;
      if (typeof usd !== "number" || !(usd > 0)) return hit?.micro ?? null;
      const micro = BigInt(Math.round(usd * 1_000_000));
      this.cache.set(id, { micro, at: now });
      return micro;
    } catch {
      return hit?.micro ?? null;
    }
  }
}

function upper(m: Record<string, string>): Record<string, string> {
  const o: Record<string, string> = {};
  for (const [k, v] of Object.entries(m)) o[k.toUpperCase()] = v;
  return o;
}
function upperBig(m: Record<string, bigint>): Record<string, bigint> {
  const o: Record<string, bigint> = {};
  for (const [k, v] of Object.entries(m)) o[k.toUpperCase()] = BigInt(v);
  return o;
}

/** Build the price feed from env: ESCROW_PRICE_BASE_URL, ESCROW_PRICE_API_KEY,
 *  ESCROW_PRICE_TTL_MS, ESCROW_PRICE_IDS (JSON symbol→id). */
export function priceFeedFromEnv(): CoinGeckoPriceFeed {
  const env = process.env;
  let ids: Record<string, string> | undefined;
  try {
    ids = env.ESCROW_PRICE_IDS ? (JSON.parse(env.ESCROW_PRICE_IDS) as Record<string, string>) : undefined;
  } catch {
    ids = undefined;
  }
  return new CoinGeckoPriceFeed({
    baseUrl: env.ESCROW_PRICE_BASE_URL,
    apiKey: env.ESCROW_PRICE_API_KEY,
    ttlMs: env.ESCROW_PRICE_TTL_MS ? Number(env.ESCROW_PRICE_TTL_MS) : undefined,
    ids,
  });
}
