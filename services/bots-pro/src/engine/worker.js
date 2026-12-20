// The trading worker — a SEPARATE process from the web API. It:
//   - steps every running bot on an interval (paper + live),
//   - reconciles live bots on startup and on a schedule,
//   - drains the durable job queue (e.g. kill/cancel-all),
//   - tracks per-connection auth failures and pauses + notifies on repeated failures,
//   - keeps running if the account service is unreachable (only new logins are affected).
// It is the ONLY place exchange secrets are decrypted (via Connections.adapterFor).
import { Store } from '../store.js';
import { config, resolveSecrets } from '../config.js';
import { Connections } from '../connections.js';
import { Notify } from '../notify.js';
import { Queue } from './queue.js';
import { stepBot, killBot, cancelAll } from './engine.js';
import { reconcileBot } from './reconcile.js';
import { makeAdapter } from '../exchanges/index.js';
import { compute as computeDiscover, VERSION as DISCOVER_VERSION } from '../discover.js';
import { Bots } from '../bots.js';
import { effectiveEntitlement } from '../entitlement.js';

export class Worker {
  constructor({ store, config: cfg, notify, connections, queue, now = () => Date.now() }) {
    this.store = store; this.config = cfg; this.notify = notify;
    this.connections = connections; this.queue = queue; this.now = now;
    this.authFailures = new Map(); // connectionId -> count
    this.metrics = { steps: 0, orders: 0, errors: 0, drift: 0, lastLatencyMs: 0 };
    this._timers = [];
  }

  async adapterForBot(bot) {
    if (bot.mode === 'paper') return makeAdapter(bot.exchange || 'binance', {}, { paperOnly: true });
    if (!bot.connectionId) return makeAdapter(bot.exchange || 'binance', {}, { paperOnly: true });
    return this.connections.adapterFor(bot.connectionId, { paperOnly: this.config.paperOnly });
  }

  async stepAll() {
    const bots = this.store.filter('bots', (b) => b.state && b.state.running && !b.state.paused && !b.state.killed);
    for (const bot of bots) {
      // Grace-expiry enforcement: a live bot whose entitlement grace has ended gets its open
      // orders cancelled and is paused (never sells holdings).
      if (bot.mode === 'live') {
        const ent = effectiveEntitlement(this.store.get('entitlements', bot.uid), this.now());
        if (ent.plan === 'free' && !ent.canOpenNew && (ent.status === 'lapsed' || ent.status === 'cancelled')) {
          const adapter = await this.adapterForBot(bot);
          await cancelAll(this.store, adapter, bot);
          await this.store.update('bots', bot.id, (b) => ({ ...b, state: { ...b.state, paused: true, pausedReason: 'subscription_lapsed' } }));
          await this.notify.send(bot.uid, 'bot_paused', { botId: bot.id });
          continue;
        }
      }
      let adapter;
      try { adapter = await this.adapterForBot(bot); }
      catch (e) {
        // No usable adapter (e.g. live venue without a real adapter). Pause this bot only.
        this.metrics.errors++;
        await this.store.update('bots', bot.id, (b) => ({ ...b, state: { ...b.state, paused: true, pausedReason: 'exchange_unsupported' } }));
        await this.notify.send(bot.uid, 'bot_paused', { botId: bot.id }).catch(() => {});
        continue;
      }
      const t0 = this.now();
      const r = await stepBot(bot, { store: this.store, adapter, config: this.config, notify: this.notify, now: this.now });
      this.metrics.steps++; this.metrics.lastLatencyMs = this.now() - t0;
      if (r && r.placed) this.metrics.orders += r.placed.length;
      if (r && r.error) {
        this.metrics.errors++;
        if (r.error === 'auth_failure' && bot.connectionId) await this._onAuthFailure(bot);
      } else if (bot.connectionId) { this.authFailures.set(bot.connectionId, 0); }
    }
  }

  async _onAuthFailure(bot) {
    const n = (this.authFailures.get(bot.connectionId) || 0) + 1;
    this.authFailures.set(bot.connectionId, n);
    if (n >= 3) {
      // pause every bot on this connection + mark the connection failing + notify.
      const peers = this.store.filter('bots', (b) => b.connectionId === bot.connectionId);
      for (const b of peers) await this.store.update('bots', b.id, (x) => ({ ...x, state: { ...x.state, paused: true, pausedReason: 'exchange_auth' } }));
      await this.store.update('exchange_connections', bot.connectionId, (c) => (c ? { ...c, status: 'failing' } : c));
      const conn = this.store.get('exchange_connections', bot.connectionId);
      await this.notify.send(bot.uid, 'key_failing', { exchange: conn ? conn.exchange : bot.exchange });
    }
  }

  async reconcileAll() {
    const bots = this.store.filter('bots', (b) => b.mode === 'live' && b.state && b.state.running);
    for (const bot of bots) {
      let adapter;
      try { adapter = await this.adapterForBot(bot); } catch { continue; }
      const { drift } = await reconcileBot(bot, { store: this.store, adapter, now: this.now });
      this.metrics.drift += drift;
    }
  }

  async drainQueue() {
    for (const job of this.queue.pending()) {
      await this.queue.claim(job.id);
      try {
        if (job.type === 'kill_bot') { const bot = this.store.get('bots', job.payload.botId); if (bot) await killBot(this.store, await this.adapterForBot(bot), bot); }
        else if (job.type === 'kill_user') { for (const b of this.store.filter('bots', (b) => b.uid === job.payload.uid)) await killBot(this.store, await this.adapterForBot(b), b); }
        else if (job.type === 'kill_exchange') { for (const b of this.store.filter('bots', (b) => b.exchange === job.payload.exchange)) await killBot(this.store, await this.adapterForBot(b), b); }
        await this.queue.done(job.id);
      } catch (e) { await this.queue.fail(job.id, e); }
    }
  }

  // "Most profitable (30d)" discovery — recompute at most once/day (checked hourly + at start).
  async maybeDiscover() {
    if (this._discovering) return;
    const last = this.store.get('discover', 'latest');
    if (last && last.version === DISCOVER_VERSION && Number.isFinite(last.computedAt) && (this.now() - last.computedAt) < 23 * 3600 * 1000) return;
    this._discovering = true;
    try { await computeDiscover(this.store, { now: this.now(), log: (m) => console.log(m) }); await this._autoDeploy().catch(() => {}); } catch { /* best effort */ }
    finally { this._discovering = false; }
  }

  // Auto-deploy the daily leaderboard for opted-in Pro users (tops up to their N, no dupes).
  async _autoDeploy() {
    const { isLeveraged, okQuote, scoreOf, MIN_VOLUME } = await import('../discover.js');
    const d = this.store.get('discover', 'latest'); if (!d || !d.setups) return;
    const picks = d.setups.filter((s) => !isLeveraged(s.symbol) && okQuote(s.symbol) && (s.volume == null || s.volume >= MIN_VOLUME)).sort((a, b) => scoreOf(b) - scoreOf(a));
    if (!picks.length) return;
    const bots = new Bots({ store: this.store, queue: this.queue, notify: this.notify, now: this.now });
    for (const pref of this.store.filter('autodeploy_prefs', (p) => p.enabled)) {
      if (effectiveEntitlement(this.store.get('entitlements', pref.uid), this.now()).plan !== 'pro') continue;
      const have = new Set(this.store.filter('bots', (b) => b.uid === pref.uid && !b.state?.deleted && b.state?.autoDeployed).map((b) => `${b.type}|${b.exchange}|${b.config?.symbol}`));
      let made = 0;
      for (const s of picks.slice(0, pref.n || 5)) {
        if (have.has(`${s.type}|${s.exchange}|${s.symbol}`)) continue;
        const r = await bots.create(pref.uid, { type: s.type, exchange: s.exchange, config: { ...s.config }, guards: {} });
        if (!r.ok) break; // plan cap reached
        await this.store.update('bots', r.bot.id, (x) => ({ ...x, state: { ...x.state, autoDeployed: true } }));
        made++;
      }
      if (made) await this.notify.send(pref.uid, 'bot_started', { botId: `${made} auto-deployed`, mode: 'paper' }).catch(() => {});
    }
  }

  start() {
    this.reconcileAll().catch(() => {});
    this.maybeDiscover().catch(() => {});
    this._timers.push(setInterval(() => this.drainQueue().catch(() => {}), 2000));
    this._timers.push(setInterval(() => this.stepAll().catch((e) => { this.metrics.errors++; }), this.config.botStepMs));
    this._timers.push(setInterval(() => this.reconcileAll().catch(() => {}), this.config.reconcileMs));
    this._timers.push(setInterval(() => this.maybeDiscover().catch(() => {}), 60 * 60 * 1000));
    return this;
  }
  stop() { for (const t of this._timers) clearInterval(t); this._timers = []; }
}

// Entry point when run as a process.
if (import.meta.url === `file://${process.argv[1]}`) {
  const cfg = resolveSecrets(config);
  const store = new Store(cfg.dataDir);
  const notify = new Notify({ store, config: cfg });
  const connections = new Connections({ store, config: cfg });
  const queue = new Queue(store);
  const w = new Worker({ store, config: cfg, notify, connections, queue }).start();
  // eslint-disable-next-line no-console
  console.log(`[bots-pro-worker] started; stepMs=${cfg.botStepMs} paperOnly=${cfg.paperOnly}`);
  process.on('SIGTERM', () => { w.stop(); process.exit(0); });
}
