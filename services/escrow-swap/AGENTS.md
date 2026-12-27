# escrow-swap — custodial cross-chain SWAP ESCROW (relayer wallets)

The settlement engine for the mobile wallet's cross-chain swaps, in the
**relayer-wallet model** the operator chose: **no smart contracts.** A Blockle-run
relayer holds both parties' deposits and pays both out. This is **separate from
the non-custodial relay** (`exchange/server`), which must never hold funds — this
service is the custodial half, on purpose.

## Flow

1. A matcher/relay pairs two parties and `POST /internal/swaps` (shared secret) a
   **matched swap**: both sides' deposit chain/asset/amount + each party's signed
   **receive** and **refund** addresses.
2. Each party deposits their "from" asset to the relayer deposit address for their
   side (returned in the swap status).
3. The watcher credits a deposit at the per-chain **reorg-safe confirmation depth**.
4. When **both** are confirmed, each party is paid the OTHER's deposit **minus a
   0.40% fee + a gas-cost pass-through** (gas reserves TWO sends). The **fee is
   swept to the chain's treasury address** in the same settlement — the hot wallet
   **never holds the fee**. No treasury address configured for a chain ⇒ that leg
   is fail-closed (won't pay out) until one is set.
5. If one side doesn't deposit by the **deadline**, the side that did is **refunded**
   (deposit − gas, **no fee**).

## Money-safety invariants (do not break)

- **Idempotent write-before-send ledger.** Every payout/refund is written `pending`
  with a deterministic id (`payout:<swap>:<idx>`) BEFORE any send. A crash/retry
  finds the row and does **not** re-send → **never double-pays**. A `pending` row on
  restart is left for **manual reconciliation**, never auto-resent.
- **Daily caps** per chain (config). A payout over the remaining cap is held and
  retried next tick / next UTC day.
- **Fail-closed.** An unknown chain is refused at create. On **mainnet**, nothing
  moves until `ESCROW_LEGAL_REVIEW=completed` is recorded — this path is custodial
  and takes a fee, i.e. **money transmission**; get the compliance review first.
- **Hot keys per chain; fail-closed.** Ships with `HotKeyChainOps` over an EMPTY
  per-chain signer registry — every chain refuses to send until a `ChainSigner`
  holding that chain's hot key is registered in `makeChainOps()`. No key ever
  reaches the engine or this doc.

## Config (env)

`ESCROW_FEE_BPS` (default 40 = 0.40%, hard cap 100) · `ESCROW_GAS_MARGIN_X` (1.5) ·
`ESCROW_DEADLINE_SEC` (3600) · `ESCROW_CHAINS` (JSON: per-chain confirmations /
dailyCapBaseUnits / gasCostBaseUnits) · `ESCROW_TREASURY` (JSON per-chain) ·
`ESCROW_SVC_SECRET` (internal-create auth) · `ESCROW_HOTKEY_<CHAIN>` (per-chain
relayer hot key, hex; never logged) · `ESCROW_MAINNET_ENABLED` /
`ESCROW_LEGAL_REVIEW` · `ESCROW_DB_PATH` · `ESCROW_PORT` (8950, loopback).

### BLOCK leg (`chains/block.ts`)

BLOCK is single-key ML-DSA — **no HD derivation**, so the relayer has ONE shared
hot address for every swap/side. Deposits are disambiguated by an **address-scan**
(match an incoming tx paying >= the amount owed, since the swap was created, not
already attributed to another side), not by a unique address. Signing goes
through the in-repo SDK (`sdk/`, which wraps the audited `blockle-wasm` ML-DSA
engine); build it first (`cd blockle-wasm && wasm-pack build --target nodejs
--out-dir pkg-node && cd ../sdk && npm install && npm run build`).

The leg is LIVE only when **both** are set (else `block` is left out, fail-closed):
- `ESCROW_NODE_BLOCK` — node aux-http base, e.g. `http://127.0.0.1:8445`
- `ESCROW_HOTKEY_BLOCK` — the ML-DSA hot key pair (signing needs the public key
  too; it is **not** derivable from the secret). One of:
  `{"secret":"<hex>","public":"<hex>"}` · `"<secretHex>:<publicHex>"` ·
  `<secretHex>` plus `ESCROW_PUBKEY_BLOCK=<publicHex>`. Never logged.
- `ESCROW_SITE_BLOCK` (optional) — blockle-biz base for `/api/submit`; defaults to
  the node URL.

## Run / test

```bash
npm install && npm run build && npm test   # 8 tests: payout math, settle, idempotency, caps, refund, gates
npm start                                   # 127.0.0.1:8950, fail-closed until a signer is wired
```

## To go live (operator)

1. Implement a `ChainSigner` per chain (deposit addresses, confirmations, signed
   sends) holding that chain's hot key via `loadHotKeyHex('<chain>')`; register
   each in `makeChainOps()`. Unregistered chains stay fail-closed.
2. Set `ESCROW_CHAINS` / `ESCROW_TREASURY` (fee sweep target — required) /
   `ESCROW_SVC_SECRET` / `ESCROW_HOTKEY_<CHAIN>`.
3. Point the matcher/relay at `POST /internal/swaps`, and the wallet's EscrowClient
   at this service (via the relay).
4. Record the compliance review and flip `ESCROW_MAINNET_ENABLED=true` +
   `ESCROW_LEGAL_REVIEW=completed`. **No contract deployments needed** — relayer
   wallets only.
