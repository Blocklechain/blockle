//! `blockle-triopool` — merge-mining pool front-end for one parent lane.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! ONE PROCESS IS ONE LANE
//! ──────────────────────────────────────────────────────────────────────────────
//! A lane is (one Kaspa-family parent) + (BLOCK). Run it twice for the trio:
//!
//! ```text
//!   --parent-ws 127.0.0.1:18110 --parent-prefix kaspa  --listen 0.0.0.0:3350
//!   --parent-ws 127.0.0.1:18210 --parent-prefix zkas   --listen 0.0.0.0:3351
//! ```
//!
//! They are separate processes rather than threads in one because a lane is
//! independently failable: a ZKas node resync must not stop KAS mining, and
//! systemd restarting one must not drop the other's miners.
//!
//! One solved header cannot win both parents — the PoW covers `pre_pow_hash`,
//! which commits to the parent set and merkle root, and those differ per chain.
//! See `blockle_node::trio` for the full reasoning. Each lane's share is worth
//! its own parent plus BLOCK.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! MODES
//! ──────────────────────────────────────────────────────────────────────────────
//! `--probe` builds exactly one job against the live nodes, prints what it
//! found, and exits non-zero on any failure. It is the thing to run first and
//! after any config change: it exercises the whole path that does not need a
//! miner — RPC reachability, sync state, address validity, the commitment
//! landing in the coinbase, canonical re-serialisation, and the merkle fold —
//! and it is the difference between "the pool is up" and "the pool is up and
//! the work it hands out is valid".
//!
//! Without `--probe` it polls, holding the current job and reporting changes.
//!
//! STRATUM IS NOT WIRED YET, AND THIS SAYS SO RATHER THAN PRETENDING.
//! `--listen` is accepted and recorded but nothing binds it. A pool that
//! accepted miner connections and silently discarded their shares would be
//! worse than one that is honestly not listening.

use std::thread::sleep;
use std::time::{Duration, Instant};

use blockle_node::trio;
use blockle_node::{httpc, wsc::WsClient};
use serde_json::{json, Value};

const RPC_TIMEOUT: Duration = Duration::from_secs(15);

struct Config {
    parent_ws: String,
    parent_prefix: String,
    parent_payout: String,
    block_http: String,
    block_payout: String,
    listen: Option<String>,
    poll: Duration,
    probe: bool,
}

fn usage() -> ! {
    eprintln!(
        "blockle-triopool — merge-mine BLOCK against a Kaspa-family parent

REQUIRED
  --parent-payout <addr>   kaspa:/zkas: address the parent block pays
  --block-payout <addr>    block1... address the BLOCK block pays

OPTIONS
  --parent-ws <host:port>  parent node JSON wRPC      [127.0.0.1:18110]
  --parent-prefix <p>      kaspa | zkas               [kaspa]
  --block-http <host:port> BLOCK node --aux-http      [127.0.0.1:8445]
  --listen <host:port>     stratum (NOT YET SERVED)
  --poll <secs>            job refresh interval       [5]
  --probe                  build one job, report, exit"
    );
    std::process::exit(2);
}

fn parse_args() -> Config {
    let mut c = Config {
        parent_ws: "127.0.0.1:18110".into(),
        parent_prefix: "kaspa".into(),
        parent_payout: String::new(),
        block_http: "127.0.0.1:8445".into(),
        block_payout: String::new(),
        listen: None,
        poll: Duration::from_secs(5),
        probe: false,
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    // A flag's value is `args[i + 1]`, fetched explicitly rather than through a
    // closure: a closure capturing `i` mutably cannot coexist with the match
    // that reads `args[i]`.
    let value = |i: usize| -> String {
        match args.get(i + 1) {
            Some(v) if !v.starts_with("--") => v.clone(),
            // A missing value, or the next flag where a value should be, is a
            // typo that would otherwise mine to an empty address.
            _ => {
                eprintln!("{} needs a value", args[i]);
                usage()
            }
        }
    };
    let mut i = 0;
    while i < args.len() {
        let mut took_value = true;
        match args[i].as_str() {
            "--parent-ws" => c.parent_ws = value(i),
            "--parent-prefix" => c.parent_prefix = value(i),
            "--parent-payout" => c.parent_payout = value(i),
            "--block-http" => c.block_http = value(i),
            "--block-payout" => c.block_payout = value(i),
            "--listen" => c.listen = Some(value(i)),
            "--poll" => {
                c.poll = Duration::from_secs(value(i).parse().unwrap_or_else(|_| usage()))
            }
            "--probe" => {
                c.probe = true;
                took_value = false;
            }
            "-h" | "--help" => usage(),
            other => {
                eprintln!("unknown flag {other}");
                usage();
            }
        }
        i += if took_value { 2 } else { 1 };
    }
    if c.parent_payout.is_empty() || c.block_payout.is_empty() {
        eprintln!("--parent-payout and --block-payout are required");
        usage();
    }
    // Catch the swap early. The prefix is in the address and in the flag, and
    // mining a whole job to the wrong chain's address is a silent loss.
    if !c.parent_payout.starts_with(&format!("{}:", c.parent_prefix)) {
        eprintln!(
            "--parent-payout {} does not carry the {}: prefix",
            c.parent_payout, c.parent_prefix
        );
        std::process::exit(2);
    }
    c
}

/// One JSON wRPC round trip to a kaspad.
///
/// A fresh connection per call. kaspad holds a subscription-capable session on
/// each socket, and a long-lived one would have to multiplex notifications
/// against responses; a template fetch every few seconds does not justify that.
fn parent_rpc(cfg: &Config, method: &str, params: Value) -> Result<Value, String> {
    let mut ws = WsClient::connect(&cfg.parent_ws, RPC_TIMEOUT)?;
    ws.send_text(&json!({ "id": 1, "method": method, "params": params }).to_string())?;
    let raw = ws.recv_text()?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| format!("{method}: bad JSON: {e}"))?;
    // kaspad answers {"id","method","params":<result>} on success and carries
    // an "error" object otherwise. The result lives under "params", NOT
    // "result" — a detail that costs an afternoon if assumed.
    if let Some(e) = v.get("error") {
        if !e.is_null() {
            return Err(format!("{method}: {e}"));
        }
    }
    v.get("params")
        .cloned()
        .ok_or_else(|| format!("{method}: no params in reply"))
}

/// One JSON-RPC round trip to the BLOCK node's `--aux-http`.
fn block_rpc(cfg: &Config, method: &str, params: Value) -> Result<Value, String> {
    let url = format!("http://{}/", cfg.block_http);
    let body = json!({ "id": 1, "method": method, "params": params }).to_string();
    let raw = httpc::post_json(&url, body.as_bytes())
        .map_err(|e| format!("{method}: {e}"))?;
    let v: Value = serde_json::from_slice(&raw)
        .map_err(|e| format!("{method}: bad JSON: {e}"))?;
    if let Some(e) = v.get("error") {
        if !e.is_null() {
            return Err(format!("{method}: {e}"));
        }
    }
    v.get("result")
        .cloned()
        .ok_or_else(|| format!("{method}: no result in reply"))
}

/// What one refresh produced.
struct Snapshot {
    block_hash: String,
    block_height: u64,
    block_bits: u32,
    parent_daa: u64,
    parent_bits: u32,
    payload_len: usize,
    txs: usize,
}

/// Ask BLOCK for aux work, ask the parent for a template committing to it, and
/// check the result the way consensus will.
fn refresh(cfg: &Config) -> Result<Snapshot, String> {
    // The lane is "kaspa": that is the parent-algorithm name, and it retargets
    // on the shared kheavyhash lane. Asking for "kheavyhash" instead yields a
    // DIFFERENT, synthetic-80-byte-parent lane whose work no Kaspa header can
    // ever satisfy.
    let aux = block_rpc(
        cfg,
        "createauxblock",
        json!([cfg.block_payout, "kaspa"]),
    )?;
    let block_hash = aux
        .get("hash")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no hash")?
        .to_string();
    let block_height = aux.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
    let bits_hex = aux
        .get("bits")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no bits")?;
    let block_bits = u32::from_str_radix(bits_hex, 16)
        .map_err(|_| format!("createauxblock: bad bits {bits_hex}"))?;

    let hash_bytes: [u8; 32] = hex::decode(&block_hash)
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b.as_slice()).ok())
        .ok_or("createauxblock: hash is not 32 bytes")?;

    // `extraData` is a BYTE ARRAY on this transport. Sending the ASCII as a
    // JSON string is a "request deserialization error" with no hint which
    // field is at fault.
    let tag: Vec<u8> = trio::commitment_for_hash(&hash_bytes).into_bytes();
    let template = parent_rpc(
        cfg,
        "getBlockTemplate",
        json!({ "payAddress": cfg.parent_payout, "extraData": tag }),
    )?;

    if template.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
        return Err("parent node is NOT synced; its templates would be orphans".into());
    }

    let header = template
        .get("block")
        .and_then(|b| b.get("header"))
        .ok_or("template has no header")?;
    let parent_daa = header.get("daaScore").and_then(|v| v.as_u64()).unwrap_or(0);
    let parent_bits = header.get("bits").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
    let txs = template
        .get("block")
        .and_then(|b| b.get("transactions"))
        .and_then(|t| t.as_array())
        .map(|a| a.len())
        .unwrap_or(0);

    // The real validation: parse the template exactly as the engine will, and
    // confirm the commitment is present and the coinbase folds to the root.
    // `build_job` does both; it needs a Block, which this process does not
    // have (the BLOCK node holds it against the returned hash), so the same
    // two checks are run directly here.
    let parent_header = trio::header_from_template(header)?;
    let cb_json = template
        .get("block")
        .and_then(|b| b.get("transactions"))
        .and_then(|t| t.get(0))
        .ok_or("template has no coinbase")?;
    let parent_coinbase = trio::coinbase_from_template(cb_json)?;
    let payload_len = parent_coinbase.payload.len();

    match blockle_pow::kaspa::find_block_commitment(&parent_coinbase.payload) {
        Some(got) if got == hash_bytes => {}
        Some(_) => return Err("template commits a different BLOCK header".into()),
        None => {
            return Err(
                "no BLK1 commitment in the template coinbase — extraData did not survive".into(),
            )
        }
    }
    if txs != 1 {
        return Err(format!(
            "parent template carries {txs} transactions; this engine handles coinbase-only blocks"
        ));
    }
    if !blockle_pow::kaspa::coinbase_is_in_block(&parent_header, &parent_coinbase, &[]) {
        return Err("coinbase does not fold to the template's hash_merkle_root".into());
    }
    // And the header we would publish must be re-parseable by the network.
    if blockle_pow::kaspa::parse_header(&parent_header.encode()).is_none() {
        return Err("re-serialised parent header is not canonical".into());
    }

    Ok(Snapshot {
        block_hash,
        block_height,
        block_bits,
        parent_daa,
        parent_bits,
        payload_len,
        txs,
    })
}

fn main() {
    let cfg = parse_args();
    let lane = cfg.parent_prefix.to_uppercase();

    println!(
        "[triopool:{lane}] parent={} ({}) block={} poll={}s",
        cfg.parent_ws,
        cfg.parent_prefix,
        cfg.block_http,
        cfg.poll.as_secs()
    );
    if let Some(l) = &cfg.listen {
        println!("[triopool:{lane}] NOTE: --listen {l} is recorded but stratum is NOT served yet");
    }

    if cfg.probe {
        match refresh(&cfg) {
            Ok(s) => {
                println!(
                    "[triopool:{lane}] OK  BLOCK height={} bits={:08x} hash={}",
                    s.block_height, s.block_bits, s.block_hash
                );
                println!(
                    "[triopool:{lane}] OK  parent daa={} bits={:08x} txs={} payload={}B",
                    s.parent_daa, s.parent_bits, s.txs, s.payload_len
                );
                println!(
                    "[triopool:{lane}] OK  commitment present, coinbase folds to the merkle root, header canonical"
                );
            }
            Err(e) => {
                eprintln!("[triopool:{lane}] PROBE FAILED: {e}");
                std::process::exit(1);
            }
        }
        return;
    }

    // Poll. A job is rebuilt whenever either chain moves on, which for Kaspa
    // (10 blocks per second) is every poll.
    let mut last = String::new();
    let mut fails = 0u32;
    loop {
        let started = Instant::now();
        match refresh(&cfg) {
            Ok(s) => {
                fails = 0;
                if s.block_hash != last {
                    println!(
                        "[triopool:{lane}] job  BLOCK h={} bits={:08x}  parent daa={}  ({:?})",
                        s.block_height,
                        s.block_bits,
                        s.parent_daa,
                        started.elapsed()
                    );
                    last = s.block_hash;
                }
            }
            Err(e) => {
                fails += 1;
                // Every failure is printed. A pool that quietly stops producing
                // valid work looks identical to one that is idle, and the whole
                // point of this loop is that the difference is visible.
                eprintln!("[triopool:{lane}] refresh failed ({fails}): {e}");
            }
        }
        sleep(cfg.poll);
    }
}
