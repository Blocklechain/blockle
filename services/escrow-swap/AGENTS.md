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
- **Hot keys per chain; fail-closed.** `HotKeyChainOps` sits over a signer
  registry built by `chains/registry.ts` from the environment. A chain is live
  ONLY with both a hot key (`ESCROW_HOTKEY_<CHAIN>` / `ESCROW_HOTKEY_EVM`) and an
  endpoint (`ESCROW_RPC_<CHAIN>` / `ESCROW_UTXO_URL_<CHAIN>`); every other chain
  refuses to send. No key reaches the engine or this doc. Deposits use ONE shared
  hot address per chain, disambiguated by the deposit txid the party reports.

## Config (env)

`ESCROW_FEE_BPS` (default 40 = 0.40%, hard cap 100) · `ESCROW_GAS_MARGIN_X` (1.5) ·
`ESCROW_DEADLINE_SEC` (3600) · `ESCROW_CHAINS` (JSON: per-chain confirmations /
dailyCapBaseUnits / gasCostBaseUnits) · `ESCROW_TREASURY` (JSON per-chain) ·
`ESCROW_SVC_SECRET` (internal-create auth) · `ESCROW_HOTKEY_<CHAIN>` (per-chain
relayer hot key, hex; never logged) · `ESCROW_MAINNET_ENABLED` /
`ESCROW_LEGAL_REVIEW` · `ESCROW_DB_PATH` · `ESCROW_PORT` (8950, loopback).

## Signers (implemented) — `chains/`

**NATIVE COINS ONLY — no ERC-20/SPL tokens.** A swap moves each chain's own coin.

- **EVM** (`chains/evm.ts`, ethers v6): ethereum/base/arbitrum/optimism/polygon/
  bnb/avalanche/hyperevm — native coin (ETH/POL/BNB/AVAX/…).
- **Solana** (`chains/solana.ts`, @solana/web3.js): native SOL.
- **UTXO** (`chains/utxo.ts`, bitcoinjs-lib): bitcoin/litecoin (P2WPKH), dogecoin
  (P2PKH), over an Esplora-compatible REST API.
- **Deposit detection**: by reported txid, or by ADDRESS-SCAN of the hot address
  (UTXO/Solana over plain RPC; EVM via `alchemy_getAssetTransfers`), matched by
  amount + time-window + a no-double-credit exclusion set.
- **Price feed** (`price.ts`): CoinGecko → micro-USD for instant-swap quotes;
  unknown assets return null → the swap is refused (fail-closed).

Transaction building/signing uses audited libraries, never hand-rolled. Address
derivation is cross-checked against independent `@noble`/bech32/bs58 derivations in
`test/chains.test.ts` (a wrong payout address loses funds).

## Run / test

```bash
npm install && npm run build && npm test   # 20 tests: payout/quote math, settle, idempotency,
                                            # caps, refund, gates, per-chain address derivation
npm run genkeys                             # create the relayer hot wallets (.hotkeys.env, chmod 600)
npm start                                   # 127.0.0.1:8950, fail-closed until a signer is wired
```

## To go live (operator) — see DEPLOY.md

1. `npm run genkeys` → fund the printed hot addresses. **Matched-P2P needs no
   float** (each swap's deposits fund both payouts; keep only enough native coin
   for gas). An instant-swap float is optional inventory you choose to seed.
2. Fill `.env` from `.env.example`: `ESCROW_SVC_SECRET`, per-chain `ESCROW_RPC_*` /
   `ESCROW_UTXO_URL_*`, token maps, caps. Treasury is already in `treasury.json`.
3. **Testnet-verify a real swap end to end** (the unit tests cover math + address
   derivation, not live broadcast).
4. Point the matcher/relay at `POST /internal/swaps` (or let the app hit
   `POST /swaps/request` for instant), reverse-proxy `/escrow` → `127.0.0.1:8950`.
5. Record the compliance review and flip `ESCROW_MAINNET_ENABLED=true` +
   `ESCROW_LEGAL_REVIEW=completed`. **No contract deployments** — relayer wallets.
