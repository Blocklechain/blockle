//! Unconfirmed-transaction views: what the UTXO set looks like once the
//! mempool is taken into account.
//!
//! # Why this exists
//!
//! A wallet could only make ONE payment per block. Not by design and not by
//! any consensus rule — the second send simply failed, and three separate
//! places were each independently responsible:
//!
//! 1. **Funding** drew inputs from confirmed UTXOs only. After the first
//!    send, the wallet's coins are spent by a pending transaction and the
//!    change it creates exists nowhere but the mempool, so the second send
//!    saw no spendable coins and reported "insufficient funds" for money the
//!    player plainly had.
//!
//! 2. **Mempool admission** rejected any transaction spending an output
//!    another pending transaction had created — the comment in the node said
//!    so outright: "no unconfirmed chaining in the prototype mempool".
//!
//! 3. **The light-wallet UTXO endpoint** served confirmed outputs and did not
//!    subtract the ones the mempool had already spent, so a phone wallet
//!    would build a transaction double-spending its own pending input, and
//!    the node would reject it. Every route to a second payment was closed.
//!
//! # This is not a consensus change
//!
//! Worth being exact about, because it is the reason this can ship as a
//! point release and take effect the moment a node restarts.
//!
//! Chained spends were ALWAYS valid in a block. `build_template` validates
//! each candidate against a scratch view and applies its effects before
//! considering the next, and `Chain::connect_block` does the same when
//! validating — so a child spending its parent's output, with the parent
//! earlier in the block, has always been accepted by every node. Nothing
//! below changes which blocks are valid; it changes which valid
//! transactions a node is willing to HOLD and MINE.
//!
//! That makes it:
//!
//! * **Backwards compatible.** An upgraded node produces blocks an old node
//!   accepts, because such blocks were always acceptable. An old node simply
//!   declines to relay the chained child, and the upgraded node mines it.
//! * **Immediate.** No height gate, no activation, no coordination. The
//!   first upgraded miner includes both payments in its next block.
//! * **Safe to roll back.** Reverting leaves no invalid state behind; the
//!   chained children drop out of the mempool and the funds are still where
//!   their confirmed parents left them.

use std::collections::{HashMap, HashSet};

use blockle_core::{OutPoint, Transaction};

use crate::chain::{Chain, UtxoEntry, UtxoView};

/// How deep a chain of unconfirmed transactions a node will hold.
///
/// A cap rather than no cap, because an unbounded chain is an unbounded
/// amount of work on every admission and every prune, and the memory is an
/// attacker's to spend. Twenty-five is far beyond what a person sending
/// payments produces and far below what hurts.
pub const MAX_PENDING_CHAIN: usize = 25;

/// Every outpoint some pending transaction already spends.
///
/// A second transaction spending one of these is a genuine double-spend and
/// stays rejected — that check is the one piece of the old policy that was
/// doing real work, and it is kept exactly as strict.
pub fn pending_spends(mempool: &[Transaction]) -> HashSet<OutPoint> {
    mempool
        .iter()
        .flat_map(|t| t.inputs.iter().map(|i| i.prev))
        .collect()
}

/// Mempool transaction indices ordered so every parent precedes its children.
///
/// Needed in three places, all for the same reason: a child validated before
/// its parent has been applied looks invalid. The mempool is usually already
/// in order, because the parent was submitted first — but "usually" fails on
/// reload from disk, on gossip arriving out of order, and after a reorg, and
/// the symptom is the child being silently dropped rather than anything that
/// looks like an error.
///
/// Transactions whose parents are not in the mempool at all (the normal case
/// — they spend confirmed outputs) keep their relative order, so this is a
/// stable sort and an already-ordered mempool comes back unchanged.
pub fn topo_order(mempool: &[Transaction]) -> Vec<usize> {
    // txid -> index, so an input can be resolved to the pending tx creating it.
    let mut by_txid: HashMap<[u8; 32], usize> = HashMap::new();
    for (i, tx) in mempool.iter().enumerate() {
        by_txid.insert(tx.txid(), i);
    }

    let mut done = vec![false; mempool.len()];
    let mut out = Vec::with_capacity(mempool.len());
    // Repeated passes rather than recursion: the depth is bounded by
    // MAX_PENDING_CHAIN in practice but the mempool on disk is untrusted
    // input, and a cycle — impossible with real txids, but cheap to be
    // immune to — must not blow the stack.
    loop {
        let mut progressed = false;
        for i in 0..mempool.len() {
            if done[i] {
                continue;
            }
            let ready = mempool[i].inputs.iter().all(|inp| {
                match by_txid.get(&inp.prev.txid) {
                    // Parent is in the mempool: it has to go first.
                    Some(&p) => p == i || done[p],
                    // Parent is confirmed (or unknown); nothing to wait for.
                    None => true,
                }
            });
            if ready {
                done[i] = true;
                out.push(i);
                progressed = true;
            }
        }
        if !progressed {
            break;
        }
    }
    // Anything left is part of a cycle or depends on something unorderable.
    // Appended rather than dropped: this function orders, it does not filter,
    // and the caller's validation is what decides whether a tx is usable.
    for i in 0..mempool.len() {
        if !done[i] {
            out.push(i);
        }
    }
    out
}

/// The UTXO set as it will be once every pending transaction has confirmed:
/// the chain's confirmed set, minus what the mempool spends, plus what it
/// creates.
///
/// This is the view funding should select from and the view admission should
/// validate against. Outputs it adds carry the height the chain is at, so
/// maturity still works — they are never coinbase outputs, so maturity never
/// actually bites, but a view that lied about height would be a trap for the
/// next reader.
pub fn pending_view(chain: &Chain, mempool: &[Transaction]) -> HashMap<OutPoint, UtxoEntry> {
    let mut view = chain.utxos.clone();
    let height = chain.blocks.len() as u64;
    // In dependency order, so a child's inputs are present by the time it is
    // applied and its own outputs land in the view for anything after it.
    for i in topo_order(mempool) {
        let tx = &mempool[i];
        let txid = tx.txid();
        for inp in &tx.inputs {
            view.remove(&inp.prev);
        }
        for (vout, out) in tx.outputs.iter().enumerate() {
            view.insert(
                OutPoint { txid, vout: vout as u32 },
                UtxoEntry { output: out.clone(), height, coinbase: false },
            );
        }
    }
    view
}

/// Mature, unspent outputs paying `address`, including change still sitting
/// in the mempool — what a wallet may actually fund a payment from.
///
/// Returns `(outpoint, entry, confirmed)`. The flag is the caller's to
/// surface: a wallet showing a balance should distinguish settled funds from
/// its own pending change, even though both are spendable.
pub fn spendable_with_pending(
    chain: &Chain,
    mempool: &[Transaction],
    address: &[u8; 32],
) -> Vec<(OutPoint, UtxoEntry, bool)> {
    let view = pending_view(chain, mempool);
    let mut out: Vec<(OutPoint, UtxoEntry, bool)> = Vec::new();
    for (op, entry) in view {
        if &entry.output.recipient != address {
            continue;
        }
        // Confirmed means "the chain's own set still has it" — a pending
        // output is one the view added.
        let confirmed = chain.utxos.contains_key(&op);
        if confirmed && !chain.is_spendable_now(&entry) {
            // Immature coinbase. Pending outputs are never coinbase, so this
            // only ever excludes real rewards still inside their maturity
            // window.
            continue;
        }
        out.push((op, entry, confirmed));
    }
    // Confirmed first, then by amount: spend settled money before pending
    // change, so a chain of unconfirmed transactions stays as short as it can
    // be and a reorg has less to invalidate.
    out.sort_by(|a, b| {
        b.2.cmp(&a.2)
            .then(b.1.output.amount.cmp(&a.1.output.amount))
            .then(a.0.txid.cmp(&b.0.txid))
            .then(a.0.vout.cmp(&b.0.vout))
    });
    out
}

/// How many pending ancestors `tx` would have. Used to enforce
/// [`MAX_PENDING_CHAIN`] at admission.
pub fn ancestor_count(mempool: &[Transaction], tx: &Transaction) -> usize {
    let mut by_txid: HashMap<[u8; 32], usize> = HashMap::new();
    for (i, t) in mempool.iter().enumerate() {
        by_txid.insert(t.txid(), i);
    }
    let mut seen: HashSet<usize> = HashSet::new();
    let mut stack: Vec<[u8; 32]> = tx.inputs.iter().map(|i| i.prev.txid).collect();
    while let Some(id) = stack.pop() {
        let Some(&i) = by_txid.get(&id) else { continue };
        if !seen.insert(i) {
            continue;
        }
        if seen.len() > MAX_PENDING_CHAIN {
            break;
        }
        for inp in &mempool[i].inputs {
            stack.push(inp.prev.txid);
        }
    }
    seen.len()
}

/// A non-cloning view of the UTXO set as it will be once the mempool confirms.
///
/// `pending_view` answers the same question by copying `chain.utxos` and
/// mutating the copy — fine when the caller needs to *iterate* every output
/// (e.g. listing a wallet's spendable coins), but wasteful on the hot path
/// that only needs to *look up* the inputs of one transaction. This overlay
/// borrows the confirmed set and records just the mempool's own spends
/// (`removed`) and creations (`added`), so admission and pruning validate
/// against it without copying the whole set per transaction.
///
/// Identical results to `pending_view` for `get`: an output the mempool
/// created wins, an output the mempool spent reads as absent, everything else
/// falls through to the confirmed set.
pub struct MempoolOverlay<'a> {
    base: &'a HashMap<OutPoint, UtxoEntry>,
    added: HashMap<OutPoint, UtxoEntry>,
    removed: HashSet<OutPoint>,
}

impl<'a> MempoolOverlay<'a> {
    pub fn new(base: &'a HashMap<OutPoint, UtxoEntry>) -> Self {
        Self { base, added: HashMap::new(), removed: HashSet::new() }
    }

    /// Fold one transaction's effect into the overlay: its inputs become spent
    /// and its outputs become spendable. Apply in dependency order so a child
    /// sees its parent's outputs.
    pub fn apply(&mut self, tx: &Transaction, height: u64) {
        let txid = tx.txid();
        for inp in &tx.inputs {
            self.added.remove(&inp.prev);
            self.removed.insert(inp.prev);
        }
        for (vout, out) in tx.outputs.iter().enumerate() {
            let op = OutPoint { txid, vout: vout as u32 };
            self.removed.remove(&op);
            self.added
                .insert(op, UtxoEntry { output: out.clone(), height, coinbase: false });
        }
    }

    /// An overlay holding every mempool transaction's effect, in dependency
    /// order — the view admission and pruning validate the next candidate
    /// against.
    pub fn of(chain: &'a Chain, mempool: &'a [Transaction]) -> MempoolOverlay<'a> {
        let height = chain.blocks.len() as u64;
        let mut ov = MempoolOverlay::new(&chain.utxos);
        for i in topo_order(mempool) {
            ov.apply(&mempool[i], height);
        }
        ov
    }
}

impl<'a> UtxoView for MempoolOverlay<'a> {
    fn get(&self, op: &OutPoint) -> Option<&UtxoEntry> {
        if let Some(e) = self.added.get(op) {
            return Some(e);
        }
        if self.removed.contains(op) {
            return None;
        }
        self.base.get(op)
    }
}

/// Total serialized bytes a mempool occupies — the quantity a byte cap bounds.
pub fn mempool_bytes(mempool: &[Transaction]) -> usize {
    mempool.iter().map(|t| t.serialized_size()).sum()
}

/// Fee rate (base units per byte) of every mempool transaction, by index.
///
/// Fee is `inputs - outputs` read from the pending view, so a chained child's
/// fee resolves against its parent's pending output. Used to rank transactions
/// for lowest-fee eviction and highest-fee-per-byte block selection.
pub fn fee_rates(chain: &Chain, mempool: &[Transaction]) -> Vec<f64> {
    // Value of every output the mempool creates, so a child's input resolves to
    // its parent's (still-unconfirmed) output. Looking inputs up in
    // `pending_view` would be wrong here: that view has already removed each
    // transaction's own inputs, so a tx would appear to spend nothing.
    let mut created: HashMap<OutPoint, u64> = HashMap::new();
    for tx in mempool {
        let txid = tx.txid();
        for (vout, o) in tx.outputs.iter().enumerate() {
            created.insert(OutPoint { txid, vout: vout as u32 }, o.amount);
        }
    }
    mempool
        .iter()
        .map(|tx| {
            let tin: u128 = tx
                .inputs
                .iter()
                .map(|i| {
                    chain
                        .utxos
                        .get(&i.prev)
                        .map(|e| e.output.amount)
                        .or_else(|| created.get(&i.prev).copied())
                        .unwrap_or(0) as u128
                })
                .sum();
            let tout: u128 = tx.outputs.iter().map(|o| o.amount as u128).sum();
            let fee = tin.saturating_sub(tout) as f64;
            fee / tx.serialized_size().max(1) as f64
        })
        .collect()
}

/// Indices of mempool "leaves" — transactions whose outputs no pending
/// transaction spends. Evicting a leaf can never orphan another entry, so
/// byte-cap eviction walks lowest-fee-rate leaves and keeps the set valid.
pub fn leaf_indices(mempool: &[Transaction]) -> HashSet<usize> {
    let mut by_txid: HashMap<[u8; 32], usize> = HashMap::new();
    for (i, t) in mempool.iter().enumerate() {
        by_txid.insert(t.txid(), i);
    }
    let mut has_child = vec![false; mempool.len()];
    for t in mempool {
        for inp in &t.inputs {
            if let Some(&p) = by_txid.get(&inp.prev.txid) {
                has_child[p] = true;
            }
        }
    }
    (0..mempool.len()).filter(|&i| !has_child[i]).collect()
}

#[cfg(test)]
mod overlay_tests {
    use super::*;
    use crate::chain::Chain;
    use crate::params::ChainParams;
    use blockle_core::{TxInput, TxOutput};

    fn op(txid: [u8; 32], vout: u32) -> OutPoint {
        OutPoint { txid, vout }
    }

    fn spend(prev: OutPoint, recipient: [u8; 32], amount: u64) -> Transaction {
        Transaction {
            version: 1,
            inputs: vec![TxInput { prev, pubkey: vec![], signature: vec![] }],
            outputs: vec![TxOutput { recipient, amount }],
            coinbase_data: vec![],
            shielded: None,
            contract: None,
        }
    }

    /// The overlay must answer `get` identically to the cloning `pending_view`
    /// for a chained mempool — that equivalence is the whole justification for
    /// validating against it instead of copying the UTXO set.
    #[test]
    fn overlay_matches_pending_view() {
        let mut chain = Chain::new(ChainParams::testnet());
        let addr = [9u8; 32];
        let funding = op([1u8; 32], 0);
        chain.utxos.insert(
            funding,
            UtxoEntry { output: TxOutput { recipient: addr, amount: 1000 }, height: 0, coinbase: false },
        );

        // parent spends the confirmed output; child spends the parent's change.
        let parent = spend(funding, addr, 900);
        let child = spend(op(parent.txid(), 0), addr, 800);
        let mempool = vec![parent.clone(), child.clone()];

        let view = pending_view(&chain, &mempool);
        let overlay = MempoolOverlay::of(&chain, &mempool);

        let points = [
            funding,                 // spent by parent -> absent in both
            op(parent.txid(), 0),    // spent by child  -> absent in both
            op(child.txid(), 0),     // created by child -> present in both
            op([7u8; 32], 0),        // unrelated        -> absent in both
        ];
        for p in points {
            assert_eq!(
                overlay.get(&p).map(|e| e.output.amount),
                UtxoView::get(&view, &p).map(|e| e.output.amount),
                "overlay and pending_view disagree on {p:?}"
            );
        }
        // The one spendable output is the child's 800 change.
        assert_eq!(overlay.get(&op(child.txid(), 0)).map(|e| e.output.amount), Some(800));
    }

    #[test]
    fn leaves_and_bytes() {
        let mut chain = Chain::new(ChainParams::testnet());
        let addr = [9u8; 32];
        let funding = op([1u8; 32], 0);
        chain.utxos.insert(
            funding,
            UtxoEntry { output: TxOutput { recipient: addr, amount: 1000 }, height: 0, coinbase: false },
        );
        let parent = spend(funding, addr, 900);
        let child = spend(op(parent.txid(), 0), addr, 800);
        let mempool = vec![parent.clone(), child.clone()];

        // Only the chain tip (child, index 1) is a leaf; evicting it orphans nothing.
        let leaves = leaf_indices(&mempool);
        assert!(leaves.contains(&1) && !leaves.contains(&0), "child is the only leaf");

        assert_eq!(
            mempool_bytes(&mempool),
            parent.serialized_size() + child.serialized_size()
        );

        // Fee rate is positive for the parent (1000 -> 900, fee 100) and
        // resolves for the child against the parent's pending output.
        let rates = fee_rates(&chain, &mempool);
        assert!(rates[0] > 0.0 && rates[1] > 0.0);
    }
}
