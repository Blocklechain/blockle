# Merge-mining BLOCK with a Kaspa parent

For pool and bridge operators. Activates at BLOCK height **111,111**; before that
height a Kaspa-parented block is rejected.

A Kaspa ASIC cannot mine BLOCK's existing `kheavyhash` lane. That lane reseeds
its 64×64 matrix from the pre-hash on **every nonce**; Kaspa derives the matrix
once per job from `pre_pow_hash` and the per-job matrix is wired into silicon.
The difference is the hash function, not the serialization, so no stratum proxy
can bridge it. `parent_algo "kaspa"` is a separate lane that verifies Kaspa's own
rules instead.

## The commitment

Put this in the Kaspa coinbase payload, via `getBlockTemplate`'s `extraData`:

```
BLK1<64 lowercase hex characters>
```

68 bytes. The hex is the **BLOCK block header hash** — the block you want this
Kaspa proof to carry — in the same byte order `getblock` reports it.

Three rules:

- **Position is free.** Scanned anywhere in the payload, so it coexists with
  other chains' commitments. `2.1.0/ZKM1<64 hex>BLK1<64 hex>` is fine, and so is
  the reverse order.
- **Exactly once.** A second `BLK1` is a rejection, not "first wins" — two
  commitments could name two different BLOCK headers and let a prover claim
  whichever won.
- **Either hex case** is accepted. Lower-case is emitted.

### Why it is hex and not the Namecoin blob

`extraData` is declared `string` in `rpc.proto`, so it is a protobuf3 string and
must be valid UTF-8. The classic `fabe6d6d` + 32-byte root + size + nonce is raw
binary and cannot pass through that field.

And the budget forbids the hex-encoded version too. Kaspa's
`max_coinbase_payload_len` is **204**, less 19 bytes of coinbase header (blue
score 8, subsidy 8, script version 2, script length 1), less ~34 for the payout
script, less kaspad's own version prefix — about 145 bytes of extra data. A miner
already merge-mining Zkas has spent 68 of those on `ZKM1` + 64 hex. The classic
commitment as hex needs 88 characters and does not fit; 68 does.

The cost of that budget is real and worth stating plainly: **one Kaspa block
commits to exactly one BLOCK block.** There is no aux merkle tree, because 32
bytes cannot carry a root plus a tree size plus a nonce. Accordingly
`chain_branch` must be empty and `chain_index` must be `0` — a non-empty value
is rejected rather than ignored, so a tree path cannot be attached and silently
dropped.

## Alongside ZKas: three chains from one Kaspa job

ZKas accepts a Kaspa block as its proof of work too, under its own tag. A pool
that wants KAS + ZKAS + BLOCK from every hash puts both commitments in the one
coinbase and offers each solved header to all three chains:

```
<kaspad version>/ZKM1<64 lowercase hex>BLK1<64 lowercase hex>
```

`blockle-triopool` does this whenever a miner names all three addresses and
both a Kaspa and a ZKas node are configured. The ZKas side, for anyone building
their own (rules from the ZKas node source, post security fork):

- Fetch the ZKas template with **empty** extra data. A ZKas coinbase may not
  itself carry `ZKM1`/`ZKMM`.
- `ZKM1` is followed by lower-case hex of
  `blake2b-256[key "BlockHash"]("zkas_aux_bind1" ‖ zkas_genesis ‖ H)`, where `H`
  is the ZKas header hash with the **nonce zeroed and the timestamp kept**.
  Exactly one `ZKM1`, and no legacy `ZKMM`.
- When the Kaspa header's kHeavyHash meets the ZKas target, set the ZKas block's
  nonce to the first 8 bytes (LE) of the **Kaspa header hash**, and submit it to
  ZKas `submitBlock` with `header.auxPow` = hex of borsh
  `AuxPow { parent_header, parent_coinbase, coinbase_merkle_branch }`.

The 136 bytes of commitments leave single-digit bytes of the 204-byte payload
spare, so the pool re-checks both tags in every template it receives rather than
assuming they fit.

## Getting work, and the byte order of its hash

```json
{"id": 1, "method": "createauxblock", "params": ["block1…", "kaspa"]}
```

returns `hash`, `bits`, `target`, `height`, `previousblockhash` and `payouts`.

**`hash` is in display order — byte-reversed — and the commitment is not.** The
64 hex characters after `BLK1` are the header hash in its *internal* byte
order, so reverse the bytes of `hash` before committing them:

```
createauxblock  "hash": "5a79…5477"          (as displayed)
commitment      BLK1 + hex(reverse(bytes))  = BLK17754…795a
submitauxblock  ["5a79…5477", {…}]           (the string as returned)
```

Commit the string as it came and every proof is refused with `kaspa coinbase
commits a different block header`, while KAS and ZKAS go on mining normally.
`submitauxblock`'s first argument is a lookup key for the pending work, so it
stays exactly as `createauxblock` returned it.

### Splitting the reward

The first parameter is either one address or a list of
`[address, basis_points]` pairs that sum to exactly 10000:

```json
{"id": 1, "method": "createauxblock",
 "params": [[["block1…miner", 9900], ["block1…operator", 100]], "kaspa"]}
```

Each recipient gets its own output in the same coinbase — nothing is custodial
and nothing is paid out later. Integer rounding dust goes to the **last**
recipient. Up to 8 recipients, each above zero, no address twice; anything else
is an error.

The reply's `payouts` echoes what the coinbase will pay. **Check it.** A node
from before split payouts ignores a list in that position, pays its own wallet
instead, and returns no `payouts` field — so a missing or different echo means
the work is not paying who you asked.

`blockle-triopool --block-fee <percent>` does this for you: with `--block-fee 1`
a miner who names a `block:` address gets 99% and `--block-payout` gets 1%. It
refuses to build work if the node does not confirm the split.

## Submitting

Use `submitauxblock`'s **JSON object form**. The Namecoin hex blob cannot carry a
Kaspa parent — it holds exactly one 80-byte header and a legacy Bitcoin coinbase,
and a Kaspa header is neither. Both blob paths refuse a Kaspa parent and say so.

```json
["<block hash from createauxblock>", {
  "parent_algo": "kaspa",
  "parent_header": [ /* canonical Kaspa header bytes, see below */ ],
  "parent_coinbase": [ /* canonical Kaspa coinbase bytes, see below */ ],
  "coinbase_branch": [ /* blake2b "MerkleBranchHash" siblings, coinbase is leaf 0 */ ],
  "chain_branch": [],
  "chain_index": 0
}]
```

The byte fields are JSON arrays of numbers (`[1, 255, …]`), each
`coinbase_branch` entry an array of 32. Hex strings are accepted for the same
fields from this release on; send arrays if the node may be older, since older
nodes answer hex with `bad auxpow: invalid type: string`.

### The merkle proof

`coinbase_branch` proves the coinbase is transaction 0 of the Kaspa block, up to
`hash_merkle_root`. Kaspa's tree, not Bitcoin's: internal nodes are blake2b-256
**keyed** `"MerkleBranchHash"` over `left || right`.

One detail that will cost a day if guessed: the leaves are Kaspa's
**TransactionHash**, which commits signature scripts *and* the mass field — not
TransactionID, which is what block explorers display. Proving with the id does
not verify.

The coinbase is leaf 0, so folding is always-left; the verifier enforces that
rather than taking an index, so a proof cannot substitute another transaction of
the block.

### Transaction era

The coinbase is parsed in the **post-Toccata** format: transaction version 1,
`storage_mass` (consensus requires 0 for a coinbase), input `computeBudget`, and
output `covenant`. The verifier is pinned to the rule current on Kaspa mainnet
and validated against real post-Toccata coinbase-only blocks.

It does **not** try to detect which side of Crescendo or Toccata a parent comes
from, deliberately. The leaf is computed under one rule and must fold to the root
the header already published, so a rule we have not implemented simply fails to
verify. The lane fails closed on a future Kaspa change rather than guessing.

## Canonical header and coinbase encodings

Both are strict: exactly one byte string per object, trailing bytes rejected,
re-encoding reproduces the input. All integers little-endian.

**Header** (mainnet runs 56 parent levels, so ~2,155 bytes):

```
version          u16
level_count      u8        (1..=255)
  per level:     u8 count, then count × 32-byte hashes
hash_merkle_root          32
accepted_id_merkle_root   32
utxo_commitment           32
timestamp        u64
bits             u32
nonce            u64
daa_score        u64
blue_score       u64
blue_work_len    u8,  then that many bytes — minimal big-endian, no leading zero
pruning_point             32
```

**Coinbase** (no input list; a Kaspa coinbase has none):

```
version          u16
output_count     u8        (1..=255)
  per output:    amount u64, script_pubkey_version u16,
                 script_len u8 + script bytes,
                 covenant_flag u8 (0 or 1; 1 only valid for version ≥ 1)
                   if 1: authorizing_input u16, covenant_id 32
lock_time        u64
subnetwork_id             20
gas              u64
payload_len      u16, then payload bytes
mass             u64       (must be 0)
```

## Difficulty

The Kaspa lane shares the `kheavyhash` lane rather than adding an eleventh one.
It is the same hardware, so the measured energy coefficient (52,630 ≈ 1.7e-10
J/H) already applies, and the lane count stays at ten — adding a lane would
multiply `target_spacing` for *every* lane and retarget the whole chain the
moment nodes upgraded.

Your proof's PoW must meet BLOCK's lane difficulty, which is independent of
Kaspa's. A share that wins a Kaspa block will usually also clear BLOCK's target,
but not always, and vice versa.

## Testing before 111,111

The lane is active from genesis on **regtest**, so a full submit path can be
exercised without waiting. Dry `submitauxblock` calls against mainnet before the
activation height return `kaspa parent lane is not active at this height`, which
confirms wiring without risking a block.
