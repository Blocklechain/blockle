//! Node-side wallet helpers shared by the CLI (`main.rs`) and the wallet
//! JSON-RPC (`rpc.rs`), so both go through ONE audited funding/signing path.
//!
//! This module holds NO new cryptography and makes NO consensus decisions: it
//! loads the existing on-disk wallet (`walletfile::WalletFile`, scrypt +
//! ChaCha20-Poly1305), reuses the existing coin-selection
//! (`blockle_chain::spendable_with_pending`) and the existing ML-DSA signing
//! (`Keypair::sign`), and validates every transaction with the existing
//! `Chain::check_transaction` before it can leave this process.
//!
//! Security posture of the wallet RPC that calls into here:
//!   * It is OFF unless the operator passes `--wallet`.
//!   * `sendtoaddress` (the only method that moves funds) refuses to be served
//!     on a non-loopback address without HTTP basic auth — see
//!     [`is_loopback_bind`], enforced at node start.
//!   * Secret key material is loaded per call and dropped at the end of the
//!     call; it is never cached across requests and never logged.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Result};

use blockle_chain::Chain;
use blockle_core::keys::{decode_address, Address, Keypair};
use blockle_core::{format_amount, OutPoint, Transaction, TxInput, TxOutput};

use crate::storage;
use crate::walletfile::WalletFile;

/// What the wallet JSON-RPC needs to serve its methods: where the wallet lives.
/// Presence of this (via `--wallet`) is what enables the wallet methods at all.
#[derive(Clone)]
pub struct WalletCtx {
    pub datadir: PathBuf,
}

/// Public wallet material (no secrets): the primary address and whether the
/// on-disk key is passphrase-encrypted. Safe to read for the balance/listing
/// RPCs without ever touching the secret key.
pub struct WalletInfo {
    pub address: Address,
    pub address_str: String,
    pub encrypted: bool,
}

fn read_wallet(datadir: &Path) -> Result<WalletFile> {
    let path = storage::wallet_path(datadir);
    if !path.exists() {
        bail!("no wallet loaded (none found in {})", datadir.display());
    }
    Ok(serde_json::from_str(&std::fs::read_to_string(&path)?)?)
}

/// Load the wallet's public info (primary address + encrypted flag). No secret
/// material is read or decrypted.
pub fn load_wallet_info(datadir: &Path) -> Result<WalletInfo> {
    let wf = read_wallet(datadir)?;
    let address = decode_address(&wf.address).map_err(|e| anyhow!("{e}"))?;
    Ok(WalletInfo { address, address_str: wf.address, encrypted: wf.encrypted })
}

/// Load the spending keypair, decrypting with `passphrase` when the wallet is
/// encrypted. The returned key lives only as long as the caller holds it.
pub fn load_keypair(datadir: &Path, passphrase: Option<&str>) -> Result<Keypair> {
    let wf = read_wallet(datadir)?;
    let (secret, _) = wf.secrets(passphrase)?;
    Keypair::from_bytes(&secret, &hex::decode(&wf.public_hex)?)
        .map_err(|_| anyhow!("corrupt wallet key material"))
}

/// The passphrase for an encrypted wallet, read ONLY from the environment
/// (`BLOCKLE_WALLET_PASSPHRASE`). The RPC never accepts a passphrase over the
/// wire, so it is never logged or held in request state.
pub fn env_passphrase() -> Option<String> {
    std::env::var("BLOCKLE_WALLET_PASSPHRASE").ok().filter(|s| !s.is_empty())
}

/// Is `addr` (a `host:port` bind string) a loopback address?
///
/// Used to fail closed: the wallet RPC, which can spend, must not be reachable
/// off the local machine unless the operator has explicitly put HTTP basic auth
/// in front of it. Recognizes `127.0.0.0/8`, `::1`, and `localhost`.
pub fn is_loopback_bind(addr: &str) -> bool {
    use std::net::{IpAddr, SocketAddr};
    // Prefer the standard library's own loopback classification, which gets
    // 127.0.0.0/8 and ::1 right. Try the full socket addr, then a bare IP.
    if let Ok(sa) = addr.parse::<SocketAddr>() {
        return sa.ip().is_loopback();
    }
    if let Ok(ip) = addr.parse::<IpAddr>() {
        return ip.is_loopback();
    }
    // Otherwise it's a hostname form (`host:port` or bare host). Strip the port
    // and accept a loopback IP literal or `localhost`.
    let host = if let Some(rest) = addr.strip_prefix('[') {
        rest.split(']').next().unwrap_or(rest)
    } else {
        match addr.rsplit_once(':') {
            Some((h, _)) => h,
            None => addr,
        }
    };
    if let Ok(ip) = host.parse::<IpAddr>() {
        return ip.is_loopback();
    }
    host.eq_ignore_ascii_case("localhost")
}

/// Fund, sign, and sanity-check a transaction paying `outputs` plus `fee`
/// (and any contract value) from the wallet's spendable utxos.
///
/// Moved here from the CLI so the node wallet RPC and the CLI share one code
/// path. Unchanged logic: mempool-aware coin selection, a single ML-DSA
/// signature over the sighash reused across inputs (all inputs are this
/// wallet's key), and a `check_transaction` pass before returning.
pub fn build_funded_tx(
    kp: &Keypair,
    chain: &Chain,
    mempool: &[Transaction],
    outputs: Vec<TxOutput>,
    fee: u64,
    contract: Option<blockle_core::ContractAction>,
    shielded: Option<blockle_core::ShieldedBundle>,
) -> Result<Transaction> {
    let pay: u64 = outputs.iter().map(|o| o.amount).sum();
    let value = contract.as_ref().map(|a| a.value()).unwrap_or(0);
    let z_out: u64 = shielded
        .as_ref()
        .map(|b| b.outputs.iter().map(|o| o.value).sum())
        .unwrap_or(0);
    let needed = pay
        .checked_add(fee)
        .and_then(|v| v.checked_add(value))
        .and_then(|v| v.checked_add(z_out))
        .ok_or_else(|| anyhow!("amount overflow"))?;

    // SPEND OWN UNCONFIRMED CHANGE.
    //
    // This drew inputs from chain.spendable_utxos() — confirmed outputs only
    // — and then excluded anything a pending transaction already spent. After
    // one send that is everything: the coins are spent by the pending tx and
    // the change it creates exists only in the mempool, so a second send
    // reported "insufficient spendable funds" for money the wallet plainly
    // had. One payment per block, which is not a rule anyone wrote.
    //
    // The pending view includes mempool-created outputs and removes
    // mempool-spent ones, so chained sends fund correctly. Confirmed coins
    // are offered first (see spendable_with_pending), which keeps the
    // unconfirmed chain as short as it can be.

    // Cap inputs per tx so a many-coin payment can't build a transaction larger than a block
    // can hold (post-quantum signatures are ~13KB each). The cap scales with the block-size
    // ceiling in force at the next height, so the height-gated bump (2MB -> 10MB at 19000)
    // automatically allows larger consolidations/bonds. Over the cap → a clear error.
    let next_height = chain.height().unwrap_or(0).saturating_add(1);
    let block_cap = chain.params.max_block_size_at(next_height);
    // ~13KB/input; reserve ~100KB for outputs/header/overhead.
    let max_funding_inputs = (block_cap.saturating_sub(100_000) / 13_000).max(1);
    let mut selected = Vec::new();
    let mut total: u64 = 0;
    for (outpoint, entry, _confirmed) in
        blockle_chain::spendable_with_pending(chain, mempool, &kp.address())
    {
        total += entry.output.amount;
        selected.push(outpoint);
        if total >= needed {
            break;
        }
        if selected.len() >= max_funding_inputs {
            bail!(
                "this payment needs more than {} coins as inputs — the transaction would exceed the {}-byte block limit. Consolidate your coins in smaller batches (each ≤ {} inputs) first.",
                max_funding_inputs, block_cap, max_funding_inputs
            );
        }
    }
    if total < needed {
        // Reported from the SAME view the funding used, including pending
        // change, or the error names a figure that disagrees with the
        // refusal — which reads as the node being confused about the balance.
        let available: Vec<(OutPoint, blockle_chain::UtxoEntry, bool)> =
            blockle_chain::spendable_with_pending(chain, mempool, &kp.address());
        let settled: u64 = available
            .iter()
            .filter(|(_, _, c)| *c)
            .map(|(_, e, _)| e.output.amount)
            .sum();
        let unconfirmed: u64 = available
            .iter()
            .filter(|(_, _, c)| !*c)
            .map(|(_, e, _)| e.output.amount)
            .sum();
        let immature = chain.balance(&kp.address()).saturating_sub(settled);
        let mut notes: Vec<String> = Vec::new();
        if unconfirmed > 0 {
            notes.push(format!("{} unconfirmed change", format_amount(unconfirmed)));
        }
        if immature > 0 {
            notes.push(format!("{} immature", format_amount(immature)));
        }
        bail!(
            "insufficient spendable funds: have {} spendable{}, need {} (coinbase rewards mature after {} blocks)",
            format_amount(total),
            if notes.is_empty() { String::new() } else { format!(" ({})", notes.join(", ")) },
            format_amount(needed),
            chain.params.coinbase_maturity
        );
    }

    let mut outputs = outputs;
    let change = total - needed;
    if change > 0 {
        outputs.push(TxOutput { recipient: kp.address(), amount: change });
    }
    if outputs.is_empty() {
        bail!("transaction needs at least one output; add funds for change");
    }
    let mut tx = Transaction {
        version: 1,
        inputs: selected
            .iter()
            .map(|op| TxInput { prev: *op, pubkey: kp.public_bytes(), signature: vec![] })
            .collect(),
        outputs,
        coinbase_data: vec![],
        shielded,
        contract,
    };
    let sighash = tx.sighash();
    let signature = kp.sign(&sighash);
    for input in &mut tx.inputs {
        input.signature = signature.clone();
    }

    let next_height = chain.blocks.len() as u64;
    chain
        .check_transaction(&tx, &chain.utxos, next_height)
        .map_err(|e| anyhow!("transaction rejected: {e}"))?;
    Ok(tx)
}

#[cfg(test)]
mod tests {
    use super::is_loopback_bind;

    #[test]
    fn loopback_binds_are_recognized() {
        assert!(is_loopback_bind("127.0.0.1:9790"));
        assert!(is_loopback_bind("127.0.0.1"));
        assert!(is_loopback_bind("127.5.5.5:9790"));
        assert!(is_loopback_bind("[::1]:9790"));
        assert!(is_loopback_bind("::1"));
        assert!(is_loopback_bind("localhost:9790"));
        assert!(is_loopback_bind("LOCALHOST:9790"));
    }

    #[test]
    fn non_loopback_binds_are_rejected() {
        assert!(!is_loopback_bind("0.0.0.0:9790"));
        assert!(!is_loopback_bind("192.168.1.10:9790"));
        assert!(!is_loopback_bind("10.0.0.1:9790"));
        assert!(!is_loopback_bind("example.com:9790"));
        assert!(!is_loopback_bind("[2001:db8::1]:9790"));
    }
}
