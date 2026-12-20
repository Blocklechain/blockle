// Bot service: create/list/update/lifecycle, all plan limits enforced server-side here
// (never trusted from the client). Bots default to paper mode; going live is a gated action.
import { randomToken, sha256, safeNow } from './crypto.js';
import { assertWithinLimit, PLANS } from './plans.js';
import { effectiveEntitlement } from './entitlement.js';
import { BOT_TYPES } from './botcore.js';
import { liveSupported } from './exchanges/index.js';

// The full catalog is REUSED from the shared DEX engine (services/bot-core).
const TYPES = BOT_TYPES;

// Quote currency a bot trades in, and the max quote it can commit (for the balance cap).
export function quoteOf(b) { const c = b.config || {}; return (c.symbol && c.symbol.split('/')[1]) || c.quote || 'USDT'; }
export function botMaxQuote(b) {
  const c = b.config || {}; const g = b.guards || {};
  let v = 0;
  if (b.type === 'grid') v = (+c.quotePerGrid || 0) * (+c.gridCount || 0);
  else if (b.type === 'dca') v = +c.quoteAmount || 0;
  else if (b.type === 'signal') v = +c.defaultQuoteAmount || 0;
  else if (c.budget != null) v = +c.budget || 0;
  if (!v && g.maxAllocation != null) v = +g.maxAllocation || 0;
  return v;
}

export class Bots {
  constructor({ store, queue, notify, now = safeNow }) { this.store = store; this.queue = queue; this.notify = notify; this.now = now; }

  _plan(uid) {
    const ent = effectiveEntitlement(this.store.get('entitlements', uid), this.now());
    return ent.plan;
  }
  _counts(uid) {
    const all = this.store.filter('bots', (b) => b.uid === uid && !b.state?.deleted);
    return {
      botCount: all.length,
      liveCount: all.filter((b) => b.mode === 'live' && b.state?.running && !b.state?.killed).length,
    };
  }

  list(uid) { return this.store.filter('bots', (b) => b.uid === uid && !b.state?.deleted).map((b) => this.view(b)); }
  get(uid, id) { const b = this.store.get('bots', id); return b && b.uid === uid ? b : null; }

  view(b) {
    const fills = this.store.filter('fills', (f) => f.botId === b.id);
    const openOrders = this.store.filter('orders', (o) => o.botId === b.id && (o.status === 'open' || o.status === 'pending')).length;
    return {
      id: b.id, type: b.type, exchange: b.exchange, symbol: b.config?.symbol || null, mode: b.mode,
      running: !!b.state?.running, paused: !!b.state?.paused, killed: !!b.state?.killed,
      config: b.config, guards: b.guards, createdAt: b.createdAt,
      stats: { fills: fills.length, openOrders, positionBase: b.state?.positionBase || 0, quoteBalance: b.state?.quoteBalance ?? null, realizedPnl: null },
    };
  }

  async create(uid, { type, exchange, connectionId, config, guards, mode }) {
    if (!TYPES.includes(type)) return { ok: false, error: 'Unknown bot type.' };
    const plan = this._plan(uid);
    const counts = this._counts(uid);
    let g = assertWithinLimit(plan, 'createBot', { botCount: counts.botCount });
    if (!g.ok) return g;
    g = assertWithinLimit(plan, 'useBotType', { type });
    if (!g.ok) return g;

    // New bots ALWAYS start in paper mode; going live is a separate gated step.
    const id = `bot_${randomToken(8)}`;
    const rec = {
      id, uid, type, exchange: exchange || null, connectionId: connectionId || null,
      config: config || {}, guards: guards || {}, mode: 'paper',
      state: { running: false, paused: false }, createdAt: this.now(),
    };
    await this.store.put('bots', id, rec);
    return { ok: true, bot: this.view(rec) };
  }

  async update(uid, id, patch) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    await this.store.update('bots', id, (x) => ({ ...x, config: patch.config ? { ...x.config, ...patch.config } : x.config, guards: patch.guards ? { ...x.guards, ...patch.guards } : x.guards }));
    return { ok: true, bot: this.view(this.store.get('bots', id)) };
  }

  async _openRun(bot) {
    const id = `run_${randomToken(6)}`;
    await this.store.put('bot_runs', id, { id, botId: bot.id, uid: bot.uid, mode: bot.mode, startedAt: this.now(), stoppedAt: null, reason: 'start' });
    await this.store.update('bots', bot.id, (x) => ({ ...x, state: { ...x.state, runId: id } }));
  }
  async _closeRun(bot, reason) {
    const runId = bot.state?.runId; if (!runId) return;
    await this.store.update('bot_runs', runId, (r) => (r ? { ...r, stoppedAt: this.now(), reason } : r));
  }

  async start(uid, id) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    await this.store.update('bots', id, (x) => ({ ...x, state: { ...x.state, running: true, paused: false, killed: false } }));
    if (!b.state?.runId || this.store.get('bot_runs', b.state.runId)?.stoppedAt) await this._openRun(this.store.get('bots', id));
    await this.notify.send(uid, 'bot_started', { botId: id, mode: b.mode });
    return { ok: true };
  }
  async pause(uid, id) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    await this.store.update('bots', id, (x) => ({ ...x, state: { ...x.state, paused: true } }));
    await this._closeRun(b, 'pause');
    await this.notify.send(uid, 'bot_paused', { botId: id });
    return { ok: true };
  }

  // Switch a paper bot to live. Gated: plan allows live, under live cap, a trade-only
  // connection exists, and entitlement currently permits opening new positions.
  async goLive(uid, id, { connectionId }) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    const plan = this._plan(uid);
    const counts = this._counts(uid);
    const g = assertWithinLimit(plan, 'goLive', { liveCount: counts.liveCount });
    if (!g.ok) return g;
    const cid = connectionId || b.connectionId;
    const conn = cid ? this.store.get('exchange_connections', cid) : null;
    if (!conn || conn.uid !== uid) return { ok: false, error: 'Connect a trade-only exchange key first.' };
    if (conn.permissions?.withdraw) return { ok: false, error: 'That connection has withdrawal permission; it cannot be used.' };
    if (!(await liveSupported(conn.exchange))) return { ok: false, error: `Live trading isn't available for ${conn.exchange} yet (paper only).` };
    const ent = effectiveEntitlement(this.store.get('entitlements', uid), this.now());
    if (!ent.canOpenNew) return { ok: false, error: 'Your subscription is not active.' };

    // Balance cap: never let bots on this key commit more quote than the account holds. Uses
    // the balance snapshot taken when the key was connected, net of other live bots' commitments.
    const quote = quoteOf(b);
    const bal = conn.balances && conn.balances[quote];
    const free = bal ? (bal.free ?? bal.total ?? 0) : null;
    if (free != null) {
      const others = this.store.filter('bots', (x) => x.uid === uid && x.connectionId === cid && x.mode === 'live'
        && !x.state?.deleted && x.id !== id && quoteOf(x) === quote).reduce((s, x) => s + botMaxQuote(x), 0);
      const avail = Math.max(0, free - others);
      const need = botMaxQuote(b);
      if (need > 0 && need > avail) {
        return { ok: false, error: `This bot would commit ${need} ${quote}, but only ${avail.toFixed(2)} ${quote} is available on ${conn.exchange} (key balance ${free} ${quote}${others ? `, ${others} already committed to other live bots` : ''}). Lower the amount or free up balance.` };
      }
      // Cap the runtime allocation guard to what's available, so the engine enforces it too.
      const cap = Math.min((b.guards?.maxAllocation ?? Infinity), avail || need || 0);
      if (isFinite(cap) && cap > 0) await this.store.update('bots', id, (x) => ({ ...x, guards: { ...(x.guards || {}), maxAllocation: cap } }));
    }

    await this.store.update('bots', id, (x) => ({ ...x, mode: 'live', connectionId: cid, exchange: conn.exchange, state: { ...x.state, running: true, paused: false } }));
    await this.notify.send(uid, 'bot_started', { botId: id, mode: 'live' });
    return { ok: true, bot: this.view(this.store.get('bots', id)) };
  }

  // One-tap kill: enqueue a durable cancel-all+pause job (worker executes) and mark intent.
  async kill(uid, id) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    await this.store.update('bots', id, (x) => ({ ...x, state: { ...x.state, paused: true, killRequested: true } }));
    await this._closeRun(b, 'kill');
    await this.queue.enqueue('kill_bot', { botId: id }, { dedupeKey: `kill:${id}` });
    await this.notify.send(uid, 'bot_stopped', { botId: id });
    return { ok: true };
  }
  async killAll(uid) { await this.queue.enqueue('kill_user', { uid }, { dedupeKey: `killuser:${uid}` }); return { ok: true }; }

  // Clone a bot's config into a new paper bot (1-click duplicate / paper→live staging).
  async clone(uid, id) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    return this.create(uid, { type: b.type, exchange: b.exchange, config: { ...b.config }, guards: { ...b.guards } });
  }

  // Reusable bot templates (save a configured bot; spin new bots from it).
  listTemplates(uid) { return this.store.filter('bot_templates', (t) => t.uid === uid).sort((a, b) => b.createdAt - a.createdAt); }
  async saveTemplate(uid, { name, type, exchange, config, guards }) {
    if (!TYPES.includes(type)) return { ok: false, error: 'Unknown bot type.' };
    const id = `tpl_${randomToken(8)}`;
    const rec = { id, uid, name: String(name || `${type} template`).slice(0, 60), type, exchange: exchange || null, config: config || {}, guards: guards || {}, createdAt: this.now() };
    await this.store.put('bot_templates', id, rec);
    return { ok: true, template: rec };
  }
  async deleteTemplate(uid, id) { const t = this.store.get('bot_templates', id); if (!t || t.uid !== uid) return { ok: false, error: 'Not found.' }; await this.store.del('bot_templates', id); return { ok: true }; }
  async createFromTemplate(uid, id) {
    const t = this.store.get('bot_templates', id); if (!t || t.uid !== uid) return { ok: false, error: 'Not found.' };
    return this.create(uid, { type: t.type, exchange: t.exchange, config: { ...t.config }, guards: { ...t.guards } });
  }

  // Delete = cancel the bot's open orders, then remove it from the user's list. We SOFT-delete
  // (state.deleted) and enqueue the durable cancel job so the worker — the only place that can
  // decrypt keys — cancels any live orders before the record is gone. list()/counts/stats all
  // exclude deleted bots, so it disappears immediately and frees the plan's bot budget.
  async delete(uid, id) {
    const b = this.get(uid, id); if (!b) return { ok: false, error: 'Not found.' };
    await this._closeRun(b, 'delete');
    await this.store.update('bots', id, (x) => ({ ...x, state: { ...x.state, paused: true, killed: true, killRequested: true, deleted: true, deletedAt: this.now() } }));
    await this.queue.enqueue('kill_bot', { botId: id }, { dedupeKey: `kill:${id}` });
    await this.notify.send(uid, 'bot_stopped', { botId: id });
    return { ok: true };
  }

  // TradingView webhook intake for a signal bot. Authenticated by a per-bot secret token.
  webhookSecret(botId, sessionSecret) { return sha256(`${botId}|${sessionSecret}|tvwebhook`).slice(0, 32); }

  async ingestSignal(botId, token, sessionSecret, payload) {
    const b = this.store.get('bots', botId);
    if (!b || b.type !== 'signal') return { ok: false, status: 404, error: 'not found' };
    if (token !== this.webhookSecret(botId, sessionSecret)) return { ok: false, status: 403, error: 'bad token' };
    const plan = this._plan(b.uid);
    if (!PLANS[plan].webhooks) return { ok: false, status: 402, error: 'Pro feature' };
    const sig = { id: `sig_${randomToken(6)}`, action: String(payload.action || '').toLowerCase(), amount: +payload.amount || 0, price: payload.price ? +payload.price : undefined, type: payload.type, at: this.now() };
    await this.store.update('bots', botId, (x) => ({ ...x, state: { ...x.state, pendingSignals: [...(x.state?.pendingSignals || []), sig].slice(-200) } }));
    return { ok: true, status: 200, id: sig.id };
  }
}
