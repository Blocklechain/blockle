// Blockle accounts service — auth, 2FA, sessions, zero-knowledge wallet backup, PayPal paid
// tier, support tickets, and a role-gated admin surface. Non-custodial: the server never holds
// a key/seed/plaintext wallet — /backup stores opaque client-encrypted ciphertext only.
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { config, resolveSecrets } from './config.js';
import { Store } from './store.js';
import { Sessions } from './sessions.js';
import { RateLimiter } from './ratelimit.js';
import { makeMailer } from './email.js';
import { makePaypal, entitlementFromEvent } from './paypal.js';
import { makeAppleStore, makeGoldVerifier, makeGoogleStore, productTier } from './iap.js';
import { makeBacktester } from './backtest.js';
import { makeMoonpay } from './moonpay.js';
import { makeLiquidity } from './liquidity.js';
import { makeDrip } from './drip.js';
import { settleSwap, liquidityMainnet, settleableCoins } from './liquidity_relayer.js';
import { solRpcSender } from './liquidity_sol.js';
import { rpcSenderFor } from './liverunner.js';
import { makePrices } from './prices.js';
import { makeBotDelegations } from './botdelegate.js';
import { MAINNET_CHAIN_IDS, mainnetEnabled } from './liveexec.js';
import { runOnce as liveRunOnce } from './liverunner.js';
import {
  hashPassword, verifyPassword, randomToken, sha256, timingSafeEqualStr,
  totpSecret, totpVerify, totpUri, genRecoveryCodes, safeNow,
} from './crypto.js';
import {
  securityHeaders, readJson, readBody, parseCookies, parseCookieValues, setCookie, clearCookie,
  json, html, redirect, sameOrigin, firstPartyOrigin, EMAIL_RE,
} from './http.js';
import { renderPage } from './pages.js';
import { makeChain } from './chain.js';
import { newBot, botView, step as botStep, BOT_TYPES } from './bots.js';
import { CURATED_DAPPS, CURATED_DAPP_IDS } from './dapps.js';
import { makeGameMarket } from './gamemarket.js';
import { trafficReport } from './traffic.js';
import {
  ORG_ROLES, INVITABLE_ROLES, ROLE_CAPS, roleHasCap, validateKybInput, slugify,
  makeKybTriage, defaultOllamaLlm, decideKybStatus, canPublish, publishEligibility,
  CANNABIS_TERMS_VERSION,
} from './orgs.js';

const SESSION_COOKIE = 'blk_sess';
const APP_JS = fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), '../public/app.js'), 'utf8');
// A fixed dummy hash to verify against when an account is absent, so login/register response
// time does not reveal whether an email exists (constant-work path).
const DUMMY_HASH = hashPassword(randomToken(16));

export function createApp(overrides = {}) {
  resolveSecrets();
  const cfg = { ...config, ...overrides.config };
  const now = overrides.now || safeNow;
  const store = overrides.store || new Store(cfg.dataDir);
  const sessions = new Sessions(store, cfg, now);
  const mailer = overrides.mailer || makeMailer(cfg);
  const paypal = overrides.paypal || makePaypal(cfg, overrides.paypalDeps);
  const appleStore = overrides.appleStore || makeAppleStore(cfg, overrides.appleDeps);
  const backtester = overrides.backtester || makeBacktester(overrides.backtestDeps);
  const moonpay = overrides.moonpay || makeMoonpay(process.env);
  // One RPC factory for the liquidity layer: 'solana' → the Solana sender, an
  // EVM chainId → the EVM sender. Used for REAL hot-wallet balance reads (and the
  // same shape the settle route uses).
  const liqRpcFor = (chainId) => chainId === 'solana'
    ? solRpcSender(process.env.SOLANA_RPC || 'https://solana-rpc.publicnode.com')
    : rpcSenderFor(chainId);
  const prices = overrides.prices || makePrices({});
  // KYB AI-assisted triage. The triage runs on the SELF-HOSTED, on-infra LLM (blockle-agent
  // via Ollama, loopback) so merchant data never leaves the box. It is ADVISORY ONLY — the gate
  // decision is made by decideKybStatus() in code, never by the model. Fully injectable for
  // tests (overrides.kybTriage) and offline (overrides.kybLlm). Fails closed when unavailable.
  const kybModel = process.env.ACCOUNTS_KYB_MODEL || 'blockle-agent';
  const kybTriage = overrides.kybTriage || makeKybTriage({
    llm: overrides.kybLlm || defaultOllamaLlm({
      url: process.env.ACCOUNTS_KYB_LLM_URL || 'http://127.0.0.1:11434',
      model: kybModel,
      timeoutMs: +(process.env.ACCOUNTS_KYB_TIMEOUT_MS || 20000),
    }),
    model: kybModel,
    now,
  });
  const inviteTtlMs = +(process.env.ACCOUNTS_INVITE_TTL_MS || 7 * 24 * 60 * 60 * 1000);
  // SERVER-SIDE PRICE SOURCE for the liquidity curve.
  //
  // quote() used to take the coin's USD price from the REQUEST. On the buy path
  // the dollars in are `amountIn * coinUsd`, so a dust input with an asserted
  // astronomical price minted any figure the caller wanted: 1e-19 SOL bought
  // 49,918.44927956 BLOCK in block 86,030. The price is now ours, resolved
  // here and cached inside the module.
  //
  // Declared ABOVE `liquidity` on purpose -- it used to come two lines after,
  // and passing a closure over a not-yet-initialised const would be a
  // temporal-dead-zone error waiting for the first cache refresh.
  const liquidity = overrides.liquidity || makeLiquidity({
    store, env: process.env, now, chainBase: cfg.chainApiBase, rpcFor: liqRpcFor,
    priceFor: async (sym) => {
      const m = await prices.resolve([{ chain: '', kind: 'native', symbol: sym }]);
      return m[':native:' + String(sym).toUpperCase()] ?? Object.values(m)[0] ?? null;
    },
  });
  const drip = overrides.drip || makeDrip({ store, env: process.env, now, chainBase: cfg.chainApiBase });
  // Ephemeral server-side bot-delegation registry (Stage 1: lifecycle only, no
  // key material). In-memory → a restart fail-closes every delegation.
  const botDelegations = overrides.botDelegations || makeBotDelegations({});
  const googleStore = overrides.googleStore || makeGoogleStore(cfg, overrides.googleDeps);
  const chain = overrides.chain || makeChain(cfg, overrides.chainDeps || {});
  let lastKnownPrice = null; // latest BLOCK price for paper-bot marking (best-effort)
  const loginIpRl = new RateLimiter({ windowMs: cfg.rateWindowMs, max: cfg.maxLoginPerIp, lockoutBaseMs: cfg.lockoutBaseMs, lockThreshold: 10 }, now);
  const acctRl = new RateLimiter({ windowMs: cfg.rateWindowMs, max: cfg.maxLoginPerAccount, lockoutBaseMs: cfg.lockoutBaseMs, lockThreshold: 4 }, now);
  // Per-recipient cap so register/reset can't be used to mail-bomb an address.
  const mailRl = new RateLimiter({ windowMs: cfg.rateWindowMs, max: 5, lockoutBaseMs: cfg.lockoutBaseMs }, now);
  // Liquidity /settle is POLLED by wallets (every ~15 s per pending swap, plus an
  // auto-resume on app open), so it gets its own generous window — sharing the
  // 30-per-15-min login limiter starved the polling and left swaps un-settled.
  const liqSettleRl = new RateLimiter({ windowMs: 60 * 1000, max: 120, lockoutBaseMs: 0 }, now);

  const emailIndex = {
    get: (email) => store.get('emails', email.toLowerCase()),
    set: (email, uid) => store.put('emails', email.toLowerCase(), uid),
    del: (email) => store.del('emails', email.toLowerCase()),
  };
  // Unique, public usernames (the @handle shown across the site + social). 3–20 chars a–z0–9_.
  const USERNAME_RE = /^[a-z0-9_]{3,20}$/;
  const usernameIndex = {
    get: (n) => store.get('usernames', String(n).toLowerCase()),
    set: (n, uid) => store.put('usernames', String(n).toLowerCase(), uid),
    del: (n) => store.del('usernames', String(n).toLowerCase()),
  };
  const userByEmail = (email) => {
    const uid = emailIndex.get(email || '');
    return uid ? store.get('users', uid) : null;
  };

  // --- admin seed ---------------------------------------------------------------------------
  async function ensureAdmin() {
    if (!cfg.adminEmail || !cfg.adminPassword) return;
    if (emailIndex.get(cfg.adminEmail)) return;
    const uid = randomToken(9);
    await store.put('users', uid, {
      id: uid, email: cfg.adminEmail, pwHash: hashPassword(cfg.adminPassword),
      verified: true, role: 'admin', createdAt: now(),
      totpEnabled: false, totpSecret: null, recoveryHashes: [],
      sub: { active: false, subId: null, plan: null },
    });
    await emailIndex.set(cfg.adminEmail, uid);
  }

  // --- helpers ------------------------------------------------------------------------------
  // Trust ONLY the right-most X-Forwarded-For hop — the one our own nginx appends via
  // $proxy_add_x_forwarded_for. The left-most values are attacker-controlled and must never be
  // used for rate-limit/lockout keys (else XFF spoofing defeats every per-IP control).
  function clientIp(req) {
    const xff = req.headers['x-forwarded-for'];
    if (xff) {
      const parts = String(xff).split(',').map((s) => s.trim()).filter(Boolean);
      if (parts.length) return parts[parts.length - 1];
    }
    return (req.socket.remoteAddress || '').trim();
  }
  async function currentSession(req) {
    // Native wallet clients authenticate with a bearer token (the session id) instead of the
    // browser cookie, since the SameSite=Lax cookie won't ride cross-site fetches.
    const authz = req.headers['authorization'];
    if (authz && /^Bearer\s+/i.test(authz)) {
      const id = authz.replace(/^Bearer\s+/i, '').trim();
      const sess = await sessions.get(id);
      if (!sess) return null;
      await sessions.touch(id);
      return { id, viaBearer: true, ...sess };
    }
    // The cookie name can appear more than once — a stale host-only blk_sess sent
    // alongside the newer Domain=.blockle.org one. Header order is browser-defined, so
    // try every value and use the first that resolves to a live session (otherwise a
    // stale duplicate wins and the user bounces back to the login screen).
    for (const id of parseCookieValues(req, SESSION_COOKIE)) {
      const sess = await sessions.get(id);
      if (sess) {
        await sessions.touch(id);
        return { id, viaBearer: false, ...sess };
      }
    }
    return null;
  }
  function requireCsrf(req, sess) {
    if (!sameOrigin(req, cfg)) return false;
    const token = req.headers['x-csrf-token'];
    return sessions.checkCsrf(sess, token);
  }
  // The single entitlement decision, folding a paid subscription AND a running free trial into
  // one effective tier. `active` keeps its strict meaning (a paid, verified subscription); a
  // trial grants `trialTier` until `trialEnd`. EVERY consumer (gas-sponsor, the clients' bot
  // gate) must read `entitledTier`, never `active`+`tier` alone, or trials won't unlock anything.
  // How many LIVE (real-money) bots a tier may run at once. Free gets 1, Copilot 3, Pro
  // unlimited (-1). Paper/Arena bots are never capped. The clients enforce this cap in their
  // armLive gate; the server exposes it so every wallet shows the same number.
  // BLOCKLE ALIEN IS FREE: every account is Blockle Alien Pro — unlimited live
  // bots, nothing sold. `paid` keeps its honest meaning (a real, verified
  // subscription) so money-adjacent perks (the gas sponsor) can still tell the
  // difference; nothing gates features on it anymore.
  const entitlement = (sub) => {
    sub = sub || {};
    return {
      entitledTier: 'copilot_pro', liveBotLimit: -1,
      paid: !!(sub.active && sub.tier && sub.tier !== 'free'),
      trialActive: false, trialEnd: sub.trialEnd || null,
    };
  };
  const subView = (sub) => {
    const e = entitlement(sub);
    return { ...(sub || { active: false }), entitledTier: e.entitledTier, liveBotLimit: e.liveBotLimit, trialActive: e.trialActive, trialEnd: e.trialEnd };
  };
  const publicUser = (u) => u && ({
    id: u.id, email: u.email, username: u.username || null, verified: u.verified, role: u.role, createdAt: u.createdAt || null,
    totpEnabled: !!u.totpEnabled, recoveryLeft: (u.recoveryHashes || []).length,
    sub: subView(u.sub), onboarded: !!u.onboarded,
  });

  // Best-effort read of the user's social profile (handle/karma/BLOCK) from the social store.
  function socialProfile(uid) {
    try {
      const raw = fs.readFileSync(path.join(cfg.socialDataDir, 'profiles.json'), 'utf8');
      const p = JSON.parse(raw)[uid];
      return p ? { handle: p.handle, karma: p.karma, blockUnits: p.blockUnits } : null;
    } catch { return null; }
  }

  // --- handlers -----------------------------------------------------------------------------
  const routes = [];
  const on = (method, re, fn) => routes.push({ method, re, fn });

  on('POST', /^\/account\/api\/register$/, async (req, res) => {
    if (!sameOrigin(req, cfg)) return json(res, 403, { error: 'origin' });
    if (!loginIpRl.allow('reg:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 64 * 1024);
    const email = String(b.email || '').toLowerCase().trim();
    const password = String(b.password || '');
    if (!EMAIL_RE.test(email) || password.length < 10)
      return json(res, 400, { error: 'Enter a valid email and a password of at least 10 characters.' });
    // Optional username — public + unique, so (unlike email) a collision is safe to report.
    const username = b.username != null ? String(b.username).toLowerCase().trim() : '';
    if (username) {
      if (!USERNAME_RE.test(username)) return json(res, 400, { error: 'Username must be 3–20 chars: letters, numbers, underscore.' });
      if (usernameIndex.get(username)) return json(res, 409, { error: 'That username is taken.' });
    }
    // Always hash (even if the account exists) so timing can't reveal account existence.
    const pwHash = hashPassword(password);
    // Generic success even if the email exists — never reveal account existence.
    if (!userByEmail(email)) {
      const uid = randomToken(9);
      await store.put('users', uid, {
        id: uid, email, username: username || null, pwHash, verified: false, role: 'user',
        createdAt: now(), totpEnabled: false, totpSecret: null, recoveryHashes: [],
        sub: { active: false, subId: null, plan: null },
      });
      await emailIndex.set(email, uid);
      if (username) await usernameIndex.set(username, uid);
      const token = randomToken(32);
      await store.put('tokens', sha256(token), { type: 'verify', uid, exp: now() + cfg.tokenTtlMs });
      const url = `${cfg.publicOrigin}/account/verify?token=${token}`;
      if (mailRl.allow('mail:' + email))
        await mailer.send({ to: email, subject: 'Verify your Blockle account',
          text: `Confirm your email to finish signing up:\n\n${url}\n\nThis link expires in 15 minutes. If you didn't request this, ignore it.` });
    }
    return json(res, 200, { ok: true, message: 'If that email is new, a verification link is on its way.' });
  });

  on('GET', /^\/account\/api\/verify$/, async (req, res, url) => {
    const token = url.searchParams.get('token') || '';
    const rec = store.get('tokens', sha256(token));
    if (!rec || rec.type !== 'verify' || rec.exp < now()) return json(res, 400, { error: 'Invalid or expired link.' });
    await store.del('tokens', sha256(token));
    await store.update('users', rec.uid, (u) => { if (u) u.verified = true; return u; });
    return json(res, 200, { ok: true });
  });

  on('POST', /^\/account\/api\/login$/, async (req, res) => {
    if (!sameOrigin(req, cfg)) return json(res, 403, { error: 'origin' });
    const ip = clientIp(req);
    if (loginIpRl.lockedFor('ip:' + ip) || !loginIpRl.allow('login:' + ip)) return json(res, 429, { error: 'Too many attempts. Try again later.' });
    const b = await readJson(req, 64 * 1024);
    const email = String(b.email || '').toLowerCase().trim();
    const acctKey = 'acct:' + email;
    if (acctRl.lockedFor(acctKey)) return json(res, 429, { error: 'Too many attempts. Try again later.' });
    const u = userByEmail(email);
    // Always run scrypt (against a dummy hash when absent) so timing can't enumerate accounts.
    const ok = verifyPassword(String(b.password || ''), u ? u.pwHash : DUMMY_HASH) && !!u;
    if (!ok) { acctRl.recordFailure(acctKey); loginIpRl.recordFailure('ip:' + ip); return json(res, 401, { error: 'Email or password is incorrect.' }); }
    if (!u.verified) return json(res, 403, { error: 'Please verify your email first — check your inbox.' });
    if (u.totpEnabled) {
      const code = String(b.totp || '');
      const recoveryOk = await tryRecovery(u, code);
      if (!totpVerify(u.totpSecret, code, now()) && !recoveryOk)
        { acctRl.recordFailure(acctKey); return json(res, 401, { error: '2fa', message: 'Enter your 6-digit code.' }); }
    }
    acctRl.reset(acctKey);
    const { id, csrf } = await sessions.create(u.id, { ip, ua: req.headers['user-agent'] });
    // migrating to a Domain-scoped cookie? drop any stale host-only blk_sess first so the
    // browser doesn't keep sending two values for the same name.
    if (cfg.cookieDomain) clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure });
    setCookie(res, SESSION_COOKIE, id, { maxAgeMs: cfg.sessionAbsoluteMs, secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    const resp = { ok: true, csrf, user: publicUser(u) };
    // Native wallet clients (not browsers) get the session id as a bearer token. Browsers never
    // send this header, so the token stays out of any JS-readable response in the web context.
    if (req.headers['x-blockle-client']) resp.token = id;
    return json(res, 200, resp);
  });

  // Atomic check-and-consume: the membership test and removal happen inside the same store.update
  // so two concurrent logins can't both spend one recovery code.
  async function tryRecovery(u, code) {
    const h = sha256(code);
    let consumed = false;
    await store.update('users', u.id, (x) => {
      if (!x || !(x.recoveryHashes || []).includes(h)) return undefined; // no change
      x.recoveryHashes = x.recoveryHashes.filter((v) => v !== h);
      consumed = true;
      return x;
    });
    return consumed;
  }

  on('POST', /^\/account\/api\/logout$/, async (req, res) => {
    const sess = await currentSession(req);
    if (sess && requireCsrf(req, sess)) await sessions.destroy(sess.id);
    clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    return json(res, 200, { ok: true });
  });

  on('POST', /^\/account\/api\/onboarded$/, authed(async (req, res, { u }) => {
    await store.update('users', u.id, (x) => { if (x) x.onboarded = true; return x; });
    return json(res, 200, { ok: true });
  }));

  // Per-account game-character storage (Blockle Quest). The character is an opaque client blob;
  // the server only bounds its size and persists it on the user record — same store/save path
  // as every other account field.
  on('GET', /^\/account\/api\/game\/character$/, authed((req, res, { u }) =>
    json(res, 200, { character: u.gameCharacter ?? null, deleted: !!u.blocklingsDeleted })));

  on('PUT', /^\/account\/api\/game\/character$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 32 * 1024).catch(() => ({}));
    const character = b.character;
    if (!character || typeof character !== 'object' || Array.isArray(character))
      return json(res, 400, { error: 'Character must be an object.' });
    if (JSON.stringify(character).length > 16384)
      return json(res, 400, { error: 'Character too large.' });
    await store.update('users', u.id, (x) => { if (x) x.gameCharacter = character; return x; });
    return json(res, 200, { ok: true });
  }));

  // ---- Mining Simulator saves -------------------------------------------------------------
  // Blockle Accounts is the save system for the Mining Simulator: one save per account in the
  // `simSaves` collection. Unlike gameCharacter (an opaque CLIENT blob) a simulator save carries
  // paid entitlements and a real BLOCK balance, so the browser may only READ it. Writes come from
  // the simulator SERVER alone: loopback socket, not relayed through nginx, shared bearer secret.
  const simService = (req) => {
    const want = 'Bearer ' + cfg.simServiceToken, got = String(req.headers.authorization || '');
    const ra = req.socket.remoteAddress || '';
    return !!cfg.simServiceToken && (ra === '127.0.0.1' || ra === '::1' || ra === '::ffff:127.0.0.1')
      && !req.headers['x-forwarded-for'] && !req.headers['x-real-ip']
      && got.length === want.length && crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want));
  };
  on('GET', /^\/account\/api\/internal\/sim\/saves$/, (req, res) => {
    if (!simService(req)) return json(res, 404, { error: 'not found' });
    return json(res, 200, { saves: Object.fromEntries(store.entries('simSaves')) });
  });
  on('PUT', /^\/account\/api\/internal\/sim\/saves\/([A-Za-z0-9_-]{1,80})$/, async (req, res, url, m) => {
    if (!simService(req)) return json(res, 404, { error: 'not found' });
    const b = await readJson(req, 512 * 1024);
    const save = b.save;
    if (!save || typeof save !== 'object' || Array.isArray(save) || save.uid !== m[1] || !Number.isInteger(save.rev))
      return json(res, 400, { error: 'bad save' });
    if (!store.get('users', m[1])) return json(res, 404, { error: 'no such account' });
    let stale = false;
    await store.update('simSaves', m[1], (cur) => {
      if (cur && cur.rev > save.rev) { stale = true; return undefined; } // never roll a save back
      return save;
    });
    return stale ? json(res, 409, { error: 'stale', rev: store.get('simSaves', m[1]).rev }) : json(res, 200, { ok: true, rev: save.rev });
  });
  // The signed-in player's own save, read-only (account dashboard / other Blockle apps).
  on('GET', /^\/account\/api\/game\/simulator$/, authed((req, res, { u }) =>
    json(res, 200, { save: store.get('simSaves', u.id) })));

  // SOFT delete — flags the Blockling hidden but PRESERVES the account +
  // gameCharacter so it can be restored from the account dashboard. Never
  // removes data; the "Restore my Blockling" button clears the flag.
  on('POST', /^\/account\/api\/game\/blocklings\/delete$/, authed(async (req, res, { u }) => {
    await store.update('users', u.id, (x) => {
      if (x) { x.blocklingsDeleted = true; x.blocklingsDeletedAt = now(); }
      return x;
    });
    return json(res, 200, { ok: true });
  }));

  on('POST', /^\/account\/api\/game\/blocklings\/restore$/, authed(async (req, res, { u }) => {
    await store.update('users', u.id, (x) => {
      if (x) { delete x.blocklingsDeleted; delete x.blocklingsDeletedAt; }
      return x;
    });
    return json(res, 200, { ok: true });
  }));

  // --- Blocklings GOLD (IAP-only premium currency) --------------------------------------------
  // Server-authoritative ledger: `goldBalance` (non-negative int) on the user record. GOLD is
  // NEVER earned in-game, never cashed out, and there is no gold->crypto bridge — the only
  // credit path is a validated Apple IAP receipt, the only debit path is /spend (market/vendor).
  const GOLD_SKUS = {
    gold_100: { gold: 100, usd: 0.99 },
    gold_550: { gold: 550, usd: 4.99 },
    gold_1200: { gold: 1200, usd: 9.99 },
    gold_2600: { gold: 2600, usd: 19.99 },
  };
  // Blocklings is its own app — GOLD receipts must come from ITS bundle, not the wallet's.
  const GOLD_BUNDLE_ID = 'org.blockle.blocklings';
  // Verifies a GOLD consumable receipt with Apple (prod -> 21007 -> sandbox). Injectable so
  // tests never hit the network, same as overrides.gameMarketFetch / overrides.paypalDeps.
  const goldVerifier = overrides.goldVerifier || makeGoldVerifier(overrides.goldDeps);
  const goldOf = (u2) => (Number.isSafeInteger(u2?.goldBalance) && u2.goldBalance >= 0 ? u2.goldBalance : 0);
  // A StoreKit payload is a base64 app receipt or a JWS (base64url segments joined by dots).
  // This is a STRUCTURAL check only — it proves shape, never authenticity.
  const RECEIPT_RE = /^[A-Za-z0-9+/=._-]+$/;

  on('GET', /^\/account\/api\/game\/gold$/, authed((req, res, { u }) =>
    json(res, 200, { balance: goldOf(u) })));

  // Credit GOLD from an Apple IAP. The receipt is verified with APPLE (verifyReceipt, prod ->
  // 21007 -> sandbox for TestFlight) before any crediting; this service only applies policy:
  //   status===0, receipt.bundle_id===GOLD_BUNDLE_ID, in_app entries matching the claimed sku,
  //   and ONE CREDIT PER transaction_id EVER (goldTxns claim — same idiom as gamemarket's
  //   gameMarketTxs txid guard). Crediting stays hard-gated behind APPLE_IAP_ENABLED
  //   (cfg.appleIapEnabled); off -> 503, and on Apple unreachable/timeout -> 502 with NO credit
  //   (never credit on uncertainty — the client retries with the same receipt, replay-safe).
  on('POST', /^\/account\/api\/game\/gold\/iap$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 512 * 1024).catch(() => ({}));
    const sku = String(b.sku || '');
    const def = GOLD_SKUS[sku];
    if (!def) return json(res, 400, { ok: false, error: 'Unknown SKU.' });
    const receipt = typeof b.receipt === 'string' ? b.receipt : '';
    if (receipt.length < 32 || receipt.length > 400 * 1024 || !RECEIPT_RE.test(receipt))
      return json(res, 400, { ok: false, error: 'Malformed receipt.' });
    if (!cfg.appleIapEnabled) return json(res, 503, { error: 'IAP not configured' });

    let v;
    try { v = await goldVerifier(receipt); }
    catch { return json(res, 502, { ok: false, error: 'Apple unreachable — nothing was credited. Please retry.' }); }
    if (!v || v.status !== 0)
      return json(res, 400, { ok: false, error: `Receipt rejected by Apple (status ${v ? v.status : 'unknown'}).` });
    if (!v.receipt || v.receipt.bundle_id !== GOLD_BUNDLE_ID)
      return json(res, 400, { ok: false, error: 'Receipt is for a different app.' });
    const entries = (Array.isArray(v.receipt.in_app) ? v.receipt.in_app : [])
      .filter((it) => it && it.product_id === sku && typeof it.transaction_id === 'string' && it.transaction_id);
    if (!entries.length)
      return json(res, 400, { ok: false, error: 'Receipt contains no purchase of this SKU.' });
    const env = v.environment === 'sandbox' ? 'sandbox' : 'production';

    // Replay guard + credit as ONE atomic store txn: claim each new transaction_id in
    // `goldTxns` and credit the balance together — a crash can't claim without crediting.
    const out = await store.txn((t) => {
      const x = t.get('users', u.id);
      if (!x) throw new Error('user gone'); // rolls back — nothing claimed
      let fresh = 0;
      for (const it of entries) {
        const key = `apple:${it.transaction_id}`;
        if (t.get('goldTxns', key)) continue; // already credited, ever — skip
        t.set('goldTxns', key, { uid: u.id, sku, gold: def.gold, env, at: now() });
        fresh++;
      }
      if (!fresh) return { already: true };
      x.goldBalance = goldOf(x) + def.gold * fresh;
      t.set('users', u.id, x);
      return { balance: x.goldBalance, credited: def.gold * fresh };
    }).catch(() => null);
    if (!out) return json(res, 401, { error: 'auth' });
    if (out.already) return json(res, 409, { ok: false, error: 'Transaction already credited.' });
    return json(res, 200, { ok: true, credited: out.credited, balance: out.balance });
  }));

  // Credit GOLD from a PayPal one-time Order (web + sideloaded Android, where there is no
  // StoreKit). TWO steps, both authed: /create mints a CAPTURE order for the SKU's exact USD
  // price; /capture captures it and credits — but ONLY after re-verifying, server-side, that
  // the captured amount+currency match the SKU and that custom_id binds the order to THIS user
  // and sku. One credit per capture_id EVER (goldTxns `paypal:<id>` claim, same guard as Apple).
  // Crediting is gated behind PayPal being configured; it fails closed otherwise. iOS keeps
  // using StoreKit — Apple requires IAP for digital goods in-app; PayPal is web/Android only.
  on('POST', /^\/account\/api\/game\/gold\/paypal\/create$/, authed(async (req, res, { u }) => {
    if (paypal.disabled) return json(res, 503, { error: 'PayPal is not configured.' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const sku = String(b.sku || '');
    const def = GOLD_SKUS[sku];
    if (!def) return json(res, 400, { error: 'Unknown SKU.' });
    try {
      // The return page reads sku from the URL to call capture; tampering is
      // harmless — capture re-checks the captured amount and that custom_id
      // binds the order to this user+sku, so a swapped sku is rejected there.
      const ret = `${cfg.publicOrigin}/blocklings/gold-return.html?sku=${encodeURIComponent(sku)}`;
      const order = await paypal.createOrder({
        userId: u.id, sku, usd: def.usd,
        returnUrl: ret, cancelUrl: `${ret}&cancel=1`,
      });
      return json(res, 200, { orderId: order.id, approveUrl: order.approveUrl });
    } catch { return json(res, 502, { error: 'Could not start PayPal checkout. Please try again.' }); }
  }));

  on('POST', /^\/account\/api\/game\/gold\/paypal\/capture$/, authed(async (req, res, { u }) => {
    if (paypal.disabled) return json(res, 503, { error: 'PayPal is not configured.' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const sku = String(b.sku || '');
    const orderId = String(b.orderId || '');
    const def = GOLD_SKUS[sku];
    if (!def) return json(res, 400, { ok: false, error: 'Unknown SKU.' });
    if (!orderId || orderId.length > 64) return json(res, 400, { ok: false, error: 'Missing order id.' });

    let cap;
    try { cap = await paypal.captureOrder(orderId); }
    catch { return json(res, 502, { ok: false, error: 'PayPal unreachable — nothing was credited. Please retry.' }); }
    if (!cap || !cap.ok || !cap.captureId)
      return json(res, 400, { ok: false, error: `PayPal did not complete the payment (${cap ? cap.status || cap.error : 'unknown'}).` });
    // Re-verify the money server-side: exact price, USD, and bound to THIS user+sku.
    if (cap.currency !== 'USD' || Number(cap.amount) !== Number(def.usd.toFixed(2)))
      return json(res, 400, { ok: false, error: 'Captured amount does not match the SKU.' });
    if (cap.custom && cap.custom !== `${u.id}:${sku}`)
      return json(res, 400, { ok: false, error: 'This payment belongs to a different order.' });

    const out = await store.txn((t) => {
      const x = t.get('users', u.id);
      if (!x) throw new Error('user gone');
      const key = `paypal:${cap.captureId}`;
      if (t.get('goldTxns', key)) return { already: true };
      t.set('goldTxns', key, { uid: u.id, sku, gold: def.gold, env: cfg.paypalEnv, at: now() });
      x.goldBalance = goldOf(x) + def.gold;
      t.set('users', u.id, x);
      return { balance: x.goldBalance, credited: def.gold };
    }).catch(() => null);
    if (!out) return json(res, 401, { error: 'auth' });
    if (out.already) return json(res, 409, { ok: false, error: 'This payment was already credited.' });
    return json(res, 200, { ok: true, credited: out.credited, balance: out.balance });
  }));

  // Debit GOLD (marketplace/vendor purchases). Atomic read-modify-write under the store
  // queue; rejects non-positive / non-integer amounts and never lets the balance go negative.
  on('POST', /^\/account\/api\/game\/gold\/spend$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const amount = b.amount;
    if (!Number.isSafeInteger(amount) || amount <= 0)
      return json(res, 400, { error: 'Amount must be a positive integer.' });
    const reason = String(b.reason || '').slice(0, 120);
    if (!reason) return json(res, 400, { error: 'A spend reason is required.' });
    let result = null;
    await store.update('users', u.id, (x) => {
      if (!x) return undefined;
      const bal = goldOf(x);
      if (bal < amount) { result = { ok: false, balance: bal }; return undefined; }
      x.goldBalance = bal - amount;
      result = { ok: true, balance: x.goldBalance };
      return x;
    });
    if (!result) return json(res, 401, { error: 'auth' });
    if (!result.ok) return json(res, 400, { error: 'Insufficient GOLD.', balance: result.balance });
    return json(res, 200, { ok: true, balance: result.balance });
  }));

  // --- Blocklings skill leaderboard -----------------------------------------------------------
  // Players report their skill levels (signed-in); the public board ranks everyone by a chosen
  // skill or by total level. Levels are clamped 1..999 and the name is sanitized server-side, so
  // nothing a client sends can poison the board beyond a plausible score + a clean display name.
  const BLK_SKILLS = ['attack','defense','archery','magic','vitality','mining','woodcutting','fishing','farming','herbalism','blacksmithing','cooking','alchemy','tailoring'];

  on('POST', /^\/account\/api\/game\/blocklings\/skills$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    const raw = b && typeof b.skills === 'object' && b.skills ? b.skills : {};
    const skills = {};
    let total = 0;
    for (const s of BLK_SKILLS) {
      const lv = Math.max(1, Math.min(999, Math.floor(Number(raw[s]) || 1)));
      skills[s] = lv; total += lv;
    }
    const name = (String(b.name || 'Adventurer').replace(/[^\w \-]/g, '').trim().slice(0, 18)) || 'Adventurer';
    await store.update('users', u.id, (x) => { if (!x) return undefined; x.blocklingsSkills = { name, skills, total, at: now() }; return x; });
    return json(res, 200, { ok: true, total });
  }));

  on('GET', /^\/account\/api\/game\/blocklings\/leaderboard$/, (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    let metric = 'total';
    try { metric = new URL(req.url, 'http://x').searchParams.get('metric') || 'total'; } catch {}
    if (metric !== 'total' && !BLK_SKILLS.includes(metric)) metric = 'total';
    const rows = [];
    for (const x of store.all('users')) {
      const bs = x && x.blocklingsSkills;
      if (!bs || !bs.skills) continue;
      const value = metric === 'total' ? bs.total : (bs.skills[metric] || 1);
      rows.push({ name: bs.name || 'Adventurer', value, total: bs.total, skills: bs.skills });
    }
    rows.sort((a, b) => b.value - a.value || b.total - a.total);
    rows.splice(100);
    return json(res, 200, { metric, skills: BLK_SKILLS, players: rows, generatedAt: now() });
  });

  // --- Blocklings player marketplace (listings + gold/crypto settlement) ----------------------
  // GOLD buys settle atomically server-side (one store.txn: debit buyer, credit seller, flip
  // the listing). CRYPTO buys are wallet-signed client-side to the seller's own address; the
  // server verifies BLOCK payments via the public explorer, and honestly marks ETH/SOL as
  // 'attested' (no verifier infra — never a fake 'verified'). See src/gamemarket.js.
  const gameMarket = overrides.gameMarket
    || makeGameMarket({ store, now, fetchFn: overrides.gameMarketFetch, chainBase: cfg.chainApiBase || cfg.publicOrigin });

  on('GET', /^\/account\/api\/game\/market$/, (req, res, url) => {
    const q = Object.fromEntries(url.searchParams);
    const out = gameMarket.browse(q);
    return json(res, out.status, out.data);
  });
  on('GET', /^\/account\/api\/game\/market\/mine$/, authed((req, res, { u }) => {
    const out = gameMarket.mine(u);
    return json(res, out.status, out.data);
  }));
  on('POST', /^\/account\/api\/game\/market\/list$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const out = await gameMarket.create(u, b);
    return json(res, out.status, out.data);
  }));
  on('POST', /^\/account\/api\/game\/market\/cancel$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const out = await gameMarket.cancel(u, String(b.id || ''));
    return json(res, out.status, out.data);
  }));
  on('POST', /^\/account\/api\/game\/market\/buy$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const out = await gameMarket.buyGold(u, String(b.id || ''));
    return json(res, out.status, out.data);
  }));
  on('POST', /^\/account\/api\/game\/market\/paid$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const out = await gameMarket.paid(u, String(b.id || ''), String(b.tx || ''));
    return json(res, out.status, out.data);
  }));
  on('POST', /^\/account\/api\/game\/market\/ack$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const out = await gameMarket.ack(u, String(b.id || ''));
    return json(res, out.status, out.data);
  }));

  on('GET', /^\/account\/api\/me$/, async (req, res) => {
    const sess = await currentSession(req);
    if (!sess) return json(res, 401, { error: 'auth' });
    const u = store.get('users', sess.uid);
    return json(res, 200, { user: publicUser(u), csrf: sess.csrf });
  });

  // --- Bots Pro (and other first-party apps) SSO bounce (ADDITIVE; see services/bots-pro) --
  // A first-party subdomain (e.g. the.blockle.org) sends users through the standard login with
  // ?next=/account/sso/continue?to=<first-party url>. Once the shared blk_sess (.blockle.org)
  // session is live, 302 to `to`; else bounce to login preserving `to`. `to` MUST be
  // first-party, so this is not an open redirect.
  on('GET', /^\/account\/sso\/continue$/, async (req, res, url) => {
    const to = url.searchParams.get('to') || '';
    let ok = false;
    try { const u = new URL(to); ok = (u.protocol === 'https:' || u.protocol === 'http:') && firstPartyOrigin(u.origin, cfg); } catch { ok = false; }
    if (!ok) return redirect(res, cfg.publicOrigin + '/account');
    const sess = await currentSession(req);
    if (!sess) return redirect(res, '/account/login?next=' + encodeURIComponent('/account/sso/continue?to=' + encodeURIComponent(to)));
    return redirect(res, to);
  });

  // Dashboard overview — non-secret account facts. Reveals backup COUNT/time (never ciphertext),
  // active-session count, and the linked social profile. Powers the expanded dashboard.
  on('GET', /^\/account\/api\/overview$/, authed(async (req, res, { u }) => {
    const bk = store.get('backups', u.id);
    const sessionCount = store.entries('sessions').filter(([, r]) => r.uid === u.id).length;
    return json(res, 200, {
      user: publicUser(u),
      hasBackup: !!(bk && bk.versions && bk.versions.length),
      backupCount: bk && bk.versions ? bk.versions.length : 0,
      lastBackupAt: bk && bk.versions && bk.versions[0] ? bk.versions[0].createdAt : null,
      lastBackupDevice: bk && bk.versions && bk.versions[0] && bk.versions[0].meta ? (bk.versions[0].meta.device || bk.versions[0].meta.app || null) : null,
      sessions: sessionCount,
      social: socialProfile(u.id),
    });
  }));

  // ===== Coinbase-style portfolio (non-custodial hosted vault) =============================
  const vaultMeta = (uid) => { const bk = store.get('backups', uid); return (bk && bk.versions && bk.versions[0] && bk.versions[0].meta) || {}; };

  on('GET', /^\/account\/api\/vault\/address$/, authed((req, res, { u }) => json(res, 200, { address: vaultMeta(u.id).address || null })));

  on('GET', /^\/account\/api\/vault\/balance$/, authed(async (req, res, { u }) => {
    const addr = vaultMeta(u.id).address;
    if (!addr) return json(res, 200, { address: null, balance: null, tokens: [], note: 'Back up your wallet to link its address.' });
    return json(res, 200, await chain.balance(addr));
  }));

  // The encrypted vault blob (session + 2FA) — the browser decrypts + signs locally; never here.
  on('GET', /^\/account\/api\/vault$/, authed(async (req, res, { u }) => {
    if (!require2fa(req, u)) return json(res, 403, u.totpEnabled ? { error: '2fa' } : { error: '2fa_setup_required' });
    const bk = store.get('backups', u.id);
    if (!bk || !bk.versions.length) return json(res, 404, { error: 'No vault stored.' });
    return json(res, 200, { latest: bk.versions[0] });
  }));

  // Relay an opaque, client-SIGNED raw transaction. The server forwards bytes; it cannot sign.
  on('POST', /^\/account\/api\/vault\/broadcast$/, authed(async (req, res) => {
    const b = await readJson(req, 256 * 1024);
    const rawtx = String(b.rawtx || '');
    if (!rawtx || !/^[A-Za-z0-9+/=_-]+$/.test(rawtx)) return json(res, 400, { error: 'Invalid transaction.' });
    try { return json(res, 200, { ok: true, result: await chain.broadcast(rawtx) }); }
    catch { return json(res, 502, { error: 'Broadcast failed. Please try again.' }); }
  }));

  on('GET', /^\/account\/api\/markets$/, async (req, res) => {
    const sess = await currentSession(req);
    if (!sess) return json(res, 401, { error: 'auth' });
    try { return json(res, 200, { markets: await chain.markets(), price: lastKnownPrice }); }
    catch { return json(res, 200, { markets: [], price: lastKnownPrice }); }
  });

  // Public USD price proxy for the wallet — resolves {assets:[{chain,symbol,kind,
  // address?}]} to { prices:{ key: usd } }, server-cached + rate-limit-safe, so
  // clients don't each hammer CoinGecko/DeFiLlama. No auth (prices are public);
  // BLOCK/BLOCK-20 are never priced (handled inside the resolver).
  on('POST', /^\/account\/api\/prices$/, async (req, res) => {
    const b = await readJson(req, 64 * 1024).catch(() => ({}));
    try { return json(res, 200, { prices: await prices.resolve(b.assets || []) }); }
    catch { return json(res, 200, { prices: {} }); }
  });

  // Public price-HISTORY proxy for the wallet's asset-detail chart. Clients used
  // to hit CoinGecko's keyless market_chart directly, which 429s hard from phones
  // and blanked EVERY coin's chart at once (reported: "KAS/ZKAS history
  // unavailable"). We proxy server-side with a short cache so the device never
  // talks to CoinGecko. Native: ?id=<coingecko id>&days=<n>. Token:
  // ?platform=<cg platform>&contract=<addr>&days=<n>. Returns the upstream
  // { prices:[[tsMs,usd],...] } shape unchanged. 502 on a hard upstream failure
  // so the client can fall back to its own direct fetch.
  on('GET', /^\/account\/api\/price-history$/, async (req, res, url) => {
    const id = url.searchParams.get('id') || '';
    const platform = url.searchParams.get('platform') || '';
    const contract = url.searchParams.get('contract') || '';
    const days = url.searchParams.get('days') || '1';
    try {
      const data = await prices.history({ id, platform, contract, days });
      return json(res, 200, data);
    } catch (e) {
      return json(res, 502, { error: 'price history upstream unavailable' });
    }
  });

  // ===== Server-side live-bot delegation (Stage 1: lifecycle only; NO signing) =
  // A live bot that keeps running while the app is closed registers an EPHEMERAL,
  // per-active-chain, capped delegation here; stopping it / Kill-all revokes it.
  // No key material is accepted or stored in Stage 1 (signing arrives in Stage 2).
  on('POST', /^\/account\/api\/bots\/delegate$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    try {
      // Defense-in-depth: refuse to even STORE a signing key for a mainnet chain
      // unless the operator has turned mainnet trading on. Testnet keys + no-key
      // (Stage 1) registrations are always accepted.
      const cid = b.chainId != null ? Number(b.chainId) : null;
      const isMainnetKey = (cid != null && MAINNET_CHAIN_IDS.has(cid)) || b.chain === 'solana';
      if (b.key && isMainnetKey && !mainnetEnabled(process.env)) {
        // Solana sniper keys are mainnet (the discovery feed is live SPL tokens),
        // so gate them behind the operator flag exactly like a mainnet EVM key.
        return json(res, 400, { error: 'mainnet bot keys are disabled on this server' });
      }
      const d = botDelegations.put(u.id, {
        botId: b.botId, chain: b.chain, chainId: cid, capUsd: b.capUsd,
        address: b.address, ttl: b.ttl, key: b.key, plan: b.plan,
      });
      return json(res, 200, { delegation: d }); // view carries hasKey, never the key
    } catch (e) { return json(res, 400, { error: String(e.message || 'delegate failed') }); }
  }));
  on('POST', /^\/account\/api\/bots\/revoke$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    // { botId } revokes one; omit botId to revoke ALL (Kill-all).
    const n = b.botId ? (botDelegations.revoke(u.id, String(b.botId)) ? 1 : 0)
                      : botDelegations.revokeAll(u.id);
    return json(res, 200, { revoked: n });
  }));
  on('GET', /^\/account\/api\/bots\/delegations$/, authed((req, res, { u }) =>
    json(res, 200, { delegations: botDelegations.list(u.id) })));
  // Server-managed live-bot ACTIVITY: per-bot trade history + last runner status
  // (persisted by the live loop) + whether live execution is even enabled — so
  // the wallets can SHOW what the autopilot is doing instead of silent zeros.
  on('GET', /^\/account\/api\/bots\/activity$/, authed((req, res, { u }) => json(res, 200, {
    liveEnabled: /^(1|true|yes|on)$/i.test(process.env.BLOCKLE_BOT_MAINNET || ''),
    delegations: botDelegations.list(u.id),
    activity: (store.get('botactivity', u.id) || { bots: {} }).bots,
  })));

  // ===== 3Commas-style paper bots (play money; live trading stays client-signed in the wallet) =
  const priceFor = () => (lastKnownPrice || 1);
  on('GET', /^\/account\/api\/bots$/, authed((req, res, { u }) => {
    const bots = store.all('bots').filter((x) => x.uid === u.id).map((x) => botView(x, priceFor()));
    return json(res, 200, { bots, price: lastKnownPrice, types: BOT_TYPES });
  }));

  on('POST', /^\/account\/api\/bots$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 8 * 1024);
    if (!BOT_TYPES.includes(b.type)) return json(res, 400, { error: 'Unknown bot type.' });
    if (store.all('bots').filter((x) => x.uid === u.id).length >= 25) return json(res, 400, { error: 'Bot limit reached (25).' });
    const id = randomToken(8);
    const bot = newBot({ id, uid: u.id, type: b.type, pair: b.pair, params: b.params, now: now() });
    await store.put('bots', id, bot);
    return json(res, 200, { ok: true, bot: botView(bot, priceFor()) });
  }));

  on('POST', /^\/account\/api\/bots\/([^/]+)\/(pause|resume|delete)$/, authed(async (req, res, { u, m }) => {
    const bot = store.get('bots', m[1]);
    if (!bot || bot.uid !== u.id) return json(res, 404, { error: 'No such bot.' });
    if (m[2] === 'delete') { await store.del('bots', m[1]); return json(res, 200, { ok: true }); }
    await store.update('bots', m[1], (x) => { if (x) x.status = m[2] === 'pause' ? 'paused' : 'running'; return x; });
    return json(res, 200, { ok: true });
  }));

  // Quick backtest of a CONFIGURED strategy on recent real prices (the wallet's tune-and-test
  // loop). Play-money simulation, cached price feed — fast. { type, params, asset } -> result.
  on('POST', /^\/account\/api\/backtest$/, authed(async (req, res) => {
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    if (!BOT_TYPES.includes(b.type)) return json(res, 400, { error: 'Unknown strategy.' });
    try { return json(res, 200, await backtester.run({ type: b.type, params: b.params, asset: b.asset })); }
    catch { return json(res, 503, { error: 'Backtest price feed is unavailable right now.' }); }
  }));

  // --- MoonPay (fiat on/off-ramp + swap + commerce) -----------------------------------------
  // Public config: the PUBLISHABLE key + commerce public key + feature flags only — never a
  // secret. Clients fetch this to configure the widget. No auth (wallets are non-custodial and
  // may have no account); CORS-open so every wallet (extension/app/desktop) can read it.
  on('GET', /^\/account\/api\/moonpay\/config$/, (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    return json(res, 200, moonpay.publicConfig());
  });
  // Sign a buy/sell widget URL with the secret key (the secret NEVER leaves the server). The
  // module refuses to sign anything that isn't a MoonPay URL carrying our publishable key, so an
  // open endpoint can only ever mint the signature a user needs to ramp into their own wallet.
  // Rate-limited per IP. CORS-open for the native/extension wallets.
  on('POST', /^\/account\/api\/moonpay\/sign$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('mpsign:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    try {
      // Explicit variant = the old direct path (debug/override). Default = the
      // ROBUST signer: auto-append allowedIpAddress=<caller's IP> (this account
      // requires IP-pinned signed URLs — 5_PARTNERS_IP_MISSING otherwise), sign,
      // and VERIFY against MoonPay's own verify_widget_signature before
      // returning, falling back across every variant if one is rejected.
      if (b.variant) return json(res, 200, moonpay.signUrl(String(b.url || ''), b.variant));
      if (b.direct) {
        const r = await moonpay.signUrlRobust(String(b.url || ''), { clientIp: clientIp(req) });
        return json(res, 200, r);
      }
      // DEFERRED SIGNING: the IP pinned into the signature must be the IP
      // MoonPay sees when the WIDGET loads — which can differ from the IP that
      // hits /sign (v4/v6 happy-eyeballs, CGNAT/464XLAT per-destination egress,
      // network switch between tap and load → "unverified connection" ~half the
      // time). So return a redirect URL on OUR domain: the browser/webview that
      // will load the widget hits /go, we sign with THAT request's IP, and 302
      // straight to MoonPay — same client, same socket family, moments apart.
      const unsigned = String(b.url || '');
      moonpay.signUrl(unsigned); // validate NOW (moonpay host + our pk) so bad input still 400s here
      const u64 = Buffer.from(unsigned, 'utf8').toString('base64url');
      return json(res, 200, { url: cfg.publicOrigin + '/account/api/moonpay/go?u=' + u64, deferred: true });
    }
    catch (e) { return json(res, 400, { error: String(e.message || 'sign failed') }); }
  });
  // The widget-loading client lands here (from the /sign deferred URL), gets the
  // URL signed against ITS OWN IP, and is 302'd to MoonPay. Signing still runs
  // the robust pinned-first ladder with MoonPay-side verification + fallbacks.
  on('GET', /^\/account\/api\/moonpay\/go$/, async (req, res, url) => {
    res.setHeader('cache-control', 'no-store');
    if (!loginIpRl.allow('mpgo:' + clientIp(req))) { res.writeHead(429); return res.end('rate limited'); }
    let unsigned = '';
    try { unsigned = Buffer.from(String(url.searchParams.get('u') || ''), 'base64url').toString('utf8'); } catch { /* handled below */ }
    try {
      if (!unsigned || unsigned.length > 4096) throw new Error('bad url');
      const r = await moonpay.signUrlRobust(unsigned, { clientIp: clientIp(req) });
      res.writeHead(302, { location: r.url, 'cache-control': 'no-store' });
      return res.end();
    } catch (e) {
      res.writeHead(502, { 'content-type': 'text/html; charset=utf-8' });
      return res.end('<!doctype html><html><body style="font-family:system-ui,sans-serif;background:#0B0B14;color:#ECECF5;text-align:center;padding-top:30vh"><p>Could not prepare the MoonPay checkout.</p><p style="color:#9AA0B5;font-size:13px">' +
        String(e && e.message || '').replace(/[<>&]/g, '') + '</p><p><a style="color:#37E0C8" href="javascript:location.reload()">Try again</a></p></body></html>');
    }
  });
  // ---- Solana JSON-RPC proxy (same-origin, fixes browser 403) ---------------
  // The browser wallets (web + extension) can't hit public Solana RPCs directly:
  // api.mainnet-beta blocks sendTransaction and solana-rpc.publicnode.com returns
  // 403 to browser origins. This same-origin relay forwards the JSON-RPC body to
  // the server-side SOLANA_RPC (publicnode works server-to-server). Native wallets
  // (Flutter/Qt) can keep calling an RPC directly. No auth (public RPC data only).
  on('POST', /^\/account\/api\/sol\/rpc$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('solrpc:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 64 * 1024).catch(() => null);
    if (!b || typeof b.method !== 'string') return json(res, 400, { error: 'bad request' });
    const SOL = process.env.SOLANA_RPC || 'https://solana-rpc.publicnode.com';
    try {
      const r = await fetch(SOL, {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: b.id ?? 1, method: b.method, params: b.params || [] }),
      });
      const jr = await r.json().catch(() => null);
      return json(res, r.ok ? 200 : 502, jr ?? { error: 'upstream rpc error' });
    } catch (e) { return json(res, 502, { error: String((e && e.message) || 'rpc failed') }); }
  });
  // ---- Same-origin REST proxy for browser-blocked chain providers -----------
  // The browser wallets can't reach some public providers directly: Koios blocks
  // CORS, toncenter rate-limits keyless (429), and the old BCH host is dead. This
  // allow-listed relay forwards /account/api/px/<name>/<path> to the upstream
  // (preserving method, body, content-type, query), injecting the toncenter API
  // key server-side. Native wallets call providers directly. Public chain data only.
  const PX_UPSTREAM = {
    koios: 'https://api.koios.rest',
    toncenter: 'https://toncenter.com',
    // BCH: no live public Esplora host remains (old hosts dead/bot-walled); this
    // alive upstream keeps BCH failing QUIETLY (no connection-refused) until the
    // web UTXO adapter is ported to a Blockbook/Haskoin shape. See notes.
    bch: 'https://bchblockexplorer.com',
    // The exchange's own coin nodes, via the local coin-esplora shim. These are
    // OURS, not third-party providers, and they are here for the same reason as
    // the entries above: the wallets need a reachable HTTPS origin, and giving
    // each coin its own hostname would mean a DNS record and a certificate per
    // coin for data that is already public. coin-esplora is read-only plus
    // broadcast and speaks the Esplora shape the UTXO adapters already use, so
    // the wallet config for a new coin is one URL.
    rtm: 'http://127.0.0.1:3070/rtm',
    pep: 'http://127.0.0.1:3070/pep',
    neox: 'http://127.0.0.1:3070/neox',
    mewc: 'http://127.0.0.1:3070/mewc',
    dingo: 'http://127.0.0.1:3070/dingo',
    perbug: 'http://127.0.0.1:3070/perbug',
  };
  async function pxHandler(req, res, _url, m) {
    res.setHeader('access-control-allow-origin', '*');
    const name = m[1];
    const base = PX_UPSTREAM[name];
    if (!base) return json(res, 404, { error: 'unknown upstream' });
    if (!loginIpRl.allow('px:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const tail = m[2] + (_url.search || '');
    const headers = { accept: 'application/json' };
    const ct = req.headers['content-type']; if (ct) headers['content-type'] = ct;
    if (name === 'toncenter' && process.env.TONCENTER_API_KEY) headers['X-API-Key'] = process.env.TONCENTER_API_KEY;
    let body;
    if (req.method === 'POST') { try { body = await readBody(req, 256 * 1024); } catch { return json(res, 413, { error: 'too large' }); } }
    try {
      const r = await fetch(base + '/' + tail, { method: req.method, headers, body: req.method === 'POST' ? body : undefined });
      const buf = Buffer.from(await r.arrayBuffer());
      res.statusCode = r.status;
      res.setHeader('access-control-allow-origin', '*');
      const rct = r.headers.get('content-type'); if (rct) res.setHeader('content-type', rct);
      return res.end(buf);
    } catch (e) { return json(res, 502, { error: String((e && e.message) || 'proxy failed') }); }
  }
  on('GET', /^\/account\/api\/px\/([a-z]+)\/(.+)$/, pxHandler);
  on('POST', /^\/account\/api\/px\/([a-z]+)\/(.+)$/, pxHandler);
  // ---- Blockle Liquidity treasury (server-authoritative reserves) ----------
  // Shared reserves, one BLOCK price across every currency, fed by the 0.05% bot
  // fees. State + quote are open reads (CORS-open for the wallets); swap applies
  // ---- BLOCKLE DRIP — daily free-BLOCK claim from the funded giveaway wallet.
  // State is public (CORS-open); claiming requires a signed-in account (the 24h
  // meter is per account AND per destination address). Sends are REAL on-chain
  // BLOCK transfers, gated by LIQUIDITY_MAINNET like every other BLOCK leg.
  on('GET', /^\/account\/api\/drip\/state$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    const sess = await currentSession(req).catch(() => null);
    return json(res, 200, await drip.state(sess ? sess.uid : null));
  });
  on('POST', /^\/account\/api\/drip\/claim$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('drip:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const sess = await currentSession(req).catch(() => null);
    if (!sess) return json(res, 401, { error: 'sign in to claim' });
    const b = await readJson(req, 2 * 1024).catch(() => ({}));
    try {
      return json(res, 200, await drip.claim({ uid: sess.uid, toAddress: b.address }));
    } catch (e) {
      return json(res, 400, { error: String(e && e.message || 'claim failed'), nextClaimAt: e && e.nextClaimAt || undefined });
    }
  });

  // ---- UGC MODERATION — report a launched (BLOCKSHOT) token for review.
  // Open to any viewer (CORS), IP-rate-limited; stored for an operator to triage.
  // Satisfies App Store Guideline 1.2 (a reporting mechanism for user content).
  on('POST', /^\/account\/api\/blockshot\/report$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('report:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const token = String(b.token || '').slice(0, 128);
    if (!token) return json(res, 400, { error: 'token required' });
    const id = sha256(token + ':' + Date.now() + ':' + Math.random()).slice(0, 24);
    await store.put('reports', id, {
      token,
      symbol: String(b.symbol || '').slice(0, 32),
      reason: String(b.reason || '').slice(0, 200),
      ip: clientIp(req),
      at: Date.now(),
    });
    return json(res, 200, { ok: true });
  });

  // authoritative accounting (on-chain settlement is gated by LIQUIDITY_MAINNET).
  on('GET', /^\/account\/api\/liquidity\/state$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    // Includes the live on-chain treasury BLOCK balance (cached explorer read).
    const s = liquidity.stateWithOnchain ? await liquidity.stateWithOnchain() : liquidity.state();
    s.settleable = settleableCoins(); // coins whose legs settle on-chain (wallets read this)
    return json(res, 200, s);
  });
  on('POST', /^\/account\/api\/liquidity\/quote$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    // Refresh the REAL hot-wallet balances (30s cache) so the quote is capped by
    // what the wallets actually hold, not just the accounting reserves.
    try { await liquidity.refreshOnchain(); } catch (_) {/* fall back to accounting */}
    return json(res, 200, liquidity.quote(b.from, b.to, b.amountIn, b.coinUsd));
  });
  on('POST', /^\/account\/api\/liquidity\/swap$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('liqswap:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    try {
      try { await liquidity.refreshOnchain(); } catch (_) {/* fall back to accounting */}
      const r = await liquidity.swap({ from: b.from, to: b.to, amountIn: b.amountIn, coinUsd: b.coinUsd, userAddress: b.userAddress });
      return json(res, r.ok ? 200 : 400, r);
    } catch (e) { return json(res, 400, { ok: false, error: String(e.message || 'swap failed') }); }
  });
  // Record a bot fee into the treasury. Rate-limited; coinUsd required for non-
  // stable coins so a pool is never seeded at a wrong price.
  // LIVE FILLS ONLY: a paper fill moves no real money, so crediting its fee
  // would inflate the ledger with nothing backing it (3.47 phantom USDC taught
  // us). Clients must mark mode:'live'; posts without it (incl. older app
  // builds) get an ok-but-uncredited response so they never error.
  // AUTHENTICATED, because it writes to the treasury.
  //
  // This route was public with access-control-allow-origin '*' and nothing but
  // an IP rate limit in front of it, while passing the caller's own coin, fee
  // and PRICE into accrueFee. Anyone could add a treasury row for any symbol at
  // any price; the `mode !== 'live'` check is no defence, since the caller
  // declares its own mode. A live bot runs under a signed-in user, so a session
  // is the correct bar and the CORS wildcard goes with it.
  //
  // Already-shipped wallets post no Authorization header, so their fees stop
  // being credited rather than being credited unverifiably. That is the safe
  // direction: those figures were never attributable to a trade.
  on('POST', /^\/account\/api\/liquidity\/fee$/, authed(async (req, res, { u }) => {
    if (!loginIpRl.allow('liqfee:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    if (b.mode !== 'live') return json(res, 200, { ok: true, credited: false, reason: 'paper/unmarked fees are not credited' });
    try {
      return json(res, 200, await liquidity.accrueFee(b.coin, b.feeUsd, null, {
        uid: u.id,
        // The server's own price resolver. BLOCK and BLOCK-20 are never priced
        // by it, which is also why they can never be a fee coin here.
        priceFor: async (sym) => {
          const m = await prices.resolve([{ chain: '', kind: 'native', symbol: sym }]);
          return m[':native:' + String(sym).toUpperCase()] ?? Object.values(m)[0] ?? null;
        },
      }));
    } catch (e) { return json(res, 400, { ok: false, error: String(e.message || 'fee failed') }); }
  }));
  // SETTLE a swap on-chain: the user posts the txid of their deposit to the
  // treasury hot wallet; the relayer verifies it + pays out the output asset.
  // GATED by LIQUIDITY_MAINNET (returns 503 while the gate is off — no funds move).
  on('POST', /^\/account\/api\/liquidity\/settle$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!liquidityMainnet(process.env)) return json(res, 503, { ok: false, error: 'on-chain settlement is off' });
    if (!liqSettleRl.allow('liqsettle:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    try {
      const rec = await settleSwap(String(b.id || ''), String(b.depositTxid || ''), {
        store,
        rpcFor: (chainId) => chainId === 'solana'
          ? solRpcSender(process.env.SOLANA_RPC || 'https://solana-rpc.publicnode.com')
          : rpcSenderFor(chainId),
        seedHex: process.env.LIQUIDITY_TREASURY_SEED || '',
        chainBase: cfg.chainApiBase,
        env: process.env,
        now,
        // A truly failed payout refunds the deposit; the accounting is reverted.
        onRefund: (r) => liquidity.revertSwap(r),
      });
      return json(res, 200, rec);
    } catch (e) { return json(res, 400, { ok: false, error: String(e.message || 'settle failed') }); }
  });

  // MoonPay transaction webhook: verify the HMAC signature with the webhook key, then record the
  // event. MoonPay calls this; no session. We only trust a verified payload.
  on('POST', /^\/account\/api\/moonpay\/webhook$/, async (req, res) => {
    const raw = await readBody(req, 256 * 1024).catch(() => '');
    const v = moonpay.verifyWebhook(raw, req.headers['moonpay-signature-v2'] || req.headers['moonpay-signature'] || '');
    if (!v.ok) return json(res, 400, { error: 'invalid signature', reason: v.reason });
    let evt = null; try { evt = JSON.parse(raw); } catch {}
    const key = (evt && evt.data && evt.data.id) || (now() + ':' + Math.random().toString(36).slice(2, 8));
    try { await store.put('moonpay_events', String(key), { at: now(), type: evt && evt.type, data: evt && evt.data }); } catch {}
    // SERVER-VERIFIED GRANT: a verified Commerce "checkout completed" event is the ONLY thing that
    // flips a paid entitlement — identical trust model to the PayPal webhook + IAP verify below.
    // The client never confirms its own purchase; it only polls /commerce action:'status' for UI.
    try { await applyCommerceGrant(evt); } catch (e) { /* never 500 a webhook on a grant hiccup */ }
    return json(res, 200, { ok: true });
  });

  // SERVER-AUTHORITATIVE on/off-ramp status. The client polls THIS for a buy/sell
  // transaction instead of trusting the redirect URL's transactionStatus (which
  // the user's browser controls). We return ONLY what a VERIFIED MoonPay webhook
  // recorded in `moonpay_events` (keyed by transaction id). No account needed —
  // the MoonPay transaction id is an unguessable UUID, so holding it is the
  // capability (on-ramp works signed-out). `known:false` => no webhook yet (still
  // pending). Covers buy (transaction_*) and sell (sell_transaction_*) alike.
  on('GET', /^\/account\/api\/moonpay\/transaction\/([^/]+)$/, async (req, res, url, m) => {
    const id = String(m[1] || '');
    const rec = id ? store.get('moonpay_events', id) : null;
    if (!rec) return json(res, 200, { id, known: false, status: 'pending' });
    const d = rec.data || {};
    const type = String(rec.type || '');
    return json(res, 200, {
      id,
      known: true,
      status: d.status || 'pending',            // pending | waitingPayment | completed | failed | …
      type: rec.type || null,
      kind: /sell/i.test(type) ? 'sell' : 'buy',
      failed: /fail/i.test(type) || /fail/i.test(String(d.status || '')),
      completed: String(d.status || '') === 'completed',
      cryptoAmount: d.quoteCurrencyAmount ?? d.cryptoAmount ?? null,
      fiatAmount: d.baseCurrencyAmount ?? d.fiatAmount ?? null,
      currency: d.currencyCode ?? d.baseCurrencyCode ?? null,
      walletAddress: d.walletAddress ?? null,
      cryptoTxHash: d.cryptoTransactionId ?? null,
      at: rec.at || null,
    });
  });

  // Apply a commerce grant from a VERIFIED webhook event. Copilot tiers flip the same user.sub the
  // PayPal/IAP paths write (setStoreSub); launch/raid/nft record a replay-guarded, server-verified
  // grant in `moonpay_grants` that the owning service (launchpad / raid / marketplace) claims — the
  // grant is written ONLY here, never by a client. Idempotent (a second delivery is a no-op).
  // SERVER-OWNED USD price for FIXED-price Commerce products. The client NEVER sets these —
  // they mirror the canonical PayPal/IAP subscription prices (copilot / copilot_pro) and the
  // launchpad promo launch fee. VARIABLE-price products (raid, nft) return null: the accounts
  // service cannot know their price, so the OWNING service re-validates grant.amountUsd at
  // claim time. This is the single server-side source of truth for the underpayment guard.
  const MOONPAY_FIXED_PRICE = {
    copilot: Number(cfg.moonpayPriceCopilot) || 0,
    copilot_pro: Number(cfg.moonpayPriceCopilotPro) || 0,
    launch_fee: Number(cfg.moonpayPriceLaunchFee) || 0,
  };
  function moonpayServerPrice(product) {
    const p = MOONPAY_FIXED_PRICE[product];
    return (p && p > 0) ? p : null; // null => variable-price product (owning service enforces)
  }
  const MOONPAY_PRICE_TOL = 0.01; // rounding tolerance (USD) for the paid >= price assertion

  async function applyCommerceGrant(evt) {
    if (!evt) return;
    const data = evt.data || {};
    const blob = (String(evt.type || '') + ' ' + String(data.status || '')).toLowerCase();
    if (!/complet|paid|succeed/.test(blob)) return; // only a finished checkout grants
    const checkoutId = data.id || data.checkoutId || null;
    const rec = checkoutId ? store.get('moonpay_commerce', String(checkoutId)) : null;
    const meta = (data.metadata && typeof data.metadata === 'object') ? data.metadata : {};
    const product = meta.product || (rec && rec.product) || null;
    const refId = meta.refId != null ? String(meta.refId) : (rec ? String(rec.refId || '') : '');
    const userId = meta.userId || (rec && rec.userId) || null;
    if (!product) return;
    if (rec && rec.granted) return; // already applied — idempotent
    // PAID amount, in USD: trust what the VERIFIED webhook reports was actually paid; fall
    // back to the recorded checkout amount. For FIXED products the recorded amount is itself
    // server-owned (set at create, client amount ignored), so it cannot be lowered by a client.
    const paidUsd = Number(data.amount) > 0 ? Number(data.amount) : Number((rec && rec.amountUsd) || 0);
    const serverPrice = moonpayServerPrice(product);
    // UNDERPAYMENT GUARD (fixed-price products): a verified-but-underpaid checkout records the
    // event but does NOT grant. The $1-for-Copilot-Pro attack lands here and is rejected.
    if (serverPrice != null && !(paidUsd + MOONPAY_PRICE_TOL >= serverPrice)) {
      if (rec && checkoutId) await store.update('moonpay_commerce', String(checkoutId), (x) => { if (x) { x.status = 'underpaid'; x.paidUsd = paidUsd; x.requiredUsd = serverPrice; } return x; });
      if (product === 'launch_fee') {
        // record for the owning service so it, too, sees the shortfall (never granted)
        await store.put('moonpay_grants', product + ':' + refId, { product, refId, userId, checkoutId, amountUsd: paidUsd, requiredUsd: serverPrice, status: 'underpaid', at: now() });
      }
      return;
    }
    if (product === 'copilot' || product === 'copilot_pro') {
      if (userId) await setStoreSub(userId, { tier: product, active: true, subId: 'mpc_' + (checkoutId || refId), provider: 'moonpay-commerce' });
    } else if (product === 'launch_fee' || product === 'raid' || product === 'nft') {
      // amountUsd = the server-verified PAID amount; requiredUsd = the server price (fixed) or
      // the checkout amount the user was asked to pay (variable). The owning service compares
      // amountUsd to ITS OWN server-side price before releasing goods.
      await store.put('moonpay_grants', product + ':' + refId, {
        product, refId, userId, checkoutId,
        amountUsd: paidUsd || (rec && rec.amountUsd) || null,
        requiredUsd: serverPrice != null ? serverPrice : ((rec && rec.requiredUsd) || (rec && rec.amountUsd) || null),
        status: 'granted', at: now(),
      });
    }
    if (rec && checkoutId) await store.update('moonpay_commerce', String(checkoutId), (x) => { if (x) { x.status = 'completed'; x.granted = true; x.grantedAt = now(); } return x; });
  }

  // MoonPay Commerce (crypto checkout) — AUTHED. Mirrors the /swap proxy but ALSO records a pending
  // checkout keyed by its MoonPay id; the webhook above is what later flips the grant. The client
  // only ever (a) creates a checkout + opens the hosted URL, or (b) polls its status for UI.
  // Body: { action:'create'|'status', product, refId, amountUsd, ccy, checkoutId }.
  on('POST', /^\/account\/api\/moonpay\/commerce$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const PRODUCTS = ['copilot', 'copilot_pro', 'launch_fee', 'raid', 'nft'];
    try {
      if (b.action === 'status') {
        // The client helper passes the id as either checkoutId or refId — accept both.
        const checkoutId = String(b.checkoutId || b.refId || '');
        if (!checkoutId) return json(res, 400, { error: 'missing checkoutId' });
        const rec = store.get('moonpay_commerce', checkoutId);
        if (!rec || rec.userId !== u.id) return json(res, 404, { error: 'unknown checkout' });
        let remote = null;
        try { const r = await moonpay.commerceStatus(checkoutId); remote = (r.body && (r.body.status || r.body.state)) || null; } catch {}
        return json(res, 200, { status: rec.status, granted: !!rec.granted, product: rec.product, refId: rec.refId, remote });
      }
      const product = String(b.product || '');
      if (!PRODUCTS.includes(product)) return json(res, 400, { error: 'unknown product' });
      // SERVER OWNS the price for FIXED products (copilot / copilot_pro / launch_fee): the client
      // amountUsd is IGNORED and the server price is used — this closes the underpayment hole
      // (pay $1 for Copilot Pro). For VARIABLE products (raid, nft) the accounts service cannot
      // know the price, so the client amount is used ONLY as the checkout amount and the owning
      // service re-validates grant.amountUsd at claim time.
      const serverPrice = moonpayServerPrice(product);
      let amountUsd;
      if (serverPrice != null) {
        amountUsd = serverPrice;
      } else {
        amountUsd = Number(b.amountUsd || 0);
        if (!(amountUsd > 0)) return json(res, 400, { error: 'bad amount' });
      }
      const refId = b.refId != null ? String(b.refId) : '';
      const ccy = String(b.ccy || 'usd').toLowerCase();
      const r = await moonpay.commerceCheckout({ amountUsd, currency: ccy, metadata: { userId: u.id, product, refId } });
      const out = r.body || {};
      const checkoutId = out.id || out.checkoutId || null;
      const hostedUrl = out.hostedUrl || out.url || out.checkoutUrl || null;
      if (!checkoutId) return json(res, r.status || 502, { error: 'commerce checkout failed' });
      // requiredUsd records the amount the user was asked to pay (= server price for fixed
      // products) so the webhook grant and any owning service can re-assert it.
      await store.put('moonpay_commerce', String(checkoutId), { checkoutId: String(checkoutId), userId: u.id, product, refId, amountUsd, requiredUsd: amountUsd, ccy, status: 'pending', granted: false, at: now() });
      return json(res, 200, { checkoutId, hostedUrl });
    } catch (e) { return json(res, 400, { error: String(e.message || 'commerce failed') }); }
  }));

  // Read-only grant check for the OWNING services (launchpad / marketplace / raid). They call this
  // server-to-server to confirm a launch_fee / nft / raid purchase was settled by the VERIFIED
  // MoonPay webhook before releasing their own goods — the grant is written only by the webhook, so
  // this never lets a client self-authorize. Returns only { granted } (+ amount/at) for a product+
  // refId the caller already holds; CORS-open like /config, no secret exposed.
  on('GET', /^\/account\/api\/moonpay\/grant$/, (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    const q = new URL(req.url, 'http://x').searchParams;
    const product = String(q.get('product') || '');
    const refId = String(q.get('refId') || '');
    if (!['launch_fee', 'raid', 'nft', 'copilot', 'copilot_pro'].includes(product) || !refId) return json(res, 400, { error: 'bad product/refId' });
    const g = store.get('moonpay_grants', product + ':' + refId);
    // granted + the server-verified PAID amount (amountUsd) + what was required (requiredUsd) so
    // the OWNING service can re-assert amountUsd >= its own price before releasing goods.
    return json(res, 200, { granted: !!(g && g.status === 'granted'), amountUsd: (g && g.amountUsd) || null, requiredUsd: (g && g.requiredUsd) || null, status: (g && g.status) || null, at: (g && g.at) || null });
  });
  // Authenticated proxy for the Trade (swap) API — gated to logged-in users so our trade key
  // can't be abused anonymously. Body: { method, path, query, body }.
  on('POST', /^\/account\/api\/moonpay\/swap$/, authed(async (req, res) => {
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    const method = b.method === 'POST' ? 'POST' : 'GET';
    if (typeof b.path !== 'string' || !b.path.startsWith('/')) return json(res, 400, { error: 'bad path' });
    try { const r = await moonpay.apiRequest(method, b.path, { query: b.query || {}, body: b.body || null }); return json(res, r.status, r.body); }
    catch (e) { return json(res, 400, { error: String(e.message || 'swap failed') }); }
  }));

  // Copy-trade = clone another trader's bot CONFIG into your own account (compliant: your keys +
  // your gate still apply; the clone lands as a fresh paper bot). Body: { fromBotId }.
  on('POST', /^\/account\/api\/bots\/copy$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const src = b.fromBotId ? store.get('bots', b.fromBotId) : null;
    const spec = src ? { type: src.type, pair: src.pair, params: src.params } : { type: b.type, pair: b.pair, params: b.params };
    if (!BOT_TYPES.includes(spec.type)) return json(res, 400, { error: 'Unknown strategy.' });
    if (store.all('bots').filter((x) => x.uid === u.id).length >= 25) return json(res, 400, { error: 'Bot limit reached (25).' });
    const id = randomToken(8);
    const bot = newBot({ id, uid: u.id, type: spec.type, pair: spec.pair, params: spec.params, now: now() });
    if (src) bot.copiedFrom = src.uid;
    await store.put('bots', id, bot);
    return json(res, 200, { ok: true, bot: botView(bot, priceFor()) });
  }));

  // Read every social profile once (uid -> {handle,karma}) for the leaderboard join.
  function allProfiles() {
    try { return JSON.parse(fs.readFileSync(path.join(cfg.socialDataDir, 'profiles.json'), 'utf8')); } catch { return {}; }
  }
  // PUBLIC top-trader leaderboard — ranks accounts by their best PAPER bot P&L (play money, so a
  // public board is safe and can't be faked into real-return claims). Only traders with a public
  // @handle appear (public by default once you pick a handle). Honest: these are paper results.
  on('GET', /^\/account\/api\/leaderboard$/, (req, res) => {
    const profiles = allProfiles();
    const byUid = new Map();
    for (const bot of store.all('bots')) {
      const prof = profiles[bot.uid]; if (!prof || !prof.handle) continue; // public identity only
      const v = botView(bot, priceFor());
      let e = byUid.get(bot.uid);
      if (!e) { e = { uid: bot.uid, handle: prof.handle, karma: prof.karma || 0, bots: [] }; byUid.set(bot.uid, e); }
      e.bots.push({ id: bot.id, type: bot.type, pair: bot.pair, pnlPct: v.pnlPct, trades: v.trades, status: bot.status });
    }
    const traders = [...byUid.values()].map((t) => {
      const best = t.bots.reduce((a, b) => (b.pnlPct > a.pnlPct ? b : a), t.bots[0]);
      const avg = t.bots.reduce((s, b) => s + b.pnlPct, 0) / t.bots.length;
      const user = store.all('users').find((x) => x.id === t.uid);
      const tier = user ? entitlement(user.sub).entitledTier : 'free';
      return { handle: t.handle, karma: t.karma, tier, botCount: t.bots.length,
        bestPnlPct: Math.round(best.pnlPct * 100) / 100, avgPnlPct: Math.round(avg * 100) / 100,
        bestStrategy: best.type, bots: t.bots.sort((a, b) => b.pnlPct - a.pnlPct).slice(0, 5) };
    }).sort((a, b) => b.bestPnlPct - a.bestPnlPct).slice(0, 50);
    return json(res, 200, { traders, metric: 'paper P&L (play money)', generatedAt: now() });
  });

  // --- Curated trusted-dApp directory (#129) ------------------------------------------------
  // PUBLIC, CORS-open, no auth — the in-app browser homepage fetches + caches this on every
  // wallet (extension/app/desktop), exactly like /moonpay/config and /leaderboard above. Only
  // the vetted set in dapps.js is ever featured, so it is a safe default pairing with the
  // connect-time security screening (#127). The order is the CURATED base rank until user opens
  // accrue, then becomes user-popularity-driven: we overlay live per-dapp open counts (kept in
  // the pseudonymous 'dapp_opens' collection — a per-id integer, no uid/PII) on the base and
  // sort by the combined score, with the curated array order as a stable tiebreak.
  on('GET', /^\/account\/api\/dapps$/, (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    const counts = {};
    for (const [id, v] of store.entries('dapp_opens')) counts[id] = (v && Number(v.count)) || 0;
    const ranked = CURATED_DAPPS
      .map((d, i) => ({ dapp: d, order: i, opens: counts[d.id] || 0 }))
      // Effective score = curated base rank + live opens. A dApp with real user traffic can rise
      // above a higher-seeded one once it accrues enough opens; ties keep the curated order.
      .sort((a, b) => (b.dapp.popularity + b.opens) - (a.dapp.popularity + a.opens) || a.order - b.order)
      .map(({ dapp, opens }) => ({
        id: dapp.id, name: dapp.name, url: dapp.url, chains: dapp.chains, icon: dapp.icon,
        popularity: dapp.popularity + opens,
      }));
    return json(res, 200, ranked);
  });
  // Increment a dApp's pseudonymous open counter. CORS-open + per-IP rate-limited like
  // /moonpay/sign — no auth, no body beyond { id }. The id MUST be in the curated seed, so the
  // counter can never be seeded with arbitrary keys. Fire-and-forget from the client.
  on('POST', /^\/account\/api\/dapps\/open$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('dappopen:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    const id = String(b.id || '');
    if (!CURATED_DAPP_IDS.has(id)) return json(res, 400, { error: 'unknown dapp' });
    await store.update('dapp_opens', id, (x) => ({ count: ((x && Number(x.count)) || 0) + 1 }));
    return json(res, 200, { ok: true });
  });

  // PUBLIC trader profile by @handle — their public bots + paper P&L, for the /u/:handle page and
  // the copy-trade flow (bot ids feed POST /account/api/bots/copy).
  on('GET', /^\/account\/api\/trader\/([a-z0-9_]{3,20})$/, (req, res, url, m) => {
    const handle = m[1];
    const profiles = allProfiles();
    const uid = Object.keys(profiles).find((k) => (profiles[k].handle || '').toLowerCase() === handle.toLowerCase());
    if (!uid) return json(res, 404, { error: 'No such trader.' });
    const prof = profiles[uid];
    const bots = store.all('bots').filter((b) => b.uid === uid).map((b) => {
      const v = botView(b, priceFor());
      return { id: b.id, type: b.type, pair: b.pair, pnlPct: v.pnlPct, trades: v.trades, status: b.status, params: b.params };
    }).sort((a, b) => b.pnlPct - a.pnlPct);
    const user = store.all('users').find((x) => x.id === uid);
    return json(res, 200, { handle: prof.handle, karma: prof.karma || 0, tier: user ? entitlement(user.sub).entitledTier : 'free', bots });
  });

  // Background stepper: fetch the BLOCK price + advance every running paper bot. Best-effort —
  // if no price is available, bots simply hold. Started only in the live run (not in tests).
  async function stepAllBots() {
    try {
      const mk = await chain.markets();
      const block = mk.find((t) => /^block$/i.test(t.symbol));
      const price = block && block.price ? Number(block.price) : lastKnownPrice;
      if (!price) return;
      lastKnownPrice = price;
      for (const [id, bot] of store.entries('bots')) {
        if (bot.status !== 'running') continue;
        botStep(bot, price);
        await store.put('bots', id, bot);
      }
    } catch { /* best-effort */ }
  }

  // Sign out of every device (revoke all sessions for this user).
  on('POST', /^\/account\/api\/logout-all$/, authed(async (req, res, { u }) => {
    await sessions.destroyAllForUser(u.id);
    clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    return json(res, 200, { ok: true });
  }));

  // List this user's active sessions (devices). The `sid` returned is the stored HASH of the
  // cookie — safe to expose (it can't be turned back into a usable cookie) and used only to
  // revoke that specific session below. The current device is flagged.
  // Active DEVICES, not raw sessions — multiple logins from the same browser (same UA + IP)
  // collapse into one device entry (with a session count), so a device isn't shown repeatedly.
  on('GET', /^\/account\/api\/sessions$/, async (req, res) => {
    const sess = await currentSession(req);
    if (!sess) return json(res, 401, { error: 'auth' });
    const hereKey = sha256(sess.id);
    const groups = new Map();
    for (const [key, r] of store.entries('sessions')) {
      if (r.uid !== sess.uid) continue;
      const gk = (r.ua || '') + '|' + (r.ip || '');
      let g = groups.get(gk);
      if (!g) { g = { ua: r.ua || '', ip: r.ip || '', sids: [], count: 0, lastSeen: 0, createdAt: r.createdAt || 0, current: false }; groups.set(gk, g); }
      g.sids.push(key); g.count += 1;
      g.lastSeen = Math.max(g.lastSeen, r.lastSeen || 0);
      g.createdAt = Math.min(g.createdAt || r.createdAt || 0, r.createdAt || g.createdAt);
      if (key === hereKey) g.current = true;
    }
    const devices = [...groups.values()].sort((a, b) => b.lastSeen - a.lastSeen);
    return json(res, 200, { devices });
  });

  // Revoke a device (all its sessions). Owner-scoped; signing out the current device clears the cookie.
  on('POST', /^\/account\/api\/sessions\/revoke$/, authed(async (req, res, { sess, u }) => {
    const b = await readJson(req, 8 * 1024);
    const sids = Array.isArray(b.sids) ? b.sids.map(String) : (b.sid ? [String(b.sid)] : []);
    if (!sids.length) return json(res, 400, { error: 'No device specified.' });
    const hereKey = sha256(sess.id);
    let revokedSelf = false, any = false;
    for (const sid of sids) {
      const t = store.get('sessions', sid);
      if (t && t.uid === u.id) { await store.del('sessions', sid); any = true; if (sid === hereKey) revokedSelf = true; }
    }
    if (!any) return json(res, 404, { error: 'No such device.' });
    if (revokedSelf) clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    return json(res, 200, { ok: true, revokedSelf });
  }));

  // Permanently delete the signed-in account and all its server-side data
  // (App Store Guideline 5.1.1(v): any app with account creation must offer
  // account deletion). Requires the account password when one is set. Wallet
  // private keys live ONLY on the user's device and are never held here, so this
  // removes the server-side record (profile, sessions, bots) — the user's
  // on-device self-custody wallet is unaffected and is cleared separately in-app.
  on('POST', /^\/account\/api\/account\/delete$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 8 * 1024).catch(() => ({}));
    if (u.pwHash && !verifyPassword(String(b.password || ''), u.pwHash)) {
      return json(res, 401, { error: 'Password is incorrect.' });
    }
    // Revoke every session, then delete owned bots and the reverse indexes.
    for (const [sid, r] of store.entries('sessions')) {
      if (r && r.uid === u.id) await store.del('sessions', sid);
    }
    for (const [bid, bot] of store.entries('bots')) {
      if (bot && bot.uid === u.id) await store.del('bots', bid);
    }
    if (u.email) await emailIndex.del(u.email);
    if (u.username) await usernameIndex.del(u.username);
    await store.del('users', u.id);
    clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    return json(res, 200, { ok: true });
  }));

  // Set / change the unique username (the public @handle).
  on('POST', /^\/account\/api\/username$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 8 * 1024);
    const name = String(b.username || '').toLowerCase().trim();
    if (!USERNAME_RE.test(name)) return json(res, 400, { error: 'Username must be 3–20 chars: letters, numbers, underscore.' });
    if (name === (u.username || '')) return json(res, 200, { ok: true, username: name });
    const taken = usernameIndex.get(name);
    if (taken && taken !== u.id) return json(res, 409, { error: 'That username is taken.' });
    const old = u.username;
    await store.update('users', u.id, (x) => { if (x) x.username = name; return x; });
    if (old) await usernameIndex.del(old);
    await usernameIndex.set(name, u.id);
    return json(res, 200, { ok: true, username: name });
  }));

  // Change email: verify the password, then email a confirmation link to the NEW address. The
  // swap only happens when that link is clicked (so a typo/attacker can't move your login).
  on('POST', /^\/account\/api\/change-email$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024);
    const newEmail = String(b.newEmail || '').toLowerCase().trim();
    if (!EMAIL_RE.test(newEmail)) return json(res, 400, { error: 'Enter a valid email address.' });
    if (!verifyPassword(String(b.password || ''), u.pwHash)) return json(res, 401, { error: 'Password is incorrect.' });
    if (newEmail === u.email) return json(res, 400, { error: 'That is already your email.' });
    // Generic response; only send if the address is free (no enumeration of existing accounts).
    if (!userByEmail(newEmail)) {
      const token = randomToken(32);
      await store.put('tokens', sha256(token), { type: 'email-change', uid: u.id, newEmail, exp: now() + cfg.tokenTtlMs });
      const url = `${cfg.publicOrigin}/account/verify-email?token=${token}`;
      if (mailRl.allow('mail:' + newEmail))
        await mailer.send({ to: newEmail, subject: 'Confirm your new Blockle email',
          text: `Confirm this address for your Blockle account:\n\n${url}\n\nThis link expires in 15 minutes. If you didn't request this, you can ignore it.` });
    }
    return json(res, 200, { ok: true, message: 'Check the new address for a confirmation link.' });
  }));

  on('GET', /^\/account\/api\/verify-email$/, async (req, res, url) => {
    const token = url.searchParams.get('token') || '';
    const rec = store.get('tokens', sha256(token));
    if (!rec || rec.type !== 'email-change' || rec.exp < now()) return json(res, 400, { error: 'Invalid or expired link.' });
    if (userByEmail(rec.newEmail)) { await store.del('tokens', sha256(token)); return json(res, 409, { error: 'That email is now in use.' }); }
    const u = store.get('users', rec.uid);
    if (!u) { await store.del('tokens', sha256(token)); return json(res, 400, { error: 'Account not found.' }); }
    await store.del('tokens', sha256(token));
    const old = u.email;
    await store.update('users', rec.uid, (x) => { if (x) x.email = rec.newEmail; return x; });
    await emailIndex.del(old);
    await emailIndex.set(rec.newEmail, rec.uid);
    return json(res, 200, { ok: true });
  });

  // Change password: verify the current one, set the new one, and re-issue THIS device's session
  // (every other session is revoked). Keeps the user signed in here without a round-trip to login.
  on('POST', /^\/account\/api\/change-password$/, authed(async (req, res, { sess, u }) => {
    const b = await readJson(req, 16 * 1024);
    if (!verifyPassword(String(b.current || ''), u.pwHash)) return json(res, 401, { error: 'Current password is incorrect.' });
    const next = String(b.next || '');
    if (next.length < 10) return json(res, 400, { error: 'New password must be at least 10 characters.' });
    await store.update('users', u.id, (x) => { if (x) x.pwHash = hashPassword(next); return x; });
    await sessions.destroyAllForUser(u.id); // revoke everything, incl. this one…
    const { id, csrf } = await sessions.create(u.id, { ip: clientIp(req), ua: req.headers['user-agent'] }); // …then re-issue here
    // migrating to a Domain-scoped cookie? drop any stale host-only blk_sess first so the
    // browser doesn't keep sending two values for the same name.
    if (cfg.cookieDomain) clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure });
    setCookie(res, SESSION_COOKIE, id, { maxAgeMs: cfg.sessionAbsoluteMs, secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    const resp = { ok: true, csrf };
    if (req.headers['x-blockle-client']) resp.token = id;
    return json(res, 200, resp);
  }));

  // Delete the account (danger zone): requires the password, and a 2FA code if 2FA is on. Wipes
  // the user, email index, all sessions, the encrypted backup blob, and any pending tokens. The
  // social profile lives in a separate service and is not touched here.
  on('POST', /^\/account\/api\/delete-account$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024);
    if (!verifyPassword(String(b.password || ''), u.pwHash)) return json(res, 401, { error: 'Password is incorrect.' });
    if (u.totpEnabled && !totpVerify(u.totpSecret, String(b.totp || ''), now())) return json(res, 401, { error: 'Enter your 2FA code to delete the account.' });
    await sessions.destroyAllForUser(u.id);
    await store.del('backups', u.id);
    await store.del('users', u.id);
    await emailIndex.del(u.email);
    if (u.username) await usernameIndex.del(u.username);
    for (const [k, rec] of store.entries('tokens')) if (rec.uid === u.id) await store.del('tokens', k);
    clearCookie(res, SESSION_COOKIE, { secure: cfg.cookieSecure, domain: cfg.cookieDomain });
    return json(res, 200, { ok: true });
  }));

  on('POST', /^\/account\/api\/request-reset$/, async (req, res) => {
    if (!sameOrigin(req, cfg)) return json(res, 403, { error: 'origin' });
    if (!loginIpRl.allow('reset:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 64 * 1024);
    const email = String(b.email || '').toLowerCase().trim();
    const u = userByEmail(email);
    if (u) {
      const token = randomToken(32);
      await store.put('tokens', sha256(token), { type: 'reset', uid: u.id, exp: now() + cfg.tokenTtlMs });
      const url = `${cfg.publicOrigin}/account/reset?token=${token}`;
      if (mailRl.allow('mail:' + email))
        await mailer.send({ to: email, subject: 'Reset your Blockle password',
          text: `Reset your password:\n\n${url}\n\nThis link expires in 15 minutes. If you didn't request this, ignore it — your password is unchanged.` });
    }
    return json(res, 200, { ok: true, message: 'If that account exists, a reset link is on its way.' });
  });

  on('POST', /^\/account\/api\/reset$/, async (req, res) => {
    if (!sameOrigin(req, cfg)) return json(res, 403, { error: 'origin' });
    const b = await readJson(req, 64 * 1024);
    const token = String(b.token || '');
    const password = String(b.password || '');
    const rec = store.get('tokens', sha256(token));
    if (!rec || rec.type !== 'reset' || rec.exp < now()) return json(res, 400, { error: 'Invalid or expired link.' });
    if (password.length < 10) return json(res, 400, { error: 'Password must be at least 10 characters.' });
    await store.del('tokens', sha256(token));
    await store.update('users', rec.uid, (u) => { if (u) u.pwHash = hashPassword(password); return u; });
    await sessions.destroyAllForUser(rec.uid); // every existing session is revoked
    return json(res, 200, { ok: true });
  });

  // --- 2FA ----------------------------------------------------------------------------------
  on('POST', /^\/account\/api\/2fa\/setup$/, authed(async (req, res, { sess, u }) => {
    const secret = totpSecret();
    await store.update('users', u.id, (x) => { if (x) x.pendingTotp = secret; return x; });
    return json(res, 200, { secret, uri: totpUri(secret, u.email) });
  }));

  on('POST', /^\/account\/api\/2fa\/enable$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024);
    const secret = u.pendingTotp;
    if (!secret || !totpVerify(secret, String(b.totp || ''), now())) return json(res, 400, { error: 'Code did not match. Try again.' });
    const recovery = genRecoveryCodes();
    await store.update('users', u.id, (x) => {
      if (!x) return x;
      x.totpSecret = secret; x.totpEnabled = true; x.pendingTotp = null;
      x.recoveryHashes = recovery.map((c) => sha256(c)); return x;
    });
    return json(res, 200, { ok: true, recovery });
  }));

  // Regenerate recovery codes (requires a current 2FA code). Invalidates the old set.
  on('POST', /^\/account\/api\/2fa\/recovery$/, authed(async (req, res, { u }) => {
    if (!u.totpEnabled) return json(res, 400, { error: 'Turn on two-factor first.' });
    const b = await readJson(req, 16 * 1024);
    if (!totpVerify(u.totpSecret, String(b.totp || ''), now())) return json(res, 401, { error: 'Enter a valid 2FA code.' });
    const recovery = genRecoveryCodes();
    await store.update('users', u.id, (x) => { if (x) x.recoveryHashes = recovery.map((c) => sha256(c)); return x; });
    return json(res, 200, { ok: true, recovery });
  }));

  on('POST', /^\/account\/api\/2fa\/disable$/, authed(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024);
    if (!verifyPassword(String(b.password || ''), u.pwHash)) return json(res, 401, { error: 'Password is incorrect.' });
    await store.update('users', u.id, (x) => { if (x) { x.totpEnabled = false; x.totpSecret = null; x.recoveryHashes = []; } return x; });
    return json(res, 200, { ok: true });
  }));

  // --- zero-knowledge wallet backup ---------------------------------------------------------
  // The body is opaque ciphertext the client produced; the server stores and returns it and
  // CANNOT decrypt it. No passphrase/key ever reaches here.
  // Backup ops are step-up protected: 2FA must be enrolled AND a fresh code supplied. Fails
  // closed — a session alone can never read/overwrite/delete the (opaque) backup blob.
  function require2fa(req, u) {
    if (!u.totpEnabled) return false;
    return totpVerify(u.totpSecret, String(req.headers['x-totp'] || ''), now());
  }

  on('PUT', /^\/account\/api\/backup$/, authed(async (req, res, { u }) => {
    if (!require2fa(req, u)) return json(res, 403, u.totpEnabled
      ? { error: '2fa', message: 'Enter your 2FA code.' }
      : { error: '2fa_setup_required', message: 'Enable two-factor authentication to use encrypted backup.' });
    const b = await readJson(req, cfg.backupMaxBytes);
    const ct = String(b.ciphertext || '');
    if (!ct || !/^[A-Za-z0-9+/=_-]+$/.test(ct) || ct.length > cfg.backupMaxBytes)
      return json(res, 400, { error: 'Backup payload invalid.' });
    const meta = b.meta && typeof b.meta === 'object' ? sanitizeMeta(b.meta) : {};
    await store.update('backups', u.id, (rec) => {
      rec = rec || { versions: [] };
      rec.versions.unshift({ ciphertext: ct, meta, createdAt: now() });
      rec.versions = rec.versions.slice(0, 10); // keep last 10
      return rec;
    });
    return json(res, 200, { ok: true });
  }));

  on('GET', /^\/account\/api\/backup$/, authed(async (req, res, { u }) => {
    if (!require2fa(req, u)) return json(res, 403, u.totpEnabled
      ? { error: '2fa', message: 'Enter your 2FA code.' }
      : { error: '2fa_setup_required', message: 'Enable two-factor authentication to use encrypted backup.' });
    const rec = store.get('backups', u.id);
    if (!rec || !rec.versions.length) return json(res, 404, { error: 'No backup stored.' });
    return json(res, 200, { latest: rec.versions[0], versions: rec.versions.map((v, i) => ({ i, meta: v.meta, createdAt: v.createdAt })) });
  }));

  on('DELETE', /^\/account\/api\/backup$/, authed(async (req, res, { u }) => {
    if (!require2fa(req, u)) return json(res, 403, u.totpEnabled
      ? { error: '2fa', message: 'Enter your 2FA code.' }
      : { error: '2fa_setup_required', message: 'Enable two-factor authentication to use encrypted backup.' });
    await store.del('backups', u.id);
    return json(res, 200, { ok: true });
  }));

  // --- paid tier ----------------------------------------------------------------------------
  // The purchasable tiers: Blockle Copilot and Copilot Pro only. A tier is offered ONLY when
  // its PayPal plan id is configured, so the catalog is empty until the live plans exist —
  // nothing to buy, no broken checkout. Order = how they're shown (entry tier first).
  const planCatalog = () => [
    { tier: 'copilot', name: 'Blockle Alien', price: cfg.copilotPrice, ccy: cfg.planCurrency, planId: cfg.copilotPlanId },
    { tier: 'copilot_pro', name: 'Blockle Alien Pro', price: cfg.copilotProPrice, ccy: cfg.planCurrency, planId: cfg.copilotProPlanId },
  ].filter((p) => p.planId);
  const planByTier = (tier) => planCatalog().find((p) => p.tier === tier) || null;
  const planByPlanId = (id) => planCatalog().find((p) => p.planId === id) || null;

  on('GET', /^\/account\/api\/plans$/, (req, res) =>
    json(res, 200, { plans: planCatalog().map(({ tier, name, price, ccy }) => ({ tier, name, price, ccy })), billing: !paypal.disabled }));

  on('POST', /^\/account\/api\/subscribe$/, authed(async (req, res, { u }) => {
    if (paypal.disabled) return json(res, 503, { error: 'Billing is not configured yet.' });
    const b = await readJson(req, 4 * 1024).catch(() => ({}));
    // Pick the requested tier's plan; fall back to the catalog's entry tier (or the legacy Pro plan).
    const chosen = (b && b.tier && planByTier(b.tier)) || planCatalog()[0] || null;
    const planId = chosen ? chosen.planId : cfg.paypalPlanId;
    if (!planId) return json(res, 503, { error: 'That plan is not available yet.' });
    try {
      const sub = await paypal.createSubscription(u.id,
        `${cfg.publicOrigin}/account?sub=ok`, `${cfg.publicOrigin}/account?sub=cancel`, planId);
      return json(res, 200, { approveUrl: sub.approveUrl, id: sub.id, tier: chosen ? chosen.tier : null });
    } catch { return json(res, 502, { error: 'Could not start checkout. Please try again.' }); }
  }));

  // Entitlement changes ONLY here, and only after the webhook signature verifies.
  on('POST', /^\/account\/api\/paypal\/webhook$/, async (req, res) => {
    const raw = (await readBody(req, 512 * 1024)).toString('utf8');
    let verified = false;
    try { verified = await paypal.verifyWebhook(req.headers, raw); } catch { verified = false; }
    if (!verified) return json(res, 400, { error: 'unverified' });
    let event; try { event = JSON.parse(raw); } catch { return json(res, 400, { error: 'bad' }); }
    // Atomic idempotency: record the event id and detect a duplicate in one write.
    let dup = false;
    if (event.id) {
      await store.update('webhookEvents', event.id, (existing) => {
        if (existing) { dup = true; return undefined; }
        return { at: now(), type: event.event_type };
      });
    }
    if (dup) return json(res, 200, { ok: true, dup: true });
    const ent = entitlementFromEvent(event);
    if (ent && ent.userId) {
      const plan = ent.planId ? planByPlanId(ent.planId) : null;
      await store.update('users', ent.userId, (u) => {
        if (!u) return u;
        u.sub = {
          active: ent.active,
          subId: ent.subId,
          plan: plan ? plan.name : cfg.planName,
          tier: plan ? plan.tier : (u.sub && u.sub.tier) || 'pro',
          planId: ent.planId || (u.sub && u.sub.planId) || null,
        };
        return u;
      });
    }
    return json(res, 200, { ok: true });
  });

  // --- free trial ---------------------------------------------------------------------------
  // Start the one-time 7-day Copilot trial (no payment method). Idempotent-ish: returns the
  // live trial if one is already running; refuses a second trial once used, and is a no-op for
  // a paid subscriber (they're already entitled). This is what the wallet calls the first time a
  // user tries to arm a LIVE bot without entitlement.
  on('POST', /^\/account\/api\/trial\/start$/, authed(async (req, res, { u }) => {
    if (cfg.trialDays <= 0) return json(res, 403, { error: 'Trials are not available.' });
    const cur = u.sub || {};
    if (cur.active && cur.tier && cur.tier !== 'free')
      return json(res, 200, { sub: subView(cur), already: 'subscribed' });
    if (cur.trialStartedAt)
      return json(res, 409, { error: 'Your free trial has already been used.', sub: subView(cur) });
    const trialEnd = now() + cfg.trialDays * 24 * 60 * 60 * 1000;
    let saved = null;
    await store.update('users', u.id, (x) => {
      if (!x) return x;
      x.sub = { ...(x.sub || {}), active: !!(x.sub && x.sub.active), tier: (x.sub && x.sub.tier) || 'free',
        trialTier: cfg.trialTier, trialStartedAt: now(), trialEnd };
      saved = x.sub; return x;
    });
    return json(res, 200, { sub: subView(saved), trialDays: cfg.trialDays });
  }));

  // --- in-app purchase (Apple StoreKit / Google Play) ---------------------------------------
  // A verified store purchase updates the SAME user.sub the PayPal webhook writes, so the whole
  // app reads one entitlement regardless of where the user paid. Writes go through here only
  // after cryptographic verification (Apple JWS) or an authenticated Play API lookup (Google).
  // Store webhooks (Apple/Google) don't reliably carry our user id, so renewals/revocations are
  // matched back to the user by the subId recorded at verify time (originalTransactionId / Play
  // purchaseToken). Small-scale linear scan over the flat user store.
  const findUserBySubId = (subId) => subId ? store.all('users').find((u) => u.sub && u.sub.subId === subId) || null : null;
  const setStoreSub = (userId, { tier, active, subId, provider, expiresMs, productId }) =>
    store.update('users', userId, (u) => {
      if (!u) return u;
      u.sub = {
        ...(u.sub || {}),
        active: !!active, tier: active ? tier : 'free', subId: subId || (u.sub && u.sub.subId) || null,
        plan: tier === 'copilot_pro' ? 'Blockle Alien Pro' : tier === 'copilot' ? 'Blockle Alien' : (u.sub && u.sub.plan) || null,
        provider: provider || 'store', productId: productId || (u.sub && u.sub.productId) || null,
        expiresAt: expiresMs || null,
      };
      // A real paid subscription supersedes any leftover trial window.
      if (active) u.sub.trialEnd = u.sub.trialEnd && u.sub.trialEnd > now() ? u.sub.trialEnd : u.sub.trialEnd;
      return u;
    });

  on('POST', /^\/account\/api\/iap\/apple\/verify$/, authed(async (req, res, { u }) => {
    if (appleStore.disabled) return json(res, 503, { error: 'Apple purchases are not configured.' });
    const b = await readJson(req, 64 * 1024).catch(() => ({}));
    const receipt = b && (b.receiptData || b.signedTransactionInfo || b.jws || b.transaction);
    if (!receipt) return json(res, 400, { error: 'Missing receipt.' });
    let txn; try { txn = await appleStore.verifyTransaction(receipt); } catch { return json(res, 400, { error: 'Could not verify that purchase.' }); }
    const tier = productTier(cfg, txn.productId);
    if (!tier) return json(res, 400, { error: 'Unknown product.' });
    await setStoreSub(u.id, { tier, active: txn.active, subId: txn.originalTransactionId, provider: 'apple', expiresMs: txn.expiresMs, productId: txn.productId });
    return json(res, 200, { sub: subView(store.get('users', u.id).sub) });
  }));

  on('POST', /^\/account\/api\/iap\/google\/verify$/, authed(async (req, res, { u }) => {
    if (googleStore.disabled) return json(res, 503, { error: 'Google purchases are not configured.' });
    const b = await readJson(req, 16 * 1024).catch(() => ({}));
    if (!b || !b.purchaseToken || !b.productId) return json(res, 400, { error: 'Missing purchase token or product.' });
    let r; try { r = await googleStore.verifyPurchase(b.productId, b.purchaseToken); } catch { return json(res, 400, { error: 'Could not verify that purchase.' }); }
    const tier = productTier(cfg, r.productId || b.productId);
    if (!tier) return json(res, 400, { error: 'Unknown product.' });
    await setStoreSub(u.id, { tier, active: r.active, subId: b.purchaseToken, provider: 'google', expiresMs: r.expiresMs, productId: r.productId || b.productId });
    return json(res, 200, { sub: subView(store.get('users', u.id).sub) });
  }));

  // Apple App Store Server Notifications V2 — a signed JWS; the custom_id/appAccountToken isn't
  // always present, so we key renewals/revocations off the originalTransactionId recorded at
  // verify time. notificationType REFUND/REVOKE/EXPIRED -> deactivate.
  on('POST', /^\/account\/api\/iap\/apple\/webhook$/, async (req, res) => {
    const raw = (await readBody(req, 512 * 1024)).toString('utf8');
    let body; try { body = JSON.parse(raw); } catch { return json(res, 400, { error: 'bad' }); }
    let ent; try { ent = await appleStore.entitlementFromNotification(body.signedPayload); } catch { ent = null; }
    if (!ent) return json(res, 200, { ok: true, ignored: true });
    const tier = productTier(cfg, ent.productId);
    const target = findUserBySubId(ent.originalTransactionId);
    if (target && tier) {
      const active = ent.active && !/REFUND|REVOKE|EXPIRED|GRACE_PERIOD_EXPIRED/i.test(ent.notificationType || '');
      await setStoreSub(target.id, { tier, active, subId: ent.originalTransactionId, provider: 'apple', expiresMs: ent.expiresMs, productId: ent.productId });
    }
    return json(res, 200, { ok: true });
  });

  // Google Real-time Developer Notifications (Pub/Sub push). Guard the public push URL with a
  // shared ?token= (Google lets you append a query string to the push endpoint). Re-verify via
  // the API inside entitlementFromRtdn — never trust the push body alone.
  on('POST', /^\/account\/api\/iap\/google\/webhook$/, async (req, res, url) => {
    if (cfg.googleRtdnToken && (url.searchParams.get('token') || '') !== cfg.googleRtdnToken)
      return json(res, 403, { error: 'forbidden' });
    const raw = (await readBody(req, 512 * 1024)).toString('utf8');
    let body; try { body = JSON.parse(raw); } catch { return json(res, 400, { error: 'bad' }); }
    let ent; try { ent = await googleStore.entitlementFromRtdn(body); } catch { ent = null; }
    if (ent) {
      const tier = productTier(cfg, ent.productId);
      const target = findUserBySubId(ent.purchaseToken);
      if (target && tier) await setStoreSub(target.id, { tier, active: ent.active, subId: ent.purchaseToken, provider: 'google', expiresMs: ent.expiresMs, productId: ent.productId });
    }
    return json(res, 200, { ok: true });
  });

  // --- business organizations, member/driver invites, RBAC, fail-closed KYB ----------------
  // An ORG is a business. Its creator is the `owner`; other emails are invited with a role
  // (admin / fulfillment staff / delivery driver). Membership is org-scoped and capability-gated
  // (see orgs.js ROLE_CAPS) so a driver only ever reaches delivery actions. KYB is FAIL-CLOSED:
  // AI triage is advisory only, the gate decision is made in code, and a cannabis business can
  // never be auto-approved or go live (no authoritative license-registry check is wired).
  const ORG_INVITE_ROLES = new Set(INVITABLE_ROLES);
  const memberOf = (orgId, uid) => store.get('orgmembers', `${orgId}:${uid}`);

  const orgSummary = (org, role) => ({
    id: org.id, name: org.name, slug: org.slug, createdAt: org.createdAt,
    myRole: role || null,
    kyb: org.kyb && org.kyb.submittedAt
      ? { status: org.kyb.status, cannabis: !!org.kyb.cannabis, submittedAt: org.kyb.submittedAt }
      : { status: org.kyb ? org.kyb.status : 'pending', cannabis: false, submittedAt: null },
    publish: publishEligibility(org),
  });
  const memberView = (mrec, user) => ({ uid: mrec.uid, role: mrec.role, email: user?.email || null, username: user?.username || null, addedAt: mrec.addedAt });
  const inviteView = (inv) => ({ id: inv.id, email: inv.email, role: inv.role, status: inv.status, createdAt: inv.createdAt, expiresAt: inv.expiresAt, acceptedAt: inv.acceptedAt || null });
  const kybView = (kyb) => ({
    status: kyb.status,
    cannabis: !!kyb.cannabis,
    submittedAt: kyb.submittedAt || null,
    legalName: kyb.legalName || null,
    registrationId: kyb.registrationId || null,
    address: kyb.address || null,
    contactName: kyb.contactName || null,
    contactEmail: kyb.contactEmail || null,
    ownerAttested: !!kyb.ownerAttested,
    // 21+ is an ATTESTATION only — identity/liveness is NOT verified. `verified` is always false.
    ageVerification: kyb.ageVerification || { method: 'self_attestation', attested21: false, verified: false },
    license: kyb.cannabis
      ? { number: kyb.licenseNumber || null, state: kyb.licenseState || null, termsVersion: kyb.cannabisTermsVersion || null, registryVerified: false }
      : null,
    autoApproved: !!kyb.autoApproved,
    reasons: kyb.reasons || [],
    triage: kyb.triage || null,
    decision: kyb.decision || null,
  });

  // "<inviteId>.<token>" — the token is the bearer capability for an invite.
  const parseInviteToken = (raw) => {
    const s = String(raw || '');
    const dot = s.indexOf('.');
    if (dot < 1) return null;
    return { id: s.slice(0, dot), token: s.slice(dot + 1) };
  };
  // Resolve + authorize an invite token with a constant-time hash compare (and a dummy compare
  // when the invite is absent, so existence isn't revealed by timing).
  const resolveInvite = (parsed) => {
    if (!parsed || !parsed.id || !parsed.token) return { ok: false, code: 400, error: 'bad invite' };
    const inv = store.get('orginvites', parsed.id);
    const expected = inv ? inv.tokenHash : sha256('absent-invite-placeholder');
    const match = timingSafeEqualStr(expected, sha256(parsed.token));
    if (!inv || !match) return { ok: false, code: 404, error: 'invalid or expired invite' };
    if (inv.status !== 'pending') return { ok: false, code: 409, error: 'invite already ' + inv.status };
    if (now() > inv.expiresAt) return { ok: false, code: 410, error: 'invite expired' };
    return { ok: true, inv };
  };

  // authed + org membership + capability. Non-members get an indistinguishable 404 (can't probe).
  const orgCap = (cap, fn) => authed(async (req, res, ctx) => {
    const orgId = ctx.m[1];
    const org = store.get('orgs', orgId);
    if (!org) return json(res, 404, { error: 'not found' });
    const mrec = memberOf(orgId, ctx.u.id);
    if (!mrec) return json(res, 404, { error: 'not found' });
    if (cap && !roleHasCap(mrec.role, cap)) return json(res, 403, { error: 'forbidden' });
    return fn(req, res, { ...ctx, org, role: mrec.role });
  });

  // Create a business org (caller becomes owner).
  on('POST', /^\/account\/api\/orgs$/, authed(async (req, res, { u }) => {
    if (!loginIpRl.allow('org:' + u.id)) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 16 * 1024);
    const name = String(b.name || '').trim().slice(0, 80);
    if (name.length < 2) return json(res, 400, { error: 'Enter a business name (2–80 chars).' });
    const id = randomToken(9);
    const org = { id, name, slug: slugify(name), ownerUid: u.id, createdAt: now(), kyb: { status: 'pending', submittedAt: null }, live: false };
    await store.put('orgs', id, org);
    await store.put('orgmembers', `${id}:${u.id}`, { orgId: id, uid: u.id, role: 'owner', addedAt: now(), invitedBy: null });
    return json(res, 200, { ok: true, org: orgSummary(org, 'owner') });
  }));

  // List the orgs the caller belongs to (with their role in each).
  on('GET', /^\/account\/api\/orgs$/, authed(async (req, res, { u }) => {
    const mine = [];
    for (const [, mrec] of store.entries('orgmembers')) {
      if (mrec.uid !== u.id) continue;
      const org = store.get('orgs', mrec.orgId);
      if (org) mine.push(orgSummary(org, mrec.role));
    }
    mine.sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
    return json(res, 200, { orgs: mine });
  }));

  // Org detail. Any member sees the summary; members/KYB only if their role grants the cap.
  on('GET', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})$/, orgCap(null, async (req, res, { org, role, u }) => {
    const out = { org: orgSummary(org, role), caps: ROLE_CAPS[role] || [] };
    if (roleHasCap(role, 'org:members:view')) {
      const members = [];
      for (const [, mrec] of store.entries('orgmembers')) {
        if (mrec.orgId !== org.id) continue;
        members.push(memberView(mrec, store.get('users', mrec.uid)));
      }
      members.sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0));
      out.members = members;
    }
    if (roleHasCap(role, 'kyb:view') && org.kyb && org.kyb.submittedAt) out.kyb = kybView(org.kyb);
    return json(res, 200, out);
  }));

  // Create an invite to the org. Owner/admin only (org:invite). Only the owner can invite admins.
  on('POST', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/invites$/, orgCap('org:invite', async (req, res, { org, role, u }) => {
    if (!loginIpRl.allow('orginv:' + u.id)) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 16 * 1024);
    const email = String(b.email || '').toLowerCase().trim();
    const inviteRole = String(b.role || '').trim();
    if (!EMAIL_RE.test(email)) return json(res, 400, { error: 'Enter a valid email to invite.' });
    if (!ORG_INVITE_ROLES.has(inviteRole)) return json(res, 400, { error: 'Role must be one of: ' + INVITABLE_ROLES.join(', ') });
    if (inviteRole === 'admin' && role !== 'owner') return json(res, 403, { error: 'Only the owner can invite admins.' });
    const id = randomToken(8);
    const token = randomToken(24);
    const rec = {
      id, orgId: org.id, email, role: inviteRole, tokenHash: sha256(token),
      status: 'pending', createdAt: now(), expiresAt: now() + inviteTtlMs,
      createdBy: u.id, acceptedUid: null, acceptedAt: null,
    };
    await store.put('orginvites', id, rec);
    const acceptUrl = `${cfg.publicOrigin}/account/business?invite=${id}.${token}`;
    // Reuse the existing mailer (no new SMTP secret). Always return the link so the flow works
    // even if delivery fails; report the send outcome as an openItem.
    let emailed = false;
    try {
      await mailer.send({
        to: email,
        subject: `You're invited to ${org.name} on Blockle`,
        text: `You've been invited to join ${org.name} as ${inviteRole}.\n\nAccept your invite:\n${acceptUrl}\n\nThis link expires in 7 days. If you didn't expect this, you can ignore this email.`,
      });
      emailed = true;
    } catch { emailed = false; }
    const openItems = emailed ? [] : ['Invite email was not delivered — share the accept link with the invitee directly.'];
    return json(res, 200, { ok: true, invite: inviteView(rec), acceptUrl, emailed, openItems });
  }));

  // List invites for an org (owner/admin).
  on('GET', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/invites$/, orgCap('org:invite', async (req, res, { org }) => {
    const list = [];
    for (const [, inv] of store.entries('orginvites')) if (inv.orgId === org.id) list.push(inviteView(inv));
    list.sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
    return json(res, 200, { invites: list });
  }));

  // Revoke a pending invite (owner/admin).
  on('POST', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/invites\/([A-Za-z0-9_-]{4,40})\/revoke$/, orgCap('org:invite', async (req, res, { org, m }) => {
    const inviteId = m[2];
    const inv = store.get('orginvites', inviteId);
    if (!inv || inv.orgId !== org.id) return json(res, 404, { error: 'not found' });
    if (inv.status === 'pending') { inv.status = 'revoked'; await store.put('orginvites', inviteId, inv); }
    return json(res, 200, { ok: true, invite: inviteView(inv) });
  }));

  // Look up an invite by its token (to render the accept screen). The token is the capability;
  // no session required (the invitee may be about to sign up). Rate-limited per IP.
  on('GET', /^\/account\/api\/orgs\/invites\/lookup$/, async (req, res, url) => {
    if (!loginIpRl.allow('invlook:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const r = resolveInvite(parseInviteToken(url.searchParams.get('token')));
    if (!r.ok) return json(res, r.code, { error: r.error });
    const org = store.get('orgs', r.inv.orgId);
    return json(res, 200, { invite: { email: r.inv.email, role: r.inv.role, orgName: org ? org.name : null, expiresAt: r.inv.expiresAt } });
  });

  // Accept an invite. The caller must be signed in AS the invited email, then is bound to the
  // org with the invited role. Single-use (the invite flips to accepted).
  on('POST', /^\/account\/api\/orgs\/invites\/accept$/, authed(async (req, res, { u }) => {
    if (!loginIpRl.allow('invacc:' + u.id)) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 16 * 1024);
    const r = resolveInvite(parseInviteToken(b.token));
    if (!r.ok) return json(res, r.code, { error: r.error });
    const inv = r.inv;
    if (String(u.email || '').toLowerCase() !== inv.email) {
      return json(res, 403, { error: `This invite was sent to ${inv.email}. Sign in with that email to accept.` });
    }
    const existing = memberOf(inv.orgId, u.id);
    if (!existing) {
      await store.put('orgmembers', `${inv.orgId}:${u.id}`, { orgId: inv.orgId, uid: u.id, role: inv.role, addedAt: now(), invitedBy: inv.createdBy });
    }
    inv.status = 'accepted'; inv.acceptedUid = u.id; inv.acceptedAt = now();
    await store.put('orginvites', inv.id, inv);
    const org = store.get('orgs', inv.orgId);
    return json(res, 200, { ok: true, org: orgSummary(org, (existing && existing.role) || inv.role) });
  }));

  // Submit KYB for an org (owner/admin). Runs advisory AI triage, then the code gate decides.
  on('POST', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/kyb$/, orgCap('kyb:submit', async (req, res, { org, u }) => {
    if (!loginIpRl.allow('kyb:' + u.id)) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 64 * 1024);
    const v = validateKybInput(b);
    if (!v.ok) return json(res, 400, { error: v.error });
    const clean = v.clean;
    // AI-assisted triage on the self-hosted LLM — ADVISORY ONLY, fails closed to needs_review.
    const verdict = await kybTriage(clean);
    // THE GATE: plain code decides, never the model. Cannabis can never be auto-approved here.
    const decision = decideKybStatus({ input: clean, verdict });
    const kyb = {
      status: decision.status,
      cannabis: clean.cannabis,
      submittedAt: now(),
      legalName: clean.legalName,
      registrationId: clean.registrationId,
      address: clean.address,
      contactName: clean.contactName,
      contactEmail: clean.contactEmail,
      ownerAttested: clean.ownerAttested,
      ageVerification: { method: 'self_attestation', attested21: !!clean.ageAttested21, verified: false, attestedAt: now() },
      autoApproved: decision.autoApproved,
      reasons: decision.reasons,
      triage: { verdict: verdict.verdict, riskFlags: verdict.riskFlags || [], reasons: verdict.reasons || [], ok: verdict.ok !== false, model: verdict.model || kybModel, at: verdict.at || now() },
      submittedBy: u.id,
    };
    if (clean.cannabis) {
      kyb.licenseNumber = clean.licenseNumber;
      kyb.licenseState = clean.licenseState;
      kyb.cannabisTermsVersion = clean.cannabisTermsVersion;
      kyb.licenseRegistryVerified = false; // NEVER true in this scaffold — no registry is wired.
    }
    org.kyb = kyb;
    org.live = false; // publishing/go-live is a separate gate (canPublish / biz.rs embed-verify).
    await store.put('orgs', org.id, org);
    return json(res, 200, { ok: true, kyb: kybView(kyb), publish: publishEligibility(org) });
  }));

  // View an org's KYB status (member with kyb:view).
  on('GET', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/kyb$/, orgCap('kyb:view', async (req, res, { org }) => {
    if (!org.kyb || !org.kyb.submittedAt) return json(res, 200, { kyb: { status: 'pending' }, publish: publishEligibility(org) });
    return json(res, 200, { kyb: kybView(org.kyb), publish: publishEligibility(org) });
  }));

  // Driver/fulfillment-scoped read — demonstrates RBAC: a driver reaches this but NOT members,
  // invites, or KYB. (Scaffold: deliveries are not populated by a fulfillment pipeline yet.)
  on('GET', /^\/account\/api\/orgs\/([A-Za-z0-9_-]{4,40})\/deliveries$/, orgCap('delivery:view', async (req, res, { org, role }) => {
    return json(res, 200, { role, deliveries: Array.isArray(org.deliveries) ? org.deliveries : [] });
  }));

  // Operator (platform admin) KYB review. Fail-closed: cannabis can never be approved here.
  on('GET', /^\/account\/api\/admin\/kyb$/, adminOnly((req, res) => {
    const out = [];
    for (const [, org] of store.entries('orgs')) {
      if (org.kyb && org.kyb.submittedAt) out.push({ orgId: org.id, name: org.name, kyb: kybView(org.kyb) });
    }
    out.sort((a, b) => (b.kyb.submittedAt || 0) - (a.kyb.submittedAt || 0));
    return json(res, 200, { submissions: out });
  }));

  on('POST', /^\/account\/api\/admin\/kyb\/decide$/, adminOnly(async (req, res, { u }) => {
    const b = await readJson(req, 16 * 1024);
    const org = store.get('orgs', String(b.orgId || ''));
    if (!org || !org.kyb || !org.kyb.submittedAt) return json(res, 404, { error: 'no submission' });
    const action = String(b.decision || '').toLowerCase();
    const note = String(b.note || '').slice(0, 1000);
    if (!['approve', 'reject', 'needs_review'].includes(action)) return json(res, 400, { error: 'decision must be approve|reject|needs_review' });
    // FAIL-CLOSED: a cannabis business can NEVER be approved to go live here — authoritative
    // state license-registry verification is not wired, so there is no basis to approve.
    if (org.kyb.cannabis && action === 'approve') {
      return json(res, 400, { error: 'Cannabis go-live is blocked: authoritative state license-registry verification is not wired. Approval cannot be completed in-product.' });
    }
    const statusMap = { approve: 'approved', reject: 'rejected', needs_review: 'needs_review' };
    org.kyb.status = statusMap[action];
    org.kyb.decision = { by: u.id, action, note, at: now() };
    org.kyb.reasons = [...(org.kyb.reasons || []), `operator_${action}${note ? ': ' + note : ''}`].slice(-20);
    await store.put('orgs', org.id, org);
    return json(res, 200, { ok: true, kyb: kybView(org.kyb), publish: publishEligibility(org) });
  }));

  // --- support tickets ----------------------------------------------------------------------
  on('POST', /^\/account\/api\/tickets$/, async (req, res) => {
    if (!sameOrigin(req, cfg)) return json(res, 403, { error: 'origin' });
    if (!loginIpRl.allow('ticket:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 64 * 1024);
    const sess = await currentSession(req);
    const email = sess ? store.get('users', sess.uid)?.email : String(b.email || '').toLowerCase().trim();
    const subject = String(b.subject || '').slice(0, 200);
    const body = String(b.body || '').slice(0, 8000);
    if (!EMAIL_RE.test(email || '') || !subject || !body) return json(res, 400, { error: 'Add a valid email, subject, and message.' });
    const id = randomToken(8);
    await store.put('tickets', id, {
      id, email, subject, status: 'open', createdAt: now(),
      messages: [{ from: 'user', body, at: now() }],
    });
    // notify support mailbox
    try { await mailer.send({ to: 'support@blockle.org', subject: `[ticket ${id}] ${subject}`, text: `From: ${email}\n\n${body}` }); } catch {}
    return json(res, 200, { ok: true, id });
  });

  // --- contact form (blockle.org/contact) -----------------------------------------------------
  // Public support/help form: the message is stored as a ticket (admin-visible)
  // AND delivered to alex@blockle.org. No account needed; rate-limited per IP.
  on('POST', /^\/account\/api\/contact$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('contact:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 32 * 1024).catch(() => ({}));
    const name = String(b.name || '').slice(0, 120).trim();
    const email = String(b.email || '').toLowerCase().trim();
    const topic = String(b.topic || 'support').slice(0, 40).trim();
    const message = String(b.message || '').slice(0, 8000).trim();
    if (!EMAIL_RE.test(email)) return json(res, 400, { error: 'Enter a valid email so we can reply.' });
    if (message.length < 5) return json(res, 400, { error: 'Write a message first.' });
    const id = randomToken(8);
    await store.put('tickets', id, {
      id, email, subject: `[contact:${topic}] ${name || email}`, status: 'open', createdAt: now(),
      messages: [{ from: 'user', body: message, at: now() }],
    });
    try {
      await mailer.send({
        to: 'alex@blockle.org',
        subject: `[blockle.org contact] ${topic} — ${name || email}`,
        text: `From: ${name ? name + ' <' + email + '>' : email}\nTopic: ${topic}\nTicket: ${id}\n\n${message}\n\n— sent via blockle.org/contact (reply directly to ${email})`,
      });
    } catch {}
    return json(res, 200, { ok: true, id });
  });

  // --- "list my coin" form (free wallet listing request -> alex@blockle.org) ------------------
  // Anyone can request their coin be added to the Blockle wallet - for FREE. The
  // request is stored as a ticket (admin-visible) AND emailed to alex@blockle.org.
  // No account needed; rate-limited per IP.
  on('POST', /^\/account\/api\/list-coin$/, async (req, res) => {
    res.setHeader('access-control-allow-origin', '*');
    if (!loginIpRl.allow('listcoin:' + clientIp(req))) return json(res, 429, { error: 'rate' });
    const b = await readJson(req, 32 * 1024).catch(() => ({}));
    const coin = String(b.coin || '').slice(0, 120).trim();
    const ticker = String(b.ticker || '').slice(0, 24).trim();
    const network = String(b.network || '').slice(0, 80).trim();
    const website = String(b.website || '').slice(0, 300).trim();
    const email = String(b.email || '').toLowerCase().trim();
    const notes = String(b.notes || '').slice(0, 4000).trim();
    if (!EMAIL_RE.test(email)) return json(res, 400, { error: 'Enter a valid email so we can reply.' });
    if (coin.length < 2 || ticker.length < 1) return json(res, 400, { error: 'Enter the coin name and ticker.' });
    const id = randomToken(8);
    await store.put('tickets', id, {
      id, email, subject: `[listing] ${ticker || coin}`, status: 'open', createdAt: now(),
      messages: [{
        from: 'user',
        body: `Coin: ${coin} (${ticker})\nNetwork: ${network}\nWebsite: ${website}\n\n${notes}`,
        at: now(),
      }],
    });
    try {
      await mailer.send({
        to: 'alex@blockle.org',
        subject: `[blockle wallet listing] ${ticker || coin}`,
        text: `A FREE wallet-listing request from blockle.org/wallet:\n\n`
          + `Coin:    ${coin}\nTicker:  ${ticker}\nNetwork: ${network || '(not given)'}\n`
          + `Website: ${website || '(not given)'}\nContact: ${email}\nTicket:  ${id}\n\n`
          + `Notes:\n${notes || '(none)'}\n\n-- reply directly to ${email}`,
      });
    } catch {}
    return json(res, 200, { ok: true, id });
  });

  // --- admin (role-gated) -------------------------------------------------------------------
  on('GET', /^\/account\/api\/admin\/stats$/, adminOnly((req, res) => {
    const users = store.all('users');
    const tickets = store.all('tickets');
    return json(res, 200, {
      users: users.length,
      verified: users.filter((u) => u.verified).length,
      subscribers: users.filter((u) => u.sub?.active).length,
      with2fa: users.filter((u) => u.totpEnabled).length,
      backups: store.all('backups').length,
      tickets: { open: tickets.filter((t) => t.status === 'open').length, total: tickets.length },
    });
  }));

  on('GET', /^\/account\/api\/admin\/traffic$/, adminOnly((req, res) => {
    try { return json(res, 200, trafficReport()); } catch (e) { return json(res, 500, { error: String(e && e.message) }); }
  }));

  on('GET', /^\/account\/api\/admin\/tickets$/, adminOnly((req, res) => {
    return json(res, 200, { tickets: store.all('tickets').sort((a, b) => b.createdAt - a.createdAt) });
  }));

  on('POST', /^\/account\/api\/admin\/ticket-reply$/, adminOnly(async (req, res) => {
    const b = await readJson(req, 64 * 1024);
    const t = store.get('tickets', String(b.id || ''));
    if (!t) return json(res, 404, { error: 'no ticket' });
    const reply = String(b.body || '').slice(0, 8000);
    if (!reply) return json(res, 400, { error: 'empty' });
    t.messages.push({ from: 'support', body: reply, at: now() });
    t.status = b.close ? 'closed' : 'open';
    await store.put('tickets', t.id, t);
    try { await mailer.send({ to: t.email, subject: `Re: [${t.id}] ${t.subject}`, text: reply }); } catch {}
    return json(res, 200, { ok: true });
  }));

  // --- middleware wrappers ------------------------------------------------------------------
  function authed(fn) {
    return async (req, res, url, m) => {
      const sess = await currentSession(req);
      if (!sess) return json(res, 401, { error: 'auth' });
      // Bearer-token (native wallet) requests aren't ambient, so CSRF doesn't apply to them;
      // cookie-based (browser) mutations still require the CSRF token + same-origin.
      if (req.method !== 'GET' && !sess.viaBearer && !requireCsrf(req, sess)) return json(res, 403, { error: 'csrf' });
      const u = store.get('users', sess.uid);
      if (!u) return json(res, 401, { error: 'auth' });
      return fn(req, res, { sess, u, url, m });
    };
  }
  // Hidden surface: ANY non-admin (including unauthenticated) gets an indistinguishable 404 —
  // never a 401, so the existence of admin routes can't be probed.
  function adminOnly(fn) {
    return async (req, res) => {
      const sess = await currentSession(req);
      const u = sess ? store.get('users', sess.uid) : null;
      if (!u || u.role !== 'admin') return json(res, 404, { error: 'not found' });
      if (req.method !== 'GET' && !requireCsrf(req, sess)) return json(res, 403, { error: 'csrf' });
      return fn(req, res, { sess, u });
    };
  }

  // --- page routes (self-contained HTML) ----------------------------------------------------
  const pageRoutes = {
    '/account/login': 'login', '/account/register': 'register', '/account': 'account',
    '/account/verify': 'verify', '/account/reset': 'reset', '/account/forgot': 'forgot',
    '/account/support': 'support', '/account/admin': 'admin', '/account/welcome': 'welcome',
    '/account/verify-email': 'verifyEmail', '/account/business': 'business',
  };

  const server = http.createServer(async (req, res) => {
    const base = securityHeaders(cfg);
    for (const [k, v] of Object.entries(base)) res.setHeader(k, v);
    // First-party CORS: the game (blocklings.blockle.org) and other *.blockle.org
    // surfaces call this API cross-origin. Echo the specific origin (never *) so
    // credentialed requests work; bearer-auth routes need this to be reachable.
    const reqOrigin = req.headers.origin;
    if (firstPartyOrigin(reqOrigin, cfg)) {
      res.setHeader('Access-Control-Allow-Origin', reqOrigin);
      res.setHeader('Access-Control-Allow-Credentials', 'true');
      const vary = res.getHeader('Vary');
      res.setHeader('Vary', vary ? `${vary}, Origin` : 'Origin');
      if (req.method === 'OPTIONS') {
        res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PUT, DELETE, OPTIONS');
        res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-CSRF-Token, X-Blockle-Client');
        res.setHeader('Access-Control-Max-Age', '600');
        res.writeHead(204);
        return res.end();
      }
    } else if (req.method === 'OPTIONS') {
      res.writeHead(403);
      return res.end();
    }
    if (cfg.killed) return json(res, 503, { error: 'maintenance' });
    let url;
    try { url = new URL(req.url, cfg.publicOrigin); } catch { return json(res, 400, { error: 'bad url' }); }
    const pathn = url.pathname.replace(/\/+$/, '') || '/';

    try {
      if (req.method === 'GET' && pathn === '/account/app.js') {
        res.writeHead(200, { 'Content-Type': 'application/javascript; charset=utf-8', 'Cache-Control': 'public, max-age=300' });
        return res.end(APP_JS);
      }
      if (req.method === 'GET' && pageRoutes[pathn]) {
        if (pathn === '/account/admin') {
          const sess = await currentSession(req);
          const u = sess ? store.get('users', sess.uid) : null;
          if (!u || u.role !== 'admin') return json(res, 404, { error: 'not found' }); // don't leak the admin shell
        }
        return html(res, 200, renderPage(pageRoutes[pathn], cfg));
      }
      if (pathn === '/healthz') return json(res, 200, { ok: true });
      for (const r of routes) {
        if (r.method !== req.method) continue;
        const m = r.re.exec(pathn);
        if (m) return await r.fn(req, res, url, m); // pass the regex match (param routes need it)
      }
      return json(res, 404, { error: 'not found' });
    } catch (e) {
      if (/payload too large/.test(e.message)) return json(res, 413, { error: 'too large' });
      if (/bad json/.test(e.message)) return json(res, 400, { error: 'bad json' });
      // Never leak internals.
      if (!res.headersSent) json(res, 500, { error: 'server error' });
    }
  });

  return { server, store, sessions, mailer, paypal, chain, cfg, ensureAdmin, stepAllBots, botDelegations, prices, liquidity, _internal: { loginIpRl, acctRl, userByEmail } };
}

function sanitizeMeta(meta) {
  const out = {};
  for (const k of ['version', 'kdf', 'salt', 'nonce', 'device', 'walletKind', 'createdAt', 'app', 'address', 'scheme']) {
    if (meta[k] != null) out[k] = String(meta[k]).slice(0, 256);
  }
  return out;
}

// Direct run.
if (import.meta.url === `file://${process.argv[1]}`) {
  // Wire the Google Play provider-auth token minter (RS256 JWT) from OUTSIDE src/ so the
  // service code itself stays free of asymmetric crypto (post-quantum guard). Only when a
  // service-account JSON is configured; otherwise Google IAP stays disabled (fails closed).
  let googleDeps;
  if (config.googleServiceAccountJson) {
    const { makeGoogleAccessToken } = await import('../google-token.mjs');
    googleDeps = { googleAccessToken: makeGoogleAccessToken(config) };
  }
  const app = createApp({ googleDeps });
  await app.ensureAdmin();
  app.server.listen(app.cfg.port, app.cfg.host, () =>
    console.log(`[accounts] listening on ${app.cfg.host}:${app.cfg.port} (prod=${app.cfg.prod}, mail=${app.cfg.mailTransport}, paypal=${app.paypal.stub ? 'stub' : app.cfg.paypalEnv})`));
  // Advance paper bots on an interval (best-effort price feed).
  const timer = setInterval(() => { app.stepAllBots().catch(() => {}); }, app.cfg.botStepMs);
  if (timer.unref) timer.unref();
  // Drop expired bot delegations so a key is never held past its lifetime.
  const sweep = setInterval(() => { try { app.botDelegations.sweep(); } catch { /* best-effort */ } }, 60_000);
  if (sweep.unref) sweep.unref();
  // Server-side live bot loop — evaluates each active delegation's plan and
  // executes due trades (gated: testnet-only unless BLOCKLE_BOT_MAINNET=1).
  const SIGNALS_BASE = process.env.SIGNALS_BASE || 'https://blockle.org';
  const SOLANA_RPC = process.env.SOLANA_RPC || 'https://solana-rpc.publicnode.com';
  // Persist each live-loop pass so wallets can SHOW autopilot activity: trades
  // (txid entries, capped 50/bot) + the latest skip/error status per bot.
  const persistBotActivity = async (summary) => {
    try {
      if (!Array.isArray(summary) || !summary.length) return;
      const uidOf = new Map();
      for (const { uid, d } of app.botDelegations.allActive()) uidOf.set(d.botId, uid);
      const byUid = new Map();
      for (const ev of summary) {
        const uid = uidOf.get(ev.botId);
        if (!uid) continue;
        if (!byUid.has(uid)) byUid.set(uid, app.store.get('botactivity', uid) || { bots: {} });
        const acc = byUid.get(uid);
        const b = acc.bots[ev.botId] = acc.bots[ev.botId] || { trades: [] };
        if (ev.txid || ev.feeTxid) {
          b.trades.unshift({ ts: now(), usd: ev.usd ?? ev.feeUsd ?? null, txid: ev.txid || ev.feeTxid, type: ev.type || 'trade', token: ev.pick || null });
          b.trades = b.trades.slice(0, 50);
          if (ev.txid) b.lastStatus = 'traded';
        } else {
          b.lastStatus = ev.skipped ? `skipped: ${ev.skipped}` : (ev.error ? `error: ${ev.error}`.slice(0, 160) : 'idle');
        }
        b.lastAt = now();
      }
      for (const [uid, acc] of byUid) await app.store.put('botactivity', uid, acc);
    } catch { /* best-effort — never blocks the loop */ }
  };
  const liveRun = setInterval(() => {
    liveRunOnce({
      delegations: app.botDelegations,
      // USD price for a native symbol via the server price resolver.
      prices: async (sym) => {
        try {
          const m = await app.prices.resolve([{ chain: '', kind: 'native', symbol: sym }]);
          return m[':native:' + String(sym).toUpperCase()] ?? Object.values(m)[0] ?? null;
        } catch { return null; }
      },
      // SNIPER deps: the signals discovery feed + a Solana JSON-RPC sender. The
      // autopilot buys the top safety-screened token via Jupiter (inside runOnce).
      discover: async ({ mode } = {}) => {
        try {
          const r = await fetch(`${SIGNALS_BASE}/api/signals/discover?mode=${encodeURIComponent(mode || 'sniper')}`, { headers: { accept: 'application/json' } });
          const j = await r.json();
          return (j && j.candidates) || [];
        } catch { return []; }
      },
      solRpc: async (method, params) => {
        try {
          const r = await fetch(SOLANA_RPC, {
            method: 'POST', headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
          });
          const j = await r.json();
          return j && (j.result !== undefined ? j.result : j);
        } catch (e) { return { error: { message: String(e && e.message || e) } }; }
      },
      // Credit the liquidity ledger ONLY when a fee actually lands on-chain —
      // the ledger stays backed 1:1 by real treasury balances.
      onFeeCollected: async ({ coin, feeUsd, coinUsd }) => {
        try { await app.liquidity.accrueFee(coin, feeUsd, coinUsd); } catch { /* best-effort */ }
      },
    }).then(persistBotActivity).catch(() => {});
  }, 60_000);
  if (liveRun.unref) liveRun.unref();
}
