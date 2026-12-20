// Small HTTP helpers (Bots Pro's own copy — does not import the main app). Body reading
// (size-capped), cookies, JSON/redirect responses, security headers, first-party checks.
export function securityHeaders(config) {
  const h = {
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Referrer-Policy': 'strict-origin-when-cross-origin',
    'Cross-Origin-Opener-Policy': 'same-origin',
    'Permissions-Policy': 'geolocation=(), microphone=(), camera=()',
    // Self-contained app + GoAffPro affiliate SDK (loader + conversion) + PayPal SDK.
    'Content-Security-Policy':
      "default-src 'self'; img-src 'self' data: https:; style-src 'self' 'unsafe-inline'; " +
      "script-src 'self' 'unsafe-inline' https://api.goaffpro.com https://*.goaffpro.com https://www.paypal.com https://www.paypalobjects.com; " +
      "connect-src 'self' https://api.goaffpro.com https://*.goaffpro.com; frame-src https://www.paypal.com https://*.goaffpro.com; " +
      "frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
  };
  if (config.prod) h['Strict-Transport-Security'] = 'max-age=63072000; includeSubDomains; preload';
  return h;
}

export function readBody(req, maxBytes) {
  return new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > maxBytes) { reject(new Error('payload too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

export async function readJson(req, maxBytes) {
  const buf = await readBody(req, maxBytes);
  if (!buf.length) return {};
  let v;
  try { v = JSON.parse(buf.toString('utf8')); } catch { throw new Error('bad json'); }
  return v && typeof v === 'object' && !Array.isArray(v) ? v : {};
}
// Raw body (PayPal webhook signature verification needs the exact bytes).
export async function readRaw(req, maxBytes) { return (await readBody(req, maxBytes)).toString('utf8'); }

export function parseCookies(req) {
  const out = {};
  const raw = req.headers.cookie;
  if (!raw) return out;
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    try { out[part.slice(0, i).trim()] = decodeURIComponent(part.slice(i + 1).trim()); } catch { /* skip */ }
  }
  return out;
}

export function parseCookieValues(req, name) {
  const raw = req.headers.cookie;
  if (!raw) return [];
  const vals = [];
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    if (part.slice(0, i).trim() !== name) continue;
    const v = part.slice(i + 1).trim();
    try { vals.push(decodeURIComponent(v)); } catch { vals.push(v); }
  }
  return vals;
}

export function setCookie(res, name, value, { maxAgeMs, secure, httpOnly = true, sameSite = 'Lax', domain } = {}) {
  let c = `${name}=${encodeURIComponent(value)}; Path=/; SameSite=${sameSite}`;
  if (domain) c += `; Domain=${domain}`;
  if (httpOnly) c += '; HttpOnly';
  if (secure) c += '; Secure';
  if (maxAgeMs != null) c += `; Max-Age=${Math.floor(maxAgeMs / 1000)}`;
  appendHeader(res, 'Set-Cookie', c);
}

export function clearCookie(res, name, { secure, domain } = {}) {
  appendHeader(res, 'Set-Cookie', `${name}=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax${secure ? '; Secure' : ''}${domain ? `; Domain=${domain}` : ''}`);
}

function appendHeader(res, name, value) {
  const prev = res.getHeader(name);
  if (!prev) res.setHeader(name, value);
  else res.setHeader(name, Array.isArray(prev) ? [...prev, value] : [prev, value]);
}

export function json(res, status, obj, extraHeaders = {}) {
  const body = JSON.stringify(obj);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', ...extraHeaders });
  res.end(body);
}

export function html(res, status, body, extraHeaders = {}) {
  res.writeHead(status, { 'Content-Type': 'text/html; charset=utf-8', ...extraHeaders });
  res.end(body);
}

export function redirect(res, location, status = 302) { res.writeHead(status, { Location: location }); res.end(); }

// True for blockle.org and any first-party subdomain of it (incl. bots.blockle.org), plus
// localhost for dev. Used for the SSO redirect allowlist and CORS.
export function firstPartyOrigin(origin, apex) {
  if (!origin) return false;
  try {
    const o = new URL(origin);
    if (o.hostname === 'localhost' || o.hostname === '127.0.0.1') return true;
    return o.hostname === apex || o.hostname.endsWith('.' + apex);
  } catch { return false; }
}

export function sameOrigin(req, config) {
  const origin = req.headers.origin;
  if (!origin) return true; // non-browser / same-origin fetches may omit it; CSRF token still applies
  return firstPartyOrigin(origin, config.firstPartyApex);
}

export const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
