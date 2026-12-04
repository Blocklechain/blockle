//! `blockle-triopool` — ONE stratum endpoint, three coins.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! HOW THREE COINS COME OUT OF ONE PORT
//! ──────────────────────────────────────────────────────────────────────────────
//! A solved kHeavyHash header belongs to exactly ONE parent chain: the proof
//! covers `pre_pow_hash`, which commits to the parent set and the merkle root,
//! and those differ between Kaspa and ZKas. So no single share can win both.
//!
//! But stratum never needs to know that. A miner is handed a `pre_pow_hash` and
//! a timestamp, grinds a nonce, and submits it against a job id. It does not
//! know or care which chain the job came from — the POOL knows, because the job
//! id resolves to a job that carries its parent. One endpoint can therefore
//! serve both parents transparently, alternating jobs, with no protocol
//! extension and nothing special asked of the miner's firmware.
//!
//! That gives the arrangement its real shape, which is better than a 1/3 split:
//!
//! ```text
//!   BLOCK   100% of your hashrate — merge-mined on EVERY job, either parent
//!   KAS      50% — alternating jobs
//!   ZKAS     50% — alternating jobs
//! ```
//!
//! BLOCK is not competing with the parents for hashrate. It rides along on both
//! of them, because BLOCK accepts a Kaspa-FAMILY block as its proof of work and
//! `check_auxpow`'s kaspa arm binds to no particular network.
//!
//! A miner that names only one parent gets all its work on that parent, plus
//! BLOCK.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! THE USERNAME IS THE CONFIGURATION
//! ──────────────────────────────────────────────────────────────────────────────
//!     kaspa:<kaspa address>block:<block address>zkas:<zkas address>
//!
//! Every segment is prefix-tagged, so ORDER DOES NOT MATTER and no separator is
//! required — which is what makes this safe in a field plenty of ASIC firmware
//! mangles. `+` between segments and a trailing `.worker` are both accepted and
//! ignored. Supply only the chains you want paid.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! THREE THRESHOLDS, ONE HASH
//! ──────────────────────────────────────────────────────────────────────────────
//!   SHARE   what the miner was told to beat. Accounting and hashrate only.
//!   PARENT  that job's parent bits -> submit the Kaspa/ZKas block.
//!   BLOCK   the aux work's bits    -> submit the auxpow.
//!
//! The share target MUST be the easiest of the three. A miner only reports
//! hashes that beat the share target, so a share target harder than BLOCK's
//! would silently discard BLOCK blocks the hardware actually found — a pool
//! that mines correctly and earns nothing, with no error anywhere. It is
//! therefore DERIVED from the easier of the two real targets, never configured.

use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use blockle_node::trio;
use blockle_node::{httpc, wsc::WsClient};
use blockle_pow::difficulty::compact_to_target;
use blockle_pow::kaspa::{KaspaCoinbase, KaspaHeader};
use blockle_pow::U256;
use serde_json::{json, Value};

const RPC_TIMEOUT: Duration = Duration::from_secs(15);

/// How many past jobs stay submittable, across every parent and every miner.
/// A share arriving against the job before last is normal — network latency
/// plus the miner's own pipeline — and Kaspa moves at 10 blocks per second.
const JOB_HISTORY: usize = 256;

/// A parent chain this pool can mine.
#[derive(Clone)]
struct Parent {
    /// Address prefix, which is also the lane name: `kaspa` or `zkas`.
    prefix: String,
    /// JSON wRPC endpoint of that chain's node.
    ws: String,
    /// Where the parent block pays in POOL mode, and the address `--probe`
    /// uses. In solo mode the miner names its own.
    payout: String,
}

struct Config {
    parents: Vec<Parent>,
    block_http: String,
    block_payout: String,
    listen: Option<String>,
    info_listen: Option<String>,
    poll: Duration,
    share_shift: u32,
    solo: bool,
    probe: bool,
}

impl Config {
    fn parent(&self, prefix: &str) -> Option<&Parent> {
        self.parents.iter().find(|p| p.prefix == prefix)
    }
}

fn usage() -> ! {
    eprintln!(
        "blockle-triopool — one endpoint, three coins (KAS + ZKAS + BLOCK)

REQUIRED
  --parent <prefix>=<ws>,<payout>   repeatable, once per parent chain
       e.g. --parent kaspa=127.0.0.1:18110,kaspa:qq…
            --parent zkas=127.0.0.1:18210,zkas:qq…
  --block-payout <block1…>          BLOCK payout (pool mode, and the solo
                                    fallback when a miner omits block:)

OPTIONS
  --block-http <host:port>  BLOCK node --aux-http       [127.0.0.1:8445]
  --listen <host:port>      stratum listener            [off]
  --info <host:port>        HTTP status endpoint        [off]
  --poll <secs>             job refresh interval        [5]
  --share-shift <bits>      share target easier by 2^n  [16]
  --solo                    pay the MINER, not the pool
  --probe                   check every parent, report, exit

STRATUM USERNAME
  kaspa:<kaspa address>block:<block address>zkas:<zkas address>

  Prefix-tagged, so order does not matter and no separator is needed. `+`
  between segments and a trailing `.worker` are accepted and ignored. Supply
  only the chains you want paid: with both parents you alternate between them,
  and BLOCK rides on every job either way."
    );
    std::process::exit(2);
}

fn parse_args() -> Config {
    let mut c = Config {
        parents: Vec::new(),
        block_http: "127.0.0.1:8445".into(),
        block_payout: String::new(),
        listen: None,
        info_listen: None,
        poll: Duration::from_secs(5),
        share_shift: 16,
        solo: false,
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
            "--parent" => {
                let spec = value(i);
                // `prefix=ws,payout`. Split on the FIRST '=' then the FIRST
                // ',': a ws contains ':' and an address contains ':', so
                // neither can separate them — but neither contains ','.
                let (prefix, rest) = match spec.split_once('=') {
                    Some(v) => v,
                    None => {
                        eprintln!("--parent wants <prefix>=<ws>,<payout>, got {spec:?}");
                        usage()
                    }
                };
                let (ws, payout) = match rest.split_once(',') {
                    Some(v) => v,
                    None => {
                        eprintln!("--parent {prefix} is missing its ,<payout> address");
                        usage()
                    }
                };
                if !payout.starts_with(&format!("{prefix}:")) {
                    eprintln!(
                        "--parent {prefix} payout {payout:?} does not carry the {prefix}: prefix"
                    );
                    std::process::exit(2);
                }
                c.parents.push(Parent {
                    prefix: prefix.to_string(),
                    ws: ws.to_string(),
                    payout: payout.to_string(),
                });
            }
            "--block-http" => c.block_http = value(i),
            "--block-payout" => c.block_payout = value(i),
            "--listen" => c.listen = Some(value(i)),
            "--info" => c.info_listen = Some(value(i)),
            "--poll" => c.poll = Duration::from_secs(value(i).parse().unwrap_or_else(|_| usage())),
            "--share-shift" => c.share_shift = value(i).parse().unwrap_or_else(|_| usage()),
            "--solo" => {
                c.solo = true;
                took_value = false;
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
    if c.parents.is_empty() {
        eprintln!("at least one --parent is required");
        usage();
    }
    if !c.block_payout.starts_with("block1") {
        eprintln!("--block-payout must be a block1… address");
        usage();
    }
    if c.share_shift > 200 {
        eprintln!("--share-shift {} is absurd", c.share_shift);
        std::process::exit(2);
    }
    c
}

// ── the username ─────────────────────────────────────────────────────────────

/// Addresses a miner named, by chain.
#[derive(Default, Debug, Clone)]
struct Payouts {
    /// prefix -> parent address, e.g. "kaspa" -> "kaspa:qq…"
    parents: HashMap<String, String>,
    block: Option<String>,
    worker: Option<String>,
}

/// Every tag this parser recognises, and whether the tag itself belongs to the
/// address it introduces.
///
/// `kaspa:` and `zkas:` ARE the start of their addresses, so the tag is kept.
/// `block:` is a pure label in front of a `block1…` address, so it is dropped.
/// `block1` is accepted bare too, because that is what the earlier `+` format
/// used and miners already have it configured.
const TAGS: &[(&str, bool)] = &[
    ("kaspa:", true),
    ("zkas:", true),
    ("block:", false),
    ("block1", true),
];

/// Pull the addresses out of a stratum username.
///
/// WHY TAG-SCANNING RATHER THAN SPLITTING ON A SEPARATOR. A Kaspa address is 67
/// characters and contains a colon; three of them in one field is ~200
/// characters, and ASIC firmware is notorious for truncating long usernames and
/// eating punctuation. Scanning for known tags lets the segments appear in ANY
/// ORDER, with or without separators, and means a mangled separator cannot
/// silently reassign an address to the wrong chain. Whatever survives is
/// understood; whatever does not is reported rather than guessed at.
fn parse_payouts(user: &str) -> Payouts {
    let mut out = Payouts::default();

    // A worker suffix is conventional in every mining client. No address
    // contains '.', so the first one ends the address section.
    let (addrs, worker) = match user.split_once('.') {
        Some((a, w)) => (a, Some(w.to_string())),
        None => (user, None),
    };
    out.worker = worker.filter(|w| !w.is_empty());

    // `+` was the earlier separator and costs nothing to keep accepting.
    let flat: String = addrs.chars().filter(|c| *c != '+').collect();
    let lower = flat.to_lowercase();

    // Locate every tag occurrence, then slice between them.
    let mut marks: Vec<(usize, &str, bool)> = Vec::new();
    for (tag, keep) in TAGS {
        let mut from = 0usize;
        while let Some(rel) = lower[from..].find(tag) {
            let at = from + rel;
            marks.push((at, tag, *keep));
            from = at + tag.len();
        }
    }
    marks.sort_by_key(|m| m.0);

    for (n, (at, tag, keep)) in marks.iter().enumerate() {
        let end = marks.get(n + 1).map(|m| m.0).unwrap_or(flat.len());
        if *at >= end {
            continue;
        }
        let segment = if *keep { &flat[*at..end] } else { &flat[at + tag.len()..end] };
        let segment = segment.trim();
        if segment.is_empty() {
            continue;
        }
        match *tag {
            "kaspa:" => {
                out.parents.insert("kaspa".into(), segment.to_string());
            }
            "zkas:" => {
                out.parents.insert("zkas".into(), segment.to_string());
            }
            // Both BLOCK spellings land here; the `block:` form has already had
            // its label stripped, so each is a bare address.
            _ => {
                if segment.to_lowercase().starts_with("block1") {
                    out.block = Some(segment.to_string());
                }
            }
        }
    }
    out
}

/// Is this a plausibly-shaped Kaspa-family address?
///
/// Shape only. The parent node validates the checksum authoritatively when it
/// builds the template, and a second CashAddr implementation here would be one
/// more thing to keep correct. What this DOES catch is the common disaster — a
/// username that is a worker name rather than an address, which in solo mode
/// would otherwise mine to nothing.
fn looks_like_address(addr: &str, prefix: &str) -> bool {
    let want = format!("{prefix}:");
    if !addr.starts_with(&want) {
        return false;
    }
    let body = &addr[want.len()..];
    body.len() >= 50
        && body.len() <= 120
        && body.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
}

// ── RPC ──────────────────────────────────────────────────────────────────────

/// One JSON wRPC round trip to a Kaspa-family node.
///
/// A fresh connection per call: kaspad holds a subscription-capable session on
/// each socket, and a long-lived one would have to multiplex notifications
/// against responses. A template fetch every few seconds does not justify that.
fn parent_rpc(ws: &str, method: &str, params: Value) -> Result<Value, String> {
    let mut sock = WsClient::connect(ws, RPC_TIMEOUT)?;
    sock.send_text(&json!({ "id": 1, "method": method, "params": params }).to_string())?;
    let raw = sock.recv_text()?;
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

/// What a job pays, and on which parent.
///
/// The lane is part of the key because one miner mining both parents needs two
/// distinct streams of work: the payout address is baked into the template the
/// parent node builds and cannot be edited afterwards.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
struct JobKey {
    lane: String,
    parent_addr: String,
    block_addr: String,
}

struct Job {
    key: JobKey,
    /// That parent's wRPC endpoint, carried so a submission cannot look up the
    /// wrong chain.
    ws: String,
    id: u64,
    /// The template EXACTLY as the node returned it, rebuilt coinbase-only.
    /// `submitBlock` sends this back with only the nonce patched, so there is
    /// no path where our re-serialisation differs from what the node expects.
    template: Value,
    header: KaspaHeader,
    coinbase: KaspaCoinbase,
    block_hash_hex: String,
    /// The height `createauxblock` minted this work for, so an accepted BLOCK
    /// can be reported with a height instead of just a hash.
    block_height: u64,
    block_bits: u32,
    parent_bits: u32,
    share_target: U256,
    /// The timestamp handed to the miner. Validation uses this value, not the
    /// clock: the miner is grinding a nonce over a fixed header.
    timestamp: u64,
    /// Mempool transactions dropped by the coinbase-only rebuild. Reported,
    /// never hidden.
    dropped_txs: usize,
}

/// One accepted block, kept so the public page can show real finds rather than
/// a bare tally.
///
/// WHAT IS DELIBERATELY ABSENT: the worker name. On this pool a username IS the
/// miner's payout addresses — `kaspa:…zkas:…block1…` — so publishing the finder
/// would publish three of their addresses. The counts and the block identity
/// are public facts on each chain already; who found it is not ours to
/// broadcast.
#[derive(Clone)]
struct Found {
    /// "kaspa", "zkas" or "block" — which chain accepted it.
    chain: String,
    /// The block hash as that chain displays it.
    hash: String,
    /// BLOCK height, or the parent's blue score. Both answer "where on the
    /// chain", and neither is comparable across chains, so the label travels
    /// with the number.
    height: u64,
    /// Unix seconds, so the page can render an age without a second request.
    at: u64,
}

#[derive(Default)]
struct Stats {
    shares: u64,
    stale: u64,
    rejected: u64,
    refresh_failures: u64,
    /// Blocks submitted and accepted, per chain name.
    blocks: HashMap<String, u64>,
    /// How many rejections have been logged in detail, so a rejecting ASIC
    /// cannot fill the journal.
    reject_logs: u32,
    /// Same cap, for the raw-params log at the submit site.
    submit_logs: u32,
    /// The most recent accepted blocks, newest first, CAPPED at FOUND_CAP.
    ///
    /// Bounded because this lives in a process that is expected to run for
    /// months: an unbounded log of finds is a slow memory leak that only shows
    /// up on a pool that is working well.
    found: VecDeque<Found>,
}

/// How many recent finds to keep. Enough to fill a page section; small enough
/// that the mutex is never held long while it is serialised.
const FOUND_CAP: usize = 25;

/// Detailed reject lines to emit per process lifetime. Twelve is enough to see
/// whether the ratio is constant — which tells a convention mismatch apart from
/// a miner that is simply unlucky.
const REJECT_LOG_CAP: u32 = 12;

impl Stats {
    /// Record a find, newest first, dropping the oldest past `FOUND_CAP`.
    fn push_found(&mut self, f: Found) {
        self.found.push_front(f);
        while self.found.len() > FOUND_CAP {
            self.found.pop_back();
        }
    }
}


struct Shared {
    /// Newest job per key.
    current: HashMap<JobKey, Arc<Job>>,
    /// Recent jobs across every key, for resolving a submission.
    history: VecDeque<Arc<Job>>,
    /// How many clients need each key. A key nobody is mining stops being
    /// refreshed, so a disconnected miner costs nothing.
    wanted: HashMap<JobKey, usize>,
    stats: Stats,
    clients: u64,
}

impl Shared {
    fn publish(&mut self, job: Arc<Job>) {
        self.history.push_back(job.clone());
        while self.history.len() > JOB_HISTORY {
            self.history.pop_front();
        }
        self.current.insert(job.key.clone(), job);
    }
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
    // shifting bits out the top would mean "accept nothing" — a pool that
    // rejects every share and reports no error.
    if easier.is_zero() || shift > easier.leading_zeros() {
        U256::MAX
    } else {
        easier << shift
    }
}

/// Ask BLOCK for aux work, ask the parent for a template committing to it, and
/// validate the result the way consensus will.
fn build_job(cfg: &Config, key: &JobKey) -> Result<Job, String> {
    let parent = cfg
        .parent(&key.lane)
        .ok_or_else(|| format!("no --parent configured for {}", key.lane))?;

    // Algo "kaspa", NOT "kheavyhash": the latter is a different, synthetic
    // 80-byte-parent lane whose work no Kaspa header can ever satisfy.
    let aux = block_rpc(cfg, "createauxblock", json!([key.block_addr, "kaspa"]))?;
    let block_hash_hex = aux
        .get("hash")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no hash")?
        .to_string();
    // Absent rather than fatal: a height is for display, and refusing to build
    // work because a cosmetic field moved would stop the pool mining.
    let block_height = aux.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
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
        &parent.ws,
        "getBlockTemplate",
        json!({ "payAddress": key.parent_addr, "extraData": tag }),
    )?;

    if template.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
        return Err(format!(
            "{} node is NOT synced; its templates would be orphans",
            key.lane
        ));
    }

    let header_json = template
        .get("block")
        .and_then(|b| b.get("header"))
        .ok_or("template has no header")?;
    let header = trio::header_from_template(header_json)?;
    let txs: Vec<Value> = template
        .get("block")
        .and_then(|b| b.get("transactions"))
        .and_then(|t| t.as_array())
        .ok_or("template has no transactions")?
        .clone();
    let dropped_txs = txs.len().saturating_sub(1);
    let coinbase = trio::coinbase_from_template(&txs[0])?;

    /*
     * COINBASE-ONLY PARENT BLOCKS, AND WHY.
     *
     * BLOCK's proof needs the merkle branch from the coinbase up to the
     * parent's `hash_merkle_root`, which means hashing every sibling
     * transaction. That is a reverse-engineering problem with no answer on this
     * box: Kaspa 2.x's TransactionHash reproduces correctly for version-0
     * transactions and NOT for the version-1 ones on non-native subnetworks
     * (`97b1…`, `computeBudget: 10`, a non-empty payload). A search over 192
     * plausible conventions reproduced the live root for none of them.
     *
     * Shipping a hasher that is right for most transactions and wrong for some
     * is the worst option: the pool mines happily and the proof is refused only
     * after a block is found.
     *
     * So the mempool is dropped and the parent block is rebuilt with the
     * coinbase alone. One leaf, the root IS the coinbase hash, the branch is
     * empty — no sibling ever needs hashing, for any transaction version.
     *
     * THE COST is the dropped transactions' fees. On Kaspa that is small and
     * arguably zero for the mining block: every coinbase output in a live
     * template carries the identical per-blue-block subsidy, which is what a
     * fee-independent coinbase looks like. `--probe` verifies the STRUCTURE
     * against the live node rather than assuming it.
     */
    let mut header = header;
    header.hash_merkle_root = coinbase.tx_hash();
    let mut template = template;
    template["block"]["transactions"] = json!([txs[0].clone()]);
    template["block"]["header"]["hashMerkleRoot"] = json!(hex::encode(header.hash_merkle_root));

    match blockle_pow::kaspa::find_block_commitment(&coinbase.payload) {
        Some(got) if got == block_hash => {}
        Some(_) => return Err("template commits a different BLOCK header".into()),
        None => {
            return Err(
                "no BLK1 commitment in the template coinbase — extraData did not survive".into(),
            )
        }
    }
    if !blockle_pow::kaspa::coinbase_is_in_block(&header, &coinbase, &[]) {
        return Err("coinbase does not fold to the rebuilt hash_merkle_root".into());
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
        key: key.clone(),
        ws: parent.ws.clone(),
        id: JOB_SEQ.fetch_add(1, Ordering::Relaxed),
        timestamp: header.timestamp,
        share_target: share_target(parent_target, block_target, cfg.share_shift),
        template,
        header,
        coinbase,
        block_hash_hex,
        block_height,
        block_bits,
        parent_bits,
        dropped_txs,
    })
}

// ── submission ───────────────────────────────────────────────────────────────

/// Submit the parent block: the rebuilt template with the winning nonce.
fn submit_parent(job: &Job, nonce: u64) -> Result<(), String> {
    let mut block = job
        .template
        .get("block")
        .cloned()
        .ok_or("job template has no block")?;
    block["header"]["nonce"] = json!(nonce);
    block["header"]["timestamp"] = json!(job.timestamp);
    let reply = parent_rpc(
        &job.ws,
        "submitBlock",
        json!({ "block": block, "allowNonDAABlocks": false }),
    )?;
    // kaspad answers with a report rather than an error for soft rejections,
    // so a reply is not success on its own.
    let report = reply.get("report").map(|r| r.to_string()).unwrap_or_default();
    if report.to_lowercase().contains("reject") {
        Err(format!("{} rejected the block: {report}", job.key.lane))
    } else {
        Ok(())
    }
}

/// Submit the BLOCK auxpow proving this parent did the work.
fn submit_block(cfg: &Config, job: &Job, solved: &KaspaHeader) -> Result<(), String> {
    let auxpow = trio::auxpow_json(&job.coinbase, &[], solved);
    block_rpc(cfg, "submitauxblock", json!([job.block_hash_hex, auxpow])).map(|_| ())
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
        "params": [job.id.to_string(), pre_pow_words(&job.header), job.timestamp],
    })
}

/// Does the parent accept the SHAPE of our rebuilt coinbase-only block?
///
/// Submitted with nonce 0, which cannot satisfy a mainnet target, so the only
/// legitimate objection is the proof of work. The difficulty is that the node
/// is not always forthcoming: the ZKas build answers
/// `"rejectDetail":"block has invalid proof-of-work"` while Kaspa 2.1.0 answers
/// a bare `{"reason":"blockInvalid","type":"reject"}`.
///
/// So the test is DIFFERENTIAL — a block deliberately broken in a structural
/// way is submitted alongside. Three outcomes, one of which is a pass:
///
///   * refused for the PoW explicitly               -> pass
///   * our answer DIFFERS from the corrupt one's    -> pass
///   * both identical and detail-free               -> INCONCLUSIVE, said so
///
/// The third is the honest way to be wrong: it claims neither that the rebuild
/// is valid nor that it is broken.
fn structural_check(job: &Job) -> Result<String, String> {
    let base = job
        .template
        .get("block")
        .cloned()
        .ok_or("job template has no block")?;

    let submit = |mut block: Value| -> String {
        block["header"]["nonce"] = json!(0u64);
        match parent_rpc(
            &job.ws,
            "submitBlock",
            json!({ "block": block, "allowNonDAABlocks": false }),
        ) {
            Ok(v) => v.to_string(),
            Err(e) => e,
        }
    };

    let ours = submit(base.clone());
    let lower = ours.to_lowercase();

    // Normalised so "proof-of-work", "proof of work" and "pow" all count. The
    // hyphenated spelling is what the node actually uses.
    let flat = lower.replace(['-', '_'], " ");
    if flat.contains("proof of work") || flat.contains(" pow") || flat.starts_with("pow") {
        return Ok(format!("refused for the PoW explicitly: {ours}"));
    }
    for bad in ["merkle", "coinbase", "transaction", "payload", "subsidy"] {
        if lower.contains(bad) {
            return Err(format!("objects to the STRUCTURE ({bad}): {ours}"));
        }
    }

    let mut corrupt = base;
    let root = corrupt["header"]["hashMerkleRoot"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    let mut flipped: Vec<char> = root.chars().collect();
    if let Some(c) = flipped.first_mut() {
        *c = if *c == '0' { '1' } else { '0' };
    }
    corrupt["header"]["hashMerkleRoot"] = json!(flipped.into_iter().collect::<String>());
    let broken = submit(corrupt);

    if broken != ours {
        Ok(format!(
            "no detail, but a corrupted merkle root answers differently: {ours}"
        ))
    } else {
        // NOT an error: a missing diagnostic, not a defect. Claiming a pass
        // would be worse, and blocking the pool for it worse still.
        Ok(format!("INCONCLUSIVE — no detail given: {ours}"))
    }
}

struct Pool {
    cfg: Config,
    shared: Mutex<Shared>,
    started: Instant,
}

impl Pool {
    /// The keys a miner with these payouts should be given work for.
    ///
    /// One per parent they named an address for. Both parents means they
    /// alternate between them — and BLOCK, merge-mined on every job, gets all
    /// of their hashrate either way.
    fn keys_for(&self, p: &Payouts) -> Result<Vec<JobKey>, String> {
        let block = p
            .block
            .clone()
            .unwrap_or_else(|| self.cfg.block_payout.clone());
        if !block.to_lowercase().starts_with("block1") {
            return Err(format!("{block:?} is not a block1… address"));
        }

        let mut keys = Vec::new();
        for parent in &self.cfg.parents {
            let Some(addr) = p.parents.get(&parent.prefix) else {
                continue;
            };
            if !looks_like_address(addr, &parent.prefix) {
                return Err(format!(
                    "{addr:?} is not a well-formed {}: address",
                    parent.prefix
                ));
            }
            keys.push(JobKey {
                lane: parent.prefix.clone(),
                parent_addr: addr.clone(),
                block_addr: block.clone(),
            });
        }
        if keys.is_empty() {
            let want: Vec<String> = self
                .cfg
                .parents
                .iter()
                .map(|p| format!("{}:…", p.prefix))
                .collect();
            return Err(format!(
                "name at least one payout address in your username — {}",
                want.join(" or ")
            ));
        }
        Ok(keys)
    }

    /// The keys used in pool mode: the configured address for every parent.
    fn pool_keys(&self) -> Vec<JobKey> {
        self.cfg
            .parents
            .iter()
            .map(|p| JobKey {
                lane: p.prefix.clone(),
                parent_addr: p.payout.clone(),
                block_addr: self.cfg.block_payout.clone(),
            })
            .collect()
    }

    /// Register interest in a key and build its first job immediately.
    ///
    /// Built here rather than on the next poll tick so a miner that has just
    /// authorized is not idle for up to `--poll` seconds. In solo mode that is
    /// every single connection.
    fn want(self: &Arc<Self>, key: &JobKey) {
        let fresh = {
            let mut sh = self.shared.lock().unwrap();
            *sh.wanted.entry(key.clone()).or_insert(0) += 1;
            !sh.current.contains_key(key)
        };
        if fresh {
            match build_job(&self.cfg, key) {
                Ok(j) => self.shared.lock().unwrap().publish(Arc::new(j)),
                Err(e) => eprintln!(
                    "[triopool] cannot build a first {} job for {}: {e}",
                    key.lane, key.parent_addr
                ),
            }
        }
    }

    /// Drop interest. The last client to leave takes the key's work with it.
    fn unwant(self: &Arc<Self>, key: &JobKey) {
        let mut sh = self.shared.lock().unwrap();
        let gone = match sh.wanted.get_mut(key) {
            Some(n) => {
                *n = n.saturating_sub(1);
                *n == 0
            }
            None => false,
        };
        if gone {
            sh.wanted.remove(key);
            sh.current.remove(key);
            // `history` is deliberately left alone: a share for the job this
            // miner was working on may still be in flight.
        }
    }

    fn serve_client(self: &Arc<Self>, sock: TcpStream, peer: String, id: u64) {
        // A short read timeout is what lets one thread per connection both
        // answer the miner and push new jobs: the timeout is the tick.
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
        println!("[triopool] miner {id} connected ({peer})");

        // In pool mode every miner shares the configured keys. In solo mode
        // they are unknown until `mining.authorize` names the addresses.
        let mut keys: Vec<JobKey> = if self.cfg.solo { Vec::new() } else { self.pool_keys() };
        for k in &keys {
            self.want(k);
        }
        let mut sent: HashMap<JobKey, u64> = HashMap::new();
        let mut rr = 0usize;
        let mut worker = String::new();
        let mut line = String::new();

        loop {
            /*
             * ROUND-ROBIN, ONE KEY PER TICK.
             *
             * Checking a single key per 500 ms tick is what alternates the
             * parents: each key is visited every (keys × 500 ms), and a notify
             * goes out only when that key has work this client has not seen.
             * Jobs change every `--poll`, so each parent gets a fresh job every
             * few seconds and the hashrate divides evenly between them.
             *
             * Checking ALL keys every tick would instead send both parents'
             * jobs back to back, and the miner would mine whichever arrived
             * last — all hashrate on one parent, silently.
             */
            if !keys.is_empty() {
                let key = keys[rr % keys.len()].clone();
                rr = rr.wrapping_add(1);
                let pending = {
                    let sh = self.shared.lock().unwrap();
                    match sh.current.get(&key) {
                        Some(j) if sent.get(&key) != Some(&j.id) => Some(j.clone()),
                        _ => None,
                    }
                };
                if let Some(job) = pending {
                    sent.insert(key, job.id);
                    let diff = trio::target_to_difficulty(job.share_target);
                    if send_line(
                        &mut out,
                        &json!({ "method": "mining.set_difficulty", "params": [diff] }),
                    )
                    .is_err()
                        || send_line(&mut out, &notify_for(&job)).is_err()
                    {
                        break;
                    }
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
                    sent.clear();
                }
                "mining.authorize" => {
                    worker = msg
                        .get("params")
                        .and_then(|p| p.get(0))
                        .and_then(|w| w.as_str())
                        .unwrap_or("")
                        .to_string();

                    if !self.cfg.solo {
                        println!("[triopool] miner {id} authorized as {worker:?}");
                        if send_line(
                            &mut out,
                            &json!({ "id": req_id, "result": true, "error": null }),
                        )
                        .is_err()
                        {
                            break;
                        }
                        sent.clear();
                        continue;
                    }

                    let payouts = parse_payouts(&worker);
                    match self.keys_for(&payouts) {
                        Ok(k) => {
                            let lanes: Vec<&str> = k.iter().map(|x| x.lane.as_str()).collect();
                            println!(
                                "[triopool] miner {id} SOLO on [{}] -> block {} (worker {:?})",
                                lanes.join(", "),
                                k[0].block_addr,
                                payouts.worker.clone().unwrap_or_default()
                            );
                            for key in &k {
                                self.want(key);
                            }
                            keys = k;
                            sent.clear();
                            if send_line(
                                &mut out,
                                &json!({ "id": req_id, "result": true, "error": null }),
                            )
                            .is_err()
                            {
                                break;
                            }
                        }
                        Err(e) => {
                            /*
                             * REFUSED, with the reason, rather than
                             * accepted-and-ignored. A solo miner whose username
                             * names no address would otherwise hash for hours
                             * and pay someone else — the one failure that must
                             * never be silent.
                             */
                            println!("[triopool] miner {id} REFUSED: {e}");
                            let _ = send_line(
                                &mut out,
                                &json!({ "id": req_id, "result": false, "error": [24, e, null] }),
                            );
                            break;
                        }
                    }
                }
                "mining.submit" => {
                    if keys.is_empty() {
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
                            /*
                             * THE SUBMIT AS IT ARRIVED, for the first few
                             * rejections only.
                             *
                             * This reads params[1] and params[2] and nothing
                             * else, so a miner rolling its own timestamp in
                             * params[3] is silently ignored and every share it
                             * sends then hashes to something the pool did not
                             * expect — the exact symptom of 111 rejections with
                             * no further detail. Whether that is happening is
                             * decided by looking at what the miner actually
                             * sent, so it is printed rather than assumed.
                             */
                            let mut sh = self.shared.lock().unwrap();
                            if sh.stats.submit_logs < REJECT_LOG_CAP {
                                sh.stats.submit_logs += 1;
                                let n = params.as_array().map(|a| a.len()).unwrap_or(0);
                                println!(
                                    "[triopool] reject detail {}/{}: {} param(s) = {} \
                                     (only [1]=job and [2]=nonce are read)",
                                    sh.stats.submit_logs, REJECT_LOG_CAP, n, params
                                );
                            }
                            drop(sh);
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

        for k in &keys {
            self.unwant(k);
        }
        {
            let mut sh = self.shared.lock().unwrap();
            sh.clients = sh.clients.saturating_sub(1);
        }
        println!("[triopool] miner {id} disconnected ({peer})");
    }

    /// Validate one submission and act on whatever it won.
    fn handle_submit(
        &self,
        job_id: &str,
        nonce_raw: &str,
        worker: &str,
    ) -> Result<(), (i32, String)> {
        let nonce = u64::from_str_radix(nonce_raw.trim().trim_start_matches("0x"), 16)
            .map_err(|_| (20, format!("unparseable nonce {nonce_raw:?}")))?;

        let job = {
            let mut sh = self.shared.lock().unwrap();
            match sh.history.iter().find(|j| j.id.to_string() == job_id).cloned() {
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

        // The share gate, against the pool's own target and through
        // `hash_beats_target` — `hash_meets_target` derives its target from
        // `bits`, and a zero `bits` rejects every hash.
        if !trio::hash_beats_target(&pow, job.share_target) {
            /*
             * DIAGNOSTIC, ADDED AFTER A REAL ASIC WAS REJECTED 111/111.
             *
             * A pool that answers "low difficulty share" and logs nothing
             * cannot be debugged from the outside: the miner believes it met
             * the difficulty the pool advertised, the pool disagrees, and
             * neither says by how much. The RATIO is the whole diagnosis —
             * a clean power of two points at a nonce or header-word byte
             * order, and a factor like 1e9 or 2^32 points at the two sides
             * using different difficulty conventions, which is the common
             * failure between a kaspa-stratum ASIC and a bespoke pool.
             *
             * Logged for the first few only. A rejecting ASIC produces these
             * at hundreds per second, and filling the journal is its own
             * outage.
             */
            let mut sh = self.shared.lock().unwrap();
            sh.stats.rejected += 1;
            if sh.stats.reject_logs < REJECT_LOG_CAP {
                sh.stats.reject_logs += 1;
                let achieved = trio::target_to_difficulty(U256::from_little_endian(&pow));
                let asked = trio::target_to_difficulty(job.share_target);
                let ratio = if achieved > 0.0 { asked / achieved } else { f64::INFINITY };
                println!(
                    "[triopool] reject {}/{} job {} lane {}: achieved difficulty {:.6}, \
                     pool asked {:.6} (asked/achieved = {:.3e}). nonce {:#018x} ts {}",
                    sh.stats.reject_logs,
                    REJECT_LOG_CAP,
                    job.id,
                    job.key.lane,
                    achieved,
                    asked,
                    ratio,
                    nonce,
                    job.timestamp
                );
            }
            drop(sh);
            return Err((23, "low difficulty share".into()));
        }
        self.shared.lock().unwrap().stats.shares += 1;

        // A share may be worth a block on the parent, on BLOCK, on both, or on
        // neither. Each is attempted independently: they are different chains'
        // opinions, and a parent rejection must not swallow a BLOCK win.
        let lane = job.key.lane.clone();
        if let Some(t) = compact_to_target(job.parent_bits) {
            if trio::hash_beats_target(&pow, t) {
                println!(
                    "[triopool] *** {} CANDIDATE from {worker} (nonce {nonce:#x})",
                    lane.to_uppercase()
                );
                match submit_parent(&job, nonce) {
                    Ok(()) => {
                        let mut sh = self.shared.lock().unwrap();
                        *sh.stats.blocks.entry(lane.clone()).or_insert(0) += 1;
                        // The SOLVED header, so the hash is the one the parent chain will
                        // actually show - `job.header` still carries nonce 0 and hashes to
                        // something that exists nowhere.
                        sh.stats.push_found(Found {
                            chain: lane.clone(),
                            hash: hex::encode(solved.block_hash()),
                            height: solved.blue_score,
                            at: now_secs(),
                        });
                        println!("[triopool] *** {} block ACCEPTED", lane.to_uppercase());
                    }
                    Err(e) => eprintln!("[triopool] {lane} submit failed: {e}"),
                }
            }
        }
        if let Some(t) = compact_to_target(job.block_bits) {
            if trio::hash_beats_target(&pow, t) {
                println!("[triopool] *** BLOCK CANDIDATE from {worker} (nonce {nonce:#x})");
                match submit_block(&self.cfg, &job, &solved) {
                    Ok(()) => {
                        let mut sh = self.shared.lock().unwrap();
                        *sh.stats.blocks.entry("block".into()).or_insert(0) += 1;
                        sh.stats.push_found(Found {
                            chain: "block".into(),
                            hash: job.block_hash_hex.clone(),
                            height: job.block_height,
                            at: now_secs(),
                        });
                        println!("[triopool] *** BLOCK block ACCEPTED");
                    }
                    Err(e) => eprintln!("[triopool] BLOCK submit failed: {e}"),
                }
            }
        }
        Ok(())
    }

    /// A status endpoint, so the first real miner is observable.
    fn serve_info(self: &Arc<Self>, listener: TcpListener) {
        for stream in listener.incoming() {
            let Ok(mut sock) = stream else { continue };
            let body = {
                let sh = self.shared.lock().unwrap();
                let lanes: Vec<Value> = self
                    .cfg
                    .parents
                    .iter()
                    .map(|p| {
                        let job = sh.current.values().find(|j| j.key.lane == p.prefix);
                        json!({
                            "lane": p.prefix,
                            "miners": sh.wanted.keys().filter(|k| k.lane == p.prefix).count(),
                            "job": job.map(|j| json!({
                                "id": j.id,
                                "parent_bits": format!("{:08x}", j.parent_bits),
                                "block_bits": format!("{:08x}", j.block_bits),
                                "share_difficulty": trio::target_to_difficulty(j.share_target),
                                "dropped_txs": j.dropped_txs,
                            })),
                        })
                    })
                    .collect();
                json!({
                    "mode": if self.cfg.solo { "solo" } else { "pool" },
                    "uptime_secs": self.started.elapsed().as_secs(),
                    "clients": sh.clients,
                    "lanes": lanes,
                    "payout_keys": sh.wanted.len(),
                    // In solo mode this is the only place a miner or operator
                    // can confirm the reward is routed where they asked.
                    "payouts": sh.wanted.keys().map(|k| json!({
                        "lane": k.lane,
                        "parent": k.parent_addr,
                        "block": k.block_addr,
                    })).collect::<Vec<_>>(),
                    "shares": sh.stats.shares,
                    "stale": sh.stats.stale,
                    "rejected": sh.stats.rejected,
                    "blocks": sh.stats.blocks,
                "found": sh.stats.found.iter().map(|f| json!({
                    "chain": f.chain,
                    "hash": f.hash,
                    "height": f.height,
                    "at": f.at,
                })).collect::<Vec<_>>(),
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
    let names: Vec<String> = cfg
        .parents
        .iter()
        .map(|p| format!("{}@{}", p.prefix, p.ws))
        .collect();
    println!(
        "[triopool] parents=[{}] block={} poll={}s share-shift={} mode={}",
        names.join(" "),
        cfg.block_http,
        cfg.poll.as_secs(),
        cfg.share_shift,
        if cfg.solo { "solo" } else { "pool" }
    );

    if cfg.probe {
        let mut bad = false;
        for p in &cfg.parents {
            let key = JobKey {
                lane: p.prefix.clone(),
                parent_addr: p.payout.clone(),
                block_addr: cfg.block_payout.clone(),
            };
            let up = p.prefix.to_uppercase();
            match build_job(&cfg, &key) {
                Ok(j) => {
                    println!(
                        "[{up}] OK  BLOCK bits={:08x} · parent daa={} bits={:08x} · payload={}B",
                        j.block_bits,
                        j.header.daa_score,
                        j.parent_bits,
                        j.coinbase.payload.len()
                    );
                    println!(
                        "[{up}] OK  commitment present, coinbase folds, header canonical, \
                         share difficulty {:.4} ({} mempool tx dropped)",
                        trio::target_to_difficulty(j.share_target),
                        j.dropped_txs
                    );
                    match structural_check(&j) {
                        Ok(t) if t.starts_with("INCONCLUSIVE") => println!(
                            "[{up}] ??  structural {}",
                            t.chars().take(120).collect::<String>()
                        ),
                        Ok(t) => println!(
                            "[{up}] OK  structural check {}",
                            t.chars().take(120).collect::<String>()
                        ),
                        Err(e) => {
                            // A POSITIVE structural complaint is a real defect.
                            eprintln!("[{up}] STRUCTURAL CHECK FAILED: {e}");
                            bad = true;
                        }
                    }
                }
                Err(e) => {
                    eprintln!("[{up}] PROBE FAILED: {e}");
                    bad = true;
                }
            }
        }
        std::process::exit(if bad { 1 } else { 0 });
    }

    let poll = cfg.poll;
    let listen = cfg.listen.clone();
    let info_listen = cfg.info_listen.clone();
    let pool = Arc::new(Pool {
        cfg,
        shared: Mutex::new(Shared {
            current: HashMap::new(),
            history: VecDeque::with_capacity(JOB_HISTORY),
            wanted: HashMap::new(),
            stats: Stats::default(),
            clients: 0,
        }),
        started: Instant::now(),
    });

    /*
     * In POOL mode the keys are known from the config, so build their jobs
     * before the listener opens — a miner that connects instantly gets work
     * rather than silence.
     *
     * In SOLO mode there is nothing to build: addresses arrive with
     * `mining.authorize`, and `want()` builds that miner's first job on the
     * spot. The startup check becomes a reachability probe instead, which still
     * catches a dead node or a bad --block-payout at boot. EVERY parent must be
     * reachable, because a miner may ask for any of them.
     */
    for p in pool.cfg.parents.clone() {
        let key = JobKey {
            lane: p.prefix.clone(),
            parent_addr: p.payout.clone(),
            block_addr: pool.cfg.block_payout.clone(),
        };
        match build_job(&pool.cfg, &key) {
            Ok(_) => println!("[triopool] {} reachable", p.prefix),
            Err(e) => {
                eprintln!("[triopool] {} is not usable: {e}", p.prefix);
                std::process::exit(1);
            }
        }
    }
    if !pool.cfg.solo {
        for k in pool.pool_keys() {
            pool.want(&k);
        }
        println!("[triopool] pool-mode jobs ready for every parent");
    }

    if let Some(addr) = &info_listen {
        match TcpListener::bind(addr) {
            Ok(l) => {
                println!("[triopool] info on {addr}");
                let me = pool.clone();
                std::thread::spawn(move || me.serve_info(l));
            }
            Err(e) => eprintln!("[triopool] cannot bind info {addr}: {e}"),
        }
    }

    if let Some(addr) = &listen {
        match TcpListener::bind(addr) {
            Ok(l) => {
                println!("[triopool] stratum on {addr}");
                let me = pool.clone();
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
                eprintln!("[triopool] cannot bind stratum {addr}: {e}");
                std::process::exit(1);
            }
        }
    } else {
        println!("[triopool] no --listen: refreshing jobs only, serving nobody");
    }

    /*
     * Refresh forever, once per key somebody is actually mining.
     *
     * The key list is snapshotted and the lock RELEASED before any RPC. Each
     * refresh is two network round trips, and holding the mutex across them
     * would block every miner's notify for the duration — with N keys that is
     * N × latency of stalled job delivery every tick.
     */
    loop {
        sleep(poll);
        let keys: Vec<JobKey> = {
            let sh = pool.shared.lock().unwrap();
            sh.wanted.keys().cloned().collect()
        };
        if keys.is_empty() {
            // Solo mode with nobody connected. Not an error, and not worth an
            // RPC: there is no address to mine to.
            continue;
        }
        for key in keys {
            match build_job(&pool.cfg, &key) {
                Ok(j) => {
                    let mut sh = pool.shared.lock().unwrap();
                    // Only publish if the key is still wanted: the miner may
                    // have disconnected during the RPC, and re-inserting here
                    // would resurrect work nobody asked for.
                    if sh.wanted.contains_key(&key) {
                        sh.publish(Arc::new(j));
                    }
                }
                Err(e) => {
                    let n = {
                        let mut sh = pool.shared.lock().unwrap();
                        sh.stats.refresh_failures += 1;
                        sh.stats.refresh_failures
                    };
                    // Every failure is printed. A pool that quietly stops
                    // producing valid work looks exactly like an idle one.
                    eprintln!("[triopool] {} refresh failed ({n}): {e}", key.lane);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kas() -> String {
        format!("kaspa:{}", "q".repeat(61))
    }
    fn zks() -> String {
        format!("zkas:{}", "p".repeat(61))
    }
    fn blk() -> String {
        format!("block1{}", "y".repeat(50))
    }

    /// The username format the pool is documented with.
    #[test]
    #[test]
    fn the_found_log_is_bounded_and_newest_first() {
        /*
         * THE LEAK THIS PREVENTS. triopool is a long-running process, and a
         * pool that is working well finds blocks forever. An unbounded Vec of
         * finds grows without limit and only becomes visible as a slow leak on
         * the pools that are doing best, which is the worst time to discover
         * it. The cap is asserted here rather than trusted to the one caller.
         */
        let mut st = Stats::default();
        for i in 0..(FOUND_CAP as u64 + 40) {
            st.push_found(Found {
                chain: "kaspa".into(),
                hash: format!("{i:064x}"),
                height: i,
                at: 1_700_000_000 + i,
            });
        }
        assert_eq!(st.found.len(), FOUND_CAP, "the ring must stop growing");

        // Newest first, because the page renders the head of this list and a
        // "recent blocks" panel showing the oldest finds would be worse than
        // showing none.
        let heights: Vec<u64> = st.found.iter().map(|f| f.height).collect();
        let mut descending = heights.clone();
        descending.sort_unstable_by(|a, b| b.cmp(a));
        assert_eq!(heights, descending, "newest find must be at the front");
        assert_eq!(
            heights[0],
            FOUND_CAP as u64 + 39,
            "the most recent find must survive; the OLDEST is what gets dropped"
        );
    }

    fn the_documented_username_parses() {
        let p = parse_payouts(&format!("{}block:{}{}", kas(), blk(), zks()));
        assert_eq!(p.parents.get("kaspa"), Some(&kas()));
        assert_eq!(p.parents.get("zkas"), Some(&zks()));
        assert_eq!(p.block.as_deref(), Some(blk().as_str()));
    }

    /// ORDER MUST NOT MATTER. That is the entire reason the segments are
    /// prefix-tagged rather than positional, so it is asserted over every
    /// permutation rather than the one the docs happen to show.
    #[test]
    fn any_order_gives_the_same_answer() {
        let b = format!("block:{}", blk());
        let orders = [
            format!("{}{}{}", kas(), b, zks()),
            format!("{}{}{}", kas(), zks(), b),
            format!("{}{}{}", b, kas(), zks()),
            format!("{}{}{}", b, zks(), kas()),
            format!("{}{}{}", zks(), kas(), b),
            format!("{}{}{}", zks(), b, kas()),
        ];
        for u in &orders {
            let p = parse_payouts(u);
            assert_eq!(p.parents.get("kaspa"), Some(&kas()), "kaspa in {u}");
            assert_eq!(p.parents.get("zkas"), Some(&zks()), "zkas in {u}");
            assert_eq!(p.block.as_deref(), Some(blk().as_str()), "block in {u}");
        }
    }

    /// Separators and worker suffixes are noise, not structure.
    #[test]
    fn plus_separators_and_worker_suffixes_are_tolerated() {
        // The earlier `+` format, still configured in miners today.
        let p = parse_payouts(&format!("{}+{}.rig1", kas(), blk()));
        assert_eq!(p.parents.get("kaspa"), Some(&kas()));
        assert_eq!(p.block.as_deref(), Some(blk().as_str()));
        assert_eq!(p.worker.as_deref(), Some("rig1"));

        // And the bare `block1…` form with no label at all.
        let q = parse_payouts(&format!("{}{}", kas(), blk()));
        assert_eq!(q.block.as_deref(), Some(blk().as_str()));
    }

    /// One chain only is a legitimate configuration, not an error.
    #[test]
    fn a_single_parent_is_fine() {
        let p = parse_payouts(&zks());
        assert_eq!(p.parents.get("zkas"), Some(&zks()));
        assert!(p.parents.get("kaspa").is_none());
        assert!(
            p.block.is_none(),
            "no block: segment means fall back to the pool's address"
        );
    }

    /// A worker name alone names nothing — which is what makes the refusal in
    /// `keys_for` fire instead of mining to an empty address.
    #[test]
    fn a_worker_name_alone_names_no_addresses() {
        for u in ["rig1", "", "x", "worker.1"] {
            let p = parse_payouts(u);
            assert!(p.parents.is_empty(), "{u:?} must name no parent");
            assert!(p.block.is_none(), "{u:?} must name no BLOCK address");
        }
    }

    /// Tags are matched case-insensitively: firmware upper-cases usernames
    /// often enough to matter.
    #[test]
    fn tags_are_matched_case_insensitively() {
        let p = parse_payouts(&kas().to_uppercase());
        assert!(p.parents.contains_key("kaspa"));
    }

    #[test]
    fn address_shape_rejects_the_obvious_mistakes() {
        assert!(looks_like_address(&kas(), "kaspa"));
        assert!(!looks_like_address(&kas(), "zkas"), "wrong prefix");
        assert!(!looks_like_address("kaspa:short", "kaspa"), "truncated");
        assert!(!looks_like_address("rig1", "kaspa"), "a worker name");
        // Upper case is not in the charset, so a mangled address is caught.
        assert!(!looks_like_address(&kas().to_uppercase(), "kaspa"));
    }

    /// The share target must never be harder than either real target: a miner
    /// only reports hashes beating the share target, so a harder one silently
    /// discards found blocks.
    #[test]
    fn the_share_target_is_never_harder_than_either_real_target() {
        let parent = compact_to_target(0x1a02_8bd9).expect("kaspa bits");
        let block = compact_to_target(0x1953_8f60).expect("block bits");
        for shift in [0u32, 1, 8, 16, 32, 64, 200] {
            let s = share_target(parent, block, shift);
            assert!(s >= parent, "shift {shift}: at least as easy as the parent's");
            assert!(s >= block, "shift {shift}: at least as easy as BLOCK's");
        }
        assert_eq!(share_target(parent, block, 255), U256::MAX, "must saturate");
    }

    /// `pre_pow_words` must be reconstructible from the wire alone. A word or
    /// byte order mistake here gives a miner that hashes happily and never
    /// finds anything.
    #[test]
    fn the_wire_words_rebuild_the_pre_pow_hash() {
        let h = KaspaHeader {
            version: 2,
            parents_by_level: vec![vec![[0xcc; 32]]],
            hash_merkle_root: [0xa0; 32],
            accepted_id_merkle_root: [0x92; 32],
            utxo_commitment: [0u8; 32],
            timestamp: 1_796_344_708_588,
            bits: 436_373_442,
            nonce: 0,
            daa_score: 11_271_246,
            blue_score: 11_231_828,
            blue_work: vec![0x31, 0xa1, 0xed],
            pruning_point: [0u8; 32],
        };
        let words = pre_pow_words(&h);
        let mut rebuilt = [0u8; 32];
        for (i, w) in words.iter().enumerate() {
            rebuilt[i * 8..i * 8 + 8].copy_from_slice(&w.to_le_bytes());
        }
        assert_eq!(rebuilt, h.pre_pow_hash());
    }
}
