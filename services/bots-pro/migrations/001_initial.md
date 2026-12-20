# Migration 001 — initial schema

The Store is a JSON document store today (one file per collection under `BOTS_DATA`), but
every access goes through `src/store.js`, so this is a drop-in for Postgres/SQLite later.
"Migrations" here = the authoritative schema for each collection. When the backing store
becomes SQL, translate each collection to a table with the same keys/indexes.

| Collection | Key | Indexes to add in SQL | Notes |
|---|---|---|---|
| users | blockle account id | email | no passwords; `plan`, `refCode`, `payoutEmail`, `flags[]` |
| sessions | sha256(session id) | uid | bp_sess; stores csrf + revalidatedAt |
| exchange_connections | `xc_*` | uid, exchange | `enc` = envelope ciphertext; `keyLast4`; `permissions` snapshot |
| bots | `bot_*` | uid, (mode,state.running), connectionId, exchange | `config`, `guards`, `state` |
| orders | clientOrderId (`bp_*`) | botId, uid, status | clientOrderId UNIQUE → idempotent placement |
| fills | `<orderId>:<ts>` | botId, orderId | |
| bot_runs | `*` | botId | start/stop/stats |
| backtests | `bt_*` | uid | hypothetical results |
| subscriptions | paypal sub id | uid, status | `plan`, `cycle`, `graceUntil` |
| entitlements | uid | — | webhook-driven ONLY; `plan`,`status`,`expiry`,`graceUntil` |
| payments | paypal sale id | uid, subId | `gross`,`currency`,`status` (invoiceId == Dub sale key) |
| webhook_events | paypal event id | — | idempotency ledger (processedAt) |
| dub_events | `<kind>:<key>` | uid | outbound idempotency for Dub lead/sale/refund |
| notifications | `n_*` | uid, read | email + in-app + event-webhook mirror |
| jobs | `job_*` | status, dedupeKey | durable queue (kill switches) |
| audit_log | `au_*` | actor | every admin action |

### Invariants enforced in code (keep when porting to SQL)
- `orders.clientOrderId` is deterministic from (botId, intentKey) and UNIQUE — the engine
  refuses to re-place an existing non-dead clientOrderId. This is the idempotency guarantee.
- `exchange_connections.enc` is written only by `connections.add`; the plaintext secret is
  produced only in `connections.add` (to validate) and in the worker (to trade). No endpoint
  returns it. SQL: store `enc` as JSON/bytea; never add it to any SELECT that leaves the box.
- `entitlements` rows are written only by `billing.js` from verified webhooks — never from a
  client request. SQL: no client-facing write path to this table.
- `webhook_events` / `dub_events` are the idempotency guards; a UNIQUE key on their id makes
  duplicate webhook delivery and retries safe.
