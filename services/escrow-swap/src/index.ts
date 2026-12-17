#!/usr/bin/env node
// Entrypoint: load config, open the DB, start the watcher loop + HTTP server.
// Ships fail-closed with UnconfiguredChainOps — it will NOT move funds until an
// operator wires a real per-chain relayer signer (see chainops.ts / README).
import { loadConfig } from "./config";
import { openDb } from "./db";
import { EscrowEngine } from "./escrow";
import { OrderBook } from "./orderbook";
import { HotKeyChainOps } from "./chainops";
import { buildSigners } from "./chains/registry";
import { priceFeedFromEnv } from "./price";
import { buildServer } from "./server";

function main(): void {
  const cfg = loadConfig();
  const db = openDb(cfg.dbPath);

  // HOT KEYS PER CHAIN. buildSigners() constructs one ChainSigner per chain that
  // has both a hot key (ESCROW_HOTKEY_<CHAIN> / ESCROW_HOTKEY_EVM) and an endpoint
  // (ESCROW_RPC_<CHAIN> / ESCROW_UTXO_URL_<CHAIN>). Any chain missing either is
  // left out and stays fail-closed (HotKeyChainOps refuses to send).
  const { signers, live, addresses } = buildSigners();
  const ops = new HotKeyChainOps(signers);
  const engine = new EscrowEngine(db, ops, cfg, undefined, priceFeedFromEnv());
  const book = new OrderBook(db, ops, cfg);

  if (live.length === 0) {
    console.warn(
      "[escrow-swap] WARNING: no per-chain hot-key signer configured — the service " +
        "is fail-closed and will not settle any swap. Set ESCROW_HOTKEY_* and ESCROW_RPC_*/ESCROW_UTXO_URL_*.",
    );
  } else {
    console.warn(`[escrow-swap] live hot-key signers: ${live.join(", ")}`);
    for (const c of live) console.warn(`[escrow-swap]   ${c} hot address: ${addresses[c]}`);
  }
  console.warn(
    `[escrow-swap] fee=${cfg.feeBps}bps gasMargin=${cfg.gasMarginX}x ` +
      `mainnet=${cfg.mainnetEnabled} legalReview=${cfg.legalReview.completed}`,
  );

  const tickMs = Number(process.env.ESCROW_TICK_MS || 15000);
  const timer = setInterval(() => {
    engine.tick().catch((e) => console.error("[escrow-swap] tick error", e));
    book.tick().catch((e) => console.error("[escrow-swap] orderbook tick error", e));
  }, tickMs);
  timer.unref?.();

  const app = buildServer(engine, book, cfg.svcSecret);
  const port = Number(process.env.ESCROW_PORT || 8950);
  app.listen(port, "127.0.0.1", () => {
    console.warn(`[escrow-swap] listening on 127.0.0.1:${port}`);
  });
}

main();
