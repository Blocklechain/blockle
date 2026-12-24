//! The ZKas half of three-way merged mining, built from REAL templates.
//!
//! WHY THIS FILE EXISTS.
//!
//! `blockle_pow::zkas` transcribes another chain's byte formats by hand: the
//! borsh layout of its header and transaction types, its commitment hash, its
//! nonce binding. A transcription that only round-trips through itself proves
//! nothing — and the failure it hides is the expensive one, a pool that mines
//! perfectly and whose every ZKas block is refused.
//!
//! So the block this test builds was checked by the ZKas node's OWN code: a
//! small program linking the node's `kaspa-rpc-core` and `kaspa-pow` crates
//! decodes the `submitBlock` request exactly as the node's RPC does and runs
//! `check_pow_gated(.., AuxRule::Bound(mainnet genesis))`. It answered ACCEPT
//! for the block pinned below, and REJECT for each tampered variant. The pins
//! are what keep that verification true in CI, where the ZKas source is not
//! available: any change to the encoding changes the pinned bytes.
//!
//! To re-run the verification, build that checker and point
//! `ZKAS_REFCHECK` at it; the test then feeds it the same requests.
//!
//! The fixture is a pair of live mainnet templates (Kaspa with a placeholder
//! `ZKM1…BLK1…` extra data, ZKas with none). ZKas's `bits` are replaced with an
//! easy target so a CPU can solve the parent — ZKas checks the Kaspa header's
//! kHeavyHash against ZKAS'S OWN target, so a header that would never be a
//! Kaspa block is still a perfectly good ZKas parent.

use blockle_node::trio;
use blockle_pow::kaspa::{KaspaCoinbase, KaspaHeader};
use blockle_pow::zkas;
use serde_json::Value;
use std::io::Write;
use std::process::{Command, Stdio};

const FIXTURE: &str = include_str!("fixtures-zkas-merged.json");
/// About half of all hashes pass.
const EASY_BITS: u32 = 0x207f_ffff;
const BLOCK_HASH: [u8; 32] = [0x11; 32];

struct Built {
    child: trio::ZkasChild,
    parent: KaspaHeader,
    coinbase: KaspaCoinbase,
}

fn digest_hex(bytes: &[u8]) -> String {
    hex::encode(blake2b_simd::Params::new().hash_length(32).hash(bytes).as_bytes())
}

/// The merged job the pool would hand out, from the captured templates.
fn build() -> Built {
    let fx: Value = serde_json::from_str(FIXTURE).expect("fixture parses");

    let mut ztpl = fx["zkas"].clone();
    ztpl["block"]["header"]["bits"] = serde_json::json!(EASY_BITS);
    let child = trio::zkas_child(&ztpl, &zkas::ZKAS_MAINNET_GENESIS).expect("zkas child");

    let kblock = &fx["kaspa"]["block"];
    let mut coinbase = trio::coinbase_from_template(&kblock["transactions"][0]).expect("coinbase");
    // Swap the placeholder extra data for the real commitments, in place: the
    // binary prefix kaspad wrote in front of it is the genuine article.
    let placeholder = format!("ZKM1{}BLK1{}", "00".repeat(32), "11".repeat(32));
    let real = format!(
        "{}{}",
        zkas::format_commitment(&child.commitment),
        trio::commitment_for_hash(&BLOCK_HASH)
    );
    let at = coinbase
        .payload
        .windows(placeholder.len())
        .position(|w| w == placeholder.as_bytes())
        .expect("placeholder extra data is in the captured coinbase");
    coinbase.payload[at..at + real.len()].copy_from_slice(real.as_bytes());

    let mut parent = trio::header_from_template(&kblock["header"]).expect("kaspa header");
    // Coinbase-only, exactly as the pool rebuilds it.
    parent.hash_merkle_root = coinbase.tx_hash();

    Built { child, parent, coinbase }
}

/// Solve the Kaspa parent against ZKas's (easy) target, skipping any nonce
/// whose ZKas block would ALSO be natively valid — that block needs no witness
/// and would prove nothing about one.
fn solve(b: &Built) -> KaspaHeader {
    for nonce in 0u64..10_000 {
        let mut solved = b.parent.clone();
        solved.nonce = nonce;
        if !trio::pow_meets_bits(&solved.pow_hash(), EASY_BITS) {
            continue;
        }
        let mut z = b.child.header.clone();
        z.nonce = zkas::nonce_binding(&solved);
        if trio::pow_meets_bits(&z.pow_hash(), EASY_BITS) {
            continue;
        }
        return solved;
    }
    panic!("no usable nonce in 10,000 tries at an easy target");
}

fn request(block: &Value) -> String {
    serde_json::json!({ "block": block, "allowNonDAABlocks": false }).to_string()
}

/// Run the ZKas node's own verifier, when one has been built.
/// `None` when `ZKAS_REFCHECK` is unset, which is the normal CI case.
fn refcheck(req: &str) -> Option<(bool, String)> {
    let bin = std::env::var("ZKAS_REFCHECK").ok()?;
    let mut child = Command::new(bin)
        .arg("check")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("ZKAS_REFCHECK runs");
    child.stdin.take().unwrap().write_all(req.as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    Some((out.status.success() && text.contains("GATE ACCEPT"), text))
}

#[test]
fn both_commitments_sit_in_one_kaspa_coinbase() {
    let b = build();
    assert_eq!(
        zkas::find_commitment(&b.coinbase.payload),
        Some(b.child.commitment),
        "ZKas finds its commitment"
    );
    assert_eq!(
        blockle_pow::kaspa::find_block_commitment(&b.coinbase.payload),
        Some(BLOCK_HASH),
        "and BLOCK finds its own, in the same payload"
    );
    // The live budget: Kaspa's coinbase payload may be 204 bytes at most.
    assert!(b.coinbase.payload.len() <= 204, "payload is {} bytes", b.coinbase.payload.len());
}

#[test]
fn a_merged_zkas_block_is_what_the_zkas_node_accepts() {
    let b = build();
    let solved = solve(&b);
    let (block, hash) =
        trio::zkas_block_for_submit(&b.child, &solved, &b.coinbase, &[]).expect("assembles");

    // The nonce is derived from the parent, never ground.
    let nonce = block["header"]["nonce"].as_u64().unwrap();
    assert_eq!(nonce, zkas::nonce_binding(&solved));
    assert_eq!(nonce.to_le_bytes(), solved.block_hash()[..8]);

    // Nothing of the ZKas block body is touched.
    assert_eq!(block["transactions"], b.child.block["transactions"]);

    let witness = hex::decode(block["header"]["auxPow"].as_str().unwrap()).unwrap();
    assert_eq!(
        witness,
        zkas::borsh_aux_pow(&solved, &b.coinbase, &[]).unwrap(),
        "the witness is the solved parent, its coinbase, and an empty branch"
    );

    let req = request(&block);
    if let Some((ok, text)) = refcheck(&req) {
        assert!(ok, "the ZKas node's verifier must ACCEPT:\n{text}");
        assert!(text.contains(&format!("block_hash {}", hex::encode(hash))), "{text}");
        assert!(text.contains("cached_id_ok true"), "cached coinbase id is wrong:\n{text}");
    }

    // PINNED after the ZKas node's verifier accepted exactly these bytes.
    // If this fails, the encoding changed: re-verify before re-pinning.
    assert_eq!(solved.nonce, PIN_PARENT_NONCE, "fixture solves at a different nonce");
    assert_eq!(hex::encode(hash), PIN_ZKAS_BLOCK_HASH);
    assert_eq!(digest_hex(&witness), PIN_WITNESS_BLAKE2B);
}

#[test]
fn tampered_proofs_are_refused() {
    let b = build();
    let solved = solve(&b);

    // Assembly itself refuses a coinbase that does not carry the commitment…
    let mut other = b.coinbase.clone();
    let at = other.payload.windows(4).position(|w| w == b"ZKM1").unwrap();
    other.payload[at + 4] = if other.payload[at + 4] == b'0' { b'1' } else { b'0' };
    let mut reparent = solved.clone();
    reparent.hash_merkle_root = other.tx_hash();
    assert!(trio::zkas_block_for_submit(&b.child, &reparent, &other, &[]).is_err());
    // …and one that is not in the parent block at all.
    assert!(trio::zkas_block_for_submit(&b.child, &solved, &other, &[]).is_err());

    let (good, _) = trio::zkas_block_for_submit(&b.child, &solved, &b.coinbase, &[]).unwrap();

    // The node-side rules, when the verifier is available. Each of these is a
    // well-formed request that must be refused for a consensus reason.
    let mut wrong_nonce = good.clone();
    wrong_nonce["header"]["nonce"] = serde_json::json!(good["header"]["nonce"].as_u64().unwrap() ^ 1);
    let mut wrong_time = good.clone();
    wrong_time["header"]["timestamp"] =
        serde_json::json!(good["header"]["timestamp"].as_u64().unwrap() + 1);
    let mut no_witness = good.clone();
    no_witness["header"]["auxPow"] = serde_json::json!("");

    for (name, block) in [
        ("nonce not bound to the parent", wrong_nonce),
        ("timestamp changed after the work", wrong_time),
        ("witness stripped", no_witness),
    ] {
        if let Some((ok, text)) = refcheck(&request(&block)) {
            assert!(!ok, "{name} must be REFUSED by the ZKas verifier:\n{text}");
        }
    }
}

const PIN_PARENT_NONCE: u64 = 1;
const PIN_ZKAS_BLOCK_HASH: &str =
    "92a3da6e42b5df029836979aafecb8a4a86457f968653dd9694aed45271a8481";
const PIN_WITNESS_BLAKE2B: &str =
    "19f79b67ec47512c246c667d1a54b1125044f7c4b8e808d757cd47155e1568b1";
