// Custom adapter for the XeggeX family (XeggeX + NonKYC share one REST API, api v2). ccxt does
// not ship these, so this implements the same adapter interface the engine uses. Spot only.
//
// SAFETY: private calls use HTTP Basic auth (API key:secret). validateKey() does a real balance
// read, so a bad key / wrong endpoint fails at connect time and the venue can't go live — it
// never silently simulates. Order placement follows the documented /createorder shape; because
// live order flow can't be exercised here, the venue is marked BETA and should be confirmed with
// one tiny order before serious use. Read-only methods power the pair picker and balance cap.
import { RateLimiter, withBackoff } from './base.js';

export class XeggexAdapter {
  constructor(meta, creds, { base } = {}) {
    this.meta = meta; this.creds = creds || {};
    this.base = base || meta.apiBase || 'https://api.xeggex.com/api/v2';
    this.rl = new RateLimiter({ ratePerSec: meta.ratePerSec || 6 });
  }
  _auth() {
    if (!this.creds.apiKey || !this.creds.secret) return {};
    return { Authorization: 'Basic ' + Buffer.from(`${this.creds.apiKey}:${this.creds.secret}`).toString('base64') };
  }
  async _get(path, { auth = false } = {}) {
    await this.rl.take();
    return withBackoff(async () => {
      const r = await fetch(this.base + path, { headers: { Accept: 'application/json', ...(auth ? this._auth() : {}) } });
      if (!r.ok) { const e = new Error(`xeggex GET ${path} ${r.status}`); e.httpStatus = r.status; throw e; }
      return r.json();
    });
  }
  async _post(path, body) {
    await this.rl.take();
    return withBackoff(async () => {
      const r = await fetch(this.base + path, { method: 'POST', headers: { 'Content-Type': 'application/json', Accept: 'application/json', ...this._auth() }, body: JSON.stringify(body) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) { const e = new Error(`xeggex POST ${path} ${r.status} ${j && j.error || ''}`); e.httpStatus = r.status; e.detail = j; throw e; }
      return j;
    });
  }

  async validateKey() {
    try {
      await this._get('/balances', { auth: true });
      // Scopes aren't queryable → declared (UI forces the no-withdrawal confirmation).
      return { ok: true, permissions: { read: true, trade: true, withdraw: false, source: 'declared' } };
    } catch (e) { return { ok: false, error: String(e && e.message || e) }; }
  }

  async balance() {
    const rows = await this._get('/balances', { auth: true }).catch(() => []);
    const arr = Array.isArray(rows) ? rows : (rows && rows.balances) || [];
    const out = {};
    for (const b of arr) {
      const asset = b.asset || b.currency || b.ticker || b.name;
      const free = +(b.available ?? b.free ?? 0); const used = +(b.held ?? b.pending ?? b.locked ?? 0);
      if (!asset) continue; const total = free + used; if (total) out[asset] = { free, used, total };
    }
    return out;
  }

  _mkMarket(m) {
    const symbol = m.symbol || (m.primaryAsset && m.secondaryAsset ? `${m.primaryAsset}/${m.secondaryAsset}` : null);
    if (!symbol || !symbol.includes('/')) return null;
    const [base, quote] = symbol.split('/');
    return [symbol, { base, quote, min: +m.minOrderSize || null, maker: m.feeMaker != null ? +m.feeMaker : undefined, taker: m.feeTaker != null ? +m.feeTaker : undefined, last: m.lastPrice != null ? +m.lastPrice : undefined, volume: m.volume != null ? +m.volume : (m.volumeSecondary != null ? +m.volumeSecondary : undefined) }];
  }
  async markets() {
    const list = await this._get('/market/getlist').catch(() => []);
    const out = {};
    for (const m of (Array.isArray(list) ? list : [])) { const kv = this._mkMarket(m); if (kv) out[kv[0]] = kv[1]; }
    return out;
  }
  async tickers() {
    const list = await this._get('/market/getlist').catch(() => []);
    const out = {};
    for (const m of (Array.isArray(list) ? list : [])) { const kv = this._mkMarket(m); if (kv && kv[1].volume != null) out[kv[0]] = kv[1].volume; }
    return out;
  }
  async ticker(symbol) {
    const m = await this._get(`/market/getbysymbol/${encodeURIComponent(symbol)}`).catch(() => null);
    if (!m) throw new Error('xeggex ticker unavailable');
    const last = +(m.lastPrice ?? m.last ?? 0);
    return { bid: +(m.bestBid ?? m.bidPrice ?? last * 0.999), ask: +(m.bestAsk ?? m.askPrice ?? last * 1.001), last };
  }
  async candles(symbol, tf = '1h', since, limit = 200) {
    // Best-effort; if unsupported, return [] and callers fall back.
    const res = { '1m': 1, '5m': 5, '15m': 15, '1h': 60, '4h': 240, '1d': 1440 }[tf] || 60;
    try {
      const j = await this._get(`/market/candles?symbol=${encodeURIComponent(symbol)}&resolution=${res}&countBack=${limit}`);
      const rows = Array.isArray(j) ? j : (j && j.bars) || [];
      return rows.map((r) => Array.isArray(r) ? r : [r.time ?? r.t, +r.open ?? +r.o, +r.high ?? +r.h, +r.low ?? +r.l, +r.close ?? +r.c, +r.volume ?? +r.v ?? 0]);
    } catch { return []; }
  }

  _mapStatus(s) { const x = String(s || '').toLowerCase(); if (x.includes('fill') && !x.includes('partial')) return 'closed'; if (x.includes('cancel')) return 'canceled'; if (x.includes('reject')) return 'rejected'; return 'open'; }
  async placeOrder(o) {
    const body = { userProvidedId: o.clientOrderId, symbol: o.symbol, side: o.side, type: o.type, quantity: String(o.amount), strictValidate: true };
    if (o.type === 'limit') body.price = String(o.price);
    const r = await this._post('/createorder', body);
    return { exchOrderId: r.id || r.orderId, status: this._mapStatus(r.status), filled: +(r.executedQuantity ?? r.filledQuantity ?? 0), price: r.price != null ? +r.price : o.price };
  }
  async cancelOrder(id) { await this._post('/cancelorder', { id }); return { ok: true }; }
  async orderStatus(id) { const r = await this._get(`/getorder/${encodeURIComponent(id)}`, { auth: true }); return { status: this._mapStatus(r.status), filled: +(r.executedQuantity ?? 0), price: r.price != null ? +r.price : null }; }
  async trades() { return []; }
}

// Registry of custom (non-ccxt) adapters, keyed by our exchange id.
export const CUSTOM_ADAPTERS = {
  xeggex: { base: 'https://api.xeggex.com/api/v2' },
  nonkyc: { base: 'https://api.nonkyc.io/api/v2' },
};
export function makeCustomAdapter(id, meta, creds) {
  const cfg = CUSTOM_ADAPTERS[id]; if (!cfg) return null;
  return new XeggexAdapter(meta, creds, cfg);
}
