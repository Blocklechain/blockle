//! The bridge and the node, joined by the wire they actually share.
//!
//! WHY THIS FILE EXISTS.
//!
//! `zz_trio_endtoend.rs` proves consensus accepts a Kaspa parent — by building
//! an `AuxPow` struct and a `Block` in-process and calling `connect_block`. It
//! never touches `createauxblock` or `submitauxblock`. So two defects sat on
//! the one stretch of the path nothing exercised, and an integrator running the
//! bridge against a regtest node found both:
//!
//! 1. BYTE ORDER. `createauxblock` returns the hash as displayed —
//!    byte-reversed. The bridge committed those bytes as they came; consensus
//!    compares the internal order. Every proof was refused with "kaspa coinbase
//!    commits a different block header".
//! 2. JSON SHAPE. The bridge sent the proof's byte fields as hex strings; the
//!    node deserialises them as arrays. Every submission was refused with
//!    "bad auxpow" before validation began.
//!
//! Each was invisible to a test that owned both ends of the conversation. This
//! one owns neither: it starts a real node, speaks HTTP to its aux interface,
//! and uses only the bridge's own functions (`trio::aux_work_hash`,
//! `trio::commitment_for_hash`, `trio::auxpow_json`) to get from the reply to
//! the submission. The tip moving is the only thing that counts as passing.

use std::process;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use blockle_chain::{mine_block, Chain, ChainParams};
use blockle_core::keys::{encode_address, Keypair};
use blockle_node::{httpc, p2p, pool, storage, trio};
use blockle_pow::difficulty::{compact_to_target, hash_meets_target};
use blockle_pow::kaspa::{KaspaCoinbase, KaspaHeader};

/// The mainnet template `zz_trio_endtoend.rs` uses: one parent level, one
/// output, `blueWork` verbatim.
const TEMPLATE: &str = r#"{
  "block": {
    "header": {
      "version": 2,
      "parentsByLevel": [["cc19a04038a7a6e14d52fd6ebe1268299988ff7fa13ebb116d06bb0e76677130"]],
      "hashMerkleRoot": "a03555199edaadaedc290d8d5d33d5a27fb211481d6dad0ef935b3a3d9644745",
      "acceptedIdMerkleRoot": "9235f0325f3cf14570c9541e79a1450d8070a192a4bb82eb3c3e5da48a53694b",
      "utxoCommitment": "0000000000000000000000000000000000000000000000000000000000000000",
      "timestamp": 1796344708588,
      "bits": 436373442,
      "nonce": 0,
      "daaScore": 11271246,
      "blueScore": 11231828,
      "blueWork": "0000000000000000000000000031a1edb31494b033ad1d0d",
      "pruningPoint": "0000000000000000000000000000000000000000000000000000000000000000"
    },
    "transactions": [{
      "version": 1,
      "inputs": [],
      "outputs": [{
        "value": 194705865,
        "scriptPublicKey": "0000204a36164c32ac44e9dcaff81e0f9c982828720221a0f68e3f39732f3a08854f20ac",
        "covenant": null
      }],
      "lockTime": 0,
      "subnetworkId": "0100000000000000000000000000000000000000",
      "gas": 0,
      "mass": 0,
      "payload": ""
    }]
  }
}"#;

struct Rig {
    node: Arc<p2p::Node>,
    url: String,
    datadir: std::path::PathBuf,
}

impl Drop for Rig {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.datadir);
    }
}

/// A regtest node with genesis mined and its aux interface listening.
fn rig(port_off: u16) -> Rig {
    let params = ChainParams::regtest();
    let datadir =
        std::env::temp_dir().join(format!("blockle-auxwire-{}-{}", process::id(), port_off));
    let _ = std::fs::remove_dir_all(&datadir);

    let wallet = Keypair::generate();
    let mut chain = Chain::new(params.clone());
    let (genesis, _) = mine_block(&chain, wallet.address(), &[]).unwrap();
    chain.connect_block(genesis.clone()).unwrap();
    storage::append_block(&datadir, &genesis).unwrap();

    let p2p_port = 27000 + (process::id() % 1500) as u16 + port_off;
    let aux = format!("127.0.0.1:{}", p2p_port + 1);
    let node = p2p::Node::new(
        p2p::NodeConfig {
            datadir: datadir.clone(),
            params,
            listen: format!("127.0.0.1:{p2p_port}"),
            connect: vec![],
            mine_to: Some(wallet.address()),
            local_mine: false,
            mine_blocks: None,
            mine_interval: None,
            pools: vec![],
            reorg_authority: false,
            selfcheck_reorg: false,
            min_relay_fee: 0,
            max_mempool_bytes: 0,
        },
        chain,
        vec![],
    );
    {
        let node = node.clone();
        thread::spawn(move || node.run().unwrap());
    }
    pool::spawn_aux_http(node.clone(), aux.clone());

    let url = format!("http://{aux}/");
    let deadline = Instant::now() + Duration::from_secs(10);
    while rpc(&url, "getauxchaininfo", json!([])).is_err() {
        assert!(Instant::now() < deadline, "the aux interface never came up");
        thread::sleep(Duration::from_millis(50));
    }
    Rig { node, url, datadir }
}

/// One JSON-RPC call, exactly as the bridge makes it.
fn rpc(url: &str, method: &str, params: Value) -> Result<Value, String> {
    let body = json!({ "id": 1, "method": method, "params": params }).to_string();
    let raw = httpc::post_json(url, body.as_bytes()).map_err(|e| e.to_string())?;
    let v: Value = serde_json::from_slice(&raw).map_err(|e| e.to_string())?;
    match v.get("error") {
        Some(e) if !e.is_null() => Err(e.to_string()),
        _ => v.get("result").cloned().ok_or_else(|| "no result".to_string()),
    }
}

/// A Kaspa parent whose coinbase commits to `commit`, alongside a ZKas tag.
fn parent_committing_to(commit: &[u8; 32]) -> (KaspaHeader, KaspaCoinbase) {
    let v: Value = serde_json::from_str(TEMPLATE).unwrap();
    let mut payload = b"2.1.0/blockle-trio/".to_vec();
    payload.extend_from_slice(format!("ZKM1{}", "cd".repeat(32)).as_bytes());
    payload.extend_from_slice(trio::commitment_for_hash(commit).as_bytes());

    let mut tx = v["block"]["transactions"][0].clone();
    tx["payload"] = Value::String(hex::encode(&payload));
    let coinbase = trio::coinbase_from_template(&tx).unwrap();
    let mut header = trio::header_from_template(&v["block"]["header"]).unwrap();
    header.hash_merkle_root = coinbase.tx_hash();
    (header, coinbase)
}

fn grind(header: &KaspaHeader, bits: u32) -> KaspaHeader {
    let limit = compact_to_target(bits).unwrap();
    let mut h = header.clone();
    for nonce in 0u64..2_000_000 {
        h.nonce = nonce;
        if hash_meets_target(&h.pow_hash(), bits, limit) {
            return h;
        }
    }
    panic!("no nonce met BLOCK's regtest target");
}

fn bits_of(work: &Value) -> u32 {
    u32::from_str_radix(work["bits"].as_str().unwrap(), 16).unwrap()
}

fn height(node: &p2p::Node) -> u64 {
    node.snapshot().0.height().unwrap_or(0)
}

/// Work → commitment → solved parent → submission, by the bridge's own code.
/// Returns the JSON-RPC outcome of `submitauxblock`.
fn mine_one(url: &str, payout: Value) -> (Value, Result<Value, String>) {
    let work = rpc(url, "createauxblock", json!([payout, "kaspa"])).expect("createauxblock");
    let rpc_hash = work["hash"].as_str().unwrap().to_string();

    let commit = trio::aux_work_hash(&rpc_hash).expect("a 32-byte hash");
    let (header, coinbase) = parent_committing_to(&commit);
    let solved = grind(&header, bits_of(&work));

    let auxpow = trio::auxpow_json(&coinbase, &[], &solved);
    let out = rpc(url, "submitauxblock", json!([rpc_hash, auxpow]));
    (work, out)
}

/// THE TEST THIS FILE IS FOR: what the bridge sends, the node accepts.
#[test]
fn the_bridge_lands_a_block_through_the_aux_interface() {
    let r = rig(0);
    let miner = Keypair::generate();
    assert_eq!(height(&r.node), 0);

    let (work, out) = mine_one(&r.url, json!(encode_address(&miner.address())));
    assert_eq!(out, Ok(json!(true)), "the node must accept the bridge's submission");
    assert_eq!(height(&r.node), 1, "and the chain must have grown");

    let (chain, _) = r.node.snapshot();
    let tip = chain.blocks.last().unwrap();
    assert_eq!(
        blockle_core::display_hash(&tip.header.hash()),
        work["hash"].as_str().unwrap(),
        "the block that landed is the work that was handed out"
    );
    let outs = &tip.transactions[0].outputs;
    assert_eq!(outs.len(), 1);
    assert_eq!(outs[0].recipient, miner.address(), "paid to the address asked for");
}

/// BUG 1, pinned from the other side: committing the RPC string's bytes as
/// they come — what the bridge used to do — is refused.
#[test]
fn committing_the_displayed_hash_unreversed_is_refused() {
    let r = rig(10);
    let miner = encode_address(&Keypair::generate().address());
    let work = rpc(&r.url, "createauxblock", json!([miner, "kaspa"])).unwrap();
    let rpc_hash = work["hash"].as_str().unwrap().to_string();

    let naive: [u8; 32] = hex::decode(&rpc_hash).unwrap().try_into().unwrap();
    assert_ne!(naive, trio::aux_work_hash(&rpc_hash).unwrap());
    let (header, coinbase) = parent_committing_to(&naive);
    let solved = grind(&header, bits_of(&work));

    let out = rpc(
        &r.url,
        "submitauxblock",
        json!([rpc_hash, trio::auxpow_json(&coinbase, &[], &solved)]),
    );
    assert!(out.is_err(), "a reversed commitment must not land a block");
    assert_eq!(height(&r.node), 0);
}

/// BUG 2, from the other side: an integrator who sends hex strings — the
/// spelling every other field here uses — is now understood as well.
#[test]
fn hex_string_proof_fields_are_accepted_too() {
    let r = rig(20);
    let miner = encode_address(&Keypair::generate().address());
    let work = rpc(&r.url, "createauxblock", json!([miner, "kaspa"])).unwrap();
    let rpc_hash = work["hash"].as_str().unwrap().to_string();

    let (header, coinbase) = parent_committing_to(&trio::aux_work_hash(&rpc_hash).unwrap());
    let solved = grind(&header, bits_of(&work));
    let auxpow = json!({
        "parent_algo": "kaspa",
        "parent_header": hex::encode(solved.encode()),
        "parent_coinbase": hex::encode(coinbase.encode()),
        "coinbase_branch": [],
        "chain_branch": [],
        "chain_index": 0,
    });
    assert_eq!(rpc(&r.url, "submitauxblock", json!([rpc_hash, auxpow])), Ok(json!(true)));
    assert_eq!(height(&r.node), 1);
}

/// A 99% / 1% split: asked for, confirmed in the reply, and present in the
/// coinbase of the block that lands — to the base unit.
#[test]
fn a_99_1_split_is_echoed_and_paid_in_the_coinbase() {
    let r = rig(30);
    let miner = Keypair::generate().address();
    let operator = Keypair::generate().address();
    let payouts = json!([
        [encode_address(&miner), 9900],
        [encode_address(&operator), 100],
    ]);

    let (work, out) = mine_one(&r.url, payouts.clone());
    assert_eq!(work["payouts"], payouts, "the node must confirm the split it will pay");
    assert_eq!(out, Ok(json!(true)));

    let (chain, _) = r.node.snapshot();
    let outs = &chain.blocks.last().unwrap().transactions[0].outputs;
    assert_eq!(outs.len(), 2, "one coinbase, two outputs");
    assert_eq!(outs[0].recipient, miner);
    assert_eq!(outs[1].recipient, operator);

    let reward = outs[0].amount + outs[1].amount;
    assert_eq!(outs[0].amount as u128, reward as u128 * 9900 / 10_000);
    assert_eq!(outs[1].amount, reward - outs[0].amount, "the remainder, dust included");
    assert!(outs[1].amount > 0);
}

/// A plain address still echoes — as a one-entry list at 10,000 — so a bridge
/// can always tell a node that knows about payouts from one that does not.
#[test]
fn a_single_address_echoes_as_the_whole_reward() {
    let r = rig(40);
    let miner = encode_address(&Keypair::generate().address());
    let work = rpc(&r.url, "createauxblock", json!([miner, "kaspa"])).unwrap();
    assert_eq!(work["payouts"], json!([[miner, 10_000]]));
}

/// A split that does not add up is an error — never silently the node's own
/// wallet, which is what an unrecognised first parameter used to become.
#[test]
fn a_split_that_does_not_sum_is_refused() {
    let r = rig(50);
    let a = encode_address(&Keypair::generate().address());
    let b = encode_address(&Keypair::generate().address());
    for bad in [
        json!([[a, 9900], [b, 50]]),
        json!([[a, 9900], [b, 200]]),
        json!([[a, 5000], [a, 5000]]),
        json!([[a, 10_000], [b, 0]]),
    ] {
        let out = rpc(&r.url, "createauxblock", json!([bad, "kaspa"]));
        assert!(out.is_err(), "must refuse {bad}, got {out:?}");
    }
}
