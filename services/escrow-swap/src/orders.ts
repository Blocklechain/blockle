// P2P ORDER BOOK over the custodial escrow engine.
//
// A maker posts an order (GIVES give_asset, WANTS want_asset) and deposits
// give_amount to a relayer address. Once that deposit confirms the order is
// advertised. A taker FILLS it by depositing want_amount; the fill creates a
// matched swap in the engine (swapId = orderId) which then settles both legs
// (each party receives the other's deposit minus the 0.40% fee + gas) and
// refunds a no-show. If an order expires funded-but-unfilled the maker is
// refunded. No new money-movement code lives here: settlement and every refund
// go through EscrowEngine's audited, idempotent, daily-capped ledger path.
//
// v1 is FULL-FILL ONLY (a taker must give exactly the order's want_amount);
// partial fills + give_remaining accounting are a later increment.
import * as crypto from "crypto";
import type { DB } from "./db";
import type { ChainOps } from "./chainops";
import { type EscrowConfig, mayMoveFunds } from "./config";
import type { EscrowEngine } from "./escrow";

export interface CreateOrderReq {
  maker: string;
  fromChain: string;
  fromAsset: string;
  giveAmount: string;
  toChain: string;
  toAsset: string;
  wantAmount: string;
  receiveTo: string; // maker payout addr, on toChain
  refundTo: string; // maker refund addr, on fromChain
  expirySec: number;
}

export interface FillReq {
  taker: string;
  giveAmount: string; // the asset the TAKER gives = the order's want_asset
  receiveTo: string; // taker payout addr, on the order's give chain
  refundTo: string; // taker refund addr, on the order's want chain
}

const MIN_EXPIRY = 3600; // 1h
const MAX_EXPIRY = 604800; // 7d

export class OrderBook {
  constructor(
    private db: DB,
    private ops: ChainOps,
    private cfg: EscrowConfig,
    private engine: EscrowEngine,
    private now: () => number = () => Math.floor(Date.now() / 1000),
  ) {}

  private bigOrThrow(v: string, what: string): bigint {
    let b: bigint;
    try {
      b = BigInt(v);
    } catch {
      throw new Error(`invalid ${what}`);
    }
    if (b <= 0n) throw new Error(`${what} must be positive`);
    return b;
  }

  /** Maker posts an order and gets the deposit instruction for give_amount. The
   *  deposit address is side a (idx 0) of the FUTURE swap (swapId = orderId), so
   *  when a taker fills, engine.create() watches the very address the maker
   *  deposits to now. */
  async createOrder(r: CreateOrderReq): Promise<{
    orderId: string;
    depositAddress: string;
    giveAmount: string;
    wantAmount: string;
    expiry: number;
    memo?: string;
  }> {
    if (!r.maker || !r.receiveTo || !r.refundTo) throw new Error("missing maker/receiveTo/refundTo");
    for (const c of [r.fromChain, r.toChain]) {
      if (!mayMoveFunds(this.cfg, c)) throw new Error(`chain not permitted: ${c}`);
    }
    this.bigOrThrow(r.giveAmount, "giveAmount");
    this.bigOrThrow(r.wantAmount, "wantAmount");

    const orderId = `ord_${crypto.randomBytes(12).toString("hex")}`;
    const created = this.now();
    const expiry = created + Math.max(MIN_EXPIRY, Math.min(MAX_EXPIRY, Math.floor(r.expirySec || 0)));
    const dep = await this.ops.depositAddress(r.fromChain, orderId, 0);
    this.db
      .prepare(
        `INSERT INTO orders
         (id, maker, give_chain, give_asset, give_amount, give_remaining,
          want_chain, want_asset, want_amount, receive_to, refund_to,
          deposit_address, memo, created, expiry, funded, state)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0,'open')`,
      )
      .run(
        orderId, r.maker, r.fromChain, r.fromAsset, r.giveAmount, r.giveAmount,
        r.toChain, r.toAsset, r.wantAmount, r.receiveTo, r.refundTo,
        dep.address, dep.memo ?? null, created, expiry,
      );
    return {
      orderId,
      depositAddress: dep.address,
      giveAmount: r.giveAmount,
      wantAmount: r.wantAmount,
      expiry,
      memo: dep.memo,
    };
  }

  /** Taker fills an open, funded order. Creates the matched swap (id = orderId)
   *  and returns the taker's deposit instruction. The engine settles once the
   *  taker's deposit confirms (the maker's already has). */
  async fillOrder(orderId: string, f: FillReq): Promise<{
    fillId: string;
    depositAddress: string;
    depositAmount: string;
    depositAsset: string;
    receiveAmount: string;
    receiveAsset: string;
    expiry: number;
    memo?: string;
  }> {
    if (!f.taker || !f.receiveTo || !f.refundTo) throw new Error("missing taker/receiveTo/refundTo");
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(orderId) as any;
    if (!o) throw new Error("no such order");
    if (o.state !== "open") throw new Error(`order not open (${o.state})`);
    if (!o.funded) throw new Error("order not funded yet (maker deposit unconfirmed)");
    if (this.now() >= o.expiry) throw new Error("order expired");
    // v1: full-fill only — the taker must give exactly the order's want_amount.
    if (this.bigOrThrow(f.giveAmount, "giveAmount") !== BigInt(o.want_amount)) {
      throw new Error("partial fills not supported yet — give exactly wantAmount");
    }

    // side a = maker (already deposited to o.deposit_address = the idx-0 address
    // for swapId=orderId); side b = taker.
    await this.engine.create({
      swapId: orderId,
      a: {
        party: o.maker,
        depositChain: o.give_chain,
        depositAsset: o.give_asset,
        depositAmount: o.give_amount,
        payoutTo: o.receive_to,
        refundTo: o.refund_to,
      },
      b: {
        party: f.taker,
        depositChain: o.want_chain,
        depositAsset: o.want_asset,
        depositAmount: o.want_amount,
        payoutTo: f.receiveTo,
        refundTo: f.refundTo,
      },
    });
    const st = this.engine.status(orderId);
    const bSide = st.sides.find((s: any) => s.idx === 1);
    this.db
      .prepare("UPDATE orders SET state='matched', fill_id=?, taker=?, give_remaining='0' WHERE id=?")
      .run(orderId, f.taker, orderId);
    return {
      fillId: orderId,
      depositAddress: bSide.deposit_address,
      depositAmount: o.want_amount,
      depositAsset: o.want_asset,
      receiveAmount: o.give_amount,
      receiveAsset: o.give_asset,
      expiry: st.swap.deadline,
      memo: bSide.memo ?? undefined,
    };
  }

  /** Advance open orders: confirm the maker deposit (→ advertisable), and at
   *  expiry refund a funded-but-unfilled maker or expire an unfunded order.
   *  Matched orders are driven by EscrowEngine.tick(). Call on the same timer. */
  async tick(): Promise<void> {
    const open = this.db.prepare("SELECT * FROM orders WHERE state='open' OR state='refunding'").all() as any[];
    const nowSec = this.now();
    for (const o of open) {
      try {
        if (o.state === "open" && !o.funded) {
          const policy = this.cfg.chains[o.give_chain];
          const st = await this.ops.depositStatus(o.give_chain, {
            address: o.deposit_address,
            memo: o.memo ?? undefined,
            txid: o.deposit_txid ?? undefined,
            amountExpected: o.give_amount,
            sinceTs: o.created,
          });
          const need = policy?.confirmations ?? Number.MAX_SAFE_INTEGER;
          if (st.confirmations >= need && BigInt(st.amountBaseUnits) >= BigInt(o.give_amount)) {
            this.db.prepare("UPDATE orders SET funded=1 WHERE id=?").run(o.id);
            o.funded = 1;
          }
        }
        if (nowSec >= o.expiry && o.state !== "matched") {
          if (o.funded) {
            if (o.state === "open") this.db.prepare("UPDATE orders SET state='refunding' WHERE id=?").run(o.id);
            await this.engine.refundStandalone(`ord:${o.id}`, {
              chain: o.give_chain,
              asset: o.give_asset,
              depositAmount: o.give_amount,
              refundTo: o.refund_to,
            });
            const row = this.db.prepare("SELECT state FROM ledger WHERE id=?").get(`refund:ord:${o.id}:0`) as
              | { state: string }
              | undefined;
            if (row?.state === "sent") this.db.prepare("UPDATE orders SET state='refunded' WHERE id=?").run(o.id);
          } else {
            this.db.prepare("UPDATE orders SET state='expired' WHERE id=?").run(o.id);
          }
        }
      } catch {
        /* a transient tick failure leaves the order as-is for the next tick */
      }
    }
  }

  private entry(o: any, nowSec: number) {
    return {
      orderId: o.id,
      giveChain: o.give_chain,
      giveAsset: o.give_asset,
      giveRemaining: o.give_remaining,
      giveTotal: o.give_amount,
      wantChain: o.want_chain,
      wantAsset: o.want_asset,
      wantTotal: o.want_amount,
      secsLeft: Math.max(0, o.expiry - nowSec),
    };
  }

  /** Open, funded, unexpired orders a taker swapping fromAsset→toAsset can take:
   *  they GIVE toAsset (what the taker wants) and WANT fromAsset (what the taker
   *  gives). */
  ordersFor(q: { fromChain: string; fromAsset: string; toChain: string; toAsset: string }) {
    const nowSec = this.now();
    const rows = this.db
      .prepare(
        `SELECT * FROM orders WHERE state='open' AND funded=1 AND expiry>?
         AND give_chain=? AND give_asset=? AND want_chain=? AND want_asset=?
         ORDER BY created DESC`,
      )
      .all(nowSec, q.toChain, q.toAsset, q.fromChain, q.fromAsset) as any[];
    return rows.map((o) => this.entry(o, nowSec));
  }

  ordersAll(limit = 200) {
    const nowSec = this.now();
    const rows = this.db
      .prepare("SELECT * FROM orders WHERE state='open' AND funded=1 AND expiry>? ORDER BY created DESC LIMIT ?")
      .all(nowSec, Math.max(1, Math.min(limit, 500))) as any[];
    return rows.map((o) => this.entry(o, nowSec));
  }

  orderStatus(orderId: string): any {
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(orderId) as any;
    if (!o) return null;
    const swap = o.state === "matched" ? this.engine.status(orderId) : null;
    return {
      orderId,
      state: o.state,
      funded: !!o.funded,
      giveChain: o.give_chain,
      giveAsset: o.give_asset,
      giveAmount: o.give_amount,
      wantChain: o.want_chain,
      wantAsset: o.want_asset,
      wantAmount: o.want_amount,
      expiry: o.expiry,
      swapState: swap?.swap?.state ?? null,
      payouts: swap
        ? swap.ledger
            .filter((l: any) => l.kind === "payout")
            .map((l: any) => ({ to: l.to_addr, amount: l.amount, txid: l.txid, state: l.state }))
        : [],
    };
  }

  /** Maker-reported deposit hint (the watcher confirms on-chain regardless). */
  reportOrderDeposit(orderId: string, txid: string): { applied: boolean } {
    const o = this.db.prepare("SELECT id FROM orders WHERE id=?").get(orderId);
    if (!o) return { applied: false };
    this.db.prepare("UPDATE orders SET deposit_txid=? WHERE id=?").run(txid, orderId);
    return { applied: true };
  }

  /** Taker-reported fill deposit hint → forwarded to the matched swap's watcher. */
  reportFillDeposit(fillId: string, txid: string): { applied: boolean } {
    const o = this.db.prepare("SELECT taker FROM orders WHERE id=?").get(fillId) as { taker?: string } | undefined;
    if (!o?.taker) return { applied: false };
    try {
      this.engine.markDeposited(fillId, o.taker, txid);
      return { applied: true };
    } catch {
      return { applied: false };
    }
  }
}
