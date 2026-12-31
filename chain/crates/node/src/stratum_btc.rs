//! Dedicated per-algorithm BLOCK pools over classic **bitcoin stratum v1**.
//!
//! An AuxPoW proof never requires the parent header to belong to a real
//! chain — only real work at the lane target plus the coinbase commitment.
//! So SHA-256, Scrypt, X11, Blake and friends can mine BLOCK *directly*:
//! each miner grinds a minimal synthetic 80-byte parent header whose
//! single-transaction "block" is a coinbase committing to a BLOCK template
//! that pays that miner (solo semantics, pool fee in the coinbase split).
//!
//! Dialect: `mining.subscribe` → `[[subs], extranonce1, 8]` (extranonce2 width;
//! >= 7 so Braiins OS connects),
//! `mining.authorize` (username = BLOCK address[.rig]),
//! `mining.set_difficulty` + `mining.notify` with
//! `[job, prevhash, coinb1, coinb2, merkle_branch, version, nbits, ntime,
//! clean]`, `mining.submit` with `[worker, job, extranonce2, ntime, nonce]`.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use blockle_chain::{Chain, U256};
use blockle_core::keys::{decode_address, encode_address, Address};
use blockle_core::{auxpow, sha256d, AuxPow, Block};
use blockle_pow::difficulty::compact_to_target;
use blockle_pow::parent;

use std::collections::VecDeque;

use crate::p2p::Node;
use crate::stratum::{append_ledger_record, PoolMode, PoolOpts};

const TARGET_SHARE_SECS: u64 = 10;
const RETARGET_SECS: u64 = 30;
/// extranonce2 width (bytes) advertised in mining.subscribe. Braiins OS refuses
/// to mine a pool that offers < 7 ("extranonce2_size: 4, requires >= 7"); 8 keeps
/// it happy and is fine for every other miner (they use the advertised size).
const EN2_SIZE: usize = 8;
/// BIP 310 version-rolling mask every modern SHA-256 ASIC uses.
const STD_VERSION_MASK: u32 = 0x1fff_e000;

struct Client {
    sender: Sender<String>,
    extranonce1: [u8; 4],
    dumped: bool,
    /// Negotiated version-rolling mask (mining.configure / BIP 310);
    /// zero when the miner didn't negotiate.
    version_mask: u32,
    subscribed: bool,
    address: Option<Address>,
    worker: String,
    share_target: U256,
    /// Set true once share_target has been seeded from the live network target
    /// on the first job push (so it starts balanced, not at the blind per-algo
    /// default). Vardiff refines from there.
    net_init: bool,
    /// The share difficulty the miner asked for, if it asked: `d=<n>` in the
    /// password, or `mining.suggest_difficulty`.
    requested: Option<f64>,
    /// True when the request came from the password. That difficulty is then
    /// FIXED: no vardiff, no idle easing. A rental service validates a rig
    /// against the difficulty its customer typed, and a pool that moves it
    /// afterwards gets the rental flagged.
    pinned: bool,
    /// `rejected` as of the last idle check, so "silent" can be told apart
    /// from "submitting, and being refused".
    seen_rejected: u64,
    window_start: Instant,
    window_shares: u32,
    accepted: u64,
    rejected: u64,
    /// Σ of accepted share difficulty over the whole connection (never reset) —
    /// drives a stable hashrate estimate that doesn't drop to 0 at each retarget.
    accepted_weight: f64,
    connected_at: Instant,
}

/// A per-client job: the BLOCK template this parent work commits to, plus
/// the synthetic coinbase halves around the extranonce.
struct DirectJob {
    block: Block,
    coinb1: Vec<u8>,
    coinb2: Vec<u8>,
    version: u32,
    nbits: u32,
    ntime: u32,
}

struct DirectState {
    node: Arc<Node>,
    algo: &'static str,
    opts: PoolOpts,
    clients: Mutex<HashMap<u64, Client>>,
    jobs: Mutex<HashMap<String, (u64, DirectJob)>>,
    /// PPLNS: the shared job every miner works on.
    current_job: Mutex<Option<String>>,
    /// PPLNS rolling share window: (address, difficulty weight).
    shares: Mutex<VecDeque<(Address, f64)>>,
    found: Mutex<Vec<Value>>,
    next_client: AtomicU64,
    next_job: AtomicU64,
}

fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn u256_f64(v: U256) -> f64 {
    v.0[0] as f64
        + v.0[1] as f64 * 2f64.powi(64)
        + v.0[2] as f64 * 2f64.powi(128)
        + v.0[3] as f64 * 2f64.powi(192)
}

/// bitcoin "difficulty 1" target (0x1d00ffff).
fn diff1() -> U256 {
    compact_to_target(0x1d00ffff).expect("static bits")
}

fn target_hex(t: U256) -> String {
    let mut be = [0u8; 32];
    t.to_big_endian(&mut be);
    hex::encode(be)
}

/// Starting share difficulty per algorithm — roughly one share / 10 s for
/// mid-range hardware of that family; vardiff corrects from there.
fn initial_diff(algo: &str) -> u64 {
    match algo {
        // sha256d miners are ASIC/rental class — a 4096 start trips Mining-Rig-
        // Rentals' "difficulty too low" guard and floods the pool with shares from
        // a multi-TH/s rig. Start at 65536 (vardiff refines from here; genuinely
        // small solo miners get eased down by ease_idle_miners).
        "sha256d" => 65536,
        // scrypt ASICs here are small (Antminer L3-class, ~250-500 MH/s). A
        // floor of diff 16 means ~275 s/share at 250 MH/s — far too sparse to
        // accumulate shares or estimate hashrate. Start at diff 1 (~17 s/share
        // for an L3); vardiff raises it for bigger rigs, ease_idle lowers it for
        // tiny ones.
        "scrypt" => 1,
        "x11" => 64,
        "kheavyhash" | "blake3" => 1024,
        "eaglesong" | "blake2b" | "blake2s" => 256,
        _ => 64,
    }
}

fn floor_target(state: &DirectState) -> U256 {
    state
        .opts
        .share_floor_target
        .unwrap_or_else(|| diff1() / U256::from(initial_diff(state.algo)))
}

/// Average shares a miner submits per block at the balanced default difficulty.
/// Pool (share) difficulty targets network_difficulty / N and is hard-capped so
/// a share is NEVER harder than finding an actual block.
const TARGET_SHARES_PER_BLOCK: u64 = 32;

/// Balanced share-target bounds derived from the LIVE network block target
/// (`lane_target`, the current lane's nbits). Returns `(default_start, hardest)`
/// in target space (bigger target = EASIER = lower difficulty):
///   - `hardest` = `lane_target` → share difficulty can never exceed the network
///     block difficulty (the old fixed per-algo floor ignored the live target, so
///     on a low-difficulty lane like blake2s it demanded HARDER work than a block
///     and miners only scored when they'd actually found one — the imbalance).
///   - `default_start` ≈ `lane_target * N` → ~1/N of block difficulty, so miners
///     get steady shares; capped to `pow_limit` (the easiest possible target).
fn balanced_targets(lane_target: U256, pow_limit: U256) -> (U256, U256) {
    let hardest = lane_target.max(U256::one());
    let start = hardest
        .checked_mul(U256::from(TARGET_SHARES_PER_BLOCK))
        .unwrap_or(pow_limit)
        .min(pow_limit);
    (start.max(hardest), hardest)
}

/// The easiest share difficulty this pool will SET for an algorithm, whether by
/// easing an idle miner or because a miner asked for it.
///
/// 1/256 of the starting difficulty, and never below 0.25. For sha256d that is
/// 256: still a share every second or two from a 1 TH/s hobby miner, but far
/// above the difficulty at which a rental service decides the pool is handing
/// out junk work. The old floor was 0.25 for every algorithm, and a rented
/// multi-TH/s rig eased down to it answered with thousands of shares a second.
fn min_diff(algo: &str) -> f64 {
    (initial_diff(algo) as f64 / 256.0).max(0.25)
}

/// The share target for a bitcoin-style difficulty number.
fn target_for_diff(d: f64) -> U256 {
    if !d.is_finite() || d <= 0.0 {
        return diff1();
    }
    if d >= 1.0 {
        diff1() / U256::from(d.min(1e18) as u64)
    } else {
        diff1()
            .checked_mul(U256::from((1.0 / d).min(1e6) as u64))
            .unwrap_or(U256::MAX)
    }
}

/// The difficulty number announced for a share target.
fn diff_for_target(t: U256) -> f64 {
    u256_f64(diff1()) / u256_f64(t).max(1.0)
}

/// Keep a share target inside what this pool will serve: no easier than
/// `min_diff` (or the chain's own limit), and — this one wins — never harder
/// than an actual block on the lane.
fn clamp_share_target(t: U256, algo: &str, lane_target: U256, pow_limit: U256) -> U256 {
    let easiest = target_for_diff(min_diff(algo)).min(pow_limit);
    let t = t.min(easiest);
    if lane_target.is_zero() {
        t
    } else {
        t.max(lane_target)
    }
}

/// The share target a miner STARTS at.
///
/// THE BUG THIS REPLACES. The start used to be `lane_target * 32` and nothing
/// else — 1/32 of the network's block difficulty. That is a sane number on a
/// lane a single rig can carry and an absurd one on sha256d, where the lane
/// runs at hundreds of PH/s: every miner was told to grind at a share
/// difficulty near five BILLION, which a 100 TH/s rig meets about once a day.
/// A rental proxy sees a pool that never accepts a share. The idle-easing then
/// cut it by 16 every minute with no lower bound that meant anything, straight
/// through the useful range and down to 0.25.
///
/// Now it is the EASIER of that figure and the per-algorithm starting
/// difficulty (65,536 for sha256d), so a big lane no longer drags the start up
/// with it, and vardiff takes it from there. A miner that asked for a
/// difficulty gets the one it asked for, clamped.
fn start_target(
    algo: &str,
    floor: U256,
    requested: Option<f64>,
    lane_target: U256,
    pow_limit: U256,
) -> U256 {
    match requested {
        Some(d) => clamp_share_target(target_for_diff(d), algo, lane_target, pow_limit),
        None => {
            let (balanced, hardest) = balanced_targets(lane_target, pow_limit);
            balanced.max(floor).min(pow_limit).max(hardest)
        }
    }
}

/// A fixed share difficulty from the stratum password: `d=65536`, `diff=…` or
/// `sd=…`, alone or among other comma-separated options. This is where every
/// rental service and most pools put it.
fn password_diff(pass: &str) -> Option<f64> {
    pass.split(|c: char| c == ',' || c == ';' || c.is_whitespace())
        .filter_map(|tok| tok.split_once('='))
        .find(|(k, _)| matches!(k.to_ascii_lowercase().as_str(), "d" | "diff" | "sd"))
        .and_then(|(_, v)| v.parse::<f64>().ok())
        .filter(|d| d.is_finite() && *d > 0.0)
}

/// Serve a direct BLOCK pool for one fixed-header parent algorithm.
pub fn serve(node: Arc<Node>, addr: String, algo: &'static str, opts: PoolOpts) {
    let state = Arc::new(DirectState {
        node,
        algo,
        opts,
        clients: Mutex::new(HashMap::new()),
        jobs: Mutex::new(HashMap::new()),
        current_job: Mutex::new(None),
        shares: Mutex::new(VecDeque::new()),
        found: Mutex::new(Vec::new()),
        next_client: AtomicU64::new(1),
        next_job: AtomicU64::new(1),
    });
    {
        let state = state.clone();
        thread::spawn(move || {
            let listener = match TcpListener::bind(&addr) {
                Ok(l) => {
                    println!("[stratum-direct:{algo}] listening on {addr}");
                    l
                }
                Err(e) => {
                    println!("[stratum-direct:{algo}] cannot listen on {addr}: {e}");
                    return;
                }
            };
            for stream in listener.incoming().flatten() {
                let state = state.clone();
                thread::spawn(move || handle_client(state, stream));
            }
        });
    }
    {
        let state = state.clone();
        thread::spawn(move || stats_loop(state));
    }
    thread::spawn(move || job_loop(state));
}

fn ease_idle_miners(state: &Arc<DirectState>) {
    /*
     * A miner that has sent nothing for a minute is probably too small for its
     * current difficulty, so it is eased: x16 a minute while it has never had a
     * share accepted (it may be orders of magnitude out), x4 a minute once it
     * has (it is close, and overshooting floods the pool).
     *
     * THREE THINGS THIS NO LONGER DOES.
     *   - It no longer stops at the first accepted share. A miner whose
     *     difficulty was right for a moment and then too high — vardiff only
     *     runs when a share ARRIVES — used to be stuck there for good.
     *   - It no longer eases to 0.25 regardless of algorithm; see `min_diff`.
     *   - It never touches a miner that fixed its own difficulty.
     */
    let floor = target_for_diff(min_diff(state.algo));
    let mut clients = state.clients.lock().unwrap();
    for c in clients.values_mut() {
        if c.address.is_none() || c.pinned || c.window_start.elapsed().as_secs() < 60 {
            continue;
        }
        // A miner that is submitting but being REJECTED is misconfigured, not
        // idle. Easing it would bury the real reject cause under sub-difficulty
        // spam, so it only restarts the clock.
        if c.rejected != c.seen_rejected {
            c.seen_rejected = c.rejected;
            c.window_start = Instant::now();
            continue;
        }
        if c.window_shares > 0 {
            continue; // working; the share path retargets it
        }
        let step = if c.accepted == 0 { 4 } else { 2 };
        // `floor.max(share_target)`: on a lane easy enough that the miner is
        // already below the floor, easing must not make its work HARDER.
        let eased = (c.share_target << step).min(floor.max(c.share_target));
        c.window_start = Instant::now();
        if eased != c.share_target {
            c.share_target = eased;
            let d = diff_for_target(c.share_target);
            println!(
                "[stratum-direct:{}] easing idle miner to difficulty {d:.4}",
                state.algo
            );
            push(c, json!({"id": null, "method": "mining.set_difficulty", "params": [d]}));
        }
    }
}

fn job_loop(state: Arc<DirectState>) {
    let mut last_gen = u64::MAX;
    let mut last_refresh = Instant::now();
    loop {
        let gen = state.node.tip_generation();
        let fresh = gen != last_gen;
        if fresh || last_refresh.elapsed() > Duration::from_secs(30) {
            last_gen = gen;
            last_refresh = Instant::now();
            ease_idle_miners(&state);
            if state.opts.mode == PoolMode::Pplns {
                if let Some(job) = build_direct_job(&state, state.opts.pool_address) {
                    let n = state.next_job.fetch_add(1, Ordering::SeqCst);
                    // Plain fixed-width hex job id (no prefix / no dash): the most
                    // widely-compatible stratum convention. Some proxies (e.g.
                    // Mining-Rig-Rentals) mangle prefixed/dashed ids and resubmit
                    // against an id the pool never issued -> "unknown job" rejects.
                    // `n` is globally monotonic so this is unique across all jobs.
                    let job_id = format!("{n:08x}");
                    let params = notify_params_for(&job_id, &job);
                    let lane_target = compact_to_target(job.nbits).unwrap_or_default();
                    state.jobs.lock().unwrap().insert(job_id.clone(), (n, job));
                    *state.current_job.lock().unwrap() = Some(job_id);
                    let clients = state.clients.lock().unwrap();
                    for c in clients.values().filter(|c| c.subscribed && c.address.is_some()) {
                        send_notify(c, &params, lane_target, fresh);
                    }
                }
            } else {
                let targets: Vec<(u64, Address)> = {
                    let clients = state.clients.lock().unwrap();
                    clients
                        .iter()
                        .filter(|(_, c)| c.subscribed && c.address.is_some())
                        .map(|(id, c)| (*id, c.address.expect("filtered")))
                        .collect()
                };
                for (client_id, addr) in targets {
                    push_job(&state, client_id, addr, fresh);
                }
            }
            let mut jobs = state.jobs.lock().unwrap();
            // Keep a generous recent-job window: BLOCK aux jobs churn every
            // ~30-60s, and a lagging proxy may submit against a slightly stale
            // id — a larger window lets those valid shares still resolve.
            if jobs.len() > 1024 {
                let min_keep = state.next_job.load(Ordering::SeqCst).saturating_sub(1024);
                jobs.retain(|_, (n, _)| *n >= min_keep);
            }
        }
        thread::sleep(Duration::from_millis(500));
    }
}

fn recipients(state: &DirectState, miner: Address) -> Vec<(Address, u32)> {
    if state.opts.mode == PoolMode::Pplns {
        return vec![(state.opts.pool_address, 10_000)];
    }
    let fee = state.opts.fee_bp.min(10_000);
    if fee > 0 && miner != state.opts.pool_address {
        vec![(miner, 10_000 - fee), (state.opts.pool_address, fee)]
    } else {
        vec![(miner, 10_000)]
    }
}

/// Serialize `height` as a BIP34 coinbase scriptSig prefix: a minimal
/// little-endian CScriptNum, length-prefixed as a data push.
fn bip34_height(height: u64) -> Vec<u8> {
    if height == 0 {
        return vec![0x00]; // OP_0
    }
    let mut n = height;
    let mut bytes = Vec::new();
    while n > 0 {
        bytes.push((n & 0xff) as u8);
        n >>= 8;
    }
    if bytes.last().is_some_and(|b| b & 0x80 != 0) {
        bytes.push(0x00); // keep it positive
    }
    let mut out = vec![bytes.len() as u8]; // small push (len < 0x4c)
    out.extend_from_slice(&bytes);
    out
}

/// Build the synthetic parent coinbase around the extranonce slot and the
/// BLOCK commitment, split for stratum (coinb1 ‖ en1 ‖ en2 ‖ coinb2).
fn build_direct_job(state: &DirectState, addr: Address) -> Option<DirectJob> {
    let mut block = state
        .node
        .block_template_split(&recipients(state, addr))
        .ok()?;
    let (chain, _) = state.node.snapshot();
    // Stamp the aux block at "now" (floored just above the median-time-past) so
    // its difficulty tracks the live quiet-lane decay. The job is rebuilt every
    // 30s, so the advertised nbits follows the decay down and stays in step with
    // the explorer's current per-lane difficulty, instead of lagging at a stale
    // (harder) template timestamp.
    let now = now_unix() as i64;
    let floor = chain.median_time_past() + 1;
    block.header.time = now.max(floor) as u32;
    // Quiet-lane decay keys off the aux block's own timestamp; nbits (below)
    // must carry the same value, since check_aux_pow verifies the parent PoW
    // against this lane difficulty.
    // Through `lane_for_parent_algo`, as every bits computation must be: the
    // algorithm a miner is served and the lane it retargets on are the same
    // string for every algorithm served here, but relying on that is what
    // broke the Kaspa lane in `createauxblock`.
    let bits = chain.next_bits_for_at(
        Chain::lane_for_parent_algo(state.algo),
        block.header.time as i64,
    );
    block.header.bits = bits;
    block.header.nonce = [0u8; 32];
    block.header.solution = vec![];
    let aux_hash = block.header.hash();
    let commitment = auxpow::mm_commitment(&aux_hash, 1, 0);

    // BIP34 height at the start of the scriptSig, and a non-zero coinbase
    // output (the BLOCK reward), so ASIC firmware coinbase decoders (e.g.
    // ESP-Miner on Bitaxe) can parse the job and show the block header panel.
    // These bytes are cosmetic for consensus — check_aux_pow locates the
    // merge-mining commitment by scanning, not by offset.
    let height = chain.blocks.len() as u64;
    let bip34 = bip34_height(height);
    let reward: u64 = block.transactions[0].outputs.iter().map(|o| o.amount).sum();

    // scriptSig = bip34_height ‖ extranonce1(4) ‖ extranonce2(EN2_SIZE) ‖ commitment(44)
    let script_len = bip34.len() + 4 + EN2_SIZE + commitment.len();
    let mut coinb1 = Vec::new();
    coinb1.extend_from_slice(&1u32.to_le_bytes()); // tx version
    coinb1.push(1); // one input
    coinb1.extend_from_slice(&[0u8; 32]); // null prevout hash
    coinb1.extend_from_slice(&0xffff_ffffu32.to_le_bytes()); // prevout index
    coinb1.push(script_len as u8); // script length (always < 0xfd)
    coinb1.extend_from_slice(&bip34); // BIP34 block height push
    // …extranonce1 ‖ extranonce2 go here…
    let mut coinb2 = Vec::new();
    coinb2.extend_from_slice(&commitment);
    coinb2.extend_from_slice(&0xffff_ffffu32.to_le_bytes()); // sequence
    coinb2.push(1); // one output
    coinb2.extend_from_slice(&reward.to_le_bytes()); // non-zero value (BLOCK reward)
    coinb2.push(1); // script len
    coinb2.push(0x51); // OP_TRUE
    coinb2.extend_from_slice(&0u32.to_le_bytes()); // locktime

    Some(DirectJob {
        block,
        coinb1,
        coinb2,
        version: 0x2000_0000,
        nbits: bits,
        ntime: now_unix() as u32,
    })
}

fn notify_params_for(job_id: &str, job: &DirectJob) -> Value {
    json!([
        job_id,
        hex::encode([0u8; 32]), // synthetic prevhash
        hex::encode(&job.coinb1),
        hex::encode(&job.coinb2),
        Vec::<String>::new(),
        format!("{:08x}", job.version),
        format!("{:08x}", job.nbits),
        format!("{:08x}", job.ntime),
        true,
    ])
}

fn send_notify(client: &Client, params: &Value, _lane_target: U256, clean: bool) {
    let mut params = params.clone();
    if let Some(a) = params.as_array_mut() {
        if let Some(last) = a.last_mut() {
            *last = json!(clean);
        }
    }
    let d = u256_f64(diff1()) / u256_f64(client.share_target).max(1.0);
    push(client, json!({"id": null, "method": "mining.set_difficulty", "params": [d]}));
    push(client, json!({"id": null, "method": "mining.notify", "params": params}));
}

fn push_job(state: &Arc<DirectState>, client_id: u64, addr: Address, clean: bool) {
    let Some(job) = build_direct_job(state, addr) else { return };
    let n = state.next_job.fetch_add(1, Ordering::SeqCst);
    // Dash-free fixed-width hex (see the broadcast path): `n` is globally unique,
    // so the per-client id needs no client_id suffix and stays proxy-friendly.
    let job_id = format!("{n:08x}");
    let params = notify_params_for(&job_id, &job);
    let lane_target = compact_to_target(job.nbits).unwrap_or_default();
    state.jobs.lock().unwrap().insert(job_id, (n, job));
    let pow_limit = state.node.params().pow_limit;
    let mut clients = state.clients.lock().unwrap();
    if let Some(client) = clients.get_mut(&client_id) {
        // Seed the share difficulty on the first job: what the miner asked
        // for, else the easier of the per-algo start and ~1/N of the live
        // block difficulty — never harder than a block. See `start_target`.
        if !client.net_init && !lane_target.is_zero() {
            client.share_target = start_target(
                state.algo,
                floor_target(state),
                client.requested,
                lane_target,
                pow_limit,
            );
            client.net_init = true;
        }
        send_notify(client, &params, lane_target, clean);
    }
}

fn push(client: &Client, msg: Value) {
    let _ = client.sender.send(msg.to_string());
}

fn handle_client(state: Arc<DirectState>, stream: TcpStream) {
    let peer = stream.peer_addr().map(|a| a.to_string()).unwrap_or_else(|_| "?".into());
    let client_id = state.next_client.fetch_add(1, Ordering::SeqCst);
    let mut extranonce1 = [0u8; 4];
    extranonce1.copy_from_slice(&(client_id as u32).to_le_bytes());

    let mut write_half = match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let (tx, rx) = channel::<String>();
    state.clients.lock().unwrap().insert(
        client_id,
        Client {
            sender: tx,
            extranonce1,
            version_mask: 0,
            dumped: false,
            subscribed: false,
            address: None,
            worker: String::new(),
            share_target: floor_target(&state),
            net_init: false,
            requested: None,
            pinned: false,
            seen_rejected: 0,
            window_start: Instant::now(),
            window_shares: 0,
            accepted: 0,
            rejected: 0,
            accepted_weight: 0.0,
            connected_at: Instant::now(),
        },
    );
    println!("[stratum-direct:{}] miner {client_id} connected ({peer})", state.algo);

    let writer = thread::spawn(move || {
        for line in rx {
            if writeln!(write_half, "{line}").is_err() || write_half.flush().is_err() {
                break;
            }
        }
        let _ = write_half.shutdown(std::net::Shutdown::Both);
    });

    let reader = BufReader::new(stream);
    for line in reader.lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let Ok(req) = serde_json::from_str::<Value>(&line) else { break };
        let id = req.get("id").cloned().unwrap_or(Value::Null);
        let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");
        let params = req.get("params").cloned().unwrap_or(Value::Null);
        let reply = handle_request(&state, client_id, method, &params);
        let ok = reply.is_ok();
        {
            let clients = state.clients.lock().unwrap();
            if let Some(client) = clients.get(&client_id) {
                match &reply {
                    Ok(result) => {
                        push(client, json!({"id": id, "result": result, "error": null}))
                    }
                    Err(msg) => {
                        push(client, json!({"id": id, "result": null, "error": [20, msg, null]}))
                    }
                }
            }
        }
        // Standard stratum ordering: the mining.subscribe / mining.authorize
        // REPLY (carrying extranonce1 / auth result) must reach the miner
        // BEFORE any set_difficulty + notify. Sending work first makes real
        // ASIC firmware (e.g. a Bitaxe / BM1370) receive a job with no
        // extranonce1 and reboot. So we push the initial job only now, after
        // the reply has been enqueued — never from inside the handlers.
        if ok {
            match method {
                "mining.subscribe" => {
                    push_job(&state, client_id, state.opts.pool_address, true);
                }
                "mining.authorize" => {
                    let addr = state
                        .clients
                        .lock()
                        .unwrap()
                        .get(&client_id)
                        .and_then(|c| c.address);
                    if let Some(a) = addr {
                        push_job(&state, client_id, a, true);
                    }
                }
                _ => {}
            }
        }
    }
    state.clients.lock().unwrap().remove(&client_id);
    println!("[stratum-direct:{}] miner {client_id} disconnected ({peer})", state.algo);
    let _ = writer.join();
}

fn handle_request(
    state: &Arc<DirectState>,
    client_id: u64,
    method: &str,
    params: &Value,
) -> Result<Value, String> {
    match method {
        "mining.configure" => {
            // BIP 310: modern sha256d ASICs roll header version bits.
            // Without this negotiation their reconstructed headers never
            // match ours and every share dies as "low diff".
            const MASK: u32 = STD_VERSION_MASK;
            let wants_rolling = params
                .get(0)
                .and_then(|v| v.as_array())
                .map(|a| a.iter().any(|x| x.as_str() == Some("version-rolling")))
                .unwrap_or(false);
            if wants_rolling {
                if let Some(c) = state.clients.lock().unwrap().get_mut(&client_id) {
                    c.version_mask = MASK;
                }
                println!(
                    "[stratum-direct:{}] miner {client_id} negotiated version-rolling",
                    state.algo
                );
                Ok(json!({
                    "version-rolling": true,
                    "version-rolling.mask": format!("{MASK:08x}"),
                    "version-rolling.min-bit-count": 2,
                }))
            } else {
                Ok(json!({}))
            }
        }
        "mining.subscribe" => {
            let agent = params
                .get(0)
                .and_then(|v| v.as_str())
                .unwrap_or("?")
                .to_string();
            println!(
                "[stratum-direct:{}] miner {client_id} subscribe agent={agent:?}",
                state.algo
            );
            let en1 = {
                let mut clients = state.clients.lock().unwrap();
                let c = clients.get_mut(&client_id).ok_or("gone")?;
                c.subscribed = true;
                c.extranonce1
            };
            // The placeholder job (for subscribe-and-wait validators like
            // MiningRigRentals) is pushed by the caller AFTER this reply is
            // sent, so the miner always receives extranonce1 first.
            Ok(json!([
                [["mining.set_difficulty", "d"], ["mining.notify", "n"]],
                hex::encode(en1),
                EN2_SIZE
            ]))
        }
        "mining.authorize" => {
            let worker = params
                .get(0)
                .and_then(|v| v.as_str())
                .ok_or("authorize needs a username")?
                .to_string();
            let addr_part = worker.split('.').next().unwrap_or(&worker);
            let address = decode_address(addr_part).map_err(|_| {
                "authorize with your BLOCK address (block1…) as the username".to_string()
            })?;
            println!(
                "[stratum-direct:{}] miner {client_id} authorized {}",
                state.algo,
                &worker[..24.min(worker.len())]
            );
            let fixed = params.get(1).and_then(|v| v.as_str()).and_then(password_diff);
            {
                let mut clients = state.clients.lock().unwrap();
                let c = clients.get_mut(&client_id).ok_or("gone")?;
                c.address = Some(address);
                c.worker = worker;
                if let Some(d) = fixed {
                    // The job pushed after this reply re-seeds the difficulty
                    // from the request (subscribe already seeded a default).
                    c.requested = Some(d);
                    c.pinned = true;
                    c.net_init = false;
                    println!(
                        "[stratum-direct:{}] miner {client_id} fixed its share difficulty at {d} (password)",
                        state.algo
                    );
                }
            }
            // Fresh job (paying the authorized address) is pushed by the caller
            // after this authorize reply, keeping standard reply-then-work order.
            Ok(json!(true))
        }
        "mining.extranonce.subscribe" => Ok(json!(true)),
        /*
         * HONOURED, as a starting point. This used to be acknowledged and
         * thrown away, which is the other half of "the difficulty cannot be
         * changed": a miner or rental proxy that knows what it can sustain
         * said so and was ignored. Vardiff still runs afterwards — unlike a
         * `d=` in the password, which fixes the difficulty outright and
         * outranks this.
         */
        "mining.suggest_difficulty" => {
            let d = params
                .get(0)
                .and_then(|v| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
                .filter(|d| d.is_finite() && *d > 0.0);
            if let Some(d) = d {
                let pow_limit = state.node.params().pow_limit;
                let mut clients = state.clients.lock().unwrap();
                let c = clients.get_mut(&client_id).ok_or("gone")?;
                if !c.pinned {
                    c.requested = Some(d);
                    // Already mining: apply it now. The lane bound is not known
                    // here; the share check enforces it regardless.
                    if c.net_init {
                        c.share_target =
                            clamp_share_target(target_for_diff(d), state.algo, U256::zero(), pow_limit);
                        c.window_start = Instant::now();
                        c.window_shares = 0;
                        let now = diff_for_target(c.share_target);
                        push(c, json!({"id": null, "method": "mining.set_difficulty", "params": [now]}));
                    }
                    println!(
                        "[stratum-direct:{}] miner {client_id} suggested share difficulty {d}",
                        state.algo
                    );
                }
            }
            Ok(json!(true))
        }
        // A raw target hint is acknowledged only: difficulty is the unit every
        // miner here actually negotiates in.
        "mining.suggest_target" => Ok(json!(true)),
        "mining.submit" => {
            let p = params.as_array().ok_or("bad params")?;
            if p.len() < 5 {
                return Err("expected [worker, job, extranonce2, ntime, nonce]".into());
            }
            let job_id = p[1].as_str().ok_or("bad job id")?;
            let en2: [u8; EN2_SIZE] = decode_fixed(p[2].as_str().ok_or("bad extranonce2")?)?;
            let ntime = u32::from_str_radix(p[3].as_str().ok_or("bad ntime")?, 16)
                .map_err(|_| "bad ntime hex")?;
            let nonce = u32::from_str_radix(p[4].as_str().ok_or("bad nonce")?, 16)
                .map_err(|_| "bad nonce hex")?;
            // BIP 310 version-rolling: 6th param carries the rolled bits.
            let version_bits = p
                .get(5)
                .and_then(|v| v.as_str())
                .and_then(|h| u32::from_str_radix(h, 16).ok());

            let (en1, worker, miner_addr, vmask) = {
                let clients = state.clients.lock().unwrap();
                let c = clients.get(&client_id).ok_or("gone")?;
                let Some(addr) = c.address else {
                    return Err("authorize before submitting".into());
                };
                (c.extranonce1, c.worker.clone(), addr, c.version_mask)
            };
            let (block, coinbase, header, nbits) = {
                let jobs = state.jobs.lock().unwrap();
                let Some((_, job)) = jobs.get(job_id) else {
                    println!(
                        "[stratum-direct:{}] miner {client_id} submit for UNKNOWN job {job_id:?}",
                        state.algo
                    );
                    return Err("unknown job".into());
                };
                let mut coinbase =
                    Vec::with_capacity(job.coinb1.len() + 4 + EN2_SIZE + job.coinb2.len());
                coinbase.extend_from_slice(&job.coinb1);
                coinbase.extend_from_slice(&en1);
                coinbase.extend_from_slice(&en2);
                coinbase.extend_from_slice(&job.coinb2);
                let merkle = sha256d(&coinbase);
                let _ = vmask;
                let version = match version_bits {
                    Some(bits) => (job.version & !STD_VERSION_MASK) | (bits & STD_VERSION_MASK),
                    None => job.version,
                };
                let mut header = [0u8; 80];
                header[0..4].copy_from_slice(&version.to_le_bytes());
                // prevhash stays zero
                header[36..68].copy_from_slice(&merkle);
                header[68..72].copy_from_slice(&ntime.to_le_bytes());
                header[72..76].copy_from_slice(&job.nbits.to_le_bytes());
                header[76..80].copy_from_slice(&nonce.to_le_bytes());
                (job.block.clone(), coinbase, header, job.nbits)
            };

            let pow = parent::pow_hash(state.algo, &header).ok_or("algo vanished")?;
            let pow_val = U256::from_little_endian(&pow);
            let lane_target = compact_to_target(nbits).unwrap_or_default();
            let share_target = {
                let clients = state.clients.lock().unwrap();
                let c = clients.get(&client_id).ok_or("gone")?;
                // Never harder than the block itself: a hash that IS a block
                // must not be turned away as a low-difficulty share.
                c.share_target.max(lane_target)
            };
            if pow_val > share_target {
                if let Some(c) = state.clients.lock().unwrap().get_mut(&client_id) {
                    c.rejected += 1;
                }
                // Dump the full reconstruction for the first 8 rejects per miner
                // (was: just the first) so a firmware-specific header mismatch is
                // actually captured in the journal for diagnosis.
                let first = {
                    let clients = state.clients.lock().unwrap();
                    clients.get(&client_id).map(|c| c.rejected <= 8).unwrap_or(false)
                };
                if first {
                    let jobs = state.jobs.lock().unwrap();
                    if let Some((_, job)) = jobs.get(job_id) {
                        println!(
                            "[shakedown:{}] miner {client_id} job={job_id}\n  params={}\n  en1={} en2={} ntime={ntime:08x} nonce={nonce:08x} vbits={}\n  job.version={:08x} nbits={:08x} coinb1={}\n  coinb2={} reconstructed_header={}\n  pow={} share_target={}",
                            state.algo,
                            serde_json::to_string(p).unwrap_or_default(),
                            hex::encode(en1), hex::encode(en2),
                            version_bits.map(|v| format!("{v:08x}")).unwrap_or_else(|| "-".into()),
                            job.version, job.nbits,
                            hex::encode(&job.coinb1), hex::encode(&job.coinb2),
                            hex::encode(header),
                            hex::encode(pow), target_hex(share_target),
                        );
                    }
                }
                return Err("low difficulty share".into());
            }
            if state.opts.mode == PoolMode::Pplns {
                let weight =
                    u256_f64(state.node.params().pow_limit) / u256_f64(share_target).max(1.0);
                let mut shares = state.shares.lock().unwrap();
                shares.push_back((miner_addr, weight));
                while shares.len() > state.opts.window {
                    shares.pop_front();
                }
            }
            record_share_and_retarget(state, client_id, lane_target);

            if pow_val <= lane_target {
                let mut full = block;
                full.aux_pow = Some(AuxPow {
                    parent_algo: state.algo.into(),
                    parent_header: header.to_vec(),
                    parent_coinbase: coinbase,
                    coinbase_branch: vec![],
                    chain_branch: vec![],
                    chain_index: 0,
                });
                let height = full
                    .transactions
                    .first()
                    .and_then(|t| t.coinbase_data.get(..8))
                    .and_then(|d| d.try_into().ok().map(u64::from_le_bytes))
                    .unwrap_or_default();
                let hash_hex = {
                    let mut h = full.header.hash();
                    h.reverse();
                    hex::encode(h)
                };
                let reward: u64 = full.transactions[0].outputs.iter().map(|o| o.amount).sum();
                if state.node.submit_block(full, None) {
                    println!(
                        "[stratum-direct:{}:{}] miner {client_id} ({worker}) found BLOCK {height}!",
                        state.algo,
                        state.opts.mode.as_str(),
                    );
                    state.found.lock().unwrap().push(json!({
                        "height": height,
                        "hash": hash_hex,
                        "time": now_unix(),
                        "finder": worker,
                    }));
                    if state.opts.mode == PoolMode::Pplns {
                        if let Some(path) = &state.opts.ledger_path {
                            let shares = state.shares.lock().unwrap();
                            append_ledger_record(
                                path, &shares, height, &hash_hex, reward, state.opts.fee_bp,
                            );
                        }
                    }
                }
            }
            Ok(json!(true))
        }
        other => Err(format!("unknown method {other}")),
    }
}

fn record_share_and_retarget(state: &Arc<DirectState>, client_id: u64, lane_t: U256) {
    let pow_limit = state.node.params().pow_limit;
    let mut clients = state.clients.lock().unwrap();
    let Some(c) = clients.get_mut(&client_id) else { return };
    c.accepted += 1;
    c.window_shares += 1;
    // Accumulate this share's difficulty (at the diff it was mined at) for the
    // stable lifetime hashrate estimate.
    c.accepted_weight += u256_f64(state.node.params().pow_limit) / u256_f64(c.share_target).max(1.0);
    // A miner that fixed its own difficulty keeps it.
    if c.pinned {
        return;
    }
    let elapsed = c.window_start.elapsed().as_secs();
    if elapsed < RETARGET_SECS {
        return;
    }
    // Multiplicative retarget toward one share / TARGET_SHARE_SECS,
    // clamped to ×256 per step so a 100 TH/s ASIC converges in seconds,
    // never easier than the per-algorithm floor.
    let expected = (elapsed / TARGET_SHARE_SECS).max(1) as u64;
    let old = c.share_target;
    let ratio = (c.window_shares as u64).max(1) as f64 / expected as f64;
    if ratio > 1.5 || ratio < 0.5 {
        let factor = ratio.clamp(1.0 / 256.0, 256.0);
        let scaled = u256_f64(c.share_target) / factor;
        let mut t = U256::zero();
        // reconstruct a U256 from the f64 magnitude (coarse is fine here)
        let exp = scaled.log2().clamp(10.0, 255.0) as u32;
        t = (U256::one() << exp) | (U256::one() << exp.saturating_sub(1));
        // Balance against the LIVE network block target: a share is never harder
        // than a block (share_target >= lane_t) and never easier than pow_limit.
        // Falls back to the per-algo floor only if there's no live target.
        c.share_target = if lane_t.is_zero() {
            t.min(floor_target(state))
        } else {
            let (_, hardest) = balanced_targets(lane_t, pow_limit);
            t.max(hardest).min(pow_limit)
        };
    }
    c.window_start = Instant::now();
    c.window_shares = 0;
    if c.share_target != old {
        let d = u256_f64(diff1()) / u256_f64(c.share_target).max(1.0);
        push(c, json!({"id": null, "method": "mining.set_difficulty", "params": [d]}));
    }
}

fn stats_loop(state: Arc<DirectState>) {
    loop {
        thread::sleep(Duration::from_secs(15));
        let Some(path) = &state.opts.stats_path else { continue };
        let (miners, workers, accepted, rejected, hashrate, miners_detail) = {
            let clients = state.clients.lock().unwrap();
            let per_client = |c: &Client| {
                // Stable lifetime estimate: Σ accepted share difficulty / seconds
                // connected (the old window value reset to 0 on each vardiff retarget).
                c.accepted_weight / c.connected_at.elapsed().as_secs_f64().max(1.0)
            };
            let miners_detail: Vec<serde_json::Value> = clients
                .values()
                .filter(|c| c.address.is_some())
                .map(|c| json!({
                    "worker": c.worker,
                    "hashrate_est": per_client(c),
                    "accepted": c.accepted,
                    "rejected": c.rejected,
                }))
                .collect();
            (
                clients.len(),
                clients.values().filter(|c| c.address.is_some()).count(),
                clients.values().map(|c| c.accepted).sum::<u64>(),
                clients.values().map(|c| c.rejected).sum::<u64>(),
                clients.values().map(per_client).sum::<f64>(),
                miners_detail,
            )
        };
        let found = state.found.lock().unwrap();
        let stats = json!({
            "pool": "blockle",
            "coin": "BLOCK",
            "algorithm": state.algo,
            "mode": if state.opts.mode == PoolMode::Pplns { "pplns-direct" } else { "solo-direct" },
            "pplns_window_shares": state.shares.lock().unwrap().len(),
            "endpoint": state.opts.endpoint,
            "fee_percent": state.opts.fee_bp as f64 / 100.0,
            "miners": miners,
            "workers": workers,
            "hashrate_sols_est": hashrate,
            "shares_accepted": accepted,
            "shares_rejected": rejected,
            "miners_detail": miners_detail,
            "blocks_found": found.len(),
            "last_block": found.last(),
            "recent_blocks": found.iter().rev().take(25).collect::<Vec<_>>(),
            "pool_address": encode_address(&state.opts.pool_address),
            "updated": now_unix(),
        });
        drop(found);
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let _ = std::fs::write(path, stats.to_string());
    }
}

fn decode_fixed<const N: usize>(s: &str) -> Result<[u8; N], String> {
    let bytes = hex::decode(s).map_err(|_| "bad hex".to_string())?;
    bytes.try_into().map_err(|_| format!("expected {N} bytes"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pow_limit() -> U256 {
        U256::MAX >> 1
    }

    /// The sha256d lane as it stood when rentals could not mine it: `bits`
    /// 18060bf8, a block difficulty near 9e10.
    fn sha256d_lane() -> U256 {
        compact_to_target(0x1806_0bf8).expect("lane bits")
    }

    /// THE REGRESSION. A big lane must not set the starting share difficulty:
    /// 1/32 of this lane is ~2.8 billion, which no rented rig can meet.
    #[test]
    fn a_big_lane_no_longer_sets_a_billion_difficulty_start() {
        let floor = diff1() / U256::from(initial_diff("sha256d"));
        let start = start_target("sha256d", floor, None, sha256d_lane(), pow_limit());
        let d = diff_for_target(start);
        assert!((65_000.0..66_000.0).contains(&d), "start difficulty was {d}");

        // What it used to be, for the record of how far off that was.
        let (old, _) = balanced_targets(sha256d_lane(), pow_limit());
        assert!(diff_for_target(old) > 1e9);
    }

    /// On a lane easier than the per-algo start, the balanced figure still
    /// wins, and a share is never harder than a block.
    #[test]
    fn a_small_lane_still_starts_below_its_block_difficulty() {
        let lane = diff1() / U256::from(100u64); // block difficulty 100
        let floor = diff1() / U256::from(initial_diff("sha256d"));
        let start = start_target("sha256d", floor, None, lane, pow_limit());
        assert!(start >= lane, "never harder than a block");
        assert!(diff_for_target(start) < 100.0);
    }

    #[test]
    fn a_requested_difficulty_is_used_and_clamped() {
        let floor = diff1() / U256::from(initial_diff("sha256d"));
        let at = |d: f64| {
            diff_for_target(start_target("sha256d", floor, Some(d), sha256d_lane(), pow_limit()))
        };
        assert!((at(500_000.0) - 500_000.0).abs() < 1.0);
        assert!((at(1024.0) - 1024.0).abs() < 0.01);
        // Below the algorithm's minimum: raised to it.
        assert!((at(1.0) - min_diff("sha256d")).abs() < 0.01);
        // Above the block difficulty: lowered to it.
        let block = diff_for_target(sha256d_lane());
        assert!((at(1e15) - block).abs() / block < 1e-6);
    }

    #[test]
    fn the_password_carries_a_fixed_difficulty() {
        assert_eq!(password_diff("d=65536"), Some(65536.0));
        assert_eq!(password_diff("x,d=1024"), Some(1024.0));
        assert_eq!(password_diff("c=BLOCK;diff=8192"), Some(8192.0));
        assert_eq!(password_diff("SD=4096 foo"), Some(4096.0));
        for none in ["", "x", "123", "d=", "d=abc", "d=0", "d=-5", "id=7"] {
            assert_eq!(password_diff(none), None, "{none:?}");
        }
    }

    #[test]
    fn difficulty_and_target_round_trip() {
        for d in [0.25, 1.0, 256.0, 65_536.0, 1e9] {
            let back = diff_for_target(target_for_diff(d));
            assert!((back - d).abs() / d < 1e-6, "{d} -> {back}");
        }
        assert_eq!(min_diff("sha256d"), 256.0);
        assert_eq!(min_diff("scrypt"), 0.25);
    }
}
