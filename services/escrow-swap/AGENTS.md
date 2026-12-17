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
   0.40% fee + a gas-cost pass-through** (so every swap is net-positive). Fee stays
   in the relayer wallet (profit), recorded in the ledger.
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
- **No keys in this doc / no fund movement without a wired signer.** Ships with
  `UnconfiguredChainOps` (refuses to send). Wire a real `ChainOps` (per-chain
  relayer hot wallets, reusing `exchange/custody` rails) in `makeChainOps()`.

## Config (env)

`ESCROW_FEE_BPS` (default 40 = 0.40%, hard cap 100) · `ESCROW_GAS_MARGIN_X` (1.5) ·
`ESCROW_DEADLINE_SEC` (3600) · `ESCROW_CHAINS` (JSON: per-chain confirmations /
dailyCapBaseUnits / gasCostBaseUnits) · `ESCROW_TREASURY` (JSON per-chain) ·
`ESCROW_SVC_SECRET` (internal-create auth) · `ESCROW_MAINNET_ENABLED` /
`ESCROW_LEGAL_REVIEW` · `ESCROW_DB_PATH` · `ESCROW_PORT` (8950, loopback).

## Run / test

```bash
npm install && npm run build && npm test   # 8 tests: payout math, settle, idempotency, caps, refund, gates
npm start                                   # 127.0.0.1:8950, fail-closed until a signer is wired
```

## To go live (operator)

1. Implement a real `ChainOps` (deposit addresses, confirmations, signed sends) per
   chain against funded relayer hot wallets; return it from `makeChainOps()`.
2. Set `ESCROW_CHAINS` / `ESCROW_TREASURY` / `ESCROW_SVC_SECRET`.
3. Point the matcher/relay at `POST /internal/swaps`, and the wallet's EscrowClient
   at this service (via the relay).
4. Record the compliance review and flip `ESCROW_MAINNET_ENABLED=true` +
   `ESCROW_LEGAL_REVIEW=completed`. **No contract deployments needed** — relayer
   wallets only.
