// Security primitives for Bots Pro. Node built-in crypto only — zero native deps.
// Envelope encryption for exchange API secrets (hard rule 6): a per-secret random DEK
// encrypts the plaintext with AES-256-GCM; the DEK is itself wrapped by the KEK (master
// key from env/KMS). Plaintext is produced only in the trading worker via decryptSecret,
// never logged, never returned by any endpoint. Only last4 is ever surfaced.
import crypto from 'node:crypto';

export function randomToken(bytes = 32) { return crypto.randomBytes(bytes).toString('base64url'); }
export function sha256(s) { return crypto.createHash('sha256').update(String(s), 'utf8').digest('hex'); }
export function sha256b(buf) { return crypto.createHash('sha256').update(buf).digest(); }

export function timingSafeEqualStr(a, b) {
  const ab = Buffer.from(String(a), 'utf8');
  const bb = Buffer.from(String(b), 'utf8');
  if (ab.length !== bb.length) { crypto.timingSafeEqual(ab, ab); return false; }
  return crypto.timingSafeEqual(ab, bb);
}

function keyBuf(b64) {
  const k = Buffer.from(String(b64 || ''), 'base64');
  if (k.length !== 32) throw new Error('KMS master key must be 32 bytes (base64)');
  return k;
}

// --- envelope encryption -------------------------------------------------------------------
// Returns an opaque JSON-serializable record. `aad` (e.g. "uid:exchange") binds the ciphertext
// to its owner so a swapped blob fails to authenticate.
export function encryptSecret(plaintext, { masterKeyB64, keyId = 'k1', aad = '' } = {}) {
  const kek = keyBuf(masterKeyB64);
  const dek = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', dek, iv, { authTagLength: 16 });
  if (aad) cipher.setAAD(Buffer.from(aad, 'utf8'));
  const ct = Buffer.concat([cipher.update(Buffer.from(String(plaintext), 'utf8')), cipher.final()]);
  const tag = cipher.getAuthTag();
  // wrap the DEK with the KEK
  const wiv = crypto.randomBytes(12);
  const wrap = crypto.createCipheriv('aes-256-gcm', kek, wiv, { authTagLength: 16 });
  const wct = Buffer.concat([wrap.update(dek), wrap.final()]);
  const wtag = wrap.getAuthTag();
  return {
    v: 1, keyId,
    dek: { iv: wiv.toString('base64'), ct: wct.toString('base64'), tag: wtag.toString('base64') },
    iv: iv.toString('base64'), ct: ct.toString('base64'), tag: tag.toString('base64'),
    aad: aad || undefined,
  };
}

// Decrypt. Accepts a list of candidate master keys (current + prev) to allow rotation.
export function decryptSecret(rec, { masterKeysB64 = [], aad = '' } = {}) {
  if (!rec || rec.v !== 1) throw new Error('bad secret record');
  const wiv = Buffer.from(rec.dek.iv, 'base64');
  const wct = Buffer.from(rec.dek.ct, 'base64');
  const wtag = Buffer.from(rec.dek.tag, 'base64');
  let dek = null, lastErr = null;
  for (const b64 of masterKeysB64) {
    if (!b64) continue;
    try {
      const kek = keyBuf(b64);
      const unwrap = crypto.createDecipheriv('aes-256-gcm', kek, wiv, { authTagLength: 16 });
      unwrap.setAuthTag(wtag);
      dek = Buffer.concat([unwrap.update(wct), unwrap.final()]);
      break;
    } catch (e) { lastErr = e; }
  }
  if (!dek) throw new Error('could not unwrap DEK with any master key');
  const iv = Buffer.from(rec.iv, 'base64');
  const ct = Buffer.from(rec.ct, 'base64');
  const tag = Buffer.from(rec.tag, 'base64');
  const decipher = crypto.createDecipheriv('aes-256-gcm', dek, iv, { authTagLength: 16 });
  const useAad = aad || rec.aad || '';
  if (useAad) decipher.setAAD(Buffer.from(useAad, 'utf8'));
  decipher.setAuthTag(tag);
  return Buffer.concat([decipher.update(ct), decipher.final()]).toString('utf8');
}

export function last4(s) { const t = String(s || ''); return t.length <= 4 ? t : t.slice(-4); }

// --- signed, short-lived tokens (entitlement API, SSO handoff) -----------------------------
// Compact signed token: base64url(json).base64url(hmac). Carries its own exp.
export function signToken(payload, secret, ttlMs) {
  const body = { ...payload, exp: Date.now() + ttlMs };
  const b = Buffer.from(JSON.stringify(body), 'utf8').toString('base64url');
  const sig = crypto.createHmac('sha256', secret).update(b).digest('base64url');
  return `${b}.${sig}`;
}

export function verifyToken(token, secret) {
  const [b, sig] = String(token || '').split('.');
  if (!b || !sig) return null;
  const expect = crypto.createHmac('sha256', secret).update(b).digest('base64url');
  if (!timingSafeEqualStr(sig, expect)) return null;
  let body;
  try { body = JSON.parse(Buffer.from(b, 'base64url').toString('utf8')); } catch { return null; }
  if (!body || typeof body.exp !== 'number' || Date.now() > body.exp) return null;
  return body;
}

// Idempotent client order id: deterministic from (botId, intentKey). Same intent → same id,
// so a retry never double-places. Prefixed so it's recognizable on the exchange.
export function clientOrderId(botId, intentKey) {
  const h = crypto.createHash('sha256').update(`${botId}|${intentKey}`).digest('hex').slice(0, 24);
  return `bp_${h}`;
}

export function safeNow() { return Date.now(); }
