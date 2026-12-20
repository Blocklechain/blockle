// Exchange connection manager. Validates an API key, ENFORCES the no-withdrawal rule
// (hard rule 2), envelope-encrypts the secret/passphrase (hard rule 6), and stores only
// Bots Pro data. The plaintext secret is produced only here (on add, to validate) and in
// the worker (to trade) — never logged, never returned. Only keyLast4 is surfaced.
import { encryptSecret, decryptSecret, last4, randomToken, safeNow } from './crypto.js';
import { makeAdapter, metaFor, liveSupported } from './exchanges/index.js';

export class Connections {
  constructor({ store, config, now = safeNow }) { this.store = store; this.config = config; this.now = now; }

  _masterKeys() { return [this.config.kmsMasterKey, this.config.kmsMasterKeyPrev]; }

  publicView(c) {
    return c && {
      id: c.id, exchange: c.exchange, label: c.label || null, keyLast4: c.keyLast4,
      permissions: c.permissions ? { read: c.permissions.read, trade: c.permissions.trade, withdraw: c.permissions.withdraw, source: c.permissions.source } : null,
      balances: c.balances || null, balanceAt: c.balanceAt || null,
      status: c.status, createdAt: c.createdAt,
    };
  }

  // Keep only non-zero balances, as {asset:{free,total}} — the user's own figures, safe to show.
  _trimBalances(raw) {
    const out = {};
    for (const a of Object.keys(raw || {})) { const v = raw[a] || {}; const total = v.total ?? v.free ?? 0; if (total) out[a] = { free: v.free ?? total, total }; }
    return out;
  }

  list(uid) { return this.store.filter('exchange_connections', (c) => c.uid === uid).map((c) => this.publicView(c)); }
  count(uid) { return this.store.filter('exchange_connections', (c) => c.uid === uid).length; }

  // Add a key. `declaredNoWithdraw` is the user's confirmation, required only when the
  // exchange does not expose permissions (source:'declared'). Returns {ok, connection|error}.
  async add(uid, { exchange, label, apiKey, secret, passphrase, declaredNoWithdraw }) {
    const meta = metaFor(exchange);
    if (!meta) return { ok: false, error: 'Unknown exchange.' };
    if (!apiKey || !secret) return { ok: false, error: 'API key and secret are required.' };
    if (meta.needsPassphrase && !passphrase) return { ok: false, error: `${meta.name} requires a passphrase.` };
    // A connection is only ever used for LIVE trading. Refuse venues we can't really trade
    // (no real adapter) so a key is never "validated" against a simulator.
    if (!this.config.paperOnly && !(await liveSupported(exchange))) {
      return { ok: false, error: `${meta.name} isn't available for live trading yet — it's paper-only for now, so there's no need to connect a key.` };
    }

    const adapter = await makeAdapter(exchange, { apiKey, secret, passphrase }, { paperOnly: this.config.paperOnly });
    let v;
    try { v = await adapter.validateKey(); } catch (e) { return { ok: false, error: `Could not validate key: ${String(e && e.message || e)}` }; }
    if (!v.ok) return { ok: false, error: v.error || 'Key validation failed.' };

    const perm = v.permissions;
    // HARD RULE: reject any key with withdrawal enabled.
    if (perm.withdraw) return { ok: false, error: 'This API key has withdrawal/transfer permission enabled. Create a trade-only key with withdrawals disabled and try again.' };
    // Where permissions can't be read, require the user's explicit confirmation.
    if (perm.source === 'declared' && !declaredNoWithdraw) {
      return { ok: false, error: 'declare_required', needsDeclaration: true, instructions: `We can't read ${meta.name} key permissions automatically. Confirm you created a trade-only key with withdrawals disabled.` };
    }
    if (!perm.trade) return { ok: false, error: 'This key does not have trading permission. Enable spot trading (only) and try again.' };

    // Read the account balance now (we have the plaintext creds only here) so bots can be
    // capped to what the user actually holds. Best-effort — a read failure doesn't block.
    let balances = {};
    try { balances = this._trimBalances(await adapter.balance()); } catch { balances = {}; }

    const id = `xc_${randomToken(8)}`;
    const aad = `${uid}:${exchange}`;
    const enc = encryptSecret(JSON.stringify({ apiKey, secret, passphrase: passphrase || null }), {
      masterKeyB64: this.config.kmsMasterKey, keyId: this.config.kmsKeyId, aad,
    });
    const rec = {
      id, uid, exchange, label: label || meta.name, keyLast4: last4(apiKey),
      enc, permissions: { ...perm, fetchedAt: this.now() }, balances, balanceAt: this.now(),
      status: 'active', createdAt: this.now(),
    };
    await this.store.put('exchange_connections', id, rec);
    return { ok: true, connection: this.publicView(rec) };
  }

  async remove(uid, id) {
    const c = this.store.get('exchange_connections', id);
    if (!c || c.uid !== uid) return { ok: false, error: 'Not found.' };
    await this.store.del('exchange_connections', id);
    return { ok: true };
  }

  // Worker-only: decrypt and return live creds. Not exposed by any HTTP route.
  decryptCreds(id) {
    const c = this.store.get('exchange_connections', id);
    if (!c) return null;
    const aad = `${c.uid}:${c.exchange}`;
    const plain = JSON.parse(decryptSecret(c.enc, { masterKeysB64: this._masterKeys(), aad }));
    return { exchange: c.exchange, apiKey: plain.apiKey, secret: plain.secret, passphrase: plain.passphrase || undefined };
  }

  // Build a live adapter for a connection (worker use).
  async adapterFor(id, { paperOnly } = {}) {
    const creds = this.decryptCreds(id);
    if (!creds) return null;
    return makeAdapter(creds.exchange, creds, { paperOnly: paperOnly ?? this.config.paperOnly });
  }
}
