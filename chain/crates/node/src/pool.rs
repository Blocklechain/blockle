//! Pool-side node services: the chain-explorer snapshot the website reads,
//! and the merged-mining work interface external parent pools drive.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use std::collections::HashMap;

use blockle_chain::Chain;
use blockle_core::keys::{decode_address, encode_address, Address};
use blockle_core::{display_hash, AuxPow, Block, Transaction};
use blockle_pow::difficulty::compact_to_target;

use crate::p2p::Node;

fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Every 30 s, write a chain snapshot (status + recent blocks) the website
/// renders as the BLOCK explorer.
pub fn spawn_explorer_writer(node: Arc<Node>, path: PathBuf) {
    thread::spawn(move || loop {
        let (chain, mempool) = node.snapshot();
        let p = &chain.params;
        let supply: u64 = chain
            .blocks
            .iter()
            .map(|b| b.transactions[0].outputs.iter().map(|o| o.amount).sum::<u64>())
            .sum();
        let lanes: Vec<Value> = chain
            .lanes()
            .iter()
            .map(|lane| {
                let nb = chain.next_bits_for_at(lane, now_unix() as i64);
                json!({
                    "lane": lane,
                    "next_bits": format!("{:08x}", nb),
                    "next_difficulty": blockle_pow::difficulty::difficulty_from_bits(nb, chain.params.pow_limit),
                    "blocks": chain.blocks.iter().filter(|b| Chain::lane_of(b) == *lane).count(),
                })
            })
            .collect();
        let blocks: Vec<Value> = chain
            .blocks
            .iter()
            .enumerate()
            .rev()
            .take(40)
            .map(|(height, b)| {
                let reward: u64 = b.transactions[0].outputs.iter().map(|o| o.amount).sum();
                json!({
                    "height": height,
                    "hash": display_hash(&b.header.hash()),
                    "time": b.header.time,
                    "lane": Chain::lane_of(b),
                    "difficulty": blockle_pow::difficulty::difficulty_from_bits(b.header.bits, chain.params.pow_limit),
                    "txs": b.transactions.len(),
                    "reward": reward,
                    "miner": b.transactions[0]
                        .outputs
                        .first()
                        .map(|o| encode_address(&o.recipient))
                        .unwrap_or_default(),
                })
            })
            .collect();
        let out = json!({
            "name": p.name,
            "ticker": p.ticker,
            "height": chain.height(),
            "tip": chain.blocks.last().map(|b| json!({
                "hash": display_hash(&b.header.hash()),
                "time": b.header.time,
            })),
            "supply": supply,
            "premine": p.premine,
            "mempool": mempool.len(),
            "lanes": lanes,
            "blocks": blocks,
            "updated": now_unix(),
        });
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let _ = std::fs::write(&path, out.to_string());
        thread::sleep(Duration::from_secs(30));
    });
}

/// Merged-mining work interface (`createauxblock` / `submitauxblock`) for
/// external parent-chain pools. JSON-RPC over HTTP, one method per call:
///
/// - `createauxblock [payout, parent_algo]` — `payout` is an address or a
///   split `[[address, basis_points], …]` summing to 10000 → `{hash, chainid,
///   bits, target, height}` — a BLOCK template on that algorithm's lane
///   whose coinbase pays the caller.
/// - `submitauxblock [hash, auxpow]` → `true` once the parent proof is
///   attached and the block connects.
pub fn spawn_aux_http(node: Arc<Node>, listen: String) {
    let pending: Arc<Mutex<HashMap<String, (Block, String, u64)>>> = Arc::new(Mutex::new(HashMap::new()));
    thread::spawn(move || {
        let listener = match TcpListener::bind(&listen) {
            Ok(l) => {
                println!("[aux] merged-mining work interface on http://{listen}/");
                l
            }
            Err(e) => {
                println!("[aux] cannot listen on {listen}: {e}");
                return;
            }
        };
        for stream in listener.incoming().flatten() {
            let node = node.clone();
            let pending = pending.clone();
            thread::spawn(move || handle(node, pending, stream));
        }
    });
}

fn handle(node: Arc<Node>, pending: Arc<Mutex<HashMap<String, (Block, String, u64)>>>, mut stream: TcpStream) {
    let Some((method_line, body)) = read_http_request(&mut stream) else { return };
    let mut parts = method_line.split_whitespace();
    let http_method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("/").to_string();
    if http_method == "GET" {
        let (status, payload) = explorer_get(&node, &path);
        let _ = write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            payload.len(),
            payload
        );
        return;
    }
    let req: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
    let id = req.get("id").cloned().unwrap_or(Value::Null);
    let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");
    let params = req.get("params").cloned().unwrap_or(Value::Null);
    let result = match method {
        "createauxblock" => createauxblock(&node, &pending, &params),
        "submitauxblock" => submitauxblock(&node, &pending, &params),
        "getauxchaininfo" => Ok(json!({
            "chainid": node.params().aux_chain_id,
            "algorithms": blockle_pow::parent::FIXED_HEADER_ALGOS
                .iter()
                .chain(["equihash"].iter())
                .collect::<Vec<_>>(),
        })),
        "submitrawtransaction" => submitrawtransaction(&node, &params),
        "callcontract" => callcontract(&node, &params),
        "tokeninfo" => tokeninfo(&node, &params),
        "listpools" => listpools(&node),
        "poolinfo" => poolinfo(&node, &params),
        _ => Err("method not found".to_string()),
    };
    let reply = match result {
        Ok(v) => json!({"id": id, "result": v, "error": null}),
        Err(e) => json!({"id": id, "result": null, "error": {"code": -1, "message": e}}),
    };
    let payload = reply.to_string();
    let _ = write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        payload.len(),
        payload
    );
}

/// Accept a light-wallet transaction: `submitrawtransaction [raw_hex]` where
/// raw_hex is the bincode-serialized transaction. The node fully validates it
/// (signatures, UTXOs, fees) before adding it to the mempool and gossiping.
fn submitrawtransaction(node: &Arc<Node>, params: &Value) -> Result<Value, String> {
    let raw_hex = params
        .get(0)
        .and_then(|v| v.as_str())
        .ok_or_else(|| "expected [raw_hex]".to_string())?;
    let raw = hex::decode(raw_hex).map_err(|_| "raw transaction is not valid hex".to_string())?;
    let tx: Transaction =
        bincode::deserialize(&raw).map_err(|_| "could not decode transaction".to_string())?;
    let txid = hex::encode(tx.txid());
    if node.submit_tx(tx, None) {
        Ok(json!({ "accepted": true, "txid": txid }))
    } else {
        Err("transaction rejected — invalid, double-spend, or already in the mempool".to_string())
    }
}

/// JSON-RPC params may arrive as `[obj]` or bare `obj`; normalize to the obj.
fn first_obj(params: &Value) -> Value {
    if let Some(a) = params.as_array() {
        a.first().cloned().unwrap_or(Value::Null)
    } else {
        params.clone()
    }
}

fn parse_hash32(s: &str) -> Result<[u8; 32], String> {
    let b = hex::decode(s).map_err(|_| "expected hex".to_string())?;
    if b.len() != 32 {
        return Err("expected 32-byte (64 hex char) value".to_string());
    }
    let mut a = [0u8; 32];
    a.copy_from_slice(&b);
    Ok(a)
}

/// Read-only contract view call. Executes the contract against current state
/// via `Chain::simulate_call` (clones+discards state — no chain mutation) and
/// returns the raw return bytes plus a convenience LE-u64 decode.
///   params: { contract: <64hex>, calldata: <hex>, caller?: <64hex>, gas?: u64 }
fn callcontract(node: &Arc<Node>, params: &Value) -> Result<Value, String> {
    let o = first_obj(params);
    let contract = parse_hash32(o.get("contract").and_then(|v| v.as_str()).unwrap_or(""))?;
    let calldata = hex::decode(o.get("calldata").and_then(|v| v.as_str()).unwrap_or(""))
        .map_err(|_| "calldata must be hex".to_string())?;
    let caller = match o.get("caller").and_then(|v| v.as_str()) {
        Some(s) if !s.is_empty() => parse_hash32(s)?,
        _ => [0u8; 32],
    };
    let gas = o.get("gas").and_then(|v| v.as_u64()).unwrap_or(10_000_000);
    let (chain, _) = node.snapshot();
    let r = chain.simulate_call(&contract, caller, &calldata, 0, gas);
    let mut u64v: Option<u64> = None;
    if r.return_data.len() >= 8 {
        let mut b = [0u8; 8];
        b.copy_from_slice(&r.return_data[..8]);
        u64v = Some(u64::from_le_bytes(b));
    }
    Ok(json!({
        "success": r.success,
        "gasUsed": r.gas_used,
        "returnHex": hex::encode(&r.return_data),
        "u64": u64v,
    }))
}

/// Convenience reader for BLOCK-20 tokens: runs the standard getters and
/// returns metadata + (optional) a balance for `holder`.
///   params: { contract: <64hex>, holder?: <64hex address> }
/// BLOCK-20 selectors: 1 balanceOf(addr32) · 3 totalSupply() · 4 decimals()
/// · 5 name() · 6 symbol().
fn tokeninfo(node: &Arc<Node>, params: &Value) -> Result<Value, String> {
    let o = first_obj(params);
    let contract = parse_hash32(o.get("contract").and_then(|v| v.as_str()).unwrap_or(""))?;
    let (chain, _) = node.snapshot();
    let call = |sel: u8, extra: &[u8]| -> blockle_chain::contracts::CallResult {
        let mut input = vec![sel];
        input.extend_from_slice(extra);
        chain.simulate_call(&contract, [0u8; 32], &input, 0, 10_000_000)
    };
    let as_u64 = |r: &blockle_chain::contracts::CallResult| -> Option<u64> {
        if r.success && r.return_data.len() >= 8 {
            let mut b = [0u8; 8];
            b.copy_from_slice(&r.return_data[..8]);
            Some(u64::from_le_bytes(b))
        } else {
            None
        }
    };
    let as_str = |r: &blockle_chain::contracts::CallResult| -> Option<String> {
        if r.success {
            String::from_utf8(r.return_data.clone())
                .ok()
                .map(|s| s.trim_end_matches('\u{0}').to_string())
        } else {
            None
        }
    };
    let name = as_str(&call(5, &[]));
    let symbol = as_str(&call(6, &[]));
    let decimals = as_u64(&call(4, &[]));
    let total = as_u64(&call(3, &[]));
    let is_token = name.is_some() || symbol.is_some() || total.is_some();
    let balance = o
        .get("holder")
        .and_then(|v| v.as_str())
        .filter(|h| !h.is_empty())
        .and_then(|h| {
            let addr = if h.starts_with("block1") {
                decode_address(h).ok()
            } else {
                parse_hash32(h).ok()
            };
            addr.and_then(|a| as_u64(&call(1, &a)))
        });
    Ok(json!({
        "contract": hex::encode(contract),
        "isToken": is_token,
        "name": name,
        "symbol": symbol,
        "decimals": decimals,
        "totalSupply": total,
        "balance": balance,
    }))
}

/// Metadata helper: read a BLOCK-20 getter and decode as u64 / utf8.
fn token_meta(chain: &blockle_chain::chain::Chain, token: &[u8; 32]) -> (Option<String>, Option<String>, Option<u64>) {
    let call = |sel: u8| chain.simulate_call(token, [0u8; 32], &[sel], 0, 5_000_000);
    let as_str = |r: blockle_chain::contracts::CallResult| {
        if r.success { String::from_utf8(r.return_data).ok().map(|s| s.trim_end_matches('\u{0}').to_string()) } else { None }
    };
    let as_u64 = |r: blockle_chain::contracts::CallResult| {
        if r.success && r.return_data.len() >= 8 {
            let mut b = [0u8; 8]; b.copy_from_slice(&r.return_data[..8]); Some(u64::from_le_bytes(b))
        } else { None }
    };
    (as_str(call(5)), as_str(call(6)), as_u64(call(4)))
}

fn pool_json(chain: &blockle_chain::chain::Chain, id: &[u8; 32], p: &blockle_chain::pools::Pool, height: u64) -> Value {
    let (name, symbol, decimals) = token_meta(chain, &p.token);
    let locked_until = chain.pools.lp.iter()
        .filter(|((pid, _), _)| pid == id)
        .map(|(_, pos)| pos.unlock_height)
        .max()
        .unwrap_or(0);
    json!({
        "poolId": hex::encode(id),
        "token": hex::encode(p.token),
        "name": name, "symbol": symbol, "decimals": decimals,
        "blockReserve": p.block_reserve,
        "tokenReserve": p.token_reserve,
        "lpTotal": p.lp_total,
        "createdHeight": p.created_height,
        "lockedUntil": locked_until,
        "height": height,
    })
}

/// List every native AMM pool with reserves, LP total, creation height, the
/// public LP-lock expiry, and the paired token's metadata.
fn listpools(node: &Arc<Node>) -> Result<Value, String> {
    let (chain, _) = node.snapshot();
    let height = chain.blocks.len() as u64;
    let mut pools: Vec<Value> = chain.pools.pools.iter()
        .map(|(id, p)| pool_json(&chain, id, p, height))
        .collect();
    pools.sort_by(|a, b| b["lpTotal"].as_u64().unwrap_or(0).cmp(&a["lpTotal"].as_u64().unwrap_or(0)));
    Ok(json!({ "height": height, "count": pools.len(), "pools": pools }))
}

/// Pool detail for one token (hex contract id).
fn poolinfo(node: &Arc<Node>, params: &Value) -> Result<Value, String> {
    let o = first_obj(params);
    let token = parse_hash32(o.get("token").and_then(|v| v.as_str()).unwrap_or(""))?;
    let (chain, _) = node.snapshot();
    let height = chain.blocks.len() as u64;
    let id = blockle_chain::pools::pool_id(&token);
    match chain.pools.pools.get(&id) {
        Some(p) => Ok(pool_json(&chain, &id, p, height)),
        None => Ok(json!({ "poolId": hex::encode(id), "token": hex::encode(token), "exists": false })),
    }
}

/// Monotonic insertion counter for pending aux work, so eviction is FIFO
/// (oldest-first) rather than arbitrary HashMap order.
static AUX_SEQ: AtomicU64 = AtomicU64::new(0);

/// Bound a pending-aux-work map safely. First drop every entry the `keep`
/// predicate rejects (work whose tip is no longer current). Then, if still
/// over `cap`, evict the OLDEST entries by `seq_of` (lowest insertion
/// sequence) — NEVER the most-recently-handed-out work. This replaces the old
/// `keys().take()` which evicted arbitrary HashMap entries and could drop the
/// exact job a miner was about to submit under min-difficulty churn.
fn prune_pending<V>(
    p: &mut HashMap<String, V>,
    cap: usize,
    keep: impl Fn(&V) -> bool,
    seq_of: impl Fn(&V) -> u64,
) {
    p.retain(|_, v| keep(v));
    if p.len() > cap {
        let mut by_seq: Vec<(String, u64)> =
            p.iter().map(|(k, v)| (k.clone(), seq_of(v))).collect();
        by_seq.sort_by_key(|(_, s)| *s);
        let overflow = p.len() - cap;
        for (k, _) in by_seq.into_iter().take(overflow) {
            p.remove(&k);
        }
    }
}

fn createauxblock(
    node: &Arc<Node>,
    pending: &Arc<Mutex<HashMap<String, (Block, String, u64)>>>,
    params: &Value,
) -> Result<Value, String> {
    // Namecoin-style callers send []; ours send [address] or
    // [address, algo]. Default: the node wallet + sha256d.
    let algo = params
        .get(1)
        .and_then(|v| v.as_str())
        .unwrap_or("sha256d")
        .to_string();
    let recipients: Vec<(Address, u32)> = match aux_payouts(params.get(0))? {
        Some(r) => r,
        None => vec![(
            node.config
                .mine_to
                .ok_or("no default payout address — pass one or start the node with a wallet")?,
            10_000,
        )],
    };
    // "kaspa" is accepted here but is deliberately NOT in FIXED_HEADER_ALGOS:
    // that list means "80-byte parent header", and a Kaspa header is variable
    // length (56 parent levels on mainnet). Consensus still gates the lane by
    // height — a pool handing out work is not the chain accepting a block.
    let lane_ok = algo == "equihash"
        || algo == "kaspa"
        || blockle_pow::parent::FIXED_HEADER_ALGOS.contains(&algo.as_str());
    if !lane_ok {
        return Err(format!("unknown parent algorithm {algo}"));
    }
    let mut block = node
        .block_template_split(&recipients)
        .map_err(|e| e.to_string())?;
    let (chain, _) = node.snapshot();
    // THE LANE, NOT THE ALGORITHM NAME. They are the same string for nine of
    // the ten lanes, and different for the one that matters: a `kaspa` parent
    // retargets on `kheavyhash` (see `lane_for_parent_algo`). Passing "kaspa"
    // here retargeted a lane that does not exist, so the work handed out
    // carried bits `connect_block` was always going to refuse — the Kaspa lane
    // could not mine a block at all.
    let lane = Chain::lane_for_parent_algo(&algo);
    block.header.bits = chain.next_bits_for_at(lane, block.header.time as i64);
    block.header.nonce = [0u8; 32];
    block.header.solution = vec![];
    let hash = display_hash(&block.header.hash());
    let height = chain.height().map(|h| h + 1).unwrap_or(0);
    let target = compact_to_target(block.header.bits)
        .map(|t| {
            let mut be = [0u8; 32];
            t.to_big_endian(&mut be);
            hex::encode(be)
        })
        .unwrap_or_default();
    // Insert with a monotonic sequence so eviction is FIFO (drop OLDEST), not
    // arbitrary HashMap order. Under a lane churning at min difficulty (a block
    // per share), arbitrary eviction could drop the very work a miner is about
    // to submit -> "unknown aux work (expired?)". Reported by shears.co.uk.
    let seq = AUX_SEQ.fetch_add(1, Ordering::Relaxed);
    let cur_prev = block.header.prev_hash;
    let mut p = pending.lock().unwrap();
    p.insert(hash.clone(), (block.clone(), algo.clone(), seq));
    // Drop work for an old tip (stale once a new BLOCK is mined), then FIFO-cap:
    // evict the OLDEST by insertion sequence, never the work just handed out.
    prune_pending(
        &mut p,
        256,
        |(b, _, _)| b.header.prev_hash == cur_prev,
        |(_, _, s)| *s,
    );
    drop(p);
    Ok(json!({
        "hash": hash,
        "chainid": node.params().aux_chain_id,
        "algorithm": algo,
        "bits": format!("{:08x}", block.header.bits),
        "target": target,
        "height": height,
        "previousblockhash": display_hash(&block.header.prev_hash),
        // What this work's coinbase pays, echoed so a caller that asked for a
        // split can CONFIRM it was understood. A node from before the split
        // existed ignores an array in the first parameter and pays its own
        // wallet instead; it also sends no `payouts`, which is how a bridge
        // tells the two apart before it mines a block for the wrong address.
        "payouts": recipients
            .iter()
            .map(|(a, bp)| json!([encode_address(a), bp]))
            .collect::<Vec<_>>(),
    }))
}

/// Most recipients one aux coinbase may pay. A miner and an operator is the
/// case this exists for; the cap only stops a caller from bloating a block.
const AUX_MAX_PAYOUTS: usize = 8;

/// The first `createauxblock` parameter: who the coinbase pays.
///
/// - absent / `null`     → `None`: the node's own wallet, as Namecoin-style
///   callers expect
/// - `"block1…"`         → that address, 100%
/// - `[["block1…", 9900], ["block1…", 100]]` → a split, in basis points
///
/// A split must sum to EXACTLY 10,000, every share must be non-zero, and no
/// address may appear twice. Rounding dust from the integer division goes to
/// the LAST recipient, so list the party that should absorb it last.
///
/// Everything else is an error rather than a fallback. Quietly paying the
/// node's wallet because a payout list was malformed would be a block mined for
/// the wrong owner with nothing to show for it.
fn aux_payouts(param: Option<&Value>) -> Result<Option<Vec<(Address, u32)>>, String> {
    let addr = |s: &str| decode_address(s).map_err(|_| "bad BLOCK payout address".to_string());
    match param {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(vec![(addr(s)?, 10_000)])),
        Some(Value::Array(items)) => {
            if items.is_empty() || items.len() > AUX_MAX_PAYOUTS {
                return Err(format!("payouts: 1 to {AUX_MAX_PAYOUTS} [address, basis_points] pairs"));
            }
            let mut out: Vec<(Address, u32)> = Vec::with_capacity(items.len());
            let mut total = 0u64;
            for item in items {
                let pair = item.as_array().filter(|p| p.len() == 2);
                let (a, bp) = pair
                    .and_then(|p| Some((p[0].as_str()?, p[1].as_u64()?)))
                    .ok_or("payouts: each entry is [\"block1…\", basis_points]")?;
                let a = addr(a)?;
                if bp == 0 || bp > 10_000 {
                    return Err("payouts: basis points must be 1 to 10000".into());
                }
                if out.iter().any(|(seen, _)| *seen == a) {
                    return Err("payouts: an address may appear only once".into());
                }
                total += bp;
                out.push((a, bp as u32));
            }
            if total != 10_000 {
                return Err(format!("payouts: basis points sum to {total}, must be 10000"));
            }
            Ok(Some(out))
        }
        Some(_) => Err("params: [address | [[address, basis_points], …], algo]".into()),
    }
}

/// `submitauxblock`'s JSON object form, read leniently.
///
/// The canonical shape is `AuxPow`'s own serialisation: byte fields as arrays
/// of numbers. Hex strings are ALSO accepted for `parent_header`,
/// `parent_coinbase` and each branch entry, because hex is what every other
/// field on this interface uses and what an integrator reaches for first — and
/// the alternative was a `bad auxpow: invalid type: string` that names neither
/// the field nor the fix. Hex is a transport spelling only; the bytes validated
/// by consensus are the same either way.
fn auxpow_from_json(v: &Value) -> Result<AuxPow, String> {
    fn unhex(field: &str, v: &mut Value) -> Result<(), String> {
        if let Value::String(s) = v {
            let raw = hex::decode(s.trim())
                .map_err(|_| format!("bad auxpow: {field} is a string but not hex"))?;
            *v = json!(raw);
        }
        Ok(())
    }
    let mut v = v.clone();
    for field in ["parent_header", "parent_coinbase"] {
        if let Some(x) = v.get_mut(field) {
            unhex(field, x)?;
        }
    }
    for field in ["coinbase_branch", "chain_branch"] {
        if let Some(Value::Array(items)) = v.get_mut(field) {
            for x in items {
                unhex(field, x)?;
            }
        }
    }
    serde_json::from_value(v).map_err(|e| format!("bad auxpow: {e}"))
}

fn submitauxblock(
    node: &Arc<Node>,
    pending: &Arc<Mutex<HashMap<String, (Block, String, u64)>>>,
    params: &Value,
) -> Result<Value, String> {
    let hash = params
        .get(0)
        .and_then(|v| v.as_str())
        .ok_or("params: [hash, auxpow]")?;
    let (mut block, algo, _seq) = pending
        .lock()
        .unwrap()
        .get(hash)
        .cloned()
        .ok_or("unknown aux work (expired?)")?;
    let auxpow: AuxPow = match params.get(1) {
        // Our native JSON form…
        Some(v @ Value::Object(_)) => auxpow_from_json(v)?,
        // …or the Namecoin hex blob merged-mining software produces
        // (coinbase tx ‖ parent hash ‖ branches ‖ 80-byte parent header);
        // the parent algorithm comes from the matching createauxblock.
        Some(Value::String(hexblob)) => {
            let raw = hex::decode(hexblob.trim()).map_err(|_| "bad auxpow hex")?;
            parse_namecoin_auxpow(&raw, &algo)?
        }
        _ => return Err("params: [hash, auxpow]".into()),
    };
    block.aux_pow = Some(auxpow);
    if node.submit_block(block, None) {
        println!("[aux] merged-mined block {hash} accepted");
        Ok(json!(true))
    } else {
        Err("block rejected".into())
    }
}

fn read_http_request(stream: &mut TcpStream) -> Option<(String, Vec<u8>)> {
    let (head, body) = read_http_raw(stream)?;
    let first = head.lines().next().unwrap_or("").to_string();
    Some((first, body))
}

fn read_http_raw(stream: &mut TcpStream) -> Option<(String, Vec<u8>)> {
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

/// Length of a serialized legacy bitcoin transaction starting at `b[0]`.
fn legacy_tx_len(b: &[u8]) -> Option<usize> {
    let mut pos = 4usize; // version
    let (vin, n) = read_varint(b, pos)?;
    pos = n;
    for _ in 0..vin {
        pos += 36; // prevout
        let (slen, n) = read_varint(b, pos)?;
        pos = n + slen as usize + 4; // script + sequence
    }
    let (vout, n) = read_varint(b, pos)?;
    pos = n;
    for _ in 0..vout {
        pos += 8; // value
        let (slen, n) = read_varint(b, pos)?;
        pos = n + slen as usize;
    }
    pos += 4; // locktime
    (pos <= b.len()).then_some(pos)
}

fn read_varint(b: &[u8], pos: usize) -> Option<(u64, usize)> {
    match *b.get(pos)? {
        n @ 0..=0xfc => Some((n as u64, pos + 1)),
        0xfd => Some((u16::from_le_bytes(b.get(pos + 1..pos + 3)?.try_into().ok()?) as u64, pos + 3)),
        0xfe => Some((u32::from_le_bytes(b.get(pos + 1..pos + 5)?.try_into().ok()?) as u64, pos + 5)),
        _ => Some((u64::from_le_bytes(b.get(pos + 1..pos + 9)?.try_into().ok()?), pos + 9)),
    }
}

/// Parse the Namecoin merged-mining proof wire format into our [`AuxPow`].
fn parse_namecoin_auxpow(raw: &[u8], algo: &str) -> Result<AuxPow, String> {
    let bad = |m: &str| m.to_string();
    if algo == "kaspa" {
        // Fail here rather than let legacy_tx_len() misread a Kaspa coinbase as a
        // bitcoin transaction and produce a confusing downstream error.
        return Err(bad(
            "a kaspa parent cannot be submitted in the Namecoin hex blob —              submit the JSON object form: {parent_algo:\"kaspa\", parent_header,              parent_coinbase, coinbase_branch, chain_branch, chain_index}",
        ));
    }
    let cb_len = legacy_tx_len(raw).ok_or_else(|| bad("malformed parent coinbase"))?;
    let coinbase = raw[..cb_len].to_vec();
    let mut pos = cb_len;
    let _parent_hash = raw.get(pos..pos + 32).ok_or_else(|| bad("truncated"))?;
    pos += 32;
    let (n, p2) = read_varint(raw, pos).ok_or_else(|| bad("truncated"))?;
    pos = p2;
    let mut coinbase_branch = Vec::with_capacity(n as usize);
    for _ in 0..n {
        let h: [u8; 32] = raw
            .get(pos..pos + 32)
            .and_then(|x| x.try_into().ok())
            .ok_or_else(|| bad("truncated branch"))?;
        coinbase_branch.push(h);
        pos += 32;
    }
    pos += 4; // coinbase index (always 0)
    let (n, p2) = read_varint(raw, pos).ok_or_else(|| bad("truncated"))?;
    pos = p2;
    let mut chain_branch = Vec::with_capacity(n as usize);
    for _ in 0..n {
        let h: [u8; 32] = raw
            .get(pos..pos + 32)
            .and_then(|x| x.try_into().ok())
            .ok_or_else(|| bad("truncated branch"))?;
        chain_branch.push(h);
        pos += 32;
    }
    let chain_index = u32::from_le_bytes(
        raw.get(pos..pos + 4)
            .and_then(|x| x.try_into().ok())
            .ok_or_else(|| bad("truncated index"))?,
    );
    pos += 4;
    let parent_header = raw.get(pos..).ok_or_else(|| bad("missing header"))?.to_vec();
    if parent_header.len() != 80 {
        // The Namecoin blob can only ever carry an 80-byte header — that is the
        // shape of the format, not a limit we chose. A Kaspa parent (variable
        // length, 56 parent levels on mainnet, and a coinbase that is not a
        // legacy bitcoin transaction) cannot be expressed in it at all, so say
        // so instead of leaving a miner to guess from a byte count.
        if algo == "kaspa" {
            return Err(bad(
                "a kaspa parent cannot be submitted in the Namecoin hex blob                  (it carries only an 80-byte header and a legacy coinbase) —                  submit the JSON object form instead:                  {parent_algo:\"kaspa\", parent_header, parent_coinbase,                  coinbase_branch, chain_branch, chain_index}",
            ));
        }
        return Err(bad("parent header must be 80 bytes in the blob form"));
    }
    Ok(AuxPow {
        parent_algo: algo.to_string(),
        parent_header,
        parent_coinbase: coinbase,
        coinbase_branch,
        chain_branch,
        chain_index,
    })
}

// ================================================================================================
// Explorer API (GET endpoints on the aux/work listener)
// ================================================================================================

fn jhash(h: &[u8; 32]) -> String {
    display_hash(h)
}

/// Explorer lookup index, built INCREMENTALLY and cached for the process
/// lifetime. The old per-request full rebuild re-hashed every transaction in
/// the chain (ML-DSA txs are ~13 KB, txid() hashes the serialization), which
/// grew to ~45 s per request by height 36k and took the whole site down.
/// Now each request only indexes blocks appended since the last one.
struct ExplorerIndex {
    /// Number of blocks indexed so far.
    height: usize,
    /// Hash of the last indexed block — a mismatch means a reorg replaced
    /// history under us, so the whole index is rebuilt from genesis.
    last_hash: [u8; 32],
    /// (txid, vout) → (recipient, amount) for every historical output.
    outpoints: HashMap<(blockle_core::Hash32, u32), (Address, u64)>,
    /// display txid → (block height, tx index) for O(1) /explorer/tx.
    txloc: HashMap<String, (usize, usize)>,
}

static EXPLORER_INDEX: std::sync::OnceLock<Mutex<ExplorerIndex>> = std::sync::OnceLock::new();

fn explorer_index(chain: &Chain) -> std::sync::MutexGuard<'static, ExplorerIndex> {
    let m = EXPLORER_INDEX.get_or_init(|| {
        Mutex::new(ExplorerIndex { height: 0, last_hash: [0; 32], outpoints: HashMap::new(), txloc: HashMap::new() })
    });
    let mut g = m.lock().unwrap();
    // Reorg / restart safety: if the chain shrank, or the block we indexed up
    // to is no longer at that height, rebuild from scratch.
    let stale = g.height > chain.blocks.len()
        || (g.height > 0
            && chain
                .blocks
                .get(g.height - 1)
                .map(|b| b.header.hash() != g.last_hash)
                .unwrap_or(true));
    if stale {
        g.height = 0;
        g.outpoints.clear();
        g.txloc.clear();
    }
    for h in g.height..chain.blocks.len() {
        let b = &chain.blocks[h];
        for (ti, tx) in b.transactions.iter().enumerate() {
            let txid = tx.txid();
            for (vout, o) in tx.outputs.iter().enumerate() {
                g.outpoints.insert((txid, vout as u32), (o.recipient, o.amount));
            }
            g.txloc.insert(jhash(&txid), (h, ti));
        }
    }
    g.height = chain.blocks.len();
    if let Some(b) = chain.blocks.last() {
        g.last_hash = b.header.hash();
    }
    g
}

fn tx_kind(tx: &blockle_core::Transaction) -> &'static str {
    if tx.is_coinbase() {
        "coinbase"
    } else if tx.shielded.is_some() {
        "shielded"
    } else if tx.contract.is_some() {
        "contract"
    } else {
        "transfer"
    }
}

fn tx_json(
    chain: &Chain,
    idx: &HashMap<(blockle_core::Hash32, u32), (Address, u64)>,
    tx: &blockle_core::Transaction,
    height: Option<u64>,
    time: Option<u32>,
) -> Value {
    let txid = tx.txid();
    let inputs: Vec<Value> = tx
        .inputs
        .iter()
        .map(|i| {
            let resolved = idx.get(&(i.prev.txid, i.prev.vout));
            json!({
                "prev_txid": jhash(&i.prev.txid),
                "prev_vout": i.prev.vout,
                "address": resolved.map(|(a, _)| encode_address(a)),
                "amount": resolved.map(|(_, v)| *v),
            })
        })
        .collect();
    let outputs: Vec<Value> = tx
        .outputs
        .iter()
        .enumerate()
        .map(|(vout, o)| {
            json!({
                "vout": vout,
                "address": encode_address(&o.recipient),
                "amount": o.amount,
            })
        })
        .collect();
    let in_total: u64 = tx
        .inputs
        .iter()
        .filter_map(|i| idx.get(&(i.prev.txid, i.prev.vout)).map(|(_, v)| *v))
        .sum();
    let out_total: u64 = tx.outputs.iter().map(|o| o.amount).sum();
    let fee = if tx.is_coinbase() || tx.shielded.is_some() {
        None
    } else {
        in_total.checked_sub(out_total)
    };
    let confirmations = height
        .and_then(|h| chain.height().map(|tip| tip - h + 1));
    json!({
        "txid": jhash(&txid),
        "kind": tx_kind(tx),
        "block_height": height,
        "time": time,
        "confirmations": confirmations,
        "inputs": inputs,
        "outputs": outputs,
        "total_out": out_total,
        "fee": fee,
        "shielded": tx.shielded.as_ref().map(|b| json!({
            "spends": b.spends.len(),
            "outputs": b.outputs.len(),
            "hidden_transfers": b.transfers.len(),
            "note": "amounts in the shielded pool are not visible on chain",
        })),
        "contract": tx.contract.is_some(),
        "size": tx.serialized_size(),
    })
}

fn block_summary(chain: &Chain, height: usize, b: &Block) -> Value {
    let reward: u64 = b.transactions[0].outputs.iter().map(|o| o.amount).sum();
    json!({
        "height": height,
        "hash": jhash(&b.header.hash()),
        "time": b.header.time,
        "lane": Chain::lane_of(b),
        "difficulty": blockle_pow::difficulty::difficulty_from_bits(b.header.bits, chain.params.pow_limit),
        "txs": b.transactions.len(),
        "reward": reward,
        "miner": b.transactions[0].outputs.first().map(|o| encode_address(&o.recipient)),
        "size": b.serialized_size(),
    })
}

/// Explorer requests do not clone the chain, and no longer need a cache to
/// avoid it.
///
/// `Node::snapshot()` used to deep-copy the whole chain, so the explorer kept
/// a background thread that refreshed one shared copy every 15 s and served
/// every request from it — accepting 15 s of staleness to keep a multi-hundred-MB
/// memcpy off the request path. The chain now lives behind an Arc, so a
/// snapshot is a pointer clone: the cache bought nothing but staleness, and
/// the refresher churned a full chain copy every 15 s for nobody. Both are
/// gone, and the explorer reads the live tip.
fn explorer_get(node: &Arc<Node>, path: &str) -> (&'static str, String) {
    let (chain, mempool) = node.snapshot();
    let (chain, mempool) = (&chain, &mempool);
    let ok = |v: Value| ("200 OK", v.to_string());
    let err404 = |m: &str| ("404 Not Found", json!({"error": m}).to_string());
    let (route, query) = path.split_once('?').unwrap_or((path, ""));
    let qget = |k: &str| {
        query
            .split('&')
            .find_map(|kv| kv.split_once('=').filter(|(key, _)| *key == k).map(|(_, v)| v))
    };

    match route {
        "/explorer/stats" => {
            let supply: u64 = chain
                .blocks
                .iter()
                .map(|b| b.transactions[0].outputs.iter().map(|o| o.amount).sum::<u64>())
                .sum();
            let lanes: Vec<Value> = chain
                .lanes()
                .iter()
                .map(|lane| {
                    let blocks: Vec<(usize, &Block)> = chain
                        .blocks
                        .iter()
                        .enumerate()
                        .filter(|(_, b)| Chain::lane_of(b) == *lane)
                        .map(|(h, b)| (h, &**b))
                        .collect();
                    let avg_interval = if blocks.len() >= 2 {
                        let times: Vec<i64> =
                            blocks.iter().map(|(_, b)| b.header.time as i64).collect();
                        Some((times.last().unwrap() - times.first().unwrap()) / (times.len() as i64 - 1).max(1))
                    } else {
                        None
                    };
                    let nb = chain.next_bits_for_at(lane, now_unix() as i64);
                    json!({
                        "lane": lane,
                        "blocks": blocks.len(),
                        "next_bits": format!("{:08x}", nb),
                        "difficulty": blockle_pow::difficulty::difficulty_from_bits(nb, chain.params.pow_limit),
                        "last_block_height": blocks.last().map(|(h, _)| h),
                        "avg_interval_secs": avg_interval,
                    })
                })
                .collect();
            ok(json!({
                "name": chain.params.name,
                "ticker": chain.params.ticker,
                "height": chain.height(),
                "tip": chain.blocks.last().map(|b| json!({
                    "hash": jhash(&b.header.hash()), "time": b.header.time})),
                "supply": supply,
                "premine": chain.params.premine,
                "mined": supply.saturating_sub(chain.params.premine),
                "subsidy": chain.params.block_subsidy(chain.blocks.len() as u64),
                "halving_interval": chain.params.halving_interval,
                "utxos": chain.utxos.len(),
                "mempool": mempool.len(),
                "lanes": lanes,
            }))
        }
        "/explorer/blocks" => {
            let tip = chain.blocks.len().saturating_sub(1);
            let from: usize = qget("from").and_then(|v| v.parse().ok()).unwrap_or(tip);
            let limit: usize = qget("limit").and_then(|v| v.parse().ok()).unwrap_or(25).min(50);
            let from = from.min(tip);
            let blocks: Vec<Value> = (0..=from)
                .rev()
                .take(limit)
                .filter_map(|h| chain.blocks.get(h).map(|b| block_summary(&chain, h, b)))
                .collect();
            ok(json!({"tip": tip, "from": from, "blocks": blocks}))
        }
        p if p.starts_with("/explorer/block/") => {
            let id = &p["/explorer/block/".len()..];
            let found = if let Ok(h) = id.parse::<usize>() {
                chain.blocks.get(h).map(|b| (h, b))
            } else {
                chain
                    .blocks
                    .iter()
                    .enumerate()
                    .find(|(_, b)| jhash(&b.header.hash()) == id)
            };
            let Some((height, b)) = found else { return err404("no such block") };
            let g = explorer_index(&chain);
            let txs: Vec<Value> = b
                .transactions
                .iter()
                .map(|t| tx_json(&chain, &g.outpoints, t, Some(height as u64), Some(b.header.time)))
                .collect();
            let aux = b.aux_pow.as_ref().map(|a| json!({
                "parent_algo": a.parent_algo,
                "parent_header_size": a.parent_header.len(),
                "parent_pow_hash": blockle_pow::parent::pow_hash(&a.parent_algo, &a.parent_header)
                    .map(|h| jhash(&h)),
                "chain_index": a.chain_index,
                "commitment_tree_depth": a.chain_branch.len(),
            }));
            ok(json!({
                "height": height,
                "hash": jhash(&b.header.hash()),
                "prev_hash": jhash(&b.header.prev_hash),
                "merkle_root": jhash(&b.header.merkle_root),
                "time": b.header.time,
                "bits": format!("{:08x}", b.header.bits),
                "difficulty": blockle_pow::difficulty::difficulty_from_bits(b.header.bits, chain.params.pow_limit),
                "nonce": hex::encode(b.header.nonce),
                "solution_bytes": b.header.solution.len(),
                "lane": Chain::lane_of(b),
                "aux_pow": aux,
                "size": b.serialized_size(),
                "confirmations": chain.height().map(|t| t - height as u64 + 1),
                "txs": txs,
            }))
        }
        p if p.starts_with("/explorer/tx/") => {
            let id = &p["/explorer/tx/".len()..];
            let g = explorer_index(&chain);
            if let Some(&(h, ti)) = g.txloc.get(id) {
                if let Some(b) = chain.blocks.get(h) {
                    if let Some(tx) = b.transactions.get(ti) {
                        return ok(json!({
                            "block_hash": jhash(&b.header.hash()),
                            "tx": tx_json(&chain, &g.outpoints, tx, Some(h as u64), Some(b.header.time)),
                        }));
                    }
                }
            }
            for tx in mempool {
                if jhash(&tx.txid()) == id {
                    return ok(json!({
                        "block_hash": null,
                        "tx": tx_json(&chain, &g.outpoints, tx, None, None),
                    }));
                }
            }
            err404("no such transaction")
        }
        p if p.starts_with("/explorer/address/") => {
            let addr_s = &p["/explorer/address/".len()..];
            let Ok(addr) = decode_address(addr_s) else { return err404("bad address") };
            let g = explorer_index(&chain);
            let idx = &g.outpoints;
            let mut history = Vec::new();
            let mut received = 0u64;
            let mut sent = 0u64;
            for (h, b) in chain.blocks.iter().enumerate() {
                for tx in &b.transactions {
                    let got: u64 = tx
                        .outputs
                        .iter()
                        .filter(|o| o.recipient == addr)
                        .map(|o| o.amount)
                        .sum();
                    let spent: u64 = tx
                        .inputs
                        .iter()
                        .filter_map(|i| idx.get(&(i.prev.txid, i.prev.vout)))
                        .filter(|(a, _)| *a == addr)
                        .map(|(_, v)| *v)
                        .sum();
                    if got == 0 && spent == 0 {
                        continue;
                    }
                    received += got;
                    sent += spent;
                    history.push(json!({
                        "txid": jhash(&tx.txid()),
                        "height": h,
                        "time": b.header.time,
                        "kind": tx_kind(tx),
                        "net": got as i128 - spent as i128,
                    }));
                }
            }
            let cut = history.len().saturating_sub(100);
            ok(json!({
                "address": addr_s,
                "balance": chain.balance(&addr),
                "utxos": chain.utxos.values().filter(|e| e.output.recipient == addr).count(),
                "total_received": received,
                "total_sent": sent,
                "tx_count": history.len(),
                "history": history.split_off(cut).into_iter().rev().collect::<Vec<_>>(),
            }))
        }
        p if p.starts_with("/explorer/utxos/") => {
            let addr_s = &p["/explorer/utxos/".len()..];
            let Ok(addr) = decode_address(addr_s) else { return err404("bad address") };
            // Spendable (mature) outputs, so a light wallet can build inputs.
            // txid is RAW hex (not display-reversed) so it round-trips straight
            // back into an OutPoint when the wallet rebuilds the transaction.
            //
            // THE MEMPOOL IS INCLUDED, and that is what lets a phone wallet
            // make a second payment without being updated. This served
            // confirmed outputs and did not subtract the ones the mempool had
            // already spent, so after one send a wallet would faithfully
            // rebuild a transaction spending its own pending input — which the
            // node then rejected as a double-spend. Meanwhile the change from
            // that first send, the only money it had left, was not listed at
            // all. Both halves are fixed by serving the pending view.
            //
            // `confirmations` is per-entry so a wallet CAN tell settled funds
            // from its own pending change; `spendable` stays the confirmed
            // total so any balance already drawn from it does not jump. Both
            // are additions — a client reading txid/vout/amount is unaffected.
            let entries = blockle_chain::spendable_with_pending(&chain, &mempool, &addr);
            let settled: u64 = entries
                .iter()
                .filter(|(_, _, c)| *c)
                .map(|(_, e, _)| e.output.amount)
                .sum();
            let pending_total: u64 = entries
                .iter()
                .filter(|(_, _, c)| !*c)
                .map(|(_, e, _)| e.output.amount)
                .sum();
            let utxos: Vec<Value> = entries
                .iter()
                .map(|(op, e, confirmed)| {
                    json!({
                        "txid": hex::encode(op.txid),
                        "vout": op.vout,
                        "amount": e.output.amount,
                        "confirmations": if *confirmed { 1 } else { 0 },
                        "unconfirmed": !*confirmed,
                    })
                })
                .collect();
            ok(json!({
                "address": addr_s,
                "spendable": settled,
                "pending": pending_total,
                "fundable": settled + pending_total,
                "count": utxos.len(),
                "utxos": utxos,
            }))
        }
        p if p.starts_with("/explorer/nfts/") => {
            // BLOCK-721 tokens currently owned by an address, derived from the
            // on-chain Transfer events. contract + tokenId are RAW hex so they
            // round-trip straight into contract calls (ownerOf/transfer).
            let addr_s = &p["/explorer/nfts/".len()..];
            let Ok(addr) = decode_address(addr_s) else { return err404("bad address") };
            let nfts: Vec<Value> = chain
                .nfts_of(&addr)
                .into_iter()
                .map(|(contract, id)| {
                    json!({
                        "contract": hex::encode(contract),
                        "tokenId": hex::encode(id),
                    })
                })
                .collect();
            ok(json!({
                "address": addr_s,
                "count": nfts.len(),
                "nfts": nfts,
            }))
        }
        "/explorer/peers" => {
            let peers: Vec<Value> = node
                .peer_list()
                .into_iter()
                .map(|(id, listen, src)| json!({ "id": id, "address": listen, "ip": src }))
                .collect();
            ok(json!({ "count": peers.len(), "known": node.known_addr_count(), "peers": peers }))
        }
        "/explorer/richlist" => {
            let mut bal: HashMap<blockle_core::keys::Address, u64> = HashMap::new();
            for e in chain.utxos.values() {
                *bal.entry(e.output.recipient).or_insert(0) += e.output.amount;
            }
            let supply: u64 = chain
                .blocks
                .iter()
                .map(|b| b.transactions[0].outputs.iter().map(|o| o.amount).sum::<u64>())
                .sum();
            let holders = bal.len();
            let mut v: Vec<(blockle_core::keys::Address, u64)> = bal.into_iter().collect();
            v.sort_by(|a, b| b.1.cmp(&a.1));
            v.truncate(100);
            let rows: Vec<Value> = v
                .iter()
                .enumerate()
                .map(|(i, (addr, amt))| {
                    json!({
                        "rank": i + 1,
                        "address": encode_address(addr),
                        "balance": amt,
                        "pct": if supply > 0 { *amt as f64 / supply as f64 * 100.0 } else { 0.0 },
                    })
                })
                .collect();
            ok(json!({ "count": rows.len(), "supply": supply, "holders": holders, "richlist": rows }))
        }
        // ---- Blockle Intelligence (subnets / neurons / emission) ----
        "/explorer/intel" => {
            let it = &chain.intel;
            let subnets: Vec<Value> = it
                .subnets
                .iter()
                .map(|s| {
                    let miners = it.neurons.iter().filter(|n| n.subnet_id == s.id && n.role == 0 && n.active).count();
                    let vals = it.neurons.iter().filter(|n| n.subnet_id == s.id && n.role == 1 && n.active).count();
                    let bond: u64 = it.neurons.iter().filter(|n| n.subnet_id == s.id && n.active).map(|n| n.bond).sum();
                    json!({ "id": s.id, "tier": s.tier, "miners": miners, "validators": vals,
                            "total_bond": bond, "created_height": s.created_height })
                })
                .collect();
            ok(json!({
                "active": chain.height().map(|h| h >= chain.params.intel_activation_height).unwrap_or(false),
                "activation_height": chain.params.intel_activation_height,
                "unbond_height": chain.params.intel_unbond_height,
                "unbond_active": chain.height().map(|h| h >= chain.params.intel_unbond_height).unwrap_or(false),
                "height": chain.height(),
                "last_epoch_seed": hex::encode(it.last_epoch_seed),
                "alpha_bps": chain.params.intel_alpha_bps,
                "epoch_len": chain.params.intel_epoch_len,
                "pool": it.pool,
                "subnet_count": it.subnets.len(),
                "neuron_count": it.neurons.len(),
                "subnets": subnets,
            }))
        }
        p if p.starts_with("/explorer/intel/subnet/") => {
            let id_s = &p["/explorer/intel/subnet/".len()..];
            match id_s.parse::<u32>().ok().and_then(|id| chain.intel.subnet(id).map(|s| (id, s.clone()))) {
                Some((id, s)) => {
                    let neurons: Vec<Value> = chain
                        .intel
                        .neurons
                        .iter()
                        .filter(|n| n.subnet_id == id)
                        .map(|n| json!({ "uid": n.uid, "role": n.role, "owner": encode_address(&n.owner),
                                         "bond": n.bond, "registered_height": n.registered_height, "active": n.active }))
                        .collect();
                    ok(json!({ "id": id, "tier": s.tier, "created_height": s.created_height, "neurons": neurons }))
                }
                None => err404("unknown subnet"),
            }
        }
        p if p.starts_with("/explorer/intel/neuron/") => {
            let addr_s = &p["/explorer/intel/neuron/".len()..];
            match decode_address(addr_s) {
                Ok(addr) => {
                    let mine: Vec<Value> = chain
                        .intel
                        .neurons
                        .iter()
                        .filter(|n| n.owner == addr)
                        .map(|n| json!({ "subnet_id": n.subnet_id, "uid": n.uid, "role": n.role, "bond": n.bond, "active": n.active }))
                        .collect();
                    let claimable = chain.intel.emission_ledger.get(&addr).copied().unwrap_or(0);
                    ok(json!({ "address": addr_s, "neurons": mine, "claimable_emission": claimable }))
                }
                Err(_) => err404("bad address"),
            }
        }
        "/explorer/mempool" => {
            let g = explorer_index(&chain);
            let txs: Vec<Value> = mempool
                .iter()
                .map(|t| tx_json(&chain, &g.outpoints, t, None, None))
                .collect();
            ok(json!({"count": txs.len(), "txs": txs}))
        }
        p if p.starts_with("/explorer/search/") => {
            let q = p["/explorer/search/".len()..].trim().to_string();
            if q.chars().all(|c| c.is_ascii_digit()) && !q.is_empty() {
                if chain.blocks.len() > q.parse::<usize>().unwrap_or(usize::MAX) {
                    return ok(json!({"type": "block", "id": q}));
                }
                return err404("no block at that height");
            }
            if q.starts_with("block1") {
                if decode_address(&q).is_ok() {
                    return ok(json!({"type": "address", "id": q}));
                }
                return err404("bad address");
            }
            if q.len() == 64 && q.chars().all(|c| c.is_ascii_hexdigit()) {
                if chain.blocks.iter().any(|b| jhash(&b.header.hash()) == q) {
                    return ok(json!({"type": "block", "id": q}));
                }
                let is_tx = chain
                    .blocks
                    .iter()
                    .flat_map(|b| b.transactions.iter())
                    .chain(mempool.iter())
                    .any(|t| jhash(&t.txid()) == q);
                if is_tx {
                    return ok(json!({"type": "tx", "id": q}));
                }
                return err404("no block or transaction with that hash");
            }
            err404("unrecognized query (height, hash, txid, or block1… address)")
        }

        // Shielded light-client sync feed. A mobile wallet has no full node, so
        // it pulls (a) every note-tree leaf (ordered commitments) + the current
        // anchor — to build Merkle branches for spend proofs — and (b) every
        // shielded transfer's {commitment, memo} so it can trial-decrypt the
        // memos it can open. No secrets are exposed (memos are ciphertext; only
        // the holder of the matching ML-KEM key can open them). The engine is
        // blockle-shielded-wallet / blockle-shielded-ffi on the device.
        // NOTE: returns the full set; paginate by height for a long chain.
        "/explorer/shielded/sync" => {
            let leaves: Vec<String> = chain.note_leaves.iter().map(hex::encode).collect();
            let anchor = if chain.note_leaves.is_empty() {
                String::new()
            } else {
                match blockle_zk::NoteTree::from_leaves(&chain.note_leaves) {
                    Ok(tree) => hex::encode(tree.root()),
                    Err(_) => return err404("note tree unavailable"),
                }
            };
            let mut notes: Vec<Value> = Vec::new();
            for b in &chain.blocks {
                for tx in &b.transactions {
                    if let Some(sb) = &tx.shielded {
                        for t in &sb.transfers {
                            if t.memo.is_empty() {
                                continue;
                            }
                            notes.push(json!({
                                "commitment": hex::encode(t.commitment1),
                                "memo": hex::encode(&t.memo),
                            }));
                        }
                    }
                }
            }
            ok(json!({
                "height": chain.blocks.len() as u64,
                "anchor": anchor,
                "leafCount": leaves.len(),
                "leaves": leaves,
                "notes": notes,
            }))
        }

        _ => err404("unknown endpoint"),
    }
}

#[cfg(test)]
mod aux_prune_tests {
    use super::prune_pending;
    use std::collections::HashMap;

    // Regression tests for the createauxblock pending-work eviction bug:
    // under a lane churning at minimum difficulty (a block per share), the old
    // arbitrary HashMap eviction could drop the work a miner was about to
    // submit -> "unknown aux work (expired?)" (shears.co.uk, 1467 in a row).
    // The map value here is a stand-in (tip_tag, seq) so we exercise the exact
    // eviction algorithm without constructing full Blocks.

    #[test]
    fn fifo_evicts_oldest_keeps_newest() {
        let mut p: HashMap<String, (u64, u64)> = HashMap::new();
        // 257 jobs on the SAME tip (tag 1), seq = insertion order 0..=256.
        for i in 0..=256u64 {
            p.insert(format!("h{i}"), (1, i));
        }
        prune_pending(&mut p, 256, |v| v.0 == 1, |v| v.1);
        assert_eq!(p.len(), 256, "capped to 256");
        // Only one over cap -> the single OLDEST (seq 0) is evicted...
        assert!(!p.contains_key("h0"), "oldest work must be evicted");
        // ...and the most-recently-handed-out work is retained (the old bug).
        assert!(p.contains_key("h256"), "newest work must be retained");
        assert!(p.contains_key("h1"), "second-oldest retained");
    }

    #[test]
    fn heavy_churn_evicts_only_the_oldest_block() {
        let mut p: HashMap<String, (u64, u64)> = HashMap::new();
        for i in 0..400u64 {
            p.insert(format!("h{i}"), (7, i));
        }
        prune_pending(&mut p, 256, |v| v.0 == 7, |v| v.1);
        assert_eq!(p.len(), 256);
        // The 144 oldest (seq 0..143) are gone; the 256 newest (144..399) stay.
        assert!(!p.contains_key("h143"), "old work evicted");
        assert!(p.contains_key("h144"), "boundary newest-256 retained");
        assert!(p.contains_key("h399"), "freshest work retained");
    }

    #[test]
    fn new_tip_clears_stale_lane_work() {
        let mut p: HashMap<String, (u64, u64)> = HashMap::new();
        for i in 0..10u64 {
            p.insert(format!("old{i}"), (1, i)); // old tip
        }
        for i in 0..3u64 {
            p.insert(format!("new{i}"), (2, 100 + i)); // current tip
        }
        // Prune against the current tip (tag 2): all old-tip work is dropped.
        prune_pending(&mut p, 256, |v| v.0 == 2, |v| v.1);
        assert_eq!(p.len(), 3, "all stale old-tip work cleared on new tip");
        assert!(p.keys().all(|k| k.starts_with("new")));
    }
}

#[cfg(test)]
mod aux_wire_tests {
    use super::*;

    // ── createauxblock payouts ───────────────────────────────────────────────

    fn addr_s(tag: u8) -> String {
        encode_address(&[tag; 32])
    }

    #[test]
    fn a_single_address_is_the_whole_reward() {
        let got = aux_payouts(Some(&json!(addr_s(1)))).unwrap().unwrap();
        assert_eq!(got, vec![([1u8; 32], 10_000)]);
        assert_eq!(aux_payouts(None).unwrap(), None, "absent means the node wallet");
        assert_eq!(aux_payouts(Some(&Value::Null)).unwrap(), None);
    }

    #[test]
    fn a_99_1_split_is_read_in_order() {
        let got = aux_payouts(Some(&json!([[addr_s(1), 9900], [addr_s(2), 100]])))
            .unwrap()
            .unwrap();
        assert_eq!(got, vec![([1u8; 32], 9900), ([2u8; 32], 100)]);
    }

    /// Every malformed split is an ERROR. None of them may fall back to the
    /// node's wallet, which is what an unrecognised first parameter used to do.
    #[test]
    fn a_malformed_split_is_refused_not_defaulted() {
        let bad = [
            json!([]),
            json!([[addr_s(1), 9900]]),                        // sums to 9900
            json!([[addr_s(1), 9900], [addr_s(2), 200]]),      // sums to 10100
            json!([[addr_s(1), 10_000], [addr_s(2), 0]]),      // a zero share
            json!([[addr_s(1), 5000], [addr_s(1), 5000]]),     // same address twice
            json!([[addr_s(1), "9900"], [addr_s(2), 100]]),    // bps as a string
            json!([[addr_s(1), 9900, 1], [addr_s(2), 100]]),   // not a pair
            json!([["not-an-address", 9900], [addr_s(2), 100]]),
            json!([addr_s(1), addr_s(2)]),
            json!(42),
            json!({ "address": addr_s(1) }),
        ];
        for b in bad {
            assert!(aux_payouts(Some(&b)).is_err(), "must refuse {b}");
        }
        let many: Vec<Value> = (0..9u8).map(|i| json!([addr_s(i + 1), 1])).collect();
        assert!(aux_payouts(Some(&json!(many))).is_err(), "more than the cap");
    }

    // ── submitauxblock's JSON form ───────────────────────────────────────────

    fn sample_auxpow() -> AuxPow {
        AuxPow {
            parent_algo: "kaspa".into(),
            parent_header: vec![1, 2, 3, 0xff],
            parent_coinbase: vec![9, 8, 7],
            coinbase_branch: vec![[0xabu8; 32]],
            chain_branch: vec![],
            chain_index: 0,
        }
    }

    #[test]
    fn auxpow_is_read_as_byte_arrays() {
        let ap = sample_auxpow();
        let v = serde_json::to_value(&ap).unwrap();
        assert!(v["parent_header"].is_array());
        assert_eq!(auxpow_from_json(&v).unwrap(), ap);
    }

    #[test]
    fn auxpow_is_also_read_as_hex_strings() {
        let ap = sample_auxpow();
        let v = json!({
            "parent_algo": "kaspa",
            "parent_header": hex::encode(&ap.parent_header),
            "parent_coinbase": hex::encode(&ap.parent_coinbase),
            "coinbase_branch": [hex::encode(ap.coinbase_branch[0])],
            "chain_branch": [],
            "chain_index": 0,
        });
        assert_eq!(auxpow_from_json(&v).unwrap(), ap);
    }

    #[test]
    fn bad_auxpow_hex_names_the_field() {
        let mut v = serde_json::to_value(sample_auxpow()).unwrap();
        v["parent_coinbase"] = json!("not hex");
        let e = auxpow_from_json(&v).unwrap_err();
        assert!(e.contains("parent_coinbase"), "{e}");
        // A branch entry of the wrong length is still refused.
        let mut v = serde_json::to_value(sample_auxpow()).unwrap();
        v["coinbase_branch"] = json!(["abcd"]);
        assert!(auxpow_from_json(&v).is_err());
    }
}
