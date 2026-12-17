#!/usr/bin/env node
// Entrypoint: load config, open the DB, start the watcher loop + HTTP server.
// Ships fail-closed with UnconfiguredChainOps — it will NOT move funds until an
// operator wires a real per-chain relayer signer (see chainops.ts / README).
import { loadConfig } from "./config";
import { openDb } from "./db";
import { EscrowEngine } from "./escrow";
import { HotKeyChainOps, type ChainOps, type ChainSigner } from "./chainops";
import { buildServer } from "./server";

function makeChainOps(): ChainOps {
  // HOT KEYS PER CHAIN. Register one ChainSigner per chain here, each holding
  // that chain's relayer hot key via loadHotKeyHex('<chain>') (env
  // ESCROW_HOTKEY_<CHAIN>). Any chain with no signer is fail-closed (can't move
  // funds). Example:
  //   signers.set('ethereum', new EvmHotSigner(loadHotKeyHex('ethereum'), rpcUrl));
  const signers = new Map<string, ChainSigner>();
  // (left empty until the operator wires per-chain signers — fail-closed)
  return new HotKeyChainOps(signers);
}

function main(): void {
  const cfg = loadConfig();
  const db = openDb(cfg.dbPath);
  const ops = makeChainOps();
  const engine = new EscrowEngine(db, ops, cfg);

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
    engine.tick().catch((e) => console.error("[escrow-swap] tick error", e));
  }, tickMs);
  timer.unref?.();

  const app = buildServer(engine, cfg.svcSecret);
  const port = Number(process.env.ESCROW_PORT || 8950);
  app.listen(port, "127.0.0.1", () => {
    console.warn(`[escrow-swap] listening on 127.0.0.1:${port}`);
  });
}

main();
