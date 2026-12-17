// HTTP surface. The security boundary is the INTERNAL create endpoint (shared
// secret, used by the matcher/relay to hand over a matched swap) + the on-chain
// deposits. Party-facing endpoints are status + a deposit HINT only — they never
// move money (the watcher credits from chain state regardless), so they need no
// auth. Settlement decisions depend solely on confirmed deposits + the signed
// receive/refund addresses in the matched spec.
import * as crypto from "crypto";
import express, { type Express, type Request, type Response } from "express";
import type { EscrowEngine, MatchedSwap, InstantRequest } from "./escrow";
import type { OrderBook } from "./orderbook";

const id = (p: string) => `${p}_${crypto.randomBytes(12).toString("hex")}`;

export function buildServer(engine: EscrowEngine, book: OrderBook, svcSecret: string): Express {
  const app = express();
  app.use(express.json({ limit: "64kb" }));

  app.get("/healthz", (_req, res) => res.json({ ok: true }));

  // Chains the relayer can actually settle on right now (both legs of a swap need
  // a live signer). The app reads this to only offer fundable pairs and to show a
  // clear "not available yet" instead of a bad deposit address. Public, safe.
  app.get("/chains", (_req: Request, res: Response) => {
    res.json({ chains: book.liveChains() });
  });

  // ===== P2P ORDER BOOK (wait-for-counterparty) =====

  // Maker posts an order: deposit `from` (give), receive `to` (want) at the rate
  // the maker sets. Returns the deposit instruction + expiry. Unauthenticated —
  // the on-chain deposit is the commitment.
  app.post("/orders", async (req: Request, res: Response) => {
    try {
      const b = req.body ?? {};
      for (const k of ["maker", "fromChain", "fromAsset", "giveAmount", "toChain", "toAsset", "wantAmount", "receiveTo", "refundTo"]) {
        if (!b[k]) return res.status(400).json({ error: `missing ${k}` });
      }
      const out = await book.createOrder({
        orderId: b.orderId || id("ord"),
        maker: `${b.maker}`,
        giveChain: `${b.fromChain}`,
        giveAsset: `${b.fromAsset}`,
        giveAmount: `${b.giveAmount}`,
        wantChain: `${b.toChain}`,
        wantAsset: `${b.toAsset}`,
        wantAmount: `${b.wantAmount}`,
        receiveTo: `${b.receiveTo}`,
        refundTo: `${b.refundTo}`,
        expirySec: Number(b.expirySec ?? 3600),
      });
      return res.json(out);
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  // Order book for a user swapping fromAsset→toAsset: the open orders they can
  // take (orders that GIVE toAsset and WANT fromAsset).
  app.get("/orders/for", (req: Request, res: Response) => {
    const q = req.query;
    for (const k of ["fromChain", "fromAsset", "toChain", "toAsset"]) {
      if (!q[k]) return res.status(400).json({ error: `missing ${k}` });
    }
    const orders = book.book({
      giveChain: `${q.toChain}`,
      giveAsset: `${q.toAsset}`,
      wantChain: `${q.fromChain}`,
      wantAsset: `${q.fromAsset}`,
    });
    return res.json({ orders });
  });

  // Browse ALL open orders (with timers).
  app.get("/orders/all", (req: Request, res: Response) => {
    const limit = Math.min(500, Math.max(1, Number(req.query.limit ?? 200)));
    return res.json({ orders: book.all(limit) });
  });

  app.get("/orders/:id", (req: Request, res: Response) => {
    const s = book.orderStatus(req.params.id);
    if (!s) return res.status(404).json({ error: "not found" });
    return res.json(s);
  });

  // Report the txid of a deposit the app broadcast (lets plain-RPC chains like
  // EVM settle without an indexer; the watcher still re-verifies on-chain).
  app.post("/orders/:id/deposited", (req: Request, res: Response) => {
    try {
      const txid = `${(req.body ?? {}).txid ?? ""}`;
      if (!txid) return res.status(400).json({ error: "missing txid" });
      return res.json({ applied: book.reportDeposit("order", req.params.id, txid) });
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });
  app.post("/fills/:id/deposited", (req: Request, res: Response) => {
    try {
      const txid = `${(req.body ?? {}).txid ?? ""}`;
      if (!txid) return res.status(400).json({ error: "missing txid" });
      return res.json({ applied: book.reportDeposit("fill", req.params.id, txid) });
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  // Taker fills an order (partial allowed): deposit the proportional want_asset,
  // receive the give_asset slice. Returns the taker's deposit instruction.
  app.post("/orders/:id/fill", async (req: Request, res: Response) => {
    try {
      const b = req.body ?? {};
      for (const k of ["taker", "giveAmount", "receiveTo", "refundTo"]) {
        if (!b[k]) return res.status(400).json({ error: `missing ${k}` });
      }
      const out = await book.fillOrder(req.params.id, {
        fillId: b.fillId || id("fil"),
        taker: `${b.taker}`,
        giveAmount: `${b.giveAmount}`,
        receiveTo: `${b.receiveTo}`,
        refundTo: `${b.refundTo}`,
      });
      return res.json(out);
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  // Party-facing INSTANT swap: user deposits `from`, the relayer fills `to` from
  // float at a quoted rate (price − 0.40% fee − gas). Returns the deposit
  // instruction + the quoted receive. Fail-closed on unknown chains / no price.
  // DISABLED: instant-from-float is retired in favour of the wait-for-counterparty
  // order book (hot wallets hold no float). Kept as a clear 410 so an old app build
  // can't trigger a float swap the relayer can't fill.
  app.post("/swaps/request", (_req: Request, res: Response) =>
    res.status(410).json({ error: "instant swaps are retired — use the order book (/orders)" }));

  // Matcher/relay → create a matched swap. Requires the shared secret.
  app.post("/internal/swaps", async (req: Request, res: Response) => {
    if (!svcSecret || req.header("x-escrow-secret") !== svcSecret) {
      return res.status(401).json({ error: "unauthorized" });
    }
    try {
      const m = req.body as MatchedSwap;
      if (!m?.swapId || !m.a || !m.b) return res.status(400).json({ error: "bad matched swap" });
      const r = await engine.create(m);
      // Return each side's deposit instruction so the relay can relay it onward.
      const s = engine.status(m.swapId);
      return res.json({ ...r, sides: s.sides.map(_sideInstruction) });
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  // Party status — includes the deposit instruction for each side. A party finds
  // its side by its own party address.
  app.get("/swaps/:id", (req: Request, res: Response) => {
    const s = engine.status(req.params.id);
    if (!s) return res.status(404).json({ error: "not found" });
    return res.json({
      swapId: req.params.id,
      state: s.swap.state,
      deadline: s.swap.deadline,
      sides: s.sides.map((x: any) => ({
        party: x.party,
        ..._sideInstruction(x),
        depositConfirmed: !!x.deposit_confirmed,
      })),
      payouts: s.ledger
        .filter((l: any) => l.kind === "payout")
        .map((l: any) => ({ to: l.to_addr, amount: l.amount, txid: l.txid, state: l.state })),
      refunds: s.ledger
        .filter((l: any) => l.kind === "refund")
        .map((l: any) => ({ to: l.to_addr, amount: l.amount, txid: l.txid, state: l.state })),
    });
  });

  // Deposit hint (optional; the watcher confirms on-chain regardless).
  app.post("/swaps/:id/deposited", (req: Request, res: Response) => {
    try {
      const { party, txid } = req.body ?? {};
      if (!party || !txid) return res.status(400).json({ error: "party + txid required" });
      engine.markDeposited(req.params.id, party, txid);
      return res.json({ ok: true });
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  return app;
}

function _sideInstruction(x: any) {
  return {
    idx: x.idx,
    depositChain: x.deposit_chain,
    depositAsset: x.deposit_asset,
    depositAmount: x.deposit_amount,
    depositAddress: x.deposit_address,
    memo: x.memo ?? undefined,
  };
}
