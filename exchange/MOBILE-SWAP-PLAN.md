# Mobile Wallet — Full Cross-Chain Swap Suite (Plan)

Status: **PLAN / not yet implemented** · Target: iOS + Android + web (Flutter `blockle-app`)
Owner decisions recorded 2026-12-16 (see §1). This document is the source of truth for the
build; update it as phases land.

---

## 1. Operator decisions (recorded)

These were chosen explicitly by the operator and drive the design:

| Decision | Choice | Consequence |
|---|---|---|
| Liquidity | **Pure P2P** (no market-maker bot) | Order book only. Early books may be thin; swaps happen when a real counterparty exists. No treasury capital tied up. |
| Chain scope | **All supported chains**, **no per-chain smart contracts required** — pseudo-atomic / **relay-escrow wallets** where no HTLC exists | Introduces a custodial swap path (see §2b, §6). Covers every chain with a working on-device `buildSend`. |
| Mainnet | **Mainnet live immediately for everything implemented** | Real funds from day one. AGENTS.md requires a recorded compliance/legal review before `mainnet_enabled=true` — this is an **operator action item** (§10). Compliance/KYC/geo hooks stay enabled; they are NOT disabled. |
| Delivery | Repo doc (this file) | Versioned; team-referenceable. |

> **Honesty constraint carried from the repo:** the wallet and exchange are branded
> **non-custodial**. The relay-escrow path below is **custodial for the duration of a swap**.
> Every UI surface that uses it MUST say so plainly ("Blockle holds your funds in escrow until
> the swap completes or refunds"). This is consistent with the operator's prior authorization of
> custody on exchange.blockle.org, but it is a real trust change and is not to be hidden.

---

## 2. Swap model — RELAYER (escrow) WALLETS, NO SMART CONTRACTS

> **OPERATOR CONSTRAINT (set 2026-12-16, repeated): no smart contracts — use relayer
> (escrow) wallets.** The swap mechanism must NOT depend on deploying or using on-chain HTLC
> contracts/scripts. This is the single model the suite ships. Upside: it removes every
> contract-deployment blocker — the relayer only needs funded hot wallets + the escrow service,
> and works on every chain via plain `buildSend`. Trade-off: custodial during the swap window
> (already accepted for the Blockle venue), disclosed in the UI.

### 2a. (Dormant — NOT the model) HTLC / trustless

HTLC builders for EVM (`HTLC.sol`) and the UTXO family (P2WSH/P2SH scripts) are implemented and
golden-tested in the app, but they are **dormant** under the no-smart-contracts constraint — they
are NOT the shipped route and no contracts are deployed. Kept only as a possible future trustless
upgrade if the operator ever reverses the constraint. Everything below is the actual model.

### 2b. Relayer-escrow (the model) — custodial, UNIVERSAL

Works on **any chain with a working `buildSend`** (every wallet chain except Kaspa & ZKas, whose
send is disabled today). The relayer operates a per-chain hot wallet ("relayer wallet").

Flow (swap of A↔B between maker M and taker T):
1. M and T match on the order book (price-time priority).
2. Each party sends their "from" asset to the relay's **per-chain escrow address** tagged with a
   unique per-swap reference (memo/destination-tag where the chain supports it; otherwise a
   unique deposit sub-address derived per swap).
3. Relay waits for **both** deposits to reach a per-chain reorg-safe confirmation depth.
4. Relay pays out: asset A → T, asset B → M, each minus the 0.1% protocol fee.
5. If one side fails to deposit before the swap deadline, the relay **refunds** the side that did,
   to the signed refund address it supplied. No fee on refund.

This is **not atomic and not trustless** — during steps 3–4 the relay custodies funds, so the
relay (and its operator) are the counterparty risk. Mitigations in §6. The escrow wallet
infrastructure partly exists already in `exchange/custody` (BitGo pools for EVM/SOL/BLOCK) and the
reorg-safe / idempotent / daily-cap patterns exist in `services/settlement`; reuse both.

---

## 3. Chain coverage matrix

| Chain(s) | Wallet adapter | Model at launch | Notes |
|---|---|---|---|
| EVM: ETH + ERC-20 (USDC/USDT) on eth/base/arbitrum/optimism/polygon/bnb/avalanche/hyperevm | `evm.dart` | **HTLC** (deploy `HTLC.sol` per net) | SHA-256; cross-rollup same-asset swaps too |
| Solana (SOL + SPL incl. USDC/USDT) | `solana.dart` | **HTLC** (deploy Anchor program) | SHA-256 |
| BTC | `utxo.dart` | **HTLC** (P2WSH, no deploy) | Fix hashlock bug first (§5) |
| LTC, DOGE, BCH, small-PoW (RTM/PEP/NEOX/DINGO/MEWC/PERBUG) | `utxo.dart` | **HTLC** via extended BTC builder | BCH = P2SH + forkid sighash; others = Script forks |
| BLOCK (+ block20 WORLD/USDB) | `block.dart` | **HTLC** (BLAKE2b) | BLOCK⇄BLOCK only until VM SHA-256 opcode (§Phase 5) |
| Tron (TRX + TRC-20 USDT) | `tron.dart` | **Relay-escrow** | High demand (USDT-TRC20). HTLC later via TVM contract |
| TON (+ jettons) | `ton.dart` | **Relay-escrow** | memo = comment cell |
| XRP | `xrp.dart` | **Relay-escrow** at launch → HTLC later | XRPL has native crypto-conditions escrow; upgrade in Phase 4 |
| Stellar (XLM) | `stellar.dart` | **Relay-escrow** | memo id |
| Tezos (XTZ) | `tezos.dart` | **Relay-escrow** | HTLC later via Michelson |
| Cardano (ADA) | `cardano.dart` | **Relay-escrow** | HTLC later via Plutus |
| Sui | **none** | HTLC backend exists, **no wallet adapter** | Add adapter (Phase 6) or exclude |
| **Kaspa (KAS, transparent)** | `kaspa.dart` | **HTLC** (trustless) — see §3b | Kaspa script supports `OP_SHA256` + CLTV ⇒ SHA-256-compatible HTLC like BTC. Prereq: enable Kaspa tx build+sign (Phase A) |
| **ZKas (shielded KAS)** | `zkas.dart` + `zkas-mobile-ffi` | **unshield→Kaspa**, then Kaspa HTLC/escrow — see §3b | Prereq: on-device Halo2 **spend proving** (Phase A — the single biggest native lift) |

Payout/refund addresses are the party's own wallet addresses, proven by a signature over the swap
id (reuse the relay's auth signing; extend sig-verify to the chains it doesn't cover yet).

### 3b. Kaspa & ZKas (priority — operator flagged both as very important)

**Critical fact:** ZKas is **not a separate chain** — it is the **shielded (Orchard/Halo2) pool of
Kaspa**. `zkas-mobile-ffi` is a C ABI over `kaspa-shielded-core`, and the *same* wallet seed
derives both the transparent `kaspa:` address (`m/44'/111111'/0'/0/0`) and the shielded account.
Consequences for swaps:

- **ZKas ↔ KAS is a shield / unshield**, an internal Kaspa operation — ship it as its own first-class
  action (high value), not as a cross-chain "swap".
- **KAS (transparent)** can do a **real HTLC**: the Kaspa script engine is Bitcoin-Script-derived and
  has `OP_SHA256` + a CLTV-equivalent, so Kaspa is **trustless and SHA-256-compatible** with
  EVM/Solana/BTC — no escrow needed. Build a Kaspa HTLC script builder analogous to the BTC P2SH
  path.
- **ZKas (shielded)** can't carry a hashlock in-protocol (no shielded HTLC). Its cross-chain route is
  **unshield to the user's own transparent KAS, then run the KAS swap leg** — privacy is preserved up
  to the swap point. (A relay-escrow shielded→relay path is the cruder fallback.)

**Both are gated on native send work that does not exist yet:**

1. **Kaspa transparent send** (`kaspa.dart` `buildSend`/`broadcast` currently throw). Build a Kaspa
   tx (UTXO select, outputs, Schnorr x-only sign, submit via Kaspa RPC `api.kaspa.org`). The engine
   already has the kaspad consensus crates + address derivation, so this is moderate. Then add the
   HTLC-script variant.
2. **ZKas shielded spend proving** (`zkas-mobile-ffi` has scan only — **no** `spend`/`prove`/output
   path). This is the heavy lift: Orchard Action construction + **on-device Halo2 proof generation**
   + nullifier/witness use (the scanner already persists notes, nullifiers and witnesses, so the
   inputs exist). Native Rust in the engine repo (`/Volumes/ExtremePro/zkas-ios/rusty`, origin
   zkas.info — do NOT push there without the operator) + new FFI entry points + Dart wiring in
   `zkas.dart`/`zkas_ffi.dart`. This unblocks ZKas spending generally, not just swaps.

Sequencing: these land in **Phase A** (below), pulled ahead of the contract-chain escrow rollout
because the operator prioritized them.

---

## 4. Flutter architecture

Clean seam: the `ChainAdapter` already separates **build+sign** from **broadcast**, and everything
routes through `ChainRegistry`. Add swap on top without touching key handling.

**4.1 Capability interfaces** (mirror the existing "throws if unsupported" pattern):
```dart
// HTLC path — implemented by evm, solana, utxo, block adapters
mixin HtlcCapable on ChainAdapter {
  Future<HtlcLock> buildHtlcLock({hashlock, timelockSpec, receiver, asset, amount});
  Future<SignedTx> buildHtlcWithdraw({lockRef, preimage});
  Future<SignedTx> buildHtlcRefund({lockRef});
  Future<HtlcStatus> watchHtlc(lockRef);         // confirmations + state
  Uint8List? extractPreimage(claimTx);            // read counterparty's revealed s
}
// Escrow path — implemented by every send-capable adapter
mixin EscrowCapable on ChainAdapter {
  Future<EscrowDeposit> buildEscrowDeposit({relayAddress, reference, asset, amount});
  Future<DepositProof>  watchDeposit({relayAddress, reference});  // confirmations
}
```
Adapters that can't do a path throw `UnsupportedError` (same as Kaspa/ZKas `buildSend` today).
Every on-chain action (lock / withdraw / refund / escrow-deposit) still flows through the
**existing confirm screen + security/scam gate + `broadcast()`**. No private key ever leaves an
adapter.

**4.2 `lib/swap/SwapOrchestrator`** — single driver for both models:
- Auth to the relay (EVM `personal_sign` / Solana ed25519 / BLOCK ML-DSA already supported).
- Post or take a signed order → poll `/swaps/:id/step` → receive `lock|withdraw|refund|wait|done`
  (HTLC) or `deposit|wait|done|refund` (escrow) + payload → dispatch to the adapter.
- **HTLC: maker generates the preimage on-device**, sends only `H` to the relay (hardening the
  current relay-generates-secret behaviour). Taker reads `s` from the maker's on-chain withdraw via
  `extractPreimage`.

**4.3 Crash-safe swap state + background watcher** — THE critical safety feature:
- Persist every swap's state with the ZKas checkpoint discipline (atomic temp→rename,
  self-describing file) so a swap survives app kill.
- A persistent `workmanager` task (already in the app) that:
  - **HTLC:** auto-builds + broadcasts the **refund** once a locked leg's timelock passes without
    completion. A user who locks then closes the app must still get refunded.
  - **Escrow:** tracks deposit/payout; surfaces the relay's refund and the deadline.
- Timelock discipline (HTLC): refuse any take where maker `T1 ≤ taker T2 + Δ`.

**4.4 UI** — a cross-chain **Swap** surface distinct from the three existing ones
(`swap.dart` = same-chain AMM, `liquidity_screen.dart` = treasury, `moonpay_swap.dart` = MoonPay):
- From asset/chain → To asset/chain, amount, live rate from the relay book, 0.1% fee, est. time.
- A **trust badge per route**: "Trustless (atomic)" for HTLC pairs vs. "Escrow — Blockle holds
  funds until complete" for relay-escrow pairs. Never hide the escrow disclosure.
- A progress stepper (match → lock/deposit → counterparty → claim/payout → done) with live relay
  status + on-chain confirmations, and a prominent refund/deadline line.

---

## 5. Backend / relay changes (`exchange/server`, `exchange/contracts`)

1. **Fix the BTC hashlock bug (blocker).** `swaps.ts legHints()` for `bitcoin`/`btc` tells clients
   `OP_HASH160`/hash160, but `contracts/btc/src/htlc.js` uses `OP_SHA256`. Standardize on
   **`OP_SHA256`** per `PROTOCOL.md`. Add a regression test.
2. **Deploy HTLC contracts** (testnet → mainnet) and populate `server/config.json → htlc`: EVM
   `HTLC.sol` on all 8 nets, Solana Anchor program, BLOCK per-swap. BTC/UTXO need no deploy.
   Relay is fail-closed on unset addresses — nothing settles until this is done.
3. **Escrow engine** (new): per-chain relay wallets, a deposit watcher (reorg-safe depth), a payout
   executor, and a refund path. Model it on `services/settlement` (write-before-send idempotent
   ledger keyed by txid, reorg-safe confirmation depth as config, daily caps) and reuse
   `exchange/custody` wallet pools. Extend the swap FSM with escrow states.
4. **Client-provided hashlock:** accept maker `H` on order/swap creation instead of the relay
   generating `s`.
5. **Sig-verify + address proof** for the escrow chains the relay doesn't yet authenticate.
6. **Fees:** 0.1% (10 bps) protocol fee — on-chain at claim for HTLC, deducted at payout for
   escrow. Treasury addresses already in `exchange/treasury.json`.

---

## 6. Security & trust model (read this before shipping escrow)

The HTLC path is trustless. The **escrow path is custodial** and carries these risks + required
mitigations:

- **Counterparty = the relay operator.** Funds in escrow can be lost to operator compromise, key
  theft, or insolvency. Mitigations: minimize the escrow window; cold-storage sweep thresholds;
  per-swap unique references; **write-before-send idempotent ledger** (dedupe by txid) so a crash
  never double-pays or loses a deposit; **reorg-safe confirmation depth per chain** (config, not
  constants); **daily caps**; full `audit_log`.
- **Silent-zero / credit-to-nobody bugs** (see the settlement incident history): a deposit must be
  matched to its swap by reference AND amount AND confirmations before payout; never credit an
  empty/ambiguous result.
- **Compliance:** KYC/geo hooks at the fiat/custody boundary stay **enabled** on mainnet (no-op in
  dev only). They are not weakened or bypassed. Geofencing applies to the escrow path as it does to
  other custodial surfaces.
- **Disclosure:** the UI route badge (§4.4) must label escrow swaps as custodial every time.
- **What this plan will NOT do:** disable compliance/geo hooks, turn off audit logging, or move
  user funds by hand. Fund movement is executed only by the service's automated, ledgered payout
  path — never a manual/ad-hoc transfer.

---

## 7. Phasing

- **Phase 0 — Foundations & safety.** Fix BTC hashlock bug; deploy EVM+Solana HTLC (testnet, then
  mainnet per §10); client-provided `H`; build `HtlcCapable`/`EscrowCapable`, `SwapOrchestrator`,
  crash-safe persistence, background refund watcher; escrow engine skeleton + ledger. Golden-vector
  tests per builder.
- **Phase 1 — HTLC core (EVM ⇄ Solana ⇄ BTC + UTXO family).** Trustless swaps across the SHA-256
  set + LTC/DOGE/BCH/small-PoW via the extended BTC builder. Testnet end-to-end per pair (happy +
  both refund paths + withdraw/refund race boundary), then mainnet.
- **Phase A — Kaspa & ZKas enablement (PRIORITY, runs parallel to Phase 1).** Operator-flagged as
  very important. Three deliverables:
  - **A1 — Kaspa transparent send:** implement `kaspa.dart` `buildSend`/`broadcast` (UTXO select,
    Schnorr x-only sign, Kaspa RPC submit). Unlocks KAS as a sendable asset.
  - **A2 — Kaspa HTLC:** Kaspa-script HTLC builder (`OP_SHA256` + CLTV) → KAS joins the trustless
    SHA-256 swap set (EVM/Solana/BTC). Golden-vector tested.
  - **A3 — ZKas spend + shield/unshield:** on-device Halo2 spend proving in `zkas-mobile-ffi`
    (Orchard Action build + proof gen using the scanner's existing notes/nullifiers/witnesses) +
    FFI + Dart. Ship the **ZKas⇄KAS shield/unshield** action, then ZKas cross-chain via
    unshield→KAS→swap. Biggest native lift; size A3 before committing a date.
- **Phase 2 — Escrow universal rollout.** Tron (USDT-TRC20 first), TON, XRP, Stellar, Tezos,
  Cardano via relay-escrow. Each: deposit watcher + payout + refund + daily cap + audit, with the
  custody disclosure in UI.
- **Phase 3 — BLOCK cross-chain.** Add a height-activated `SHA256` opcode to the Blockle VM
  (`chain/crates/vm`, documented in PROTOCOL.md §4), then BLOCK pairs against SHA-256 HTLC chains.
- **Phase 4 — Upgrade escrow → HTLC where native primitives exist.** XRP crypto-conditions escrow;
  then Tron TVM / TON FunC / Tezos Michelson / Cardano Plutus HTLC contracts to move those chains
  off custody onto trustless.
- **Phase 5 — Coverage completion.** Add a Sui wallet adapter (backend HTLC already exists).

---

## 8. Testing & verification (mandatory before any mainnet enable)

- Golden-vector unit tests per HTLC builder: given `s`, `H`, timelock → assert exact
  script/calldata (prevents the "self-consistent with the bug" class of failure).
- Relay FSM integration tests (extend existing swap-FSM tests) for both HTLC and escrow states.
- Testnet end-to-end per pair: happy path, both refund paths, the withdraw/refund race boundary,
  and a crash-safety test (kill app mid-swap → reopen → resume → refund fires on expiry).
- Escrow ledger tests: duplicate-deposit, reorg below depth, daily-cap trip, double-payout
  prevention, refund-to-wrong-address prevention.
- `cargo test --release --workspace` green before any contract tag/deploy; revert a fix and confirm
  the test fails (reality check).

---

## 9. Known constraints / honest limits

- **Kaspa & ZKas need native send built first** (Phase A). KAS becomes trustless HTLC; ZKas reaches
  other chains by unshielding to its own transparent KAS. ZKas⇄KAS ships as a shield/unshield, not a
  cross-chain swap. ZKas on-device Halo2 proving (A3) is the largest single task in the whole plan.
- **Pure P2P = thin early books.** No counterparty → no swap until order flow exists. Operator
  accepted this.
- **Escrow is custodial.** Not trustless, not atomic; disclosed in UI; mitigated, not eliminated.
- **BLOCK can't cross SHA-256 chains** until the VM opcode fork ships.

---

## 10. Operator action items (not code — the operator owns these)

- [ ] Record the legal/compliance review that AGENTS.md requires before setting
      `mainnet_enabled=true` for any money path. The operator has directed mainnet-immediate; this
      record must exist in config before the flag is flipped.
- [ ] Confirm custody disclosure language for the escrow route badge is acceptable.
- [ ] Fund + secure the per-chain relay/escrow wallets (cold-sweep thresholds, key custody).
- [ ] Decide Sui inclusion (add adapter vs. exclude).

---

🤖 Generated with [Claude Code](https://claude.com/claude-code)

https://claude.ai/code/session_01Hi9Fj21YnCdsu73fPDkw6o
