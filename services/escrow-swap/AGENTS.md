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
   side (returned in the swap/order status). On EVM chains this is a **UNIQUE
   per-swap HD address** (`m/44'/60'/0'/0/<index>` from the chain hot SEED) — see
   *Per-swap HD deposits (EVM)* below. Non-EVM chains (Solana/UTXO) still use one
   shared hot address disambiguated by the deposit txid / address-scan.
3. The watcher credits a deposit at the per-chain **reorg-safe confirmation depth**
   (EVM: `eth_getBalance` of the derived address at a **settled block tag** —
   `finalized`/`safe`/`tip−N` — so native deposits are detected on plain JSON-RPC,
   no indexer).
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
  refuses to send. No key reaches the engine or this doc. **EVM** deposits use a
  **UNIQUE per-swap HD address** (the hot key is a BIP32 **seed**); **Solana/UTXO**
  deposits use one shared hot address per chain, disambiguated by the deposit txid
  the party reports / an address-scan.

## Config (env)

`ESCROW_FEE_BPS` (default 40 = 0.40%, hard cap 100) · `ESCROW_GAS_MARGIN_X` (1.5) ·
`ESCROW_DEADLINE_SEC` (3600) · `ESCROW_CHAINS` (JSON: per-chain confirmations /
dailyCapBaseUnits / gasCostBaseUnits) · `ESCROW_TREASURY` (JSON per-chain) ·
`ESCROW_SVC_SECRET` (internal-create auth) · `ESCROW_HOTKEY_<CHAIN>` (per-chain
relayer hot key, hex; never logged — **for EVM it is a BIP32 SEED**, the root of
the per-swap HD addresses) · `ESCROW_RPC_<CHAIN>` (EVM JSON-RPC URL) ·
`ESCROW_SETTLED_<CHAIN>` (`finalized`|`safe`|`<N>` for tip−N; default `finalized`)
· `ESCROW_MAINNET_ENABLED` / `ESCROW_LEGAL_REVIEW` · `ESCROW_DB_PATH` ·
`ESCROW_PORT` (8950, loopback).

## Per-swap HD deposits (EVM — direct escrow)

Older swaps shared **one** hot address per chain and told deposits apart by txid,
which plain EVM RPC can't scan. EVM now uses a **unique deposit address per swap
side / order / fill**, so funds never commingle and leave only from the address
that received them:

- **Index allocator.** `allocateDepositIndex(db, chain)` (`db.ts`) hands out a
  **monotonic, per-chain** integer, bumped in the **same transaction** as the row
  it belongs to (`escrow.create` / `requestInstant`, `orderbook.createOrder` /
  `fillOrder`). The index commits atomically with its row → never reused, even
  across a crash. **Index 0 is reserved** for the chain's primary/float key
  (legacy + relayer-float instant sends); per-swap indices start at **1**.
- **Address.** `EvmHotSigner.depositAddress(id, index)` (`chains/evm.ts`) derives
  `m/44'/60'/0'/0/<index>` (BIP32/secp256k1) from `ESCROW_HOTKEY_<CHAIN>` (the hot
  **seed**). The address is a pure function of the index, so a crash between index
  commit and address write is recovered by re-derivation (`ensureDepositAddress`,
  also run at the top of each `tick`).
- **Detection.** `eth_getBalance(addr, <settled tag>)`; the reported
  `confirmations` is the settled block's depth below tip (a conservative lower
  bound), so the reorg-safe gate holds with no tx indexing. `reportDeposit` is now
  a harmless no-op for EVM detection.
- **Direct escrow.** A payout is signed **FROM the counterparty's deposit index**
  (`SendRequest.fromIndex`), a refund **FROM the side's / order's own index**, the
  fee sweep from the same deposit as its payout leg. In the **order book**: the
  taker's give-chain payout spends the **maker's** give deposit, the maker's
  want-chain payout spends the **taker's** want deposit; a remainder/reservation
  refund spends the **maker's** give deposit. `fromIndex` null → index 0 (float):
  relayer-float **instant** payouts and **legacy NULL-index** swaps.
- **Native coins only** (no ERC-20). Derivation is pinned by tests against
  `@scure/bip32` (independent library), BIP-32 spec vectors, known
  privkey→address vectors, and the EIP-155 reference transaction — a wrong
  derivation loses funds.

### DB migration (additive, non-destructive)

`db.ts:migrate()` creates `deposit_index_seq (chain TEXT PRIMARY KEY, next INTEGER)`
and adds a nullable `deposit_index INTEGER` column to `swap_sides`, `orders` and
`fills` (each `ALTER` guarded by a `PRAGMA table_info` probe, so it is idempotent).
No column is dropped or rewritten; legacy `swap_sides` rows stay valid with
`deposit_index = NULL` and settle via the primary key (`fromIndex` null → index 0).
The order book has no legacy rows (it always allocates an index at create/fill).

## Signers (implemented) — `chains/`

**NATIVE COINS ONLY — no ERC-20/SPL tokens.** A swap moves each chain's own coin.

- **EVM** (`chains/evm.ts`, hand-rolled BIP32 + EIP-155 over `@noble`, no ethers):
  ethereum/base/arbitrum/optimism/polygon/bnb/avalanche/hyperevm — native coin
  (ETH/POL/BNB/AVAX/…). **Per-swap HD deposit addresses** + `eth_getBalance`
  settled-tag detection + direct-escrow sends (`fromIndex`) — see *Per-swap HD
  deposits* above. The hot key is a **seed**.
- **Solana** (`chains/solana.ts`, @solana/web3.js): native SOL.
- **UTXO** (`chains/utxo.ts`, bitcoinjs-lib): bitcoin/litecoin (P2WPKH), dogecoin
  (P2PKH), over an Esplora-compatible REST API.
- **Deposit detection**: EVM reads the per-swap address balance at a settled block
  tag (no indexer, no cross-credit possible — one address per swap). UTXO/Solana
  match by reported txid or ADDRESS-SCAN of the shared hot address, by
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
