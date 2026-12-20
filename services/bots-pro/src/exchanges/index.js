// Exchange registry. Adding an exchange = one metadata file + one import here (per the
// spec's "an exchange can be added with one file"). The registry picks the real CCXT
// adapter when ccxt is installed and paper-only mode is off; otherwise the offline fixture.
import { CcxtAdapter, FixtureAdapter } from './base.js';
import binance from './binance.js';
import binanceus from './binanceus.js';
import coinbase from './coinbase.js';
import kraken from './kraken.js';
import okx from './okx.js';
import bybit from './bybit.js';
import kucoin from './kucoin.js';
import gate from './gate.js';
import bitget from './bitget.js';
import mexc from './mexc.js';
import cryptocom from './cryptocom.js';
import { CATALOG, toMeta } from './catalog.js';
import { CUSTOM_ADAPTERS, makeCustomAdapter } from './xeggex.js';

// Curated adapters (custom permission probes) take precedence; the catalog adds breadth.
const CURATED = [binance, binanceus, coinbase, kraken, okx, bybit, kucoin, gate, bitget, mexc, cryptocom];
export const EXCHANGES = Object.fromEntries(CURATED.map((m) => [m.id, m]));
for (const d of CATALOG) if (!EXCHANGES[d.id]) EXCHANGES[d.id] = toMeta(d);

export const LAUNCH_SET = ['binance', 'binanceus', 'coinbase', 'kraken', 'okx', 'bybit'];
export const SECOND_SET = ['kucoin', 'gate', 'bitget', 'mexc', 'cryptocom'];
export const EXCHANGE_COUNT = Object.keys(EXCHANGES).length;

// Cache the import PROMISE (not a boolean) so concurrent callers — e.g. Promise.all over the
// whole catalog — all await the same resolved module instead of racing to a null.
let _ccxtPromise = null;
function loadCcxt() {
  if (!_ccxtPromise) _ccxtPromise = import('ccxt').then((m) => m.default || m).catch(() => null);
  return _ccxtPromise;
}

export function listForCountry(country) {
  // country = ISO-3166 alpha-2 (or null). Show only exchanges available there.
  return Object.values(EXCHANGES).filter((m) => {
    if (!country) return true;
    // blocked wins over everything (incl. countries:'all').
    if (Array.isArray(m.blocked) && m.blocked.includes(country)) return false;
    if (m.countries === 'all') return true;
    if (Array.isArray(m.countries)) return m.countries.includes(country);
    return true;
  }).map((m) => ({ id: m.id, name: m.name, needsPassphrase: !!m.needsPassphrase, features: m.features || {} }));
}

// Is this exchange backed by a REAL adapter for live trading? True only when ccxt is installed
// and actually ships this venue. The long-tail catalog entries whose ccxtId ccxt doesn't carry
// (e.g. NonKYC, XeggeX, Xendris) are paper-only until a custom adapter exists — we must never
// hand a LIVE bot a simulated adapter.
export async function liveSupported(exchangeId) {
  const meta = EXCHANGES[exchangeId];
  if (!meta) return false;
  if (CUSTOM_ADAPTERS[exchangeId]) return true; // bespoke REST adapter (XeggeX family)
  if (!meta.ccxtId) return false;
  const ccxt = await loadCcxt();
  return !!(ccxt && ccxt[meta.ccxtId]);
}

export async function makeAdapter(exchangeId, creds, { paperOnly = false } = {}) {
  const meta = EXCHANGES[exchangeId];
  if (!meta) throw new Error(`unknown exchange: ${exchangeId}`);
  if (paperOnly) return new FixtureAdapter(meta, creds);
  if (CUSTOM_ADAPTERS[exchangeId]) return makeCustomAdapter(exchangeId, meta, creds);
  const ccxt = await loadCcxt();
  if (ccxt && meta.ccxtId && ccxt[meta.ccxtId]) return new CcxtAdapter(meta, creds, ccxt);
  // Live requested but no real adapter available — refuse rather than silently simulate.
  // (ccxt not installed, or this venue isn't in ccxt yet.) Paper bots never reach here.
  throw new Error(`live trading is not available for ${meta.name} yet (paper only)`);
}

export function metaFor(exchangeId) { return EXCHANGES[exchangeId] || null; }

// A credential-less adapter for PUBLIC data (markets, tickers) — used by the pair picker.
// Uses the real ccxt adapter when available (public endpoints need no key), else the fixture.
export async function publicAdapter(exchangeId) {
  const meta = EXCHANGES[exchangeId];
  if (!meta) throw new Error(`unknown exchange: ${exchangeId}`);
  if (CUSTOM_ADAPTERS[exchangeId]) return makeCustomAdapter(exchangeId, meta, {});
  const ccxt = await loadCcxt();
  if (ccxt && meta.ccxtId && ccxt[meta.ccxtId]) return new CcxtAdapter(meta, {}, ccxt);
  return new FixtureAdapter(meta, {});
}
