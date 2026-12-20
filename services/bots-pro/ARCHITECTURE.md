# Blockle Bots Pro — Architecture & Data Model (frozen interfaces)

**Standalone** CEX trading-bot SaaS. The product website/app is served at
`https://the.blockle.org`; **`bots.blockle.org` is the referral link domain** — the Dub
short-link domain partners share. A click on `bots.blockle.org/...` resolves through Dub
(which records the click and sets the `.blockle.org`-scoped `dub_id` cookie) and redirects
to `the.blockle.org`, so our backend reads `dub_id` for attribution. `bots.blockle.org`'s
DNS/link resolution is owned by Dub; our app only serves `the.blockle.org`. Operated by
Alienbeing LLC. Own codebase, own database, own workers, own CI/deploy, own DNS/TLS.
Runs, deploys and fails **independently** of blockle.org / the wallet / the chain / the
pools. The **only** shared dependency is the existing Blockle account system, used for
identity via its auth interface — never by importing its code or touching its database.

Stack matches the house style of `services/accounts`: **zero-dependency Node ESM**
(Node built-ins only), a swappable JSON `Store` with atomic writes + a serialized write
queue, and `node --test`. CCXT is an **optional** runtime dependency, lazy-loaded behind
an adapter interface; absent it, adapters fall back to a deterministic paper/fixture mode
so the whole app runs and the full test suite passes offline.

## Processes (independent failure domains)
- `bots-pro-web` (`src/server.js`): HTTP API + static site. Stateless except the Store.
- `bots-pro-worker` (`src/engine/worker.js`): trading engine; drains a job queue, places
  idempotent orders, reconciles against exchanges. **Keeps running if the account service
  is unreachable** — only new logins are affected.

If Bots Pro is fully offline, blockle.org/wallet/chain/pools are unaffected; the only
reverse coupling is login (SSO reads `/account/api/me`).

## Shared account system — the auth interface (read-only, documented)
`AccountClient` (`src/account.js`) talks to the account service ONLY through:
- `GET {ACCOUNT_API_BASE}/account/api/me` with the inbound `blk_sess` cookie forwarded.
  Returns `{ user: { id, email, username, verified, role, totpEnabled, sub }, csrf }`.
  This is how we validate a Blockle session **server-side**.

SSO (spec option b — session cookie scoped to `.blockle.org`, validated server-side):
1. Blockle sets `blk_sess` with `Domain=.blockle.org` (env `ACCOUNTS_COOKIE_DOMAIN`).
   The browser therefore sends it to `bots.blockle.org` too.
2. Already-signed-in user hits any Bots Pro page → backend reads `blk_sess`, calls
   `/account/api/me`, upserts a local `users` row keyed by the Blockle account id, mints
   its **own** `bp_sess` session cookie (host-only to bots.blockle.org, with its own CSRF
   token). No credentials re-entered. (Acceptance #2.)
3. Signed-out / signup: `/auth/start?ref=&plan=` → redirect to
   `https://blockle.org/account/login?next=/account/sso/continue%3Fto%3D<bots callback>`.
   The additive main-app route `/account/sso/continue` validates `to` against
   `firstPartyOrigin` and 302s back to `bots.blockle.org/auth/callback`, where the now-set
   `.blockle.org` cookie is validated via `/account/api/me`. `ref`/`plan` ride the
   first-party `.blockle.org` cookie `bp_ref` (60d) and a `bp_intent` cookie, so they
   survive the round-trip. (Acceptance #1.)
4. Sign-out on bots.blockle.org clears `bp_sess`. Sign-out on blockle.org destroys the
   `blk_sess` session, so the next `/account/api/me` revalidation fails and the Bots Pro
   session is invalidated (revalidate interval `SSO_REVALIDATE_MS`, default 10 min).
5. 2FA: Blockle has TOTP. We require `user.totpEnabled` for sensitive actions
   (add/delete exchange key, change payout details) via a **step-up** check that calls the
   account service. If a user has no TOTP, those actions are blocked with a link to enable
   it on blockle.org. (No second TOTP store is created.)

**Main-app changes (the complete list — see `patches/`):**
1. `services/accounts/src/server.js`: additive route `GET /account/sso/continue` (first-
   party redirect bounce). ~20 lines, additive, tested.
2. `ACCOUNTS_COOKIE_DOMAIN=.blockle.org` (ops/env; config already supports it).
3. A "Bots Pro" nav link on the account page (template string).
4. Mobile apps: read `GET /api/v1/entitlement/{id}` and show plan + link out (documented;
   no PayPal in-app).

## Envelope encryption (hard rule 6)
`src/crypto.js` (Bots Pro's own; does not import the account service's):
- A root **KEK** from `BOTS_KMS_MASTER_KEY` (32-byte base64) — in prod from a KMS/secret
  manager; rotatable (`BOTS_KMS_MASTER_KEY_PREV` accepted for decrypt during rotation).
- Per-secret **DEK**: random 32 bytes, used with AES-256-GCM to encrypt the exchange
  api secret/passphrase. DEK is itself wrapped (AES-256-GCM) by the KEK. We store
  `{ v, wrappedDek, iv, ct, tag, keyId }`. Plaintext is produced **only in the worker**
  via `decryptSecret`, never logged, never returned by any endpoint. Only `last4` is
  ever shown.

## Data model (Bots Pro database only — JSON collections, see `migrations/`)
Keyed collections in the Store (file per collection):
- `users` — key = Blockle account id. `{ id, email, username, role, plan, createdAt,
  refCode?, referredBy?, payoutEmail?, tax?, flags[] }`. **No passwords.**
- `exchange_connections` — `{ id, uid, exchange, label, keyLast4, enc(secret),
  permissions:{read,trade,withdraw,fetchedAt,source}, status, createdAt }`.
- `subscriptions` — `{ id, uid, provider:'paypal', paypalSubId, plan, cycle, status,
  currentPeriodEnd, graceUntil?, createdAt }`.
- `entitlements` — `{ uid, plan, status, expiry, updatedAt }` (webhook-driven ONLY).
- `payments` — `{ id, uid, subId, paypalSaleId, gross, net, fee, currency, status, at }`.
- `bots` — `{ id, uid, type, exchange, symbol, mode:'paper'|'live', config, guards,
  state, createdAt }`.
- `bot_runs` — `{ id, botId, startedAt, stoppedAt?, reason, stats }`.
- `orders` — `{ id, botId, uid, clientOrderId, exchange, symbol, side, type, price,
  amount, status, exchOrderId?, at }` (clientOrderId unique → idempotent).
- `fills` — `{ id, orderId, botId, price, amount, fee, at }`.
- `backtests` — `{ id, uid, config, result, at }`.
- `webhook_events` — `{ id, provider, type, raw, verified, processedAt }` (idempotency).
- `audit_log` — `{ id, actor, action, target, meta, at }`.
- `dub_events` — our outbound idempotency/audit log of what we told Dub
  `{ id, kind:'lead'|'sale'|'refund', uid, invoiceId?, dubClickId?, status, at, resp }`.
- `sessions` — Bots Pro sessions (sha256(id) → { uid, csrf, ... }).

## Affiliate marketing — Dub Partners (dub.co), NOT in-house
Affiliates are handled entirely by **Dub Partners**. Dub owns the referral links, click
attribution, partner dashboard, commission ledger, holds, clawbacks, tax forms
(W-9/W-8BEN) and payouts. We do **not** build a commission engine, payout batcher, fraud
clustering, or affiliate dashboard. Our surface shrinks to three server-side calls
(`src/dub.js` = `DubClient`, `src/partners.js` = glue), auth `Authorization: Bearer
DUB_API_KEY`, base `https://api.dub.co` (conversion tracking needs a Dub Business plan):

1. **Click capture.** Dub's `@dub/analytics` script (loaded on the landing page) reads the
   `?via=CODE`/`dub_id` query param on partner links and stores a first-party `dub_id`
   cookie scoped to `.blockle.org`. The backend reads `dub_id` from the request — no
   in-house click table.
2. **Lead on signup.** First time a Blockle account becomes a Bots Pro user (SSO
   callback), server-side `POST /track/lead` `{ clickId:<dub_id>, eventName:"Sign up",
   customerExternalId:<blockle account id>, customerEmail }`. Dedup is keyed on
   `customerExternalId+eventName`, and we also guard with a `dub_events` idempotency row.
   Server-side (not client) so publishable-key leaks can't fabricate commissions.
3. **Sale on verified payment.** On a signature-verified PayPal `PAYMENT.SALE.COMPLETED`,
   `POST /track/sale` `{ customerExternalId:<uid>, amount:<cents>, currency, eventName:
   "Subscription payment", paymentProcessor:"custom", invoiceId:<paypal sale id> }`.
   `invoiceId` is Dub's per-sale idempotency key (one sale per invoiceId).
4. **Refund/chargeback → clawback.** On `PAYMENT.SALE.REFUNDED`/reversed, look up the
   commission by `invoiceId` (`GET /commissions?invoiceId=`), then
   `PATCH /commissions/{id}` `{ status:"refunded" }` (partial → `modifySaleAmount` negative).
   Dub notifies the partner and omits it from payouts. Holds/clawbacks after payout are
   governed by the program's **payout holding period** configured in the Dub dashboard
   (set ≥ our refund window) — a Dub/ops setting, not our code.

The `/affiliates` page explains the program and links to the Dub-hosted partner
application; `/affiliates/app` embeds the Dub referrals dashboard via a short-lived embed
token minted server-side (`DubClient.embedToken(uid)`) for users Dub recognizes as
partners. The affiliate **agreement, tax collection and payouts all live in Dub.**
Enum note: Dub's `paymentProcessor` has no `paypal` value, so we send `"custom"`.

## Exchange adapter interface (freeze — one file per exchange in `src/exchanges/`)
Every adapter module `default export` is `{ id, name, countries, needsPassphrase,
features, ccxtId, make(creds) }` where `make(creds)` returns an object implementing:
```
validateKey()            -> { ok, permissions:{read,trade,withdraw}, source:'api'|'declared' }
balance()                -> { [asset]: { free, used, total } }
markets()                -> { [symbol]: { min, tick, step, maker, taker, base, quote } }
placeOrder(o)            -> { exchOrderId, status }   // o:{clientOrderId,symbol,side,type,price,amount}
cancelOrder(id,symbol)   -> { ok }
orderStatus(id,symbol)   -> { status, filled, price }
trades(symbol, since)    -> [ { id, price, amount, fee, side, at } ]
ticker(symbol)           -> { bid, ask, last }
candles(symbol, tf, since, limit) -> [ [ts,o,h,l,c,v] ]
```
`CcxtAdapter` (`src/exchanges/base.js`) implements all of the above over CCXT, with
rate-limited calls + exponential backoff, and **permission enforcement**: `validateKey`
queries key permissions where the exchange exposes them and REJECTS any key with
withdrawal enabled; where it does not, `permissions.source='declared'` and the UI forces
the user to confirm withdrawals are disabled. When `ccxt` is not installed OR
`BOTS_PAPER_ONLY=1`, a `FixtureAdapter` provides deterministic data so the app and tests
run offline. Per-exchange files only supply metadata + `ccxtId`; they inherit `make` from
base unless they need an override.

Launch set: binance, binanceus, coinbase (Advanced), kraken, okx, bybit.
Second set: kucoin, gate, bitget, mexc, cryptocom.

## Bots (hard rules 3,4,5: spot only, no profit share, no earnings claims)
Strategies are **pure deciders** in `src/engine/strategies/` — `decide(ctx) -> intents[]`
— so they unit-test without network. The engine turns intents into idempotent orders.
- `dca` — fixed quote amount on a schedule, optional dip multiplier.
- `grid` — arithmetic/geometric grid across a price range.
- `rebalance` — target weights with threshold/interval trigger.
- `signal` — executes authenticated TradingView webhooks (Pro).
Every bot carries guards: `maxAllocation, stopLoss, takeProfit, dailyLossLimit,
maxOpenOrders`, plus pause + one-tap kill (cancel all open orders). Global per-user kill
and admin per-exchange kill. Backtesting (Pro) includes fees+slippage, labeled hypothetical.

## Plans (config, server-enforced — `src/plans.js`)
- `free`: CEX paper, 1 bot, paper only.
- `starter` $19/mo · $190/yr: 1 exchange, 3 live bots, grid+dca.
- `pro` $49/mo · $490/yr: unlimited exchanges, 20 live bots, all types, backtesting,
  TradingView webhooks, priority support.

## Commissions & payouts — all in Dub Partners
Commission rates, the holding period (pending→approved), refund clawbacks, self-referral
blocking/fraud review, tax forms and monthly USD payouts are **configured and executed in
the Dub dashboard**, not in this codebase. We only emit lead/sale/refund signals (above).
Discount codes, if used, are Dub discount links. `src/partners.js` is thin glue +
idempotency; there is no commission ledger or payout batcher here to test — instead we
test that lead/sale/refund fire with the correct Dub payloads and are idempotent.

## Billing lifecycle (`src/billing.js`, PayPal `src/paypal.js`)
Entitlement table driven ONLY by verified webhooks. On lapse: stop opening new positions,
leave open orders for a **3-day grace** with banner+email, then pause bots + cancel open
orders. **Never** sells holdings automatically.

## Security
Secrets from env/KMS; DEK rotation. Step-up TOTP to add/delete keys and change payout.
`bp_sess` cookie Secure/HttpOnly/SameSite=Lax; strict redirect allowlist; CSRF token +
same-origin on all mutations; per-IP + per-user rate limits; CORS limited to blockle.org
origins. Structured logs with secrets redacted; metrics for order latency, error rate,
reconciliation drift.
