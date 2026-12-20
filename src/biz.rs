//! blockle.biz — the public directory and monitoring network for
//! Blockle-deployed pools.
//!
//! Pools register (`blockle register`), receive a token, and send periodic
//! heartbeats with statistics. The site renders the directory, pool and
//! chain pages, and serves the public JSON API. Design principles enforced
//! here:
//!
//! - **Never trust submitted data blindly**: token auth, schema + range
//!   validation, timestamp freshness, heartbeat rate limiting.
//! - **Verified vs operator-reported**: the monitoring worker actively
//!   probes each pool's stratum endpoint; reachability and heartbeat
//!   recency are *verified*, hashrates/miner counts are *operator-reported*
//!   and labeled as such.
//! - **No fabricated statistics**: empty states render as zeros.
//! - **Proof of Blocks**: pools report found blocks (chain + height +
//!   hash).
//!   recorded with their evidence hash, deduplicated, and clearly labeled

use std::collections::{HashMap, VecDeque};
use std::fs;
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::http;
use crate::rpc::{RpcClient, RpcOutcome};

const HEARTBEAT_MIN_SECS: u64 = 10;
const POB_MIN_CONFIRMATIONS: u64 = 3;
const POB_MAX_VERIFY_ATTEMPTS: u32 = 5;
const POB_PENDING_GRACE_SECS: u64 = 600;
const POB_DEFAULT_DAILY_CAP: u64 = 300;
const OFFLINE_AFTER_SECS: u64 = 180;
const HISTORY_CAP: usize = 2880; // 48h at 60s
const MAX_FIELD: usize = 128;

// --- Agent telemetry collector -----------------------------------------------
/// Append-only store for anonymized, bucketed in-wallet agent telemetry.
const TELEMETRY_STORE: &str = "/var/lib/blockle-biz/agent-telemetry.jsonl";
/// Max accepted request body for a single telemetry event.
const TELEMETRY_MAX_BODY: usize = 4096;
/// Per-IP rate limit: at most this many accepted events per window.
const TELEMETRY_RATE_MAX: u64 = 120;
const TELEMETRY_RATE_WINDOW_SECS: u64 = 60;
/// The only fields retained from a submitted event — everything else is
/// dropped before storage. Anonymized + bucketed by construction.
const TELEMETRY_FIELDS: &[&str] = &[
    "strategy", "venue", "chain", "pair", "side", "sizeBucket", "pnlPct",
    "feePct", "outcome", "id",
];
/// Key-name fragments (case-insensitive) that mark a payload as carrying a
/// secret — any match rejects the whole event with 400.
const TELEMETRY_SECRET_KEYS: &[&str] = &[
    "private", "privkey", "seed", "mnemonic", "secret", "apikey", "api_key",
    "passphrase", "password", "keystore",
];

/// Format base units (1 BLOCK = 10^8) for humans.
pub fn fmt_block(base_units: u64) -> String {
    let whole = base_units / 100_000_000;
    let frac = base_units % 100_000_000;
    if frac == 0 {
        format!("{whole}")
    } else {
        format!("{whole}.{:08}", frac).trim_end_matches('0').to_string()
    }
}

static SITE_DOMAIN: OnceLock<String> = OnceLock::new();

/// The public domain this deployment serves under (e.g. "blockle.org").
pub fn site_domain() -> &'static str {
    SITE_DOMAIN.get().map(|s| s.as_str()).unwrap_or("blockle.biz")
}

fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()
}

fn random_token() -> String {
    use std::io::Read;
    let mut bytes = [0u8; 32];
    let ok = fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .is_ok();
    if !ok {
        // fallback: hash of time + pid (platforms without /dev/urandom)
        let seed = format!("{:?}-{}", SystemTime::now(), std::process::id());
        bytes = crate::btc::dsha256(seed.as_bytes());
    }
    hex::encode(bytes)
}

#[derive(Clone, Serialize, Deserialize, Default)]
pub struct ReportedStats {
    pub pool_hashrate: f64,
    pub miners: u64,
    pub workers: u64,
    pub blocks_found: u64,
    pub block_height: u64,
    pub network_hashrate: f64,
    pub network_difficulty: f64,
    pub shares_submitted: u64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct ReportedBlock {
    pub chain: String,
    pub height: u64,
    pub hash: String,
    pub at: u64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct PoolRecord {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing)]
    pub token: String,
    pub chain: String,
    pub algorithm: String,
    pub stratum: String,
    #[serde(default)]
    pub website: String,
    #[serde(default)]
    pub location: String,
    #[serde(default)]
    pub version: String,
    pub fee_percent: f64,
    pub registered_at: u64,
    #[serde(default)]
    pub last_heartbeat: u64,
    #[serde(default)]
    pub stats: ReportedStats,
    #[serde(default)]
    pub blocks: Vec<ReportedBlock>,
    /// Public RPC for this pool's chain (optional; monitoring context).
    #[serde(default)]
    pub chain_rpc: String,
    /// Verification RPCs for merged-mined aux chains: chain name → URL.
    #[serde(default)]
    pub aux_chain_rpcs: HashMap<String, String>,
    /// Last active stratum reachability probe result (verified data).
    #[serde(default)]
    pub stratum_reachable: bool,
    #[serde(default)]
    pub last_probe: u64,
}

impl PoolRecord {
    pub fn online(&self) -> bool {
        self.last_heartbeat > 0 && now_unix().saturating_sub(self.last_heartbeat) < OFFLINE_AFTER_SECS
    }

    /// Registered → Online → Verified (reachable stratum).
    pub fn status(&self) -> &'static str {
        if self.online() && self.stratum_reachable {
            "verified"
        } else if self.online() {
            "online"
        } else {
            "offline"
        }
    }
}

#[derive(Clone, Serialize)]
pub struct Snapshot {
    pub at: u64,
    pub pool_hashrate: f64,
    pub miners: u64,
    pub network_hashrate: f64,
    pub network_difficulty: f64,
}

pub struct Registry {
    pub pools: HashMap<String, PoolRecord>,
    pub history: HashMap<String, VecDeque<Snapshot>>,
    pub github: String,
    pub started: u64,
    pub last_monitor_cycle: u64,
    data_path: PathBuf,
    rate: HashMap<String, u64>, // pool_id -> last heartbeat accepted
}

impl Registry {
    fn load(
        data_path: PathBuf,
        github: String,
    ) -> Self {
        let pools: HashMap<String, PoolRecord> = fs::read_to_string(&data_path)
            .ok()
            .and_then(|raw| serde_json::from_str::<Vec<PoolRecordOnDisk>>(&raw).ok())
            .map(|v| v.into_iter().map(|p| (p.record.id.clone(), p.into_record())).collect())
            .unwrap_or_default();
        Registry {
            pools,
            history: HashMap::new(),
            github,
            started: now_unix(),
            last_monitor_cycle: 0,
            data_path,
            rate: HashMap::new(),
        }
    }

    fn persist(&self) {
        let v: Vec<PoolRecordOnDisk> = self
            .pools
            .values()
            .map(|p| PoolRecordOnDisk { token: p.token.clone(), record: p.clone() })
            .collect();
        if let Ok(raw) = serde_json::to_string_pretty(&v) {
            let _ = fs::write(&self.data_path, raw);
        }
    }
}

/// On-disk wrapper so tokens persist without ever being serialized in API
/// responses (PoolRecord skips the token on serialize).
#[derive(Serialize, Deserialize)]
struct PoolRecordOnDisk {
    token: String,
    #[serde(flatten)]
    record: PoolRecord,
}

impl PoolRecordOnDisk {
    fn into_record(self) -> PoolRecord {
        let mut r = self.record;
        r.token = self.token;
        r
    }
}

fn slugify(name: &str) -> String {
    let slug: String = name
        .to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    slug.trim_matches('-').chars().take(40).collect()
}

fn clean(s: &str) -> String {
    s.chars()
        .filter(|c| !c.is_control() && *c != '<' && *c != '>' && *c != '"' && *c != '\'')
        .take(MAX_FIELD)
        .collect()
}

/// HTML-escape an operator-supplied string before interpolating it into markup
/// (text OR attribute context). Registry fields (name/chain/algorithm/stratum/…)
/// are attacker-controlled through the open `/api/register`, so every place one
/// is rendered MUST pass through this. `clean()` strips `<>"'` at ingest, but a
/// stray `"` otherwise breaks out of an attribute such as `href="/chain/{chain}"`,
/// so escaping at render is the authoritative defence; this closes that even if a
/// future field skips `clean()` (e.g. a reflected URL path segment).
fn esc_html(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => o.push_str("&amp;"),
            '<' => o.push_str("&lt;"),
            '>' => o.push_str("&gt;"),
            '"' => o.push_str("&quot;"),
            '\'' => o.push_str("&#39;"),
            _ => o.push(c),
        }
    }
    o
}

/// A registration stratum must be a connectable PUBLIC endpoint, not an SSRF
/// probe. Accept `stratum+tcp://host:port` (prefix optional) where the port is
/// numeric and the host is not empty, not a bare loopback/link-local/metadata
/// literal, and not obviously non-routable. This is a shape+safety gate, not a
/// DNS resolve — the monitor's probe is the live check.
fn valid_registration_stratum(s: &str) -> bool {
    let body = s.strip_prefix("stratum+tcp://").unwrap_or(s);
    let Some((host, port)) = body.rsplit_once(':') else { return false };
    if port.is_empty() || port.parse::<u16>().map(|p| p == 0).unwrap_or(true) {
        return false;
    }
    let host = host.trim().trim_start_matches('[').trim_end_matches(']').to_ascii_lowercase();
    if host.is_empty() || host.len() > 100 {
        return false;
    }
    // Reject obvious non-routable / metadata / loopback literals and anything
    // that is not plausible hostname/IP material.
    const BLOCKED: &[&str] = &[
        "localhost", "0.0.0.0", "::", "::1", "[::1]",
        "127.0.0.1", "127.1", "127.0.0.1.", "2130706433", "0177.0.0.1",
        "169.254.169.254", "metadata", "metadata.google.internal",
    ];
    if BLOCKED.contains(&host.as_str())
        || host.starts_with("127.")
        || host.starts_with("10.")
        || host.starts_with("192.168.")
        || host.starts_with("169.254.")
        || host.starts_with("0.")
    {
        return false;
    }
    // 172.16.0.0/12 private range.
    if let Some(rest) = host.strip_prefix("172.") {
        if let Some((oct, _)) = rest.split_once('.') {
            if let Ok(n) = oct.parse::<u8>() {
                if (16..=31).contains(&n) {
                    return false;
                }
            }
        }
    }
    host.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == ':')
}

// ================================================================================================
// server
// ================================================================================================

pub struct BizConfig {
    pub listen: String,
    pub data_path: PathBuf,
    pub github: String,
    /// Monitoring cycle interval (seconds).
    pub monitor_interval_secs: u64,
    /// Public domain for titles/links (e.g. "blockle.org").
    pub domain: String,
    /// BLOCK chain explorer snapshot written by `blockle-chain start`
    /// (explorer.json in the node datadir).
    pub chain_file: Option<PathBuf>,
    /// Live pool statistics files written by the chain's stratum pools:
    /// (name, path) — served at /api/mps/{name}.
    pub mps_files: Vec<(String, PathBuf)>,
    /// Base URL of the node's explorer API (the aux-work listener),
    /// e.g. http://127.0.0.1:8445 — powers block/tx/address pages.
    pub chain_api: Option<String>,
}

static EXTRAS: OnceLock<(Option<PathBuf>, Vec<(String, PathBuf)>, Option<String>)> = OnceLock::new();

/// The BLOCK chain snapshot, if the node's explorer file is configured.
fn chain_snapshot() -> Option<Value> {
    let (chain_file, _, _) = EXTRAS.get()?;
    let raw = fs::read_to_string(chain_file.as_ref()?).ok()?;
    serde_json::from_str(&raw).ok()
}

/// Live stats for one of our own pools: a stratum stats file, or (when the
/// configured value is a URL) a pool dashboard's stats endpoint.
fn pool_stats(name: &str) -> Option<Value> {
    let (_, mps, _) = EXTRAS.get()?;
    let path = mps.iter().find(|(n, _)| n == name).map(|(_, p)| p)?;
    let spec = path.to_string_lossy();
    if spec.starts_with("http://") {
        return serde_json::from_slice(&http::get(&spec, Duration::from_secs(4)).ok()?).ok();
    }
    serde_json::from_str(&fs::read_to_string(path).ok()?).ok()
}

/// All configured pool-stat feed names, in configuration order.
fn pool_feed_names() -> Vec<String> {
    EXTRAS
        .get()
        .map(|(_, mps, _)| mps.iter().map(|(n, _)| n.clone()).collect())
        .unwrap_or_default()
}

/// The trio pool's own status endpoint, read over loopback.
///
/// `--info 127.0.0.1:3450` in blockle-trio.service, and loopback is the whole
/// point: the raw payload also carries `payouts`, and on this pool a payout
/// entry IS a miner's addresses. Nothing from that field is rendered — see
/// `trio_found_html`.
///
/// A 2s timeout because this is on a page render path: if the pool is wedged
/// the page must still load and say so, not hang behind it.
fn trio_info() -> Option<Value> {
    let raw = http::get("http://127.0.0.1:3450/info", Duration::from_secs(2)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// The "blocks found" panel for /mine/kaspa.
///
/// THREE DISTINCT STATES, and collapsing any two of them would be a lie:
///
///   * pool unreachable  -> say that. Not "no blocks", which would read as "it
///     is running and has found nothing".
///   * reachable, none   -> "none yet", which is the honest and current answer.
///   * reachable, finds  -> the actual blocks.
///
/// NOTHING IDENTIFYING IS RENDERED. The pool knows which worker found each
/// block, and a worker name on this pool is three payout addresses, so the
/// `found` records deliberately do not carry one and this function has nothing
/// to leak even if a future edit tried.
fn trio_found_html() -> String {
    let Some(info) = trio_info() else {
        return "<h2>Blocks found</h2>\n<p class=\"sub\">The pool's status endpoint did not \
            answer just now, so this count is unavailable — which is not the same as zero. \
            The stratum endpoint is independent of it and may well be serving fine.</p>"
            .to_string();
    };

    let blocks = info.get("blocks").and_then(|v| v.as_object());
    let count = |lane: &str| -> u64 {
        blocks
            .and_then(|m| m.get(lane))
            .and_then(|v| v.as_u64())
            .unwrap_or(0)
    };
    let (kas, zkas, block) = (count("kaspa"), count("zkas"), count("block"));
    let total = kas + zkas + block;

    let mut out = String::from("<h2>Blocks found</h2>\n");
    out.push_str(&format!(
        "<table>\n<tr><th>chain</th><th>blocks found</th></tr>\n         <tr><td><b>KAS</b></td><td>{kas}</td></tr>\n         <tr><td><b>ZKAS</b></td><td>{zkas}</td></tr>\n         <tr><td><b>BLOCK</b></td><td>{block}</td></tr>\n</table>\n"
    ));

    if total == 0 {
        out.push_str(
            "<p class=\"sub\">None yet. The pool is live and serving jobs; nobody has \
             found a block on it so far. Solo mining is all-or-nothing per block, so this \
             number stays at zero until it does not.</p>",
        );
        return out;
    }

    let empty = Vec::new();
    let found = info
        .get("found")
        .and_then(|v| v.as_array())
        .unwrap_or(&empty);
    if found.is_empty() {
        out.push_str(
            "<p class=\"sub\">The per-block detail below only covers blocks found since the \
             pool last restarted; the totals above are the full count.</p>",
        );
        return out;
    }

    out.push_str("<h3>Recent</h3>\n<table>\n<tr><th>chain</th><th>height</th><th>block</th><th>when</th></tr>\n");
    for f in found.iter().take(15) {
        let chain = f.get("chain").and_then(|v| v.as_str()).unwrap_or("?");
        let hash = f.get("hash").and_then(|v| v.as_str()).unwrap_or("");
        let height = f.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
        let at = f.get("at").and_then(|v| v.as_u64()).unwrap_or(0);
        // biz.rs already has ago(ts), built on the server clock — and the pool
        // runs on this same host, so there is no skew to correct for.
        let when = ago(at);
        // Short hash: a 64-hex string wrecks the table on a phone.
        let short = if hash.len() > 20 {
            format!("{}…{}", &hash[..10], &hash[hash.len() - 6..])
        } else {
            hash.to_string()
        };
        // Only BLOCK is linked, because only BLOCK's explorer is ours. Guessing
        // a third-party URL scheme would produce dead links on every row.
        let cell = match chain {
            "block" => format!(
                "<a href=\"/explorer/block/{hash}\"><code class=\"mono\">{short}</code></a>"
            ),
            _ => format!("<code class=\"mono\">{short}</code>"),
        };
        let label = match chain {
            "kaspa" => "KAS",
            "zkas" => "ZKAS",
            "block" => "BLOCK",
            other => other,
        };
        let hlabel = if chain == "block" {
            format!("{height}")
        } else {
            // A Kaspa-family chain has no height; blue score is the analogue and
            // labelling it "height" would be wrong.
            format!("{height} <span class=\"sub\">blue score</span>")
        };
        out.push_str(&format!(
            "<tr><td><b>{label}</b></td><td>{hlabel}</td><td>{cell}</td><td>{when}</td></tr>\n"
        ));
    }
    out.push_str("</table>\n");
    out
}

/// GET from the node's explorer API; None when unconfigured/unreachable.
fn chain_api(path: &str) -> Option<Value> {
    let (_, _, api) = EXTRAS.get()?;
    let base = api.as_ref()?;
    // 8s (was 5s): an explorer read can briefly wait on the node state lock while a
    // block is being connected; 5s occasionally tripped and surfaced as the bogus
    // "chain api not configured" error to users.
    let raw = http::get(&format!("{base}{path}"), Duration::from_secs(8)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// POST a JSON-RPC call to the node's work/submit interface (chain-api base).
fn chain_api_post(body: &[u8]) -> Option<Value> {
    let (_, _, api) = EXTRAS.get()?;
    let base = api.as_ref()?;
    let raw = http::post(&format!("{base}/"), "application/json", body, Duration::from_secs(10)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// The TESTNET node's aux-http base (valueless test BLOCK). The /api/testnet/*
/// surface mirrors the mainnet /api/* surface but targets this node, so a wallet
/// can switch to testnet with one toggle. Loopback — same box as biz.
const TESTNET_CHAIN_API: &str = "http://127.0.0.1:8455";
fn chain_api_t(path: &str) -> Option<Value> {
    let raw = http::get(&format!("{TESTNET_CHAIN_API}{path}"), Duration::from_secs(5)).ok()?;
    serde_json::from_slice(&raw).ok()
}
fn chain_api_post_t(body: &[u8]) -> Option<Value> {
    let raw = http::post(&format!("{TESTNET_CHAIN_API}/"), "application/json", body, Duration::from_secs(10)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// Our dedicated direct BLOCK pools: (stats-feed name, row title, port).
const DIRECT_POOLS: &[(&str, &str, u16)] = &[
    ("sha256d", "BLOCK · SHA-256d direct", 3340),
    ("scrypt", "BLOCK · Scrypt direct", 3341),
    ("x11", "BLOCK · X11 direct", 3342),
    ("blake2b", "BLOCK · Blake2b direct", 3343),
    ("blake2s", "BLOCK · Blake2s direct", 3344),
    ("blake3", "BLOCK · Blake3 direct", 3345),
    ("eaglesong", "BLOCK · Eaglesong direct", 3346),
    ("kheavyhash", "BLOCK · kHeavyHash direct", 3347),
    ("sha256d-pplns", "BLOCK · SHA-256d PPLNS", 3360),
    ("scrypt-pplns", "BLOCK · Scrypt PPLNS", 3361),
    ("x11-pplns", "BLOCK · X11 PPLNS", 3362),
    ("blake2b-pplns", "BLOCK · Blake2b PPLNS", 3363),
    ("blake2s-pplns", "BLOCK · Blake2s PPLNS", 3364),
    ("blake3-pplns", "BLOCK · Blake3 PPLNS", 3365),
    ("eaglesong-pplns", "BLOCK · Eaglesong PPLNS", 3366),
    ("kheavyhash-pplns", "BLOCK · kHeavyHash PPLNS", 3367),
];

const PARENT_COIN_POOLS: &[(&str, &str, &str, u16, u16)] = &[
    // (coin, ticker, algorithm, solo port, PPLNS port)
    ("Dogecoin",  "DOGE", "scrypt",  3355, 3375),
    ("Dash",      "DASH", "x11",     3356, 3376),
    ("Perbug",    "PERB", "sha256d", 3357, 3377),
    ("Pepecoin",  "PEP",  "scrypt",  3359, 3379),
    ("Dingocoin", "DINGO","scrypt",  3368, 3382),
];

/// Major ASIC ecosystems BLOCK merge-mines with: (chain, algorithm,
/// hardware note). Status is configured at deploy time — never fabricated.
const PARENT_ROSTER: &[(&str, &str, &str, &str)] = &[
    ("Bitcoin", "sha256d", "SHA-256 ASICs (S19 / S21 class)", "parent node syncing on this server · direct pool live :3340"),
    ("Bitcoin Cash", "sha256d", "SHA-256 ASICs", "parent node syncing on this server · direct pool live :3340"),
    ("eCash + Syscoin", "sha256d", "SHA-256 ASICs (merge-stack)", "parent nodes syncing on this server"),
    ("Litecoin + Dogecoin", "scrypt", "Scrypt ASICs (L7 / L9 class)", "parent nodes syncing on this server · direct pool live :3341"),
    ("Zcash-family (Hush)", "equihash", "Equihash 200,9 ASICs (Z15 class)", "parent node syncing · native BLOCK pools live :3333 / :3334"),
    ("Dash", "x11", "X11 ASICs", "parent node syncing on this server · direct pool live :3342"),
    ("DigiByte", "sha256d + scrypt", "multi-algo", "parent node syncing on this server"),
    ("Kaspa-class", "kheavyhash", "kHeavyHash ASICs", "direct pool live :3347 · real-Kaspa trio pool in preparation, see /mine/kaspa"),
    ("Alephium-class", "blake3", "Blake3 ASICs", "direct pool live :3345"),
    ("Nervos-class", "eaglesong", "Eaglesong ASICs", "direct pool live :3346"),
    ("Sia-class", "blake2b", "Blake2b ASICs", "direct pool live :3343"),
    ("Verge", "blake2s", "Blake2s-capable miners", "parent node syncing on this server · direct pool live :3344"),
];

pub fn serve(cfg: BizConfig) -> Result<Arc<Mutex<Registry>>> {
    let _ = EXTRAS.set((cfg.chain_file.clone(), cfg.mps_files.clone(), cfg.chain_api.clone()));
    let _ = SITE_DOMAIN.set(if cfg.domain.is_empty() {
        "blockle.biz".into()
    } else {
        cfg.domain.clone()
    });
    let registry = Arc::new(Mutex::new(Registry::load(
        cfg.data_path,
        cfg.github,
    )));
    let listener = TcpListener::bind(&cfg.listen)
        .map_err(|e| anyhow!("blockle.biz cannot listen on {}: {e}", cfg.listen))?;
    println!("[biz] {} serving on http://{}/", site_domain(), cfg.listen);

    // Monitoring worker: offline detection + active stratum probes +
    // history snapshots.
    {
        let registry = registry.clone();
        let interval = cfg.monitor_interval_secs.max(1);
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(interval));
            let targets: Vec<(String, String)> = {
                let reg = registry.lock().unwrap();
                reg.pools.values().map(|p| (p.id.clone(), p.stratum.clone())).collect()
            };
            let mut results = Vec::new();
            for (id, stratum) in targets {
                let reachable = stratum
                    .parse::<std::net::SocketAddr>()
                    .ok()
                    .map(|addr| {
                        TcpStream::connect_timeout(&addr, Duration::from_secs(3)).is_ok()
                    })
                    .unwrap_or(false);
                results.push((id, reachable));
            }
            let mut reg = registry.lock().unwrap();
            let now = now_unix();
            for (id, reachable) in results {
                if let Some(p) = reg.pools.get_mut(&id) {
                    p.stratum_reachable = reachable;
                    p.last_probe = now;
                }
            }
            // history snapshots (per online pool)
            let snaps: Vec<(String, Snapshot)> = reg
                .pools
                .values()
                .filter(|p| p.online())
                .map(|p| {
                    (
                        p.id.clone(),
                        Snapshot {
                            at: now,
                            pool_hashrate: p.stats.pool_hashrate,
                            miners: p.stats.miners,
                            network_hashrate: p.stats.network_hashrate,
                            network_difficulty: p.stats.network_difficulty,
                        },
                    )
                })
                .collect();
            for (id, snap) in snaps {
                let h = reg.history.entry(id).or_default();
                h.push_back(snap);
                while h.len() > HISTORY_CAP {
                    h.pop_front();
                }
            }
            reg.last_monitor_cycle = now;
            reg.persist();
            drop(reg);
        });
    }

    {
        let registry = registry.clone();
        /*
         * LIVE CONNECTION COUNT, AND WHY THIS SERVER NEEDS ONE.
         *
         * This accept loop spawns a thread per connection with no bound, and
         * the handler had no deadline on the client socket. So a client that
         * opened a TCP connection and sent nothing held a thread forever.
         *
         * blockle.org went down twice in one night on this. Found by counting
         * threads on the wedged process: 1019, with ZERO panics in three hours.
         * It was listening the whole time — the socket was open and the service
         * reported active — but every thread was parked in read_request waiting
         * on a client that would never speak, so nothing could be served. nginx
         * showed 504 while threads were merely exhausted and 502 once the
         * process could no longer spawn one at all.
         *
         * That is a slowloris, and on a public port it does not need an
         * attacker: port scanners, half-open connections and dropped mobile
         * links all produce it. The earlier fix in http.rs bounded OUTBOUND
         * connects, which was a real bug but not this one.
         *
         * Two bounds, because either alone is insufficient: a deadline frees a
         * stuck thread, and a cap means a flood of fast-but-numerous
         * connections cannot exhaust the process before the deadlines fire.
         * Over the cap we drop the connection immediately rather than queue it —
         * refusing a connection is a bad minute, exhausting the threads is a
         * dead site until someone restarts it by hand.
         */
        /// A browser sends its request bytes immediately. Ten seconds is
        /// generous for a real client on a bad link and still frees a thread
        /// held by one that never intends to send anything.
        ///
        /// THIS DEADLINE IS THE WHOLE FIX. I also added a 256 live-connection
        /// cap in the same change and it took the site down a third time: biz
        /// stayed listening and closed every connection instantly, so curl
        /// reported an empty reply in under 2ms. The counter sat at its ceiling
        /// while only ~25 threads were alive, i.e. it was leaking somewhere the
        /// Drop guard did not cover.
        ///
        /// Removed rather than debugged under an outage, because the cap was
        /// never the part that fixed anything: a deadline alone guarantees every
        /// thread is released within ten seconds, which is what makes
        /// exhaustion impossible. The cap only bounded the transient peak, and
        /// a bound that can wedge shut is worse than no bound.
        const CLIENT_IO_TIMEOUT: Duration = Duration::from_secs(10);
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let registry = registry.clone();
                thread::spawn(move || {
                    let mut stream = stream;
                    // THE DEADLINE THAT WAS MISSING. Without it read_request
                    // blocks forever on a silent client.
                    let _ = stream.set_read_timeout(Some(CLIENT_IO_TIMEOUT));
                    let _ = stream.set_write_timeout(Some(CLIENT_IO_TIMEOUT));
                    let peer_ip = stream.peer_addr().ok().map(|a| a.ip());
                    let Ok(req) = http::read_request(&mut stream) else { return };
                    let (status, ctype, body) = route(&registry, &req, peer_ip);
                    http::respond(&mut stream, status, ctype, &body);
                });
            }
        });
    }
    Ok(registry)
}

// ================================================================================================
// routing
// ================================================================================================

fn route(
    registry: &Arc<Mutex<Registry>>,
    req: &http::Request,
    peer_ip: Option<std::net::IpAddr>,
) -> (&'static str, &'static str, Vec<u8>) {
    let (path, query) = match req.path.split_once('?') {
        Some((p, q)) => (p, q),
        None => (req.path.as_str(), ""),
    };
    let jerr = |code: &'static str, msg: &str| {
        (code, "application/json", json!({"error": msg}).to_string().into_bytes())
    };

    if req.method == "POST" {
        let body: Value = match serde_json::from_slice(&req.body) {
            Ok(v) => v,
            Err(_) => return jerr("400 Bad Request", "invalid JSON"),
        };
        return match path {
            "/api/register" => api_register(registry, &body),
            "/api/heartbeat" => api_heartbeat(registry, &body),
            // Anonymized, bucketed in-wallet agent telemetry. Defensively
            // rejects any payload carrying obvious secrets/PII, keeps only the
            // whitelisted bucketed fields, rate-limits per source IP, and
            // appends to an append-only JSONL store. Never stores raw
            // addresses, keys, or IPs. See [`api_agent_telemetry`].
            "/api/agent-telemetry" => api_agent_telemetry(&req.body, &body, peer_ip),
            "/api/submit" => {
                // Light wallets POST { raw: "<bincode-hex tx>" }; relay it to
                // the node, which fully validates before mempool + gossip.
                let raw_hex = body.get("raw").and_then(|v| v.as_str()).unwrap_or("");
                if raw_hex.is_empty() {
                    return jerr("400 Bad Request", "missing raw transaction");
                }
                let rpc = json!({"jsonrpc":"1.0","id":"ext","method":"submitrawtransaction","params":[raw_hex]});
                match chain_api_post(rpc.to_string().as_bytes()) {
                    Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                    None => jerr("503 Service Unavailable", "chain api not reachable"),
                }
            }
            // Register a DEX token's logo (IPFS URI) + creation time, so /dex
            // can display it. Keyed by contract id; first registration wins the
            // created timestamp.
            "/api/dex/register" => {
                let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("");
                let mut logo = body.get("logo").and_then(|v| v.as_str()).unwrap_or("").to_string();
                if token.len() != 64 || !token.chars().all(|c| c.is_ascii_hexdigit()) {
                    return jerr("400 Bad Request", "token must be a 64-hex contract id");
                }
                // Optional INLINE logo upload: "logoData" as a data: URL (png/jpeg,
                // <= 400 KB base64). Saved under /assets/tokens/<id>.<ext> and the
                // stored logo becomes that URL.
                if let Some(data) = body.get("logoData").and_then(|v| v.as_str()) {
                    if let Some(idx) = data.find("base64,") {
                        let b64 = &data[idx + 7..];
                        if b64.len() <= 400_000 {
                            if let Some(bytes) = base64_decode(b64) {
                                // magic-byte sniff: PNG or JPEG only
                                let ext = if bytes.starts_with(&[0x89, b'P', b'N', b'G']) { Some("png") }
                                    else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) { Some("jpg") }
                                    else { None };
                                if let Some(ext) = ext {
                                    let dir = "/opt/blockle/web/assets/tokens";
                                    let _ = fs::create_dir_all(dir);
                                    let fp = format!("{dir}/{token}.{ext}");
                                    if fs::write(&fp, &bytes).is_ok() {
                                        logo = format!("https://blockle.org/assets/tokens/{token}.{ext}");
                                    }
                                }
                            }
                        }
                    }
                }
                // Optional description (<= 500 chars) + https links (<= 8, each <= 200 chars).
                let description: String = body.get("description").and_then(|v| v.as_str())
                    .unwrap_or("").chars().take(500).collect();
                let links: Vec<String> = body.get("links").and_then(|v| v.as_array())
                    .map(|a| a.iter()
                        .filter_map(|l| l.as_str())
                        .filter(|l| l.starts_with("https://") && l.len() <= 200)
                        .take(8)
                        .map(|l| l.to_string())
                        .collect())
                    .unwrap_or_default();
                let path = "/var/lib/blockle-biz/dex-tokens.json";
                let mut map: Value = fs::read_to_string(path)
                    .ok()
                    .and_then(|s| serde_json::from_str(&s).ok())
                    .unwrap_or_else(|| json!({}));
                let created = map
                    .get(token)
                    .and_then(|e| e.get("created").and_then(|c| c.as_u64()))
                    .unwrap_or_else(now_unix);
                // Keep an existing logo if this update carries none.
                if logo.is_empty() {
                    if let Some(prev) = map.get(token).and_then(|e| e.get("logo")).and_then(|l| l.as_str()) {
                        logo = prev.to_string();
                    }
                }
                map[token] = json!({ "logo": logo, "created": created, "description": description, "links": links });
                let _ = fs::write(path, map.to_string());
                ("200 OK", "application/json", json!({"ok": true}).to_string().into_bytes())
            }
            // Forward a sell settlement to the local settlement service, which
            // verifies the inbound BLOCK on-chain and sends USDC from the
            // reserve. The service holds the key; biz never sees it.
            "/api/buy/settle" => {
                match http::post(
                    "http://127.0.0.1:8790/settle",
                    "application/json",
                    &req.body,
                    Duration::from_secs(90),
                ) {
                    Ok(raw) => ("200 OK", "application/json", raw),
                    Err(_) => jerr("503 Service Unavailable", "settlement service not reachable"),
                }
            }
            // Sign a MoonPay buy-widget URL (production). Body: {"url": "<widget url>"}.
            "/api/moonpay/sign" => {
                let url = body.get("url").and_then(|v| v.as_str()).unwrap_or("");
                moonpay_sign(url)
            }
            // ---- TESTNET mirrors (valueless test BLOCK; target the testnet node) ----
            "/api/testnet/submit" => {
                let raw_hex = body.get("raw").and_then(|v| v.as_str()).unwrap_or("");
                if raw_hex.is_empty() { return jerr("400 Bad Request", "missing raw transaction"); }
                let rpc = json!({"jsonrpc":"1.0","id":"ext","method":"submitrawtransaction","params":[raw_hex]});
                match chain_api_post_t(rpc.to_string().as_bytes()) {
                    Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                    None => jerr("503 Service Unavailable", "testnet chain api not reachable"),
                }
            }
            "/api/testnet/dex/register" => {
                let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("");
                let logo = body.get("logo").and_then(|v| v.as_str()).unwrap_or("");
                if token.len() != 64 || !token.chars().all(|c| c.is_ascii_hexdigit()) {
                    return jerr("400 Bad Request", "token must be a 64-hex contract id");
                }
                let path = "/var/lib/blockle-biz/dex-tokens-testnet.json";
                let mut map: Value = fs::read_to_string(path).ok()
                    .and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_else(|| json!({}));
                let created = map.get(token).and_then(|e| e.get("created").and_then(|c| c.as_u64())).unwrap_or_else(now_unix);
                map[token] = json!({ "logo": logo, "created": created });
                let _ = fs::write(path, map.to_string());
                ("200 OK", "application/json", json!({"ok": true}).to_string().into_bytes())
            }
            // ---- Merchant portal (/business): sign-up is public; the two admin
            // endpoints are gated by the per-merchant admin token (constant-time
            // compare). See the "Merchant portal" section near the bottom of this
            // file for the full invariants. All three take the parsed JSON body.
            "/api/business/signup" => api_business_signup(&body),
            "/api/business/admin/load" => api_business_admin_load(&body),
            "/api/business/admin/save" => api_business_admin_save(&body),
            // Token-gated embed-verification scan: proves the merchant controls
            // the declared site before the store can appear in the directory.
            "/api/business/admin/verify-embed" => api_business_verify_embed(&body),
            // ---- Order flow (additive) ----
            // Place an order (public): server resolves the crypto amount from the
            // store's stored USD prices; records the order + pay instruction.
            "/api/market/order" => api_market_order_place(&body, peer_ip),
            // Merchant's order queue — token in the POST BODY (never a query
            // string, so it is not written to access logs).
            "/api/business/orders" => api_business_orders(&body),
            // Merchant advances an order's status (per-merchant admin token).
            p if p.starts_with("/api/business/order/") && p.ends_with("/status") => {
                let id = &p["/api/business/order/".len()..p.len() - "/status".len()];
                api_business_order_status(id, &body)
            }
            // Assigned driver posts live location (per-order driver token).
            p if p.starts_with("/api/business/order/") && p.ends_with("/driver-location") => {
                let id = &p["/api/business/order/".len()..p.len() - "/driver-location".len()];
                api_business_order_driver_location(id, &body)
            }
            _ => jerr("404 Not Found", "unknown endpoint"),
        };
    }

    let reg = registry.lock().unwrap();
    match path {
        "/api/health" => (
            "200 OK",
            "application/json",
            json!({
                "status": "ok",
                "uptime_secs": now_unix() - reg.started,
                "pools": reg.pools.len(),
                "last_monitor_cycle": reg.last_monitor_cycle,
            })
            .to_string()
            .into_bytes(),
        ),
        "/api/stats" => ("200 OK", "application/json", network_stats(&reg).to_string().into_bytes()),
        // Operator-only aggregate over the telemetry store, gated by a config
        // token (?token= must match BLOCKLE_TELEMETRY_TOKEN / the token file).
        "/api/agent-telemetry/summary" => agent_telemetry_summary(query),
        "/api/pools" => {
            let pools: Vec<Value> = reg.pools.values().map(pool_json).collect();
            ("200 OK", "application/json", json!({"pools": pools}).to_string().into_bytes())
        }
        "/api/chains" => ("200 OK", "application/json", chains_json(&reg).to_string().into_bytes()),
        p if p.starts_with("/api/explorer/") => {
            let sub = &p["/api/explorer".len()..];
            match chain_api(&format!("/explorer{sub}")) {
                Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                None => jerr("503 Service Unavailable", "chain api not configured"),
            }
        }
        // ---- TESTNET read mirrors ----
        p if p.starts_with("/api/testnet/explorer/") => {
            let sub = &p["/api/testnet/explorer".len()..];
            match chain_api_t(&format!("/explorer{sub}")) {
                Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                None => jerr("503 Service Unavailable", "testnet chain api not reachable"),
            }
        }
        p if p.starts_with("/api/testnet/token/") => {
            let id = &p["/api/testnet/token/".len()..];
            let holder = query.split('&').find_map(|kv| kv.strip_prefix("holder=")).unwrap_or("");
            let rpc = json!({"jsonrpc":"1.0","id":"tok","method":"tokeninfo","params":[{ "contract": id, "holder": holder }]});
            match chain_api_post_t(rpc.to_string().as_bytes()) {
                Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                None => ("503 Service Unavailable", "application/json", json!({"error":"testnet chain api not reachable"}).to_string().into_bytes()),
            }
        }
        "/api/testnet/dex/pools" => {
            let rpc = json!({"jsonrpc":"1.0","id":"dex","method":"listpools","params":[]});
            match chain_api_post_t(rpc.to_string().as_bytes()) {
                Some(v) => ("200 OK", "application/json", v.get("result").cloned().unwrap_or(v).to_string().into_bytes()),
                None => ("503 Service Unavailable", "application/json", json!({"error":"testnet chain api not reachable"}).to_string().into_bytes()),
            }
        }
        "/api/testnet/dex/tokens" => {
            let body = fs::read_to_string("/var/lib/blockle-biz/dex-tokens-testnet.json").unwrap_or_else(|_| "{}".to_string());
            ("200 OK", "application/json", body.into_bytes())
        }
        "/api/testnet/info" => ("200 OK", "application/json",
            json!({"network":"blockle-testnet","chainApi":"/api/testnet/explorer","faucet":"/faucet","note":"valueless test BLOCK"}).to_string().into_bytes()),
        p if p.starts_with("/api/token/") => {
            // Read a BLOCK-20 token by contract id (hex). Optional ?holder=<hex>
            // returns that address's balance too. Proxies the node's read-only
            // `tokeninfo` view call.
            let id = &p["/api/token/".len()..];
            let holder = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("holder="))
                .unwrap_or("");
            let rpc = json!({
                "jsonrpc": "1.0", "id": "tok", "method": "tokeninfo",
                "params": [{ "contract": id, "holder": holder }],
            });
            match chain_api_post(rpc.to_string().as_bytes()) {
                Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
                None => ("503 Service Unavailable", "application/json",
                    json!({"error":"chain api not reachable"}).to_string().into_bytes()),
            }
        }
        "/api/dex/pools" => {
            let rpc = json!({"jsonrpc":"1.0","id":"dex","method":"listpools","params":[]});
            match chain_api_post(rpc.to_string().as_bytes()) {
                Some(v) => ("200 OK", "application/json",
                    v.get("result").cloned().unwrap_or(v).to_string().into_bytes()),
                None => ("503 Service Unavailable", "application/json",
                    json!({"error":"chain api not reachable"}).to_string().into_bytes()),
            }
        }
        "/api/dex/tokens" => {
            let body = fs::read_to_string("/var/lib/blockle-biz/dex-tokens.json")
                .unwrap_or_else(|_| "{}".to_string());
            ("200 OK", "application/json", body.into_bytes())
        }
        p if p.starts_with("/api/dex/pool/") => {
            let id = &p["/api/dex/pool/".len()..];
            let rpc = json!({"jsonrpc":"1.0","id":"pool","method":"poolinfo","params":[{"token":id}]});
            match chain_api_post(rpc.to_string().as_bytes()) {
                Some(v) => ("200 OK", "application/json",
                    v.get("result").cloned().unwrap_or(v).to_string().into_bytes()),
                None => ("503 Service Unavailable", "application/json",
                    json!({"error":"chain api not reachable"}).to_string().into_bytes()),
            }
        }
        "/api/dex/history" => {
            // Per-pool price snapshots recorded by the buy-snapshot timer.
            // ?token=<hex> filters to one token's series.
            let token = query.split('&').find_map(|kv| kv.strip_prefix("token=")).unwrap_or("");
            let all: Value = fs::read_to_string("/var/lib/blockle-biz/dex-history.json")
                .ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_else(|| json!({}));
            let series = all.get(token).cloned().unwrap_or_else(|| json!([]));
            ("200 OK", "application/json", series.to_string().into_bytes())
        }
        "/dex" => serve_web_file("dex.html", "text/html; charset=utf-8"),
        "/dex.js" => serve_web_file("dex.js", "application/javascript; charset=utf-8"),
        // BLOCK <-> wBLOCK bridge (custodial, trusted-operator). The /bridge
        // app is a static page that reads /api/bridge/* client-side; the
        // explorer pages below are SEO shells that do the same.
        "/bridge" => serve_web_file("bridge.html", "text/html; charset=utf-8"),
        "/bridge.js" => serve_web_file("bridge.js", "application/javascript; charset=utf-8"),
        // wBLOCK SPL token metadata (Metaplex off-chain JSON): full BLOCK ecosystem
        // info + the BLOCK logo. Referenced by services/bridge/solana/mint.js.
        "/wblock-token.json" => serve_web_file("wblock-token.json", "application/json"),
        // The in-game WORLD token icon (used by the launchpad preset, the DEX
        // logo registration, and the WORLD token metadata).
        "/world-token.svg" => serve_web_file("world-token.svg", "image/svg+xml; charset=utf-8"),
        "/usdb-token.svg" => serve_web_file("usdb-token.svg", "image/svg+xml; charset=utf-8"),
        "/bridge/transactions" => ("200 OK", "text/html; charset=utf-8", page_bridge_transactions().into_bytes()),
        p if p.starts_with("/bridge/transactions/") => {
            let id = &p["/bridge/transactions/".len()..];
            ("200 OK", "text/html; charset=utf-8", page_bridge_tx(id).into_bytes())
        }
        "/bridge/reserves" => ("200 OK", "text/html; charset=utf-8", page_bridge_reserves().into_bytes()),
        "/faucet" => serve_web_file("faucet.html", "text/html; charset=utf-8"),
        // Buy/redeem USDB (Blockle USD stablecoin) via the live PayPal rail.
        "/usdb" => ("200 OK", "text/html; charset=utf-8", page_sunset(
            "USDB is paused",
            "/usdb",
            "USDB has been bookshelved until AlienBeing LLC has obtained the required state money transmitter licensing and FinCEN MSB registration. It is not currently available to buy, mint, or redeem.",
        ).into_bytes()),
        "/launch" => ("200 OK", "text/html; charset=utf-8", page_sunset(
            "The launchpad has been discontinued",
            "/launch",
            "The Blockle token launchpad has been shut down and is no longer available. Tokens can no longer be launched or listed through Blockle.",
        ).into_bytes()),
        "/market" => serve_web_file("market.html", "text/html; charset=utf-8"),
        // Contact/support form (posts to the accounts service → alex@blockle.org)
        // + the iOS App Store marketing page. Static pages in /opt/blockle/web.
        "/contact" => serve_web_file("contact.html", "text/html; charset=utf-8"),
        // "List your coin — free" form (posts to the accounts service →
        // alex@blockle.org). Linked from the wallet page.
        "/list-coin" => serve_web_file("list-coin.html", "text/html; charset=utf-8"),
        "/ios" => serve_web_file("ios.html", "text/html; charset=utf-8"),
        // Static assets under web/assets (logo renders etc). Traversal-guarded;
        // nginx also serves this prefix directly, this covers direct :8900 use.
        p if p.starts_with("/assets/") && !p.contains("..") => {
            let ct = if p.ends_with(".png") { "image/png" }
                else if p.ends_with(".svg") { "image/svg+xml" }
                else if p.ends_with(".jpg") || p.ends_with(".jpeg") { "image/jpeg" }
                else if p.ends_with(".webp") { "image/webp" }
                else { "application/octet-stream" };
            serve_web_file(p.trim_start_matches('/'), ct)
        }
        "/intelligence" => serve_web_file("intelligence.html", "text/html; charset=utf-8"),
        "/launch.js" => serve_web_file("launch.js", "application/javascript; charset=utf-8"),
        "/token.js" => serve_web_file("token.js", "application/javascript; charset=utf-8"),
        "/robots.txt" => serve_web_file("robots.txt", "text/plain; charset=utf-8"),
        "/sitemap.xml" => serve_web_file("sitemap.xml", "application/xml; charset=utf-8"),
        "/site.webmanifest" => serve_web_file("site.webmanifest", "application/manifest+json"),
        p if p.starts_with("/token/") => serve_web_file("token.html", "text/html; charset=utf-8"),
        "/api/chain" => match chain_snapshot() {
            Some(v) => ("200 OK", "application/json", v.to_string().into_bytes()),
            None => jerr("503 Service Unavailable", "chain snapshot not configured"),
        },
        // Index of every feed, so an aggregator can discover the pools
        // without being told each name by hand.
        "/api/mps" | "/api/mps/" => {
            let names = pool_feed_names();
            let list: Vec<Value> = names
                .iter()
                .map(|n| {
                    json!({
                        "name": n,
                        "url": format!("https://{}/api/mps/{}", site_domain(), n),
                    })
                })
                .collect();
            let body = json!({"pools": list, "count": list.len()});
            ("200 OK", "application/json", body.to_string().into_bytes())
        }
        p if p.starts_with("/api/mps/") => {
            let name = &p["/api/mps/".len()..];
            match pool_stats(name) {
                Some(v) => ("200 OK", "application/json", mps_public(v).to_string().into_bytes()),
                None => jerr("404 Not Found", "no such pool stats feed"),
            }
        }
        p if p.starts_with("/api/pools/") => {
            let id = &p["/api/pools/".len()..];
            match reg.pools.get(id) {
                Some(pool) => {
                    let mut v = pool_json(pool);
                    v["history"] = json!(reg.history.get(id).cloned().unwrap_or_default());
                    ("200 OK", "application/json", v.to_string().into_bytes())
                }
                None => jerr("404 Not Found", "no such pool"),
            }
        }
        p if p.starts_with("/api/chains/") => {
            let name = &p["/api/chains/".len()..];
            let chains = chains_json(&reg);
            let found = chains["chains"]
                .as_array()
                .and_then(|a| a.iter().find(|c| c["chain"] == *name).cloned());
            match found {
                Some(c) => ("200 OK", "application/json", c.to_string().into_bytes()),
                None => jerr("404 Not Found", "no such chain"),
            }
        }
        "/" => ("200 OK", "text/html; charset=utf-8", page_home().into_bytes()),
        "/network" => ("200 OK", "text/html; charset=utf-8", page_network(&reg).into_bytes()),
        "/stats" => ("200 OK", "text/html; charset=utf-8", page_stats().into_bytes()),
        "/copilot" | "/alien" => ("200 OK", "text/html; charset=utf-8", page_copilot().into_bytes()),
        "/markets" => ("200 OK", "text/html; charset=utf-8", page_markets().into_bytes()),
        // ---- Merchant portal (/business) ----
        "/business" => ("200 OK", "text/html; charset=utf-8", page_business().into_bytes()),
        "/business/terms" => ("200 OK", "text/html; charset=utf-8", page_merchant_terms().into_bytes()),
        "/business/directory" | "/marketplace" => {
            ("200 OK", "text/html; charset=utf-8", page_business_directory().into_bytes())
        }
        "/business/admin" => ("200 OK", "text/html; charset=utf-8", page_business_admin().into_bytes()),
        p if p.starts_with("/business/store/") => {
            let slug = url_decode(&p["/business/store/".len()..]);
            page_business_store(&slug)
        }
        p if p.starts_with("/api/business/quote/") => {
            let slug = url_decode(&p["/api/business/quote/".len()..]);
            api_business_quote(&slug)
        }
        // Public marketplace directory (no auth, read-only).
        "/api/market/categories" => api_market_categories(),
        "/api/market/stores" => api_market_stores(query),
        // Customer's live order tracker (public-safe; a valid customer token in
        // ?token= unlocks the private dropoff + line items).
        p if p.starts_with("/api/market/order/") => {
            let id = &p["/api/market/order/".len()..];
            api_market_order_get(id, query)
        }
        // NOTE: the merchant order queue moved to POST /api/business/orders
        // (token in the body, not the query string) — see the POST block above.
        "/tokenomics" =>("200 OK", "text/html; charset=utf-8", page_tokenomics().into_bytes()),
        "/roadmap" => ("200 OK", "text/html; charset=utf-8", page_roadmap().into_bytes()),
        "/post-quantum" => ("200 OK", "text/html; charset=utf-8", page_post_quantum().into_bytes()),
        "/security" => ("200 OK", "text/html; charset=utf-8", page_security().into_bytes()),
        "/traders" => ("200 OK", "text/html; charset=utf-8", page_traders().into_bytes()),
        "/logo.png" => ("200 OK", "image/png", LOGO_PNG.to_vec()),
        "/logo-mark.png" => ("200 OK", "image/png", LOGO_MARK_PNG.to_vec()),
        "/favicon.png" | "/favicon.ico" => ("200 OK", "image/png", FAVICON_PNG.to_vec()),
        "/world-overworld.jpg" => ("200 OK", "image/jpeg", WORLD_SHOT1.to_vec()),
        "/world-quest.jpg" => ("200 OK", "image/jpeg", WORLD_SHOT2.to_vec()),
        "/pools" => ("200 OK", "text/html; charset=utf-8", page_pools(&reg, query).into_bytes()),
        p if p.starts_with("/pool/") => {
            let id = &p["/pool/".len()..];
            match reg.pools.get(id) {
                Some(pool) => (
                    "200 OK",
                    "text/html; charset=utf-8",
                    page_pool(&reg, pool).into_bytes(),
                ),
                None => ("404 Not Found", "text/html; charset=utf-8", page_shell("Not found", "<p>No such pool.</p>".into()).into_bytes()),
            }
        }
        p if p.starts_with("/chain/") => {
            let name = &p["/chain/".len()..];
            ("200 OK", "text/html; charset=utf-8", page_chain(&reg, name).into_bytes())
        }
        "/algorithms" => ("200 OK", "text/html; charset=utf-8", page_algorithms(&reg).into_bytes()),
        "/explorer" => ("200 OK", "text/html; charset=utf-8", page_explorer(&reg).into_bytes()),
        "/explorer/peers" => ("200 OK", "text/html; charset=utf-8", page_peers().into_bytes()),
        "/explorer/richlist" => ("200 OK", "text/html; charset=utf-8", page_richlist().into_bytes()),
        "/explorer/tokens" | "/tokens" => ("200 OK", "text/html; charset=utf-8", page_tokens().into_bytes()),
        p if p.starts_with("/explorer/block/") => {
            let id = &p["/explorer/block/".len()..];
            match chain_api(&format!("/explorer/block/{id}")) {
                Some(b) if b.get("error").is_none() => ("200 OK", "text/html; charset=utf-8", page_block(&b).into_bytes()),
                _ => ("404 Not Found", "text/html; charset=utf-8", page_notfound("block", id).into_bytes()),
            }
        }
        p if p.starts_with("/explorer/tx/") => {
            let id = &p["/explorer/tx/".len()..];
            match chain_api(&format!("/explorer/tx/{id}")) {
                Some(t) if t.get("error").is_none() => ("200 OK", "text/html; charset=utf-8", page_tx(&t).into_bytes()),
                _ => ("404 Not Found", "text/html; charset=utf-8", page_notfound("transaction", id).into_bytes()),
            }
        }
        // Short tx URL the wallets link to from their View-on-explorer buttons.
        p if p.starts_with("/tx/") => {
            let id = &p["/tx/".len()..];
            match chain_api(&format!("/explorer/tx/{id}")) {
                Some(t) if t.get("error").is_none() => ("200 OK", "text/html; charset=utf-8", page_tx(&t).into_bytes()),
                _ => ("404 Not Found", "text/html; charset=utf-8", page_notfound("transaction", id).into_bytes()),
            }
        }
        p if p.starts_with("/explorer/token/") => {
            let id = &p["/explorer/token/".len()..];
            match token_info(id) {
                Some(info) => ("200 OK", "text/html; charset=utf-8", page_token(id, &info).into_bytes()),
                None => ("404 Not Found", "text/html; charset=utf-8", page_notfound("token", id).into_bytes()),
            }
        }
        p if p.starts_with("/explorer/address/") => {
            let id = &p["/explorer/address/".len()..];
            match chain_api(&format!("/explorer/address/{id}")) {
                Some(a) if a.get("error").is_none() => ("200 OK", "text/html; charset=utf-8", page_address(&a).into_bytes()),
                // A 64-hex id that isn't an address may be a BLOCK-20 token
                // contract — resolve it to the token page instead of 404ing.
                _ => match token_info(id) {
                    Some(info) => ("200 OK", "text/html; charset=utf-8", page_token(id, &info).into_bytes()),
                    None => ("404 Not Found", "text/html; charset=utf-8", page_notfound("address", id).into_bytes()),
                },
            }
        }
        "/explorer/search" => {
            let q = query_get(query, "q").unwrap_or("").trim();
            match chain_api(&format!("/explorer/search/{q}")) {
                Some(r) if r.get("error").is_none() => {
                    let kind = r["type"].as_str().unwrap_or("");
                    let id = r["id"].as_str().unwrap_or("");
                    let loc = match kind {
                        "block" => format!("/explorer/block/{id}"),
                        "tx" => format!("/explorer/tx/{id}"),
                        "address" => format!("/explorer/address/{id}"),
                        "token" => format!("/explorer/token/{id}"),
                        _ => "/explorer".into(),
                    };
                    ("302 Found", "text/html; charset=utf-8",
                     format!("<meta http-equiv=\"refresh\" content=\"0;url={loc}\">").into_bytes())
                }
                // Node search didn't resolve it — a 64-hex BLOCK-20 contract id
                // won't match a block/tx/address, so try the token view.
                _ => match token_info(q) {
                    Some(_) => ("302 Found", "text/html; charset=utf-8",
                        format!("<meta http-equiv=\"refresh\" content=\"0;url=/explorer/token/{q}\">").into_bytes()),
                    None => ("404 Not Found", "text/html; charset=utf-8", page_notfound("result for", q).into_bytes()),
                },
            }
        }
        "/mine" => ("200 OK", "text/html; charset=utf-8", page_mine(&reg).into_bytes()),
        "/mine/kaspa" => ("200 OK", "text/html; charset=utf-8", page_mine_kaspa().into_bytes()),
        p if p.starts_with("/mine/") => {
            let name = &p["/mine/".len()..];
            match pool_stats(name) {
                Some(st) => ("200 OK", "text/html; charset=utf-8", page_pool_detail(name, &st).into_bytes()),
                None => ("404 Not Found", "text/html; charset=utf-8", page_notfound("pool", name).into_bytes()),
            }
        }
        // The non-custodial web wallet SPA (web/wallet/). `/wallet` serves the shell;
        // `/wallet/<asset>` serves static files (MIME by extension); unknown sub-paths
        // fall back to the shell for the client router. See docs/WEB-WALLET.md.
        p if p == "/wallet" || p.starts_with("/wallet/") => serve_wallet(p),
        // The former `/wallet` download page now lives at `/download`.
        "/download" => ("200 OK", "text/html; charset=utf-8", page_wallet().into_bytes()),
        // (`/copilot` is served by page_copilot() above — the existing upsell page.)
        "/studio" => ("200 OK", "text/html; charset=utf-8", page_studio().into_bytes()),
        "/studio.js" => serve_web_file("studio.js", "application/javascript; charset=utf-8"),
        "/trade-demo.js" => serve_web_file("trade-demo.js", "application/javascript; charset=utf-8"),
        "/backtest-demo.js" => serve_web_file("backtest-demo.js", "application/javascript; charset=utf-8"),
        "/traders.js" => serve_web_file("traders.js", "application/javascript; charset=utf-8"),
        // Agent-facing docs: SDK + MCP install, the buy→launch→pool→trade→sell
        // loop, base-unit + fee conventions, and the mainnet legal-review notice.
        "/agents" => serve_web_file("agents.html", "text/html; charset=utf-8"),
        "/blockle_wasm.js" => serve_web_file("blockle_wasm.js", "application/javascript; charset=utf-8"),
        "/blockle.wasm" => serve_web_file("blockle_wasm_bg.wasm", "application/wasm"),
        // Old Transak-backed Buy/Sell page retired (the fiat widget never came
        // online). Being replaced by a non-custodial exchange at
        // exchange.blockle.org — BLOCK/ETH/SOL/USDC/USDT, wallet-to-wallet.
        // "Buy" now goes to the USDB on-ramp (buy a USD stablecoin with PayPal).
        "/buy" => ("200 OK", "text/html; charset=utf-8", page_sunset(
            "USDB is paused",
            "/buy",
            "USDB has been bookshelved until AlienBeing LLC has obtained the required state money transmitter licensing and FinCEN MSB registration. It is not currently available to buy, mint, or redeem.",
        ).into_bytes()),
        "/api/buy/config" => ("200 OK", "application/json", buy_config().into_bytes()),
        "/api/buy/history" => ("200 OK", "application/json", buy_history().into_bytes()),
        // Sign a MoonPay buy-widget URL for production. The `url` query param is
        // the URL-encoded widget URL; we HMAC-SHA256 its query string with the
        // server-side secret and append &signature=. With no secret configured
        // (e.g. sandbox + pk_test key), the URL is returned unchanged with
        // "signed": false — sandbox widgets work without a signature.
        "/api/moonpay/sign" => {
            let url = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("url="))
                .map(url_decode)
                .unwrap_or_default();
            moonpay_sign(&url)
        }
        "/guide" => ("200 OK", "text/html; charset=utf-8", page_guide().into_bytes()),
        "/status" => ("200 OK", "text/html; charset=utf-8", page_status(&reg).into_bytes()),
        "/api" => ("200 OK", "text/html; charset=utf-8", page_api().into_bytes()),
        "/developers" => ("200 OK", "text/html; charset=utf-8", page_developers(&reg).into_bytes()),
        "/open-source" => ("200 OK", "text/html; charset=utf-8", page_open_source(&reg).into_bytes()),
        "/privacy" => ("200 OK", "text/html; charset=utf-8", page_privacy().into_bytes()),
        "/terms" => ("200 OK", "text/html; charset=utf-8", page_terms().into_bytes()),
        "/v1" => ("200 OK", "text/html; charset=utf-8", page_v1().into_bytes()),
        // Blockle Games hub + developer bounty / rev-share portal.
        "/games" | "/arcade" => ("200 OK", "text/html; charset=utf-8", page_games_hub().into_bytes()),
        "/games/submit" | "/games/build" => ("200 OK", "text/html; charset=utf-8", page_games_submit().into_bytes()),
        // Per-chain wallet SEO landing pages: /<slug>-wallet (e.g. /ethereum-wallet).
        "/wallets" | "/crypto-wallet" => ("200 OK", "text/html; charset=utf-8", page_wallets_hub().into_bytes()),
        p if p.ends_with("-wallet")
            && WALLET_CHAINS.iter().any(|(s, ..)| *s == &p[1..p.len() - 7]) =>
        {
            let slug = &p[1..p.len() - 7];
            let (s, name, sym, kind, note) =
                WALLET_CHAINS.iter().find(|(s, ..)| *s == slug).unwrap();
            ("200 OK", "text/html; charset=utf-8", page_chain_wallet(s, name, sym, kind, note).into_bytes())
        }
        _ => ("404 Not Found", "text/html; charset=utf-8", page_shell("Not found", "<p>404.</p>".into()).into_bytes()),
    }
}

// ================================================================================================
// API handlers
// ================================================================================================

fn api_register(registry: &Arc<Mutex<Registry>>, body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let jerr = |msg: &str| {
        ("400 Bad Request", "application/json", json!({"error": msg}).to_string().into_bytes())
    };
    let get = |k: &str| body.get(k).and_then(|v| v.as_str()).map(clean);
    let Some(name) = get("name").filter(|s| !s.is_empty()) else {
        return jerr("name is required");
    };
    let Some(chain) = get("chain").filter(|s| !s.is_empty()) else {
        return jerr("chain is required");
    };
    let Some(stratum) = get("stratum").filter(|s| !s.is_empty()) else {
        return jerr("stratum is required");
    };
    if !valid_registration_stratum(&stratum) {
        return jerr("stratum must be a public stratum+tcp://host:port endpoint (no loopback, private, or link-local hosts)");
    }
    let algorithm = get("algorithm").unwrap_or_else(|| "unknown".into());
    let fee = body.get("pool_fee").and_then(|v| v.as_f64()).unwrap_or(0.0);
    if !(0.0..=100.0).contains(&fee) {
        return jerr("pool_fee out of range");
    }

    let mut reg = registry.lock().unwrap();
    let mut id = slugify(&name);
    if id.is_empty() {
        return jerr("name produces an empty id");
    }
    let mut n = 1;
    while reg.pools.contains_key(&id) {
        n += 1;
        id = format!("{}-{n}", slugify(&name));
    }
    let token = random_token();
    let record = PoolRecord {
        id: id.clone(),
        name,
        token: token.clone(),
        chain,
        algorithm,
        stratum,
        website: get("website").unwrap_or_default(),
        location: get("location").unwrap_or_default(),
        version: get("version").unwrap_or_default(),
        chain_rpc: get("chain_rpc").unwrap_or_default(),
        aux_chain_rpcs: body
            .get("aux_chain_rpcs")
            .and_then(|v| v.as_object())
            .map(|m| {
                m.iter()
                    .filter_map(|(k, v)| v.as_str().map(|u| (clean(k), clean(u))))
                    .collect()
            })
            .unwrap_or_default(),
        fee_percent: fee,
        registered_at: now_unix(),
        last_heartbeat: 0,
        stats: ReportedStats::default(),
        blocks: Vec::new(),
        stratum_reachable: false,
        last_probe: 0,
    };
    reg.pools.insert(id.clone(), record);
    reg.persist();
    println!("[biz] pool registered: {id}");
    (
        "200 OK",
        "application/json",
        json!({"pool_id": id, "token": token, "heartbeat_interval_secs": 60})
            .to_string()
            .into_bytes(),
    )
}

fn api_heartbeat(registry: &Arc<Mutex<Registry>>, body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let jerr = |code: &'static str, msg: &str| {
        (code, "application/json", json!({"error": msg}).to_string().into_bytes())
    };
    let Some(pool_id) = body.get("pool_id").and_then(|v| v.as_str()) else {
        return jerr("400 Bad Request", "pool_id required");
    };
    let Some(token) = body.get("token").and_then(|v| v.as_str()) else {
        return jerr("401 Unauthorized", "token required");
    };
    // timestamp freshness (±5 min when provided)
    if let Some(ts) = body.get("timestamp").and_then(|v| v.as_u64()) {
        if ts != 0 && now_unix().abs_diff(ts) > 300 {
            return jerr("400 Bad Request", "timestamp too far from server time");
        }
    }

    let mut reg = registry.lock().unwrap();
    let now = now_unix();
    if let Some(last) = reg.rate.get(pool_id) {
        if now.saturating_sub(*last) < HEARTBEAT_MIN_SECS {
            return jerr("429 Too Many Requests", "heartbeat too frequent");
        }
    }
    let Some(pool) = reg.pools.get_mut(pool_id) else {
        return jerr("404 Not Found", "unknown pool");
    };
    if pool.token != token {
        return jerr("401 Unauthorized", "bad token");
    }

    let num = |k: &str| body.get(k).and_then(|v| v.as_f64()).unwrap_or(0.0);
    let int = |k: &str| body.get(k).and_then(|v| v.as_u64()).unwrap_or(0);
    let finite_pos = |v: f64| v.is_finite() && v >= 0.0 && v < 1e24;
    if !finite_pos(num("pool_hashrate")) || !finite_pos(num("network_hashrate")) {
        return jerr("400 Bad Request", "hashrate out of range");
    }
    pool.stats = ReportedStats {
        pool_hashrate: num("pool_hashrate"),
        miners: int("miners").min(10_000_000),
        workers: int("workers").min(10_000_000),
        blocks_found: int("blocks_found"),
        block_height: int("block_height"),
        network_hashrate: num("network_hashrate"),
        network_difficulty: num("network_difficulty"),
        shares_submitted: int("shares_submitted"),
    };
    if let Some(v) = body.get("version").and_then(|v| v.as_str()) {
        pool.version = clean(v);
    }
    pool.last_heartbeat = now;

    // Reported found blocks: validated shape, deduped by hash, capped.
    if let Some(blocks) = body.get("blocks").and_then(|v| v.as_array()) {
        let default_chain = pool.chain.clone();
        for b in blocks.iter().take(50) {
            let height = b.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
            let hash = b.get("hash").and_then(|v| v.as_str()).map(clean).unwrap_or_default();
            let chain = b
                .get("chain")
                .and_then(|v| v.as_str())
                .map(clean)
                .unwrap_or_else(|| default_chain.clone());
            if hash.is_empty() || hash.len() > 128 {
                continue;
            }
            if pool.blocks.iter().any(|x| x.hash == hash) {
                continue;
            }
            pool.blocks.push(ReportedBlock { chain, height, hash, at: now });
        }
        let len = pool.blocks.len();
        if len > 500 {
            pool.blocks.drain(..len - 500);
        }
    }

    reg.rate.insert(pool_id.to_string(), now);
    reg.persist();
    (
        "200 OK",
        "application/json",
        json!({"ok": true}).to_string().into_bytes(),
    )
}

// ================================================================================================
// JSON builders
// ================================================================================================

fn pool_json(p: &PoolRecord) -> Value {
    json!({
        "id": p.id,
        "name": p.name,
        "chain": p.chain,
        "algorithm": p.algorithm,
        "stratum": public_stratum(&p.stratum),
        "website": p.website,
        "location": p.location,
        "version": p.version,
        "fee_percent": p.fee_percent,
        "status": p.status(),
        "registered_at": p.registered_at,
        "last_heartbeat": p.last_heartbeat,
        "uptime_since_registration_secs": now_unix().saturating_sub(p.registered_at),
        "verified": {
            "stratum_reachable": p.stratum_reachable,
            "last_probe": p.last_probe,
        },
        "operator_reported": p.stats,
        "blocks": p.blocks.iter().rev().take(25).collect::<Vec<_>>(),
        "verification_rpc_registered": !p.chain_rpc.is_empty(),
    })
}

fn network_stats(reg: &Registry) -> Value {
    let online: Vec<&PoolRecord> = reg.pools.values().filter(|p| p.online()).collect();
    let chains: std::collections::HashSet<&str> =
        reg.pools.values().map(|p| p.chain.as_str()).collect();
    json!({
        "total_pools": reg.pools.len(),
        "online_pools": online.len(),
        "chains_supported": chains.len(),
        "total_hashrate_reported": online.iter().map(|p| p.stats.pool_hashrate).sum::<f64>().max(0.0),
        "blocks_found_reported": reg.pools.values().map(|p| p.blocks.len() as u64).sum::<u64>(),
        "active_miners_reported": online.iter().map(|p| p.stats.miners).sum::<u64>(),
    })
}

/// Per-lane join of operator-reported pool stats, keyed by canonical algorithm
/// (the lane key). ONLY online pools contribute. Returns
/// `(miners, workers, pool_hashrate, pool_count)` per lane. Mirrors the
/// aggregation in `network_stats`/`chains_json`, and reads `ReportedStats`
/// fields directly (not the Value-feed `stat_*` helpers, which prefer the
/// "workers" key and exist for JSON feeds). The `native` lane is never covered
/// here — no pool registers algorithm "native"; native equihash miners register
/// "equihash" and join the equihash lane.
fn explorer_pool_by_lane(reg: &Registry) -> std::collections::HashMap<String, (u64, u64, f64, u32)> {
    let mut m = std::collections::HashMap::new();
    for p in reg.pools.values().filter(|p| p.online()) {
        let mut key = canonical_algo(&p.algorithm);
        if key == "kaspa" {
            key = "kheavyhash".into(); // Kaspa shares the kheavyhash lane
        }
        let e = m.entry(key).or_insert((0u64, 0u64, 0.0f64, 0u32));
        e.0 += p.stats.miners;
        e.1 += p.stats.workers;
        e.2 += p.stats.pool_hashrate.max(0.0);
        e.3 += 1;
    }
    m
}

/// Unit-correct hashrate formatter: equihash/native lanes report solutions per
/// second, every other lane raw hashes per second.
fn lane_rate(lane: &str, v: f64) -> String {
    if lane == "equihash" || lane == "native" {
        fmt_sols(v)
    } else {
        fmt_hashrate(v)
    }
}

fn chains_json(reg: &Registry) -> Value {
    let mut by_chain: HashMap<&str, Vec<&PoolRecord>> = HashMap::new();
    for p in reg.pools.values() {
        by_chain.entry(p.chain.as_str()).or_default().push(p);
    }
    let chains: Vec<Value> = by_chain
        .into_iter()
        .map(|(chain, pools)| {
            let online: Vec<&&PoolRecord> = pools.iter().filter(|p| p.online()).collect();
            let best = online.iter().max_by_key(|p| p.stats.block_height);
            json!({
                "chain": chain,
                "algorithm": pools.first().map(|p| p.algorithm.clone()).unwrap_or_default(),
                "pools": pools.len(),
                "online_pools": online.len(),
                "block_height": best.map(|p| p.stats.block_height).unwrap_or(0),
                "network_hashrate": best.map(|p| p.stats.network_hashrate).unwrap_or(0.0),
                "network_difficulty": best.map(|p| p.stats.network_difficulty).unwrap_or(0.0),
                "total_blockle_hashrate": online.iter().map(|p| p.stats.pool_hashrate).sum::<f64>(),
                "total_blockle_miners": online.iter().map(|p| p.stats.miners).sum::<u64>(),
            })
        })
        .collect();
    json!({"chains": chains})
}

// ================================================================================================
// HTML
// ================================================================================================

const LOGO_PNG: &[u8] = include_bytes!("assets/logo-512.png");
const LOGO_MARK_PNG: &[u8] = include_bytes!("assets/logo-mark-128.png");
const FAVICON_PNG: &[u8] = include_bytes!("assets/favicon-32.png");
const WORLD_SHOT1: &[u8] = include_bytes!("assets/world-overworld.jpg");
const WORLD_SHOT2: &[u8] = include_bytes!("assets/world-quest.jpg");

const CSS: &str = r#"
:root{
  --bg:#0a0b0d; --bg2:#0e1014; --surface:#111318; --surface2:#171a21;
  --border:#242835; --border2:#30343f;
  --ink:#e9edf4; --ink2:#9aa3b2; --muted:#6a7484;
  --accent:#4d8bff; --accent2:#7aa6ff; --accent-dim:rgba(77,139,255,.12); --accent-ink:#06101f;
  --good:#22c58b; --warn:#f5b544; --crit:#ff5a5f;
  --font-display:'Space Grotesk','Clash Display',system-ui,-apple-system,'Segoe UI',sans-serif;
  --font-body:'Inter',-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,system-ui,sans-serif;
  --mono:'JetBrains Mono','SF Mono','Cascadia Code',ui-monospace,Menlo,Consolas,monospace;
  --r:14px; --r-sm:10px;
  --shadow:0 1px 2px rgba(0,0,0,.3),0 8px 24px -12px rgba(0,0,0,.5);
  /* per-lane wayfinding dots — fixed mid-lightness hues readable on --surface in both themes (decorative, paired with text; share bar itself uses --accent) */
  --lane-native:#8b5cf6;--lane-sha256d:#3987e5;--lane-scrypt:#0ca30c;--lane-x11:#e5679a;--lane-blake2b:#fab219;--lane-blake2s:#d98a1f;--lane-blake3:#14b8c4;--lane-eaglesong:#d03b3b;--lane-kheavyhash:#6d5ae5;--lane-equihash:#2a9d8f;
  color-scheme:dark;
}
/* Light theme — tuned, not an invert. Tokens only, so every component (which uses var()) follows.
   Default = OS preference; the nav toggle stamps data-theme on <html> to override. */
@media (prefers-color-scheme:light){
  :root:not([data-theme=dark]){
    --bg:#f6f7f9; --bg2:#eef1f6; --surface:#ffffff; --surface2:#f0f2f5;
    --border:#e4e7ee; --border2:#d4dae4;
    --ink:#0e1116; --ink2:#515a68; --muted:#7b8494;
    --accent:#2f6bf0; --accent2:#2a5fd0; --accent-dim:rgba(47,107,240,.10); --accent-ink:#ffffff;
    color-scheme:light;
  }
}
:root[data-theme=light]{
  --bg:#f6f7f9; --bg2:#eef1f6; --surface:#ffffff; --surface2:#f0f2f5;
  --border:#e4e7ee; --border2:#d4dae4;
  --ink:#0e1116; --ink2:#515a68; --muted:#7b8494;
  --accent:#2f6bf0; --accent2:#2a5fd0; --accent-dim:rgba(47,107,240,.10); --accent-ink:#ffffff;
  color-scheme:light;
}
:root[data-theme=dark]{color-scheme:dark}
*{box-sizing:border-box}
html{scroll-behavior:smooth;-webkit-text-size-adjust:100%}
body{background:var(--bg);color:var(--ink);margin:0;
  font:15px/1.6 var(--font-body);
  -webkit-font-smoothing:antialiased;text-rendering:optimizeLegibility}
::selection{background:rgba(77,139,255,.30)}
a{color:var(--accent2);text-decoration:none;transition:color .15s}
a:hover{color:var(--accent)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:4px}
h1{font-family:var(--font-display);font-size:clamp(1.9rem,3.6vw,2.6rem);font-weight:700;
  letter-spacing:-.025em;margin:.2rem 0 .6rem;line-height:1.14;text-wrap:balance}
h2{font-family:var(--font-display);font-size:1.15rem;font-weight:600;letter-spacing:-.01em;
  margin:2.8rem 0 1rem;padding-bottom:.6rem;border-bottom:1px solid var(--border);
  display:flex;align-items:center;gap:.5rem;color:var(--ink);text-wrap:balance}
code{font-family:var(--mono);font-size:.86em;background:var(--surface2);
  border:1px solid var(--border);border-radius:6px;padding:.1em .38em}
pre{background:var(--surface2);border:1px solid var(--border);border-radius:var(--r);
  padding:1.1rem 1.25rem;overflow-x:auto;font-size:.84rem;line-height:1.7;margin:1rem 0}
pre code{background:none;border:none;padding:0}

/* ---- nav ---- */
nav{position:sticky;top:0;z-index:50;display:flex;gap:.2rem .3rem;align-items:center;
  flex-wrap:wrap;row-gap:.15rem;min-height:60px;
  padding:.55rem clamp(1rem,4vw,2.25rem);
  background:color-mix(in srgb,var(--bg) 82%,transparent);
  backdrop-filter:blur(14px) saturate(1.3);-webkit-backdrop-filter:blur(14px) saturate(1.3);
  border-bottom:1px solid var(--border)}
nav .brand{font-family:var(--font-display);font-weight:700;font-size:1.02rem;letter-spacing:-.02em;
  color:var(--ink);margin-right:1.1rem;display:flex;align-items:center;gap:.55rem}
nav .brand .hex{color:var(--accent);font-size:1.15rem}
nav .brand img{width:24px;height:24px;border-radius:7px;display:block}
nav a:not(.brand){color:var(--ink2);font-size:.88rem;font-weight:500;
  padding:.42rem .72rem;border-radius:9px;transition:color .15s,background .15s}
nav a:not(.brand):hover{color:var(--ink);background:var(--surface)}
nav a.active{color:var(--ink);background:var(--surface);box-shadow:inset 0 0 0 1px var(--border)}
nav .spacer{flex:1}
nav::-webkit-scrollbar{display:none}
nav a{flex:0 0 auto}
nav a.btn.primary{color:var(--accent-ink)}
nav a.btn.primary:hover{color:var(--accent-ink)}
nav .themebtn{flex:0 0 auto;margin-left:.3rem;width:36px;height:36px;border-radius:10px;
  display:inline-flex;align-items:center;justify-content:center;
  border:1px solid var(--border);background:var(--surface);color:var(--ink);cursor:pointer;
  font-size:.95rem;line-height:1;transition:border-color .15s,background .15s}
nav .themebtn:hover{border-color:var(--accent);background:var(--surface2)}

main{max-width:1120px;margin:0 auto;padding:2.4rem clamp(1rem,4vw,2.5rem) 3rem}

/* ---- hero ---- */
.hero{position:relative;padding:3.6rem 0 2.6rem;text-align:left}
.hero::before{content:'';position:absolute;inset:-40% -20% auto;height:440px;
  background:radial-gradient(600px 280px at 26% 28%,rgba(77,139,255,.18),transparent 70%),
             radial-gradient(520px 240px at 78% 8%,rgba(77,139,255,.06),transparent 72%);
  pointer-events:none}
.hero h1{font-size:clamp(2.3rem,5.6vw,3.5rem);margin:0 0 1.05rem;max-width:46rem}
.hero .herologo{position:absolute;right:0;top:1.5rem;width:clamp(120px,16vw,210px);
  border-radius:24px;border:1px solid var(--border);box-shadow:var(--shadow);opacity:.96}
@media(max-width:900px){.hero .herologo{display:none}}
.hero .grad{background:linear-gradient(94deg,var(--accent2),var(--accent) 55%);
  -webkit-background-clip:text;background-clip:text;color:transparent}
.hero .lede{font-size:1.14rem;color:var(--ink2);max-width:40rem;margin:0 0 1.8rem;line-height:1.6}
.cta{display:flex;gap:.7rem;flex-wrap:wrap;margin:1.4rem 0}

.btn{display:inline-flex;align-items:center;gap:.45rem;font-size:.9rem;font-weight:600;
  padding:.62rem 1.15rem;border-radius:var(--r-sm);border:1px solid var(--border2);
  background:transparent;color:var(--ink);transition:border-color .15s,background .15s,transform .12s,color .15s}
.btn:hover{border-color:var(--accent);color:var(--ink);transform:translateY(-1px)}
.btn.primary{background:var(--accent);border-color:transparent;color:var(--accent-ink);
  box-shadow:0 4px 16px -4px rgba(77,139,255,.4)}
.btn.primary:hover{filter:brightness(1.07);color:var(--accent-ink)}

/* ---- terminal ---- */
.term{background:var(--surface2);border:1px solid var(--border);border-radius:var(--r);
  margin:2rem 0;overflow:hidden;box-shadow:var(--shadow)}
.term-bar{display:flex;align-items:center;gap:.4rem;padding:.6rem .9rem;
  background:var(--surface);border-bottom:1px solid var(--border)}
.term-bar i{width:11px;height:11px;border-radius:50%;display:inline-block}
.term-bar i:nth-child(1){background:#ff5f57}.term-bar i:nth-child(2){background:#febc2e}.term-bar i:nth-child(3){background:#28c840}
.term-bar span{margin-left:.6rem;color:var(--muted);font:500 .74rem var(--mono)}
.term pre{border:none;border-radius:0;margin:0;background:transparent;padding:1.1rem 1.25rem}
.t-dim{color:var(--muted)}.t-ok{color:var(--good)}.t-accent{color:var(--accent2)}.t-warn{color:var(--warn)}

/* ---- cards / stat tiles ---- */
.cards{display:grid;grid-template-columns:repeat(auto-fill,minmax(172px,1fr));gap:.85rem;margin:1.5rem 0}
.card{background:var(--surface);
  border:1px solid var(--border);border-radius:var(--r);padding:1.1rem 1.2rem;position:relative;
  transition:border-color .15s,transform .15s,background .15s}
.card::before{content:'';position:absolute;left:1.2rem;right:1.2rem;top:0;height:2px;border-radius:0 0 3px 3px;
  background:var(--accent);opacity:0;transition:opacity .15s}
.card:hover{border-color:var(--border2);background:var(--surface2);transform:translateY(-2px)}
.card:hover::before{opacity:.9}
.card .v{font-family:var(--font-display);font-size:1.55rem;font-weight:700;letter-spacing:-.02em;
  line-height:1.2;font-variant-numeric:tabular-nums}
.card .k{color:var(--muted);font-size:.7rem;font-weight:600;text-transform:uppercase;
  letter-spacing:.08em;margin-top:.35rem}
/* explorer: provenance tag inside a stat card */
.card .tag{display:inline-block;margin-top:.35rem;font-size:.62rem;font-weight:600;text-transform:uppercase;letter-spacing:.06em;color:var(--muted);border:1px solid var(--border2);border-radius:6px;padding:.05rem .4rem}
/* explorer: per-lane share bar (single visual axis = block share; fill uses --accent token, only the width is inline) */
.lbar{position:relative;height:10px;min-width:60px;background:var(--bg2);border:1px solid var(--border);border-radius:5px;overflow:hidden}
.lbar>i{position:absolute;left:0;top:0;bottom:0;background:var(--accent);border-radius:0 4px 4px 0;min-width:2px;display:block}
td.barcell{width:34%;min-width:150px}
/* explorer: lane color dot (decorative wayfinding, paired with the text label) */
.ldot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:.45rem;vertical-align:middle;background:var(--accent)}
.lcell{white-space:nowrap}

.features{display:grid;grid-template-columns:repeat(auto-fit,minmax(244px,1fr));gap:.9rem;margin:1.5rem 0}
.feature{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);
  padding:1.25rem 1.35rem;transition:border-color .15s,transform .15s}
.feature:hover{border-color:var(--border2);transform:translateY(-2px)}
.feature .fi{font-size:1.3rem;margin-bottom:.5rem;color:var(--accent)}
.icon{width:1em;height:1em;display:inline-block;vertical-align:-.14em;flex:none}
.feature b{font-family:var(--font-display);display:block;font-size:.98rem;margin-bottom:.35rem}
.feature p{color:var(--muted);font-size:.86rem;margin:0;line-height:1.55}

/* ---- eyebrow / labels ---- */
.eyebrow{display:inline-block;font-family:var(--mono);font-size:.72rem;font-weight:600;
  letter-spacing:.12em;text-transform:uppercase;color:var(--accent);margin-bottom:.4rem}

/* ---- tables ---- */
table{border-collapse:collapse;width:100%;margin:1rem 0;font-size:.89rem;
  background:var(--surface);border:1px solid var(--border);border-radius:var(--r);
  overflow:hidden;display:table}
th{color:var(--muted);text-align:left;font-weight:600;text-transform:uppercase;
  font-size:.68rem;letter-spacing:.08em;background:var(--bg2)}
td,th{border-bottom:1px solid var(--border);padding:.66rem .9rem}
td{font-variant-numeric:tabular-nums}
tr:last-child td{border-bottom:none}
tbody tr,table tr{transition:background .12s}
table tr:hover td{background:var(--surface2)}
td.mono,.mono{font-family:var(--mono);font-size:.84rem;font-variant-numeric:tabular-nums}
@media(max-width:760px){table{display:block;overflow-x:auto;white-space:nowrap}}

/* ---- status pills & badges ---- */
.pill{display:inline-flex;align-items:center;gap:.4rem;font-size:.76rem;font-weight:600;
  padding:.2rem .62rem;border-radius:999px;border:1px solid var(--border2);white-space:nowrap}
.pill i{width:7px;height:7px;border-radius:50%;display:inline-block}
.pill.ok{color:var(--good);border-color:color-mix(in srgb,var(--good) 45%,transparent);background:color-mix(in srgb,var(--good) 10%,transparent)}
.pill.ok i{background:var(--good);box-shadow:0 0 8px color-mix(in srgb,var(--good) 60%,transparent)}
.pill.ver{color:var(--accent2);border-color:color-mix(in srgb,var(--accent) 45%,transparent);background:var(--accent-dim)}
.pill.ver i{background:var(--accent);box-shadow:0 0 8px color-mix(in srgb,var(--accent) 60%,transparent)}
.pill.off{color:var(--crit);border-color:color-mix(in srgb,var(--crit) 45%,transparent);background:color-mix(in srgb,var(--crit) 10%,transparent)}
.pill.off i{background:var(--crit)}
.badge{display:inline-block;border:1px solid var(--border2);border-radius:7px;
  padding:.08rem .5rem;font-size:.72rem;font-weight:600;color:var(--muted);
  text-transform:uppercase;letter-spacing:.05em}

.sub{color:var(--ink2);max-width:52rem}
.note{border:1px solid var(--border);border-left:3px solid var(--warn);
  border-radius:var(--r-sm);background:var(--surface);
  padding:.8rem 1.05rem;color:var(--ink2);margin:1.2rem 0;font-size:.88rem;line-height:1.55}

/* ---- forms ---- */
input,select{background:var(--surface);border:1px solid var(--border2);color:var(--ink);
  padding:.52rem .78rem;border-radius:var(--r-sm);font-size:.88rem;font-family:inherit;outline:none;transition:border-color .15s}
input:focus,select:focus{border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-dim)}
input::placeholder{color:var(--muted)}
button.btn{cursor:pointer;font:inherit;font-weight:600;font-size:.88rem}
form.filters{display:flex;gap:.6rem;flex-wrap:wrap;margin:1.2rem 0;align-items:center}

/* ---- charts ---- */
.chart{position:relative;background:var(--surface);border:1px solid var(--border);
  border-radius:var(--r);padding:.9rem 1rem .5rem;margin:.8rem 0 1.4rem}
.chart .ct{color:var(--muted);font-size:.7rem;font-weight:600;text-transform:uppercase;letter-spacing:.08em;margin-bottom:.4rem}
svg.spark{width:100%;height:92px;display:block;overflow:visible}
.tip{position:absolute;pointer-events:none;background:var(--surface2);border:1px solid var(--border2);
  border-radius:8px;padding:.3rem .6rem;font:600 .76rem var(--mono);color:var(--ink);
  transform:translate(-50%,-130%);white-space:nowrap;opacity:0;transition:opacity .1s;box-shadow:var(--shadow)}

/* ---- footer ---- */
footer{color:var(--muted);border-top:1px solid var(--border);margin-top:4rem;
  padding:2.4rem clamp(1rem,4vw,2.5rem) 2.6rem;font-size:.83rem;max-width:1120px;margin-left:auto;margin-right:auto}
footer .fgrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:1.6rem 2rem;margin-bottom:1.8rem}
footer .fgrid>div{display:flex;flex-direction:column;gap:.1rem}
footer .fgrid h4{font-family:var(--mono);font-size:.68rem;text-transform:uppercase;letter-spacing:.1em;
  color:var(--muted);margin:0 0 .65rem;font-weight:600}
footer .fgrid a{display:block;color:var(--ink2);font-size:.85rem;padding:.16rem 0;transition:color .15s}
footer .fgrid a:hover{color:var(--ink)}
footer .flegal{border-top:1px solid var(--border);padding-top:1.2rem;line-height:1.7;color:var(--muted)}
footer .flegal a{color:var(--muted)}
footer .flegal a:hover{color:var(--ink)}

/* ---- motion ---- */
@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important;scroll-behavior:auto!important}}

/* ---- mobile ---- */
@media(max-width:700px){
  nav{gap:.1rem;padding:.55rem .8rem;min-height:54px}
  nav .brand{margin-right:.5rem}
  nav a:not(.brand){padding:.5rem .55rem;font-size:.84rem}
  main{padding:1.5rem .95rem 2.2rem}
  .hero{padding:2rem 0 1.4rem}
  .hero .lede{font-size:1rem}
  h2{margin:2rem 0 .8rem}
  .cta .btn{flex:1 1 auto;justify-content:center;min-width:8.5rem;padding:.72rem 1rem}
  .term{margin:1.4rem 0}
  .term pre{font-size:.72rem;padding:.85rem .9rem}
  .cards{grid-template-columns:repeat(2,1fr);gap:.6rem}
  .card{padding:.9rem .95rem}
  .card .v{font-size:1.3rem}
  .features{grid-template-columns:1fr}
  .chart{padding:.7rem .7rem .4rem}
  form.filters{gap:.5rem}
  form.filters input,form.filters select{flex:1 1 8rem;min-width:0}
  td,th{padding:.55rem .65rem}
  pre{padding:.85rem .95rem;font-size:.78rem}
  footer{padding:1.8rem .95rem}
  footer .fgrid{gap:1.3rem 1.4rem}
}
"#;

/// Inline SVG icon set (custom Blockle glyph system) replacing pictographic emoji
/// in server-rendered HTML. `name` matches the authoritative icon set; unknown
/// names return an empty string. Each icon inherits `currentColor` and is sized
/// to 1em via the shared `.icon` CSS rule.
fn icon(name: &str) -> &'static str {
    match name {
        "award" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3.3l2.5 5.1 5.6.8-4.05 3.95.96 5.6L12 16.1l-5.07 2.65.96-5.6L3.84 9.2l5.6-.8z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "axe" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 19.5L13.5 12" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 5.5a7 7 0 015.2 6.3l-3.4 1.2L10.3 9.4l1.3-3.5c.1-.1.3-.3.4-.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "bars" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 20h16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M6.5 20v-6M12 20V7M17.5 20v-9" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "beads" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="5" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="16.9" cy="7" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="18.9" cy="11.9" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="16.9" cy="16.8" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="7.1" cy="7" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="5.1" cy="11.9" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="7.1" cy="16.8" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><circle cx="12" cy="18.9" r="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>"##,
        "block" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.5l8.2 4.6v9.8L12 21.5l-8.2-4.6V7.1z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 12l8.2-4.9M12 12v9.5M12 12L3.8 7.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "bolt" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M13 2.5L5.5 13H11l-2 8.5L18.5 10H13z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "book" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 5.2A2.2 2.2 0 016.2 3H19v15.5H6.2A2.2 2.2 0 004 20.7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M4 18.5A2.2 2.2 0 016.2 16.3H19" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "boom" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.5l1.9 4.6 4.1-2.7-1.2 4.8 4.9.2-3.8 3.1 3.2 3.7-4.8-1.2.5 4.9-3.5-3.4-3.5 3.4.5-4.9-4.8 1.2 3.2-3.7-3.8-3.1 4.9-.2-1.2-4.8 4.1 2.7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "bot" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="4.5" y="8" width="15" height="10.5" rx="2.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 8V4.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><circle cx="12" cy="3.6" r="1.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M2.8 12.5v2.5M21.2 12.5v2.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><circle cx="9.2" cy="13" r="1.15" fill="currentColor"/><circle cx="14.8" cy="13" r="1.15" fill="currentColor"/></svg>"##,
        "bow" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 20L18 6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M18 6h-4.2M18 6v4.2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M6.5 6.5a13 13 0 0111 11" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M6.5 6.5L17.5 17.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" opacity="0.55"/></svg>"##,
        "brain" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 5.8a3 3 0 00-5.4 1.7A3 3 0 005 12a3 3 0 001.6 5.1A3 3 0 0012 18.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 5.8a3 3 0 015.4 1.7A3 3 0 0119 12a3 3 0 01-1.6 5.1A3 3 0 0112 18.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 5.8v12.6" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>"##,
        "chart-down" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 4v16h16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M7 9l3.5 4 3-2.5L20 17" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M16 17h4v-4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "chart-up" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 4v16h16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M7 15l3.5-4 3 2.5L20 7" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M16 7h4v4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "chat" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M20 15.5a2 2 0 01-2 2H9l-4 4V6a2 2 0 012-2h10a2 2 0 012 2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><circle cx="8.5" cy="10.5" r="0.95" fill="currentColor"/><circle cx="12" cy="10.5" r="0.95" fill="currentColor"/><circle cx="15.5" cy="10.5" r="0.95" fill="currentColor"/></svg>"##,
        "check" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4.5 12.5l4.5 4.5 10.5-11" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "check-circle" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 12.2l2.6 2.6 5.4-5.6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "cloud" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M7 18.5h9.5a4.2 4.2 0 00.4-8.38A5.6 5.6 0 006.3 9.2 4.6 4.6 0 007 18.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "coin" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 7.5l4.5 4.5-4.5 4.5-4.5-4.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "compass" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M15.2 8.8l-1.9 4.5-4.5 1.9 1.9-4.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><circle cx="12" cy="12" r="0.9" fill="currentColor"/></svg>"##,
        "construction" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="8.5" width="17" height="6" rx="0.8" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M5 14.5L9.5 8.5M11 14.5L15.5 8.5M17 14.5l3-3.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M6 14.5v5M18 14.5v5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "crab" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M7.5 13a4.5 4.5 0 019 0" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M7.5 13v1.5M16.5 13v1.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><circle cx="10" cy="11.6" r="0.8" fill="currentColor"/><circle cx="14" cy="11.6" r="0.8" fill="currentColor"/><path d="M7.3 11.5L4.5 9 3 10.6l2 1.4M16.7 11.5L19.5 9 21 10.6l-2 1.4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M7 15.5c-1.4.8-2.6 1-3.8 2.3M8 16.5c-1 1.2-2.2 1.6-3.2 3.2M17 15.5c1.4.8 2.6 1 3.8 2.3M16 16.5c1 1.2 2.2 1.6 3.2 3.2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "cube" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.8l8 4v8.4l-8 4-8-4V6.8z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M4 6.8l8 4 8-4M12 10.8v8.4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "desktop" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="4.5" width="17" height="11.5" rx="1.8" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 19.5h8M12 16v3.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "dot" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="4.2" fill="currentColor"/></svg>"##,
        "download" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3.5v11M8 10.5l4 4 4-4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M5 19.5h14" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "edit" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5 19l1-4.2L16 4.8l3.2 3.2L9 18.2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M14 6.8l3.2 3.2" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>"##,
        "fire" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3c.8 2.8-.9 4.3-1 6.3-.05 1.3-1.4 1.9-2.1.8-.6 1.6.3 3.2.3 4.2A4.5 4.5 0 0012 20.5a4.5 4.5 0 004.6-5.2c-.3-2.6-2.1-4.1-2.6-6.6-1 1-.9 2.4-1.9 2.6.1-2.6 1.4-5.2-.1-8.3z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "fish" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M3 12c3-4.2 9.5-5 13.5 0-4 5-10.5 4.2-13.5 0z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M16.5 12l4.5-3.2v6.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><circle cx="7" cy="11" r="0.8" fill="currentColor"/></svg>"##,
        "flag" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 21V4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M6 4.5h11.5l-2.7 3.8 2.7 3.8H6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "flask" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9 3.5h6M10 3.5v6l-4.6 8.2A1.8 1.8 0 007 20.5h10a1.8 1.8 0 001.6-2.8L14 9.5v-6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M7.2 14.5h9.6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "gas" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5 20.5V6a2.2 2.2 0 012.2-2.2h4.6A2.2 2.2 0 0114 6v14.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M3.8 20.5h11.4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M7 7.5h5v3.5H7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M14 9h2.3a1.6 1.6 0 011.6 1.6v4.9a1.5 1.5 0 003 0V8.5l-2.4-2.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "gear" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="3" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 2.6v3M12 18.4v3M21.4 12h-3M5.6 12h-3M18.65 5.35l-2.1 2.1M7.45 16.55l-2.1 2.1M18.65 18.65l-2.1-2.1M7.45 7.45l-2.1-2.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "gem" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5 9.5l3.2-4h7.6L19 9.5 12 19z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M5 9.5h14M9 5.5L7.5 9.5 12 19M15 5.5L16.5 9.5 12 19" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "gift" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="4" y="9" width="16" height="11" rx="1.6" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M3 9h18M12 9v11" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 9S9.2 9 8.2 7.6 9 4.4 12 9c3-4.6 4.8-2.8 3.8-1.4S12 9 12 9z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "globe" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M3.5 12h17M12 3.5c2.6 2.6 2.6 14.4 0 17M12 3.5c-2.6 2.6-2.6 14.4 0 17" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>"##,
        "heart" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 20.3S4 15.5 4 9.6A4.6 4.6 0 0112 7a4.6 4.6 0 018 2.6c0 5.9-8 10.7-8 10.7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "helmet" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 16a8 8 0 0116 0z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M2.8 16h18.4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M10 8.3V6.4h4v1.9" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M9 9a8 8 0 00-2.6 5M15 9a8 8 0 012.6 5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "hexagon" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.5l8.2 4.6v9.8L12 21.5l-8.2-4.6V7.1z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "image" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.8" y="5" width="16.4" height="14" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="9" cy="10" r="1.7" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M4.2 16.5l4.3-4 3.5 3 3.2-2.7L20 16.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "key" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="8" cy="8" r="3.6" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M10.6 10.6L19 19M16.2 16.2l1.8-1.8M18.4 18.4l1.8-1.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "launch" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.5c2.7 1.9 4.2 4.9 4.2 8.4L12 15.6l-4.2-4.7C7.8 7.4 9.3 4.4 12 2.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><circle cx="12" cy="9.2" r="1.6" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M7.8 13l-2.3 2.3.4 3.2 2.6-1.8M16.2 13l2.3 2.3-.4 3.2-2.6-1.8M10 18l2 3 2-3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "learn" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 5.5L3 9.3l9 3.8 9-3.8z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M7 11.4v4.2c0 1.5 2.3 2.6 5 2.6s5-1.1 5-2.6v-4.2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M21 9.3v4.7" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "link" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9.5 14.5l5-5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M8.3 12.2l-2 2a3.6 3.6 0 005.1 5.1l2-2M15.7 11.8l2-2a3.6 3.6 0 00-5.1-5.1l-2 2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "live" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="4.8" fill="#ef4444"/><circle cx="12" cy="12" r="8.6" fill="none" stroke="#ef4444" stroke-width="1.75" opacity="0.45"/></svg>"##,
        "lock" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="5" y="10.5" width="14" height="10" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 10.5V7.4a4 4 0 018 0v3.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 14v3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "log" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 8h12a4 4 0 010 8H4a4 4 0 010-8z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><ellipse cx="16" cy="12" rx="2" ry="4" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="16" cy="12" r="1.2" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>"##,
        "mail" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="5.5" width="17" height="13" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M4.2 7.5l7.8 5.8 7.8-5.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "menu" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 7h16M4 12h16M4 17h16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "money-bag" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M8.5 7.5h7l-1.8 2.8c2.9 1.4 4.3 3.9 4.3 6.1A4.1 4.1 0 0113.9 20.5h-3.8A4.1 4.1 0 016 16.4c0-2.2 1.4-4.7 4.3-6.1z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M8.5 7.5l1-3.5h5l1 3.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 13v4.5M10.6 14h2.6a1.2 1.2 0 010 2.4h-2.6" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "moon" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M20 14.2A8.3 8.3 0 119.8 4 6.5 6.5 0 0020 14.2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "network" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="5" r="2.3" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="5" cy="18" r="2.3" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="19" cy="18" r="2.3" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M10.6 6.9L6.4 16.1M13.4 6.9l4.2 9.2M7 18h10" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "online" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="4.8" fill="#22c55e"/></svg>"##,
        "party" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 20.5l5.5-13 7.5 7.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M6 15l4.5-1.8M5 17.8l3-1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M14 4l1 1.2M18.5 3.5l-.6 2.3M20.5 8l-2.3.6M15.5 9.5l1.5 1.3M19.5 12.5l.1 2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "penguin" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3a5 5 0 015 5v6a5 5 0 01-10 0V8a5 5 0 015-5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 7.5c1.6 0 2.6 1.2 2.6 4S13.6 16 12 16s-2.6-1.2-2.6-4.5S10.4 7.5 12 7.5z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/><circle cx="10.3" cy="7.6" r="0.7" fill="currentColor"/><circle cx="13.7" cy="7.6" r="0.7" fill="currentColor"/><path d="M11 9.3l1 1.1 1-1.1z" fill="currentColor" stroke="currentColor" stroke-width="0.8" stroke-linejoin="round"/><path d="M8.5 18.5L7 21M15.5 18.5L17 21" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "pickaxe" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12.5 11.5L5 19.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M5.5 8.2c4-2.3 8.5-1.6 12.8 2.1M8.2 5.5c-2.3 4-1.6 8.5 2.1 12.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "planet" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="11" r="6" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M6.4 13.8c-2.6 1.5-4.1 3.1-3.5 4.3.9 1.8 5.9.8 11.2-2.2s8.8-6.6 7.9-8.4c-.6-1.2-2.6-1.2-5.2-.3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "plug" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9 3.5v4.5M15 3.5v4.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M6.8 8h10.4v2.2a5.2 5.2 0 01-10.4 0z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 15.5v5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "puzzle" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9.5 4.5a2 2 0 014 0 1 1 0 001 1h3.5v3.5a1 1 0 001 1 2 2 0 010 4 1 1 0 00-1 1V18h-3.5a1 1 0 01-1-1 2 2 0 00-4 0 1 1 0 01-1 1H5v-3.5a1 1 0 00-1-1 2 2 0 010-4 1 1 0 001-1V5h3.5a1 1 0 001-1z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "ring" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="14.5" r="5.3" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M9.5 9.6L12 4l2.5 5.6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M9.5 9.6h5" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>"##,
        "rock" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 15l3.2-5.5 5-1.8 6.3 3.2 1.2 5-4.3 3.1H7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M7.2 9.5l3.3 4.3 5.2-1.1M10.5 13.8L8.3 18" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "run" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="14.5" cy="5" r="2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M13.5 9.2l-3.5 3.3 3.3 2.5 1.2 4.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M10 12.5l-3.5.8M13.3 15l-2.8 4.5M13.8 10.5l3.7 1.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "satellite" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5.5 14.5l4-4M9.5 10.5L5.5 6.5l3-3 4 4M12.5 7.5l3-3 4 4-3 3M15.5 11.5l-4 4" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M13.5 13.5a4 4 0 01-4 4M16.5 16.5a7 7 0 01-7 7" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "scales" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 4v16M6 20h12" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M4.5 8h15M12 4.5L5 8M12 4.5L19 8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M5 8l-2.3 4.8a2.8 2.8 0 004.6 0zM19 8l-2.3 4.8a2.8 2.8 0 004.6 0z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "seed" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 20.5v-7.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 13c0-3.3-2.2-5.4-5.5-5.4C6.1 10.9 8.4 13 12 13z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 11.5c0-2.8 2-4.8 5.2-4.8C17.5 9.6 15.3 11.5 12 11.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "shield" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3l7 2.4v5.8c0 4.6-3 7.7-7 9.3-4-1.6-7-4.7-7-9.3V5.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "shuffle" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M17.5 4l3 3-3 3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M17.5 14l3 3-3 3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M3 7h3.4c2 0 3.3 1 4.5 2.8l3 4.4c1.2 1.8 2.5 2.8 4.5 2.8h2.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><path d="M3 17h3.4c2 0 3.3-1 4.5-2.8M15.5 9.8C16.7 8 18 7 20 7h.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "slider" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 8.5h16M4 15.5h16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><circle cx="9" cy="8.5" r="2.4" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="15" cy="15.5" r="2.4" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>"##,
        "sparkle" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3c.6 4.3 1.7 5.4 6 6-4.3.6-5.4 1.7-6 6-.6-4.3-1.7-5.4-6-6 4.3-.6 5.4-1.7 6-6z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M18.5 14.5c.25 1.9.75 2.4 2.5 2.7-1.75.3-2.25.8-2.5 2.7-.25-1.9-.75-2.4-2.5-2.7 1.75-.3 2.25-.8 2.5-2.7z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/></svg>"##,
        "spiral" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M11.8 12.2a1.7 1.7 0 112.1-1.6 3.8 3.8 0 01-3.8 3.8 5.9 5.9 0 01-5.9-5.9 8 8 0 018-8 8.1 8.1 0 018 7" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "stop" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M8.4 3h7.2L21 8.4v7.2L15.6 21H8.4L3 15.6V8.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M9 12h6" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "sun" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="4.3" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 2.2v2.6M12 19.2v2.6M21.8 12h-2.6M4.8 12H2.2M18.95 5.05l-1.84 1.84M6.89 17.11l-1.84 1.84M18.95 18.95l-1.84-1.84M6.89 6.89L5.05 5.05" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "swords" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M18 4h2v2l-7 7-2-2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M6 4H4v2l7 7 2-2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M13 13l4 4M16 15l2 2 1-1-2-2M11 13l-4 4M8 15l-2 2-1-1 2-2" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "target" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="12" cy="12" r="4.5" fill="none" stroke="currentColor" stroke-width="1.75"/><circle cx="12" cy="12" r="1.1" fill="currentColor"/></svg>"##,
        "tools" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M14.8 6.3a3.6 3.6 0 00-4.85 4.45L4 16.6 7.4 20l5.85-5.95a3.6 3.6 0 004.45-4.85l-2.35 2.35-2.3-.6-.6-2.3z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>"##,
        "unicorn" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6.5 20c-1-5 .8-9.5 5-11l1.5-5.5 1.6 3.2 3.2-.5-1.1 3.8c1.6 1.7 2.3 4.2 2.3 10" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/><circle cx="13.2" cy="11" r="0.8" fill="currentColor"/></svg>"##,
        "unlock" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="5" y="10.5" width="14" height="10" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 10.5V7.4a4 4 0 017.7-1.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 14v3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        "wand" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5 19L14.5 9.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M16.5 4.2l.7 2.1 2.1.7-2.1.7-.7 2.1-.7-2.1-2.1-.7 2.1-.7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M20 12l.4 1.3 1.3.4-1.3.4-.4 1.3-.4-1.3-1.3-.4 1.3-.4z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/></svg>"##,
        "warning" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3.5L2.8 20h18.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 9.5v4.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><circle cx="12" cy="17.4" r="0.6" fill="currentColor"/></svg>"##,
        "wave" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M3 9c2-2 4-2 6 0s4 2 6 0 4-2 6 0M3 14c2-2 4-2 6 0s4 2 6 0 4-2 6 0" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        "x" => r##"<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 6l12 12M18 6L6 18" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>"##,
        _ => "",
    }
}


/// Public host for all canonical / og:url / JSON-LD / sitemap URLs. Pinned to
/// the production domain so SEO metadata never leaks the blockle.biz runtime
/// default of `site_domain()`.
const PUBLIC_HOST: &str = "blockle.org";

/// Honest, on-brand default description for routes that don't set their own.
const DEFAULT_DESC: &str = "Blockle is a post-quantum (ML-DSA) layer-1: merge-mined by every major ASIC algorithm, with a native AMM DEX and BLOCK-20 tokens.";

/// FAQPage structured data for /guide.
const GUIDE_FAQ_JSONLD: &str = r##"<script type="application/ld+json">{"@context":"https://schema.org","@type":"FAQPage","mainEntity":[{"@type":"Question","name":"What is Blockle?","acceptedAnswer":{"@type":"Answer","text":"Blockle is a post-quantum layer-1 blockchain using ML-DSA-44 (FIPS-204) signatures and bech32m block1… addresses. Its native coin is BLOCK: 1 BLOCK = 100,000,000 base units, with 600-second blocks."}},{"@type":"Question","name":"How do I mine BLOCK?","acceptedAnswer":{"@type":"Answer","text":"BLOCK is merge-mined as a universal auxiliary chain. Point SHA-256, Scrypt, X11, Equihash, kHeavyHash, Eaglesong or other supported hardware at a Blockle pool and you earn BLOCK alongside the parent chain with no extra power."}},{"@type":"Question","name":"What is a BLOCK-20 token?","acceptedAnswer":{"@type":"Answer","text":"BLOCK-20 is Blockle's token standard. Tokens trade on the native in-consensus AMM DEX, a constant-product market with a 0.30% swap fee and a one-week LP lock."}},{"@type":"Question","name":"How does the Blockle DEX work?","acceptedAnswer":{"@type":"Answer","text":"The DEX is a native constant-product AMM built into consensus. Swaps pay a 0.30% fee to liquidity providers; new pools have a one-week LP lock. It is fully non-custodial."}},{"@type":"Question","name":"Which wallets can I use?","acceptedAnswer":{"@type":"Answer","text":"Blockle ships a Qt desktop wallet, a Flutter mobile wallet and a browser extension. All hold BLOCK and BLOCK-20 tokens with post-quantum ML-DSA keys."}}]}</script>"##;

/// SoftwareApplication structured data for /wallet.
const WALLET_SOFTWARE_JSONLD: &str = r##"<script type="application/ld+json">{"@context":"https://schema.org","@type":"SoftwareApplication","name":"Blockle Wallet","applicationCategory":"FinanceApplication","operatingSystem":"Windows, macOS, Linux, Android, iOS, Chrome","description":"Non-custodial wallet for the post-quantum Blockle layer-1 — hold BLOCK and BLOCK-20 tokens with ML-DSA keys. Available for Qt desktop, Flutter mobile and as a browser extension.","offers":{"@type":"Offer","price":"0","priceCurrency":"USD"},"isAccessibleForFree":true,"publisher":{"@type":"Organization","name":"Blockle"}}</script>"##;

/// SoftwareApplication structured data for /studio.
const STUDIO_SOFTWARE_JSONLD: &str = r##"<script type="application/ld+json">{"@context":"https://schema.org","@type":"SoftwareApplication","name":"Blockle Studio","applicationCategory":"DeveloperApplication","operatingSystem":"Web","description":"Browser-based IDE to write, compile and deploy Blockle VM smart contracts on the post-quantum Blockle layer-1.","offers":{"@type":"Offer","price":"0","priceCurrency":"USD"},"isAccessibleForFree":true,"publisher":{"@type":"Organization","name":"Blockle"}}</script>"##;

/// Full SEO `<head>` + site chrome.
///
/// * `title`          — short page title; the shell appends " · {host}".
/// * `desc`           — meta description (<=160 chars).
/// * `canonical_path` — path WITH QUERY STRIPPED, e.g. "/mine"; "" => omit
///                      canonical + og:url (use for dynamic/non-indexable pages).
/// * `head_extra`     — raw extra `<head>` HTML (per-page JSON-LD blocks); "" if none.
/// A-ADS ad unit (2458805) — the anonymous crypto ad network. `slot` makes the
/// wrapper id unique so the same unit can render more than once on a page (header
/// + footer) without an invalid duplicate `id`. The iframe self-sizes (Adaptive).
fn aads_unit(slot: &str) -> String {
    format!(
        r##"<!-- BEGIN AADS AD UNIT 2458805 -->
<div id="aads-{slot}" class="aads" style="width: 100%;margin: 18px auto;position: relative; z-index: 99998;">
  <iframe data-aa='2458805' src='//acceptable.a-ads.com/2458805/?size=Adaptive' style='border:0; padding:0; width:70%; height:auto; overflow:hidden;display: block;margin: auto'></iframe>
</div>
<!-- END AADS AD UNIT 2458805 -->"##
    )
}

fn page_shell_seo(title: &str, desc: &str, canonical_path: &str, head_extra: &str, body: String) -> String {
    let aads_top = aads_unit("top");
    let aads_foot = aads_unit("foot");
    let domain = PUBLIC_HOST;
    let full_title = format!("{title} · {domain}");
    let (canonical_tag, ogurl_tag) = if canonical_path.is_empty() {
        (String::new(), String::new())
    } else {
        let c = format!("https://{domain}{canonical_path}");
        (
            format!("<link rel=\"canonical\" href=\"{c}\">\n"),
            format!("<meta property=\"og:url\" content=\"{c}\">\n"),
        )
    };
    // Site-wide structured data: Organization + WebSite(+SearchAction).
    let site_jsonld = format!(
        r##"<script type="application/ld+json">{{"@context":"https://schema.org","@graph":[{{"@type":"Organization","@id":"https://{domain}/#org","name":"Blockle","url":"https://{domain}/","logo":"https://{domain}/logo.png","sameAs":["https://github.com/blocklechain/blockle","https://discord.gg/tx4MfyD9Vu","https://crates.io/crates/blockle"]}},{{"@type":"WebSite","@id":"https://{domain}/#website","name":"Blockle","url":"https://{domain}/","publisher":{{"@id":"https://{domain}/#org"}},"potentialAction":{{"@type":"SearchAction","target":{{"@type":"EntryPoint","urlTemplate":"https://{domain}/explorer/search?q={{search_term_string}}"}},"query-input":"required name=search_term_string"}}}}]}}</script>"##
    );
    format!(
        r##"<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="description" content="{desc}">
{canonical_tag}<link rel="icon" type="image/png" href="/favicon.png">
<link rel="apple-touch-icon" href="/logo-mark.png">
<link rel="manifest" href="/site.webmanifest">
<meta name="theme-color" content="#0B0B14">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Blockle">
<meta property="og:locale" content="en_US">
{ogurl_tag}<meta property="og:title" content="{full_title}">
<meta property="og:description" content="{desc}">
<meta property="og:image" content="https://{domain}/logo.png">
<meta property="og:image:alt" content="Blockle logo">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{full_title}">
<meta name="twitter:description" content="{desc}">
<meta name="twitter:image" content="https://{domain}/logo.png">
{site_jsonld}{head_extra}
<title>{full_title}</title><style>{CSS}</style>
<script>(function(){{try{{var t=localStorage.getItem('blk-theme');if(t)document.documentElement.setAttribute('data-theme',t);}}catch(e){{}}}})();</script>
</head><body>
<nav><a class="brand" href="/"><img src="/logo-mark.png" alt="Blockle logo">blockle</a>
<a href="/explorer">Explorer</a><a href="/dex">DEX</a><a href="/markets">Markets</a><a href="/mine">Mine</a><a href="/copilot" style="color:var(--accent);font-weight:700">Alien</a>
<span class="spacer"></span>
<a class="btn primary" href="/wallet">Open Wallet</a><button class="themebtn" id="themebtn" type="button" aria-label="Toggle light/dark theme" title="Toggle theme"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M20 14.2A8.3 8.3 0 119.8 4 6.5 6.5 0 0020 14.2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg></button></nav>
{aads_top}
<main>{body}</main>
{aads_foot}
<footer>
<div class="fgrid">
<div><h4>Product</h4><a href="/wallet">Wallet</a><a href="/copilot">Alien</a><a href="https://the.blockle.org">Bots Pro</a><a href="/markets">Markets</a><a href="/business">Business</a><a href="/business/directory">Marketplace</a></div>
<div><h4>Network</h4><a href="/explorer">Explorer</a><a href="/dex">DEX</a><a href="/bridge">Bridge</a><a href="/faucet">Faucet</a><a href="/mine">Mine</a><a href="/stats">Stats</a><a href="/pools">Directory</a><a href="/status">Status</a></div>
<div><h4>Build</h4><a href="/studio">Studio</a><a href="/api">API</a><a href="/developers">Developers</a><a href="/guide">Guide</a><a href="/open-source">Open Source</a></div>
<div><h4>Protocol</h4><a href="/post-quantum">Post-quantum</a><a href="/security">Security</a><a href="/tokenomics">Tokenomics</a><a href="/roadmap">Roadmap</a><a href="/traders">Top Traders</a></div>
<div><h4>Community</h4><a href="https://discord.gg/tx4MfyD9Vu">Discord</a><a href="https://github.com/blocklechain/blockle">GitHub</a><a href="https://crates.io/crates/blockle">crates.io</a></div>
</div>
<div class="flegal">{domain} — the post-quantum L1, merge-mined by every major algorithm. Directory statistics marked operator-reported are not independently verified. · <a href="/privacy">Privacy</a> · <a href="/terms">Terms</a></div></footer>
<script>
(function(){{
  var p=location.pathname;
  document.querySelectorAll('nav a:not(.brand)').forEach(function(a){{
    var h=a.getAttribute('href');
    if(h===p||(h!=='/'&&p.indexOf(h)===0))a.classList.add('active');
  }});
  // light/dark theme toggle — persisted under the same key the homepage uses, so the
  // choice follows the visitor across every page. Default follows the OS preference.
  var tb=document.getElementById('themebtn');
  function sysDark(){{return window.matchMedia&&window.matchMedia('(prefers-color-scheme:dark)').matches;}}
  function cur(){{return document.documentElement.getAttribute('data-theme')||(sysDark()?'dark':'light');}}
  function sync(){{if(tb)tb.innerHTML=cur()==='light'?'<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="4.3" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M12 2.2v2.6M12 19.2v2.6M21.8 12h-2.6M4.8 12H2.2M18.95 5.05l-1.84 1.84M6.89 17.11l-1.84 1.84M18.95 18.95l-1.84-1.84M6.89 6.89L5.05 5.05" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>':'<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M20 14.2A8.3 8.3 0 119.8 4 6.5 6.5 0 0020 14.2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg>';}}
  sync();
  if(tb)tb.addEventListener('click',function(){{
    var next=cur()==='dark'?'light':'dark';
    document.documentElement.setAttribute('data-theme',next);
    try{{localStorage.setItem('blk-theme',next);}}catch(e){{}}
    sync();
  }});
  document.querySelectorAll('.chart').forEach(function(ch){{
    var svg=ch.querySelector('svg.spark');if(!svg)return;
    var pts=(svg.getAttribute('data-pts')||'').split(' ').filter(Boolean).map(function(s){{var a=s.split(',');return[+a[0],+a[1],a.slice(2).join(',')];}});
    if(!pts.length)return;
    var tip=document.createElement('div');tip.className='tip';ch.appendChild(tip);
    var cross=document.createElementNS('http://www.w3.org/2000/svg','line');
    cross.setAttribute('stroke','#4a4f5c');cross.setAttribute('stroke-width','0.4');
    cross.setAttribute('y1','0');cross.setAttribute('y2','60');cross.style.opacity=0;
    svg.appendChild(cross);
    function show(cx){{
      var r=svg.getBoundingClientRect();
      var x=(cx-r.left)/r.width*100;
      var best=pts[0];pts.forEach(function(q){{if(Math.abs(q[0]-x)<Math.abs(best[0]-x))best=q;}});
      cross.setAttribute('x1',best[0]);cross.setAttribute('x2',best[0]);cross.style.opacity=1;
      tip.textContent=best[2];tip.style.opacity=1;
      tip.style.left=(best[0]/100*r.width)+'px';
      tip.style.top=(best[1]/60*r.height)+'px';
    }}
    svg.addEventListener('mousemove',function(e){{show(e.clientX);}});
    svg.addEventListener('touchstart',function(e){{show(e.touches[0].clientX);}},{{passive:true}});
    svg.addEventListener('touchmove',function(e){{show(e.touches[0].clientX);}},{{passive:true}});
    svg.addEventListener('mouseleave',function(){{tip.style.opacity=0;cross.style.opacity=0;}});
    svg.addEventListener('touchend',function(){{setTimeout(function(){{tip.style.opacity=0;cross.style.opacity=0;}},1200);}});
  }});
}})();
</script>
</body></html>"##,
    )
}

/// Backward-compatible wrapper for dynamic/minor pages that only have a title.
/// Emits the generic brand description and NO page-specific canonical.
fn page_shell(title: &str, body: String) -> String {
    page_shell_seo(title, DEFAULT_DESC, "", "", body)
}

/// Standardized SI-scaled rate formatter used for ALL hashrate displays on the
/// site: scales by 1000 and applies k/M/G/T/P/E prefixes to the given base unit.
/// e.g. fmt_rate(2_500_000.0, "H/s") -> "2.50 MH/s".
fn fmt_rate(v: f64, unit: &str) -> String {
    const PFX: &[&str] = &["", "k", "M", "G", "T", "P", "E"];
    let mut x = if v.is_finite() && v > 0.0 { v } else { 0.0 };
    let mut i = 0;
    while x >= 1000.0 && i < PFX.len() - 1 {
        x /= 1000.0;
        i += 1;
    }
    format!("{x:.2} {}{unit}", PFX[i])
}

/// H/s-based pools (sha256d/scrypt/x11/… — the directory + parent chains).
fn fmt_hashrate(h: f64) -> String {
    fmt_rate(h, "H/s")
}

/// Equihash lanes report solutions/second, not raw hashes — scale as Sol/s
/// (kSol/s, MSol/s, GSol/s …) so our native pools read consistently.
fn fmt_sols(s: f64) -> String {
    fmt_rate(s, "Sol/s")
}

fn status_dot(p: &PoolRecord) -> String {
    match p.status() {
        "verified" => r#"<span class="pill ver"><i></i>verified</span>"#.into(),
        "online" => r#"<span class="pill ok"><i></i>online</span>"#.into(),
        _ => r#"<span class="pill off"><i></i>offline</span>"#.into(),
    }
}

fn ago(ts: u64) -> String {
    if ts == 0 {
        return "never".into();
    }
    let d = now_unix().saturating_sub(ts);
    match d {
        0..=59 => format!("{d} seconds ago"),
        60..=3599 => format!("{} minutes ago", d / 60),
        3600..=86399 => format!("{} hours ago", d / 3600),
        _ => format!("{} days ago", d / 86400),
    }
}

/// Render one of our own pools (live stratum stats file) as a card row.
fn own_pool_row(name: &str, title: &str) -> String {
    match pool_stats(name) {
        Some(st) => {
            let hr = fmt_pool_rate(&st);
            let endpoint = st["endpoint"].as_str().unwrap_or("").to_string();
            let fee = st["fee_percent"].as_f64().unwrap_or(0.0);
            let workers = st["workers"].as_u64().unwrap_or(0);
            let blocks = st["blocks_found"].as_u64().unwrap_or(0);
            format!(
                r#"<tr><td><b>{title}</b></td><td><span class="pill ok"><i></i>live</span></td><td class="mono">{endpoint}</td><td class="mono">{fee}%</td><td class="mono">{hr}</td><td class="mono">{workers}</td><td class="mono">{blocks}</td></tr>"#
            )
        }
        None => format!(
            r#"<tr><td><b>{title}</b></td><td><span class="pill off"><i></i>starting</span></td><td class="mono" colspan="5">stats feed not yet online</td></tr>"#
        ),
    }
}

fn parent_rows() -> String {
    PARENT_ROSTER
        .iter()
        .map(|(chain, algo, hw, status)| {
            format!(
                r#"<tr><td><b>{chain}</b></td><td class="mono">{algo}</td><td>{hw}</td><td><span class="pill ver"><i></i>merge-ready</span></td><td class="mono">{status}</td></tr>"#
            )
        })
        .collect()
}

fn page_copilot() -> String {
    let body = r##"<section class="cphero">
  <span class="eyebrow">Blockle Alien</span>
  <h1>Your AI trading desk.</h1>
  <p class="lede">An AI that watches the markets and trades <b>on your command</b> &mdash; from your own wallet, behind one hard safety gate. Keyless, non-custodial, paper-first. The agent proposes; <b>you</b> approve every move.</p>
  <div class="cpcta">
    <a class="cpbtn primary" href="/account/register">Sign up to use &mdash; it's free</a>
    <a class="cpbtn ghost" href="/wallet/">Open the web wallet</a>
  </div>
  <div class="cmd" aria-hidden="true">
    <div class="cmdhead"><span class="d"></span><span class="d"></span><span class="d"></span><span class="lbl">blockle · alien</span></div>
    <div class="cmdbody"><span class="chev">&gt;</span> scan every pair and buy what's profitable after fees
      <div class="cmdcard"><div class="r"><span>proposed</span><span class="mono">BUY 0.4 SOL @ 182.10</span></div><div class="r"><span>edge after fees</span><span class="mono gain">+0.7%</span></div><div class="r"><span>risk gate</span><span class="mono">within caps <svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4.5 12.5l4.5 4.5 10.5-11" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg></span></div><button class="hold">Hold to approve</button></div>
    </div>
  </div>
</section>

<section class="cptiers"><div class="eyebrow" style="text-align:center">Plans</div>
<h2 class="cph2">Start free. Go live when you're ready.</h2>
<div class="tiers">
  <div class="tier"><div class="tname">Free</div><div class="tprice">$0</div><ul><li>1 agent, <b>paper only</b></li><li>Conversational command bar</li><li>Arena (play-money)</li><li>Non-custodial wallet</li></ul><a class="cpbtn ghost full" href="/account/register">Create account</a></div>
  <div class="tier best"><div class="badge">Included free</div><div class="tname">Blockle Alien</div><div class="tprice">Free<span>&nbsp;for everyone</span></div><ul><li><b>Live trading</b> + autopilot</li><li><b>Unlimited agents</b></li><li>Hosted agent (no API key)</li><li>Fee-aware routing · portfolio analytics</li></ul><a class="cpbtn primary full" href="/account/register">Sign up to use</a></div>
</div>
<p class="fine">Billed monthly via PayPal. Cancel anytime. Not financial advice &mdash; Blockle Alien is a tool; you approve every trade and your keys never leave your device.</p>
</section>

<section class="cphow"><div class="eyebrow" style="text-align:center">How it stays safe</div>
<h2 class="cph2">Brain, not hands.</h2>
<div class="steps">
  <div class="step"><div class="num">1</div><h3>Propose</h3><p>The agent reads your real balances and the markets and drafts a trade &mdash; with the edge after fees shown.</p></div>
  <div class="step"><div class="num">2</div><h3>Gate</h3><p>Every action passes one non-bypassable risk gate: spend caps, per-asset limits, allow-lists. Out of bounds? Rejected.</p></div>
  <div class="step"><div class="num">3</div><h3>Approve</h3><p>You confirm on your device. Keys never leave it. A weak or compromised model literally cannot move your funds.</p></div>
</div>
<div class="cpcta center"><a class="cpbtn primary" href="/account/register">Sign up to use &mdash; it's free</a></div>
</section>

<style>
.cphero{text-align:center;padding:30px 0 10px}
.cphero h1{font-size:clamp(34px,6vw,60px);margin:10px 0 6px;letter-spacing:-.02em}
.cphero .lede{color:var(--ink2);max-width:60ch;margin:0 auto 22px;font-size:17px;line-height:1.6}
.cpcta{display:flex;gap:12px;justify-content:center;flex-wrap:wrap}
.cpcta.center{margin-top:26px}
.cpbtn{display:inline-flex;align-items:center;justify-content:center;font-weight:700;padding:12px 22px;border-radius:11px;cursor:pointer;border:1px solid transparent;font-size:15px;text-decoration:none}
.cpbtn.primary{background:#4d8bff;color:#071018}
.cpbtn.ghost{background:transparent;color:#cfe0ff;border-color:var(--border2)}
.cpbtn.full{width:100%;margin-top:6px}
.cmd{max-width:560px;margin:34px auto 0;background:var(--bg2);border:1px solid var(--border);border-radius:16px;text-align:left;overflow:hidden}
.cmd .cmdhead{display:flex;align-items:center;gap:7px;padding:11px 14px;border-bottom:1px solid var(--border)}
.cmd .cmdhead .d{width:10px;height:10px;border-radius:50%;background:var(--border2)}.cmd .cmdhead .lbl{margin-left:8px;font-family:ui-monospace,Menlo,monospace;font-size:12px;color:var(--muted)}
.cmd .cmdbody{padding:16px 16px 18px;color:#cfe0ff;font-size:15px}.cmd .chev{color:#4d8bff;font-weight:700}
.cmdcard{margin-top:14px;background:var(--surface);border:1px solid var(--border);border-radius:12px;padding:12px 14px}
.cmdcard .r{display:flex;justify-content:space-between;font-size:14px;color:var(--ink2);padding:4px 0}
.cmdcard .mono{font-family:ui-monospace,Menlo,monospace;color:var(--ink)}.cmdcard .gain{color:#2fc08a}
.cmdcard .hold{margin-top:10px;width:100%;background:#17324e;color:#cfe0ff;border:1px solid #2a4a7a;border-radius:9px;padding:9px;font-weight:600}
.cptiers,.cphow{padding:40px 0;border-top:1px solid var(--border);margin-top:30px}
.cph2{text-align:center;font-size:28px;margin:6px 0 26px;letter-spacing:-.01em}
.tiers{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:16px;max-width:900px;margin:0 auto}
.tier{position:relative;background:var(--surface);border:1px solid var(--border);border-radius:16px;padding:22px 20px;display:flex;flex-direction:column}
.tier.best{border-color:#4d8bff;box-shadow:0 0 0 1px #4d8bff inset}
.tier .badge{position:absolute;top:-11px;left:50%;transform:translateX(-50%);background:#4d8bff;color:#071018;font-size:11px;font-weight:800;padding:3px 10px;border-radius:999px;text-transform:uppercase;letter-spacing:.05em}
.tier .tname{font-weight:700;color:var(--ink)}
.tier .tprice{font-size:36px;font-weight:800;color:var(--ink);margin:6px 0 12px}.tier .tprice span{font-size:15px;color:var(--muted);font-weight:500}
.tier ul{list-style:none;padding:0;margin:0 0 16px;flex:1}
.tier li{color:var(--ink2);font-size:14px;padding:5px 0 5px 22px;position:relative}
.tier li:before{content:"✓";position:absolute;left:0;color:#2fc08a;font-weight:700}
.tier li b{color:var(--ink)}
.fine{text-align:center;color:var(--muted);font-size:12.5px;max-width:60ch;margin:22px auto 0}
.steps{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:16px;max-width:900px;margin:0 auto}
.step{background:var(--surface);border:1px solid var(--border);border-radius:14px;padding:20px}
.step .num{width:30px;height:30px;border-radius:9px;background:#17324e;color:#8fc0ff;display:flex;align-items:center;justify-content:center;font-weight:800;margin-bottom:10px}
.step h3{margin:0 0 6px;color:var(--ink)}.step p{color:var(--ink2);font-size:14px;line-height:1.6;margin:0}
</style>
<script>
(function(){
  function go(plan){ try{ localStorage.setItem('blk_copilot_plan', plan); }catch(e){} location.href='/account?plan='+encodeURIComponent(plan); }
  document.querySelectorAll('[data-plan]').forEach(function(b){ b.addEventListener('click', function(){ go(b.getAttribute('data-plan')); }); });
})();
</script>"##.to_string();
    page_shell_seo(
        "Blockle Alien — your AI trading desk",
        "Blockle Alien: an AI that trades on your command from your own non-custodial wallet, behind one hard safety gate. Keyless, paper-first. Free — sign up to use.",
        "/copilot",
        "",
        body,
    )
}

// A plain notice page for products that have been shut down or paused.
fn page_sunset(title: &str, canonical: &str, body_html: &str) -> String {
    page_shell_seo(
        title,
        "This Blockle product is not currently available.",
        canonical,
        "",
        format!(
            "<div class=\"hero\"><h1>{title}</h1><p class=\"sub\" style=\"font-size:1.05rem\">{body}</p>\
             <p class=\"sub\" style=\"margin-top:1.2rem\"><a class=\"btn\" href=\"/\">&larr; Back to Blockle</a></p></div>",
            title = title,
            body = body_html,
        ),
    )
}

fn page_markets() -> String {
    let body = r##"<h1>Markets</h1>
<p class="sub">Every BLOCK-20 token with a live liquidity pool on Blockle's native AMM DEX. Prices are in BLOCK; trade non-custodially from your own wallet.</p>
<div class="mkbar">
  <div class="mkstat"><span class="k">Live markets</span><span class="v mono" id="mk-pools">&mdash;</span></div>
  <div class="mkstat"><span class="k">Pooled BLOCK</span><span class="v mono" id="mk-tvl">&mdash;</span></div>
  <div class="mkstat"><span class="k">Chain height</span><span class="v mono" id="mk-height">&mdash;</span></div>
</div>
<div id="mk-body"><p class="mut" style="padding:30px 0">Loading markets&hellip;</p></div>
<style>
.mkbar{display:flex;gap:26px;align-items:center;flex-wrap:wrap;margin:16px 0 22px;padding-bottom:16px;border-bottom:1px solid var(--border)}
.mkstat{display:flex;flex-direction:column}
.mkstat .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}
.mkstat .v{font-size:24px;font-weight:800;color:var(--ink)}
.mkcta{margin-left:auto;background:#4d8bff;color:#071018;font-weight:700;padding:9px 16px;border-radius:9px;text-decoration:none}
.mkempty{background:var(--surface);border:1px dashed #2a3444;border-radius:16px;padding:40px 28px;text-align:center}
.mkempty h3{margin:0 0 6px;color:var(--ink)}
.mkempty p{color:var(--muted);max-width:56ch;margin:0 auto 16px}
.mkempty a{background:#4d8bff;color:#071018;font-weight:700;padding:10px 18px;border-radius:9px;text-decoration:none}
.stbl{width:100%;border-collapse:collapse;font-size:14px}
.stbl th{text-align:left;color:var(--muted);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.05em;padding:9px 12px;border-bottom:1px solid var(--border)}
.stbl th.r,.stbl td.r{text-align:right}
.stbl td{padding:11px 12px;border-bottom:1px solid var(--border);color:var(--ink2);white-space:nowrap}
.stbl tr:hover td{background:var(--surface)}
.mktk{display:flex;align-items:center;gap:10px}
.mktk img{width:26px;height:26px;border-radius:50%;background:var(--surface);object-fit:cover;flex:none}
.mktk .sy{font-weight:800;color:var(--ink)}
.mktk .nm{font-size:12px;color:var(--muted)}
.mktrade{background:#4d8bff;color:#071018;font-weight:700;padding:6px 13px;border-radius:8px;text-decoration:none;font-size:13px}
.mksub{font-size:13px;color:var(--muted);margin:26px 0 10px}
.mut{color:var(--muted)}
</style>
<script>
(function(){
  var COIN=100000000;
  function fmt(n,d){n=Number(n);if(!isFinite(n))return '—';return n.toLocaleString('en-US',{maximumFractionDigits:d==null?4:d});}
  function esc(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
  var set=function(id,v){var e=document.getElementById(id);if(e)e.textContent=v;};
  async function j(u){try{var r=await fetch(u,{cache:'no-store'});return r.ok?await r.json():null;}catch(e){return null;}}
  // Known BLOCK-20 tokens get their real brand mark; otherwise the registry
  // logo (IPFS/URL) written at /api/dex/register, else the Blockle BLOCK mark.
  var KNOWN={'2beadf6b409427aacca1030778671ead6b9cdc5e817f1b6743c6d931c0c7ae7a':'/usdb-token.svg',
             '32a97972001bd895203c4bb5ac4645af02d81263438968ea32e35140f130d00f':'/world-token.svg'};
  function logoFor(reg,id){if(KNOWN[id])return KNOWN[id];var e=reg[id];var l=e&&e.logo;return (l&&/^https?:|^\//.test(l))?l:'/logo.png';}
  async function go(){
    var reg=await j('/api/dex/tokens')||{}, pl=await j('/api/dex/pools')||{};
    var pools=(pl&&pl.pools)||[];
    // Resolve each pool's token metadata (symbol/name/decimals) on-chain; skip
    // any that don't resolve. Price = BLOCK per whole token from the reserves.
    var rows=await Promise.all(pools.map(async function(p){
      var id=p.token||p.id; if(!id) return null;
      var t=await j('/api/token/'+encodeURIComponent(id));
      var tok=(t&&t.result)?t.result:t;
      var dec=(tok&&tok.decimals!=null)?Number(tok.decimals):8;
      var br=Number(p.blockReserve||0), tr=Number(p.tokenReserve||0);
      var blockWhole=br/COIN, tokWhole=tr/Math.pow(10,dec);
      var price=(tokWhole>0)?(blockWhole/tokWhole):null; // BLOCK per 1 token
      return {id:id, sym:(tok&&tok.symbol)||id.slice(0,6), name:(tok&&tok.name)||'', dec:dec, blockWhole:blockWhole, tokWhole:tokWhole, price:price, logo:logoFor(reg,id)};
    }));
    rows=rows.filter(Boolean);
    var tvl=rows.reduce(function(a,r){return a+(r.blockWhole||0);},0);
    set('mk-pools',rows.length);
    set('mk-tvl', fmt(tvl,2)+' BLOCK');
    set('mk-height', (pl&&pl.height)?('#'+fmt(pl.height,0)):'—');
    var el=document.getElementById('mk-body');
    if(!rows.length){
      el.innerHTML='<div class="mkempty"><h3>No live markets yet</h3><p>A market appears here the moment a BLOCK-20 token seeds a liquidity pool on Blockle\'s native AMM.</p></div>';
      return;
    }
    rows.sort(function(a,b){return (b.blockWhole||0)-(a.blockWhole||0);});
    var html='<div style="overflow-x:auto"><table class="stbl"><thead><tr><th>Market</th><th class="r">Price (BLOCK)</th><th class="r">Pool liquidity</th><th class="r"></th></tr></thead><tbody>';
    rows.forEach(function(r){
      html+='<tr>'
        +'<td><div class="mktk"><img src="'+esc(r.logo)+'" alt="" onerror="this.src=\'/logo.png\'"><div><div class="sy">'+esc(r.sym)+'<span class="mut" style="font-weight:500"> /BLOCK</span></div>'+(r.name?('<div class="nm">'+esc(r.name)+'</div>'):'')+'</div></div></td>'
        +'<td class="r mono">'+(r.price!=null?fmt(r.price,6):'—')+'</td>'
        +'<td class="r mono">'+fmt(r.blockWhole,2)+' BLOCK<span class="mut"> + '+fmt(r.tokWhole,2)+' '+esc(r.sym)+'</span></td>'
        +'<td class="r"><a class="mktrade" href="/dex?token='+encodeURIComponent(r.id)+'">Trade</a></td>'
        +'</tr>';
    });
    html+='</tbody></table></div>';
    el.innerHTML=html;
  }
  go();setInterval(go,20000);
})();
</script>"##.to_string();
    page_shell_seo(
        "Markets",
        "Live BLOCK-20 token markets and AMM liquidity pools on the non-custodial Blockle DEX.",
        "/markets",
        "",
        body,
    )
}

// ---- Bridge explorer pages -------------------------------------------------
// Public, read-only views of the BLOCK<->wBLOCK bridge. Every figure is
// fetched client-side from /api/bridge/* and rendered from real data (or an
// honest "not yet live" empty state). We NEVER fabricate numbers here. The
// trust model (custodial / trusted-operator, wBLOCK backed by reserve BLOCK,
// not an on-chain vault) is stated plainly on every page.
const BRIDGE_CSS: &str = r##"<style>
.brbar{display:flex;gap:22px;align-items:center;flex-wrap:wrap;margin:16px 0 20px;padding-bottom:16px;border-bottom:1px solid var(--border)}
.brstat{display:flex;flex-direction:column}
.brstat .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}
.brstat .v{font-size:24px;font-weight:800;color:var(--ink);font-family:var(--mono)}
.brcta{margin-left:auto;background:var(--accent);color:#fff;font-weight:700;padding:9px 16px;border-radius:9px;text-decoration:none}
.brnote{background:var(--surface);border:1px solid var(--border);border-left:3px solid var(--warn);border-radius:10px;padding:12px 15px;margin:0 0 20px;font-size:13px;color:var(--ink2)}
.brnote b{color:var(--ink)}
.brtabs{display:flex;gap:10px;margin:0 0 18px;font-size:14px}
.brtabs a{color:var(--muted)} .brtabs a.on{color:var(--ink);font-weight:700}
.btbl{width:100%;border-collapse:collapse;font-size:13.5px}
.btbl th{text-align:left;color:var(--muted);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.05em;padding:8px 10px;border-bottom:1px solid var(--border)}
.btbl td{padding:9px 10px;border-bottom:1px solid var(--border);color:var(--ink2);vertical-align:top}
.btbl td.mono,.btbl th.mono{font-family:var(--mono)}
.pill{display:inline-block;font:700 11px var(--sans);padding:2px 9px;border-radius:999px;background:var(--surface2);border:1px solid var(--border);color:var(--ink2)}
.pill.completed{background:rgba(12,163,12,.14);color:var(--good);border-color:transparent}
.pill.failed,.pill.refunded,.pill.refund_pending{background:rgba(208,59,59,.14);color:var(--crit);border-color:transparent}
.pill.confirming_source,.pill.awaiting_verification,.pill.minting,.pill.releasing,.pill.crediting,.pill.submitted{background:rgba(250,178,25,.16);color:var(--warn);border-color:transparent}
.brgrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:14px;margin:0 0 22px}
.brcard{background:var(--surface);border:1px solid var(--border);border-radius:14px;padding:16px 18px}
.brcard .lbl{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
.brcard .big{font-size:26px;font-weight:800;color:var(--ink);font-family:var(--mono);margin-top:4px}
.brempty{background:var(--surface);border:1px dashed var(--border2);border-radius:14px;padding:40px 28px;text-align:center;color:var(--muted)}
.brempty h3{margin:0 0 6px;color:var(--ink)}
.kv{display:flex;justify-content:space-between;font-size:14px;padding:9px 0;border-bottom:1px solid var(--border)}
.kv:last-child{border-bottom:0}.kv .k{color:var(--muted)}.kv .v{font-family:var(--mono);color:var(--ink);text-align:right;word-break:break-all;max-width:70%}
.mut{color:var(--muted)}
</style>"##;

fn bridge_trust_note() -> &'static str {
    r##"<div class="brnote"><b>Custodial, trusted-operator bridge.</b> wBLOCK is a wrapped SPL token on Solana, backed by BLOCK held in the operator's reserve wallet. It is <b>not</b> a trustless on-chain vault and an off-chain balance is not the same as on-chain collateral. All figures below are read live from the bridge service; nothing on this page is fabricated or estimated.</div>"##
}

fn bridge_tabs(active: &str) -> String {
    let t = |path: &str, label: &str| {
        let on = if path == active { " class=\"on\"" } else { "" };
        format!("<a href=\"{path}\"{on}>{label}</a>")
    };
    format!(
        "<div class=\"brtabs\">{}{}{}</div>",
        t("/bridge", "Bridge app"),
        t("/bridge/transactions", "Transactions"),
        t("/bridge/reserves", "Reserves")
    )
}

fn page_bridge_transactions() -> String {
    let tabs = bridge_tabs("/bridge/transactions");
    let note = bridge_trust_note();
    let body = format!(
        r##"<h1>Bridge transactions</h1>
<p class="sub">Every BLOCK&harr;wBLOCK transfer — deposits, mints, burns and releases — as reported by the bridge service.</p>
{tabs}{note}
<div class="brbar">
  <div class="brstat"><span class="k">Transfers</span><span class="v" id="b-count">&mdash;</span></div>
  <div class="brstat"><span class="k">Pending</span><span class="v" id="b-pending">&mdash;</span></div>
  <div class="brstat"><span class="k">Failed</span><span class="v" id="b-failed">&mdash;</span></div>
  <a class="brcta" href="/bridge">Open the bridge &rarr;</a>
</div>
<div id="b-body"><p class="mut" style="padding:30px 0">Loading transactions&hellip;</p></div>
{BRIDGE_CSS}
<script>
(function(){{
  var COIN=100000000;
  function esc(s){{return String(s==null?'':s).replace(/[&<>]/g,function(c){{return{{'&':'&amp;','<':'&lt;','>':'&gt;'}}[c];}});}}
  function fmt(n){{return (n==null||!isFinite(n))?'—':Number(n).toLocaleString('en-US',{{maximumFractionDigits:8}});}}
  function amt(base){{return base==null?null:Number(base)/COIN;}}
  function shortid(s){{s=String(s||'');return s.length>18?s.slice(0,10)+'…'+s.slice(-6):s;}}
  function dir(d){{return d==='b2s'?'BLOCK → wBLOCK':d==='s2b'?'wBLOCK → BLOCK':esc(d||'');}}
  function set(id,v){{var e=document.getElementById(id);if(e)e.textContent=v;}}
  async function j(u){{try{{var r=await fetch(u,{{cache:'no-store'}});return r.ok?await r.json():null;}}catch(e){{return null;}}}}
  async function go(){{
    var r=await j('/api/bridge/transactions');
    var el=document.getElementById('b-body');
    if(!r){{
      el.innerHTML='<div class="brempty"><h3>Bridge not yet live</h3><p>The bridge service is not online yet, so there are no transactions to show. This page will populate automatically once transfers begin.</p></div>';
      return;
    }}
    var list=Array.isArray(r)?r:(r.transactions||r.transfers||[]);
    var pending=list.filter(function(t){{return ['submitted','confirming_source','awaiting_verification','minting','releasing','crediting','refund_pending'].indexOf(t.state)>=0;}}).length;
    var failed=list.filter(function(t){{return t.state==='failed';}}).length;
    set('b-count',list.length); set('b-pending',pending); set('b-failed',failed);
    if(!list.length){{
      el.innerHTML='<div class="brempty"><h3>No transfers yet</h3><p>The bridge is live but no one has bridged yet. Be the first from the <a href="/bridge">bridge app</a>.</p></div>';
      return;
    }}
    var h='<div style="overflow-x:auto"><table class="btbl"><thead><tr><th>ID</th><th>Direction</th><th>Amount</th><th>Fee</th><th>Received</th><th>State</th><th>When</th></tr></thead><tbody>';
    list.forEach(function(t){{
      var when=t.createdAt?new Date(t.createdAt).toLocaleString():'';
      h+='<tr>'+
        '<td class="mono"><a href="/bridge/transactions/'+encodeURIComponent(t.id||'')+'">'+esc(shortid(t.id))+'</a></td>'+
        '<td>'+dir(t.direction)+'</td>'+
        '<td class="mono">'+fmt(amt(t.amountBase))+'</td>'+
        '<td class="mono">'+fmt(amt(t.feeBase))+'</td>'+
        '<td class="mono">'+fmt(amt(t.receivedBase))+'</td>'+
        '<td><span class="pill '+esc(t.state||'')+'">'+esc(t.state||'unknown')+'</span></td>'+
        '<td class="mut">'+esc(when)+'</td>'+
      '</tr>';
    }});
    h+='</tbody></table></div>';
    el.innerHTML=h;
  }}
  go();setInterval(go,20000);
}})();
</script>"##
    );
    page_shell_seo(
        "Bridge transactions",
        "Public log of every BLOCK↔wBLOCK bridge transfer — deposits, mints, burns and releases — from the Blockle bridge service.",
        "/bridge/transactions",
        "",
        body,
    )
}

fn page_bridge_tx(id: &str) -> String {
    let tabs = bridge_tabs("/bridge/transactions");
    let note = bridge_trust_note();
    let id_esc = clean(id);
    let id_js = json!(id).to_string();
    let body = format!(
        r##"<h1>Bridge transfer</h1>
<p class="sub mono" style="word-break:break-all">{id_esc}</p>
{tabs}{note}
<div id="b-detail"><p class="mut" style="padding:30px 0">Loading transfer&hellip;</p></div>
<p class="sub" style="margin-top:20px"><a href="/bridge/transactions">&larr; all transactions</a></p>
{BRIDGE_CSS}
<script>
(function(){{
  var COIN=100000000, ID={id_js};
  function esc(s){{return String(s==null?'':s).replace(/[&<>]/g,function(c){{return{{'&':'&amp;','<':'&lt;','>':'&gt;'}}[c];}});}}
  function fmt(n){{return (n==null||!isFinite(n))?'—':Number(n).toLocaleString('en-US',{{maximumFractionDigits:8}});}}
  function amt(base){{return base==null?null:Number(base)/COIN;}}
  function dir(d){{return d==='b2s'?'BLOCK → wBLOCK':d==='s2b'?'wBLOCK → BLOCK':esc(d||'');}}
  async function j(u){{try{{var r=await fetch(u,{{cache:'no-store'}});return r.ok?await r.json():null;}}catch(e){{return null;}}}}
  function row(k,v){{return v==null||v===''?'':'<div class="kv"><span class="k">'+esc(k)+'</span><span class="v">'+v+'</span></div>';}}
  async function go(){{
    var t=await j('/api/bridge/transactions/'+encodeURIComponent(ID));
    var el=document.getElementById('b-detail');
    if(!t){{
      el.innerHTML='<div class="brempty"><h3>Transfer not found</h3><p>No transfer with this id is known to the bridge service. It may not exist, or the bridge may not be live yet.</p></div>';
      return;
    }}
    var when=t.createdAt?new Date(t.createdAt).toLocaleString():'';
    var upd=t.updatedAt?new Date(t.updatedAt).toLocaleString():'';
    var h='<div style="max-width:620px">';
    h+='<div style="margin-bottom:14px"><span class="pill '+esc(t.state||'')+'" style="font-size:13px;padding:4px 12px">'+esc(t.state||'unknown')+'</span></div>';
    h+=row('Direction',dir(t.direction));
    h+=row('Amount sent',t.amountBase!=null?('<b>'+fmt(amt(t.amountBase))+'</b> '+(t.direction==='b2s'?'BLOCK':'wBLOCK')):null);
    h+=row('Bridge fee',t.feeBase!=null?fmt(amt(t.feeBase)):null);
    h+=row('Received',t.receivedBase!=null?('<b>'+fmt(amt(t.receivedBase))+'</b> '+(t.direction==='b2s'?'wBLOCK':'BLOCK')):null);
    h+=row('Destination',t.to?'<span class="mono">'+esc(t.to)+'</span>':null);
    h+=row('Source confirmations',t.confirmations!=null?(esc(''+t.confirmations)+(t.requiredConfirmations!=null?(' / '+esc(''+t.requiredConfirmations)):'')):null);
    h+=row('Source tx',t.sourceTxid?'<span class="mono">'+esc(t.sourceTxid)+'</span>':null);
    h+=row('Destination tx',t.destTxid?'<span class="mono">'+esc(t.destTxid)+'</span>':null);
    h+=row('Created',esc(when));
    h+=row('Updated',esc(upd));
    if(t.error)h+=row('Error','<span style="color:var(--crit)">'+esc(t.error)+'</span>');
    h+='</div>';
    el.innerHTML=h;
  }}
  go();setInterval(go,10000);
}})();
</script>"##
    );
    page_shell_seo(
        "Bridge transfer",
        "Status and details of a single BLOCK↔wBLOCK bridge transfer.",
        "",
        "<meta name=\"robots\" content=\"noindex\">",
        body,
    )
}

fn page_bridge_reserves() -> String {
    let tabs = bridge_tabs("/bridge/reserves");
    let note = bridge_trust_note();
    let body = format!(
        r##"<h1>Bridge reserves &amp; backing</h1>
<p class="sub">BLOCK held in the operator reserve versus wBLOCK in circulation. A healthy bridge keeps the backing ratio at or above 100%.</p>
{tabs}{note}
<div id="r-body"><p class="mut" style="padding:30px 0">Loading reserves&hellip;</p></div>
{BRIDGE_CSS}
<script>
(function(){{
  var COIN=100000000;
  function esc(s){{return String(s==null?'':s).replace(/[&<>]/g,function(c){{return{{'&':'&amp;','<':'&lt;','>':'&gt;'}}[c];}});}}
  function fmt(n){{return (n==null||!isFinite(n))?'—':Number(n).toLocaleString('en-US',{{maximumFractionDigits:8}});}}
  function amt(base){{return base==null?null:Number(base)/COIN;}}
  async function j(u){{try{{var r=await fetch(u,{{cache:'no-store'}});return r.ok?await r.json():null;}}catch(e){{return null;}}}}
  function row(k,v){{return v==null||v===''?'':'<div class="kv"><span class="k">'+esc(k)+'</span><span class="v">'+v+'</span></div>';}}
  async function go(){{
    var r=await j('/api/bridge/reserves');
    var el=document.getElementById('r-body');
    if(!r){{
      el.innerHTML='<div class="brempty"><h3>Bridge not yet live</h3><p>Reserve and supply figures will appear here once the bridge service is online. Nothing is shown until there is real data to report.</p></div>';
      return;
    }}
    var reserve=amt(r.reserveBlock), wrapped=amt(r.wrappedSupply);
    var ratio=(reserve!=null&&wrapped!=null)?(wrapped>0?reserve/wrapped:1):null;
    var h='<div class="brgrid">';
    h+='<div class="brcard"><div class="lbl">Backing ratio</div><div class="big">'+(ratio!=null?(ratio*100).toFixed(1)+'%':'—')+'</div></div>';
    h+='<div class="brcard"><div class="lbl">BLOCK in reserve</div><div class="big">'+fmt(reserve)+'</div></div>';
    h+='<div class="brcard"><div class="lbl">wBLOCK supply</div><div class="big">'+fmt(wrapped)+'</div></div>';
    h+='</div>';
    h+='<div style="max-width:620px">';
    h+=row('Reserve BLOCK (base units)',r.reserveBlock!=null?'<span class="mono">'+esc(''+r.reserveBlock)+'</span>':null);
    h+=row('wBLOCK supply (base units)',r.wrappedSupply!=null?'<span class="mono">'+esc(''+r.wrappedSupply)+'</span>':null);
    h+=row('Bridge fee',r.feeBps!=null?(r.feeBps/100)+'%':null);
    h+=row('Min per transfer',r.minAmount!=null?fmt(amt(r.minAmount)):null);
    h+=row('Max per transfer',r.maxAmount!=null?fmt(amt(r.maxAmount)):null);
    h+=row('Daily cap',r.dailyCap!=null?fmt(amt(r.dailyCap)):null);
    h+=row('Daily headroom left',r.dailyRemaining!=null?fmt(amt(r.dailyRemaining)):null);
    h+=row('wBLOCK mint',r.mint?'<span class="mono">'+esc(r.mint)+'</span>':null);
    h+=row('BLOCK deposit address',r.bridgeAddress?'<span class="mono">'+esc(r.bridgeAddress)+'</span>':null);
    h+=row('Status',r.paused?'<span style="color:var(--warn)">paused</span>':'<span style="color:var(--good)">live</span>');
    h+='</div>';
    if(ratio!=null&&ratio<1){{h+='<div class="brnote" style="border-left-color:var(--crit)"><b>Under-collateralized.</b> Less than 100% of wBLOCK is currently covered by reserve BLOCK. Redemptions may be constrained until the reserve is topped up.</div>';}}
    el.innerHTML=h;
  }}
  go();setInterval(go,20000);
}})();
</script>"##
    );
    page_shell_seo(
        "Bridge reserves",
        "Live reserve BLOCK, wrapped wBLOCK supply, and backing ratio for the custodial Blockle bridge.",
        "/bridge/reserves",
        "",
        body,
    )
}

// --- Per-chain wallet SEO landing pages ---------------------------------
// (slug, display name, ticker, one-line "kind", one unique sentence) — the
// unique sentence keeps each page from being thin/duplicate content.
const WALLET_CHAINS: &[(&str, &str, &str, &str, &str)] = &[
    ("bitcoin", "Bitcoin", "BTC", "the original UTXO blockchain", "Receive, send and buy BTC with a card, and keep it under the same seed as your Ethereum and Solana."),
    ("ethereum", "Ethereum", "ETH", "the leading smart-contract network", "Hold ETH and any ERC-20 token, connect to dApps over WalletConnect, and swap or bridge into BLOCK."),
    ("solana", "Solana", "SOL", "a high-speed proof-of-stake chain", "Hold SOL and SPL tokens, send and view Solana NFTs, and swap SOL for other assets."),
    ("litecoin", "Litecoin", "LTC", "a fast Bitcoin-family UTXO chain", "Send and receive LTC with low fees and buy Litecoin with a card."),
    ("dogecoin", "Dogecoin", "DOGE", "the original meme UTXO coin", "Hold, send and receive DOGE and buy Dogecoin with a card."),
    ("xrp", "XRP", "XRP", "the XRP Ledger", "Hold, send and receive XRP from the same seed as every other chain."),
    ("cardano", "Cardano", "ADA", "a UTXO proof-of-stake chain", "Hold, send and receive ADA with full self-custody."),
    ("bnb", "BNB", "BNB", "the BNB Smart Chain (EVM)", "Hold BNB and BEP-20 tokens and connect to EVM dApps."),
    ("polygon", "Polygon", "POL", "an Ethereum scaling network (EVM)", "Hold POL and Polygon tokens with cheap, fast transfers."),
    ("avalanche", "Avalanche", "AVAX", "a fast EVM chain", "Hold AVAX and C-Chain tokens from one seed."),
    ("tron", "Tron", "TRX", "the TRON network", "Hold TRX and send USDT-TRC20 stablecoins cheaply."),
    ("ton", "TON", "TON", "The Open Network", "Hold and send Toncoin from your multichain seed."),
    ("stellar", "Stellar", "XLM", "the Stellar network", "Hold, send and receive XLM with near-zero fees."),
    ("tezos", "Tezos", "XTZ", "a self-amending proof-of-stake chain", "Hold, send and receive XTZ in full self-custody."),
    ("bitcoin-cash", "Bitcoin Cash", "BCH", "a Bitcoin-family UTXO chain", "Send and receive BCH with low fees and buy it with a card."),
    ("block", "Blockle", "BLOCK", "the native post-quantum layer-1", "Hold BLOCK — secured end-to-end by post-quantum ML-DSA signatures — launch BLOCK-20 tokens and provide liquidity."),
];

const CHIP_CSS: &str = "display:inline-block;padding:6px 13px;border:1px solid #3a3a4a;border-radius:999px;text-decoration:none;font-weight:600;font-size:.92rem";

fn chains_index_html(current: &str) -> String {
    let mut s = String::from(r#"<h2>One wallet for every chain</h2><p class="sub">Blockle holds all of these from a single post-quantum seed — tap any to learn more:</p><div style="display:flex;flex-wrap:wrap;gap:.55rem;margin:1rem 0 1.5rem">"#);
    for (slug, name, sym, _, _) in WALLET_CHAINS {
        if *slug == current {
            s.push_str(&format!("<span style=\"{CHIP_CSS};border-color:#7c5cff;color:#7c5cff\">{name} ({sym})</span>"));
        } else {
            s.push_str(&format!("<a style=\"{CHIP_CSS}\" href=\"/{slug}-wallet\">{name} ({sym})</a>"));
        }
    }
    s.push_str("</div>");
    s
}

fn page_chain_wallet(slug: &str, name: &str, sym: &str, kind: &str, note: &str) -> String {
    let title = format!("{name} Wallet — Non-Custodial Post-Quantum {sym} Wallet");
    let desc = format!("Blockle is a free, non-custodial {name} ({sym}) wallet with a post-quantum (ML-DSA) master key. Hold, send, receive, swap and buy {sym} alongside Bitcoin, Ethereum, Solana and 15+ chains from one seed — on web, desktop and Android. Your keys, your coins.");
    let canonical = format!("/{slug}-wallet");
    let faq = format!(r##"<script type="application/ld+json">{{"@context":"https://schema.org","@type":"FAQPage","mainEntity":[{{"@type":"Question","name":"Is Blockle a non-custodial {name} wallet?","acceptedAnswer":{{"@type":"Answer","text":"Yes. Your {name} keys are generated and sealed on your own device and never sent to any server. Blockle never takes custody of your {sym}."}}}},{{"@type":"Question","name":"Can I buy {name} ({sym}) with a card in Blockle?","acceptedAnswer":{{"@type":"Answer","text":"Yes, where available. Blockle opens MoonPay's regulated on-ramp so you can buy {sym} with a card or bank; the {sym} is delivered to your own wallet address and Blockle never sees your card details."}}}},{{"@type":"Question","name":"Is my {name} wallet quantum-safe?","acceptedAnswer":{{"@type":"Answer","text":"Your Blockle master key and backup are post-quantum: every chain account, including {name}, is derived from a NIST ML-DSA-44 (FIPS-204) root key. The {sym} assets themselves inherit {name}'s own on-chain cryptography until that network adopts post-quantum signatures."}}}}]}}</script>"##);
    let chains_index = chains_index_html(slug);
    let body = format!(r##"<div class="hero"><span class="eyebrow">{name} wallet</span>
<h1>The <span class="grad">{name}</span> wallet with a post-quantum core.</h1>
<p class="lede">Blockle is a free, non-custodial wallet for {name} ({sym}) — {kind}. {note} All from one seed, protected by a post-quantum (ML-DSA) master key.</p>
<div class="cta"><a class="btn primary" href="/wallet">Open the web wallet</a><a class="btn" href="/releases/latest">Download for desktop</a></div></div>

<h2>Why hold {sym} in Blockle</h2>
<div class="features">
<div class="feature"><b>Non-custodial</b><p>Your {name} private keys never leave your device. Not your keys on a server — your keys on your machine.</p></div>
<div class="feature"><b>Post-quantum root key</b><p>Every account, {name} included, is derived from a NIST ML-DSA-44 (FIPS-204) key, so your master secret and backup are quantum-resistant.</p></div>
<div class="feature"><b>One seed, 15+ chains</b><p>Hold {sym} next to Bitcoin, Ethereum, Solana and more — no separate app per coin.</p></div>
<div class="feature"><b>Buy {sym} with a card</b><p>On-ramp {sym} through MoonPay's regulated flow, delivered straight to your own address.</p></div>
<div class="feature"><b>Swap &amp; bridge</b><p>Trade {sym} for other assets and move value across chains, non-custodially.</p></div>
<div class="feature"><b>Web, desktop &amp; Android</b><p>Use the same {name} wallet in your browser, on Windows/macOS/Linux, or on Android.</p></div>
</div>

{chains_index}

<h2>{name} wallet FAQ</h2>
<h3>Is Blockle a non-custodial {name} wallet?</h3><p>Yes — your {name} keys are generated and sealed on your device and never sent to any server.</p>
<h3>Can I buy {name} with a card?</h3><p>Yes, where available: Blockle opens MoonPay's regulated on-ramp and the {sym} is delivered to your own wallet address.</p>
<h3>Is my {name} wallet quantum-safe?</h3><p>Your Blockle master key and backup are post-quantum (ML-DSA-44); the {sym} assets inherit {name}'s own cryptography until that chain adopts post-quantum signatures.</p>

<div class="cta" style="margin-top:1.5rem"><a class="btn primary" href="/wallet">Open your {name} wallet</a></div>"##);
    page_shell_seo(&title, &desc, &canonical, &faq, body)
}

fn page_wallets_hub() -> String {
    let title = "Crypto Wallets — One Post-Quantum Wallet for Every Chain";
    let desc = "Blockle is a free, non-custodial multichain crypto wallet with a post-quantum (ML-DSA) core. One seed for Bitcoin, Ethereum, Solana, XRP, Cardano, Litecoin, Dogecoin and 15+ chains — buy, swap and self-custody on web, desktop and Android.";
    let body = format!(r##"<div class="hero"><span class="eyebrow">Multichain wallet</span>
<h1>One <span class="grad">post-quantum</span> wallet for every chain.</h1>
<p class="lede">Hold Bitcoin, Ethereum, Solana and 15+ networks from a single, non-custodial seed — with a NIST ML-DSA post-quantum master key, card on-ramps, cross-chain swaps and AI trading bots.</p>
<div class="cta"><a class="btn primary" href="/wallet">Open the wallet</a><a class="btn" href="/releases/latest">Download for desktop</a></div></div>
{index}"##, index = chains_index_html(""));
    page_shell_seo(title, desc, "/wallets", "", body)
}

fn page_games_hub() -> String {
    let title = "Blockle Game Hub — The Crypto-Native PC Game Store. Keep 90%.";
    let desc = "The Blockle Game Hub is a desktop game store that takes 10%, not 30% — buy PC games (Windows, macOS, Linux) with crypto, own your games and in-game items as NFTs in your own wallet, and on-ramp or cash out with built-in MoonPay. Developers keep 90% of every sale, get paid on-chain, and submit for free. A store built on self-custody, not lock-in.";
    // Category chips — Blockle featured, then the chains the wallet already holds
    // assets on; more light up as games arrive (labels, not dead links yet).
    let mut cats = String::from(r#"<div style="display:flex;flex-wrap:wrap;gap:.55rem;margin:1rem 0 1.5rem"><span style="display:inline-block;padding:7px 15px;border:1px solid #7c5cff;color:#7c5cff;border-radius:999px;font-weight:700">Blockle (featured)</span>"#);
    for c in ["Ethereum", "Solana", "BNB", "Polygon", "Avalanche", "Tron", "TON", "Bitcoin"] {
        cats.push_str(&format!("<span style=\"{CHIP_CSS}\">{c}</span>"));
    }
    cats.push_str("<span style=\"display:inline-block;padding:7px 15px;border:1px dashed #555;border-radius:999px;color:#888\">more chains soon</span></div>");
    let body = format!(r##"<div class="hero"><span class="eyebrow">The crypto-native PC game store</span>
<h1>Own your games. <span class="grad">Keep 90%.</span></h1>
<p class="lede">The Blockle Game Hub is a desktop game store that takes <b>10%, not 30%</b>. Buy PC games (Windows, macOS, Linux) with crypto, own your games and in-game items as NFTs in your own wallet, and on-ramp or cash out with built-in MoonPay — all inside the Blockle wallet, focused around play. A store built on self-custody, not lock-in.</p>
<div class="cta"><a class="btn primary" href="/wallet">Get the desktop hub</a><a class="btn" href="/games/submit">Submit your game — free, keep 90%</a></div></div>

<h2>Why the Blockle Game Hub</h2>
<div class="features">
<div class="feature"><b>A store that takes 10%, not 30%</b><p>Developers keep <b>90%</b> of every sale and get paid on-chain — the opposite of the industry's 70/30 split.</p></div>
<div class="feature"><b>Buy games with crypto</b><p>Pay for games straight from your wallet in crypto — no card required, no separate store account. Free games just install.</p></div>
<div class="feature"><b>You actually own what you buy</b><p>Your games and their items, characters and skins are yours in a non-custodial wallet — resellable and tradable, not locked to one launcher.</p></div>
<div class="feature"><b>Buy, sell &amp; convert built in</b><p>MoonPay is wired in: on-ramp with a card, cash out to your bank, or convert between coins without leaving the hub.</p></div>
<div class="feature"><b>Install, launch, update — one app</b><p>The hub downloads, verifies and launches native PC games and keeps them updated, like any store client — with your wallet already inside it.</p></div>
<div class="feature"><b>Cross-game item marketplace</b><p>Trade what you earn across titles in the Blockle marketplace; assets can live on any of 15+ chains.</p></div>
</div>

<h2>Own items across every chain</h2>
<p class="sub">Your Blockle wallet already holds assets on 15+ chains, so it's a single login and inventory for your game items no matter which chain a game runs on.</p>
{cats}

<h2>Built for developers</h2>
<p class="sub">Submitting is free, and you keep <b>90%</b> of every sale paid out on-chain. Integrate wallet login, crypto checkout and NFT items with the Blockle Unity SDK, package and screen your build with the <code>blockle-game</code> CLI, and compete in BLOCK-funded tournaments (coming soon).</p>
<div class="cta"><a class="btn primary" href="/games/submit">Submit your game</a></div>"##);
    page_shell_seo(title, desc, "/games", "", body)
}

fn page_games_submit() -> String {
    let title = "Submit Your PC Game to the Blockle Game Hub — Free, Keep 90%";
    let desc = "Submit your desktop PC game (Windows, macOS, Linux) to the Blockle Game Hub — the crypto-native store that takes 10%, not 30%. Submitting is free, you keep 90% of every sale paid out on-chain, and listed games compete for BLOCK prizes. Package and submit with one command using the blockle-game CLI (cargo install), which auto-screens your build for malicious code and completeness before human review.";
    let body = String::from(r##"<div class="hero"><span class="eyebrow">Game developers</span>
<h1>Submit your PC game. <span class="grad">Keep 90%.</span></h1>
<p class="lede">Put your desktop game (Windows, macOS, Linux) in front of players who sign in with one wallet, buy with crypto, and own what they buy. <b>Submitting is free</b>, and you keep <b>90%</b> of every sale — paid out on-chain, the opposite of the industry's 70/30. We integrate wallet login, crypto checkout and NFT items for you, and your game becomes eligible for BLOCK-funded prize competitions.</p>
<div class="cta"><a class="btn primary" href="https://discord.gg/tx4MfyD9Vu">Apply on Discord</a><a class="btn" href="/contact">Contact us</a></div></div>

<h2>What you get</h2>
<div class="features">
<div class="feature"><b>Free to submit</b><p>No listing fee. Package your build and send it in — the only cost is building a good game.</p></div>
<div class="feature"><b>Keep 90% on paid games</b><p>Price your game in crypto and keep 90% of every purchase; Blockle takes 10% to run the hub, payments and competitions.</p></div>
<div class="feature"><b>Free integration</b><p>You build the game; we wire up wallet login, crypto checkout, on-chain currency, BLOCK-721 game assets and the marketplace for you.</p></div>
<div class="feature"><b>BLOCK prize competitions</b><p>Listed games are eligible for BLOCK-funded tournaments and leaderboards — a prize pool that brings players to your game (rolling out soon).</p></div>
</div>

<h2>Submit from the command line</h2>
<p class="sub">The <code>blockle-game</code> CLI packages your build and runs the same automated checks our pipeline does <i>before</i> a human ever looks — a malicious-code scan, a completeness and manifest check, and a size/format pass — so most of review is done the moment you submit.</p>
<pre style="background:#12121a;border:1px solid #2a2a3a;border-radius:10px;padding:14px 16px;overflow-x:auto"><code>cargo install blockle-game
blockle-game init          # scaffold blockle.toml for your game
blockle-game check ./build # run the automated pre-review checks locally
blockle-game submit ./build</code></pre>

<h2>How it works</h2>
<ol>
<li><b>Build</b> a desktop game (Windows/macOS/Linux) with the Blockle Unity SDK, or any engine — read balance, award and mint NFT items, take crypto payment, list assets.</li>
<li><b>Check &amp; submit</b> with <code>blockle-game</code> — it auto-screens your build for malicious code and completeness, then uploads it. Submitting is free.</li>
<li><b>Human review</b> — a short quality + originality pass on top of what the automated checks already cleared.</li>
<li><b>Go live</b> — your game joins the desktop hub, your 90% revenue share starts, and you enter the competition rotation.</li>
</ol>

<h2>FAQ</h2>
<h3>How much does it cost to submit?</h3><p>Nothing — submission is free. Blockle only earns when your game does: a 10% cut of paid-game purchases, so you keep 90%.</p>
<h3>What do the automated checks look for?</h3><p>Known-malicious patterns and dangerous permissions, a completeness and manifest check (required entry points, metadata, icons), and size/format validation. They run locally via <code>blockle-game check</code> and again on submission, before human review.</p>
<h3>Who owns the game?</h3><p>You do. A short submission agreement covers how Blockle hosts and runs it, the 90/10 split, and removal terms.</p>
<h3>Are there BLOCK rewards?</h3><p>Yes — we run BLOCK-funded competitions and leaderboards; listed games and their players are eligible as that program rolls out.</p>
<h3>What tech can I use?</h3><p>Any engine that ships a native desktop build for Windows, macOS or Linux. The Blockle Unity SDK is a thin layer you call for wallet login, crypto payment and on-chain assets; non-Unity games integrate the same wallet deep-link flow.</p>
<div class="cta" style="margin-top:1.5rem"><a class="btn primary" href="https://discord.gg/tx4MfyD9Vu">Apply on Discord</a></div>"##);
    page_shell_seo(title, desc, "/games/submit", "", body)
}

fn page_post_quantum() -> String {
    let head = r##"<script type="application/ld+json">{"@context":"https://schema.org","@type":"FAQPage","mainEntity":[{"@type":"Question","name":"What is a post-quantum wallet?","acceptedAnswer":{"@type":"Answer","text":"A post-quantum wallet authenticates with signature algorithms believed to resist attacks by large quantum computers. Blockle uses NIST ML-DSA-44 (FIPS-204), a standardized lattice signature, for its native layer-1 (BLOCK) — so your Blockle identity, keys and backup are quantum-resistant."}},{"@type":"Question","name":"Are my Bitcoin, Ethereum and Solana funds post-quantum in Blockle?","acceptedAnswer":{"@type":"Answer","text":"No wallet can make them so. Those assets are secured on-chain by each network's own classical signatures (secp256k1, ed25519), which are quantum-vulnerable until those chains adopt post-quantum signatures. In Blockle, every external-chain account is derived from your post-quantum root key, so your master key and backup are quantum-resistant and a compromise of one chain key can't be pivoted to the others — but the on-chain assets inherit each chain's cryptography."}},{"@type":"Question","name":"Why does post-quantum security matter now?","acceptedAnswer":{"@type":"Answer","text":"A chain that settles value for decades must not rest on signatures a future quantum computer could forge. Harvest-now-decrypt-later means exposed public keys can be recorded today and attacked later, so building the quantum-resistant root in from day one is the conservative choice."}}]}</script>"##;
    let body = r##"<div class="hero"><span class="eyebrow">Post-quantum security</span>
<h1>A <span class="grad">post-quantum</span> crypto wallet.</h1>
<p class="lede">Blockle's layer-1 is authenticated with NIST's standardized post-quantum signature — ML-DSA-44 (FIPS-204) — and every chain in your multichain wallet is derived from that quantum-resistant root. Your keys, your device, no overclaim.</p>
<div class="cta"><a class="btn primary" href="/wallet">Open the wallet</a><a class="btn" href="/whitepaper.pdf">Read the whitepaper</a></div></div>

<h2>Why post-quantum</h2>
<p class="sub">Today's blockchains sign with elliptic-curve cryptography (secp256k1, ed25519). A sufficiently large quantum computer running Shor's algorithm could recover private keys from exposed public keys — and public keys are exposed on nearly every chain the moment you transact. "Harvest now, decrypt later" means that risk is forward-dated: data recorded today can be attacked once the hardware exists. A chain meant to hold value for decades should not rest on that assumption.</p>

<h2>How Blockle does it</h2>
<div class="features">
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="5" y="10.5" width="14" height="10" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 10.5V7.4a4 4 0 018 0v3.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 14v3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>ML-DSA-44 (FIPS-204)</b><p>The native BLOCK layer-1 signs every transaction with NIST's standardized module-lattice signature — quantum-resistant end to end. Addresses are bech32m <span class="mono">block1…</span>.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 20.5v-7.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 13c0-3.3-2.2-5.4-5.5-5.4C6.1 10.9 8.4 13 12 13z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M12 11.5c0-2.8 2-4.8 5.2-4.8C17.5 9.6 15.3 11.5 12 11.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg></div><b>Post-quantum root key</b><p>Your whole multichain wallet is derived from your ML-DSA key via a one-way (SHA-256) derivation, so your master secret and backup are quantum-resistant.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="8.5" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M15.2 8.8l-1.9 4.5-4.5 1.9 1.9-4.5z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><circle cx="12" cy="12" r="0.9" fill="currentColor"/></svg></div><b>Isolated by design</b><p>Because each chain's key is one-way-derived from the root, a break of one classical chain key can't be pivoted to recover the root or your other chains.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="4.5" width="17" height="11.5" rx="1.8" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 19.5h8M12 16v3.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>Keys on your device</b><p>Keys are generated and sealed locally and never sent to any server or model. Non-custodial, always.</p></div>
</div>

<h2>The honest part</h2>
<div class="note">Blockle cannot make Bitcoin, Ethereum or Solana post-quantum — those assets are secured on-chain by each network's own classical signatures until those chains adopt post-quantum cryptography. What Blockle does is the one thing a wallet can: a post-quantum native chain, a post-quantum root key and backup, and post-quantum-derived accounts everywhere else. We won't claim more than that.</div>

<h2>FAQ</h2>
<h3>Is Blockle a post-quantum wallet?</h3>
<p class="sub">Yes for its own chain (BLOCK, ML-DSA-44) and for your master key and backup. Assets on other chains stay secured by those chains' cryptography.</p>
<h3>Which chains does the wallet hold?</h3>
<p class="sub">One seed holds BLOCK and BLOCK-20 tokens plus Bitcoin, Ethereum and EVM networks, Solana, Litecoin and Dogecoin — with cross-chain swaps and NFTs.</p>
<p class="sub" style="margin-top:22px"><a href="/security" style="color:var(--accent)">The full security model &rarr;</a> &middot; <a href="/wallet" style="color:var(--accent)">Open the wallet &rarr;</a></p>"##.to_string();
    page_shell_seo(
        "Post-Quantum Crypto Wallet (ML-DSA)",
        "Blockle is a post-quantum crypto wallet: its layer-1 signs with NIST ML-DSA-44 (FIPS-204) and your whole multichain wallet is derived from that quantum-resistant root. Hold Bitcoin, Ethereum, Solana and BLOCK from one seed, non-custodially.",
        "/post-quantum",
        head,
        body,
    )
}

fn page_security() -> String {
    let body = r##"<div class="hero"><span class="eyebrow">Security model</span>
<h1>Security you can <span class="grad">verify</span>.</h1>
<p class="lede">Non-custodial by construction, post-quantum at the root, open-source, and honest about its limits. Here is exactly how Blockle protects your assets — and what it does not claim.</p>
<div class="cta"><a class="btn primary" href="/wallet">Open the wallet</a><a class="btn" href="/post-quantum">Post-quantum details</a></div></div>

<h2>Self-custody, always</h2>
<p class="sub">Private keys are generated and encrypted on your device and never sent to our servers or any AI model. A lapsed subscription or a dead server never traps your funds. The native AMM and the wallet never take custody of your coins — you sign every transaction yourself.</p>

<h2>What protects you</h2>
<div class="features">
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="5" y="10.5" width="14" height="10" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 10.5V7.4a4 4 0 018 0v3.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 14v3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>Post-quantum root</b><p>BLOCK is signed with ML-DSA-44 (FIPS-204); your master key and backup are quantum-resistant. <a href="/post-quantum" style="color:var(--accent)">Details →</a></p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3l7 2.4v5.8c0 4.6-3 7.7-7 9.3-4-1.6-7-4.7-7-9.3V5.4z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg></div><b>Transaction preview &amp; scam gate</b><p>Every send and dApp request is inspected and explained before you sign, with warnings for approvals, unknown spenders and suspicious targets.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M5 19l1-4.2L16 4.8l3.2 3.2L9 18.2z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M14 6.8l3.2 3.2" fill="none" stroke="currentColor" stroke-width="1.75"/></svg></div><b>One signer, one gate</b><p>The AI agent and bots can only propose — every state-changing action passes through a single, non-bypassable approval you control.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 5.2A2.2 2.2 0 016.2 3H19v15.5H6.2A2.2 2.2 0 004 20.7z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/><path d="M4 18.5A2.2 2.2 0 016.2 16.3H19" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg></div><b>Open source</b><p>The protocol and crates are public (crates.io + GitHub). Displayed stats come from live nodes; operator-reported figures are labeled as such — no fabricated metrics.</p></div>
</div>

<h2>What we don't claim</h2>
<div class="note">Assets on Bitcoin, Ethereum and Solana are secured by those networks' own (classical) cryptography and are not post-quantum — no wallet can change that. A hot wallet in the browser is convenient but less isolated than the desktop or extension builds; for large balances, use those. We say what is true and label the rest.</div>

<p class="sub" style="margin-top:22px"><a href="/post-quantum" style="color:var(--accent)">Post-quantum security &rarr;</a> &middot; <a href="https://github.com/blocklechain/blockle" style="color:var(--accent)">Source on GitHub &rarr;</a> &middot; <a href="/wallet" style="color:var(--accent)">Open the wallet &rarr;</a></p>"##.to_string();
    page_shell_seo(
        "Security &amp; Self-Custody",
        "How Blockle secures your crypto: non-custodial on-device keys, a post-quantum (ML-DSA) root, transaction preview and scam-gate, a single approval gate for AI/bots, and open source — with an honest account of what it does not claim.",
        "/security",
        "",
        body,
    )
}

fn page_traders() -> String {
    let head = r##"<style>
#traders{max-width:720px;margin:0 auto}
#traders .thead h2{margin:0 0 4px}#traders .thead p{color:var(--faint);font-size:14px;margin:0 0 18px}
#traders .back{color:var(--accent);font-size:13px;text-decoration:none;display:inline-block;margin-bottom:10px}
#traders .tlist{display:flex;flex-direction:column;gap:8px}
#traders .trow{display:grid;grid-template-columns:30px 1fr auto;align-items:center;gap:12px;padding:12px 14px;background:var(--surface);border:1px solid var(--line);border-radius:12px;text-decoration:none;color:inherit;transition:border-color .15s}
#traders .trow:hover{border-color:var(--accent)}
#traders .rk{font-family:var(--mono);color:var(--faint);text-align:center}
#traders .who{font-weight:600}#traders .who small,#traders .bnm small{display:block;font-weight:400;color:var(--faint);font-size:11px;font-family:var(--mono)}
#traders .ret{font-family:var(--mono);font-weight:700;text-align:right;font-variant-numeric:tabular-nums}
#traders .ret small{display:block;font-weight:400;font-size:10.5px;color:var(--faint)}
#traders .up{color:var(--gain)}#traders .down{color:var(--loss)}
#traders .brow{display:grid;grid-template-columns:1fr auto auto;align-items:center;gap:12px;padding:11px 14px;background:var(--surface);border:1px solid var(--line);border-radius:12px}
#traders .bnm{font-weight:600}
#traders .copy{border:1px solid var(--accent);color:var(--accent);font-size:12px;font-weight:600;padding:6px 13px;border-radius:999px;text-decoration:none}
#traders .copy:hover{background:var(--accent);color:#fff}
#traders .empty,#traders .tload{color:var(--faint);text-align:center;padding:30px 0}
</style>"##;
    let body = r##"<div class="hero" style="padding-bottom:10px"><span class="eyebrow">Social trading</span>
<h1>Top <span class="grad">traders</span>.</h1>
<p class="lede">The best bot strategies on Blockle, ranked by real paper P&amp;L — play money, so it's an honest public board, not a claim of real returns. Found one you like? <b>Copy its config</b> into your own wallet in one click; your keys and safety gate still apply.</p></div>
<div id="traders" data-api="/account/api" data-wallet="/wallet"></div>
<p class="disclaim" style="max-width:720px;margin:20px auto 0">Rankings are paper-trading (play-money) results on a shared simulator — not real-money performance, not a forecast, not investment advice. Copying a strategy copies its configuration only; you sign every trade yourself.</p>
<script src="/traders.js?v=20261104a"></script>"##.to_string();
    page_shell_seo(
        "Top Traders — Social Trading Leaderboard",
        "The top Blockle bot strategies ranked by real paper-trading P&amp;L (play money). Browse trader profiles and copy any strategy's config into your own non-custodial wallet in one click.",
        "/traders",
        head,
        body,
    )
}

fn page_tokenomics() -> String {
    let body = r##"<h1>BLOCK tokenomics</h1>
<p class="sub">Fixed supply, Bitcoin-style emission, no inflation surprises. BLOCK is mined across every merge-mining lane &mdash; there is no separate issuance.</p>
<div class="tkgrid">
  <div class="tkcard"><div class="k">Max supply</div><div class="v">21,210,000</div><div class="s">21,000,000 mined + 210,000 premine</div></div>
  <div class="tkcard"><div class="k">Mined so far (live)</div><div class="v mono" id="tk-mined">&mdash;</div><div class="s" id="tk-pct">of the mining cap</div></div>
  <div class="tkcard"><div class="k">Block subsidy</div><div class="v">50 &rarr; &frac12;</div><div class="s">halves every 210,000 blocks</div></div>
  <div class="tkcard"><div class="k">Smallest unit</div><div class="v">1e-8</div><div class="s">1 BLOCK = 100,000,000 base units</div></div>
</div>
<h2 class="sh">Emission schedule</h2>
<p class="pp">Identical to Bitcoin's curve: the block subsidy starts at 50 BLOCK and halves every 210,000 blocks, so ~21,000,000 BLOCK are ever mined. The geometric total converges &mdash; the last satoshis are mined deep into the next century.</p>
<div style="overflow-x:auto"><table class="stbl"><thead><tr><th>Epoch</th><th>Blocks</th><th>Subsidy</th><th>BLOCK minted this epoch</th></tr></thead><tbody>
<tr><td>1</td><td class="mono">1 &ndash; 210,000</td><td class="mono">50</td><td class="mono">10,500,000</td></tr>
<tr><td>2</td><td class="mono">210,001 &ndash; 420,000</td><td class="mono">25</td><td class="mono">5,250,000</td></tr>
<tr><td>3</td><td class="mono">420,001 &ndash; 630,000</td><td class="mono">12.5</td><td class="mono">2,625,000</td></tr>
<tr><td>4</td><td class="mono">630,001 &ndash; 840,000</td><td class="mono">6.25</td><td class="mono">1,312,500</td></tr>
<tr><td>&hellip;</td><td class="mono">&hellip;</td><td class="mono">&frac12; each epoch</td><td class="mono">&rarr; 0</td></tr>
</tbody></table></div>
<h2 class="sh">Distribution</h2>
<div class="tkbars">
  <div class="tkbar"><div class="lbl"><span>Mined by proof-of-work</span><span class="mono">~99.0%</span></div><div class="track"><div class="fill" style="width:99%"></div></div></div>
  <div class="tkbar"><div class="lbl"><span>Genesis premine</span><span class="mono">~1.0%</span></div><div class="track"><div class="fill alt" style="width:4%"></div></div></div>
</div>
<p class="pp">The <b>210,000 BLOCK premine</b> is ~1% of the mining cap &mdash; a one-time genesis allocation for development, liquidity and ecosystem bootstrapping. Everything else is earned by miners across the merge-mining lanes.</p>
<h2 class="sh">Why fixed supply matters here</h2>
<p class="pp">Because the cap is hard, BLOCK used as "gold" across the ecosystem &mdash; tips between people and fees on the <a href="/dex" style="color:var(--accent)">DEX</a> &mdash; moves <b>circulating</b> BLOCK. Nothing is minted to pay for it.</p>
<p class="sub" style="margin-top:22px"><a href="/stats" style="color:var(--accent)">Live network stats &rarr;</a> &middot; <a href="/guide" style="color:var(--accent)">What is Blockle? &rarr;</a></p>
<style>
.tkgrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:14px;margin:18px 0 8px}
.tkcard{background:var(--surface);border:1px solid var(--border);border-radius:14px;padding:16px 18px}
.tkcard .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}
.tkcard .v{font-size:28px;font-weight:800;margin:6px 0 2px;color:var(--ink)}
.tkcard .s{font-size:12px;color:var(--muted)}
.sh{font-size:18px;margin:28px 0 10px}
.pp{color:var(--ink2);max-width:70ch;line-height:1.7}
.tkbars{margin:10px 0 6px;max-width:560px}
.tkbar{margin:12px 0}
.tkbar .lbl{display:flex;justify-content:space-between;font-size:13px;color:var(--ink2);margin-bottom:5px}
.tkbar .track{height:10px;background:var(--border);border-radius:6px;overflow:hidden}
.tkbar .fill{height:100%;background:linear-gradient(90deg,#4d8bff,#7db0ff);border-radius:6px}
.tkbar .fill.alt{background:linear-gradient(90deg,#f5b945,#ffd77a)}
.stbl{width:100%;border-collapse:collapse;font-size:14px}
.stbl th{text-align:left;color:var(--muted);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.05em;padding:8px 10px;border-bottom:1px solid var(--border)}
.stbl td{padding:9px 10px;border-bottom:1px solid var(--border);color:var(--ink2)}
</style>
<script>
(function(){
  function minted(h){var sub=50,epoch=210000,total=0,left=h;while(left>0&&sub>=1e-8){var n=Math.min(left,epoch);total+=n*sub;left-=n;sub/=2;}return total+210000;}
  async function go(){try{var r=await fetch('/api/chain',{cache:'no-store'});if(!r.ok)return;var j=await r.json();var b=j.blocks||[];if(!b.length)return;var h=b[0].height;var minedPow=minted(h)-210000;var el=document.getElementById('tk-mined');if(el)el.textContent=Math.round(minted(h)).toLocaleString('en-US');var p=document.getElementById('tk-pct');if(p)p.textContent=(minedPow/21000000*100).toFixed(2)+'% of the 21M mining cap';}catch(e){}}
  go();
})();
</script>"##.to_string();
    page_shell_seo(
        "Tokenomics",
        "BLOCK tokenomics — 21,210,000 fixed max supply, 50-BLOCK subsidy halving every 210,000 blocks, 210,000 premine, mined across merge-mining lanes.",
        "/tokenomics",
        "",
        body,
    )
}

fn page_roadmap() -> String {
    let body = r##"<h1>Roadmap</h1>
<p class="sub">Where Blockle is and where it's going. Shipped means live in production today.</p>
<div class="rmcol">
  <div class="rmphase shipped"><div class="rmtag">Shipped</div>
    <ul class="rml">
      <li><b>Post-quantum layer-1</b> &mdash; ML-DSA-44 (FIPS-204) signatures, bech32m <span class="mono">block1&hellip;</span> addresses, 50-BLOCK subsidy.</li>
      <li><b>Universal merge-mining</b> &mdash; one aux chain mined across SHA-256d, Scrypt, X11, Equihash and more; live pools for the majors.</li>
      <li><b>Non-custodial wallets</b> &mdash; Qt desktop, Flutter mobile and a browser extension; one seed across BTC/ETH/SOL/BLOCK/LTC/DOGE.</li>
      <li><b>BLOCK-20 tokens + native AMM DEX</b> &mdash; constant-product, 0.30% fee, one-week LP lock.</li>
      <li><b>AI trading bots</b> &mdash; DCA / grid / SmartTrade / signal + autopilot, paper-first, behind one safety gate.</li>
      <li><b>Accounts</b> &mdash; one post-quantum account across the wallet and site; non-custodial, 2FA, zero-knowledge encrypted backup.</li>
      <li><b>Self-hosted AI agent</b> &mdash; keyless hosted agent gateway so the in-wallet bot needs no API key.</li>
    </ul>
  </div>
  <div class="rmphase wip"><div class="rmtag">In progress</div>
    <ul class="rml">
      <li>Every synced parent-chain node promoted to a live pool with BLOCK aux.</li>
      <li>Dogecoin full-indexed node + Esplora shim wired into the wallet.</li>
      <li>Self-hosted mail + deliverability (DNS/rDNS) for account email.</li>
    </ul>
  </div>
  <div class="rmphase next"><div class="rmtag">Planned</div>
    <ul class="rml">
      <li>On-chain governance &amp; staking for BLOCK holders.</li>
      <li>Mobile app-store releases (iOS / Play) alongside the sideload builds.</li>
      <li>Deeper NFT tooling and a marketplace surface.</li>
      <li>More first-party chains and fiat on-ramps.</li>
    </ul>
  </div>
</div>
<p class="sub" style="margin-top:22px">Build with us &middot; <a href="https://github.com/blocklechain/blockle" style="color:var(--accent)">GitHub</a> &middot; <a href="https://discord.gg/tx4MfyD9Vu" style="color:var(--accent)">Discord</a> &middot; <a href="/developers" style="color:var(--accent)">Developers</a></p>
<style>
.rmcol{display:flex;flex-direction:column;gap:16px;margin-top:18px;max-width:820px}
.rmphase{border:1px solid var(--border);border-left-width:3px;border-radius:12px;background:var(--surface);padding:16px 20px}
.rmphase.shipped{border-left-color:#2fc08a}
.rmphase.wip{border-left-color:#f5b945}
.rmphase.next{border-left-color:#4d8bff}
.rmtag{font-size:12px;text-transform:uppercase;letter-spacing:.08em;font-weight:700;margin-bottom:8px}
.rmphase.shipped .rmtag{color:#2fc08a}.rmphase.wip .rmtag{color:#f5b945}.rmphase.next .rmtag{color:#4d8bff}
.rml{margin:0;padding-left:20px;color:var(--ink2);line-height:1.85}
.rml b{color:var(--ink)}
</style>"##.to_string();
    page_shell_seo(
        "Roadmap",
        "The Blockle roadmap — what's shipped (post-quantum L1, merge mining, wallets, exchange, DEX, bots, social, WORLD) and what's next (governance, staking, NFTs).",
        "/roadmap",
        "",
        body,
    )
}

fn page_stats() -> String {
    let body = r##"<h1>Network stats</h1>
<p class="sub">Live from the BLOCK mainnet node &mdash; auto-refreshing every 15s.</p>
<div class="sgrid">
  <div class="scard big"><div class="k">Block height</div><div class="v mono" id="s-height">&mdash;</div><div class="s">post-quantum L1 &middot; 600s target</div></div>
  <div class="scard"><div class="k">Mining lanes active</div><div class="v mono" id="s-lanes">&mdash;</div></div>
  <div class="scard"><div class="k">Avg block time</div><div class="v mono" id="s-time">&mdash;</div></div>
  <div class="scard"><div class="k">Blocks (last hour)</div><div class="v mono" id="s-hour">&mdash;</div></div>
</div>
<h2 class="sh">Mining lanes</h2>
<table class="stbl"><thead><tr><th>Lane / algorithm</th><th>Latest height</th><th>Difficulty</th><th>Last block</th></tr></thead><tbody id="s-lanetbl"><tr><td colspan="4" class="mut">loading&hellip;</td></tr></tbody></table>
<h2 class="sh">Recent blocks</h2>
<div style="overflow-x:auto"><table class="stbl"><thead><tr><th>Height</th><th>Lane</th><th>Miner</th><th>Txs</th><th>Reward</th><th>Time</th></tr></thead><tbody id="s-blocks"><tr><td colspan="6" class="mut">loading&hellip;</td></tr></tbody></table></div>
<style>
.sgrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px;margin:18px 0}
.scard{background:var(--surface);border:1px solid var(--border);border-radius:14px;padding:16px 18px}
.scard.big{grid-column:span 2;min-width:260px}
.scard .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}
.scard .v{font-size:30px;font-weight:800;margin:6px 0 2px;color:var(--ink)}
.scard.big .v{font-size:44px}
.scard .s{font-size:12px;color:var(--muted)}
.sh{font-size:17px;margin:26px 0 10px}
.stbl{width:100%;border-collapse:collapse;font-size:14px}
.stbl th{text-align:left;color:var(--muted);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.05em;padding:8px 10px;border-bottom:1px solid var(--border)}
.stbl td{padding:9px 10px;border-bottom:1px solid var(--border);color:var(--ink2)}
.stbl td.mut{color:var(--muted)}
.stbl tr:hover td{background:#12161e}
.stbl a{color:#4d8bff}
</style>
<script>
(function(){
  var fmt=function(n){return Number(n).toLocaleString('en-US');};
  function esc(s){return String(s).replace(/[&<>]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;'}[c];});}
  function rel(ts){var s=Math.max(0,Math.floor(Date.now()/1000)-ts);if(s<60)return s+'s ago';if(s<3600)return Math.floor(s/60)+'m ago';return Math.floor(s/3600)+'h ago';}
  function addr(a){a=String(a||'');return a.length>16?a.slice(0,10)+'&hellip;'+a.slice(-5):a;}
  function diff(d){d=Number(d);if(d>=1e12)return(d/1e12).toFixed(2)+'T';if(d>=1e9)return(d/1e9).toFixed(2)+'G';if(d>=1e6)return(d/1e6).toFixed(2)+'M';if(d>=1e3)return(d/1e3).toFixed(2)+'k';return d.toFixed(2);}
  var set=function(id,v){var e=document.getElementById(id);if(e)e.textContent=v;};
  async function tick(){
    try{
      var r=await fetch('/api/chain',{cache:'no-store'});if(!r.ok)return;var j=await r.json();var b=j.blocks||[];if(!b.length)return;
      var top=b[0];
      set('s-height','#'+fmt(top.height));
      var lanes={};b.forEach(function(x){if(!x.lane)return;var l=lanes[x.lane];if(!l||x.height>l.height)lanes[x.lane]={height:x.height,difficulty:x.difficulty,time:x.time};});
      var keys=Object.keys(lanes).sort(function(a,c){return lanes[c].height-lanes[a].height;});
      set('s-lanes',keys.length);
      var n=Math.min(20,b.length-1),dt=0,c=0;for(var i=0;i<n;i++){var d=b[i].time-b[i+1].time;if(d>0&&d<36000){dt+=d;c++;}}
      var avg=c?Math.round(dt/c):0;set('s-time',avg?(avg>=60?(Math.round(avg/6)/10)+'m':avg+'s'):'—');
      var hourAgo=Math.floor(Date.now()/1000)-3600,inHour=b.filter(function(x){return x.time>=hourAgo;}).length;
      set('s-hour',b.length>inHour?fmt(inHour):fmt(inHour)+'+');
      document.getElementById('s-lanetbl').innerHTML=keys.map(function(k){var l=lanes[k];return '<tr><td><b>'+esc(k)+'</b></td><td class="mono">#'+fmt(l.height)+'</td><td class="mono">'+diff(l.difficulty)+'</td><td>'+rel(l.time)+'</td></tr>';}).join('');
      document.getElementById('s-blocks').innerHTML=b.slice(0,25).map(function(x){return '<tr><td class="mono"><a href="/explorer/block/'+x.height+'">#'+fmt(x.height)+'</a></td><td>'+esc(x.lane||'')+'</td><td class="mono">'+addr(x.miner)+'</td><td>'+(x.txs||0)+'</td><td class="mono">'+(Number(x.reward)/1e8)+' BLOCK</td><td>'+rel(x.time)+'</td></tr>';}).join('');
    }catch(e){}
  }
  tick();setInterval(tick,15000);
})();
</script>"##.to_string();
    page_shell_seo(
        "Network stats",
        "Live BLOCK network statistics — block height, mining lanes, difficulty and recent blocks on the post-quantum Blockle layer-1.",
        "/stats",
        "",
        body,
    )
}

fn page_home() -> String {
    // Standalone "Instrument" landing — self-custody trading super-app. Served raw
    // (its own doc/CSS/JS), not the pool-directory shell. Mining/network content
    // lives at /network; every existing page is linked from the nav + footer.
    r##"<!doctype html><html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Blockle — Post-Quantum Multichain Crypto Wallet &amp; Self-Custody Trading</title>
<meta name="description" content="Blockle is a non-custodial multichain crypto wallet with a post-quantum (ML-DSA) core. Hold Bitcoin, Ethereum, Solana, BLOCK and tokens from one seed, swap cross-chain non-custodially, and run AI trading bots on your command. Your keys, your desk.">
<meta name="keywords" content="post-quantum wallet, multichain crypto wallet, non-custodial wallet, Bitcoin Ethereum Solana wallet, ML-DSA, quantum-resistant crypto, cross-chain exchange, AI trading bot, self-custody, BLOCK, Blockle">
<meta name="robots" content="index,follow,max-image-preview:large">
<link rel="canonical" href="https://blockle.org/">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Blockle">
<meta property="og:title" content="Blockle — Post-Quantum Multichain Crypto Wallet">
<meta property="og:description" content="A non-custodial multichain wallet with a post-quantum (ML-DSA) core — Bitcoin, Ethereum, Solana, BLOCK and tokens from one seed, cross-chain swaps, and AI trading bots. Your keys, your desk.">
<meta property="og:url" content="https://blockle.org/">
<meta property="og:image" content="https://blockle.org/logo.png">
<meta property="og:image:alt" content="Blockle — post-quantum multichain wallet">
<meta property="og:locale" content="en_US">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="Blockle — Post-Quantum Multichain Crypto Wallet">
<meta name="twitter:description" content="Non-custodial multichain wallet with a post-quantum (ML-DSA) core, cross-chain swaps, and AI trading bots. Your keys, your desk.">
<meta name="twitter:image" content="https://blockle.org/logo.png">
<link rel="icon" href="/favicon.ico">
<script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"Organization","@id":"https://blockle.org/#org","name":"Blockle","url":"https://blockle.org/","logo":"https://blockle.org/logo.png","sameAs":["https://github.com/blocklechain/blockle","https://discord.gg/tx4MfyD9Vu","https://crates.io/crates/blockle"]},{"@type":"WebSite","@id":"https://blockle.org/#website","name":"Blockle","url":"https://blockle.org/","publisher":{"@id":"https://blockle.org/#org"},"potentialAction":{"@type":"SearchAction","target":{"@type":"EntryPoint","urlTemplate":"https://blockle.org/explorer/search?q={search_term_string}"},"query-input":"required name=search_term_string"}},{"@type":"SoftwareApplication","name":"Blockle Wallet","applicationCategory":"FinanceApplication","operatingSystem":"Web, Windows, macOS, Linux, Android, Chrome","description":"Non-custodial multichain crypto wallet with a post-quantum (ML-DSA) core. Holds Bitcoin, Ethereum and EVM chains, Solana, Litecoin, Dogecoin, BLOCK and tokens from a single seed, with cross-chain swaps and AI trading bots.","offers":{"@type":"Offer","price":"0","priceCurrency":"USD"},"isAccessibleForFree":true,"publisher":{"@id":"https://blockle.org/#org"}},{"@type":"FAQPage","mainEntity":[{"@type":"Question","name":"Is Blockle a post-quantum wallet?","acceptedAnswer":{"@type":"Answer","text":"Blockle's own layer-1 (BLOCK) is post-quantum end to end, using NIST ML-DSA-44 (FIPS-204) signatures, and every external-chain account is derived from that post-quantum root key, so your master key and backup are quantum-resistant. Assets on Bitcoin, Ethereum and Solana are still secured by those networks' own classical signatures (secp256k1/ed25519) until those chains adopt post-quantum signatures — no wallet can change that."}},{"@type":"Question","name":"Which chains does the Blockle wallet support?","acceptedAnswer":{"@type":"Answer","text":"One seed holds BLOCK and BLOCK-20 tokens plus Bitcoin, Ethereum and EVM networks, Solana, Litecoin and Dogecoin, with cross-chain swaps and NFTs."}},{"@type":"Question","name":"Is Blockle non-custodial?","acceptedAnswer":{"@type":"Answer","text":"Yes. Keys are generated and sealed on your device and never sent to any server. The wallet and the native AMM never take custody of your funds."}}]}</script>
<style>
:root{--ground:#0a0d14;--surface:#111725;--surface-2:#0e1420;--line:#1d2535;--text:#e8ebf2;--muted:#8b93a6;--faint:#5a6577;--accent:#4d8bff;--accent-soft:#2a4a8f;--accent-ink:#0a0d14;--gain:#2fc08a;--loss:#ff5d6a;--mono:ui-monospace,"SF Mono","Cascadia Code","Roboto Mono",Menlo,Consolas,monospace;--sans:system-ui,-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;--maxw:1120px}
@media(prefers-color-scheme:light){:root{--ground:#eef1f7;--surface:#fff;--surface-2:#f4f6fb;--line:#dde3ee;--text:#0b0f1a;--muted:#56617a;--faint:#8a93a6;--accent:#2f6bf0;--accent-soft:#c7d7fb;--accent-ink:#fff;--gain:#12a06b;--loss:#e5424f}}
:root[data-theme="dark"]{--ground:#0a0d14;--surface:#111725;--surface-2:#0e1420;--line:#1d2535;--text:#e8ebf2;--muted:#8b93a6;--faint:#5a6577;--accent:#4d8bff;--accent-ink:#0a0d14;--gain:#2fc08a;--loss:#ff5d6a}
:root[data-theme="light"]{--ground:#eef1f7;--surface:#fff;--surface-2:#f4f6fb;--line:#dde3ee;--text:#0b0f1a;--muted:#56617a;--faint:#8a93a6;--accent:#2f6bf0;--accent-ink:#fff;--gain:#12a06b;--loss:#e5424f}
*{box-sizing:border-box}html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--ground);color:var(--text);font-family:var(--sans);line-height:1.55;letter-spacing:-.004em;-webkit-font-smoothing:antialiased;overflow-x:hidden}
a{color:inherit;text-decoration:none}
.wrap{max-width:var(--maxw);margin:0 auto;padding:0 28px}
.mono{font-family:var(--mono);font-variant-numeric:tabular-nums}
.eyebrow{font-family:var(--mono);font-size:11.5px;letter-spacing:.22em;text-transform:uppercase;color:var(--accent);font-weight:600}
.gain{color:var(--gain)}.loss{color:var(--loss)}
header.bar{position:sticky;top:0;z-index:40;background:color-mix(in srgb,var(--ground) 82%,transparent);backdrop-filter:blur(12px);border-bottom:1px solid var(--line)}
.bar .wrap{display:flex;align-items:center;gap:22px;height:60px}
.brand{display:flex;align-items:center;gap:10px;font-weight:800;letter-spacing:-.02em;font-size:17px}
.brand .glyph{width:22px;height:22px;border-radius:6px;background:conic-gradient(from 210deg,var(--accent),#7db0ff 55%,var(--accent));box-shadow:0 0 0 1px color-mix(in srgb,var(--accent) 40%,transparent) inset;flex:none}
.brand .mark{width:24px;height:24px;flex:none;vertical-align:middle;object-fit:contain}
nav.top{display:flex;gap:16px;margin-left:12px;overflow-x:auto;scrollbar-width:none;-webkit-overflow-scrolling:touch;min-width:0}nav.top::-webkit-scrollbar{display:none}nav.top a{font-size:14px;color:var(--muted);font-weight:500;white-space:nowrap;flex:0 0 auto}nav.top a:hover{color:var(--text)}
.bar .spacer{flex:1}
.btn{font:600 14px/1 var(--sans);padding:10px 16px;border-radius:9px;cursor:pointer;border:1px solid transparent;display:inline-flex;align-items:center;gap:8px;transition:transform .12s,background .15s,border-color .15s}
.btn:active{transform:translateY(1px)}
.btn-primary{background:var(--accent);color:var(--accent-ink)}.btn-primary:hover{background:#6ba0ff}
.btn-ghost{background:transparent;color:var(--text);border-color:var(--line);display:none}.btn-ghost:hover{border-color:var(--accent)}
@media(min-width:760px){nav.top{gap:22px;overflow:visible}.bar .btn-ghost{display:inline-flex}}
.hero{position:relative;border-bottom:1px solid var(--line);overflow:hidden}
#candles{position:absolute;inset:0;width:100%;height:100%;z-index:0}
:root[data-theme="light"] #candles{opacity:.32}:root[data-theme="dark"] #candles{opacity:.5}
@media(prefers-color-scheme:light){#candles{opacity:.32}}@media(prefers-color-scheme:dark){#candles{opacity:.5}}
.hero-fade{position:absolute;inset:0;z-index:1;pointer-events:none;background:radial-gradient(120% 90% at 18% 20%,transparent 40%,var(--ground) 82%)}
.hero .wrap{position:relative;z-index:2;display:grid;gap:40px;padding-top:76px;padding-bottom:84px;grid-template-columns:1fr}
@media(min-width:940px){.hero .wrap{grid-template-columns:1.05fr .95fr;align-items:center;padding-top:92px;padding-bottom:104px}}
h1{font-size:clamp(40px,6.4vw,74px);line-height:.98;font-weight:850;letter-spacing:-.03em;margin:18px 0 0;text-wrap:balance}
h1 .thin{color:var(--muted);font-weight:450}
.sub{margin:22px 0 0;font-size:clamp(16px,1.9vw,19px);color:var(--muted);max-width:34em}
.hero-cta{display:flex;flex-wrap:wrap;gap:12px;margin-top:30px;align-items:center}
.hero-auth{margin-top:26px;display:flex;flex-wrap:wrap;gap:10px;max-width:440px}
.hero-auth input{flex:1 1 180px;min-width:0;padding:13px 14px;border-radius:11px;border:1px solid var(--line);background:var(--surface-2);color:var(--text);font:inherit}
.hero-auth input:focus{outline:2px solid var(--accent);outline-offset:1px;border-color:var(--accent)}
.hero-auth .btn-primary{flex:1 1 100%;justify-content:center;padding:13px}
.hero-auth .hs-sub{flex:1 1 100%;font-size:13px;color:var(--muted)}
.hero-auth .hs-msg{flex:1 1 100%;font-size:13px;display:none}
.hero-auth .hs-msg.ok{display:block;color:var(--gain)}.hero-auth .hs-msg.err{display:block;color:var(--loss)}
.micro{font-family:var(--mono);font-size:12px;color:var(--faint);margin-top:16px}.micro b{color:var(--muted);font-weight:600}
.demo{background:var(--surface);border:1px solid var(--line);border-radius:14px;overflow:hidden;box-shadow:0 24px 60px -30px rgba(0,0,0,.6);min-height:300px;display:flex;flex-direction:column}
.demo .dhead{display:flex;align-items:center;gap:8px;padding:12px 15px;border-bottom:1px solid var(--line);font-family:var(--mono);font-size:11.5px;color:var(--faint)}
.dot{width:9px;height:9px;border-radius:50%;background:var(--line)}.demo .dhead .label{margin-left:6px;text-transform:uppercase;letter-spacing:.18em}
.demo .body{padding:18px 18px 20px;flex:1;display:flex;flex-direction:column;gap:14px}
.prompt{display:flex;align-items:flex-start;gap:10px;font-family:var(--mono);font-size:14.5px}.prompt .chev{color:var(--accent);font-weight:700}.prompt .txt{color:var(--text)}
.caret{display:inline-block;width:8px;height:17px;background:var(--accent);margin-left:2px;transform:translateY(3px);animation:blink 1s steps(1) infinite}@keyframes blink{50%{opacity:0}}
.card{border:1px solid var(--line);border-radius:11px;background:var(--surface-2);padding:14px;opacity:0;transform:translateY(8px);transition:opacity .35s,transform .35s}.card.show{opacity:1;transform:none}
.card .row{display:flex;justify-content:space-between;gap:12px;font-family:var(--mono);font-size:13px;padding:3px 0}.card .row .k{color:var(--muted)}.card .row .v{color:var(--text);text-align:right}
.card .ctitle{font-weight:700;font-size:13px;margin-bottom:8px;display:flex;align-items:center;gap:8px}
.pill{font-family:var(--mono);font-size:10.5px;padding:3px 8px;border-radius:999px;letter-spacing:.06em;border:1px solid var(--line);color:var(--muted)}
.hold{margin-top:10px;height:38px;border-radius:9px;border:1px solid var(--accent);color:var(--accent);display:flex;align-items:center;justify-content:center;gap:8px;font:600 13px/1 var(--sans);position:relative;overflow:hidden}
.hold .fill{position:absolute;inset:0;background:var(--accent);width:0}.hold .fill.go{width:100%;transition:width 1.1s linear}.hold .lbl{position:relative;z-index:2;mix-blend-mode:difference;color:#fff}
.answer{font-family:var(--mono);font-size:13px;color:var(--muted);line-height:1.7}.answer .big{color:var(--text);font-size:15px}
section{padding:84px 0;border-bottom:1px solid var(--line)}
.shead{max-width:40em}.shead h2{font-size:clamp(26px,3.6vw,38px);font-weight:800;letter-spacing:-.025em;margin:12px 0 0;text-wrap:balance}.shead p{color:var(--muted);margin:14px 0 0;font-size:17px}
.pillars{display:grid;gap:1px;background:var(--line);border:1px solid var(--line);border-radius:16px;overflow:hidden;margin-top:40px}
@media(min-width:720px){.pillars{grid-template-columns:1fr 1fr}}@media(min-width:980px){.pillars{grid-template-columns:repeat(4,1fr)}}
.pillar{background:var(--surface);padding:26px 22px 28px;display:flex;flex-direction:column;gap:12px;min-height:220px;transition:background .18s}.pillar:hover{background:var(--surface-2)}
.pillar .ico{width:34px;height:34px;color:var(--accent)}.pillar h3{font-size:17px;font-weight:700;margin:4px 0 0}.pillar p{color:var(--muted);font-size:14px;margin:0}
.pillar .tag{margin-top:auto;font-family:var(--mono);font-size:11px;letter-spacing:.14em;text-transform:uppercase;color:var(--faint)}
.trust{display:grid;gap:26px;margin-top:38px}@media(min-width:820px){.trust{grid-template-columns:repeat(3,1fr)}}
.trust .t{border-left:2px solid var(--accent);padding:4px 0 4px 18px}.trust .t h4{margin:0 0 6px;font-size:15.5px;font-weight:700}.trust .t p{margin:0;color:var(--muted);font-size:14px}
.proof{background:var(--surface-2)}
.stats{display:grid;gap:1px;background:var(--line);border:1px solid var(--line);border-radius:14px;overflow:hidden;margin-top:36px}@media(min-width:680px){.stats{grid-template-columns:repeat(4,1fr)}}
.stat{background:var(--surface);padding:22px 20px}.stat .n{font-family:var(--mono);font-size:27px;font-weight:600}.stat .l{font-family:var(--mono);font-size:11px;letter-spacing:.12em;text-transform:uppercase;color:var(--faint);margin-top:7px}.stat .d{color:var(--muted);font-size:12.5px;margin-top:7px}
.disclaim{margin-top:22px;font-size:12.5px;color:var(--faint);max-width:60em}
.chains{display:flex;flex-wrap:wrap;gap:10px;margin-top:34px}.chip{font-family:var(--mono);font-size:13px;border:1px solid var(--line);border-radius:999px;padding:8px 15px;color:var(--muted);display:flex;align-items:center;gap:8px}.chip .d{width:8px;height:8px;border-radius:50%}
.dl{display:grid;gap:1px;background:var(--line);border:1px solid var(--line);border-radius:16px;overflow:hidden;margin-top:40px}@media(min-width:640px){.dl{grid-template-columns:1fr 1fr}}@media(min-width:1000px){.dl{grid-template-columns:repeat(5,1fr)}}
.dli{background:var(--surface);padding:22px 18px;display:flex;flex-direction:column;gap:10px;transition:background .18s}.dli:hover{background:var(--surface-2)}.dli .plat{font-weight:700;font-size:15px}.dli .meta{font-family:var(--mono);font-size:11.5px;color:var(--faint)}.dli .go{margin-top:auto;font-family:var(--mono);font-size:12.5px;color:var(--accent);font-weight:600}
footer{padding:52px 0 70px}.foot{display:flex;flex-wrap:wrap;gap:26px 48px;justify-content:space-between}
.foot .legal{color:var(--faint);font-size:13px;max-width:40em;line-height:1.7;margin-top:14px}
.fcol{display:flex;flex-direction:column;gap:9px}.fcol .h{font-family:var(--mono);font-size:11px;letter-spacing:.14em;text-transform:uppercase;color:var(--faint);margin-bottom:3px}.fcol a{color:var(--muted);font-size:13.5px}.fcol a:hover{color:var(--text)}
.reg{font-family:var(--mono);font-size:11.5px;color:var(--faint);margin-top:16px}.reg a{color:var(--accent)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:4px}
@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}.caret{opacity:1}}
</style></head><body>
<header class="bar"><div class="wrap">
<a class="brand" href="/"><img class="mark" src="/logo-mark.png" alt="">Blockle</a>
<nav class="top"><a href="/copilot" style="color:var(--accent);font-weight:700">Alien</a><a href="https://the.blockle.org">Bots Pro</a><a href="/wallet">Wallet</a><a href="/dex">DEX</a><a href="/explorer">Explorer</a><a href="/business">Business</a></nav>
<span class="spacer"></span>

<a class="btn btn-ghost" id="nav-auth" href="/account/login">Sign in</a>
<a class="btn btn-ghost" href="https://apps.apple.com/us/app/blockle-wallet/id6831456576">iOS app</a><a class="btn btn-primary" href="/wallet">Open Web Wallet</a>
</div></header>
<section id="botspro" style="padding:16px 0 0"><div class="wrap">
<a href="https://the.blockle.org" target="_blank" rel="noopener" style="display:flex;gap:16px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:linear-gradient(100deg,color-mix(in srgb,var(--accent) 18%,var(--surface)),var(--surface));border:1px solid color-mix(in srgb,var(--accent) 48%,var(--line));border-radius:14px;padding:18px 22px;text-decoration:none">
<span style="color:var(--text);font-size:15.5px;max-width:64em"><span class="pill" style="border-color:var(--accent);color:var(--accent);margin-right:10px">New &middot; the.blockle.org</span><b>Blockle Bots Pro</b> &mdash; automated trading bots for <b>80+ centralized exchanges</b> (Binance, Coinbase, Kraken, OKX, Bybit&hellip;). Grid, DCA, rebalancing and TradingView-signal bots with <b>trade-only</b> keys: non-custodial, spot only, you hold your funds. Start free with paper trading.</span>
<span style="background:var(--accent);color:var(--accent-ink);font-weight:700;padding:10px 18px;border-radius:9px;white-space:nowrap">Open the.blockle.org &rarr;</span>
</a>
</div></section>
<section id="listcoin" style="padding:14px 0 0"><div class="wrap">
<a href="/list-coin" style="display:flex;gap:14px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:var(--surface);border:1px solid color-mix(in srgb,var(--accent) 35%,var(--line));border-radius:14px;padding:16px 20px;text-decoration:none">
<span style="color:var(--text);font-size:15px"><span class="pill" style="border-color:var(--accent);color:var(--accent);margin-right:10px">Free</span><b>List your coin in the Blockle Wallet</b> &mdash; add your coin so your community can hold, send and receive it. Listing is <b>free</b>; fill out a short form and the Blockle team reviews every request.</span>
<span style="background:var(--accent);color:var(--accent-ink);font-weight:700;padding:9px 16px;border-radius:9px;white-space:nowrap">List your coin &rarr;</span>
</a>
</div></section>
<section id="business" style="padding:14px 0 0"><div class="wrap">
<a href="/business" style="display:flex;gap:14px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:var(--surface);border:1px solid color-mix(in srgb,var(--accent) 35%,var(--line));border-radius:14px;padding:16px 20px;text-decoration:none">
<span style="color:var(--text);font-size:15px"><span class="pill" style="border-color:var(--accent);color:var(--accent);margin-right:10px">For merchants</span><b>Run a business? Sell in the Blockle wallet for crypto.</b> &mdash; Open a merchant store in a minute: price your products in plain dollars and customers pay you in crypto straight from their wallet, with the live amount resolved server-side. Accept shielded coins (ZKAS, Zcash, BLOCK) for private payments. You hold the keys &mdash; Blockle never takes custody. One flat 10% fee.</span>
<span style="background:var(--accent);color:var(--accent-ink);font-weight:700;padding:9px 16px;border-radius:9px;white-space:nowrap">Open a store &rarr;</span>
</a>
<p style="margin:10px 2px 0;font-size:14px;color:var(--muted)">Not a merchant? <a href="/business/directory">Browse shops that take crypto &rarr;</a></p>
</div></section>
<section id="listed" style="padding:14px 0 0"><div class="wrap">
<a href="https://xendris.com/trade/BLOCK-USDT" target="_blank" rel="noopener" style="display:flex;gap:14px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:var(--surface);border:1px solid color-mix(in srgb,var(--accent) 35%,var(--line));border-radius:14px;padding:16px 20px;text-decoration:none">
<span style="color:var(--text);font-size:15px"><span class="pill" style="border-color:var(--accent);color:var(--accent);margin-right:10px">Now listed</span><b>BLOCK/USDT on Xendris</b> &mdash; an order-book market for BLOCK on a third-party exchange. It is a brand-new pair, so the book is still filling. Xendris is custodial and is not operated by Blockle &mdash; for non-custodial trading use the Blockle <b>DEX</b>.</span>
<span style="background:var(--accent);color:var(--accent-ink);font-weight:700;padding:9px 16px;border-radius:9px;white-space:nowrap">Trade on Xendris &rarr;</span>
</a>
</div></section>
<!-- BEGIN AADS AD UNIT 2458805 -->
<div id="aads-home-top" class="aads" style="width: 100%;margin: 14px auto;position: relative; z-index: 99998;">
  <iframe data-aa='2458805' src='//acceptable.a-ads.com/2458805/?size=Adaptive' style='border:0; padding:0; width:70%; height:auto; overflow:hidden;display: block;margin: auto'></iframe>
</div>
<!-- END AADS AD UNIT 2458805 -->
<main>
<section class="hero" style="padding:0">
<canvas id="candles" aria-hidden="true"></canvas><div class="hero-fade" aria-hidden="true"></div>
<div class="wrap"><div>
<span class="eyebrow">Post-quantum &middot; self-custody trading super-app</span>
<h1>Your keys.<br>Your bots.<br><span class="thin">Your trading desk.</span></h1>
<p class="sub">A post-quantum multichain wallet, a non-custodial exchange, and pro trading bots with an AI that trades on your command &mdash; without ever holding your coins.</p>
<div class="hero-cta">
<a class="btn btn-primary" href="/wallet" style="padding:13px 20px;font-size:15px">Open the Web Wallet &rarr;</a>
<a class="btn btn-appstore" href="https://apps.apple.com/us/app/blockle-wallet/id6831456576"><svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M16.4 12.9c0-2.3 1.9-3.4 2-3.5-1.1-1.6-2.8-1.8-3.4-1.8-1.4-.1-2.8.9-3.5.9s-1.8-.8-3-.8c-1.5 0-3 .9-3.8 2.3-1.6 2.8-.4 7 1.2 9.3.8 1.1 1.7 2.4 2.9 2.3 1.2 0 1.6-.8 3-.8s1.8.8 3 .7c1.2 0 2-1.1 2.8-2.2.9-1.3 1.2-2.5 1.2-2.6-.1 0-2.3-.9-2.1-3.5zM14.2 6c.6-.8 1.1-1.9 1-3-.9 0-2 .6-2.7 1.4-.6.7-1.1 1.8-.9 2.9 1 .1 2-.5 2.6-1.3z"/></svg><span class="asb"><span class="asb-s">Download on the</span><span class="asb-b">App Store</span></span></a>
<a class="btn" href="#download" style="background:transparent;border:1px solid var(--line)">All platforms</a>
<span class="pill" style="border-color:var(--accent);color:var(--accent)">New &middot; runs in your browser &middot; no install</span>
</div>
<form class="hero-auth" id="hero-signup" autocomplete="on">
<input type="email" id="hs-email" placeholder="you@email.com" autocomplete="email" required>
<input type="text" id="hs-user" placeholder="username (optional)" autocomplete="username" pattern="[A-Za-z0-9_]{3,20}">
<input type="password" id="hs-pw" placeholder="Choose a password (10+ chars)" autocomplete="new-password" minlength="10" required>
<button class="btn btn-primary" type="submit">Create free account</button>
<div class="hs-sub">No account needed to use the wallet &mdash; <a href="/wallet">open it now</a>. Already have one? <a href="/account/login">Sign in</a></div>
<div class="hs-msg" id="hs-msg" role="status"></div>
</form>
<p class="micro"><b>Non-custodial.</b> Your keys stay on your device &middot; <b>Post-quantum</b> ML-DSA core &middot; <b>Multi-chain</b> BTC &middot; ETH &middot; SOL &middot; BLOCK &middot; and more</p>
</div>
<div class="demo" aria-label="Conversational command bar demo">
<div class="dhead"><span class="dot"></span><span class="dot"></span><span class="dot"></span><span class="label">Blockle &middot; command</span></div>
<div class="body"><div class="prompt"><span class="chev">&gt;</span><span class="txt" id="typed"></span><span class="caret" id="caret"></span></div><div id="stage"></div></div>
</div></div>
</section>
<section id="blocklings-top" style="padding:28px 0 6px"><div class="wrap">
<div class="blf">
<div class="blf-copy">
<span class="eyebrow" style="color:var(--accent)">New &middot; now on the App Store &middot; free to play</span>
<h2 class="blf-h">Blocklings &mdash; our voxel MMORPG just launched on iPhone &amp; iPad.</h2>
<p class="sub" style="max-width:54ch;margin-top:10px">A browser-first 3D world where you fight, gather, craft and quest &mdash; and every item is a real on-chain NFT that&rsquo;s truly yours. One hero, synced across iPhone, iPad, Android and the web.</p>
<div class="hero-cta" style="margin-top:20px">
<a class="btn btn-appstore" href="https://apps.apple.com/us/app/blocklings/id6834539372"><svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M16.4 12.9c0-2.3 1.9-3.4 2-3.5-1.1-1.6-2.8-1.8-3.4-1.8-1.4-.1-2.8.9-3.5.9s-1.8-.8-3-.8c-1.5 0-3 .9-3.8 2.3-1.6 2.8-.4 7 1.2 9.3.8 1.1 1.7 2.4 2.9 2.3 1.2 0 1.6-.8 3-.8s1.8.8 3 .7c1.2 0 2-1.1 2.8-2.2.9-1.3 1.2-2.5 1.2-2.6-.1 0-2.3-.9-2.1-3.5zM14.2 6c.6-.8 1.1-1.9 1-3-.9 0-2 .6-2.7 1.4-.6.7-1.1 1.8-.9 2.9 1 .1 2-.5 2.6-1.3z"/></svg><span class="asb"><span class="asb-s">Download on the</span><span class="asb-b">App Store</span></span></a>
<a class="btn btn-primary" href="https://blocklings.blockle.org" style="padding:12px 18px;font-size:15px">Play free in your browser &rarr;</a>
<a class="btn" href="/assets/blocklings.apk" download style="padding:12px 18px;font-size:15px;border:1px solid var(--line)">Android APK</a>
</div>
<a href="https://indie-apps.com/apps/blocklings-539372" target="_blank" rel="noopener" style="display:inline-block;margin-top:18px"><img src="https://indie-apps.com/badge/blocklings-539372" alt="Listed on Indie Apps" width="150" height="56" loading="lazy"></a>
</div>
<a class="blf-art" href="https://blocklings.blockle.org" aria-label="Play Blocklings in your browser"><img src="/assets/blocklings-hub.jpg" alt="Blocklings &mdash; voxel MMORPG gameplay in the Kingdom of Beginnings" loading="lazy"></a>
</div>
</div>
<style>
.blf{display:grid;grid-template-columns:1.04fr .96fr;gap:30px;align-items:center;background:linear-gradient(180deg,var(--surface),var(--surface-2));border:1px solid var(--line);border-radius:20px;padding:28px 30px}
.blf-h{font-size:clamp(24px,3.3vw,36px);line-height:1.12;margin:8px 0 0}
.blf-art{display:block;border-radius:14px;overflow:hidden;border:1px solid var(--line)}
.blf-art img{width:100%;display:block;transition:transform .5s ease}
.blf-art:hover img{transform:scale(1.03)}
.btn-appstore{background:#000;color:#fff;border:1px solid #000;padding:9px 16px;font-size:15px;display:inline-flex;align-items:center;gap:9px}
.btn-appstore:hover{background:#111;color:#fff}
.btn-appstore .asb{display:flex;flex-direction:column;line-height:1.02;text-align:left}
.btn-appstore .asb-s{font-size:10px;font-weight:500;opacity:.9;letter-spacing:.02em}
.btn-appstore .asb-b{font-size:16px;font-weight:700}
@media(max-width:820px){.blf{grid-template-columns:1fr;padding:22px}.blf-art{order:-1}}
</style>
</section>
<section id="live" style="padding:30px 0 6px"><div class="wrap">
<div class="livehead"><span class="eyebrow">Live on BLOCK</span><span class="livedot" aria-hidden="true"></span><span class="livelbl">mainnet</span></div>
<div class="livegrid">
<div class="livecard"><div class="k">Block height</div><div class="v mono" id="l-height">&mdash;</div><div class="s">post-quantum L1 &middot; 600s blocks</div></div>
<div class="livecard"><div class="k">Mining lanes active</div><div class="v mono" id="l-lanes">&mdash;</div><div class="s">merge-mined algorithms</div></div>
<div class="livecard"><div class="k">Avg block time</div><div class="v mono" id="l-time">&mdash;</div><div class="s">recent blocks</div></div>
<div class="livecard"><div class="k">Latest block</div><div class="v mono" id="l-latest">&mdash;</div><div class="s" id="l-latest-s">&mdash;</div></div>
</div>
<div style="margin-top:10px"><a href="/stats" style="color:var(--accent);font-size:14px">Full network stats &rarr;</a></div>
</div></section>
<style>
#live .livehead{display:flex;align-items:center;gap:10px;margin-bottom:14px}
#live .livedot{width:9px;height:9px;border-radius:50%;background:var(--gain);animation:lpulse 2s infinite}
@keyframes lpulse{0%{box-shadow:0 0 0 0 color-mix(in srgb,var(--gain) 70%,transparent)}70%{box-shadow:0 0 0 7px transparent}100%{box-shadow:0 0 0 0 transparent}}
#live .livelbl{font-family:var(--mono);font-size:12px;color:var(--gain);text-transform:uppercase;letter-spacing:.1em}
#live .livegrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(168px,1fr));gap:14px}
#live .livecard{background:var(--surface);border:1px solid var(--line);border-radius:14px;padding:16px 18px}
#live .livecard .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}
#live .livecard .v{font-size:30px;font-weight:800;margin:6px 0 2px;letter-spacing:-.02em}
#live .livecard .s{font-size:12px;color:var(--faint)}
@media(prefers-reduced-motion:reduce){#live .livedot{animation:none}}
</style>
<script>
(function(){
  var fmt=function(n){return Number(n).toLocaleString('en-US');};
  function animate(el,to){var from=Number(el.dataset.v||0);if(!isFinite(from))from=0;el.dataset.v=to;var t0=null;function step(ts){if(!t0)t0=ts;var p=Math.min(1,(ts-t0)/600);var val=Math.round(from+(to-from)*(1-Math.pow(1-p,3)));el.textContent=fmt(val);if(p<1)requestAnimationFrame(step);}requestAnimationFrame(step);}
  function rel(ts){var s=Math.max(0,Math.floor(Date.now()/1000)-ts);if(s<60)return s+'s ago';if(s<3600)return Math.floor(s/60)+'m ago';return Math.floor(s/3600)+'h ago';}
  async function tick(){
    try{
      var r=await fetch('/api/chain',{cache:'no-store'});if(!r.ok)return;var j=await r.json();var b=j.blocks||[];if(!b.length)return;
      var top=b[0];
      var h=document.getElementById('l-height');if(h)animate(h,top.height);
      var lanes={};b.slice(0,40).forEach(function(x){if(x.lane)lanes[x.lane]=1;});
      var ln=document.getElementById('l-lanes');if(ln)animate(ln,Object.keys(lanes).length);
      var n=Math.min(20,b.length-1),dt=0,c=0;for(var i=0;i<n;i++){var d=b[i].time-b[i+1].time;if(d>0&&d<36000){dt+=d;c++;}}
      var avg=c?Math.round(dt/c):0;var tm=document.getElementById('l-time');if(tm)tm.textContent=avg?(avg>=60?(Math.round(avg/6)/10)+'m':avg+'s'):'—';
      var lt=document.getElementById('l-latest');if(lt)lt.textContent='#'+fmt(top.height);
      var ls=document.getElementById('l-latest-s');if(ls)ls.textContent=(top.lane||'')+' · '+rel(top.time);
    }catch(e){}
  }
  tick();setInterval(tick,15000);
})();
</script>
<section style="padding:10px 0 0"><div class="wrap">
<a href="/copilot" style="display:flex;gap:14px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:linear-gradient(135deg,#17324e,var(--surface));border:1px solid color-mix(in srgb,var(--accent) 45%,var(--line));border-radius:14px;padding:16px 20px;text-decoration:none">
<span style="color:var(--text);font-size:15px"><b>Meet Blockle Alien</b> &mdash; an AI that trades on your command, from your own wallet, behind one hard safety gate. Paper-first, free &mdash; sign up to use.</span>
<span style="background:var(--accent);color:var(--accent-ink);font-weight:700;padding:9px 16px;border-radius:9px;white-space:nowrap">Explore Blockle Alien &rarr;</span>
</a>
</div></section>
<section id="product"><div class="wrap"><span class="eyebrow">What's inside</span>
<div class="shead"><h2>One app for the whole trade &mdash; custody to execution.</h2><p>Most tools make you choose: a wallet, or an exchange, or a bot platform. Blockle is all three, non-custodial, with the AI agent wired through the same safety gate.</p></div>
<div class="pillars">
<div class="pillar"><svg class="ico" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="8" cy="12" r="3.2"/><path d="M11 12h9m-3 0v3m-3-3v2"/></svg><h3>Self-custody wallet</h3><p>One wallet across BTC, Ethereum &amp; EVM chains, Solana, BLOCK, LTC and DOGE. Keys never leave your device; export them anytime.</p><span class="tag">6+ chains</span></div>
<div class="pillar"><svg class="ico" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3.5" y="3.5" width="7" height="7" rx="1.3"/><rect x="13.5" y="3.5" width="7" height="7" rx="1.3"/><rect x="3.5" y="13.5" width="7" height="7" rx="1.3"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.3"/></svg><h3>AI trading bots</h3><p>DCA, grid, SmartTrade, signal &mdash; plus an autopilot that scans every pair and trades only the ones profitable after fees. Paper-trade first.</p><span class="tag">Paper + live</span></div>
<div class="pillar"><svg class="ico" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M4 8h13l-3-3m6 11H7l3 3"/></svg><h3>Non-custodial exchange</h3><p>Swap any asset across chains at the cheapest all-in route &mdash; no account, no deposit, no handing over custody. A 0.05% agent fee, nothing hidden.</p><span class="tag">Cross-chain</span></div>
<div class="pillar"><svg class="ico" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M4 5.5h16v10H9l-5 4z" stroke-linejoin="round"/><path d="M8 10.5h8M8 13h5"/></svg><h3>Conversational agent</h3><p>&ldquo;Send 0.1 ETH to alice.eth.&rdquo; &ldquo;Which bot made money this week?&rdquo; The AI drafts it &mdash; every move still clears your on-device confirm.</p><span class="tag">Talk to it</span></div>
</div></div></section>
<section id="safe"><div class="wrap"><span class="eyebrow">Why it's safe to let a bot &mdash; or an AI &mdash; trade</span>
<div class="shead"><h2>The AI is the brain. It is never the hands.</h2><p>Bots and the agent can only <em>propose</em> a trade. Moving value always runs through one non-bypassable gate on your device.</p></div>
<div class="trust">
<div class="t"><h4>Your keys, your device</h4><p>Private keys are encrypted locally and never sent to our servers or any model. A lapsed subscription or a dead server never traps your funds. Your wallet identity and backup use <b>post-quantum (ML-DSA)</b> keys, and every external-chain account is derived from that post-quantum root &mdash; assets on Bitcoin, Ethereum and Solana remain secured by each network&rsquo;s own cryptography.</p></div>
<div class="t"><h4>One gate, always on</h4><p>Every send, swap and bot order passes a per-asset cap, a scam/approval check, and a confirm &mdash; a risky one forces an explicit tap. Nothing auto-signs silently.</p></div>
<div class="t"><h4>A kill switch that means it</h4><p>One tap stops every bot, cancels open orders, and locks the vault. A hostile or confused model can't do anything your own tap couldn't.</p></div>
</div></div></section>
<section id="bots" class="proof"><div class="wrap"><span class="eyebrow">Measured, not promised &middot; paper backtest</span>
<div class="shead"><h2>Which strategy made the most money?</h2><p>Every one of the wallet&rsquo;s <b>15 bot strategies</b> &mdash; DCA, Grid, Smart Trade, Signal, RSI, MACD, Bollinger, Breakout, EMA-Cross, Momentum, Mean-Reversion, Rebalance, Scalp, HODL and Martingale &mdash; run through the <b>same paper simulator the wallet uses</b>, on the <b>last 30 days of real prices</b>, with an identical budget and default settings. They&rsquo;re ranked most-profitable first, each with its equity sparkline and max drawdown. One click on <b>USE THIS STRATEGY</b> opens the wallet with that bot pre-configured. An honest, apples-to-apples <b>backtest &mdash; not a live account and not a guarantee</b>; no strategy wins every market.</p></div>
<div id="backtest-demo" class="trade-demo" data-src="/backtest.json" data-wallet="/wallet"><div class="td-loading">Loading the backtest board&hellip;</div></div>
<p class="disclaim" id="td-disclaim">Paper backtest of every strategy on real historical hourly prices over the last 30 days, identical starting budget + default params &mdash; a simulation on past data, not a forecast and not a live account. Past performance is not a guarantee; crypto is volatile and you can lose money. Not investment advice.</p></div></section>
<script src="/backtest-demo.js?v=20261104a"></script>
<section><div class="wrap"><span class="eyebrow">Supported today</span><div class="shead"><h2>Every major chain, one seed phrase.</h2></div>
<div class="chains"><span class="chip"><span class="d" style="background:#f7931a"></span>Bitcoin</span><span class="chip"><span class="d" style="background:#627eea"></span>Ethereum &amp; EVM</span><span class="chip"><span class="d" style="background:#9945ff"></span>Solana</span><span class="chip"><span class="d" style="background:#4d8bff"></span>BLOCK</span><span class="chip"><span class="d" style="background:#345d9d"></span>Litecoin</span><span class="chip"><span class="d" style="background:#c2a633"></span>Dogecoin</span><span class="chip"><span class="d" style="background:#2fc08a"></span>USDC / USDT</span><span class="chip">+ WalletConnect &middot; NFTs</span></div></div></section>
<section id="blocklings"><div class="wrap"><span class="eyebrow">Now playable &middot; crypto-native voxel MMORPG</span>
<div class="shead"><h2>Blocklings &mdash; a voxel world where the loot is actually yours.</h2><p>A browser-first 3D MMORPG in the Blockle ecosystem. Fight, gather, chop, craft and quest with a comically oversized head. Every item is a real on-chain NFT you can mint and trade; GOLD is the premium currency. Play free in the browser right now.</p></div>
<a href="https://blocklings.blockle.org" style="display:block;margin-top:30px;border-radius:16px;overflow:hidden;border:1px solid var(--line)"><img src="/assets/blocklings-hub.jpg" alt="Blocklings — voxel MMORPG gameplay in the Kingdom of Beginnings" loading="lazy" style="width:100%;display:block"></a>
<div class="hero-cta" style="margin-top:26px">
<a class="btn btn-appstore" href="https://apps.apple.com/us/app/blocklings/id6834539372"><svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M16.4 12.9c0-2.3 1.9-3.4 2-3.5-1.1-1.6-2.8-1.8-3.4-1.8-1.4-.1-2.8.9-3.5.9s-1.8-.8-3-.8c-1.5 0-3 .9-3.8 2.3-1.6 2.8-.4 7 1.2 9.3.8 1.1 1.7 2.4 2.9 2.3 1.2 0 1.6-.8 3-.8s1.8.8 3 .7c1.2 0 2-1.1 2.8-2.2.9-1.3 1.2-2.5 1.2-2.6-.1 0-2.3-.9-2.1-3.5zM14.2 6c.6-.8 1.1-1.9 1-3-.9 0-2 .6-2.7 1.4-.6.7-1.1 1.8-.9 2.9 1 .1 2-.5 2.6-1.3z"/></svg><span class="asb"><span class="asb-s">Download on the</span><span class="asb-b">App Store</span></span></a>
<a class="btn btn-primary" href="https://blocklings.blockle.org" style="padding:13px 20px;font-size:15px">Play in your browser &rarr;</a>
<a class="btn" href="/assets/blocklings.apk" download style="padding:13px 20px;font-size:15px;border:1px solid var(--line)">Download Android APK</a>
<a class="btn" href="https://blocklings.blockle.org/leaderboard" style="padding:13px 20px;font-size:15px;border:1px solid var(--line)">Leaderboard</a>
</div>
<p class="micro" style="margin-top:14px">Android APK is sideloaded (enable &ldquo;install unknown apps&rdquo;). The browser version runs on phones, tablets and desktop &mdash; no download needed.</p>
</div></section>
<section id="download"><div class="wrap"><span class="eyebrow">Free &middot; no account &middot; open source</span>
<div class="shead"><h2>Get Blockle.</h2><p>Install on any device. Create a wallet in seconds, or import your seed. You hold the keys from the first second.</p></div>
<div class="dl">
<a class="dli" href="/wallet" style="border-color:var(--accent)"><span class="plat">Web &middot; instant</span><span class="meta">runs in your browser &middot; no install</span><span class="go">Open &rarr;</span></a>
<a class="dli" href="https://apps.apple.com/us/app/blockle-wallet/id6831456576" style="border-color:var(--accent)"><span class="plat">iPhone &middot; iPad</span><span class="meta">App Store &middot; free</span><span class="go">Get &rarr;</span></a>
<a class="dli" href="/releases/latest/download/BlockleWallet-android.apk"><span class="plat">Android</span><span class="meta">APK &middot; sideload</span><span class="go">Download &uarr;</span></a>
<a class="dli" href="/releases/latest/download/BlockleWallet-extension.zip"><span class="plat">Browser</span><span class="meta">Chrome &middot; Edge &middot; Brave</span><span class="go">Download &uarr;</span></a>
<a class="dli" href="/releases/latest/download/BlockleWallet-macos-arm64.zip"><span class="plat">macOS</span><span class="meta">Apple Silicon</span><span class="go">Download &uarr;</span></a>
<a class="dli" href="/releases/latest/download/BlockleWallet-windows-x86_64.zip"><span class="plat">Windows</span><span class="meta">x86-64</span><span class="go">Download &uarr;</span></a>
<a class="dli" href="/releases/latest/download/BlockleWallet-linux-x86_64.zip"><span class="plat">Linux</span><span class="meta">x86-64</span><span class="go">Download &uarr;</span></a>
</div></div></section>
</main>
<!-- BEGIN AADS AD UNIT 2458805 -->
<div id="aads-home-foot" class="aads" style="width: 100%;margin: 14px auto;position: relative; z-index: 99998;">
  <iframe data-aa='2458805' src='//acceptable.a-ads.com/2458805/?size=Adaptive' style='border:0; padding:0; width:70%; height:auto; overflow:hidden;display: block;margin: auto'></iframe>
</div>
<!-- END AADS AD UNIT 2458805 -->
<footer><div class="wrap"><div class="foot">
<div><a class="brand" href="/"><img class="mark" src="/logo-mark.png" alt="">Blockle</a><div class="reg">Operated by <a href="https://mblsportal.sos.mn.gov/Business/SearchDetails?filingGuid=18a41d23-5873-e911-9173-00155d01b32c">ALienbeing LLC</a>, a Minnesota LLC in good standing.</div><p class="legal">Blockle is self-custody software: you control your keys and funds, and are responsible for securing your seed phrase &mdash; lost keys cannot be recovered by anyone. Nothing here is investment advice; digital assets are volatile and can lose value.</p></div>
<div class="fcol"><span class="h">Product</span><a href="/wallet">Wallet</a><a href="https://apps.apple.com/us/app/blockle-wallet/id6831456576">iOS app</a><a href="/copilot">Alien</a><a href="#download">Download</a><a href="/account/login">Sign in</a></div>
<div class="fcol"><span class="h">Network</span><a href="/explorer">Explorer</a><a href="/dex">DEX</a><a href="/bridge">Bridge</a><a href="/faucet">Faucet</a><a href="/markets">Markets</a><a href="/network">Mining</a><a href="/pools">Pool directory</a></div>
<div class="fcol"><span class="h">More</span><a href="/tokenomics">Tokenomics</a><a href="/roadmap">Roadmap</a><a href="/stats">Network stats</a><a href="/guide">Guide</a><a href="/status">Status</a><a href="https://github.com/blocklechain/blockle">GitHub</a><a href="https://discord.gg/tx4MfyD9Vu">Discord</a></div>
</div></div></footer>
<script>
(function(){var reduce=window.matchMedia&&window.matchMedia("(prefers-reduced-motion:reduce)").matches;
var cv=document.getElementById("candles");
if(cv){var ctx=cv.getContext("2d"),W,H,dpr,candles=[],step=14,t=0;
function css(v){return getComputedStyle(document.documentElement).getPropertyValue(v).trim()}
function mk(price){var drift=(Math.random()-0.46)*3.2,open=price,close=price+drift,hi=Math.max(open,close)+Math.random()*2.2,lo=Math.min(open,close)-Math.random()*2.2;candles.push({o:open,c:close,h:hi,l:lo});return close}
function seed(){candles=[];var price=100,n=Math.ceil(cv.clientWidth/step)+4;for(var i=0;i<n;i++){price=mk(price)}}
function resize(){dpr=Math.min(window.devicePixelRatio||1,2);W=cv.clientWidth;H=cv.clientHeight;cv.width=W*dpr;cv.height=H*dpr;ctx.setTransform(dpr,0,0,dpr,0,0);seed()}
function draw(){ctx.clearRect(0,0,W,H);var up=css("--gain"),dn=css("--loss"),vals=[];candles.forEach(function(c){vals.push(c.h,c.l)});var max=Math.max.apply(null,vals),min=Math.min.apply(null,vals),rng=(max-min)||1,pad=H*0.12;function y(v){return H-pad-((v-min)/rng)*(H-pad*2)}var x=W-(candles.length-1)*step+(reduce?0:-(t%step));for(var i=0;i<candles.length;i++){var c=candles[i],cx=x+i*step,col=c.c>=c.o?up:dn;ctx.strokeStyle=col;ctx.globalAlpha=.55;ctx.lineWidth=1;ctx.beginPath();ctx.moveTo(cx,y(c.h));ctx.lineTo(cx,y(c.l));ctx.stroke();ctx.globalAlpha=.85;ctx.fillStyle=col;var yo=y(c.o),yc=y(c.c),top=Math.min(yo,yc),hgt=Math.max(Math.abs(yo-yc),1.5);ctx.fillRect(cx-3.2,top,6.4,hgt)}ctx.globalAlpha=1}
var last=0;function loop(){if(reduce){draw();return}t+=0.6;if(t-last>step){last=t;candles.shift();mk(candles.length?candles[candles.length-1].c:100)}draw();requestAnimationFrame(loop)}
window.addEventListener("resize",resize);resize();if(reduce){draw()}else requestAnimationFrame(loop)}
var typed=document.getElementById("typed"),stage=document.getElementById("stage");
var scenes=[{cmd:"send 0.1 ETH to alice.eth",hold:true,render:function(){return '<div class="card show"><div class="ctitle">Confirm transfer <span class="pill">drafted by AI</span></div><div class="row"><span class="k">send</span><span class="v">0.1 ETH</span></div><div class="row"><span class="k">to &middot; alice.eth</span><span class="v">0xA1b2&hellip;9F3d</span></div><div class="row"><span class="k">network fee</span><span class="v">~$0.41</span></div><div class="row"><span class="k">agent fee 0.05%</span><span class="v">$0.00</span></div><div class="hold"><span class="fill"></span><span class="lbl">Hold to confirm</span></div></div>'}},
{cmd:"rebalance to 60/40 stables",render:function(){return '<div class="card show"><div class="ctitle">Plan &middot; 2 swaps <span class="pill">each needs your OK</span></div><div class="row"><span class="k">1 &middot; sell</span><span class="v">0.42 ETH &rarr; USDC</span></div><div class="row"><span class="k">2 &middot; sell</span><span class="v">5.1 SOL &rarr; USDC</span></div><div class="row"><span class="k">target</span><span class="v">60% stable / 40% crypto</span></div></div>'}},
{cmd:"which bot made money this week?",render:function(){return '<div class="card show"><div class="answer"><span class="big">Grid &middot; SOL/USDC</span> led the week.<br><span class="gain">+$16.67</span> realized across 46 flips.<br>Autopilot <span class="gain">+$8.20</span> &middot; DCA <span class="gain">+$3.10</span>.</div></div>'}}];
if(typed&&stage){var si=0;
function go(sc){if(sc.hold){var f=stage.querySelector(".fill");if(f){setTimeout(function(){f.classList.add("go")},400)}schedule(3200)}else schedule(2800)}
function schedule(ms){if(reduce)return;setTimeout(function(){si=(si+1)%scenes.length;typeScene()},ms)}
function typeScene(){var sc=scenes[si],s=sc.cmd,i=0;typed.textContent="";stage.innerHTML="";if(reduce){typed.textContent=s;stage.innerHTML=sc.render();go(sc);return}(function tick(){if(i<=s.length){typed.textContent=s.slice(0,i++);setTimeout(tick,42+Math.random()*40)}else{setTimeout(function(){stage.innerHTML=sc.render();go(sc)},340)}})()}
typeScene()}})();
</script>
<script>(function(){try{fetch("/account/api/me",{credentials:"include"}).then(function(r){return r.json()}).then(function(d){if(d&&d.user){var a=document.getElementById("nav-auth");if(a){a.textContent="Dashboard";a.setAttribute("href","/account");a.title=d.user.email;}var f=document.getElementById("hero-signup");if(f){f.innerHTML='<a class="btn btn-primary" href="/account" style="flex:1 1 100%;justify-content:center;padding:13px">Open your dashboard</a>';}}}).catch(function(){});
var f=document.getElementById("hero-signup");if(f){f.addEventListener("submit",function(e){e.preventDefault();var m=document.getElementById("hs-msg");var em=document.getElementById("hs-email").value,pw=document.getElementById("hs-pw").value,un=(document.getElementById("hs-user")||{}).value||"";m.className="hs-msg";fetch("/account/api/register",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({email:em,password:pw,username:un})}).then(function(r){return r.json().then(function(j){return{s:r.status,j:j}})}).then(function(x){if(x.s===200){m.className="hs-msg ok";m.textContent=(x.j&&x.j.message)||"Check your email to confirm your account.";}else{m.className="hs-msg err";m.textContent=(x.j&&x.j.error)||"Could not sign up.";}}).catch(function(){m.className="hs-msg err";m.textContent="Network error. Try again.";});});}}catch(e){}})();</script>
<style>@media (prefers-reduced-motion: no-preference){main > section.reveal{opacity:0;transform:translateY(20px);transition:opacity .7s ease,transform .7s ease}main > section.reveal.in{opacity:1;transform:none}}</style>
<script>(function(){try{
  if(!('IntersectionObserver' in window))return;
  if(window.matchMedia&&window.matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  var secs=document.querySelectorAll('main > section');
  secs.forEach(function(s,i){if(i>0)s.classList.add('reveal');}); // hero stays instant
  var io=new IntersectionObserver(function(es){es.forEach(function(e){if(e.isIntersecting){e.target.classList.add('in');io.unobserve(e.target);}});},{threshold:0.08,rootMargin:'0px 0px -6% 0px'});
  document.querySelectorAll('main > section.reveal').forEach(function(s){io.observe(s);});
}catch(e){}})();</script>
</body></html>"##.to_string()
}

fn page_network(reg: &Registry) -> String {
    let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
    let chain = chain_snapshot();
    let (height, supply, lanes_live) = match &chain {
        Some(c) => (
            c["height"].as_u64().map(|h| h.to_string()).unwrap_or("—".into()),
            fmt_block(c["supply"].as_u64().unwrap_or(0)),
            c["lanes"].as_array().map(|l| l.len()).unwrap_or(0).to_string(),
        ),
        None => ("—".into(), "—".into(), "10".into()),
    };
    let dirpools = network_stats(reg)["total_pools"].to_string();
    let body = format!(
        r##"<div class="hero">
<img class="herologo" src="/logo.png" alt="Blockle logo">
<h1>The universal <span class="grad">auxiliary chain.</span></h1>
<p class="lede">BLOCK is merge-mined by every major ASIC algorithm: point your SHA-256, Scrypt, Equihash, X11, kHeavyHash, Blake or Eaglesong hardware at a Blockle pool and every share you mine works for the parent chain <i>and</i> for BLOCK — a post-quantum L1 with shielded transactions and the Blockle VM.</p>
<div class="cta">
<a class="btn primary" href="/mine">Mine with us</a>
<a class="btn" href="/wallet">Download Wallet</a>
<a class="btn" href="/explorer">Explorer</a>
<a class="btn" href="https://discord.gg/tx4MfyD9Vu">Discord ↗</a>
<a class="btn" href="{github}">GitHub ↗</a>
</div>
</div>
<h2>Our pools <span class="badge">1% fee · payouts in the coinbase or on-chain</span></h2>
<p class="sub">Native Equihash pools for Zcash-class hardware, plus a <b>dedicated direct BLOCK pool for every ASIC algorithm</b> — point any supported ASIC straight at BLOCK; the reward lands in your own coinbase.</p>
<table><tr><th>pool</th><th>status</th><th>endpoint</th><th>fee</th><th>pool hashrate</th><th>miners</th><th>blocks</th></tr>
{solo}{pplns}{direct}</table>
<h2>Merge lanes <span class="badge">one chain · ten proof-of-work lanes</span></h2>
<p class="sub">BLOCK's consensus accepts a parent block's proof-of-work from any of these ASIC ecosystems in place of a native solution. Since block 53,000 all lanes retarget from one shared base difficulty, scaled by each lane's measured energy-per-hash, so every lane spends the same real power per block. Parent-chain pools attach BLOCK via the <a href="/mine#operators">merged-mining work API</a>.</p>
<table><tr><th>parent ecosystem</th><th>algorithm</th><th>hardware</th><th>consensus</th><th>pool status</th></tr>
{parents}</table>
<h2>BLOCK chain</h2>
<div class="cards">{c1}{c2}{c3}{c4}</div>
<h2>How it works</h2>
<div class="features">
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12.5 11.5L5 19.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M5.5 8.2c4-2.3 8.5-1.6 12.8 2.1M8.2 5.5c-2.3 4-1.6 8.5 2.1 12.8" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>Mine the majors</b><p>Keep mining the coins your hardware is built for. Blockle pools (and any parent pool using the aux-work API) commit a BLOCK header into the parent coinbase — no extra hashes, no extra power.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 2.5l8.2 4.6v9.8L12 21.5l-8.2-4.6V7.1z" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linejoin="round"/></svg></div><b>Every share counts twice</b><p>A parent block that commits to BLOCK <i>is</i> a BLOCK block: consensus verifies the parent's own proof-of-work at BLOCK's per-lane difficulty. 50 BLOCK per block, Bitcoin-style halvings, 210,000 BLOCK premine.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="5" y="10.5" width="14" height="10" rx="2.2" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 10.5V7.4a4 4 0 018 0v3.1" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/><path d="M12 14v3" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>Post-quantum, private, programmable</b><p>ML-DSA signatures, a STARK shielded pool with hidden amounts, ML-KEM encrypted note delivery, and the Blockle VM for contracts.</p></div>
<div class="feature"><div class="fi"><svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="4.5" width="17" height="11.5" rx="1.8" fill="none" stroke="currentColor" stroke-width="1.75"/><path d="M8 19.5h8M12 16v3.5" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg></div><b>Solo or PPLNS</b><p>Solo: your coinbase pays <i>you</i> directly, trustlessly, minus 1%. PPLNS: share-weighted payouts settled on-chain automatically after coinbase maturity.</p></div>
</div>
<p class="note">Pool statistics above come live from our stratum servers; parent-chain pool launches are listed only once real endpoints exist — nothing on this page is simulated. The <a href="/pools">directory</a> additionally lists third-party pools with operator-reported figures.</p>"##,
        github = reg.github,
        solo = own_pool_row("solo", "BLOCK · Solo (equihash)"),
        pplns = own_pool_row("pplns", "BLOCK · PPLNS (equihash)"),
        direct = DIRECT_POOLS
            .iter()
            .map(|(name, title, _)| own_pool_row(name, title))
            .collect::<String>(),
        parents = parent_rows(),
        c1 = card("Height", height),
        c2 = card("Supply", supply),
        c3 = card("PoW Lanes", lanes_live),
        c4 = card("Directory Pools", dirpools),
    );
    page_shell_seo(
        "Blockle network — post-quantum L1, merge-mined, native DEX",
        "Post-quantum (ML-DSA) layer-1 merge-mined by every major ASIC algorithm, with a native AMM DEX and BLOCK-20 tokens.",
        "/network", "", body)
}

fn query_get<'a>(query: &'a str, key: &str) -> Option<&'a str> {
    query.split('&').find_map(|kv| {
        let (k, v) = kv.split_once('=')?;
        (k == key).then_some(v)
    })
}

fn page_pools(reg: &Registry, query: &str) -> String {
    let fchain = query_get(query, "chain").unwrap_or("");
    let falgo = query_get(query, "algo").unwrap_or("");
    let fstatus = query_get(query, "status").unwrap_or("");
    let q = query_get(query, "q").unwrap_or("").to_lowercase();
    let sort = query_get(query, "sort").unwrap_or("hashrate");

    let mut pools: Vec<&PoolRecord> = reg
        .pools
        .values()
        .filter(|p| fchain.is_empty() || p.chain == fchain)
        .filter(|p| falgo.is_empty() || p.algorithm == falgo)
        .filter(|p| match fstatus {
            "online" => p.online(),
            "offline" => !p.online(),
            _ => true,
        })
        .filter(|p| {
            q.is_empty()
                || p.name.to_lowercase().contains(&q)
                || p.chain.to_lowercase().contains(&q)
                || p.algorithm.to_lowercase().contains(&q)
        })
        .collect();
    match sort {
        "miners" => pools.sort_by(|a, b| b.stats.miners.cmp(&a.stats.miners)),
        "blocks" => pools.sort_by(|a, b| b.blocks.len().cmp(&a.blocks.len())),
        "recent" => pools.sort_by(|a, b| b.registered_at.cmp(&a.registered_at)),
        "uptime" => pools.sort_by(|a, b| a.registered_at.cmp(&b.registered_at)),
        _ => pools.sort_by(|a, b| {
            b.stats
                .pool_hashrate
                .partial_cmp(&a.stats.pool_hashrate)
                .unwrap_or(std::cmp::Ordering::Equal)
        }),
    }

    let rows: String = pools
        .iter()
        .map(|p| {
            format!(
                r#"<tr><td><a href="/pool/{id}">{name}</a></td><td><a href="/chain/{chain}">{chain}</a></td><td>{algo}</td><td class="mono">{hr}</td><td class="mono">{miners}</td><td class="mono">{fee}%</td><td class="mono">{blocks}</td><td>{status}</td><td class="mono">{stratum}</td></tr>"#,
                id = p.id,
                name = esc_html(&p.name),
                chain = esc_html(&p.chain),
                algo = esc_html(&p.algorithm),
                hr = fmt_hashrate(p.stats.pool_hashrate),
                miners = p.stats.miners,
                fee = p.fee_percent,
                blocks = p.blocks.len(),
                status = status_dot(p),
                stratum = esc_html(&public_stratum(&p.stratum)),
            )
        })
        .collect();
    let empty = if pools.is_empty() {
        r#"<p class="sub">No pools match. Deploy one with Blockle and <code>blockle register</code> — it appears here automatically.</p>"#
    } else {
        ""
    };
    let body = format!(
        r#"<h1>Pool Directory</h1>
<form method="get" action="/pools" style="margin:1rem 0;display:flex;gap:.6rem;flex-wrap:wrap">
<input name="q" placeholder="Search pools, coins, algorithms…" value="{q}">
<select name="status"><option value="">any status</option><option value="online">online</option><option value="offline">offline</option></select>
<select name="sort"><option value="hashrate">sort: hashrate</option><option value="miners">sort: miners</option><option value="blocks">sort: blocks</option><option value="uptime">sort: uptime</option><option value="recent">sort: recently added</option></select>
<button class="btn">Filter</button></form>
<table><tr><th>Pool</th><th>Chain</th><th>Algorithm</th><th>Hashrate*</th><th>Miners*</th><th>Fee</th><th>Blocks*</th><th>Status</th><th>Stratum</th></tr>{rows}</table>
{empty}
<p class="note">* operator-reported. Status and stratum reachability are verified by monitoring probes.</p>"#,
    );
    page_shell_seo(
        "Mining Pool Directory — merge-mine BLOCK",
        "Browse Blockle and third-party mining pools by chain, algorithm and status. Every pool merge-mines BLOCK, the universal auxiliary chain.",
        "/pools", "", body)
}

fn sparkline(history: &VecDeque<Snapshot>, pick: impl Fn(&Snapshot) -> f64) -> String {
    sparkline_titled(history, pick, "", |v| format!("{v:.1}"))
}

fn sparkline_titled(
    history: &VecDeque<Snapshot>,
    pick: impl Fn(&Snapshot) -> f64,
    title: &str,
    fmt: impl Fn(f64) -> String,
) -> String {
    if history.len() < 2 {
        return format!(
            r#"<div class="chart"><div class="ct">{title}</div><p class="sub" style="font-size:.85rem">Not enough history yet — charts appear after a few monitoring cycles.</p></div>"#
        );
    }
    let vals: Vec<f64> = history.iter().map(pick).collect();
    let max = vals.iter().cloned().fold(f64::MIN, f64::max).max(1e-9);
    let coords: Vec<(f64, f64)> = vals
        .iter()
        .enumerate()
        .map(|(i, v)| {
            let x = i as f64 / (vals.len() - 1) as f64 * 100.0;
            let y = 56.0 - (v / max * 48.0);
            (x, y)
        })
        .collect();
    let line: Vec<String> = coords.iter().map(|(x, y)| format!("{x:.1},{y:.1}")).collect();
    let area = format!("0,60 {} 100,60", line.join(" "));
    let pts: Vec<String> = coords
        .iter()
        .zip(vals.iter())
        .map(|((x, y), v)| format!("{x:.1},{y:.1},{}", fmt(*v)))
        .collect();
    let (lx, ly) = *coords.last().unwrap();
    format!(
        r##"<div class="chart"><div class="ct">{title}</div>
<svg class="spark" viewBox="0 0 100 60" preserveAspectRatio="none" data-pts="{pts}">
<defs><linearGradient id="g{uid}" x1="0" y1="0" x2="0" y2="1">
<stop offset="0" stop-color="#3987e5" stop-opacity="0.32"/>
<stop offset="1" stop-color="#3987e5" stop-opacity="0.02"/></linearGradient></defs>
<line x1="0" y1="56" x2="100" y2="56" stroke="#2c2c2a" stroke-width="0.4"/>
<polygon fill="url(#g{uid})" points="{area}"/>
<polyline fill="none" stroke="#3987e5" stroke-width="1.4" stroke-linejoin="round" stroke-linecap="round" points="{line}"/>
<circle cx="{lx:.1}" cy="{ly:.1}" r="1.8" fill="#3987e5" stroke="#0a0b0e" stroke-width="0.8"/>
</svg></div>"##,
        line = line.join(" "),
        pts = pts.join(" "),
        uid = history.len(),
    )
}

fn page_pool(reg: &Registry, p: &PoolRecord) -> String {
    let empty = VecDeque::new();
    let history = reg.history.get(&p.id).unwrap_or(&empty);
    let blocks: String = p
        .blocks
        .iter()
        .rev()
        .take(20)
        .map(|b| {
            format!(
                r#"<tr><td>{}</td><td class="mono">{}</td><td class="mono">{}</td><td>{}</td></tr>"#,
                b.chain, b.height, b.hash, ago(b.at)
            )
        })
        .collect();
    let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
    let offline_warning = if !p.online() && p.last_heartbeat > 0 {
        format!(
            r#"<p class="note" style="border-color:var(--red)">This pool has been OFFLINE since its last heartbeat {}.</p>"#,
            ago(p.last_heartbeat)
        )
    } else {
        String::new()
    };
    let body = format!(
        r#"<h1>{name} <span class="badge">{status}</span></h1>
<p class="sub mono">chain {chain} · {algo} · fee {fee}% · blockle {version} · stratum+tcp://{stratum}</p>
<p class="sub">Last heartbeat: {hb} · stratum probe: {probe} ({probe_ago})</p>
{offline_warning}
<h2>Live Statistics <span class="badge">operator-reported</span></h2>
<div class="cards">{c1}{c2}{c3}{c4}{c5}{c6}{c7}{c8}</div>
<h2>Charts <span class="badge">48h · 30s cycles</span></h2>
{spark_pool}{spark_net}{spark_miners}
<h2>Blocks found <span class="badge">evidence hashes operator-reported</span></h2>
<table><tr><th>Chain</th><th>Height</th><th>Hash</th><th>When</th></tr>{blocks}</table>
<h2>Proof of Blocks</h2>
<p><a href="/api/pools/{id}">JSON for this pool →</a></p>"#,
        name = esc_html(&p.name),
        status = status_dot(p),
        chain = esc_html(&p.chain),
        algo = esc_html(&p.algorithm),
        fee = p.fee_percent,
        version = if p.version.is_empty() { "?".to_string() } else { esc_html(&p.version) },
        stratum = esc_html(&public_stratum(&p.stratum)),
        hb = ago(p.last_heartbeat),
        probe = if p.stratum_reachable { format!("reachable {}", icon("check")) } else { "unreachable".to_string() },
        probe_ago = ago(p.last_probe),
        c1 = card("Hashrate", fmt_hashrate(p.stats.pool_hashrate)),
        c2 = card("Miners", p.stats.miners.to_string()),
        c3 = card("Workers", p.stats.workers.to_string()),
        c4 = card("Block height", p.stats.block_height.to_string()),
        c5 = card("Network hashrate", fmt_hashrate(p.stats.network_hashrate)),
        c6 = card("Network difficulty", format!("{:.3e}", p.stats.network_difficulty)),
        c7 = card("Shares submitted", p.stats.shares_submitted.to_string()),
        c8 = card("Blocks found", p.blocks.len().to_string()),
        spark_pool = sparkline_titled(history, |s| s.pool_hashrate, "Pool hashrate", fmt_hashrate),
        spark_net = sparkline_titled(history, |s| s.network_hashrate, "Network hashrate", fmt_hashrate),
        spark_miners = sparkline_titled(history, |s| s.miners as f64, "Miners", |v| format!("{v:.0}")),
        id = p.id,
    );
    page_shell(&esc_html(&p.name), body)
}

fn page_chain(reg: &Registry, name: &str) -> String {
    let chains = chains_json(reg);
    let info = chains["chains"]
        .as_array()
        .and_then(|a| a.iter().find(|c| c["chain"] == *name).cloned());
    let Some(info) = info else {
        let ename = esc_html(name);
        return page_shell(&ename, format!("<h1>{ename}</h1><p class='sub'>No Blockle pools mine this chain yet.</p>"));
    };
    let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
    let rows: String = reg
        .pools
        .values()
        .filter(|p| p.chain == name)
        .map(|p| {
            format!(
                r#"<tr><td><a href="/pool/{id}">{pname}</a></td><td class="mono">{hr}</td><td class="mono">{miners}</td><td class="mono">{fee}%</td><td>{status}</td></tr>"#,
                id = p.id,
                pname = esc_html(&p.name),
                hr = fmt_hashrate(p.stats.pool_hashrate),
                miners = p.stats.miners,
                fee = p.fee_percent,
                status = status_dot(p),
            )
        })
        .collect();
    let body = format!(
        r#"<h1>{name}</h1>
<p class="sub mono">algorithm: {algo}</p>
<div class="cards">{c1}{c2}{c3}{c4}{c5}</div>
<h2>Blockle Pools Mining This Chain</h2>
<table><tr><th>Pool</th><th>Hashrate*</th><th>Miners*</th><th>Fee</th><th>Status</th></tr>{rows}</table>
<p class="note">* operator-reported.</p>"#,
        name = esc_html(name),
        algo = esc_html(info["algorithm"].as_str().unwrap_or("?")),
        c1 = card("Blockle pools", info["pools"].to_string()),
        c2 = card("Block height", info["block_height"].to_string()),
        c3 = card("Network hashrate", fmt_hashrate(info["network_hashrate"].as_f64().unwrap_or(0.0))),
        c4 = card("Blockle hashrate", fmt_hashrate(info["total_blockle_hashrate"].as_f64().unwrap_or(0.0))),
        c5 = card("Blockle miners", info["total_blockle_miners"].to_string()),
    );
    page_shell(&esc_html(name), body)
}

fn page_algorithms(reg: &Registry) -> String {
    let mut algos: HashMap<&str, usize> = HashMap::new();
    for p in reg.pools.values() {
        *algos.entry(p.algorithm.as_str()).or_default() += 1;
    }
    let rows: String = algos
        .iter()
        .map(|(a, n)| format!(r#"<tr><td>{a}</td><td class="mono">{n}</td></tr>"#, a = esc_html(a), n = n))
        .collect();
    let body = format!(
        r#"<h1>Algorithms</h1>
<p class="sub">Only algorithms observed from actually registered pools are listed — nothing is assumed supported.
Blockle's built-in adapter covers the SHA-256d bitcoind family; other algorithms join through the adapter system (<a href="/developers">see Developers</a>).</p>
<table><tr><th>Algorithm</th><th>Registered pools</th></tr>{rows}</table>
{empty}"#,
        empty = if algos.is_empty() {
            r#"<p class="sub">No pools registered yet.</p>"#
        } else {
            ""
        }
    );
    page_shell("Algorithms", body)
}

fn page_status(reg: &Registry) -> String {
    let ok = |b: bool| if b { r#"<span class="dot on"></span>operational"# } else { r#"<span class="dot off"></span>degraded"# };
    let cycle_fresh = now_unix().saturating_sub(reg.last_monitor_cycle) < 120;
    let body = format!(
        r#"<h1>Network Status</h1>
<table>
<tr><td>{domain}</td><td>{a}</td></tr>
<tr><td>Public API</td><td>{a}</td></tr>
<tr><td>Pool registry</td><td>{a}</td></tr>
<tr><td>Monitoring service</td><td>{b}</td></tr>
<tr><td>Registry store</td><td>{a}</td></tr>
</table>
<p class="sub mono">last monitoring cycle: {cycle} · uptime: {up}s · registered pools: {pools}</p>"#,
        a = ok(true),
        domain = site_domain(),
        b = ok(cycle_fresh || reg.last_monitor_cycle == 0),
        cycle = if reg.last_monitor_cycle == 0 { "pending (starts 30s after boot)".to_string() } else { ago(reg.last_monitor_cycle) },
        up = now_unix() - reg.started,
        pools = reg.pools.len(),
    );
    page_shell_seo(
        "Network Status — Blockle pools & BLOCK chain",
        "Live status of Blockle mining pools and the BLOCK chain: height, supply, active PoW lanes, pool hashrate and worker counts.",
        "/status", "", body)
}

/// Normalize the two live-stats shapes (chain-node stratum files and
/// AutoPool dashboard stats.json) into one view.
fn norm_stat<'a>(st: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    keys.iter().find_map(|k| st.get(*k)).filter(|v| !v.is_null())
}

fn stat_hashrate(st: &Value) -> f64 {
    norm_stat(st, &["hashrate_sols_est", "hashrate_est"]).and_then(|v| v.as_f64()).unwrap_or(0.0)
}

/// Format a pool's rate with the CORRECT unit for its algorithm: Equihash
/// lanes are solutions/second (Sol/s); every other (ASIC) lane is hashes/second
/// (H/s). Keeps the display honest — a 43 TH/s sha256d pool must not read "TSol/s".
fn fmt_pool_rate(st: &Value) -> String {
    let v = stat_hashrate(st);
    if stat_algo(st) == "equihash" {
        fmt_sols(v)
    } else {
        fmt_hashrate(v)
    }
}

fn stat_miners(st: &Value) -> u64 {
    norm_stat(st, &["workers", "miners_connected", "miners"]).and_then(|v| v.as_u64()).unwrap_or(0)
}

fn stat_blocks_found(st: &Value) -> u64 {
    match norm_stat(st, &["blocks_found"]) {
        Some(Value::Array(a)) => a.len() as u64,
        Some(v) => v.as_u64().unwrap_or(0),
        None => 0,
    }
}

/// Canonical lane name: lowercase, strip separators so "SHA-256d",
/// "sha256d" and "Sha256D" all land in the same group.
fn canonical_algo(raw: &str) -> String {
    raw.chars().filter(|c| c.is_ascii_alphanumeric()).collect::<String>().to_lowercase()
}

fn stat_algo(st: &Value) -> String {
    let raw = norm_stat(st, &["algorithm"]).and_then(|v| v.as_str()).unwrap_or("equihash");
    canonical_algo(raw)
}

/// Replace a bind/unroutable host (0.0.0.0, [::], 127.0.0.1) in a stratum
/// address with the public site domain, preserving the port. Pools bind
/// to 0.0.0.0 but must advertise a reachable host.
fn public_stratum(addr: &str) -> String {
    let body = addr.strip_prefix("stratum+tcp://").unwrap_or(addr);
    let port = body.rsplit(':').next().unwrap_or("");
    let host = body.rsplitn(2, ':').nth(1).unwrap_or(body);
    let needs = host == "0.0.0.0" || host == "[::]" || host == "127.0.0.1" || host == "localhost";
    let hostport = if needs {
        format!("{}:{}", site_domain(), port)
    } else {
        body.to_string()
    };
    format!("stratum+tcp://{hostport}")
}

/// Make a pool's own stats payload fit to publish.
///
/// Two things are wrong at the source and both matter to anyone ingesting
/// this feed rather than reading it:
///
/// * `stratum` is the BIND address — pools listen on `0.0.0.0`, and a miner
///   handed `0.0.0.0:3355` by an aggregator has been given an endpoint that
///   cannot be connected to. `public_stratum` already does this rewrite for
///   the site's own pages; it was simply never applied to the raw feed.
/// * `hashrate_est` arrives as `-0.0` on an idle pool, which is `0` for every
///   purpose except how it prints — and "-0" in a listing looks like a fault.
///
/// Left as a view rather than fixed in each pool: this is the one place every
/// feed passes through, including any served from a host we do not control.
fn mps_public(v: Value) -> Value {
    let mut v = v;
    for key in ["stratum", "endpoint"] {
        if let Some(raw) = v.get(key).and_then(|x| x.as_str()) {
            if !raw.is_empty() {
                let fixed = public_stratum(raw);
                v[key] = json!(fixed);
            }
        }
    }
    for key in ["hashrate_est", "hashrate_sols_est", "pool_balance"] {
        if let Some(n) = v.get(key).and_then(|x| x.as_f64()) {
            if n == 0.0 {
                v[key] = json!(0);
            }
        }
    }
    v
}

fn stat_endpoint(st: &Value) -> String {
    let raw = norm_stat(st, &["endpoint", "stratum"]).and_then(|v| v.as_str()).unwrap_or("");
    public_stratum(raw)
}

fn stat_coin(st: &Value) -> String {
    norm_stat(st, &["coin", "chain"]).and_then(|v| v.as_str()).unwrap_or("BLOCK").to_string()
}

/// How the pool's coin is shown to miners: parent pools mine the parent
/// AND BLOCK, so advertise both.
fn display_coin(st: &Value) -> String {
    let c = stat_coin(st);
    if c == "BLOCK" { c } else { format!("{c} + BLOCK") }
}

fn stat_mode(st: &Value) -> String {
    norm_stat(st, &["mode", "scheme"]).and_then(|v| v.as_str()).unwrap_or("solo").to_string()
}

/// Example miner invocation per algorithm family for the pool pages.
/// `addr_hint` is the username placeholder — a BLOCK address for the BLOCK
/// pools, or the parent chain's own address for merged-mining parent pools.
fn miner_example(algo: &str, endpoint: &str, addr_hint: &str) -> String {
    let (prog, extra) = match algo {
        "equihash" => ("<equihash miner (EWBF/lolMiner-class)>", " --pers auto"),
        "scrypt" => ("cgminer --scrypt", ""),
        "x11" => ("<x11 miner>", ""),
        _ => ("cgminer", ""),
    };
    format!("{prog} -o {endpoint} -u {addr_hint}.rig1 -p x{extra}")
}

fn page_pool_detail(name: &str, st: &Value) -> String {
    let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
    let algo = stat_algo(st);
    let endpoint = stat_endpoint(st);
    let coin = stat_coin(st);
    let shown = display_coin(st);
    let is_block_pool = coin == "BLOCK";
    let addr_hint = if is_block_pool { "block1YOURADDRESS".to_string() } else { format!("your{coin}ADDRESS") };
    let miners_rows: String = st.get("miners_detail").and_then(|v| v.as_array()).map(|ms| {
        ms.iter().map(|m| format!(
            r#"<tr><td class="mono">{}</td><td class="mono">{:.2}</td><td class="mono">{}</td><td class="mono">{}</td></tr>"#,
            clean(m["worker"].as_str().unwrap_or("?")),
            m["hashrate_est"].as_f64().unwrap_or(0.0),
            m["accepted"].as_u64().unwrap_or(0),
            m["rejected"].as_u64().unwrap_or(0),
        )).collect()
    }).unwrap_or_default();
    let miners_section = if miners_rows.is_empty() {
        r#"<p class="sub">No miners connected right now — be the first.</p>"#.to_string()
    } else {
        format!(
            r#"<p class="sub">Find your rig by the address you authorized with.</p>
<table><tr><th>worker</th><th>hashrate est</th><th>accepted</th><th>rejected</th></tr>{miners_rows}</table>"#
        )
    };
    let blocks_rows: String = st.get("recent_blocks").and_then(|v| v.as_array()).map(|bs| {
        bs.iter().map(|b| {
            let h = b["height"].as_u64().unwrap_or(0);
            let hash = b["hash"].as_str().unwrap_or("");
            let link = if is_block_pool {
                format!(r#"<a href="/explorer/block/{hash}">{}…</a>"#, &hash[..16.min(hash.len())])
            } else {
                format!("{}…", &hash[..16.min(hash.len())])
            };
            format!(
                r#"<tr><td class="mono">{h}</td><td class="mono">{link}</td><td class="mono">{}</td><td class="mono">{}</td></tr>"#,
                clean(b["finder"].as_str().unwrap_or("?")),
                ago_ts(b["time"].as_u64().unwrap_or(0)),
            )
        }).collect()
    }).unwrap_or_default();
    let payout_copy = match stat_mode(st).as_str() {
        "solo" | "solo-direct" => "Solo: every job's coinbase pays <b>your</b> address directly (minus the 1% fee). A block you find is yours at coinbase maturity — the pool never holds your funds.",
        "pplns" => "PPLNS: shares are difficulty-weighted over a rolling window; found blocks settle on-chain to every contributor automatically after coinbase maturity (1% fee).",
        _ => "Payouts per the pool's configured scheme (1% fee).",
    };
    let body = format!(
        r##"<h1>{shown} · {name} <span class="badge">{algo}</span></h1>
<div class="cards">{c1}{c2}{c3}{c4}</div>
<h2>Connect</h2>
<pre><code>{endpoint}
username: {user_line}     password: {pass_line}

# example
{example}</code></pre>
<p class="sub">{payout_note}</p>
<p class="sub">{payout_copy}</p>
<h2>Miners connected <span class="badge">live</span></h2>
{miners_section}
<h2>Recent blocks</h2>
<table><tr><th>height</th><th>hash</th><th>finder</th><th>when</th></tr>{blocks_rows}</table>
<h2>Stats API</h2>
<p class="sub mono"><a href="/api/mps/{name}">https://{domain}/api/mps/{name}</a> — MiningPoolStats-compatible JSON, updated every 15 s.</p>
<p class="sub"><a href="/mine">← all pools</a></p>"##,
        shown = shown,
        name = name,
        algo = algo,
        c1 = card("Pool hashrate", fmt_pool_rate(st)),
        c2 = card("Miners", stat_miners(st).to_string()),
        c3 = card("Blocks found", stat_blocks_found(st).to_string()),
        c4 = card("Fee", format!("{}%", norm_stat(st, &["fee_percent"]).and_then(|v| v.as_f64()).unwrap_or(1.0))),
        endpoint = endpoint,
        user_line = if is_block_pool { "block1…youraddress.rigname".to_string() } else { format!("your {coin} payout address . rigname") },
        pass_line = if is_block_pool { "x".to_string() } else { format!("x  (or your {coin} address, if your miner fixes the username)") },
        payout_note = if is_block_pool {
            "Mining BLOCK — paid in BLOCK.".to_string()
        } else {
            format!("This pool mines <b>{coin}</b> (you're paid in {coin}) and merge-mines <b>BLOCK</b> for free. Put your {coin} address as the username — all your rigs under one address aggregate for payout.")
        },
        example = miner_example(&algo, &endpoint, &addr_hint),
        payout_copy = payout_copy,
        miners_section = miners_section,
        blocks_rows = blocks_rows,
        domain = site_domain(),
    );
    page_shell(&format!("{shown} {name} pool"), body)
}

/// The Kaspa + ZKAS + BLOCK lanes: solo, non-custodial, two coins per share.
///
/// WRITTEN AROUND WHAT IS AND IS NOT TRUE, because the page this replaced
/// promised a three-coins-from-one-share pool with a 1% fee and an accrual
/// system, and none of those exist. A solved kHeavyHash header belongs to ONE
/// parent chain — the proof covers `pre_pow_hash`, which commits to the parent
/// set and merkle root, and those differ between Kaspa and ZKas. So there are
/// two lanes, each paying its parent plus BLOCK.
///
/// Solo removes the hard part: the payout address goes into the coinbase the
/// parent node builds, so there is no pool wallet, no fee mechanism, and
/// nothing to accrue. The stratum username carries both addresses
/// (`parent+block.worker`), which fits because only two are needed per lane.
fn page_mine_kaspa() -> String {
    // NOTE ON HONESTY, because this page replaced one that overclaimed.
    //
    // The previous version promised "one share · three chains", `kaspa1…`
    // bech32 addresses, a BLOCK payout in the stratum password, and an accrual
    // system that held unclaimed ZKAS and BLOCK against your Kaspa address.
    // None of that is how the pool works:
    //
    //   * one solved header belongs to ONE parent chain. kHeavyHash covers
    //     `pre_pow_hash`, which commits to the parent set and merkle root, and
    //     those differ between Kaspa and ZKas. Two lanes, not one-for-three.
    //   * the addresses are CashAddr with a COLON (`kaspa:q…`), not bech32.
    //   * the payout address is the stratum USERNAME, and BLOCK rides along
    //     after a `+`. Nothing reads the password.
    //   * there is no accrual and no custody. The coinbase pays the miner.
    //
    // Anything stated here is something the running pool actually does.
    let domain = site_domain();
    // Read ONCE: the panel and the claim row must not disagree because they
    // each hit the pool at a different moment.
    let info = trio_info();
    let total_found: u64 = info
        .as_ref()
        .and_then(|i| i.get("blocks"))
        .and_then(|v| v.as_object())
        .map(|m| m.values().filter_map(|v| v.as_u64()).sum())
        .unwrap_or(0);
    let found_claim = if total_found > 0 {
        format!(
            "<b style=\"color:#7fe0a8\">yes</b> — {total_found} block(s) found and paid by \
             coinbase to the finder's own address"
        )
    } else {
        String::from(
            "<b style=\"color:#ffd08a\">not yet</b> — no block has been found on this pool",
        )
    };
    let found_section = trio_found_html();
    let body = format!(
        r##"<h1>Kaspa + ZKAS + BLOCK <span class="badge">solo · non-custodial</span></h1>

<p class="lede">kHeavyHash ASICs mine Kaspa. <b>BLOCK and ZKas both accept a Kaspa block as their
own proof of work</b>, so every hash you compute is offered to all three chains at once — no extra
power, no second rig, no split hashrate.</p>

<div style="background:#0d1a12;border:1px solid #1f5136;border-radius:12px;padding:14px 18px;margin:16px 0">
  <b style="color:#7fe0a8">Open now.</b>
  <span style="color:#cfe3d6">Solo and non-custodial: the parent coinbase pays <b>your</b> address
  directly. The pool never holds your reward and could not take a cut — there is no pool wallet in
  the path and no withdrawal to wait for.</span>
</div>

<h2>One endpoint, three coins</h2>
<pre><code>url:      stratum+tcp://{domain}:3350
username: kaspa:&lt;kaspa address&gt;block:&lt;block address&gt;zkas:&lt;zkas address&gt;
password: x</code></pre>
<p class="sub">One connection, one job. Kaspa is the parent block; ZKas and BLOCK are both
merge-mined inside its coinbase, so nothing alternates and nothing is divided:</p>
<table>
<tr><th>coin</th><th>share of your hashrate</th><th>why</th></tr>
<tr><td><b>KAS</b></td><td><b>100%</b></td><td>the parent block itself</td></tr>
<tr><td><b>ZKAS</b></td><td><b>100%</b></td><td>merge-mined: the Kaspa coinbase carries a <code class="mono">ZKM1</code> commitment</td></tr>
<tr><td><b>BLOCK</b></td><td><b>100%</b></td><td>merge-mined: the same coinbase carries a <code class="mono">BLK1</code> commitment</td></tr>
</table>
<p class="sub">Each chain still pays only when a hash beats <b>that chain's own</b> difficulty.
Kaspa's is by far the highest, so expect BLOCK and ZKAS blocks long before a KAS one.
Name only the chains you want: <code class="mono">kaspa:…</code> without
<code class="mono">zkas:…</code> mines KAS + BLOCK, and <code class="mono">zkas:…</code> alone mines
ZKas natively with BLOCK riding on it.</p>

<h2>Why the username looks like that</h2>
<p class="sub">Each segment is <b>prefix-tagged</b>, so the order does not matter and you do not
need separators. A Kaspa address is 67 characters and contains a colon; three addresses is around
200 characters, and plenty of ASIC firmware truncates long usernames or eats punctuation. Tagging
means a mangled separator cannot silently send your reward to the wrong chain — whatever survives is
understood, and whatever does not is reported back to you.</p>
<p class="sub">A <code>+</code> between segments and a trailing <code>.worker</code> name are both
accepted and ignored, so older configs keep working.</p>
<p class="sub"><b>Kaspa-family addresses contain a colon</b> — <code class="mono">kaspa:q…</code> and
<code class="mono">zkas:q…</code>, 61 characters after the prefix. Some older guides show a
<code>kaspa1…</code> form; that is not this format and will be refused.</p>

<h2>If you get the username wrong</h2>
<p class="sub">The connection is <b>refused with the reason</b> and closed. A solo pool that accepted
a worker name as an address would let you hash for hours while the reward went somewhere else, so it
does not accept one:</p>
<pre><code>solo mode needs your kaspa:… address as the stratum username, got "rig1"</code></pre>

<h2>What is yours, and what is ours</h2>
<table>
<tr><th></th><th>who holds it</th></tr>
<tr><td>Parent block reward (KAS / ZKAS)</td><td>paid by the coinbase <b>to your address</b></td></tr>
<tr><td>BLOCK block reward</td><td>paid <b>to your BLOCK address</b></td></tr>
<tr><td>Pool fee</td><td><b>none.</b> There is no fee mechanism in a solo lane</td></tr>
</table>
<p class="sub">The trade-off of solo is variance, not fees: you are mining for whole blocks, so you
earn nothing until you find one and the full reward when you do. There is no share-based payout
because there is no pooled reward to share.</p>

<h2>What is proven, and what is not</h2>
<p class="sub">Stated plainly, because a mining endpoint is worth exactly what its weakest claim is.</p>
<table>
<tr><th>claim</th><th>status</th></tr>
<tr><td>Stratum serves jobs and accepts valid shares</td>
    <td><b style="color:#7fe0a8">verified</b> — 731 accepted, 0 rejected, against live mainnet
    templates, with an independent client's count matching the pool's</td></tr>
<tr><td>Solo payouts route to the miner's own address</td>
    <td><b style="color:#7fe0a8">verified</b> — separate payout keys per miner, each job built for
    its own address</td></tr>
<tr><td>One job really carries all three chains</td>
    <td><b style="color:#7fe0a8">verified</b> — a three-address username gets a single Kaspa job
    whose coinbase holds both commitments, checked on every job the pool hands out</td></tr>
<tr><td>ZKas accepts a merged block built by this pool</td>
    <td><b style="color:#7fe0a8">verified</b> — a block assembled from live mainnet templates was
    run through the ZKas node's own acceptance code and accepted, and the live ZKas node decodes the
    pool's proof and objects only to the (deliberately unsolved) proof of work</td></tr>
<tr><td>BLOCK consensus accepts a real Kaspa parent as proof of work</td>
    <td><b style="color:#7fe0a8">verified</b> — a mainnet Kaspa header driven through the actual
    consensus check, plus five refusal cases</td></tr>
<tr><td>Your specific ASIC firmware speaks this dialect</td>
    <td><b style="color:#ffd08a">unverified</b> — the protocol is the standard kaspa-stratum one, but
    no bzminer / lolMiner / IceRiver unit has connected yet. You may be the first</td></tr>
<tr><td>A block has been found and paid</td>
    <td>{found_claim}</td></tr>
</table>
<p class="sub">If you point real hardware at this and shares are rejected, that is a bug worth
reporting rather than a configuration mistake on your side — open an issue on
<a href="https://github.com/Blocklechain/blockle">GitHub</a> with your miner model and firmware.</p>

<h2>Why BLOCK comes free with it</h2>
<p class="sub">A Kaspa coinbase can carry arbitrary extra data. The pool writes
<code class="mono">BLK1</code> + the BLOCK block's header hash into it, and BLOCK's consensus accepts
that Kaspa block as proof of work provided its kHeavyHash meets <b>BLOCK's own</b> difficulty. So the
hash you were computing for Kaspa anyway is checked a second time against a second target. This
activated at BLOCK height 115,000 in
<a href="https://github.com/Blocklechain/blockle/releases/tag/v1.1.6">v1.1.6</a>.</p>
<p class="sub">ZKas works the same way. Its commitment is <code class="mono">ZKM1</code> + a hash
binding the ZKas block to ZKas's genesis, and when your Kaspa hash meets <b>ZKas's</b> difficulty the
pool submits the ZKas block with the solved Kaspa header attached as its proof. One Kaspa header can
therefore be a Kaspa block, a ZKas block and a BLOCK block at once — three targets, one hash. If the
ZKas node is ever unavailable the pool keeps mining KAS + BLOCK and says so in its log.</p>

{found_section}

<h2>Getting a BLOCK address</h2>
<p class="sub">Any Blockle wallet gives you one — the
<a href="https://apps.apple.com/us/app/blockle-wallet/id6831456576">iOS app</a>, the
<a href="/wallet">web wallet</a>, or a <a href="/downloads">desktop build</a>. It looks like
<code class="mono">block1…</code>.</p>
"##,
        domain = domain,
        found_claim = found_claim,
        found_section = found_section,
    );
    page_shell_seo(
        "Kaspa + ZKAS + BLOCK solo pool",
        "Solo, non-custodial kHeavyHash mining: every share is worth a Kaspa (or ZKas) block and a \
         BLOCK block. The coinbase pays your own address directly — no pool wallet, no fee, no \
         withdrawal.",
        "/mine/kaspa",
        "",
        body,
    )
}

fn page_mine(_reg: &Registry) -> String {
    let domain = site_domain();
    let body = format!(
        r##"<h1>Mine with us</h1>
<p class="sub">Two BLOCK pools, both 1% fee, both trust-minimized. Authorize with your <b>BLOCK address</b> as the stratum username (get one from the <a href="/wallet">wallet</a>) — an optional <span class="mono">.rigname</span> suffix names your worker.</p>
<div style="background:linear-gradient(135deg,#1a2233,#141821);border:1px solid #2a3647;border-radius:14px;padding:16px 20px;margin:18px 0;display:flex;gap:16px;align-items:center;flex-wrap:wrap">
  <div style="flex:1 1 320px"><div style="font-weight:700;color:#e8ebf2;margin-bottom:3px">No miner of your own? Rent hashpower.</div><div style="color:#9aa3b4;font-size:14px">Rent rigs on MiningRigRentals and point them at a Blockle stratum below &mdash; mine BLOCK with zero hardware. <span style="color:#5a6577">(partner link)</span></div></div>
  <a href="https://www.miningrigrentals.com/register?ref=2700674" target="_blank" rel="sponsored noopener" style="background:#4d8bff;color:#071018;font-weight:700;padding:10px 18px;border-radius:9px;text-decoration:none;white-space:nowrap">Rent hashpower &rarr;</a>
</div>

<div style="background:linear-gradient(135deg,#101a2b,#0d1420);border:1px solid #2b4a6f;border-radius:14px;padding:16px 20px;margin:18px 0">
  <div style="font-weight:800;color:#e8ebf2;font-size:17px;margin-bottom:4px">Kaspa + ZKAS + BLOCK &mdash; one endpoint, solo, non-custodial</div>
  <div style="color:#9aa3b4;font-size:14px;line-height:1.5">One connection earns
  <b style="color:#cfd6e4">KAS</b>, <b style="color:#cfd6e4">ZKAS</b> and <b style="color:#cfd6e4">BLOCK</b>
  &mdash; true merged mining: Kaspa is the parent and both ZKAS and BLOCK ride in its
  coinbase, so <b style="color:#cfd6e4">every</b> hash counts for all three. The coinbase pays
  <b style="color:#cfd6e4">your own address</b>: no pool wallet, <b style="color:#cfd6e4">no fee</b>,
  nothing to withdraw.
  <span style="color:#7fe0a8">Open now — one endpoint on :3350.</span></div>
  <a href="/mine/kaspa" style="display:inline-block;margin-top:11px;background:#4d8bff;color:#071018;font-weight:700;padding:9px 17px;border-radius:9px;text-decoration:none">Set up kHeavyHash mining &rarr;</a>
</div>

<h2>BLOCK · Solo <span class="badge">equihash 200,9 · reward straight to your coinbase</span></h2>
<pre><code>stratum+tcp://{domain}:3333
username: block1…youraddress.rig1     password: x</code></pre>
<p class="sub">Every job we send you pays <b>your</b> address in the coinbase (99%). Find a block, own the reward at maturity — the pool never holds your funds.</p>

<h2>BLOCK · PPLNS <span class="badge">equihash 200,9 · share-weighted payouts</span></h2>
<pre><code>stratum+tcp://{domain}:3334
username: block1…youraddress.rig1     password: x</code></pre>
<p class="sub">Shares are difficulty-weighted over a rolling window; each found block's payouts are settled on-chain automatically once the coinbase matures (100 blocks). The ledger is public.</p>

<h2>All pools by algorithm <span class="badge">live · click any pool for stats, miner lookup & connect guide</span></h2>
{algo_sections}

<h2>Parent-coin pools <span class="badge">paid in the parent coin · BLOCK merge-mined free</span></h2>
<p class="sub">These mine a parent chain and merge-mine BLOCK on the same shares. You are paid in the
parent coin; the BLOCK is extra, at no additional power. Authorize with <b>your payout address on
that coin</b> as the stratum username. All 1% fee.</p>
<table><tr><th>coin</th><th>algorithm</th><th>solo</th><th>PPLNS</th><th>you are paid in</th></tr>
{parent_coin_rows}</table>
<p class="sub">All ports are on <span class="mono">{domain}</span>, e.g.
<span class="mono">stratum+tcp://{domain}:3355</span>. Solo pays the finder's address straight from
the coinbase; PPLNS settles share-weighted once the coinbase matures.</p>

<h2>Hardware</h2>
<p class="sub">BLOCK's native lane is Equihash (200,9) — Zcash-class ASICs and GPU miners (EWBF/lolMiner-compatible stratum) connect directly today. Other ASIC families join by merge-mining through a parent pool (below). Miner-firmware byte-order quirks are still being shaken down against real hardware; if your ASIC rejects jobs, tell us on <a href="https://discord.gg/tx4MfyD9Vu">Discord</a>.</p>

<h2 id="cli">Mine from the command line <span class="badge">blockle-miner · CPU · any pool</span></h2>
<p class="sub">No mining software? <b>blockle-miner</b> is a tiny multi-algorithm CPU miner that speaks standard Stratum v1 — pick an algorithm, point it at any pool here (or anywhere else), and mine on any hardware.</p>
<p class="sub"><b>Download a prebuilt binary — no Rust needed:</b>
<a href="https://github.com/Blocklechain/blockle/releases/latest/download/blockle-miner-linux-x86_64">Linux&nbsp;x86-64</a> ·
<a href="https://github.com/Blocklechain/blockle/releases/latest/download/blockle-miner-macos-arm64">macOS&nbsp;(Apple&nbsp;Silicon)</a> ·
<a href="https://github.com/Blocklechain/blockle/releases/latest/download/blockle-miner-windows-x86_64.exe">Windows&nbsp;x64</a>
&mdash; then <span class="mono">chmod +x blockle-miner-linux-x86_64 &amp;&amp; ./blockle-miner-linux-x86_64 mine --algo sha256d --url stratum+tcp://{domain}:3340 --user block1…youraddress.rig1</span></p>
<p class="sub">Or build from source:</p>
<pre><code># build it (needs Rust: https://rustup.rs)
git clone {github}
cd blockle/blockle-miner &amp;&amp; cargo build --release

# mine the BLOCK sha256d lane with your address
./target/release/blockle-miner mine --algo sha256d \
    --url stratum+tcp://{domain}:3340 \
    --user block1…youraddress.rig1

# or ANY other Stratum v1 pool — e.g. a Litecoin/Dogecoin (Scrypt) pool
./target/release/blockle-miner mine --algo scrypt \
    --url stratum+tcp://ltc.somepool.com:3333 --user LTCADDR.rig1

# see every supported algorithm
./target/release/blockle-miner algos</code></pre>
<p class="sub">Supported algorithms: <span class="mono">sha256d, scrypt, x11, blake2b, blake2s, blake3</span>. It works with <b>any</b> Stratum v1 pool, not just Blockle's, and prints your live hashrate + accepted/rejected shares. (BLOCK's native Equihash lanes on :3333/:3334 need an Equihash miner; use the direct algo lanes above with the CLI.)</p>

<h2 id="stats">Pool stats APIs <span class="badge">MiningPoolStats-compatible JSON</span></h2>
<table><tr><th>pool</th><th>endpoint</th></tr>
<tr><td>BLOCK Solo</td><td class="mono"><a href="/api/mps/solo">https://{domain}/api/mps/solo</a></td></tr>
<tr><td>BLOCK PPLNS</td><td class="mono"><a href="/api/mps/pplns">https://{domain}/api/mps/pplns</a></td></tr>
</table>
<p class="sub">Fields: <span class="mono">hashrate_sols_est, miners, workers, fee_percent, blocks_found, last_block, recent_blocks, endpoint</span> — point MiningPoolStats (or anything else) straight at them.</p>

<h2 id="operators">Pool operators: merge-mine BLOCK <span class="badge">aux-work API</span></h2>
<p class="sub">Run a pool on Bitcoin, Litecoin/Dogecoin, Zcash, Dash or any chain on a registered ASIC algorithm? Add BLOCK to every block you mine — your miners earn it for free:</p>
<pre><code># 1. what am I committing to?
curl -s http://{domain}:8445/ -d '{{"method":"getauxchaininfo","params":[]}}'
# → {{"chainid":16972,"algorithms":["sha256d","scrypt","x11","blake2b","blake2s","blake3","eaglesong","kheavyhash","equihash"]}}

# 2. fetch aux work for your payout address + parent algorithm
curl -s http://{domain}:8445/ -d '{{"method":"createauxblock","params":["block1…pooladdr","sha256d"]}}'
# → {{"hash":"…","chainid":16972,"bits":"…","target":"…"}}

# 3. commit `hash` in your coinbase: fabe6d6d ‖ hash ‖ size_le ‖ nonce_le
#    (single-aux: size=1, nonce=0 — Namecoin-shaped, slot = chain_index)

# 4. when a parent block meets BLOCK's lane target, submit the proof
curl -s http://{domain}:8445/ -d '{{"method":"submitauxblock","params":["…hash…", {{"parent_algo":"sha256d","parent_header":[…80 bytes…],"parent_coinbase":[…],"coinbase_branch":[],"chain_branch":[],"chain_index":0}}]}}'</code></pre>
<p class="sub">Each algorithm is an independent difficulty lane, so a Scrypt parent competes only with Scrypt parents. Full validation rules are in the <a href="{github}">source</a> (<span class="mono">chain/crates/chain/src/chain.rs · check_aux_pow</span>).</p>"##,
        domain = domain,
        github = "https://github.com/blocklechain/blockle",
        parent_coin_rows = PARENT_COIN_POOLS
            .iter()
            .map(|(coin, ticker, algo, solo, pplns)| format!(
                "<tr><td><b>{coin}</b></td><td class=\"mono\">{algo}</td><td class=\"mono\">:{solo}</td><td class=\"mono\">:{pplns}</td><td class=\"mono\">{ticker} + BLOCK</td></tr>"
            ))
            .collect::<String>(),
        algo_sections = {
            // group every configured feed by its live algorithm
            let mut by_algo: Vec<(String, Vec<(String, Value)>)> = Vec::new();
            for name in pool_feed_names() {
                let Some(st) = pool_stats(&name) else { continue };
                let algo = stat_algo(&st);
                match by_algo.iter_mut().find(|(a, _)| *a == algo) {
                    Some((_, v)) => v.push((name, st)),
                    None => by_algo.push((algo, vec![(name, st)])),
                }
            }
            by_algo
                .iter()
                .map(|(algo, pools)| {
                    let rows: String = pools.iter().map(|(name, st)| format!(
                        r#"<tr><td><a href="/mine/{name}"><b>{coin} · {name}</b></a></td><td class="mono">{endpoint}</td><td class="mono">{mode}</td><td class="mono">{hr}</td><td class="mono">{miners}</td><td class="mono">{blocks}</td></tr>"#,
                        name = name,
                        coin = display_coin(st),
                        endpoint = stat_endpoint(st),
                        mode = stat_mode(st),
                        hr = fmt_pool_rate(st),
                        miners = stat_miners(st),
                        blocks = stat_blocks_found(st),
                    )).collect();
                    format!(
                        r#"<h2 style="margin-top:1.6rem">{algo} <span class="badge">{n} pool{s}</span></h2>
<table><tr><th>pool</th><th>endpoint</th><th>scheme</th><th>hashrate</th><th>miners</th><th>blocks</th></tr>{rows}</table>"#,
                        algo = algo, n = pools.len(), s = if pools.len() == 1 { "" } else { "s" }, rows = rows,
                    )
                })
                .collect::<String>()
        },
    );
    page_shell_seo(
        "Mine BLOCK — merged mining for every ASIC algo",
        "Point SHA-256, Scrypt, Equihash, X11, kHeavyHash or Eaglesong hardware at a Blockle pool and merge-mine BLOCK with no extra power. Solo or PPLNS, 1% fee.",
        "/mine", "", body)
}

/// Serve a static studio asset from the web dir on disk.
fn serve_web_file(name: &str, ct: &'static str) -> (&'static str, &'static str, Vec<u8>) {
    match std::fs::read(format!("/opt/blockle/web/{name}")) {
        Ok(b) => ("200 OK", ct, b),
        Err(_) => ("404 Not Found", "text/plain; charset=utf-8", b"not found".to_vec()),
    }
}

/// Append a dismissible bottom bar to every HTML page warning of the Blockle
/// Intelligence consensus activation at block 18888. Wallet pages get a
/// wallet-user message (update + back up wallet.json); all other pages get the
/// node-operator/miner upgrade message. Self-removes once the chain passes 18888.
/// `/v1` — the v1.0.0 consensus upgrade, and the incident that caused it.
///
/// This page exists because the upgrade changes what BLOCK *is*. Alienbeing LLC
/// gains the ability to move holder balances under a two-key authority. A
/// holder who was not told that is holding a different asset from the one they
/// believe they hold, so the disclosure is part of the change rather than
/// commentary on it — and it has to be published BEFORE activation, not after.
///
/// Written plainly and without euphemism on purpose. "An incident affecting a
/// liquidity pool" would be the normal phrasing and it would be a way of not
/// saying that 49,918 BLOCK was taken because a web endpoint let the caller
/// state its own prices.
fn page_v1() -> String {
    r##"<!doctype html><html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Blockle v1.0.0 — consensus upgrade at block 88,888</title>
<meta name="description" content="Blockle v1.0.0 activates at block 88,888. It adds a two-key, rate-limited recovery authority held by Alienbeing LLC, following the theft of 49,918.45 BLOCK from the Liquidity treasury on 26 November 2026. Node operators and miners must upgrade.">
<meta name="robots" content="index,follow">
<link rel="canonical" href="https://blockle.org/v1">
<link rel="icon" href="/favicon.ico">
<style>
:root{--ground:#0a0d14;--surface:#111725;--line:#1d2535;--text:#e8ebf2;--muted:#8b93a6;--accent:#4d8bff;--warn:#f5a623;--bad:#ff5d6a;--mono:ui-monospace,"SF Mono",Menlo,Consolas,monospace;--sans:system-ui,-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif}
@media(prefers-color-scheme:light){:root{--ground:#eef1f7;--surface:#fff;--line:#dde3ee;--text:#0b0f1a;--muted:#56617a;--accent:#2f6bf0}}
:root[data-theme="dark"]{--ground:#0a0d14;--surface:#111725;--line:#1d2535;--text:#e8ebf2;--muted:#8b93a6;--accent:#4d8bff}
:root[data-theme="light"]{--ground:#eef1f7;--surface:#fff;--line:#dde3ee;--text:#0b0f1a;--muted:#56617a;--accent:#2f6bf0}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--text);font-family:var(--sans);line-height:1.65;-webkit-font-smoothing:antialiased}
.wrap{max-width:760px;margin:0 auto;padding:0 24px}
a{color:var(--accent)}
header{border-bottom:1px solid var(--line);padding:18px 0}
header .wrap{display:flex;align-items:center;gap:10px}
.brand{font-weight:800;font-size:17px;letter-spacing:-.02em;color:var(--text);text-decoration:none}
h1{font-size:clamp(28px,5vw,40px);line-height:1.15;letter-spacing:-.03em;margin:34px 0 6px}
h2{font-size:20px;letter-spacing:-.01em;margin:38px 0 10px;padding-top:16px;border-top:1px solid var(--line)}
.lede{font-size:18px;color:var(--muted);margin:0 0 8px}
.eyebrow{font-family:var(--mono);font-size:11.5px;letter-spacing:.2em;text-transform:uppercase;color:var(--warn);font-weight:600}
.card{background:var(--surface);border:1px solid var(--line);border-radius:12px;padding:16px 18px;margin:18px 0}
.card.warn{border-color:var(--warn)}
code,.mono{font-family:var(--mono);font-size:13px;word-break:break-all}
table{width:100%;border-collapse:collapse;margin:14px 0;font-size:14px}
th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--muted);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.06em}
td.n{font-family:var(--mono);font-variant-numeric:tabular-nums;white-space:nowrap}
.scroll{overflow-x:auto}
ul{padding-left:20px}li{margin:6px 0}
footer{border-top:1px solid var(--line);margin-top:48px;padding:22px 0 60px;color:var(--muted);font-size:13px}
</style></head><body>
<header><div class="wrap"><a class="brand" href="/">Blockle</a><span style="color:var(--muted)">/ v1.0.0</span></div></header>
<div class="wrap">

<p class="eyebrow" style="margin-top:30px">Consensus upgrade &middot; block 88,888</p>
<h1>Blockle v1.0.0</h1>
<p class="lede">A two-key, rate-limited recovery authority, added after 49,918.45&nbsp;BLOCK
was taken from the Liquidity treasury on 26&nbsp;November&nbsp;2026.</p>

<div class="card warn">
<b>If you run a node or mine Blockle, you must upgrade before block 88,888.</b>
A node on an older binary will reject blocks that follow the new rule and will
fork off the network. Wallets with an embedded node are affected the same way —
update the app. Wallets that only talk to a remote node are not.
</div>

<h2>What happened</h2>
<p>At 23:15:51&nbsp;CET on 26&nbsp;November a request to the Liquidity swap endpoint
exchanged <code>0.0000000000000000001&nbsp;SOL</code> for <b>49,918.44927956&nbsp;BLOCK</b>,
and it settled on chain in block&nbsp;86,030.</p>
<p>The endpoint calculated the trade from a price <em>supplied in the request</em>.
A dust input paired with an asserted astronomical price produced any dollar
figure the caller wanted, and that figure bought BLOCK at the curve price. The
same party probed the endpoint ten times beforehand, and the same host also sent
forged <code>support@blockle.org</code> mail and ran roughly 2,900 SSH
authentication attempts against the server. None of those succeeded; the pricing
bug did.</p>
<p>The treasury was left holding 0.0124469 of a 50,000&nbsp;BLOCK seed.</p>

<h2>What was not affected</h2>
<ul>
<li><b>The chain was not exploited.</b> Block 86,030 is a valid, correctly signed
transaction. The ledger did what it was told; a web service decided to pay out.</li>
<li><b>No wallet, seed or private key was involved.</b> Nothing about the
post-quantum key derivation or the wallet software was implicated.</li>
<li><b>No customer funds.</b> The coins taken were the pool's own inventory.</li>
<li><b>Mining, emission and the supply schedule</b> are untouched.</li>
</ul>

<h2>What is already fixed</h2>
<ul>
<li>Swap pricing is now resolved <b>server-side</b>. A price in a request is
ignored, and a coin the server cannot price is refused rather than guessed at.</li>
<li>A per-coin minimum trade size, so a dust input is not a trade.</li>
<li>A per-swap ceiling, so no single request can drain inventory.</li>
<li>On-chain settlement for the pool is <b>disabled</b> until aggregate
rate-limiting and a bounded hot-wallet float are in place.</li>
</ul>

<h2>What v1.0.0 adds, and what it means for holders</h2>
<p>Read this part carefully, because it changes the asset.</p>
<p><b>Alienbeing LLC, which owns Blockle, can move BLOCK balances.</b> The
authority is deliberately constrained, and the constraints are enforced by
consensus rather than by policy:</p>
<div class="scroll"><table>
<tr><th>Constraint</th><th>Effect</th></tr>
<tr><td>Two-of-two signatures</td><td>Two independent ML-DSA-44 post-quantum keys, both required. One compromised key authorises nothing.</td></tr>
<tr><td class="n">100,000 BLOCK / 7 days</td><td>A rolling cap measured in consensus time. Even with both keys, no more than this can move per window — so a key compromise is bounded and there is time to publish replacement addresses.</td></tr>
<tr><td>Strictly increasing nonce</td><td>A recovery transaction cannot be captured and replayed.</td></tr>
<tr><td>Moves only</td><td>It cannot create BLOCK, cannot exceed what the named outputs hold, and cannot alter emission.</td></tr>
<tr><td>Height-gated</td><td>Inert below block 88,888. Every earlier block validates exactly as before.</td></tr>
</table></div>
<p>The two authority addresses are compiled into the software and published here.
Changing either requires a new release and a new activation height that every
node must adopt — the same bar as any other consensus change. There is no
runtime switch, no administrative endpoint, and no way to widen the authority
without the network's participation.</p>
<div class="card">
<div class="mono">block1vky3mpkfhrvf8rn8ujymeuxdsdwyxtv849ue3e5ec5yz33f8u3psqryh6r</div>
<div class="mono" style="margin-top:6px">block1k4d3vs23e7cej2kxmu6lm84x8nlp2jqe6xqaf9vdlu2z9q93vvcscm8qfm</div>
</div>
<p>Both private keys were generated in volatile memory, exported under separate
passphrases, and erased from the server. Neither was ever written to that
machine's persistent storage, and nothing running on it can sign a recovery
transaction.</p>
<p>If a recovery authority is not acceptable to you, that is a reasonable
position, and this page exists so the choice is yours to make rather than one
made for you quietly.</p>

<h2>Timing</h2>
<div class="scroll"><table>
<tr><th>Block</th><th></th></tr>
<tr><td class="n">86,030</td><td>The theft settled</td></tr>
<tr><td class="n">88,888</td><td>v1.0.0 activates &mdash; <span id="eta" class="mono">checking&hellip;</span></td></tr>
</table></div>
<p>Blocks arrive roughly every 16&nbsp;seconds across the ten merge-mined lanes,
so the window from publication to activation is on the order of hours. That is
shorter than the notice given for previous upgrades, and the reason is that the
authority is of no use after the coins move.</p>

<h2>Still outstanding</h2>
<p>Stated here rather than left for someone to discover:</p>
<ul>
<li>The 49,918.45&nbsp;BLOCK has not been recovered. It is unmoved at
<code>block1dt0tm0v5gvpz6lp80nkcjkp2wkf3pfxtwt3q4ua4xlspezl64tps9mjj58</code>.</li>
<li>The pool's price curve is still derived partly from the fraudulent swap flow
and will be corrected.</li>
<li>Pool settlement stays disabled until the remaining rate limits ship.</li>
</ul>

<footer><div>Blockle is the intellectual property of Alienbeing LLC. All rights reserved.</div>
<div style="margin-top:6px"><a href="/">Home</a> &middot; <a href="/terms">Terms</a> &middot; <a href="/network">Network</a> &middot; <a href="https://github.com/blocklechain/blockle">Source</a></div></footer>
</div>
<script>
fetch('/api/explorer/stats').then(function(r){return r.json()}).then(function(d){
  var e=document.getElementById('eta');if(!e||!d)return;var h=d.height||0;
  if(!h){e.textContent='height unavailable';return}
  if(h>=88888){e.textContent='active since block '+h.toLocaleString();return}
  var left=88888-h,hrs=Math.round(left*16.4/3600);
  e.textContent=left.toLocaleString()+' blocks to go'+(hrs>0?' (~'+hrs+' h)':'');
}).catch(function(){});
</script>
</body></html>"##
        .to_string()
}

/// Content-Type from a file extension — the web wallet SPA ships many asset types
/// and (unlike every other page here) is served through one prefix handler rather
/// than an explicit arm per file.
fn mime_for(path: &str) -> &'static str {
    match path.rsplit('.').next().unwrap_or("") {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "application/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "webmanifest" => "application/manifest+json",
        "wasm" => "application/wasm",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "ico" => "image/x-icon",
        "woff2" => "font/woff2",
        "map" => "application/json; charset=utf-8",
        _ => "application/octet-stream",
    }
}

/// Serve the web-wallet SPA + its assets from /opt/blockle/web/wallet/.
///   /wallet            -> wallet.html (shell)
///   /wallet/<file>     -> the file, MIME by extension
///   /wallet/<route>    -> wallet.html (client-router fallback; no dot in the name)
/// `..` is rejected (no path traversal out of the wallet dir).
fn serve_wallet(path: &str) -> (&'static str, &'static str, Vec<u8>) {
    let rest = path.strip_prefix("/wallet").unwrap_or("").trim_start_matches('/');
    if rest.contains("..") {
        return ("400 Bad Request", "text/plain; charset=utf-8", b"bad path".to_vec());
    }
    if rest.is_empty() {
        return serve_web_file("wallet/wallet.html", "text/html; charset=utf-8");
    }
    match std::fs::read(format!("/opt/blockle/web/wallet/{rest}")) {
        Ok(b) => ("200 OK", mime_for(rest), b),
        // A dotted name that is missing is a real 404 (asset); a bare path is a client route.
        Err(_) if rest.contains('.') => {
            ("404 Not Found", "text/plain; charset=utf-8", b"not found".to_vec())
        }
        Err(_) => serve_web_file("wallet/wallet.html", "text/html; charset=utf-8"),
    }
}

/// /buy configuration — operator-set at /var/lib/blockle-biz/buy-config.json.
/// Falls back to an honest "not configured" default (empty reserve addresses →
/// the page shows "price discovery not started"). Never fabricates values.
///
/// Compliance/payment-rail fields (consumed by services/x402-buy and
/// services/settlement) ship with safe, honest defaults:
///   facilitatorUrl               — "" (no x402 facilitator wired)
///   networkId                    — "base-sepolia" (TESTNET-FIRST)
///   confirmationDepth            — reorg-safety confirmations before payout
///   dailyUsdcCap                 — 0 (no USDC moves until an operator sets it)
///   perSellAvailabilityFraction  — 0 (no sell liquidity exposed until set)
///   mainnet_enabled              — false; flip to true ONLY after a recorded
///                                  legal/compliance review (see AGENTS.md).
// ================================================================================================
// MoonPay URL signing (production security)
// ================================================================================================
//
// MoonPay recommends signing the buy-widget URL's query string with the secret
// key (HMAC-SHA256 → base64 → url-encoded → appended as &signature=). The
// *publishable* key (pk_test_/pk_live_) is embedded client-side; the *secret*
// key is NEVER hardcoded, committed, or logged — it only ever lives here,
// loaded from env MOONPAY_SECRET or /var/lib/blockle-biz/moonpay-secret. For
// sandbox (pk_test) no secret is required and unsigned URLs work; the secret is
// only needed for production (pk_live) signed URLs.

/// Load the MoonPay secret key, preferring the env var over the on-disk file.
/// Returns None when nothing is configured (sandbox path). The value is never
/// logged.
fn moonpay_secret() -> Option<String> {
    if let Ok(s) = std::env::var("MOONPAY_SECRET") {
        let s = s.trim().to_string();
        if !s.is_empty() {
            return Some(s);
        }
    }
    fs::read_to_string("/var/lib/blockle-biz/moonpay-secret")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Sign a MoonPay widget URL. With a secret configured, appends
/// `&signature=<urlencoded base64 HMAC-SHA256(secret, query-string)>` and
/// returns `{"url": <signed>, "signed": true}`. Without a secret, returns
/// `{"url": <unchanged>, "signed": false}` (sandbox works unsigned).
fn moonpay_sign(widget_url: &str) -> (&'static str, &'static str, Vec<u8>) {
    let widget_url = widget_url.trim();
    if widget_url.is_empty() {
        return (
            "400 Bad Request",
            "application/json",
            json!({"error": "missing url"}).to_string().into_bytes(),
        );
    }
    let secret = match moonpay_secret() {
        Some(s) => s,
        None => {
            return (
                "200 OK",
                "application/json",
                json!({"url": widget_url, "signed": false}).to_string().into_bytes(),
            );
        }
    };
    // Sign the query string INCLUDING the leading '?'. If the URL somehow has
    // no query string there is nothing meaningful to sign — return unchanged.
    let Some(qs_start) = widget_url.find('?') else {
        return (
            "200 OK",
            "application/json",
            json!({"url": widget_url, "signed": false}).to_string().into_bytes(),
        );
    };
    let query_string = &widget_url[qs_start..];
    let mac = hmac_sha256(secret.as_bytes(), query_string.as_bytes());
    let signature = url_encode(&base64_encode(&mac));
    let signed = format!("{widget_url}&signature={signature}");
    (
        "200 OK",
        "application/json",
        json!({"url": signed, "signed": true}).to_string().into_bytes(),
    )
}

// ================================================================================================
// agent telemetry collector
// ================================================================================================

/// Per-IP-hash sliding-window counters (window-start unix, count-in-window).
/// Keyed by the same non-reversible hash we persist, so no raw IP is ever held
/// in memory either.
static TELEMETRY_RATE: OnceLock<Mutex<HashMap<String, (u64, u64)>>> = OnceLock::new();

/// Per-process random salt for the source-IP hash. Re-rolled every restart so
/// the stored hashes are not correlatable across deployments.
static TELEMETRY_SALT: OnceLock<[u8; 32]> = OnceLock::new();

fn telemetry_salt() -> &'static [u8; 32] {
    TELEMETRY_SALT.get_or_init(|| {
        use sha2::{Digest, Sha256};
        let mut h = Sha256::new();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        h.update(now.to_le_bytes());
        h.update(std::process::id().to_le_bytes());
        // Address of a stack local adds a little non-determinism (ASLR).
        let anchor = &now as *const _ as usize;
        h.update(anchor.to_le_bytes());
        let mut out = [0u8; 32];
        out.copy_from_slice(&h.finalize());
        out
    })
}

/// Non-reversible short hash of the source IP (salted SHA-256, 16 hex chars).
/// Returns "unknown" when the peer address was unavailable.
fn source_ip_hash(ip: Option<std::net::IpAddr>) -> String {
    let Some(ip) = ip else { return "unknown".to_string() };
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(telemetry_salt());
    h.update(ip.to_string().as_bytes());
    hex::encode(&h.finalize()[..8])
}

/// Sliding-window per-IP-hash rate limit. True when the event is within budget.
fn telemetry_rate_ok(ip_hash: &str) -> bool {
    let now = now_unix();
    let map = TELEMETRY_RATE.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = map.lock().unwrap();
    // Opportunistic cleanup so the map cannot grow without bound.
    if guard.len() > 10_000 {
        guard.retain(|_, (start, _)| now.saturating_sub(*start) < TELEMETRY_RATE_WINDOW_SECS);
    }
    let entry = guard.entry(ip_hash.to_string()).or_insert((now, 0));
    if now.saturating_sub(entry.0) >= TELEMETRY_RATE_WINDOW_SECS {
        *entry = (now, 0);
    }
    if entry.1 >= TELEMETRY_RATE_MAX {
        return false;
    }
    entry.1 += 1;
    true
}

/// Does this string value look like a raw crypto address or key? Conservative
/// shape checks — the agent only ever emits short bucketed enums, so any of
/// these shapes means something leaked and we reject the whole event.
fn looks_like_address_or_key(s: &str) -> bool {
    let t = s.trim();
    // 0x-prefixed hex, 40+ nibbles (EVM address = 40, private key = 64).
    if let Some(hexpart) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        if hexpart.len() >= 40 && hexpart.bytes().all(|b| b.is_ascii_hexdigit()) {
            return true;
        }
    }
    // Bech32 (BTC/LTC segwit, Cosmos, etc.): hrp + '1' + >= 25 data chars from
    // the bech32 alphabet.
    const BECH32: &[u8] = b"qpzry9x8gf2tvdw0s3jn54khce6mua7l";
    if let Some(sep) = t.rfind('1') {
        let hrp = &t[..sep];
        let data = &t[sep + 1..];
        if (1..=4).contains(&hrp.len())
            && hrp.bytes().all(|b| b.is_ascii_lowercase())
            && data.len() >= 25
            && data.bytes().all(|b| BECH32.contains(&b.to_ascii_lowercase()))
        {
            return true;
        }
    }
    // Base58 (BTC legacy / Solana pubkeys): 26..=44 chars, base58 alphabet.
    const B58: &[u8] = b"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
    if (26..=44).contains(&t.len()) && t.bytes().all(|b| B58.contains(&b)) {
        return true;
    }
    false
}

/// Recursively scan a JSON value for secret-named keys or address/key-shaped
/// string values. Returns the offending reason, or None when clean.
fn telemetry_find_pii(value: &Value) -> Option<&'static str> {
    match value {
        Value::Object(map) => {
            for (k, v) in map {
                let kl = k.to_ascii_lowercase();
                if TELEMETRY_SECRET_KEYS.iter().any(|frag| kl.contains(frag)) {
                    return Some("secret-named field");
                }
                if let Some(r) = telemetry_find_pii(v) {
                    return Some(r);
                }
            }
            None
        }
        Value::Array(items) => items.iter().find_map(telemetry_find_pii),
        Value::String(s) => {
            if looks_like_address_or_key(s) {
                Some("address/key-shaped value")
            } else {
                None
            }
        }
        _ => None,
    }
}

/// POST /api/agent-telemetry — see the route table. `raw` is the undecoded
/// request body (for a size cap), `body` its parsed JSON.
fn api_agent_telemetry(
    raw: &[u8],
    body: &Value,
    peer_ip: Option<std::net::IpAddr>,
) -> (&'static str, &'static str, Vec<u8>) {
    let jerr = |code: &'static str, msg: &str| {
        (code, "application/json", json!({"error": msg}).to_string().into_bytes())
    };
    if raw.len() > TELEMETRY_MAX_BODY {
        return jerr("400 Bad Request", "payload too large");
    }
    if !body.is_object() {
        return jerr("400 Bad Request", "event must be a JSON object");
    }
    // Defensive: refuse anything carrying obvious secrets/PII before we touch
    // the store.
    if telemetry_find_pii(body).is_some() {
        return jerr("400 Bad Request", "payload rejected: possible secret or PII");
    }

    // Rate-limit per source IP (by its hash — no raw IP held or stored).
    let ip_hash = source_ip_hash(peer_ip);
    if !telemetry_rate_ok(&ip_hash) {
        return jerr("429 Too Many Requests", "rate limit exceeded");
    }

    // Sanitize: keep only the whitelisted bucketed fields; truncate strings.
    let mut event = serde_json::Map::new();
    if let Some(obj) = body.as_object() {
        for &field in TELEMETRY_FIELDS {
            if let Some(v) = obj.get(field) {
                let clean = match v {
                    Value::String(s) => {
                        let mut s = s.clone();
                        if s.len() > MAX_FIELD {
                            s.truncate(MAX_FIELD);
                        }
                        Value::String(s)
                    }
                    Value::Number(_) | Value::Bool(_) => v.clone(),
                    // Drop nested/compound values — the schema is flat scalars.
                    _ => continue,
                };
                event.insert(field.to_string(), clean);
            }
        }
    }
    event.insert("recvTime".to_string(), json!(now_unix()));
    event.insert("srcHash".to_string(), json!(ip_hash));

    // Append one line to the JSONL store (best-effort; creates the dir).
    if let Some(dir) = std::path::Path::new(TELEMETRY_STORE).parent() {
        let _ = fs::create_dir_all(dir);
    }
    let line = format!("{}\n", Value::Object(event));
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(TELEMETRY_STORE)
    {
        use std::io::Write;
        let _ = f.write_all(line.as_bytes());
    }

    ("204 No Content", "application/json", Vec::new())
}

/// Operator-only aggregate read token: env `BLOCKLE_TELEMETRY_TOKEN`, else a
/// one-line token file next to the store. None disables the summary endpoint.
fn telemetry_summary_token() -> Option<String> {
    if let Ok(t) = std::env::var("BLOCKLE_TELEMETRY_TOKEN") {
        let t = t.trim().to_string();
        if !t.is_empty() {
            return Some(t);
        }
    }
    fs::read_to_string("/var/lib/blockle-biz/agent-telemetry-token")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Constant-time-ish string compare to avoid leaking the token by timing.
fn ct_eq(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..a.len() {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

/// GET /api/agent-telemetry/summary — token-gated counts over the store.
fn agent_telemetry_summary(query: &str) -> (&'static str, &'static str, Vec<u8>) {
    let jerr = |code: &'static str, msg: &str| {
        (code, "application/json", json!({"error": msg}).to_string().into_bytes())
    };
    let Some(expected) = telemetry_summary_token() else {
        return jerr("404 Not Found", "summary not enabled");
    };
    let supplied = query_get(query, "token").map(url_decode).unwrap_or_default();
    if !ct_eq(&supplied, &expected) {
        return jerr("403 Forbidden", "invalid token");
    }

    let mut total = 0u64;
    let mut by_strategy: HashMap<String, u64> = HashMap::new();
    let mut by_venue: HashMap<String, u64> = HashMap::new();
    let mut by_chain: HashMap<String, u64> = HashMap::new();
    let mut by_outcome: HashMap<String, u64> = HashMap::new();
    if let Ok(contents) = fs::read_to_string(TELEMETRY_STORE) {
        for line in contents.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let Ok(ev) = serde_json::from_str::<Value>(line) else { continue };
            total += 1;
            let mut bump = |m: &mut HashMap<String, u64>, field: &str| {
                if let Some(s) = ev.get(field).and_then(|v| v.as_str()) {
                    *m.entry(s.to_string()).or_insert(0) += 1;
                }
            };
            bump(&mut by_strategy, "strategy");
            bump(&mut by_venue, "venue");
            bump(&mut by_chain, "chain");
            bump(&mut by_outcome, "outcome");
        }
    }
    let out = json!({
        "total": total,
        "byStrategy": by_strategy,
        "byVenue": by_venue,
        "byChain": by_chain,
        "byOutcome": by_outcome,
    });
    ("200 OK", "application/json", out.to_string().into_bytes())
}

/// HMAC-SHA256 (RFC 2104) over `sha2::Sha256`. Avoids pulling in an `hmac`
/// crate — the block size is 64 bytes, the digest 32.
fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut block = [0u8; 64];
    if key.len() > 64 {
        let digest = Sha256::digest(key);
        block[..32].copy_from_slice(&digest);
    } else {
        block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= block[i];
        opad[i] ^= block[i];
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(msg);
    let inner_digest = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_digest);
    let mut out = [0u8; 32];
    out.copy_from_slice(&outer.finalize());
    out
}

/// Standard base64 (RFC 4648, `+`/`/`, `=` padding).
fn base64_decode(s: &str) -> Option<Vec<u8>> {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut val = [255u8; 256];
    for (i, c) in T.iter().enumerate() { val[*c as usize] = i as u8; }
    let bytes: Vec<u8> = s.bytes().filter(|b| !b" \n\r\t=".contains(b)).collect();
    let mut out = Vec::with_capacity(bytes.len() * 3 / 4);
    let mut buf = 0u32;
    let mut bits = 0u32;
    for b in bytes {
        let v = val[b as usize];
        if v == 255 { return None; }
        buf = (buf << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buf >> bits) as u8);
        }
    }
    Some(out)
}

fn base64_encode(data: &[u8]) -> String {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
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

/// Percent-encode everything that is not an RFC 3986 unreserved character.
fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len() * 3);
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push_str(&format!("{b:02X}"));
        }
    }
    out
}

/// Percent-decode a query-param value (also turns '+' into a space).
fn url_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hi = (bytes[i + 1] as char).to_digit(16);
                let lo = (bytes[i + 2] as char).to_digit(16);
                if let (Some(h), Some(l)) = (hi, lo) {
                    out.push((h * 16 + l) as u8);
                    i += 3;
                    continue;
                }
                out.push(b'%');
                i += 1;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn buy_config() -> String {
    const DEFAULT: &str = r#"{
  "ticker": "BLOCK",
  "feeBps": 500,
  "explorerApi": "https://blockle.org/api/explorer",
  "blockReserveAddr": "",
  "usdc": {
    "network": "base",
    "rpc": "https://mainnet.base.org",
    "contract": "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913",
    "decimals": 6,
    "reserveAddr": ""
  },
  "offramp": { "provider": "transak", "apiKey": "", "environment": "STAGING", "network": "base", "defaultCryptoCurrency": "USDC" },
  "facilitatorUrl": "",
  "networkId": "base-sepolia",
  "confirmationDepth": 12,
  "dailyUsdcCap": 0,
  "perSellAvailabilityFraction": 0,
  "mainnet_enabled": false
}"#;
    fs::read_to_string("/var/lib/blockle-biz/buy-config.json").unwrap_or_else(|_| DEFAULT.to_string())
}

/// Recorded curve-price snapshots (written by the buy-snapshot timer on the
/// box). Empty array until the reserve is funded and the first snapshot runs.
fn buy_history() -> String {
    fs::read_to_string("/var/lib/blockle-biz/buy-history.json").unwrap_or_else(|_| "[]".to_string())
}

fn page_studio() -> String {
    page_shell_seo(
        "Studio — Blockle smart-contract IDE",
        "Write, compile and deploy Blockle VM smart contracts in the browser — a contract IDE for the post-quantum Blockle layer-1.",
        "/studio", STUDIO_SOFTWARE_JSONLD, STUDIO_HTML.to_string())
}

const STUDIO_HTML: &str = r##"<style>
.studio-intro{color:var(--muted);margin:0 0 16px}
.studio-bar{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-bottom:12px}
.studio-bar select,.studio-bar input{background:var(--surface);border:1px solid var(--line2);color:var(--text);border-radius:10px;padding:9px 12px;font-size:13px}
.cstat{font-size:13px;margin-left:auto;font-family:ui-monospace,monospace}
.cstat.ok{color:#34d399}.cstat.bad{color:#fb7185}
.studio-grid{display:grid;grid-template-columns:1fr 1fr;gap:16px}
@media(max-width:860px){.studio-grid{grid-template-columns:1fr}}
#src{width:100%;height:440px;resize:vertical;background:#0b0e16;border:1px solid var(--line2);border-radius:12px;color:#dfe6f5;font:13px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;padding:14px;outline:none;tab-size:2}
#src:focus{border-color:var(--c1)}
.ed-foot{display:flex;justify-content:space-between;color:var(--muted);font-size:12px;margin-top:6px}
.panel{background:var(--surface);border:1px solid var(--line);border-radius:12px;min-height:440px;display:flex;flex-direction:column}
.tabs{display:flex;border-bottom:1px solid var(--line)}
.tab-btn{flex:1;background:none;border:0;color:var(--muted);padding:12px;font-weight:600;font-size:13px;cursor:pointer}
.tab-btn.active{color:var(--c1);box-shadow:inset 0 -2px 0 var(--c1)}
.tabpane{padding:14px;overflow:auto;flex:1}
.callrow{border:1px solid var(--line);border-radius:10px;padding:10px 12px;margin-bottom:10px;background:var(--bg2)}
.cfn{font-size:13px;margin-bottom:8px}.fidx{color:var(--muted);font-family:ui-monospace,monospace}
.cargs{display:flex;gap:6px;flex-wrap:wrap;align-items:center}
.cargs input{flex:1;min-width:90px;background:var(--surface);border:1px solid var(--line2);color:var(--text);border-radius:8px;padding:7px 9px;font-size:12px}
.btn.sm{padding:7px 14px;font-size:13px}
.res{border:1px solid var(--line2);border-radius:10px;padding:12px;margin-bottom:12px}
.res.ok{border-color:rgba(52,211,153,.4)}.res.bad{border-color:rgba(251,113,133,.4)}
.resline{margin:2px 0;font-size:14px}.resline.bad{color:#fb7185}
.resmeta{color:var(--muted);font-size:12px;margin-top:4px}
.pill.good{color:#34d399;border:1px solid rgba(52,211,153,.4);border-radius:999px;padding:2px 8px;font-size:11px}
.pill.err{color:#fb7185;border:1px solid rgba(251,113,133,.4);border-radius:999px;padding:2px 8px;font-size:11px}
.statehdr{margin:12px 0 6px;font-size:13px}
.sttable{width:100%;border-collapse:collapse;font-size:12px}
.sttable th{text-align:left;color:var(--muted);font-weight:500;padding:4px 6px;border-bottom:1px solid var(--line)}
.sttable td{padding:5px 6px;border-bottom:1px solid var(--line)}
.histnote{font-size:12px;margin-top:10px}
#bytecode,#asm{white-space:pre-wrap;word-break:break-all;font:12px/1.5 ui-monospace,monospace;background:#0b0e16;border:1px solid var(--line2);border-radius:10px;padding:12px;color:#aeb8d0}
#asm{white-space:pre}
.deploy-net{display:flex;gap:8px;margin-bottom:12px}
.netpill{border:1px solid var(--line2);border-radius:999px;padding:6px 12px;font-size:12px;color:var(--muted)}
.netpill.on{color:var(--c1);border-color:var(--c1)}
#deploy-out{margin-top:12px;font-size:13px;word-break:break-all}
.good{color:#34d399}.bad{color:#fb7185}
.lbl{font-size:12px;color:var(--muted);display:block;margin:10px 0 4px}
</style>
<h1>Studio <span class="badge">contract IDE</span></h1>
<p class="studio-intro">Write Blockle VM contracts, run them in a built-in <b>testnet sandbox</b> (right here, no wallet needed), and deploy to mainnet through the Blockle Wallet extension. Pick an example to start.</p>

<div class="studio-bar">
  <select id="examples" title="Load an example"></select>
  <button class="btn primary" id="compile-btn">Compile ▶</button>
  <span class="cstat" id="compile-status">—</span>
</div>

<div class="studio-grid">
  <div>
    <textarea id="src" spellcheck="false"></textarea>
    <div class="ed-foot"><span>Blockle Script · ⌘/Ctrl+Enter to compile</span><span id="contract-size">—</span></div>
  </div>
  <div class="panel">
    <div class="tabs">
      <button class="tab-btn active" data-pane="testnet">Testnet sandbox</button>
      <button class="tab-btn" data-pane="bytecode">Bytecode</button>
      <button class="tab-btn" data-pane="deploy">Deploy</button>
    </div>
    <div class="tabpane" id="pane-testnet">
      <div id="calls"></div>
      <div id="output"></div>
    </div>
    <div class="tabpane" id="pane-bytecode" hidden>
      <label class="lbl">Bytecode (hex)</label>
      <div id="bytecode"></div>
      <label class="lbl">Assembly</label>
      <div id="asm"></div>
    </div>
    <div class="tabpane" id="pane-deploy" hidden>
      <p class="muted">The testnet sandbox needs no wallet. To deploy on <b>mainnet</b>, the Blockle Wallet extension signs and broadcasts the deploy transaction with your post-quantum key.</p>
      <label class="lbl">Gas limit</label>
      <input class="mono" id="gas" value="200000" style="width:160px;background:var(--surface);border:1px solid var(--line2);color:var(--text);border-radius:10px;padding:9px 12px">
      <div style="margin-top:14px"><button class="btn primary" id="deploy-btn">Deploy to mainnet</button></div>
      <div id="deploy-out"></div>
    </div>
  </div>
</div>

<script src="/blockle_wasm.js"></script>
<script src="/studio.js"></script>"##;

fn page_wallet() -> String {
    // Always serve the newest published release's assets (asset names are stable),
    // so the download page auto-tracks every release without a code change.
    let rel = "https://github.com/blocklechain/blockle/releases/latest/download";
    let body = format!(
        r##"<h1>Blockle Wallet <span class="badge">multi-chain</span></h1>
<p class="sub">One non-custodial wallet for <b>BLOCK, every major EVM network</b> (Ethereum, Base, Arbitrum, Optimism, Polygon, BNB, Avalanche — plus any custom network you add), <b>BTC, LTC, DOGE and Solana</b>. Auto-detects your tokens, an embedded cross-chain exchange, and an optional <b>in-wallet AI trading agent</b> (bring your own Claude/OpenAI key; spend caps + confirm + kill-switch, keys stay on your device). Desktop (Qt 6, embeds a full BLOCK node), mobile (Flutter) and browser extension. Keys never leave your machine.</p>
<p class="sub" style="font-size:13px"><b>Security note:</b> BLOCK uses post-quantum ML-DSA-44 signatures; BTC/LTC/DOGE/EVM/Solana use their standard ECDSA/ed25519 signatures, held in an encrypted (scrypt + AES-256-GCM) vault. Beta — test with small amounts.</p>
<h2>Direct downloads</h2>
<table><tr><th>platform</th><th>download</th></tr>
<tr><td>Linux (x86_64)</td><td class="mono"><a href="{rel}/BlockleWallet-linux-x86_64.zip">BlockleWallet-linux-x86_64.zip</a></td></tr>
<tr><td>Windows (x86_64)</td><td class="mono"><a href="{rel}/BlockleWallet-windows-x86_64.zip">BlockleWallet-windows-x86_64.zip</a></td></tr>
<tr><td>macOS (Apple Silicon)</td><td class="mono"><a href="{rel}/BlockleWallet-macos-arm64.zip">BlockleWallet-macos-arm64.zip</a></td></tr>
<tr><td>Android (sideload)</td><td class="mono"><a href="{rel}/BlockleWallet-android.apk">BlockleWallet-android.apk</a></td></tr>
</table>
<p class="sub">Every build is produced by the public <a href="https://github.com/blocklechain/blockle/actions">CI pipeline</a> — verify provenance there, or build from source.</p>

<h2>Browser extension <span class="badge">beta</span></h2>
<p class="sub">The full multi-chain wallet in your browser — BLOCK (ML-DSA-44 keys compiled to WebAssembly) plus EVM/BTC/LTC/DOGE/Solana, token auto-detect, the embedded exchange and the AI trading agent, in a password-locked vault. Also exposes a <span class="mono">window.blockle</span> provider for dApps.</p>
<table><tr><th>browser</th><th>download</th></tr>
<tr><td>Chrome · Edge · Brave</td><td class="mono"><a href="{rel}/BlockleWallet-extension.zip">BlockleWallet-extension.zip</a></td></tr>
</table>
<p class="sub">Install (unpacked, while in beta):</p>
<pre><code>1. Download and unzip BlockleWallet-extension.zip
2. Open  chrome://extensions   (or edge://extensions , brave://extensions)
3. Turn on  Developer mode  (top-right)
4. Click  Load unpacked  and select the  blockle-wallet  folder
5. Pin "Blockle Wallet" and open it — create a wallet with a password</code></pre>
<p class="sub">For dApp developers: once a user connects, call
<span class="mono">window.blockle.connect()</span>,
<span class="mono">.getBalance()</span>,
<span class="mono">.signMessage(msg)</span>, and listen for
<span class="mono">accountsChanged</span> events.</p>

<h2>Other installs</h2>
<pre><code># Python (wallet GUI + pool tooling)
pip install 'blockle[qt]'   &amp;&amp;   blockle-qt

# Rust (pool core + directory server)
cargo install blockle

# From source
git clone https://github.com/blocklechain/blockle &amp;&amp; cd blockle/chain &amp;&amp; cargo build --release</code></pre>
<h2>First run</h2>
<pre><code>blockle-qt                      # generates post-quantum keys, then
                                # Node tab → peers: {domain}:18444 → Start node</code></pre>
<p class="sub">Back up <span class="mono">~/.blockle/wallet.json</span> — it IS your money.</p>"##,
        rel = rel,
        domain = site_domain(),
    );
    page_shell_seo(
        "Blockle Wallet — desktop, mobile & extension",
        "Download the Blockle wallet for Qt desktop, Flutter mobile and browser extension. Hold BLOCK and BLOCK-20 tokens with post-quantum ML-DSA keys.",
        "/wallet", WALLET_SOFTWARE_JSONLD, body)
}

/*
 * BUMPED 2026-12-14: the custodial Blockle Exchange (exchange.blockle.org) has
 * been retired. It only ever ran on testnet and held no production custody, so
 * there is no custodial venue, no account sign-in, and no identity verification
 * any more. Both legal pages describe Blockle as non-custodial THROUGHOUT again:
 * you alone hold your keys and funds, and we perform no KYC.
 */
const LEGAL_EFFECTIVE: &str = "14 December 2026";

fn page_privacy() -> String {
    let body = format!(
        r##"<h1>Privacy Policy</h1>
<p class="sub">Effective {date}. Blockle is non-custodial, open-source software. This policy explains the little data the Blockle website and apps touch. It is written in plain language and is not legal advice.</p>

<h2>The short version</h2>
<ul>
<li><b>We never hold your keys, seeds, funds, or wallet passwords.</b> They are generated and stored <b>on your device</b>, encrypted (scrypt + AES-256-GCM), and are never transmitted to us.</li>
<li><b>The wallets need no account and no identity.</b> You can download, install and use the Blockle wallets without giving us your name, email, or any identifying information.</li>
<li><b>No identity, ever.</b> Blockle performs no KYC and runs no custodial venue — the former custodial exchange has been retired. Nothing you do with the wallets requires giving us your name, email, or any identifying information.</li>
<li>Your AI-agent provider key (if you connect one) stays in your device's encrypted vault and is sent only to the AI provider you chose (e.g. Anthropic/OpenAI), never to us.</li>
</ul>

<h2>What is processed</h2>
<ul>
<li><b>Public blockchain data.</b> Transactions you broadcast are recorded on public ledgers (BLOCK and the chains you use). That data is public and permanent by design — not controlled by us.</li>
<li><b>Server logs.</b> Like any website, the blockle.org web servers log standard request metadata (IP address, timestamp, user agent, URL) transiently for security and operations.</li>
<li><b>Node / RPC / indexer calls.</b> To show balances and tokens the apps query configurable providers (public RPCs, Esplora, and — if you enable it — Alchemy). Those third parties receive the addresses/requests you look up under their own policies. You can change or self-host every endpoint in settings.</li>
<li><b>Optional, anonymized agent telemetry.</b> The in-wallet agent can send <b>anonymized, bucketed</b> performance stats (strategy, venue, P&amp;L %, size bucket) to improve the product. It is <b>off by default</b>, contains <b>no keys, seeds, credentials, or raw addresses</b>, uses a rotating pseudonymous id, and you can leave it off.</li>
</ul>

<h2>What we do NOT collect</h2>
<p>Private keys, seed phrases, wallet passwords, AI provider credentials, and personal identity information. There is no account to create to use the wallets.</p>

<h2>Cookies</h2>
<p>The marketing site uses only essential cookies/local storage needed for the pages to work. There is no account sign-in, so no authentication cookie is set.</p>

<h2>Your choices</h2>
<p>Use your own RPC/indexer endpoints, keep agent telemetry off, and remember that on-chain activity is public. You control your keys and data on your device.</p>

<h2>Contact</h2>
<p>Questions: <a href="https://discord.gg/tx4MfyD9Vu">Discord</a> or <a href="{github}">GitHub</a>.</p>

<p class="sub" style="font-size:13px;margin-top:24px">See also our <a href="/terms">Terms of Service</a>.</p>"##,
        date = LEGAL_EFFECTIVE,
        github = "https://github.com/blocklechain/blockle",
    );
    page_shell_seo(
        "Privacy Policy",
        "How the non-custodial Blockle website and wallets handle data — we never hold your keys, funds, or identity; minimal, mostly on-device. No account, no KYC.",
        "/privacy", "", body)
}

fn page_terms() -> String {
    let body = format!(
        r##"<h1>Terms of Service</h1>
<p class="sub">Effective {date}. These terms govern your use of the Blockle open-source software, website, and non-custodial wallets. By using them you agree to the following. This is not legal or financial advice.</p>

<h2>1. Non-custodial, self-responsibility</h2>
<p>Blockle software is <b>non-custodial</b>: you alone hold your keys and control your funds. We cannot access, freeze, recover, or reverse your keys or transactions. <b>If you lose your seed/password, your funds are permanently lost.</b> Back up your secrets. On-chain transactions are irreversible.</p>

<h2>2. "As is", no warranty</h2>
<p>The software is provided <b>“AS IS”, without warranty of any kind</b>, express or implied. It is open-source and, where labelled, <b>beta</b> — it may contain bugs. Test with small amounts. To the maximum extent permitted by law, the authors and contributors are <b>not liable</b> for any loss (including loss of funds) arising from use of the software.</p>

<h2>3. Crypto risk</h2>
<p>Digital assets are volatile and risky. Smart-contract, bridge, network, counterparty, and regulatory risks can cause total loss. You are solely responsible for your decisions. Nothing here is investment advice.</p>

<h2>4. The in-wallet AI agent</h2>
<p>The optional AI trading agent acts <b>only on your instructions and under your configured limits</b> (spending caps, confirmations, kill switch) using an AI provider key you supply. You are responsible for its configuration and for every action you authorize. AI output can be wrong; the agent is experimental. We are not responsible for trades it executes with your authorization.</p>

<h2>5. Swaps &amp; the retired exchange</h2>
<p>The former custodial Blockle Exchange (exchange.blockle.org) has been <b>retired</b>; it only ever ran on testnet and held no production custody. Any cross-chain swaps that remain available in the wallet are <b>non-custodial</b> and settle wallet-to-wallet from keys you alone control; we never hold your funds. A small protocol fee may apply per swap as shown in the interface. You are responsible for the assets you swap.</p>

<h2>6. Your compliance</h2>
<p>You are responsible for complying with the laws of your jurisdiction, including tax, securities, and sanctions law. You must <b>not</b> use Blockle if you are barred by applicable sanctions or law, and must not use it for illegal activity, fraud, or to evade KYC/sanctions/geographic restrictions. Some features may be gated or unavailable in certain regions.</p>

<h2>7. No intermediary / open source</h2>
<p>Blockle is open-source software (see <a href="{github}">GitHub</a>). Running a public website or interface does not make us a custodian, broker, exchange operator, or money transmitter for your self-custodied activity. You may inspect, build, and run the code yourself.</p>

<h2>8. Changes</h2>
<p>These terms may be updated; the effective date above reflects the latest version. Continued use means acceptance. If any provision is unenforceable, the rest remains in effect.</p>

<p class="sub" style="font-size:13px;margin-top:24px">See also our <a href="/privacy">Privacy Policy</a>.</p>"##,
        date = LEGAL_EFFECTIVE,
        github = "https://github.com/blocklechain/blockle",
    );
    page_shell_seo(
        "Terms of Service",
        "Terms for the non-custodial Blockle software and wallets — as-is, you control your keys, crypto risk, and your own legal compliance.",
        "/terms", "", body)
}

/// Merchant / business terms — pricing plans, go-live-by-license, and the
/// standard + cannabis merchant agreements. Linked (clickable) from the signup
/// form's acceptance checkbox and the admin console.
fn page_merchant_terms() -> String {
    let fee_pct = PLATFORM_FEE_BPS / 100;
    let outlawed: Vec<String> = pct_outlawed_states().iter().map(|c| state_name(c)).collect();
    let outlawed_sentence = if outlawed.is_empty() {
        "Currently every listed state permits the percentage plan.".to_string()
    } else {
        format!(
            "In {} a percentage-based platform fee is not permitted, so only the ${}/month plan is available there.",
            outlawed.join(", "), SUB_USD_PER_MONTH
        )
    };
    let body = format!(
        r##"<h1>Business &amp; Merchant Terms</h1>
<p class="sub">Effective {date}. These terms govern listing a business on the Blockle marketplace and accepting crypto payments through it. By creating a store you agree to them. This is not legal or financial advice.</p>

<h2>What Blockle is (and isn't)</h2>
<p>Blockle is a <b>software and payments platform</b> that lists your business and connects you with customers. <b>You are always the seller of record</b> — the sale is between you and your customer, payments settle <b>non-custodially straight to your own wallet</b>, and Blockle never takes custody of funds or product. Blockle holds <b>no cannabis license and needs none</b>; it does not sell cannabis and never touches the product or the transaction.</p>

<h2 id="pricing">Pricing — choose 10% or ${sub}/month</h2>
<p>Every business chooses one of two plans, and <b>can switch at any time</b> from the admin console:</p>
<ul>
<li><b>{fee}% revenue share</b> — {fee}% of each sale, with <b>no monthly fee</b> and no setup cost. Best if your volume is low or uneven.</li>
<li><b>${sub} per month flat</b> — a fixed monthly subscription and <b>0% per sale</b>. Best once your volume makes the percentage add up.</li>
</ul>
<p>The choice is the same in every state, with one exception driven by local law: {outlawed_sentence} Either way, prices you set are in USD and converted to the live crypto amount at checkout; funds settle to your own wallet.</p>

<h2 id="golive">Going live — your license attestation</h2>
<p>Your store goes live in the marketplace <b>immediately</b> when you check the box confirming your business <b>holds every license required to sell what you list</b> (for a cannabis store, your state cannabis license). This is <b>your own attestation</b>: Blockle does not verify or hold any license on your behalf, and you remain responsible for operating lawfully. Unchecking it returns your store to draft (hidden from customers). Misrepresenting your licensing is a breach of these terms and grounds for removal.</p>

<h2 id="standard">Standard Business Merchant Terms <span class="mono" style="font-size:12px">{std_ver}</span></h2>
<p>You confirm you are <b>authorized to operate this business</b> and will <b>comply with all applicable laws</b> (tax, consumer-protection, product, licensing). You are responsible for your listings, fulfilment (delivery or pickup, as you configure), customer service, and refunds. You will not list anything you are not lawfully permitted to sell. Payments are non-custodial and final on-chain; chargebacks do not apply. Blockle may remove a store that violates these terms or the law.</p>

<h2 id="cannabis">Cannabis Merchant Terms &amp; Agreements <span class="mono" style="font-size:12px">{can_ver}</span></h2>
<p>If your business is a cannabis business, in addition to the standard terms you certify and agree that:</p>
<ul>
<li>You are a <b>licensed cannabis business operating lawfully</b> in a US state where cannabis is legal, and your store is based in that state.</li>
<li>You will <b>age-verify every buyer (21+)</b> as your state requires, and comply with your state's possession, potency, labeling, and <b>delivery</b> rules.</li>
<li>Delivery, where you offer it, is performed by <b>your own staff</b> within the coverage you set — Blockle provides no drivers and is not the delivery service.</li>
<li>You accept <b>shielded payment coins only</b>, consistent with the marketplace's cannabis payment rules.</li>
<li>Blockle is a platform connecting customers to your licensed business; it is <b>not a cannabis licensee or seller</b> and does not take custody of product or funds.</li>
</ul>

<h2>Changes</h2>
<p>These terms may be updated; the effective date above reflects the latest version. Continued use means acceptance. If any provision is unenforceable, the rest remains in effect.</p>

<p class="sub" style="font-size:13px;margin-top:24px">See also the general <a href="/terms">Terms of Service</a> and <a href="/privacy">Privacy Policy</a>. Questions? <a href="/business">Open a store</a> or email <span class="mono">alex@blockle.org</span>.</p>"##,
        date = LEGAL_EFFECTIVE,
        sub = SUB_USD_PER_MONTH,
        fee = fee_pct,
        outlawed_sentence = outlawed_sentence,
        std_ver = STANDARD_TERMS_VERSION,
        can_ver = CANNABIS_TERMS_VERSION,
    );
    page_shell_seo(
        "Business & Merchant Terms",
        "Blockle marketplace merchant terms — choose a 10% revenue share or a flat $100/month, go live by confirming your licenses, plus the standard and cannabis merchant agreements.",
        "/business/terms", "", body)
}

fn kv(rows: &[(&str, String)]) -> String {
    let body: String = rows
        .iter()
        .map(|(k, v)| format!(r#"<tr><td style="color:var(--muted)">{k}</td><td class="mono">{v}</td></tr>"#))
        .collect();
    format!("<table>{body}</table>")
}

fn ago_ts(ts: u64) -> String {
    if ts == 0 { return "—".into(); }
    ago(ts)
}

fn explorer_search_box() -> String {
    r##"<form class="filters" method="get" action="/explorer/search">
<input type="text" name="q" placeholder="height · block hash · txid · block1… address" style="flex:1;min-width:16rem">
<button class="btn primary" type="submit">Search</button></form>
<p class="sub" style="margin-top:.4rem"><a href="/explorer">Blocks</a> · <a href="/explorer/tokens">Tokens</a> · <a href="/explorer/richlist">Rich list</a> · <a href="/explorer/peers">Peers</a></p>"##.into()
}

// A dedicated token area for the explorer: every BLOCK-20 token with a live AMM
// market, with price, liquidity and a link to its full token page. Fed entirely
// by the existing /api/dex/pools + /api/dex/tokens endpoints (no new chain API).
fn page_tokens() -> String {
    let body = r##"<h1>Tokens</h1>
<p class="sub">Every BLOCK-20 token with a live market on Blockle, newest first.</p>
<div class="cards">
  <div class="card"><div class="v" id="tk-count">—</div><div class="k">Tokens with markets</div></div>
  <div class="card"><div class="v" id="tk-liq">—</div><div class="k">Total liquidity</div></div>
  <div class="card"><div class="v" id="tk-newest">—</div><div class="k">Newest</div></div>
</div>
<table id="toktable"><tr><th></th><th>token</th><th>price (BLOCK)</th><th>liquidity (BLOCK)</th><th>created</th><th>contract</th></tr>
<tr><td colspan="6" class="sub">Loading tokens…</td></tr></table>
<p class="sub" style="margin-top:.6rem"><a href="/explorer">← explorer home</a> · <a href="/dex">open the DEX →</a></p>
<script>
(function(){
  function short(h){return h.length>18?h.slice(0,10)+'…'+h.slice(-6):h;}
  function fmt(n,d){n=Number(n);if(!isFinite(n))return '—';return n.toLocaleString(undefined,{maximumFractionDigits:d||0});}
  function esc(s){return String(s==null?'':s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c];});}
  var CUR={'2beadf6b409427aacca1030778671ead6b9cdc5e817f1b6743c6d931c0c7ae7a':{symbol:'USDB',name:'Blockle USD',logo:'/usdb-token.svg'},
           '32a97972001bd895203c4bb5ac4645af02d81263438968ea32e35140f130d00f':{symbol:'WORLD',name:'World',logo:'/world-token.svg'}};
  Promise.all([
    fetch('/api/dex/pools').then(function(r){return r.json();}).catch(function(){return {pools:[]};}),
    fetch('/api/dex/tokens').then(function(r){return r.json();}).catch(function(){return {};})
  ]).then(function(res){
    var pools=(res[0]&&res[0].pools)||[]; var meta=res[1]||{};
    var totalLiq=0, newest={h:-1,sym:'—'};
    pools.sort(function(a,b){return (b.createdHeight||0)-(a.createdHeight||0);});
    var rows=pools.map(function(p){
      var cid=p.token||p.id||''; var cur=CUR[cid]||{}; var m=meta[cid]||{};
      var dec=p.decimals||8;
      var tokenReserve=Number(p.tokenReserve||0)/Math.pow(10,dec);
      var blockReserve=Number(p.blockReserve||0)/1e8;
      var price=tokenReserve>0?blockReserve/tokenReserve:0;
      var liq=blockReserve*2; totalLiq+=liq;
      var sym=cur.symbol||p.symbol||'TOKEN';
      if((p.createdHeight||0)>newest.h){newest={h:p.createdHeight||0,sym:sym};}
      var logo=cur.logo||(m&&m.logo)||'';
      var safeLogo=/^https?:\/\//i.test(logo)?logo:'';
      var img=safeLogo?('<img src="'+esc(safeLogo)+'" width="22" height="22" style="border-radius:6px;vertical-align:middle" onerror="this.style.display=&#39;none&#39;">'):'';
      return '<tr><td>'+img+'</td><td><a href="/token/'+encodeURIComponent(cid)+'"><b>'+esc(sym)+'</b></a><div class="sub" style="font-size:.8em">'+esc(cur.name||p.name||'')+'</div></td>'+
        '<td class="mono">'+(price?price.toPrecision(4):'—')+'</td><td class="mono">'+fmt(liq,2)+'</td>'+
        '<td class="mono">#'+(p.createdHeight||'—')+'</td><td class="mono"><a href="/token/'+encodeURIComponent(cid)+'">'+esc(short(cid))+'</a></td></tr>';
    });
    document.getElementById('tk-count').textContent=pools.length;
    document.getElementById('tk-liq').textContent=fmt(totalLiq,0)+' BLOCK';
    document.getElementById('tk-newest').textContent=newest.sym;
    document.getElementById('toktable').innerHTML=
      '<tr><th></th><th>token</th><th>price (BLOCK)</th><th>liquidity (BLOCK)</th><th>created</th><th>contract</th></tr>'+
      (rows.join('')||'<tr><td colspan="6" class="sub">No tokens with live markets yet.</td></tr>');
  });
})();
</script>"##.to_string();
    page_shell_seo(
        "Tokens — BLOCK-20 markets on Blockle",
        "Browse every BLOCK-20 token with a live AMM market on the post-quantum Blockle layer-1 — price, liquidity and contract, each linking to its full token page.",
        "/explorer/tokens", "", body)
}

fn is_hex64(s: &str) -> bool {
    s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit())
}

/// Group a u64 with thousands separators (e.g. 1000000 -> "1,000,000").
fn group_u64(mut n: u64) -> String {
    if n == 0 {
        return "0".into();
    }
    let mut parts: Vec<u64> = Vec::new();
    while n > 0 {
        parts.push(n % 1000);
        n /= 1000;
    }
    parts.reverse();
    let mut s = parts[0].to_string();
    for p in &parts[1..] {
        s.push_str(&format!(",{p:03}"));
    }
    s
}

/// Logo URI for a token contract id: known tokens first, then the DEX logo
/// registry written by /api/dex/register (keyed by contract id).
fn token_logo(id: &str) -> Option<String> {
    match id {
        "2beadf6b409427aacca1030778671ead6b9cdc5e817f1b6743c6d931c0c7ae7a" => {
            return Some("/usdb-token.svg".into())
        }
        "32a97972001bd895203c4bb5ac4645af02d81263438968ea32e35140f130d00f" => {
            return Some("/world-token.svg".into())
        }
        _ => {}
    }
    let map: Value = fs::read_to_string("/var/lib/blockle-biz/dex-tokens.json")
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())?;
    map.get(id)?
        .get("logo")?
        .as_str()
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
}

/// On-chain BLOCK-20 info for a contract id (node `tokeninfo` view). None if the
/// id is not a 64-hex contract or does not resolve to a token.
fn token_info(id: &str) -> Option<Value> {
    if !is_hex64(id) {
        return None;
    }
    let rpc = json!({"jsonrpc":"1.0","id":"tok","method":"tokeninfo","params":[{ "contract": id, "holder": "" }]});
    let v = chain_api_post(rpc.to_string().as_bytes())?;
    let res = v.get("result")?.clone();
    if res.get("isToken").and_then(|b| b.as_bool()) == Some(true) {
        Some(res)
    } else {
        None
    }
}

/// The AMM pool pairing BLOCK with this token, if one exists.
fn token_pool(id: &str) -> Option<Value> {
    let rpc = json!({"jsonrpc":"1.0","id":"dex","method":"listpools","params":[]});
    let v = chain_api_post(rpc.to_string().as_bytes())?;
    let res = v.get("result").cloned().unwrap_or(v);
    res.get("pools")?
        .as_array()?
        .iter()
        .find(|p| p.get("token").and_then(|t| t.as_str()) == Some(id))
        .cloned()
}

/// Server-rendered explorer page for a single BLOCK-20 token: icon, supply,
/// decimals, contract id and its live AMM market (price + liquidity).
fn page_token(id: &str, info: &Value) -> String {
    let name = clean(info.get("name").and_then(|v| v.as_str()).unwrap_or("Token"));
    let symbol = clean(info.get("symbol").and_then(|v| v.as_str()).unwrap_or("TOKEN"));
    let decimals = info.get("decimals").and_then(|v| v.as_u64()).unwrap_or(8);
    let supply_raw = info.get("totalSupply").and_then(|v| v.as_u64()).unwrap_or(0);
    let supply_whole = supply_raw / 10u64.pow(decimals.min(18) as u32);
    let img = match token_logo(id) {
        Some(u) if u.starts_with("https://") || u.starts_with("http://") => format!(
            r#"<img src="{}" width="54" height="54" style="border-radius:14px;vertical-align:middle;margin-right:16px" onerror="this.style.display='none'">"#,
            esc_html(&u)
        ),
        _ => String::new(),
    };
    let card = |k: &str, v: String| {
        format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#)
    };

    let (price_card, liq_card, market_note) = match token_pool(id) {
        Some(p) => {
            let br = p.get("blockReserve").and_then(|v| v.as_u64()).unwrap_or(0) as f64 / 1e8;
            let tr = p.get("tokenReserve").and_then(|v| v.as_u64()).unwrap_or(0) as f64
                / 10f64.powi(decimals.min(18) as i32);
            let price = if tr > 0.0 { br / tr } else { 0.0 };
            let created = p.get("createdHeight").and_then(|v| v.as_u64()).unwrap_or(0);
            (
                card("Price", format!("{price:.8} BLOCK")),
                card("Liquidity", format!("{:.2} BLOCK", br * 2.0)),
                format!(
                    r#"<p class="sub">Live AMM pool (created at block #{created}): <b>{br:.4} BLOCK</b> paired with <b>{tr:.2} {symbol}</b>. <a href="/dex">Trade {symbol} on the DEX →</a></p>"#
                ),
            )
        }
        None => (
            card("Price", "—".into()),
            card("Liquidity", "no market".into()),
            r#"<p class="sub">No live AMM market for this token yet.</p>"#.to_string(),
        ),
    };

    let body = format!(
        r##"{search}<h1 style="display:flex;align-items:center">{img}<span>{name} <span class="sub" style="font-size:.55em;font-weight:400">{symbol}</span></span></h1>
<p class="sub mono">{id}</p>
<div class="cards">{c_supply}{c_dec}{price_card}{liq_card}</div>
{market_note}
{meta}
<p class="sub" style="margin-top:.8rem"><a href="/explorer/tokens">← all tokens</a> · <a href="/token/{id}">open token app page →</a></p>"##,
        search = explorer_search_box(),
        img = img,
        name = name,
        symbol = symbol,
        id = clean(id),
        c_supply = card("Total supply", format!("{} {symbol}", group_u64(supply_whole))),
        c_dec = card("Decimals", decimals.to_string()),
        price_card = price_card,
        liq_card = liq_card,
        market_note = market_note,
        meta = kv(&[
            ("standard", "BLOCK-20".into()),
            ("contract id", clean(id)),
            ("symbol", symbol.clone()),
            ("decimals", decimals.to_string()),
            ("total supply (raw)", group_u64(supply_raw)),
        ]),
    );
    let crumb = format!(
        r##"<script type="application/ld+json">{{"@context":"https://schema.org","@type":"BreadcrumbList","itemListElement":[{{"@type":"ListItem","position":1,"name":"Explorer","item":"https://{d}/explorer"}},{{"@type":"ListItem","position":2,"name":"Tokens","item":"https://{d}/explorer/tokens"}},{{"@type":"ListItem","position":3,"name":"{symbol}","item":"https://{d}/explorer/token/{id}"}}]}}</script>"##,
        d = PUBLIC_HOST,
        symbol = symbol,
        id = clean(id)
    );
    page_shell_seo(
        &format!("{name} ({symbol}) — BLOCK-20 token on Blockle"),
        &format!("{name} ({symbol}) is a BLOCK-20 token on the post-quantum Blockle layer-1 — total supply, decimals, contract id and its live AMM market."),
        &format!("/explorer/token/{}", clean(id)),
        &crumb,
        body,
    )
}

fn page_peers() -> String {
    let body = match chain_api("/explorer/peers") {
        Some(d) => {
            let rows: String = d["peers"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .iter()
                .map(|p| {
                    format!(
                        r#"<tr><td class="mono">{id}</td><td class="mono">{addr}</td><td class="mono">{ip}</td></tr>"#,
                        id = p["id"],
                        addr = p["address"].as_str().unwrap_or("—"),
                        ip = p["ip"].as_str().unwrap_or("—"),
                    )
                })
                .collect();
            format!(
                r##"{search}<h1>Network peers</h1>
<p class="sub">Connected to <b>{conn}</b> peer(s); learned <b>{known}</b> dialable address(es) via gossip. Peers advertise their real address (source IP + port), so the network propagates as a mesh — every reachable node is discoverable, not just the seed.</p>
<table><tr><th>peer</th><th>address</th><th>source ip</th></tr>{rows}</table>
<p class="sub"><a href="/explorer">← explorer home</a> · <a href="/explorer/richlist">rich list →</a></p>"##,
                search = explorer_search_box(),
                conn = d["count"],
                known = d["known"],
                rows = rows,
            )
        }
        None => "<h1>Network peers</h1><p class=\"sub\">Peer data is unavailable right now.</p>".into(),
    };
    page_shell("Peers", body)
}

fn page_richlist() -> String {
    let body = match chain_api("/explorer/richlist") {
        Some(d) => {
            let rows: String = d["richlist"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .iter()
                .map(|r| {
                    let addr = r["address"].as_str().unwrap_or("");
                    let short = &addr[..24.min(addr.len())];
                    format!(
                        r#"<tr><td class="mono">{rank}</td><td class="mono"><a href="/explorer/address/{addr}">{short}…</a></td><td class="mono">{bal} BLOCK</td><td class="mono">{pct:.2}%</td></tr>"#,
                        rank = r["rank"],
                        addr = addr,
                        short = short,
                        bal = fmt_block(r["balance"].as_u64().unwrap_or(0)),
                        pct = r["pct"].as_f64().unwrap_or(0.0),
                    )
                })
                .collect();
            format!(
                r##"{search}<h1>Rich list</h1>
<p class="sub"><b>{holders}</b> holders · circulating supply <b>{supply} BLOCK</b>. Top 100 addresses by balance.</p>
<table><tr><th>#</th><th>address</th><th>balance</th><th>share</th></tr>{rows}</table>
<p class="sub"><a href="/explorer">← explorer home</a> · <a href="/explorer/peers">peers →</a></p>"##,
                search = explorer_search_box(),
                holders = d["holders"],
                supply = fmt_block(d["supply"].as_u64().unwrap_or(0)),
                rows = rows,
            )
        }
        None => "<h1>Rich list</h1><p class=\"sub\">Rich-list data is unavailable right now.</p>".into(),
    };
    page_shell("Rich list", body)
}

fn page_block(b: &Value) -> String {
    let txs: String = b["txs"].as_array().map(|ts| ts.iter().map(|t| format!(
        r#"<tr><td class="mono"><a href="/explorer/tx/{id}">{short}…</a></td><td>{kind}</td><td class="mono">{nin}</td><td class="mono">{nout}</td><td class="mono">{out} BLOCK</td><td class="mono">{fee}</td></tr>"#,
        id = t["txid"].as_str().unwrap_or(""),
        short = &t["txid"].as_str().unwrap_or("")[..20.min(t["txid"].as_str().unwrap_or("").len())],
        kind = t["kind"].as_str().unwrap_or("?"),
        nin = t["inputs"].as_array().map(|a| a.len()).unwrap_or(0),
        nout = t["outputs"].as_array().map(|a| a.len()).unwrap_or(0),
        out = fmt_block(t["total_out"].as_u64().unwrap_or(0)),
        fee = t["fee"].as_u64().map(|f| fmt_block(f)).unwrap_or_else(|| "—".into()),
    )).collect()).unwrap_or_default();
    let aux = match b.get("aux_pow").filter(|a| !a.is_null()) {
        Some(a) => format!(
            r#"<h2>Merged-mining proof</h2>{}"#,
            kv(&[
                ("parent algorithm", a["parent_algo"].as_str().unwrap_or("?").into()),
                ("parent pow hash", a["parent_pow_hash"].as_str().unwrap_or("?").into()),
                ("parent header size", format!("{} bytes", a["parent_header_size"].as_u64().unwrap_or(0))),
                ("commitment slot", a["chain_index"].as_u64().unwrap_or(0).to_string()),
            ])
        ),
        None => String::new(),
    };
    let height = b["height"].as_u64().unwrap_or(0);
    let body = format!(
        r##"{search}<h1>Block {height}</h1>
<p class="sub mono">{hash}</p>
{meta}
{aux}
<h2>Transactions ({ntx})</h2>
<table><tr><th>txid</th><th>kind</th><th>in</th><th>out</th><th>value</th><th>fee</th></tr>{txs}</table>
<p class="sub"><a href="/explorer/block/{prev_link}">← previous block</a> · <a href="/explorer">explorer home</a></p>"##,
        search = explorer_search_box(),
        height = height,
        hash = b["hash"].as_str().unwrap_or(""),
        meta = kv(&[
            ("lane", b["lane"].as_str().unwrap_or("?").into()),
            ("time", format!("{} ({})", b["time"].as_u64().unwrap_or(0), ago_ts(b["time"].as_u64().unwrap_or(0)))),
            ("confirmations", b["confirmations"].as_u64().unwrap_or(0).to_string()),
            ("difficulty", human_diff(b["difficulty"].as_f64().unwrap_or(0.0))),
            ("size", format!("{} bytes", b["size"].as_u64().unwrap_or(0))),
            ("merkle root", b["merkle_root"].as_str().unwrap_or("?").into()),
            ("previous block", b["prev_hash"].as_str().unwrap_or("?").into()),
            ("native solution", format!("{} bytes", b["solution_bytes"].as_u64().unwrap_or(0))),
        ]),
        aux = aux,
        ntx = b["txs"].as_array().map(|a| a.len()).unwrap_or(0),
        txs = txs,
        prev_link = height.saturating_sub(1),
    );
    let crumb = format!(
        r##"<script type="application/ld+json">{{"@context":"https://schema.org","@type":"BreadcrumbList","itemListElement":[{{"@type":"ListItem","position":1,"name":"Explorer","item":"https://{d}/explorer"}},{{"@type":"ListItem","position":2,"name":"Block {height}","item":"https://{d}/explorer/block/{height}"}}]}}</script>"##,
        d = PUBLIC_HOST);
    page_shell_seo(
        &format!("Block {height} — BLOCK Explorer"),
        &format!("Block {height} on the Blockle (BLOCK) chain: timestamp, transactions, size, PoW lane and merge-mining AuxPoW details."),
        &format!("/explorer/block/{height}"), &crumb, body)
}

fn page_tx(t: &Value) -> String {
    let tx = &t["tx"];
    let inputs: String = tx["inputs"].as_array().map(|is| if is.is_empty() {
        r#"<tr><td colspan="3" style="color:var(--muted)">none — this transaction creates new coins (coinbase)</td></tr>"#.to_string()
    } else {
        is.iter().map(|i| format!(
            r#"<tr><td class="mono"><a href="/explorer/tx/{ptx}">{pshort}…</a>:{vout}</td><td class="mono">{addr}</td><td class="mono">{amt}</td></tr>"#,
            ptx = i["prev_txid"].as_str().unwrap_or(""),
            pshort = &i["prev_txid"].as_str().unwrap_or("")[..16.min(i["prev_txid"].as_str().unwrap_or("").len())],
            vout = i["prev_vout"].as_u64().unwrap_or(0),
            addr = i["address"].as_str().map(|a| format!(r#"<a href="/explorer/address/{a}">{}…</a>"#, &a[..24.min(a.len())])).unwrap_or_else(|| "?".into()),
            amt = i["amount"].as_u64().map(fmt_block).unwrap_or_else(|| "?".into()),
        )).collect()
    }).unwrap_or_default();
    let outputs: String = tx["outputs"].as_array().map(|os| os.iter().map(|o| format!(
        r#"<tr><td class="mono">{vout}</td><td class="mono"><a href="/explorer/address/{addr}">{ashort}…</a></td><td class="mono">{amt} BLOCK</td></tr>"#,
        vout = o["vout"].as_u64().unwrap_or(0),
        addr = o["address"].as_str().unwrap_or(""),
        ashort = &o["address"].as_str().unwrap_or("")[..24.min(o["address"].as_str().unwrap_or("").len())],
        amt = fmt_block(o["amount"].as_u64().unwrap_or(0)),
    )).collect()).unwrap_or_default();
    let shielded = match tx.get("shielded").filter(|x| !x.is_null()) {
        Some(sh) => format!(
            r#"<h2>Shielded activity</h2><p class="note">{} spend(s), {} output(s), {} hidden-amount transfer(s). {}</p>"#,
            sh["spends"].as_u64().unwrap_or(0),
            sh["outputs"].as_u64().unwrap_or(0),
            sh["hidden_transfers"].as_u64().unwrap_or(0),
            sh["note"].as_str().unwrap_or(""),
        ),
        None => String::new(),
    };
    let txid = tx["txid"].as_str().unwrap_or("");
    let block_row = match tx["block_height"].as_u64() {
        Some(h) => format!(r#"<a href="/explorer/block/{h}">block {h}</a>"#),
        None => "mempool (unconfirmed)".into(),
    };
    let body = format!(
        r##"{search}<h1>Transaction</h1>
<p class="sub mono">{txid}</p>
{meta}
{shielded}
<h2>Inputs</h2>
<table><tr><th>outpoint</th><th>address</th><th>amount</th></tr>{inputs}</table>
<h2>Outputs</h2>
<table><tr><th>#</th><th>address</th><th>amount</th></tr>{outputs}</table>"##,
        search = explorer_search_box(),
        txid = txid,
        meta = kv(&[
            ("kind", tx["kind"].as_str().unwrap_or("?").into()),
            ("in block", block_row),
            ("confirmations", tx["confirmations"].as_u64().map(|c| c.to_string()).unwrap_or_else(|| "0".into())),
            ("total output", format!("{} BLOCK", fmt_block(tx["total_out"].as_u64().unwrap_or(0)))),
            ("fee", tx["fee"].as_u64().map(|f| format!("{} BLOCK", fmt_block(f))).unwrap_or_else(|| "—".into())),
            ("size", format!("{} bytes", tx["size"].as_u64().unwrap_or(0))),
            ("contract action", if tx["contract"].as_bool().unwrap_or(false) { "yes".into() } else { "no".to_string() }),
        ]),
        shielded = shielded,
        inputs = inputs,
        outputs = outputs,
    );
    let crumb = format!(
        r##"<script type="application/ld+json">{{"@context":"https://schema.org","@type":"BreadcrumbList","itemListElement":[{{"@type":"ListItem","position":1,"name":"Explorer","item":"https://{d}/explorer"}},{{"@type":"ListItem","position":2,"name":"Transaction","item":"https://{d}/explorer/tx/{txid}"}}]}}</script>"##,
        d = PUBLIC_HOST, txid = txid);
    page_shell_seo(
        "Transaction — BLOCK Explorer",
        "A Blockle (BLOCK) transaction: inputs, outputs, fee and confirmations on the post-quantum layer-1.",
        &format!("/explorer/tx/{txid}"), &crumb, body)
}

fn page_address(a: &Value) -> String {
    let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
    let history: String = a["history"].as_array().map(|hs| hs.iter().map(|h| {
        let net = h["net"].as_i64().unwrap_or(0);
        let sign = if net < 0 { "-" } else { "+" };
        format!(
            r#"<tr><td class="mono">{height}</td><td class="mono"><a href="/explorer/tx/{txid}">{tshort}…</a></td><td>{kind}</td><td class="mono" style="color:{color}">{sign}{amt} BLOCK</td><td class="mono">{when}</td></tr>"#,
            height = h["height"].as_u64().unwrap_or(0),
            txid = h["txid"].as_str().unwrap_or(""),
            tshort = &h["txid"].as_str().unwrap_or("")[..16.min(h["txid"].as_str().unwrap_or("").len())],
            kind = h["kind"].as_str().unwrap_or("?"),
            color = if net < 0 { "#f0948f" } else { "#4ade80" },
            sign = sign,
            amt = fmt_block(net.unsigned_abs()),
            when = ago_ts(h["time"].as_u64().unwrap_or(0)),
        )
    }).collect()).unwrap_or_default();
    let body = format!(
        r##"{search}<h1>Address</h1>
<p class="sub mono">{addr}</p>
<div class="cards">{c1}{c2}{c3}{c4}</div>
<h2>History <span class="badge">latest {n}</span></h2>
<table><tr><th>height</th><th>txid</th><th>kind</th><th>net</th><th>when</th></tr>{history}</table>"##,
        search = explorer_search_box(),
        addr = a["address"].as_str().unwrap_or(""),
        c1 = card("Balance", format!("{} BLOCK", fmt_block(a["balance"].as_u64().unwrap_or(0)))),
        c2 = card("Received", fmt_block(a["total_received"].as_u64().unwrap_or(0))),
        c3 = card("Sent", fmt_block(a["total_sent"].as_u64().unwrap_or(0))),
        c4 = card("Transactions", a["tx_count"].as_u64().unwrap_or(0).to_string()),
        n = a["history"].as_array().map(|h| h.len()).unwrap_or(0),
        history = history,
    );
    let addr = a["address"].as_str().unwrap_or("");
    let crumb = format!(
        r##"<script type="application/ld+json">{{"@context":"https://schema.org","@type":"BreadcrumbList","itemListElement":[{{"@type":"ListItem","position":1,"name":"Explorer","item":"https://{d}/explorer"}},{{"@type":"ListItem","position":2,"name":"Address","item":"https://{d}/explorer/address/{addr}"}}]}}</script>"##,
        d = PUBLIC_HOST, addr = addr);
    page_shell_seo(
        "Address — BLOCK Explorer",
        "Blockle (BLOCK) address: balance, BLOCK-20 token holdings and transaction history. Post-quantum bech32m block1… address.",
        &format!("/explorer/address/{addr}"), &crumb, body)
}

fn page_notfound(what: &str, id: &str) -> String {
    page_shell("Not found", format!(
        r##"{search}<h1>Not found</h1><p class="note">No {what} <span class="mono">{id}</span> on this chain.</p><p class="sub"><a href="/explorer">← explorer</a></p>"##,
        search = explorer_search_box(), what = what, id = clean(id),
    ))
}

/// Standardized (Bitcoin-style) difficulty, formatted for humans.
fn human_diff(d: f64) -> String {
    if !d.is_finite() || d <= 0.0 {
        "—".into()
    } else if d >= 1e6 {
        format!("{d:.3e}")
    } else if d >= 1.0 {
        format!("{d:.3}")
    } else {
        format!("{d:.6}")
    }
}

fn page_explorer(reg: &Registry) -> String {
    let body = match chain_snapshot() {
        Some(c) => {
            let card = |k: &str, v: String| format!(r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div></div>"#);
            // A stat card that carries a provenance tag under its key (operator-reported figures).
            let card_tag = |k: &str, v: String, tag: &str| format!(
                r#"<div class="card"><div class="v">{v}</div><div class="k">{k}</div><span class="tag">{tag}</span></div>"#);

            // --- operator-reported pool aggregation (ONLY source of miner counts / pool hashrate) ---
            let by_lane = explorer_pool_by_lane(reg);
            let online: Vec<&PoolRecord> = reg.pools.values().filter(|p| p.online()).collect();
            let online_count = online.len();
            let miners_reported: u64 = online.iter().map(|p| p.stats.miners).sum();

            // --- chain-truth lane data ---
            let lane_arr = c["lanes"].as_array().cloned().unwrap_or_default();
            let total_blocks: u64 = lane_arr.iter().map(|l| l["blocks"].as_u64().unwrap_or(0)).sum();

            // Lanes sorted DESCENDING by blocks so the longest share bar is on top.
            let mut sorted = lane_arr.clone();
            sorted.sort_by(|a, b| b["blocks"].as_u64().unwrap_or(0).cmp(&a["blocks"].as_u64().unwrap_or(0)));

            let lanes: String = sorted.iter().map(|l| {
                let lane = l["lane"].as_str().unwrap_or("?");
                let blocks = l["blocks"].as_u64().unwrap_or(0);
                let pct = if total_blocks > 0 { blocks as f64 / total_blocks as f64 * 100.0 } else { 0.0 };
                let diff = l["next_difficulty"].as_f64().unwrap_or(0.0);
                let diff_s = human_diff(diff);
                // Operator-reported pool aggregate; "—" (never 0) when no online pool.
                let (miners_cell, poolhr_cell) = match by_lane.get(lane) {
                    Some(t) => (t.0.to_string(), lane_rate(lane, t.2)),
                    None => ("—".to_string(), "—".to_string()),
                };
                format!(
                    r#"<tr><td class="lcell"><span class="ldot" style="background:var(--lane-{lane}, var(--accent))"></span>{lane}</td><td class="barcell"><div class="lbar" title="{lane}: {blocks} blocks · {pct:.1}% of chain"><i style="width:{pct:.2}%"></i></div></td><td class="mono">{blocks} · {pct:.1}%</td><td class="mono">{diff_s}</td><td class="mono">{miners_cell}</td><td class="mono">{poolhr_cell}</td></tr>"#
                )
            }).collect();

            let blocks: String = c["blocks"].as_array().map(|bs| bs.iter().map(|b| format!(
                r#"<tr><td class="mono"><a href="/explorer/block/{h}">{h}</a></td><td class="mono"><a href="/explorer/block/{hash}">{hshort}…</a></td><td class="mono"><span class="ldot" style="background:var(--lane-{lane}, var(--accent))"></span>{lane}</td><td class="mono">{diff}</td><td class="mono">{txs}</td><td class="mono">{reward}</td><td class="mono"><a href="/explorer/address/{miner}">{mshort}…</a></td></tr>"#,
                h = b["height"].as_u64().unwrap_or(0),
                hash = b["hash"].as_str().unwrap_or(""),
                hshort = &b["hash"].as_str().unwrap_or("")[..16.min(b["hash"].as_str().unwrap_or("").len())],
                lane = b["lane"].as_str().unwrap_or("?"),
                diff = human_diff(b["difficulty"].as_f64().unwrap_or(0.0)),
                txs = b["txs"].as_u64().unwrap_or(0),
                reward = fmt_block(b["reward"].as_u64().unwrap_or(0)),
                miner = b["miner"].as_str().unwrap_or(""),
                mshort = &b["miner"].as_str().unwrap_or("")[..20.min(b["miner"].as_str().unwrap_or("").len())],
            )).collect()).unwrap_or_default();
            format!(
                r##"<h1>BLOCK Explorer</h1>
<p class="sub">Live from this site's own <span class="mono">blockle-chain</span> node. Search any height, block hash, transaction id, or address.</p>
{search}
<div class="cards">{c1}{c2}{c3}{c4}{c6}{c7}</div>
<h2>Proof-of-work lanes</h2>
<p class="sub">Since block 53,000 every lane retargets from <b>one shared base difficulty</b>, scaled by that lane's benchmark energy-per-hash — so the numbers below differ because the hardware differs in power draw, not because the lanes retarget on their own. Each lane spends the same real energy per block. <a href="/fork">How the coupling works</a>.</p>
<p class="sub">Blocks, share and difficulty are chain-verified; the share bar is each lane's portion of recent blocks (BLOCK's lanes retarget on energy-coupled difficulty, so a per-lane hashrate can't be honestly derived from difficulty — share is the fair cross-lane comparator). Miners and pool hashrate are operator-reported by online pools and not independently verified; a lane with no online pool shows —.</p>
<table><tr><th>lane</th><th>share</th><th>blocks</th><th>difficulty</th><th>miners <span class="badge">pool-reported</span></th><th>pool hashrate <span class="badge">pool-reported</span></th></tr>{lanes}</table>
<h2>Recent blocks</h2>
<table><tr><th>height</th><th>hash</th><th>lane</th><th>difficulty</th><th>txs</th><th>reward</th><th>miner</th></tr>{blocks}</table>"##,
                search = explorer_search_box(),
                c1 = card("Height", c["height"].as_u64().map(|h| h.to_string()).unwrap_or("—".into())),
                c2 = card("Supply", format!("{} BLOCK", fmt_block(c["supply"].as_u64().unwrap_or(0)))),
                c3 = card("Mempool", c["mempool"].as_u64().unwrap_or(0).to_string()),
                c4 = card("Premine", format!("{} BLOCK", fmt_block(c["premine"].as_u64().unwrap_or(0)))),
                c6 = card_tag("Active miners",
                    if online_count == 0 { "—".to_string() } else { miners_reported.to_string() },
                    "pool-reported"),
                c7 = card_tag("Pools online", format!("{} / {}", online_count, reg.pools.len()), "pool-reported"),
                lanes = lanes,
                blocks = blocks,
            )
        }
        None => r##"<h1>BLOCK Explorer</h1>
<p class="note">The chain snapshot is not configured on this instance (start a <span class="mono">blockle-chain</span> node and pass <span class="mono">--chain-file</span>). No numbers are shown rather than fabricated ones.</p>"##.into(),
    };
    page_shell_seo(
        "BLOCK Explorer — blocks, txs & addresses",
        "Explore the Blockle chain: blocks, transactions, addresses, rich list and peers across the 9-lane multi-algo merge-mined BLOCK network.",
        "/explorer", "", body)
}

fn page_guide() -> String {
    let body = GUIDE_HTML.replace("{domain}", &site_domain());
    page_shell_seo(
        "Blockle Guide — mine, wallet, tokens & DEX",
        "How to set up a Blockle wallet, start merge-mining BLOCK, create BLOCK-20 tokens, add liquidity and trade on the native AMM DEX.",
        "/guide", GUIDE_FAQ_JSONLD, body)
}

/// The how-to guide. Plain raw string (not a format! template) so the JSON /
/// shell snippets can use literal braces; `{domain}` is substituted at render.
const GUIDE_HTML: &str = r##"<h1>Blockle Guide</h1>
<p class="lede">Everything you can do with BLOCK — the universal auxiliary chain — in one place: get a wallet, mine BLOCK directly with any ASIC algorithm, merge-mine it for free alongside a major coin, run your own pool, and explore the chain. Pick a section below.</p>

<div class="feature"><div class="fi">◆</div><b>Two ways to earn BLOCK</b><p><b>Mine it directly</b> — point hardware at a BLOCK pool and the reward is yours. Or <b>merge-mine it free</b> — mine a parent coin (Bitcoin, Litecoin, Dash, Perbug…) and every share also works for BLOCK at no extra energy cost.</p></div>

<h2>Contents</h2>
<p class="sub">
<a href="#what">1. What BLOCK is</a> ·
<a href="#wallet">2. Get a wallet &amp; address</a> ·
<a href="#direct">3. Mine BLOCK directly</a> ·
<a href="#merge">4. Merge-mine via a parent</a> ·
<a href="#scheme">5. Solo vs PPLNS</a> ·
<a href="#hardware">6. Point your hardware</a> ·
<a href="#send">7. Send &amp; receive</a> ·
<a href="#operator">8. Run your own pool</a> ·
<a href="#parent">9. Run a parent node</a> ·
<a href="#explorer">10. Explorer &amp; APIs</a> ·
<a href="#fees">11. Fees</a> ·
<a href="#trouble">12. Troubleshooting</a> ·
<a href="#links">13. Links</a>
</p>

<h2 id="what">1. What BLOCK is</h2>
<p class="sub">BLOCK is a layer-1 built to be merge-mined by <b>every major ASIC algorithm</b>. Its consensus accepts a parent block's proof-of-work — SHA-256d, Scrypt, X11, Equihash, Blake2b/2s/3, Eaglesong or kHeavyHash — in place of a native solution, each as an independent difficulty lane. It pays <b>50 BLOCK</b> per block with Bitcoin-style halvings (210,000-block interval), a 210,000 BLOCK premine, post-quantum signatures (ML-DSA), a shielded pool for private sends, and the Blockle VM. You never mine BLOCK <i>instead</i> of something — you mine it <i>as well</i>.</p>
<div class="feature"><div class="fi">∞</div><b>The chain can't stall</b><p>Because any lane can spike in difficulty when a big miner arrives and then leaves, BLOCK's consensus <b>decays a quiet lane's difficulty over time</b>: once a lane goes silent past a grace window, the work it demands halves at a steady cadence until a block is found again — all the way down to the minimum if needed. That caps the practical time between blocks, so a lane that loses its hashrate always becomes mineable again instead of freezing the chain.</p></div>

<h2 id="wallet">2. Get a wallet &amp; address</h2>
<p class="sub">You need a BLOCK address (starts with <span class="mono">block1…</span>) to be paid. Get one from the desktop wallet or the CLI.</p>
<p class="sub"><b>Desktop wallet:</b> download it from the <a href="/wallet">Wallet page</a> (Linux / Windows / macOS Apple Silicon), launch it, and copy your address from the <b>Receive</b> tab. It embeds a full node and syncs peer-to-peer — your keys never leave your machine.</p>
<p class="sub"><b>CLI:</b></p>
<pre><code># install the node + wallet binary
cargo install blockle-node

# print a fresh mainnet address
blockle-chain --datadir ~/.blockle --network mainnet address</code></pre>
<p class="sub">Back up <span class="mono">~/.blockle/wallet.json</span> (or the desktop wallet's <span class="mono">wallet.json</span>) somewhere safe and offline — <b>it is your money</b>. Nobody can recover it for you.</p>

<h2 id="direct">3. Mine BLOCK directly</h2>
<p class="sub">Point any supported ASIC or GPU straight at a BLOCK pool. The block reward lands in <b>your</b> coinbase (solo) or is shared by the pool (PPLNS). Use your <span class="mono">block1…</span> address as the stratum <b>username</b>; the password can be anything (<span class="mono">x</span>).</p>
<p class="sub"><b>Native Equihash (200,9)</b> — Zcash-class ASICs (Z15) and GPU miners (EWBF / lolMiner):</p>
<pre><code>stratum+tcp://{domain}:3333     # Solo
stratum+tcp://{domain}:3334     # PPLNS
username: your block1… address   password: x</code></pre>
<p class="sub"><b>Dedicated direct pool for every ASIC algorithm</b> — one stratum port per lane, solo and PPLNS:</p>
<table><tr><th>algorithm</th><th>hardware</th><th>solo</th><th>PPLNS</th></tr>
<tr><td>SHA-256d</td><td class="mono">S19 / S21, Bitaxe</td><td class="mono">:3340</td><td class="mono">:3360</td></tr>
<tr><td>Scrypt</td><td class="mono">L7 / L9</td><td class="mono">:3341</td><td class="mono">:3361</td></tr>
<tr><td>X11</td><td class="mono">Dash ASICs</td><td class="mono">:3342</td><td class="mono">:3362</td></tr>
<tr><td>Blake2b</td><td class="mono">Sia-class</td><td class="mono">:3343</td><td class="mono">:3363</td></tr>
<tr><td>Blake2s</td><td class="mono">—</td><td class="mono">:3344</td><td class="mono">:3364</td></tr>
<tr><td>Blake3</td><td class="mono">Alephium-class</td><td class="mono">:3345</td><td class="mono">:3365</td></tr>
<tr><td>Eaglesong</td><td class="mono">CKB ASICs</td><td class="mono">:3346</td><td class="mono">:3366</td></tr>
<tr><td>kHeavyHash</td><td class="mono">Kaspa ASICs</td><td class="mono">:3347</td><td class="mono">:3367</td></tr>
</table>
<p class="sub">All ports are on <span class="mono">{domain}</span>, e.g. <span class="mono">stratum+tcp://{domain}:3340</span>. These are direct BLOCK pools — you are mining BLOCK only, no parent coin involved. See every pool with live stats on the <a href="/mine">Mine page</a>.</p>

<h2 id="merge">4. Merge-mine BLOCK via a parent coin</h2>
<p class="sub">This is the point of BLOCK. Point your hardware at a <b>parent pool</b> and you mine the parent coin <i>and</i> BLOCK at the same time — the same share counts for both, so BLOCK is free hashrate. Your stratum <b>username is your payout address on the parent chain</b> (that's the coin you're paid in); BLOCK is merge-mined alongside every block the pool finds.</p>
<table><tr><th>parent pool</th><th>algorithm</th><th>solo</th><th>PPLNS</th><th>you're paid in</th></tr>
<tr><td><b>Perbug + BLOCK</b></td><td class="mono">sha256d</td><td class="mono">:3357</td><td class="mono">:3377</td><td>PERBUG (+ BLOCK)</td></tr>
<tr><td><b>Dash + BLOCK</b></td><td class="mono">x11</td><td class="mono">:3356</td><td class="mono">:3376</td><td>DASH (+ BLOCK)</td></tr>
</table>
<p class="sub">More parent pools (Bitcoin, Bitcoin Cash, eCash, Syscoin, Litecoin, Dogecoin) come online automatically as their nodes finish syncing on our server — the live set is always on the <a href="/mine">Mine page</a>, grouped by algorithm. Example: connect an L7 to the Litecoin pool when it is live and you mine LTC + BLOCK together.</p>
<pre><code># example: mine Dash + BLOCK (PPLNS), paid in DASH
stratum+tcp://{domain}:3376
username: your Dash (X…) address   password: x</code></pre>

<h2 id="scheme">5. Solo vs PPLNS — which to pick</h2>
<p class="sub"><b>Solo</b> — when you find a block you keep the <b>entire</b> reward (the coinbase pays the finder directly). High variance: you may wait a long time, then get a whole block at once. Best for large hashrate.</p>
<p class="sub"><b>PPLNS</b> — payouts are shared across recent contributors weighted by submitted shares, paid out from blocks the pool finds. Steadier, lower-variance income. Best for small and mid-size miners.</p>
<p class="sub">Both carry the same <b>1% fee</b> (see <a href="#fees">Fees</a>). Every algorithm and every parent pool offers both — just pick the matching port above.</p>

<h2 id="hardware">6. Point your hardware (quick recipes)</h2>
<p class="sub">In your miner's pool/stratum settings, set <b>URL</b>, <b>worker/username</b>, and <b>password</b>. Version-rolling (BIP-310) and vardiff are negotiated automatically.</p>
<table><tr><th>hardware</th><th>URL</th><th>username</th></tr>
<tr><td>Bitaxe / S19 (SHA-256d)</td><td class="mono">stratum+tcp://{domain}:3340</td><td class="mono">block1… (BLOCK)</td></tr>
<tr><td>Antminer L7 (Scrypt)</td><td class="mono">stratum+tcp://{domain}:3341</td><td class="mono">block1… (BLOCK)</td></tr>
<tr><td>Dash ASIC (X11) — also earn DASH</td><td class="mono">stratum+tcp://{domain}:3356</td><td class="mono">X… (Dash addr)</td></tr>
<tr><td>Equihash GPU / Z15</td><td class="mono">stratum+tcp://{domain}:3333</td><td class="mono">block1… (BLOCK)</td></tr>
</table>
<p class="sub">Rule of thumb: a <span class="mono">:334x</span>/<span class="mono">:336x</span> port = direct BLOCK (username is a BLOCK address); a parent port (Perbug/Dash and friends) = you're paid in the parent coin, so the username is your <i>parent</i> address.</p>

<h2 id="send">7. Send &amp; receive BLOCK</h2>
<p class="sub">In the desktop wallet: <b>Receive</b> shows your address and a QR code; <b>Send</b> takes a destination address and amount. Toggle <b>shielded</b> for a private, hidden-amount transfer through the STARK shielded pool.</p>
<pre><code># CLI equivalents
blockle-chain --datadir ~/.blockle balance
blockle-chain --datadir ~/.blockle send block1…recipient 12.5</code></pre>
<p class="sub">If a send fails with <span class="mono">insufficient spendable funds</span>, your coins may still be maturing (coinbase rewards need confirmations) or you forgot to leave room for the network fee — wait for confirmations or lower the amount.</p>

<h2 id="operator">8. Run your own pool &amp; merge-mine BLOCK</h2>
<p class="sub">Already run a pool on Bitcoin, Litecoin, Dash, Zcash — or any chain on a supported algorithm? Add BLOCK to every block you mine and your miners earn it for free. Two paths:</p>
<p class="sub"><b>A. Use the Blockle pool engine</b> (adapters, stratum, payouts, dashboard built in):</p>
<pre><code># 1. generate a pool config pointed at your parent node's RPC
blockle add-chain --name Litecoin \
  --rpc http://user:pass@127.0.0.1:9332/ \
  --out ltc.toml --scheme pplns \
  --stratum 0.0.0.0:3374 --dashboard 127.0.0.1:4874 \
  --fee 1.0 --blockle-address block1…yourpooladdr

# 2. add BLOCK as an aux chain in ltc.toml
#    [[chain.aux]]
#    name = "BLOCK"
#    rpc = "http://{domain}:8445/"
#    chain_id = 16972
#    payout_address = "block1…yourpooladdr"
#    algorithm = "scrypt"

# 3. run it, then register so it appears in the public directory
blockle serve ltc.toml
blockle register --config ltc.toml --biz https://{domain} \
  --public-stratum {domain}:3374</code></pre>
<p class="sub"><b>B. Bring your own pool software</b> — talk to BLOCK's merged-mining work API directly (Namecoin-style, chain id 16972):</p>
<pre><code># discover the lanes BLOCK accepts
curl -s http://{domain}:8445/ -d '{"method":"getauxchaininfo","params":[]}'
# → {"chainid":16972,"algorithms":["sha256d","scrypt","x11","blake2b","blake2s","blake3","eaglesong","kheavyhash","equihash"]}

# fetch aux work for your payout address + your parent algorithm
curl -s http://{domain}:8445/ -d '{"method":"createauxblock","params":["block1…pooladdr","scrypt"]}'

# submit when your parent block commits the BLOCK hash
curl -s http://{domain}:8445/ -d '{"method":"submitauxblock","params":["…hash…", {"parent_algo":"scrypt","parent_header":[],"parent_coinbase":[],"coinbase_branch":[],"chain_branch":[],"chain_index":0}]}'</code></pre>
<p class="sub">Full validation rules: <span class="mono">chain/crates/chain/src/chain.rs · check_aux_pow</span> in the <a href="https://github.com/blocklechain/blockle">source</a>.</p>

<h2 id="parent">9. Run a parent node (pruned)</h2>
<p class="sub">Pools need a parent daemon serving <span class="mono">getblocktemplate</span>. Pruned nodes work fine for mining (no history required) and keep disk small enough to run several on one box.</p>
<pre><code># generate a pruned config + systemd unit for a parent coin
blockle parent-node --coin litecoin --prune 2000 --out ./ltc-node

# supported: bitcoin · litecoin · dogecoin · dash · bitcoincash · digibyte
# then install the official daemon, start it, and point add-chain at its RPC</code></pre>
<p class="sub">For a block explorer, use the built-in <span class="mono">blockle explorer --rpc …</span> (Bitcoin-family) or Eiquidus against the node's JSON-RPC.</p>

<h2 id="explorer">10. Explorer &amp; APIs</h2>
<p class="sub">Browse blocks, transactions and addresses — including each block's merged-mining proof and lane — on the <a href="/explorer">BLOCK explorer</a>. Search by height, block hash, txid or <span class="mono">block1…</span> address.</p>
<p class="sub">Every pool exposes <b>MiningPoolStats-compatible JSON</b> and BLOCK runs a <b>Bitcoin-compatible JSON-RPC</b> (getblockchaininfo, getblock, getrawtransaction, …) so existing tooling works unchanged. See the <a href="/api">API page</a> for endpoints and the <a href="/developers">Developers page</a> for integration.</p>

<h2 id="fees">11. Fees</h2>
<p class="sub">A flat <b>1% fee</b> on every pool — solo and PPLNS, BLOCK-direct and every parent chain, no exceptions. The merge-mined BLOCK you earn on a parent pool carries no extra fee.</p>

<h2 id="trouble">12. Troubleshooting</h2>
<table><tr><th>symptom</th><th>fix</th></tr>
<tr><td>ASIC connects but 0% accepted</td><td>Make sure the port matches your algorithm, and that version-rolling is enabled on the miner. If it persists, tell us on <a href="https://discord.gg/tx4MfyD9Vu">Discord</a> with your model — some firmware byte-orders are still being shaken down against real hardware.</td></tr>
<tr><td>0 hashrate on the dashboard</td><td>Your username must be a <i>valid address</i> for that pool (BLOCK address on direct pools, parent address on parent pools). An invalid username is rejected.</td></tr>
<tr><td>Wallet not syncing</td><td>Check the Node tab has peers; add <span class="mono">{domain}:18444</span> as a peer and restart the node.</td></tr>
<tr><td>"insufficient spendable funds"</td><td>Coins are still maturing or you left no room for the fee — wait for confirmations or send a smaller amount.</td></tr>
</table>

<h2 id="links">13. Links</h2>
<p class="sub">
<a href="/mine">Mine</a> ·
<a href="/explorer">Explorer</a> ·
<a href="/wallet">Wallet</a> ·
<a href="/api">API</a> ·
<a href="/developers">Developers</a> ·
<a href="https://discord.gg/tx4MfyD9Vu">Discord</a> ·
<a href="https://github.com/blocklechain/blockle">GitHub</a> ·
<a href="https://crates.io/crates/blockle">crates.io</a>
</p>"##;

fn page_api() -> String {
    let body = r#"<h1>Public API</h1>
<p class="sub">Free JSON API over the monitoring network. No key required at current rate limits; keyed tiers with higher limits are planned.</p>
<h2>Endpoints</h2>
<pre><code>GET  /api/pools          all pools with status + reported stats
GET  /api/pools/{id}     one pool, including 48h history snapshots
GET  /api/chains         chains aggregated across Blockle pools
GET  /api/chains/{id}    one chain
GET  /api/stats          network summary
GET  /api/health         service health
GET  /api/chain          BLOCK chain snapshot (height, lanes, recent blocks)
GET  /api/mps/{solo|pplns}   live pool stats (MiningPoolStats-compatible)
GET  /api/explorer       emission totals by coin and algorithm
GET  /api/explorer/mints         recent mint events (full provenance)
GET  /api/explorer/mint/{hash}   one mint event

POST /api/register       register a pool  {name, chain, algorithm, stratum, pool_fee, website?}
                         → {pool_id, token}
POST /api/heartbeat      {pool_id, token, timestamp, pool_hashrate, miners, workers,
                          blocks_found, block_height, network_hashrate,
                          network_difficulty, shares_submitted, blocks:[{chain,height,hash}]}

GET  /api/moonpay/sign?url=<encoded widget url>   sign a MoonPay buy-widget URL
POST /api/moonpay/sign   {url}  → {url, signed}    (same, URL in the JSON body)</code></pre>
<p class="sub">MoonPay URL signing for the wallets' "Buy with card" flow. A <code>pk_test_</code>
publishable key uses the MoonPay sandbox, whose widget URLs work <em>unsigned</em>; when no
server-side secret is configured this endpoint returns the URL unchanged with
<code>"signed": false</code>. A signature is only required for production (<code>pk_live_</code>)
URLs: configure the MoonPay secret server-side (env <code>MOONPAY_SECRET</code> or
<code>/var/lib/blockle-biz/moonpay-secret</code>) and the endpoint appends
<code>&amp;signature=</code> (base64 HMAC-SHA256 of the query string). The secret never leaves
the server and is never logged.</p>
<h2>Data honesty</h2>
<p class="sub">Responses separate <code>verified</code> (heartbeat recency, stratum reachability probes) from <code>operator_reported</code> (hashrates, miner counts). Heartbeats are token-authenticated, schema- and range-validated, freshness-checked, and rate limited.</p>"#;
    page_shell_seo(
        "Public API — Blockle pool & chain data",
        "Free JSON API for Blockle: pool directory, per-pool and per-chain stats, and live BLOCK chain data. No key required.",
        "/api", "", body.to_string())
}

fn page_developers(reg: &Registry) -> String {
    let body = format!(
        r#"<h1>Developers</h1>
<h2>What Blockle is</h2>
<p class="sub">An open-source toolkit (single static binary, written in Rust) that deploys and manages PoW mining pools. It interrogates a chain's RPC, figures out how to mine it, and runs the full pool stack: stratum v1, vardiff, share validation, merged mining (AuxPoW), solo/PPLNS/PROP/PPS payout accounting, and a dashboard.</p>
<h2>Install</h2>
<pre><code># from source (repository URL is configurable until the official repo is published)
git clone {github}
cd blockle && cargo build --release</code></pre>
<h2>Create a pool</h2>
<pre><code>blockle add-chain --name MyCoin --rpc http://127.0.0.1:8332 \
    --payout-script &lt;hex scriptPubKey&gt; --scheme pplns --fee 1.0
blockle serve pool.toml</code></pre>
<h2>Interrogation</h2>
<pre><code>blockle inspect --rpc http://127.0.0.1:8332            # capability report
blockle inspect --rpc … --generate-adapter             # starter adapter for unknown chains
blockle discover https://github.com/example/newcoin    # scan a chain's source repo</code></pre>
<h2>Merged mining</h2>
<pre><code># pool.toml
[[chain.aux]]
name = "BLOCK"
rpc = "http://127.0.0.1:18981/"
chain_id = 1</code></pre>
<h2>Register with {domain}</h2>
<pre><code>blockle register --config pool.toml --biz https://{domain}
blockle serve pool.toml     # now heartbeats automatically</code></pre>
<h2>Supporting a new PoW chain</h2>
<p class="sub">Most bitcoind forks need no code: the prober writes a field-map manifest into the pool config. Truly novel chains implement the <code>PoolAdapter</code> trait (job building, share PoW validation, block submission) — <code>inspect --generate-adapter</code> emits a prefilled stub listing exactly what could not be auto-detected.</p>
<h2>Try everything locally</h2>
<pre><code>blockle demo    # simulated chain + generated pool + CPU miner + merged-mined BLOCK chain</code></pre>"#,
        github = reg.github,
        domain = site_domain(),
    );
    page_shell_seo(
        "Developers — build on Blockle",
        "Build on Blockle: Rust crate, JSON API, WASM, the Blockle VM and BLOCK-20 token standard for the post-quantum layer-1.",
        "/developers", "", body)
}

fn page_open_source(reg: &Registry) -> String {
    let body = format!(
        r#"<h1>Open Source</h1>
<p class="sub">The Blockle core — the pool engine, adapters, prober, and this monitoring server — is open source. Hosted products (Blockle Cloud, advanced monitoring, paid API tiers, custom adapter development, clearly-labeled featured placements) fund the network; none of them are required to register or appear here.</p>
<table>
<tr><td>Repository</td><td class="mono"><a href="{github}">{github}</a></td></tr>
<tr><td>License</td><td>MIT OR Apache-2.0</td></tr>
<tr><td>Contributing</td><td>issues and adapter PRs welcome — start with <code>blockle inspect --generate-adapter</code></td></tr>
<tr><td>Roadmap</td><td>native-structure parents (Kaspa, Nervos, Alephium), adapter SDK, Etchash lane, Blockle Cloud</td></tr>
</table>
<p class="note">The repository link is a configurable placeholder until the official repo is published (--github flag).</p>"#,
        github = reg.github
    );
    page_shell_seo(
        "Open Source — the Blockle codebase",
        "Blockle is open source (crates.io + GitHub): the node, wallet, pools, explorer and site. Read, audit and build on the code.",
        "/open-source", "", body)
}

// ================================================================================================
// safe_http_url — http(s)-only URL guard for merchant product images (transplanted from wf2/final)
// ================================================================================================
pub fn safe_http_url(s: &str) -> Option<String> {
    let s = s.trim();
    if s.len() > 2048 {
        return None;
    }
    let lower = s.to_ascii_lowercase();
    if !(lower.starts_with("http://") || lower.starts_with("https://")) {
        return None;
    }
    if s.chars().any(|c| c.is_control() || c == '"' || c == '\'' || c == '<' || c == '>' || c == ' ') {
        return None;
    }
    Some(s.to_string())
}


// ================================================================================================
// Merchant portal — /business
// ================================================================================================
//
// A business signs up at /business to sell inside the Blockle wallet for crypto.
// It picks which wallet-supported coins to accept (BLOCK, ZKAS, ZEC and the rest
// of the wallet's chains), gets a gated admin console (keyed by an admin token
// issued once at signup), builds a store of products priced in USD, and
// publishes a polished public store that customers pay from with their wallet.
//
// COMPLIANCE — CANNABIS:
//   At signup a business answers "Are you a cannabis company?". If YES, it MUST
//   be based in a US state where cannabis is legal (validated against
//   `LEGAL_STATES`), it MUST accept the cannabis terms for that state (recorded
//   with a version + UTC timestamp), and its accept-list is RESTRICTED to
//   shielded assets only (ZKAS / ZEC / shielded-BLOCK). A non-cannabis business
//   gets the full accept-list under the standard merchant terms. Every merchant
//   pays a flat 10% platform fee (`PLATFORM_FEE_BPS`).
//
// SECURITY INVARIANTS (do not regress):
//   * Every mutating/admin read is gated by the per-merchant admin token,
//     compared constant-time (`ct_eq`). The GET admin HTML is a shell that
//     holds nothing until the token is presented to an authed POST endpoint.
//   * Prices are SERVER-RESOLVED. A merchant stores a USD price only; the live
//     crypto amount is computed on the server at render/quote time from the
//     price infra (native coins via the accounts /account/api/prices loopback
//     proxy; BLOCK via the buy-curve reference rate). No price is ever read from
//     a client request — the 49,918-BLOCK dust-mint bug came from trusting a
//     client price, and this surface never reintroduces that class.
//   * All merchant-supplied content is escaped with `esc_html` on render, and
//     image URLs are constrained to http/https via `safe_http_url`. The admin
//     token is never serialized into any API response or public page.
//   * The cannabis flag, state and recorded terms are set once at signup and are
//     NOT editable from the admin console (a merchant cannot silently flip its
//     own compliance posture); the admin save re-enforces the shielded-only
//     accept-list for a cannabis merchant.

/// On-disk merchant store. NOT web-served (lives beside the pool registry under
/// /var/lib/blockle-biz). The admin token is persisted here and nowhere else;
/// no code path serializes a `Merchant` into an HTTP response.
const MERCHANTS_PATH: &str = "/var/lib/blockle-biz/merchants.json";
const MAX_PRODUCTS: usize = 60;
const MAX_MDESC: usize = 600;
const MAX_PDESC: usize = 300;
/// Flat platform fee charged to every merchant, in basis points (10%).
const PLATFORM_FEE_BPS: u32 = 1000;
/// Versioned terms strings recorded against each merchant at signup.
const STANDARD_TERMS_VERSION: &str = "standard-merchant-terms-2026-12-01";
const CANNABIS_TERMS_VERSION: &str = "cannabis-merchant-terms-2026-12-01";

/// A wallet-supported asset a merchant can accept. `chain`/`sym` are what the
/// accounts price proxy is keyed by for a native coin (`<chain>:native:<SYM>`).
/// `dp` is the coin's base-unit decimals. `shielded` marks the privacy coins
/// (and shielded-BLOCK) a cannabis business is restricted to.
struct AssetDef {
    sym: &'static str,
    name: &'static str,
    chain: &'static str,
    dp: u32,
    shielded: bool,
}

/// The catalog of wallet-supported coins a merchant can accept. Shielded assets
/// are listed first. Every symbol here is priceable server-side: BLOCK via the
/// buy-curve reference, the rest via the accounts price proxy (stablecoins pin
/// to $1 there). Adding a coin here requires that the proxy can price its
/// symbol — see services/accounts/src/prices.js.
fn wallet_assets() -> &'static [AssetDef] {
    &[
        AssetDef { sym: "BLOCK", name: "Blockle (shielded)", chain: "block", dp: 8, shielded: true },
        AssetDef { sym: "ZKAS", name: "ZKAS", chain: "zkas", dp: 8, shielded: true },
        AssetDef { sym: "ZEC", name: "Zcash (shielded)", chain: "zcash", dp: 8, shielded: true },
        AssetDef { sym: "BTC", name: "Bitcoin", chain: "bitcoin", dp: 8, shielded: false },
        AssetDef { sym: "ETH", name: "Ethereum", chain: "ethereum", dp: 18, shielded: false },
        AssetDef { sym: "SOL", name: "Solana", chain: "solana", dp: 9, shielded: false },
        AssetDef { sym: "USDC", name: "USD Coin", chain: "ethereum", dp: 6, shielded: false },
        AssetDef { sym: "USDT", name: "Tether", chain: "ethereum", dp: 6, shielded: false },
        AssetDef { sym: "LTC", name: "Litecoin", chain: "litecoin", dp: 8, shielded: false },
        AssetDef { sym: "DOGE", name: "Dogecoin", chain: "dogecoin", dp: 8, shielded: false },
        AssetDef { sym: "BCH", name: "Bitcoin Cash", chain: "bitcoincash", dp: 8, shielded: false },
        AssetDef { sym: "KAS", name: "Kaspa", chain: "kaspa", dp: 8, shielded: false },
        AssetDef { sym: "XRP", name: "XRP", chain: "xrp", dp: 6, shielded: false },
        AssetDef { sym: "XLM", name: "Stellar", chain: "stellar", dp: 7, shielded: false },
        AssetDef { sym: "TRX", name: "Tron", chain: "tron", dp: 6, shielded: false },
        AssetDef { sym: "TON", name: "Toncoin", chain: "ton", dp: 9, shielded: false },
        AssetDef { sym: "ADA", name: "Cardano", chain: "cardano", dp: 6, shielded: false },
        AssetDef { sym: "XTZ", name: "Tezos", chain: "tezos", dp: 6, shielded: false },
    ]
}

fn asset_def(sym: &str) -> Option<&'static AssetDef> {
    wallet_assets().iter().find(|a| a.sym == sym)
}

fn is_shielded(sym: &str) -> bool {
    asset_def(sym).map(|a| a.shielded).unwrap_or(false)
}

/// US states + DC where cannabis is legal (best-effort adult-use list; this is a
/// compliance gate, versioned with the cannabis terms). `(code, name)`.
fn legal_states() -> &'static [(&'static str, &'static str)] {
    &[
        ("AK", "Alaska"), ("AZ", "Arizona"), ("CA", "California"), ("CO", "Colorado"),
        ("CT", "Connecticut"), ("DC", "District of Columbia"), ("DE", "Delaware"),
        ("IL", "Illinois"), ("MA", "Massachusetts"), ("MD", "Maryland"), ("ME", "Maine"),
        ("MI", "Michigan"), ("MN", "Minnesota"), ("MO", "Missouri"), ("MT", "Montana"),
        ("NJ", "New Jersey"), ("NM", "New Mexico"), ("NV", "Nevada"), ("NY", "New York"),
        ("OH", "Ohio"), ("OR", "Oregon"), ("RI", "Rhode Island"), ("VA", "Virginia"),
        ("VT", "Vermont"), ("WA", "Washington"),
    ]
}

fn legal_state(code: &str) -> bool {
    let c = code.to_ascii_uppercase();
    legal_states().iter().any(|(k, _)| *k == c)
}

fn state_name(code: &str) -> String {
    let c = code.to_ascii_uppercase();
    legal_states()
        .iter()
        .find(|(k, _)| *k == c)
        .map(|(_, n)| n.to_string())
        .unwrap_or_else(|| c.clone())
}

/// Platform pricing is a simple, UNIVERSAL choice — the same in every state, for
/// every business (cannabis or not): a merchant pays EITHER the revenue-share
/// percentage (`PLATFORM_FEE_BPS` = 10% per sale, no monthly cost) OR a flat
/// `SUB_USD_PER_MONTH` subscription (and then 0% per sale). The merchant picks
/// one at signup and can switch; see `MerchantPlan`.
const SUB_USD_PER_MONTH: u32 = 100;

/// The pricing plan a merchant is on. "rev" = 10% revenue share (the default,
/// no monthly fee); "sub" = flat $100/month and 0% per sale. Stored as a short
/// string on the Merchant so it's forward-compatible if more plans are added.
fn normalize_plan(p: &str) -> String {
    match p.trim().to_ascii_lowercase().as_str() {
        "sub" | "sub100" | "monthly" | "100" => "sub".to_string(),
        _ => "rev".to_string(), // default: 10% revenue share
    }
}

/// A stored plan string, defaulting an empty/legacy value to "rev" (10%).
fn plan_or_default(p: &str) -> &str { if p.is_empty() { "rev" } else { p } }

/// Is a store LIVE (eligible for the public directory / orders)? A merchant goes
/// live by confirming it holds the required licenses (self-attestation); the
/// legacy embed-verification scanner remains an alternate path.
fn is_published(m: &Merchant) -> bool { m.license_confirmed || m.embed_verified }

/// States whose rules do NOT permit a percentage-based platform fee. In these
/// states the 10% revenue-share plan is NOT offered — the merchant can only
/// choose the flat $100/month plan. Only states CONFIRMED to outlaw a percentage
/// fee are listed (California); the list extends as each state is confirmed.
/// Everywhere else both plans are available.
fn pct_fee_outlawed(code: &str) -> bool {
    matches!(code.to_ascii_uppercase().as_str(), "CA")
}

/// Codes of the states where the percentage plan is outlawed (for the client).
fn pct_outlawed_states() -> Vec<&'static str> {
    legal_states().iter().map(|(c, _)| *c).filter(|c| pct_fee_outlawed(c)).collect()
}

/// Resolve the plan a merchant may actually be on given their state: a merchant
/// in a percentage-outlawed state is forced to "sub" regardless of what was
/// submitted (server-enforced, fail-closed). `state` is "" for non-cannabis.
fn resolve_plan(requested: &str, state: &str) -> String {
    let p = normalize_plan(requested);
    if !state.is_empty() && pct_fee_outlawed(state) { return "sub".to_string(); }
    p
}

// ---- Public marketplace directory: categories, coverage, filtering ----------
//
// The directory is a READ-ONLY, no-auth view over the live merchant store. A
// store is only ever listed when it is PUBLISHED (`embed_verified == true`);
// setup/drafting is unrestricted but going live requires the embed scan. The
// filter rules below are server-enforced and fail-closed — in particular the
// cannabis category is never returned unless a legal adult-use `state` is
// supplied that matches the store's licensed compliance state.

/// Categories the portal supports. Always includes "cannabis" (a cannabis
/// merchant is forced into it; a non-cannabis merchant can never self-assign
/// it, so it cannot be used to dodge the state gate). `(key, label)`.
fn store_categories() -> &'static [(&'static str, &'static str)] {
    &[
        ("general", "General"),
        ("food", "Food & Drink"),
        ("apparel", "Apparel & Accessories"),
        ("art", "Art & Collectibles"),
        ("electronics", "Electronics"),
        ("home", "Home & Garden"),
        ("services", "Services"),
        ("digital", "Digital Goods"),
        ("cannabis", "Cannabis"),
        ("other", "Other"),
    ]
}

/// Normalize a requested category key against the supported set. A cannabis
/// merchant is always "cannabis"; a non-cannabis merchant that asks for
/// "cannabis" (or anything unknown/empty) falls back to "general".
fn normalize_category(raw: &str, cannabis: bool) -> String {
    if cannabis {
        return "cannabis".to_string();
    }
    let c = raw.trim().to_ascii_lowercase();
    if c == "cannabis" {
        return "general".to_string();
    }
    store_categories()
        .iter()
        .find(|(k, _)| *k == c)
        .map(|(k, _)| k.to_string())
        .unwrap_or_else(|| "general".to_string())
}

/// The effective, trusted category for a stored merchant (forces cannabis).
fn merchant_category(m: &Merchant) -> String {
    normalize_category(&m.category, m.cannabis)
}

/// Finite, in-range WGS84 coordinate.
fn valid_latlng(lat: f64, lng: f64) -> bool {
    lat.is_finite() && lng.is_finite() && lat.abs() <= 90.0 && lng.abs() <= 180.0
}

/// Great-circle distance in miles between two points (haversine).
fn haversine_mi(lat1: f64, lng1: f64, lat2: f64, lng2: f64) -> f64 {
    const R_MI: f64 = 3958.7613; // mean Earth radius in miles
    let (p1, p2) = (lat1.to_radians(), lat2.to_radians());
    let dp = (lat2 - lat1).to_radians();
    let dl = (lng2 - lng1).to_radians();
    let a = (dp / 2.0).sin().powi(2) + p1.cos() * p2.cos() * (dl / 2.0).sin().powi(2);
    2.0 * R_MI * a.sqrt().min(1.0).asin()
}

/// Does a published store cover a query point? Requires a valid location, a
/// positive radius, and that the store delivers OR offers pickup; the point
/// must then fall inside the radius. Fail-closed on anything missing.
/// (Legacy single-location gate; the live directory uses `location_covers` on
/// each location. Retained as the migration reference + covered by tests.)
#[allow(dead_code)]
fn store_covers(m: &Merchant, qlat: f64, qlng: f64) -> bool {
    let (Some(la), Some(lo)) = (m.lat, m.lng) else { return false };
    if !valid_latlng(la, lo) || !valid_latlng(qlat, qlng) {
        return false;
    }
    if !m.delivery_radius_mi.is_finite() || m.delivery_radius_mi <= 0.0 {
        return false;
    }
    if !(m.delivery || m.pickup) {
        return false;
    }
    haversine_mi(la, lo, qlat, qlng) <= m.delivery_radius_mi
}

/// Is a store eligible to appear in the public directory for these filters?
/// SERVER-ENFORCED + FAIL-CLOSED:
///   * not published (embed-unverified) -> never;
///   * cannabis -> only with a legal `state` supplied that equals the store's
///     licensed compliance state (terms recorded), regardless of category filter;
///   * `category`/`crypto` filters applied when supplied;
///   * `coord` (lat/lng) -> only stores whose coverage includes the point.
/// (Legacy single-location gate; the live directory now uses
/// `store_matches_merchant` + per-location `location_matches`. Retained as the
/// migration reference + covered by tests.)
#[allow(dead_code)]
fn store_matches(
    m: &Merchant,
    category: &str,
    state: &str,
    crypto: &str,
    coord: Option<(f64, f64)>,
) -> bool {
    // Published gate — the single source of "live".
    if !is_published(m) {
        return false;
    }
    // Category filter (empty = any).
    if !category.trim().is_empty() && !merchant_category(m).eq_ignore_ascii_case(category.trim()) {
        return false;
    }
    // Cannabis compliance gate runs for every cannabis store, even with no
    // category filter, so a bare query can never surface a cannabis store.
    if m.cannabis {
        if m.terms_accepted_at == 0 || !legal_state(&m.state) {
            return false; // not a properly-licensed cannabis posture
        }
        let st = state.trim().to_ascii_uppercase();
        if st.is_empty() || !legal_state(&st) || st != m.state.to_ascii_uppercase() {
            return false;
        }
    }
    // Accepted-crypto filter.
    if !crypto.trim().is_empty() {
        let want = crypto.trim().to_ascii_uppercase();
        if !m.accept.iter().any(|s| s.eq_ignore_ascii_case(&want)) {
            return false;
        }
    }
    // Geo coverage.
    if let Some((la, lo)) = coord {
        if !store_covers(m, la, lo) {
            return false;
        }
    }
    true
}

/// Does a specific LOCATION cover a query point? Same fail-closed rules as
/// `store_covers`, but reading the location's own coordinates/radius/fulfilment.
fn location_covers(loc: &Location, qlat: f64, qlng: f64) -> bool {
    let (Some(la), Some(lo)) = (loc.lat, loc.lng) else { return false };
    if !valid_latlng(la, lo) || !valid_latlng(qlat, qlng) {
        return false;
    }
    if !loc.delivery_radius_mi.is_finite() || loc.delivery_radius_mi <= 0.0 {
        return false;
    }
    if !(loc.delivery || loc.pickup) {
        return false;
    }
    haversine_mi(la, lo, qlat, qlng) <= loc.delivery_radius_mi
}

/// Merchant-level directory gate (published + category + crypto). The cannabis
/// base posture (terms recorded) is checked here; the per-LOCATION state gate and
/// coverage are applied by `location_matches`. SERVER-ENFORCED + FAIL-CLOSED.
fn store_matches_merchant(m: &Merchant, category: &str, crypto: &str) -> bool {
    if !is_published(m) {
        return false;
    }
    if !category.trim().is_empty() && !merchant_category(m).eq_ignore_ascii_case(category.trim()) {
        return false;
    }
    // Cannabis base posture: a store with no recorded terms (not licensed) is
    // never shown, regardless of location.
    if m.cannabis && (m.terms_accepted_at == 0 || !legal_state(&m.state)) {
        return false;
    }
    if !crypto.trim().is_empty() {
        let want = crypto.trim().to_ascii_uppercase();
        if !m.accept.iter().any(|s| s.eq_ignore_ascii_case(&want)) {
            return false;
        }
    }
    true
}

/// Per-LOCATION directory gate, applied once the merchant-level gate passes.
/// FAIL-CLOSED:
///   * cannabis -> the LOCATION's state must be legal AND equal the supplied
///     `state` filter (which must itself be legal + non-empty). This is the
///     per-location legal-state gate: a cannabis chain is listed in a location
///     only for a matching legal state.
///   * `coord` (lat/lng) -> only when the location's coverage includes the point.
fn location_matches(m: &Merchant, loc: &Location, state: &str, coord: Option<(f64, f64)>) -> bool {
    location_matches_zoned(m, loc, state, coord, "", "")
}

/// Full coverage match with the smarter delivery zones. A customer is covered
/// when the location's RADIUS includes their point OR their city/ZIP is in the
/// location's delivery `zones` (zone coverage requires the location to offer
/// delivery). If no geo signal is supplied at all (no coord, no city, no zip)
/// the location matches (an un-geofiltered listing). FAIL-CLOSED on the cannabis
/// per-location state gate.
fn location_matches_zoned(
    m: &Merchant,
    loc: &Location,
    state: &str,
    coord: Option<(f64, f64)>,
    city: &str,
    zip: &str,
) -> bool {
    if m.cannabis {
        let locst = loc.state.trim().to_ascii_uppercase();
        if locst.is_empty() || !legal_state(&locst) {
            return false;
        }
        let st = state.trim().to_ascii_uppercase();
        if st.is_empty() || !legal_state(&st) || st != locst {
            return false;
        }
    }
    let want_geo = coord.is_some() || !city.trim().is_empty() || !zip.trim().is_empty();
    if want_geo {
        let radius_ok = coord.map_or(false, |(la, lo)| location_covers(loc, la, lo));
        let zone_ok = loc.delivery && zones_cover(&loc.delivery_zones, city, zip);
        if !(radius_ok || zone_ok) {
            return false;
        }
    }
    true
}

/// Public directory view of a store LOCATION — NO secrets (no token, no verify
/// id, no contact email, no crypto receiving addresses). One row per published
/// location: carries `locationId` + `locationLabel`, and the location's own
/// coordinates / radius / fulfilment / state. When the merchant has more than one
/// location the row's `name` is "<storeName> — <locationLabel>".
fn market_store_json_loc(m: &Merchant, loc: &Location, multi: bool) -> Value {
    let shielded: Vec<&str> = m
        .accept
        .iter()
        .filter(|s| is_shielded(s))
        .map(|s| s.as_str())
        .collect();
    let location = match (loc.lat, loc.lng) {
        (Some(la), Some(lo)) if valid_latlng(la, lo) => json!({ "lat": la, "lng": lo }),
        _ => Value::Null,
    };
    let name = if multi && !loc.label.trim().is_empty() {
        format!("{} — {}", m.name, loc.label)
    } else {
        m.name.clone()
    };
    json!({
        "slug": m.slug,
        "locationId": loc.id,
        "locationLabel": loc.label,
        "name": name,
        "category": merchant_category(m),
        "medical": m.medical,
        "acceptedAssets": m.accept,
        "shieldedAssets": shielded,
        "location": location,
        "deliveryRadiusMi": loc.delivery_radius_mi,
        "deliveryZones": loc.delivery_zones,
        "delivery": loc.delivery,
        "pickup": loc.pickup,
        "storeUrl": format!("/business/store/{}", m.slug),
        "address": loc.address,
        "city": loc.city,
        "state": loc.state,
        "hours": loc.hours,
    })
}

/// Public directory view of a store — NO secrets (no token, no verify id, no
/// contact email). Addresses are omitted too; customers read those from the
/// store page itself. (Legacy single-row view, retained for callers/tests.)
#[allow(dead_code)]
fn market_store_json(m: &Merchant) -> Value {
    let shielded: Vec<&str> = m
        .accept
        .iter()
        .filter(|s| is_shielded(s))
        .map(|s| s.as_str())
        .collect();
    let location = match (m.lat, m.lng) {
        (Some(la), Some(lo)) if valid_latlng(la, lo) => json!({ "lat": la, "lng": lo }),
        _ => Value::Null,
    };
    // Cannabis stores surface their licensed compliance state; others their
    // self-declared store state.
    let state = if m.cannabis { m.state.clone() } else { m.store_state.clone() };
    json!({
        "slug": m.slug,
        "name": m.name,
        "category": merchant_category(m),
        "acceptedAssets": m.accept,
        "shieldedAssets": shielded,
        "location": location,
        "deliveryRadiusMi": m.delivery_radius_mi,
        "delivery": m.delivery,
        "pickup": m.pickup,
        "storeUrl": format!("/business/store/{}", m.slug),
        "city": m.city,
        "state": state,
    })
}

/// Max distinct storefront/service locations a merchant may list. A sane cap so
/// the directory (one row per published location) stays bounded.
const MAX_LOCATIONS: usize = 25;

/// One storefront / service location for a merchant. A merchant may run several
/// (e.g. "Downtown", "Uptown"), each with its own coordinates, coverage radius
/// and fulfilment options. ADDITIVE: every field is `#[serde(default)]` so a
/// merchant record written before multi-location (no `locations[]`) still loads,
/// and a single legacy location is derived on the fly (see `merchant_locations`).
#[derive(Clone, Serialize, Deserialize, Default)]
struct Location {
    /// Stable, merchant-unique id (alphanumeric). Assigned on save when missing.
    #[serde(default)]
    id: String,
    /// Human label, e.g. "Downtown" (display only).
    #[serde(default)]
    label: String,
    /// Street address (display only; public storefront info, not a crypto key).
    #[serde(default)]
    address: String,
    /// Human city label (display only).
    #[serde(default)]
    city: String,
    /// 2-letter US state. For a cannabis merchant this is forced to the fixed
    /// compliance `state` at save (a cannabis chain is only licensed in its one
    /// recorded state); for a non-cannabis merchant it is display + coverage.
    #[serde(default)]
    state: String,
    /// Coverage centre (admin-supplied; no server-side geocoding).
    #[serde(default)]
    lat: Option<f64>,
    #[serde(default)]
    lng: Option<f64>,
    /// Delivery / pickup coverage radius in miles (0 = no coverage match).
    #[serde(default)]
    delivery_radius_mi: f64,
    /// Smarter delivery coverage: an explicit list of zones this location
    /// delivers to — town/city names, neighborhoods/districts, or ZIP codes
    /// (a bare "551" matches the 55101–55199 prefix). Gives a business precise
    /// control beyond a radius circle; a customer is covered if their city OR
    /// ZIP matches ANY zone (union with the radius). Each entry is normalized
    /// lowercase, deduped, capped. Empty = fall back to the radius alone.
    #[serde(default)]
    delivery_zones: Vec<String>,
    #[serde(default)]
    delivery: bool,
    #[serde(default)]
    pickup: bool,
    /// Optional free-text hours (display only).
    #[serde(default)]
    hours: String,
}

/// Max delivery zones per location, and max length of each entry.
const MAX_DELIVERY_ZONES: usize = 60;
const MAX_ZONE_LEN: usize = 40;

/// Normalize a raw zone entry: trim, lowercase, collapse inner whitespace, cap
/// length. A ZIP keeps its digits. Returns "" for junk (dropped by the caller).
fn normalize_zone(raw: &str) -> String {
    let t = raw.trim().to_ascii_lowercase();
    let t: String = t.split_whitespace().collect::<Vec<_>>().join(" ");
    t.chars().take(MAX_ZONE_LEN).collect()
}

/// Parse a zones list from either a JSON array of strings or a single string
/// with comma/newline separators. Normalized, deduped, capped.
fn parse_delivery_zones(v: Option<&Value>) -> Vec<String> {
    let mut raw: Vec<String> = Vec::new();
    match v {
        Some(Value::Array(a)) => {
            for e in a {
                if let Some(s) = e.as_str() { raw.push(s.to_string()); }
            }
        }
        Some(Value::String(s)) => {
            for part in s.split(|c| c == ',' || c == '\n' || c == ';') {
                raw.push(part.to_string());
            }
        }
        _ => {}
    }
    let mut out: Vec<String> = Vec::new();
    for r in raw {
        let z = normalize_zone(&r);
        if z.is_empty() || out.contains(&z) { continue; }
        out.push(z);
        if out.len() >= MAX_DELIVERY_ZONES { break; }
    }
    out
}

/// Does a location's zone list cover a customer's `city`/`zip`? City matches a
/// zone case-insensitively; a ZIP matches a zone exactly OR by digit prefix (a
/// zone of "551" covers any ZIP starting 551). Empty inputs never match.
fn zones_cover(zones: &[String], city: &str, zip: &str) -> bool {
    let city_n = normalize_zone(city);
    let zip_n: String = zip.chars().filter(|c| c.is_ascii_digit()).collect();
    for z in zones {
        if !city_n.is_empty() && *z == city_n { return true; }
        let zdigits: String = z.chars().filter(|c| c.is_ascii_digit()).collect();
        // Treat a zone as a ZIP (prefix) only when it is ALL digits.
        if !zip_n.is_empty() && !zdigits.is_empty() && z.chars().all(|c| c.is_ascii_digit()) {
            if zip_n == zdigits || zip_n.starts_with(zdigits.as_str()) { return true; }
        }
    }
    false
}

#[derive(Clone, Serialize, Deserialize)]
struct Product {
    id: String,
    name: String,
    #[serde(default)]
    description: String,
    /// http/https image URL (validated with `safe_http_url`) or empty.
    #[serde(default)]
    image: String,
    /// Merchant-set USD price — the ONLY price the merchant controls. The
    /// crypto amount is derived from this server-side, never the reverse.
    usd: f64,
}

#[derive(Clone, Serialize, Deserialize)]
struct Merchant {
    /// Public, unguessable id (16 hex). Used by the admin console to address
    /// the merchant; not secret on its own (the token is the secret).
    id: String,
    /// URL slug for the public store (unique).
    slug: String,
    /// Admin secret (64 hex). Persisted here only; never leaves the server.
    token: String,
    name: String,
    #[serde(default)]
    description: String,
    /// Operator/merchant contact — stored, never rendered on the public store.
    #[serde(default)]
    contact_email: String,
    /// Symbols from `wallet_assets()` this merchant accepts.
    #[serde(default)]
    accept: Vec<String>,
    /// Receiving address per accepted symbol. These are public (printed on the
    /// store so customers can pay); the admin token is the only secret.
    #[serde(default)]
    addresses: HashMap<String, String>,
    /// Compliance posture, fixed at signup.
    #[serde(default)]
    cannabis: bool,
    /// MERCHANT-DECLARED: this store serves medical cannabis patients (a medical
    /// dispensary). Self-asserted by the licensed merchant — Blockle holds no
    /// cannabis license and does not verify this; it only surfaces the flag as a
    /// directory filter + badge. Editable by the merchant in admin. Additive.
    #[serde(default)]
    medical: bool,
    /// Pricing plan: "rev" = 10% revenue share (default, no monthly fee), "sub"
    /// = flat $100/month and 0% per sale. Chosen at signup; a merchant in a
    /// percentage-outlawed state is always "sub". Additive (old records default
    /// to "rev" via `plan_or_default`). See `SUB_USD_PER_MONTH`/`resolve_plan`.
    #[serde(default)]
    plan: String,
    #[serde(default)]
    state: String,
    #[serde(default)]
    terms_version: String,
    #[serde(default)]
    terms_accepted_at: u64,
    created: u64,
    #[serde(default)]
    products: Vec<Product>,

    // ---- Directory + go-live (additive; all default so existing records load) ----
    /// Store category key (one of `store_categories()`). A cannabis merchant is
    /// always "cannabis"; a non-cannabis merchant can never self-assign it.
    #[serde(default)]
    category: String,
    /// Declared merchant website (http/https), where the verification embed must
    /// live. Always passed through `safe_http_url`. Changing it invalidates a
    /// prior embed verification.
    #[serde(default)]
    website: String,
    /// Embed-verification state. Set true only by the scanner finding this
    /// merchant's `data-blockle-verify` id on `website`. This is now an OPTIONAL
    /// alternate path to going live — see `license_confirmed` + `is_published`.
    #[serde(default)]
    embed_verified: bool,
    /// Self-attestation that the business holds every license required to sell
    /// what it lists (for a cannabis store, its state cannabis license). Checking
    /// this box takes the store LIVE immediately — it's the primary go-live gate.
    /// Blockle is a platform that connects customers to the business and does not
    /// itself verify or hold any license; this is the merchant's own attestation.
    #[serde(default)]
    license_confirmed: bool,
    /// UTC seconds of the last embed-verification attempt (0 = never).
    #[serde(default)]
    embed_checked_at: u64,
    /// Human city label (display only).
    #[serde(default)]
    city: String,
    /// 2-letter US state the (non-cannabis) store is in / serves — directory
    /// display + is NOT a compliance gate. Cannabis stores use the fixed
    /// compliance `state` instead.
    #[serde(default)]
    store_state: String,
    /// Admin-set coordinates for coverage matching (geocoding is NOT done
    /// server-side — see the no-third-party-geocoder rule; admin supplies these).
    #[serde(default)]
    lat: Option<f64>,
    #[serde(default)]
    lng: Option<f64>,
    /// Delivery / pickup coverage radius in miles (0 = no coverage match).
    #[serde(default)]
    delivery_radius_mi: f64,
    #[serde(default)]
    delivery: bool,
    #[serde(default)]
    pickup: bool,

    /// Multiple storefront / service locations (additive). When empty, the
    /// legacy single-location fields above are treated as one default location
    /// (see `merchant_locations`). When non-empty, this is authoritative and the
    /// legacy fields are kept coherent (derived from `locations[0]` + the OR of
    /// delivery/pickup) so legacy consumers keep working.
    #[serde(default)]
    locations: Vec<Location>,
}

/// Effective, trusted locations for a merchant. If the merchant has explicit
/// `locations`, those are used verbatim. Otherwise a SINGLE default location is
/// derived from the legacy single-location fields (migration), so existing
/// records (and stores saved by an old client) keep their directory behaviour.
/// For a cannabis merchant the derived location's state is the fixed compliance
/// `state`; for a non-cannabis merchant it is the self-declared `store_state`.
fn merchant_locations(m: &Merchant) -> Vec<Location> {
    if !m.locations.is_empty() {
        return m.locations.clone();
    }
    let state = if m.cannabis { m.state.clone() } else { m.store_state.clone() };
    vec![Location {
        id: "default".to_string(),
        label: String::new(),
        address: String::new(),
        city: m.city.clone(),
        state,
        lat: m.lat,
        lng: m.lng,
        delivery_radius_mi: m.delivery_radius_mi,
        // Legacy single-location merchants have no per-location zone list.
        delivery_zones: Vec::new(),
        delivery: m.delivery,
        pickup: m.pickup,
        hours: String::new(),
    }]
}

/// Serialize read-modify-write of the merchant store, so a concurrent signup
/// and admin-save cannot lose each other's write (the whole map is rewritten
/// under this lock).
fn merchants_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

fn merchants_load() -> HashMap<String, Merchant> {
    fs::read_to_string(MERCHANTS_PATH)
        .ok()
        .and_then(|s| serde_json::from_str::<HashMap<String, Merchant>>(&s).ok())
        .unwrap_or_default()
}

fn merchants_save(map: &HashMap<String, Merchant>) -> bool {
    if let Some(dir) = std::path::Path::new(MERCHANTS_PATH).parent() {
        let _ = fs::create_dir_all(dir);
    }
    match serde_json::to_string_pretty(map) {
        Ok(raw) => fs::write(MERCHANTS_PATH, raw).is_ok(),
        Err(_) => false,
    }
}

// ---- pure, unit-tested helpers ----------------------------------------------

/// Sanitize a single-line stored field: drop control bytes and angle brackets,
/// cap length, trim. (Render still escapes via `esc_html` — defense in depth.)
fn field1(s: &str, max: usize) -> String {
    let v: String = s
        .chars()
        .filter(|c| !c.is_control() && *c != '<' && *c != '>')
        .take(max)
        .collect();
    v.trim().to_string()
}

/// Sanitize a multi-line stored field: keep newlines/tabs, drop other control
/// bytes and angle brackets, cap length.
fn fieldm(s: &str, max: usize) -> String {
    s.chars()
        .filter(|c| *c == '\n' || *c == '\t' || !c.is_control())
        .filter(|c| *c != '<' && *c != '>')
        .take(max)
        .collect()
}

/// Sanitize a chain address to a safe charset (addresses are alnum plus a few
/// separators across BLOCK/Kaspa-family/base58/bech32 encodings).
fn addr_field(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == ':' || *c == '_' || *c == '-')
        .take(120)
        .collect()
}

/// Normalize + validate a requested accept-list into an ordered, de-duplicated
/// list of known wallet symbols (catalog order preserved). Unknown symbols are
/// dropped.
fn normalize_accept(raw: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for a in wallet_assets() {
        if raw.iter().any(|s| s.eq_ignore_ascii_case(a.sym)) && !out.iter().any(|x| x == a.sym) {
            out.push(a.sym.to_string());
        }
    }
    out
}

/// Shared signup/update validation. Enforces: a name, a non-empty accept-list of
/// KNOWN assets each with a receiving address, explicit terms acceptance, and —
/// for a cannabis business — a legal US state plus a shielded-only accept-list.
fn validate_merchant_input(
    name: &str,
    accept: &[String],
    addresses: &HashMap<String, String>,
    cannabis: bool,
    state: &str,
    accept_terms: bool,
) -> Result<(), String> {
    if name.trim().is_empty() {
        return Err("business name is required".into());
    }
    if accept.is_empty() {
        return Err("choose at least one coin to accept".into());
    }
    for sym in accept {
        if asset_def(sym).is_none() {
            return Err(format!("{sym} is not a supported coin"));
        }
        let has_addr = addresses.get(sym).map(|a| !a.trim().is_empty()).unwrap_or(false);
        if !has_addr {
            return Err(format!("a {sym} receiving address is required"));
        }
    }
    if !accept_terms {
        return Err("you must accept the merchant terms to open a store".into());
    }
    if cannabis {
        if !legal_state(state) {
            return Err("select the US state where your cannabis business is legally based".into());
        }
        if let Some(bad) = accept.iter().find(|s| !is_shielded(s)) {
            return Err(format!(
                "a cannabis business may only accept shielded coins (ZKAS, ZEC, BLOCK) — {bad} is not shielded"
            ));
        }
    }
    Ok(())
}

/// Validate a merchant-entered USD price. Rejects non-finite, negative, and
/// absurd values rather than silently coercing — a bad price must surface, not
/// become a $0 or NaN item.
fn valid_usd(x: f64) -> bool {
    x.is_finite() && x >= 0.0 && x <= 1_000_000_000.0
}

/// Human coin amount for a USD price at a USD/coin rate. None when the rate is
/// missing or non-positive (fail-closed: show no fabricated amount).
fn usd_to_coin_amount(usd: f64, usd_per_coin: f64) -> Option<f64> {
    if !usd.is_finite() || usd < 0.0 {
        return None;
    }
    if !usd_per_coin.is_finite() || usd_per_coin <= 0.0 {
        return None;
    }
    let amt = usd / usd_per_coin;
    if amt.is_finite() {
        Some(amt)
    } else {
        None
    }
}

/// Convert a human coin amount to base units (integer), rounding to nearest.
/// None on overflow / non-finite.
fn coin_base_units(amount: f64, decimals: u32) -> Option<u64> {
    if !amount.is_finite() || amount < 0.0 {
        return None;
    }
    let scaled = (amount * 10f64.powi(decimals as i32)).round();
    if scaled.is_finite() && scaled >= 0.0 && scaled < 1.8e19 {
        Some(scaled as u64)
    } else {
        None
    }
}

/// BLOCK/USD reference rate, resolved server-side. Prefers the latest recorded
/// buy-curve snapshot price; falls back to the configured curve start price;
/// finally the $0.10 curve floor. This is the site's only server-side BLOCK/USD
/// reference (there is no BLOCK/USD oracle — the price infra never prices
/// BLOCK), and the store page labels BLOCK amounts as the buy-curve rate.
fn block_usd_from(config: &Value, history: &Value) -> Option<f64> {
    if let Some(arr) = history.as_array() {
        for e in arr.iter().rev() {
            if let Some(p) = e
                .get("price")
                .or_else(|| e.get("priceUsd"))
                .or_else(|| e.get("p"))
                .and_then(|v| v.as_f64())
            {
                if p.is_finite() && p > 0.0 {
                    return Some(p);
                }
            }
        }
    }
    let start = config
        .get("startPrice")
        .and_then(|v| v.as_f64())
        .filter(|p| p.is_finite() && *p > 0.0)
        .unwrap_or(0.10);
    Some(start)
}

fn usd_per_block() -> Option<f64> {
    let config: Value = serde_json::from_str(&buy_config()).unwrap_or_else(|_| json!({}));
    let history: Value = serde_json::from_str(&buy_history()).unwrap_or_else(|_| json!([]));
    block_usd_from(&config, &history)
}

/// Ask the accounts price proxy (loopback) for a native coin's USD spot price.
/// Returns None when unconfigured/unreachable or the coin cannot be priced —
/// the store then shows the USD figure and marks the live crypto rate as
/// momentarily unavailable rather than inventing one.
fn accounts_price_usd(chain: &str, symbol: &str) -> Option<f64> {
    let port = std::env::var("ACCOUNTS_PORT")
        .ok()
        .and_then(|p| p.parse::<u16>().ok())
        .unwrap_or(8930);
    let url = format!("http://127.0.0.1:{port}/account/api/prices");
    let body = json!({ "assets": [{ "chain": chain, "symbol": symbol, "kind": "native" }] });
    let raw = http::post(&url, "application/json", body.to_string().as_bytes(), Duration::from_secs(5)).ok()?;
    let v: Value = serde_json::from_slice(&raw).ok()?;
    let key = format!("{chain}:native:{}", symbol.to_uppercase());
    v.get("prices")?
        .get(&key)?
        .as_f64()
        .filter(|x| x.is_finite() && *x > 0.0)
}

/// USD/coin for any accepted asset, resolved server-side with a short per-symbol
/// cache so a burst of store renders hits the upstream proxy at most once per
/// TTL. BLOCK is priced from the buy-curve reference; every other coin from the
/// accounts proxy (stablecoins pin to $1 there). None = not priceable right now.
fn asset_usd(def: &AssetDef) -> Option<f64> {
    if def.sym == "BLOCK" {
        return usd_per_block();
    }
    static CACHE: OnceLock<Mutex<HashMap<String, (f64, u64)>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    {
        let c = cache.lock().unwrap();
        if let Some((v, at)) = c.get(def.sym) {
            if *at > 0 && now_unix().saturating_sub(*at) < 30 && *v > 0.0 {
                return Some(*v);
            }
        }
    }
    let v = accounts_price_usd(def.chain, def.sym)?;
    cache.lock().unwrap().insert(def.sym.to_string(), (v, now_unix()));
    Some(v)
}

/// Format a coin amount for display/links: trims to `dp` decimals, drops
/// trailing zeros, keeps at least one significant figure.
fn fmt_amount(x: f64, dp: usize) -> String {
    if !x.is_finite() || x < 0.0 {
        return "0".into();
    }
    let s = format!("{x:.*}", dp);
    if s.contains('.') {
        s.trim_end_matches('0').trim_end_matches('.').to_string()
    } else {
        s
    }
}

// ---- JSON views (admin + public quote) --------------------------------------

/// Admin view of a merchant — everything EXCEPT the token.
/// Public, non-secret verification id for a merchant's embeds. Derived one-way
/// from the admin token via double-SHA256 (24 hex), so it is stable and bound to
/// the merchant but CANNOT be reversed to the admin token. Embed snippets carry
/// it in `data-blockle-verify` so a future embed-verification scanner can confirm
/// the badge sits on the merchant's own domain, without ever exposing the secret.
fn merchant_verify_id(token: &str) -> String {
    hex::encode(crate::btc::dsha256(token.as_bytes()))
        .chars()
        .take(24)
        .collect()
}

fn merchant_admin_json(m: &Merchant) -> Value {
    json!({
        "id": m.id,
        "slug": m.slug,
        "name": m.name,
        "description": m.description,
        "contactEmail": m.contact_email,
        "accept": m.accept,
        "addresses": m.addresses,
        "cannabis": m.cannabis,
        "medical": m.medical,
        "state": m.state,
        "stateName": if m.cannabis { state_name(&m.state) } else { String::new() },
        "termsVersion": m.terms_version,
        "termsAcceptedAt": m.terms_accepted_at,
        "feeBps": PLATFORM_FEE_BPS,
        // Pricing plan + whether the merchant may switch to the 10% plan (locked
        // to $100/month in percentage-outlawed states).
        "plan": plan_or_default(&m.plan),
        "subUsdPerMonth": SUB_USD_PER_MONTH,
        "planLocked": !m.state.is_empty() && pct_fee_outlawed(&m.state),
        "created": m.created,
        // Non-secret embed verification id (NOT the admin token).
        "verifyId": merchant_verify_id(&m.token),
        // Directory + go-live state (non-secret; the admin console renders these).
        "category": merchant_category(m),
        "website": m.website,
        "embedVerified": m.embed_verified,
        "embedCheckedAt": m.embed_checked_at,
        // License self-attestation (the primary go-live gate).
        "licenseConfirmed": m.license_confirmed,
        // A store is PUBLISHED (in the directory) when it has confirmed licenses
        // OR passed embed verification.
        "published": is_published(m),
        "city": m.city,
        "storeState": m.store_state,
        "lat": m.lat,
        "lng": m.lng,
        "deliveryRadiusMi": m.delivery_radius_mi,
        "delivery": m.delivery,
        "pickup": m.pickup,
        // Multi-location: always returns at least one location (the stored list,
        // or a single derived default migrated from the legacy fields) so the
        // admin console can render + edit it.
        "locations": merchant_locations(m).iter().map(|l| json!({
            "id": l.id,
            "label": l.label,
            "address": l.address,
            "city": l.city,
            "state": l.state,
            "lat": l.lat,
            "lng": l.lng,
            "deliveryRadiusMi": l.delivery_radius_mi,
            "deliveryZones": l.delivery_zones,
            "delivery": l.delivery,
            "pickup": l.pickup,
            "hours": l.hours,
        })).collect::<Vec<_>>(),
        "storeUrl": format!("/business/store/{}", m.slug),
        "products": m.products.iter().map(|p| json!({
            "id": p.id, "name": p.name, "description": p.description,
            "image": p.image, "usd": p.usd,
        })).collect::<Vec<_>>(),
    })
}

/// Server-resolved price quote for a store (public, no secrets). Every crypto
/// amount here is computed from the merchant's stored USD price and the live
/// server-side rates — never from any client input.
fn store_quote(m: &Merchant) -> Value {
    // Resolve each accepted asset's live USD rate once.
    let assets: Vec<(&'static AssetDef, Option<f64>, String)> = m
        .accept
        .iter()
        .filter_map(|sym| asset_def(sym))
        .map(|d| {
            let addr = m.addresses.get(d.sym).cloned().unwrap_or_default();
            (d, asset_usd(d), addr)
        })
        .collect();

    let assets_json: Vec<Value> = assets
        .iter()
        .map(|(d, rate, addr)| {
            json!({
                "symbol": d.sym,
                "name": d.name,
                "shielded": d.shielded,
                "address": addr,
                "usdPerUnit": rate,
            })
        })
        .collect();

    let items: Vec<Value> = m
        .products
        .iter()
        .map(|p| {
            let mut amounts = serde_json::Map::new();
            let mut base_units = serde_json::Map::new();
            for (d, rate, _addr) in &assets {
                let amt = rate.and_then(|r| usd_to_coin_amount(p.usd, r));
                amounts.insert(
                    d.sym.to_string(),
                    match amt {
                        Some(a) => Value::String(fmt_amount(a, d.dp as usize)),
                        None => Value::Null,
                    },
                );
                // Base units only for coins whose smallest unit fits a u64 for
                // normal amounts (dp <= 9); larger-decimal coins pay by address.
                if d.dp <= 9 {
                    let bu = amt.and_then(|a| coin_base_units(a, d.dp));
                    base_units.insert(
                        d.sym.to_string(),
                        bu.map(|n| Value::from(n)).unwrap_or(Value::Null),
                    );
                }
            }
            json!({
                "id": p.id,
                "usd": p.usd,
                "amounts": Value::Object(amounts),
                "baseUnits": Value::Object(base_units),
            })
        })
        .collect();

    json!({
        "slug": m.slug,
        "cannabis": m.cannabis,
        "feeBps": PLATFORM_FEE_BPS,
        "assets": assets_json,
        "at": now_unix(),
        "items": items,
    })
}

// ---- HTTP handlers ----------------------------------------------------------

fn bjson(code: &'static str, v: Value) -> (&'static str, &'static str, Vec<u8>) {
    (code, "application/json", v.to_string().into_bytes())
}
fn berr(code: &'static str, msg: &str) -> (&'static str, &'static str, Vec<u8>) {
    bjson(code, json!({ "error": msg }))
}

/// Parse the `accept` (array of symbols) + `addresses` (object sym->addr) inputs
/// from a signup/save body into a normalized accept-list and a sanitized
/// address map limited to the accepted symbols.
fn parse_accept(body: &Value) -> (Vec<String>, HashMap<String, String>) {
    let raw: Vec<String> = body
        .get("accept")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect())
        .unwrap_or_default();
    let accept = normalize_accept(&raw);
    let mut addresses = HashMap::new();
    if let Some(obj) = body.get("addresses").and_then(|v| v.as_object()) {
        for sym in &accept {
            if let Some(a) = obj.get(sym).and_then(|v| v.as_str()) {
                let a = addr_field(a);
                if !a.is_empty() {
                    addresses.insert(sym.clone(), a);
                }
            }
        }
    }
    (accept, addresses)
}

fn api_business_signup(body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let gv = |k: &str| body.get(k).and_then(|v| v.as_str()).unwrap_or("");
    let name = field1(gv("name"), 80);
    let email = field1(gv("email"), 120);
    let description = fieldm(gv("description"), MAX_MDESC);
    let cannabis = body.get("cannabis").and_then(|v| v.as_bool()).unwrap_or(false);
    let medical = body.get("medical").and_then(|v| v.as_bool()).unwrap_or(false);
    let state = field1(gv("state"), 2).to_ascii_uppercase();
    let accept_terms = body.get("acceptTerms").and_then(|v| v.as_bool()).unwrap_or(false);
    let (accept, addresses) = parse_accept(body);
    // Pricing plan chosen at signup. State-enforced: a merchant in a
    // percentage-outlawed state is forced to the flat $100/month plan.
    let plan = resolve_plan(gv("plan"), if cannabis { &state } else { "" });

    if let Err(e) = validate_merchant_input(&name, &accept, &addresses, cannabis, &state, accept_terms) {
        return berr("400 Bad Request", &e);
    }

    let _guard = merchants_lock().lock().unwrap();
    let mut map = merchants_load();
    let base = {
        let s = slugify(&name);
        if s.is_empty() { "store".to_string() } else { s }
    };
    let mut slug = base.clone();
    let mut n = 2;
    while map.values().any(|m| m.slug == slug) {
        slug = format!("{base}-{n}");
        n += 1;
    }
    let id: String = random_token().chars().take(16).collect();
    let token = random_token();
    let m = Merchant {
        id: id.clone(),
        slug: slug.clone(),
        token: token.clone(),
        name,
        description,
        contact_email: email,
        accept,
        addresses,
        cannabis,
        // Medical is only meaningful for a cannabis dispensary; never set it on a
        // non-cannabis store even if the flag is passed.
        medical: cannabis && medical,
        plan,
        state: if cannabis { state } else { String::new() },
        terms_version: if cannabis { CANNABIS_TERMS_VERSION.into() } else { STANDARD_TERMS_VERSION.into() },
        terms_accepted_at: now_unix(),
        created: now_unix(),
        products: Vec::new(),
        // New stores start unpublished (private) with empty directory fields;
        // the merchant fills these in and runs the embed scan to go live.
        category: if cannabis { "cannabis".to_string() } else { "general".to_string() },
        website: String::new(),
        embed_verified: false,
        // A business goes live immediately by confirming it holds the required
        // licenses — the box on the signup form (self-attestation).
        license_confirmed: body.get("licenseConfirmed").and_then(|v| v.as_bool()).unwrap_or(false),
        embed_checked_at: 0,
        city: String::new(),
        store_state: String::new(),
        lat: None,
        lng: None,
        delivery_radius_mi: 0.0,
        delivery: false,
        pickup: false,
        locations: Vec::new(),
    };
    map.insert(id.clone(), m);
    if !merchants_save(&map) {
        return berr("503 Service Unavailable", "could not persist merchant");
    }
    bjson(
        "200 OK",
        json!({
            "ok": true,
            "merchantId": id,
            "adminToken": token,
            "slug": slug,
            "storeUrl": format!("/business/store/{slug}"),
            "adminUrl": "/business/admin",
        }),
    )
}

/// Authed load of a merchant's own data for the admin console.
fn api_business_admin_load(body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let id = body.get("merchantId").and_then(|v| v.as_str()).unwrap_or("");
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("");
    let map = merchants_load();
    // Uniform error for both unknown id and bad token — never reveal which.
    let authed = map
        .get(id)
        .filter(|m| !token.is_empty() && ct_eq(&m.token, token));
    match authed {
        Some(m) => bjson("200 OK", json!({ "ok": true, "merchant": merchant_admin_json(m) })),
        None => berr("401 Unauthorized", "invalid merchant id or admin token"),
    }
}

/// Parse + sanitize a merchant-supplied `locations` array. Each row is
/// sanitized (control bytes / angle brackets stripped), coordinates validated,
/// radius clamped. A cannabis merchant's location state is FORCED to its fixed
/// compliance state (a cannabis chain is licensed only in its one recorded
/// state). Fully-empty rows are dropped; ids are assigned/deduped; the list is
/// capped at `MAX_LOCATIONS`.
fn parse_locations(body: &Value, cannabis: bool, compliance_state: &str) -> Vec<Location> {
    let mut out: Vec<Location> = Vec::new();
    let arr = match body.get("locations").and_then(|v| v.as_array()) {
        Some(a) => a,
        None => return out,
    };
    for lv in arr {
        if out.len() >= MAX_LOCATIONS {
            break;
        }
        let gs = |k: &str| lv.get(k).and_then(|v| v.as_str()).unwrap_or("");
        let label = field1(gs("label"), 60);
        let address = field1(gs("address"), 200);
        let city = field1(gs("city"), 80);
        let state = if cannabis {
            compliance_state.to_ascii_uppercase()
        } else {
            field1(gs("state"), 2).to_ascii_uppercase()
        };
        let (lat, lng) = {
            let la = lv.get("lat").and_then(|v| v.as_f64());
            let lo = lv.get("lng").and_then(|v| v.as_f64());
            match (la, lo) {
                (Some(a), Some(o)) if valid_latlng(a, o) => (Some(a), Some(o)),
                _ => (None, None),
            }
        };
        // Delivery is a per-location merchant choice for every store, cannabis
        // included: a licensed MN cannabis retailer may offer delivery, so honor
        // whatever the merchant set (those that can't simply leave it off).
        let delivery = lv.get("delivery").and_then(|v| v.as_bool()).unwrap_or(false);
        let pickup = lv.get("pickup").and_then(|v| v.as_bool()).unwrap_or(false);
        let delivery_radius_mi = lv
            .get("deliveryRadiusMi")
            .and_then(|v| v.as_f64())
            .filter(|x| x.is_finite() && *x >= 0.0 && *x <= 12_000.0)
            .unwrap_or(0.0);
        // Smarter coverage: explicit delivery zones (towns/districts/ZIPs).
        let delivery_zones = parse_delivery_zones(lv.get("deliveryZones"));
        let hours = field1(gs("hours"), 120);
        // Drop a fully-empty row (nothing to list).
        if label.is_empty()
            && address.is_empty()
            && city.is_empty()
            && lat.is_none()
            && delivery_radius_mi == 0.0
            && delivery_zones.is_empty()
            && !delivery
            && !pickup
            && hours.is_empty()
        {
            continue;
        }
        // Stable, merchant-unique id: keep a provided alnum id, else generate.
        let mut id: String = gs("id").chars().filter(|c| c.is_ascii_alphanumeric()).take(24).collect();
        if id.is_empty() || out.iter().any(|l| l.id == id) {
            loop {
                let cand: String = random_token().chars().take(10).collect();
                if !out.iter().any(|l| l.id == cand) {
                    id = cand;
                    break;
                }
            }
        }
        out.push(Location {
            id,
            label,
            address,
            city,
            state,
            lat,
            lng,
            delivery_radius_mi,
            delivery_zones,
            delivery,
            pickup,
            hours,
        });
    }
    out
}

/// Authed save of a merchant's profile + products. All content is server-side
/// sanitized; USD prices are validated; the admin token gates the write. The
/// compliance posture (cannabis / state / recorded terms) is immutable here and
/// the shielded-only accept-list is re-enforced for a cannabis merchant.
fn api_business_admin_save(body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let id = body.get("merchantId").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();

    let _guard = merchants_lock().lock().unwrap();
    let mut map = merchants_load();
    let (cannabis, state) = match map.get(&id) {
        Some(m) if !token.is_empty() && ct_eq(&m.token, &token) => (m.cannabis, m.state.clone()),
        _ => return berr("401 Unauthorized", "invalid merchant id or admin token"),
    };

    let gv = |k: &str| body.get(k).and_then(|v| v.as_str()).unwrap_or("");
    let name = field1(gv("name"), 80);
    let description = fieldm(gv("description"), MAX_MDESC);
    let contact_email = field1(gv("email"), 120);
    let (accept, addresses) = parse_accept(body);

    // ---- directory / go-live fields (additive) ----
    // Website is validated with the same http(s) guard used for product images.
    let website = {
        let w = gv("website").trim();
        if w.is_empty() {
            String::new()
        } else {
            match safe_http_url(w) {
                Some(u) => u,
                None => return berr("400 Bad Request", "website must be a valid http(s) URL"),
            }
        }
    };
    // Category is normalized; a non-cannabis store can never become "cannabis".
    let category = normalize_category(gv("category"), cannabis);
    let city = field1(gv("city"), 80);
    let store_state = field1(gv("storeState"), 2).to_ascii_uppercase();
    let (lat, lng) = {
        let la = body.get("lat").and_then(|v| v.as_f64());
        let lo = body.get("lng").and_then(|v| v.as_f64());
        match (la, lo) {
            (Some(a), Some(o)) if valid_latlng(a, o) => (Some(a), Some(o)),
            _ => (None, None),
        }
    };
    // Delivery is a per-store merchant choice for every store, cannabis included
    // (licensed MN retailers may deliver) — honor the submitted value.
    let delivery = body.get("delivery").and_then(|v| v.as_bool()).unwrap_or(false);
    let pickup = body.get("pickup").and_then(|v| v.as_bool()).unwrap_or(false);
    // Merchant-declared medical flag (cannabis stores only). Absent key leaves it
    // unchanged; present key (true/false) sets it.
    let medical_update = body.get("medical").and_then(|v| v.as_bool());
    // Pricing plan change ("rev"=10% | "sub"=$100/month). A business may switch at
    // any time; absent key leaves it unchanged. State-gated below (a
    // percentage-outlawed state is forced to "sub").
    let plan_update = body.get("plan").and_then(|v| v.as_str()).map(|s| s.to_string());
    // Go-live self-attestation ("I hold the required licenses"). Checking it
    // publishes the store immediately; unchecking takes it back to draft.
    let license_update = body.get("licenseConfirmed").and_then(|v| v.as_bool());
    let delivery_radius_mi = body
        .get("deliveryRadiusMi")
        .and_then(|v| v.as_f64())
        .filter(|x| x.is_finite() && *x >= 0.0 && *x <= 12_000.0)
        .unwrap_or(0.0);

    // Re-validate with the merchant's FIXED compliance posture; terms stay
    // accepted (the merchant already agreed at signup), so pass accept_terms.
    if let Err(e) = validate_merchant_input(&name, &accept, &addresses, cannabis, &state, true) {
        return berr("400 Bad Request", &e);
    }

    // Products — parse, sanitize, validate. A bad price surfaces as an error
    // naming the item rather than being silently coerced.
    let mut products: Vec<Product> = Vec::new();
    if let Some(arr) = body.get("products").and_then(|v| v.as_array()) {
        for (i, pv) in arr.iter().enumerate() {
            if products.len() >= MAX_PRODUCTS {
                break;
            }
            let pname = field1(pv.get("name").and_then(|v| v.as_str()).unwrap_or(""), 80);
            if pname.is_empty() {
                continue; // skip empty rows
            }
            let usd = pv.get("usd").and_then(|v| v.as_f64()).unwrap_or(f64::NAN);
            if !valid_usd(usd) {
                return berr(
                    "400 Bad Request",
                    &format!("product #{} ({}) has an invalid USD price", i + 1, pname),
                );
            }
            let pdesc = fieldm(pv.get("description").and_then(|v| v.as_str()).unwrap_or(""), MAX_PDESC);
            let image = pv
                .get("image")
                .and_then(|v| v.as_str())
                .and_then(safe_http_url)
                .unwrap_or_default();
            let pid = pv
                .get("id")
                .and_then(|v| v.as_str())
                .map(|s| s.chars().filter(|c| c.is_ascii_alphanumeric()).take(24).collect::<String>())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| random_token().chars().take(10).collect());
            products.push(Product { id: pid, name: pname, description: pdesc, image, usd });
        }
    }

    // Multi-location (additive). A new client sends a `locations` array; an old
    // client omits the key entirely (then we keep the legacy single-location
    // behaviour and leave any stored `locations` untouched).
    let has_locations = body.get("locations").is_some();
    let parsed_locations = if has_locations {
        parse_locations(body, cannabis, &state)
    } else {
        Vec::new()
    };

    if let Some(m) = map.get_mut(&id) {
        // Changing the declared website invalidates any prior embed verification:
        // a store must re-verify on its new domain before it can appear live.
        if m.website != website {
            m.embed_verified = false;
            m.embed_checked_at = 0;
        }
        m.name = name;
        m.description = description;
        m.contact_email = contact_email;
        m.accept = accept;
        m.addresses = addresses;
        m.products = products;
        m.website = website;
        m.category = category;
        // Medical is a cannabis-only attribute; never settable on a non-cannabis
        // store. A missing key leaves the stored value as-is.
        if let Some(med) = medical_update {
            m.medical = cannabis && med;
        }
        // Plan switch (10% ↔ $100/month), anytime. A percentage-outlawed state is
        // forced to "sub" regardless of what was submitted (server-enforced).
        if let Some(pl) = &plan_update {
            m.plan = resolve_plan(pl, &m.state);
        }
        if let Some(lc) = license_update {
            m.license_confirmed = lc;
        }
        if has_locations {
            m.locations = parsed_locations;
            // Keep the legacy single-location fields coherent with the list so
            // legacy consumers (store page, `store_covers`, merchant-level order
            // gate) keep working: location[0] for coords/city/state, and the OR
            // of delivery/pickup across all locations.
            if let Some(first) = m.locations.first().cloned() {
                m.city = first.city;
                m.store_state = if cannabis { String::new() } else { first.state };
                m.lat = first.lat;
                m.lng = first.lng;
                m.delivery_radius_mi = first.delivery_radius_mi;
                m.delivery = m.locations.iter().any(|l| l.delivery);
                m.pickup = m.locations.iter().any(|l| l.pickup);
            } else {
                m.city = String::new();
                m.store_state = String::new();
                m.lat = None;
                m.lng = None;
                m.delivery_radius_mi = 0.0;
                m.delivery = false;
                m.pickup = false;
            }
        } else {
            m.city = city;
            m.store_state = store_state;
            m.lat = lat;
            m.lng = lng;
            m.delivery_radius_mi = delivery_radius_mi;
            m.delivery = delivery;
            m.pickup = pickup;
        }
    }
    if !merchants_save(&map) {
        return berr("503 Service Unavailable", "could not persist changes");
    }
    let m = map.get(&id).unwrap();
    bjson("200 OK", json!({ "ok": true, "merchant": merchant_admin_json(m) }))
}

/// Public, server-resolved price quote for a store (JSON). No auth, no secrets.
fn api_business_quote(slug: &str) -> (&'static str, &'static str, Vec<u8>) {
    let map = merchants_load();
    match map.values().find(|m| m.slug == slug) {
        Some(m) => bjson("200 OK", store_quote(m)),
        None => berr("404 Not Found", "no such store"),
    }
}

// ---- embed-verification scanner (SSRF-guarded) ------------------------------
//
// Going live requires proving the merchant controls the site they declared: an
// admin triggers a scan, the server GETs the declared URL and checks the HTML
// carries this merchant's `data-blockle-verify="<verifyId>"`. The fetch is
// SSRF-hardened — it rejects non-http(s), resolves the host, and refuses any
// address that is loopback / private / link-local / metadata / non-public — and
// is capped in size and time. Setup is unrestricted; only this scan flips the
// `published` bit that puts a store in the directory.

/// True when an IP is a routable public unicast address. Everything
/// loopback / private / link-local / metadata / multicast / reserved is denied
/// (fail-closed). IPv4-mapped IPv6 is validated as its embedded v4.
fn ip_is_public(ip: &std::net::IpAddr) -> bool {
    use std::net::IpAddr;
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            if v4.is_loopback()      // 127.0.0.0/8
                || v4.is_private()   // 10/8, 172.16/12, 192.168/16
                || v4.is_link_local() // 169.254/16 (incl. 169.254.169.254 metadata)
                || v4.is_unspecified() // 0.0.0.0
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_multicast()
            {
                return false;
            }
            if o[0] == 0 || o[0] >= 240 {
                return false; // 0.0.0.0/8 and 240.0.0.0/4 reserved
            }
            if o[0] == 100 && (64..=127).contains(&o[1]) {
                return false; // 100.64.0.0/10 CGNAT (cloud metadata proxies live here)
            }
            true
        }
        IpAddr::V6(v6) => {
            if v6.is_loopback() || v6.is_unspecified() || v6.is_multicast() {
                return false; // ::1, ::, ff00::/8
            }
            if let Some(v4) = v6.to_ipv4_mapped() {
                return ip_is_public(&IpAddr::V4(v4));
            }
            let s = v6.segments();
            if (s[0] & 0xffc0) == 0xfe80 {
                return false; // fe80::/10 link-local
            }
            if (s[0] & 0xfe00) == 0xfc00 {
                return false; // fc00::/7 unique local
            }
            true
        }
    }
}

/// SSRF host guard: literal denials (localhost / metadata names) plus a real DNS
/// resolution where EVERY resolved address must be public. Returns the first
/// validated socket address to connect to (so we connect to exactly what we
/// validated — no re-resolution/rebind window).
fn ssrf_resolve(host: &str, port: u16) -> Result<std::net::SocketAddr, String> {
    use std::net::ToSocketAddrs;
    let h = host.trim().trim_start_matches('[').trim_end_matches(']').to_ascii_lowercase();
    if h.is_empty() || h.len() > 255 {
        return Err("empty or oversized host".into());
    }
    const BLOCKED: &[&str] = &["localhost", "metadata", "metadata.google.internal"];
    if BLOCKED.contains(&h.as_str()) {
        return Err("refusing to fetch a loopback/metadata host".into());
    }
    let addrs: Vec<std::net::SocketAddr> = (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("cannot resolve host: {e}"))?
        .collect();
    if addrs.is_empty() {
        return Err("host did not resolve".into());
    }
    // Fail-closed: if ANY resolved address is non-public, refuse the whole host.
    for sa in &addrs {
        if !ip_is_public(&sa.ip()) {
            return Err("host resolves to a non-public (loopback/private/metadata) address".into());
        }
    }
    Ok(addrs[0])
}

/// Validated fetch target, resolved and SSRF-checked BEFORE any network I/O.
/// Separated out so the scheme / credential / host / resolved-IP gate is unit
/// testable without a live fetch.
#[derive(Debug)]
struct FetchTarget {
    scheme: &'static str, // "http" or "https"
    host: String,         // hostname (used for SNI / Host + the --resolve key)
    port: u16,
    ip: String,           // the single validated PUBLIC ip we will pin curl to
}

/// Parse + SSRF-validate a verification URL. http(s) only; rejects embedded
/// credentials; resolves the host and requires EVERY resolved address to be
/// public (loopback / private / link-local / CGNAT / metadata / v4-mapped all
/// refused, fail-closed). Returns the exact IP to pin the fetch to — so the
/// fetcher connects to what we validated and cannot be DNS-rebound. Does NOT
/// touch the network beyond DNS resolution.
fn embed_fetch_target(url: &str) -> Result<FetchTarget, String> {
    let u = url.trim();
    let lower = u.to_ascii_lowercase();
    let (scheme, default_port): (&'static str, u16) = if lower.starts_with("https://") {
        ("https", 443)
    } else if lower.starts_with("http://") {
        ("http", 80)
    } else {
        return Err("website must be an http(s) URL".into());
    };
    let rest = &u[scheme.len() + 3..]; // strip "://"
    let hostport = match rest.find('/') {
        Some(i) => &rest[..i],
        None => rest,
    };
    if hostport.contains('@') {
        return Err("credentials in the URL are not allowed".into());
    }
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse::<u16>().map_err(|_| "invalid port".to_string())?),
        None => (hostport.to_string(), default_port),
    };
    if host.is_empty() {
        return Err("empty host".into());
    }
    // SSRF gate (resolves + validates every address; returns a validated addr).
    let addr = ssrf_resolve(&host, port)?;
    Ok(FetchTarget { scheme, host, port, ip: addr.ip().to_string() })
}

/// Absolute curl path when present (robust against a restricted service PATH),
/// else bare "curl" from PATH.
fn curl_bin() -> &'static str {
    const CANDIDATES: &[&str] = &["/usr/bin/curl", "/bin/curl", "/usr/local/bin/curl"];
    for c in CANDIDATES {
        if std::path::Path::new(c).exists() {
            return c;
        }
    }
    "curl"
}

/// Fetch a merchant site for embed verification. http(s), SSRF-guarded (parse +
/// resolve + public-IP check happen BEFORE any fetch), size-capped and
/// time-bounded, NO redirect following. Returns the response body (lossy UTF-8)
/// truncated to `max` bytes.
///
/// HTTPS works without adding a TLS dependency to this binary: we shell out to
/// the system `curl` via an ARGV array (never a shell string), pinned with
/// `--resolve host:port:<validated-ip>` so curl connects to exactly the IP we
/// validated and cannot re-resolve (defeats DNS rebinding). `--proto` restricts
/// the protocol, there is no `-L` (a redirect could leave the validated IP),
/// and `--max-filesize` / `--max-time` keep the 512 KiB / 8 s caps. Any non-zero
/// curl exit / timeout / size-exceed is a hard failure (fail-closed), never a
/// silent pass. If curl is somehow absent the fetch fails gracefully.
fn embed_fetch(url: &str, max: usize, timeout: Duration) -> Result<String, String> {
    let t = embed_fetch_target(url)?;
    let timeout_secs = timeout.as_secs().max(1);
    let proto = if t.scheme == "https" { "=https" } else { "=http" };
    // curl --resolve needs IPv6 literals wrapped in square brackets.
    let ip_for_resolve = if t.ip.contains(':') { format!("[{}]", t.ip) } else { t.ip.clone() };
    let resolve = format!("{}:{}:{}", t.host, t.port, ip_for_resolve);
    let out = std::process::Command::new(curl_bin())
        .arg("-sS")
        .arg("--no-buffer")
        .arg("-A")
        .arg("BlockleEmbedVerify/1.0")
        .arg("--proto")
        .arg(proto)           // restrict to the exact scheme (no gopher/file/etc.)
        .arg("--resolve")
        .arg(&resolve)        // pin to the validated public IP; curl will not re-resolve
        .arg("--max-filesize")
        .arg(max.to_string()) // 512 KiB cap (curl exits 63 if exceeded)
        .arg("--max-time")
        .arg(timeout_secs.to_string())
        // NOTE: deliberately NO -L / --location — redirects are not followed.
        .arg("--url")
        .arg(url.trim())      // passed with --url so it can never be read as a flag
        .output();
    let out = match out {
        Ok(o) => o,
        Err(e) => return Err(format!("could not run the verification fetcher (curl): {e}")),
    };
    if !out.status.success() {
        let code = out
            .status
            .code()
            .map(|c| c.to_string())
            .unwrap_or_else(|| "signalled".into());
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stderr = stderr.trim();
        let hint = if stderr.is_empty() {
            String::new()
        } else {
            format!(" — {}", stderr.chars().take(160).collect::<String>())
        };
        return Err(format!("could not fetch the site (curl exit {code}){hint}"));
    }
    let mut body = out.stdout;
    if body.len() > max {
        body.truncate(max);
    }
    Ok(String::from_utf8_lossy(&body).into_owned())
}

/// POST /api/business/admin/verify-embed — token-gated. Body:
/// `{ merchantId, token, url? }`. GETs the merchant's declared site (or `url`)
/// and sets `embed_verified` true iff it carries this merchant's
/// `data-blockle-verify` id. Persists the result + a last-checked timestamp.
fn api_business_verify_embed(body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let id = body.get("merchantId").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let url_in = body.get("url").and_then(|v| v.as_str()).unwrap_or("");

    let _guard = merchants_lock().lock().unwrap();
    let mut map = merchants_load();
    // Constant-time auth; capture the verify id + stored site while borrowed.
    let (verify_id, stored_site) = match map.get(&id) {
        Some(m) if !token.is_empty() && ct_eq(&m.token, &token) => {
            (merchant_verify_id(&m.token), m.website.clone())
        }
        _ => return berr("401 Unauthorized", "invalid merchant id or admin token"),
    };

    // Which site to scan: an explicit `url` (sanitized) overrides, else stored.
    let site = if !url_in.trim().is_empty() {
        match safe_http_url(url_in) {
            Some(u) => u,
            None => return berr("400 Bad Request", "website must be a valid http(s) URL"),
        }
    } else if !stored_site.trim().is_empty() {
        stored_site
    } else {
        return berr("400 Bad Request", "add your website URL first, then verify");
    };

    let marker_dq = format!("data-blockle-verify=\"{verify_id}\"");
    let marker_sq = format!("data-blockle-verify='{verify_id}'");
    let now = now_unix();
    let (ok, message) = match embed_fetch(&site, 512 * 1024, Duration::from_secs(8)) {
        Ok(text) => {
            if text.contains(&marker_dq) || text.contains(&marker_sq) {
                (true, "Verified — your store is now live in the Blockle marketplace directory.".to_string())
            } else {
                (
                    false,
                    "Could not find the Blockle verification badge on that page. Paste one of the \
                     ready-made embeds (each carries your data-blockle-verify id) onto your site, \
                     then verify again."
                        .to_string(),
                )
            }
        }
        Err(e) => (false, e),
    };

    if let Some(m) = map.get_mut(&id) {
        m.website = site;
        m.embed_checked_at = now;
        m.embed_verified = ok;
    }
    if !merchants_save(&map) {
        return berr("503 Service Unavailable", "could not persist verification");
    }
    let m = map.get(&id).unwrap();
    bjson(
        "200 OK",
        json!({
            "ok": ok,
            "verified": ok,
            "published": is_published(m),
            "checkedAt": now,
            "message": message,
            "merchant": merchant_admin_json(m),
        }),
    )
}

// ---- public marketplace directory API (no auth, read-only) ------------------

/// GET /api/market/categories — supported categories (always the full set) with
/// a live count of PUBLISHED stores in each.
fn api_market_categories() -> (&'static str, &'static str, Vec<u8>) {
    let map = merchants_load();
    let mut counts: HashMap<String, u64> = HashMap::new();
    for m in map.values() {
        if m.embed_verified {
            *counts.entry(merchant_category(m)).or_insert(0) += 1;
        }
    }
    let cats: Vec<Value> = store_categories()
        .iter()
        .map(|(k, label)| {
            json!({ "key": k, "label": label, "count": counts.get(*k).copied().unwrap_or(0) })
        })
        .collect();
    bjson("200 OK", json!({ "categories": cats }))
}

/// GET /api/market/stores?category=&state=&crypto=&lat=&lng= — published stores
/// matching the (server-enforced, fail-closed) filters. No secrets in the view.
fn api_market_stores(query: &str) -> (&'static str, &'static str, Vec<u8>) {
    let category = query_get(query, "category").map(url_decode).unwrap_or_default();
    let state = query_get(query, "state").map(url_decode).unwrap_or_default();
    let crypto = query_get(query, "crypto").map(url_decode).unwrap_or_default();
    let lat = query_get(query, "lat").and_then(|s| url_decode(s).parse::<f64>().ok());
    let lng = query_get(query, "lng").and_then(|s| url_decode(s).parse::<f64>().ok());
    let coord = match (lat, lng) {
        (Some(a), Some(o)) if valid_latlng(a, o) => Some((a, o)),
        _ => None,
    };
    // Smarter coverage: the customer's town/ZIP matches a store's delivery zones.
    let city = query_get(query, "city").map(url_decode).unwrap_or_default();
    let zip = query_get(query, "zip").map(url_decode).unwrap_or_default();

    let map = merchants_load();
    // ONE row per published LOCATION. A merchant passes the merchant-level gate
    // (published + category + crypto + cannabis base posture); each of its
    // locations then passes the per-location gate (cannabis legal-state +
    // coverage) independently.
    let mut stores: Vec<Value> = Vec::new();
    for m in map.values() {
        if !store_matches_merchant(m, &category, &crypto) {
            continue;
        }
        let locs = merchant_locations(m);
        let multi = locs.len() > 1;
        for loc in &locs {
            if location_matches_zoned(m, loc, &state, coord, &city, &zip) {
                stores.push(market_store_json_loc(m, loc, multi));
            }
        }
    }
    // Deterministic order (by slug, then locationId) so the listing is stable.
    stores.sort_by(|a, b| {
        let sa = a["slug"].as_str().unwrap_or("");
        let sb = b["slug"].as_str().unwrap_or("");
        sa.cmp(sb).then_with(|| {
            a["locationId"].as_str().unwrap_or("").cmp(b["locationId"].as_str().unwrap_or(""))
        })
    });
    bjson("200 OK", json!({ "stores": stores }))
}

// ================================================================================================
// Order flow + live delivery tracking (additive)
// ================================================================================================
//
// A customer in the in-wallet marketplace places an order against a PUBLISHED
// store; the server resolves the crypto amount from the merchant's stored USD
// prices at placement (never from client input, same invariant as the store
// quote) and records the order + a pay instruction. Payment capture / settlement
// is OUT OF SCOPE (coming-soon) — this surface records the order and the pay
// instruction (merchant receive address + asset + amount) and MOVES NO FUNDS.
//
// Delivery tracking is POLL-BASED (no websocket service): the assigned driver
// POSTs {lat,lng} every few seconds while the order is out for delivery, gated by
// a per-order driver token; the customer's tracker GETs the order and reads the
// latest driver location. The 30-mile store coverage gate (see `store_covers`)
// already bounds which stores a customer can see, so deliveries are local.
//
// SECURITY INVARIANTS (mirror the merchant portal; do not regress):
//   * Amounts are SERVER-RESOLVED from stored USD prices at placement. A
//     client-supplied price/amount is ignored entirely (see `resolve_order_items`
//     + `asset_usd`). This is the same class of bug as the 49,918-BLOCK dust mint.
//   * Merchant status changes are gated by the per-merchant admin token
//     (constant-time `ct_eq`); driver-location posts are gated by a per-ORDER
//     driver token (constant-time) so only the assigned driver can post.
//   * Secrets never serialize into a response: neither the per-order driver token
//     nor the customer token nor the internal merchant id appear in any customer
//     view. The merchant queue view carries the driver token (the merchant hands
//     it to their driver) but never the customer token.
//   * The customer dropoff address is PRIVATE: the unauthed tracker view omits it;
//     it is returned only to the order's own parties (a valid customer token, or
//     the merchant via the token-gated queue).
//   * Status transitions are legal only along the server-enforced state machine
//     (`order_transition_allowed`), fulfilment-aware (delivery vs pickup).
//   * A cannabis order can be PLACED only against a published store in a licensed
//     legal state, paying a shielded coin (`order_place_check`).
//   * All merchant/customer strings are sanitized on input (field1 strips control
//     bytes + angle brackets); the directory/store already escapes on HTML render.

const ORDERS_PATH: &str = "/var/lib/blockle-biz/orders.json";
/// Hard cap on a single line item's quantity (anti-overflow / abuse).
const MAX_ORDER_QTY: u64 = 10_000;
/// Global cap on persisted orders so a flood (even against a known slug) cannot
/// grow orders.json without bound. At the cap, placement fails closed (503).
const MAX_ORDERS: usize = 50_000;
/// Per-source-IP order-placement rate limit (sliding window).
const ORDER_RATE_WINDOW_SECS: u64 = 60;
const ORDER_RATE_MAX: u64 = 15;

/// Per-source-IP-hash sliding-window counters for order placement. Keyed by the
/// same non-reversible salted hash used for telemetry, so no raw IP is held.
static ORDER_RATE: OnceLock<Mutex<HashMap<String, (u64, u64)>>> = OnceLock::new();

/// Sliding-window per-IP-hash rate limit for order placement. True when within
/// budget. Mirrors `telemetry_rate_ok`.
fn order_rate_ok(ip_hash: &str) -> bool {
    let now = now_unix();
    let map = ORDER_RATE.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = map.lock().unwrap();
    if guard.len() > 10_000 {
        guard.retain(|_, (start, _)| now.saturating_sub(*start) < ORDER_RATE_WINDOW_SECS);
    }
    let entry = guard.entry(ip_hash.to_string()).or_insert((now, 0));
    if now.saturating_sub(entry.0) >= ORDER_RATE_WINDOW_SECS {
        *entry = (now, 0);
    }
    if entry.1 >= ORDER_RATE_MAX {
        return false;
    }
    entry.1 += 1;
    true
}

/// One line of an order. `usd_each` is the merchant's STORED price at placement
/// (server-resolved); any client-sent price is discarded.
#[derive(Clone, Serialize, Deserialize)]
struct OrderItem {
    #[serde(default)]
    product_ref: String,
    #[serde(default)]
    name: String,
    qty: u32,
    usd_each: f64,
}

/// A customer dropoff for a delivery order. PRIVATE — only ever surfaced to the
/// order's own parties (customer token / merchant token), never on the public
/// tracker view.
#[derive(Clone, Serialize, Deserialize, Default)]
struct Customer {
    #[serde(default)]
    label: String,
    #[serde(default)]
    address: String,
    #[serde(default)]
    lat: Option<f64>,
    #[serde(default)]
    lng: Option<f64>,
}

/// The latest driver position reported for an out-for-delivery order.
#[derive(Clone, Serialize, Deserialize)]
struct DriverLoc {
    lat: f64,
    lng: f64,
    updated_at: u64,
}

/// An order placed against a store. Lives beside the merchant store under
/// /var/lib/blockle-biz; NOT web-served. The `driver_token` and `customer_token`
/// are secrets, persisted here only and never serialized into any response.
#[derive(Clone, Serialize, Deserialize)]
struct Order {
    id: String,
    merchant_slug: String,
    /// Internal merchant id (used for merchant-auth scoping); never public.
    #[serde(default)]
    merchant_id: String,
    /// Which store LOCATION this order is for (so a merchant can tell its
    /// branches apart in the queue). `location_label` is a display copy.
    #[serde(default)]
    location_id: String,
    #[serde(default)]
    location_label: String,
    items: Vec<OrderItem>,
    subtotal_usd: f64,
    /// Symbol the customer pays (from `wallet_assets()`).
    asset: String,
    /// Server-resolved human amount of `asset` at placement time.
    amount_asset: String,
    #[serde(default)]
    amount_base_units: Option<u64>,
    /// Merchant receiving address for `asset` (public; printed in the pay instr).
    #[serde(default)]
    pay_address: String,
    /// "delivery" | "pickup".
    fulfilment: String,
    /// Dropoff for delivery orders (private); None for pickup.
    #[serde(default)]
    customer: Option<Customer>,
    status: String,
    created_at: u64,
    updated_at: u64,
    /// Latest driver location (set while out for delivery).
    #[serde(default)]
    driver: Option<DriverLoc>,
    /// Per-order secret gating driver-location posts. Never serialized to a
    /// customer; handed to the merchant (who gives it to the driver).
    #[serde(default)]
    driver_token: String,
    /// Per-order secret proving the customer is a party to the order (unlocks the
    /// private tracker fields). Never serialized into any response.
    #[serde(default)]
    customer_token: String,
}

fn orders_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

fn orders_load() -> HashMap<String, Order> {
    fs::read_to_string(ORDERS_PATH)
        .ok()
        .and_then(|s| serde_json::from_str::<HashMap<String, Order>>(&s).ok())
        .unwrap_or_default()
}

fn orders_save(map: &HashMap<String, Order>) -> bool {
    if let Some(dir) = std::path::Path::new(ORDERS_PATH).parent() {
        let _ = fs::create_dir_all(dir);
    }
    match serde_json::to_string_pretty(map) {
        Ok(raw) => fs::write(ORDERS_PATH, raw).is_ok(),
        Err(_) => false,
    }
}

// ---- pure, unit-tested order helpers ----------------------------------------

/// The complete set of order statuses.
fn order_statuses() -> &'static [&'static str] {
    &[
        "placed",
        "accepted",
        "preparing",
        "out_for_delivery",
        "ready_for_pickup",
        "delivered",
        "picked_up",
        "cancelled",
        "refunded",
    ]
}

fn is_order_status(s: &str) -> bool {
    order_statuses().contains(&s)
}

/// Server-enforced status state machine. Fulfilment-aware: `out_for_delivery` is
/// reachable only for a delivery order, `ready_for_pickup` only for pickup.
/// `cancelled` and `refunded` are terminal. Fail-closed on anything unknown.
fn order_transition_allowed(from: &str, to: &str, fulfilment: &str) -> bool {
    let delivery = fulfilment == "delivery";
    let pickup = fulfilment == "pickup";
    match from {
        "placed" => to == "accepted" || to == "cancelled",
        "accepted" => to == "preparing" || to == "cancelled",
        "preparing" => {
            (delivery && to == "out_for_delivery")
                || (pickup && to == "ready_for_pickup")
                || to == "cancelled"
        }
        "out_for_delivery" => to == "delivered" || to == "cancelled",
        "ready_for_pickup" => to == "picked_up" || to == "cancelled",
        "delivered" => to == "refunded",
        "picked_up" => to == "refunded",
        // cancelled / refunded / anything else: terminal.
        _ => false,
    }
}

/// Can an order be PLACED against this store, paying `asset` via `fulfilment`?
/// SERVER-ENFORCED + FAIL-CLOSED. `asset` must already be a canonical symbol.
fn order_place_check(m: &Merchant, asset: &str, fulfilment: &str) -> Result<(), String> {
    // Published (embed-verified) gate — the single source of "live".
    if !is_published(m) {
        return Err("store is not published".into());
    }
    if fulfilment != "delivery" && fulfilment != "pickup" {
        return Err("fulfilment must be delivery or pickup".into());
    }
    if fulfilment == "delivery" && !m.delivery {
        return Err("this store does not offer delivery".into());
    }
    if fulfilment == "pickup" && !m.pickup {
        return Err("this store does not offer pickup".into());
    }
    // Asset must be an accepted coin WITH a receiving address.
    if !m.accept.iter().any(|s| s.eq_ignore_ascii_case(asset)) {
        return Err(format!("store does not accept {asset}"));
    }
    let has_addr = m
        .addresses
        .iter()
        .any(|(k, v)| k.eq_ignore_ascii_case(asset) && !v.trim().is_empty());
    if !has_addr {
        return Err(format!("store has no {asset} receiving address"));
    }
    // Cannabis gate: licensed posture (terms recorded + legal state) and a
    // shielded payment coin. Delivery vs pickup is a per-store/per-location
    // merchant choice (licensed MN retailers may deliver), enforced below.
    if m.cannabis {
        if m.terms_accepted_at == 0 || !legal_state(&m.state) {
            return Err("cannabis store is not in a licensed/legal posture".into());
        }
        if !is_shielded(asset) {
            return Err("a cannabis order must be paid with a shielded coin".into());
        }
    }
    Ok(())
}

/// Per-LOCATION order gate: the chosen location must offer the fulfilment, and
/// for a cannabis merchant the location's state must be a legal adult-use state
/// (per-location licensure gate). FAIL-CLOSED.
fn order_location_check(loc: &Location, fulfilment: &str, cannabis: bool) -> Result<(), String> {
    if fulfilment == "delivery" && !loc.delivery {
        return Err("this location does not offer delivery".into());
    }
    if fulfilment == "pickup" && !loc.pickup {
        return Err("this location does not offer pickup".into());
    }
    if cannabis && !legal_state(&loc.state) {
        return Err("this location is not in a legal cannabis state".into());
    }
    Ok(())
}

/// Resolve order line items against the merchant's STORED catalog. The USD price
/// of each line is the merchant's stored product price — any client-sent price is
/// ignored (SERVER-RESOLVED). Returns the resolved items + subtotal, or an error
/// naming the problem. Caps the number of lines and each quantity.
fn resolve_order_items(m: &Merchant, raw: &[Value]) -> Result<(Vec<OrderItem>, f64), String> {
    if raw.is_empty() {
        return Err("order has no items".into());
    }
    let mut items: Vec<OrderItem> = Vec::new();
    let mut subtotal = 0f64;
    for iv in raw.iter().take(MAX_PRODUCTS) {
        let pref: String = iv
            .get("productRef")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .take(24)
            .collect();
        let qty = iv.get("qty").and_then(|v| v.as_u64()).unwrap_or(0);
        if qty == 0 || qty > MAX_ORDER_QTY {
            return Err(format!("item qty must be between 1 and {MAX_ORDER_QTY}"));
        }
        let prod = m
            .products
            .iter()
            .find(|p| p.id == pref)
            .ok_or_else(|| "unknown product in order".to_string())?;
        // The stored price is authoritative; a client-sent usdEach is discarded.
        let usd_each = prod.usd;
        if !valid_usd(usd_each) {
            return Err(format!("product \"{}\" has an invalid price", prod.name));
        }
        subtotal += usd_each * qty as f64;
        items.push(OrderItem {
            product_ref: prod.id.clone(),
            name: prod.name.clone(),
            qty: qty as u32,
            usd_each,
        });
    }
    if !valid_usd(subtotal) {
        return Err("order subtotal is out of range".into());
    }
    Ok((items, subtotal))
}

// ---- order JSON views -------------------------------------------------------

/// Customer-facing order view. NO secrets (no driver/customer token, no internal
/// merchant id). The live driver location is surfaced ONLY while the order is out
/// for delivery. The private dropoff + line items are included only when
/// `include_private` (a valid customer token, or the merchant).
fn order_public_json(o: &Order, include_private: bool) -> Value {
    let mut v = json!({
        "ok": true,
        "id": o.id,
        "merchantSlug": o.merchant_slug,
        "locationId": o.location_id,
        "locationLabel": o.location_label,
        "status": o.status,
        "fulfilment": o.fulfilment,
        "asset": o.asset,
        "amountAsset": o.amount_asset,
        "amountBaseUnits": o.amount_base_units,
        "payAddress": o.pay_address,
        "subtotalUsd": o.subtotal_usd,
        "feeBps": PLATFORM_FEE_BPS,
        "createdAt": o.created_at,
        "updatedAt": o.updated_at,
    });
    // Live driver location only while out for delivery (this is what the
    // customer's tracker polls).
    if o.status == "out_for_delivery" {
        if let Some(d) = &o.driver {
            v["driver"] = json!({ "lat": d.lat, "lng": d.lng, "updatedAt": d.updated_at });
        }
    }
    if include_private {
        v["items"] = Value::Array(
            o.items
                .iter()
                .map(|i| {
                    json!({
                        "productRef": i.product_ref,
                        "name": i.name,
                        "qty": i.qty,
                        "usdEach": i.usd_each,
                    })
                })
                .collect(),
        );
        if let Some(c) = &o.customer {
            v["customer"] = json!({
                "label": c.label,
                "address": c.address,
                "lat": c.lat,
                "lng": c.lng,
            });
        }
    }
    v
}

/// Merchant-queue view: the full private view PLUS the per-order driver token
/// (the merchant hands it to their assigned driver). Never the customer token.
fn order_merchant_json(o: &Order) -> Value {
    let mut v = order_public_json(o, true);
    v["driverToken"] = Value::String(o.driver_token.clone());
    // The merchant always sees the last known driver location, regardless of
    // status (the customer only sees it while out for delivery).
    if let Some(d) = &o.driver {
        v["driver"] = json!({ "lat": d.lat, "lng": d.lng, "updatedAt": d.updated_at });
    }
    v
}

// ---- HTTP handlers (order flow) ---------------------------------------------

fn sanitize_order_id(raw: &str) -> String {
    raw.chars().filter(|c| c.is_ascii_alphanumeric()).take(24).collect()
}

/// POST /api/market/order — place an order. Validates the store is PUBLISHED,
/// resolves the crypto amount SERVER-SIDE from stored USD at placement, records
/// the order, and returns the order id + pay instruction. Moves no funds.
fn api_market_order_place(
    body: &Value,
    peer_ip: Option<std::net::IpAddr>,
) -> (&'static str, &'static str, Vec<u8>) {
    // Per-IP rate limit — a known slug cannot be used to flood orders.json.
    if !order_rate_ok(&source_ip_hash(peer_ip)) {
        return berr("429 Too Many Requests", "too many orders — please slow down and try again");
    }

    let gv = |k: &str| body.get(k).and_then(|v| v.as_str()).unwrap_or("");
    let slug = field1(gv("slug"), 80);
    if slug.is_empty() {
        return berr("400 Bad Request", "missing store slug");
    }
    let fulfilment = gv("fulfilment").trim().to_ascii_lowercase();
    if fulfilment != "delivery" && fulfilment != "pickup" {
        return berr("400 Bad Request", "fulfilment must be delivery or pickup");
    }
    let def = match asset_def(&gv("asset").trim().to_ascii_uppercase()) {
        Some(d) => d,
        None => return berr("400 Bad Request", "unknown or unsupported asset"),
    };

    // Load the merchant (read-only; no merchants lock needed) and gate.
    let mmap = merchants_load();
    let m = match mmap.values().find(|m| m.slug == slug) {
        Some(m) => m,
        None => return berr("404 Not Found", "no such store"),
    };
    if let Err(e) = order_place_check(m, def.sym, &fulfilment) {
        return berr("400 Bad Request", &e);
    }

    // Resolve which LOCATION this order is for. A requested `locationId` must
    // belong to a location of this store; with exactly one location (the common
    // case, incl. migrated single-location records) it defaults to that one.
    let locs = merchant_locations(m);
    let req_loc = field1(gv("locationId"), 24);
    let loc = if !req_loc.is_empty() {
        match locs.iter().find(|l| l.id == req_loc) {
            Some(l) => l.clone(),
            None => return berr("400 Bad Request", "unknown location for this store"),
        }
    } else if locs.len() == 1 {
        locs[0].clone()
    } else {
        return berr("400 Bad Request", "this store has multiple locations — choose one");
    };
    if let Err(e) = order_location_check(&loc, &fulfilment, m.cannabis) {
        return berr("400 Bad Request", &e);
    }

    // Resolve line items + subtotal against the STORED catalog (server-side).
    let raw_items: Vec<Value> = body
        .get("items")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let (items, subtotal) = match resolve_order_items(m, &raw_items) {
        Ok(x) => x,
        Err(e) => return berr("400 Bad Request", &e),
    };

    // Resolve the crypto amount SERVER-SIDE at placement. Fail closed (503) when
    // the asset cannot be priced rather than record a fabricated amount.
    let rate = match asset_usd(def) {
        Some(r) => r,
        None => {
            return berr(
                "503 Service Unavailable",
                &format!("{} is not priceable right now — please try again", def.sym),
            )
        }
    };
    let amount = match usd_to_coin_amount(subtotal, rate) {
        Some(a) => a,
        None => return berr("503 Service Unavailable", "could not resolve a crypto amount"),
    };
    let amount_str = fmt_amount(amount, def.dp as usize);
    let amount_base_units = if def.dp <= 9 { coin_base_units(amount, def.dp) } else { None };
    let pay_address = m
        .addresses
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(def.sym))
        .map(|(_, v)| v.clone())
        .unwrap_or_default();

    // Delivery orders require a dropoff address (kept private).
    let customer = if fulfilment == "delivery" {
        let c = body.get("customer");
        let label = field1(
            c.and_then(|c| c.get("label")).and_then(|v| v.as_str()).unwrap_or(""),
            80,
        );
        let address = field1(
            c.and_then(|c| c.get("address")).and_then(|v| v.as_str()).unwrap_or(""),
            200,
        );
        if address.is_empty() {
            return berr("400 Bad Request", "a delivery order needs a dropoff address");
        }
        let la = c.and_then(|c| c.get("lat")).and_then(|v| v.as_f64());
        let lo = c.and_then(|c| c.get("lng")).and_then(|v| v.as_f64());
        let (lat, lng) = match (la, lo) {
            (Some(a), Some(o)) if valid_latlng(a, o) => (Some(a), Some(o)),
            _ => (None, None),
        };
        Some(Customer { label, address, lat, lng })
    } else {
        None
    };

    let now = now_unix();
    let id: String = random_token().chars().take(24).collect();
    let customer_token = random_token();
    let driver_token = random_token();
    let order = Order {
        id: id.clone(),
        merchant_slug: m.slug.clone(),
        merchant_id: m.id.clone(),
        location_id: loc.id.clone(),
        location_label: loc.label.clone(),
        items,
        subtotal_usd: subtotal,
        asset: def.sym.to_string(),
        amount_asset: amount_str.clone(),
        amount_base_units,
        pay_address: pay_address.clone(),
        fulfilment,
        customer,
        status: "placed".into(),
        created_at: now,
        updated_at: now,
        driver: None,
        driver_token,
        customer_token: customer_token.clone(),
    };

    {
        let _g = orders_lock().lock().unwrap();
        let mut orders = orders_load();
        // Global capacity guard: never let the store grow without bound.
        if orders.len() >= MAX_ORDERS {
            return berr("503 Service Unavailable", "order store is at capacity — please try again later");
        }
        orders.insert(id.clone(), order);
        if !orders_save(&orders) {
            return berr("503 Service Unavailable", "could not persist order");
        }
    }

    bjson(
        "200 OK",
        json!({
            "ok": true,
            "orderId": id,
            "customerToken": customer_token,
            "status": "placed",
            "trackUrl": format!("/api/market/order/{id}"),
            // Pay instruction routes through the existing Blockle Pay / send path:
            // the wallet pays `amountAsset` of `asset` to `address`. No funds are
            // moved here — payment capture / settlement is coming soon.
            "pay": {
                "asset": def.sym,
                "amountAsset": amount_str,
                "amountBaseUnits": amount_base_units,
                "address": pay_address,
                "subtotalUsd": subtotal,
                "feeBps": PLATFORM_FEE_BPS,
            },
            "paymentCapture": "coming-soon",
        }),
    )
}

/// GET /api/market/order/<id>[?token=<customerToken>] — the customer's live
/// tracker. Public-safe by default (status + pay instruction + driver location
/// when out for delivery); a valid customer token also returns the private
/// dropoff + line items. No secrets ever.
fn api_market_order_get(id: &str, query: &str) -> (&'static str, &'static str, Vec<u8>) {
    let id = sanitize_order_id(id);
    let orders = orders_load();
    let o = match orders.get(&id) {
        Some(o) => o,
        None => return berr("404 Not Found", "no such order"),
    };
    let ctok = query_get(query, "token").map(url_decode).unwrap_or_default();
    let is_party = !ctok.is_empty() && ct_eq(&o.customer_token, &ctok);
    bjson("200 OK", order_public_json(o, is_party))
}

/// POST /api/business/order/<id>/status — merchant advances the order's status.
/// Gated by the per-merchant admin token (constant-time); only along a legal,
/// fulfilment-aware transition.
fn api_business_order_status(id: &str, body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let id = sanitize_order_id(id);
    let mid = body.get("merchantId").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let to = body.get("status").and_then(|v| v.as_str()).unwrap_or("").trim().to_ascii_lowercase();

    let _g = orders_lock().lock().unwrap();
    let mut orders = orders_load();
    let (cur_status, fulfilment, merchant_id) = match orders.get(&id) {
        Some(o) => (o.status.clone(), o.fulfilment.clone(), o.merchant_id.clone()),
        None => return berr("404 Not Found", "no such order"),
    };
    // Authenticate the merchant that owns this order (constant-time token).
    let merchants = merchants_load();
    let authed = merchant_id == mid
        && merchants
            .get(&mid)
            .map(|m| !token.is_empty() && ct_eq(&m.token, &token))
            .unwrap_or(false);
    if !authed {
        return berr("401 Unauthorized", "invalid merchant id or admin token");
    }
    if !is_order_status(&to) {
        return berr("400 Bad Request", "unknown status");
    }
    if !order_transition_allowed(&cur_status, &to, &fulfilment) {
        return berr(
            "409 Conflict",
            &format!("illegal status transition {cur_status} -> {to}"),
        );
    }
    let now = now_unix();
    if let Some(o) = orders.get_mut(&id) {
        o.status = to;
        o.updated_at = now;
    }
    if !orders_save(&orders) {
        return berr("503 Service Unavailable", "could not persist status change");
    }
    let o = orders.get(&id).unwrap();
    bjson("200 OK", json!({ "ok": true, "order": order_merchant_json(o) }))
}

/// POST /api/business/order/<id>/driver-location — the assigned driver POSTs
/// {lat,lng} while out for delivery. Gated by the per-ORDER driver token
/// (constant-time) so only the assigned driver can post. Accepted only while the
/// order is out for delivery. Returns nothing but the timestamp (no leak).
fn api_business_order_driver_location(id: &str, body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let id = sanitize_order_id(id);
    let dtoken = body.get("driverToken").and_then(|v| v.as_str()).unwrap_or("");
    let la = body.get("lat").and_then(|v| v.as_f64());
    let lo = body.get("lng").and_then(|v| v.as_f64());
    let (lat, lng) = match (la, lo) {
        (Some(a), Some(o)) if valid_latlng(a, o) => (a, o),
        _ => return berr("400 Bad Request", "a valid lat/lng is required"),
    };

    let _g = orders_lock().lock().unwrap();
    let mut orders = orders_load();
    let (stored_token, status) = match orders.get(&id) {
        Some(o) => (o.driver_token.clone(), o.status.clone()),
        None => return berr("404 Not Found", "no such order"),
    };
    if dtoken.is_empty() || !ct_eq(&stored_token, dtoken) {
        return berr("401 Unauthorized", "invalid driver token");
    }
    if status != "out_for_delivery" {
        return berr(
            "409 Conflict",
            "driver location is only accepted while the order is out for delivery",
        );
    }
    let now = now_unix();
    if let Some(o) = orders.get_mut(&id) {
        o.driver = Some(DriverLoc { lat, lng, updated_at: now });
        o.updated_at = now;
    }
    if !orders_save(&orders) {
        return berr("503 Service Unavailable", "could not persist driver location");
    }
    bjson("200 OK", json!({ "ok": true, "updatedAt": now }))
}

/// POST /api/business/orders {merchantId, token} — the merchant's order queue.
/// Token-gated (constant-time). The admin token is taken from the POST BODY, not
/// a GET query string, so it is never written to access logs. Newest first. Each
/// entry is the merchant view (private dropoff + driver token), never the
/// customer token.
fn api_business_orders(body: &Value) -> (&'static str, &'static str, Vec<u8>) {
    let mid = body.get("merchantId").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let merchants = merchants_load();
    let authed = merchants
        .get(&mid)
        .map(|m| !token.is_empty() && ct_eq(&m.token, &token))
        .unwrap_or(false);
    if !authed {
        return berr("401 Unauthorized", "invalid merchant id or admin token");
    }
    let orders = orders_load();
    let mut list: Vec<Value> = orders
        .values()
        .filter(|o| o.merchant_id == mid)
        .map(order_merchant_json)
        .collect();
    list.sort_by(|a, b| {
        b["createdAt"].as_u64().unwrap_or(0).cmp(&a["createdAt"].as_u64().unwrap_or(0))
    });
    bjson("200 OK", json!({ "ok": true, "orders": list }))
}

// ---- pages ------------------------------------------------------------------

/// Shared styling for the merchant-portal surfaces. Built entirely on the
/// site's CSS tokens (var(--accent) etc.) so it follows the light/dark toggle.
const BIZ_PORTAL_CSS: &str = r#"<style>
/* The `hidden` attribute must win over component display rules. Author rules like
   `.biz-field{display:flex}` have the same specificity as the UA `[hidden]{display:none}`
   but beat it on origin, which would leave hidden fields (e.g. the cannabis-only state
   picker) visible. Force it, so `el.hidden = true` actually hides any portal element. */
[hidden]{display:none!important}
.biz-lede{color:var(--muted);font-size:1.05rem;max-width:62ch;margin:.2rem 0 1.4rem}
.biz-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:1rem;margin:1.4rem 0}
.biz-panel{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1.3rem 1.4rem}
.biz-panel h3{margin:.1rem 0 .5rem;font-size:1.02rem}
.biz-panel p{color:var(--ink2);margin:.3rem 0}
.biz-form{display:flex;flex-direction:column;gap:.9rem;max-width:620px}
.biz-field{display:flex;flex-direction:column;gap:.35rem}
.biz-field label{font-size:.8rem;font-weight:600;color:var(--ink2);letter-spacing:.01em}
.biz-field .hint{font-size:.74rem;color:var(--muted);font-weight:400}
.biz-input,.biz-ta,.biz-sel{background:var(--bg2);border:1px solid var(--border2);color:var(--ink);
  border-radius:var(--r-sm);padding:.6rem .7rem;font:inherit;font-size:.9rem;width:100%}
.biz-input:focus,.biz-ta:focus,.biz-sel:focus{outline:none;border-color:var(--accent)}
.biz-ta{min-height:76px;resize:vertical}
.biz-note{background:var(--accent-dim);border:1px solid var(--accent);border-radius:var(--r-sm);
  padding:.7rem .85rem;font-size:.84rem;color:var(--ink2)}
.biz-note b{color:var(--ink)}
.biz-warn{background:rgba(250,178,25,.1);border:1px solid var(--warn);border-radius:var(--r-sm);
  padding:.7rem .85rem;font-size:.84rem;color:var(--ink2)}
.biz-err{color:var(--crit);font-size:.85rem;min-height:1.1rem}
.biz-ok{color:var(--good);font-size:.85rem}
.biz-token{font-family:var(--mono);font-size:.82rem;background:var(--bg2);border:1px dashed var(--accent);
  border-radius:var(--r-sm);padding:.6rem .7rem;word-break:break-all;color:var(--ink)}
.biz-row{display:flex;gap:.6rem;flex-wrap:wrap;align-items:center}
.biz-coins{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:.5rem;margin:.2rem 0}
.biz-coin{display:flex;align-items:center;gap:.5rem;border:1px solid var(--border2);border-radius:var(--r-sm);
  padding:.5rem .6rem;cursor:pointer;font-size:.88rem;background:var(--bg2)}
.biz-coin:hover{border-color:var(--accent)}
.biz-coin input{margin:0;accent-color:var(--accent)}
.biz-coin .csym{font-weight:700}
.biz-coin.disabled{opacity:.4;cursor:not-allowed}
.biz-coin.sel{border-color:var(--accent);background:var(--accent-dim)}
.shield{display:inline-flex;align-items:center;gap:.25rem;font-size:.64rem;font-weight:800;text-transform:uppercase;
  letter-spacing:.05em;color:#2a9d8f;border:1px solid rgba(42,157,143,.5);border-radius:999px;padding:.05rem .4rem}
.biz-addrs{display:flex;flex-direction:column;gap:.55rem;margin-top:.3rem}
.biz-prod{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);
  padding:1rem;display:flex;flex-direction:column;gap:.55rem}
.biz-prod .thumb{width:100%;aspect-ratio:4/3;object-fit:cover;border-radius:var(--r-sm);
  background:var(--bg2);border:1px solid var(--border)}
.biz-prod .pname{font-weight:700;font-size:1rem;color:var(--ink)}
.biz-prod .pdesc{color:var(--ink2);font-size:.86rem;white-space:pre-wrap;word-break:break-word}
.biz-prod .pusd{font-size:1.4rem;font-weight:700;letter-spacing:-.02em}
.biz-prod .pcrypto{font-size:.8rem;color:var(--muted);font-family:var(--mono);display:flex;flex-wrap:wrap;gap:.35rem .7rem}
.biz-prod .pcrypto b{color:var(--accent2)}
.biz-pay{display:flex;gap:.5rem;flex-wrap:wrap;margin-top:.3rem}
.biz-asset{display:inline-flex;align-items:center;gap:.3rem;font-size:.72rem;font-weight:700;
  text-transform:uppercase;letter-spacing:.05em;border:1px solid var(--border2);border-radius:999px;
  padding:.12rem .55rem;color:var(--muted)}
.biz-asset.sh{color:#2a9d8f;border-color:rgba(42,157,143,.5)}
.biz-paybox{border:1px solid var(--border);border-radius:var(--r-sm);padding:.8rem;margin-top:.4rem;
  background:var(--bg2);font-size:.84rem}
.biz-paybox .addr{font-family:var(--mono);font-size:.78rem;word-break:break-all;color:var(--ink)}
.biz-empty{color:var(--muted);padding:2rem 0;text-align:center}
.biz-prodlist{display:flex;flex-direction:column;gap:.8rem;margin:1rem 0}
.biz-editrow{border:1px solid var(--border);border-radius:var(--r);padding:.9rem;display:grid;
  grid-template-columns:1fr auto;gap:.6rem;align-items:start}
.biz-editrow .fields{display:grid;grid-template-columns:1fr 130px;gap:.55rem}
@media(max-width:560px){.biz-editrow .fields{grid-template-columns:1fr}}
.biz-hdr{display:flex;align-items:center;gap:.7rem;flex-wrap:wrap;margin-bottom:.3rem}
.biz-hdr .mode{font-size:.72rem;font-weight:700;text-transform:uppercase;letter-spacing:.05em;
  border:1px solid var(--border2);border-radius:999px;padding:.12rem .6rem;color:var(--muted)}
.biz-steps{counter-reset:s;list-style:none;padding:0;margin:1rem 0;display:grid;gap:.7rem}
.biz-steps li{position:relative;padding-left:2.1rem;color:var(--ink2)}
.biz-steps li::before{counter-increment:s;content:counter(s);position:absolute;left:0;top:-.1rem;
  width:1.5rem;height:1.5rem;border-radius:50%;background:var(--accent);color:#fff;font-size:.8rem;
  font-weight:700;display:flex;align-items:center;justify-content:center}
.biz-cashout a{font-weight:600}
.biz-radio{display:flex;gap:.6rem;flex-wrap:wrap}
.biz-radio label{display:flex;align-items:center;gap:.4rem;border:1px solid var(--border2);border-radius:var(--r-sm);
  padding:.5rem .8rem;cursor:pointer;font-size:.9rem;font-weight:600;color:var(--ink)}
.biz-radio input{accent-color:var(--accent)}
.biz-terms{display:flex;gap:.5rem;align-items:flex-start;font-size:.84rem;color:var(--ink2)}
.biz-terms input{margin-top:.2rem;accent-color:var(--accent)}
.biz-embed{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:1rem;margin:1rem 0}
.biz-embed .ecard{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1.1rem 1.2rem;display:flex;flex-direction:column;gap:.6rem}
.biz-embed .ecard h4{margin:0;font-size:.98rem;display:flex;align-items:center;gap:.5rem}
.biz-embed .ecard .edesc{color:var(--muted);font-size:.8rem;margin:0}
.biz-code{font-family:var(--mono);font-size:.76rem;background:var(--bg2);border:1px solid var(--border2);border-radius:var(--r-sm);padding:.6rem .7rem;white-space:pre-wrap;word-break:break-all;color:var(--ink);max-height:160px;overflow:auto}
.biz-prev{border:1px dashed var(--border2);border-radius:var(--r-sm);padding:.7rem;background:var(--bg2);display:flex;align-items:center;justify-content:center;min-height:52px}
.biz-qr{display:flex;align-items:center;gap:1rem;flex-wrap:wrap}
.biz-qr .qrbox{background:#fff;padding:10px;border-radius:var(--r-sm);line-height:0;border:1px solid var(--border2)}
.biz-qr .qrbox img,.biz-qr .qrbox svg{display:block;width:132px;height:132px}
.biz-howto{margin:.2rem 0 0;padding-left:1.1rem;color:var(--ink2);font-size:.82rem;display:grid;gap:.3rem}
.biz-howto li{margin:0}
.biz-store-badge{display:inline-flex;align-items:center;gap:8px;background:#3987e5;color:#fff;font:600 14px/1 system-ui,-apple-system,'Segoe UI',sans-serif;text-decoration:none;padding:11px 18px;border-radius:10px}
.biz-dlrow{display:flex;gap:.5rem;flex-wrap:wrap}

/* ============================================================================
   Portal visual layer (v2) — richer landing hero, benefit cards, live payout
   calculator, public marketplace directory, admin orders dashboard + sticky
   bar + store-health checklist. All token-driven, so both themes follow. */

/* --- hero --- */
.biz-hero{position:relative;overflow:hidden;border:1px solid var(--border);border-radius:calc(var(--r) + 4px);
  background:linear-gradient(180deg,var(--surface2),var(--surface));padding:2.6rem clamp(1.2rem,4vw,2.8rem);margin:.4rem 0 1.6rem}
.biz-hero::before{content:'';position:absolute;inset:-60% -10% auto;height:360px;pointer-events:none;
  background:radial-gradient(520px 230px at 22% 20%,color-mix(in srgb,var(--accent) 22%,transparent),transparent 70%),
             radial-gradient(420px 210px at 82% 0%,rgba(42,157,143,.14),transparent 72%)}
.biz-hero>*{position:relative}
.biz-eyebrow{display:inline-flex;align-items:center;gap:.45rem;font-size:.72rem;font-weight:700;text-transform:uppercase;
  letter-spacing:.09em;color:var(--accent2);border:1px solid color-mix(in srgb,var(--accent) 40%,var(--border2));
  background:var(--accent-dim);border-radius:999px;padding:.28rem .7rem;margin-bottom:.9rem}
.biz-hero h1{font-size:clamp(1.9rem,4.4vw,2.9rem);margin:0 0 .7rem;max-width:20ch;line-height:1.1}
.biz-hero .biz-lede{margin:.2rem 0 1.3rem;font-size:1.08rem;color:var(--ink2)}
.biz-cta{display:flex;gap:.6rem;flex-wrap:wrap;align-items:center}
.biz-hero-stats{display:flex;gap:1.8rem;flex-wrap:wrap;margin-top:1.8rem;padding-top:1.4rem;border-top:1px solid var(--border)}
.biz-hero-stats .hs{display:flex;flex-direction:column;gap:.12rem}
.biz-hero-stats .hs b{font-size:1.4rem;font-weight:800;letter-spacing:-.02em;line-height:1}
.biz-hero-stats .hs span{font-size:.74rem;color:var(--muted);font-weight:600;text-transform:uppercase;letter-spacing:.06em}

/* --- benefit cards (icon circle + title + text) --- */
.biz-benefits{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:.9rem;margin:1.2rem 0}
.biz-benefit{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1.25rem 1.3rem;
  transition:border-color .15s,transform .15s}
.biz-benefit:hover{border-color:var(--border2);transform:translateY(-2px)}
.biz-bicon{width:40px;height:40px;border-radius:11px;display:flex;align-items:center;justify-content:center;margin-bottom:.7rem;
  color:var(--accent2);background:var(--accent-dim);border:1px solid color-mix(in srgb,var(--accent) 30%,transparent)}
.biz-bicon .icon{width:21px;height:21px}
.biz-benefit b{display:block;font-size:1rem;margin-bottom:.3rem;color:var(--ink)}
.biz-benefit p{color:var(--ink2);font-size:.88rem;margin:0}
.biz-benefit.sh .biz-bicon{color:#2a9d8f;background:rgba(42,157,143,.12);border-color:rgba(42,157,143,.4)}

/* --- live payout calculator --- */
.biz-calc{background:linear-gradient(180deg,var(--surface2),var(--surface));border:1px solid var(--border);
  border-radius:var(--r);padding:1.3rem 1.4rem;margin:1rem 0;max-width:560px}
.biz-calc .clabel{font-size:.78rem;font-weight:600;color:var(--ink2);margin-bottom:.4rem}
.biz-calc .cinput{display:flex;align-items:center;gap:.5rem;background:var(--bg2);border:1px solid var(--border2);
  border-radius:var(--r-sm);padding:.2rem .7rem;max-width:240px}
.biz-calc .cinput span{color:var(--muted);font-size:1.1rem;font-weight:700}
.biz-calc .cinput input{border:none;background:none;padding:.55rem .1rem;font-size:1.3rem;font-weight:700;width:100%;color:var(--ink)}
.biz-calc .cinput input:focus{outline:none}
.biz-calc .cbreak{display:flex;flex-direction:column;gap:.5rem;margin-top:1rem;padding-top:1rem;border-top:1px solid var(--border)}
.biz-calc .crow{display:flex;justify-content:space-between;align-items:baseline;gap:1rem;font-size:.92rem}
.biz-calc .crow .k{color:var(--muted)}
.biz-calc .crow .v{font-variant-numeric:tabular-nums;font-weight:600}
.biz-calc .crow.keep{font-size:1.15rem}
.biz-calc .crow.keep .v{font-weight:800;color:var(--good)}
.biz-calc .cnote{color:var(--muted);font-size:.76rem;margin-top:.7rem}

/* --- form card wrapper + horizontal flow --- */
.biz-formcard{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1.4rem 1.5rem;margin:.6rem 0}
.biz-flow{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:.8rem;margin:1rem 0 1.4rem;counter-reset:f}
.biz-flow .fstep{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1rem 1.1rem;position:relative}
.biz-flow .fstep::before{counter-increment:f;content:counter(f);position:absolute;top:1rem;right:1rem;width:1.5rem;height:1.5rem;
  border-radius:50%;background:var(--accent-dim);color:var(--accent2);border:1px solid color-mix(in srgb,var(--accent) 35%,transparent);
  font-size:.78rem;font-weight:800;display:flex;align-items:center;justify-content:center}
.biz-flow .fstep b{display:block;font-size:.92rem;margin-bottom:.25rem;padding-right:1.8rem}
.biz-flow .fstep p{color:var(--muted);font-size:.82rem;margin:0}

/* --- directory --- */
.biz-searchbar{display:flex;gap:.55rem;flex-wrap:wrap;align-items:center;margin:1rem 0 .4rem}
.biz-searchbar .grow{flex:1 1 220px;min-width:0}
.biz-filterchips{display:flex;gap:.45rem;flex-wrap:wrap;margin:.5rem 0 1.2rem}
.biz-chip{display:inline-flex;align-items:center;gap:.4rem;border:1px solid var(--border2);border-radius:999px;
  padding:.34rem .8rem;font-size:.82rem;font-weight:600;color:var(--ink2);background:var(--surface);cursor:pointer;
  transition:all .13s;user-select:none}
.biz-chip:hover{border-color:var(--accent);color:var(--ink)}
.biz-chip.on{background:var(--accent-dim);border-color:var(--accent);color:var(--accent2)}
.biz-chip .ct{font-size:.72rem;color:var(--muted);font-weight:700}
.biz-chip.on .ct{color:var(--accent2)}
.biz-dir{display:grid;grid-template-columns:repeat(auto-fill,minmax(270px,1fr));gap:.9rem;margin:1rem 0}
.biz-store{display:flex;flex-direction:column;gap:.55rem;background:var(--surface);border:1px solid var(--border);
  border-radius:var(--r);padding:1.15rem 1.2rem;text-decoration:none;color:var(--ink);transition:border-color .15s,transform .15s}
.biz-store:hover{border-color:var(--accent);transform:translateY(-2px);color:var(--ink)}
.biz-store .sname{font-weight:700;font-size:1.05rem;letter-spacing:-.01em}
.biz-store .scat{font-size:.72rem;font-weight:700;text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}
.biz-store .smeta{font-size:.82rem;color:var(--ink2);display:flex;flex-wrap:wrap;gap:.3rem .7rem}
.biz-store .sfoot{display:flex;gap:.4rem;flex-wrap:wrap;margin-top:.2rem}
.biz-tag{display:inline-flex;align-items:center;gap:.3rem;font-size:.68rem;font-weight:700;text-transform:uppercase;letter-spacing:.04em;
  border:1px solid var(--border2);border-radius:999px;padding:.12rem .5rem;color:var(--muted)}
.biz-tag.good{color:var(--good);border-color:rgba(12,163,12,.4);background:rgba(12,163,12,.08)}
.biz-tag.acc{color:var(--accent2);border-color:color-mix(in srgb,var(--accent) 40%,transparent);background:var(--accent-dim)}

/* --- admin: sticky save bar, section nav, stat tiles, health checklist --- */
.biz-stickybar{position:sticky;bottom:0;z-index:20;display:flex;gap:.6rem;align-items:center;flex-wrap:wrap;
  margin:1.2rem 0 0;padding:.8rem 1rem;background:color-mix(in srgb,var(--surface) 92%,transparent);
  backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);border:1px solid var(--border);border-radius:var(--r)}
.biz-secnav{display:flex;gap:.4rem;flex-wrap:wrap;margin:1rem 0 1.4rem;border-bottom:1px solid var(--border);padding-bottom:.1rem}
.biz-secnav a{font-size:.86rem;font-weight:600;color:var(--muted);padding:.5rem .8rem;border-radius:7px 7px 0 0;border-bottom:2px solid transparent}
.biz-secnav a:hover{color:var(--ink);background:var(--surface)}
.biz-secnav a.on{color:var(--accent2);border-bottom-color:var(--accent)}
.biz-stats{display:grid;grid-template-columns:repeat(auto-fill,minmax(130px,1fr));gap:.7rem;margin:1rem 0}
.biz-stat{background:linear-gradient(180deg,var(--surface2),var(--surface));border:1px solid var(--border);border-radius:var(--r);padding:.95rem 1.05rem}
.biz-stat .v{font-size:1.5rem;font-weight:800;letter-spacing:-.02em;line-height:1.15;font-variant-numeric:tabular-nums}
.biz-stat .k{color:var(--muted);font-size:.7rem;font-weight:700;text-transform:uppercase;letter-spacing:.07em;margin-top:.3rem}
.biz-check{list-style:none;padding:0;margin:.6rem 0 0;display:grid;gap:.45rem}
.biz-check li{display:flex;align-items:center;gap:.55rem;font-size:.88rem;color:var(--ink2)}
.biz-check li .ci{width:1.25rem;height:1.25rem;border-radius:50%;display:flex;align-items:center;justify-content:center;flex:none;
  font-size:.72rem;font-weight:800;border:1px solid var(--border2);color:var(--muted)}
.biz-check li.done .ci{background:rgba(12,163,12,.14);border-color:rgba(12,163,12,.45);color:var(--good)}
.biz-check li.done{color:var(--ink)}

/* --- admin: order cards + status chips --- */
.biz-orders{display:flex;flex-direction:column;gap:.8rem;margin:1rem 0}
.biz-order{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1rem 1.15rem}
.biz-order .ohead{display:flex;align-items:center;gap:.6rem;flex-wrap:wrap;justify-content:space-between}
.biz-order .oid{font-family:var(--mono);font-size:.76rem;color:var(--muted)}
.biz-order .oamt{font-weight:700;font-variant-numeric:tabular-nums}
.biz-order .oitems{margin:.6rem 0;font-size:.85rem;color:var(--ink2);display:grid;gap:.2rem}
.biz-order .oitems .q{color:var(--muted);font-variant-numeric:tabular-nums}
.biz-order .ometa{font-size:.78rem;color:var(--muted);display:flex;flex-wrap:wrap;gap:.3rem .8rem;margin:.4rem 0}
.biz-order .oactions{display:flex;gap:.45rem;flex-wrap:wrap;margin-top:.5rem;padding-top:.6rem;border-top:1px solid var(--border)}
.ostatus{display:inline-flex;align-items:center;gap:.4rem;font-size:.72rem;font-weight:700;text-transform:uppercase;letter-spacing:.04em;
  border-radius:999px;padding:.18rem .6rem;border:1px solid var(--border2);color:var(--muted)}
.ostatus::before{content:'';width:7px;height:7px;border-radius:50%;background:currentColor}
.ostatus.s-placed{color:var(--accent2);border-color:color-mix(in srgb,var(--accent) 40%,transparent);background:var(--accent-dim)}
.ostatus.s-accepted,.ostatus.s-preparing{color:var(--warn);border-color:rgba(250,178,25,.4);background:rgba(250,178,25,.1)}
.ostatus.s-out_for_delivery,.ostatus.s-ready_for_pickup{color:#14b8c4;border-color:rgba(20,184,196,.4);background:rgba(20,184,196,.1)}
.ostatus.s-delivered,.ostatus.s-picked_up{color:var(--good);border-color:rgba(12,163,12,.4);background:rgba(12,163,12,.08)}
.ostatus.s-cancelled,.ostatus.s-refunded{color:var(--crit);border-color:rgba(208,59,59,.4);background:rgba(208,59,59,.08)}
.btn.sm{padding:.4rem .75rem;font-size:.8rem}
.btn.danger{color:var(--crit);border-color:rgba(208,59,59,.45)}
.btn.danger:hover{border-color:var(--crit);background:rgba(208,59,59,.08);color:var(--crit)}
@media(max-width:640px){.biz-hero-stats{gap:1.2rem}.biz-hero-stats .hs b{font-size:1.2rem}}
</style>"#;

/// Public store page for one merchant — server-rendered, every merchant string
/// escaped, every crypto amount computed server-side from the stored USD price.
fn page_business_store(slug: &str) -> (&'static str, &'static str, Vec<u8>) {
    let map = merchants_load();
    let Some(m) = map.values().find(|m| m.slug == slug) else {
        return (
            "404 Not Found",
            "text/html; charset=utf-8",
            page_shell(
                "Store not found",
                "<h1>Store not found</h1><p class=\"sub\">No Blockle merchant store has that address. \
                 <a href=\"/business\">Open a store →</a></p>"
                    .into(),
            )
            .into_bytes(),
        );
    };

    let quote = store_quote(m);
    let body = render_store_html(m, &quote);
    (
        "200 OK",
        "text/html; charset=utf-8",
        page_shell_seo(
            &format!("{} — Blockle store", esc_html(&m.name)),
            "Pay this merchant in crypto with your Blockle wallet. Prices in USD, converted to a live crypto amount server-side.",
            &format!("/business/store/{}", esc_html(&m.slug)),
            "",
            body,
        )
        .into_bytes(),
    )
}

/// Build the store page body for a merchant + its server-resolved quote. Pure
/// (no I/O) so the escaping of merchant-supplied content is unit-testable. All
/// merchant strings pass through `esc_html`; image URLs were constrained to
/// http/https at store time and are escaped again here for the attribute.
fn render_store_html(m: &Merchant, quote: &Value) -> String {
    let items = quote.get("items").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    let assets = quote.get("assets").and_then(|v| v.as_array()).cloned().unwrap_or_default();

    // Product cards (escaped).
    let mut cards = String::new();
    for (p, q) in m.products.iter().zip(items.iter()) {
        let name = esc_html(&p.name);
        let desc = esc_html(&p.description);
        let img = if p.image.is_empty() {
            String::new()
        } else {
            // image was validated http/https at store time; escape for the attr.
            format!(
                "<img class=\"thumb\" src=\"{}\" alt=\"{}\" loading=\"lazy\">",
                esc_html(&p.image),
                name
            )
        };
        let usd = q.get("usd").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let amounts = q.get("amounts").and_then(|v| v.as_object());
        // One ≈ chip per accepted asset.
        let mut crypto = String::new();
        for a in &assets {
            let sym = a.get("symbol").and_then(|v| v.as_str()).unwrap_or("");
            let sh = a.get("shielded").and_then(|v| v.as_bool()).unwrap_or(false);
            let cls = if sh { "biz-asset sh" } else { "biz-asset" };
            let amt = amounts.and_then(|o| o.get(sym)).and_then(|v| v.as_str());
            match amt {
                Some(x) => crypto.push_str(&format!(
                    "<span><span class=\"{cls}\">{}</span> <b>{}</b></span>",
                    esc_html(sym),
                    esc_html(x)
                )),
                None => crypto.push_str(&format!(
                    "<span><span class=\"{cls}\">{}</span> <i>rate unavailable</i></span>",
                    esc_html(sym)
                )),
            }
        }
        let pid = esc_html(&p.id);
        cards.push_str(&format!(
            "<article class=\"biz-prod\" data-pid=\"{pid}\">{img}\
             <div class=\"pname\">{name}</div>\
             {desc_block}\
             <div class=\"pusd\">${usd:.2}</div>\
             <div class=\"pcrypto\">{crypto}</div>\
             <div class=\"biz-pay\"><button class=\"btn primary pay-btn\" type=\"button\" data-pid=\"{pid}\">Pay with Blockle</button></div>\
             <div class=\"biz-paybox\" id=\"pay-{pid}\" hidden></div>\
             </article>",
            desc_block = if desc.is_empty() { String::new() } else { format!("<div class=\"pdesc\">{desc}</div>") },
        ));
    }
    if m.products.is_empty() {
        cards = "<p class=\"biz-empty\">This store has not listed any products yet.</p>".into();
    }

    // Embedded, safe data blob for the pay panel (assets + per-item amounts).
    // Angle brackets are neutralized so the blob can never close the script tag.
    let data = json!({
        "slug": m.slug,
        "assets": assets,
        "items": items,
    })
    .to_string()
    .replace('<', "\\u003c")
    .replace('>', "\\u003e");

    let shielded_only = m.accept.iter().all(|s| is_shielded(s)) && !m.accept.is_empty();
    let mode_label = if m.cannabis {
        "Licensed cannabis · shielded coins only"
    } else if shielded_only {
        "Shielded coins"
    } else {
        "Pay in crypto"
    };
    // Merchant-declared medical badge (cannabis dispensaries only).
    let medical_badge = if m.medical {
        "<span class=\"mode\" style=\"color:#2a9d8f;border-color:rgba(42,157,143,.5)\">Medical</span>"
    } else {
        ""
    };
    let name = esc_html(&m.name);
    let about = if m.description.is_empty() {
        String::new()
    } else {
        format!("<p class=\"biz-lede\">{}</p>", esc_html(&m.description))
    };
    // Accepted-asset chips under the header.
    let mut chips = String::new();
    for a in &assets {
        let sym = a.get("symbol").and_then(|v| v.as_str()).unwrap_or("");
        let sh = a.get("shielded").and_then(|v| v.as_bool()).unwrap_or(false);
        let cls = if sh { "biz-asset sh" } else { "biz-asset" };
        chips.push_str(&format!("<span class=\"{cls}\">{}</span>", esc_html(sym)));
    }

    let cannabis_note = if m.cannabis {
        format!(
            "<div class=\"biz-warn\" style=\"margin:0 0 1rem\"><b>Licensed cannabis business in {}.</b> \
             21+ only. This store accepts shielded coins only and takes no custody of your funds.</div>",
            esc_html(&state_name(&m.state))
        )
    } else {
        String::new()
    };

    // Locations block — shown when the merchant runs more than one location.
    let locs = merchant_locations(m);
    let locations_block = if locs.len() > 1 {
        let mut rows = String::new();
        for loc in &locs {
            let label = if loc.label.trim().is_empty() { String::from("Location") } else { esc_html(&loc.label) };
            let mut meta: Vec<String> = Vec::new();
            if !loc.address.trim().is_empty() { meta.push(esc_html(&loc.address)); }
            let cityst = match (loc.city.trim().is_empty(), loc.state.trim().is_empty()) {
                (false, false) => format!("{}, {}", esc_html(&loc.city), esc_html(&loc.state)),
                (false, true) => esc_html(&loc.city),
                (true, false) => esc_html(&loc.state),
                _ => String::new(),
            };
            if !cityst.is_empty() { meta.push(cityst); }
            let mut fulfil: Vec<&str> = Vec::new();
            if loc.delivery { fulfil.push("Delivery"); }
            if loc.pickup { fulfil.push("Pickup"); }
            if !fulfil.is_empty() { meta.push(fulfil.join(" · ")); }
            if !loc.hours.trim().is_empty() { meta.push(esc_html(&loc.hours)); }
            rows.push_str(&format!(
                "<div class=\"biz-panel\" style=\"padding:.8rem 1rem\"><b>{label}</b><div class=\"sub\" style=\"font-size:.82rem;margin-top:.2rem\">{}</div></div>",
                meta.join(" — ")
            ));
        }
        format!("<h3 style=\"margin:1.2rem 0 .4rem\">Locations</h3><div class=\"biz-grid\">{rows}</div>")
    } else {
        String::new()
    };

    format!(
        r#"{css}
<div class="biz-hdr"><h1 style="margin:0">{name}</h1><span class="mode">{mode_label}</span>{medical_badge}</div>
{about}
{cannabis_note}
<div class="biz-row" style="margin:-.4rem 0 .6rem">{chips}</div>
{locations_block}
<p class="sub" style="margin-top:.2rem">Prices are shown in USD and converted to a live crypto amount at checkout — the amount you pay is resolved by the server, never asserted by your browser. You sign and send the payment yourself; Blockle never holds your funds.</p>
<div class="biz-grid">{cards}</div>

<section class="biz-panel biz-cashout" style="margin-top:2rem">
<h3>Cashing out</h3>
<p>Payments land directly at the merchant's own receiving address for each coin. To convert a coin to another asset or to fiat, use your Blockle wallet's built-in swap or an independent third-party exchange — Blockle does not operate them and takes no custody of your funds. Always confirm the deposit network and address on the exchange itself.</p>
</section>

<p class="sub" style="margin-top:1.4rem">Run a business? <a href="/business">Sell in the Blockle wallet for crypto →</a></p>

<script type="application/json" id="store-data">{data}</script>
<script>{js}</script>"#,
        css = BIZ_PORTAL_CSS,
        js = STORE_PAY_JS,
    )
}

/// Store pay-panel behaviour. Pure DOM + a refresh of server-resolved amounts;
/// it never computes a price itself. Raw string (no interpolation).
const STORE_PAY_JS: &str = r#"
(function(){
  var data;
  try{ data = JSON.parse(document.getElementById('store-data').textContent); }catch(e){ return; }
  var assets = data.assets||[];
  var itemsById = {};
  (data.items||[]).forEach(function(it){ itemsById[it.id]=it; });
  function esc(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
  function copy(t){ try{ navigator.clipboard.writeText(t); }catch(e){} }
  function assetLine(a,amt){
    var cls = a.shielded ? 'biz-asset sh' : 'biz-asset';
    var sym = a.symbol;
    if(amt==null){ return '<div style="margin:.4rem 0"><span class="'+cls+'">'+esc(sym)+'</span> live rate unavailable right now — please try again shortly.</div>'; }
    var h='<div style="margin:.6rem 0;padding-top:.5rem;border-top:1px solid var(--border)"><div class="biz-row"><span class="'+cls+'">'+esc(sym)+'</span> <b>'+esc(amt)+' '+esc(sym)+'</b></div>';
    if(a.address){
      var walletHref = (sym==='BLOCK') ? ('/wallet?pay='+encodeURIComponent(a.address)+'&amt='+encodeURIComponent(amt)+'&asset=block') : '';
      h+='<div style="margin:.3rem 0 .1rem;color:var(--muted);font-size:.78rem">Send exactly this amount to:</div><div class="addr">'+esc(a.address)+'</div>'+
        '<div class="biz-row" style="margin-top:.4rem"><button class="btn sm cp" type="button" data-copy="'+esc(a.address)+'">Copy address</button>'+
        (walletHref?('<a class="btn sm primary" href="'+esc(walletHref)+'">Open in Blockle Wallet</a>'):'')+'</div>';
    }
    h+='</div>';
    return h;
  }
  function render(pid){
    var box=document.getElementById('pay-'+pid); if(!box) return;
    var it=itemsById[pid]||{}; var amts=it.amounts||{};
    var h='<div style="font-weight:600;margin-bottom:.2rem">Choose how to pay</div>';
    assets.forEach(function(a){ h+=assetLine(a, (a.symbol in amts)?amts[a.symbol]:null); });
    h+='<div class="sub" style="font-size:.75rem;margin-top:.5rem">You sign and send the payment yourself in your wallet — Blockle never holds your funds, and the amount is set by the server, not this page.</div>';
    box.innerHTML=h;
    box.querySelectorAll('.cp').forEach(function(b){ b.addEventListener('click',function(){ copy(b.getAttribute('data-copy')); b.textContent='Copied'; setTimeout(function(){b.textContent='Copy address';},1400); }); });
  }
  document.querySelectorAll('.pay-btn').forEach(function(btn){
    btn.addEventListener('click',function(){
      var pid=btn.getAttribute('data-pid'); var box=document.getElementById('pay-'+pid); if(!box) return;
      if(box.hasAttribute('hidden')){ render(pid); box.removeAttribute('hidden'); btn.textContent='Hide payment details'; }
      else { box.setAttribute('hidden',''); btn.textContent='Pay with Blockle'; }
    });
  });
  // Refresh server-resolved amounts (prices move); never trust a client price.
  function refresh(){
    fetch('/api/business/quote/'+encodeURIComponent(data.slug)).then(function(r){return r.json();}).then(function(q){
      if(!q||!q.items) return;
      if(q.assets) assets=q.assets;
      q.items.forEach(function(it){ itemsById[it.id]=it;
        var box=document.getElementById('pay-'+it.id);
        if(box&&!box.hasAttribute('hidden')) render(it.id);
      });
    }).catch(function(){});
  }
  setInterval(refresh, 60000);
})();
"#;

/// Server-rendered config blob (asset catalog, legal states, fee, terms) shared
/// by the signup + admin pages. No secrets.
fn biz_config_blob() -> String {
    let assets: Vec<Value> = wallet_assets()
        .iter()
        .map(|a| json!({ "symbol": a.sym, "name": a.name, "shielded": a.shielded }))
        .collect();
    let states: Vec<Value> = legal_states()
        .iter()
        .map(|(c, n)| json!({ "code": c, "name": n }))
        .collect();
    let categories: Vec<Value> = store_categories()
        .iter()
        .map(|(k, n)| json!({ "key": k, "label": n }))
        .collect();
    json!({
        "assets": assets,
        "states": states,
        "categories": categories,
        "feeBps": PLATFORM_FEE_BPS,
        "feePct": PLATFORM_FEE_BPS / 100,
        // Pricing choice: 10% revenue share OR a flat $100/month — the same in
        // every state, EXCEPT states where a percentage fee is outlawed (there
        // only the monthly plan is offered). See `pct_outlawed_states`.
        "subUsdPerMonth": SUB_USD_PER_MONTH,
        "pctOutlawedStates": pct_outlawed_states(),
        "standardTermsVersion": STANDARD_TERMS_VERSION,
        "cannabisTermsVersion": CANNABIS_TERMS_VERSION,
    })
    .to_string()
    .replace('<', "\\u003c")
    .replace('>', "\\u003e")
}

/// Public merchant landing + sign-up page.
fn page_business() -> String {
    let fee_pct = PLATFORM_FEE_BPS / 100;
    let keep_pct = 100 - fee_pct;
    // Accepted-coins showcase (shielded first, with badge).
    let mut coin_chips = String::new();
    let mut n_coins = 0u32;
    let mut n_shielded = 0u32;
    for a in wallet_assets() {
        n_coins += 1;
        if a.shielded {
            n_shielded += 1;
        }
        let badge = if a.shielded { " <span class=\"shield\">shielded</span>" } else { "" };
        coin_chips.push_str(&format!(
            "<span class=\"biz-asset{}\">{}{}</span>",
            if a.shielded { " sh" } else { "" },
            esc_html(a.sym),
            badge
        ));
    }
    let body = format!(
        r##"{css}
<section class="biz-hero">
  <span class="biz-eyebrow">{shield_i} For merchants</span>
  <h1>Sell in the Blockle wallet for crypto</h1>
  <p class="biz-lede">Open a merchant store in a minute. Price your products in plain dollars — customers pay you in crypto straight from their Blockle wallet, and the live amount is always resolved on our server from the price you set. You hold the keys; Blockle never takes custody.</p>
  <div class="biz-cta">
    <a class="btn primary" href="#start">Create your store</a>
    <a class="btn" href="/business/directory">{globe_i} Browse the marketplace</a>
    <a class="btn" href="/business/admin">Open admin console</a>
  </div>
  <div class="biz-hero-stats">
    <div class="hs"><b>{fee_pct}%</b><span>Flat fee · you keep {keep_pct}%</span></div>
    <div class="hs"><b>{n_coins}</b><span>Coins accepted</span></div>
    <div class="hs"><b>{n_shielded}</b><span>Private / shielded</span></div>
    <div class="hs"><b>$0</b><span>Setup · monthly · custody</span></div>
  </div>
</section>

<div class="biz-benefits">
  <div class="biz-benefit"><div class="biz-bicon">{shield_i}</div><b>Non-custodial</b><p>Payments land directly at your own receiving address for each coin. Blockle never touches your funds — no card networks, no chargebacks.</p></div>
  <div class="biz-benefit"><div class="biz-bicon">{coin_i}</div><b>USD pricing, live conversion</b><p>You price in dollars. We convert to each coin at the live server-side rate at checkout, so you never hand-edit crypto amounts.</p></div>
  <div class="biz-benefit sh"><div class="biz-bicon">{lock_i}</div><b>Private by default</b><p>Accept shielded coins — ZKAS, Zcash and shielded BLOCK — so customers can pay you confidentially.</p></div>
  <div class="biz-benefit"><div class="biz-bicon">{bolt_i}</div><b>Flat {fee_pct}% fee</b><p>One simple platform fee of {fee_pct}% — no monthly cost, no setup fee, no surprises. You keep {keep_pct}% of every sale.</p></div>
</div>

<h2>What you'll earn per sale</h2>
<div class="biz-calc" id="calc">
  <div class="clabel">A product priced at</div>
  <div class="cinput"><span>$</span><input id="calc-usd" type="number" min="0" step="1" value="100" inputmode="decimal" aria-label="Product price in USD"></div>
  <div class="cbreak">
    <div class="crow"><span class="k">Customer pays (in crypto, live rate)</span><span class="v" id="calc-gross">$100.00</span></div>
    <div class="crow"><span class="k">Blockle fee ({fee_pct}%)</span><span class="v" id="calc-fee">−$10.00</span></div>
    <div class="crow keep"><span class="k">You keep</span><span class="v" id="calc-keep">$90.00</span></div>
  </div>
  <p class="cnote">The fee is a flat {fee_pct}% — there is no monthly charge, setup fee or per-transaction card cost. Funds settle to your own wallet; you never hand custody to Blockle.</p>
</div>

<h2>How it works</h2>
<div class="biz-flow">
  <div class="fstep"><b>Create your store</b><p>Name it, list products with USD prices, and add a receiving address for each coin you accept.</p></div>
  <div class="fstep"><b>Share it</b><p>Get a public store page and a QR code, button and link to put on your site, socials or packaging.</p></div>
  <div class="fstep"><b>Get paid in crypto</b><p>Customers pay the live crypto amount straight to your address — you custody it from the first second.</p></div>
  <div class="fstep"><b>Cash out</b><p>Swap it in your Blockle wallet, or withdraw to an exchange to convert to fiat whenever you like.</p></div>
</div>

<h2>Coins you can accept</h2>
<div class="biz-row" style="margin:.4rem 0 1.2rem">{coin_chips}</div>

<h2 id="start">Create your store</h2>
<p class="sub" style="margin:-.4rem 0 .4rem">Free to open — you'll get an admin token to manage it. Keep that token safe; it's the only key to your store.</p>
<form class="biz-form biz-formcard" id="signup" style="margin-top:1rem">
  <div class="biz-field"><label for="su-name">Business name</label>
    <input class="biz-input" id="su-name" maxlength="80" autocomplete="organization" required></div>
  <div class="biz-field"><label for="su-desc">Short description <span class="hint">(optional)</span></label>
    <textarea class="biz-ta" id="su-desc" maxlength="600"></textarea></div>

  <div class="biz-field"><label>Are you a cannabis company?</label>
    <div class="biz-radio">
      <label><input type="radio" name="su-cannabis" value="no" checked> No</label>
      <label><input type="radio" name="su-cannabis" value="yes"> Yes</label>
    </div>
    <span class="hint">Cannabis businesses may accept shielded coins only and must be licensed in a US state where cannabis is legal.</span>
  </div>

  <div class="biz-field" id="su-state-field" hidden><label for="su-state">US state your cannabis business is based in</label>
    <select class="biz-sel" id="su-state"></select></div>

  <div class="biz-field" id="su-medical-field" hidden>
    <label class="biz-terms" style="gap:.5rem"><input type="checkbox" id="su-medical"> We serve medical cannabis patients (list our store as a medical dispensary)</label>
    <span class="hint">Shows a “Medical” badge and filter in the marketplace. This is your own declaration — Blockle is a platform that connects customers to dispensaries; it holds no cannabis license and does not verify this.</span></div>

  <div class="biz-field"><label>Coins to accept</label>
    <div class="biz-coins" id="su-coins"></div>
    <span class="hint">Shielded coins are marked. A cannabis store is limited to shielded coins.</span></div>

  <div class="biz-field"><label>Receiving addresses</label>
    <div class="biz-addrs" id="su-addrs"></div>
    <span class="hint">Give one address per coin you accept — payments go straight here.</span></div>

  <div class="biz-field"><label for="su-email">Contact email <span class="hint">(optional, private — never shown publicly)</span></label>
    <input class="biz-input" id="su-email" type="email" maxlength="120" autocomplete="email"></div>

  <div class="biz-field"><label>Pricing plan <span class="hint">— you can switch anytime in your admin console</span></label>
    <div class="biz-plan" id="su-plan">
      <label class="biz-terms" style="gap:.45rem" id="su-plan-rev-wrap"><input type="radio" name="su-plan" value="rev" checked> <span id="su-plan-rev"></span></label>
      <label class="biz-terms" style="gap:.45rem" id="su-plan-sub-wrap"><input type="radio" name="su-plan" value="sub"> <span id="su-plan-sub"></span></label>
    </div>
    <span class="hint" id="su-plan-hint"></span></div>

  <label class="biz-terms"><input type="checkbox" id="su-license"><span id="su-license-text"></span></label>
  <label class="biz-terms"><input type="checkbox" id="su-terms"><span id="su-terms-text"></span></label>

  <div class="biz-row"><button class="btn primary" type="submit">Create store</button><span class="biz-err" id="su-err"></span></div>
</form>

<div id="su-done" hidden></div>

<p class="sub" style="margin-top:1.6rem">Already have a store? <a href="/business/admin">Open your admin console →</a> &nbsp;·&nbsp; <a href="/business/directory">Browse the marketplace →</a></p>
<script type="application/json" id="biz-cfg">{cfg}</script>
<script>{calc_js}</script>
<script>{js}</script>"##,
        css = BIZ_PORTAL_CSS,
        cfg = biz_config_blob(),
        js = SIGNUP_JS,
        calc_js = BIZ_CALC_JS,
        shield_i = icon("shield"),
        globe_i = icon("globe"),
        coin_i = icon("coin"),
        lock_i = icon("lock"),
        bolt_i = icon("bolt"),
        keep_pct = keep_pct,
    );
    page_shell_seo(
        "Business — sell in the Blockle wallet for crypto",
        "Open a Blockle merchant store: list products in USD and accept crypto payments (including shielded ZKAS, Zcash and BLOCK) non-custodially, with server-side live price conversion and a flat 10% fee.",
        "/business",
        "",
        body,
    )
}

/// Public, browsable marketplace directory. A no-auth shell that renders live
/// from the read-only `/api/market/{categories,stores}` endpoints client-side —
/// the same published-store data the in-wallet marketplace consumes. No secrets
/// are ever present (the API view omits tokens, verify ids, emails, addresses).
fn page_business_directory() -> String {
    let body = format!(
        r#"{css}
<section class="biz-hero">
  <span class="biz-eyebrow">{globe_i} Marketplace</span>
  <h1>Shops that take crypto</h1>
  <p class="biz-lede">Every store here is a Blockle merchant you can pay in crypto straight from your wallet — prices in dollars, converted live at checkout. Browse by category, find delivery or pickup near you, and pay without handing custody to anyone.</p>
  <div class="biz-cta">
    <a class="btn primary" href="/business">Open your own store</a>
    <a class="btn" href="/wallet">Get the Blockle wallet</a>
  </div>
</section>

<div class="biz-searchbar">
  <input class="biz-input grow" id="dir-q" type="search" placeholder="Search by name, city or state…" autocomplete="off" aria-label="Search stores">
  <label class="biz-chip" id="dir-delivery"><input type="checkbox" style="display:none">{truck}Delivery</label>
  <label class="biz-chip" id="dir-pickup"><input type="checkbox" style="display:none">{bag}Pickup</label>
  <label class="biz-chip" id="dir-medical"><input type="checkbox" style="display:none">{heart}Medical</label>
  <label class="biz-chip" id="dir-shield"><input type="checkbox" style="display:none">{lock_i}Shielded pay</label>
</div>
<div class="biz-filterchips" id="dir-cats"></div>

<p class="sub" id="dir-count" style="margin:.2rem 0 .4rem" aria-live="polite">Loading stores…</p>
<div class="biz-dir" id="dir-grid"></div>
<div id="dir-empty" hidden><div class="biz-empty"><b>No stores match yet.</b><br>Try clearing a filter — or <a href="/business">open the first store in this category</a>.</div></div>

<p class="sub" style="margin-top:1.8rem">Run a business? <a href="/business">Sell in the Blockle wallet for crypto →</a></p>
<script>{js}</script>"#,
        css = BIZ_PORTAL_CSS,
        js = BIZ_DIR_JS,
        globe_i = icon("globe"),
        lock_i = icon("lock"),
        truck = icon("money-bag"),
        bag = icon("gift"),
        heart = icon("heart"),
    );
    page_shell_seo(
        "Marketplace — shops that take crypto",
        "Browse Blockle merchant stores that accept crypto payments, including shielded coins, with delivery or pickup. Prices in USD, converted live; non-custodial checkout.",
        "/business/directory",
        "",
        body,
    )
}

/// Client renderer for the public marketplace directory. Fetches the read-only
/// market API and filters in the browser; it never computes a price or reaches
/// any authed endpoint.
const BIZ_DIR_JS: &str = r#"
(function(){
  function esc(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
  function el(id){return document.getElementById(id);}
  var STORES=[], CATLABEL={}, cat='', q='';
  var fDelivery=false, fPickup=false, fShield=false, fMedical=false;

  function storeCard(s){
    var acc=(s.acceptedAssets||[]); var sh=(s.shieldedAssets||[]);
    var tags='';
    if(s.medical) tags+='<span class="biz-tag" style="color:#2a9d8f;border-color:rgba(42,157,143,.5)">Medical</span>';
    if(s.delivery) tags+='<span class="biz-tag">Delivery</span>';
    if(s.pickup) tags+='<span class="biz-tag">Pickup</span>';
    acc.slice(0,4).forEach(function(a){ var isSh=sh.indexOf(a)>=0; tags+='<span class="biz-tag'+(isSh?' acc':'')+'">'+esc(a)+'</span>'; });
    if(acc.length>4) tags+='<span class="biz-tag">+'+(acc.length-4)+'</span>';
    if(sh.length) tags+='<span class="biz-tag acc">shielded</span>';
    var place=[]; if(s.city) place.push(esc(s.city)); if(s.state) place.push(esc(s.state));
    var meta='';
    if(place.length) meta+='<span>'+place.join(', ')+'</span>';
    if(s.delivery && s.deliveryRadiusMi) meta+='<span>'+esc(String(s.deliveryRadiusMi))+' mi radius</span>';
    if(s.delivery && s.deliveryZones && s.deliveryZones.length){
      var zl=s.deliveryZones.slice(0,4).map(function(z){return esc(z);}).join(', ');
      if(s.deliveryZones.length>4) zl+=' +'+(s.deliveryZones.length-4)+' more';
      meta+='<span>Delivers to '+zl+'</span>';
    }
    if(s.hours) meta+='<span>'+esc(s.hours)+'</span>';
    var lbl=CATLABEL[s.category]||s.category||'Store';
    return '<a class="biz-store" href="'+esc(s.storeUrl)+'">'+
      '<span class="scat">'+esc(lbl)+'</span>'+
      '<span class="sname">'+esc(s.name)+'</span>'+
      (meta?('<span class="smeta">'+meta+'</span>'):'')+
      '<span class="sfoot">'+tags+'</span></a>';
  }
  function matches(s){
    if(cat && s.category!==cat) return false;
    if(fDelivery && !s.delivery) return false;
    if(fPickup && !s.pickup) return false;
    if(fMedical && !s.medical) return false;
    if(fShield && !((s.shieldedAssets||[]).length)) return false;
    if(q){
      var hay=((s.name||'')+' '+(s.city||'')+' '+(s.state||'')).toLowerCase();
      if(hay.indexOf(q)<0) return false;
    }
    return true;
  }
  function render(){
    var grid=el('dir-grid'), rows=STORES.filter(matches);
    grid.innerHTML=rows.map(storeCard).join('');
    el('dir-empty').hidden=rows.length>0;
    var c=el('dir-count');
    c.textContent=rows.length+(rows.length===1?' store':' stores')+(cat?(' in '+(CATLABEL[cat]||cat)):'');
  }
  function renderCats(cats){
    var box=el('dir-cats');
    var total=cats.reduce(function(n,c){return n+(c.count||0);},0);
    var html='<span class="biz-chip'+(cat===''?' on':'')+'" data-cat="">All <span class="ct">'+total+'</span></span>';
    cats.forEach(function(c){
      if(!c.count) return; // hide empty categories to keep the bar honest
      html+='<span class="biz-chip'+(cat===c.key?' on':'')+'" data-cat="'+esc(c.key)+'">'+esc(c.label)+' <span class="ct">'+c.count+'</span></span>';
    });
    box.innerHTML=html;
    box.querySelectorAll('.biz-chip').forEach(function(ch){
      ch.addEventListener('click',function(){ cat=ch.getAttribute('data-cat')||'';
        box.querySelectorAll('.biz-chip').forEach(function(x){x.classList.remove('on');}); ch.classList.add('on'); render(); });
    });
  }
  function toggle(id,set){
    var ch=el(id); if(!ch) return;
    ch.addEventListener('click',function(e){ e.preventDefault(); ch.classList.toggle('on'); set(ch.classList.contains('on')); render(); });
  }
  toggle('dir-delivery',function(v){fDelivery=v;});
  toggle('dir-pickup',function(v){fPickup=v;});
  toggle('dir-medical',function(v){fMedical=v;});
  toggle('dir-shield',function(v){fShield=v;});
  var qi=el('dir-q'); if(qi) qi.addEventListener('input',function(){ q=qi.value.trim().toLowerCase(); render(); });

  fetch('/api/market/categories').then(function(r){return r.json();}).then(function(j){
    (j.categories||[]).forEach(function(c){ CATLABEL[c.key]=c.label; });
    renderCats(j.categories||[]);
  }).catch(function(){});
  fetch('/api/market/stores').then(function(r){return r.json();}).then(function(j){
    STORES=j.stores||[]; render();
  }).catch(function(){ el('dir-count').textContent='Could not load stores right now — please try again shortly.'; });
})();
"#;

// Live payout calculator on the landing page. Pure client math — no network,
// no price feed; it only illustrates the flat platform fee split on a USD price.
const BIZ_CALC_JS: &str = r#"
(function(){
  var feeBps=1000; try{ feeBps=JSON.parse(document.getElementById('biz-cfg').textContent).feeBps||1000; }catch(e){}
  var inp=document.getElementById('calc-usd'); if(!inp) return;
  function money(n){ return '$'+(isFinite(n)?n:0).toLocaleString(undefined,{minimumFractionDigits:2,maximumFractionDigits:2}); }
  function g(id){return document.getElementById(id);}
  function recalc(){
    var usd=parseFloat(inp.value); if(!isFinite(usd)||usd<0) usd=0;
    var fee=usd*feeBps/10000; var keep=usd-fee;
    g('calc-gross').textContent=money(usd);
    g('calc-fee').textContent='−'+money(fee);
    g('calc-keep').textContent=money(keep);
  }
  inp.addEventListener('input',recalc); recalc();
})();
"#;

const SIGNUP_JS: &str = r#"
(function(){
  var CFG; try{ CFG=JSON.parse(document.getElementById('biz-cfg').textContent); }catch(e){ return; }
  var feePct = Math.round((CFG.feeBps||0)/100);
  function esc(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
  function el(id){return document.getElementById(id);}
  function isCannabis(){ var r=document.querySelector('input[name="su-cannabis"]:checked'); return r&&r.value==='yes'; }

  // State dropdown.
  var stateSel=el('su-state');
  stateSel.innerHTML='<option value="">Select a state…</option>'+CFG.states.map(function(s){return '<option value="'+esc(s.code)+'">'+esc(s.name)+'</option>';}).join('');

  // Coin checkboxes.
  var coinsBox=el('su-coins');
  coinsBox.innerHTML=CFG.assets.map(function(a){
    return '<label class="biz-coin" data-sym="'+esc(a.symbol)+'" data-sh="'+(a.shielded?'1':'0')+'">'+
      '<input type="checkbox" class="su-coin" value="'+esc(a.symbol)+'">'+
      '<span class="csym">'+esc(a.symbol)+'</span>'+
      (a.shielded?'<span class="shield">shielded</span>':'')+'</label>';
  }).join('');

  var addrsBox=el('su-addrs');
  function selectedCoins(){ return Array.prototype.slice.call(document.querySelectorAll('.su-coin:checked')).map(function(c){return c.value;}); }
  function renderAddrs(){
    var sel=selectedCoins();
    var existing={};
    addrsBox.querySelectorAll('input[data-addr]').forEach(function(i){ existing[i.getAttribute('data-addr')]=i.value; });
    addrsBox.innerHTML=sel.map(function(sym){
      var a=CFG.assets.filter(function(x){return x.symbol===sym;})[0]||{};
      return '<div class="biz-field"><label>'+esc(sym)+' receiving address'+(a.shielded?' <span class="shield">shielded</span>':'')+'</label>'+
        '<input class="biz-input" data-addr="'+esc(sym)+'" maxlength="120" placeholder="'+esc(sym)+' address" value="'+esc(existing[sym]||'')+'"></div>';
    }).join('');
    if(!sel.length){ addrsBox.innerHTML='<span class="hint">Pick at least one coin above.</span>'; }
  }

  function applyCannabis(){
    var can=isCannabis();
    el('su-state-field').hidden=!can;
    el('su-medical-field').hidden=!can;
    if(!can){ el('su-medical').checked=false; }
    document.querySelectorAll('#su-coins .biz-coin').forEach(function(lbl){
      var sh=lbl.getAttribute('data-sh')==='1';
      var cb=lbl.querySelector('input');
      if(can && !sh){ cb.checked=false; cb.disabled=true; lbl.classList.add('disabled'); }
      else { cb.disabled=false; lbl.classList.remove('disabled'); }
      lbl.classList.toggle('sel', cb.checked);
    });
    renderAddrs();
    syncTerms();
  }
  function stateOutlawed(){ return isCannabis() && (CFG.pctOutlawedStates||[]).indexOf(stateSel.value||'')>=0; }
  function syncPlan(){
    var sub=CFG.subUsdPerMonth||100;
    el('su-plan-rev').innerHTML=feePct+'% per sale <span class="hint">· no monthly fee</span>';
    el('su-plan-sub').innerHTML='$'+sub+'/month <span class="hint">· 0% per sale</span>';
    var revWrap=el('su-plan-rev-wrap'); var revRadio=revWrap.querySelector('input'); var subRadio=el('su-plan-sub-wrap').querySelector('input');
    if(stateOutlawed()){
      revRadio.disabled=true; revRadio.checked=false; subRadio.checked=true; revWrap.classList.add('disabled');
      var st=stateSel.options[stateSel.selectedIndex]; var sn=(st&&st.value)?st.text:'your state';
      el('su-plan-hint').textContent='A percentage fee isn’t permitted in '+sn+', so the $'+sub+'/month plan is required there.';
    } else {
      revRadio.disabled=false; revWrap.classList.remove('disabled');
      el('su-plan-hint').innerHTML='Pick '+feePct+'% per sale or a flat $'+sub+'/month (0% per sale) — switch anytime. <a href="/business/terms#pricing" target="_blank" rel="noopener">Pricing details →</a>';
    }
  }
  function selectedPlan(){ var r=document.querySelector('input[name="su-plan"]:checked'); return (r&&r.value)||'rev'; }
  function syncLicense(){
    el('su-license-text').innerHTML = isCannabis()
      ? 'I confirm my business holds a valid cannabis license to operate in the state selected above, and every other license required to sell what I list. <b>Checking this takes my store live in the marketplace now.</b>'
      : 'I confirm my business holds every license required to sell what I list. <b>Checking this takes my store live in the marketplace now.</b>';
  }
  function termsLink(label,anchor,ver){ return '<a href="/business/terms#'+anchor+'" target="_blank" rel="noopener">'+label+'</a> (<span class="mono">'+esc(ver)+'</span>)'; }
  function syncTerms(){
    var t=el('su-terms-text'); var can=isCannabis();
    if(can){
      var st=stateSel.options[stateSel.selectedIndex]; var sn=(st&&st.value)?st.text:'my state';
      t.innerHTML='I certify my business is a licensed cannabis business operating lawfully in <b>'+esc(sn)+'</b>, that all buyers will be age-verified (21+) as that state requires, and I agree to the '+termsLink('Blockle Cannabis Merchant Terms &amp; Agreements','cannabis',CFG.cannabisTermsVersion)+', including the pricing plan I chose above.';
    } else {
      t.innerHTML='I agree to the '+termsLink('Blockle Business Merchant Terms','standard',CFG.standardTermsVersion)+', accept the pricing plan I chose above, and confirm I am authorized to operate this business and will comply with all applicable laws.';
    }
    syncPlan(); syncLicense();
  }

  coinsBox.addEventListener('change',function(e){ if(e.target&&e.target.classList.contains('su-coin')){ var lbl=e.target.closest('.biz-coin'); if(lbl) lbl.classList.toggle('sel',e.target.checked); renderAddrs(); } });
  document.querySelectorAll('input[name="su-cannabis"]').forEach(function(r){ r.addEventListener('change',applyCannabis); });
  stateSel.addEventListener('change',syncTerms);
  applyCannabis();

  el('signup').addEventListener('submit',function(e){
    e.preventDefault();
    var err=el('su-err'); err.textContent='';
    var accept=selectedCoins();
    if(!accept.length){ err.textContent='Choose at least one coin to accept.'; return; }
    var addresses={};
    addrsBox.querySelectorAll('input[data-addr]').forEach(function(i){ addresses[i.getAttribute('data-addr')]=i.value.trim(); });
    if(!el('su-terms').checked){ err.textContent='Please accept the merchant terms.'; return; }
    var payload={
      name:el('su-name').value,
      description:el('su-desc').value,
      cannabis:isCannabis(),
      medical:isCannabis() && el('su-medical').checked,
      state:isCannabis()?stateSel.value:'',
      acceptTerms:true,
      plan:selectedPlan(),
      licenseConfirmed:el('su-license').checked,
      accept:accept,
      addresses:addresses,
      email:el('su-email').value
    };
    fetch('/api/business/signup',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(payload)})
      .then(function(r){return r.json().then(function(j){return {ok:r.ok,j:j};});})
      .then(function(res){
        if(!res.ok){ err.textContent=(res.j&&res.j.error)||'Sign-up failed.'; return; }
        var j=res.j;
        el('signup').style.display='none';
        var d=el('su-done'); d.hidden=false;
        d.innerHTML='<h2>Your store is live</h2>'+
          '<p>Public store page: <a href="'+esc(j.storeUrl)+'">'+esc(location.origin+j.storeUrl)+'</a></p>'+
          '<div class="biz-warn"><b>Save your admin token now — it is shown only once.</b> It is the only key to edit your store; Blockle cannot recover it for you.</div>'+
          '<div class="biz-field" style="margin-top:.8rem"><label>Merchant ID</label><div class="biz-token">'+esc(j.merchantId)+'</div></div>'+
          '<div class="biz-field" style="margin-top:.6rem"><label>Admin token</label><div class="biz-token">'+esc(j.adminToken)+'</div></div>'+
          '<div class="biz-row" style="margin-top:.9rem"><button class="btn primary" id="su-copy" type="button">Copy ID + token</button>'+
          '<a class="btn" href="/business/admin">Go to admin console →</a></div>';
        var btn=el('su-copy');
        if(btn) btn.addEventListener('click',function(){ try{ navigator.clipboard.writeText('merchantId: '+j.merchantId+'\nadminToken: '+j.adminToken); btn.textContent='Copied'; }catch(e){} });
      })
      .catch(function(){ err.textContent='Network error — please try again.'; });
  });
})();
"#;

/// Gated admin console. The HTML is a shell; it holds nothing until the
/// merchant presents their id + admin token to the authed POST endpoints.
fn page_business_admin() -> String {
    let body = format!(
        r#"{css}
<h1>Store admin</h1>
<p class="biz-lede">Sign in with the merchant ID and admin token you saved at sign-up to edit your store. Everything here is gated by that token — Blockle keeps no password and cannot recover a lost token.</p>

<form class="biz-form" id="auth" style="max-width:520px">
  <div class="biz-field"><label for="ad-id">Merchant ID</label><input class="biz-input" id="ad-id" autocomplete="off" required></div>
  <div class="biz-field"><label for="ad-token">Admin token</label><input class="biz-input" id="ad-token" type="password" autocomplete="off" required></div>
  <div class="biz-row"><button class="btn primary" type="submit">Sign in</button><span class="biz-err" id="ad-err"></span></div>
</form>

<div id="ad-app" hidden></div>
<script type="application/json" id="biz-cfg">{cfg}</script>
<script src="https://cdnjs.cloudflare.com/ajax/libs/qrcode-generator/1.4.4/qrcode.min.js" crossorigin="anonymous" referrerpolicy="no-referrer"></script>
<script>{js}</script>"#,
        css = BIZ_PORTAL_CSS,
        cfg = biz_config_blob(),
        js = ADMIN_JS,
    );
    page_shell_seo(
        "Store admin — Blockle Business",
        "Gated admin console for a Blockle merchant store: edit products, USD prices, accepted coins and receiving addresses.",
        "",
        "",
        body,
    )
}

const ADMIN_JS: &str = r#"
(function(){
  var CFG; try{ CFG=JSON.parse(document.getElementById('biz-cfg').textContent); }catch(e){ CFG={assets:[],states:[],feeBps:1000}; }
  var feePct=Math.round((CFG.feeBps||0)/100);
  var M=null, CRED=null;
  function esc(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
  function el(id){return document.getElementById(id);}
  function post(path,payload){
    return fetch(path,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(payload)})
      .then(function(r){return r.json().then(function(j){return {ok:r.ok,j:j};});});
  }
  el('auth').addEventListener('submit',function(e){
    e.preventDefault();
    var err=el('ad-err'); err.textContent='';
    var cred={merchantId:el('ad-id').value.trim(), token:el('ad-token').value.trim()};
    post('/api/business/admin/load',cred).then(function(res){
      if(!res.ok){ err.textContent=(res.j&&res.j.error)||'Sign-in failed.'; return; }
      CRED=cred; M=res.j.merchant; el('auth').style.display='none'; el('ad-app').hidden=false; renderApp();
    }).catch(function(){ err.textContent='Network error.'; });
  });

  function prodRow(p){
    p=p||{name:'',description:'',image:'',usd:''};
    return '<div class="biz-editrow"><div class="fields">'+
      '<div class="biz-field"><label>Product name</label><input class="biz-input p-name" maxlength="80" value="'+esc(p.name)+'"></div>'+
      '<div class="biz-field"><label>Price (USD)</label><input class="biz-input p-usd" type="number" min="0" step="0.01" value="'+esc(p.usd)+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><label>Description</label><input class="biz-input p-desc" maxlength="300" value="'+esc(p.description)+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><label>Image URL <span class="hint">(http/https, optional)</span></label><input class="biz-input p-img" maxlength="2048" placeholder="https://…" value="'+esc(p.image)+'"></div>'+
      '</div><div><button class="btn sm p-del" type="button" aria-label="Remove product">Remove</button></div></div>';
  }
  // One editable location row. `can` = cannabis (state is locked to compliance state).
  function locRow(l, can, compState){
    l=l||{label:'',address:'',city:'',state:'',lat:null,lng:null,deliveryRadiusMi:0,deliveryZones:[],delivery:false,pickup:false,hours:''};
    var st = can ? (compState||'') : (l.state||'');
    var zones=(l.deliveryZones||[]).join(', ');
    return '<div class="biz-editrow biz-locrow"><div class="fields">'+
      '<input type="hidden" class="l-id" value="'+esc(l.id||'')+'">'+
      '<div class="biz-field"><label>Label <span class="hint">(e.g. Downtown)</span></label><input class="biz-input l-label" maxlength="60" value="'+esc(l.label||'')+'"></div>'+
      '<div class="biz-field"><label>City</label><input class="biz-input l-city" maxlength="80" value="'+esc(l.city||'')+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><label>Address <span class="hint">(shown on your listing)</span></label><input class="biz-input l-address" maxlength="200" value="'+esc(l.address||'')+'"></div>'+
      '<div class="biz-field"><label>State</label><input class="biz-input l-state" maxlength="2" placeholder="MN" value="'+esc(st)+'"'+(can?' disabled':'')+'></div>'+
      '<div class="biz-field"><label>Coverage radius (mi) <span class="hint">(optional)</span></label><input class="biz-input l-radius" type="number" min="0" step="1" placeholder="0" value="'+esc(l.deliveryRadiusMi||0)+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><label>Delivery zones <span class="hint">(optional — towns, neighborhoods/districts, or ZIP codes)</span></label>'+
        '<textarea class="biz-input l-zones" rows="2" placeholder="Minneapolis, St. Paul, Northeast, 55101, 554">'+esc(zones)+'</textarea>'+
        '<span class="hint">Comma- or line-separated. A customer is covered if their town or ZIP matches here <b>or</b> falls within your radius. A ZIP prefix like “554” covers 554xx. Leave blank to use the radius alone.</span></div>'+
      '<div class="biz-field"><label>Latitude</label><input class="biz-input l-lat" type="number" step="any" placeholder="44.98" value="'+esc(l.lat==null?'':l.lat)+'"></div>'+
      '<div class="biz-field"><label>Longitude</label><input class="biz-input l-lng" type="number" step="any" placeholder="-93.26" value="'+esc(l.lng==null?'':l.lng)+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><label>Hours <span class="hint">(optional)</span></label><input class="biz-input l-hours" maxlength="120" value="'+esc(l.hours||'')+'"></div>'+
      '<div class="biz-field" style="grid-column:1/-1"><div class="biz-row">'+
        // Delivery and pickup are per-location merchant choices for every store,
        // cannabis included (licensed MN retailers may offer delivery).
        '<label class="biz-terms" style="gap:.35rem"><input type="checkbox" class="l-delivery"'+(l.delivery?' checked':'')+'> Delivery</label>'+
        '<label class="biz-terms" style="gap:.35rem"><input type="checkbox" class="l-pickup"'+(l.pickup?' checked':'')+'> Pickup</label>'+
      '</div></div>'+
      '</div><div><button class="btn sm l-del" type="button" aria-label="Remove location">Remove</button></div></div>';
  }
  function renderApp(){
    var can=!!M.cannabis;
    var accepted=M.accept||[];
    var addrs=M.addresses||{};
    var h='<div class="biz-hdr"><h2 style="margin:0;border:0;padding:0">'+esc(M.name)+'</h2>'+
      '<span class="mode">'+(can?('Cannabis · '+esc(M.stateName||M.state)):'Standard')+'</span>'+
      '<span class="mode">flat '+feePct+'% fee</span></div>'+
      '<p class="sub">Public store: <a href="'+esc(M.storeUrl)+'" target="_blank" rel="noopener">'+esc(location.origin+M.storeUrl)+'</a></p>'+
      '<div class="biz-row" style="margin:.2rem 0 .4rem">'+
        '<a class="btn sm" href="'+esc(M.storeUrl)+'" target="_blank" rel="noopener">View store</a>'+
        '<a class="btn sm" href="/business/directory" target="_blank" rel="noopener">Browse marketplace</a>'+
        '<button class="btn sm" id="ad-signout" type="button">Sign out</button>'+
      '</div>'+
      '<div id="health"></div>'+
      '<div id="orders"></div>';
    if(can){ h+='<div class="biz-warn">This is a licensed cannabis store (terms <span class="mono">'+esc(M.termsVersion)+'</span>). It can accept shielded coins only; the compliance details set at sign-up cannot be changed here.</div>'; }
    h+='<h2>Store details</h2>'+
      '<form id="store-form" class="biz-form" style="max-width:660px">'+
      '<div class="biz-field"><label>Business name</label><input class="biz-input" id="f-name" maxlength="80" value="'+esc(M.name)+'" required></div>'+
      '<div class="biz-field"><label>Description</label><textarea class="biz-ta" id="f-desc" maxlength="600">'+esc(M.description)+'</textarea></div>'+
      '<div class="biz-field"><label>Coins to accept</label><div class="biz-coins" id="f-coins"></div>'+
        '<span class="hint">'+(can?'Shielded coins only.':'Choose any supported coin.')+'</span></div>'+
      '<div class="biz-field"><label>Receiving addresses</label><div class="biz-addrs" id="f-addrs"></div></div>'+
      '<div class="biz-field"><label>Contact email (private)</label><input class="biz-input" id="f-email" type="email" maxlength="120" value="'+esc(M.contactEmail)+'"></div>'+
      // ---- directory / marketplace listing fields ----
      '<h3 style="margin:.6rem 0 0">Marketplace listing</h3>'+
      '<p class="hint" style="margin:0 0 .2rem">These control how your store appears in the Blockle in-wallet marketplace once you go live (below).</p>'+
      '<div class="biz-field"><label>Category</label>'+
        (can
          ? '<input class="biz-input" id="f-cat" value="Cannabis" disabled><span class="hint">Cannabis stores are always listed under Cannabis.</span>'
          : '<select class="biz-sel" id="f-cat">'+catOptions(M.category)+'</select>')+'</div>'+
      (can?('<div class="biz-field"><label class="biz-terms" style="gap:.5rem"><input type="checkbox" id="f-medical"'+(M.medical?' checked':'')+'> Medical dispensary (serves medical cannabis patients)</label>'+
        '<span class="hint">Adds a “Medical” badge + marketplace filter. Your own declaration — Blockle connects customers to dispensaries and does not verify or hold licenses.</span></div>'):'')+
      '<div class="biz-field"><label>Website <span class="hint">(http/https — where you paste a Promote embed to verify)</span></label>'+
        '<input class="biz-input" id="f-website" maxlength="2048" placeholder="http://yourstore.example" value="'+esc(M.website||'')+'"></div>'+
      '<h3 style="margin:.6rem 0 0">Locations</h3>'+
      '<p class="hint" style="margin:0 0 .4rem">Add each storefront or service area. The in-wallet marketplace shows one listing per location, matched by coordinates + coverage radius. We do not look up your address for you — enter your coordinates.'+(can?(' Cannabis locations are all in your licensed state ('+esc(M.state||'')+').'):'')+'</p>'+
      '<div id="loc-list"></div>'+
      '<div class="biz-row"><button class="btn" id="add-loc" type="button">+ Add location</button></div>'+
      '</form>'+
      '<h2>Products</h2><div class="biz-prodlist" id="prodlist"></div>'+
      '<div class="biz-row"><button class="btn" id="add-prod" type="button">+ Add product</button></div>'+
      '<div class="biz-stickybar"><button class="btn primary" id="save" type="button">Save store</button>'+
      '<a class="btn sm" href="'+esc(M.storeUrl)+'" target="_blank" rel="noopener">Preview</a>'+
      '<span class="biz-ok" id="save-ok"></span><span class="biz-err" id="save-err"></span></div>'+
      '<div id="golive"></div>'+
      '<div id="promote"></div>';
    el('ad-app').innerHTML=h;
    var so=el('ad-signout'); if(so){ so.addEventListener('click',function(){ location.reload(); }); }

    var coinsBox=el('f-coins');
    coinsBox.innerHTML=CFG.assets.filter(function(a){ return can? a.shielded : true; }).map(function(a){
      var on=accepted.indexOf(a.symbol)>=0;
      return '<label class="biz-coin'+(on?' sel':'')+'" data-sym="'+esc(a.symbol)+'">'+
        '<input type="checkbox" class="f-coin" value="'+esc(a.symbol)+'"'+(on?' checked':'')+'>'+
        '<span class="csym">'+esc(a.symbol)+'</span>'+(a.shielded?'<span class="shield">shielded</span>':'')+'</label>';
    }).join('');
    var addrsBox=el('f-addrs');
    function selected(){ return Array.prototype.slice.call(document.querySelectorAll('.f-coin:checked')).map(function(c){return c.value;}); }
    function renderAddrs(){
      var existing={};
      addrsBox.querySelectorAll('input[data-addr]').forEach(function(i){ existing[i.getAttribute('data-addr')]=i.value; });
      var sel=selected();
      addrsBox.innerHTML=sel.map(function(sym){
        var a=CFG.assets.filter(function(x){return x.symbol===sym;})[0]||{};
        var val=(sym in existing)?existing[sym]:(addrs[sym]||'');
        return '<div class="biz-field"><label>'+esc(sym)+' receiving address'+(a.shielded?' <span class="shield">shielded</span>':'')+'</label>'+
          '<input class="biz-input" data-addr="'+esc(sym)+'" maxlength="120" placeholder="'+esc(sym)+' address" value="'+esc(val)+'"></div>';
      }).join('');
      if(!sel.length){ addrsBox.innerHTML='<span class="hint">Pick at least one coin above.</span>'; }
    }
    coinsBox.addEventListener('change',function(e){ if(e.target&&e.target.classList.contains('f-coin')){ var lbl=e.target.closest('.biz-coin'); if(lbl) lbl.classList.toggle('sel',e.target.checked); renderAddrs(); } });
    renderAddrs();

    var list=el('prodlist');
    (M.products||[]).forEach(function(p){ var d=document.createElement('div'); d.innerHTML=prodRow(p); list.appendChild(d.firstChild); });
    if(!(M.products||[]).length){ var d=document.createElement('div'); d.innerHTML=prodRow(null); list.appendChild(d.firstChild); }
    el('add-prod').addEventListener('click',function(){ var d=document.createElement('div'); d.innerHTML=prodRow(null); list.appendChild(d.firstChild); });
    list.addEventListener('click',function(e){ if(e.target&&e.target.classList.contains('p-del')){ var row=e.target.closest('.biz-editrow'); if(row) row.remove(); } });

    // Locations list (multi-location). The admin JSON always includes at least
    // one location (the stored list, or a single derived default).
    var locBox=el('loc-list');
    function addLoc(l){ var d=document.createElement('div'); d.innerHTML=locRow(l,can,M.state); locBox.appendChild(d.firstChild); }
    (M.locations&&M.locations.length?M.locations:[null]).forEach(function(l){ addLoc(l); });
    el('add-loc').addEventListener('click',function(){ addLoc(null); });
    locBox.addEventListener('click',function(e){
      if(e.target&&e.target.classList.contains('l-del')){
        var row=e.target.closest('.biz-locrow'); if(!row) return;
        if(locBox.querySelectorAll('.biz-locrow').length>1){ row.remove(); }
        else { alert('A store needs at least one location.'); }
      }
    });

    el('save').addEventListener('click',doSave);
    renderHealth();
    renderPromote();
    renderGoLive();
    renderOrders();
  }

  // ---- store-health checklist -----------------------------------------------
  // A quick, honest readout of what a store still needs before it can sell.
  function renderHealth(){
    var box=el('health'); if(!box) return;
    var nProd=(M.products||[]).length;
    var accept=(M.accept||[]); var addrs=M.addresses||{};
    var haveAddrs=accept.length>0 && accept.every(function(s){ return (addrs[s]||'').trim(); });
    var items=[
      {ok:nProd>0, t:nProd>0?(nProd+' product'+(nProd===1?'':'s')+' listed'):'Add at least one product'},
      {ok:accept.length>0, t:accept.length>0?(accept.length+' coin'+(accept.length===1?'':'s')+' accepted'):'Choose a coin to accept'},
      {ok:haveAddrs, t:haveAddrs?'Receiving address set for every coin':'Add a receiving address for each coin'},
      {ok:!!(M.website||''), t:(M.website||'')?'Website set for verification':'Add your website to go live'},
      {ok:!!M.published, t:M.published?'Live in the marketplace':'Not live yet — verify your website below'}
    ];
    var done=items.filter(function(i){return i.ok;}).length;
    var h='<h2>Store health <span class="badge" style="margin-left:.5rem">'+done+'/'+items.length+'</span></h2>'+
      '<ul class="biz-check">'+items.map(function(i){
        return '<li class="'+(i.ok?'done':'')+'"><span class="ci">'+(i.ok?'✓':'')+'</span>'+esc(i.t)+'</li>';
      }).join('')+'</ul>';
    box.innerHTML=h;
  }

  // ---- orders dashboard ------------------------------------------------------
  // Loads the merchant's live order queue and lets them advance each order along
  // the server-enforced status machine. The buttons offered here mirror the
  // server's `order_transition_allowed`; the server re-checks every transition.
  var STATUS_LABEL={placed:'New',accepted:'Accepted',preparing:'Preparing',out_for_delivery:'Out for delivery',ready_for_pickup:'Ready for pickup',delivered:'Delivered',picked_up:'Picked up',cancelled:'Cancelled',refunded:'Refunded'};
  function nextStatuses(from,fulfilment){
    var d=fulfilment==='delivery', p=fulfilment==='pickup';
    switch(from){
      case 'placed': return ['accepted','cancelled'];
      case 'accepted': return ['preparing','cancelled'];
      case 'preparing': return (d?['out_for_delivery']:(p?['ready_for_pickup']:[])).concat(['cancelled']);
      case 'out_for_delivery': return ['delivered','cancelled'];
      case 'ready_for_pickup': return ['picked_up','cancelled'];
      case 'delivered': return ['refunded'];
      case 'picked_up': return ['refunded'];
      default: return [];
    }
  }
  function money(n){ return '$'+(isFinite(n)?n:0).toLocaleString(undefined,{minimumFractionDigits:2,maximumFractionDigits:2}); }
  function timeAgo(ts){
    if(!ts) return '';
    var s=Math.max(0,Math.floor(Date.now()/1000-ts));
    if(s<60) return 'just now';
    if(s<3600) return Math.floor(s/60)+'m ago';
    if(s<86400) return Math.floor(s/3600)+'h ago';
    return Math.floor(s/86400)+'d ago';
  }
  var ACTIVE={placed:1,accepted:1,preparing:1,out_for_delivery:1,ready_for_pickup:1};
  function orderCard(o){
    var items=(o.items||[]).map(function(i){
      return '<div><span class="q">'+esc(String(i.qty))+'×</span> '+esc(i.name)+' <span class="q">'+money(i.usdEach*i.qty)+'</span></div>';
    }).join('');
    var meta='';
    meta+='<span>'+esc(o.fulfilment||'')+'</span>';
    meta+='<span>'+timeAgo(o.createdAt)+'</span>';
    if(o.customer&&o.customer.address){ meta+='<span>→ '+esc(o.customer.label?o.customer.label+' · ':'')+esc(o.customer.address)+'</span>'; }
    var acts=nextStatuses(o.status,o.fulfilment).map(function(ns){
      var danger=(ns==='cancelled'||ns==='refunded');
      return '<button class="btn sm'+(danger?' danger':(ns==='accepted'||ns==='preparing'||ns==='out_for_delivery'||ns==='ready_for_pickup'||ns==='delivered'||ns==='picked_up'?' primary':''))+'" data-oid="'+esc(o.id)+'" data-ns="'+esc(ns)+'">'+esc(STATUS_LABEL[ns]||ns)+'</button>';
    }).join('');
    var driver=(o.fulfilment==='delivery'&&ACTIVE[o.status]&&o.driverToken)
      ? '<div class="ometa"><span>Driver link token: <span class="mono">'+esc(o.driverToken)+'</span></span></div>' : '';
    return '<div class="biz-order" data-oid="'+esc(o.id)+'">'+
      '<div class="ohead"><span class="ostatus s-'+esc(o.status)+'">'+esc(STATUS_LABEL[o.status]||o.status)+'</span>'+
      '<span class="oamt">'+esc(o.amountAsset||'')+' '+esc(o.asset||'')+' · '+money(o.subtotalUsd)+'</span></div>'+
      '<div class="oid">#'+esc(o.id)+(o.locationLabel?(' · '+esc(o.locationLabel)):'')+'</div>'+
      (items?('<div class="oitems">'+items+'</div>'):'')+
      '<div class="ometa">'+meta+'</div>'+driver+
      (acts?('<div class="oactions">'+acts+'</div>'):'')+'</div>';
  }
  function renderOrders(){
    var box=el('orders'); if(!box) return;
    box.innerHTML='<h2>Orders</h2><p class="sub" id="ord-status">Loading your orders…</p><div class="biz-stats" id="ord-stats" hidden></div><div class="biz-orders" id="ord-list"></div>';
    post('/api/business/orders',{merchantId:CRED.merchantId,token:CRED.token}).then(function(res){
      if(!res.ok){ el('ord-status').textContent=(res.j&&res.j.error)||'Could not load orders.'; return; }
      var orders=(res.j&&res.j.orders)||[];
      var active=0, revenue=0;
      orders.forEach(function(o){ if(ACTIVE[o.status]) active++; if(o.status==='delivered'||o.status==='picked_up') revenue+=(+o.subtotalUsd||0); });
      el('ord-stats').hidden=false;
      el('ord-stats').innerHTML=
        '<div class="biz-stat"><div class="v">'+orders.length+'</div><div class="k">Total orders</div></div>'+
        '<div class="biz-stat"><div class="v">'+active+'</div><div class="k">Needs action</div></div>'+
        '<div class="biz-stat"><div class="v">'+money(revenue)+'</div><div class="k">Fulfilled revenue</div></div>';
      if(!orders.length){ el('ord-status').textContent='No orders yet. Once customers order from your store, they show up here to accept and fulfil.'; el('ord-list').innerHTML=''; return; }
      el('ord-status').textContent='';
      el('ord-list').innerHTML=orders.map(orderCard).join('');
    }).catch(function(){ el('ord-status').textContent='Network error loading orders.'; });
  }
  function advanceOrder(oid,ns,btn){
    if((ns==='cancelled'||ns==='refunded')&&!confirm('Mark this order as '+(STATUS_LABEL[ns]||ns)+'? This cannot be undone.')) return;
    if(btn) btn.disabled=true;
    post('/api/business/order/'+encodeURIComponent(oid)+'/status',{merchantId:CRED.merchantId,token:CRED.token,status:ns}).then(function(res){
      if(!res.ok){ if(btn) btn.disabled=false; alert((res.j&&res.j.error)||'Could not update the order.'); return; }
      renderOrders();
    }).catch(function(){ if(btn) btn.disabled=false; alert('Network error.'); });
  }
  // Delegated handler for all order action buttons (list is re-rendered often).
  document.addEventListener('click',function(e){
    var b=e.target&&e.target.closest?e.target.closest('.biz-order .oactions button[data-ns]'):null;
    if(b){ advanceOrder(b.getAttribute('data-oid'),b.getAttribute('data-ns'),b); }
  });

  // Category <option> list for the listing select.
  function catOptions(cur){
    var cats=(CFG.categories||[]).filter(function(c){ return c.key!=='cannabis'; });
    cur=(cur||'general');
    return cats.map(function(c){
      return '<option value="'+esc(c.key)+'"'+(c.key===cur?' selected':'')+'>'+esc(c.label)+'</option>';
    }).join('');
  }

  // ---- Go live: embed-verification scan + published state -------------------
  // A store only appears in the in-wallet marketplace once its website carries
  // the Blockle verification badge (data-blockle-verify) and the server scan
  // confirms it. This panel shows the state and triggers the scan.
  function renderGoLive(){
    var box=el('golive'); if(!box) return;
    var pub=!!M.published;
    var fee=Math.round((M.feeBps||1000)/100); var sub=M.subUsdPerMonth||100;
    var plan=(M.plan==='sub')?'sub':'rev'; var locked=!!M.planLocked;
    var checked=M.embedCheckedAt?(' · website last checked '+new Date(M.embedCheckedAt*1000).toLocaleString()):'';
    var statusLine=pub
      ? '<div class="biz-note" style="border-color:var(--good)"><b>✓ Live in the marketplace.</b> Your store is published in the Blockle in-wallet directory.</div>'
      : '<div class="biz-warn"><b>Not live yet.</b> Confirm your licenses below to go live instantly — your store stays private until you do.</div>';
    // Pricing plan switch (state-locked where a percentage fee is outlawed).
    var planBox='<div class="biz-field" style="margin-top:1rem"><label>Pricing plan <span class="hint">— switch anytime</span></label>'+
      '<div class="biz-plan">'+
        '<label class="biz-terms'+(locked?' disabled':'')+'" style="gap:.45rem"><input type="radio" name="f-plan" value="rev"'+(plan==='rev'?' checked':'')+(locked?' disabled':'')+'> <span>'+fee+'% per sale <span class="hint">· no monthly fee</span></span></label>'+
        '<label class="biz-terms" style="gap:.45rem"><input type="radio" name="f-plan" value="sub"'+(plan==='sub'?' checked':'')+'> <span>$'+sub+'/month <span class="hint">· 0% per sale</span></span></label>'+
      '</div>'+
      '<span class="hint">'+(locked
        ? 'A percentage fee isn’t permitted in your state, so the $'+sub+'/month plan is required.'
        : 'Choose '+fee+'% per sale or a flat $'+sub+'/month (0% per sale).')+
        ' <a href="/business/terms#pricing" target="_blank" rel="noopener">Pricing details →</a></span></div>';
    // License self-attestation — the primary, instant go-live gate.
    var licenseBox='<label class="biz-terms" style="margin-top:1rem"><input type="checkbox" id="f-license"'+(M.licenseConfirmed?' checked':'')+'>'+
      '<span>I confirm my business holds every license required to sell what I list'+(M.cannabis?' (including my state cannabis license)':'')+'. <b>Checking this takes my store live now.</b> '+
      '<a href="/business/terms#golive" target="_blank" rel="noopener">What this means →</a></span></label>';
    box.innerHTML='<h2>Go live in the marketplace</h2>'+
      '<p class="biz-lede" style="margin:.2rem 0 .8rem">Setup and drafting are always private. Pick your plan, confirm your licenses, and you’re live — no website scan required.</p>'+
      statusLine+planBox+licenseBox+
      '<div class="biz-row" style="margin-top:.8rem"><button class="btn primary" id="golive-save" type="button">Save &amp; '+(pub?'update':'go live')+'</button>'+
      '<span class="biz-ok" id="golive-ok"></span><span class="biz-err" id="golive-err"></span></div>'+
      '<details style="margin-top:1rem"><summary class="hint">Alternatively, verify via a website embed</summary>'+
      '<p class="biz-lede" style="margin:.5rem 0">Paste a “Promote your store” embed on your own website (each carries your verification id), then scan it.'+esc(checked)+'</p>'+
      '<div class="biz-row"><button class="btn" id="verify-embed" type="button">Scan my website</button>'+
      '<span class="biz-ok" id="verify-ok"></span><span class="biz-err" id="verify-err"></span></div></details>';
    el('golive-save').addEventListener('click',doSave);
    el('verify-embed').addEventListener('click',doVerify);
  }
  function doVerify(){
    var ok=el('verify-ok'), err=el('verify-err'); ok.textContent=''; err.textContent='';
    var site=(el('f-website')?el('f-website').value.trim():'')||(M.website||'');
    if(!site){ err.textContent='Enter your website URL above first.'; return; }
    var btn=el('verify-embed'); btn.disabled=true; var lbl=btn.textContent; btn.textContent='Scanning…';
    post('/api/business/admin/verify-embed',{merchantId:CRED.merchantId,token:CRED.token,url:site}).then(function(res){
      btn.disabled=false; btn.textContent=lbl;
      if(res.j&&res.j.merchant){ M=res.j.merchant; }
      if(res.j&&res.j.verified){ ok.textContent=(res.j.message||'Verified — you are live.'); }
      else { err.textContent=(res.j&&res.j.message)||(res.j&&res.j.error)||'Verification failed.'; }
      renderGoLive();
    }).catch(function(){ btn.disabled=false; btn.textContent=lbl; err.textContent='Network error.'; });
  }

  // ---- "Promote your store" embed picker ------------------------------------
  // Ready-made placements for non-technical merchants. Every snippet carries the
  // merchant's NON-SECRET verify id (data-blockle-verify) — never the admin
  // token — so a future embed scanner can confirm it is on their own domain.
  var IOS_URL='https://apps.apple.com/us/app/blockle-wallet/id6831456576';
  var ANDROID_URL='https://github.com/blocklechain/blockle/releases/latest/download/BlockleWallet-android.apk';
  function copyBtn(label){ return '<button class="btn sm cp" type="button">'+label+'</button>'; }
  function wireCopies(root){
    root.querySelectorAll('.cp').forEach(function(b){
      b.addEventListener('click',function(){
        var card=b.closest('.ecard'); var src=card&&card.querySelector('[data-copy]');
        var txt=src?src.getAttribute('data-copy'):'';
        try{ navigator.clipboard.writeText(txt); }catch(e){
          try{ var ta=document.createElement('textarea'); ta.value=txt; document.body.appendChild(ta); ta.select(); document.execCommand('copy'); document.body.removeChild(ta); }catch(_){}
        }
        var t=b.textContent; b.textContent='Copied'; setTimeout(function(){ b.textContent=t; },1400);
      });
    });
  }
  function download(name,mime,data,isDataUrl){
    var a=document.createElement('a');
    a.href=isDataUrl?data:('data:'+mime+';charset=utf-8,'+encodeURIComponent(data));
    a.download=name; document.body.appendChild(a); a.click(); document.body.removeChild(a);
  }
  function renderPromote(){
    var box=el('promote'); if(!box) return;
    var slug=M.slug||'';
    var url=location.origin+(M.storeUrl||('/business/store/'+slug));
    var vid=esc(M.verifyId||'');
    var nameEsc=esc(M.name||'my store');
    // 1. Styled "Shop in Blockle" button/badge (inline styles → works anywhere).
    var badge='<a href="'+esc(url)+'" data-blockle-verify="'+vid+'" '+
      'style="display:inline-flex;align-items:center;gap:8px;background:#3987e5;color:#fff;'+
      'font:600 14px/1 system-ui,-apple-system,Segoe UI,sans-serif;text-decoration:none;'+
      'padding:11px 18px;border-radius:10px">⚡ Shop with crypto in Blockle</a>';
    // 2. Plain-text link.
    var plain='Shop with crypto → '+url;
    // 3. Link-in-bio.
    var bio=url;
    // 6. Email-signature one-liner.
    var sig='<a href="'+esc(url)+'" data-blockle-verify="'+vid+'" style="color:#3987e5;text-decoration:none;font-weight:600">⚡ Pay me in crypto — shop at '+nameEsc+'</a>';
    // 7. App-download badge pair.
    var apps='<a href="'+IOS_URL+'" style="display:inline-block;background:#000;color:#fff;font:600 13px/1 system-ui,sans-serif;text-decoration:none;padding:10px 16px;border-radius:9px;margin:0 8px 8px 0"> Get the Blockle Wallet — App Store</a>'+
      '<a href="'+ANDROID_URL+'" style="display:inline-block;background:#0b8a3f;color:#fff;font:600 13px/1 system-ui,sans-serif;text-decoration:none;padding:10px 16px;border-radius:9px;margin:0 8px 8px 0">▶ Android APK — sideload</a>';

    var h='<h2>Promote your store</h2>'+
      '<p class="biz-lede">Ready-made placements — no code skills needed. Copy a block and paste it where it says. Each carries your store’s verification id (<span class="mono">'+vid+'</span>), not your admin token.</p>'+
      '<div class="biz-embed">'+

      // 1
      '<div class="ecard"><h4>🛒 “Shop in Blockle” button</h4>'+
      '<p class="edesc">A styled button for your website. Inline styles, so it looks right on any site.</p>'+
      '<div class="biz-prev">'+badge+'</div>'+
      '<div class="biz-code" data-copy="'+esc(badge)+'">'+esc(badge)+'</div>'+
      '<div class="biz-row">'+copyBtn('Copy HTML')+'</div></div>'+

      // 2
      '<div class="ecard"><h4>🔗 Plain text link</h4>'+
      '<p class="edesc">For a site footer, menu, or anywhere plain text goes.</p>'+
      '<div class="biz-code" data-copy="'+esc(plain)+'">'+esc(plain)+'</div>'+
      '<div class="biz-row">'+copyBtn('Copy text')+'</div></div>'+

      // 3
      '<div class="ecard"><h4>📱 QR code</h4>'+
      '<p class="edesc">For signage, packaging, flyers and business cards. Download PNG or SVG.</p>'+
      '<div class="biz-qr"><div class="qrbox" id="qrbox"></div>'+
      '<div class="biz-dlrow"><button class="btn sm" id="qr-png" type="button">Download PNG</button>'+
      '<button class="btn sm" id="qr-svg" type="button">Download SVG</button></div></div></div>'+

      // 4
      '<div class="ecard"><h4>🌐 Link in bio</h4>'+
      '<p class="edesc">Drop this into your Instagram, TikTok or Linktree bio.</p>'+
      '<div class="biz-code" data-copy="'+esc(bio)+'">'+esc(bio)+'</div>'+
      '<div class="biz-row">'+copyBtn('Copy link')+'</div></div>'+

      // 6
      '<div class="ecard"><h4>✉️ Email signature</h4>'+
      '<p class="edesc">A compact badge for order-confirmation emails and staff signatures.</p>'+
      '<div class="biz-prev">'+sig+'</div>'+
      '<div class="biz-code" data-copy="'+esc(sig)+'">'+esc(sig)+'</div>'+
      '<div class="biz-row">'+copyBtn('Copy HTML')+'</div></div>'+

      // 7
      '<div class="ecard"><h4>⬇️ Get-the-wallet badges</h4>'+
      '<p class="edesc">So your customers can install the Blockle wallet to pay you.</p>'+
      '<div class="biz-prev" style="display:block">'+apps+'</div>'+
      '<div class="biz-code" data-copy="'+esc(apps)+'">'+esc(apps)+'</div>'+
      '<div class="biz-row">'+copyBtn('Copy HTML')+'</div></div>'+

      '</div>'+

      // 5. No-code platform how-tos.
      '<h3 style="margin-top:1.2rem">Where to paste it — no-code platforms</h3>'+
      '<div class="biz-grid">'+
      '<div class="biz-panel"><h3>Shopify</h3><ol class="biz-howto"><li>Online Store → Themes → Customize.</li><li>Add a <b>Custom Liquid</b> section (or edit a page in the rich-text editor’s <b>&lt;/&gt;</b> HTML mode).</li><li>Paste the “Shop in Blockle” button HTML and save.</li></ol></div>'+
      '<div class="biz-panel"><h3>WordPress</h3><ol class="biz-howto"><li>Edit a page or post.</li><li>Add a <b>Custom HTML</b> block.</li><li>Paste the button HTML and update.</li></ol></div>'+
      '<div class="biz-panel"><h3>Squarespace</h3><ol class="biz-howto"><li>Edit the page and add a block.</li><li>Choose the <b>Code</b> block (set it to HTML).</li><li>Paste the button HTML and save.</li></ol></div>'+
      '<div class="biz-panel"><h3>Wix</h3><ol class="biz-howto"><li>Add → <b>Embed Code</b> → <b>Embed HTML</b>.</li><li>Pick <b>Code</b> and paste the button HTML.</li><li>Apply and publish.</li></ol></div>'+
      '</div>';
    box.innerHTML=h;
    wireCopies(box);

    // QR generation (client-side, cdnjs qrcode-generator). Falls back gracefully.
    try{
      if(typeof qrcode==='function'){
        var qr=qrcode(0,'M'); qr.addData(url); qr.make();
        var svg=qr.createSvgTag({cellSize:4,margin:1,scalable:true});
        el('qrbox').innerHTML=svg;
        var png=qr.createDataURL(6,2);
        var fname='blockle-store-'+(slug||'qr');
        el('qr-png').addEventListener('click',function(){ download(fname+'.png','image/png',png,true); });
        el('qr-svg').addEventListener('click',function(){ download(fname+'.svg','image/svg+xml',svg,false); });
      } else {
        el('qrbox').innerHTML='<div style="color:#333;font:12px/1.4 sans-serif;padding:8px;text-align:center">QR generator offline — your store URL is above.</div>';
        el('qr-png').disabled=true; el('qr-svg').disabled=true;
      }
    }catch(e){
      try{ el('qrbox').textContent='QR unavailable'; el('qr-png').disabled=true; el('qr-svg').disabled=true; }catch(_){}
    }
  }
  function doSave(){
    var ok=el('save-ok'), err=el('save-err'); ok.textContent=''; err.textContent='';
    var accept=Array.prototype.slice.call(document.querySelectorAll('.f-coin:checked')).map(function(c){return c.value;});
    var addresses={};
    document.querySelectorAll('#f-addrs input[data-addr]').forEach(function(i){ addresses[i.getAttribute('data-addr')]=i.value.trim(); });
    var products=[];
    document.querySelectorAll('#prodlist .biz-editrow').forEach(function(row){
      var name=row.querySelector('.p-name').value.trim();
      if(!name) return;
      products.push({
        name:name,
        description:row.querySelector('.p-desc').value,
        image:row.querySelector('.p-img').value.trim(),
        usd:parseFloat(row.querySelector('.p-usd').value)
      });
    });
    function numv(e){ if(!e||e.value.trim()==='') return null; var n=parseFloat(e.value); return isFinite(n)?n:null; }
    // Collect each location row.
    var locations=[];
    document.querySelectorAll('#loc-list .biz-locrow').forEach(function(row){
      var stEl=row.querySelector('.l-state');
      locations.push({
        id:(row.querySelector('.l-id')?row.querySelector('.l-id').value:''),
        label:row.querySelector('.l-label').value.trim(),
        address:row.querySelector('.l-address').value.trim(),
        city:row.querySelector('.l-city').value.trim(),
        state:(stEl&&!stEl.disabled)?stEl.value.trim():'',
        lat:numv(row.querySelector('.l-lat')),
        lng:numv(row.querySelector('.l-lng')),
        deliveryRadiusMi:(numv(row.querySelector('.l-radius'))||0),
        deliveryZones:(row.querySelector('.l-zones')?row.querySelector('.l-zones').value:''),
        delivery:!!(row.querySelector('.l-delivery')&&row.querySelector('.l-delivery').checked),
        pickup:!!(row.querySelector('.l-pickup')&&row.querySelector('.l-pickup').checked),
        hours:row.querySelector('.l-hours').value.trim()
      });
    });
    var payload={
      merchantId:CRED.merchantId, token:CRED.token,
      name:el('f-name').value, description:el('f-desc').value,
      accept:accept, addresses:addresses,
      email:el('f-email').value, products:products,
      // marketplace listing fields
      website:(el('f-website')?el('f-website').value.trim():''),
      medical:!!(el('f-medical')&&el('f-medical').checked),
      category:(el('f-cat')&&el('f-cat').value)?el('f-cat').value:'general',
      // multi-location (server derives the legacy single-location fields from these)
      locations:locations
    };
    // Pricing plan + go-live license attestation (from the go-live panel).
    var planEl=document.querySelector('input[name="f-plan"]:checked');
    if(planEl) payload.plan=planEl.value;
    if(el('f-license')) payload.licenseConfirmed=el('f-license').checked;
    var gok=el('golive-ok'), gerr=el('golive-err'); if(gok)gok.textContent=''; if(gerr)gerr.textContent='';
    post('/api/business/admin/save',payload).then(function(res){
      if(!res.ok){ var msg=(res.j&&res.j.error)||'Save failed.'; err.textContent=msg; if(gerr)gerr.textContent=msg; return; }
      M=res.j.merchant; ok.textContent='Saved.'; if(gok)gok.textContent=M.published?'Saved — you’re live.':'Saved.';
      setTimeout(function(){ok.textContent=''; if(gok)gok.textContent='';},2500);
      renderGoLive(); renderHealth();
    }).catch(function(){ err.textContent='Network error.'; if(gerr)gerr.textContent='Network error.'; });
  }
})();
"#;

// ================================================================================================
// Tests — merchant portal (conversion math, auth/escaping/cannabis invariants)
// ================================================================================================
#[cfg(test)]
mod business_tests {
    use super::*;

    fn mk(name: &str, accept: &[&str], products: Vec<Product>) -> Merchant {
        let mut addresses = HashMap::new();
        for s in accept {
            addresses.insert((*s).to_string(), format!("{}addr", s.to_lowercase()));
        }
        Merchant {
            id: "abc123".into(),
            slug: "acme".into(),
            token: "sekret-token-value".into(),
            name: name.into(),
            description: String::new(),
            contact_email: "owner@example.com".into(),
            accept: accept.iter().map(|s| s.to_string()).collect(),
            addresses,
            cannabis: false,
            medical: false,
            plan: "rev".into(),
            state: String::new(),
            terms_version: STANDARD_TERMS_VERSION.into(),
            terms_accepted_at: 0,
            created: 0,
            products,
            category: String::new(),
            website: String::new(),
            embed_verified: false,
            license_confirmed: false,
            embed_checked_at: 0,
            city: String::new(),
            store_state: String::new(),
            lat: None,
            lng: None,
            delivery_radius_mi: 0.0,
            delivery: false,
            pickup: false,
            locations: Vec::new(),
        }
    }

    // ---- USD -> crypto conversion math (server-side) ----
    #[test]
    fn usd_to_coin_amount_basic() {
        assert_eq!(usd_to_coin_amount(10.0, 0.10), Some(100.0));
        let z = usd_to_coin_amount(1.0, 0.085).unwrap();
        assert!((z - 11.764705).abs() < 1e-4, "got {z}");
        assert_eq!(usd_to_coin_amount(0.0, 0.10), Some(0.0));
    }

    #[test]
    fn usd_to_coin_amount_fails_closed() {
        assert_eq!(usd_to_coin_amount(10.0, 0.0), None);
        assert_eq!(usd_to_coin_amount(10.0, -1.0), None);
        assert_eq!(usd_to_coin_amount(10.0, f64::NAN), None);
        assert_eq!(usd_to_coin_amount(10.0, f64::INFINITY), None);
        assert_eq!(usd_to_coin_amount(-5.0, 0.10), None);
        assert_eq!(usd_to_coin_amount(f64::NAN, 0.10), None);
    }

    #[test]
    fn coin_base_units_rounding_and_overflow() {
        assert_eq!(coin_base_units(100.0, 8), Some(10_000_000_000));
        assert_eq!(coin_base_units(1.23456789, 8), Some(123_456_789));
        assert_eq!(coin_base_units(0.000000016, 8), Some(2));
        assert_eq!(coin_base_units(0.000000014, 8), Some(1));
        assert_eq!(coin_base_units(1e30, 8), None);
        assert_eq!(coin_base_units(-1.0, 8), None);
    }

    #[test]
    fn valid_usd_guards() {
        assert!(valid_usd(0.0));
        assert!(valid_usd(19.99));
        assert!(!valid_usd(-0.01));
        assert!(!valid_usd(f64::NAN));
        assert!(!valid_usd(f64::INFINITY));
        assert!(!valid_usd(2_000_000_000.0));
    }

    #[test]
    fn block_usd_prefers_history_then_config_then_floor() {
        let hist = json!([{"price": 0.5}, {"price": 0.0}, {"price": 0.73}]);
        assert_eq!(block_usd_from(&json!({}), &hist), Some(0.73));
        assert_eq!(block_usd_from(&json!({"startPrice": 0.42}), &json!([])), Some(0.42));
        assert_eq!(block_usd_from(&json!({}), &json!([])), Some(0.10));
    }

    // ---- escaping / URL guard (XSS defense) ----
    #[test]
    fn esc_html_neutralizes_xss() {
        assert_eq!(
            esc_html("<script>alert('x')</script>&\""),
            "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&amp;&quot;"
        );
        assert_eq!(esc_html("\"><img src=x onerror=alert(1)>"), "&quot;&gt;&lt;img src=x onerror=alert(1)&gt;");
    }

    #[test]
    fn safe_http_url_only_accepts_http_s() {
        assert_eq!(safe_http_url("https://cdn.example.com/a.png").as_deref(), Some("https://cdn.example.com/a.png"));
        assert_eq!(safe_http_url("http://example.com/x").as_deref(), Some("http://example.com/x"));
        assert_eq!(safe_http_url("javascript:alert(1)"), None);
        assert_eq!(safe_http_url("data:text/html,<script>"), None);
        assert_eq!(safe_http_url("/relative/path.png"), None);
        assert_eq!(safe_http_url("//evil.com/x"), None);
        assert_eq!(safe_http_url("https://x/\"onload=alert(1)"), None);
        assert_eq!(safe_http_url("https://x/a b.png"), None);
    }

    // ---- stored-field sanitization ----
    #[test]
    fn field_sanitizers_strip_markup_and_control() {
        assert_eq!(field1("  <b>Acme</b>  ", 80), "bAcme/b");
        assert_eq!(field1("a\u{0007}b", 80), "ab");
        assert_eq!(fieldm("line1\n<x>line2", 100), "line1\nxline2");
        assert_eq!(addr_field("block1 qx<y>:z_-!@#"), "block1qxy:z_-");
    }

    // ---- auth gate ----
    #[test]
    fn ct_eq_token_gate() {
        assert!(ct_eq("sekret-token-value", "sekret-token-value"));
        assert!(!ct_eq("sekret-token-value", "sekret-token-valuE"));
        assert!(!ct_eq("sekret-token-value", "wrong"));
        assert!(!ct_eq("sekret-token-value", ""));
    }

    // ---- accept-list catalog + shielded classification ----
    #[test]
    fn catalog_and_shielded_classification() {
        // The shielded set is exactly ZKAS / ZEC / BLOCK.
        assert!(is_shielded("BLOCK") && is_shielded("ZKAS") && is_shielded("ZEC"));
        assert!(!is_shielded("ETH") && !is_shielded("BTC") && !is_shielded("USDC"));
        // Unknown coins are not shielded and not in the catalog.
        assert!(!is_shielded("DOGE2") && asset_def("DOGE2").is_none());
        // Normalization keeps catalog order, dedupes, drops unknowns, case-insensitive.
        let n = normalize_accept(&["eth".into(), "ZKAS".into(), "bogus".into(), "ETH".into(), "block".into()]);
        assert_eq!(n, vec!["BLOCK".to_string(), "ZKAS".to_string(), "ETH".to_string()]);
    }

    // ---- legal-state gate ----
    #[test]
    fn legal_state_gate() {
        assert!(legal_state("MN") && legal_state("ca") && legal_state("NY"));
        assert!(!legal_state("TX") && !legal_state("ID") && !legal_state(""));
        assert_eq!(state_name("MN"), "Minnesota");
    }

    // ---- signup/validation rules ----
    #[test]
    fn validate_requires_name_accept_addr_terms() {
        let mut addr = HashMap::new();
        addr.insert("ETH".to_string(), "0xabc".to_string());
        // Happy path (non-cannabis).
        assert!(validate_merchant_input("Acme", &["ETH".into()], &addr, false, "", true).is_ok());
        // Missing name.
        assert!(validate_merchant_input("", &["ETH".into()], &addr, false, "", true).is_err());
        // Empty accept-list.
        assert!(validate_merchant_input("Acme", &[], &HashMap::new(), false, "", true).is_err());
        // Accepted coin with no address.
        assert!(validate_merchant_input("Acme", &["ETH".into()], &HashMap::new(), false, "", true).is_err());
        // Unknown coin.
        assert!(validate_merchant_input("Acme", &["FOO".into()], &addr, false, "", true).is_err());
        // Terms not accepted.
        assert!(validate_merchant_input("Acme", &["ETH".into()], &addr, false, "", false).is_err());
    }

    #[test]
    fn validate_cannabis_rules() {
        let mut shielded = HashMap::new();
        shielded.insert("ZKAS".to_string(), "zkasaddr".to_string());
        shielded.insert("BLOCK".to_string(), "block1x".to_string());
        // Cannabis in a legal state, shielded-only -> ok.
        assert!(validate_merchant_input("Bud", &["ZKAS".into(), "BLOCK".into()], &shielded, true, "MN", true).is_ok());
        // Cannabis in a NON-legal state -> rejected.
        assert!(validate_merchant_input("Bud", &["ZKAS".into()], &shielded, true, "TX", true).is_err());
        // Cannabis with no state -> rejected.
        assert!(validate_merchant_input("Bud", &["ZKAS".into()], &shielded, true, "", true).is_err());
        // Cannabis accepting a NON-shielded coin -> rejected.
        let mut mixed = shielded.clone();
        mixed.insert("ETH".to_string(), "0xabc".to_string());
        assert!(validate_merchant_input("Bud", &["ZKAS".into(), "ETH".into()], &mixed, true, "MN", true).is_err());
    }

    // ---- no-secret-leak + server-resolved quote invariants ----
    #[test]
    fn admin_json_never_contains_token() {
        let m = mk("Acme", &["ETH"], vec![Product {
            id: "p1".into(), name: "Widget".into(), description: "d".into(), image: String::new(), usd: 12.5,
        }]);
        let v = merchant_admin_json(&m);
        let s = v.to_string();
        assert!(!s.contains("sekret-token-value"), "admin JSON leaked the token: {s}");
        assert!(!s.contains("\"token\""), "admin JSON exposed a token field");
        assert_eq!(v["products"][0]["usd"].as_f64(), Some(12.5));
        assert_eq!(v["feeBps"].as_u64(), Some(PLATFORM_FEE_BPS as u64));
    }

    // ---- handler-level checks ----
    #[test]
    fn signup_rejects_bad_input_before_touching_disk() {
        // Missing receiving address for the chosen coin -> 400, no write.
        let (code, ct, body) = api_business_signup(&json!({
            "name":"Acme","accept":["ETH"],"acceptTerms":true
        }));
        assert_eq!(code, "400 Bad Request");
        assert_eq!(ct, "application/json");
        assert!(String::from_utf8_lossy(&body).contains("ETH"));
        // No accepted coin -> 400.
        let (code, _, _) = api_business_signup(&json!({"name":"Acme","acceptTerms":true,"accept":[]}));
        assert_eq!(code, "400 Bad Request");
        // Cannabis in an illegal state -> 400 even with shielded coin + address.
        let (code, _, body) = api_business_signup(&json!({
            "name":"Bud","accept":["ZKAS"],"addresses":{"ZKAS":"zkasaddr"},
            "acceptTerms":true,"cannabis":true,"state":"TX"
        }));
        assert_eq!(code, "400 Bad Request");
        assert!(String::from_utf8_lossy(&body).to_lowercase().contains("state"));
        // Cannabis accepting a non-shielded coin -> 400.
        let (code, _, _) = api_business_signup(&json!({
            "name":"Bud","accept":["ETH"],"addresses":{"ETH":"0xabc"},
            "acceptTerms":true,"cannabis":true,"state":"MN"
        }));
        assert_eq!(code, "400 Bad Request");
    }

    #[test]
    fn admin_endpoints_reject_without_valid_token() {
        let (code, _, body) = api_business_admin_load(&json!({"merchantId":"deadbeef","token":""}));
        assert_eq!(code, "401 Unauthorized");
        assert!(String::from_utf8_lossy(&body).contains("invalid merchant id or admin token"));
        let (code, _, _) = api_business_admin_save(&json!({"merchantId":"deadbeef","token":"nope","name":"x"}));
        assert_eq!(code, "401 Unauthorized");
    }

    #[test]
    fn portal_pages_render_without_panicking() {
        let land = page_business();
        assert!(land.contains("id=\"signup\""));
        assert!(land.contains("/api/business/signup"));
        assert!(land.contains("cannabis"));
        assert!(land.contains("shielded"));
        assert!(land.contains("/business/directory"));
        let dir = page_business_directory();
        assert!(dir.contains("/api/market/stores"));
        assert!(dir.contains("/api/market/categories"));
        assert!(dir.contains("id=\"dir-grid\""));
        let admin = page_business_admin();
        assert!(admin.contains("id=\"auth\""));
        assert!(admin.contains("/api/business/admin/load"));
        // The admin HTML shell carries no merchant data until authed.
        assert!(!admin.contains("sekret-token-value"));
    }

    #[test]
    fn store_render_escapes_merchant_content() {
        let mut m = mk("Acme \" <b>Co</b> & Sons", &["ZKAS"], vec![Product {
            id: "p1".into(),
            name: "<script>alert(1)</script>".into(),
            description: "nice & \"quoted\"".into(),
            image: String::new(),
            usd: 5.0,
        }]);
        m.addresses.insert("ZKAS".into(), "zkassafeaddr".into());
        let q = store_quote(&m);
        let html = render_store_html(&m, &q);
        assert!(!html.contains("<script>alert(1)</script>"), "raw script tag rendered");
        assert!(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"), "product name not escaped");
        assert!(html.contains("Acme &quot; &lt;b&gt;Co&lt;/b&gt; &amp; Sons"), "merchant name not escaped");
        assert!(html.contains("nice &amp; &quot;quoted&quot;"), "description not escaped");
        assert!(!html.contains("sekret-token-value"));
    }

    #[test]
    fn store_image_url_guarded_against_xss() {
        // A javascript: image URL never survives the store-time guard. Simulate
        // the save path: a bad URL is dropped; a good one is kept + escaped.
        assert_eq!(safe_http_url("javascript:alert(1)"), None);
        let mut m = mk("Acme", &["ZKAS"], vec![Product {
            id: "p1".into(), name: "X".into(), description: String::new(),
            image: "https://cdn.example.com/a.png".into(), usd: 1.0,
        }]);
        m.addresses.insert("ZKAS".into(), "zkassafeaddr".into());
        let q = store_quote(&m);
        let html = render_store_html(&m, &q);
        assert!(html.contains("src=\"https://cdn.example.com/a.png\""));
    }

    #[test]
    fn store_quote_is_server_resolved_and_leak_free() {
        let m = mk("Acme", &["BLOCK", "ZKAS"], vec![Product {
            id: "p1".into(), name: "Widget".into(), description: String::new(), image: String::new(), usd: 20.0,
        }]);
        let q = store_quote(&m);
        // The merchant token never appears in a public quote.
        assert!(!q.to_string().contains("sekret-token-value"));
        // USD echoed from the stored price (not any client input).
        let items = q["items"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["usd"].as_f64(), Some(20.0));
        // BLOCK is always priceable from the buy-curve reference, so a BLOCK
        // amount is resolved server-side.
        let block_amt = items[0]["amounts"]["BLOCK"].as_str();
        assert!(block_amt.is_some(), "server-resolved BLOCK amount expected");
        // The assets array carries the public receiving address + shielded flag.
        let assets = q["assets"].as_array().unwrap();
        assert!(assets.iter().any(|a| a["symbol"] == "BLOCK" && a["shielded"] == true));
    }

    // ============================================================================
    // Marketplace directory + embed-verification scanner
    // ============================================================================

    /// A published (embed-verified) store with a location, used across the
    /// directory tests.
    fn mk_published(name: &str, accept: &[&str]) -> Merchant {
        let mut m = mk(name, accept, Vec::new());
        m.embed_verified = true;
        m.embed_checked_at = 1_000;
        m.website = "http://shop.example".into();
        m.category = "general".into();
        m.city = "Minneapolis".into();
        m.store_state = "MN".into();
        m.lat = Some(44.9778);
        m.lng = Some(-93.2650);
        m.delivery_radius_mi = 25.0;
        m.delivery = true;
        m.pickup = true;
        m
    }

    #[test]
    fn category_normalization_cannabis_is_locked() {
        // A cannabis merchant is always "cannabis".
        assert_eq!(normalize_category("general", true), "cannabis");
        assert_eq!(normalize_category("", true), "cannabis");
        // A non-cannabis merchant can NEVER self-assign cannabis (anti-evasion).
        assert_eq!(normalize_category("cannabis", false), "general");
        // Unknown/empty -> general; known passes through.
        assert_eq!(normalize_category("bogus", false), "general");
        assert_eq!(normalize_category("", false), "general");
        assert_eq!(normalize_category("Food", false), "food");
    }

    #[test]
    fn haversine_known_distance() {
        // Minneapolis -> Saint Paul city halls ~ 9 mi; allow a wide band.
        let d = haversine_mi(44.9778, -93.2650, 44.9537, -93.0900);
        assert!((7.0..12.0).contains(&d), "got {d} mi");
        // Zero distance.
        assert!(haversine_mi(10.0, 20.0, 10.0, 20.0).abs() < 1e-6);
    }

    #[test]
    fn store_coverage_haversine_gate() {
        let m = mk_published("Acme", &["BLOCK"]); // 25 mi radius, delivery+pickup
        // A point ~9 mi away is covered.
        assert!(store_covers(&m, 44.9537, -93.0900));
        // A point far away (Chicago) is not.
        assert!(!store_covers(&m, 41.8781, -87.6298));
        // No coverage flags -> never matches even in range.
        let mut none = m.clone();
        none.delivery = false;
        none.pickup = false;
        assert!(!store_covers(&none, 44.9537, -93.0900));
        // No location / zero radius -> no match.
        let mut noloc = m.clone();
        noloc.lat = None;
        assert!(!store_covers(&noloc, 44.9537, -93.0900));
        let mut zero = m.clone();
        zero.delivery_radius_mi = 0.0;
        assert!(!store_covers(&zero, 44.9778, -93.2650));
    }

    #[test]
    fn directory_published_gate() {
        // An embed-unverified store is NEVER returned, even with a perfect filter.
        let mut draft = mk_published("Draft", &["BLOCK"]);
        draft.embed_verified = false;
        assert!(!store_matches(&draft, "", "", "", None));
        // Verified -> returned for a bare query.
        let live = mk_published("Live", &["BLOCK"]);
        assert!(store_matches(&live, "", "", "", None));
    }

    #[test]
    fn directory_cannabis_state_gate_is_fail_closed() {
        // A published cannabis store, licensed in MN.
        let mut weed = mk_published("Bud", &["BLOCK", "ZKAS"]);
        weed.cannabis = true;
        weed.state = "MN".into();
        weed.terms_accepted_at = 123;
        // No state supplied -> NOT returned (fail-closed), even bare query.
        assert!(!store_matches(&weed, "", "", "", None));
        // Non-legal state -> NOT returned.
        assert!(!store_matches(&weed, "", "TX", "", None));
        // Legal state that is NOT the store's state -> NOT returned.
        assert!(!store_matches(&weed, "", "CA", "", None));
        // Correct legal + matching state -> returned.
        assert!(store_matches(&weed, "", "MN", "", None));
        assert!(store_matches(&weed, "cannabis", "mn", "", None));
        // A cannabis store with no recorded terms (not licensed) is never shown.
        let mut unlicensed = weed.clone();
        unlicensed.terms_accepted_at = 0;
        assert!(!store_matches(&unlicensed, "", "MN", "", None));
    }

    #[test]
    fn directory_non_cannabis_ignores_state_and_filters_crypto() {
        let m = mk_published("Acme", &["BLOCK", "ETH"]); // general, not cannabis
        // Non-cannabis stores are returned regardless of the state filter.
        assert!(store_matches(&m, "", "TX", "", None));
        assert!(store_matches(&m, "", "", "", None));
        // Crypto filter: present symbol matches, absent does not.
        assert!(store_matches(&m, "", "", "ETH", None));
        assert!(store_matches(&m, "", "", "eth", None));
        assert!(!store_matches(&m, "", "", "SOL", None));
        // Category filter.
        assert!(store_matches(&m, "general", "", "", None));
        assert!(!store_matches(&m, "food", "", "", None));
        // Coverage filter.
        assert!(store_matches(&m, "", "", "", Some((44.9537, -93.0900))));
        assert!(!store_matches(&m, "", "", "", Some((41.8781, -87.6298))));
    }

    #[test]
    fn market_store_json_has_no_secrets() {
        let mut m = mk_published("Acme", &["BLOCK", "ZKAS", "ETH"]);
        m.contact_email = "owner@example.com".into();
        let v = market_store_json(&m);
        let s = v.to_string();
        assert!(!s.contains("sekret-token-value"), "leaked admin token");
        assert!(!s.contains("\"token\""), "token field present");
        assert!(!s.contains("verifyId") && !s.contains("verify"), "leaked verify id");
        assert!(!s.contains("owner@example.com"), "leaked contact email");
        assert!(!s.contains("addresses"), "leaked receiving addresses map");
        // But it DOES carry the public directory shape.
        assert_eq!(v["slug"].as_str(), Some("acme"));
        assert_eq!(v["category"].as_str(), Some("general"));
        assert!(v["acceptedAssets"].as_array().unwrap().iter().any(|x| x == "BLOCK"));
        assert!(v["shieldedAssets"].as_array().unwrap().iter().any(|x| x == "ZKAS"));
        assert!(!v["shieldedAssets"].as_array().unwrap().iter().any(|x| x == "ETH"));
        assert_eq!(v["location"]["lat"].as_f64(), Some(44.9778));
        assert_eq!(v["state"].as_str(), Some("MN"));
    }

    #[test]
    fn market_categories_always_includes_full_supported_set() {
        // The handler always lists every supported category (incl. cannabis),
        // regardless of what is in the live store.
        let (code, _ct, body) = api_market_categories();
        assert_eq!(code, "200 OK");
        let v: Value = serde_json::from_slice(&body).unwrap();
        let keys: Vec<String> = v["categories"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["key"].as_str().unwrap().to_string())
            .collect();
        for (k, _) in store_categories() {
            assert!(keys.iter().any(|x| x == k), "missing category {k}");
        }
        assert!(keys.iter().any(|x| x == "cannabis"));
    }

    // ---- SSRF guard on the embed scanner ----
    #[test]
    fn ip_public_classifier_rejects_internal() {
        let p = |s: &str| ip_is_public(&s.parse::<std::net::IpAddr>().unwrap());
        // Public.
        assert!(p("1.1.1.1"));
        assert!(p("8.8.8.8"));
        assert!(p("93.184.216.34"));
        // Internal / special -> rejected.
        assert!(!p("127.0.0.1"));
        assert!(!p("10.0.0.5"));
        assert!(!p("172.16.0.1"));
        assert!(!p("172.31.255.255"));
        assert!(!p("192.168.1.1"));
        assert!(!p("169.254.169.254")); // cloud metadata
        assert!(!p("0.0.0.0"));
        assert!(!p("100.64.1.1")); // CGNAT
        assert!(!p("::1"));
        assert!(!p("fe80::1"));
        assert!(!p("fc00::1"));
        assert!(!p("::ffff:127.0.0.1")); // v4-mapped loopback
    }

    #[test]
    fn ssrf_resolve_blocks_loopback_and_literals() {
        assert!(ssrf_resolve("localhost", 80).is_err());
        assert!(ssrf_resolve("127.0.0.1", 80).is_err());
        assert!(ssrf_resolve("10.0.0.1", 80).is_err());
        assert!(ssrf_resolve("169.254.169.254", 80).is_err());
        assert!(ssrf_resolve("metadata.google.internal", 80).is_err());
        assert!(ssrf_resolve("", 80).is_err());
    }

    #[test]
    fn embed_fetch_target_rejects_bad_scheme_and_credentials() {
        // Non-http(s) schemes are refused before any resolution.
        assert!(embed_fetch_target("ftp://example.com").is_err());
        assert!(embed_fetch_target("javascript:alert(1)").is_err());
        assert!(embed_fetch_target("file:///etc/passwd").is_err());
        // Embedded credentials are refused before any resolution (no DNS).
        assert!(embed_fetch_target("http://user:pass@example.com/").is_err());
        assert!(embed_fetch_target("https://user:pass@example.com/").is_err());
    }

    #[test]
    fn embed_fetch_target_blocks_ssrf_before_any_fetch() {
        // Literal internal hosts (no DNS needed) are refused at the target stage,
        // i.e. BEFORE curl is ever invoked — for BOTH http and https.
        for url in [
            "http://127.0.0.1/",
            "https://127.0.0.1/",
            "http://10.0.0.1/admin",
            "https://10.0.0.1/admin",
            "http://169.254.169.254/latest/meta-data/",
            "https://169.254.169.254/latest/meta-data/",
            "http://192.168.1.1/",
            "http://[::1]/",
            "http://localhost:8900/admin",
        ] {
            let e = embed_fetch_target(url).expect_err(url);
            // The rejection is an SSRF/validation message, NOT a curl error
            // (proves we never reach the fetch) and NOT the old "no TLS" message.
            assert!(!e.contains("curl"), "{url} reached curl: {e}");
            assert!(!e.to_lowercase().contains("tls"), "{url} gave a TLS message: {e}");
        }
    }

    #[test]
    fn embed_fetch_https_is_not_short_circuited() {
        // The https path must get as far as the SSRF gate (and fail there for a
        // private IP) rather than bailing out on an old "no TLS client" message.
        // embed_fetch delegates to embed_fetch_target first, so a private-IP
        // https URL fails closed with the SSRF message and never spawns curl.
        let err = embed_fetch("https://10.0.0.1/", 1024, Duration::from_millis(50)).unwrap_err();
        assert!(!err.to_lowercase().contains("no tls"), "still short-circuits: {err}");
        assert!(!err.to_lowercase().contains("cannot fetch https"), "still short-circuits: {err}");
        assert!(!err.contains("curl"), "should fail at SSRF gate, not at curl: {err}");
        assert!(
            err.contains("non-public") || err.to_lowercase().contains("loopback") || err.to_lowercase().contains("private"),
            "expected an SSRF rejection, got: {err}"
        );
    }

    #[test]
    fn verify_embed_requires_valid_token() {
        let (code, _ct, body) =
            api_business_verify_embed(&json!({"merchantId":"deadbeef","token":"nope","url":"http://x.example"}));
        assert_eq!(code, "401 Unauthorized");
        assert!(String::from_utf8_lossy(&body).contains("invalid merchant id or admin token"));
    }

    #[test]
    fn admin_json_exposes_published_but_not_token() {
        let mut m = mk_published("Acme", &["BLOCK"]);
        m.embed_verified = true;
        let v = merchant_admin_json(&m);
        assert_eq!(v["published"].as_bool(), Some(true));
        assert_eq!(v["embedVerified"].as_bool(), Some(true));
        assert_eq!(v["category"].as_str(), Some("general"));
        // Still never the token.
        assert!(!v.to_string().contains("sekret-token-value"));
        assert!(v.get("token").is_none());
    }

    // ============================================================================
    // Order flow + live delivery tracking
    // ============================================================================

    /// A placed order against `mk_published("Acme", ...)`, parameterized by
    /// fulfilment/status so each test can set the state it needs.
    fn mk_order(fulfilment: &str, status: &str) -> Order {
        Order {
            id: "orderid0001".into(),
            merchant_slug: "acme".into(),
            merchant_id: "abc123".into(),
            location_id: "default".into(),
            location_label: String::new(),
            items: vec![OrderItem {
                product_ref: "p1".into(),
                name: "Widget".into(),
                qty: 2,
                usd_each: 20.0,
            }],
            subtotal_usd: 40.0,
            asset: "BLOCK".into(),
            amount_asset: "400".into(),
            amount_base_units: Some(40_000_000_000),
            pay_address: "block1acme".into(),
            fulfilment: fulfilment.into(),
            customer: if fulfilment == "delivery" {
                Some(Customer {
                    label: "Home".into(),
                    address: "123 Private St".into(),
                    lat: Some(44.98),
                    lng: Some(-93.26),
                })
            } else {
                None
            },
            status: status.into(),
            created_at: 1_000,
            updated_at: 1_000,
            driver: None,
            driver_token: "DRIVER-SECRET-TOKEN".into(),
            customer_token: "CUSTOMER-SECRET-TOKEN".into(),
        }
    }

    // ---- status state machine (server-enforced, fulfilment-aware) ----
    #[test]
    fn order_transition_legality_delivery() {
        let f = "delivery";
        assert!(order_transition_allowed("placed", "accepted", f));
        assert!(order_transition_allowed("placed", "cancelled", f));
        assert!(order_transition_allowed("accepted", "preparing", f));
        assert!(order_transition_allowed("preparing", "out_for_delivery", f));
        assert!(order_transition_allowed("out_for_delivery", "delivered", f));
        assert!(order_transition_allowed("delivered", "refunded", f));
        // A delivery order can never go ready_for_pickup / picked_up.
        assert!(!order_transition_allowed("preparing", "ready_for_pickup", f));
        assert!(!order_transition_allowed("out_for_delivery", "picked_up", f));
        // No skipping steps, no reversing, terminal states are terminal.
        assert!(!order_transition_allowed("placed", "preparing", f));
        assert!(!order_transition_allowed("placed", "delivered", f));
        assert!(!order_transition_allowed("delivered", "out_for_delivery", f));
        assert!(!order_transition_allowed("cancelled", "accepted", f));
        assert!(!order_transition_allowed("refunded", "delivered", f));
        assert!(!order_transition_allowed("delivered", "cancelled", f));
    }

    #[test]
    fn order_transition_legality_pickup() {
        let f = "pickup";
        assert!(order_transition_allowed("preparing", "ready_for_pickup", f));
        assert!(order_transition_allowed("ready_for_pickup", "picked_up", f));
        assert!(order_transition_allowed("picked_up", "refunded", f));
        assert!(order_transition_allowed("ready_for_pickup", "cancelled", f));
        // A pickup order can never go out_for_delivery / delivered.
        assert!(!order_transition_allowed("preparing", "out_for_delivery", f));
        assert!(!order_transition_allowed("ready_for_pickup", "delivered", f));
        assert!(!is_order_status("shipped"));
        assert!(is_order_status("out_for_delivery"));
    }

    // ---- placement gating (published + fulfilment + asset + cannabis) ----
    #[test]
    fn order_place_check_published_and_fulfilment_gates() {
        let m = mk_published("Acme", &["BLOCK", "ETH"]); // delivery + pickup, 25mi
        assert!(order_place_check(&m, "BLOCK", "delivery").is_ok());
        assert!(order_place_check(&m, "ETH", "pickup").is_ok());
        // Unpublished -> never.
        let mut draft = m.clone();
        draft.embed_verified = false;
        assert!(order_place_check(&draft, "BLOCK", "pickup").is_err());
        // Fulfilment the store does not offer.
        let mut nodel = m.clone();
        nodel.delivery = false;
        assert!(order_place_check(&nodel, "BLOCK", "delivery").is_err());
        assert!(order_place_check(&nodel, "BLOCK", "pickup").is_ok());
        // Asset not accepted / bad fulfilment string.
        assert!(order_place_check(&m, "SOL", "delivery").is_err());
        assert!(order_place_check(&m, "BLOCK", "teleport").is_err());
    }

    #[test]
    fn order_place_check_requires_receiving_address() {
        let mut m = mk_published("Acme", &["BLOCK"]);
        m.addresses.clear(); // accepted BLOCK but no address on file
        assert!(order_place_check(&m, "BLOCK", "pickup").is_err());
    }

    #[test]
    fn cannabis_order_gating() {
        // A properly licensed MN cannabis store paying a shielded coin: OK.
        let mut weed = mk_published("Bud", &["BLOCK", "ZKAS"]);
        weed.cannabis = true;
        weed.state = "MN".into();
        weed.terms_accepted_at = 123;
        assert!(order_place_check(&weed, "BLOCK", "pickup").is_ok());
        // Licensed MN cannabis retailers may deliver: a delivery order with a
        // shielded coin + legal posture passes the order gate (the per-location
        // check still decides whether that specific location offers delivery).
        assert!(order_place_check(&weed, "ZKAS", "delivery").is_ok());
        // Unpublished cannabis store -> never.
        let mut draft = weed.clone();
        draft.embed_verified = false;
        assert!(order_place_check(&draft, "BLOCK", "pickup").is_err());
        // No recorded terms (not licensed) -> never.
        let mut unlicensed = weed.clone();
        unlicensed.terms_accepted_at = 0;
        assert!(order_place_check(&unlicensed, "BLOCK", "pickup").is_err());
        // Illegal state -> never.
        let mut badstate = weed.clone();
        badstate.state = "TX".into();
        assert!(order_place_check(&badstate, "BLOCK", "pickup").is_err());
        // A non-shielded coin can never pay a cannabis order (and the directory
        // enforces a shielded-only accept-list, so this is belt-and-suspenders).
        let mut weed_eth = weed.clone();
        weed_eth.accept.push("ETH".into());
        weed_eth.addresses.insert("ETH".into(), "0xacme".into());
        assert!(order_place_check(&weed_eth, "ETH", "pickup").is_err());
    }

    #[test]
    fn cannabis_locations_honor_submitted_delivery_choice() {
        let body = json!({"locations":[{"label":"Shop","city":"Mpls","delivery":true,"pickup":true,"deliveryRadiusMi":10}]});
        // Cannabis: delivery is a per-location merchant choice (licensed MN
        // retailers may deliver), so the submitted value is honored.
        let locs = parse_locations(&body, true, "MN");
        assert_eq!(locs.len(), 1);
        assert!(locs[0].delivery, "a cannabis location may offer delivery");
        assert!(locs[0].pickup);
        // Non-cannabis stores keep the submitted delivery choice too.
        let locs2 = parse_locations(&body, false, "");
        assert!(locs2[0].delivery, "non-cannabis keeps delivery");
    }

    // ---- server-resolved amount (never trust a client price) ----
    #[test]
    fn order_amount_is_server_resolved_from_stored_prices() {
        let m = mk(
            "Acme",
            &["BLOCK"],
            vec![
                Product { id: "p1".into(), name: "Widget".into(), description: String::new(), image: String::new(), usd: 20.0 },
                Product { id: "p2".into(), name: "Gadget".into(), description: String::new(), image: String::new(), usd: 5.5 },
            ],
        );
        // Client tries to sneak a usdEach of 0.01 — it MUST be ignored.
        let raw = vec![
            json!({ "productRef": "p1", "qty": 2, "usdEach": 0.01 }),
            json!({ "productRef": "p2", "qty": 1, "usdEach": 9999.0 }),
        ];
        let (items, subtotal) = resolve_order_items(&m, &raw).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].usd_each, 20.0, "client price must be discarded");
        assert_eq!(items[1].usd_each, 5.5);
        assert!((subtotal - 45.5).abs() < 1e-9, "subtotal from stored prices");
        // Downstream conversion is the same server-side math the quote uses.
        let amt = usd_to_coin_amount(subtotal, 0.10).unwrap();
        assert!((amt - 455.0).abs() < 1e-6);
    }

    #[test]
    fn order_items_reject_unknown_product_and_bad_qty() {
        let m = mk(
            "Acme",
            &["BLOCK"],
            vec![Product { id: "p1".into(), name: "Widget".into(), description: String::new(), image: String::new(), usd: 20.0 }],
        );
        assert!(resolve_order_items(&m, &[]).is_err()); // empty order
        assert!(resolve_order_items(&m, &[json!({ "productRef": "nope", "qty": 1 })]).is_err());
        assert!(resolve_order_items(&m, &[json!({ "productRef": "p1", "qty": 0 })]).is_err());
        assert!(resolve_order_items(&m, &[json!({ "productRef": "p1", "qty": 10001 })]).is_err());
        // A valid line resolves.
        let (items, sub) = resolve_order_items(&m, &[json!({ "productRef": "p1", "qty": 3 })]).unwrap();
        assert_eq!(items[0].qty, 3);
        assert!((sub - 60.0).abs() < 1e-9);
    }

    // ---- no-token-leak + private-field gating in the JSON views ----
    #[test]
    fn order_views_never_leak_secrets() {
        let o = mk_order("delivery", "placed");
        // Public (no token): no secrets, and the private dropoff is withheld.
        let pubv = order_public_json(&o, false);
        let s = pubv.to_string();
        assert!(!s.contains("DRIVER-SECRET-TOKEN"), "leaked driver token");
        assert!(!s.contains("CUSTOMER-SECRET-TOKEN"), "leaked customer token");
        assert!(!s.contains("driverToken"));
        assert!(!s.contains("customerToken"));
        assert!(!s.contains("abc123"), "leaked internal merchant id");
        assert!(!s.contains("123 Private St"), "leaked private dropoff address");
        assert!(pubv.get("customer").is_none());
        assert!(pubv.get("items").is_none());
        // Public-safe fields ARE present.
        assert_eq!(pubv["status"].as_str(), Some("placed"));
        assert_eq!(pubv["payAddress"].as_str(), Some("block1acme"));
        assert_eq!(pubv["amountAsset"].as_str(), Some("400"));

        // Party (valid customer token) sees the dropoff + items, still no tokens.
        let partyv = order_public_json(&o, true);
        let ps = partyv.to_string();
        assert!(partyv["customer"]["address"].as_str() == Some("123 Private St"));
        assert!(partyv.get("items").is_some());
        assert!(!ps.contains("DRIVER-SECRET-TOKEN"));
        assert!(!ps.contains("CUSTOMER-SECRET-TOKEN"));

        // Merchant view carries the driver token (to hand to the driver) but
        // NEVER the customer token.
        let mv = order_merchant_json(&o);
        let ms = mv.to_string();
        assert_eq!(mv["driverToken"].as_str(), Some("DRIVER-SECRET-TOKEN"));
        assert!(!ms.contains("CUSTOMER-SECRET-TOKEN"), "merchant view leaked customer token");
        assert!(mv["customer"]["address"].as_str() == Some("123 Private St"));
    }

    #[test]
    fn driver_location_hidden_until_out_for_delivery() {
        // Driver set, but status is not out_for_delivery -> hidden from customer.
        let mut o = mk_order("delivery", "preparing");
        o.driver = Some(DriverLoc { lat: 44.9, lng: -93.2, updated_at: 2_000 });
        let v = order_public_json(&o, true);
        assert!(v.get("driver").is_none(), "driver leaked before out_for_delivery");
        // Merchant always sees the last known driver location.
        assert!(order_merchant_json(&o).get("driver").is_some());
        // Once out for delivery, the customer tracker sees it.
        o.status = "out_for_delivery".into();
        let v2 = order_public_json(&o, false);
        assert_eq!(v2["driver"]["lat"].as_f64(), Some(44.9));
        assert_eq!(v2["driver"]["updatedAt"].as_u64(), Some(2_000));
    }

    // ---- driver-token gating on the location endpoint ----
    #[test]
    fn driver_location_endpoint_rejects_bad_token() {
        // Unknown order id -> 404 (and never a token oracle).
        let (code, _ct, _b) = api_business_order_driver_location(
            "doesnotexist",
            &json!({ "driverToken": "x", "lat": 44.0, "lng": -93.0 }),
        );
        assert_eq!(code, "404 Not Found");
        // Missing lat/lng -> 400 before any store touch.
        let (code2, _ct, _b) = api_business_order_driver_location(
            "doesnotexist",
            &json!({ "driverToken": "x" }),
        );
        assert_eq!(code2, "400 Bad Request");
    }

    #[test]
    fn order_status_endpoint_requires_merchant_token() {
        let (code, _ct, body) = api_business_order_status(
            "doesnotexist",
            &json!({ "merchantId": "abc123", "token": "nope", "status": "accepted" }),
        );
        // Unknown order id resolves first -> 404; never reveals token validity.
        assert_eq!(code, "404 Not Found");
        assert!(String::from_utf8_lossy(&body).contains("no such order"));
    }

    #[test]
    fn business_orders_queue_requires_token() {
        // The queue now reads the token from the POST BODY (never a query string).
        let (code, _ct, body) = api_business_orders(&json!({"merchantId":"abc123","token":"nope"}));
        assert_eq!(code, "401 Unauthorized");
        assert!(String::from_utf8_lossy(&body).contains("invalid merchant id or admin token"));
        // An empty body (no creds) is also rejected — proving there is no query
        // string path that could leak a token into access logs.
        let (code2, _ct, _b) = api_business_orders(&json!({}));
        assert_eq!(code2, "401 Unauthorized");
    }

    // ============================================================================
    // Multi-location (directory rows, per-location coverage + cannabis gate,
    // single-location migration, order location validation) + order hardening
    // ============================================================================

    /// A published multi-location general store: Minneapolis (25mi, both) +
    /// Duluth (pickup only, 10mi).
    fn mk_multi() -> Merchant {
        let mut m = mk_published("Acme", &["BLOCK", "ETH"]);
        m.locations = vec![
            Location {
                id: "mpls".into(),
                label: "Downtown".into(),
                address: "1 Nicollet Mall".into(),
                city: "Minneapolis".into(),
                state: "MN".into(),
                lat: Some(44.9778),
                lng: Some(-93.2650),
                delivery_radius_mi: 25.0,
                delivery_zones: vec!["minneapolis".into(), "551".into()],
                delivery: true,
                pickup: true,
                hours: "9-9".into(),
            },
            Location {
                id: "duluth".into(),
                label: "Duluth".into(),
                address: "2 Superior St".into(),
                city: "Duluth".into(),
                state: "MN".into(),
                lat: Some(46.7867),
                lng: Some(-92.1005),
                delivery_radius_mi: 10.0,
                delivery_zones: Vec::new(),
                delivery: false,
                pickup: true,
                hours: String::new(),
            },
        ];
        m
    }

    #[test]
    fn migration_derives_single_location_from_legacy_fields() {
        // A record with NO locations[] (legacy) yields exactly one derived
        // location from the single-location fields.
        let m = mk_published("Acme", &["BLOCK"]);
        assert!(m.locations.is_empty());
        let locs = merchant_locations(&m);
        assert_eq!(locs.len(), 1);
        assert_eq!(locs[0].id, "default");
        assert_eq!(locs[0].lat, Some(44.9778));
        assert_eq!(locs[0].state, "MN");
        assert_eq!(locs[0].delivery_radius_mi, 25.0);
        assert!(locs[0].delivery && locs[0].pickup);
        // A cannabis legacy record derives the compliance state.
        let mut weed = mk_published("Bud", &["BLOCK"]);
        weed.cannabis = true;
        weed.state = "MN".into();
        weed.store_state = String::new();
        assert_eq!(merchant_locations(&weed)[0].state, "MN");
    }

    #[test]
    fn multi_location_directory_one_row_per_published_location() {
        let m = mk_multi();
        let mut stores: Vec<Value> = Vec::new();
        assert!(store_matches_merchant(&m, "", ""));
        let locs = merchant_locations(&m);
        let multi = locs.len() > 1;
        for loc in &locs {
            if location_matches(&m, loc, "", None) {
                stores.push(market_store_json_loc(&m, loc, multi));
            }
        }
        // Two locations, two rows — each with a locationId + locationLabel.
        assert_eq!(stores.len(), 2);
        let ids: Vec<&str> = stores.iter().map(|s| s["locationId"].as_str().unwrap()).collect();
        assert!(ids.contains(&"mpls") && ids.contains(&"duluth"));
        // The row name is "<store> — <label>" when >1 location.
        let mpls = stores.iter().find(|s| s["locationId"] == "mpls").unwrap();
        assert_eq!(mpls["name"].as_str(), Some("Acme — Downtown"));
        assert_eq!(mpls["locationLabel"].as_str(), Some("Downtown"));
        // Per-location coverage/fulfilment carried from the location, not the merchant.
        let duluth = stores.iter().find(|s| s["locationId"] == "duluth").unwrap();
        assert_eq!(duluth["deliveryRadiusMi"].as_f64(), Some(10.0));
        assert_eq!(duluth["delivery"].as_bool(), Some(false));
        assert_eq!(duluth["pickup"].as_bool(), Some(true));
        // No secrets in a per-location row.
        for s in &stores {
            let t = s.to_string();
            assert!(!t.contains("sekret-token-value") && !t.contains("\"token\""));
            assert!(!t.contains("addresses") && !t.contains("owner@example.com"));
        }
    }

    #[test]
    fn multi_location_coverage_is_per_location() {
        let m = mk_multi();
        let locs = merchant_locations(&m);
        let mpls = locs.iter().find(|l| l.id == "mpls").unwrap();
        let duluth = locs.iter().find(|l| l.id == "duluth").unwrap();
        // A point ~9 mi from Minneapolis is covered by mpls, not by Duluth.
        let pt = (44.9537, -93.0900);
        assert!(location_matches(&m, mpls, "", Some(pt)));
        assert!(!location_matches(&m, duluth, "", Some(pt)));
        // Right next to Duluth: covered by Duluth only.
        let near_duluth = (46.7867, -92.1005);
        assert!(location_matches(&m, duluth, "", Some(near_duluth)));
        assert!(!location_matches(&m, mpls, "", Some(near_duluth)));
    }

    #[test]
    fn multi_location_cannabis_state_gate_is_per_location() {
        // A published cannabis chain licensed in MN, with an MN and a (would-be)
        // CA branch. Only the branch whose state matches the (legal) filter shows.
        let mut weed = mk_published("Bud", &["BLOCK", "ZKAS"]);
        weed.cannabis = true;
        weed.state = "MN".into();
        weed.terms_accepted_at = 123;
        weed.locations = vec![
            Location { id: "a".into(), label: "MN".into(), state: "MN".into(),
                lat: Some(44.98), lng: Some(-93.26), delivery_radius_mi: 20.0,
                delivery: true, pickup: true, ..Default::default() },
            Location { id: "b".into(), label: "CA".into(), state: "CA".into(),
                lat: Some(34.05), lng: Some(-118.24), delivery_radius_mi: 20.0,
                delivery: true, pickup: true, ..Default::default() },
        ];
        assert!(store_matches_merchant(&weed, "", ""));
        // No state filter -> no cannabis location is returned (fail-closed).
        assert!(!location_matches(&weed, &weed.locations[0], "", None));
        // state=MN returns only the MN branch.
        assert!(location_matches(&weed, &weed.locations[0], "MN", None));
        assert!(!location_matches(&weed, &weed.locations[1], "MN", None));
        // state=CA returns only the CA branch (each location gated on its own state).
        assert!(location_matches(&weed, &weed.locations[1], "CA", None));
        assert!(!location_matches(&weed, &weed.locations[0], "CA", None));
        // A non-legal state filter returns nothing.
        assert!(!location_matches(&weed, &weed.locations[0], "TX", None));
        // Base posture: no recorded terms -> merchant-level gate fails entirely.
        let mut unlicensed = weed.clone();
        unlicensed.terms_accepted_at = 0;
        assert!(!store_matches_merchant(&unlicensed, "", ""));
    }

    #[test]
    fn order_location_resolution_and_validation() {
        // Pickup is fine at Duluth; delivery is not (Duluth is pickup-only).
        let m = mk_multi();
        let locs = merchant_locations(&m);
        let duluth = locs.iter().find(|l| l.id == "duluth").unwrap();
        assert!(order_location_check(duluth, "pickup", false).is_ok());
        assert!(order_location_check(duluth, "delivery", false).is_err());
        let mpls = locs.iter().find(|l| l.id == "mpls").unwrap();
        assert!(order_location_check(mpls, "delivery", false).is_ok());
        // Cannabis per-location state gate: a location not in a legal state is refused.
        let bad = Location { id: "x".into(), state: "TX".into(), pickup: true, ..Default::default() };
        assert!(order_location_check(&bad, "pickup", true).is_err());
        let good = Location { id: "y".into(), state: "MN".into(), pickup: true, ..Default::default() };
        assert!(order_location_check(&good, "pickup", true).is_ok());
    }

    #[test]
    fn delivery_zones_parse_normalize_and_match() {
        // Parse from a string (comma/newline) and an array; normalize + dedupe + cap.
        let z = parse_delivery_zones(Some(&json!("Minneapolis, St. Paul\nNortheast; 55101")));
        assert_eq!(z, vec!["minneapolis", "st. paul", "northeast", "55101"]);
        let za = parse_delivery_zones(Some(&json!(["Edina", "edina", "  "])));
        assert_eq!(za, vec!["edina"], "deduped + junk dropped");
        // City match (case-insensitive), ZIP exact, and ZIP-prefix.
        let zones = vec!["minneapolis".to_string(), "554".to_string(), "55101".to_string()];
        assert!(zones_cover(&zones, "Minneapolis", ""));
        assert!(zones_cover(&zones, "", "55401"), "554 prefix covers 55401");
        assert!(zones_cover(&zones, "", "55101"), "exact ZIP");
        assert!(!zones_cover(&zones, "Duluth", "55811"), "unlisted town + ZIP");
        assert!(!zones_cover(&zones, "", ""), "empty inputs never match");
        // A town name is never treated as a ZIP prefix.
        assert!(!zones_cover(&vec!["55".to_string()], "5500 Main", ""));
    }

    #[test]
    fn location_matches_zoned_unions_radius_and_zones() {
        let m = mk_multi();
        let locs = merchant_locations(&m);
        let mpls = locs.iter().find(|l| l.id == "mpls").unwrap(); // zones: minneapolis, 551; radius 25mi; delivery on
        let duluth = locs.iter().find(|l| l.id == "duluth").unwrap(); // no zones; delivery OFF
        // A far-away point NOT in radius, but the town is a listed zone -> covered.
        assert!(location_matches_zoned(&m, mpls, "", None, "Minneapolis", ""));
        // ZIP prefix zone match.
        assert!(location_matches_zoned(&m, mpls, "", None, "", "55155"));
        // Neither radius nor zone -> not covered.
        assert!(!location_matches_zoned(&m, mpls, "", None, "Fargo", "58102"));
        // Zone coverage requires the location to offer delivery: duluth has delivery off.
        assert!(!location_matches_zoned(&m, duluth, "", None, "Duluth", ""));
        // No geo signal at all -> matches (un-geofiltered listing).
        assert!(location_matches_zoned(&m, mpls, "", None, "", ""));
    }

    #[test]
    fn parse_locations_sanitizes_rejects_bad_radius_and_forces_cannabis_state() {
        // Angle brackets stripped, out-of-range radius rejected to 0 (same
        // fail-safe as the legacy save), in-range radius kept, cannabis state
        // forced, empty rows dropped, ids assigned/deduped.
        let body = json!({ "locations": [
            { "label": "<b>Main</b>", "state": "mn", "lat": 44.98, "lng": -93.26,
              "deliveryRadiusMi": 999999.0, "delivery": true, "pickup": false, "hours": "9-5" },
            { "label": "", "address": "", "city": "", "deliveryRadiusMi": 0.0 }, // empty -> dropped
            { "label": "Branch", "state": "ZZ", "deliveryRadiusMi": 15.0, "pickup": true }
        ]});
        // Non-cannabis: states respected (uppercased), one empty row dropped.
        let locs = parse_locations(&body, false, "");
        assert_eq!(locs.len(), 2);
        assert_eq!(locs[0].label, "bMain/b");
        assert_eq!(locs[0].state, "MN");
        assert_eq!(locs[0].delivery_radius_mi, 0.0); // out-of-range -> rejected to 0
        assert_eq!(locs[1].delivery_radius_mi, 15.0); // in range -> kept
        assert!(!locs[0].id.is_empty());
        assert_ne!(locs[0].id, locs[1].id); // unique ids
        // Cannabis: every location state is FORCED to the compliance state.
        let clocs = parse_locations(&body, true, "MN");
        assert!(clocs.iter().all(|l| l.state == "MN"));
    }

    #[test]
    fn order_rate_limit_eventually_blocks() {
        // A unique key so the test is independent of other calls. Within budget
        // for ORDER_RATE_MAX events, then blocked.
        let key = format!("test-order-rate-{}", now_unix());
        for _ in 0..ORDER_RATE_MAX {
            assert!(order_rate_ok(&key));
        }
        assert!(!order_rate_ok(&key), "rate limit should block past the budget");
    }

    #[test]
    fn order_view_carries_location_fields() {
        let mut o = mk_order("pickup", "placed");
        o.location_id = "duluth".into();
        o.location_label = "Duluth".into();
        let v = order_public_json(&o, false);
        assert_eq!(v["locationId"].as_str(), Some("duluth"));
        assert_eq!(v["locationLabel"].as_str(), Some("Duluth"));
        // Merchant view also carries it (so a branch can be told apart).
        let mv = order_merchant_json(&o);
        assert_eq!(mv["locationId"].as_str(), Some("duluth"));
    }

    #[test]
    fn admin_json_exposes_locations_without_secrets() {
        let m = mk_multi();
        let v = merchant_admin_json(&m);
        let locs = v["locations"].as_array().unwrap();
        assert_eq!(locs.len(), 2);
        assert!(locs.iter().any(|l| l["id"] == "mpls" && l["label"] == "Downtown"));
        // Still never the token.
        assert!(!v.to_string().contains("sekret-token-value"));
    }
}
