# Blockle (BLOCK) — integration dossier

The single document to hand an exchange, wallet or explorer that asks "what is
this chain and what will it cost us to support it". Every figure here is drawn
from `chain/SPEC.md` and the node's own RPC surface, not from marketing copy.

**Contact for all listing and integration correspondence: alex@blockle.org**

---

## 1. Identity

| | |
| --- | --- |
| Name | Blockle |
| Ticker | `BLOCK` |
| Website | https://blockle.org |
| Source | https://github.com/Blocklechain/blockle (public, Rust) |
| Consensus spec | `chain/SPEC.md` in that repo |
| Chain type | Independent layer 1. Not a token, not an EVM chain, no parent chain |

### Ticker collision — read this first

`BLOCK` is **already registered** to Blocknet as SLIP-0044 coin type **328**.
Blocknet appears dormant (CoinGecko reported its markets stopped trading), but
the registration stands and registries do not reassign symbols. Any venue
listing Blockle as `BLOCK` should expect a namespace clash with that entry, and
may prefer a disambiguated display symbol. We will accommodate whatever symbol
a venue needs; the chain does not encode its own ticker.

## 2. Consensus parameters

| | |
| --- | --- |
| Proof of work | Equihash `(n,k) = (200,9)`, Zcash wire construction, 1344-byte solutions |
| Block hash | `SHA256(SHA256(header))`, compared little-endian |
| Block header | 140 bytes + compactsize-prefixed solution |
| Target spacing | 600 seconds |
| Difficulty | LWMA over the last 17 blocks, retargeted **every** block, solvetimes clamped to `[1, 3600]` |
| Fork choice | Greatest cumulative `2^256 / (target + 1)` |
| Mainnet genesis | `069209f0e9e7cb0188975b2bfa0dfa1f7b0a76c0c3ac1da6e091afd263954b4e` — any other block 0 is invalid |
| Testnet genesis | `08af871c08de67f7058e1cc278e5a85c4b103dadaa612d99d504397e31dda923` |

Blockle is also a **merge-mining parent** for a multi-algo aux-PoW scheme
(`getauxblock` / `submitauxblock`). That is irrelevant to a listing: deposits,
withdrawals and balances behave as on any single chain.

## 3. Supply and units

| | |
| --- | --- |
| Decimals | **8** (1 BLOCK = 10^8 base units) |
| Block 0 | 210,000 BLOCK premine |
| Block subsidy | `50 BLOCK >> (height / 210_000)`, zero after 64 halvings |
| Halving interval | 210,000 blocks (~4 years at 600s) |
| Terminal supply | 21,210,000 BLOCK (21,000,000 mined + 210,000 premine) |
| Coinbase maturity | 100 blocks (block 0 exempt) |

## 4. Cryptography — the part that decides your integration cost

**Blockle signs transactions with ML-DSA-44 (FIPS 204), a post-quantum lattice
scheme. It does not use secp256k1, and it is not BIP-32 / BIP-44.**

| | |
| --- | --- |
| Signature | ML-DSA-44 (FIPS 204), domain-separation context `"BlklTxV1"` |
| Address | `blake2b_256("BlklAddr", mldsa_pubkey)` — a bare 32-byte hash |
| Hashing | Blake2b-256 with 16-byte personalization (`"BlklHash"` for txids) |
| HD derivation | One seed, many addresses: `ξ = blake2b_256(seed ‖ le32(index))`, then FIPS 204 keygen from ξ |

### Why there is no BIP-44 path, and what that means for you

BIP-32 depends on an elliptic-curve identity — `pubkey(a + b) == pubkey(a) +
pubkey(b)` — which is what lets a watch-only wallet derive receive addresses
from a public key alone. **Lattice keys have no such structure.** There is no
public-derivation analogue for ML-DSA, so every index is effectively hardened
and *deriving an address requires the seed*. Inventing a substitute would mean
inventing cryptography, so Blockle does not pretend to one.

Practical consequences, stated plainly:

- **There is no xpub.** A service cannot be given watch-only derivation. It
  either holds the seed, or it is handed addresses by something that does.
- **No config-only integration exists.** Blockbook, NBitcoin.Altcoins, Komodo's
  coins registry, Electrum forks and Trust Wallet's asset lists all assume
  secp256k1 + BIP-32. A coin definition file cannot express Blockle.
- **SLIP-0044 registration is not currently available to us.** That SLIP
  requires a BIP-0044 wallet implementation to exist; ours cannot be one.
- Supporting Blockle therefore means linking an ML-DSA-44 implementation and a
  32-byte address type. FIPS 204 is standardised and there are audited
  libraries; it is a bounded piece of work, not a research project — but it is
  code, not configuration, and we would rather you heard that from us than
  discover it in review.

We maintain four first-party wallets (Qt desktop, Flutter mobile, browser
extension, web PWA) and are glad to supply reference implementations, test
vectors (`test-vectors/`, golden-vector pinned) and engineering time.

## 5. Node RPC surface

JSON over HTTP. Available today:

**Chain reads** — `getblockchaininfo`, `getbestblockhash`, `getblockcount`,
`getblockhash`, `getblock`, `getblockheader`, `getrawtransaction`,
`getrawmempool`, `getdifficulty`, `getsyncstatus`
**Network** — `getnetworkinfo`, `getconnectioncount`, `ping`
**Addresses** — `getnewaddress`, `validateaddress`
**Broadcast** — `submitrawtransaction`
**Mining** — `getblocktemplate`, `submitblock`, `getmininginfo`,
`getauxblock`, `submitauxblock`, `getauxchaininfo`, `getlanedifficulties`

### Known gaps for a CEX integration

An exchange integration script written against Bitcoin Core will **not** run
unmodified. Missing, and on our roadmap:

| Expected | Status |
| --- | --- |
| `getbalance` | **absent** |
| `sendtoaddress` | **absent** |
| `listtransactions` | **absent** |
| `gettransaction` | **absent** |
| `listunspent` | **absent** |
| `getreceivedbyaddress` | **absent** |
| `importaddress` | **absent** |
| `sendrawtransaction` | present but named **`submitrawtransaction`** |

Until those land, a venue must index deposits from `getblock` itself and
construct, sign and broadcast withdrawals via `submitrawtransaction`. We treat
closing this gap as our obligation, not the venue's. Ask us for current status.

## 6. What we are asking for, and what we are not

We are asking to be **considered** for listing or wallet support, and we are
asking for an honest quote. We are not claiming to meet a bar we do not meet.
Specifically we are not claiming established market liquidity, and we will not
represent one to you.

We will provide, on request: node binaries and build instructions, a public
explorer endpoint, test vectors, testnet coins, a technical contact for your
engineers, and reference signing code in Rust, Dart and TypeScript.

**alex@blockle.org**
