# Security policy

Blockle is a live proof-of-work chain carrying real value. A consensus bug here
can split the network or mint coins. Please read this before you file anything.

## Do not open a public issue for a vulnerability

Report it privately to **alex@blockle.org**. If you want to encrypt, say so in
a first message with no details and we will send you a key.

Please include: what you found, how to reproduce it, which version or commit
(`blockle-chain --version`), and what you think the impact is. A proof of
concept against **regtest or testnet** is ideal. Please do not test against
mainnet — see below.

We will acknowledge within 72 hours, tell you our assessment and a fix
timeline, and credit you when the fix ships unless you would rather we didn't.

## What we consider in scope

- **Consensus** — chain splits, invalid blocks accepted, valid blocks rejected,
  difficulty or emission deviating from `chain/SPEC.md`, aux-PoW lane confusion
- **Money** — inflation, double spends, spending another party's outputs,
  shielded value created or nullifiers reused
- **Cryptography** — ML-DSA-44 signature forgery or malleability, address
  collisions, sighash ambiguity, weaknesses in the Rescue-Prime note commitments
  or the shielded proof system
- **Node** — remote crashes, memory exhaustion, eclipse and partition attacks,
  RPC authentication bypass
- **Wallets** — key or seed disclosure, transactions signed that the user did
  not approve, address substitution in the UI

## Out of scope

- Missing wallet RPCs (`getbalance`, `sendtoaddress`, …). Known and tracked in
  `docs/LISTING.md`; these are absent, not broken.
- Anything requiring the attacker to already hold the user's seed. Blockle's
  HD derivation is seed-only by construction — ML-DSA has no public-derivation
  analogue, so there is no watch-only mode to escalate from. See
  `chain/crates/core/src/keys.rs`.
- Mining centralisation, 51% attacks, or economic arguments about emission.
  Real concerns, but design discussion rather than vulnerabilities.
- Reports from automated scanners with no demonstrated impact.

## Please do not

Test against mainnet, run denial-of-service against public nodes or pools, or
touch other people's funds. We would rather give you testnet coins — ask.

## Supported versions

Only the latest release. Blockle has had consensus-affecting fixes
(`v1.1.5`, `v1.1.8`); older nodes may follow the wrong chain.
