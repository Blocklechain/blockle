# Blockle Bots Pro — launch checklist

Ordered, with owner. Nothing below is a code change; the app is built and green (47 tests).

## 0. Pre-flight (code)
- [x] `npm test` green (offline, paper mode) — 47 tests.
- [x] `node --check` on all `src/**` — clean.
- [x] Web + worker boot; `/healthz` returns 200.
- [x] Main-app SSO route applied; accounts suite unaffected (pre-existing 2 failures only).

## 1. Secrets & config (ops)
- [ ] `BOTS_SESSION_SECRET`, `BOTS_ENTITLEMENT_SECRET` — 32+ random bytes each.
- [ ] `BOTS_KMS_MASTER_KEY` — 32-byte base64 from the KMS/secret manager (NOT the dev default).
- [ ] `/etc/blockle/bots-pro.env` root-only (chmod 600); never inline `Environment=`.
- [ ] Rotate the Dub key that was shared in chat; put the new value in `.env` / the env file.
- [ ] `BOTS_ADMIN_IDS` = the Blockle account ids who should see `/admin`.
- [ ] `BOTS_EGRESS_IPS` = the static egress IPs shown to users for optional key IP-allowlisting.

## 2. Identity / SSO (ops + main app)
- [ ] Set `ACCOUNTS_COOKIE_DOMAIN=.blockle.org` on the account service and redeploy it.
- [ ] Confirm `/account/sso/continue` is live (applied patch) and bounces to `the.blockle.org`.
- [ ] (optional) Add the "Bots Pro" nav link on the account dashboard (snippet in `patches/`).
- [ ] Smoke: signed-in blockle.org user hits `the.blockle.org/app` with no re-login.

## 3. DNS / TLS
- [ ] `the.blockle.org` A/AAAA → the box; install `deploy/the.blockle.org.conf`; `certbot --nginx -d the.blockle.org`.
- [ ] `bots.blockle.org` → **Dub** (referral link domain) per the Dub dashboard; verify a
      `?via=CODE` click sets `dub_id` and lands on `the.blockle.org`.

## 4. Billing (PayPal)
- [ ] Create the PayPal product + 4 plans (Starter/Pro × monthly/yearly); set `PAYPAL_PLAN_*`.
- [ ] `PAYPAL_ENV=sandbox` first; `PAYPAL_CLIENT_ID/SECRET`, `PAYPAL_WEBHOOK_ID`.
- [ ] Register the webhook → `https://the.blockle.org/bots/api/billing/webhook`; subscribe to
      BILLING.SUBSCRIPTION.* and PAYMENT.SALE.* events.
- [ ] Sandbox run: subscribe → activate → payment → cancel → confirm grace then pause.
- [ ] Flip `PAYPAL_ENV=live` + live creds. (Stub is blocked in prod by `resolveSecrets`.)

## 5. Dub Partners
- [ ] `DUB_ENABLED=1`, `DUB_API_KEY` set; confirm Dub plan tier (sale/lead = Business;
      embedded dashboard = Advanced).
- [ ] Configure the program: commission rate, **holding period ≥ refund window**, self-referral
      rules, tax-form collection, payout method/minimum.
- [ ] Verify a test signup fires a Dub lead and a test payment fires a sale (check `dub_events`).

## 6. Exchanges
- [ ] `npm install ccxt` on the box for live trading (optional dep).
- [ ] Decide the launch country allowlist; confirm `/bots/api/exchanges` filters by `cf-ipcountry`.
- [ ] Add real setup screenshots to the connect wizard (placeholders today).
- [ ] Verify the withdrawal-key rejection against one real sandbox key per launch exchange.

## 7. Legal
- [ ] Fill placeholders in `legal/*.txt` (addresses, effective date, governing law, venue) with counsel.
- [ ] Confirm the persistent risk/no-advice footer renders on every page.

## 8. Observability / ops
- [ ] Point monitoring at `/healthz`; alert on non-200.
- [ ] Scrape `/bots/api/admin/metrics` (error rate, reconciliation drift, failing connections).
- [ ] Enable + start `bots-pro-web.service` and `bots-pro-worker.service`.
- [ ] Verify: stopping Bots Pro leaves blockle.org / wallet / chain / pools fully up, and the
      main app's DEX bots unchanged.

## 9. Go/no-go
- [ ] Full acceptance walkthrough on sandbox: referral link → SSO → subscribe → connect key →
      grid bot paper → go live → see orders + fills; cancel → grace → pause; partner sees the
      signup + a pending commission in Dub.
