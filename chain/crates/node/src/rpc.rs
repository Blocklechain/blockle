//! A Bitcoin-compatible JSON-RPC server for the BLOCK chain.
//!
//! Implements the bitcoind method surface that block explorers (Eiquidus),
//! wallets, and mining/monitoring tooling expect — `getblockchaininfo`,
//! `getblock`, `getrawtransaction`, `getrawmempool`, `getmininginfo`, and
//! friends — translating BLOCK's data model (bech32 `block1…` addresses,
//! 1e8 base units, AuxPoW-or-native blocks, shielded bundles) into the
//! familiar bitcoind JSON shapes. Reads are served from a live chain
//! snapshot.
//!
//! Wallet methods (`getbalance`, `listunspent`, `listtransactions`,
//! `gettransaction`, `sendtoaddress`) are OPT-IN: they exist only when the node
//! was started with `--wallet` (a [`WalletCtx`] is threaded in). `sendtoaddress`
//! is the only method that can move funds; it refuses to be exposed off
//! loopback without basic auth (enforced at node start) and signs through the
//! shared, audited `wallet::build_funded_tx` path — this file adds no crypto.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;

use serde_json::{json, Value};

use blockle_chain::{Chain, U256};
use blockle_core::keys::{decode_address, encode_address};
use blockle_core::{display_hash, parse_amount, Block, Hash32, Transaction, TxOutput};
use blockle_pow::difficulty::compact_to_target;
use blockle_pow::{energy_coeff, ENERGY_COEFF_SCALE};

use crate::p2p::Node;
use crate::wallet::{self, WalletCtx, WalletInfo};

const COIN: f64 = 100_000_000.0;

fn sompi_to_block(v: u64) -> f64 {
    v as f64 / COIN
}

/// Gate a wallet method: present only when the node was started with `--wallet`.
fn need_wallet(w: Option<&WalletCtx>) -> Result<&WalletCtx, RpcErr> {
    w.ok_or_else(|| err(-32601, "wallet RPC is not enabled (start the node with --wallet)"))
}

/// Parse a bitcoind-style amount (JSON number in BLOCK, or a decimal string)
/// into base units, rejecting negatives.
fn parse_rpc_amount(v: &Value) -> Result<u64, String> {
    match v {
        Value::String(s) => parse_amount(s).map_err(|e| e.to_string()),
        Value::Number(n) => {
            let f = n.as_f64().ok_or_else(|| "invalid amount".to_string())?;
            if f < 0.0 {
                return Err("amount must be non-negative".into());
            }
            parse_amount(&format!("{f:.8}")).map_err(|e| e.to_string())
        }
        _ => Err("amount required (a number in BLOCK, or a decimal string)".into()),
    }
}

/// (received, spent) by the wallet address in one transaction. `spent` resolves
/// each input's previously-created output via the outpoint index.
fn wallet_net(
    info: &WalletInfo,
    idx: &HashMap<(Hash32, u32), (String, u64)>,
    t: &Transaction,
) -> (u64, u64) {
    let got: u64 = t.outputs.iter().filter(|o| o.recipient == info.address).map(|o| o.amount).sum();
    let spent: u64 = t
        .inputs
        .iter()
        .filter_map(|i| idx.get(&(i.prev.txid, i.prev.vout)))
        .filter(|(a, _)| *a == info.address_str)
        .map(|(_, v)| *v)
        .sum();
    (got, spent)
}

/// One `listtransactions`-style entry for a tx that touches the wallet, or None.
fn wallet_tx_entry(
    info: &WalletInfo,
    idx: &HashMap<(Hash32, u32), (String, u64)>,
    t: &Transaction,
    height: Option<u64>,
    time: Option<u32>,
    blockhash: Option<String>,
    tip: u64,
) -> Option<Value> {
    let (got, spent) = wallet_net(info, idx, t);
    if got == 0 && spent == 0 {
        return None;
    }
    let net = got as i128 - spent as i128;
    let confirmations = height.map(|h| tip.saturating_sub(h) + 1).unwrap_or(0);
    Some(json!({
        "address": info.address_str,
        "category": if net >= 0 { "receive" } else { "send" },
        "amount": net as f64 / COIN,
        "confirmations": confirmations,
        "blockhash": blockhash,
        "blockheight": height,
        "txid": display_hash(&t.txid()),
        "time": time,
        "timereceived": time,
        "trusted": height.is_some(),
    }))
}

pub struct RpcAuth {
    pub user: String,
    pub pass: String,
}

/// Start the JSON-RPC server (spawns a thread; returns immediately).
pub fn serve(node: Arc<Node>, listen: String, auth: Option<RpcAuth>, wallet: Option<WalletCtx>) {
    let token = auth.map(|a| base64(format!("{}:{}", a.user, a.pass).as_bytes()));
    thread::spawn(move || {
        let listener = match TcpListener::bind(&listen) {
            Ok(l) => {
                println!("[rpc] bitcoin-compatible JSON-RPC on http://{listen}/");
                if wallet.is_some() {
                    println!("[rpc] wallet methods ENABLED (getbalance, sendtoaddress, listtransactions, gettransaction, listunspent)");
                }
                l
            }
            Err(e) => {
                println!("[rpc] cannot listen on {listen}: {e}");
                return;
            }
        };
        for stream in listener.incoming().flatten() {
            let node = node.clone();
            let token = token.clone();
            let wallet = wallet.clone();
            thread::spawn(move || handle(node, token, wallet, stream));
        }
    });
}

fn handle(node: Arc<Node>, token: Option<String>, wallet: Option<WalletCtx>, mut stream: TcpStream) {
    let Some((headers, body)) = read_http(&mut stream) else { return };
    // Optional HTTP basic auth.
    if let Some(expected) = &token {
        let got = headers
            .lines()
            .find_map(|l| l.to_ascii_lowercase().strip_prefix("authorization: basic ").map(|v| v.trim().to_string()));
        if got.as_deref() != Some(expected.as_str()) {
            let _ = write!(stream, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
    }
    let req: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
    // Support a single call or a batch.
    let reply = if let Some(arr) = req.as_array() {
        Value::Array(arr.iter().map(|r| dispatch(&node, wallet.as_ref(), r)).collect())
    } else {
        dispatch(&node, wallet.as_ref(), &req)
    };
    let payload = reply.to_string();
    let _ = write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        payload.len(),
        payload
    );
}

fn dispatch(node: &Arc<Node>, wallet: Option<&WalletCtx>, req: &Value) -> Value {
    let id = req.get("id").cloned().unwrap_or(Value::Null);
    let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");
    let params = req.get("params").cloned().unwrap_or(json!([]));
    match call(node, wallet, method, &params) {
        Ok(result) => json!({"result": result, "error": null, "id": id}),
        Err((code, msg)) => json!({"result": null, "error": {"code": code, "message": msg}, "id": id}),
    }
}

type RpcErr = (i64, String);
fn err(code: i64, msg: &str) -> RpcErr {
    (code, msg.to_string())
}

fn difficulty_from_bits(bits: u32) -> f64 {
    // bitcoin convention: diff1 target / current target.
    let diff1 = compact_to_target(0x1d00ffff).unwrap_or_default();
    let cur = compact_to_target(bits).unwrap_or(U256::one());
    if cur.is_zero() {
        return 0.0;
    }
    u256_f64(diff1) / u256_f64(cur).max(1.0)
}

fn u256_f64(v: U256) -> f64 {
    v.0[0] as f64 + v.0[1] as f64 * 2f64.powi(64) + v.0[2] as f64 * 2f64.powi(128) + v.0[3] as f64 * 2f64.powi(192)
}

fn call(node: &Arc<Node>, wallet: Option<&WalletCtx>, method: &str, params: &Value) -> Result<Value, RpcErr> {
    let p = |i: usize| params.get(i).cloned().unwrap_or(Value::Null);
    match method {
        "getblockcount" => {
            let (chain, _) = node.snapshot();
            Ok(json!(chain.height().unwrap_or(0)))
        }
        // Whether this node is at the tip, for anything that must not act on a
        // stale chain — merge-mining software above all. A node that lags past
        // the Kaspa activation height would hand out work for a chain the
        // network has left behind, and the miner would never know.
        //
        // `synced` is false when there are no peers: no evidence is not the
        // same as being current, and both should stop a miner.
        "getsyncstatus" => {
            let (height, best_peer_height, behind, synced) = node.sync_status();
            Ok(json!({
                "height": height,
                "best_peer_height": best_peer_height,
                "behind": behind,
                "synced": synced,
                "peers": node.peer_count(),
            }))
        }
        "getbestblockhash" => {
            let (chain, _) = node.snapshot();
            Ok(json!(chain.blocks.last().map(|b| display_hash(&b.header.hash())).unwrap_or_default()))
        }
        "getblockchaininfo" => {
            let (chain, _) = node.snapshot();
            let tip = chain.blocks.last();
            let bits = tip.map(|b| b.header.bits).unwrap_or(0);
            Ok(json!({
                "chain": net_name(&chain),
                "blocks": chain.height().unwrap_or(0),
                "headers": chain.height().unwrap_or(0),
                "bestblockhash": tip.map(|b| display_hash(&b.header.hash())).unwrap_or_default(),
                "difficulty": difficulty_from_bits(bits),
                "mediantime": chain.median_time_past(),
                "time": tip.map(|b| b.header.time).unwrap_or(0),
                "verificationprogress": 1.0,
                "initialblockdownload": false,
                "chainwork": hex::encode({ let mut be=[0u8;32]; chain.total_work().to_big_endian(&mut be); be }),
                "size_on_disk": 0,
                "pruned": false,
                // Cross-algorithm (energy-coupled) difficulty fork — so explorers,
                // the site countdown banner, and operators can see the schedule.
                "cross_algo_activation_height": chain.params.cross_algo_activation_height,
                "cross_algo_active": chain.height().unwrap_or(0) >= chain.params.cross_algo_activation_height,
                "cross_algo_blocks_remaining": chain.params.cross_algo_activation_height.saturating_sub(chain.height().unwrap_or(0)),
                "warnings": "",
            }))
        }
        "getdifficulty" => {
            let (chain, _) = node.snapshot();
            Ok(json!(difficulty_from_bits(chain.blocks.last().map(|b| b.header.bits).unwrap_or(0))))
        }
        // Per-lane difficulties plus the GLOBAL (energy-coupled) difficulty
        // coefficient — the shared base every lane is scaled from under the
        // block-53,000 cross-algorithm coupling. Informational before the fork
        // (shows what each lane's coupled difficulty will be) and authoritative
        // after it. See docs/CROSS-ALGO-COUPLING.md.
        "getlanedifficulties" => {
            let (chain, _) = node.snapshot();
            let height = chain.height().unwrap_or(0);
            let active = height >= chain.params.cross_algo_activation_height;
            let base_bits = chain.coupled_base_bits();
            let lanes: Vec<Value> = chain
                .lanes()
                .iter()
                .map(|lane| {
                    let indep = chain.next_bits_for(lane);
                    let coupled = chain.next_bits_coupled(lane);
                    json!({
                        "lane": lane,
                        "energy_coeff": energy_coeff(lane),
                        "bits": if active { coupled } else { indep },
                        "difficulty": difficulty_from_bits(if active { coupled } else { indep }),
                        "independent_difficulty": difficulty_from_bits(indep),
                        "coupled_difficulty": difficulty_from_bits(coupled),
                    })
                })
                .collect();
            Ok(json!({
                "active": active,
                "activation_height": chain.params.cross_algo_activation_height,
                "blocks_remaining": chain.params.cross_algo_activation_height.saturating_sub(height),
                "energy_coeff_scale": ENERGY_COEFF_SCALE,
                "global_difficulty_coefficient": difficulty_from_bits(base_bits),
                "lanes": lanes,
            }))
        }
        "getmininginfo" => {
            let (chain, mempool) = node.snapshot();
            let bits = chain.blocks.last().map(|b| b.header.bits).unwrap_or(0);
            let diff = difficulty_from_bits(bits);
            // networkhashps ≈ difficulty * 2^32 / spacing.
            let nethash = diff * 4_294_967_296.0 / chain.params.target_spacing.max(1) as f64;
            Ok(json!({
                "blocks": chain.height().unwrap_or(0),
                "difficulty": diff,
                "networkhashps": nethash,
                "pooledtx": mempool.len(),
                "chain": net_name(&chain),
                "warnings": "",
            }))
        }
        "getnetworkinfo" => Ok(json!({
            "version": 300200,
            "subversion": "/Blockle:0.2/",
            "protocolversion": 2,
            "connections": node.peer_count(),
            "networkactive": true,
            "warnings": "",
        })),
        "getconnectioncount" => Ok(json!(node.peer_count())),
        "getblockhash" => {
            let h = p(0).as_u64().ok_or_else(|| err(-1, "height required"))?;
            let (chain, _) = node.snapshot();
            chain
                .blocks
                .get(h as usize)
                .map(|b| json!(display_hash(&b.header.hash())))
                .ok_or_else(|| err(-8, "block height out of range"))
        }
        "getblockheader" => {
            let (chain, _) = node.snapshot();
            let (h, b) = find_block(&chain, &p(0)).ok_or_else(|| err(-5, "block not found"))?;
            let verbose = p(1).as_bool().unwrap_or(true);
            if !verbose {
                return Ok(json!(hex::encode(b.header.serialize())));
            }
            Ok(block_header_json(&chain, h, b))
        }
        "getblock" => {
            let (chain, _) = node.snapshot();
            let (h, b) = find_block(&chain, &p(0)).ok_or_else(|| err(-5, "block not found"))?;
            let verbosity = match p(1) {
                Value::Bool(false) => 0,
                Value::Bool(true) | Value::Null => 1,
                v => v.as_u64().unwrap_or(1) as u8,
            };
            if verbosity == 0 {
                return Ok(json!(hex::encode(block_bytes(b))));
            }
            let mut j = block_header_json(&chain, h, b);
            let obj = j.as_object_mut().unwrap();
            obj.insert("size".into(), json!(b.serialized_size()));
            obj.insert("nTx".into(), json!(b.transactions.len()));
            if verbosity >= 2 {
                let idx = outpoint_index(&chain);
                obj.insert(
                    "tx".into(),
                    json!(b.transactions.iter().map(|t| tx_json(&chain, &idx, t, Some(h), Some(b.header.time))).collect::<Vec<_>>()),
                );
            } else {
                obj.insert("tx".into(), json!(b.transactions.iter().map(|t| display_hash(&t.txid())).collect::<Vec<_>>()));
            }
            Ok(j)
        }
        "getrawtransaction" => {
            let txid = p(0).as_str().ok_or_else(|| err(-1, "txid required"))?.to_string();
            let verbose = matches!(p(1), Value::Bool(true)) || p(1).as_u64() == Some(1);
            let (chain, mempool) = node.snapshot();
            let idx = outpoint_index(&chain);
            for (h, b) in chain.blocks.iter().enumerate() {
                for t in &b.transactions {
                    if display_hash(&t.txid()) == txid {
                        return Ok(if verbose {
                            let mut j = tx_json(&chain, &idx, t, Some(h as u64), Some(b.header.time));
                            j.as_object_mut().unwrap().insert("blockhash".into(), json!(display_hash(&b.header.hash())));
                            j
                        } else {
                            json!(hex::encode(t.encode(false)))
                        });
                    }
                }
            }
            for t in &mempool {
                if display_hash(&t.txid()) == txid {
                    return Ok(if verbose {
                        tx_json(&chain, &idx, t, None, None)
                    } else {
                        json!(hex::encode(t.encode(false)))
                    });
                }
            }
            Err(err(-5, "No such mempool or blockchain transaction"))
        }
        "getrawmempool" => {
            let (_, mempool) = node.snapshot();
            Ok(json!(mempool.iter().map(|t| display_hash(&t.txid())).collect::<Vec<_>>()))
        }

        // ---------- wallet methods (opt-in: --wallet) ----------
        // These operate on this node's local wallet (its primary address).
        // Amounts are JSON numbers in BLOCK (1 BLOCK = 1e8 base units), txids
        // are display-order (reversed) hex, matching the read methods above.

        // getbalance ( "dummy" minconf ... ) -> number (BLOCK)
        // Spendable (mature, mempool-aware) balance of the wallet. minconf 0
        // includes unconfirmed change; default 1 counts confirmed coins only.
        "getbalance" => {
            let w = need_wallet(wallet)?;
            let info = wallet::load_wallet_info(&w.datadir).map_err(|e| err(-18, &e.to_string()))?;
            let minconf = p(1).as_u64().unwrap_or(1);
            let (chain, mempool) = node.snapshot();
            let total: u64 = blockle_chain::spendable_with_pending(&chain, &mempool, &info.address)
                .into_iter()
                .filter(|(_, _, confirmed)| if minconf == 0 { true } else { *confirmed })
                .map(|(_, e, _)| e.output.amount)
                .sum();
            Ok(json!(sompi_to_block(total)))
        }

        // listunspent ( minconf maxconf ["address",...] ) -> [ {txid,vout,address,amount,confirmations,spendable,...} ]
        "listunspent" => {
            let w = need_wallet(wallet)?;
            let info = wallet::load_wallet_info(&w.datadir).map_err(|e| err(-18, &e.to_string()))?;
            let minconf = p(0).as_u64().unwrap_or(1);
            let maxconf = p(1).as_u64().unwrap_or(9_999_999);
            let addr_filter: Option<Vec<String>> = p(2)
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(|s| s.to_string())).collect());
            let mut out: Vec<Value> = Vec::new();
            // The node wallet has a single primary address; honor an explicit
            // non-empty filter by returning nothing when it excludes that address.
            if let Some(f) = &addr_filter {
                if !f.is_empty() && !f.contains(&info.address_str) {
                    return Ok(json!(out));
                }
            }
            let (chain, mempool) = node.snapshot();
            let tip = chain.height().unwrap_or(0);
            for (op, e, confirmed) in blockle_chain::spendable_with_pending(&chain, &mempool, &info.address) {
                let confs = if confirmed { tip.saturating_sub(e.height) + 1 } else { 0 };
                if confs < minconf || confs > maxconf {
                    continue;
                }
                out.push(json!({
                    "txid": display_hash(&op.txid),
                    "vout": op.vout,
                    "address": info.address_str,
                    "amount": sompi_to_block(e.output.amount),
                    "confirmations": confs,
                    "spendable": true,
                    "solvable": true,
                    "safe": confirmed,
                }));
            }
            Ok(json!(out))
        }

        // listtransactions ( "label" count skip ... ) -> [ {address,category,amount,confirmations,txid,time,...} ]
        "listtransactions" => {
            let w = need_wallet(wallet)?;
            let info = wallet::load_wallet_info(&w.datadir).map_err(|e| err(-18, &e.to_string()))?;
            let count = p(1).as_u64().unwrap_or(10) as usize;
            let skip = p(2).as_u64().unwrap_or(0) as usize;
            let (chain, mempool) = node.snapshot();
            let idx = outpoint_index(&chain);
            let tip = chain.height().unwrap_or(0);
            let mut entries: Vec<Value> = Vec::new();
            for (h, b) in chain.blocks.iter().enumerate() {
                for t in &b.transactions {
                    if let Some(v) = wallet_tx_entry(&info, &idx, t, Some(h as u64), Some(b.header.time), Some(display_hash(&b.header.hash())), tip) {
                        entries.push(v);
                    }
                }
            }
            for t in &mempool {
                if let Some(v) = wallet_tx_entry(&info, &idx, t, None, None, None, tip) {
                    entries.push(v);
                }
            }
            // bitcoind returns the `count` entries ending `skip` from the newest,
            // in chronological order.
            let len = entries.len();
            let end = len.saturating_sub(skip);
            let start = end.saturating_sub(count);
            Ok(json!(entries.get(start..end).map(|s| s.to_vec()).unwrap_or_default()))
        }

        // gettransaction "txid" -> {amount,confirmations,blockhash,txid,time,details,hex}
        "gettransaction" => {
            let w = need_wallet(wallet)?;
            let info = wallet::load_wallet_info(&w.datadir).map_err(|e| err(-18, &e.to_string()))?;
            let txid_s = p(0).as_str().ok_or_else(|| err(-1, "txid required"))?.to_string();
            let (chain, mempool) = node.snapshot();
            let idx = outpoint_index(&chain);
            let tip = chain.height().unwrap_or(0);
            let mut loc: Option<(Option<u64>, Option<u32>, Option<String>, &Transaction)> = None;
            for (h, b) in chain.blocks.iter().enumerate() {
                if let Some(t) = b.transactions.iter().find(|t| display_hash(&t.txid()) == txid_s) {
                    loc = Some((Some(h as u64), Some(b.header.time), Some(display_hash(&b.header.hash())), t));
                    break;
                }
            }
            if loc.is_none() {
                if let Some(t) = mempool.iter().find(|t| display_hash(&t.txid()) == txid_s) {
                    loc = Some((None, None, None, t));
                }
            }
            let (height, time, blockhash, t) =
                loc.ok_or_else(|| err(-5, "Invalid or non-wallet transaction id"))?;
            let (got, spent) = wallet_net(&info, &idx, t);
            let net = got as i128 - spent as i128;
            let confirmations = height.map(|h| tip.saturating_sub(h) + 1).unwrap_or(0);
            let mut details: Vec<Value> = Vec::new();
            for (n, o) in t.outputs.iter().enumerate() {
                if o.recipient == info.address {
                    details.push(json!({"address": info.address_str, "category": "receive", "amount": sompi_to_block(o.amount), "vout": n}));
                }
            }
            if spent > 0 {
                details.push(json!({"address": info.address_str, "category": "send", "amount": -(spent as f64) / COIN}));
            }
            Ok(json!({
                "amount": net as f64 / COIN,
                "confirmations": confirmations,
                "blockhash": blockhash,
                "blockheight": height,
                "txid": txid_s,
                "time": time,
                "timereceived": time,
                "details": details,
                "hex": hex::encode(t.encode(false)),
            }))
        }

        // sendtoaddress "address" amount -> "txid"
        // The ONLY method that moves funds. Builds, signs (ML-DSA, via the
        // shared wallet path), and broadcasts a payment from this node's wallet.
        "sendtoaddress" => {
            let w = need_wallet(wallet)?;
            let addr_s = p(0).as_str().ok_or_else(|| err(-1, "address required"))?.trim().to_string();
            let recipient = decode_address(&addr_s).map_err(|_| err(-5, "Invalid Blockle address"))?;
            let amount = parse_rpc_amount(&p(1)).map_err(|e| err(-3, &e))?;
            if amount == 0 {
                return Err(err(-3, "amount must be greater than 0"));
            }
            let info = wallet::load_wallet_info(&w.datadir).map_err(|e| err(-18, &e.to_string()))?;
            let pass = wallet::env_passphrase();
            if info.encrypted && pass.is_none() {
                return Err(err(-13, "wallet is encrypted: set BLOCKLE_WALLET_PASSPHRASE in the node's environment to enable sendtoaddress"));
            }
            let kp = wallet::load_keypair(&w.datadir, pass.as_deref()).map_err(|e| err(-4, &e.to_string()))?;
            // Node relay/dust floor; the CLI uses the same default.
            const DEFAULT_FEE: u64 = 10_000; // 0.0001 BLOCK
            let (chain, mempool) = node.snapshot();
            let tx = wallet::build_funded_tx(&kp, &chain, &mempool, vec![TxOutput { recipient, amount }], DEFAULT_FEE, None, None)
                .map_err(|e| err(-6, &e.to_string()))?;
            let txid = display_hash(&tx.txid());
            if node.submit_tx(tx, None) {
                Ok(json!(txid))
            } else {
                Err(err(-25, "transaction was rejected (invalid, double-spend, or already known)"))
            }
        }

        "uptime" => Ok(json!(0)),
        "ping" => Ok(Value::Null),
        "help" => Ok(json!("Blockle bitcoin-compatible RPC. Read: getblockchaininfo getblockcount getbestblockhash getblockhash getblock getblockheader getrawtransaction getrawmempool getmininginfo getnetworkinfo getconnectioncount getdifficulty. Wallet (needs --wallet): getbalance listunspent listtransactions gettransaction sendtoaddress")),
        other => Err(err(-32601, &format!("Method not found: {other}"))),
    }
}

fn net_name(chain: &Chain) -> &'static str {
    match chain.params.name.as_str() {
        "blockle-main" => "main",
        "blockle-test" => "test",
        _ => "regtest",
    }
}

fn find_block<'a>(chain: &'a Chain, id: &Value) -> Option<(u64, &'a Block)> {
    if let Some(s) = id.as_str() {
        return chain
            .blocks
            .iter()
            .enumerate()
            .find(|(_, b)| display_hash(&b.header.hash()) == s)
            .map(|(h, b)| (h as u64, &**b));
    }
    if let Some(h) = id.as_u64() {
        return chain.blocks.get(h as usize).map(|b| (h, &**b));
    }
    None
}

fn block_bytes(b: &Block) -> Vec<u8> {
    let mut out = b.header.serialize();
    for t in &b.transactions {
        out.extend(t.encode(false));
    }
    out
}

fn block_header_json(chain: &Chain, height: u64, b: &Block) -> Value {
    let tip = chain.height().unwrap_or(0);
    let h = &b.header;
    json!({
        "hash": display_hash(&h.hash()),
        "confirmations": tip.saturating_sub(height) + 1,
        "height": height,
        "version": h.version,
        "versionHex": format!("{:08x}", h.version),
        "merkleroot": display_hash(&h.merkle_root),
        "time": h.time,
        "mediantime": h.time,
        "nonce": u32::from_le_bytes(h.nonce[..4].try_into().unwrap_or([0;4])),
        "bits": format!("{:08x}", h.bits),
        "difficulty": difficulty_from_bits(h.bits),
        "previousblockhash": display_hash(&h.prev_hash),
        "nextblockhash": chain.blocks.get(height as usize + 1).map(|nb| display_hash(&nb.header.hash())),
        "lane": Chain::lane_of(b),
    })
}

fn outpoint_index(chain: &Chain) -> HashMap<(Hash32, u32), (String, u64)> {
    let mut m = HashMap::new();
    for b in &chain.blocks {
        for t in &b.transactions {
            let txid = t.txid();
            for (vout, o) in t.outputs.iter().enumerate() {
                m.insert((txid, vout as u32), (encode_address(&o.recipient), o.amount));
            }
        }
    }
    m
}

fn tx_json(
    chain: &Chain,
    idx: &HashMap<(Hash32, u32), (String, u64)>,
    tx: &Transaction,
    height: Option<u64>,
    time: Option<u32>,
) -> Value {
    let txid = display_hash(&tx.txid());
    let is_coinbase = tx.is_coinbase();
    let mut vin: Vec<Value> = Vec::new();
    if is_coinbase {
        vin.push(json!({"coinbase": hex::encode(&tx.coinbase_data), "sequence": 4294967295u32}));
    } else {
        for i in &tx.inputs {
            let resolved = idx.get(&(i.prev.txid, i.prev.vout));
            vin.push(json!({
                "txid": display_hash(&i.prev.txid),
                "vout": i.prev.vout,
                "prevout": resolved.map(|(a, v)| json!({"value": *v as f64 / COIN, "scriptPubKey": {"address": a}})),
                "sequence": 4294967295u32,
            }));
        }
    }
    let vout: Vec<Value> = tx
        .outputs
        .iter()
        .enumerate()
        .map(|(n, o)| {
            json!({
                "value": o.amount as f64 / COIN,
                "n": n,
                "scriptPubKey": {"address": encode_address(&o.recipient), "type": "witness_v0_keyhash"},
            })
        })
        .collect();
    let confirmations = height.and_then(|h| chain.height().map(|t| t.saturating_sub(h) + 1));
    json!({
        "txid": txid,
        "hash": display_hash(&tx.txid()),
        "version": tx.version,
        "size": tx.serialized_size(),
        "vin": vin,
        "vout": vout,
        "time": time,
        "blocktime": time,
        "confirmations": confirmations,
        "shielded": tx.shielded.as_ref().map(|b| json!({
            "spends": b.spends.len(), "outputs": b.outputs.len(), "transfers": b.transfers.len(),
        })),
    })
}

// ---------- minimal HTTP ----------

fn read_http(stream: &mut TcpStream) -> Option<(String, Vec<u8>)> {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 1 << 20 {
            return None;
        }
    }
    let head = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let len: usize = head
        .to_lowercase()
        .lines()
        .find_map(|l| l.strip_prefix("content-length:"))
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(0);
    while buf.len() < header_end + len {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    Some((head, buf[header_end..].to_vec()))
}

fn base64(data: &[u8]) -> String {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in data.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(T[(n >> 18) as usize & 63] as char);
        out.push(T[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
    }
    out
}
