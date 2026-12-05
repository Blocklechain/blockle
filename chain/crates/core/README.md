# blockle-core

Blocks, transactions, keys and addresses. Addresses are `blake2b_256("BlklAddr", mldsa_pubkey)` — a bare 32-byte hash, not a curve point.

Part of **[Blockle](https://github.com/Blocklechain/blockle)** — a post-quantum
proof-of-work layer 1. Transactions are signed with **ML-DSA-44 (FIPS 204)**,
not secp256k1.

> **There is no BIP-32 derivation here, and that is deliberate.** BIP-32 relies
> on `pubkey(a + b) == pubkey(a) + pubkey(b)`, an elliptic-curve identity.
> Lattice keys are not points on a group, so there is no public-derivation
> analogue and no watch-only mode. Deriving an address requires the seed.

Consensus-critical encodings are specified in [`chain/SPEC.md`](https://github.com/Blocklechain/blockle/blob/main/chain/SPEC.md)
and pinned by golden-vector tests. Changing any of them is a hard fork.

## License

Dual-licensed under [Apache-2.0](https://github.com/Blocklechain/blockle/blob/main/LICENSE-APACHE)
or [MIT](https://github.com/Blocklechain/blockle/blob/main/LICENSE-MIT), at your option.
