# Contributing to Blockle

Blockle is a post-quantum proof-of-work L1: ML-DSA-44 signatures (FIPS 204),
Equihash PoW, shielded transactions over Rescue-Prime commitments. Patches
welcome. Two rules matter more than the rest, and both come from mistakes we
have actually made.

## 1. Consensus changes are hard forks. Treat them that way.

`chain/SPEC.md` specifies every consensus-critical encoding and rule. The
golden-vector tests pin them:

- `chain/crates/core/tests/golden.rs`
- `chain/crates/chain/tests/genesis_pinned.rs`

**If your change makes a golden-vector test fail, that is the test doing its
job.** It means you changed the wire format or a consensus rule, and every node
on the network now disagrees with you. Do not update the vector to match your
code. Either revise the change, or say explicitly in the PR that you are
proposing a hard fork and argue for the activation height.

## 2. Verify against reality, not against your own assumption

Our most expensive bugs all passed a test that was self-consistent with the
bug — a performance bound that still passed after the fix was reverted,
checkpoints that validated the wrong chain, a key-export check that read a
404 as "refused" and reported a false pass to the operator.

So: **revert your fix and confirm the test fails.** A test that passes both
with and without your change is testing nothing. Say in the PR that you did
this.

And run the release profile before you claim a pass — debug and release have
diverged on us:

```bash
cargo test --release --workspace
```

## Building

```bash
# chain, node, miner
cd chain && cargo build --release && cargo test --release --workspace

# TypeScript SDK (signing is byte-identical to consensus via the wasm signer)
cd blockle-wasm && wasm-pack build --target nodejs --out-dir pkg-node
cd ../sdk && npm install && npm run build && npm test

# MCP server — exposes the SDK as MCP tools
cd mcp && npm install && npm run build
```

Never hand-roll ML-DSA or transaction encoding. The SDK wraps the wasm signer
precisely so there is one implementation to be wrong.

## Working on the cryptography

Use audited implementations. Do not invent primitives, and do not "optimise"
a constant-time path without saying so in the PR — ML-DSA has sharp edges and
a timing leak is a key disclosure.

If you are tempted to add BIP-32-style public derivation: it is impossible
here, and `chain/crates/core/src/keys.rs` explains why. Lattice keys are not
points on a group.

## Pull requests

- One concern per PR. A consensus fix and a refactor in one diff cannot be
  reviewed.
- Say what you verified and how, including the revert check above.
- `cargo fmt` and `cargo clippy` clean.
- Units are **base units** (1 BLOCK = 10^8). Convert only at display edges.
- Commit messages say what changed and why, not just where.

## Security bugs

Do not open a public issue. See [SECURITY.md](./SECURITY.md) — report to
alex@blockle.org.

## Licensing

Contributions are dual-licensed MIT OR Apache-2.0 (see [COPYRIGHT.md](./COPYRIGHT.md)).
`blockle-protect/packages/{core,assistant,anchor}/` is proprietary and not open
for contribution.
