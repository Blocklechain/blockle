# Licensing and scope

> Named `COPYRIGHT.md`, not `LICENSE`, on purpose: GitHub's licence detector
> reads the root `LICENSE` file and could not match this explainer to an SPDX
> identifier, so the repository reported `NOASSERTION` — i.e. it still looked
> unlicensed to tooling. The two files it *can* match now stand alone.

Blockle is dual-licensed under **Apache License 2.0** ([LICENSE-APACHE]) or the
**MIT license** ([LICENSE-MIT]), at your option. This is the Rust ecosystem
convention and matches the `license = "MIT OR Apache-2.0"` already declared by
the published crates.

Unless you state otherwise, any contribution you intentionally submit for
inclusion in this repository is licensed the same way, with no additional terms.

[LICENSE-APACHE]: ./LICENSE-APACHE
[LICENSE-MIT]: ./LICENSE-MIT

## Scope — what this does NOT cover

This grant covers the Blockle chain, node, wallets, miner, pool system, SDK and
supporting tooling in this repository.

It does **not** cover the following, which are proprietary, all rights
reserved, and published here for inspection only — not for use, modification or
redistribution:

- **`blockle-protect/packages/core/`**
- **`blockle-protect/packages/assistant/`**
- **`blockle-protect/packages/anchor/`**

Those packages are part of Blockle Protect, a commercial product, and declare
`"license": "UNLICENSED"` in their own manifests. That declaration governs them
and takes precedence over this file. Being readable in a public repository is
not a licence to use them.

Questions about commercial licensing: alex@blockle.org
