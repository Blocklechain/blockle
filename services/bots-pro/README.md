# Blockle Bots Pro

Paid **CEX** trading-bot SaaS, operated by **Alienbeing LLC**. Website/app at
`https://the.blockle.org`; the referral link domain is `bots.blockle.org` (Dub). Standalone:
own codebase, own database, own workers, own CI, own DNS/TLS. The only shared dependency is
the existing Blockle account system, used for identity. **Non-custodial, spot-only, no
withdrawal access, no profit share, no earnings claims.** DEX bots stay free in the main
Blockle app and are untouched.

> Zero-dependency Node ESM (built-ins only). CCXT is an optional runtime dep behind an
> adapter interface; without it (or with `BOTS_PAPER_ONLY=1`) a deterministic fixture adapter
> runs, so the app and the full test suite work offline.

## Layout
```
src/
  config.js          env + plan-id resolution
  server.js          web API + SSO + pages + entitlement API  (process: bots-pro-web)
  engine/worker.js   trading worker + reconcile + job queue    (process: bots-pro-worker)
  engine/engine.js   idempotent order placement, paper fills, kill switches, guards
  engine/strategies/ dca · grid · rebalance · signal  (pure deciders)
  engine/backtest.js Pro backtester (fees + slippage, labeled hypothetical)
  exchanges/         base (CCXT + fixture) + one metadata file per exchange
  account.js         AccountClient — SSO/identity via /account/api/me (the shared dep)
  connections.js     exchange keys: validate, reject-withdrawal, envelope-encrypt
  billing.js paypal.js   PayPal Subscriptions + webhook-driven entitlements + 3-day grace
  dub.js partners.js     Dub Partners: track lead/sale, refund→clawback
  entitlement.js     effective plan + signed service-to-service entitlement
  plans.js bots.js notify.js crypto.js store.js http.js sessions.js pages.js
public/  app.js styles.css        legal/  the 5 policy drafts
deploy/  nginx + systemd units     migrations/ schema     patches/ main-app change set
```

## Run locally
```bash
cd services/bots-pro
cp .env.example .env        # then fill secrets (DUB_API_KEY etc.) — .env is git-ignored
npm run seed                # demo user + paper grid bot
npm start                   # web API on :8940
npm run worker              # trading worker (separate process)
npm test                    # node --test (offline, paper mode)
```
No `npm install` is needed to run or test (zero deps). For live CEX trading install the
optional dep: `npm install ccxt`.

## SSO (reuse Blockle accounts — no second login)
Chosen mechanism: **session cookie scoped to `.blockle.org`, validated server-side** (spec
option b). The browser sends the shared `blk_sess` cookie to `the.blockle.org`; our backend
calls `GET /account/api/me` to validate it, then mints its own `bp_sess`. Already-signed-in
users reach the dashboard with no credentials. Fresh signup/sign-in round-trips through
`/account/login?next=/account/sso/continue?to=<callback>` (the one additive main-app route).
Configure the account service with `ACCOUNTS_COOKIE_DOMAIN=.blockle.org`. Full details and
the complete main-app change set: `patches/MAIN-APP-CHANGES.md`.

## PayPal
Create a product and four billing plans (Starter/Pro × monthly/yearly); put their ids in
`PAYPAL_PLAN_*`. Set `PAYPAL_ENV=sandbox|live`, `PAYPAL_CLIENT_ID/SECRET`, and
`PAYPAL_WEBHOOK_ID`. Point the webhook at `POST /bots/api/billing/webhook` — signatures are
verified and handlers are idempotent on the PayPal event id. Entitlements change **only** via
verified webhooks, never a client redirect. `PAYPAL_ENV=stub` (dev/tests only; blocked in
prod) exercises the whole subscribe→activate→pay→cancel→grace flow with no network.

## Dub Partners (affiliate marketing)
Set `DUB_ENABLED=1` and `DUB_API_KEY` (needs a Dub Business plan). We only: fire
`POST /track/lead` once at signup (`customerExternalId` = Blockle account id, `clickId` =
`dub_id` cookie), `POST /track/sale` on each verified payment (`invoiceId` = PayPal sale id,
amount in cents, `paymentProcessor:"custom"`), and on refund look up the commission by
`invoiceId` and `PATCH /commissions/{id}` to `refunded`. Commission rates, holding period,
clawbacks, fraud/self-referral, tax forms (W-9/W-8BEN) and payouts all live in the **Dub
dashboard**. Referral links are `bots.blockle.org` links (that domain points at Dub).

## DNS / TLS
- `the.blockle.org` → this app. Install `deploy/the.blockle.org.conf`; TLS with
  `certbot --nginx -d the.blockle.org`.
- `bots.blockle.org` → **Dub** (referral link domain). Configure it in the Dub dashboard;
  do not serve it from this app.
- systemd: `deploy/bots-pro-web.service` + `deploy/bots-pro-worker.service`, with secrets in
  a root-only `/etc/blockle/bots-pro.env` (never inline `Environment=`).

## Reused DEX bot engine + the portal
The strategy engine is the **same code as Blockle's DEX bots**, lifted into a shared,
dependency-free package `services/bot-core` (`@blockle/bot-core`) that both apps import — a
single source of truth, not a fork. Bots Pro keeps CEX-native implementations for `dca`,
`grid`, `rebalance` and `signal` (resting limit grids, scheduled buys, TradingView webhooks),
and reuses the shared engine directly for the other 11 systematic strategies (`smarttrade`,
`rsi`, `macd`, `bollinger`, `breakout`, `emacross`, `momentum`, `meanrev`, `scalp`, `hodl`,
`martingale`) via `src/engine/strategies/shared.js`, which turns the shared engine's decisions
into real idempotent exchange orders. `src/botcore.js` resolves `@blockle/bot-core` (installed
via `npm install`) with a monorepo-relative fallback, so it runs with or without an install.

The signed-in **portal** at `the.blockle.org` is a modern sidebar app (dashboard with stat
tiles + live/paper bot cards + the full strategy catalog, connect wizard, billing, embedded
Dub affiliate dashboard, admin) — one bundle (`public/app.js` + `public/styles.css`), deep
navy with teal/violet accents.

## Add an exchange (one file)
Create `src/exchanges/<id>.js` exporting `{ id, name, ccxtId, countries|blocked,
needsPassphrase, exposesPermissions, features, ratePerSec, probePermissions? }` and add it to
the import list in `src/exchanges/index.js`. The base adapter provides key validation
(with withdrawal rejection), balances, markets, orders, status, trades, rate-limiting +
backoff, and REST polling; add `probePermissions(ex)` when the exchange exposes key scopes.
Launch set: binance, binanceus, coinbase, kraken, okx, bybit. Second set: kucoin, gate,
bitget, mexc, cryptocom.

## Safety invariants (enforced + tested)
- Trade-only keys: any key with withdrawal permission is rejected; where permissions aren't
  queryable, the user must declare withdrawals are disabled.
- Secrets: envelope-encrypted (AES-256-GCM DEK wrapped by a KMS KEK, AAD-bound to the owner),
  decrypted only in the worker, never logged, never returned (only `last4`).
- Spot only; no futures/margin/leverage. Plan limits enforced server-side. One-tap kill +
  per-user + admin-per-exchange kill. On subscription lapse: stop new positions, 3-day grace,
  then pause + cancel open orders — **holdings are never sold automatically.**
- No PayPal checkout in the mobile apps; they only read the entitlement API.
