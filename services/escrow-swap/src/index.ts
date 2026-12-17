#!/usr/bin/env node
// Entrypoint: load config, open the DB, start the watcher loop + HTTP server.
// Ships fail-closed with UnconfiguredChainOps — it will NOT move funds until an
// operator wires a real per-chain relayer signer (see chainops.ts / README).
import { loadConfig } from "./config";
import { openDb } from "./db";
import { EscrowEngine } from "./escrow";
import { UnconfiguredChainOps, type ChainOps } from "./chainops";
import { buildServer } from "./server";

function makeChainOps(): ChainOps {
  // Operators: return a real ChainOps here (relayer hot wallets per chain,
  // reusing exchange/custody rails). Until then, fail-closed.
  return new UnconfiguredChainOps();
}

function main(): void {
  const cfg = loadConfig();
  const db = openDb(cfg.dbPath);
  const ops = makeChainOps();
  const engine = new EscrowEngine(db, ops, cfg);

  if (ops instanceof UnconfiguredChainOps) {
    console.warn(
      "[escrow-swap] WARNING: no relayer signer configured — the service is " +
        "fail-closed and will not settle any swap. Wire a real ChainOps to go live.",
    );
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
