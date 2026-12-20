// Test harness: boot a Bots Pro app on an ephemeral port with a temp data dir and injected
// fakes (account service, Dub), a mutable clock, and a cookie-jar fetch. Nothing here touches
// the real network or the real Blockle app.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { buildApp } from '../src/server.js';
import { Store } from '../src/store.js';
import { DubClient } from '../src/dub.js';

export function tmpDir() { return fs.mkdtempSync(path.join(os.tmpdir(), 'botspro-test-')); }

// Fake account service. `users` maps a blk_sess value -> user object. `reachable` toggles the
// "account service down" fault. Matches the AccountClient method surface used by the server.
export class FakeAccount {
  constructor() { this.users = new Map(); this.reachable = true; this.origin = 'https://blockle.org'; }
  add(blkSess, user) { this.users.set(blkSess, { verified: true, role: 'user', totpEnabled: true, ...user }); return user; }
  signOut(blkSess) { this.users.delete(blkSess); }
  async whoamiFromCookie(v) {
    if (!this.reachable) return { ok: false, reason: 'unreachable' };
    if (!v) return { ok: false, reason: 'unauthenticated' };
    const u = this.users.get(v);
    return u ? { ok: true, user: u } : { ok: false, reason: 'unauthenticated' };
  }
  async whoami(cookieHeader) { const v = (/blk_sess=([^;]+)/.exec(cookieHeader || '') || [])[1]; return this.whoamiFromCookie(v); }
  async stepUp(v) { const r = await this.whoamiFromCookie(v); if (!r.ok) return r; if (!r.user.totpEnabled) return { ok: false, reason: 'twofactor_required', needs2fa: true, user: r.user }; return { ok: true, user: r.user }; }
  loginRedirect(cb) { return `${this.origin}/account/login?next=${encodeURIComponent('/account/sso/continue?to=' + cb)}`; }
  registerRedirect(cb) { return `${this.origin}/account/register?next=${encodeURIComponent('/account/sso/continue?to=' + cb)}`; }
}

// A fake fetch for Dub that records every call and returns canned responses.
export function makeDubFetch(canned = {}) {
  const calls = [];
  const fetchImpl = async (url, opts = {}) => {
    const body = opts.body ? JSON.parse(opts.body) : null;
    calls.push({ url, method: opts.method, body });
    const key = Object.keys(canned).find((k) => url.includes(k));
    const resp = key ? canned[key] : { status: 200, json: {} };
    return { ok: (resp.status || 200) < 400, status: resp.status || 200, async json() { return resp.json || {}; } };
  };
  return { fetchImpl, calls };
}

export async function boot({ now, dubCanned } = {}) {
  const dir = tmpDir();
  const clock = { t: 1_700_000_000_000 };
  const nowFn = now || (() => clock.t);
  const store = new Store(dir);
  const account = new FakeAccount();
  const dubFetch = makeDubFetch(dubCanned || {});
  const config = {
    dataDir: dir, prod: false, paypalEnv: 'stub', dubEnabled: true, dubApiKey: 'dub_test',
    cookieSecure: false, publicOrigin: 'http://127.0.0.1', firstPartyApex: 'blockle.org',
    adminAccountIds: ['admin0001'], paperOnly: true, ssoRevalidateMs: 10 * 60 * 1000,
    sessionSecret: 'test-session-secret', entitlementSecret: 'test-ent-secret',
    kmsMasterKey: Buffer.alloc(32, 7).toString('base64'),
  };
  const dub = new DubClient({ ...config }, dubFetch.fetchImpl);
  const app = buildApp({ config, store, now: nowFn, account, dub });
  await new Promise((r) => app.server.listen(0, '127.0.0.1', r));
  const port = app.server.address().port;
  const base = `http://127.0.0.1:${port}`;

  return {
    app, store, account, clock, base, dubCalls: dubFetch.calls,
    stop: async () => { await new Promise((r) => app.server.close(r)); try { fs.rmSync(dir, { recursive: true, force: true }); } catch {} },
    client: cookieJar(base),
  };
}

// Minimal cookie-jar fetch.
export function cookieJar(base) {
  const jar = new Map();
  const cookieHeader = () => [...jar.entries()].map(([k, v]) => `${k}=${v}`).join('; ');
  function absorb(resp) {
    const set = resp.headers.getSetCookie ? resp.headers.getSetCookie() : [];
    for (const c of set) {
      const [pair] = c.split(';'); const i = pair.indexOf('=');
      const name = pair.slice(0, i).trim(); const val = pair.slice(i + 1).trim();
      if (/Max-Age=0/i.test(c) || val === '') jar.delete(name); else jar.set(name, val);
    }
  }
  const j = {
    setCookie(name, val) { jar.set(name, val); },
    get(name) { return jar.get(name); },
    async req(method, path, body, headers = {}) {
      const ch = cookieHeader();
      const resp = await fetch(base + path, {
        method, redirect: 'manual',
        headers: { ...(body ? { 'Content-Type': 'application/json' } : {}), ...(ch ? { Cookie: ch } : {}), Origin: base, ...headers },
        body: body ? JSON.stringify(body) : undefined,
      });
      absorb(resp);
      let data = null; const ct = resp.headers.get('content-type') || '';
      if (ct.includes('json')) { try { data = await resp.json(); } catch {} } else { data = await resp.text(); }
      return { status: resp.status, data, location: resp.headers.get('location'), headers: resp.headers };
    },
    // GET /auth/me returns csrf; capture it for mutations.
    async authedReq(method, path, body) {
      if (!this._csrf) { const me = await this.req('GET', '/auth/me'); this._csrf = me.data && me.data.csrf; }
      return this.req(method, path, body, this._csrf ? { 'X-CSRF-Token': this._csrf } : {});
    },
  };
  return j;
}
