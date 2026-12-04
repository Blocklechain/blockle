//! `blockle-triopool` — merge-mining stratum pool for one parent lane.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! ONE PROCESS IS ONE LANE
//! ──────────────────────────────────────────────────────────────────────────────
//! A lane is (one Kaspa-family parent) + (BLOCK). Run it twice for the trio:
//!
//! ```text
//!   --parent-ws 127.0.0.1:18110 --parent-prefix kaspa --listen 0.0.0.0:3350
//!   --parent-ws 127.0.0.1:18210 --parent-prefix zkas  --listen 0.0.0.0:3351
//! ```
//!
//! Separate processes rather than threads in one, because a lane is
//! independently failable: a ZKas resync must not stop KAS mining, and systemd
//! restarting one must not drop the other's miners.
//!
//! One solved header cannot win both parents — the PoW covers `pre_pow_hash`,
//! which commits to the parent set and the merkle root, and those differ per
//! chain. Each lane's share is worth its own parent plus BLOCK. See
//! `blockle_node::trio` for the reasoning.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! THREE THRESHOLDS, ONE HASH
//! ──────────────────────────────────────────────────────────────────────────────
//! Every submitted nonce is checked against three targets, and they are not
//! interchangeable:
//!
//!   SHARE   what the miner was told to beat. Accounting and hashrate only.
//!   PARENT  the Kaspa/ZKas header's own bits -> submit the parent block.
//!   BLOCK   the aux work's bits -> submit the auxpow.
//!
//! The share target MUST be the easiest of the three. A miner only reports
//! hashes that beat the share target, so a share target harder than BLOCK's
//! would silently discard BLOCK blocks the hardware actually found — a pool
//! that mines correctly and loses money, with no error anywhere. The share
//! target is therefore derived by shifting the EASIER of the two real targets
//! further easy, never by picking a number.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! WHAT IS AND IS NOT VERIFIED
//! ──────────────────────────────────────────────────────────────────────────────
//! Verified: the whole path from template to accepted share to submission, by
//! `--probe` against the live nodes and by a stratum client that really grinds
//! kHeavyHash (`tests/zz_trio_stratum.rs`).
//!
//! NOT verified: wire compatibility with specific ASIC firmware. The protocol
//! implemented here is the de-facto kaspa-stratum one (`mining.subscribe`,
//! `mining.authorize`, `mining.set_extranonce`, `mining.set_difficulty`,
//! `mining.notify` with the pre-pow as four little-endian u64 words,
//! `mining.submit`). Whether bzminer/lolMiner/IceRiver accept it can only be
//! established by one of them connecting, which is why `/info` reports share
//! and block counters: the first real miner is an experiment, and it should be
//! possible to see whether its shares are landing.

use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use blockle_node::trio;
use blockle_node::{httpc, wsc::WsClient};
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};
use blockle_pow::kaspa::{KaspaCoinbase, KaspaHeader};
use blockle_pow::U256;
use serde_json::{json, Value};

const RPC_TIMEOUT: Duration = Duration::from_secs(15);

/// How many past jobs stay submittable. A share arriving against the job
/// before last is normal (network latency plus the miner's own pipeline);
/// Kaspa moves at 10 blocks per second, so a few seconds is many jobs.
const JOB_HISTORY: usize = 64;

struct Config {
    parent_ws: String,
    parent_prefix: String,
    parent_payout: String,
    block_http: String,
    block_payout: String,
    listen: Option<String>,
    info_listen: Option<String>,
    poll: Duration,
    share_shift: u32,
    probe: bool,
}

fn usage() -> ! {
    eprintln!(
        "blockle-triopool — merge-mine BLOCK against a Kaspa-family parent

REQUIRED
  --parent-payout <addr>   kaspa:/zkas: address the parent block pays
  --block-payout <addr>    block1... address the BLOCK block pays

OPTIONS
  --parent-ws <host:port>  parent node JSON wRPC       [127.0.0.1:18110]
  --parent-prefix <p>      kaspa | zkas                [kaspa]
  --block-http <host:port> BLOCK node --aux-http       [127.0.0.1:8445]
  --listen <host:port>     stratum listener            [off]
  --info <host:port>       HTTP status endpoint        [off]
  --poll <secs>            job refresh interval        [5]
  --share-shift <bits>     share target easier by 2^n  [16]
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
        info_listen: None,
        poll: Duration::from_secs(5),
        share_shift: 16,
        probe: false,
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    // A flag's value is fetched explicitly rather than through a closure: a
    // closure capturing the index mutably cannot coexist with the match that
    // reads it.
    let value = |i: usize| -> String {
        match args.get(i + 1) {
            Some(v) if !v.starts_with("--") => v.clone(),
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
            "--info" => c.info_listen = Some(value(i)),
            "--poll" => c.poll = Duration::from_secs(value(i).parse().unwrap_or_else(|_| usage())),
            "--share-shift" => c.share_shift = value(i).parse().unwrap_or_else(|_| usage()),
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
    // Catch the swap early: the prefix is in both the address and the flag, and
    // mining a whole job to the wrong chain's address is a silent loss.
    if !c.parent_payout.starts_with(&format!("{}:", c.parent_prefix)) {
        eprintln!(
            "--parent-payout {} does not carry the {}: prefix",
            c.parent_payout, c.parent_prefix
        );
        std::process::exit(2);
    }
    if c.share_shift > 200 {
        eprintln!("--share-shift {} is absurd", c.share_shift);
        std::process::exit(2);
    }
    c
}

// ── RPC ──────────────────────────────────────────────────────────────────────

/// One JSON wRPC round trip to a kaspad.
///
/// A fresh connection per call: kaspad holds a subscription-capable session on
/// each socket, and a long-lived one would have to multiplex notifications
/// against responses. A template fetch every few seconds does not justify that.
fn parent_rpc(cfg: &Config, method: &str, params: Value) -> Result<Value, String> {
    let mut ws = WsClient::connect(&cfg.parent_ws, RPC_TIMEOUT)?;
    ws.send_text(&json!({ "id": 1, "method": method, "params": params }).to_string())?;
    let raw = ws.recv_text()?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| format!("{method}: bad JSON: {e}"))?;
    // kaspad carries the result under "params", NOT "result".
    if let Some(e) = v.get("error") {
        if !e.is_null() {
            return Err(format!("{method}: {e}"));
        }
    }
    v.get("params")
        .cloned()
        .ok_or_else(|| format!("{method}: no params in reply"))
}

fn block_rpc(cfg: &Config, method: &str, params: Value) -> Result<Value, String> {
    let url = format!("http://{}/", cfg.block_http);
    let body = json!({ "id": 1, "method": method, "params": params }).to_string();
    let raw = httpc::post_json(&url, body.as_bytes()).map_err(|e| format!("{method}: {e}"))?;
    let v: Value = serde_json::from_slice(&raw).map_err(|e| format!("{method}: bad JSON: {e}"))?;
    if let Some(e) = v.get("error") {
        if !e.is_null() {
            return Err(format!("{method}: {e}"));
        }
    }
    v.get("result")
        .cloned()
        .ok_or_else(|| format!("{method}: no result in reply"))
}

// ── jobs ─────────────────────────────────────────────────────────────────────

struct Job {
    id: u64,
    /// The template EXACTLY as kaspad returned it. `submitBlock` sends this
    /// back with only the nonce patched, so there is no path where our own
    /// re-serialisation differs from what the node expects.
    template: Value,
    header: KaspaHeader,
    coinbase: KaspaCoinbase,
    block_hash_hex: String,
    block_bits: u32,
    parent_bits: u32,
    share_target: U256,
    /// The timestamp handed to the miner. Validation uses this value, not the
    /// clock: the miner is grinding the nonce over a fixed header.
    timestamp: u64,
}

#[derive(Default)]
struct Stats {
    shares: u64,
    stale: u64,
    rejected: u64,
    parent_blocks: u64,
    block_blocks: u64,
    refresh_failures: u64,
}

struct Shared {
    current: Option<Arc<Job>>,
    history: VecDeque<Arc<Job>>,
    generation: u64,
    stats: Stats,
    clients: u64,
}

static JOB_SEQ: AtomicU64 = AtomicU64::new(1);

/// The share target: the EASIER of the two real targets, shifted further easy.
///
/// Derived rather than configured, because the one thing it must never be is
/// harder than a real target — that silently discards found blocks. Shifting
/// from the easier of the two makes that impossible by construction.
fn share_target(parent: U256, block: U256, shift: u32) -> U256 {
    let easier = if parent > block { parent } else { block };
    // Saturate instead of letting `<<` drop the high bits: a shift too large
    // means "accept everything", which is harmless and self-correcting, where
    // silently shifting bits out the top would mean "accept nothing" — a pool
    // that rejects every share and reports no error.
    if easier.is_zero() || shift > easier.leading_zeros() {
        U256::MAX
    } else {
        easier << shift
    }
}

/// Ask BLOCK for aux work, ask the parent for a template committing to it, and
/// validate the result the way consensus will.
fn build_job(cfg: &Config) -> Result<Job, String> {
    // Algo "kaspa", NOT "kheavyhash": the latter is a different, synthetic
    // 80-byte-parent lane whose work no Kaspa header can ever satisfy.
    let aux = block_rpc(cfg, "createauxblock", json!([cfg.block_payout, "kaspa"]))?;
    let block_hash_hex = aux
        .get("hash")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no hash")?
        .to_string();
    let bits_hex = aux
        .get("bits")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no bits")?;
    let block_bits = u32::from_str_radix(bits_hex, 16)
        .map_err(|_| format!("createauxblock: bad bits {bits_hex}"))?;
    let block_hash: [u8; 32] = hex::decode(&block_hash_hex)
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b.as_slice()).ok())
        .ok_or("createauxblock: hash is not 32 bytes")?;

    // `extraData` is a BYTE ARRAY on this transport. A JSON string yields only
    // "request deserialization error", with no hint which field is at fault.
    let tag: Vec<u8> = trio::commitment_for_hash(&block_hash).into_bytes();
    let template = parent_rpc(
        cfg,
        "getBlockTemplate",
        json!({ "payAddress": cfg.parent_payout, "extraData": tag }),
    )?;

    if template.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
        return Err("parent node is NOT synced; its templates would be orphans".into());
    }

    let header_json = template
        .get("block")
        .and_then(|b| b.get("header"))
        .ok_or("template has no header")?;
    let header = trio::header_from_template(header_json)?;
    let txs = template
        .get("block")
        .and_then(|b| b.get("transactions"))
        .and_then(|t| t.as_array())
        .ok_or("template has no transactions")?;
    if txs.len() != 1 {
        return Err(format!(
            "parent template carries {} transactions; this engine handles coinbase-only blocks",
            txs.len()
        ));
    }
    let coinbase = trio::coinbase_from_template(&txs[0])?;

    match blockle_pow::kaspa::find_block_commitment(&coinbase.payload) {
        Some(got) if got == block_hash => {}
        Some(_) => return Err("template commits a different BLOCK header".into()),
        None => {
            return Err("no BLK1 commitment in the template coinbase — extraData did not survive".into())
        }
    }
    if !blockle_pow::kaspa::coinbase_is_in_block(&header, &coinbase, &[]) {
        return Err("coinbase does not fold to the template's hash_merkle_root".into());
    }
    if blockle_pow::kaspa::parse_header(&header.encode()).is_none() {
        return Err("re-serialised parent header is not canonical".into());
    }

    let parent_bits = header.bits;
    let parent_target = compact_to_target(parent_bits)
        .ok_or_else(|| format!("parent bits {parent_bits:08x} are not a valid target"))?;
    let block_target = compact_to_target(block_bits)
        .ok_or_else(|| format!("BLOCK bits {block_bits:08x} are not a valid target"))?;

    Ok(Job {
        id: JOB_SEQ.fetch_add(1, Ordering::Relaxed),
        timestamp: header.timestamp,
        share_target: share_target(parent_target, block_target, cfg.share_shift),
        template,
        header,
        coinbase,
        block_hash_hex,
        block_bits,
        parent_bits,
    })
}

// ── submission ───────────────────────────────────────────────────────────────

/// Submit the parent block: the original template with the winning nonce.
fn submit_parent(cfg: &Config, job: &Job, nonce: u64) -> Result<(), String> {
    let mut block = job
        .template
        .get("block")
        .cloned()
        .ok_or("job template has no block")?;
    block["header"]["nonce"] = json!(nonce);
    block["header"]["timestamp"] = json!(job.timestamp);
    let reply = parent_rpc(
        cfg,
        "submitBlock",
        json!({ "block": block, "allowNonDAABlocks": false }),
    )?;
    // kaspad answers with a report rather than an error for soft rejections
    // (`"reject-reason"`), so a 200 is not success on its own.
    let report = reply
        .get("report")
        .and_then(|r| r.as_str().map(|s| s.to_string()).or_else(|| Some(r.to_string())))
        .unwrap_or_default();
    if report.to_lowercase().contains("success") || report.is_empty() {
        Ok(())
    } else {
        Err(format!("parent rejected the block: {report}"))
    }
}

/// Submit the BLOCK auxpow proving this parent did the work.
fn submit_block(cfg: &Config, job: &Job, solved: &KaspaHeader) -> Result<(), String> {
    let auxpow = trio::auxpow_json(&job.coinbase, &[], solved);
    block_rpc(
        cfg,
        "submitauxblock",
        json!([job.block_hash_hex, auxpow]),
    )
    .map(|_| ())
}

// ── stratum ──────────────────────────────────────────────────────────────────

/// `pre_pow_hash` as the four little-endian u64 words miners expect.
///
/// This is the one piece of the wire format that cannot be guessed loosely:
/// every kHeavyHash miner reconstructs the 80-byte work order from these words,
/// and a byte order mistake produces a miner that hashes happily and never
/// finds anything.
fn pre_pow_words(header: &KaspaHeader) -> [u64; 4] {
    let pre = header.pre_pow_hash();
    let mut w = [0u64; 4];
    for (i, word) in w.iter_mut().enumerate() {
        *word = u64::from_le_bytes(pre[i * 8..i * 8 + 8].try_into().unwrap());
    }
    w
}

/// Difficulty as miners report it, from a target.
///
/// Advisory only: it is what the miner is TOLD, while the pool independently
/// checks the hash against `share_target`. A miner whose own accounting differs
/// slightly therefore cannot cause a share to be miscounted here.
fn target_to_difficulty(target: U256) -> f64 {
    if target.is_zero() {
        return f64::MAX;
    }
    // 2^224 / target, the convention kaspa-family stratum uses.
    let numerator = U256::one() << 224;
    let q = numerator / target;
    let mut f = 0.0f64;
    // U256 has no f64 conversion; fold the 64-bit limbs instead.
    for i in (0..4).rev() {
        f = f * 18_446_744_073_709_551_616.0 + q.0[i] as f64;
    }
    f.max(f64::MIN_POSITIVE)
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn send_line(sock: &mut TcpStream, v: &Value) -> std::io::Result<()> {
    let mut s = v.to_string();
    s.push('\n');
    sock.write_all(s.as_bytes())
}

fn notify_for(job: &Job) -> Value {
    json!({
        "method": "mining.notify",
        "params": [job.id.to_string(), pre_pow_words(job.header_ref()), job.timestamp],
    })
}

impl Job {
    fn header_ref(&self) -> &KaspaHeader {
        &self.header
    }
}

struct Lane {
    cfg: Config,
    shared: Mutex<Shared>,
    started: Instant,
}

impl Lane {
    fn lane(&self) -> String {
        self.cfg.parent_prefix.to_uppercase()
    }

    /// Handle one miner connection for its whole life.
    fn serve_client(self: &Arc<Self>, sock: TcpStream, peer: String, id: u64) {
        let lane = self.lane();
        // A short read timeout is what makes one thread per connection able to
        // both answer the miner and push new jobs: the timeout is the tick.
        if sock.set_read_timeout(Some(Duration::from_millis(500))).is_err() {
            return;
        }
        sock.set_nodelay(true).ok();
        let mut out = match sock.try_clone() {
            Ok(s) => s,
            Err(_) => return,
        };
        let mut reader = BufReader::new(sock);

        {
            let mut sh = self.shared.lock().unwrap();
            sh.clients += 1;
        }
        println!("[triopool:{lane}] miner {id} connected ({peer})");

        let mut last_gen = 0u64;
        let mut worker = String::new();
        let mut authorized = false;
        let mut line = String::new();

        loop {
            // Push a new job the moment one exists.
            let pending = {
                let sh = self.shared.lock().unwrap();
                if sh.generation != last_gen {
                    last_gen = sh.generation;
                    sh.current.clone()
                } else {
                    None
                }
            };
            if let Some(job) = pending {
                let diff = target_to_difficulty(job.share_target);
                if send_line(&mut out, &json!({ "method": "mining.set_difficulty", "params": [diff] }))
                    .is_err()
                    || send_line(&mut out, &notify_for(&job)).is_err()
                {
                    break;
                }
            }

            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) => break, // clean EOF
                Ok(_) => {}
                Err(ref e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    continue
                }
                Err(_) => break,
            }
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let msg: Value = match serde_json::from_str(trimmed) {
                Ok(v) => v,
                Err(_) => continue,
            };
            let req_id = msg.get("id").cloned().unwrap_or(Value::Null);
            let method = msg.get("method").and_then(|m| m.as_str()).unwrap_or("");

            match method {
                "mining.subscribe" => {
                    let ok = send_line(
                        &mut out,
                        &json!({ "id": req_id, "result": true, "error": null }),
                    )
                    .is_ok()
                        // A per-connection extranonce keeps two miners off the
                        // same nonce range. Advisory: a miner that ignores it
                        // still validates, because the full nonce is parsed
                        // from the submission either way.
                        && send_line(
                            &mut out,
                            &json!({
                                "method": "mining.set_extranonce",
                                "params": [format!("{:04x}", id & 0xffff), 2],
                            }),
                        )
                        .is_ok();
                    if !ok {
                        break;
                    }
                    // Hand out work immediately rather than waiting for the
                    // next refresh; an idle miner after subscribe looks broken.
                    last_gen = 0;
                }
                "mining.authorize" => {
                    worker = msg
                        .get("params")
                        .and_then(|p| p.get(0))
                        .and_then(|w| w.as_str())
                        .unwrap_or("")
                        .to_string();
                    authorized = true;
                    println!("[triopool:{lane}] miner {id} authorized as {worker:?}");
                    if send_line(
                        &mut out,
                        &json!({ "id": req_id, "result": true, "error": null }),
                    )
                    .is_err()
                    {
                        break;
                    }
                    last_gen = 0;
                }
                "mining.submit" => {
                    if !authorized {
                        let _ = send_line(
                            &mut out,
                            &json!({ "id": req_id, "result": false,
                                     "error": [24, "unauthorized worker", null] }),
                        );
                        continue;
                    }
                    let params = msg.get("params").cloned().unwrap_or(Value::Null);
                    let job_id = params.get(1).and_then(|v| v.as_str()).unwrap_or("");
                    let nonce_raw = params.get(2).and_then(|v| v.as_str()).unwrap_or("");
                    let reply = match self.handle_submit(job_id, nonce_raw, &worker) {
                        Ok(()) => json!({ "id": req_id, "result": true, "error": null }),
                        Err((code, text)) => {
                            json!({ "id": req_id, "result": false, "error": [code, text, null] })
                        }
                    };
                    if send_line(&mut out, &reply).is_err() {
                        break;
                    }
                }
                // Unknown methods are answered rather than ignored: a miner
                // waiting forever for a reply to something it considers
                // mandatory is indistinguishable from a dead pool.
                other if !other.is_empty() => {
                    let _ = send_line(
                        &mut out,
                        &json!({ "id": req_id, "result": true, "error": null }),
                    );
                }
                _ => {}
            }
        }

        {
            let mut sh = self.shared.lock().unwrap();
            sh.clients = sh.clients.saturating_sub(1);
        }
        println!("[triopool:{lane}] miner {id} disconnected ({peer})");
    }

    /// Validate one submission and act on whatever it won.
    fn handle_submit(
        &self,
        job_id: &str,
        nonce_raw: &str,
        worker: &str,
    ) -> Result<(), (i32, String)> {
        let lane = self.lane();
        let nonce = u64::from_str_radix(nonce_raw.trim().trim_start_matches("0x"), 16)
            .map_err(|_| (20, format!("unparseable nonce {nonce_raw:?}")))?;

        let job = {
            let mut sh = self.shared.lock().unwrap();
            let found = sh
                .history
                .iter()
                .find(|j| j.id.to_string() == job_id)
                .cloned();
            match found {
                Some(j) => j,
                None => {
                    sh.stats.stale += 1;
                    return Err((21, format!("job {job_id} not found (stale)")));
                }
            }
        };

        let mut solved = job.header.clone();
        solved.nonce = nonce;
        solved.timestamp = job.timestamp;
        let pow = solved.pow_hash();

        // The share gate. Checked against the pool's own target, never against
        // what the miner believes its difficulty to be.
        if !hash_meets_target(&pow, 0, job.share_target) {
            let mut sh = self.shared.lock().unwrap();
            sh.stats.rejected += 1;
            return Err((23, "low difficulty share".into()));
        }
        {
            let mut sh = self.shared.lock().unwrap();
            sh.stats.shares += 1;
        }

        // A share may be worth a block on either chain, or both, or neither.
        // Each is attempted independently: a parent rejection must not stop
        // the BLOCK submission, since they are different chains' opinions.
        if let Some(t) = compact_to_target(job.parent_bits) {
            if hash_meets_target(&pow, job.parent_bits, t) {
                println!(
                    "[triopool:{lane}] *** {} BLOCK CANDIDATE from {worker} (nonce {nonce:#x})",
                    self.cfg.parent_prefix.to_uppercase()
                );
                match submit_parent(&self.cfg, &job, nonce) {
                    Ok(()) => {
                        let mut sh = self.shared.lock().unwrap();
                        sh.stats.parent_blocks += 1;
                        println!("[triopool:{lane}] *** parent block ACCEPTED");
                    }
                    Err(e) => eprintln!("[triopool:{lane}] parent submit failed: {e}"),
                }
            }
        }
        if let Some(t) = compact_to_target(job.block_bits) {
            if hash_meets_target(&pow, job.block_bits, t) {
                println!("[triopool:{lane}] *** BLOCK CANDIDATE from {worker} (nonce {nonce:#x})");
                match submit_block(&self.cfg, &job, &solved) {
                    Ok(()) => {
                        let mut sh = self.shared.lock().unwrap();
                        sh.stats.block_blocks += 1;
                        println!("[triopool:{lane}] *** BLOCK block ACCEPTED");
                    }
                    Err(e) => eprintln!("[triopool:{lane}] BLOCK submit failed: {e}"),
                }
            }
        }
        Ok(())
    }

    /// A tiny status endpoint, so the first real miner is observable.
    fn serve_info(self: &Arc<Self>, listener: TcpListener) {
        for stream in listener.incoming() {
            let Ok(mut sock) = stream else { continue };
            let body = {
                let sh = self.shared.lock().unwrap();
                let cur = sh.current.as_ref();
                json!({
                    "lane": self.cfg.parent_prefix,
                    "uptime_secs": self.started.elapsed().as_secs(),
                    "clients": sh.clients,
                    "job": cur.map(|j| json!({
                        "id": j.id,
                        "block_bits": format!("{:08x}", j.block_bits),
                        "parent_bits": format!("{:08x}", j.parent_bits),
                        "share_difficulty": target_to_difficulty(j.share_target),
                    })),
                    "shares": sh.stats.shares,
                    "stale": sh.stats.stale,
                    "rejected": sh.stats.rejected,
                    "parent_blocks": sh.stats.parent_blocks,
                    "block_blocks": sh.stats.block_blocks,
                    "refresh_failures": sh.stats.refresh_failures,
                    "now": now_secs(),
                })
                .to_string()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes());
        }
    }
}

fn main() {
    let cfg = parse_args();
    let lane_name = cfg.parent_prefix.to_uppercase();

    println!(
        "[triopool:{lane_name}] parent={} ({}) block={} poll={}s share-shift={}",
        cfg.parent_ws,
        cfg.parent_prefix,
        cfg.block_http,
        cfg.poll.as_secs(),
        cfg.share_shift
    );

    if cfg.probe {
        match build_job(&cfg) {
            Ok(j) => {
                println!(
                    "[triopool:{lane_name}] OK  BLOCK bits={:08x} hash={}",
                    j.block_bits, j.block_hash_hex
                );
                println!(
                    "[triopool:{lane_name}] OK  parent daa={} bits={:08x} payload={}B",
                    j.header.daa_score,
                    j.parent_bits,
                    j.coinbase.payload.len()
                );
                println!(
                    "[triopool:{lane_name}] OK  commitment present, coinbase folds, header canonical"
                );
                println!(
                    "[triopool:{lane_name}] OK  share difficulty {:.4}",
                    target_to_difficulty(j.share_target)
                );
            }
            Err(e) => {
                eprintln!("[triopool:{lane_name}] PROBE FAILED: {e}");
                std::process::exit(1);
            }
        }
        return;
    }

    let poll = cfg.poll;
    let listen = cfg.listen.clone();
    let info_listen = cfg.info_listen.clone();
    let lane = Arc::new(Lane {
        cfg,
        shared: Mutex::new(Shared {
            current: None,
            history: VecDeque::with_capacity(JOB_HISTORY),
            generation: 0,
            stats: Stats::default(),
            clients: 0,
        }),
        started: Instant::now(),
    });

    // The first job before the listener opens, so a miner that connects
    // instantly is handed work rather than silence.
    match build_job(&lane.cfg) {
        Ok(j) => {
            let j = Arc::new(j);
            let mut sh = lane.shared.lock().unwrap();
            sh.history.push_back(j.clone());
            sh.current = Some(j);
            sh.generation = 1;
            println!("[triopool:{lane_name}] first job ready");
        }
        Err(e) => {
            // Fatal at startup: a pool with no work has nothing to serve, and
            // failing loudly here is how a misconfiguration is noticed before
            // miners point at it.
            eprintln!("[triopool:{lane_name}] cannot build a first job: {e}");
            std::process::exit(1);
        }
    }

    if let Some(addr) = &info_listen {
        match TcpListener::bind(addr) {
            Ok(l) => {
                println!("[triopool:{lane_name}] info on {addr}");
                let me = lane.clone();
                std::thread::spawn(move || me.serve_info(l));
            }
            Err(e) => eprintln!("[triopool:{lane_name}] cannot bind info {addr}: {e}"),
        }
    }

    if let Some(addr) = &listen {
        match TcpListener::bind(addr) {
            Ok(l) => {
                println!("[triopool:{lane_name}] stratum on {addr}");
                let me = lane.clone();
                std::thread::spawn(move || {
                    let mut next = 1u64;
                    for stream in l.incoming() {
                        let Ok(sock) = stream else { continue };
                        let peer = sock
                            .peer_addr()
                            .map(|a| a.to_string())
                            .unwrap_or_else(|_| "?".into());
                        let id = next;
                        next += 1;
                        let worker = me.clone();
                        std::thread::spawn(move || worker.serve_client(sock, peer, id));
                    }
                });
            }
            Err(e) => {
                eprintln!("[triopool:{lane_name}] cannot bind stratum {addr}: {e}");
                std::process::exit(1);
            }
        }
    } else {
        println!("[triopool:{lane_name}] no --listen: refreshing jobs only, serving nobody");
    }

    // Refresh forever. Kaspa moves at 10 blocks per second, so essentially
    // every poll produces a new job.
    loop {
        sleep(poll);
        match build_job(&lane.cfg) {
            Ok(j) => {
                let j = Arc::new(j);
                let mut sh = lane.shared.lock().unwrap();
                sh.history.push_back(j.clone());
                while sh.history.len() > JOB_HISTORY {
                    sh.history.pop_front();
                }
                sh.current = Some(j);
                sh.generation += 1;
            }
            Err(e) => {
                let mut sh = lane.shared.lock().unwrap();
                sh.stats.refresh_failures += 1;
                let n = sh.stats.refresh_failures;
                drop(sh);
                // Every failure is printed. A pool that quietly stops producing
                // valid work looks exactly like an idle one.
                eprintln!("[triopool:{lane_name}] refresh failed ({n}): {e}");
            }
        }
    }
}
