// Bots Pro web API + site. Standalone HTTP server (Node built-in). Shares only the Blockle
// account auth interface (AccountClient). Builds the whole app object so tests can import
// buildApp() and drive routes without binding a port.
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { config as defaultConfig, resolveSecrets, offerablePlanIds } from './config.js';
import { Store } from './store.js';
import { Sessions } from './sessions.js';
import { AccountClient, BLOCKLE_SESSION_COOKIE } from './account.js';
import { DubClient } from './dub.js';
import { Partners } from './partners.js';
import { PayPal } from './paypal.js';
import { Billing } from './billing.js';
import { Connections } from './connections.js';
import { Bots } from './bots.js';
import { Notify } from './notify.js';
import { Queue } from './engine/queue.js';
import { runBacktest } from './engine/backtest.js';
import { effectiveEntitlement, entitlementView, signEntitlement } from './entitlement.js';
import { computeStats } from './stats.js';
import { PLANS, PAID_PLANS, planHas } from './plans.js';
import { BOT_LABELS, PARAM_HELP } from './botcore.js';
import { listForCountry, makeAdapter, liveSupported, metaFor } from './exchanges/index.js';
import { getMarkets, quoteCurrencies, filterPairs, FALLBACK_PAIRS } from './markets.js';
import { renderPage, ogImage } from './pages.js';
import { AFFILIATE_LISTING } from './listing.js';
import {
  securityHeaders, readJson, readRaw, json, html, redirect, setCookie, clearCookie,
  parseCookies, parseCookieValues, firstPartyOrigin, sameOrigin,
} from './http.js';
import { randomToken, sha256, timingSafeEqualStr, safeNow } from './crypto.js';

const BP_SESSION = 'bp_sess';
const REF_COOKIE = 'bp_ref';     // affiliate/ref intent (also Dub sets dub_id on .blockle.org)
const DUB_COOKIE = 'dub_id';
const INTENT_COOKIE = 'bp_intent';

export function buildApp(overrides = {}) {
  const config = resolveSecrets({ ...defaultConfig, ...(overrides.config || {}) });
  const store = overrides.store || new Store(config.dataDir);
  const now = overrides.now || safeNow;
  const sessions = new Sessions(store, config, now);
  const account = overrides.account || new AccountClient(config, overrides.fetchImpl);
  const dub = overrides.dub || new DubClient(config, overrides.fetchImpl);
  const partners = overrides.partners || new Partners(store, dub, now);
  const paypal = overrides.paypal || new PayPal(config, overrides.fetchImpl);
  const notify = overrides.notify || new Notify({ store, config, now });
  const queue = overrides.queue || new Queue(store, now);
  const connections = overrides.connections || new Connections({ store, config, now });
  const billing = overrides.billing || new Billing({ store, paypal, partners, notify, config, now });
  const bots = overrides.bots || new Bots({ store, queue, notify, now });

  const isAdmin = (uid) => config.adminAccountIds.includes(uid);

  // ---- identity ---------------------------------------------------------------------------
  function blkCookie(req) { const vals = parseCookieValues(req, BLOCKLE_SESSION_COOKIE); return vals[0] || null; }

  async function bpSession(req) {
    const id = (parseCookieValues(req, BP_SESSION))[0];
    if (!id) return null;
    const sess = await sessions.get(id);
    return sess ? { id, ...sess } : null;
  }

  // Resolve (and lazily revalidate) the current user. Bootstraps a Bots Pro session from the
  // shared Blockle cookie if present (acceptance #2: already-signed-in users need no creds).
  async function currentUser(req, res, { bootstrap = false } = {}) {
    let sess = await bpSession(req);
    if (sess) {
      // periodic revalidation against the account service (propagates remote sign-out)
      if (now() - (sess.revalidatedAt || 0) > config.ssoRevalidateMs) {
        const who = await account.whoamiFromCookie(blkCookie(req));
        if (!who.ok && who.reason === 'unauthenticated') { await sessions.destroy(sess.id); if (res) clearCookie(res, BP_SESSION, { secure: config.cookieSecure }); return null; }
        if (who.ok) await sessions.markRevalidated(sess.id);
        // 'unreachable' => keep the session (login being down must not sign users out)
      }
      const u = store.get('users', sess.uid);
      return u ? { sess, user: u } : null;
    }
    if (!bootstrap || !res) return null;
    const who = await account.whoamiFromCookie(blkCookie(req));
    if (!who.ok) return null;
    const user = await upsertUser(who.user, req, res);
    const created = await sessions.create(user.id, { ip: reqIp(req), ua: req.headers['user-agent'] });
    setCookie(res, BP_SESSION, created.id, { maxAgeMs: config.sessionIdleMs, secure: config.cookieSecure, sameSite: 'Lax' });
    return { sess: { id: created.id, uid: user.id, csrf: created.csrf }, user };
  }

  async function upsertUser(blkUser, req, res) {
    const existing = store.get('users', blkUser.id);
    const refCode = existing?.refCode || (parseCookieValues(req, REF_COOKIE)[0] || null);
    const dubClickId = parseCookieValues(req, DUB_COOKIE)[0] || null;
    const rec = {
      id: blkUser.id, email: blkUser.email, username: blkUser.username,
      role: isAdmin(blkUser.id) ? 'admin' : 'user',
      plan: existing?.plan || 'free', refCode, createdAt: existing?.createdAt || now(),
      payoutEmail: existing?.payoutEmail || null, flags: existing?.flags || [],
    };
    await store.put('users', blkUser.id, rec);
    // Fire the Dub signup lead exactly once (idempotent in Partners).
    if (!existing) await partners.onSignup({ uid: rec.id, dubClickId, email: rec.email });
    return rec;
  }

  function reqIp(req) { return (req.headers['x-forwarded-for'] || '').split(',')[0].trim() || req.socket?.remoteAddress || null; }

  // ---- route table ------------------------------------------------------------------------
  const routes = [];
  const on = (method, re, handler) => routes.push({ method, re, handler });

  // CSRF + rate limit gate for mutations.
  const rl = new Map();
  function rateOk(req) {
    const ip = reqIp(req) || 'x'; const t = now();
    const rec = rl.get(ip) || { c: 0, reset: t + config.rateWindowMs };
    if (t > rec.reset) { rec.c = 0; rec.reset = t + config.rateWindowMs; }
    rec.c++; rl.set(ip, rec);
    return rec.c <= config.maxReqPerWindow;
  }
  function csrfOk(req, sess) {
    if (!sameOrigin(req, config)) return false;
    return !!sess && timingSafeEqualStr(sess.csrf, req.headers['x-csrf-token'] || '');
  }

  function authed(fn, { admin = false } = {}) {
    return async (req, res, ctx) => {
      const cu = await currentUser(req, res);
      if (!cu) return json(res, 401, { error: 'auth' });
      if (req.method !== 'GET' && !csrfOk(req, cu.sess)) return json(res, 403, { error: 'csrf' });
      if (admin && cu.user.role !== 'admin') return json(res, 404, { error: 'not found' });
      return fn(req, res, { ...ctx, u: cu.user, sess: cu.sess });
    };
  }

  // Step-up: sensitive actions re-check the live Blockle session AND require 2FA on the account.
  async function requireStepUp(req, res) {
    const r = await account.stepUp(blkCookie(req));
    if (!r.ok) { json(res, r.needs2fa ? 403 : 401, { error: r.reason || 'stepup', needs2fa: !!r.needs2fa, enable2faUrl: `${config.accountOrigin}/account` }); return null; }
    return r.user;
  }

  // ===== SSO ================================================================================
  on('GET', /^\/auth\/start$/, async (req, res, { url }) => {
    const ref = url.searchParams.get('ref') || url.searchParams.get('via');
    const plan = url.searchParams.get('plan');
    if (ref) setCookie(res, REF_COOKIE, ref, { maxAgeMs: 60 * 24 * 3600e3, secure: config.cookieSecure, httpOnly: false, domain: '.' + config.firstPartyApex });
    if (plan) setCookie(res, INTENT_COOKIE, plan, { maxAgeMs: 3600e3, secure: config.cookieSecure });
    const callback = `${config.publicOrigin}/auth/callback`;
    const create = url.searchParams.get('create') === '1';
    redirect(res, create ? account.registerRedirect(callback) : account.loginRedirect(callback));
  });

  on('GET', /^\/auth\/callback$/, async (req, res) => {
    const who = await account.whoamiFromCookie(blkCookie(req));
    if (!who.ok) return redirect(res, '/auth/start'); // not signed in yet; retry
    const user = await upsertUser(who.user, req, res);
    const created = await sessions.create(user.id, { ip: reqIp(req), ua: req.headers['user-agent'] });
    setCookie(res, BP_SESSION, created.id, { maxAgeMs: config.sessionIdleMs, secure: config.cookieSecure, sameSite: 'Lax' });
    const intent = parseCookieValues(req, INTENT_COOKIE)[0];
    clearCookie(res, INTENT_COOKIE, { secure: config.cookieSecure });
    redirect(res, intent && PAID_PLANS.includes(intent) ? `/app/billing?plan=${intent}` : '/app');
  });

  on('POST', /^\/auth\/signout$/, async (req, res) => {
    const sess = await bpSession(req);
    if (sess) await sessions.destroy(sess.id);
    clearCookie(res, BP_SESSION, { secure: config.cookieSecure });
    return json(res, 200, { ok: true });
  });

  on('GET', /^\/auth\/me$/, async (req, res) => {
    const cu = await currentUser(req, res, { bootstrap: true });
    if (!cu) return json(res, 200, { authenticated: false, loginUrl: '/auth/start' });
    const ent = effectiveEntitlement(store.get('entitlements', cu.user.id), now());
    return json(res, 200, {
      authenticated: true, csrf: cu.sess.csrf,
      user: { id: cu.user.id, email: cu.user.email, username: cu.user.username, role: cu.user.role },
      entitlement: ent, plans: PLANS, botLabels: BOT_LABELS, paramHelp: PARAM_HELP,
      supportUrl: config.supportUrl,
      affiliatePortalUrl: config.goaffproPortalUrl,
      coupon: { code: config.affiliateCouponCode, percent: config.affiliateCouponPercent },
    });
  });

  // ===== Dub click capture (also handled client-side by @dub/analytics) ====================
  on('GET', /^\/r\/track$/, async (req, res, { url }) => {
    const via = url.searchParams.get('via');
    if (via) setCookie(res, REF_COOKIE, via, { maxAgeMs: 60 * 24 * 3600e3, secure: config.cookieSecure, httpOnly: false, domain: '.' + config.firstPartyApex });
    return json(res, 200, { ok: true });
  });

  // Infer the viewer's country from an explicit param, else an edge/CDN header (Cloudflare
  // cf-ipcountry or a proxy x-country). Null => show all.
  function reqCountry(req, url) {
    const q = url && url.searchParams.get('country');
    const h = req.headers['cf-ipcountry'] || req.headers['x-country'] || '';
    const c = (q || h || '').toUpperCase().trim();
    return /^[A-Z]{2}$/.test(c) ? c : null;
  }

  // ===== SEO: robots, sitemap, OG image ====================================================
  on('GET', /^\/robots\.txt$/, async (req, res) => {
    const body = `User-agent: *\nAllow: /\nDisallow: /app\nDisallow: /admin\nDisallow: /auth\nDisallow: /bots/api\nDisallow: /affiliates/app\n\nSitemap: ${config.publicOrigin}/sitemap.xml\n`;
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'public, max-age=86400' }); res.end(body);
  });
  on('GET', /^\/sitemap\.xml$/, async (req, res) => {
    const o = config.publicOrigin;
    const urls = ['/', '/pricing', '/exchanges', '/affiliates', '/legal/terms', '/legal/risk', '/legal/refund', '/legal/privacy', '/legal/affiliate'];
    const lm = new Date(now()).toISOString().slice(0, 10);
    const body = `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.map((u) => `  <url><loc>${o}${u}</loc><lastmod>${lm}</lastmod><changefreq>${u === '/' ? 'daily' : 'weekly'}</changefreq><priority>${u === '/' ? '1.0' : '0.7'}</priority></url>`).join('\n')}\n</urlset>\n`;
    res.writeHead(200, { 'Content-Type': 'application/xml; charset=utf-8', 'Cache-Control': 'public, max-age=86400' }); res.end(body);
  });
  on('GET', /^\/og\.svg$/, async (req, res) => {
    res.writeHead(200, { 'Content-Type': 'image/svg+xml; charset=utf-8', 'Cache-Control': 'public, max-age=86400' }); res.end(ogImage());
  });
  // Machine-readable affiliate-directory listing (AffyList / FindAffiliates / agents).
  on('GET', /^\/(affiliates\.json|\.well-known\/affiliate\.json)$/, async (req, res) => {
    return json(res, 200, AFFILIATE_LISTING, { 'Cache-Control': 'public, max-age=3600', 'Access-Control-Allow-Origin': '*' });
  });

  // ===== health (for nginx/systemd/monitoring; proves independence) ========================
  on('GET', /^\/healthz$/, async (req, res) => {
    let storeUp = true; try { store.all('users'); } catch { storeUp = false; }
    return json(res, storeUp ? 200 : 503, { ok: storeUp, service: 'bots-pro-web', origin: config.publicOrigin, time: now() });
  });

  // ===== exchanges =========================================================================
  on('GET', /^\/bots\/api\/exchanges$/, async (req, res, { url }) => {
    const country = reqCountry(req, url);
    const list = listForCountry(country);
    // Mark which venues support LIVE trading (real adapter) vs paper-only, so the UI is honest.
    const live = await Promise.all(list.map((e) => liveSupported(e.id).catch(() => false)));
    const exchanges = list.map((e, i) => ({ ...e, live: live[i] }));
    return json(res, 200, { country, exchanges, liveCount: live.filter(Boolean).length, egressIps: config.egressIps });
  });

  // Tradable pairs for one exchange (pair picker). Authed (the ccxt fetch is non-trivial) and
  // cached in markets.js. Supports ?quote=, ?q= search, ?sort=volume|alpha, ?limit=.
  on('GET', /^\/bots\/api\/exchanges\/([^/]+)\/markets$/, authed(async (req, res, { m, url }) => {
    const id = m[1];
    if (!metaFor(id)) return json(res, 404, { error: 'unknown exchange' });
    let pairs; try { pairs = await getMarkets(id); } catch { pairs = []; }
    // Not reachable live from our servers (geoblock / non-ccxt / error) → offer common pairs
    // for paper trading so the picker still works, and tell the UI it's paper-only pricing.
    const reachable = pairs.length > 0;
    if (!reachable) pairs = FALLBACK_PAIRS;
    const quote = (url.searchParams.get('quote') || '').toUpperCase();
    const q = url.searchParams.get('q') || '';
    const sort = url.searchParams.get('sort') === 'alpha' ? 'alpha' : 'volume';
    const limit = Math.max(1, Math.min(1000, +(url.searchParams.get('limit') || 400)));
    const filtered = filterPairs(pairs, { quote, q, sort });
    return json(res, 200, {
      exchange: id, reachable, total: pairs.length, shown: Math.min(filtered.length, limit),
      hasVolume: pairs.some((p) => p.volume != null), quotes: quoteCurrencies(pairs),
      pairs: filtered.slice(0, limit),
    });
  }));

  // Downsampled recent price series for a pair (leaderboard preview sparkline).
  on('GET', /^\/bots\/api\/prices$/, authed(async (req, res, { url }) => {
    const ex = url.searchParams.get('exchange'); const sym = url.searchParams.get('symbol');
    if (!ex || !sym || !metaFor(ex)) return json(res, 400, { error: 'exchange+symbol required' });
    const { publicAdapter } = await import('./exchanges/index.js');
    let candles = []; try { const ad = await publicAdapter(ex); candles = await ad.candles(sym, url.searchParams.get('tf') || '1h', undefined, Math.min(1000, +(url.searchParams.get('limit') || 720))); } catch { candles = []; }
    const closes = candles.map((c) => c[4]).filter((x) => Number.isFinite(x));
    const n = 48; let spark = closes;
    if (closes.length > n) { spark = []; const step = (closes.length - 1) / (n - 1); for (let i = 0; i < n; i++) spark.push(+closes[Math.round(i * step)].toPrecision(8)); }
    return json(res, 200, { exchange: ex, symbol: sym, spark });
  }));

  // ===== connections (step-up to add/remove) ===============================================
  on('GET', /^\/bots\/api\/connections$/, authed(async (req, res, { u }) => json(res, 200, { connections: connections.list(u.id) })));

  on('POST', /^\/bots\/api\/connections$/, authed(async (req, res, { u }) => {
    const su = await requireStepUp(req, res); if (!su) return;
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    const plan = effectiveEntitlement(store.get('entitlements', u.id), now()).plan;
    const { assertWithinLimit } = await import('./plans.js');
    const lim = assertWithinLimit(plan, 'addExchange', { exchangeCount: connections.count(u.id) });
    if (!lim.ok) return json(res, 402, { error: lim.error });
    const r = await connections.add(u.id, { exchange: b.exchange, label: b.label, apiKey: b.apiKey, secret: b.secret, passphrase: b.passphrase, declaredNoWithdraw: !!b.declaredNoWithdraw });
    if (!r.ok) return json(res, r.needsDeclaration ? 422 : 400, r);
    await notify.send(u.id, 'key_connected', { exchange: b.exchange });
    await audit(u.id, 'connection.add', r.connection.id, { exchange: b.exchange });
    return json(res, 200, r);
  }));

  on('DELETE', /^\/bots\/api\/connections\/([^/]+)$/, authed(async (req, res, { u, m }) => {
    const su = await requireStepUp(req, res); if (!su) return;
    const r = await connections.remove(u.id, m[1]);
    if (r.ok) await audit(u.id, 'connection.remove', m[1], {});
    return json(res, r.ok ? 200 : 404, r);
  }));

  // ===== bots ==============================================================================
  on('GET', /^\/bots\/api\/bots$/, authed(async (req, res, { u }) => json(res, 200, { bots: bots.list(u.id) })));
  on('POST', /^\/bots\/api\/bots$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const r = await bots.create(u.id, b);
    return json(res, r.ok ? 200 : 400, r);
  }));
  // Multi-pair create: one bot per selected pair (trades across many pairs at once). Each item
  // carries its own strategy config (symbol baked in). Stops at the plan's bot cap and reports
  // what was created vs skipped.
  on('POST', /^\/bots\/api\/bots\/bulk$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 128 * 1024).catch(() => ({}));
    const items = Array.isArray(b.items) ? b.items.slice(0, 200) : [];
    if (!items.length) return json(res, 400, { error: 'Pick at least one pair.' });
    const created = []; const errors = [];
    for (const it of items) {
      if (!it || typeof it.config !== 'object') { errors.push({ symbol: it && it.symbol, error: 'bad item' }); continue; }
      const r = await bots.create(u.id, { type: b.type, exchange: b.exchange, config: it.config, guards: b.guards });
      if (r.ok) created.push({ id: r.bot.id, symbol: it.symbol });
      else { errors.push({ symbol: it.symbol, error: r.error }); if (/limit reached/i.test(r.error || '')) break; }
    }
    return json(res, 200, { ok: true, created: created.length, createdItems: created, errors });
  }));
  on('GET', /^\/bots\/api\/bots\/([^/]+)$/, authed(async (req, res, { u, m }) => {
    const b = bots.get(u.id, m[1]); if (!b) return json(res, 404, { error: 'not found' });
    const orders = store.filter('orders', (o) => o.botId === b.id).sort((a, z) => z.at - a.at).slice(0, 100);
    const fills = store.filter('fills', (f) => f.botId === b.id).sort((a, z) => z.at - a.at).slice(0, 100);
    return json(res, 200, { bot: bots.view(b), orders, fills });
  }));
  on('PATCH', /^\/bots\/api\/bots\/([^/]+)$/, authed(async (req, res, { u, m }) => { const b = await readJson(req, 16 * 1024).catch(() => ({})); return json(res, 200, await bots.update(u.id, m[1], b)); }));
  on('POST', /^\/bots\/api\/bots\/([^/]+)\/start$/, authed(async (req, res, { u, m }) => json(res, 200, await bots.start(u.id, m[1]))));
  on('POST', /^\/bots\/api\/bots\/([^/]+)\/pause$/, authed(async (req, res, { u, m }) => json(res, 200, await bots.pause(u.id, m[1]))));
  on('POST', /^\/bots\/api\/bots\/([^/]+)\/kill$/, authed(async (req, res, { u, m }) => json(res, 200, await bots.kill(u.id, m[1]))));
  on('DELETE', /^\/bots\/api\/bots\/([^/]+)$/, authed(async (req, res, { u, m }) => { const r = await bots.delete(u.id, m[1]); if (r.ok) await audit(u.id, 'bot.delete', m[1], {}); return json(res, r.ok ? 200 : 404, r); }));
  on('POST', /^\/bots\/api\/kill-all$/, authed(async (req, res, { u }) => json(res, 200, await bots.killAll(u.id))));
  on('POST', /^\/bots\/api\/bots\/([^/]+)\/go-live$/, authed(async (req, res, { u, m }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const r = await bots.goLive(u.id, m[1], { connectionId: b.connectionId });
    if (r.ok) await audit(u.id, 'bot.golive', m[1], {});
    return json(res, r.ok ? 200 : 402, r);
  }));

  // ===== analytics (dashboard stat tiles + tabs + progress graphs) =========================
  on('GET', /^\/bots\/api\/stats$/, authed(async (req, res, { u }) => json(res, 200, computeStats(store, u.id, now()))));

  // ===== backtest (Pro) ====================================================================
  on('POST', /^\/bots\/api\/backtest$/, authed(async (req, res, { u }) => {
    const plan = effectiveEntitlement(store.get('entitlements', u.id), now()).plan;
    const { assertWithinLimit } = await import('./plans.js');
    const g = assertWithinLimit(plan, 'backtest', {}); if (!g.ok) return json(res, 402, { error: g.error });
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const { publicAdapter } = await import('./exchanges/index.js');
    const sym = b.config?.symbol || 'BTC/USDT';
    // Lookback is capped by plan (Starter = limited backtesting; Pro = full).
    const cap = Math.min(1000, PLANS[plan].backtestMaxCandles || 500, b.limit || (PLANS[plan].backtestMaxCandles || 500));
    // Real history when the exchange is reachable; fall back to the deterministic fixture.
    let candles = [];
    try { const ad = await publicAdapter(b.exchange || 'binance'); candles = await ad.candles(sym, b.tf || '1h', undefined, cap); } catch { candles = []; }
    if (!candles || candles.length < 20) { const fx = await makeAdapter(b.exchange || 'binance', {}, { paperOnly: true }); candles = await fx.candles(sym, b.tf || '1h', undefined, cap); }
    const result = await runBacktest({ type: b.type, config: b.config, guards: b.guards }, candles, b.opts || {});
    result.candles = candles.length; result.live = candles.length >= 20;
    const id = `bt_${randomToken(6)}`; await store.put('backtests', id, { id, uid: u.id, config: b, result, at: now() });
    return json(res, 200, { id, result });
  }));

  // ===== discovery: most profitable 30-day setups (Pro) ====================================
  on('GET', /^\/bots\/api\/discover$/, authed(async (req, res, { u }) => {
    const plan = effectiveEntitlement(store.get('entitlements', u.id), now()).plan;
    if (plan !== 'pro') return json(res, 402, { error: 'The most-profitable finder is a Pro feature.' });
    const d = store.get('discover', 'latest');
    const scanProgress = store.get('discover', 'progress');
    if (!d) return json(res, 200, { pending: true, computedAt: null, setups: [], scanProgress });
    const { isLeveraged, okQuote, scoreOf, MIN_VOLUME } = await import('./discover.js');
    // Drop leveraged tokens, non-USD-quote pairs, and illiquid pairs (when a volume figure is
    // present); rank by risk-adjusted score so steady setups beat one-off pumps. Older setups
    // without a volume figure are kept so the board never goes empty between scans.
    const setups = (d.setups || [])
      .filter((s) => !isLeveraged(s.symbol) && okQuote(s.symbol) && (s.volume == null || s.volume >= MIN_VOLUME))
      .sort((a, b) => scoreOf(b) - scoreOf(a));
    return json(res, 200, { computedAt: d.computedAt, universe: d.universe, candles: d.candles, setups, scanProgress, botLabels: BOT_LABELS });
  }));
  // Deploy the top-N leaderboard setups as bots in one click (Pro) — a diversified basket across
  // many pairs/exchanges/strategies. Paper by default; each is a normal bot afterwards.
  on('POST', /^\/bots\/api\/discover\/deploy$/, authed(async (req, res, { u }) => {
    const plan = effectiveEntitlement(store.get('entitlements', u.id), now()).plan;
    if (plan !== 'pro') return json(res, 402, { error: 'Deploying the leaderboard is a Pro feature.' });
    const b = await readJson(req, 2 * 1024).catch(() => ({}));
    const n = Math.max(1, Math.min(100, +b.n || 10));
    const d = store.get('discover', 'latest');
    // Deploy from the SAME filtered/ranked list the leaderboard shows (no leveraged/illiquid).
    const { isLeveraged, okQuote, scoreOf, MIN_VOLUME } = await import('./discover.js');
    const picks = (d && d.setups || [])
      .filter((s) => !isLeveraged(s.symbol) && okQuote(s.symbol) && (s.volume == null || s.volume >= MIN_VOLUME))
      .sort((a, b) => scoreOf(b) - scoreOf(a)).slice(0, n);
    if (!picks.length) return json(res, 200, { ok: true, created: 0, errors: [] });
    const created = []; const errors = [];
    for (const s of picks) {
      const r = await bots.create(u.id, { type: s.type, exchange: s.exchange, config: { ...s.config } });
      if (r.ok) created.push({ id: r.bot.id, symbol: s.symbol, exchange: s.exchange });
      else { errors.push({ symbol: s.symbol, error: r.error }); if (/limit reached/i.test(r.error || '')) break; }
    }
    await audit(u.id, 'discover.deploy', String(created.length), { requested: n });
    return json(res, 200, { ok: true, created: created.length, errors });
  }));

  // Admin: force a recompute now (seed/refresh). Runs inline; may take a while.
  on('POST', /^\/bots\/api\/admin\/discover\/run$/, authed(async (req, res) => {
    const { compute } = await import('./discover.js');
    const r = await compute(store, { now: now() });
    return json(res, 200, { ok: true, scanned: r.universe.scanned, setups: r.setups.length, computedAt: r.computedAt });
  }, { admin: true }));

  // ===== TradingView webhook (signal bots) =================================================
  on('POST', /^\/bots\/api\/webhook\/([^/]+)$/, async (req, res, { url, m }) => {
    const token = url.searchParams.get('token') || '';
    const payload = await readJson(req, 4 * 1024).catch(() => ({}));
    const r = await bots.ingestSignal(m[1], token, config.sessionSecret, payload);
    return json(res, r.status, r.ok ? { ok: true, id: r.id } : { error: r.error });
  });
  on('GET', /^\/bots\/api\/bots\/([^/]+)\/webhook-url$/, authed(async (req, res, { u, m }) => {
    const b = bots.get(u.id, m[1]); if (!b) return json(res, 404, { error: 'not found' });
    const token = bots.webhookSecret(b.id, config.sessionSecret);
    return json(res, 200, { url: `${config.publicOrigin}/bots/api/webhook/${b.id}?token=${token}` });
  }));

  // ===== notifications =====================================================================
  on('GET', /^\/bots\/api\/notifications$/, authed(async (req, res, { u }) => { const all = notify.list(u.id); return json(res, 200, { notifications: all.slice(0, 50), unread: all.filter((n) => !n.read).length }); }));
  on('POST', /^\/bots\/api\/notifications\/read-all$/, authed(async (req, res, { u }) => { for (const n of notify.list(u.id, { unreadOnly: true })) await notify.markRead(u.id, n.id); return json(res, 200, { ok: true }); }));
  on('POST', /^\/bots\/api\/notifications\/([^/]+)\/read$/, authed(async (req, res, { u, m }) => { await notify.markRead(u.id, m[1]); return json(res, 200, { ok: true }); }));

  const planOf = (uid) => effectiveEntitlement(store.get('entitlements', uid), now()).plan;
  const needPlan = (uid, feature, label) => (planHas(planOf(uid), feature) ? null : { error: `${label} is a ${feature === 'alertChannels' || feature === 'optimizer' || feature === 'autoDeploy' || feature === 'csvExport' || feature === 'apiAccess' ? 'Pro' : 'paid'} feature.` });

  // ===== clone + templates =================================================================
  on('POST', /^\/bots\/api\/bots\/([^/]+)\/clone$/, authed(async (req, res, { u, m }) => { const r = await bots.clone(u.id, m[1]); return json(res, r.ok ? 200 : 400, r); }));
  on('GET', /^\/bots\/api\/templates$/, authed(async (req, res, { u }) => json(res, 200, { templates: bots.listTemplates(u.id) })));
  on('POST', /^\/bots\/api\/templates$/, authed(async (req, res, { u }) => { const g = needPlan(u.id, 'templates', 'Bot templates'); if (g) return json(res, 402, g); const b = await readJson(req, 16 * 1024).catch(() => ({})); return json(res, 200, await bots.saveTemplate(u.id, b)); }));
  on('POST', /^\/bots\/api\/templates\/([^/]+)\/create$/, authed(async (req, res, { u, m }) => { const r = await bots.createFromTemplate(u.id, m[1]); return json(res, r.ok ? 200 : 400, r); }));
  on('DELETE', /^\/bots\/api\/templates\/([^/]+)$/, authed(async (req, res, { u, m }) => json(res, 200, await bots.deleteTemplate(u.id, m[1]))));

  // ===== alert channels (Pro): Discord / Telegram / webhook ===============================
  const maskPrefs = (p) => ({ discord: !!(p && p.discordWebhook), telegram: !!(p && p.telegramToken && p.telegramChatId), webhook: !!(p && p.webhookUrl) });
  on('GET', /^\/bots\/api\/notify-prefs$/, authed(async (req, res, { u }) => json(res, 200, { prefs: maskPrefs(store.get('notify_prefs', u.id)) })));
  on('PUT', /^\/bots\/api\/notify-prefs$/, authed(async (req, res, { u }) => {
    const g = needPlan(u.id, 'alertChannels', 'Alert channels'); if (g) return json(res, 402, g);
    const b = await readJson(req, 4 * 1024).catch(() => ({})); const s = (v) => (v == null ? '' : String(v).slice(0, 500));
    const prefs = { uid: u.id, discordWebhook: s(b.discordWebhook), telegramToken: s(b.telegramToken), telegramChatId: s(b.telegramChatId), webhookUrl: s(b.webhookUrl), updatedAt: now() };
    await store.put('notify_prefs', u.id, prefs);
    return json(res, 200, { ok: true, prefs: maskPrefs(prefs) });
  }));
  // Send a test notification through the configured channels.
  on('POST', /^\/bots\/api\/notify-prefs\/test$/, authed(async (req, res, { u }) => { const g = needPlan(u.id, 'alertChannels', 'Alert channels'); if (g) return json(res, 402, g); await notify.send(u.id, 'bot_started', { botId: 'test', mode: 'test' }); return json(res, 200, { ok: true }); }));

  // ===== CSV / tax export (Pro) ============================================================
  on('GET', /^\/bots\/api\/export\/(fills|orders)\.csv$/, authed(async (req, res, { u, m }) => {
    const g = needPlan(u.id, 'csvExport', 'CSV export'); if (g) return json(res, 402, g);
    const botSym = new Map(store.filter('bots', (b) => b.uid === u.id).map((b) => [b.id, b.config?.symbol || '']));
    let rows, header;
    if (m[1] === 'fills') { header = 'time,botId,symbol,side,price,amount,fee,value'; rows = store.filter('fills', (f) => f.uid === u.id).sort((a, b) => a.at - b.at).map((f) => [new Date(f.at).toISOString(), f.botId, botSym.get(f.botId) || '', f.side, f.price, f.amount, f.fee || 0, (f.price || 0) * (f.amount || 0)]); }
    else { header = 'time,botId,symbol,side,type,price,amount,status'; rows = store.filter('orders', (o) => o.uid === u.id).sort((a, b) => a.at - b.at).map((o) => [new Date(o.at).toISOString(), o.botId, o.symbol || '', o.side, o.type, o.price ?? '', o.amount, o.status]); }
    const csv = [header, ...rows.map((r) => r.join(','))].join('\n') + '\n';
    res.writeHead(200, { 'Content-Type': 'text/csv; charset=utf-8', 'Content-Disposition': `attachment; filename="botspro-${m[1]}.csv"` }); res.end(csv);
  }));

  // ===== backtest optimizer (Pro): sweep params, rank by risk-adjusted score ===============
  on('POST', /^\/bots\/api\/backtest\/optimize$/, authed(async (req, res, { u }) => {
    const g = needPlan(u.id, 'optimizer', 'The optimizer'); if (g) return json(res, 402, g);
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    const { publicAdapter } = await import('./exchanges/index.js');
    const sym = b.symbol || b.config?.symbol || 'BTC/USDT';
    const plan = planOf(u.id); const cap = Math.min(PLANS[plan].backtestMaxCandles || 500, 1000);
    let candles = []; try { const ad = await publicAdapter(b.exchange || 'binance'); candles = await ad.candles(sym, '1h', undefined, cap); } catch { candles = []; }
    if (!candles || candles.length < 20) { const fx = await makeAdapter(b.exchange || 'binance', {}, { paperOnly: true }); candles = await fx.candles(sym, '1h', undefined, cap); }
    const price = candles.length ? candles[candles.length - 1][4] : 100;
    const variants = buildVariants(b.type, sym, price);
    const out = [];
    for (const config of variants) { try { const r = await runBacktest({ type: b.type, config, guards: {} }, candles, {}); out.push({ config, returnPct: r.returnPct, maxDrawdownPct: r.maxDrawdownPct, trades: r.trades, score: +(r.returnPct / Math.max(5, Math.abs(r.maxDrawdownPct || 0))).toFixed(2) }); } catch { /* skip */ } }
    out.sort((a, z) => z.score - a.score);
    return json(res, 200, { candles: candles.length, live: candles.length >= 20, best: out[0] || null, results: out.slice(0, 15) });
  }));

  // ===== read-only API key (Pro) ===========================================================
  on('GET', /^\/bots\/api\/apikey$/, authed(async (req, res, { u }) => { const o = store.get('api_key_owner', u.id); return json(res, 200, { exists: !!o, last4: o && o.last4, createdAt: o && o.createdAt }); }));
  on('POST', /^\/bots\/api\/apikey$/, authed(async (req, res, { u }) => {
    const g = needPlan(u.id, 'apiAccess', 'API access'); if (g) return json(res, 402, g);
    const prev = store.get('api_key_owner', u.id); if (prev && prev.hash) await store.del('api_keys', prev.hash);
    const token = 'bpk_' + randomToken(24); const h = sha256(token);
    await store.put('api_keys', h, { uid: u.id, createdAt: now() });
    await store.put('api_key_owner', u.id, { uid: u.id, hash: h, last4: token.slice(-4), createdAt: now() });
    return json(res, 200, { ok: true, token });
  }));
  on('DELETE', /^\/bots\/api\/apikey$/, authed(async (req, res, { u }) => { const o = store.get('api_key_owner', u.id); if (o && o.hash) await store.del('api_keys', o.hash); await store.del('api_key_owner', u.id); return json(res, 200, { ok: true }); }));
  // The read-only API itself (Bearer bpk_… — not a cookie route).
  on('GET', /^\/api\/v1\/me\/(bots|stats)$/, async (req, res, { m }) => {
    const tok = (req.headers['authorization'] || '').replace(/^Bearer\s+/i, '');
    if (!tok) return json(res, 401, { error: 'auth' });
    const owner = store.get('api_keys', sha256(tok)); if (!owner) return json(res, 401, { error: 'auth' });
    if (m[1] === 'bots') return json(res, 200, { bots: bots.list(owner.uid) });
    return json(res, 200, computeStats(store, owner.uid, now()));
  });

  // ===== auto-deploy the daily leaderboard (Pro) ===========================================
  on('GET', /^\/bots\/api\/autodeploy$/, authed(async (req, res, { u }) => json(res, 200, store.get('autodeploy_prefs', u.id) || { enabled: false, n: 5 })));
  on('PUT', /^\/bots\/api\/autodeploy$/, authed(async (req, res, { u }) => {
    const g = needPlan(u.id, 'autoDeploy', 'Auto-deploy'); if (g) return json(res, 402, g);
    const b = await readJson(req, 1 * 1024).catch(() => ({}));
    const prefs = { uid: u.id, enabled: !!b.enabled, n: Math.max(1, Math.min(25, +b.n || 5)), updatedAt: now() };
    await store.put('autodeploy_prefs', u.id, prefs);
    return json(res, 200, { ok: true, prefs });
  }));

  // ===== billing ===========================================================================
  on('GET', /^\/bots\/api\/billing$/, authed(async (req, res, { u }) => {
    const sub = store.find('subscriptions', (s) => s.uid === u.id && s.status !== 'cancelled') || store.find('subscriptions', (s) => s.uid === u.id);
    const ent = effectiveEntitlement(store.get('entitlements', u.id), now());
    const payments = store.filter('payments', (p) => p.uid === u.id).sort((a, b) => b.at - a.at).slice(0, 24);
    return json(res, 200, { subscription: sub, entitlement: ent, payments, offerable: offerablePlanIds(config), plans: PLANS, trialEligible: billing.trialEligible(u.id), trialDays: config.trialDays });
  }));

  on('POST', /^\/bots\/api\/billing\/subscribe$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const plan = b.plan, cycle = b.cycle === 'yearly' ? 'yearly' : 'monthly';
    if (!PAID_PLANS.includes(plan)) return json(res, 400, { error: 'bad plan' });
    const coupon = String(b.coupon || '').trim().toUpperCase();
    const couponOk = !!coupon && coupon === config.affiliateCouponCode;
    if (coupon && !couponOk) return json(res, 400, { error: 'invalid coupon' });
    const offerable = offerablePlanIds(config);
    const { pickPaypalPlanId } = await import('./plans.js');
    // Free trial: Pro only, and only while this account is still trial-eligible (one per
    // account). An ineligible request silently falls back to the normal paid plan so the
    // button still works — the response says trial:false so the UI can explain.
    const wantTrial = !!b.trial && plan === 'pro';
    const trial = wantTrial && billing.trialEligible(u.id);
    const picked = pickPaypalPlanId(offerable, plan, trial ? 'monthly' : cycle, { aff: couponOk, trial });
    if (!picked) return json(res, 400, { error: 'plan not available' });
    const effectiveCycle = picked.trial ? 'monthly' : cycle;
    const ret = `${config.publicOrigin}/app/billing?return=1`;
    const sub = await paypal.createSubscription({ paypalPlanId: picked.id, returnUrl: ret, cancelUrl: `${config.publicOrigin}/app/billing?cancel=1`, custom: u.id });
    await billing.linkSubscription(u.id, { paypalSubId: sub.id, plan, cycle: effectiveCycle, trial: !!picked.trial });
    const approve = (sub.links || []).find((l) => l.rel === 'approve');
    return json(res, 200, { subscriptionId: sub.id, approveUrl: approve ? approve.href : null, aff: picked.aff, trial: !!picked.trial, trialRequested: wantTrial, trialDays: config.trialDays, stub: !!(approve && approve.href.includes('stub=1')) });
  }));

  // Validate an affiliate coupon (so the billing UI can show the discount before checkout).
  on('POST', /^\/bots\/api\/billing\/coupon$/, authed(async (req, res) => {
    const b = await readJson(req, 1 * 1024).catch(() => ({}));
    const code = String(b.coupon || '').trim().toUpperCase();
    const ok = !!code && code === config.affiliateCouponCode;
    return json(res, 200, { ok, percent: ok ? config.affiliateCouponPercent : 0 });
  }));

  // Return handler after PayPal approval (stub flow activates immediately for dev/tests).
  on('GET', /^\/bots\/api\/billing\/return$/, authed(async (req, res, { u, url }) => {
    const subId = url.searchParams.get('subscription_id');
    if (subId && paypal.isStub) {
      await billing.handleWebhook({ id: `evt_stub_${subId}`, event_type: 'BILLING.SUBSCRIPTION.ACTIVATED', resource: { id: subId, custom_id: u.id, plan_id: null, billing_info: {} } });
    }
    return json(res, 200, { ok: true });
  }));

  on('POST', /^\/bots\/api\/billing\/cancel$/, authed(async (req, res, { u }) => {
    const sub = store.find('subscriptions', (s) => s.uid === u.id && (s.status === 'active' || s.status === 'pending'));
    if (!sub) return json(res, 404, { error: 'no active subscription' });
    await paypal.cancelSubscription(sub.paypalSubId);
    await billing.handleWebhook({ id: `evt_cancel_${sub.paypalSubId}_${now()}`, event_type: 'BILLING.SUBSCRIPTION.CANCELLED', resource: { id: sub.paypalSubId } });
    await audit(u.id, 'billing.cancel', sub.id, {});
    return json(res, 200, { ok: true });
  }));

  // PayPal webhook — signature verified, idempotent. No auth cookie (PayPal → us).
  on('POST', /^\/bots\/api\/billing\/webhook$/, async (req, res) => {
    const raw = await readRaw(req, 256 * 1024).catch(() => '');
    const verified = await paypal.verifyWebhook({ headers: req.headers, rawBody: raw });
    if (!verified) return json(res, 400, { error: 'signature' });
    let event; try { event = JSON.parse(raw); } catch { return json(res, 400, { error: 'json' }); }
    const r = await billing.handleWebhook(event);
    return json(res, 200, r);
  });

  // ===== entitlement API (service-to-service; mobile/main app) =============================
  on('GET', /^\/api\/v1\/entitlement\/([^/]+)$/, async (req, res, { m }) => {
    // Service token: HMAC(entitlementSecret, "ent:"+id). Only holders of the shared secret.
    const want = crypto.createHmac('sha256', config.entitlementSecret).update('ent:' + m[1]).digest('base64url');
    const got = (req.headers['authorization'] || '').replace(/^Bearer\s+/i, '');
    if (!timingSafeEqualStr(got, want)) return json(res, 401, { error: 'service auth' });
    const view = entitlementView(m[1], store.get('entitlements', m[1]), now());
    return json(res, 200, { entitlement: view, signed: signEntitlement(view, config) });
  });

  // ===== admin =============================================================================
  async function audit(actor, action, target, meta) { const id = `au_${randomToken(8)}`; await store.put('audit_log', id, { id, actor, action, target, meta, at: now() }); }
  const botsOverview = () => ({
    users: store.all('users').length, bots: store.all('bots').length,
    liveBots: store.filter('bots', (b) => b.mode === 'live' && b.state?.running).length,
    subscriptions: store.filter('subscriptions', (s) => s.status === 'active').length,
    trials: store.all('trials').length,
    connections: store.all('exchange_connections').length,
    exchanges: Object.fromEntries(store.all('exchange_connections').reduce((mp, c) => mp.set(c.exchange, (mp.get(c.exchange) || 0) + 1) && mp, new Map())),
    jobs: { pending: store.filter('jobs', (j) => j.status === 'pending').length, dead: store.filter('jobs', (j) => j.status === 'dead').length },
  });
  on('GET', /^\/bots\/api\/admin\/overview$/, authed(async (req, res) => json(res, 200, botsOverview()), { admin: true }));

  // Service-to-service overview for the blockle.org accounts admin console. Bots Pro is a
  // DIFFERENT origin (the.blockle.org), so the accounts BACKEND fetches this over loopback
  // with a shared secret — never a browser, never a user cookie. Off unless BOTS_SVC_SECRET
  // is set (returns 404 so it's indistinguishable from a missing route when disabled).
  on('GET', /^\/bots\/api\/svc\/overview$/, async (req, res) => {
    if (!config.svcSecret || req.headers['x-bp-svc-secret'] !== config.svcSecret) return json(res, 404, { error: 'not found' });
    return json(res, 200, botsOverview());
  });
  on('POST', /^\/bots\/api\/admin\/kill-exchange$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 2 * 1024).catch(() => ({}));
    if (!b.exchange) return json(res, 400, { error: 'exchange required' });
    await queue.enqueue('kill_exchange', { exchange: b.exchange }, { dedupeKey: `killex:${b.exchange}` });
    await audit(u.id, 'admin.kill_exchange', b.exchange, {});
    return json(res, 200, { ok: true });
  }, { admin: true }));
  on('GET', /^\/bots\/api\/admin\/audit$/, authed(async (req, res) => json(res, 200, { audit: store.all('audit_log').sort((a, b) => b.at - a.at).slice(0, 200) }), { admin: true }));

  // Users with their effective plan + bot/connection counts (admin console).
  on('GET', /^\/bots\/api\/admin\/users$/, authed(async (req, res) => {
    const rows = store.all('users').map((u) => {
      const ent = effectiveEntitlement(store.get('entitlements', u.id), now());
      const comp = !!(store.get('entitlements', u.id) || {}).comp;
      const bots = store.filter('bots', (b) => b.uid === u.id);
      return {
        id: u.id, email: u.email, username: u.username, role: u.role,
        plan: ent.plan, status: ent.status, comp,
        bots: bots.length, liveBots: bots.filter((b) => b.mode === 'live' && b.state?.running).length,
        connections: store.filter('exchange_connections', (c) => c.uid === u.id).length,
        createdAt: u.createdAt,
      };
    }).sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
    return json(res, 200, { users: rows });
  }, { admin: true }));

  // Comp grant: an admin sets a user's plan directly (support comps, test accounts). This is a
  // first-class entitlement with comp:true so billing webhooks never clobber it and it reads the
  // same through the service-to-service entitlement API. Lower a comp back to free to remove it.
  on('POST', /^\/bots\/api\/admin\/grant$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 2 * 1024).catch(() => ({}));
    const uid = String(b.uid || '').trim();
    const plan = String(b.plan || '').trim();
    if (!uid) return json(res, 400, { error: 'uid required' });
    if (!PLANS[plan]) return json(res, 400, { error: 'unknown plan' });
    const status = plan === 'free' ? 'none' : 'active';
    await store.update('entitlements', uid, (row) => ({
      ...(row || { uid }), uid, plan, status, expiry: null, graceUntil: undefined,
      comp: plan !== 'free', grantedBy: u.id, updatedAt: now(),
    }));
    await audit(u.id, 'admin.grant', uid, { plan });
    await notify.send(uid, 'plan_granted', { plan }).catch(() => {});
    return json(res, 200, { ok: true, uid, plan, status });
  }, { admin: true }));

  // Observability: store-derived metrics (order error rate, reconciliation drift, live bots).
  // The worker also keeps in-process latency metrics; those are exported by its own runtime.
  on('GET', /^\/bots\/api\/admin\/metrics$/, authed(async (req, res) => {
    const orders = store.all('orders');
    const rejected = orders.filter((o) => o.status === 'rejected').length;
    const drift = store.all('fills').filter((f) => f.reconciled).length;
    return json(res, 200, {
      orders: orders.length, rejected, errorRate: orders.length ? +(rejected / orders.length).toFixed(4) : 0,
      fills: store.all('fills').length, reconciliationDrift: drift,
      liveBots: store.filter('bots', (b) => b.mode === 'live' && b.state?.running && !b.state?.paused).length,
      pausedBots: store.filter('bots', (b) => b.state?.paused).length,
      deadJobs: store.filter('jobs', (j) => j.status === 'dead').length,
      failingConnections: store.filter('exchange_connections', (c) => c.status === 'failing').length,
      asOf: now(),
    });
  }, { admin: true }));

  // ===== affiliate portal (GoAffPro) =======================================================
  // GoAffPro is a client-side program: attribution is handled by its loader cookie and the
  // conversion fires on the billing return. The in-app view just links to the hosted portal.
  on('GET', /^\/bots\/api\/partners\/embed$/, authed(async (req, res) => {
    return json(res, 200, { ok: false, portalUrl: config.goaffproPortalUrl, provider: 'goaffpro' });
  }));

  // ===== dispatcher ========================================================================
  async function handle(req, res) {
    const base = securityHeaders(config);
    for (const [k, v] of Object.entries(base)) res.setHeader(k, v);
    // First-party CORS (credentialed) for blockle.org surfaces.
    const origin = req.headers.origin;
    if (firstPartyOrigin(origin, config.firstPartyApex)) {
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Access-Control-Allow-Credentials', 'true');
      res.setHeader('Vary', 'Origin');
      if (req.method === 'OPTIONS') {
        res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PATCH, DELETE, OPTIONS');
        res.setHeader('Access-Control-Allow-Headers', 'Content-Type, X-CSRF-Token, Authorization');
        res.writeHead(204); return res.end();
      }
    } else if (req.method === 'OPTIONS') { res.writeHead(403); return res.end(); }

    if (config.killed) return json(res, 503, { error: 'maintenance' });
    let url; try { url = new URL(req.url, config.publicOrigin); } catch { return json(res, 400, { error: 'bad url' }); }
    const pathn = url.pathname.replace(/\/+$/, '') || '/';

    if (req.method !== 'GET' && !rateOk(req)) return json(res, 429, { error: 'rate limited' });

    // static assets + pages
    if (req.method === 'GET') {
      if (pathn === '/app.js' || pathn === '/styles.css') return serveAsset(res, pathn);
      const page = pageFor(pathn);
      if (page) return html(res, 200, renderPage(page, { config, plans: PLANS }));
    }

    for (const r of routes) {
      if (r.method !== req.method) continue;
      const m = r.re.exec(pathn);
      if (!m) continue;
      try { return await r.handler(req, res, { url, m }); }
      catch (e) { if (!res.headersSent) return json(res, 500, { error: 'server error' }); return; }
    }
    if (req.method === 'GET') return html(res, 404, renderPage('notfound', { config, plans: PLANS }));
    return json(res, 404, { error: 'not found' });
  }

  function pageFor(pathn) {
    const map = {
      '/': 'landing', '/pricing': 'pricing', '/exchanges': 'exchanges',
      '/app': 'app', '/app/connect': 'connect', '/app/billing': 'billing', '/app/settings': 'settings',
      '/affiliates': 'affiliates', '/affiliates/app': 'affiliatesApp', '/admin': 'admin',
      '/legal/terms': 'legalTerms', '/legal/risk': 'legalRisk', '/legal/refund': 'legalRefund',
      '/legal/privacy': 'legalPrivacy', '/legal/affiliate': 'legalAffiliate',
    };
    return map[pathn] || null;
  }

  const server = http.createServer((req, res) => { handle(req, res).catch(() => { if (!res.headersSent) json(res, 500, { error: 'server error' }); }); });
  return { server, handle, store, config, sessions, account, dub, partners, paypal, billing, connections, bots, notify, queue };
}

// Parameter variants for the backtest optimizer (bounded sweep per strategy).
function buildVariants(type, sym, price) {
  const v = [];
  if (type === 'grid') { for (const gc of [4, 6, 8, 10, 12]) for (const w of [0.05, 0.08, 0.12]) v.push({ symbol: sym, lower: +(price * (1 - w)).toPrecision(6), upper: +(price * (1 + w)).toPrecision(6), gridCount: gc, quotePerGrid: 100, mode: 'arithmetic', paperQuote: 10000 }); }
  else if (type === 'dca') { for (const iv of [3600, 10800, 21600, 86400]) for (const amt of [50, 100]) v.push({ symbol: sym, quoteAmount: amt, intervalSec: iv, paperQuote: 10000 }); }
  else { v.push({ symbol: sym, budget: 1000, paperQuote: 10000 }); }
  return v.slice(0, 20);
}

// Static assets served from public/ (small; read once).
let _assets = null;
function serveAsset(res, pathn) {
  if (!_assets) {
    _assets = {};
    try {
      const dir = path.join(path.dirname(new URL(import.meta.url).pathname), '..', 'public');
      _assets['/app.js'] = fs.readFileSync(path.join(dir, 'app.js'), 'utf8');
      _assets['/styles.css'] = fs.readFileSync(path.join(dir, 'styles.css'), 'utf8');
    } catch { _assets = {}; }
  }
  const body = _assets[pathn];
  if (body == null) return json(res, 404, { error: 'not found' });
  res.writeHead(200, { 'Content-Type': pathn.endsWith('.js') ? 'application/javascript; charset=utf-8' : 'text/css; charset=utf-8', 'Cache-Control': 'public, max-age=300' });
  res.end(body);
}

// process entry
if (import.meta.url === `file://${process.argv[1]}`) {
  const { server, config } = buildApp();
  server.listen(config.port, config.host, () => console.log(`[bots-pro-web] http://${config.host}:${config.port} origin=${config.publicOrigin}`));
}
