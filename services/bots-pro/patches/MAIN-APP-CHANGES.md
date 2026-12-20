# Main Blockle app — complete change set for Bots Pro

Bots Pro is standalone. It touches the main app in exactly the ways below and no others. It
never imports main-app code and never writes to the account database — it only reads
`GET /account/api/me` and uses the one additive redirect route.

## 1. SSO bounce route — APPLIED (additive, +16 lines)
File: `services/accounts/src/server.js`, immediately after the `GET /account/api/me` route.
Adds `GET /account/sso/continue?to=<first-party url>`: once the shared `blk_sess`
(`.blockle.org`) session is live it 302s to `to`; otherwise it bounces to login preserving
`to`. `to` must be a first-party origin (validated with the existing `firstPartyOrigin`), so
it is not an open redirect. This is the only route Bots Pro needs added.

Verification: `node --check src/server.js` passes; the accounts test suite is **74 pass /
2 fail**, and those 2 failures (`liquidity.test.js`, `postquantum.test.js` flagging
`secp256k1` in `evmsign.js`) are **pre-existing** — identical with this change stashed.

```
git -C /Volumes/ExtremePro/blockle diff services/accounts/src/server.js
```

## 2. Cookie domain for cross-subdomain SSO — OPS/ENV (no code change)
Set on the account service so the session cookie reaches `the.blockle.org`:
```
ACCOUNTS_COOKIE_DOMAIN=.blockle.org
```
`services/accounts/src/config.js` already supports this; `http.js setCookie` already honors a
leading-dot Domain. No code change — only the env var in the account service's deployment.

## 3. "Bots Pro" navigation link — PROVIDED (apply when ready)
A one-line link on the account dashboard. In `services/accounts/src/pages.js` (or `app.js`
nav), add alongside the existing links:
```html
<a href="https://the.blockle.org/app">Bots Pro</a>
```
Left unapplied here to avoid touching the account UI template blindly; it is cosmetic and
carries no behavior.

## 4. Mobile apps: read the entitlement — DOCUMENTED (mobile repo, not this one)
The iOS/Android apps show plan status and a link out to `https://the.blockle.org`; they do
NOT sell the subscription (PayPal checkout happens only on the website — hard rule 7). They
call, service-to-service (never with a user secret):
```
GET https://the.blockle.org/api/v1/entitlement/{blockle_account_id}
Authorization: Bearer <HMAC-SHA256(BOTS_ENTITLEMENT_SECRET, "ent:" + blockle_account_id), base64url>
```
Response: `{ entitlement: { blockleAccountId, plan, status, expiry, inGrace, asOf }, signed }`.
`signed` is a short-lived token the app (or the main backend) can verify with the shared
secret. No exchange data or secrets are ever returned.

## Rollback
Delete the `GET /account/sso/continue` block and unset `ACCOUNTS_COOKIE_DOMAIN`. Bots Pro
then still works for already-signed-in users (shared-cookie bootstrap); only the fresh
signup round-trip needs the route.
