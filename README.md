# Blockle

> **A post-quantum proof-of-work layer 1.** Transactions are signed with
> **ML-DSA-44 (FIPS 204)** — the NIST-standardised lattice signature — not
> secp256k1. Shielded transfers are STARK-proved. Blocks arrive from ten
> independent proof-of-work lanes, so an S19 already mining Bitcoin mines
> BLOCK with the same shares.
>
> Mainnet is live. [blockle.org](https://blockle.org) runs the pools and the explorer.

[![license](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-blue)](./COPYRIGHT.md)

## Why this is unusual

Every production chain today signs with elliptic curves, which Shor's
algorithm breaks. Blockle signs with a lattice scheme instead, and that choice
propagates further than it first appears:

**There is no BIP-32, no xpub, and no watch-only derivation — and there cannot
be.** BIP-32 rests on an elliptic-curve identity, `pubkey(a + b) == pubkey(a) +
pubkey(b)`, which is exactly what lets a watch-only wallet derive receive
addresses from a public key alone. Lattice keys are not points on a group.
There is no public-derivation analogue, so Blockle derives the FIPS 204 keygen
seed instead and every index is hardened by construction. Deriving an address
requires the seed.

We did not work around this, because the workarounds are all cryptography that
does not exist. The reasoning is written out in
[`chain/crates/core/src/keys.rs`](./chain/crates/core/src/keys.rs), and the
consequences for anyone integrating Blockle are in
[`docs/LISTING.md`](./docs/LISTING.md).

## The chain (`chain/`, binary `blockle-chain`)

Bitcoin tokenomics — 50 BLOCK/block, halving every 210,000 blocks, 600-second
spacing, 210,000 BLOCK genesis premine, 21,210,000 terminal supply, 8 decimals.
Genesis is fixed and pinned:
`069209f0e9e7cb0188975b2bfa0dfa1f7b0a76c0c3ac1da6e091afd263954b4e`.

- **Post-quantum throughout** — ML-DSA-44 signatures, ML-KEM-768 encrypted note
  delivery. Addresses are `blake2b_256("BlklAddr", mldsa_pubkey)`, a bare
  32-byte hash.
- **Privacy** — a STARK shielded pool over [Winterfell](https://github.com/facebook/winterfell):
  shield/unshield, hidden-amount z→z transfers, out-of-band vouchers, incoming
  viewing keys, payment disclosures. Note commitments use Rescue-Prime.
- **Ten merged-mining lanes (AuxPoW)** — native Equihash (200,9) plus parent
  proofs under `sha256d`, `scrypt`, `x11`, `equihash`, `blake2b`, `blake2s`,
  `blake3`, `eaglesong` and `kheavyhash`. A bitcoin-family parent block whose
  coinbase commits to a BLOCK header (Namecoin-shaped `fabe6d6d`, chain id
  16972) *is* a BLOCK block. Each lane runs its own LWMA difficulty, so an S19
  never competes with an L7. Zcash parents verify bit-exactly — same Equihash
  personalisation, same header layout, sha256d block hash.
- **Blockle VM** — contracts with gas, an assembler, and the Blockle Script
  compiler (`blockle-chain contract …`).
- **Pools built into the node** — `--stratum` (solo: the coinbase pays the
  finder directly, the pool never holds funds) and `--stratum-pplns`
  (difficulty-weighted share window, on-chain settlement after coinbase
  maturity). Vardiff, full share validation, MiningPoolStats-compatible JSON.
- **Aux-work interface** — `--aux-http` serves `createauxblock` /
  `submitauxblock` / `getauxchaininfo`, so any parent pool can merge-mine BLOCK
  with ~30 lines of glue.

## Wallets

Four first-party wallets share one signer (`blockle-wasm`), so there is exactly
one ML-DSA implementation to be wrong about:

- **Qt desktop** (`blockle-qt`) — embeds a full node and syncs peer-to-peer
- **Flutter mobile**, **browser extension**, **web PWA**

Downloads: [blockle.org/wallet](https://blockle.org/wallet), built by public CI.

## AutoPool (`src/`, binaries `blockle` + `blockle-biz`)

A universal deployment system for PoW mining pools: point it at a chain, get a
pool. Three-layer chain interrogation (RPC dialect census → template
introspection with field mapping → algorithm fingerprinting), a stratum v1
engine with vardiff and solo/PPLNS/PROP/PPS ledgers, wallet auto-provisioning,
and pruned-parent-node config generation so the majors coexist on one box.

## SDK and MCP server

```sh
cd blockle-wasm && wasm-pack build --target nodejs --out-dir pkg-node
cd ../sdk && npm install && npm run build && npm test   # @blockle/agent-sdk
cd ../mcp && npm install && npm run build               # @blockle/mcp — MCP tools over stdio or HTTP
```

Signing is byte-identical to consensus. Never hand-roll ML-DSA or transaction
encoding — the SDK wraps the wasm signer. See [`AGENTS.md`](./AGENTS.md).

## Try it

```sh
cd chain && cargo build --release
./target/release/blockle-chain --network regtest --datadir /tmp/b init
./target/release/blockle-chain --network regtest --datadir /tmp/b \
    start --stratum 127.0.0.1:3333 --stratum-pplns 127.0.0.1:3334 --aux-http 127.0.0.1:8445
```

## Honest status

**Live.** Mainnet is past block 115,000 and taking real ASIC work — recent
blocks have landed on the `sha256d` lane at ~4.7×10¹⁴ difficulty and on
`scrypt`, which is parent-mainnet-scale, not testbench-scale. Statistics on
blockle.org are live or absent, never simulated.

Known limits, stated plainly:

- **Not every lane is proven.** `kHeavyHash` and the Blake lanes follow our
  80-byte-parent definition pending native-structure adapters.
  Structurally-alien majors — Kaspa, Nervos, Alephium — have their algorithms
  registered but per-chain proof adapters are roadmap. The headline claim is
  ten lanes, not ten proven chains.
- **The published packages lag the source.** crates.io carries all six chain
  crates plus `blockle` at **1.0.0**, several releases behind; the manifests
  here are verified publish-ready at 1.1.8. Nothing is on PyPI or npm yet, so
  the SDK, the MCP server and the Qt wallet are build-from-source or
  [releases](https://github.com/Blocklechain/blockle/releases) only.
- **The node lacks the Bitcoin wallet RPCs** (`getbalance`, `sendtoaddress`,
  `listtransactions`, …), so a stock exchange integration script will not run
  unmodified. Tracked in [`docs/LISTING.md`](./docs/LISTING.md).
- Consensus-affecting fixes have shipped as recently as `v1.1.8`. Run the
  latest release; older nodes may follow the wrong chain.

## Contributing

Consensus changes are hard forks, and the golden-vector tests exist to tell you
so. Read [`CONTRIBUTING.md`](./CONTRIBUTING.md) first — particularly the part
about reverting your fix to confirm the test actually fails.

Security bugs go privately to alex@blockle.org, never to the issue tracker.
See [`SECURITY.md`](./SECURITY.md).

## License

Dual-licensed under [Apache-2.0](./LICENSE-APACHE) or [MIT](./LICENSE-MIT), at
your option. `blockle-protect/packages/{core,assistant,anchor}/` is proprietary
and excluded — see [`COPYRIGHT.md`](./COPYRIGHT.md).
