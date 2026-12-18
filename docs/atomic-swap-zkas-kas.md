# Trustless atomic swap: ZKAS (shielded) ↔ KAS (transparent)

**Status:** research / design note. No consensus or crypto code was written for this.
**Question:** is a *true* trustless (non-custodial) atomic swap between **ZKAS** (shielded,
Orchard / Halo 2 / Pallas) and **KAS** (Kaspa, transparent secp256k1 UTXO) actually possible?

> Scope note: this is a feasibility study, not an endorsement to build. The operator has
> already chosen the **custodial relayer-wallet model** for the shipped mobile swap suite
> (`services/escrow-swap`, memory: "RELAYER (escrow) WALLETS, NO smart contracts"). Nothing
> here changes that. This doc answers the narrower technical question the roadmap asked.

---

## 0. Verdict (TL;DR)

A **symmetric hash-timelock (HTLC) atomic swap is NOT possible** between a KAS UTXO and a
**shielded** ZKAS note, and it is **not possible with the ZKAS shielded pool as it ships
today** by any mechanism — because:

- **Kaspa (KAS) can do an HTLC.** Its script engine has the full primitive set
  (`OP_IF/OP_ELSE/OP_ENDIF`, `OP_BLAKE2B`/`OP_BLAKE3`, `OP_CHECKLOCKTIMEVERIFY`,
  `OP_CHECKSEQUENCEVERIFY`, `OP_CHECKSIG`) and Pay-to-Script-Hash, so the KAS leg of any
  cross-chain swap is straightforward.
- **ZKAS cannot.** ZKAS is **all-shielded by default**: every balance and transfer is an
  **Orchard** note (Halo 2 / Pallas), there is **no transparent pool, no scriptable output,
  and no VM/covenant on notes**. The node pins the Orchard circuit **byte-identical to
  upstream Zcash** and *"refuses to start with any other verifier"* — so you cannot add a
  hashlock/timelock to the shielded side without forking the circuit, which the node rejects
  by construction. A shielded note has exactly one spend condition: *"whoever holds the spend
  key can move it."* It cannot express "whoever reveals preimage `x`" or "after block `T`".

This is the same wall that blocks trustless atomic swaps with **Zcash shielded (Sapling/
Orchard)** and with **Monero** — chains whose value lives in a zero-knowledge pool with no
script.

**The most viable *trustless* construction** is a **cross-curve adaptor-signature swap** in
the Monero↔Bitcoin style (scriptless on the ZKAS side, HTLC/adaptor on the KAS side). It is
**theoretically sound** — both chains sign with Schnorr-family signatures that admit adaptor
signatures (KAS: secp256k1 BIP-340 Schnorr; ZKAS: Orchard RedPallas `SpendAuth`) — but it
requires **three pieces of research-grade cryptography that do not exist in either repo**, and
it inherits Monero's well-known **refund asymmetry** (the shielded side has no on-chain
timelock, so one party's refund depends on a punishment path on the KAS side). It is a
multi-month cryptography project, not a wiring task.

**`needsConsensusChange`: true** for the *clean* answer (a scriptable/claimable shielded
output, or activating the latent peg machinery). The adaptor-signature path is the only route
that avoids a ZKAS consensus change, and it is hard and partial, not clean.

---

## 1. The two chains — established facts (with citations)

Both chains are forks of **rusty-kaspa** sharing one native engine (`ZKAS_RUSTY_DIR`,
`/Volumes/ExtremePro/zkas-ios/rusty`); the mobile wallet drives both through the same FFI
(`blockle-app/lib/multichain/chains/zkas_ffi.dart`, shared by `kaspa.dart` and `zkas.dart`).

### KAS — Kaspa, transparent

- secp256k1 **Schnorr** (BIP-340-style) over a UTXO BlockDAG; address
  `scheme: 'secp256k1-schnorr'`, `m/44'/111111'/0'/0/0`
  (`blockle-app/lib/multichain/chains/kaspa.dart:67`).
- Full `txscript` engine (`rusty/crypto/txscript/src/opcodes/mod.rs`) — see §2.

### ZKAS — shielded by default

- *"A fork of rusty-kaspa where every balance and transfer is shielded by default (Zcash
  **Orchard** notes, Halo 2 proofs, no trusted setup)"* (`rusty/README.md`).
- *"coinbase rewards and transfers enter a **mandatory Orchard pool**; the only public
  quantity is the fee a spender exposes to the miner"* (`rusty/README.md`).
- Proving system is `zakura-orchard` (a post-June-2026-fix Orchard fork), Halo 2 / Pallas
  (`rusty/shielded-core/Cargo.toml`); spend authorization and binding signatures are
  **RedPallas** (`orchard::primitives::redpallas::{Signature, SpendAuth}`,
  `rusty/shielded-core/src/verify.rs:145`).
- *"its circuit description, parameters and verifying key are **byte-identical to the audited
  upstream, and the node refuses to start with any other verifier**"* (`rusty/README.md`).
- **No transparent send path.** The mobile adapter is shielded-scan + shielded-spend only
  (`zkas.dart`); there is no transparent transfer type. The burn design note states it
  outright: *"ZKas is shielded by default — there is **no transparent 'send-to-nowhere'
  address**"* and *"**No VM / no covenants on notes** — an entity cannot be forced by on-chain
  logic ...; only whoever holds a note's spend key can move it"*
  (`rusty/docs/TRUSTLESS-BURN.md:24,26`).

The single transparent seam is coinbase issuance into the pool (the turnstile supply
invariant, `rusty/shielded-core/src/turnstile.rs`). Users have no transparent balance.

---

## 2. (a) Does Kaspa's script system support an HTLC? — YES

Verified directly in `rusty/crypto/txscript/src/opcodes/mod.rs`. The base opcode set (NOT
gated behind the `covenants_enabled` flag) includes everything an HTLC needs:

| Need | Opcode | Line |
|---|---|---|
| Branch (claim vs refund) | `OP_IF` / `OP_ELSE` / `OP_ENDIF` (`0x63/0x67/0x68`) | 428, 489 |
| Hashlock | `OP_BLAKE2B` (`0xaa`), `OP_BLAKE3` (`0xd9`) | 937, 1656 |
| Preimage compare | `OP_EQUALVERIFY` (`0x88`) | 693 |
| Absolute timelock (refund) | `OP_CHECKLOCKTIMEVERIFY` (`0xb0`) | 1014 |
| Relative timelock | `OP_CHECKSEQUENCEVERIFY` (`0xb1`) | 1066 |
| Signature | `OP_CHECKSIG` (`0xac`), `OP_CHECKSIGVERIFY`, `OP_CHECKMULTISIG` | 967, 1000 |
| Arbitrary redeem script | **Pay-to-Script-Hash** is a standard class | `script_class.rs:46,77` |

`OP_CHECKLOCKTIMEVERIFY` is **fully implemented, not a NOP** — it reads the tx lock-time
(DAA-score or timestamp depending on `LOCK_TIME_THRESHOLD`) and rejects a finalized input
(`opcodes/mod.rs:1014-1065`). `OP_CHECKSEQUENCEVERIFY` likewise (`:1066`). A Bitcoin-style HTLC
redeem script —

```
OP_IF
    OP_BLAKE2B <hash(secret)> OP_EQUALVERIFY <claimant_pubkey> OP_CHECKSIG   # claim with preimage
OP_ELSE
    <locktime> OP_CHECKLOCKTIMEVERIFY OP_DROP <refunder_pubkey> OP_CHECKSIG  # refund after timeout
OP_ENDIF
```

— is expressible and relayable via P2SH on Kaspa. The `kip-10.rs` example in-tree already
builds exactly this `OP_IF/OP_ELSE/OP_ENDIF + OP_CHECKSIG` branching pattern
(`rusty/crypto/txscript/examples/kip-10.rs`). **The KAS leg of a swap is not the problem.**

### One concrete KAS-side gotcha: the hash function

Kaspa has **no `OP_SHA256` / `OP_RIPEMD160` / `OP_HASH160`** — only Blake2b/Blake3. A classic
cross-chain HTLC hashes the *same* preimage on both chains with the *same* hash. That is fine
only if the counterparty chain can also lock on **Blake2b**. Lightning/BTC-style SHA-256
hashlocks cannot interoperate with a KAS hashlock. For a KAS↔ZKAS swap this is moot (ZKAS
can't hashlock at all), but it rules out "just reuse a Lightning-style secret" with other
chains and matters if KAS is one leg of a multi-hop route.

### Note: KAS also has covenants + a ZK precompile (gated)

Behind `covenants_enabled` (the "Toccata"/KIP-10 upgrade) Kaspa gains transaction-introspection
opcodes (`OpTxInputSpk`, `OpTxOutputAmount`, …) and **`OP_ZK_PRECOMPILE` (`0xa6`)**, a Groth16
(BN254, `ark-groth16`) proof-verification opcode (`opcodes/mod.rs:891`). This is interesting —
KAS can verify a SNARK in-script — but it is **BN254/Groth16**, whereas ZKAS proves in
**Pallas/Halo 2**, so it cannot directly check a ZKAS state proof without an (expensive,
unbuilt) proof-system bridge. Not a near-term path; noted for completeness.

---

## 3. (b) Can the ZKAS shielded pool express an HTLC / any conditional output? — NO

This is the crux, and the answer is a hard no, for layered reasons:

1. **Orchard notes have no script.** An Orchard note is `(recipient address, value, ρ,
   rseed)`. The *only* spend condition is knowledge of the spend authority (`ask`/`nk`) that
   controls the recipient address, proven in zero knowledge and authorized by a RedPallas
   `SpendAuth` signature over the randomized key `rk` (`rusty/shielded-core/src/verify.rs`).
   There is no opcode, no hashlock field, no locktime field, no covenant. The burn note says
   it in one line: *"No VM / no covenants on notes"* (`TRUSTLESS-BURN.md:26`).

2. **You cannot add one without forking the circuit, and the node forbids that.** A
   conditional spend ("spendable iff preimage `x` s.t. `Blake2b(x)=h`", or "iff height ≥ T")
   would be a new constraint in the Orchard **circuit**. But ZKAS pins the circuit
   byte-identical to upstream and *"refuses to start with any other verifier"* (`README.md`;
   `verify::CIRCUIT_VERSION`). A modified circuit is a different verifying key → the node
   won't run it. So "teach the shielded pool HTLCs" is not an app change or even a soft tweak;
   it is *replace the audited ZK circuit*, which is both a hard fork and a loss of the
   byte-identical-to-audited-Zcash security property that is ZKAS's headline guarantee.

3. **There is no transparent pool to fall back into.** On Zcash you can run a *submarine* swap
   through the **transparent** pool (t-addresses do have Bitcoin-style script). ZKAS has
   **no transparent value** at all (`README.md`, `TRUSTLESS-BURN.md:24`) — the shared
   `txscript` engine exists in the codebase but ZKAS value never lives in a script-locked
   UTXO, so its HTLC opcodes are simply not reachable by ZKAS funds.

Conclusion: **the shielded side cannot hold an atomic-swap lock.** Any trustless construction
must put *all* the conditional logic on the KAS side and make the ZKAS side a plain,
unconditional shielded transfer whose *timing/secrecy* is coupled to the KAS side by
cryptography outside the note — i.e. adaptor signatures.

---

## 4. (c) Alternatives, evaluated concretely

### 4.1 Adaptor signatures (scriptless-script) — the only non-custodial route, and it is hard

**Do the signature schemes admit adaptor signatures?** Yes, in principle, on both sides:

- **KAS:** secp256k1 **Schnorr** (BIP-340). Adaptor signatures on secp256k1 Schnorr are
  standard and shipped in production (Lightning PTLCs, DLCs, BTC↔XMR swaps).
- **ZKAS:** Orchard spend authorization is **RedPallas** (`reddsa` over Pallas), a
  Schnorr-family signature over `rk = ak + α·G`. A Schnorr signature structurally admits an
  adaptor; RedPallas is no exception.

**Why it is still not a drop-in.** Three gaps, each real:

1. **Cross-curve secret sharing (secp256k1 ↔ Pallas).** An adaptor swap works because
   completing one chain's signature *reveals a secret `t`* that completes the other's. But the
   adaptor point `T = t·G` must live in *both* signature groups, and secp256k1 and Pallas have
   **different group orders**. You need a **cross-group discrete-log-equality (DLEQ) proof**
   that the same scalar `t` is used on both curves — exactly the hard primitive the
   **Monero↔Bitcoin** atomic swap (Gugger / COMIT) built for ed25519↔secp256k1. It is a
   bit-decomposition zero-knowledge proof, a few kilobytes, practical but bespoke; **no such
   secp256k1↔Pallas DLEQ exists in this repo or, to my knowledge, as an off-the-shelf
   library.** It would have to be written and audited.

2. **The ZKAS side needs a 2-party shielded spend.** In the Monero model the private-pool side
   is a **2-of-2 shared output** (spend key `s = s_A + s_B`); atomicity comes from the
   script-rich side's adaptor leaking the missing share. Replicating this on ZKAS means a
   **threshold / 2-party RedPallas `SpendAuth`** over a jointly-held Orchard note — a
   two-party MuSig-style protocol that also has to interoperate with the Halo 2 spend *proof*
   (both parties must be able to produce, or cooperatively produce, the zk proof for the
   shared note). This is unbuilt. Orchard was not designed for shared-custody notes; the
   wallet FFI (`zkas_ffi.dart`, `rusty/shielded-wallet`) exposes single-key spend only.

3. **Refund asymmetry — the shielded side has no timelock.** This is the deepest problem and
   the one Monero swaps are famous for. A fair swap needs *both* a success path and a refund
   path with a deadline on *each* chain. KAS can enforce a refund with `OP_CHECKLOCKTIMEVERIFY`.
   **ZKAS cannot enforce anything time-based on a note** (§3). So the ZKAS-side lock can only
   be unwound by *cooperation* or by a **punishment transaction on the KAS side** (if the
   shielded party misbehaves, they forfeit the KAS leg). The standard construction handles
   this with extra KAS-side "refund" and "punish" transactions and a liveness requirement: the
   party protecting the shielded leg **must come online before the KAS timelock expires**. The
   result is atomic-with-a-caveat: safe against theft, but with a watchtower-style liveness
   assumption and a griefing/locked-funds window — materially worse UX than a symmetric HTLC.

**Net:** adaptor-signature ZKAS↔KAS is the *right* trustless answer and needs **no ZKAS
consensus change**, but it is (1) a new cross-group DLEQ proof + (2) a 2-party RedPallas/Halo 2
spend + (3) a Monero-style asymmetric refund protocol with liveness. Research-grade,
multi-month, and it should not ship without an external cryptographic audit.

### 4.2 Transparent-pool / submarine construction — NOT available

Requires a transparent scriptable pool on ZKAS. **ZKAS has none** (§3.3). This would be a
consensus change (add a transparent/claimable output type). Ruled out without a fork.

### 4.3 Sibling-chain shared mechanism (shared native engine) — only via a consensus change

ZKAS and KAS share the rusty-kaspa engine and merge-mine (ZKAS AuxPoW dual-acceptance with
Kaspa, `README.md`), so one is tempted to use the shared substrate. But sharing the *mining*
and *txscript code* does not share *value semantics*: ZKAS value is in Orchard actions, KAS
value is in script UTXOs. There are two latent hooks, both requiring consensus work:

- **The gated peg/bridge.** `rusty/docs/TRUSTLESS-BURN.md:28,174` documents a latent
  `burn::ExitReceipt` + `burn::BurnAccumulator` + a turnstile invariant
  `pool = coinbase + pegged_in − fees − burns`, with `consensus/src/processes/shielded.rs` and
  a `BRIDGE_ENABLED = false` gate wired only to peg-out. This is a **peg**, not a trustless
  swap — turning it on is a *supply-reducing* hard fork (§6 of that doc) and, as a bridge,
  needs a trust model for the counterparty chain (federation / light-client). It is the
  closest thing to an in-codebase cross-chain primitive, but it is custodial/federated by
  nature, not an HTLC.

- **A claimable shielded output / consensus burn.** Also a hard fork (`TRUSTLESS-BURN.md:§6`).

Both are consensus changes. The merge-mining relationship does **not** give a free trustless
swap.

### 4.4 Baseline: the shipped relayer model (custodial) — works today, by design

`services/escrow-swap` already settles ZKAS↔KAS and the other pairs with a **custodial
relayer wallet** (no contracts): write-before-send idempotent ledger, reorg-safe confirmation
depth, daily caps, fail-closed per-chain signer registry, fee swept to treasury,
mainnet-gated behind `ESCROW_LEGAL_REVIEW=completed` (`services/escrow-swap/AGENTS.md`). This
is **not trustless** — the relayer holds funds mid-swap — and the operator accepted that
trade-off deliberately (memory: "RELAYER (escrow) WALLETS, NO smart contracts"). It is the
realistic production answer *because* §3 makes a trustless shielded HTLC impossible without a
fork.

---

## 5. The most viable construction, concretely

If the goal is **maximal trust-minimization without a ZKAS consensus change**, build the
**cross-curve adaptor swap (Alice has KAS, Bob has ZKAS)**:

```
Setup
  - Bob picks secret t; computes adaptor points T_secp = t·G_secp256k1 and T_pal = t·G_pallas.
  - Bob proves, with a cross-group DLEQ π, that T_secp and T_pal share the same t.   [GAP #1]
  - Alice and Bob jointly set up a 2-of-2 RedPallas-authorized Orchard note holding Bob's
    ZKAS, spend key s = s_A + s_B (2-party SpendAuth + cooperative Halo 2 proof).      [GAP #2]

Lock
  - Alice funds a KAS P2SH HTLC: claimable by Bob with a signature that she pre-signs as an
    ADAPTOR over T_secp (so Bob's on-chain claim signature reveals t); refundable to Alice
    after locktime L via OP_CHECKLOCKTIMEVERIFY.
  - Bob funds the 2-of-2 ZKAS note.

Swap
  - Bob claims the KAS HTLC. His completed Schnorr signature on-chain = adaptor + t ⇒ Alice
    (watching KAS) extracts t.
  - Alice uses t (+ her share s_A, + Bob's s_B revealed via the adaptor relation on Pallas) to
    complete the 2-party RedPallas spend of the ZKAS note to herself.                  [GAP #2/3]

Refund / punish
  - If Bob never claims KAS, Alice refunds after L (CLTV). The ZKAS note unwind relies on a
    KAS-side punishment tx + Bob's liveness before L — Monero-style asymmetry.          [GAP #3]
```

- **GAP #1** cross-group secp256k1↔Pallas DLEQ: must be written + audited.
- **GAP #2** 2-party RedPallas `SpendAuth` + cooperative/threshold Halo 2 Orchard spend: unbuilt;
  the hardest engineering piece (interacts with the pinned circuit and the FFI).
- **GAP #3** asymmetric refund with liveness + punishment: protocol design + watchtower UX.

Everything on the **KAS side** (P2SH HTLC, adaptor-signed Schnorr, CLTV refund) is buildable on
the engine as-is. Everything hard is on the **ZKAS side** or **between the curves**.

---

## 6. Exactly what is hard (ranked)

1. **The shielded pool has no conditional output and the circuit is frozen** — you cannot make
   a ZKAS note "claimable on a secret / after a time" without replacing the audited Orchard
   circuit, which the node rejects. (Structural; defeats any HTLC.)
2. **Cross-group DLEQ (secp256k1 ↔ Pallas)** — the primitive that binds the two legs does not
   exist; it must be built and audited.
3. **2-party RedPallas spend-authorization + cooperative Halo 2 proving** for a shared Orchard
   note — unbuilt, interacts with the pinned circuit and the single-key wallet FFI.
4. **Refund asymmetry** — the shielded side has no timelock, forcing a Monero-style
   liveness/punishment refund with a griefing/locked-funds window.
5. **Hash mismatch** (KAS Blake2b only, no SHA-256/RIPEMD-160) — minor here, but blocks reuse
   of SHA-256 hashlocks if KAS is one hop of a multi-chain route.

---

## 7. Does it need a protocol (consensus) change?

| Path | ZKAS consensus change? | Trustless? | Buildable now? |
|---|---|---|---|
| Symmetric HTLC (KAS P2SH ↔ shielded note) | — | — | **Impossible** (§3) |
| Cross-curve adaptor swap (§5) | **No** | Yes* (asymmetric refund) | No — needs GAPs #1–#3, research-grade |
| Submarine via a ZKAS transparent pool | **Yes** (add transparent/claimable output) | Yes | No |
| Activate peg/bridge (`BRIDGE_ENABLED`) | **Yes** (supply-reducing fork) | No (federated/custodial) | Partially (machinery exists) |
| Custodial relayer (`escrow-swap`, shipped) | No | **No** (relayer holds funds) | **Yes, today** |

\* "Trustless" for the adaptor path means no custodian, but with a liveness assumption and a
refund asymmetry, not the clean symmetry of a BTC↔BTC HTLC.

**`needsConsensusChange = true`** — the only *clean, symmetric, trustless* swap requires a ZKAS
consensus change (a scriptable/claimable shielded output, which also means touching the pinned
circuit — a hard fork and a loss of the byte-identical-to-Zcash property). The adaptor path is
the lone route that avoids a ZKAS fork, and it is hard, partial, and unbuilt.

---

## 8. Recommendation

1. **Do not attempt a trustless ZKAS↔KAS HTLC.** It is structurally impossible on the shielded
   side; any claim otherwise would be the kind of self-consistent-with-the-bug reasoning this
   project has been burned by before.
2. **Keep the shipped custodial relayer** (`services/escrow-swap`) as the production swap path,
   with its existing money-safety invariants (idempotent write-before-send ledger, reorg-safe
   depth, daily caps, fail-closed signer registry, mainnet legal-review gate). Label it
   honestly in-product as *custodial / relayer-settled*, not "trustless" or "atomic".
3. **If trust-minimization is a real requirement**, scope the **cross-curve adaptor swap** (§5)
   as an explicit multi-month R&D project with an external cryptographic audit of GAP #1 and
   GAP #2 — and set expectations that even then the refund is asymmetric (liveness + punishment),
   not a clean symmetric HTLC.
4. **Watch the two latent consensus hooks** (`BRIDGE_ENABLED` peg, consensus burn in
   `TRUSTLESS-BURN.md:§6`): if ZKAS ever ships a transparent/claimable output or a light-client
   peg, revisit — a transparent-pool submarine swap becomes possible at that point.

---

### Sources read

- `blockle-app/lib/multichain/chains/kaspa.dart`, `zkas.dart`, `zkas_ffi.dart`
- `services/escrow-swap/AGENTS.md` (+ `src/escrow.ts`, `src/chainops.ts`)
- `rusty/crypto/txscript/src/opcodes/mod.rs`, `script_class.rs`, `standard.rs`,
  `examples/kip-10.rs`
- `rusty/shielded-core/Cargo.toml`, `src/verify.rs`, `src/turnstile.rs`, `src/wallet.rs`
- `rusty/README.md`, `rusty/docs/TRUSTLESS-BURN.md`
