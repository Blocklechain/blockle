// Bots Pro server-side sessions (bp_sess). The cookie carries an opaque random id; the
// record (incl. per-session CSRF token + cached identity for revalidation cadence) lives
// server-side so sign-out revokes instantly. Independent from the main Blockle sessions.
import { randomToken, sha256, timingSafeEqualStr } from './crypto.js';

export class Sessions {
  constructor(store, config, now = () => Date.now()) {
    this.store = store; this.config = config; this.now = now;
  }

  async create(userId, { ip, ua } = {}) {
    const id = randomToken(32);
    const csrf = randomToken(24);
    const t = this.now();
    await this.store.put('sessions', sha256(id), {
      uid: userId, csrf, createdAt: t, lastSeen: t, revalidatedAt: t,
      ip: ip || null, ua: (ua || '').slice(0, 200),
    });
    return { id, csrf };
  }

  async get(id) {
    if (!id) return null;
    const rec = this.store.get('sessions', sha256(id));
    if (!rec) return null;
    const t = this.now();
    if (t - rec.lastSeen > this.config.sessionIdleMs) { await this.destroy(id); return null; }
    if (t - rec.createdAt > this.config.sessionAbsoluteMs) { await this.destroy(id); return null; }
    return rec;
  }

  async touch(id) {
    await this.store.update('sessions', sha256(id), (rec) => { if (!rec) return undefined; rec.lastSeen = this.now(); return rec; });
  }

  async markRevalidated(id) {
    await this.store.update('sessions', sha256(id), (rec) => { if (!rec) return undefined; rec.revalidatedAt = this.now(); return rec; });
  }

  async destroy(id) { if (id) await this.store.del('sessions', sha256(id)); }

  async destroyAllForUser(userId) {
    for (const [key, rec] of this.store.entries('sessions')) if (rec.uid === userId) await this.store.del('sessions', key);
  }

  checkCsrf(session, token) { return !!session && timingSafeEqualStr(session.csrf, token || ''); }
}
