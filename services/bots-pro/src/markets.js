// Per-exchange tradable-pair catalog for the bot pair-picker. Fetches the exchange's spot
// markets (public) + best-effort 24h volume, caches with a TTL, and de-dupes concurrent
// fetches (so a burst of UI requests triggers one network load). Spot only (the adapter's
// markets() already filters futures/margin out).
import { publicAdapter } from './exchanges/index.js';

const TTL_MS = 10 * 60 * 1000;
const cache = new Map();    // exchangeId -> { at, pairs }
const inflight = new Map(); // exchangeId -> Promise

// Shown for paper bots when an exchange can't be reached live from our servers (geoblock,
// not in ccxt, or a transient error). The fixture adapter prices any symbol deterministically.
export const FALLBACK_PAIRS = ['BTC/USDT', 'ETH/USDT', 'SOL/USDT', 'BNB/USDT', 'XRP/USDT', 'ADA/USDT', 'DOGE/USDT', 'AVAX/USDT', 'LTC/USDT', 'BTC/USDC', 'ETH/USDC', 'SOL/USDC']
  .map((symbol) => { const [base, quote] = symbol.split('/'); return { symbol, base, quote, volume: null }; });

async function load(exchangeId) {
  const ad = await publicAdapter(exchangeId);
  let markets = {}; try { markets = await ad.markets(); } catch { markets = {}; }
  let vol = {}; try { vol = ad.tickers ? await ad.tickers() : {}; } catch { vol = {}; }
  const pairs = Object.entries(markets).map(([symbol, m]) => ({
    symbol, base: m.base || symbol.split('/')[0], quote: m.quote || symbol.split('/')[1] || '',
    volume: Number.isFinite(vol[symbol]) ? vol[symbol] : null,
  }));
  // Default order: by 24h volume desc (nulls last), then alphabetical.
  pairs.sort((a, b) => (b.volume ?? -1) - (a.volume ?? -1) || a.symbol.localeCompare(b.symbol));
  return pairs;
}

export async function getMarkets(exchangeId, now = Date.now()) {
  const c = cache.get(exchangeId);
  if (c && now - c.at < TTL_MS) return c.pairs;
  if (inflight.has(exchangeId)) return inflight.get(exchangeId);
  const p = load(exchangeId).then((pairs) => { cache.set(exchangeId, { at: now, pairs }); inflight.delete(exchangeId); return pairs; },
    (e) => { inflight.delete(exchangeId); if (c) return c.pairs; throw e; });
  inflight.set(exchangeId, p);
  return p;
}

// Distinct quote currencies, ordered by how many pairs use them (USDT first, typically).
export function quoteCurrencies(pairs) {
  const counts = new Map();
  for (const p of pairs) if (p.quote) counts.set(p.quote, (counts.get(p.quote) || 0) + 1);
  return [...counts.entries()].sort((a, b) => b[1] - a[1]).map(([q]) => q);
}

// Apply the picker's filters/sort to the cached pair list.
export function filterPairs(pairs, { quote, q, sort } = {}) {
  let rows = pairs;
  if (quote) rows = rows.filter((p) => p.quote === quote);
  if (q) { const Q = q.toUpperCase(); rows = rows.filter((p) => p.symbol.toUpperCase().includes(Q)); }
  if (sort === 'alpha') rows = [...rows].sort((a, b) => a.symbol.localeCompare(b.symbol));
  // 'volume' is the default order already baked into the cached list.
  return rows;
}
