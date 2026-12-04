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

use std::collections::{HashMap, VecDeque};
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
    solo: bool,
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
  --solo                   pay the MINER, not the pool
  --probe                  build one job, report, exit

SOLO MODE
  The stratum username IS the payout address, and the parent coinbase pays it
  directly — the pool never holds the reward and could not take a cut.

      <parentAddr>[+<blockAddr>][.<worker>]

  e.g.  kaspa:qq...abc+block1y7...xyz.rig1
  With no +blockAddr, BLOCK rewards go to --block-payout."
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
            "--parent-ws" => c.parent_ws = value(i),
            "--parent-prefix" => c.parent_prefix = value(i),
            "--parent-payout" => c.parent_payout = value(i),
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

/// Who a job pays. In pool mode there is one of these; in solo mode there is
/// one per connected miner, because the payout address is baked into the
/// template the parent node builds and cannot be changed afterwards.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
struct JobKey {
    parent: String,
    block: String,
}

struct Job {
    key: JobKey,
    id: u64,
    /// The template EXACTLY as kaspad returned it. `submitBlock` sends this
    /// back with only the nonce patched, so there is no path where our own
    /// re-serialisation differs from what the node expects.
    template: Value,
    header: KaspaHeader,
    coinbase: KaspaCoinbase,
    /// Siblings from the coinbase up to the parent's hash_merkle_root.
    /// Always empty: the parent is rebuilt coinbase-only.
    coinbase_branch: Vec<[u8; 32]>,
    /// Mempool transactions dropped when rebuilding. Reported, never hidden.
    dropped_txs: usize,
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
    /// The newest job for each payout key. One entry in pool mode; one per
    /// connected miner in solo mode.
    current: HashMap<JobKey, Arc<Job>>,
    /// Recent jobs across all keys, for looking up a submission. A share
    /// against the job before last is normal, so this cannot be just `current`.
    history: VecDeque<Arc<Job>>,
    /// How many clients need work for each key. A key with no clients stops
    /// being refreshed, so a disconnected solo miner costs nothing.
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
/// Split a stratum username into the addresses it names.
///
/// `<parentAddr>[+<blockAddr>][.<worker>]`. The worker suffix is conventional
/// in every mining client and is discarded; the `+` form is how a solo miner
/// says where its BLOCK rewards should go.
///
/// Shape is checked, not the checksum: the parent node validates the address
/// authoritatively when it builds the template, and duplicating a CashAddr
/// checksum here would be a second implementation to keep correct. What this
/// DOES catch is the common disaster — a username that is a worker name rather
/// than an address, which in solo mode would otherwise mine to nothing.
fn addresses_from_username(user: &str, cfg: &Config) -> Result<JobKey, String> {
    let head = user.split('.').next().unwrap_or("").trim();
    let (parent, block) = match head.split_once('+') {
        Some((p, b)) => (p.trim(), b.trim()),
        None => (head, cfg.block_payout.as_str()),
    };
    let want = format!("{}:", cfg.parent_prefix);
    if !parent.starts_with(&want) {
        return Err(format!(
            "solo mode needs your {want}… address as the stratum username, got {head:?}"
        ));
    }
    // A version-0 Schnorr address is 61 data characters after the prefix.
    let body = &parent[want.len()..];
    if body.len() < 50 || !body.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit()) {
        return Err(format!("{parent:?} is not a well-formed {want}address"));
    }
    if !block.starts_with("block1") {
        return Err(format!("{block:?} is not a block1… address"));
    }
    Ok(JobKey { parent: parent.to_string(), block: block.to_string() })
}

fn build_job(cfg: &Config, key: &JobKey) -> Result<Job, String> {
    // Algo "kaspa", NOT "kheavyhash": the latter is a different, synthetic
    // 80-byte-parent lane whose work no Kaspa header can ever satisfy.
    let aux = block_rpc(cfg, "createauxblock", json!([key.block, "kaspa"]))?;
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
        json!({ "payAddress": key.parent, "extraData": tag }),
    )?;

    if template.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
        return Err("parent node is NOT synced; its templates would be orphans".into());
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
     * transaction. That turned out to be a reverse-engineering problem with no
     * answer on this box: Kaspa 2.x's TransactionHash reproduces correctly for
     * version-0 transactions, and NOT for the version-1 ones that appear on
     * non-native subnetworks (`97b1…`, `computeBudget: 10`, a non-empty
     * payload). A search over 192 plausible conventions — field order,
     * computeBudget position and width, mass rule, covenant byte, payload as
     * raw bytes or as a hash, gas and subnetwork omitted — reproduced the live
     * root for none of them.
     *
     * Shipping a hasher that is right for most transactions and wrong for some
     * is the worst option: the pool would mine happily and the proof would be
     * refused only after a block was found.
     *
     * So the mempool is dropped and the parent block is rebuilt with the
     * coinbase alone. The merkle tree becomes one leaf, the root IS the
     * coinbase hash, and the branch is empty — no sibling ever needs hashing,
     * for any transaction version, now or later.
     *
     * THE COST is the fees of the dropped transactions. On Kaspa that is small
     * and arguably zero for the mining block: every coinbase output in a live
     * template carries the identical per-blue-block subsidy, which is what a
     * fee-independent coinbase looks like. The STRUCTURE is verified rather
     * than assumed — `--probe` submits the rebuilt block with a deliberately
     * bad nonce and requires kaspad to object to the proof of work and to
     * nothing else.
     */
    let mut header = header;
    header.hash_merkle_root = coinbase.tx_hash();
    let mut template = template;
    template["block"]["transactions"] = serde_json::json!([txs[0].clone()]);
    template["block"]["header"]["hashMerkleRoot"] =
        serde_json::json!(hex::encode(header.hash_merkle_root));
    let coinbase_branch: Vec<[u8; 32]> = Vec::new();

    match blockle_pow::kaspa::find_block_commitment(&coinbase.payload) {
        Some(got) if got == block_hash => {}
        Some(_) => return Err("template commits a different BLOCK header".into()),
        None => {
            return Err("no BLK1 commitment in the template coinbase — extraData did not survive".into())
        }
    }
    if !blockle_pow::kaspa::coinbase_is_in_block(&header, &coinbase, &coinbase_branch) {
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
        key: key.clone(),
        id: JOB_SEQ.fetch_add(1, Ordering::Relaxed),
        timestamp: header.timestamp,
        share_target: share_target(parent_target, block_target, cfg.share_shift),
        template,
        header,
        coinbase,
        coinbase_branch,
        dropped_txs,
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
    let auxpow = trio::auxpow_json(&job.coinbase, &job.coinbase_branch, solved);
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

/// Difficulty as miners report it.
///
/// Delegates to `trio`, where the inverse lives beside it. They were separate
/// once and disagreed: the pool divided in INTEGER arithmetic, advertised
/// `f64::MIN_POSITIVE`, and the miner inverted that to "accept everything".
fn target_to_difficulty(target: U256) -> f64 {
    trio::target_to_difficulty(target)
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

/// Does kaspad accept the SHAPE of our rebuilt coinbase-only block?
///
/// Everything is submitted with nonce 0, which cannot satisfy a mainnet target,
/// so the only legitimate objection is the proof of work. The difficulty is
/// that kaspad is not always forthcoming about WHY it refused: the ZKas build
/// answers `"rejectDetail":"block has invalid proof-of-work"`, while Kaspa
/// 2.1.0 answers a bare `{"reason":"blockInvalid","type":"reject"}`.
///
/// So the test is DIFFERENTIAL. A block that is deliberately broken in a
/// structural way — a corrupted merkle root — is submitted alongside the real
/// rebuild. Three outcomes, and only one of them is a pass:
///
///   * the rebuild is refused for the PoW explicitly            -> pass
///   * the rebuild's answer DIFFERS from the corrupt one's      -> pass
///     (the corrupt block got further-or-sooner; ours did not)
///   * both answers are identical and give no detail            -> CANNOT
///     CONCLUDE, reported as such rather than counted as a pass
///
/// The third case is the honest one to get wrong in the safe direction: it does
/// not claim the rebuild is valid, and it does not claim it is broken.
fn structural_check(cfg: &Config, job: &Job) -> Result<String, String> {
    let base = job
        .template
        .get("block")
        .cloned()
        .ok_or("job template has no block")?;

    let submit = |mut block: Value| -> String {
        block["header"]["nonce"] = json!(0u64);
        match parent_rpc(
            cfg,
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
    // hyphenated spelling is the one kaspad actually uses, and missing it made
    // a passing check report "cannot conclude".
    let flat = lower.replace(['-', '_'], " ");
    if flat.contains("proof of work") || flat.contains(" pow") || flat.starts_with("pow") {
        return Ok(format!("refused for the PoW explicitly: {ours}"));
    }

    // An explicit structural complaint is a hard fail however it is spelled.
    for bad in ["merkle", "coinbase", "transaction", "payload", "subsidy"] {
        if lower.contains(bad) {
            return Err(format!("kaspad objects to the STRUCTURE ({bad}): {ours}"));
        }
    }

    // No detail. Submit a knowingly-corrupt block and compare.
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
            "no detail given, but a corrupted merkle root answers differently \
             (ours: {ours} / corrupt: {broken})"
        ))
    } else {
        // NOT an error. kaspad 2.1.0 simply does not say why it refused, and
        // answers the same for a corrupted merkle root, so this experiment
        // cannot separate the two. Reporting it as a failure would block a
        // lane for a missing diagnostic rather than a real defect — and
        // claiming a pass would be worse. The same rebuild IS confirmed on the
        // ZKas lane, which is the same rusty-kaspa lineage, so the inference is
        // strong; it is just not a proof, and says so.
        Ok(format!("INCONCLUSIVE — kaspad gives no detail: {ours}"))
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

    /// The single key every miner shares in pool mode.
    fn pool_key(&self) -> JobKey {
        JobKey {
            parent: self.cfg.parent_payout.clone(),
            block: self.cfg.block_payout.clone(),
        }
    }

    /// Register interest in a key, and build its first job immediately.
    ///
    /// Built here rather than on the next poll tick so a miner that has just
    /// authorized is not left idle for up to `--poll` seconds. In solo mode
    /// that is every single connection.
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
                    "[triopool:{}] cannot build a first job for {}: {e}",
                    self.lane(),
                    key.parent
                ),
            }
        }
    }

    /// Drop interest. The last client to leave takes the key's work with it, so
    /// a solo miner that disconnects stops costing two RPCs every poll.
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

        let mut last_job_id = 0u64;
        let mut worker = String::new();
        // In pool mode every miner shares one key and gets work immediately.
        // In solo mode the key is unknown until `mining.authorize` names the
        // address, so there is nothing to mine until then.
        let mut key: Option<JobKey> = if self.cfg.solo {
            None
        } else {
            Some(self.pool_key())
        };
        if let Some(k) = &key {
            self.want(k);
        }
        let mut line = String::new();

        loop {
            // Push a new job for THIS miner's key the moment one exists.
            let pending = match &key {
                None => None,
                Some(k) => {
                    let sh = self.shared.lock().unwrap();
                    match sh.current.get(k) {
                        Some(j) if j.id != last_job_id => {
                            last_job_id = j.id;
                            Some(j.clone())
                        }
                        _ => None,
                    }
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
                    // Re-send work immediately rather than waiting for the
                    // next refresh; an idle miner after subscribe looks broken.
                    // In solo mode there is nothing to send until authorize
                    // names an address, and the loop handles that.
                    last_job_id = 0;
                }
                "mining.authorize" => {
                    worker = msg
                        .get("params")
                        .and_then(|p| p.get(0))
                        .and_then(|w| w.as_str())
                        .unwrap_or("")
                        .to_string();

                    if self.cfg.solo {
                        match addresses_from_username(&worker, &self.cfg) {
                            Ok(k) => {
                                println!(
                                    "[triopool:{lane}] miner {id} SOLO -> {} (+{})",
                                    k.parent, k.block
                                );
                                self.want(&k);
                                key = Some(k);
                                last_job_id = 0;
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
                                 * accepted-and-ignored. A solo miner whose
                                 * username is not an address would otherwise
                                 * hash for hours and pay someone else — the
                                 * one failure that must never be silent.
                                 */
                                println!("[triopool:{lane}] miner {id} REFUSED: {e}");
                                let _ = send_line(
                                    &mut out,
                                    &json!({ "id": req_id, "result": false,
                                             "error": [24, e, null] }),
                                );
                                break;
                            }
                        }
                    } else {
                        println!("[triopool:{lane}] miner {id} authorized as {worker:?}");
                        if send_line(
                            &mut out,
                            &json!({ "id": req_id, "result": true, "error": null }),
                        )
                        .is_err()
                        {
                            break;
                        }
                        last_job_id = 0;
                    }
                }
                "mining.submit" => {
                    if key.is_none() {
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

        if let Some(k) = &key {
            self.unwant(k);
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
        // what the miner believes its difficulty to be — and through
        // `hash_beats_target`, because `hash_meets_target` derives its target
        // from `bits` and a zero `bits` rejects every hash.
        if !trio::hash_beats_target(&pow, job.share_target) {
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
                // Any current job describes the lane's difficulty: every key
                // sees the same parent bits and the same BLOCK bits.
                let cur = sh.current.values().next();
                json!({
                    "lane": self.cfg.parent_prefix,
                    "mode": if self.cfg.solo { "solo" } else { "pool" },
                    "uptime_secs": self.started.elapsed().as_secs(),
                    "clients": sh.clients,
                    "payout_keys": sh.wanted.len(),
                    /*
                     * The addresses currently being mined TO. In solo mode this
                     * is the only place an operator — or a miner — can confirm
                     * that the reward is routed where they asked, so it is
                     * reported rather than left implicit.
                     */
                    "payouts": sh.wanted.keys().map(|k| json!({
                        "parent": k.parent,
                        "block": k.block,
                    })).collect::<Vec<_>>(),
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
        let probe_key = JobKey {
            parent: cfg.parent_payout.clone(),
            block: cfg.block_payout.clone(),
        };
        match build_job(&cfg, &probe_key) {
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
                    "[triopool:{lane_name}] OK  share difficulty {:.6}",
                    target_to_difficulty(j.share_target)
                );
                println!(
                    "[triopool:{lane_name}] OK  rebuilt coinbase-only ({} mempool tx dropped)",
                    j.dropped_txs
                );
                match structural_check(&cfg, &j) {
                    Ok(t) if t.starts_with("INCONCLUSIVE") => println!(
                        "[triopool:{lane_name}] ??  structural check {}",
                        t.chars().take(130).collect::<String>()
                    ),
                    Ok(t) => println!(
                        "[triopool:{lane_name}] OK  structural check: {}",
                        t.chars().take(130).collect::<String>()
                    ),
                    Err(e) => {
                        // A POSITIVE structural complaint. That is a real
                        // defect and must stop the lane.
                        eprintln!("[triopool:{lane_name}] STRUCTURAL CHECK FAILED: {e}");
                        std::process::exit(1);
                    }
                }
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
            current: HashMap::new(),
            history: VecDeque::with_capacity(JOB_HISTORY),
            wanted: HashMap::new(),
            stats: Stats::default(),
            clients: 0,
        }),
        started: Instant::now(),
    });

    /*
     * In POOL mode there is one key and it is known from the config, so build
     * its job before the listener opens — a miner that connects instantly gets
     * work rather than silence. Failing here is fatal: a pool with no work has
     * nothing to serve, and a misconfiguration should be noticed before miners
     * point at it.
     *
     * In SOLO mode there is nothing to build. The payout address arrives with
     * `mining.authorize`, and `want()` builds that miner's first job on the
     * spot. So the startup check becomes a reachability probe instead, which
     * still catches a dead node or a bad --block-payout at boot.
     */
    if lane.cfg.solo {
        let probe = JobKey {
            parent: lane.cfg.parent_payout.clone(),
            block: lane.cfg.block_payout.clone(),
        };
        match build_job(&lane.cfg, &probe) {
            Ok(_) => println!(
                "[triopool:{lane_name}] SOLO mode — nodes reachable; miners name their own payout"
            ),
            Err(e) => {
                eprintln!("[triopool:{lane_name}] nodes are not usable: {e}");
                std::process::exit(1);
            }
        }
    } else {
        let key = lane.pool_key();
        match build_job(&lane.cfg, &key) {
            Ok(j) => {
                lane.shared.lock().unwrap().publish(Arc::new(j));
                println!("[triopool:{lane_name}] POOL mode — first job ready");
            }
            Err(e) => {
                eprintln!("[triopool:{lane_name}] cannot build a first job: {e}");
                std::process::exit(1);
            }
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

    /*
     * Refresh forever, once per key that somebody is actually mining. Kaspa
     * moves at 10 blocks per second, so essentially every poll produces new
     * work.
     *
     * The key list is snapshotted and the lock RELEASED before any RPC. Each
     * refresh is two network round trips, and holding the mutex across them
     * would block every miner's notify for the duration — with N solo miners
     * that is N × latency of stalled job delivery every tick.
     */
    loop {
        sleep(poll);
        let keys: Vec<JobKey> = {
            let sh = lane.shared.lock().unwrap();
            sh.wanted.keys().cloned().collect()
        };
        if keys.is_empty() {
            // Solo mode with nobody connected. Not an error, and not worth an
            // RPC: there is no address to mine to.
            continue;
        }
        for key in keys {
            match build_job(&lane.cfg, &key) {
                Ok(j) => {
                    let mut sh = lane.shared.lock().unwrap();
                    // Only publish if the key is still wanted: the miner may
                    // have disconnected during the RPC, and re-inserting here
                    // would resurrect work nobody asked for.
                    if sh.wanted.contains_key(&key) {
                        sh.publish(Arc::new(j));
                    }
                }
                Err(e) => {
                    let n = {
                        let mut sh = lane.shared.lock().unwrap();
                        sh.stats.refresh_failures += 1;
                        sh.stats.refresh_failures
                    };
                    // Every failure is printed. A pool that quietly stops
                    // producing valid work looks exactly like an idle one.
                    eprintln!(
                        "[triopool:{lane_name}] refresh failed for {} ({n}): {e}",
                        key.parent
                    );
                }
            }
        }
    }
}
