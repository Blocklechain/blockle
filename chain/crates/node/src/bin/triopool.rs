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
//! That was the first arrangement — alternate the parents, 50% each — and it
//! is no longer what a miner who names all three coins gets.
//!
//! TRUE MERGED MINING. ZKas, like BLOCK, accepts a KASPA block as its proof of
//! work. So Kaspa is the one parent and both other chains ride in its coinbase:
//!
//! ```text
//!   coinbase extra data:  ZKM1<64 hex>BLK1<64 hex>
//!
//!   KAS     100% of your hashrate — the parent block itself
//!   ZKAS    100% — aux block, proven by the Kaspa header
//!   BLOCK   100% — aux block, proven by the Kaspa header
//! ```
//!
//! One job, one hash, three targets. Nothing alternates and nothing is split.
//! Each chain still pays only when the hash clears THAT chain's target, so a
//! small miner will see BLOCK and ZKAS blocks long before a KAS one.
//!
//! A miner that names `kaspa:` without `zkas:` gets KAS + BLOCK. A miner that
//! names only `zkas:` mines ZKas natively as the parent, plus BLOCK, exactly as
//! before.
//!
//! A JOB IS COMPLETE OR IT IS NOT HANDED OUT. If a node behind one of the
//! chains a miner named is unreachable, the pool does not quietly issue work
//! with that chain missing: no job is built, work that has gone stale is
//! withdrawn, and the miner is disconnected so its failover pool takes over.
//! An operator who would rather keep the remaining chains earning opts in with
//! `--allow-partial`, and every degraded job is then logged.
//!
//! A CHAIN A MINER DID NOT NAME IS NOT MINED FOR ANYONE ELSE. A solo miner who
//! leaves `block:` out gets a job with no BLOCK commitment at all. The reward
//! is never redirected to the operator's wallet.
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
//! Three addresses are ~200 characters and some firmware stops at 127 (the
//! IceRiver KS0 Ultra does). Two ways around it, both optional:
//!
//!   * THE PASSWORD FIELD is scanned for the same tags, so the addresses can
//!     be spread across both fields.
//!   * AN ALIAS: a short name that stands for a whole username. The operator
//!     defines them (`--alias`, `--alias-file`), or a miner registers its own
//!     over the info port (`/alias?u=<username>`) and is handed a 16-character
//!     name derived from the addresses themselves — so a name can only ever
//!     resolve to the addresses it was computed from.
//!
//! ──────────────────────────────────────────────────────────────────────────────
//! TWO JOB FORMATS
//! ──────────────────────────────────────────────────────────────────────────────
//! kHeavyHash stratum has two `mining.notify` payloads in the wild: four u64
//! words plus a timestamp, and one 80-character hex string (IceRiver ASICs,
//! BzMiner). The miner announces itself in `mining.subscribe`, and the format
//! follows from that; `fmt=hex` or `fmt=words` in the password overrides it.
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
    /// The operator's cut of each BLOCK reward a MINER is paid, in basis
    /// points. Zero — the default — pays the miner everything.
    block_fee_bps: u32,
    listen: Option<String>,
    info_listen: Option<String>,
    poll: Duration,
    share_shift: u32,
    solo: bool,
    probe: bool,
    /// The ZKas genesis hash a `ZKM1` commitment binds to. Mainnet unless a
    /// test network is being mined.
    zkas_genesis: [u8; 32],
    /// Hand out a job that is missing a chain whose node is down, instead of
    /// refusing to build it. Off unless the operator asks.
    allow_partial: bool,
    /// Operator-defined aliases, lower-cased name -> full username.
    aliases: HashMap<String, String>,
    /// Where aliases are read from, and where registered ones are appended.
    alias_file: Option<String>,
}

/// The lane that can carry the other two: a Kaspa parent.
const KASPA: &str = "kaspa";
/// The chain that can be either a parent in its own right or a child of Kaspa.
const ZKAS: &str = "zkas";

impl Config {
    /// Can this pool merge-mine ZKas under a Kaspa parent? Only with both
    /// nodes configured.
    fn can_merge(&self) -> bool {
        self.parent(KASPA).is_some() && self.parent(ZKAS).is_some()
    }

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
  --block-payout <block1…>          BLOCK payout in pool mode, and where
                                    --block-fee is sent. NEVER a fallback: a
                                    solo miner who omits block: mines no BLOCK

OPTIONS
  --block-http <host:port>  BLOCK node --aux-http       [127.0.0.1:8445]
  --block-fee <percent>     operator's share of a BLOCK reward paid to a
                            miner's own block: address, sent to
                            --block-payout in the same coinbase   [0]
                            e.g. 1 = 99% miner / 1% operator. Needs a
                            BLOCK node that understands split payouts.
  --listen <host:port>      stratum listener            [off]
  --info <host:port>        HTTP status endpoint        [off]
  --poll <secs>             job refresh interval        [5]
  --share-shift <bits>      share target easier by 2^n  [16]
  --solo                    pay the MINER, not the pool
  --probe                   check every parent, report, exit
  --zkas-genesis <hex>      ZKas genesis the ZKM1 commitment binds to
                            [ZKas mainnet]
  --allow-partial           when a chain's node is down, keep handing out
                            jobs without that chain. Default: no incomplete
                            jobs — the miner is refused/disconnected instead
  --alias <name>=<username> a short name for a full username; repeatable
  --alias-file <path>       aliases, one `name username` per line; names
                            registered over the info port are appended here

STRATUM USERNAME
  kaspa:<kaspa address>block:<block address>zkas:<zkas address>

  Prefix-tagged, so order does not matter and no separator is needed. `+`
  between segments and a trailing `.worker` are accepted and ignored. Supply
  only the chains you want paid. Name all three and every hash counts for all
  three at once: Kaspa is the parent, ZKAS and BLOCK ride in its coinbase.

SHORT USERNAMES (firmware with a username length limit)
  * put some of the addresses in the PASSWORD field, same tags; or
  * use an alias:  <alias>.<worker>
    register one with   curl 'http://<info>/alias?u=<full username>'

PASSWORD OPTIONS (comma separated, all optional)
  fmt=hex | fmt=words       force the mining.notify job format
                            [by miner: IceRiver/BzMiner hex, others words]"
    );
    std::process::exit(2);
}

fn parse_args() -> Config {
    let mut c = Config {
        parents: Vec::new(),
        block_http: "127.0.0.1:8445".into(),
        block_payout: String::new(),
        block_fee_bps: 0,
        listen: None,
        info_listen: None,
        poll: Duration::from_secs(5),
        share_shift: 16,
        solo: false,
        probe: false,
        zkas_genesis: blockle_pow::zkas::ZKAS_MAINNET_GENESIS,
        allow_partial: false,
        aliases: HashMap::new(),
        alias_file: None,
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
            "--block-fee" => {
                c.block_fee_bps = parse_fee_percent(&value(i)).unwrap_or_else(|e| {
                    eprintln!("--block-fee {e}");
                    std::process::exit(2);
                })
            }
            "--listen" => c.listen = Some(value(i)),
            "--info" => c.info_listen = Some(value(i)),
            "--poll" => c.poll = Duration::from_secs(value(i).parse().unwrap_or_else(|_| usage())),
            "--share-shift" => c.share_shift = value(i).parse().unwrap_or_else(|_| usage()),
            "--zkas-genesis" => {
                c.zkas_genesis = hex::decode(value(i))
                    .ok()
                    .and_then(|b| <[u8; 32]>::try_from(b.as_slice()).ok())
                    .unwrap_or_else(|| {
                        eprintln!("--zkas-genesis wants 64 hex characters");
                        usage()
                    })
            }
            "--alias" => {
                let spec = value(i);
                match parse_alias_line(&spec) {
                    Some((name, user)) => {
                        c.aliases.insert(name, user);
                    }
                    None => {
                        eprintln!(
                            "--alias wants <name>=<username>, the name 1-32 of a-z 0-9 _ -, got {spec:?}"
                        );
                        std::process::exit(2);
                    }
                }
            }
            "--alias-file" => c.alias_file = Some(value(i)),
            "--allow-partial" => {
                c.allow_partial = true;
                took_value = false;
            }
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

/// `--block-fee`'s percentage as basis points.
///
/// Parsed as decimal text rather than through a float, so `0.29` is 29 basis
/// points and not 28.999…. Two decimal places is the whole resolution of a
/// basis point; a third is refused rather than rounded, because a fee is the
/// one number an operator must not have silently adjusted.
///
/// Capped below half. The cut comes out of a reward the MINER earned and named
/// an address for; a bridge taking most of it is a misconfiguration, not a fee.
fn parse_fee_percent(s: &str) -> Result<u32, String> {
    let digits = |t: &str| !t.is_empty() && t.bytes().all(|b| b.is_ascii_digit());
    let (whole, frac) = match s.split_once('.') {
        Some((w, f)) if digits(f) => (w, f),
        Some(_) => ("", ""), // "1." or "1.x": refused below
        None => (s, ""),
    };
    if !digits(whole) || frac.len() > 2 {
        return Err(format!("wants a percentage with at most two decimals, got {s:?}"));
    }
    let whole: u32 = whole.parse().map_err(|_| format!("{s:?} is out of range"))?;
    let frac: u32 = format!("{frac:0<2}").parse().unwrap_or(0);
    let bps = whole.saturating_mul(100).saturating_add(frac);
    if bps >= 5_000 {
        return Err(format!("{s}% is not a fee: it must be below 50"));
    }
    Ok(bps)
}

/// What `createauxblock` is asked to pay for this job's BLOCK reward.
///
/// A plain address unless a fee is configured AND the miner named an address of
/// its own. In pool mode the reward already goes to `--block-payout`, and a
/// split of an address with itself is not a split. (A solo miner who left
/// `block:` out never reaches this: their job carries no BLOCK work at all.)
///
/// The miner is listed FIRST and the operator LAST: the node gives integer
/// rounding dust to the last recipient, so the operator's cut is the remainder
/// — at most one base unit more than its exact share, never the miner's loss
/// beyond that single unit.
fn block_payouts(cfg: &Config, miner_addr: &str) -> Value {
    if cfg.block_fee_bps == 0 || miner_addr.eq_ignore_ascii_case(&cfg.block_payout) {
        return json!(miner_addr);
    }
    json!([
        [miner_addr, 10_000 - cfg.block_fee_bps],
        [cfg.block_payout, cfg.block_fee_bps],
    ])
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

// ── short usernames: aliases and the password field ──────────────────────────

/// The most aliases one pool will hold. Registration is open to anyone who can
/// reach the info port, so it needs a ceiling; this one is ~15 MB of text.
const ALIAS_CAP: usize = 50_000;

/// Is this usable as an alias name?
///
/// Short, lower-case, and free of every address tag: a name containing
/// `block1` or `kaspa:` would be read as an address by `parse_payouts` before
/// it was ever looked up.
fn alias_name_ok(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 32
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
        && !TAGS.iter().any(|(tag, _)| name.contains(tag))
}

/// One alias definition: `name=username` or `name username`.
fn parse_alias_line(line: &str) -> Option<(String, String)> {
    let line = line.trim();
    if line.is_empty() || line.starts_with('#') {
        return None;
    }
    let (name, user) = line.split_once(|c: char| c == '=' || c.is_whitespace())?;
    let (name, user) = (name.trim().to_lowercase(), user.trim());
    if !alias_name_ok(&name) || user.is_empty() {
        return None;
    }
    Some((name, user.to_string()))
}

fn load_alias_file(path: &str) -> HashMap<String, String> {
    std::fs::read_to_string(path)
        .map(|text| text.lines().filter_map(parse_alias_line).collect())
        .unwrap_or_default()
}

/// The username these payouts spell, in one fixed order.
///
/// This is what an alias stores and what its name is derived from, so the same
/// three addresses always give the same alias however the miner typed them.
fn canonical_username(p: &Payouts) -> String {
    let mut out = String::new();
    for prefix in [KASPA, ZKAS] {
        if let Some(a) = p.parents.get(prefix) {
            out.push_str(a);
        }
    }
    if let Some(b) = &p.block {
        out.push_str("block:");
        out.push_str(&b.to_lowercase());
    }
    out
}

/// The alias a set of payouts registers under: `trio` + 12 hex characters of a
/// hash of the addresses.
///
/// DERIVED, NOT CHOSEN, and that is the security property. Registration is
/// open, so a chosen name could be squatted or pointed somewhere else; a
/// derived one can only ever stand for the addresses it was computed from.
/// Hex contains none of the letters an address tag needs, so the name can
/// never be mistaken for an address.
fn alias_code(p: &Payouts) -> String {
    let h = blockle_core::hash::blake2b_256(canonical_username(p).as_bytes());
    format!("trio{}", hex::encode(&h[..6]))
}

/// What the password field asked for, beyond addresses.
#[derive(Default, Debug, Clone, PartialEq)]
struct LoginOpts {
    format: Option<JobFormat>,
}

/// Turn the two `mining.authorize` fields into payouts.
///
///   1. The username is scanned for address tags, as it always was.
///   2. A username naming NO address is looked up as an alias.
///   3. The password is scanned for the same tags, and fills in any chain the
///      username left out. It never overrides the username: two different
///      addresses for one chain is a typo to be refused, not resolved.
///
/// `lookup` is a parameter so all of this is testable without a pool.
fn resolve_login(
    user: &str,
    pass: &str,
    lookup: &dyn Fn(&str) -> Option<String>,
) -> Result<(Payouts, LoginOpts), String> {
    let mut p = parse_payouts(user);
    if p.parents.is_empty() && p.block.is_none() {
        let name = user.split('.').next().unwrap_or("").trim().to_lowercase();
        if alias_name_ok(&name) {
            if let Some(full) = lookup(&name) {
                let worker = p.worker.take();
                p = parse_payouts(&full);
                if worker.is_some() {
                    p.worker = worker;
                }
            }
        }
    }

    let mut opts = LoginOpts::default();
    let mut rest = String::new();
    for token in pass.split(|c: char| c == ',' || c == ';' || c.is_whitespace()) {
        let lower = token.to_lowercase();
        if let Some(v) = lower.strip_prefix("fmt=") {
            opts.format = Some(match v {
                "hex" | "iceriver" | "big" => JobFormat::Hex,
                "words" | "int" | "legacy" => JobFormat::Words,
                _ => return Err(format!("password option fmt={v:?} is not hex or words")),
            });
        } else {
            rest.push_str(token);
        }
    }
    let q = parse_payouts(&rest.replace('.', ""));
    for (prefix, addr) in q.parents {
        match p.parents.get(&prefix) {
            Some(have) if *have != addr => {
                return Err(format!(
                    "username and password name two different {prefix}: addresses"
                ))
            }
            Some(_) => {}
            None => {
                p.parents.insert(prefix, addr);
            }
        }
    }
    match (&p.block, q.block) {
        (Some(have), Some(b)) if !have.eq_ignore_ascii_case(&b) => {
            return Err("username and password name two different block: addresses".into())
        }
        (None, Some(b)) => p.block = Some(b),
        _ => {}
    }
    Ok((p, opts))
}

// ── miner dialects ───────────────────────────────────────────────────────────

/// How `mining.notify` carries the work.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum JobFormat {
    /// `[job_id, [u64; 4], timestamp]` — the original kaspa-stratum layout.
    Words,
    /// `[job_id, <80 hex chars>]` — IceRiver ASICs and BzMiner.
    Hex,
}

/// The format a miner wants, from the name it gave in `mining.subscribe`.
///
/// The same rule every public Kaspa stratum bridge uses, because the firmware
/// was written against those bridges: IceRiver and BzMiner take the hex string,
/// everything else takes the words.
fn format_for_app(app: &str) -> JobFormat {
    let a = app.to_lowercase();
    if a.contains("iceriver") || a.contains("icemining") || a.contains("icm") || a.contains("bzminer")
    {
        JobFormat::Hex
    } else {
        JobFormat::Words
    }
}

/// Bitmain firmware takes its extranonce in the subscribe REPLY and rejects a
/// pool that assigns one any other way.
fn is_bitmain(app: &str) -> bool {
    let a = app.to_lowercase();
    a.contains("godminer") || a.contains("bitmain") || a.contains("antminer")
}

/// The 80-character job string: `pre_pow_hash` as plain hex, then the
/// timestamp as 8 little-endian bytes.
fn job_hex(header: &KaspaHeader, timestamp: u64) -> String {
    let mut s = hex::encode(header.pre_pow_hash());
    s.push_str(&hex::encode(timestamp.to_le_bytes()));
    s
}

/// The 64-bit nonce a submission means.
///
/// A miner that honours the extranonce sends only ITS part — the low bytes —
/// and expects the pool to put the assigned prefix back. One that ignores it
/// sends all 16 hex characters. Length tells them apart: anything short enough
/// to fit beside the prefix is a suffix.
fn full_nonce(raw: &str, extranonce: &str) -> Result<u64, String> {
    let s = raw.trim();
    let s = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")).unwrap_or(s);
    if s.is_empty() || s.len() > 16 {
        return Err(format!("unparseable nonce {raw:?}"));
    }
    let joined = if !extranonce.is_empty() && s.len() + extranonce.len() <= 16 {
        format!("{extranonce}{s:0>width$}", width = 16 - extranonce.len())
    } else {
        s.to_string()
    };
    u64::from_str_radix(&joined, 16).map_err(|_| format!("unparseable nonce {raw:?}"))
}

/// Decode `%XX` in a query-string value. `+` is left alone: it is a legal
/// separator inside a username, and the parser ignores it either way.
fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        let pair = (b[i] == b'%')
            .then(|| b.get(i + 1..i + 3))
            .flatten()
            .and_then(|h| std::str::from_utf8(h).ok())
            .and_then(|h| u8::from_str_radix(h, 16).ok());
        match pair {
            Some(v) => {
                out.push(v);
                i += 3;
            }
            None => {
                out.push(b[i]);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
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
    /// Where this job's BLOCK reward goes. `None` means the job carries NO
    /// BLOCK work: a solo miner who named no `block:` address is not mined
    /// for on anyone else's behalf.
    block_addr: Option<String>,
    /// Set only on a `kaspa` lane: the ZKas address to merge-mine to. The
    /// payout is baked into the ZKas template, so it is part of the key for
    /// the same reason `parent_addr` is.
    zkas_addr: Option<String>,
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
    /// The BLOCK aux work this job commits to. `None` when the miner named no
    /// `block:` address, or — under `--allow-partial` only — when the BLOCK
    /// node could not supply any.
    block: Option<BlockHalf>,
    parent_bits: u32,
    share_target: U256,
    /// The timestamp handed to the miner. Validation uses this value, not the
    /// clock: the miner is grinding a nonce over a fixed header.
    timestamp: u64,
    /// Mempool transactions dropped by the coinbase-only rebuild. Reported,
    /// never hidden.
    dropped_txs: usize,
    /// The ZKas block this Kaspa job also commits to, and that node's
    /// endpoint. `None` on a native lane, when the miner named no `zkas:`
    /// address, or when the ZKas node could not supply a template.
    zkas: Option<(trio::ZkasChild, String)>,
}

/// The BLOCK aux work one job commits to.
struct BlockHalf {
    /// The hash as `createauxblock` returned it: `submitauxblock`'s lookup key.
    hash_hex: String,
    /// The height the work was minted for, so an accepted BLOCK can be
    /// reported with a height instead of just a hash.
    height: u64,
    bits: u32,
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
    /// Keys whose refresh is currently failing: since when, and why.
    failing: HashMap<JobKey, (Instant, String)>,
    /// Keys whose work has been WITHDRAWN because it could not be refreshed
    /// for `stale_after`. Every client on such a key is disconnected.
    down: HashMap<JobKey, String>,
    stats: Stats,
    clients: u64,
}

/// How long a key may go without a fresh job before its work is withdrawn.
///
/// A miner left on the last good job after a node dies is hashing a template
/// that gets staler by the second, for blocks that will be orphaned or refused
/// — while reporting a perfectly healthy hashrate. Three missed refreshes is
/// past any blip; after that the honest thing is to let go of the miner so its
/// failover pool takes it.
fn stale_after(poll: Duration) -> Duration {
    (poll * 3).max(Duration::from_secs(15))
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

/// The share target: the EASIEST of the real targets, shifted further easy.
///
/// Derived rather than configured, because the one thing it must never be is
/// harder than a real target — that silently discards found blocks. Shifting
/// from the easier of the two makes that impossible by construction.
fn share_target(parent: U256, block: Option<U256>, zkas: Option<U256>, shift: u32) -> U256 {
    let mut easier = parent;
    for other in [block, zkas].into_iter().flatten() {
        if other > easier {
            easier = other;
        }
    }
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
    build_job_inner(cfg, key)
}

/// Read `createauxblock`'s reply into the work a job commits to, and the hash
/// to commit.
fn block_half(aux: &Value, payouts: &Value) -> Result<(BlockHalf, [u8; 32]), String> {
    // A SPLIT MUST BE CONFIRMED, NOT ASSUMED. A BLOCK node from before split
    // payouts reads only a string in that position; handed an array it falls
    // back to ITS OWN wallet and returns perfectly good-looking work. Mining
    // that would pay neither the miner nor the operator. A node that
    // understood echoes the payouts back, so anything else stops the job here.
    // Compared without regard to case: the node echoes addresses in canonical
    // form, and a miner may have typed theirs in capitals.
    let same = |a: &Value, b: &Value| a.to_string().eq_ignore_ascii_case(&b.to_string());
    if payouts.is_array() && !aux.get("payouts").is_some_and(|got| same(got, payouts)) {
        return Err(format!(
            "createauxblock did not confirm the --block-fee split (asked {payouts}, node said {}) \
             — the BLOCK node is too old for split payouts; upgrade it or drop --block-fee",
            aux.get("payouts").cloned().unwrap_or(Value::Null)
        ));
    }
    let hash_hex = aux
        .get("hash")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no hash")?
        .to_string();
    // Absent rather than fatal: a height is for display, and refusing to build
    // work because a cosmetic field moved would stop the pool mining.
    let height = aux.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
    let bits_hex = aux
        .get("bits")
        .and_then(|v| v.as_str())
        .ok_or("createauxblock: no bits")?;
    let bits = u32::from_str_radix(bits_hex, 16)
        .map_err(|_| format!("createauxblock: bad bits {bits_hex}"))?;
    // The hash to COMMIT is the reverse of the string just read: the RPC
    // displays hashes byte-reversed, consensus compares the internal order.
    // `hash_hex` stays as the node sent it — it is `submitauxblock`'s lookup
    // key. See `trio::aux_work_hash`.
    let commit: [u8; 32] =
        trio::aux_work_hash(&hash_hex).map_err(|e| format!("createauxblock: {e}"))?;
    Ok((BlockHalf { hash_hex, height, bits }, commit))
}

fn build_job_inner(cfg: &Config, key: &JobKey) -> Result<Job, String> {
    let parent = cfg
        .parent(&key.lane)
        .ok_or_else(|| format!("no --parent configured for {}", key.lane))?;

    /*
     * THE BLOCK HALF. Skipped entirely when the miner named no BLOCK address.
     *
     * An UNREACHABLE node is the one failure `--allow-partial` may paper over.
     * A node that answers but cannot be trusted with the payout (see the split
     * check below) always stops the job: degrading there would not be mining
     * fewer coins, it would be mining them to the wrong wallet.
     */
    let block: Option<(BlockHalf, [u8; 32])> = match &key.block_addr {
        None => None,
        Some(block_addr) => {
            // Algo "kaspa", NOT "kheavyhash": the latter is a different,
            // synthetic 80-byte-parent lane whose work no Kaspa header can
            // ever satisfy.
            let payouts = block_payouts(cfg, block_addr);
            match block_rpc(cfg, "createauxblock", json!([payouts, "kaspa"])) {
                Ok(aux) => Some(block_half(&aux, &payouts)?),
                Err(e) if cfg.allow_partial => {
                    eprintln!("[triopool] BLOCK half unavailable, job built without it: {e}");
                    None
                }
                Err(e) => {
                    return Err(format!(
                        "BLOCK node unavailable, and a job without its BLOCK half is not \
                         handed out (--allow-partial changes that): {e}"
                    ))
                }
            }
        }
    };

    /*
     * THE ZKAS CHILD, fetched BEFORE the Kaspa template because its commitment
     * has to go into that template's coinbase.
     *
     * A failure here FAILS THE JOB unless the operator passed
     * `--allow-partial`. The miner asked for three coins; a job carrying two
     * looks identical on the wire, so handing it out means the miner loses a
     * chain without any way to know. Refusing lets its failover pool take
     * over. A node that is up but not synced counts as down: a block built on
     * its template would be an orphan.
     */
    let mut zkas_note: Option<String> = None;
    let zkas: Option<(trio::ZkasChild, String)> = match (&key.zkas_addr, cfg.parent(ZKAS)) {
        (Some(addr), Some(zp)) if key.lane == KASPA => {
            let built = parent_rpc(
                &zp.ws,
                "getBlockTemplate",
                json!({ "payAddress": addr, "extraData": Vec::<u8>::new() }),
            )
            .and_then(|t| {
                if t.get("isSynced").and_then(|v| v.as_bool()) == Some(false) {
                    Err("the ZKas node is NOT synced".to_string())
                } else {
                    trio::zkas_child(&t, &cfg.zkas_genesis)
                }
            });
            match built {
                Ok(child) => Some((child, zp.ws.clone())),
                Err(e) if cfg.allow_partial => {
                    zkas_note = Some(e);
                    None
                }
                Err(e) => {
                    return Err(format!(
                        "ZKAS node unavailable, and a job without its ZKAS half is not \
                         handed out (--allow-partial changes that): {e}"
                    ))
                }
            }
        }
        _ => None,
    };
    if let Some(e) = &zkas_note {
        eprintln!("[triopool] ZKAS half unavailable, job built without it: {e}");
    }

    // `extraData` is a BYTE ARRAY on this transport. A JSON string yields only
    // "request deserialization error", with no hint which field is at fault.
    // ZKM1 first, then BLK1 — both scanners are position-free, so the order is
    // only a convention, the one ZKas's own documentation shows.
    let mut tag_text = String::new();
    if let Some((child, _)) = &zkas {
        tag_text.push_str(&blockle_pow::zkas::format_commitment(&child.commitment));
    }
    if let Some((_, commit)) = &block {
        tag_text.push_str(&trio::commitment_for_hash(commit));
    }
    let tag: Vec<u8> = tag_text.into_bytes();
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

    if let Some((_, commit)) = &block {
        match blockle_pow::kaspa::find_block_commitment(&coinbase.payload) {
            Some(got) if got == *commit => {}
            Some(_) => return Err("template commits a different BLOCK header".into()),
            None => {
                return Err(
                    "no BLK1 commitment in the template coinbase — extraData did not survive"
                        .into(),
                )
            }
        }
    }
    if !blockle_pow::kaspa::coinbase_is_in_block(&header, &coinbase, &[]) {
        return Err("coinbase does not fold to the rebuilt hash_merkle_root".into());
    }
    // The ZKas commitment, under ZKas's own rule (exactly one ZKM1, no ZKMM).
    // Checked on every job: a payload that ran out of room would otherwise
    // surface only as a refused ZKas block.
    if let Some((child, _)) = &zkas {
        match blockle_pow::zkas::find_commitment(&coinbase.payload) {
            Some(got) if got == child.commitment => {}
            Some(_) => return Err("template commits a different ZKas block".into()),
            None => {
                return Err(format!(
                    "no usable ZKM1 commitment in the Kaspa coinbase ({} payload bytes) — \
                     extraData did not survive, or the payload is full",
                    coinbase.payload.len()
                ))
            }
        }
    }
    if blockle_pow::kaspa::parse_header(&header.encode()).is_none() {
        return Err("re-serialised parent header is not canonical".into());
    }

    let parent_bits = header.bits;
    let parent_target = compact_to_target(parent_bits)
        .ok_or_else(|| format!("parent bits {parent_bits:08x} are not a valid target"))?;
    let block = block.map(|(half, _)| half);
    let block_target = match &block {
        Some(b) => Some(
            compact_to_target(b.bits)
                .ok_or_else(|| format!("BLOCK bits {:08x} are not a valid target", b.bits))?,
        ),
        None => None,
    };
    let zkas_target = match &zkas {
        Some((child, _)) => Some(
            compact_to_target(child.bits)
                .ok_or_else(|| format!("ZKas bits {:08x} are not a valid target", child.bits))?,
        ),
        None => None,
    };

    Ok(Job {
        key: key.clone(),
        ws: parent.ws.clone(),
        id: JOB_SEQ.fetch_add(1, Ordering::Relaxed),
        timestamp: header.timestamp,
        share_target: share_target(parent_target, block_target, zkas_target, cfg.share_shift),
        zkas,
        template,
        header,
        coinbase,
        block,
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

/// Submit the ZKas block this job carries, proven by the solved Kaspa header.
/// Returns the hash ZKas will know the block by.
fn submit_zkas(job: &Job, solved: &KaspaHeader) -> Result<[u8; 32], String> {
    let (child, ws) = job.zkas.as_ref().ok_or("job carries no ZKas block")?;
    let (block, hash) = trio::zkas_block_for_submit(child, solved, &job.coinbase, &[])?;
    let reply = parent_rpc(
        ws,
        "submitBlock",
        json!({ "block": block, "allowNonDAABlocks": false }),
    )?;
    let report = reply.get("report").map(|r| r.to_string()).unwrap_or_default();
    if report.to_lowercase().contains("reject") {
        Err(format!("zkas rejected the merged block: {report}"))
    } else {
        Ok(hash)
    }
}

/// Does ZKas accept the SHAPE of a merged block built from this job?
///
/// Same idea as `structural_check`: the Kaspa header is unsolved, so the only
/// legitimate objection is the proof of work. A complaint about the witness —
/// its encoding, its size, the request itself — is a real defect, and this is
/// where it is found instead of at the first ZKas block.
fn zkas_structural_check(job: &Job) -> Result<String, String> {
    let (child, ws) = job.zkas.as_ref().ok_or("job carries no ZKas block")?;
    let mut unsolved = job.header.clone();
    unsolved.nonce = 0;
    unsolved.timestamp = job.timestamp;
    let (block, _) = trio::zkas_block_for_submit(child, &unsolved, &job.coinbase, &[])?;
    let ours = match parent_rpc(
        ws,
        "submitBlock",
        json!({ "block": block, "allowNonDAABlocks": false }),
    ) {
        Ok(v) => v.to_string(),
        Err(e) => e,
    };
    let flat = ours.to_lowercase().replace(['-', '_'], " ");
    if flat.contains("proof of work") {
        Ok(format!("witness decoded, refused for the PoW only: {ours}"))
    } else {
        Err(format!("did not reach the proof-of-work check: {ours}"))
    }
}

/// Submit the BLOCK auxpow proving this parent did the work.
fn submit_block(cfg: &Config, job: &Job, solved: &KaspaHeader) -> Result<(), String> {
    let half = job.block.as_ref().ok_or("job carries no BLOCK work")?;
    let auxpow = trio::auxpow_json(&job.coinbase, &[], solved);
    block_rpc(cfg, "submitauxblock", json!([half.hash_hex, auxpow])).map(|_| ())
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

fn notify_for(job: &Job, format: JobFormat) -> Value {
    let params = match format {
        JobFormat::Words => {
            json!([job.id.to_string(), pre_pow_words(&job.header), job.timestamp])
        }
        JobFormat::Hex => json!([job.id.to_string(), job_hex(&job.header, job.timestamp)]),
    };
    json!({ "method": "mining.notify", "params": params })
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
    /// Lower-cased alias -> full username: the operator's, the file's, and
    /// whatever has been registered since.
    aliases: Mutex<HashMap<String, String>>,
    started: Instant,
}

impl Pool {
    /// The keys a miner with these payouts should be given work for.
    ///
    /// One per parent they named an address for. Both parents means they
    /// alternate between them — and BLOCK, merge-mined on every job, gets all
    /// of their hashrate either way.
    fn keys_for(&self, p: &Payouts) -> Result<Vec<JobKey>, String> {
        keys_for(&self.cfg, p)
    }

    /// The keys used in pool mode.
    fn pool_keys(&self) -> Vec<JobKey> {
        pool_keys(&self.cfg)
    }
}

/// See [`Pool::keys_for`]. A free function so the routing — which is the whole
/// difference between merged and alternating mining — can be tested without a
/// running pool.
fn keys_for(cfg: &Config, p: &Payouts) -> Result<Vec<JobKey>, String> {
    {
        /*
         * NO FALLBACK. A miner who names no `block:` address gets a job with
         * no BLOCK work in it. This used to default to `--block-payout`, which
         * meant a miner who forgot a segment — or whose firmware truncated it —
         * mined BLOCK for the operator without either side being told.
         */
        let block = p.block.clone();
        if let Some(b) = &block {
            if !b.to_lowercase().starts_with("block1") {
                return Err(format!("{b:?} is not a block1… address"));
            }
        }

        // Every address is shape-checked up front, including a ZKas one that is
        // about to become a child rather than a lane of its own.
        for parent in &cfg.parents {
            if let Some(addr) = p.parents.get(&parent.prefix) {
                if !looks_like_address(addr, &parent.prefix) {
                    return Err(format!(
                        "{addr:?} is not a well-formed {}: address",
                        parent.prefix
                    ));
                }
            }
        }
        // Both parents named, both nodes configured: ONE Kaspa job carrying
        // ZKas and BLOCK. No second key, so nothing to alternate.
        let merged = cfg.can_merge()
            && p.parents.contains_key(KASPA)
            && p.parents.contains_key(ZKAS);

        let mut keys = Vec::new();
        for parent in &cfg.parents {
            let Some(addr) = p.parents.get(&parent.prefix) else {
                continue;
            };
            if merged && parent.prefix == ZKAS {
                continue;
            }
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
                zkas_addr: if merged && parent.prefix == KASPA {
                    p.parents.get(ZKAS).cloned()
                } else {
                    None
                },
            });
        }
        if keys.is_empty() {
            let want: Vec<String> = cfg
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
}

/// The keys used in pool mode: one merged Kaspa key when both nodes are
/// configured, otherwise the configured address for every parent.
fn pool_keys(cfg: &Config) -> Vec<JobKey> {
    {
        let merged = cfg.can_merge();
        cfg.parents
            .iter()
            .filter(|p| !(merged && p.prefix == ZKAS))
            .map(|p| JobKey {
                lane: p.prefix.clone(),
                parent_addr: p.payout.clone(),
                block_addr: Some(cfg.block_payout.clone()),
                zkas_addr: if merged && p.prefix == KASPA {
                    cfg.parent(ZKAS).map(|z| z.payout.clone())
                } else {
                    None
                },
            })
            .collect()
    }
}

impl Pool {
    /// Register interest in a key and build its first job immediately.
    ///
    /// Built here rather than on the next poll tick so a miner that has just
    /// authorized is not idle for up to `--poll` seconds. In solo mode that is
    /// every single connection.
    ///
    /// An `Err` means there is NO work for this key right now. Interest is
    /// still registered, so the caller either `unwant`s it (and refuses the
    /// miner) or leaves the refresh loop to keep trying.
    fn want(self: &Arc<Self>, key: &JobKey) -> Result<(), String> {
        let fresh = {
            let mut sh = self.shared.lock().unwrap();
            *sh.wanted.entry(key.clone()).or_insert(0) += 1;
            !sh.current.contains_key(key)
        };
        if fresh {
            let job = build_job(&self.cfg, key)?;
            let mut sh = self.shared.lock().unwrap();
            sh.failing.remove(key);
            sh.down.remove(key);
            sh.publish(Arc::new(job));
        }
        Ok(())
    }

    /// The username an alias stands for. A miss re-reads the alias file once,
    /// so an operator can add a line without restarting the pool.
    fn lookup_alias(&self, name: &str) -> Option<String> {
        if let Some(u) = self.aliases.lock().unwrap().get(name) {
            return Some(u.clone());
        }
        let path = self.cfg.alias_file.as_ref()?;
        let fresh = load_alias_file(path);
        let mut map = self.aliases.lock().unwrap();
        for (k, v) in fresh {
            map.entry(k).or_insert(v);
        }
        map.get(name).cloned()
    }

    /// Register the alias for a full username and say what it is.
    ///
    /// Open to anyone who can reach the info port, which is safe because the
    /// name is derived from the addresses: registering can only ever create
    /// the one name that already belongs to those addresses.
    fn register_alias(&self, username: &str) -> Result<Value, String> {
        if !self.cfg.solo {
            return Err("aliases only mean something in --solo mode".into());
        }
        let p = parse_payouts(username.split('.').next().unwrap_or(""));
        // The same checks an authorize would run, so a name is never handed
        // out for a username the pool would then refuse.
        keys_for(&self.cfg, &p)?;
        let (name, full) = (alias_code(&p), canonical_username(&p));
        let mut map = self.aliases.lock().unwrap();
        match map.get(&name) {
            Some(have) if *have == full => {}
            Some(_) => return Err(format!("alias {name} is taken by other addresses")),
            None => {
                if map.len() >= ALIAS_CAP {
                    return Err("this pool's alias table is full".into());
                }
                if let Some(path) = &self.cfg.alias_file {
                    std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(path)
                        .and_then(|mut f| writeln!(f, "{name} {full}"))
                        .map_err(|e| format!("cannot save the alias: {e}"))?;
                }
                map.insert(name.clone(), full);
            }
        }
        Ok(json!({
            "alias": name,
            "username": format!("{name}.<worker>"),
            "kaspa": p.parents.get(KASPA),
            "zkas": p.parents.get(ZKAS),
            "block": p.block,
            // False means it lives in memory only and is gone at the next
            // restart: the operator did not pass --alias-file.
            "persistent": self.cfg.alias_file.is_some(),
        }))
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
            sh.failing.remove(key);
            sh.down.remove(key);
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
            if let Err(e) = self.want(k) {
                eprintln!("[triopool] no {} job for miner {id} yet: {e}", k.lane);
            }
        }
        let mut sent: HashMap<JobKey, u64> = HashMap::new();
        let mut rr = 0usize;
        let mut worker = String::new();
        let mut line = String::new();
        // What the miner said it is, in `mining.subscribe`. Decides the job
        // format and how the extranonce is delivered.
        let mut app = String::new();
        let mut format_override: Option<JobFormat> = None;
        let mut extranonce = String::new();
        let mut authorized = false;

        loop {
            /*
             * WITHDRAWN WORK ENDS THE CONNECTION.
             *
             * If a chain this miner asked for has been unreachable long enough
             * for its work to be withdrawn, there is nothing honest left to
             * send: not the stale job, and not a fresh one with a chain
             * missing. Closing the socket is the only signal every firmware
             * understands, and it is what makes a failover pool take over.
             */
            let dead = {
                let sh = self.shared.lock().unwrap();
                keys.iter().find_map(|k| sh.down.get(k).cloned())
            };
            if let Some(why) = dead {
                println!("[triopool] miner {id} dropped — no complete job available: {why}");
                break;
            }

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
                        || send_line(
                            &mut out,
                            &notify_for(&job, format_override.unwrap_or_else(|| format_for_app(&app))),
                        )
                        .is_err()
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
                    app = msg
                        .get("params")
                        .and_then(|p| p.get(0))
                        .and_then(|a| a.as_str())
                        .unwrap_or("")
                        .to_string();
                    let bitmain = is_bitmain(&app);
                    println!(
                        "[triopool] miner {id} is {app:?} -> {:?} jobs",
                        format_for_app(&app)
                    );
                    /*
                     * A per-connection extranonce keeps two miners off the
                     * same nonce range. Two bytes, delivered after authorize —
                     * except to Bitmain firmware, which takes it in this reply
                     * and is given none, so it owns the whole nonce.
                     */
                    extranonce = if bitmain { String::new() } else { format!("{:04x}", id & 0xffff) };
                    let result = if bitmain {
                        json!([null, "", 8])
                    } else {
                        json!([true, "EthereumStratum/1.0.0"])
                    };
                    let mut ok = send_line(
                        &mut out,
                        &json!({ "id": req_id, "result": result, "error": null }),
                    )
                    .is_ok();
                    // Subscribed AFTER authorizing: the extranonce is already
                    // overdue, so it goes out now.
                    if ok && authorized && !extranonce.is_empty() {
                        ok = send_line(
                            &mut out,
                            &json!({ "method": "mining.set_extranonce", "params": [extranonce] }),
                        )
                        .is_ok();
                    }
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

                    let pass = msg
                        .get("params")
                        .and_then(|p| p.get(1))
                        .and_then(|w| w.as_str())
                        .unwrap_or("")
                        .to_string();

                    // The reply, then the extranonce, then — at the top of the
                    // loop — difficulty and the first job. IceRiver firmware
                    // wants exactly that order and drops a pool that makes it
                    // wait for work.
                    let accept = |out: &mut TcpStream| -> bool {
                        send_line(out, &json!({ "id": req_id, "result": true, "error": null }))
                            .is_ok()
                            && (extranonce.is_empty()
                                || send_line(
                                    out,
                                    &json!({
                                        "method": "mining.set_extranonce",
                                        "params": [extranonce],
                                    }),
                                )
                                .is_ok())
                    };

                    if !self.cfg.solo {
                        println!("[triopool] miner {id} authorized as {worker:?}");
                        // Addresses mean nothing in pool mode, but the format
                        // option does. A password that is not options is fine.
                        if let Ok((_, opts)) = resolve_login("", &pass, &|_| None) {
                            format_override = opts.format;
                        }
                        if !accept(&mut out) {
                            break;
                        }
                        authorized = true;
                        sent.clear();
                        continue;
                    }

                    // Authorizing twice replaces the first set of payouts.
                    for k in keys.drain(..) {
                        self.unwant(&k);
                    }
                    let ready = resolve_login(&worker, &pass, &|n| self.lookup_alias(n))
                        .and_then(|(p, o)| self.keys_for(&p).map(|k| (p, o, k)))
                        .and_then(|(p, o, k)| {
                            /*
                             * EVERY key must have work before the miner is let
                             * in. A miner authorized onto a key whose node is
                             * down would sit connected and idle — which its
                             * firmware reports as "pool alive", so it never
                             * fails over.
                             */
                            for (n, key) in k.iter().enumerate() {
                                if let Err(e) = self.want(key) {
                                    for wanted in &k[..=n] {
                                        self.unwant(wanted);
                                    }
                                    return Err(format!("no complete job available: {e}"));
                                }
                            }
                            Ok((p, o, k))
                        });
                    match ready {
                        Ok((payouts, opts, k)) => {
                            let lanes: Vec<&str> = k.iter().map(|x| x.lane.as_str()).collect();
                            println!(
                                "[triopool] miner {id} SOLO on [{}] -> block {} (worker {:?})",
                                lanes.join(", "),
                                k[0].block_addr.as_deref().unwrap_or(
                                    "NOT MINED: no block: address named, and nobody else is paid instead"
                                ),
                                payouts.worker.clone().unwrap_or_default()
                            );
                            keys = k;
                            format_override = opts.format;
                            sent.clear();
                            if !accept(&mut out) {
                                break;
                            }
                            authorized = true;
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
                    // Three params put the nonce third; the five-param
                    // EthereumStratum layout puts it last.
                    let n_params = params.as_array().map(|a| a.len()).unwrap_or(0);
                    let nonce_at = if n_params >= 5 { 4 } else { 2 };
                    let nonce_raw = params.get(nonce_at).and_then(|v| v.as_str()).unwrap_or("");
                    let reply = match self.handle_submit(job_id, nonce_raw, &worker, &extranonce) {
                        Ok(()) => json!({ "id": req_id, "result": true, "error": null }),
                        Err((code, text)) => {
                            /*
                             * THE SUBMIT AS IT ARRIVED, for the first few
                             * rejections only.
                             *
                             * This reads the job id and the nonce and nothing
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
                                     (only [1]=job and [{}]=nonce are read)",
                                    sh.stats.submit_logs, REJECT_LOG_CAP, n, params, nonce_at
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
        extranonce: &str,
    ) -> Result<(), (i32, String)> {
        let nonce = full_nonce(nonce_raw, extranonce).map_err(|e| (20, e))?;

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
        if let Some((child, _)) = &job.zkas {
            if trio::pow_meets_bits(&pow, child.bits) {
                println!("[triopool] *** ZKAS (merged) CANDIDATE from {worker} (nonce {nonce:#x})");
                match submit_zkas(&job, &solved) {
                    Ok(hash) => {
                        let mut sh = self.shared.lock().unwrap();
                        *sh.stats.blocks.entry(ZKAS.into()).or_insert(0) += 1;
                        sh.stats.push_found(Found {
                            chain: ZKAS.into(),
                            hash: hex::encode(hash),
                            height: child.header.blue_score,
                            at: now_secs(),
                        });
                        println!("[triopool] *** ZKAS block ACCEPTED (merged under Kaspa)");
                    }
                    Err(e) => eprintln!("[triopool] ZKAS merged submit failed: {e}"),
                }
            }
        }
        if let Some((half, t)) = job
            .block
            .as_ref()
            .and_then(|b| compact_to_target(b.bits).map(|t| (b, t)))
        {
            if trio::hash_beats_target(&pow, t) {
                println!("[triopool] *** BLOCK CANDIDATE from {worker} (nonce {nonce:#x})");
                match submit_block(&self.cfg, &job, &solved) {
                    Ok(()) => {
                        let mut sh = self.shared.lock().unwrap();
                        *sh.stats.blocks.entry("block".into()).or_insert(0) += 1;
                        sh.stats.push_found(Found {
                            chain: "block".into(),
                            hash: half.hash_hex.clone(),
                            height: half.height,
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
            /*
             * One request at a time on one thread, so a client that connects
             * and says nothing must not be able to hold the endpoint: both
             * directions time out, and the request is read through a cap.
             */
            sock.set_read_timeout(Some(Duration::from_secs(2))).ok();
            sock.set_write_timeout(Some(Duration::from_secs(5))).ok();
            let mut path = String::new();
            {
                let mut r = BufReader::new(std::io::Read::take(&sock, 16 * 1024));
                let mut first = String::new();
                if r.read_line(&mut first).is_ok() {
                    path = first.split_whitespace().nth(1).unwrap_or("/").to_string();
                }
                // Drain the headers: closing on unread input can reset the
                // connection before the client has read the reply.
                let mut h = String::new();
                while matches!(r.read_line(&mut h), Ok(n) if n > 2) {
                    h.clear();
                }
            }
            let info_body = || {
                let sh = self.shared.lock().unwrap();
                let lanes: Vec<Value> = self
                    .cfg
                    .parents
                    .iter()
                    .map(|p| {
                        // A merged Kaspa key mines ZKas too, so it counts on
                        // the ZKas row as well: that row answers "who is
                        // mining ZKAS here", not "who uses ZKas as a parent".
                        let on_lane = |k: &JobKey| {
                            k.lane == p.prefix || (p.prefix == ZKAS && k.zkas_addr.is_some())
                        };
                        let job = sh
                            .current
                            .values()
                            .find(|j| j.key.lane == p.prefix)
                            .or_else(|| sh.current.values().find(|j| on_lane(&j.key)));
                        json!({
                            "lane": p.prefix,
                            "miners": sh.wanted.keys().filter(|k| on_lane(k)).count(),
                            "merged_miners": sh.wanted.keys()
                                .filter(|k| k.zkas_addr.is_some() && on_lane(k)).count(),
                            "job": job.map(|j| json!({
                                "parent": j.key.lane,
                                "zkas_bits": j.zkas.as_ref().map(|(c, _)| format!("{:08x}", c.bits)),
                                "id": j.id,
                                "parent_bits": format!("{:08x}", j.parent_bits),
                                "block_bits": j.block.as_ref().map(|b| format!("{:08x}", b.bits)),
                                "share_difficulty": trio::target_to_difficulty(j.share_target),
                                "dropped_txs": j.dropped_txs,
                            })),
                        })
                    })
                    .collect();
                json!({
                    "mode": if self.cfg.solo { "solo" } else { "pool" },
                    // True when a miner naming all three coins gets ONE Kaspa
                    // job carrying both others, rather than alternating jobs.
                    "merged": self.cfg.can_merge(),
                    // The operator's cut of a BLOCK reward paid to a miner's
                    // own address, in basis points. 0 = the miner gets it all.
                    "block_fee_bps": self.cfg.block_fee_bps,
                    // False — the default — means a job is never handed out
                    // with a chain missing because that chain's node is down.
                    "allow_partial": self.cfg.allow_partial,
                    // Payout keys that cannot be refreshed right now. Once
                    // `withdrawn`, their miners have been disconnected.
                    "failing": sh.failing.iter().map(|(k, (since, why))| json!({
                        "lane": k.lane,
                        "for_secs": since.elapsed().as_secs(),
                        "withdrawn": sh.down.contains_key(k),
                        "reason": why,
                    })).collect::<Vec<_>>(),
                    "aliases": self.aliases.lock().unwrap().len(),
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
                        "zkas": k.zkas_addr,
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
            // `/alias?u=<full username>` registers a short name for it; every
            // other path is the status document, as it always was.
            let (status, body) = match path.strip_prefix("/alias") {
                Some(query) => {
                    let user = query
                        .trim_start_matches('?')
                        .split('&')
                        .find_map(|kv| kv.strip_prefix("u="))
                        .map(percent_decode)
                        .unwrap_or_default();
                    match self.register_alias(&user) {
                        Ok(v) => ("200 OK", v.to_string()),
                        Err(e) => ("400 Bad Request", json!({ "error": e }).to_string()),
                    }
                }
                None => ("200 OK", info_body()),
            };
            let resp = format!(
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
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
            // The Kaspa lane is probed in its MERGED form when ZKas is
            // configured too, since that is the job a three-coin miner gets.
            let key = JobKey {
                lane: p.prefix.clone(),
                parent_addr: p.payout.clone(),
                block_addr: Some(cfg.block_payout.clone()),
                zkas_addr: if p.prefix == KASPA && cfg.can_merge() {
                    cfg.parent(ZKAS).map(|z| z.payout.clone())
                } else {
                    None
                },
            };
            let up = p.prefix.to_uppercase();
            match build_job(&cfg, &key) {
                Ok(j) => {
                    println!(
                        "[{up}] OK  BLOCK bits={:08x} · parent daa={} bits={:08x} · payload={}B",
                        j.block.as_ref().map(|b| b.bits).unwrap_or(0),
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
                    if key.zkas_addr.is_some() {
                        match &j.zkas {
                            Some((child, _)) => {
                                println!(
                                    "[{up}] OK  MERGED: ZKM1 + BLK1 both in the Kaspa coinbase · \
                                     ZKas daa={} bits={:08x}",
                                    child.header.daa_score, child.bits
                                );
                                match zkas_structural_check(&j) {
                                    Ok(t) => println!(
                                        "[{up}] OK  ZKas {}",
                                        t.chars().take(140).collect::<String>()
                                    ),
                                    Err(e) => {
                                        eprintln!("[{up}] ZKAS WITNESS CHECK FAILED: {e}");
                                        bad = true;
                                    }
                                }
                            }
                            None => {
                                eprintln!("[{up}] MERGED JOB HAS NO ZKAS HALF (see above)");
                                bad = true;
                            }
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
    // The file first, then the command line on top: an operator's explicit
    // --alias outranks a line somebody registered.
    let mut aliases = cfg.alias_file.as_deref().map(load_alias_file).unwrap_or_default();
    aliases.extend(cfg.aliases.clone());
    if !aliases.is_empty() || cfg.alias_file.is_some() {
        println!("[triopool] {} username alias(es) loaded", aliases.len());
    }
    let withdraw_after = stale_after(cfg.poll);
    let pool = Arc::new(Pool {
        cfg,
        aliases: Mutex::new(aliases),
        shared: Mutex::new(Shared {
            current: HashMap::new(),
            history: VecDeque::with_capacity(JOB_HISTORY),
            wanted: HashMap::new(),
            failing: HashMap::new(),
            down: HashMap::new(),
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
            block_addr: Some(pool.cfg.block_payout.clone()),
            zkas_addr: None,
        };
        match build_job(&pool.cfg, &key) {
            Ok(_) => println!("[triopool] {} reachable", p.prefix),
            Err(e) => {
                eprintln!("[triopool] {} is not usable: {e}", p.prefix);
                std::process::exit(1);
            }
        }
    }
    if pool.cfg.can_merge() {
        println!("[triopool] merged mining ON: kaspa parent carries ZKAS + BLOCK");
    }
    println!(
        "[triopool] a chain whose node is down: {}",
        if pool.cfg.allow_partial {
            "jobs go out WITHOUT it (--allow-partial)"
        } else {
            "no incomplete jobs — affected miners are refused and disconnected"
        }
    );
    if !pool.cfg.solo {
        for k in pool.pool_keys() {
            if let Err(e) = pool.want(&k) {
                eprintln!("[triopool] no first {} job: {e}", k.lane);
            }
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
                        if sh.down.remove(&key).is_some() {
                            println!("[triopool] {} work is back", key.lane);
                        }
                        sh.failing.remove(&key);
                        sh.publish(Arc::new(j));
                    }
                }
                Err(e) => {
                    let (n, withdrawn) = {
                        let mut sh = pool.shared.lock().unwrap();
                        sh.stats.refresh_failures += 1;
                        let n = sh.stats.refresh_failures;
                        let mut withdrawn = false;
                        if sh.wanted.contains_key(&key) {
                            let since = sh
                                .failing
                                .entry(key.clone())
                                .or_insert_with(|| (Instant::now(), e.clone()))
                                .0;
                            /*
                             * PAST THE GRACE PERIOD THE OLD JOB IS WITHDRAWN.
                             * Leaving it current would keep every miner on
                             * this key hashing a dead template indefinitely.
                             * Removing it and marking the key `down` is what
                             * makes their connections close.
                             */
                            if since.elapsed() >= withdraw_after {
                                sh.current.remove(&key);
                                withdrawn = sh.down.insert(key.clone(), e.clone()).is_none();
                            }
                        }
                        (n, withdrawn)
                    };
                    // Every failure is printed. A pool that quietly stops
                    // producing valid work looks exactly like an idle one.
                    eprintln!("[triopool] {} refresh failed ({n}): {e}", key.lane);
                    if withdrawn {
                        eprintln!(
                            "[triopool] {} work WITHDRAWN after {}s without a complete job — \
                             disconnecting its miners",
                            key.lane,
                            withdraw_after.as_secs()
                        );
                    }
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

    /// The username format the pool is documented with.
    #[test]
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
            "no block: segment means no BLOCK address — and no fallback"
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
            let s = share_target(parent, Some(block), None, shift);
            assert!(s >= parent, "shift {shift}: at least as easy as the parent's");
            assert!(s >= block, "shift {shift}: at least as easy as BLOCK's");
        }
        assert_eq!(share_target(parent, Some(block), None, 255), U256::MAX, "must saturate");

        // A third, EASIER target must pull the share target down with it: a
        // share target harder than ZKas's would discard found ZKas blocks.
        let zkas = compact_to_target(0x1c00_ffff).expect("zkas bits");
        assert!(zkas > parent && zkas > block, "the test needs ZKas easiest");
        for shift in [0u32, 8, 16] {
            assert!(share_target(parent, Some(block), Some(zkas), shift) >= zkas);
        }
        // And a harder one must not make anything harder.
        let hard = compact_to_target(0x1801_0000).expect("hard bits");
        assert_eq!(
            share_target(parent, Some(block), Some(hard), 16),
            share_target(parent, Some(block), None, 16)
        );
    }

    fn cfg(parents: &[&str]) -> Config {
        Config {
            parents: parents
                .iter()
                .map(|p| Parent {
                    prefix: p.to_string(),
                    ws: "127.0.0.1:1".into(),
                    payout: format!("{p}:{}", "s".repeat(61)),
                })
                .collect(),
            block_http: "127.0.0.1:1".into(),
            block_payout: blk(),
            block_fee_bps: 0,
            listen: None,
            info_listen: None,
            poll: Duration::from_secs(5),
            share_shift: 16,
            solo: true,
            probe: false,
            zkas_genesis: blockle_pow::zkas::ZKAS_MAINNET_GENESIS,
            allow_partial: false,
            aliases: HashMap::new(),
            alias_file: None,
        }
    }

    /// THE POINT OF THE WHOLE CHANGE. A miner naming all three coins gets ONE
    /// key — a Kaspa job that carries ZKas — so there is nothing to alternate
    /// between and every hash counts for all three.
    #[test]
    fn all_three_coins_are_one_merged_job_not_two_alternating_ones() {
        let c = cfg(&["kaspa", "zkas"]);
        let keys = keys_for(&c, &parse_payouts(&format!("{}{}{}", kas(), zks(), blk()))).unwrap();
        assert_eq!(keys.len(), 1, "two keys would mean alternating parents");
        assert_eq!(keys[0].lane, "kaspa");
        assert_eq!(keys[0].parent_addr, kas());
        assert_eq!(keys[0].zkas_addr, Some(zks()));
        assert_eq!(keys[0].block_addr, Some(blk()));

        // Pool mode is merged the same way, paying the configured addresses.
        let pk = pool_keys(&c);
        assert_eq!(pk.len(), 1);
        assert_eq!(pk[0].lane, "kaspa");
        assert!(pk[0].zkas_addr.as_deref().unwrap().starts_with("zkas:"));
    }

    #[test]
    fn a_single_named_parent_is_mined_as_before() {
        let c = cfg(&["kaspa", "zkas"]);
        let k = keys_for(&c, &parse_payouts(&format!("{}{}", kas(), blk()))).unwrap();
        assert_eq!((k.len(), k[0].lane.as_str(), k[0].zkas_addr.clone()), (1, "kaspa", None));

        // ZKas alone: ZKas is the parent, natively, with BLOCK riding on it.
        let z = keys_for(&c, &parse_payouts(&format!("{}{}", zks(), blk()))).unwrap();
        assert_eq!((z.len(), z[0].lane.as_str(), z[0].zkas_addr.clone()), (1, "zkas", None));
        assert_eq!(z[0].parent_addr, zks());
    }

    #[test]
    fn without_a_zkas_node_nothing_is_merged() {
        let c = cfg(&["kaspa"]);
        let k = keys_for(&c, &parse_payouts(&format!("{}{}{}", kas(), zks(), blk()))).unwrap();
        assert_eq!(k.len(), 1);
        assert_eq!(k[0].zkas_addr, None, "no ZKas node configured, so no ZKas half");
    }

    #[test]
    fn a_malformed_zkas_address_is_refused_even_when_it_would_be_a_child() {
        let c = cfg(&["kaspa", "zkas"]);
        let bad = format!("{}zkas:short{}", kas(), blk());
        assert!(keys_for(&c, &parse_payouts(&bad)).is_err());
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

    // ── --block-fee ──────────────────────────────────────────────────────────

    #[test]
    fn a_fee_percentage_becomes_exact_basis_points() {
        assert_eq!(parse_fee_percent("0"), Ok(0));
        assert_eq!(parse_fee_percent("1"), Ok(100));
        assert_eq!(parse_fee_percent("1.0"), Ok(100));
        assert_eq!(parse_fee_percent("1.5"), Ok(150));
        assert_eq!(parse_fee_percent("0.29"), Ok(29), "no float rounding");
        assert_eq!(parse_fee_percent("49.99"), Ok(4999));
        for bad in ["", "-1", "1.", ".5", "1.234", "abc", "1e1", "50", "100", "99999999999"] {
            assert!(parse_fee_percent(bad).is_err(), "must refuse {bad:?}");
        }
    }

    #[test]
    fn no_fee_means_a_plain_address() {
        let c = cfg(&["kaspa"]);
        let miner = format!("block1{}", "m".repeat(58));
        assert_eq!(block_payouts(&c, &miner), json!(miner));
    }

    #[test]
    fn a_one_percent_fee_is_a_99_1_split_miner_first() {
        let mut c = cfg(&["kaspa"]);
        c.block_fee_bps = 100;
        let miner = format!("block1{}", "m".repeat(58));
        assert_ne!(miner, blk());
        assert_eq!(
            block_payouts(&c, &miner),
            json!([[miner, 9900], [blk(), 100]])
        );
    }

    /// The operator's own address — pool mode, or a solo miner with no
    /// `block:` — is never split with itself: the node refuses a duplicate.
    #[test]
    fn the_operators_own_address_is_not_split_with_itself() {
        let mut c = cfg(&["kaspa"]);
        c.block_fee_bps = 100;
        assert_eq!(block_payouts(&c, &blk()), json!(blk()));
        assert_eq!(block_payouts(&c, &blk().to_uppercase()), json!(blk().to_uppercase()));
    }

    // ── a chain the miner did not name ───────────────────────────────────────

    /// THE REDIRECT THIS REMOVES. A solo miner who omits `block:` used to be
    /// given `--block-payout` — the operator's wallet — as their BLOCK
    /// address. Now the job has no BLOCK address at all.
    #[test]
    fn an_omitted_block_address_is_never_replaced_by_the_operators() {
        let c = cfg(&["kaspa", "zkas"]);
        for user in [kas(), zks(), format!("{}{}", kas(), zks())] {
            let keys = keys_for(&c, &parse_payouts(&user)).unwrap();
            for k in &keys {
                assert_eq!(k.block_addr, None, "{user}: no block: named, none mined");
                assert_ne!(k.block_addr.as_deref(), Some(c.block_payout.as_str()));
            }
        }
        // Pool mode is the operator's own hashrate contract and still pays it.
        assert_eq!(pool_keys(&c)[0].block_addr, Some(c.block_payout.clone()));
    }

    /// With no BLOCK half the share target comes from the chains that remain.
    #[test]
    fn the_share_target_works_without_a_block_half() {
        let parent = compact_to_target(0x1a02_8bd9).expect("kaspa bits");
        assert_eq!(share_target(parent, None, None, 0), parent);
        let zkas = compact_to_target(0x1c00_ffff).expect("zkas bits");
        assert!(share_target(parent, None, Some(zkas), 4) >= zkas);
    }

    // ── the 80-character job ─────────────────────────────────────────────────

    fn header() -> KaspaHeader {
        KaspaHeader {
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
        }
    }

    /// Decoded from the WIRE side, the way firmware does: 32 raw bytes of
    /// pre-pow hash, then the timestamp as a little-endian u64.
    #[test]
    fn the_hex_job_is_80_chars_of_pre_pow_hash_then_le_timestamp() {
        let h = header();
        let s = job_hex(&h, h.timestamp);
        assert_eq!(s.len(), 80);
        assert_eq!(s, s.to_lowercase());
        let raw = hex::decode(&s).unwrap();
        assert_eq!(&raw[..32], &h.pre_pow_hash()[..]);
        assert_eq!(u64::from_le_bytes(raw[32..].try_into().unwrap()), h.timestamp);

        // And it is the SAME work as the four-word form, so a share found on
        // either format validates against the one header the pool holds.
        let mut from_words = Vec::new();
        for w in pre_pow_words(&h) {
            from_words.extend_from_slice(&w.to_le_bytes());
        }
        assert_eq!(&raw[..32], &from_words[..]);
    }

    #[test]
    fn iceriver_and_bzminer_get_hex_everything_else_gets_words() {
        for app in ["IceRiverMiner-v1.1", "iceriverminer/ks0ultra", "BzMiner-v21", "ICM"] {
            assert_eq!(format_for_app(app), JobFormat::Hex, "{app}");
        }
        for app in ["", "GodMiner/2.0", "lolMiner 1.88", "kaspa-miner/0.2", "Goldshell"] {
            assert_eq!(format_for_app(app), JobFormat::Words, "{app}");
        }
        assert!(is_bitmain("GodMiner/2.0.0") && is_bitmain("Antminer KS3"));
        assert!(!is_bitmain("IceRiverMiner"));
    }

    /// A miner that honours the extranonce sends only its own low bytes.
    #[test]
    fn a_short_nonce_gets_its_extranonce_back_a_full_one_is_left_alone() {
        assert_eq!(full_nonce("0123456789ab", "00ff"), Ok(0x00ff_0123_4567_89ab));
        assert_eq!(full_nonce("89ab", "00ff"), Ok(0x00ff_0000_0000_89ab), "left-padded");
        assert_eq!(full_nonce("0x00ff0123456789ab", "1234"), Ok(0x00ff_0123_4567_89ab));
        assert_eq!(full_nonce("00ff0123456789ab", ""), Ok(0x00ff_0123_4567_89ab));
        assert_eq!(full_nonce("1f", ""), Ok(0x1f), "no extranonce assigned (Bitmain)");
        for bad in ["", "0x", "zz", "00ff0123456789ab00"] {
            assert!(full_nonce(bad, "00ff").is_err(), "{bad:?}");
        }
    }

    // ── short usernames ──────────────────────────────────────────────────────

    fn no_alias(_: &str) -> Option<String> {
        None
    }

    /// The KS0 Ultra's 127-character field cannot hold three addresses. Each
    /// field can hold some, and the two together must mean the same thing as
    /// one long username.
    #[test]
    fn addresses_split_across_username_and_password_are_merged() {
        let whole = parse_payouts(&format!("{}{}block:{}", kas(), zks(), blk()));
        let (p, o) = resolve_login(
            &format!("{}.rig7", kas()),
            &format!("{},block:{}", zks(), blk()),
            &no_alias,
        )
        .unwrap();
        assert_eq!(p.parents, whole.parents);
        assert_eq!(p.block, whole.block);
        assert_eq!(p.worker.as_deref(), Some("rig7"));
        assert_eq!(o.format, None);

        // The conventional throwaway passwords change nothing.
        for pass in ["", "x", "123", "d=4096"] {
            let (p, _) = resolve_login(&kas(), pass, &no_alias).unwrap();
            assert_eq!(p.parents.len(), 1, "{pass:?}");
            assert_eq!(p.block, None, "{pass:?}");
        }
    }

    /// Two different addresses for one chain is a mistake somebody made, and
    /// guessing which field they meant pays the wrong wallet half the time.
    #[test]
    fn a_password_never_overrides_the_username() {
        let other = format!("kaspa:{}", "z".repeat(61));
        assert!(resolve_login(&kas(), &other, &no_alias).is_err());
        let other_block = format!("block1{}", "z".repeat(50));
        assert!(resolve_login(&format!("{}{}", kas(), blk()), &other_block, &no_alias).is_err());
        // The same address twice is merely redundant.
        assert!(resolve_login(&kas(), &kas(), &no_alias).is_ok());
    }

    #[test]
    fn the_password_can_force_the_job_format() {
        let (_, o) = resolve_login(&kas(), "x,fmt=hex", &no_alias).unwrap();
        assert_eq!(o.format, Some(JobFormat::Hex));
        let (p, o) = resolve_login(&kas(), &format!("fmt=words;{}", blk()), &no_alias).unwrap();
        assert_eq!(o.format, Some(JobFormat::Words));
        assert_eq!(p.block, Some(blk()), "an option does not swallow an address");
        assert!(resolve_login(&kas(), "fmt=banana", &no_alias).is_err());
    }

    /// An alias stands for a whole username, and the miner's own worker suffix
    /// survives the substitution.
    #[test]
    fn an_alias_expands_to_the_username_it_stands_for() {
        let full = format!("{}{}block:{}", kas(), zks(), blk());
        let table = |n: &str| (n == "farm1").then(|| full.clone());
        let (p, _) = resolve_login("FARM1.ks0-3", "x", &table).unwrap();
        assert_eq!(p.parents.get("kaspa"), Some(&kas()));
        assert_eq!(p.parents.get("zkas"), Some(&zks()));
        assert_eq!(p.block, Some(blk()));
        assert_eq!(p.worker.as_deref(), Some("ks0-3"));

        // An unknown name names nothing, and `keys_for` then refuses it.
        let (p, _) = resolve_login("farm2.ks0-3", "x", &table).unwrap();
        assert!(p.parents.is_empty() && p.block.is_none());
        assert!(keys_for(&cfg(&["kaspa", "zkas"]), &p).is_err());

        // A real address is never looked up as an alias.
        let hijack = |_: &str| Some(format!("kaspa:{}", "z".repeat(61)));
        let (p, _) = resolve_login(&kas(), "x", &hijack).unwrap();
        assert_eq!(p.parents.get("kaspa"), Some(&kas()));
    }

    /// The registered name is a function of the addresses and nothing else —
    /// which is what makes open registration safe — and it fits, with a worker
    /// name, in a fraction of the 127 characters.
    #[test]
    fn a_registered_alias_is_derived_from_the_addresses_alone() {
        let b = format!("block:{}", blk());
        let a = alias_code(&parse_payouts(&format!("{}{}{}", kas(), zks(), b)));
        let same = alias_code(&parse_payouts(&format!("{}+{}+{}.rig9", b, kas(), zks())));
        assert_eq!(a, same, "order, separators and worker do not matter");
        assert_eq!(a.len(), 16);
        assert!(alias_name_ok(&a), "{a}");
        assert!(parse_payouts(&a).parents.is_empty(), "never reads as an address");

        let other = alias_code(&parse_payouts(&format!("{}{}", kas(), zks())));
        assert_ne!(a, other, "different payouts, different name");

        // What it stores parses back to exactly the same payouts.
        let p = parse_payouts(&format!("{}{}{}", kas(), zks(), b));
        let back = parse_payouts(&canonical_username(&p));
        assert_eq!((back.parents, back.block), (p.parents, p.block));
    }

    #[test]
    fn alias_definitions_parse_and_bad_names_are_refused() {
        let full = format!("{}{}", kas(), blk());
        assert_eq!(
            parse_alias_line(&format!("Farm_1={full}")),
            Some(("farm_1".into(), full.clone()))
        );
        assert_eq!(
            parse_alias_line(&format!("  trio0123456789ab   {full}  ")),
            Some(("trio0123456789ab".into(), full.clone()))
        );
        for bad in ["", "# comment", "nameonly", "has.dot=x", "block1abc=x", "kaspa:q=x"] {
            assert_eq!(parse_alias_line(bad), None, "{bad:?}");
        }
        assert!(!alias_name_ok(&"a".repeat(33)));
    }

    #[test]
    fn a_query_value_is_percent_decoded() {
        assert_eq!(percent_decode("kaspa%3Aqq%2Bblock1y"), "kaspa:qq+block1y");
        assert_eq!(percent_decode("100%"), "100%", "a stray % is left alone");
    }

    /// Work is withdrawn after three missed refreshes, and never sooner than
    /// fifteen seconds however fast the poll.
    #[test]
    fn stale_work_is_withdrawn_after_a_bounded_grace_period() {
        assert_eq!(stale_after(Duration::from_secs(5)), Duration::from_secs(15));
        assert_eq!(stale_after(Duration::from_secs(1)), Duration::from_secs(15));
        assert_eq!(stale_after(Duration::from_secs(20)), Duration::from_secs(60));
    }

    /// THE STRICT DEFAULT, against nodes that are not there. Nothing listens on
    /// the configured ports, so every half is "unavailable": the job must fail
    /// outright, naming the chain, instead of coming back with a chain missing.
    #[test]
    fn a_job_is_refused_not_degraded_when_a_named_chains_node_is_down() {
        let c = cfg(&["kaspa", "zkas"]);
        let key = |block: Option<String>, zkas: Option<String>| JobKey {
            lane: "kaspa".into(),
            parent_addr: kas(),
            block_addr: block,
            zkas_addr: zkas,
        };
        let e = build_job(&c, &key(Some(blk()), Some(zks()))).err().expect("BLOCK is down");
        assert!(e.contains("BLOCK node unavailable"), "{e}");
        let e = build_job(&c, &key(None, Some(zks()))).err().expect("ZKas is down");
        assert!(e.contains("ZKAS node unavailable"), "{e}");
    }
}
