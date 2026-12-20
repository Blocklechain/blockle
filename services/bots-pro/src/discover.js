// "Most profitable (30d)" discovery (Pro). Once a day the worker backtests a VAST universe of
// (exchange × top-volume pair × strategy) over ~30 days of real candles and ranks by return.
// Scans ALL live-capable exchanges by default, with bounded concurrency so the big sweep still
// finishes. Cached in the store ('discover'/'latest'); the app autofills the best setup.
//
// Honest by construction: a HYPOTHETICAL ranking of recent history — past performance is not
// indicative of future results (the UI says so). The stored `universe` records exactly what was
// scanned, and `scanned` is the real number of combinations evaluated.
import { getMarkets } from './markets.js';
import { publicAdapter, liveSupported, EXCHANGES as REGISTRY } from './exchanges/index.js';
import { runBacktest } from './engine/backtest.js';

// Bump VERSION whenever the universe changes so the worker recomputes rather than trusting a
// cached run from the old universe.
export const VERSION = '10-robust';
const env = process.env;
const list = (v, d) => (v || d).split(',').map((s) => s.trim()).filter(Boolean);

// Leveraged / ETP tokens (3x/5x long-short, bull/bear) post wild backtest returns that don't
// reflect realistic spot trading — exclude them from the scan and the served board. Matches a
// base ending in digits+L/S (ACE3L, WLFI5L, FIGHT3S) or BULL/BEAR (ETHBULL, BTCBEAR).
const LEV_RE = /(\d+[LS]|BULL|BEAR)$/i;
export function isLeveraged(symbol) { const base = String(symbol || '').split('/')[0]; return LEV_RE.test(base); }
const EXCLUDE_LEV = env.DISCOVER_EXCLUDE_LEVERAGED !== '0';
// Minimum 24h quote volume (liquidity) for a pair to be ranked — keeps the board to pairs you
// could actually trade. In the pair's quote units (≈ USD for USD/USDT/USDC quotes). Pairs with
// unknown volume are excluded from the scan (we can't vouch for their liquidity).
export const MIN_VOLUME = +(env.DISCOVER_MIN_VOLUME || 10_000_000);

// Restrict to USD-stable quote currencies so the board isn't skewed by exotic-FX-quoted pairs
// (IDR/KRW/EUR) or BTC/ETH-denominated returns.
const QUOTES = list(env.DISCOVER_QUOTES, 'USDT,USDC,USD,DAI,FDUSD,TUSD,USDP');
export function okQuote(symbol) { const q = String(symbol || '').split('/')[1] || ''; return QUOTES.includes(q) || /^USD\d*$/.test(q); }

// Risk-adjusted rank: return per unit of drawdown (DD floored so a tiny-DD pump can't dominate).
export function scoreOf(s) { return (s.returnPct || 0) / Math.max(5, Math.abs(s.maxDrawdownPct || 0)); }

const STRATS = list(env.DISCOVER_STRATS, 'grid,dca,rsi,macd,bollinger,breakout,emacross,momentum,meanrev,scalp,hodl');
// Empty => every live-capable exchange in the registry (minus the geoblock skip list).
const EXCHANGES = list(env.DISCOVER_EXCHANGES, '');
// Known-unreachable from our egress (geoblocked) — skip fast instead of timing out each time.
const GEO_SKIP = list(env.DISCOVER_SKIP, 'binance,bybit,bybitid,bybiteu');
const PAIRS_PER = +(env.DISCOVER_PAIRS || 0) || Infinity;   // 0/unset => EVERY pair per exchange
const MAX_COMBOS = +(env.DISCOVER_MAX || 0) || Infinity;    // 0/unset => NO cap (exhaustive)
const TOP_KEEP = +(env.DISCOVER_KEEP || 150);
const PRUNE_AT = +(env.DISCOVER_PRUNE || 4000);            // keep memory flat however many combos
const CONCURRENCY = +(env.DISCOVER_CONCURRENCY || 6);     // per-exchange rate limiting stays on
const TF = env.DISCOVER_TF || '1h';
const LIMIT = +(env.DISCOVER_LIMIT || 720); // ~30 days hourly
const BUDGET_MS = +(env.DISCOVER_EXCHANGE_BUDGET_MS || 60000); // skip a straggler exchange after this

// Downsample a close series to ~n points for a preview sparkline (stored with each setup).
function sparkOf(closes, n = 48) {
  const a = closes.filter((x) => Number.isFinite(x));
  if (a.length <= n) return a.map((x) => +x.toPrecision(6));
  const out = []; const step = (a.length - 1) / (n - 1);
  for (let i = 0; i < n; i++) out.push(+a[Math.round(i * step)].toPrecision(6));
  return out;
}

function defaultConfig(type, symbol, price) {
  const base = { symbol, paperQuote: 10000 };
  if (type === 'grid') { const lo = +(price * 0.92).toPrecision(6), up = +(price * 1.08).toPrecision(6); return { ...base, lower: lo, upper: up, gridCount: 8, quotePerGrid: 100, mode: 'arithmetic' }; }
  if (type === 'dca') return { ...base, quoteAmount: 100, intervalSec: 6 * 3600 };
  if (type === 'signal') return { ...base, defaultQuoteAmount: 100 };
  return { ...base, budget: 1000 };
}

export async function compute(store, { now = Date.now(), log } = {}) {
  // Resolve the exchange universe: explicit env list, else ALL live-capable registry venues.
  let exIds = EXCHANGES.length ? EXCHANGES.slice() : [];
  if (!exIds.length) { for (const id of Object.keys(REGISTRY)) { if (GEO_SKIP.includes(id)) continue; if (await liveSupported(id).catch(() => false)) exIds.push(id); } }
  else exIds = exIds.filter((id) => !GEO_SKIP.includes(id));

  // Keep only a bounded top-K in memory (prune when it grows) so a million combos stays flat.
  const top = []; let combos = 0, stop = false, done = 0, skipped = 0;
  const consider = (row) => { top.push(row); if (top.length >= PRUNE_AT) { top.sort((a, b) => scoreOf(b) - scoreOf(a)); top.length = TOP_KEEP; } };
  const startedAt = Date.now();
  const writeProgress = (current) => store.put('discover', 'progress', { version: VERSION, startedAt, total: exIds.length, done, skipped, current: current || null, combos, finished: false, at: Date.now() });

  async function scanExchange(ex) {
    if (stop) return;
    if (!(await liveSupported(ex).catch(() => false))) { done++; return; }
    let pairs = []; try { pairs = await getMarkets(ex); } catch { done++; return; }
    if (EXCLUDE_LEV) pairs = pairs.filter((p) => !isLeveraged(p.symbol));
    pairs = pairs.filter((p) => okQuote(p.symbol));
    if (MIN_VOLUME > 0) pairs = pairs.filter((p) => Number.isFinite(p.volume) && p.volume >= MIN_VOLUME);
    pairs = pairs.slice(0, PAIRS_PER);
    if (!pairs.length) { done++; return; }
    let ad; try { ad = await publicAdapter(ex); } catch { done++; return; }
    const deadline = Date.now() + BUDGET_MS;
    for (const p of pairs) {
      if (stop) return;
      if (Date.now() > deadline) { skipped++; if (log) log(`discover: ${ex} time budget hit, moving on`); break; } // straggler guard
      let candles = null; try { candles = await ad.candles(p.symbol, TF, undefined, LIMIT); } catch { candles = null; }
      if (!candles || candles.length < 50) continue;
      const price = candles[candles.length - 1][4];
      const spark = sparkOf(candles.map((c) => c[4])); // 30-day price preview (shared by this pair's setups)
      for (const type of STRATS) {
        if (combos >= MAX_COMBOS) { stop = true; return; }
        combos++;
        const config = defaultConfig(type, p.symbol, price);
        try { const r = await runBacktest({ type, config, guards: {} }, candles, {}); consider({ exchange: ex, symbol: p.symbol, type, config, returnPct: r.returnPct, trades: r.trades, maxDrawdownPct: r.maxDrawdownPct, volume: p.volume, spark }); } catch { /* skip */ }
      }
    }
    done++;
    if (log) log(`discover: ${ex} done (${done}/${exIds.length}, ${combos} combos)`);
    await writeProgress(ex).catch(() => {});
  }

  // Bounded-concurrency worker pool over exchanges.
  const total = exIds.length;
  await store.put('discover', 'progress', { version: VERSION, startedAt, total, done: 0, skipped: 0, current: null, combos: 0, finished: false, at: Date.now() }).catch(() => {});
  const queue = exIds.slice();
  const workers = Array.from({ length: Math.max(1, Math.min(CONCURRENCY, queue.length)) }, async () => {
    while (queue.length && !stop) { const ex = queue.shift(); await scanExchange(ex); }
  });
  await Promise.all(workers);

  top.sort((a, b) => scoreOf(b) - scoreOf(a));
  const setups = top.slice(0, TOP_KEEP).map((s) => ({ ...s, score: +scoreOf(s).toFixed(2) }));
  const record = {
    version: VERSION, computedAt: now, candlesTf: TF, candles: LIMIT,
    universe: { exchanges: exIds, exchangeCount: exIds.length, pairsPerExchange: isFinite(PAIRS_PER) ? PAIRS_PER : 'all', strategies: STRATS, maxCombos: isFinite(MAX_COMBOS) ? MAX_COMBOS : 'all', excludeLeveraged: EXCLUDE_LEV, minVolume: MIN_VOLUME, exhaustive: !isFinite(MAX_COMBOS) && !isFinite(PAIRS_PER), scanned: combos },
    setups,
  };
  await store.put('discover', 'latest', record);
  await store.put('discover', 'progress', { version: VERSION, startedAt, total: exIds.length, done, skipped, current: null, combos, finished: true, at: Date.now() }).catch(() => {});
  if (log) log(`discover: complete — ${combos} combos across ${exIds.length} exchanges (${skipped} time-capped)`);
  return record;
}
