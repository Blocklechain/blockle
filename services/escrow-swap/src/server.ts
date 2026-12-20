// HTTP surface. The security boundary is the INTERNAL create endpoint (shared
// secret, used by the matcher/relay to hand over a matched swap) + the on-chain
// deposits. Party-facing endpoints are status + a deposit HINT only — they never
// move money (the watcher credits from chain state regardless), so they need no
// auth. Settlement decisions depend solely on confirmed deposits + the signed
// receive/refund addresses in the matched spec.
import * as crypto from "crypto";
import express, { type Express, type Request, type Response } from "express";
import type { EscrowEngine, MatchedSwap, InstantRequest } from "./escrow";
import type { OrderBook } from "./orders";

export function buildServer(engine: EscrowEngine, svcSecret: string, book?: OrderBook): Express {
  const app = express();
  app.use(express.json({ limit: "64kb" }));

  app.get("/healthz", (_req, res) => res.json({ ok: true }));

  // The chains the relayer can settle RIGHT NOW (signer registered + policy
  // permits). The app offers swap pairs only from this set; anything else is
  // fail-closed (no deposit address is ever issued), so the UI must not show it.
  app.get("/chains", (_req, res) => res.json({ chains: engine.liveChains() }));

  if (book) registerOrderBook(app, book);

  // Party-facing INSTANT swap: user deposits `from`, the relayer fills `to` from
  // float at a quoted rate (price − 0.40% fee − gas). Returns the deposit
  // instruction + the quoted receive. Fail-closed on unknown chains / no price.
  app.post("/swaps/request", async (req: Request, res: Response) => {
    try {
      const b = req.body ?? {};
      const required = ["party", "fromChain", "fromAsset", "depositAmount", "toChain", "toAsset", "receiveTo", "refundTo"];
      for (const k of required) if (!b[k]) return res.status(400).json({ error: `missing ${k}` });
      const r: InstantRequest = {
        swapId: b.swapId || `isw_${crypto.randomBytes(12).toString("hex")}`,
        party: `${b.party}`,
        fromChain: `${b.fromChain}`,
        fromAsset: `${b.fromAsset}`,
        fromDecimals: Number(b.fromDecimals ?? 18),
        depositAmount: `${b.depositAmount}`,
        toChain: `${b.toChain}`,
        toAsset: `${b.toAsset}`,
        toDecimals: Number(b.toDecimals ?? 18),
        receiveTo: `${b.receiveTo}`,
        refundTo: `${b.refundTo}`,
      };
      const q = await engine.requestInstant(r);
      return res.json(q);
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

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

// P2P ORDER-BOOK endpoints (unauthenticated: the on-chain deposit is the
// commitment, exactly like the instant path). Settlement/refunds run through the
// escrow engine's audited ledger — these endpoints only post/list/report.
function registerOrderBook(app: Express, book: OrderBook): void {
  // NOTE: /orders/for and /orders/all are registered BEFORE /orders/:id so the
  // literal paths win over the :id param route.
  app.get("/orders/for", (req: Request, res: Response) => {
    const { fromChain, fromAsset, toChain, toAsset } = req.query as Record<string, string>;
    if (!fromChain || !fromAsset || !toChain || !toAsset) {
      return res.status(400).json({ error: "fromChain, fromAsset, toChain, toAsset required" });
    }
    return res.json({ orders: book.ordersFor({ fromChain, fromAsset, toChain, toAsset }) });
  });

  app.get("/orders/all", (req: Request, res: Response) => {
    const limit = Number((req.query.limit as string) ?? "200");
    return res.json({ orders: book.ordersAll(Number.isFinite(limit) ? limit : 200) });
  });

  app.post("/orders", async (req: Request, res: Response) => {
    try {
      const b = req.body ?? {};
      const required = ["maker", "fromChain", "fromAsset", "giveAmount", "toChain", "toAsset", "wantAmount", "receiveTo", "refundTo"];
      for (const k of required) if (!b[k]) return res.status(400).json({ error: `missing ${k}` });
      const r = await book.createOrder({
        maker: `${b.maker}`,
        fromChain: `${b.fromChain}`,
        fromAsset: `${b.fromAsset}`,
        giveAmount: `${b.giveAmount}`,
        toChain: `${b.toChain}`,
        toAsset: `${b.toAsset}`,
        wantAmount: `${b.wantAmount}`,
        receiveTo: `${b.receiveTo}`,
        refundTo: `${b.refundTo}`,
        expirySec: Number(b.expirySec ?? 3600),
      });
      return res.json(r);
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  app.post("/orders/:id/fill", async (req: Request, res: Response) => {
    try {
      const b = req.body ?? {};
      for (const k of ["taker", "giveAmount", "receiveTo", "refundTo"]) {
        if (!b[k]) return res.status(400).json({ error: `missing ${k}` });
      }
      const r = await book.fillOrder(req.params.id, {
        taker: `${b.taker}`,
        giveAmount: `${b.giveAmount}`,
        receiveTo: `${b.receiveTo}`,
        refundTo: `${b.refundTo}`,
      });
      return res.json(r);
    } catch (e) {
      return res.status(400).json({ error: String((e as Error).message ?? e) });
    }
  });

  app.post("/orders/:id/deposited", (req: Request, res: Response) => {
    const txid = (req.body ?? {}).txid;
    if (!txid) return res.status(400).json({ error: "txid required" });
    return res.json(book.reportOrderDeposit(req.params.id, `${txid}`));
  });

  app.post("/fills/:id/deposited", (req: Request, res: Response) => {
    const txid = (req.body ?? {}).txid;
    if (!txid) return res.status(400).json({ error: "txid required" });
    return res.json(book.reportFillDeposit(req.params.id, `${txid}`));
  });

  app.get("/orders/:id", (req: Request, res: Response) => {
    const s = book.orderStatus(req.params.id);
    if (!s) return res.status(404).json({ error: "not found" });
    return res.json(s);
  });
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
