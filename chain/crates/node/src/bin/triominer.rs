//! `blockle-triominer` — a CPU kHeavyHash stratum client.
//!
//! WHY A MINER IS PART OF THE POOL'S DELIVERABLE.
//!
//! The pool's job payload is `pre_pow_hash` as four little-endian u64 words. A
//! byte-order or word-order mistake there is the worst bug available: the miner
//! hashes happily, reports a sane hashrate, and never finds anything. Nothing
//! errors and nothing logs — the pool simply earns nothing. No assertion on the
//! pool's own output can catch it, because the pool and a miner written from the
//! pool's own structs would share the mistake.
//!
//! So this client is written from the WIRE outwards. It takes the four words and
//! a timestamp off the socket, reaches kHeavyHash through
//! `kaspa::pow_from_pre` — which accepts exactly what real firmware holds and
//! nothing else — and submits. If the pool then accepts the share, the dialect
//! is right. That is a claim no self-test can make.
//!
//! It is also genuinely useful: a CPU gets nowhere against mainnet Kaspa, but
//! `--share-shift` can be set high enough that shares flow, which is how to
//! confirm a lane is alive and accounting correctly without waiting on an ASIC.
//!
//! NOT a competitive miner. One thread, no SIMD, no batching.

use std::collections::HashSet;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use blockle_pow::kaspa;
use blockle_pow::U256;
use serde_json::{json, Value};

fn usage() -> ! {
    eprintln!(
        "blockle-triominer — CPU kHeavyHash stratum client

  --pool <host:port>    stratum endpoint        [127.0.0.1:3350]
  --user <name>         worker name             [triominer]
  --threads <n>         grinding threads        [1]
  --seconds <n>         stop after n seconds    [0 = forever]
  --shares <n>          stop after n accepted   [0 = unlimited]"
    );
    std::process::exit(2);
}

struct Job {
    id: String,
    pre: [u8; 32],
    timestamp: u64,
    target: U256,
}

/// Difficulty -> target, from `trio` so the pool and this client cannot drift.
///
/// They did drift once, which is why it is shared rather than reimplemented:
/// the pool's integer division made every advertised difficulty
/// `f64::MIN_POSITIVE`, this side read that as "accept everything", and every
/// share was submitted on the first hash and rejected.
fn difficulty_to_target(diff: f64) -> U256 {
    blockle_node::trio::difficulty_to_target(diff)
}

fn main() {
    let mut pool = "127.0.0.1:3350".to_string();
    let mut user = "triominer".to_string();
    let mut threads = 1usize;
    let mut seconds = 0u64;
    let mut want_shares = 0u64;

    let args: Vec<String> = std::env::args().skip(1).collect();
    let value = |i: usize| -> String {
        match args.get(i + 1) {
            Some(v) if !v.starts_with("--") => v.clone(),
            _ => usage(),
        }
    };
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--pool" => pool = value(i),
            "--user" => user = value(i),
            "--threads" => threads = value(i).parse().unwrap_or_else(|_| usage()),
            "--seconds" => seconds = value(i).parse().unwrap_or_else(|_| usage()),
            "--shares" => want_shares = value(i).parse().unwrap_or_else(|_| usage()),
            _ => usage(),
        }
        i += 2;
    }

    let sock = match TcpStream::connect(&pool) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[triominer] cannot connect to {pool}: {e}");
            std::process::exit(1);
        }
    };
    sock.set_nodelay(true).ok();
    let mut out = sock.try_clone().expect("clone socket");
    let mut reader = BufReader::new(sock);

    let send = |w: &mut TcpStream, v: Value| {
        let mut s = v.to_string();
        s.push('\n');
        let _ = w.write_all(s.as_bytes());
    };
    send(&mut out, json!({"id":1,"method":"mining.subscribe","params":["blockle-triominer/1.0"]}));
    send(&mut out, json!({"id":2,"method":"mining.authorize","params":[user, "x"]}));

    let job: Arc<Mutex<Option<Arc<Job>>>> = Arc::new(Mutex::new(None));
    let difficulty = Arc::new(Mutex::new(1.0f64));
    let accepted = Arc::new(AtomicU64::new(0));
    let rejected = Arc::new(AtomicU64::new(0));
    let hashes = Arc::new(AtomicU64::new(0));
    let stop = Arc::new(AtomicU64::new(0));
    /*
     * WHICH REPLIES ARE SHARE REPLIES.
     *
     * A live run reported "share ACCEPTED" twice while the pool's own counters
     * said two REJECTED and zero shares. The replies to `mining.subscribe` and
     * `mining.authorize` are also `{"id":…, "result":true}`, and this client
     * was counting them. The pool was right and the miner was lying.
     *
     * So only ids this client actually submitted under are counted. Guessing
     * by id range would work today and break the moment the handshake changes.
     */
    let submitted: Arc<Mutex<HashSet<u64>>> = Arc::new(Mutex::new(HashSet::new()));

    // Grinders. Each starts at a different nonce so threads do not duplicate.
    for t in 0..threads.max(1) {
        let job = job.clone();
        let hashes = hashes.clone();
        let stop = stop.clone();
        let mut writer = out.try_clone().expect("clone socket");
        let submitted = submitted.clone();
        let user = user.clone();
        std::thread::spawn(move || {
            let mut nonce = (t as u64) << 40;
            let mut current = String::new();
            let mut submit_id = 100u64 + t as u64 * 1_000_000;
            loop {
                if stop.load(Ordering::Relaxed) != 0 {
                    return;
                }
                let Some(j) = job.lock().unwrap().clone() else {
                    std::thread::sleep(Duration::from_millis(50));
                    continue;
                };
                if j.id != current {
                    current = j.id.clone();
                    // Restart in this thread's own band for the new job.
                    nonce = (t as u64) << 40;
                }
                // A batch between job checks: locking per hash would cost more
                // than the hash.
                for _ in 0..2_000 {
                    nonce = nonce.wrapping_add(1);
                    let pow = kaspa::pow_from_pre(&j.pre, j.timestamp, nonce);
                    hashes.fetch_add(1, Ordering::Relaxed);
                    if U256::from_little_endian(&pow) <= j.target {
                        submit_id += 1;
                        let msg = json!({
                            "id": submit_id,
                            "method": "mining.submit",
                            "params": [user, j.id, format!("{nonce:016x}")],
                        });
                        // Recorded BEFORE the write, so a fast reply cannot
                        // arrive before the id is known.
                        submitted.lock().unwrap().insert(submit_id);
                        let mut s = msg.to_string();
                        s.push('\n');
                        if writer.write_all(s.as_bytes()).is_err() {
                            return;
                        }
                    }
                }
            }
        });
    }

    let started = Instant::now();
    let mut line = String::new();
    loop {
        if seconds > 0 && started.elapsed().as_secs() >= seconds {
            break;
        }
        if want_shares > 0 && accepted.load(Ordering::Relaxed) >= want_shares {
            break;
        }
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) => {
                eprintln!("[triominer] pool closed the connection");
                break;
            }
            Ok(_) => {}
            Err(e) => {
                eprintln!("[triominer] read error: {e}");
                break;
            }
        }
        let Ok(msg) = serde_json::from_str::<Value>(line.trim()) else {
            continue;
        };

        match msg.get("method").and_then(|m| m.as_str()) {
            Some("mining.set_difficulty") => {
                if let Some(d) = msg.get("params").and_then(|p| p.get(0)).and_then(|d| d.as_f64()) {
                    *difficulty.lock().unwrap() = d;
                    println!("[triominer] difficulty {d:.6}");
                }
            }
            Some("mining.notify") => {
                let p = msg.get("params").cloned().unwrap_or(Value::Null);
                let id = p
                    .get(0)
                    .and_then(|v| v.as_str().map(|s| s.to_string()).or_else(|| v.as_u64().map(|n| n.to_string())))
                    .unwrap_or_default();
                let words: Vec<u64> = p
                    .get(1)
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|w| w.as_u64()).collect())
                    .unwrap_or_default();
                let timestamp = p.get(2).and_then(|v| v.as_u64()).unwrap_or(0);
                if words.len() != 4 {
                    eprintln!("[triominer] notify had {} words, expected 4", words.len());
                    continue;
                }
                // Reconstruct exactly as firmware does: four LITTLE-endian u64s.
                let mut pre = [0u8; 32];
                for (k, w) in words.iter().enumerate() {
                    pre[k * 8..k * 8 + 8].copy_from_slice(&w.to_le_bytes());
                }
                let target = difficulty_to_target(*difficulty.lock().unwrap());
                *job.lock().unwrap() = Some(Arc::new(Job { id: id.clone(), pre, timestamp, target }));
                println!("[triominer] job {id} ts={timestamp}");
            }
            _ => {
                // Only a reply to an id we submitted under is a share reply.
                let Some(id) = msg.get("id").and_then(|v| v.as_u64()) else {
                    continue;
                };
                if !submitted.lock().unwrap().remove(&id) {
                    continue; // handshake reply, or something we did not send
                }
                if msg.get("result").and_then(|r| r.as_bool()) == Some(true) {
                    let n = accepted.fetch_add(1, Ordering::Relaxed) + 1;
                    println!("[triominer] share ACCEPTED ({n} total)");
                } else {
                    let n = rejected.fetch_add(1, Ordering::Relaxed) + 1;
                    println!("[triominer] share REJECTED ({n}): {}", msg.get("error").unwrap_or(&Value::Null));
                }
            }
        }
    }

    stop.store(1, Ordering::Relaxed);
    let secs = started.elapsed().as_secs_f64().max(0.001);
    let h = hashes.load(Ordering::Relaxed);
    println!(
        "[triominer] {} accepted, {} rejected, {h} hashes, {:.0} H/s",
        accepted.load(Ordering::Relaxed),
        rejected.load(Ordering::Relaxed),
        h as f64 / secs
    );
    // Non-zero when nothing landed, so this is usable as a health check.
    if accepted.load(Ordering::Relaxed) == 0 {
        std::process::exit(1);
    }
}
