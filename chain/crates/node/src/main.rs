//! `blockle` — node CLI: wallet, miner, P2P networking, chain management.

use blockle_node::{httpc, p2p, storage};

use std::path::{Path, PathBuf};
use std::fs;
use std::thread;
use std::sync::OnceLock;
use std::collections::HashMap;

use anyhow::{anyhow, bail, Context as _, Result};
use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};

use blockle_chain::{mine_block, Chain, ChainParams};
use blockle_core::keys::{decode_address, encode_address, Address, Keypair, SECRET_KEY_LEN};
use blockle_core::{display_hash, format_amount, parse_amount, Hash32, OutPoint, Transaction, TxInput, TxOutput};
use serde_json::json;

#[derive(Parser)]
#[command(
    name = "blockle",
    about = "Blockle: ASIC-friendly Equihash PoW chain with post-quantum signatures, native privacy and contracts (prototype)"
)]
struct Cli {
    /// Data directory for chain, wallet, and mempool files.
    #[arg(long, global = true, default_value = ".blockle")]
    datadir: PathBuf,
    /// Network: mainnet (Equihash 200,9) or regtest (48,5 — fast, for dev).
    #[arg(long, global = true, default_value = "mainnet")]
    network: String,
    /// Emit machine-readable JSON from transaction commands (GUIs/tooling).
    #[arg(long, global = true)]
    json: bool,
    /// Wallet passphrase for encrypted wallets (or set
    /// BLOCKLE_WALLET_PASSPHRASE; interactive runs prompt).
    #[arg(long, global = true)]
    passphrase: Option<String>,
    #[command(subcommand)]
    cmd: Cmd,
}

static JSON_MODE: OnceLock<bool> = OnceLock::new();
fn json_mode() -> bool { *JSON_MODE.get().unwrap_or(&false) }
static PASSPHRASE: OnceLock<Option<String>> = OnceLock::new();

/// The wallet passphrase: --passphrase, else the environment, else (on a
/// terminal) an interactive prompt the first time it is needed.
fn passphrase() -> Option<String> {
    PASSPHRASE
        .get_or_init(|| {
            std::env::var("BLOCKLE_WALLET_PASSPHRASE").ok().filter(|s| !s.is_empty()).or_else(
                || {
                    use std::io::IsTerminal;
                    // Prompt only on a real terminal: headless runs (CI,
                    // services, GUIs) must fail fast, not block on CONIN$.
                    if json_mode() || !std::io::stdin().is_terminal() {
                        return None;
                    }
                    rpassword::prompt_password("wallet passphrase: ").ok().filter(|s| !s.is_empty())
                },
            )
        })
        .clone()
}
fn emit_json(v: serde_json::Value) { if json_mode() { println!("{v}"); } }

#[derive(Subcommand)]
enum Cmd {
    /// Create a wallet (if needed) and mine the genesis block, paying the
    /// 210,000 BLOCK premine to your address.
    Init,
    /// Generate a wallet keypair (no-op if one already exists).
    Keygen,
    /// Print this wallet's address.
    Address,
    /// Run a node: listen for peers, sync, gossip, and optionally mine.
    Start {
        /// Address to accept peer connections on.
        #[arg(long, default_value = "127.0.0.1:18444")]
        listen: String,
        /// Peers to connect to (repeatable).
        #[arg(long)]
        connect: Vec<String>,
        /// Mine continuously while running.
        #[arg(long)]
        mine: bool,
        /// Stop mining after this many blocks (requires --mine).
        #[arg(long)]
        mine_blocks: Option<u64>,
        /// Reward address for mined blocks (defaults to your wallet).
        #[arg(long)]
        address: Option<String>,
        /// Solo pool: stratum endpoint where each miner's coinbase pays
        /// their own authorized BLOCK address (e.g. 0.0.0.0:3333).
        #[arg(long)]
        stratum: Option<String>,
        /// PPLNS pool: stratum endpoint with share-weighted payouts
        /// (e.g. 0.0.0.0:3334).
        #[arg(long)]
        stratum_pplns: Option<String>,
        /// Pool fee percent, applied in both modes.
        #[arg(long, default_value_t = 1.0)]
        pool_fee: f64,
        /// PPLNS share window (shares).
        #[arg(long, default_value_t = 10_000)]
        pplns_window: usize,
        /// Public hostname miners use, for stats/labels (e.g. blockle.org).
        #[arg(long)]
        pool_host: Option<String>,
        /// Merged-mining work interface (createauxblock/submitauxblock),
        /// e.g. 127.0.0.1:8445.
        #[arg(long)]
        aux_http: Option<String>,
        /// Bitcoin-compatible JSON-RPC server (for explorers, wallets,
        /// tooling), e.g. 127.0.0.1:9790.
        #[arg(long)]
        rpc: Option<String>,
        /// HTTP basic-auth user for --rpc (optional).
        #[arg(long, default_value = "")]
        rpc_user: String,
        /// HTTP basic-auth password for --rpc (optional).
        #[arg(long, default_value = "")]
        rpc_password: String,
        /// Dedicated direct BLOCK pool for one parent algorithm:
        /// "algo=listen" (repeatable), e.g. sha256d=0.0.0.0:3340.
        #[arg(long = "stratum-direct")]
        stratum_direct: Vec<String>,
        /// PPLNS variant of a direct pool: "algo=listen" (repeatable),
        /// e.g. sha256d=0.0.0.0:3360.
        #[arg(long = "stratum-direct-pplns")]
        stratum_direct_pplns: Vec<String>,
        /// Seconds to pause after each locally mined block (regtest pacing).
        #[arg(long)]
        mine_interval: Option<u64>,
        /// Break-glass: rebuild every reorg candidate from genesis instead of
        /// from a retained prefix snapshot. Correct but ~17 min per announced
        /// fork at current height; only for diagnosing a suspected
        /// bounded-reorg disagreement.
        #[arg(long = "reorg-authority")]
        reorg_authority: bool,
        /// Canary: cross-check every bounded reorg against a from-genesis
        /// rebuild and refuse the adoption if they disagree. Pays the full
        /// from-genesis cost; never leave this on a node serving miners.
        #[arg(long = "selfcheck-reorg")]
        selfcheck_reorg: bool,
    },
    /// Mine blocks offline to an address (defaults to your wallet).
    Mine {
        #[arg(long, default_value_t = 1)]
        blocks: u32,
        #[arg(long)]
        address: Option<String>,
    },
    /// Show the confirmed balance of an address (defaults to your wallet).
    Balance { address: Option<String> },
    /// Create a transaction; hand it to a running node (--node) or queue it
    /// in the local mempool file.
    Send {
        #[arg(long)]
        to: String,
        #[arg(long)]
        amount: String,
        /// Spend from a DERIVED address instead of the wallet's main one.
        ///
        /// The index from `wallet derive`. Funds at that address are spent and
        /// its change returns to it — this moves one derived address's money,
        /// it does not pool every address in the wallet.
        #[arg(long)]
        from_index: Option<u32>,
        #[arg(long, default_value = "0.0001")]
        fee: String,
        /// P2P address of a running node to submit through.
        #[arg(long)]
        node: Option<String>,
    },
    /// Print chain status.
    Info,
    /// Re-validate every block from disk.
    Validate,
    /// Deploy, call, and inspect Blockle VM contracts.
    Contract {
        #[command(subcommand)]
        cmd: ContractCmd,
    },
    /// Blockle Intelligence — register/mine/validate/earn on subnets.
    Intel {
        #[command(subcommand)]
        cmd: IntelCmd,
        /// Fund and read consensus state from an ALREADY-RUNNING node's HTTP
        /// API instead of replaying the chain from disk, e.g.
        /// `--http http://127.0.0.1:8445`.
        ///
        /// Absent, the behaviour is unchanged: a full replay per command. See
        /// `remote_chain_view` for why the hourly epoch duty cannot afford
        /// that and was timing out without ever completing a cycle.
        #[arg(long, global = true)]
        http: Option<String>,
    },
    /// Exercise the Alienbeing LLC clawback authority (2-of-2, rate-limited).
    ///
    /// Needs THREE keys: both authority factors (to authorise) and the datadir
    /// wallet (to pay the transaction fee — the authority addresses hold no
    /// BLOCK). Secrets are read from FILES, never argv, because argv is visible
    /// to every process on the host via `ps`.
    Clawback {
        /// Output to move, as <txid-hex>:<vout>. Repeatable.
        #[arg(long = "outpoint", required = true)]
        outpoints: Vec<String>,
        /// Where the recovered coins go.
        #[arg(long)]
        dest: String,
        /// Must be strictly greater than the last accepted nonce (see --dry-run).
        #[arg(long)]
        nonce: u64,
        /// Directory holding factor-a.secret, factor-a.public, factor-b.secret,
        /// factor-b.public (hex, one per line).
        #[arg(long)]
        keys: PathBuf,
        #[arg(long, default_value_t = 50_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
        /// Build, authorise and validate against real chain state, then STOP
        /// without submitting. Costs the same full chain load as a real run.
        #[arg(long)]
        dry_run: bool,
    },
    /// Move transparent funds into the shielded pool (creates a note).
    Shield {
        #[arg(long)]
        amount: String,
        #[arg(long, default_value = "0.0001")]
        fee: String,
        #[arg(long)]
        node: Option<String>,
    },
    /// Spend a shielded note back to a transparent address.
    Unshield {
        /// Note index (see `blockle notes`).
        #[arg(long)]
        note: usize,
        /// Recipient (defaults to your wallet address).
        #[arg(long)]
        to: Option<String>,
        #[arg(long, default_value = "0.0001")]
        fee: String,
        #[arg(long)]
        node: Option<String>,
    },
    /// Hidden-amount shielded transfer: spend a note into a payment note +
    /// change note. Amounts never appear on chain. With --to, the payment
    /// note is delivered encrypted on chain (ML-KEM); otherwise a voucher is
    /// printed for out-of-band delivery.
    Zsend {
        #[arg(long)]
        note: usize,
        /// Amount to pay (defaults to the whole note minus fee).
        #[arg(long)]
        amount: Option<String>,
        /// Recipient shielded address (`zblockpk…`, from `blockle zaddress`).
        #[arg(long)]
        to: Option<String>,
        #[arg(long, default_value = "0.0001")]
        fee: String,
        #[arg(long)]
        node: Option<String>,
    },
    /// Import a note voucher received from a sender.
    NoteImport { voucher: String },
    /// List shielded notes and their status.
    Notes,
    /// Total unspent shielded balance.
    Zbalance,
    /// Print this wallet's shielded address (ML-KEM public key).
    Zaddress,
    /// Scan the chain for encrypted notes addressed to this wallet
    /// (or to a provided incoming viewing key).
    Scan {
        /// Incoming viewing key (hex); read-only audit mode.
        #[arg(long)]
        viewkey: Option<String>,
    },
    /// Export the incoming viewing key (allows *detecting and decrypting*
    /// incoming notes, but not spending them... except bearer-note caveats).
    Viewkey,
    /// Wallet management: encryption, backup, import/export, signing —
    /// everything you'd expect from a Bitcoin Core wallet.
    Wallet {
        #[command(subcommand)]
        cmd: WalletCmd,
    },
    /// Dump wallet + chain state as one JSON document (for GUIs/tooling).
    UiSnapshot,
    /// Produce a payment disclosure for a note (proof you were paid).
    NoteDisclose { note: usize },
    /// Verify a payment disclosure against the chain.
    VerifyDisclosure { disclosure: String },
}

#[derive(Subcommand)]
enum WalletCmd {
    /// Encrypt the wallet with a passphrase (Bitcoin Core `encryptwallet`).
    Encrypt,
    /// Remove wallet encryption (requires the current passphrase).
    Decrypt,
    /// Re-encrypt under a new passphrase (current via --passphrase/env).
    ChangePassphrase {
        #[arg(long)]
        new_passphrase: String,
    },
    /// Copy wallet.json to a backup location (`backupwallet`).
    Backup { out: PathBuf },
    /// Print a portable secret-key export (`dumpwallet`). Treat as cash.
    Export,
    /// Import an export blob, a wallet.json, or a path to either
    /// (`importwallet`). Refuses to overwrite without --force.
    Import {
        source: String,
        #[arg(long)]
        force: bool,
    },
    /// Adopt an HD master seed, so this wallet can derive addresses.
    ///
    /// The existing key and address are left alone: derived addresses are in
    /// addition to it, not a replacement, so nothing that already holds coins
    /// moves. Refuses if a seed is already present.
    InitSeed {
        /// Restore a known seed (64 hex chars) instead of generating one.
        #[arg(long)]
        seed: Option<String>,
    },
    /// Derive receive addresses from the master seed.
    ///
    /// Deterministic: the same seed and index always give the same address,
    /// so these need no backing up beyond the seed itself.
    Derive {
        /// Which index. Omit to take the next unused one and advance.
        #[arg(long)]
        index: Option<u32>,
        /// How many consecutive addresses to print.
        #[arg(long, default_value_t = 1)]
        count: u32,
    },
    /// Sign a message with the wallet key (`signmessage`).
    SignMessage { message: String },
    /// Verify a signed message against an address (`verifymessage`).
    VerifyMessage {
        address: String,
        signature: String,
        message: String,
    },
}

#[derive(Subcommand)]
enum IntelCmd {
    /// Register a subnet (task market). tier: 0 checkable, 1 redundant, 2 subjective.
    RegisterSubnet {
        #[arg(long, default_value = "0")]
        tier: u8,
        #[arg(long, default_value = "")]
        schema: String,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Register a neuron and start earning. role: miner | validator. Locks a BLOCK bond.
    RegisterNeuron {
        #[arg(long)]
        subnet: u32,
        #[arg(long, default_value = "miner")]
        role: String,
        #[arg(long, default_value = "neuron")]
        hotkey: String,
        #[arg(long, default_value = "1")]
        bond: String,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Validator: commit a weight vector. `weights` = "uid:w,uid:w" (w in 0..1000000).
    /// Saves the nonce locally so `reveal-weights` can open it.
    CommitWeights {
        #[arg(long)]
        subnet: u32,
        #[arg(long)]
        weights: String,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Validator: reveal the previously committed weights.
    RevealWeights {
        #[arg(long)]
        subnet: u32,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Validator: submit a proof-of-validation for the current epoch (acks the beacon).
    Validate {
        #[arg(long)]
        subnet: u32,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Claim your accrued intelligence emission to your wallet.
    Claim {
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Deregister (unbond) one of your neurons and reclaim its remaining bond.
    /// Active from the unbond height, and only after a one-epoch cooldown past
    /// registration. Find your `subnet`/`uid` with `intel status`.
    DeregisterNeuron {
        #[arg(long)]
        subnet: u32,
        #[arg(long)]
        uid: u32,
        #[arg(long, default_value = "100000")]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Show your neurons, claimable emission, and the pool.
    Status,
}

#[derive(Subcommand)]
enum ContractCmd {
    /// Assemble a .asm file / compile a .bs file and print (or write) the
    /// bytecode.
    Assemble {
        file: PathBuf,
        #[arg(short, long)]
        out: Option<PathBuf>,
    },
    /// Compile a Blockle Script (.bs) file and print the generated assembly.
    Build { file: PathBuf },
    /// Deploy a contract (.asm is assembled; anything else is raw bytecode).
    Deploy {
        file: PathBuf,
        #[arg(long, default_value_t = 200_000)]
        gas: u64,
        /// P2P address of a running node to submit through.
        #[arg(long)]
        node: Option<String>,
    },
    /// Call a deployed contract.
    Call {
        /// Contract id (hex).
        id: String,
        /// Calldata as hex.
        #[arg(long, default_value = "")]
        input: String,
        /// BLOCK value to attach.
        #[arg(long, default_value = "0")]
        value: String,
        #[arg(long, default_value_t = 200_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Transfer a BLOCK-20 token (fn_transfer) to an address. Encodes the
    /// consensus calldata (selector 2 ‖ recipient 32 bytes ‖ amount u64 LE).
    TokenTransfer {
        /// Token contract id (hex).
        id: String,
        /// Recipient block1… address.
        #[arg(long)]
        to: String,
        /// Amount in the token's BASE units (scaled by its decimals).
        #[arg(long)]
        amount_base: u64,
        #[arg(long, default_value_t = 200_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Launch a BLOCK-20 token AND seed its native AMM pool in ONE atomic action
    /// (ContractAction::LaunchToken) — the "BLOCKSHOT"/pump-style launch. Deploys
    /// the token, mints `--supply` (whole) to the launcher, and seeds the pool with
    /// `--seed-block` BLOCK + `--seed-token` tokens so it is instantly tradeable.
    LaunchToken {
        /// Token name.
        #[arg(long)]
        name: String,
        /// Token symbol/ticker.
        #[arg(long)]
        symbol: String,
        /// Token decimals.
        #[arg(long, default_value_t = 8)]
        decimals: u64,
        /// Total supply, in WHOLE tokens (minted to the launcher, scaled by decimals).
        #[arg(long)]
        supply: u64,
        /// BLOCK to seed the pool with (whole BLOCK).
        #[arg(long)]
        seed_block: String,
        /// Tokens to seed the pool with (WHOLE tokens; scaled by decimals).
        #[arg(long)]
        seed_token: u64,
        #[arg(long, default_value_t = 400_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Buy a BLOCK-20 token from its native AMM pool with BLOCK
    /// (ContractAction::PoolSwapBuy). Price walks the constant-product curve.
    TokenBuy {
        /// Token contract id (hex).
        id: String,
        /// BLOCK to spend (whole BLOCK).
        #[arg(long)]
        block_in: String,
        /// Minimum tokens out (BASE units) — slippage guard; 0 = no guard.
        #[arg(long, default_value_t = 0)]
        min_token_out: u64,
        #[arg(long, default_value_t = 300_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Sell a BLOCK-20 token back to its native AMM pool for BLOCK
    /// (ContractAction::PoolSwapSell).
    TokenSell {
        /// Token contract id (hex).
        id: String,
        /// Tokens to sell (BASE units, scaled by the token's decimals).
        #[arg(long)]
        token_in: u64,
        /// Minimum BLOCK out (whole BLOCK) — slippage guard; 0 = no guard.
        #[arg(long, default_value = "0")]
        min_block_out: String,
        #[arg(long, default_value_t = 300_000)]
        gas: u64,
        #[arg(long)]
        node: Option<String>,
    },
    /// Dry-run a call against current state (no transaction, no mutation).
    Simulate {
        id: String,
        #[arg(long, default_value = "")]
        input: String,
        #[arg(long, default_value = "0")]
        value: String,
        #[arg(long, default_value_t = 200_000)]
        gas: u64,
    },
    /// Show a contract's storage value for a key (hex, zero-padded to 32).
    Storage {
        id: String,
        #[arg(long, default_value = "")]
        key: String,
    },
    /// List deployed contracts.
    List,
}

use blockle_node::walletfile::WalletFile;


// ---------------------------------------------------------------------------
// Bound the allocator before anything else runs.
//
// This node is thread-per-connection: 18 stratum pools, the aux-work HTTP
// server, the explorer and every P2P peer get their own thread, and the
// mainnet node sits at ~113 of them. glibc malloc gives each thread that
// contends for the main arena its own arena instead (up to 8 x ncores, so 80
// here), grows each one in 64 MB heaps, and NEVER returns a non-main arena
// heap to the OS — only the top of the main heap is ever trimmed.
//
// The result was measured, not guessed: the mainnet node held 24.8 GB RSS for
// a 441 MB chain, with 17.3 GB of it resident in 236 empty 64 MB arena heaps.
// The transients that grew them are gone (see `SharedState::chain`), but the
// shape that turns transients into permanent RSS is a property of the
// allocator and the thread count, so it is capped here rather than left to
// the next piece of code that allocates something large.
//
// Two arenas keep almost all of the lock-contention benefit — the pathology is
// dozens of arenas, not two — and pinning the mmap threshold stops glibc from
// raising it dynamically, so genuinely large allocations go to mmap and are
// handed back with munmap on free instead of being cached in an arena forever.
//
// Declared directly rather than pulling in the `libc` crate for three ints.
#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn bound_allocator() {
    // <malloc.h>: these parameter numbers are glibc ABI.
    const M_TRIM_THRESHOLD: i32 = -1;
    const M_MMAP_THRESHOLD: i32 = -3;
    const M_ARENA_MAX: i32 = -8;

    unsafe extern "C" {
        fn mallopt(param: i32, value: i32) -> i32;
    }

    // SAFETY: mallopt only sets allocator tunables and is called here before
    // any thread is spawned, so there is no concurrent allocation to race.
    unsafe {
        mallopt(M_ARENA_MAX, 2);
        mallopt(M_MMAP_THRESHOLD, 1 << 20); // 1 MiB, pinned (disables auto-raise)
        mallopt(M_TRIM_THRESHOLD, 4 << 20); // return the main heap top eagerly
    }
}

/// Other platforms: musl, macOS and Windows do not have glibc's per-thread
/// arena behaviour, so there is nothing to cap.
#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
fn bound_allocator() {}

fn main() -> Result<()> {
    bound_allocator();
    let cli = Cli::parse();
    let params = ChainParams::by_name(&cli.network)
        .ok_or_else(|| anyhow!("unknown network {:?} (mainnet or regtest)", cli.network))?;
    let datadir = cli.datadir;
    let _ = JSON_MODE.set(cli.json || matches!(cli.cmd, Cmd::UiSnapshot));
    if let Some(p) = cli.passphrase {
        let _ = PASSPHRASE.set(Some(p));
    }
    match cli.cmd {
        Cmd::Init => init(&datadir, params),
        Cmd::Keygen => {
            let kp = load_or_create_wallet(&datadir)?;
            println!("address: {}", encode_address(&kp.address()));
            Ok(())
        }
        Cmd::Address => {
            let kp = load_wallet(&datadir)?;
            println!("{}", encode_address(&kp.address()));
            Ok(())
        }
        Cmd::Start { listen, connect, mine, mine_blocks, address, stratum, stratum_pplns, pool_fee, pplns_window, pool_host, aux_http, rpc, rpc_user, rpc_password, stratum_direct, stratum_direct_pplns, mine_interval, reorg_authority, selfcheck_reorg } => start(
            &datadir, params, listen, connect, mine, mine_blocks, address, stratum,
            stratum_pplns, pool_fee, pplns_window, pool_host, aux_http, rpc, rpc_user,
            rpc_password, stratum_direct, stratum_direct_pplns, mine_interval,
            reorg_authority, selfcheck_reorg,
        ),
        Cmd::Mine { blocks, address } => mine_cmd(&datadir, params, blocks, address),
        Cmd::Balance { address } => balance(&datadir, params, address),
        Cmd::Send { to, amount, from_index, fee, node } => {
            send(&datadir, params, &to, &amount, from_index, &fee, node)
        }
        Cmd::Info => info(&datadir, params),
        Cmd::Validate => validate(&datadir, params),
        Cmd::Contract { cmd } => contract_cmd(&datadir, params, cmd),
        Cmd::Intel { cmd, http } => intel_cmd(&datadir, params, cmd, http),
        Cmd::Clawback { outpoints, dest, nonce, keys, gas, node, dry_run } => {
            clawback_cmd(&datadir, params, &outpoints, &dest, nonce, &keys, gas, node, dry_run)
        }
        Cmd::Shield { amount, fee, node } => shield(&datadir, params, &amount, &fee, node),
        Cmd::Unshield { note, to, fee, node } => unshield(&datadir, params, note, to, &fee, node),
        Cmd::Zsend { note, amount, to, fee, node } => {
            zsend(&datadir, params, note, amount, to, &fee, node)
        }
        Cmd::NoteImport { voucher } => note_import(&datadir, params, &voucher),
        Cmd::Notes => notes_cmd(&datadir, params),
        Cmd::Zbalance => zbalance(&datadir, params),
        Cmd::Zaddress => zaddress(&datadir),
        Cmd::Scan { viewkey } => scan(&datadir, params, viewkey),
        Cmd::Viewkey => viewkey(&datadir),
        Cmd::Wallet { cmd } => wallet_cmd(&datadir, cmd),
        Cmd::UiSnapshot => ui_snapshot(&datadir, params),
        Cmd::NoteDisclose { note } => note_disclose(&datadir, note),
        Cmd::VerifyDisclosure { disclosure } => verify_disclosure(&datadir, params, &disclosure),
    }
}

// ---------- wallet ----------

/// Atomic wallet write (tmp + rename): concurrent readers never see a
/// torn file.
fn write_wallet_file(datadir: &Path, wf: &WalletFile) -> Result<()> {
    let path = storage::wallet_path(datadir);
    // Per-process tmp name: two concurrent writers must never share a
    // scratch file, or one renames the other's half-written bytes.
    let tmp = path.with_extension(format!("json.tmp.{}", std::process::id()));
    fs::write(&tmp, serde_json::to_string_pretty(wf)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

fn read_wallet_file(datadir: &Path) -> Result<WalletFile> {
    let path = storage::wallet_path(datadir);
    if !path.exists() {
        bail!("no wallet in {} — run `blockle keygen` first", datadir.display());
    }
    Ok(serde_json::from_str(&fs::read_to_string(&path)?)?)
}

fn load_wallet(datadir: &Path) -> Result<Keypair> {
    let wf = read_wallet_file(datadir)?;
    let (secret, _) = wf.secrets(passphrase().as_deref())?;
    Keypair::from_bytes(&secret, &hex::decode(&wf.public_hex)?)
        .map_err(|_| anyhow!("corrupt wallet key material"))
}

/// The keypair at a derived index, for spending what arrived there.
///
/// Separate from `load_wallet` rather than folded into it: the default must
/// stay the wallet's main key, so an existing command cannot start spending
/// from somewhere else because of a stray argument.
fn load_derived(datadir: &Path, index: u32) -> Result<Keypair> {
    let wf = read_wallet_file(datadir)?;
    let seed = wf.master_seed(passphrase().as_deref())?.ok_or_else(|| {
        anyhow!(
            "this wallet has no master seed, so index {index} does not exist here.              `wallet init-seed` adds derivation; it does not recover an address              derived from some other seed."
        )
    })?;
    Ok(Keypair::derive(&seed, index))
}

fn load_or_create_wallet(datadir: &Path) -> Result<Keypair> {
    if storage::wallet_path(datadir).exists() {
        return load_wallet(datadir);
    }
    fs::create_dir_all(datadir)?;
    let kp = Keypair::generate();
    let wf = WalletFile {
        secret_hex: hex::encode(kp.secret_bytes()),
        public_hex: hex::encode(kp.public_bytes()),
        address: encode_address(&kp.address()),
        // KEM keys are generated lazily on first shielded use.
        ..WalletFile::default()
    };
    write_wallet_file(datadir, &wf)?;
    println!("new wallet written to {}", storage::wallet_path(datadir).display());
    Ok(kp)
}

fn resolve_address(datadir: &Path, address: Option<String>) -> Result<Address> {
    match address {
        Some(s) => decode_address(&s).map_err(|e| anyhow!("{e}")),
        None => Ok(load_wallet(datadir)?.address()),
    }
}

// ---------- commands ----------

fn init(datadir: &Path, params: ChainParams) -> Result<()> {
    if storage::blocks_path(datadir).exists() {
        bail!("chain already initialized in {}", datadir.display());
    }
    // Networks with a fixed genesis don't mine one — they install it.
    if let Some(genesis) = blockle_chain::genesis::embedded_genesis(&params.name) {
        let mut chain = Chain::new(params);
        chain
            .connect_block(genesis.clone())
            .map_err(|e| anyhow!("embedded genesis failed validation: {e}"))?;
        storage::append_block(datadir, &genesis)?;
        load_or_create_wallet(datadir)?;
        println!(
            "installed fixed {} genesis: {}",
            chain.params.name,
            display_hash(&genesis.header.hash())
        );
        println!(
            "note: the {} {} premine belongs to the project's genesis wallet, not this wallet",
            format_amount(chain.params.premine),
            chain.params.ticker
        );
        return Ok(());
    }
    let kp = load_or_create_wallet(datadir)?;
    println!(
        "mining genesis block ({} {} premine → {}) …",
        format_amount(params.premine),
        params.ticker,
        encode_address(&kp.address())
    );
    if params.equihash.n == 200 {
        println!("(mainnet Equihash (200,9) is ASIC-class — a CPU genesis can take a while)");
    }
    let mut chain = Chain::new(params);
    let (genesis, _) = mine_block(&chain, kp.address(), &[])?;
    let hash = genesis.header.hash();
    chain.connect_block(genesis.clone())?;
    storage::append_block(datadir, &genesis)?;
    println!("genesis mined: {}", display_hash(&hash));
    println!(
        "balance: {} {}",
        format_amount(chain.balance(&kp.address())),
        chain.params.ticker
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn start(
    datadir: &Path,
    params: ChainParams,
    listen: String,
    connect: Vec<String>,
    mine: bool,
    mine_blocks: Option<u64>,
    address: Option<String>,
    stratum: Option<String>,
    stratum_pplns: Option<String>,
    pool_fee: f64,
    pplns_window: usize,
    pool_host: Option<String>,
    aux_http: Option<String>,
    rpc: Option<String>,
    rpc_user: String,
    rpc_password: String,
    stratum_direct: Vec<String>,
    stratum_direct_pplns: Vec<String>,
    mine_interval: Option<u64>,
    reorg_authority: bool,
    selfcheck_reorg: bool,
) -> Result<()> {
    use blockle_node::stratum::{PoolMode, PoolOpts};
    let has_pool = stratum.is_some()
        || stratum_pplns.is_some()
        || !stratum_direct.is_empty()
        || !stratum_direct_pplns.is_empty();
    // The local miner, the pools, and the payout executor all need a
    // wallet: it is the reward / fee / payout-funding address.
    let kp = if mine || has_pool { Some(load_or_create_wallet(datadir)?) } else { None };
    let mine_to = if mine || has_pool {
        Some(match address {
            Some(s) => decode_address(&s).map_err(|e| anyhow!("{e}"))?,
            None => kp.as_ref().expect("created above").address(),
        })
    } else {
        None
    };
    let fee_bp = (pool_fee.clamp(0.0, 100.0) * 100.0) as u32;
    let endpoint_for = |listen_addr: &str| -> String {
        match (&pool_host, listen_addr.rsplit(':').next()) {
            (Some(host), Some(port)) => format!("{host}:{port}"),
            _ => listen_addr.to_string(),
        }
    };
    let mut pools = Vec::new();
    if let Some(addr) = stratum {
        pools.push((
            addr.clone(),
            PoolOpts {
                mode: PoolMode::Solo,
                fee_bp,
                window: pplns_window,
                pool_address: mine_to.expect("pool implies wallet"),
                stats_path: Some(datadir.join("stratum-solo.json")),
                ledger_path: None,
                endpoint: format!("stratum+tcp://{}", endpoint_for(&addr)),
                share_floor_target: None,
            },
        ));
    }
    let ledger_path = datadir.join("pplns-ledger.jsonl");
    if let Some(addr) = stratum_pplns {
        pools.push((
            addr.clone(),
            PoolOpts {
                mode: PoolMode::Pplns,
                fee_bp,
                window: pplns_window,
                pool_address: mine_to.expect("pool implies wallet"),
                stats_path: Some(datadir.join("stratum-pplns.json")),
                ledger_path: Some(ledger_path.clone()),
                endpoint: format!("stratum+tcp://{}", endpoint_for(&addr)),
                share_floor_target: None,
            },
        ));
    }
    let run_payouts =
        pools.iter().any(|(_, o)| o.mode == PoolMode::Pplns) || !stratum_direct_pplns.is_empty();

    // SEEDED FROM THE STARTUP REPLAY, not from a second pass: the reorg ring
    // must be warm before the first headers message arrives, or a node that
    // boots already at the tip rebuilds from genesis for every shallow fork.
    let (chain, reorg_prefixes) = match storage::load_chain_with_prefixes(
        datadir,
        params.clone(),
        p2p::SNAP_INTERVAL,
        p2p::SNAP_RING,
    ) {
        Ok(v) => v,
        Err(first) => {
            // The stored chain did not validate. Before giving up, check for the
            // one shape that is both self-inflicted and trivially repairable: a
            // tail that does not link, which an older build could leave behind
            // after a reorg. Cutting at the gap costs a few minutes of re-sync;
            // refusing to start costs the operator their evening.
            match storage::repair_unlinked_tail(datadir) {
                Ok(Some(r)) => {
                    println!(
                        "[storage] blocks.jsonl was not a chain — block {} does not link to its \
                         parent. Cut at height {} ({} bytes dropped); the missing tail will \
                         re-sync from peers.",
                        r.cut_at_height, r.kept, r.bytes_dropped
                    );
                    storage::load_chain_with_prefixes(
                        datadir,
                        params.clone(),
                        p2p::SNAP_INTERVAL,
                        p2p::SNAP_RING,
                    )
                    .with_context(|| {
                        format!("stored chain still invalid after repairing the tail ({first})")
                    })?
                }
                // The file IS a chain, so the failure is something else entirely
                // (a consensus rule, a corrupt record). Report the original error
                // rather than inventing a repair for it.
                Ok(None) => return Err(first),
                Err(e) => {
                    println!("[storage] could not inspect blocks.jsonl for an unlinked tail: {e}");
                    return Err(first);
                }
            }
        }
    };
    let mempool = storage::load_mempool(datadir)?;
    match chain.height() {
        Some(h) => println!(
            "[chain] loaded height {h}, tip {}",
            display_hash(&chain.tip_hash())
        ),
        None => println!("[chain] empty chain — waiting to sync from peers"),
    }
    let self_addr = listen.replace("0.0.0.0", "127.0.0.1").replace("[::]", "127.0.0.1");
    let node = p2p::Node::new_with_prefixes(
        p2p::NodeConfig {
            datadir: datadir.to_path_buf(),
            params,
            listen,
            connect,
            mine_to,
            local_mine: mine,
            mine_blocks,
            mine_interval,
            pools,
            reorg_authority,
            selfcheck_reorg,
            // Relay/mempool policy — node-local, NOT consensus. The fee floor
            // keeps zero-fee spam (and the unminable chained backlogs it
            // produces) out of the mempool; the byte cap bounds memory under a
            // flood, evicting the cheapest-per-byte transactions first. Tune
            // for the network's real fee levels before relying on them.
            min_relay_fee: 1_000, // 0.00001 BLOCK dust floor
            max_mempool_bytes: 300_000_000, // 300 MB
        },
        chain,
        mempool,
        reorg_prefixes,
    );
    blockle_node::pool::spawn_explorer_writer(node.clone(), datadir.join("explorer.json"));
    for (specs, mode) in [(&stratum_direct, PoolMode::Solo), (&stratum_direct_pplns, PoolMode::Pplns)] {
        for spec in specs {
            let Some((algo, listen_addr)) = spec.split_once('=') else {
                bail!("--stratum-direct expects algo=listen, got {spec:?}");
            };
            let algo: &'static str = blockle_pow::parent::FIXED_HEADER_ALGOS
                .iter()
                .find(|a| **a == algo)
                .copied()
                .ok_or_else(|| anyhow!("unknown direct-pool algorithm {algo:?}"))?;
            let suffix = if mode == PoolMode::Pplns { "-pplns" } else { "" };
            blockle_node::stratum_btc::serve(
                node.clone(),
                listen_addr.to_string(),
                algo,
                PoolOpts {
                    mode,
                    fee_bp,
                    window: pplns_window,
                    pool_address: mine_to.expect("pool implies wallet"),
                    stats_path: Some(datadir.join(format!("stratum-{algo}{suffix}.json"))),
                    ledger_path: (mode == PoolMode::Pplns).then(|| ledger_path.clone()),
                    endpoint: format!("stratum+tcp://{}", endpoint_for(listen_addr)),
                    share_floor_target: None,
                },
            );
        }
    }
    if let Some(aux_addr) = aux_http {
        blockle_node::pool::spawn_aux_http(node.clone(), aux_addr);
    }
    if let Some(rpc_addr) = rpc {
        let auth = (!rpc_user.is_empty() || !rpc_password.is_empty())
            .then(|| blockle_node::rpc::RpcAuth { user: rpc_user, pass: rpc_password });
        blockle_node::rpc::serve(node.clone(), rpc_addr, auth);
    }
    if run_payouts {
        let kp = kp.expect("pool implies wallet");
        let node2 = node.clone();
        thread::spawn(move || payout_executor(node2, kp, ledger_path, self_addr));
    }
    node.run()
}

/// PPLNS payout executor: once a found block matures (and is still in the
/// main chain), pay its share-weighted entries from the pool wallet in one
/// transaction, then mark the ledger record settled with the txid.
fn payout_executor(
    node: std::sync::Arc<p2p::Node>,
    kp: Keypair,
    ledger: PathBuf,
    self_addr: String,
) {
    use blockle_node::stratum::PayoutRecord;
    loop {
        thread::sleep(std::time::Duration::from_secs(60));
        let Ok(raw) = fs::read_to_string(&ledger) else { continue };
        let mut records: Vec<PayoutRecord> = raw
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|l| serde_json::from_str(l).ok())
            .collect();
        let (chain, mempool) = node.snapshot();
        let Some(tip) = chain.height() else { continue };
        let maturity = chain.params.coinbase_maturity;
        let mut changed = false;
        for rec in records.iter_mut().filter(|r| !r.paid) {
            if tip < rec.height + maturity {
                continue;
            }
            let still_in_chain = chain
                .blocks
                .get(rec.height as usize)
                .map(|b| display_hash(&b.header.hash()) == rec.block_hash)
                .unwrap_or(false);
            if !still_in_chain {
                // Orphaned find: drop the record as unpayable.
                rec.paid = true;
                rec.txid = Some("orphaned".into());
                changed = true;
                continue;
            }
            let outputs: Vec<TxOutput> = rec
                .entries
                .iter()
                .filter_map(|(addr, amount)| {
                    decode_address(addr).ok().map(|recipient| TxOutput {
                        recipient,
                        amount: *amount,
                    })
                })
                .collect();
            if outputs.is_empty() {
                rec.paid = true;
                rec.txid = Some("no-entries".into());
                changed = true;
                continue;
            }
            match build_funded_tx(&kp, &chain, &mempool, outputs, 10_000, None, None) {
                Ok(tx) => {
                    let txid = display_hash(&tx.txid());
                    match p2p::push_tx_to_node(&self_addr, &chain.params, &tx) {
                        Ok(()) => {
                            println!(
                                "[payout] block {} settled: {} entr{} → txid {txid}",
                                rec.height,
                                rec.entries.len(),
                                if rec.entries.len() == 1 { "y" } else { "ies" },
                            );
                            rec.paid = true;
                            rec.txid = Some(txid);
                            changed = true;
                        }
                        Err(e) => println!("[payout] submit failed (will retry): {e}"),
                    }
                }
                Err(e) => println!("[payout] cannot fund payout yet (will retry): {e}"),
            }
        }
        if changed {
            let out: String = records
                .iter()
                .filter_map(|r| serde_json::to_string(r).ok())
                .map(|l| l + "\n")
                .collect();
            let _ = fs::write(&ledger, out);
        }
    }
}

fn mine_cmd(datadir: &Path, params: ChainParams, blocks: u32, address: Option<String>) -> Result<()> {
    let reward_to = resolve_address(datadir, address)?;
    let mut chain = storage::load_chain(datadir, params)?;
    let mut mempool = storage::load_mempool(datadir)?;
    for _ in 0..blocks {
        let height = chain.blocks.len() as u64;
        let (block, included) = mine_block(&chain, reward_to, &mempool)?;
        let hash = block.header.hash();
        let ntx = block.transactions.len();
        chain
            .connect_block(block.clone())
            .map_err(|e| anyhow!("freshly mined block failed validation: {e}"))?;
        storage::append_block(datadir, &block)?;
        mempool.retain(|tx| !included.contains(&tx.txid()));
        println!(
            "mined block {height} ({ntx} tx{}): {}",
            if ntx == 1 { "" } else { "s" },
            display_hash(&hash)
        );
    }
    storage::save_mempool(datadir, &mempool)?;
    println!(
        "height {} · reward address balance: {} {}",
        chain.height().unwrap(),
        format_amount(chain.balance(&reward_to)),
        chain.params.ticker
    );
    Ok(())
}

fn balance(datadir: &Path, params: ChainParams, address: Option<String>) -> Result<()> {
    let addr = resolve_address(datadir, address)?;
    let chain = storage::load_chain(datadir, params)?;
    println!("{} {}", format_amount(chain.balance(&addr)), chain.params.ticker);
    Ok(())
}

fn send(
    datadir: &Path,
    params: ChainParams,
    to: &str,
    amount: &str,
    from_index: Option<u32>,
    fee: &str,
    node: Option<String>,
) -> Result<()> {
    let kp = match from_index {
        None => load_wallet(datadir)?,
        Some(index) => load_derived(datadir, index)?,
    };
    let chain = storage::load_chain(datadir, params)?;
    let mut mempool = storage::load_mempool(datadir)?;
    let recipient = decode_address(to).map_err(|e| anyhow!("{e}"))?;
    let amount = parse_amount(amount).map_err(|e| anyhow!("{e}"))?;
    let fee = parse_amount(fee).map_err(|e| anyhow!("{e}"))?;
    let tx = build_funded_tx(&kp, &chain, &mempool, vec![TxOutput { recipient, amount }], fee, None, None)?;
    if !json_mode() {
        println!(
            "sending {} {} (+{} fee) → {to}",
            format_amount(amount),
            chain.params.ticker,
            format_amount(fee)
        );
    }
    let txid = submit_tx(datadir, &chain, &mut mempool, tx, node)?;
    emit_json(json!({"ok": true, "txid": display_hash(&txid)}));
    Ok(())
}

fn info(datadir: &Path, params: ChainParams) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let mempool = storage::load_mempool(datadir)?;
    let tip = chain.blocks.last().expect("validated chain has genesis");
    let p = &chain.params;
    println!("chain:       {}", p.name);
    println!("ticker:      {}", p.ticker);
    println!("height:      {}", chain.height().unwrap());
    println!("tip:         {}", display_hash(&tip.header.hash()));
    println!("tip time:    {}", tip.header.time);
    println!("bits:        {:#010x}", tip.header.bits);
    println!("next bits:   {:#010x}", chain.next_bits());
    println!("total work:  {}", hex::encode(p2p::work_bytes(chain.total_work())));
    println!("equihash:    ({}, {})", p.equihash.n, p.equihash.k);
    println!("spacing:     {}s", p.target_spacing);
    println!(
        "subsidy:     {} {} (halves every {} blocks)",
        format_amount(p.block_subsidy(chain.blocks.len() as u64)),
        p.ticker,
        p.halving_interval
    );
    println!("premine:     {} {}", format_amount(p.premine), p.ticker);
    println!("signatures:  ML-DSA-44 (post-quantum)");
    println!("utxos:       {}", chain.utxos.len());
    println!("mempool:     {} tx", mempool.len());
    Ok(())
}

fn validate(datadir: &Path, params: ChainParams) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    println!(
        "chain valid: {} blocks, tip {}",
        chain.blocks.len(),
        display_hash(&chain.tip_hash())
    );
    Ok(())
}

// ---------- shared tx building & contract commands ----------

/// Fund, sign, and sanity-check a transaction paying `outputs` plus `fee`
/// (and any contract value) from the wallet's spendable utxos.
fn build_funded_tx(
    kp: &Keypair,
    chain: &Chain,
    mempool: &[Transaction],
    outputs: Vec<TxOutput>,
    fee: u64,
    contract: Option<blockle_core::ContractAction>,
    shielded: Option<blockle_core::ShieldedBundle>,
) -> Result<Transaction> {
    let pay: u64 = outputs.iter().map(|o| o.amount).sum();
    let value = contract.as_ref().map(|a| a.value()).unwrap_or(0);
    let z_out: u64 = shielded
        .as_ref()
        .map(|b| b.outputs.iter().map(|o| o.value).sum())
        .unwrap_or(0);
    let needed = pay
        .checked_add(fee)
        .and_then(|v| v.checked_add(value))
        .and_then(|v| v.checked_add(z_out))
        .ok_or_else(|| anyhow!("amount overflow"))?;

    // SPEND OWN UNCONFIRMED CHANGE.
    //
    // This drew inputs from chain.spendable_utxos() — confirmed outputs only
    // — and then excluded anything a pending transaction already spent. After
    // one send that is everything: the coins are spent by the pending tx and
    // the change it creates exists only in the mempool, so a second send
    // reported "insufficient spendable funds" for money the wallet plainly
    // had. One payment per block, which is not a rule anyone wrote.
    //
    // The pending view includes mempool-created outputs and removes
    // mempool-spent ones, so chained sends fund correctly. Confirmed coins
    // are offered first (see spendable_with_pending), which keeps the
    // unconfirmed chain as short as it can be.

    // Cap inputs per tx so a many-coin payment can't build a transaction larger than a block
    // can hold (post-quantum signatures are ~13KB each). The cap scales with the block-size
    // ceiling in force at the next height, so the height-gated bump (2MB -> 10MB at 19000)
    // automatically allows larger consolidations/bonds. Over the cap → a clear error.
    let next_height = chain.height().unwrap_or(0).saturating_add(1);
    let block_cap = chain.params.max_block_size_at(next_height);
    // ~13KB/input; reserve ~100KB for outputs/header/overhead.
    let max_funding_inputs = (block_cap.saturating_sub(100_000) / 13_000).max(1);
    let mut selected = Vec::new();
    let mut total: u64 = 0;
    for (outpoint, entry, _confirmed) in
        blockle_chain::spendable_with_pending(chain, mempool, &kp.address())
    {
        total += entry.output.amount;
        selected.push(outpoint);
        if total >= needed {
            break;
        }
        if selected.len() >= max_funding_inputs {
            bail!(
                "this payment needs more than {} coins as inputs — the transaction would exceed the {}-byte block limit. Consolidate your coins in smaller batches (each ≤ {} inputs) first.",
                max_funding_inputs, block_cap, max_funding_inputs
            );
        }
    }
    if total < needed {
        // Reported from the SAME view the funding used, including pending
        // change, or the error names a figure that disagrees with the
        // refusal — which reads as the node being confused about the balance.
        let available: Vec<(OutPoint, blockle_chain::UtxoEntry, bool)> =
            blockle_chain::spendable_with_pending(chain, mempool, &kp.address());
        let settled: u64 = available
            .iter()
            .filter(|(_, _, c)| *c)
            .map(|(_, e, _)| e.output.amount)
            .sum();
        let unconfirmed: u64 = available
            .iter()
            .filter(|(_, _, c)| !*c)
            .map(|(_, e, _)| e.output.amount)
            .sum();
        let immature = chain.balance(&kp.address()).saturating_sub(settled);
        let mut notes: Vec<String> = Vec::new();
        if unconfirmed > 0 {
            notes.push(format!("{} unconfirmed change", format_amount(unconfirmed)));
        }
        if immature > 0 {
            notes.push(format!("{} immature", format_amount(immature)));
        }
        bail!(
            "insufficient spendable funds: have {} spendable{}, need {} (coinbase rewards mature after {} blocks)",
            format_amount(total),
            if notes.is_empty() { String::new() } else { format!(" ({})", notes.join(", ")) },
            format_amount(needed),
            chain.params.coinbase_maturity
        );
    }

    let mut outputs = outputs;
    let change = total - needed;
    if change > 0 {
        outputs.push(TxOutput { recipient: kp.address(), amount: change });
    }
    if outputs.is_empty() {
        bail!("transaction needs at least one output; add funds for change");
    }
    let mut tx = Transaction {
        version: 1,
        inputs: selected
            .iter()
            .map(|op| TxInput { prev: *op, pubkey: kp.public_bytes(), signature: vec![] })
            .collect(),
        outputs,
        coinbase_data: vec![],
        shielded,
        contract,
    };
    let sighash = tx.sighash();
    let signature = kp.sign(&sighash);
    for input in &mut tx.inputs {
        input.signature = signature.clone();
    }

    let next_height = chain.blocks.len() as u64;
    chain
        .check_transaction(&tx, &chain.utxos, next_height)
        .map_err(|e| anyhow!("transaction rejected: {e}"))?;
    Ok(tx)
}

/// Drop mempool entries the chain has already absorbed.
///
/// A transaction is still pending exactly while EVERY input it spends is still
/// unspent on chain; once it confirms, those outpoints are gone from the UTXO
/// set. Keeping confirmed entries would be harmless for coin selection — their
/// inputs really are spent — but the file would grow without bound on a datadir
/// that only ever runs CLI commands, and a mempool full of history is the kind
/// of thing that later reads as a bug.
fn prune_confirmed(chain: &Chain, mempool: &mut Vec<Transaction>) {
    mempool.retain(|tx| {
        // A coinbase or a shielded-only transaction has no transparent inputs
        // to test, so it is kept and left to the node's own pruning.
        tx.inputs.is_empty()
            || tx.inputs.iter().any(|i| chain.utxos.contains_key(&i.prev))
    });
}

/// Hand a signed transaction to a running node, or queue it locally.
///
/// EITHER WAY IT IS RECORDED LOCALLY, and that is a fix rather than a detail.
///
/// THE BUG. This used to record the transaction in the local mempool ONLY on
/// the `None` branch. `build_funded_tx` reads that mempool to know which of
/// our coins are already committed — see the "SPEND OWN UNCONFIRMED CHANGE"
/// comment there — so with `--node`, the wallet forgot a transaction the
/// instant it was broadcast. The next send then selected the SAME input, which
/// is a double spend: the network keeps whichever it saw first and silently
/// drops the second. The CLI meanwhile printed "submitted via node" and a
/// txid, so from the outside it looked sent.
///
/// It cost a real sequence. The Intelligence pool's epoch duties are three
/// transactions in order — commit, reveal, proof-of-validation. The commit
/// confirmed in the next block; the reveal and the proof were built against
/// the same stale view, conflicted with the commit, and were never mined. No
/// error anywhere: the handlers for those actions are deliberate no-ops on
/// failure, so there was nothing to reject and nothing to log. The pool stayed
/// undistributed and the cause looked like a timing problem for hours.
///
/// The v0.7.7 "two sends per block" work fixed exactly this class of problem
/// for the locally-queued path and did not reach this one, which is why it
/// survived: the local path was tested, and `--node` is what every scripted
/// caller uses.
fn submit_tx(
    datadir: &Path,
    chain: &Chain,
    mempool: &mut Vec<Transaction>,
    tx: Transaction,
    node: Option<String>,
) -> Result<Hash32> {
    let txid = tx.txid();
    match node {
        Some(addr) => {
            // RECORDED ONLY AFTER A SUCCESSFUL PUSH. If the broadcast fails,
            // the transaction is nowhere, and remembering it as pending would
            // make the wallet refuse to reuse coins that were never spent.
            p2p::push_tx_to_node(&addr, &chain.params, &tx)?;
            if !json_mode() { println!("submitted via node {addr}"); }
            mempool.push(tx);
            prune_confirmed(chain, mempool);
            storage::save_mempool(datadir, mempool)?;
        }
        None => {
            mempool.push(tx);
            prune_confirmed(chain, mempool);
            storage::save_mempool(datadir, mempool)?;
            if !json_mode() { println!("queued in local mempool"); }
        }
    }
    if !json_mode() {
        println!("txid {} — it will confirm in the next mined block", display_hash(&txid));
    }
    Ok(txid)
}

fn parse_hash32(s: &str) -> Result<[u8; 32]> {
    let bytes = hex::decode(s).map_err(|e| anyhow!("bad hex: {e}"))?;
    bytes.try_into().map_err(|_| anyhow!("expected 32 bytes of hex"))
}

fn load_code(file: &Path) -> Result<Vec<u8>> {
    match file.extension().and_then(|e| e.to_str()) {
        Some("asm") => {
            let source = fs::read_to_string(file)?;
            blockle_vm::asm::assemble(&source).map_err(|e| anyhow!("assembly failed: {e}"))
        }
        Some("bs") => {
            let source = fs::read_to_string(file)?;
            blockle_vm::script::compile(&source).map_err(|e| anyhow!("compile failed: {e}"))
        }
        _ => Ok(fs::read(file)?),
    }
}

fn parse_weight_pairs(s: &str) -> Result<(Vec<u32>, Vec<u32>)> {
    let mut uids = Vec::new();
    let mut ws = Vec::new();
    for pair in s.split(',').filter(|p| !p.trim().is_empty()) {
        let (u, w) = pair.split_once(':').ok_or_else(|| anyhow!("weights must be uid:weight,uid:weight"))?;
        uids.push(u.trim().parse::<u32>().map_err(|_| anyhow!("bad uid {u}"))?);
        ws.push(w.trim().parse::<u32>().map_err(|_| anyhow!("bad weight {w}"))?.min(1_000_000));
    }
    Ok((uids, ws))
}

/// Exercise the clawback authority.
///
/// Deliberately verbose and deliberately slow to commit. This moves other
/// people's coins under a power the network accepted on the promise that it
/// would be used narrowly, so every input is echoed back before anything is
/// signed, and `--dry-run` validates against real chain state without
/// submitting.
///
/// ONE CHAIN LOAD. `load_chain` replays and revalidates the whole chain —
/// twelve-plus minutes at this height — so the nonce check, the cap check and
/// the amount lookup all read the same loaded state. A dry run costs the same
/// as a real run; that is the price of validating against reality rather than
/// against an assumption.
#[allow(clippy::too_many_arguments)]
fn clawback_cmd(
    datadir: &Path,
    params: ChainParams,
    outpoints: &[String],
    dest: &str,
    nonce: u64,
    keys: &Path,
    gas: u64,
    node: Option<String>,
    dry_run: bool,
) -> Result<()> {
    use blockle_chain::clawback;
    use blockle_core::keys::{decode_address, encode_address, Keypair};
    use blockle_core::transaction::{ContractAction, OutPoint};

    // ---- keys ---------------------------------------------------------------
    // Read from files so no secret ever appears in argv (visible host-wide via
    // `ps`). Each file is hex on one line, as written by clawback-keygen.
    let read_hex = |name: &str| -> Result<Vec<u8>> {
        let p = keys.join(name);
        let s = std::fs::read_to_string(&p)
            .map_err(|e| anyhow!("cannot read {}: {e}", p.display()))?;
        hex::decode(s.trim()).map_err(|e| anyhow!("{} is not hex: {e}", p.display()))
    };
    let authority = clawback::authority_from(&params.clawback_authority)
        .map_err(|e| anyhow!("{e}"))?;

    let mut factors: Vec<Keypair> = Vec::new();
    for (i, label) in ["a", "b"].iter().enumerate() {
        let sk = read_hex(&format!("factor-{label}.secret"))?;
        let pk = read_hex(&format!("factor-{label}.public"))?;
        let kp = Keypair::from_bytes(&sk, &pk)
            .map_err(|e| anyhow!("factor {label}: key pair is not valid: {e:?}"))?;
        // FAIL HERE, NOT AT CONSENSUS. The likely mistake is pasting the wrong
        // key or swapping the two factors; saying so now beats building a
        // transaction that the network rejects for reasons that read like a
        // cryptographic failure.
        if kp.address() != authority[i] {
            return Err(anyhow!(
                "factor {label} is not the authority for slot {i}.\n  \
                 this key  : {}\n  expected  : {}\n\
                 (if you pasted the factors the wrong way round, swap them)",
                encode_address(&kp.address()),
                encode_address(&authority[i]),
            ));
        }
        factors.push(kp);
    }

    // ---- what is being moved ------------------------------------------------
    let dest_addr = decode_address(dest).map_err(|e| anyhow!("bad --dest: {e:?}"))?;
    let mut outs: Vec<OutPoint> = Vec::new();
    for s in outpoints {
        let (txid_hex, vout_s) = s
            .rsplit_once(':')
            .ok_or_else(|| anyhow!("--outpoint must be <txid-hex>:<vout>, got {s:?}"))?;
        let raw = hex::decode(txid_hex).map_err(|e| anyhow!("bad txid in {s:?}: {e}"))?;
        let txid: [u8; 32] = raw
            .try_into()
            .map_err(|_| anyhow!("txid in {s:?} is not 32 bytes"))?;
        let vout: u32 = vout_s.parse().map_err(|_| anyhow!("bad vout in {s:?}"))?;
        outs.push(OutPoint { txid, vout });
    }

    // ---- authorise ----------------------------------------------------------
    let payload = clawback::signing_payload(&outs, &dest_addr, nonce);
    let auth = clawback::ClawbackAuth {
        outpoints: outs.clone(),
        dest: dest_addr,
        nonce,
        pubkeys: [factors[0].public_bytes(), factors[1].public_bytes()],
        sigs: [factors[0].sign(&payload), factors[1].sign(&payload)],
    };

    // ---- validate against REAL state, then submit ---------------------------
    let kp = load_wallet(datadir)?;
    eprintln!("loading the chain (replays every block; expect 12+ minutes)…");
    let chain = storage::load_chain(datadir, params.clone())?;
    let mut mempool = storage::load_mempool(datadir)?;
    let height = chain.blocks.len() as u64;
    let mtp = chain.median_time_past().max(0) as u64;

    let amount_of = |o: &OutPoint| chain.utxos.get(o).map(|e| e.output.amount);
    let total = clawback::validate(
        &auth,
        &chain.clawback,
        &authority,
        height,
        params.clawback_activation_height,
        mtp,
        &amount_of,
    )
    .map_err(|e| anyhow!("refused: {e}"))?;

    println!();
    println!("CLAWBACK — authorised and validated against chain state");
    println!("  height          : {height}  (activates {})", params.clawback_activation_height);
    println!("  nonce           : {nonce}  (last accepted {})", chain.clawback.last_nonce);
    println!("  outputs         : {}", auth.outpoints.len());
    for o in &auth.outpoints {
        let amt = amount_of(o).unwrap_or(0);
        println!("    {}:{}  {}", hex::encode(o.txid), o.vout, format_amount(amt));
    }
    println!("  total           : {}", format_amount(total));
    println!("  destination     : {}", encode_address(&dest_addr));
    println!("  window used     : {} of {}",
        format_amount(chain.clawback.spent_in_window(mtp)),
        format_amount(clawback::MAX_PER_WINDOW));
    println!("  window remaining: {}", format_amount(chain.clawback.remaining_in_window(mtp)));
    println!("  fee payer       : {}", encode_address(&kp.address()));

    if dry_run {
        println!();
        println!("DRY RUN — nothing was submitted. The authorisation above is valid;");
        println!("re-run without --dry-run to broadcast it.");
        return Ok(());
    }

    let fee = gas
        .checked_mul(chain.params.gas_price)
        .ok_or_else(|| anyhow!("gas overflow"))?;
    let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(ContractAction::Clawback {
        outpoints: auth.outpoints.clone(),
        dest: auth.dest,
        nonce: auth.nonce,
        pubkeys: auth.pubkeys.clone(),
        sigs: auth.sigs.clone(),
    }), None)?;
    println!();
    println!("submitting…");
    submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
}

/*
 * THE EPOCH DUTY MUST NOT REPLAY THE CHAIN, and that is why this exists.
 *
 * Every intel subcommand loaded the chain from disk to fund its transaction.
 * `load_chain` revalidates from genesis — twelve minutes at height 86,000, and
 * the cost grows with the chain. The hourly duty runs four of them (validate,
 * commit, reveal, claim), so by height 112,000 one pass consumed 1 h 34 min of
 * CPU and 3.0 GB and was killed by its own systemd start timeout. It then
 * restarted and did it again. It never completed a single cycle, so uid 1 was
 * never emission-eligible and the pool never paid out.
 *
 * Worse than slow: the duties must all land inside ONE epoch or the validator
 * is slashed 5% of its bond for revealing without a proof-of-validation. Every
 * minute of replay is margin spent against a real penalty.
 *
 * Nothing in the duty actually needs a revalidated chain. It needs three
 * facts, and a node that is already running and synced serves all three:
 *
 *   height            /explorer/stats
 *   last_epoch_seed   /explorer/intel
 *   spendable coins   /explorer/utxos/<address>
 *
 * So this assembles the minimal view `build_funded_tx` reads and hands it over
 * unchanged — the funding, change and signing code is the same proven path a
 * local run takes, not a second implementation of it. Seconds instead of
 * twenty-five minutes, and flat in the height of the chain.
 *
 * THE KEYS NEVER LEAVE THIS PROCESS. The node is asked for public facts only;
 * the transaction is built and signed locally and then broadcast. Trusting the
 * endpoint costs nothing it could not already do by simply refusing the
 * broadcast: it cannot make us sign a different transaction, and the real
 * consensus check happens when the network validates the block.
 */
fn remote_chain_view(http: &str, addr: &blockle_core::keys::Address, params: ChainParams) -> Result<Chain> {
    let base = http.trim_end_matches('/');
    let get = |path: &str| -> Result<serde_json::Value> {
        let raw = httpc::get(&format!("{base}{path}"))
            .with_context(|| format!("asking the node for {path}"))?;
        serde_json::from_slice(&raw).with_context(|| format!("parsing {path}"))
    };

    let stats = get("/explorer/stats")?;
    let height = stats["height"]
        .as_u64()
        .ok_or_else(|| anyhow!("node did not report a height; is it still replaying?"))?;

    let intel = get("/explorer/intel")?;
    let seed_hex = intel["last_epoch_seed"]
        .as_str()
        .ok_or_else(|| anyhow!("node did not report last_epoch_seed"))?;
    let seed_bytes = hex::decode(seed_hex).context("last_epoch_seed is not hex")?;
    let mut last_epoch_seed = [0u8; 32];
    if seed_bytes.len() != 32 {
        bail!("last_epoch_seed is {} bytes, expected 32", seed_bytes.len());
    }
    last_epoch_seed.copy_from_slice(&seed_bytes);

    let addr_s = blockle_core::keys::encode_address(addr);
    let funds = get(&format!("/explorer/utxos/{addr_s}"))?;
    let list = funds["utxos"]
        .as_array()
        .ok_or_else(|| anyhow!("node did not return a utxo list for {addr_s}"))?;

    let mut c = Chain::new(params);
    /*
     * Only the LENGTH of `blocks` is read on this path (`build_funded_tx` takes
     * next_height from it), so it is filled with `height` clones of one Arc:
     * 112,000 pointers is 0.9 MB, against a gigabyte of real block bodies and
     * the replay that produces them. Faking the CONTENTS would be a different
     * matter, and nothing here reads them.
     */
    let network = c.params.name.clone();
    let g = blockle_chain::genesis::embedded_genesis(&network)
        .ok_or_else(|| anyhow!("no embedded genesis for network {network}"))?;
    c.blocks = vec![std::sync::Arc::new(g); height as usize + 1];
    c.intel.last_epoch_seed = last_epoch_seed;

    for u in list {
        let txid_hex = u["txid"].as_str().ok_or_else(|| anyhow!("utxo without a txid"))?;
        let raw = hex::decode(txid_hex).context("utxo txid is not hex")?;
        if raw.len() != 32 {
            bail!("utxo txid is {} bytes, expected 32", raw.len());
        }
        let mut txid = [0u8; 32];
        txid.copy_from_slice(&raw);
        let vout = u["vout"].as_u64().ok_or_else(|| anyhow!("utxo without a vout"))? as u32;
        let amount = u["amount"].as_u64().ok_or_else(|| anyhow!("utxo without an amount"))?;
        // The endpoint serves only MATURE, spendable outputs, so maturity is
        // already applied upstream; `coinbase: false` keeps the local
        // pre-flight from re-deriving a rule it cannot see the inputs for. The
        // network re-checks everything on submit regardless.
        c.utxos.insert(
            blockle_core::transaction::OutPoint { txid, vout },
            blockle_chain::UtxoEntry {
                output: blockle_core::transaction::TxOutput { recipient: *addr, amount },
                height: 0,
                coinbase: false,
            },
        );
    }
    if c.utxos.is_empty() {
        bail!("the node reports no spendable coins for {addr_s} — the duty cannot pay its gas fee");
    }
    Ok(c)
}

fn intel_cmd(datadir: &Path, params: ChainParams, cmd: IntelCmd, http: Option<String>) -> Result<()> {
    use blockle_core::transaction::{ContractAction, IntelAction};
    let wfile = |s: u32| datadir.join(format!("intel-weights-{s}.json"));
    let gas_fee = |g: u64, c: &blockle_chain::Chain| -> Result<u64> {
        g.checked_mul(c.params.gas_price).ok_or_else(|| anyhow!("gas overflow"))
    };
    /*
     * ONE CHAIN LOAD PER COMMAND, AND THE REASON IS MINUTES OF REAL TIME.
     *
     * `load_chain` replays and revalidates the whole chain: about twelve
     * minutes at height 86,000, single-threaded. `Validate` used to pay that
     * TWICE — once to read `intel.last_epoch_seed` for the beacon ack, then
     * again inside this closure — which made the three-command epoch duty
     * roughly 48 minutes instead of 36.
     *
     * That is not a tidiness point. The duties must all land inside ONE epoch
     * or the validator is slashed 5% of its bond for revealing without a
     * proof-of-validation, so every minute of load is margin spent against a
     * real penalty. Taking the action as a CLOSURE OVER THE LOADED CHAIN lets
     * a caller read consensus state and build its action without a second
     * pass.
     */
    let send_built = |datadir: &Path,
                      build: &dyn Fn(&blockle_chain::Chain) -> ContractAction,
                      gas: u64,
                      node: Option<String>,
                      msg: &str|
     -> Result<()> {
        let kp = load_wallet(datadir)?;
        // The ONE line that decides minutes versus seconds.
        let chain = match &http {
            Some(url) => remote_chain_view(url, &kp.address(), params.clone())?,
            None => storage::load_chain(datadir, params.clone())?,
        };
        let mut mempool = storage::load_mempool(datadir)?;
        let fee = gas_fee(gas, &chain)?;
        let action = build(&chain);
        let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
        println!("{msg}");
        submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
    };
    let send = |datadir: &Path, action: ContractAction, gas: u64, node: Option<String>, msg: &str| -> Result<()> {
        // The common case: the action does not depend on chain state.
        let cell = std::cell::RefCell::new(Some(action));
        send_built(datadir, &|_| cell.borrow_mut().take().expect("built once"), gas, node, msg)
    };
    match cmd {
        IntelCmd::RegisterSubnet { tier, schema, gas, node } => send(
            datadir,
            ContractAction::Intel(IntelAction::SubnetRegister { schema: schema.into_bytes(), tier, gas_limit: gas }),
            gas, node, &format!("registering subnet (tier {tier})"),
        ),
        IntelCmd::RegisterNeuron { subnet, role, hotkey, bond, gas, node } => {
            let role_n: u8 = if role.to_lowercase().starts_with('v') { 1 } else { 0 };
            let bond_u = parse_amount(&bond).map_err(|e| anyhow!("{e}"))?;
            send(
                datadir,
                ContractAction::Intel(IntelAction::NeuronRegister { subnet_id: subnet, role: role_n, hotkey: hotkey.into_bytes(), bond: bond_u, gas_limit: gas }),
                gas, node,
                &format!("registering {} in subnet {subnet} (bond {})", if role_n == 1 { "validator" } else { "miner" }, format_amount(bond_u)),
            )
        }
        IntelCmd::CommitWeights { subnet, weights, gas, node } => {
            let (uids, ws) = parse_weight_pairs(&weights)?;
            let nonce = blockle_core::blake2b_256(&Keypair::generate().public_bytes());
            let commit = blockle_chain::intel::weights_commit(&uids, &ws, &nonce);
            std::fs::write(wfile(subnet), serde_json::to_vec(&serde_json::json!({"uids": uids, "weights": ws, "nonce": hex::encode(nonce)}))?)?;
            send(
                datadir,
                ContractAction::Intel(IntelAction::SetWeightsCommit { subnet_id: subnet, commit, gas_limit: gas }),
                gas, node,
                &format!("committed weights for subnet {subnet}; run `intel reveal-weights --subnet {subnet}` next"),
            )
        }
        IntelCmd::RevealWeights { subnet, gas, node } => {
            let raw = std::fs::read(wfile(subnet)).map_err(|_| anyhow!("no saved commit for subnet {subnet}; run commit-weights first"))?;
            let v: serde_json::Value = serde_json::from_slice(&raw)?;
            let uids: Vec<u32> = serde_json::from_value(v["uids"].clone())?;
            let ws: Vec<u32> = serde_json::from_value(v["weights"].clone())?;
            let nonce_b = hex::decode(v["nonce"].as_str().unwrap_or_default())?;
            let mut nonce = [0u8; 32];
            nonce.copy_from_slice(&nonce_b);
            send(
                datadir,
                ContractAction::Intel(IntelAction::SetWeightsReveal { subnet_id: subnet, uids, weights: ws, nonce, gas_limit: gas }),
                gas, node, &format!("revealed weights for subnet {subnet}"),
            )
        }
        IntelCmd::Validate { subnet, gas, node } => send_built(
            datadir,
            // The beacon ack is read from the SAME loaded chain the transaction
            // is funded from, not from a second twelve-minute replay.
            &|chain| {
                ContractAction::Intel(IntelAction::ValidationProof {
                    subnet_id: subnet,
                    beacon_ack: chain.intel.last_epoch_seed,
                    gas_limit: gas,
                })
            },
            gas, node, &format!("submitting proof-of-validation for subnet {subnet}"),
        ),
        IntelCmd::Claim { gas, node } => send(
            datadir,
            ContractAction::Intel(IntelAction::NeuronClaim { gas_limit: gas }),
            gas, node, "claiming intelligence emission",
        ),
        IntelCmd::DeregisterNeuron { subnet, uid, gas, node } => send(
            datadir,
            ContractAction::Intel(IntelAction::NeuronDeregister { subnet_id: subnet, uid, gas_limit: gas }),
            gas, node,
            &format!("deregistering neuron (subnet {subnet} uid {uid}); remaining bond will be refunded"),
        ),
        IntelCmd::Status => {
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let me = kp.address();
            println!("address:    {}", encode_address(&me));
            println!("pool:       {}", format_amount(chain.intel.pool));
            println!("claimable:  {}", format_amount(chain.intel.emission_ledger.get(&me).copied().unwrap_or(0)));
            println!("subnets: {}   neurons(total): {}", chain.intel.subnets.len(), chain.intel.neurons.len());
            for n in chain.intel.neurons.iter().filter(|n| n.owner == me) {
                println!(
                    "  subnet {} uid {} [{}]  bond {}{}",
                    n.subnet_id, n.uid, if n.role == 1 { "validator" } else { "miner" }, format_amount(n.bond),
                    if n.active { "" } else { "  (retired)" }
                );
            }
            Ok(())
        }
    }
}

fn contract_cmd(datadir: &Path, params: ChainParams, cmd: ContractCmd) -> Result<()> {
    match cmd {
        ContractCmd::Assemble { file, out } => {
            let code = load_code(&file)?;
            match out {
                Some(path) => {
                    fs::write(&path, &code)?;
                    println!("{} bytes → {}", code.len(), path.display());
                }
                None => println!("{}", hex::encode(&code)),
            }
            Ok(())
        }
        ContractCmd::Build { file } => {
            let source = fs::read_to_string(&file)?;
            let asm = blockle_vm::script::compile_to_asm(&source)
                .map_err(|e| anyhow!("compile failed: {e}"))?;
            println!("{asm}");
            Ok(())
        }
        ContractCmd::Deploy { file, gas, node } => {
            let code = load_code(&file)?;
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas
                .checked_mul(chain.params.gas_price)
                .ok_or_else(|| anyhow!("gas overflow"))?;
            let action = blockle_core::ContractAction::Deploy { code, gas_limit: gas };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            let id = blockle_chain::contract_id(&tx.txid());
            println!(
                "deploying ({} gas, {} {} fee)",
                gas,
                format_amount(fee),
                chain.params.ticker
            );
            println!("contract id: {}", hex::encode(id));
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::Call { id, input, value, gas, node } => {
            let id = parse_hash32(&id)?;
            let input = hex::decode(input).map_err(|e| anyhow!("bad input hex: {e}"))?;
            let value = parse_amount(&value).map_err(|e| anyhow!("{e}"))?;
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas
                .checked_mul(chain.params.gas_price)
                .ok_or_else(|| anyhow!("gas overflow"))?;
            let action =
                blockle_core::ContractAction::Call { contract: id, input, value, gas_limit: gas };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            println!(
                "calling {} ({} gas, {} value)",
                hex::encode(id),
                gas,
                format_amount(value)
            );
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::TokenTransfer { id, to, amount_base, gas, node } => {
            let id = parse_hash32(&id)?;
            let to_addr = decode_address(&to).map_err(|e| anyhow!("bad recipient: {e}"))?;
            // fn_transfer calldata: selector(2) ‖ recipient addr(32) ‖ amount u64 LE(8).
            let mut input = Vec::with_capacity(41);
            input.push(2u8);
            input.extend_from_slice(&to_addr);
            input.extend_from_slice(&amount_base.to_le_bytes());
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas
                .checked_mul(chain.params.gas_price)
                .ok_or_else(|| anyhow!("gas overflow"))?;
            let action =
                blockle_core::ContractAction::Call { contract: id, input, value: 0, gas_limit: gas };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            println!(
                "token transfer {} ({} base units) → {} ({} gas)",
                hex::encode(id),
                amount_base,
                to,
                gas
            );
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::LaunchToken {
            name, symbol, decimals, supply, seed_block, seed_token, gas, node,
        } => {
            let seed_block = parse_amount(&seed_block).map_err(|e| anyhow!("bad --seed-block: {e}"))?;
            let seed_token_base = seed_token
                .checked_mul(10u64.checked_pow(decimals as u32).ok_or_else(|| anyhow!("decimals too large"))?)
                .ok_or_else(|| anyhow!("--seed-token overflow"))?;
            let code = blockle_chain::block20::block20_bytecode(&name, &symbol, decimals, supply);
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas.checked_mul(chain.params.gas_price).ok_or_else(|| anyhow!("gas overflow"))?;
            let action = blockle_core::ContractAction::LaunchToken {
                code, block_amt: seed_block, token_amt: seed_token_base, gas_limit: gas,
            };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            let id = blockle_chain::contract_id(&tx.txid());
            println!(
                "launching {} ({}) — supply {}, seeding {} {} + {} {} into the pool ({} gas)",
                name, symbol, supply, format_amount(seed_block), chain.params.ticker, seed_token, symbol, gas
            );
            println!("token id: {}", hex::encode(id));
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::TokenBuy { id, block_in, min_token_out, gas, node } => {
            let token = parse_hash32(&id)?;
            let block_in = parse_amount(&block_in).map_err(|e| anyhow!("bad --block-in: {e}"))?;
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas.checked_mul(chain.params.gas_price).ok_or_else(|| anyhow!("gas overflow"))?;
            let action = blockle_core::ContractAction::PoolSwapBuy {
                token, block_in, min_token_out, gas_limit: gas,
            };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            println!(
                "buying {} with {} {} (min {} base out, {} gas)",
                hex::encode(token), format_amount(block_in), chain.params.ticker, min_token_out, gas
            );
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::TokenSell { id, token_in, min_block_out, gas, node } => {
            let token = parse_hash32(&id)?;
            let min_block_out = parse_amount(&min_block_out).map_err(|e| anyhow!("bad --min-block-out: {e}"))?;
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let mut mempool = storage::load_mempool(datadir)?;
            let fee = gas.checked_mul(chain.params.gas_price).ok_or_else(|| anyhow!("gas overflow"))?;
            let action = blockle_core::ContractAction::PoolSwapSell {
                token, token_in, min_block_out, gas_limit: gas,
            };
            let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, Some(action), None)?;
            println!(
                "selling {} base units of {} (min {} {} out, {} gas)",
                token_in, hex::encode(token), format_amount(min_block_out), chain.params.ticker, gas
            );
            submit_tx(datadir, &chain, &mut mempool, tx, node).map(|_| ())
        }
        ContractCmd::Simulate { id, input, value, gas } => {
            let id = parse_hash32(&id)?;
            let input = hex::decode(input).map_err(|e| anyhow!("bad input hex: {e}"))?;
            let value = parse_amount(&value).map_err(|e| anyhow!("{e}"))?;
            let kp = load_wallet(datadir)?;
            let chain = storage::load_chain(datadir, params)?;
            let result = chain.simulate_call(&id, kp.address(), &input, value, gas);
            println!("success:  {}", result.success);
            println!("gas used: {}", result.gas_used);
            println!("return:   {}", hex::encode(&result.return_data));
            for (i, log) in result.logs.iter().enumerate() {
                println!("log[{i}]:   {}", hex::encode(log));
            }
            for (addr, amount) in &result.payouts {
                println!(
                    "payout:   {} {} → {}",
                    format_amount(*amount),
                    chain.params.ticker,
                    encode_address(addr)
                );
            }
            Ok(())
        }
        ContractCmd::Storage { id, key } => {
            let id = parse_hash32(&id)?;
            let mut key_bytes = hex::decode(key).map_err(|e| anyhow!("bad key hex: {e}"))?;
            if key_bytes.len() > 32 {
                bail!("key longer than 32 bytes");
            }
            key_bytes.resize(32, 0);
            let key: [u8; 32] = key_bytes.try_into().unwrap();
            let chain = storage::load_chain(datadir, params)?;
            match chain.contract_storage.get(&(id, key)) {
                Some(value) => println!("{}", hex::encode(value)),
                None => println!("(empty)"),
            }
            Ok(())
        }
        ContractCmd::List => {
            let chain = storage::load_chain(datadir, params)?;
            if chain.contracts.is_empty() {
                println!("no contracts deployed");
            }
            for (id, info) in &chain.contracts {
                println!(
                    "{}  {} bytes code, balance {} {}",
                    hex::encode(id),
                    info.code.len(),
                    format_amount(info.balance),
                    chain.params.ticker
                );
            }
            Ok(())
        }
    }
}

// ---------- shielded pool commands ----------

use blockle_core::{ShieldedBundle, ShieldedOutput, ShieldedSpend};
use blockle_zk::{self as zk, BaseElement};
use storage::NoteRecord;

fn blinding_to_hex(b: BaseElement) -> String {
    use blockle_zk::StarkField;
    hex::encode(b.as_int().to_le_bytes())
}

fn hex_to_blinding(s: &str) -> Result<BaseElement> {
    let bytes: [u8; 16] = hex::decode(s)?
        .try_into()
        .map_err(|_| anyhow!("blinding must be 16 bytes"))?;
    Ok(BaseElement::new(u128::from_le_bytes(bytes)))
}

fn hex_to_hash32(s: &str) -> Result<[u8; 32]> {
    hex::decode(s)?
        .try_into()
        .map_err(|_| anyhow!("expected 32 bytes of hex"))
}

/// Generate fresh note secrets for `value` and return the stored record.
fn new_note(value: u64) -> NoteRecord {
    let nullifier = [zk::random_felt(), zk::random_felt()];
    let blinding = zk::random_felt();
    let commitment = zk::commitment(nullifier, value, blinding);
    NoteRecord {
        commitment: hex::encode(commitment),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    }
}

fn shield(datadir: &Path, params: ChainParams, amount: &str, fee: &str, node: Option<String>) -> Result<()> {
    let kp = load_wallet(datadir)?;
    let chain = storage::load_chain(datadir, params)?;
    let mut mempool = storage::load_mempool(datadir)?;
    let amount = parse_amount(amount).map_err(|e| anyhow!("{e}"))?;
    let fee = parse_amount(fee).map_err(|e| anyhow!("{e}"))?;

    let record = new_note(amount);
    let bundle = ShieldedBundle {
        spends: vec![],
        outputs: vec![ShieldedOutput { commitment: hex_to_hash32(&record.commitment)?, value: amount }],
        transfers: vec![],
    };
    let tx = build_funded_tx(&kp, &chain, &mempool, vec![], fee, None, Some(bundle))?;

    let mut notes = storage::load_notes(datadir)?;
    notes.push(record.clone());
    storage::save_notes(datadir, &notes)?;
    if !json_mode() {
        println!(
            "shielding {} {} into note {} (note #{} in your wallet)",
            format_amount(amount),
            chain.params.ticker,
            &record.commitment[..16],
            notes.len() - 1
        );
    }
    let note_index = notes.len() - 1;
    let txid = submit_tx(datadir, &chain, &mut mempool, tx, node)?;
    emit_json(json!({"ok": true, "txid": display_hash(&txid), "note": note_index}));
    Ok(())
}

/// Build a tx that spends wallet note `index`, paying `t_out` transparently
/// and/or creating `z_output`. Fee is implicit (value - outputs).
fn build_spend_note_tx(
    chain: &Chain,
    note: &NoteRecord,
    t_out: Vec<TxOutput>,
    z_output: Option<ShieldedOutput>,
) -> Result<Transaction> {
    let commitment = hex_to_hash32(&note.commitment)?;
    let leaf_index = chain
        .note_leaves
        .iter()
        .position(|l| *l == commitment)
        .ok_or_else(|| anyhow!("note not found on chain (unconfirmed?)"))?;
    let nullifier_bytes = hex_to_hash32(&note.nullifier)?;
    if chain.nullifiers.contains(&nullifier_bytes) {
        bail!("note already spent");
    }
    let tree = zk::NoteTree::from_leaves(&chain.note_leaves).map_err(|e| anyhow!("{e}"))?;
    let mut tx = Transaction {
        version: 1,
        inputs: vec![],
        outputs: t_out,
        coinbase_data: vec![],
        shielded: Some(ShieldedBundle {
            spends: vec![ShieldedSpend {
                anchor: tree.root(),
                nullifier: nullifier_bytes,
                value: note.value,
                proof: vec![],
            }],
            outputs: z_output.into_iter().collect(),
            transfers: vec![],
        }),
        contract: None,
    };
    let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
    let nullifier = zk::bytes_to_felts(&nullifier_bytes).map_err(|e| anyhow!("{e}"))?;
    let branch = tree.branch(leaf_index).map_err(|e| anyhow!("{e}"))?;
    let proof = zk::prove_spend(
        nullifier,
        BaseElement::new(note.value as u128),
        hex_to_blinding(&note.blinding)?,
        branch,
        leaf_index,
        sighash,
    )
    .map_err(|e| anyhow!("proving failed: {e}"))?;
    tx.shielded.as_mut().unwrap().spends[0].proof = proof;

    let next_height = chain.blocks.len() as u64;
    chain
        .check_transaction(&tx, &chain.utxos, next_height)
        .map_err(|e| anyhow!("transaction rejected: {e}"))?;
    Ok(tx)
}

fn get_note(datadir: &Path, index: usize) -> Result<NoteRecord> {
    let notes = storage::load_notes(datadir)?;
    notes
        .get(index)
        .cloned()
        .ok_or_else(|| anyhow!("no note #{index}; see `blockle notes`"))
}

fn unshield(
    datadir: &Path,
    params: ChainParams,
    note: usize,
    to: Option<String>,
    fee: &str,
    node: Option<String>,
) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let mut mempool = storage::load_mempool(datadir)?;
    let record = get_note(datadir, note)?;
    let fee = parse_amount(fee).map_err(|e| anyhow!("{e}"))?;
    let recipient = resolve_address(datadir, to)?;
    if record.value <= fee {
        bail!("note value does not cover the fee");
    }
    let tx = build_spend_note_tx(
        &chain,
        &record,
        vec![TxOutput { recipient, amount: record.value - fee }],
        None,
    )?;
    if !json_mode() {
        println!(
            "unshielding note #{note}: {} {} → {}",
            format_amount(record.value - fee),
            chain.params.ticker,
            encode_address(&recipient)
        );
    }
    let txid = submit_tx(datadir, &chain, &mut mempool, tx, node)?;
    emit_json(json!({"ok": true, "txid": display_hash(&txid)}));
    Ok(())
}

// ---------- ML-KEM encrypted delivery ----------

use fips203::ml_kem_768;
use fips203::traits::{Decaps, Encaps, KeyGen, SerDes};

const ZADDR_PREFIX: &str = "zblockpk";
const MEMO_LEN: usize = ml_kem_768::CT_LEN + 8 + 32; // kem ct || enc(value) || tag

/// Load (or lazily create and persist) this wallet's ML-KEM keypair.
fn load_or_create_kem(datadir: &Path) -> Result<(Vec<u8>, Vec<u8>)> {
    let path = storage::wallet_path(datadir);
    let mut wf = read_wallet_file(datadir)?;
    if wf.kem_public_hex.is_empty() {
        let (ek, dk) = ml_kem_768::KG::try_keygen().map_err(|e| anyhow!("kem keygen: {e}"))?;
        wf.set_kem_secret(&ek.into_bytes(), &dk.into_bytes(), passphrase().as_deref())?;
        write_wallet_file(datadir, &wf)?;
        if !json_mode() {
            println!("(generated ML-KEM shielded-address keys for this wallet)");
        }
    }
    let (_, kem_secret) = wf.secrets(passphrase().as_deref())?;
    Ok((hex::decode(&wf.kem_public_hex)?, kem_secret))
}

/// Derive deterministic note secrets from a KEM shared secret — both sender
/// and recipient compute the same (nullifier, blinding).
fn derive_note_secrets(ss: &[u8; 32]) -> ([BaseElement; 2], BaseElement) {
    let kdf = |tag: &[u8]| -> BaseElement {
        let h = blockle_core::hash::blake2b_256_personal(tag, ss);
        BaseElement::new(u128::from_le_bytes(h[..16].try_into().unwrap()))
    };
    ([kdf(b"BlklNtN0"), kdf(b"BlklNtN1")], kdf(b"BlklNtRr"))
}

fn memo_tag(ss: &[u8; 32], enc_v: &[u8; 8], commitment: &[u8; 32]) -> [u8; 32] {
    let mut data = Vec::with_capacity(72);
    data.extend_from_slice(ss);
    data.extend_from_slice(enc_v);
    data.extend_from_slice(commitment);
    blockle_core::hash::blake2b_256_personal(b"BlklNtTG", &data)
}

/// Encrypt a note to a recipient's KEM key. Returns (memo, note record the
/// RECIPIENT will derive — the sender keeps no copy).
fn encrypt_note_to(zaddr_ek: &[u8], value: u64) -> Result<(Vec<u8>, NoteRecord)> {
    let ek_bytes: [u8; ml_kem_768::EK_LEN] = zaddr_ek
        .try_into()
        .map_err(|_| anyhow!("bad shielded address length"))?;
    let ek = ml_kem_768::EncapsKey::try_from_bytes(ek_bytes)
        .map_err(|e| anyhow!("bad shielded address: {e}"))?;
    let (ssk, ct) = ek.try_encaps().map_err(|e| anyhow!("encapsulation failed: {e}"))?;
    let ss: [u8; 32] = ssk.into_bytes();
    let (nullifier, blinding) = derive_note_secrets(&ss);
    let commitment = zk::commitment(nullifier, value, blinding);
    let pad = blockle_core::hash::blake2b_256_personal(b"BlklNtEV", &ss);
    let mut enc_v = [0u8; 8];
    for (i, b) in value.to_le_bytes().iter().enumerate() {
        enc_v[i] = b ^ pad[i];
    }
    let tag = memo_tag(&ss, &enc_v, &commitment);
    let mut memo = Vec::with_capacity(MEMO_LEN);
    memo.extend_from_slice(&ct.into_bytes());
    memo.extend_from_slice(&enc_v);
    memo.extend_from_slice(&tag);
    let record = NoteRecord {
        commitment: hex::encode(commitment),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    };
    Ok((memo, record))
}

/// Try to decrypt a transfer memo with a KEM secret key; checks the MAC and
/// that the derived commitment matches the on-chain one.
fn try_decrypt_memo(dk_bytes: &[u8], memo: &[u8], commitment1: &[u8; 32]) -> Option<NoteRecord> {
    if memo.len() != MEMO_LEN {
        return None;
    }
    let dk_arr: [u8; ml_kem_768::DK_LEN] = dk_bytes.try_into().ok()?;
    let dk = ml_kem_768::DecapsKey::try_from_bytes(dk_arr).ok()?;
    let ct_arr: [u8; ml_kem_768::CT_LEN] = memo[..ml_kem_768::CT_LEN].try_into().ok()?;
    let ct = ml_kem_768::CipherText::try_from_bytes(ct_arr).ok()?;
    let ss: [u8; 32] = dk.try_decaps(&ct).ok()?.into_bytes();
    let enc_v: [u8; 8] = memo[ml_kem_768::CT_LEN..ml_kem_768::CT_LEN + 8].try_into().ok()?;
    let tag: [u8; 32] = memo[ml_kem_768::CT_LEN + 8..].try_into().ok()?;
    if memo_tag(&ss, &enc_v, commitment1) != tag {
        return None;
    }
    let pad = blockle_core::hash::blake2b_256_personal(b"BlklNtEV", &ss);
    let mut v_bytes = [0u8; 8];
    for i in 0..8 {
        v_bytes[i] = enc_v[i] ^ pad[i];
    }
    let value = u64::from_le_bytes(v_bytes);
    let (nullifier, blinding) = derive_note_secrets(&ss);
    if zk::commitment(nullifier, value, blinding) != *commitment1 {
        return None;
    }
    Some(NoteRecord {
        commitment: hex::encode(commitment1),
        nullifier: hex::encode(zk::felts_to_bytes(&nullifier)),
        blinding: blinding_to_hex(blinding),
        value,
    })
}

fn zaddress(datadir: &Path) -> Result<()> {
    let (ek, _) = load_or_create_kem(datadir)?;
    println!("{ZADDR_PREFIX}{}", hex::encode(ek));
    Ok(())
}

fn viewkey(datadir: &Path) -> Result<()> {
    let (_, dk) = load_or_create_kem(datadir)?;
    println!("incoming viewing key (can detect + decrypt your incoming notes):");
    println!("{}", hex::encode(dk));
    Ok(())
}

fn note_opening(record: &NoteRecord) -> Result<zk::NoteOpening> {
    Ok(zk::NoteOpening {
        nullifier: zk::bytes_to_felts(&hex_to_hash32(&record.nullifier)?)
            .map_err(|e| anyhow!("{e}"))?,
        value: record.value,
        blinding: hex_to_blinding(&record.blinding)?,
    })
}

#[allow(clippy::too_many_arguments)]
fn zsend(
    datadir: &Path,
    params: ChainParams,
    note: usize,
    amount: Option<String>,
    to: Option<String>,
    fee: &str,
    node: Option<String>,
) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let mut mempool = storage::load_mempool(datadir)?;
    let record = get_note(datadir, note)?;
    let fee = parse_amount(fee).map_err(|e| anyhow!("{e}"))?;
    let pay_value = match &amount {
        Some(a) => parse_amount(a).map_err(|e| anyhow!("{e}"))?,
        None => record.value.saturating_sub(fee),
    };
    let change_value = record
        .value
        .checked_sub(pay_value)
        .and_then(|v| v.checked_sub(fee))
        .ok_or_else(|| anyhow!("note value does not cover amount + fee"))?;

    // Payment note: KEM-encrypted to the recipient, or voucher-based.
    let (memo, pay_record, voucher) = match &to {
        Some(zaddr) => {
            let ek_hex = zaddr
                .strip_prefix(ZADDR_PREFIX)
                .ok_or_else(|| anyhow!("shielded address must start with {ZADDR_PREFIX}"))?;
            let (memo, rec) = encrypt_note_to(&hex::decode(ek_hex)?, pay_value)?;
            (memo, rec, None)
        }
        None => {
            let rec = new_note(pay_value);
            let voucher = format!("blocklenote1{}", hex::encode(serde_json::to_vec(&rec)?));
            (vec![], rec, Some(voucher))
        }
    };
    let change_record = new_note(change_value);

    let old = note_opening(&record)?;
    let pay = note_opening(&pay_record)?;
    let change = note_opening(&change_record)?;

    let commitment = hex_to_hash32(&record.commitment)?;
    let leaf_index = chain
        .note_leaves
        .iter()
        .position(|l| *l == commitment)
        .ok_or_else(|| anyhow!("note not found on chain (unconfirmed?)"))?;
    if chain.nullifiers.contains(&hex_to_hash32(&record.nullifier)?) {
        bail!("note already spent");
    }
    let tree = zk::NoteTree::from_leaves(&chain.note_leaves).map_err(|e| anyhow!("{e}"))?;
    let mut tx = Transaction {
        version: 1,
        inputs: vec![],
        outputs: vec![],
        coinbase_data: vec![],
        shielded: Some(ShieldedBundle {
            spends: vec![],
            outputs: vec![],
            transfers: vec![blockle_core::ShieldedTransfer {
                anchor: tree.root(),
                nullifier: hex_to_hash32(&record.nullifier)?,
                commitment1: hex_to_hash32(&pay_record.commitment)?,
                commitment2: hex_to_hash32(&change_record.commitment)?,
                fee,
                memo,
                proof: vec![],
            }],
        }),
        contract: None,
    };
    let sighash = zk::bytes_to_felts_reduced(&tx.sighash());
    let proof = zk::prove_transfer(
        &old,
        &pay,
        &change,
        fee,
        tree.branch(leaf_index).map_err(|e| anyhow!("{e}"))?,
        leaf_index,
        sighash,
    )
    .map_err(|e| anyhow!("proving failed: {e}"))?;
    tx.shielded.as_mut().unwrap().transfers[0].proof = proof;

    let next_height = chain.blocks.len() as u64;
    chain
        .check_transaction(&tx, &chain.utxos, next_height)
        .map_err(|e| anyhow!("transaction rejected: {e}"))?;

    // Keep the change note; the payment note belongs to the recipient.
    if change_value > 0 {
        let mut notes = storage::load_notes(datadir)?;
        notes.push(change_record);
        storage::save_notes(datadir, &notes)?;
    }
    if !json_mode() {
        println!(
            "hidden transfer: paying {} {} (+{} fee), {} change — amounts not visible on chain",
            format_amount(pay_value),
            chain.params.ticker,
            format_amount(fee),
            format_amount(change_value),
        );
        match (&to, &voucher) {
            (Some(_), _) => println!("payment note delivered on-chain, encrypted to the recipient (ML-KEM-768)"),
            (None, Some(v)) => {
                println!("voucher (hand to the recipient out of band; treat as cash):");
                println!("{v}");
            }
            _ => unreachable!(),
        }
    }
    let txid = submit_tx(datadir, &chain, &mut mempool, tx, node)?;
    emit_json(json!({"ok": true, "txid": display_hash(&txid), "voucher": voucher}));
    Ok(())
}

fn scan(datadir: &Path, params: ChainParams, viewkey_hex: Option<String>) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let audit_only = viewkey_hex.is_some();
    let dk = match viewkey_hex {
        Some(h) => hex::decode(h.trim())?,
        None => load_or_create_kem(datadir)?.1,
    };
    let mut notes = if audit_only { vec![] } else { storage::load_notes(datadir)? };
    let mut found = 0usize;
    for block in &chain.blocks {
        for tx in &block.transactions {
            let Some(bundle) = &tx.shielded else { continue };
            for t in &bundle.transfers {
                if t.memo.is_empty() {
                    continue;
                }
                let Some(rec) = try_decrypt_memo(&dk, &t.memo, &t.commitment1) else {
                    continue;
                };
                if notes.iter().any(|n| n.commitment == rec.commitment) {
                    continue;
                }
                let spent = chain
                    .nullifiers
                    .contains(&hex_to_hash32(&rec.nullifier)?);
                println!(
                    "found note: {} {}  {}  {}",
                    format_amount(rec.value),
                    chain.params.ticker,
                    &rec.commitment[..16],
                    if spent { "SPENT" } else { "unspent" }
                );
                found += 1;
                notes.push(rec);
            }
        }
    }
    if audit_only {
        println!("audit scan complete: {found} note(s) decrypted (not saved)");
    } else if found > 0 {
        storage::save_notes(datadir, &notes)?;
        println!("{found} new note(s) added to the wallet");
    } else {
        println!("no new notes found");
    }
    Ok(())
}

fn note_disclose(datadir: &Path, note: usize) -> Result<()> {
    let record = get_note(datadir, note)?;
    println!("payment disclosure for note #{note} (reveals this note's value and spend status to the holder):");
    println!("blockledisclose1{}", hex::encode(serde_json::to_vec(&record)?));
    Ok(())
}

fn verify_disclosure(datadir: &Path, params: ChainParams, disclosure: &str) -> Result<()> {
    let hex_part = disclosure
        .strip_prefix("blockledisclose1")
        .ok_or_else(|| anyhow!("not a blockle payment disclosure"))?;
    let record: NoteRecord = serde_json::from_slice(&hex::decode(hex_part)?)?;
    let opening = note_opening(&record)?;
    let expected = zk::commitment(opening.nullifier, opening.value, opening.blinding);
    if hex::encode(expected) != record.commitment {
        bail!("INVALID: commitment does not match the disclosed opening");
    }
    let chain = storage::load_chain(datadir, params)?;
    if !chain.note_leaves.contains(&expected) {
        bail!("INVALID: note does not exist on chain");
    }
    let spent = chain.nullifiers.contains(&hex_to_hash32(&record.nullifier)?);
    println!(
        "VALID: note of {} {} exists on chain ({})",
        format_amount(record.value),
        chain.params.ticker,
        if spent { "already spent" } else { "unspent" }
    );
    Ok(())
}

fn note_import(datadir: &Path, params: ChainParams, voucher: &str) -> Result<()> {
    let hex_part = voucher
        .strip_prefix("blocklenote1")
        .ok_or_else(|| anyhow!("not a blockle note voucher"))?;
    let record: NoteRecord = serde_json::from_slice(&hex::decode(hex_part)?)?;
    // Verify internal consistency: commitment must equal H(N, v, r).
    let nullifier = zk::bytes_to_felts(&hex_to_hash32(&record.nullifier)?).map_err(|e| anyhow!("{e}"))?;
    let expected = zk::commitment(nullifier, record.value, hex_to_blinding(&record.blinding)?);
    if hex::encode(expected) != record.commitment {
        bail!("voucher is inconsistent (commitment mismatch)");
    }
    let chain = storage::load_chain(datadir, params)?;
    let on_chain = chain.note_leaves.contains(&expected);
    let mut notes = storage::load_notes(datadir)?;
    if notes.iter().any(|n| n.commitment == record.commitment) {
        bail!("note already in wallet");
    }
    let value = record.value;
    notes.push(record);
    storage::save_notes(datadir, &notes)?;
    println!(
        "imported {} {} note as #{}{}",
        format_amount(value),
        chain.params.ticker,
        notes.len() - 1,
        if on_chain { "" } else { " (not yet confirmed on chain)" }
    );
    println!("recommended: `blockle zsend --note {}` to yourself so the sender can no longer spend it.", notes.len() - 1);
    Ok(())
}

fn notes_cmd(datadir: &Path, params: ChainParams) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let notes = storage::load_notes(datadir)?;
    if notes.is_empty() {
        println!("no shielded notes; create one with `blockle shield`");
        return Ok(());
    }
    for (i, note) in notes.iter().enumerate() {
        let nullifier = hex_to_hash32(&note.nullifier)?;
        let commitment = hex_to_hash32(&note.commitment)?;
        let status = if chain.nullifiers.contains(&nullifier) {
            "SPENT"
        } else if chain.note_leaves.contains(&commitment) {
            "unspent"
        } else {
            "unconfirmed"
        };
        println!(
            "#{i}  {} {}  {}  {}",
            format_amount(note.value),
            chain.params.ticker,
            &note.commitment[..16],
            status
        );
    }
    Ok(())
}

fn zbalance(datadir: &Path, params: ChainParams) -> Result<()> {
    let chain = storage::load_chain(datadir, params)?;
    let notes = storage::load_notes(datadir)?;
    let mut total = 0u64;
    for note in &notes {
        let nullifier = hex_to_hash32(&note.nullifier)?;
        let commitment = hex_to_hash32(&note.commitment)?;
        if !chain.nullifiers.contains(&nullifier) && chain.note_leaves.contains(&commitment) {
            total += note.value;
        }
    }
    println!("{} {}", format_amount(total), chain.params.ticker);
    Ok(())
}

const EXPORT_PREFIX: &str = "blockleexport1";
const SIG_PREFIX: &str = "blocklesig1";

fn message_digest(message: &str) -> [u8; 32] {
    blockle_core::hash::blake2b_256_personal(b"BlklMsgS", message.as_bytes())
}

fn wallet_cmd(datadir: &Path, cmd: WalletCmd) -> Result<()> {
    let path = storage::wallet_path(datadir);
    match cmd {
        WalletCmd::Encrypt => {
            let mut wf = read_wallet_file(datadir)?;
            let pass = passphrase()
                .ok_or_else(|| anyhow!("pass --passphrase (or BLOCKLE_WALLET_PASSPHRASE)"))?;
            wf.encrypt(&pass)?;
            write_wallet_file(datadir, &wf)?;
            emit_json(json!({"ok": true, "encrypted": true}));
            if !json_mode() {
                println!("wallet encrypted — keep the passphrase safe; without it the funds are gone");
            }
            Ok(())
        }
        WalletCmd::Decrypt => {
            let mut wf = read_wallet_file(datadir)?;
            let pass = passphrase().ok_or_else(|| anyhow!("passphrase required"))?;
            wf.decrypt(&pass)?;
            write_wallet_file(datadir, &wf)?;
            emit_json(json!({"ok": true, "encrypted": false}));
            if !json_mode() {
                println!("wallet decrypted (keys stored in plain text again)");
            }
            Ok(())
        }
        WalletCmd::ChangePassphrase { new_passphrase } => {
            let mut wf = read_wallet_file(datadir)?;
            let old = passphrase().ok_or_else(|| anyhow!("current passphrase required"))?;
            wf.change_passphrase(&old, &new_passphrase)?;
            write_wallet_file(datadir, &wf)?;
            emit_json(json!({"ok": true}));
            if !json_mode() {
                println!("passphrase changed");
            }
            Ok(())
        }
        WalletCmd::Backup { out } => {
            read_wallet_file(datadir)?; // validate before copying
            fs::copy(&path, &out)?;
            emit_json(json!({"ok": true, "backup": out.display().to_string()}));
            if !json_mode() {
                println!("wallet backed up to {}", out.display());
            }
            Ok(())
        }
        WalletCmd::Export => {
            let wf = read_wallet_file(datadir)?;
            let (secret, kem) = wf.secrets(passphrase().as_deref())?;
            /*
             * THE SEED GOES IN THE EXPORT, and it has to.
             *
             * Without it this blob restores one address while every derived
             * address stays unreachable — and `wallet init-seed` tells the
             * user that export now covers them all, which would have been a
             * false promise. A backup that silently omits most of the money
             * is worse than no backup, because it is trusted.
             *
             * `next_index` travels too. It is only a cursor, but restoring
             * without it makes a wallet hand out addresses it has already
             * used, which for an exchange means two customers sharing a
             * deposit address.
             */
            let seed = wf.master_seed(passphrase().as_deref())?;
            let payload = json!({
                "secret_hex": hex::encode(secret),
                "public_hex": wf.public_hex,
                "address": wf.address,
                "kem_public_hex": wf.kem_public_hex,
                "kem_secret_hex": hex::encode(kem),
                "seed_hex": seed.map(hex::encode).unwrap_or_default(),
                "next_index": wf.next_index,
            });
            let blob = format!("{EXPORT_PREFIX}{}", hex::encode(payload.to_string()));
            emit_json(json!({"ok": true, "export": blob}));
            if !json_mode() {
                println!("{blob}");
                println!("(anyone with this string owns the wallet — treat it as cash)");
            }
            Ok(())
        }
        WalletCmd::Import { source, force } => {
            if path.exists() && !force {
                bail!("a wallet already exists in {} — pass --force to replace it", datadir.display());
            }
            let raw = if std::path::Path::new(&source).exists() {
                fs::read_to_string(&source)?
            } else {
                source
            };
            let raw = raw.trim();
            /*
             * WHAT AN IMPORT MAY LOOK LIKE, AND WHY IT IS THIS WIDE.
             *
             * This used to accept exactly two things: a `blockleexport1…` blob
             * and a desktop wallet.json. Neither can come out of the mobile or
             * extension wallets — they have no code that emits the blob, and
             * their export screen reveals the PRIVATE KEY and the address but
             * not the public key (for secp256k1/ed25519 chains the public half
             * derives trivially, so showing it would be noise). A phone user
             * moving to the desktop therefore had nothing they could paste:
             * the recovery phrase is not what controls a BLOCK address (the
             * ML-DSA-44 key is generated independently of the BIP-39 seed), and
             * a bare private key was rejected as "not an export blob".
             *
             * So a bare ML-DSA-44 secret key is now a complete import on its
             * own — that is the one string every wallet's export screen can
             * actually put on the clipboard. The public key is derived from it
             * (`Keypair::from_secret_bytes`), and the field aliases below match
             * the names the other wallets already use in the other direction
             * (see blockle-app wallet_store.importFile), so a file written by
             * any of them is understood here too.
             *
             * Nothing invalid became acceptable: every path still ends at
             * `Keypair::from_bytes`, which parses both halves and rejects
             * malformed key material exactly as before.
             */
            let is_bare_secret = raw.len() == SECRET_KEY_LEN * 2
                && raw.bytes().all(|b| b.is_ascii_hexdigit());
            let parsed: serde_json::Value = if is_bare_secret {
                json!({ "secret_hex": raw })
            } else if let Some(hexpart) = raw.strip_prefix(EXPORT_PREFIX) {
                serde_json::from_slice(&hex::decode(hexpart.trim())?)?
            } else {
                serde_json::from_str(raw).map_err(|_| {
                    anyhow!(
                        "not a private key, an export blob (blockleexport1…) or wallet.json \
                         (a recovery phrase does NOT control a BLOCK address — export the \
                         BLOCK private key instead)"
                    )
                })?
            };
            // The same value under any of the names our wallets write it as.
            let first = |keys: &[&str]| -> String {
                keys.iter()
                    .filter_map(|k| parsed.get(*k).and_then(|v| v.as_str()))
                    .find(|v| !v.is_empty())
                    .unwrap_or("")
                    .to_string()
            };
            let get = |k: &str| parsed.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
            let secret = hex::decode(first(&["secret_hex", "secretKey", "secret", "sk"]))
                .map_err(|_| anyhow!("import has no plaintext secret (decrypt-export it first)"))?;
            if secret.is_empty() {
                bail!(
                    "import has no secret key material (an encrypted wallet file cannot be \
                     imported — reveal the private key in the exporting wallet instead)"
                );
            }
            let public_hex = first(&["public_hex", "publicKey", "public", "pk"]);
            let kp = if public_hex.is_empty() {
                // Secret-only: derive the public half rather than refuse.
                Keypair::from_secret_bytes(&secret)
                    .map_err(|_| anyhow!("import key material is invalid"))?
            } else {
                let public = hex::decode(public_hex)?;
                Keypair::from_bytes(&secret, &public)
                    .map_err(|_| anyhow!("import key material is invalid"))?
            };
            let address = encode_address(&kp.address());
            /*
             * IF THE IMPORT CLAIMS AN ADDRESS, IT MUST BE THE ONE WE DERIVED.
             *
             * ML-DSA-44 has no structural redundancy to catch a typo: any 2560
             * bytes parse as a private key, so a single mistyped hex character
             * yields a perfectly valid key for a DIFFERENT address. Without
             * this check that import "succeeds", shows a zero balance, and
             * looks like a sync bug or stolen funds rather than a typo — the
             * worst possible failure for someone moving a wallet between
             * devices.
             *
             * Every wallet of ours writes the address next to the key, and the
             * mobile export screen shows it, so checking it costs the user
             * nothing and converts a silent wrong-wallet into a loud refusal.
             * A bare key pasted alone carries no address to check against, so
             * the imported address is printed for the user to compare.
             */
            let claimed = first(&["address", "block_address", "receive_address"]);
            if !claimed.is_empty() && claimed != address {
                bail!(
                    "this key does not match the address in the import\n  \
                     import says: {claimed}\n  \
                     key derives: {address}\n\
                     Nothing was written. Re-copy the private key — one wrong \
                     character still produces a valid key for a different address."
                );
            }
            // A seed in the blob restores the whole derived family; one
            // without (an older export, or a wallet that never adopted a
            // seed) restores just the single key, which is what it is.
            let seed_hex = get("seed_hex");
            if !seed_hex.is_empty() && hex::decode(&seed_hex).map(|b| b.len()) != Ok(32) {
                bail!("import has a malformed master seed (expected 64 hex characters)");
            }
            let next_index = parsed
                .get("next_index")
                .and_then(|v| v.as_u64())
                .unwrap_or(0)
                .min(u64::from(u32::MAX)) as u32;
            let wf = WalletFile {
                secret_hex: hex::encode(&secret),
                public_hex: hex::encode(kp.public_bytes()),
                address: address.clone(),
                kem_public_hex: get("kem_public_hex"),
                kem_secret_hex: get("kem_secret_hex"),
                seed_hex: seed_hex.clone(),
                next_index,
                ..WalletFile::default()
            };
            fs::create_dir_all(datadir)?;
            write_wallet_file(datadir, &wf)?;
            emit_json(json!({
                "ok": true,
                "address": address,
                "seed_restored": !seed_hex.is_empty(),
                "next_index": next_index,
            }));
            if !json_mode() {
                println!("wallet imported: {address}");
                if seed_hex.is_empty() {
                    println!(
                        "(no master seed in this export — single-address wallet. \
                         `wallet init-seed` adds derivation for future addresses.)"
                    );
                } else {
                    println!("master seed restored; derived addresses resume at {next_index}");
                }
                println!("(run `blockle wallet encrypt` to protect it with a passphrase)");
            }
            Ok(())
        }
        WalletCmd::InitSeed { seed } => {
            let mut wf = read_wallet_file(datadir)?;
            let pass = passphrase();
            let bytes: [u8; 32] = match seed.as_deref() {
                Some(hexed) => {
                    let raw = hex::decode(hexed.trim())
                        .map_err(|_| anyhow!("--seed must be 64 hex characters"))?;
                    raw.as_slice().try_into().map_err(|_| {
                        anyhow!("--seed must be 32 bytes (64 hex characters), got {}", raw.len())
                    })?
                }
                None => blockle_node::walletfile::fresh_master_seed(),
            };
            wf.set_master_seed(&bytes, pass.as_deref())?;
            write_wallet_file(datadir, &wf)?;
            emit_json(json!({
                "ok": true,
                "seeded": true,
                "restored": seed.is_some(),
                // The seed itself is NOT echoed. It is spending authority for
                // every address it will ever derive, and a terminal scrollback
                // is not where that belongs — `wallet export` is the deliberate
                // way to take it out.
                "address": wf.address,
            }));
            if !json_mode() {
                println!(
                    "master seed {}. Derived addresses are available via `wallet derive`.",
                    if seed.is_some() { "restored" } else { "generated" }
                );
                println!(
                    "BACK IT UP: `wallet export` now covers every address this wallet \
                     will ever derive, not just {}.",
                    wf.address
                );
            }
            Ok(())
        }
        WalletCmd::Derive { index, count } => {
            if count == 0 || count > 1000 {
                bail!("--count must be between 1 and 1000");
            }
            let mut wf = read_wallet_file(datadir)?;
            let seed = wf.master_seed(passphrase().as_deref())?.ok_or_else(|| {
                anyhow!(
                    "this wallet has no master seed, so it cannot derive addresses.                      Run `wallet init-seed` — it adds one without touching the key                      you already have."
                )
            })?;
            let start = index.unwrap_or(wf.next_index);
            let mut out = Vec::new();
            for i in 0..count {
                let at = start.checked_add(i).ok_or_else(|| anyhow!("index overflow"))?;
                let kp = Keypair::derive(&seed, at);
                out.push(json!({"index": at, "address": encode_address(&kp.address())}));
            }
            // Only advance the counter when the caller did NOT pick an index:
            // an explicit --index is a lookup, and bumping the cursor there
            // would silently skip addresses the caller never asked for.
            if index.is_none() {
                wf.next_index = start.checked_add(count).ok_or_else(|| anyhow!("index overflow"))?;
                write_wallet_file(datadir, &wf)?;
            }
            emit_json(json!({"ok": true, "addresses": out, "next_index": wf.next_index}));
            if !json_mode() {
                for entry in &out {
                    println!(
                        "{:>6}  {}",
                        entry["index"].as_u64().unwrap_or(0),
                        entry["address"].as_str().unwrap_or("")
                    );
                }
            }
            Ok(())
        }
        WalletCmd::SignMessage { message } => {
            let kp = load_wallet(datadir)?;
            let sig = kp.sign(&message_digest(&message));
            let payload = json!({
                "p": hex::encode(kp.public_bytes()),
                "s": hex::encode(sig),
            });
            let blob = format!("{SIG_PREFIX}{}", hex::encode(payload.to_string()));
            emit_json(json!({"ok": true, "signature": blob, "address": encode_address(&kp.address())}));
            if !json_mode() {
                println!("{blob}");
            }
            Ok(())
        }
        WalletCmd::VerifyMessage { address, signature, message } => {
            let hexpart = signature
                .trim()
                .strip_prefix(SIG_PREFIX)
                .ok_or_else(|| anyhow!("signature must start with {SIG_PREFIX}"))?;
            let payload: serde_json::Value = serde_json::from_slice(&hex::decode(hexpart)?)?;
            let pubkey = hex::decode(payload.get("p").and_then(|v| v.as_str()).unwrap_or(""))?;
            let sig = hex::decode(payload.get("s").and_then(|v| v.as_str()).unwrap_or(""))?;
            let claimed = decode_address(&address).map_err(|e| anyhow!("{e}"))?;
            let valid = blockle_core::keys::pubkey_to_address(&pubkey) == claimed
                && blockle_core::keys::verify_signature(&pubkey, &message_digest(&message), &sig)
                    .is_ok();
            emit_json(json!({"ok": true, "valid": valid}));
            if !json_mode() {
                println!("{}", if valid { "VALID — signed by the key behind that address" } else { "INVALID" });
            }
            if !valid && !json_mode() {
                std::process::exit(1);
            }
            Ok(())
        }
    }
}

/// One JSON document with everything a wallet GUI needs: wallet keys and
/// balances, shielded notes, chain status, and the wallet's transaction
/// history (computed by walking the chain with a running UTXO-ownership map).
fn ui_snapshot(datadir: &Path, params: ChainParams) -> Result<()> {
    let wallet_exists = storage::wallet_path(datadir).exists();
    let chain = storage::load_chain_or_empty(datadir, params)?;
    let mempool = storage::load_mempool(datadir).unwrap_or_default();
    let p = chain.params.clone();

    let mut wallet = json!(null);
    let mut history: Vec<serde_json::Value> = vec![];
    if wallet_exists {
        let mut wf = read_wallet_file(datadir)?;
        // Plain wallets get their shielded keys on first look; encrypted
        // wallets defer until an unlock provides the passphrase.
        if wf.kem_public_hex.is_empty() && !wf.encrypted {
            let _ = load_or_create_kem(datadir);
            wf = read_wallet_file(datadir)?;
        }
        let addr = decode_address(&wf.address).map_err(|e| anyhow!("{e}"))?;
        let ek = hex::decode(&wf.kem_public_hex).unwrap_or_default();
        let notes = storage::load_notes(datadir)?;
        let mut notes_json = vec![];
        let mut zbal = 0u64;
        for (i, note) in notes.iter().enumerate() {
            let nullifier = hex_to_hash32(&note.nullifier)?;
            let commitment = hex_to_hash32(&note.commitment)?;
            let status = if chain.nullifiers.contains(&nullifier) {
                "spent"
            } else if chain.note_leaves.contains(&commitment) {
                "unspent"
            } else {
                "unconfirmed"
            };
            if status == "unspent" {
                zbal += note.value;
            }
            notes_json.push(json!({
                "index": i,
                "value": note.value,
                "value_fmt": format_amount(note.value),
                "commitment": note.commitment,
                "status": status,
            }));
        }

        let mut owned: HashMap<(Hash32, u32), u64> = HashMap::new();
        let mut walk = |tx: &Transaction, height: Option<u64>, time: Option<u32>, owned: &mut HashMap<(Hash32, u32), u64>| -> Option<serde_json::Value> {
            let txid = tx.txid();
            let mut received = 0u64;
            let mut spent = 0u64;
            let mut counterparty: Option<String> = None;
            for input in &tx.inputs {
                if let Some(v) = owned.get(&(input.prev.txid, input.prev.vout)) {
                    spent += v;
                }
            }
            for (vout, out) in tx.outputs.iter().enumerate() {
                if out.recipient == addr {
                    received += out.amount;
                    owned.insert((txid, vout as u32), out.amount);
                } else if counterparty.is_none() {
                    counterparty = Some(encode_address(&out.recipient));
                }
            }
            if received == 0 && spent == 0 {
                return None;
            }
            let kind = if tx.is_coinbase() {
                "coinbase"
            } else if tx.shielded.is_some() {
                "shielded"
            } else {
                "transfer"
            };
            let net = received as i128 - spent as i128;
            Some(json!({
                "height": height,
                "time": time,
                "txid": display_hash(&txid),
                "kind": kind,
                "net": net,
                "net_fmt": format!("{}{}", if net < 0 { "-" } else { "+" }, format_amount(net.unsigned_abs() as u64)),
                "counterparty": if net < 0 { counterparty } else { None },
                "pending": height.is_none(),
            }))
        };
        for (height, block) in chain.blocks.iter().enumerate() {
            for tx in &block.transactions {
                if let Some(e) = walk(tx, Some(height as u64), Some(block.header.time), &mut owned) {
                    history.push(e);
                }
            }
        }
        for tx in &mempool {
            if let Some(e) = walk(tx, None, None, &mut owned) {
                history.push(e);
            }
        }
        history.reverse();

        let balance = chain.balance(&addr);
        let spendable: u64 = chain
            .spendable_utxos(&addr)
            .iter()
            .map(|(_, e)| e.output.amount)
            .sum();
        let immature = balance.saturating_sub(spendable);
        wallet = json!({
            "address": encode_address(&addr),
            "zaddress": if ek.is_empty() {
                String::new()
            } else {
                format!("{ZADDR_PREFIX}{}", hex::encode(&ek))
            },
            "encrypted": wf.encrypted,
            "balance": balance,
            "balance_fmt": format_amount(balance),
            "spendable": spendable,
            "spendable_fmt": format_amount(spendable),
            "immature": immature,
            "immature_fmt": format_amount(immature),
            "coinbase_maturity": chain.params.coinbase_maturity,
            "zbalance": zbal,
            "zbalance_fmt": format_amount(zbal),
            "notes": notes_json,
        });
    }

    let tip = chain.blocks.last().map(|b| json!({
        "hash": display_hash(&b.header.hash()),
        "time": b.header.time,
    }));
    let out = json!({
        "wallet": wallet,
        "chain": {
            "name": p.name,
            "ticker": p.ticker,
            "network": if p.equihash.n == 200 { "mainnet" } else { "regtest" },
            "height": chain.height(),
            "tip": tip,
            "subsidy": p.block_subsidy(chain.blocks.len() as u64),
            "mempool": mempool.len(),
            "utxos": chain.utxos.len(),
        },
        "history": history,
    });
    println!("{}", serde_json::to_string(&out)?);
    Ok(())
}

#[cfg(test)]
mod submit_tx_tests {
    use super::*;
    use blockle_core::{OutPoint, TxInput, TxOutput};

    fn tx_spending(prev: OutPoint) -> Transaction {
        Transaction {
            version: 1,
            inputs: vec![TxInput { prev, pubkey: vec![], signature: vec![] }],
            outputs: vec![TxOutput { recipient: [9u8; 32], amount: 1 }],
            coinbase_data: vec![],
            shielded: None,
            contract: None,
        }
    }

    fn shielded_only_tx() -> Transaction {
        Transaction {
            version: 1,
            inputs: vec![],
            outputs: vec![],
            coinbase_data: vec![],
            shielded: None,
            contract: None,
        }
    }

    /// THE BUG THAT ATE TWO TRANSACTIONS, as a property.
    ///
    /// `submit_tx` now writes the transaction to the local mempool on BOTH
    /// paths, because `build_funded_tx` reads that mempool to know which of
    /// our coins are already committed. `prune_confirmed` is what keeps the
    /// file from growing forever, and it has to tell "still pending" from
    /// "already mined" by the only evidence that cannot lie: whether the
    /// inputs are still unspent on chain.
    #[test]
    fn a_pending_tx_is_kept_and_a_confirmed_one_is_dropped() {
        let mut chain = Chain::new(ChainParams::regtest());
        let unspent = OutPoint { txid: [1u8; 32], vout: 0 };
        let spent = OutPoint { txid: [2u8; 32], vout: 0 };
        // Only `unspent` is in the UTXO set — exactly the state after the
        // transaction spending `spent` confirmed.
        chain.utxos.insert(
            unspent,
            blockle_chain::UtxoEntry {
                output: TxOutput { recipient: [9u8; 32], amount: 10 },
                height: 1,
                coinbase: false,
            },
        );

        let mut mempool = vec![tx_spending(spent), tx_spending(unspent)];
        prune_confirmed(&chain, &mut mempool);

        assert_eq!(mempool.len(), 1, "the confirmed transaction must be dropped");
        assert_eq!(
            mempool[0].inputs[0].prev, unspent,
            "the still-pending one must survive: dropping it would let the next \
             send reuse a coin already committed, which is the double spend that \
             silently ate the reveal and the proof-of-validation of the \
             Intelligence pool's epoch duties"
        );
    }

    /// A transaction with no transparent inputs has nothing to test against the
    /// UTXO set, so it is kept rather than silently discarded.
    #[test]
    fn a_tx_with_no_transparent_inputs_is_kept() {
        let chain = Chain::new(ChainParams::regtest());
        let mut mempool = vec![shielded_only_tx()];
        prune_confirmed(&chain, &mut mempool);
        assert_eq!(mempool.len(), 1);
    }

    /// An empty mempool is the common case and must not panic.
    #[test]
    fn an_empty_mempool_is_fine() {
        let chain = Chain::new(ChainParams::regtest());
        let mut mempool: Vec<Transaction> = vec![];
        prune_confirmed(&chain, &mut mempool);
        assert!(mempool.is_empty());
    }
}
