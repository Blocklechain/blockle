# Private / shielded BLOCK sends with zero-knowledge — design & options

**Status:** research / design doc. No consensus or crypto code is changed by this
document. It inventories what already exists in the repo, scopes the real options,
and recommends a path.

**TL;DR.** BLOCK **already has a native, post-quantum-aligned, STARK-based shielded
pool built into consensus and into the Rust reference wallet** (`chain/crates/zk`,
`ShieldedBundle` in `blockle-core`, `check_shielded` in `chain/crates/chain`, and
the `shield`/`unshield`/`zsend`/`zaddress`/`scan`/`viewkey` CLI commands in
`chain/crates/node`). The hard, months-of-consensus-work part — note commitments,
nullifiers, proving circuits, in-consensus verification — **is done and its tests
pass.** What is missing is **not** consensus: it is (1) **wallet/SDK reach** (the
wasm signer, TS SDK, MCP, and the Flutter/web/extension wallets cannot build
shielded transactions — they always set `shielded: None`), and (2) **hardening the
known deviations** (SPEC §9): a tiny 2^15 note capacity, unaudited circuits, JSON
storage, a bearer-note theft-by-sender caveat, and the fact that a plain
`unshield`/`shield` reveals the note value (only the hidden-amount `zsend`/transfer
hides it).

So the recommended path is **(a) finish and harden the pool BLOCK already has** —
mostly app-layer work plus a bounded set of consensus upgrades (bigger tree,
amount-hiding by default, audit) — **not** (b) bridging into ZKas, which would be
custodial *and* cryptographically **non-PQ** (a regression for a PQ chain), and not
(c) stealth-address/coinjoin band-aids, which give strictly weaker privacy than
what already ships.

`needsConsensusChange`: **partly** — core privacy exists today with no fork; the
*hardening* items (tree depth, amount-hiding-by-default, proof-param changes) are
hard forks. Pure wallet/SDK reach needs **no** consensus change.

---

## 0. What already exists (verified in-repo)

I read `chain/SPEC.md` §5–§7, `chain/crates/zk/`, `chain/crates/core/transaction.rs`,
`chain/crates/chain/chain.rs`, `chain/crates/node/main.rs`, the ZKas engine notes,
and `docs/bridge/ARCHITECTURE.md`, and ran the zk test suite.

### 0.1 Consensus (`chain/SPEC.md` §5, §6; `blockle-core`; `blockle-chain`)
The transaction wire format has a first-class **shielded bundle** (SPEC §5):

```
shielded tag u32 0|1; if 1:
  spends     each: anchor(32) ‖ nullifier(32) ‖ value u64 ‖ bytes(proof)   # z→t, public-value z→z
  outputs    each: commitment(32) ‖ value u64                              # t→z
  transfers  each: anchor(32) ‖ nullifier(32) ‖ c1(32) ‖ c2(32) ‖ fee u64 ‖ memo ‖ proof  # hidden-amount z→z
```

- **Note commitment** `C = Rescue(N0, N1, v, r)` (Rescue-Prime over the field
  `f128 = GF(2^128 − 45·2^40 + 1)`), appended to a **depth-15 append-only tree**;
  every block-end root is a valid **anchor**. (`chain/crates/zk/note.rs`)
- **Nullifiers** are revealed on spend and may never repeat; the chain keeps a
  `nullifiers: HashSet` and a `note_anchors: HashSet`. (`chain/crates/chain/chain.rs`,
  `State`)
- Two **STARK statements** (winterfell 0.13, `Blake3_256` Fiat–Shamir transcript,
  pinned `ProofOptions`: 28 queries, blowup 8, 16 grinding bits, no field
  extension):
  - **Spend** — public `(root, N, v, sighash)`; proves a committed note is in the
    tree without revealing which. Value is public. (`chain/crates/zk/spend.rs`)
  - **Transfer** — public `(root, N, C1, C2, fee, sighash)`; spends one note into
    two (payment + change) with **values private**, conserving value in-circuit.
    Soundness of conservation relies on the ~2^128 field dwarfing any sum of u64
    note values (a wrap-around needs ~2^64 notes; an over-large note can never be
    unshielded because unshielding reveals a u64). (`chain/crates/zk/transfer.rs`)
- **In-consensus verification** is wired, not reserved: `Chain::check_shielded`
  rejects unknown anchors, repeated nullifiers, zero-value outputs, over-capacity
  inserts, and calls `blockle_zk::verify_spend` / `verify_transfer` on every
  bundle; `connect_block` inserts nullifiers and appends commitments. The sighash
  (with all signatures and proofs blanked) binds each proof to exactly one tx.
- **VM hook:** opcode `ZKVERIFY` (`0x69`) lets a BLOCK-20/VM contract verify a
  Spend statement (`chain/crates/vm/lib.rs`), so shielded value can gate contract
  logic.
- **Not height-gated / not behind `mainnet_enabled`:** the pool is live from
  genesis (`note_anchors` seeded with `empty_root()`); this is protocol, not a
  money-rail service, so the compliance flag in AGENTS.md does not apply to it.

### 0.2 Reference wallet (`chain/crates/node/main.rs`)
The Rust `blockle` node CLI is a **complete shielded wallet**:
`shield` (t→z), `unshield` (z→t), `zsend` (hidden-amount z→z), `zaddress`
(a **shielded address = an ML-KEM-768 encapsulation key**), `notes`, `zbalance`,
`note-import` (voucher), `scan` (chain scan for notes addressed to you, or audit a
viewkey), and `viewkey` (export the incoming viewing key). Received notes are
delivered **encrypted on-chain** in the transfer memo using **ML-KEM-768**
(`fips203`): `kem_ct(1088) ‖ value XOR Blake2b(ss) (8) ‖ MAC tag(32)`, exactly per
SPEC §6. It proves real STARK spends (see the `build_spend_note_tx` path and
`shielded_integration` tests).

### 0.3 Post-quantum posture (good)
Everything in the pool is PQ-aligned and matches the chain's stance
(`Cargo.toml` keyword `post-quantum`):
- Proofs are **hash-based STARKs** (winterfell) — transparent setup, no trusted
  ceremony, no elliptic-curve / discrete-log assumption, so **not** broken by a
  quantum computer. The security rests on the collision/preimage resistance of the
  hash (Rescue-Prime in-circuit, Blake3 transcript).
- Note encryption is **ML-KEM-768** (FIPS 203) — PQ KEM.
- Transaction authorization is **ML-DSA-44** (FIPS 204) — PQ signatures.

This is the single most important fact for a PQ chain: **the shielded scheme is
already PQ-sane.** Options (b) and (c) below are evaluated against *that* bar.

### 0.4 Test reality (ran it)
```
$ cargo test -p blockle-zk --release
running 6 tests
test note::tests::canonical_encoding_enforced ... ok
test note::tests::commitments_differ_by_blinding ... ok
test note::tests::tree_roots_change_with_leaves ... ok
test tests::spend_proof_roundtrip_and_rejections ... ok
test transfer::tests::transfer_roundtrip_and_rejections ... ok
test transfer::tests::transfer_proves_for_every_path_shape ... ok
test result: ok. 6 passed; 0 failed; ... finished in 0.12s
```
The spend/transfer roundtrips (including inflation, wrong-root, wrong-nullifier,
sighash-rebinding, and corrupted-proof rejections) pass. Proving is fast — tens of
ms — because the circuit size is fixed by `TREE_DEPTH`, not by amounts. There is a
consensus-level end-to-end test too: `chain/crates/chain/tests/shielded_integration.rs`
(shield → unshield roundtrip, double-spend rejection, forged/tampered-spend
rejection, z→z transfer, hidden-amount transfer across blocks). I did not run that
heavier suite here; the zk-crate result above is what I ran and verified.

---

## 1. Option (a) — the native shielded pool (**mostly already built**)

### 1.1 Scope of the *remaining* consensus work
The expensive primitives exist. What is still protocol-level work, taken from the
honest deviations list in SPEC §9:

| Item | Why it matters | Hard fork? | Rough effort |
|---|---|---|---|
| **Tree capacity 2^15 = 32,768 notes total, chain-wide** | A real chain exhausts this almost immediately; today it is a toy bound. Needs a deeper tree (e.g. depth 32) — which changes the Spend/Transfer AIR trace length and the pinned `ProofOptions`, so the proof bytes change. | **Yes** | 2–4 wks (circuit retrace + re-pin + golden vectors + reprove) |
| **Amount privacy by default** | Today `shield`/`unshield` and public-value spends reveal `v`; only `zsend`/transfer hides it. Full privacy wants hidden amounts on the common path, i.e. a range-proofed shielded output and a hidden-value spend. The transfer circuit already hides values; generalizing + adding a range argument on the t↔z boundary is the main new circuit. | **Yes** | 4–8 wks |
| **Nullifier & anchor set growth / pruning** | `HashSet<Hash32>` for all nullifiers and all historical roots grows unboundedly; needs a rolling anchor window + persistent nullifier index. | Anchor window = **yes** (consensus); storage = no | 2–3 wks |
| **Circuit & implementation audit** | SPEC §9 says plainly: "the STARK circuits and this implementation are unaudited." A privacy pool that is wrong is worse than none (it *looks* private). The Rescue arithmetization is vendored from winterfell *examples*, which are explicitly "not for production." | n/a (but blocking) | external, 8–12 wks + fixes |
| **JSON storage** | Whole-chain revalidation + JSON note tree won't scale; engineering, not consensus. | No | ongoing |

**Honest bottom line on (a)-remaining:** the *greenfield* version of this (design
a PQ shielded pool, write STARK circuits, wire consensus) is the classic
"6–12 months of consensus work." **BLOCK already paid that cost.** The remaining
consensus deltas (deeper tree, hidden amounts, anchor window) are a bounded
**~3–5 months** of focused circuit + fork work *including an external audit*, and
they are the kind of change the repo already does deliberately (height-activated
forks like `cross_algo_activation_height`, `intel_activation_height`).

### 1.2 Scope of the wallet/SDK work (**no consensus change, this is the real gap**)
Right now **only the Rust node CLI** can touch the pool. Everything agent- and
user-facing cannot:
- `blockle-wasm/src/lib.rs` builds transactions with `shielded: None` in all four
  builders — no commitment/nullifier/proof construction, no ML-KEM, no STARK
  prover.
- The TS SDK (`sdk/`), MCP server (`mcp/`), and the Flutter/web/extension wallets
  therefore have **no** `shield`/`unshield`/`zsend` path.

To close it:
1. **Prover reach.** winterfell proving is Rust. Two routes:
   - *Compile the STARK prover to wasm* and expose `prove_spend`/`prove_transfer`
     from `blockle-wasm` (winterfell is `no_std`-friendly; proving tens-of-ms
     native may be a few hundred ms in wasm — acceptable). Then the SDK/MCP/web/
     extension get shielded sends for free.
   - *Or* a thin local prover service (loopback, keyless — it only needs public
     note data + the spender's note secrets, which stay client-side) the way
     `services/*` are structured. More moving parts; prefer the wasm route.
   - *Mobile:* the Flutter app already ships a native Rust FFI engine pattern for
     ZKas (`zkas-mobile-ffi`); a `blockle-shielded-ffi` built the same way
     (xcframework + Android `.so`) is the on-device prover for BLOCK shielded.
2. **Note management in the SDK/wallet.** Port the node's note store, ML-KEM
   keypair, `scan` (trial-decrypt memos with the incoming viewing key), `zbalance`,
   and voucher import. Note secrets are keys → they live in the agent's own SDK
   process / the wallet signer, **never** in `blockle-biz` or the MCP server (per
   AGENTS.md key-custody rule).
3. **UI.** A shielded balance + "send privately" flow in the Flutter app
   (`lib/ui` Bk* components), web wallet, and extension; escape any memo/label
   rendered to HTML with the existing `esc_html` (never `innerHTML` raw).

**Effort for the wallet/SDK gap alone: ~3–6 weeks**, no fork, and it is what turns
"BLOCK has a shielded pool in the whitepaper" into "agents and users can actually
send private BLOCK."

### 1.3 Security pitfalls specific to this pool (must be respected)
- **Bearer-note theft-by-sender (SPEC §9).** The sender of a `zsend` *chooses* the
  recipient's note secrets `(N, r)` (that's how it can encrypt them to the
  recipient's ML-KEM key). Until the recipient re-sends into a fresh note only
  they know, the sender can still spend it (they know the nullifier). Mitigation
  today is "prompt re-send." The wallet UX **must** auto-sweep received notes into
  self-owned notes on receipt, and surface the until-swept state honestly. A real
  fix is a recipient-derived nullifier (nullifier = PRF(recipient_key, position))
  — a **circuit change** (hard fork) worth doing with the amount-privacy fork.
- **Amounts are public on the common path.** Don't market `shield`/`unshield` as
  "private" — they hide *linkage of which note*, not the value. Only `zsend`/
  transfer hides amounts. Fixing this is the amount-privacy fork above.
- **Pinned proof parameters are consensus-critical.** `proof_options()` is
  normative; verification rejects any other options. Any change (needed for a
  deeper tree) is a hard fork and must ship with regenerated golden vectors —
  this repo has a documented history (see memory: "Verify against reality") of
  tests passing against a reverted/broken change, so: regenerate vectors, and
  confirm a *known-bad* proof fails, not just that a good one passes.
- **Unaudited circuits + example-grade Rescue.** Blocking for any real-value use.
- **No decoy/anonymity-set guidance.** A depth-15 tree with few real notes gives a
  small anonymity set; privacy is only as good as pool usage. This is inherent,
  not a bug, but the product should not overstate k-anonymity.
- **Metadata leakage outside the proof.** Timing, the t↔z boundary amounts, IP at
  broadcast, and memo sizes all leak. The proof hides what it hides and no more.

---

## 2. Option (b) — bridge/wrap BLOCK into the ZKas (Orchard/Halo2) shielded pool

### 2.1 What ZKas actually is (verified)
Per the repo + engine notes: **ZKas is shielded Kaspa** — an Orchard/Halo2 shielded
account on the Kaspa chain, not a separate coin and not part of BLOCK. The
Flutter wallet talks to it through `zkas-mobile-ffi` over `kaspa-shielded-core`.
Its privacy is **Orchard/Halo2 (Pallas/Vesta elliptic curves, Sinsemilla
commitments, discrete-log security).**

### 2.2 Why this is the wrong direction for a PQ chain
- **It is NOT post-quantum.** Halo2/Orchard security rests on the discrete-log
  problem over the Pallas/Vesta curves. A quantum adversary breaks the hiding and
  the spend authority. Moving BLOCK's privacy onto that scheme is a **regression**
  from the PQ STARK pool BLOCK already has. For a chain whose whole identity is
  post-quantum (ML-DSA, ML-KEM, hash-STARKs), this is self-defeating.
- **It would be custodial.** The only BLOCK↔other-chain path in the repo is the
  **wBLOCK bridge** (`docs/bridge/ARCHITECTURE.md`), which is explicitly a
  **CUSTODIAL, trusted-operator** SPL token on Solana backed 1:1 by operator-held
  BLOCK ("an off-chain ledger is **not** an on-chain vault"). "Shielded BLOCK via
  ZKas" would mean: lock BLOCK with the custodial operator → mint a wrapped asset
  into Kaspa's shielded pool. Users would get privacy *and* counterparty risk, and
  BLOCK would not control the privacy guarantee at all (it would depend on Kaspa
  consensus + the bridge operator). Every money path there is gated behind
  `mainnetEnabled && legalReviewCompleted && !dryRun` for good reason.
- **No native integration exists.** ZKas has no spend/prove/output on-device path
  yet (the engine notes say spend proving is "designed-not-built"), and there is no
  BLOCK asset in Kaspa's shielded pool. This would be a brand-new cross-chain
  shielded-asset bridge, not a reuse.

### 2.3 Verdict on (b)
**Not recommended.** It is more work than finishing (a), adds custody + bridge
trust, and *downgrades* BLOCK's cryptography from PQ to classical. The only
scenario where it makes sense is a deliberate "shielded Kaspa liquidity" product
that is marketed honestly as custodial and non-PQ — orthogonal to "private BLOCK
sends."

---

## 3. Option (c) — lighter-weight privacy on the UTXO model

Evaluated honestly for *actual* guarantee, since these are often oversold.

### 3.1 Stealth addresses (per-payment one-time addresses)
- **Mechanism (PQ-safe variant):** recipient publishes an ML-KEM encapsulation key;
  sender encapsulates to derive a shared secret, pays a one-time address =
  `Addr(H(ss ‖ ...))`, and puts the ML-KEM ciphertext in an output tag so the
  recipient can detect + derive the spend key. This is essentially the ML-KEM memo
  machinery the shielded pool *already* implements, reused on transparent outputs.
  (Classical ECDH stealth addresses are **not** PQ and must not be used.)
- **Guarantee:** breaks *address reuse* linkage — an observer can't tell two
  payments went to the same person from the on-chain address alone. It does **not**
  hide amounts, does **not** hide the transaction graph (inputs→outputs are still
  public and linkable by value/timing), and does **not** give an anonymity set.
- **Cost:** no consensus change if done purely as an output-tag + wallet
  convention (the output recipient is already a 32-byte hash); mostly wallet work.
  Weeks.
- **Verdict:** a cheap, PQ-safe *complement* for transparent payments, but strictly
  weaker than the shielded pool. Worth shipping as a default for transparent
  receive addresses; not a substitute for private sends.

### 3.2 CoinJoin / mixing on the UTXO model
- **Mechanism:** many users co-sign one transaction with uniform-value
  inputs/outputs so individual linkage is obscured. On BLOCK this is feasible
  because it is UTXO + the sighash blanks signatures (each party signs their own
  inputs over the same sighash). No consensus change.
- **Guarantee:** probabilistic graph obfuscation whose strength = the size of the
  anonymity set *in that round* and the uniformity of denominations. Amounts are
  **not** cryptographically hidden; sophisticated chain analysis (amount
  fingerprinting, change heuristics, timing, sub-transaction clustering) degrades
  it substantially. Needs a coordinator (centralization/DoS/sybil surface) or a
  complex p2p protocol, and liquidity/timing to find peers.
- **PQ note:** CoinJoin itself is signature-agnostic, so it inherits ML-DSA's PQ
  safety — fine. But the *privacy* is weak regardless of PQ.
- **Verdict:** meaningfully weaker than the shielded pool, with real UX/liquidity
  cost and a coordinator to run. Not worth building when a *cryptographic* pool
  already exists in consensus. Could be a fallback for users who refuse to touch
  the shielded pool, but it would be misleading to present it as equivalent.

### 3.3 Verdict on (c)
Stealth addresses: yes, as a cheap PQ-safe hygiene default for transparent
receives (reuses existing ML-KEM code). CoinJoin: no — strictly dominated by
option (a) for a chain that already has a shielded pool.

---

## 4. Recommendation & rough effort

**Finish and harden what BLOCK already has (option a). Do not bridge to ZKas
(non-PQ + custodial). Ship stealth addresses as a cheap PQ-safe complement.**

Phased, honest effort (each phase is independently shippable):

1. **Phase 1 — Wallet/SDK reach (no consensus change). ~3–6 weeks.**
   Expose the STARK prover + ML-KEM note machinery from `blockle-wasm`; port note
   store / `scan` / `zbalance` into the TS SDK and MCP; add a shielded-send UI to
   Flutter (`lib/ui` Bk*)/web/extension; mobile `blockle-shielded-ffi` like the
   ZKas engine. **Auto-sweep received notes** to blunt the bearer-note caveat.
   This is the step that actually gives agents + users private sends. Keep note
   secrets in the SDK/signer process only.

2. **Phase 2 — External audit of the existing circuits + implementation.**
   Blocking before any real-value private send is promoted. ~8–12 weeks external.
   Replace the winterfell *example* Rescue arithmetization with an
   audited/production parameterization if the audit calls for it.

3. **Phase 3 — Consensus hardening fork (height-activated, like the chain's
   other forks). ~3–5 months incl. audit of the new circuits.**
   Deeper note tree (e.g. depth 32); hidden amounts on the common path (range
   argument on the t↔z boundary) so `shield`/`unshield`/spend stop leaking value;
   recipient-derived nullifiers (kills bearer-note theft); rolling anchor window +
   persistent nullifier index. Ship with regenerated golden vectors and a
   *reverted-fix-fails-the-test* check (per the repo's "verify against reality"
   lesson).

4. **Phase 0 (parallel, cheap) — Stealth addresses for transparent receives.**
   ~2–3 weeks, wallet-only, reuses the ML-KEM memo code. Breaks address-reuse
   linkage for everyone immediately.

**Is this "months of consensus work"?** The *greenfield* answer is yes — but BLOCK
already did that work. The **privacy exists today with no fork** (Phase 1 is pure
wallet/SDK). The **consensus hardening** (Phase 3) is a real, bounded hard fork of
~3–5 months including audit — not the open-ended 6–12-month greenfield build,
because the circuits, commitments, nullifiers, and in-consensus verification are
already there and tested.

### `needsConsensusChange`
**True for the full/hardened experience** (bigger tree, amounts-hidden-by-default,
recipient-derived nullifiers, anchor window are hard forks). **False for shipping
usable private sends now** (Phase 1 wallet/SDK reach to the pool that already
exists needs no consensus change). The honest headline: *the fork is for making the
existing privacy bigger and stronger, not for creating it.*

---

## 5. Sources read (all in-repo)
- `chain/SPEC.md` §1–§9 (primitives, tx encoding, shielded pool, VM, deviations)
- `chain/crates/zk/{lib,note,spend,transfer,rescue}.rs` (circuits, tree, tests)
- `chain/crates/core/src/transaction.rs` (`ShieldedBundle`/`Spend`/`Output`/`Transfer`)
- `chain/crates/chain/src/chain.rs` (`check_shielded`, nullifier/anchor sets, `connect_block`)
- `chain/crates/chain/tests/shielded_integration.rs` (consensus e2e)
- `chain/crates/vm/src/lib.rs` (`ZKVERIFY` opcode `0x69`)
- `chain/crates/node/src/main.rs` (`shield`/`unshield`/`zsend`/`zaddress`/`scan`/`viewkey`, ML-KEM-768 delivery)
- `blockle-wasm/src/lib.rs` (confirms `shielded: None` everywhere — the gap)
- `docs/bridge/ARCHITECTURE.md` (custodial wBLOCK bridge — basis for the (b) verdict)
- ZKas engine notes (confirms ZKas = Orchard/Halo2 shielded Kaspa, non-PQ)
- Ran: `cargo test -p blockle-zk --release` → 6 passed
