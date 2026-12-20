// Exchange adapter base. Two implementations behind ONE interface (see ARCHITECTURE.md):
//   CcxtAdapter   - real exchange over the optional `ccxt` dependency, rate-limited + backoff.
//   FixtureAdapter- deterministic offline data (no ccxt / BOTS_PAPER_ONLY), so the app and
//                   the whole test suite run without network or the dependency.
// Hard rule 2: validateKey() REJECTS any key with withdrawal permission. Where the exchange
// exposes key permissions we read them (source:'api'); where it doesn't, source:'declared'
// and the UI forces the user to confirm withdrawals are disabled.
import crypto from 'node:crypto';

// --- rate limiter: token-bucket with exponential backoff on 429/5xx ------------------------
export class RateLimiter {
  constructor({ ratePerSec = 8, burst = 16 } = {}) {
    this.capacity = burst; this.tokens = burst; this.refill = ratePerSec; this.last = Date.now();
  }
  async take() {
    for (;;) {
      const now = Date.now();
      this.tokens = Math.min(this.capacity, this.tokens + ((now - this.last) / 1000) * this.refill);
      this.last = now;
      if (this.tokens >= 1) { this.tokens -= 1; return; }
      await new Promise((r) => setTimeout(r, Math.ceil((1 - this.tokens) / this.refill * 1000)));
    }
  }
}

export async function withBackoff(fn, { tries = 5, base = 250 } = {}) {
  let lastErr;
  for (let i = 0; i < tries; i++) {
    try { return await fn(); }
    catch (e) {
      lastErr = e;
      const status = e && (e.httpStatus || e.status);
      const retriable = status === 429 || (status >= 500 && status < 600) || /timeout|ETIMEDOUT|ECONNRESET/i.test(String(e && e.message));
      if (!retriable || i === tries - 1) throw e;
      await new Promise((r) => setTimeout(r, base * 2 ** i + Math.floor(Math.random() * base)));
    }
  }
  throw lastErr;
}

// Normalize a permission probe result. Any sign of withdrawal/transfer => withdraw:true.
export function normalizePermissions(raw) {
  const p = { read: true, trade: false, withdraw: false, source: 'api' };
  if (!raw || typeof raw !== 'object') return { read: true, trade: true, withdraw: false, source: 'declared' };
  const flat = JSON.stringify(raw).toLowerCase();
  p.trade = /"?(enablespotandmargintrading|trade|trading|enabletrading)"?\s*:\s*true/.test(flat) || raw.trade === true;
  p.withdraw = /"?(enablewithdrawals|withdraw|transfer|enableinternaltransfer|allowwithdraw)"?\s*:\s*true/.test(flat) || raw.withdraw === true;
  return p;
}

// ------------------------------------------------------------------------------------------
export class FixtureAdapter {
  constructor(meta, creds) { this.meta = meta; this.creds = creds || {}; this._orders = new Map(); }

  // Deterministic "permissions": a key/secret containing 'withdraw' simulates a withdrawal-
  // enabled key (so the rejection path is testable); otherwise trade-only. If the exchange
  // doesn't expose permissions, report 'declared'.
  async validateKey() {
    const blob = `${this.creds.apiKey || ''}:${this.creds.secret || ''}`.toLowerCase();
    if (!this.meta.exposesPermissions) {
      return { ok: true, permissions: { read: true, trade: true, withdraw: false, source: 'declared' } };
    }
    const withdraw = blob.includes('withdraw') || blob.includes('transfer');
    const trade = !blob.includes('readonly');
    return { ok: true, permissions: { read: true, trade, withdraw, source: 'api' } };
  }

  async balance() { return { USDT: { free: 10000, used: 0, total: 10000 }, BTC: { free: 0.05, used: 0, total: 0.05 } }; }

  async markets() {
    return {
      'BTC/USDT': { base: 'BTC', quote: 'USDT', min: 0.0001, tick: 0.01, step: 0.00001, maker: 0.001, taker: 0.001 },
      'ETH/USDT': { base: 'ETH', quote: 'USDT', min: 0.001, tick: 0.01, step: 0.0001, maker: 0.001, taker: 0.001 },
      'SOL/USDT': { base: 'SOL', quote: 'USDT', min: 0.01, tick: 0.001, step: 0.001, maker: 0.001, taker: 0.001 },
    };
  }

  // Deterministic price: a smooth function of time + symbol so grids/backtests are stable.
  _price(symbol, at = Date.now()) {
    const basePx = { 'BTC/USDT': 60000, 'ETH/USDT': 3000, 'SOL/USDT': 150 }[symbol] || 100;
    const seed = parseInt(crypto.createHash('sha1').update(symbol).digest('hex').slice(0, 6), 16);
    const wobble = Math.sin((at / 3.6e6) + (seed % 100)) * 0.03; // +/-3%
    return +(basePx * (1 + wobble)).toFixed(2);
  }

  async ticker(symbol) { const p = this._price(symbol); return { bid: +(p * 0.9995).toFixed(2), ask: +(p * 1.0005).toFixed(2), last: p }; }

  // 24h quote volume per symbol (for the pair picker's volume presets). Deterministic here.
  async tickers() { return { 'BTC/USDT': 1_200_000_000, 'ETH/USDT': 640_000_000, 'SOL/USDT': 210_000_000 }; }

  async candles(symbol, tf = '1h', since = Date.now() - 100 * 3.6e6, limit = 100) {
    const out = []; const step = 3.6e6;
    for (let i = 0; i < limit; i++) {
      const t = since + i * step; const o = this._price(symbol, t); const c = this._price(symbol, t + step);
      out.push([t, o, Math.max(o, c) * 1.002, Math.min(o, c) * 0.998, c, 10 + (i % 7)]);
    }
    return out;
  }

  async placeOrder(o) {
    // Paper fill: limit orders fill when the price crosses; market orders fill immediately.
    const px = o.type === 'market' ? this._price(o.symbol) : o.price;
    const rec = { exchOrderId: `fx_${o.clientOrderId}`, status: o.type === 'market' ? 'closed' : 'open', filled: o.type === 'market' ? o.amount : 0, price: px };
    this._orders.set(rec.exchOrderId, { ...o, ...rec });
    return rec;
  }
  async cancelOrder(id) { const r = this._orders.get(id); if (r) r.status = 'canceled'; return { ok: true }; }
  async orderStatus(id) { const r = this._orders.get(id); return r ? { status: r.status, filled: r.filled, price: r.price } : { status: 'unknown', filled: 0 }; }
  async trades() { return []; }
}

// CCXT-backed adapter. Lazy-loads ccxt so the dependency stays optional.
export class CcxtAdapter {
  constructor(meta, creds, ccxt) {
    this.meta = meta; this.creds = creds || {};
    this.rl = new RateLimiter({ ratePerSec: meta.ratePerSec || 8 });
    const Klass = ccxt[meta.ccxtId];
    if (!Klass) throw new Error(`ccxt has no exchange '${meta.ccxtId}'`);
    this.ex = new Klass({
      apiKey: this.creds.apiKey, secret: this.creds.secret,
      password: this.creds.passphrase, // CCXT uses `password` for passphrase exchanges
      // SPOT ONLY (hard rule 3). fetchMarkets:['spot'] also avoids futures-only hosts (e.g.
      // fapi.binance.com) that can be geoblocked and would otherwise fail loadMarkets entirely.
      enableRateLimit: true, options: { defaultType: 'spot', fetchMarkets: ['spot'] },
    });
  }
  async _call(fn) { await this.rl.take(); return withBackoff(fn); }

  async validateKey() {
    // Try an exchange-specific permission probe; fall back to a balance read (proves the key
    // works) with declared permissions.
    try {
      const raw = await this._call(() => this.meta.probePermissions ? this.meta.probePermissions(this.ex) : null);
      if (raw != null) {
        const permissions = normalizePermissions(raw);
        return { ok: true, permissions };
      }
    } catch (e) { /* fall through to balance probe */ }
    try {
      await this._call(() => this.ex.fetchBalance());
      return { ok: true, permissions: { read: true, trade: true, withdraw: false, source: 'declared' } };
    } catch (e) { return { ok: false, error: String(e && e.message || e) }; }
  }

  async balance() { const b = await this._call(() => this.ex.fetchBalance()); const out = {}; for (const a of Object.keys(b.total || {})) if (b.total[a]) out[a] = { free: b.free[a] || 0, used: b.used[a] || 0, total: b.total[a] || 0 }; return out; }
  async markets() {
    const m = await this._call(() => this.ex.loadMarkets());
    const out = {};
    for (const sym of Object.keys(m)) { const x = m[sym]; if (x.spot === false) continue; out[sym] = { base: x.base, quote: x.quote, min: x.limits?.amount?.min ?? null, tick: x.precision?.price ?? null, step: x.precision?.amount ?? null, maker: x.maker, taker: x.taker }; }
    return out;
  }
  async ticker(symbol) { const t = await this._call(() => this.ex.fetchTicker(symbol)); return { bid: t.bid, ask: t.ask, last: t.last }; }
  // Best-effort 24h quote volume per symbol. Many exchanges support fetchTickers in one call;
  // where they don't (or it errors), return {} and the UI falls back to alphabetical order.
  async tickers() {
    if (!this.ex.has || !this.ex.has.fetchTickers) return {};
    try { const t = await this._call(() => this.ex.fetchTickers()); const out = {}; for (const s of Object.keys(t || {})) out[s] = t[s].quoteVolume ?? t[s].baseVolume ?? 0; return out; }
    catch { return {}; }
  }
  async candles(symbol, tf = '1h', since, limit = 100) { return this._call(() => this.ex.fetchOHLCV(symbol, tf, since, limit)); }
  async placeOrder(o) {
    const params = { clientOrderId: o.clientOrderId, newClientOrderId: o.clientOrderId }; // idempotency
    const r = await this._call(() => this.ex.createOrder(o.symbol, o.type, o.side, o.amount, o.type === 'limit' ? o.price : undefined, params));
    return { exchOrderId: r.id, status: r.status || 'open', filled: r.filled || 0, price: r.price };
  }
  async cancelOrder(id, symbol) { await this._call(() => this.ex.cancelOrder(id, symbol)); return { ok: true }; }
  async orderStatus(id, symbol) { const r = await this._call(() => this.ex.fetchOrder(id, symbol)); return { status: r.status, filled: r.filled || 0, price: r.average || r.price }; }
  async trades(symbol, since) { const t = await this._call(() => this.ex.fetchMyTrades(symbol, since)); return t.map((x) => ({ id: x.id, price: x.price, amount: x.amount, fee: x.fee?.cost || 0, side: x.side, at: x.timestamp })); }
}
