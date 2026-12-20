#!/usr/bin/env node
// Entrypoint: load config, open the DB, start the watcher loop + HTTP server.
// Ships fail-closed with UnconfiguredChainOps — it will NOT move funds until an
// operator wires a real per-chain relayer signer (see chainops.ts / README).
import { loadConfig } from "./config";
import { openDb } from "./db";
import { EscrowEngine } from "./escrow";
import { HotKeyChainOps, type ChainOps, type ChainSigner } from "./chainops";
import { blockChainEnv, makeBlockHotSigner } from "./chains/block";
import { kaspaChainEnv, makeKaspaHotSigner } from "./chains/kaspa";
import { zkasChainEnv, makeZkasHotSigner } from "./chains/zkas";
import { OrderBook } from "./orders";
import { buildServer } from "./server";

function makeChainOps(): ChainOps {
  // HOT KEYS PER CHAIN. Register one ChainSigner per chain here, each holding
  // that chain's relayer hot key via loadHotKeyHex('<chain>') (env
  // ESCROW_HOTKEY_<CHAIN>). Any chain with no signer is fail-closed (can't move
  // funds). Example:
  //   signers.set('ethereum', new EvmHotSigner(loadHotKeyHex('ethereum'), rpcUrl));
  const signers = new Map<string, ChainSigner>();

  // BLOCK relayer leg — LIVE only when ESCROW_HOTKEY_BLOCK (a usable ML-DSA key
  // pair) AND ESCROW_NODE_BLOCK are BOTH set; otherwise left out (fail-closed).
  // The key is read inside chains/block and NEVER logged. The in-repo SDK (sdk/)
  // must be built; if it isn't we warn and leave BLOCK out rather than run
  // key-less.
  const blockEnv = blockChainEnv(process.env);
  if (blockEnv) {
    try {
      signers.set("block", makeBlockHotSigner(blockEnv, { siteUrl: process.env.ESCROW_SITE_BLOCK }));
    } catch (e) {
      // Never interpolate blockEnv (holds the key) into the log.
      console.warn(`[escrow-swap] BLOCK signer not enabled: ${(e as Error).message}`);
    }
  }

  // KASPA relayer leg — LIVE only with ESCROW_HOTKEY_KASPA (32-byte secp256k1)
  // + ESCROW_NODE_KASPA (REST indexer) + the kaspa-wasm adapter installed. The
  // key is read inside chains/kaspa and NEVER logged.
  const kaspaEnv = kaspaChainEnv(process.env);
  if (kaspaEnv) {
    try {
      signers.set("kaspa", makeKaspaHotSigner(kaspaEnv));
    } catch (e) {
      console.warn(`[escrow-swap] KASPA signer not enabled: ${(e as Error).message}`);
    }
  }

  // ZKAS relayer leg — LIVE only with ESCROW_WALLETD_ZKAS pointing at a loopback
  // zkas-walletd (which holds the shielded seed; this process never sees it).
  const zkasEnv = zkasChainEnv(process.env);
  if (zkasEnv) {
    try {
      signers.set("zkas", makeZkasHotSigner(zkasEnv));
    } catch (e) {
      console.warn(`[escrow-swap] ZKAS signer not enabled: ${(e as Error).message}`);
    }
  }

  return new HotKeyChainOps(signers);
}

function main(): void {
  const cfg = loadConfig();
  const db = openDb(cfg.dbPath);
  const ops = makeChainOps();
  const engine = new EscrowEngine(db, ops, cfg);
  const book = new OrderBook(db, ops, cfg, engine);

  const configured = ops instanceof HotKeyChainOps ? ops.configuredChains() : [];
  if (configured.length === 0) {
    console.warn(
      "[escrow-swap] WARNING: no per-chain hot-key signer registered — the service " +
        "is fail-closed and will not settle any swap. Register signers in makeChainOps().",
    );
  } else {
    console.warn(`[escrow-swap] hot-key signers: ${configured.join(", ")}`);
  }
  console.warn(
    `[escrow-swap] fee=${cfg.feeBps}bps gasMargin=${cfg.gasMarginX}x ` +
      `mainnet=${cfg.mainnetEnabled} legalReview=${cfg.legalReview.completed}`,
  );

  const tickMs = Number(process.env.ESCROW_TICK_MS || 15000);
  const timer = setInterval(() => {
    engine
      .tick()
      .then(() => book.tick())
      .catch((e) => console.error("[escrow-swap] tick error", e));
  }, tickMs);
  timer.unref?.();

  const app = buildServer(engine, cfg.svcSecret, book);
  const port = Number(process.env.ESCROW_PORT || 8950);
  app.listen(port, "127.0.0.1", () => {
    console.warn(`[escrow-swap] listening on 127.0.0.1:${port}`);
  });
}

main();
