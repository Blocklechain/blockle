// P2P ORDER BOOK — the wait-for-counterparty swap model (zero float; the relayer
// hot wallets only ever hold in-flight deposits). A MAKER posts an order and
// deposits give_total of give_asset; the order sits in the book until TAKERS fill
// it (fully or in parts). Each taker deposits the proportional want_asset and, as
// soon as THAT deposit confirms (the maker's give is already escrowed), the
// relayer pays the taker their give chunk and the maker the want — minus the fee
// (taken only on a successful fill) + a gas pass-through. On expiry (1h..7d,
// maker-chosen) the unfilled remainder is refunded to the maker (amount - gas, no
// fee). Partial fills reserve against give_remaining so an order can't be
// over-sold; a fill that isn't paid by its deadline releases its reservation.
//
// Reuses the idempotent write-before-send ledger, daily caps, per-chain
// confirmations and the mainnet gate — every money movement is deduped by a
// deterministic ledger id, so a crash/retry can never double-pay.
import type { DB } from "./db";
import type { ChainOps } from "./chainops";
import { computePayout } from "./payout";
import { type EscrowConfig, mayMoveFunds } from "./config";

export const MIN_EXPIRY_SEC = 3600; // 1 hour
export const MAX_EXPIRY_SEC = 7 * 86400; // 7 days

export function clampExpiry(sec: number): number {
  if (!Number.isFinite(sec)) return MIN_EXPIRY_SEC;
  return Math.min(MAX_EXPIRY_SEC, Math.max(MIN_EXPIRY_SEC, Math.floor(sec)));
}

export interface CreateOrderRequest {
  orderId: string;
  maker: string;
  giveChain: string;
  giveAsset: string;
  giveAmount: string; // base units the maker deposits
  wantChain: string;
  wantAsset: string;
  wantAmount: string; // base units wanted for the whole giveAmount (sets the rate)
  receiveTo: string; // maker receives want_asset here
  refundTo: string; // maker's give_asset refund
  expirySec: number;
}

export interface FillRequest {
  fillId: string;
  taker: string;
  giveAmount: string; // how much of the order's give the taker takes (<= remaining)
  receiveTo: string; // taker receives give_asset here
  refundTo: string; // taker's want_asset refund
}

export type NowFn = () => number;

/** want for a given slice of give, at the order's rate, rounded UP (the taker
 *  never underpays the maker). */
export function wantForGive(giveSlice: bigint, giveTotal: bigint, wantTotal: bigint): bigint {
  if (giveTotal <= 0n) throw new Error("bad order: give_total");
  return (giveSlice * wantTotal + giveTotal - 1n) / giveTotal; // ceil
}

export class OrderBook {
  constructor(
    private db: DB,
    private ops: ChainOps,
    private cfg: EscrowConfig,
    private now: NowFn = () => Math.floor(Date.now() / 1000),
  ) {}

  private audit(ref: string | null, event: string, detail?: unknown): void {
    this.db
      .prepare("INSERT INTO audit (ts, swap_id, event, detail) VALUES (?,?,?,?)")
      .run(this.now(), ref, event, detail === undefined ? null : JSON.stringify(detail));
  }
  private handled(ledgerId: string): boolean {
    return !!this.db.prepare("SELECT id FROM ledger WHERE id=?").get(ledgerId);
  }
  private reserveDaily(chain: string, amount: bigint): boolean {
    const cap = BigInt(this.cfg.chains[chain]?.dailyCapBaseUnits ?? "0");
    const day = new Date(this.now() * 1000).toISOString().slice(0, 10);
    const row = this.db.prepare("SELECT total FROM daily_payout WHERE day=? AND chain=?").get(day, chain) as
      | { total: string }
      | undefined;
    const used = BigInt(row?.total ?? "0");
    if (used + amount > cap) return false;
    this.db
      .prepare(
        `INSERT INTO daily_payout (day, chain, total) VALUES (?,?,?)
         ON CONFLICT(day, chain) DO UPDATE SET total=?`,
      )
      .run(day, chain, (used + amount).toString(), (used + amount).toString());
    return true;
  }

  // ---- maker: create an order --------------------------------------------
  async createOrder(r: CreateOrderRequest): Promise<{ orderId: string; depositAddress: string; memo?: string; giveAmount: string; wantAmount: string; expiry: number }> {
    if (this.db.prepare("SELECT id FROM orders WHERE id=?").get(r.orderId)) {
      throw new Error(`order ${r.orderId} already exists`);
    }
    if (!mayMoveFunds(this.cfg, r.giveChain)) throw new Error(`chain not permitted: ${r.giveChain}`);
    if (!mayMoveFunds(this.cfg, r.wantChain)) throw new Error(`chain not permitted: ${r.wantChain}`);
    if (r.giveChain === r.wantChain && r.giveAsset === r.wantAsset) throw new Error("give and want are the same asset");
    const give = BigInt(r.giveAmount);
    const want = BigInt(r.wantAmount);
    if (give <= 0n || want <= 0n) throw new Error("amounts must be positive");
    // Need a fee-sweep target on BOTH chains (fee is taken on each payout leg).
    if (this.cfg.feeBps > 0 && (!this.cfg.treasury[r.giveChain] || !this.cfg.treasury[r.wantChain])) {
      throw new Error("no treasury configured for one of the chains");
    }
    const created = this.now();
    const expiry = created + clampExpiry(r.expirySec);
    const dep = await this.ops.depositAddress(r.giveChain, r.orderId, 0);
    this.db
      .prepare(
        `INSERT INTO orders
         (id, maker, give_chain, give_asset, give_total, give_remaining, want_chain, want_asset,
          want_total, deposit_address, memo, receive_to, refund_to, state, created, expiry)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?, 'pending_deposit', ?, ?)`,
      )
      .run(r.orderId, r.maker, r.giveChain, r.giveAsset, give.toString(), give.toString(), r.wantChain,
        r.wantAsset, want.toString(), dep.address, dep.memo ?? null, r.receiveTo, r.refundTo, created, expiry);
    this.audit(r.orderId, "order_created", { give: give.toString(), want: want.toString(), expiry });
    return { orderId: r.orderId, depositAddress: dep.address, memo: dep.memo, giveAmount: give.toString(), wantAmount: want.toString(), expiry };
  }

  // ---- taker: fill (fully or partially) ----------------------------------
  async fillOrder(orderId: string, r: FillRequest): Promise<{ fillId: string; depositAddress: string; memo?: string; depositAmount: string; depositAsset: string; receiveAmount: string; receiveAsset: string; expiry: number }> {
    if (this.db.prepare("SELECT id FROM fills WHERE id=?").get(r.fillId)) throw new Error(`fill ${r.fillId} already exists`);
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(orderId) as any;
    if (!o) throw new Error("no such order");
    if (o.state !== "open") throw new Error(`order not open (${o.state})`);
    const now = this.now();
    if (now >= o.expiry) throw new Error("order expired");
    const give = BigInt(r.giveAmount);
    const remaining = BigInt(o.give_remaining);
    if (give <= 0n) throw new Error("fill amount must be positive");
    if (give > remaining) throw new Error(`fill exceeds remaining (${remaining.toString()})`);
    const want = wantForGive(give, BigInt(o.give_total), BigInt(o.want_total));
    const dep = await this.ops.depositAddress(o.want_chain, r.fillId, 0);
    // Deposit window: the taker's own deadline, never past the order's expiry.
    const expiry = Math.min(o.expiry, now + this.cfg.depositDeadlineSec);
    const tx = this.db.transaction(() => {
      // RESERVE against the order so it can't be over-sold.
      this.db.prepare("UPDATE orders SET give_remaining=? WHERE id=?").run((remaining - give).toString(), orderId);
      this.db
        .prepare(
          `INSERT INTO fills
           (id, order_id, taker, give_amount, want_amount, deposit_address, memo, receive_to, refund_to, state, created, expiry)
           VALUES (?,?,?,?,?,?,?,?,?, 'pending_deposit', ?, ?)`,
        )
        .run(r.fillId, orderId, r.taker, give.toString(), want.toString(), dep.address, dep.memo ?? null, r.receiveTo, r.refundTo, now, expiry);
    });
    tx();
    this.audit(orderId, "fill_opened", { fillId: r.fillId, give: give.toString(), want: want.toString() });
    return {
      fillId: r.fillId,
      depositAddress: dep.address,
      memo: dep.memo,
      depositAmount: want.toString(),
      depositAsset: o.want_asset,
      receiveAmount: give.toString(),
      receiveAsset: o.give_asset,
      expiry,
    };
  }

  // ---- deposit txid report (plain-RPC chains, e.g. EVM) -------------------
  /// Record the txid of a deposit the app broadcast, so the watcher can verify it
  /// by txid on a plain RPC (EVM native transfers aren't listable without an
  /// indexer). WRITE-ONCE: only sets it while the row is still awaiting its
  /// deposit and has none recorded — a second report can't overwrite or cross-
  /// credit. The watcher still re-verifies on-chain (to-address, amount, confs),
  /// so a wrong/forged txid can never credit anyone.
  reportDeposit(kind: "order" | "fill", id: string, txid: string): boolean {
    const tbl = kind === "order" ? "orders" : "fills";
    const row = this.db.prepare(`SELECT state, deposit_txid FROM ${tbl} WHERE id=?`).get(id) as
      | { state: string; deposit_txid: string | null }
      | undefined;
    if (!row) throw new Error("not found");
    if (row.state !== "pending_deposit") throw new Error(`deposit already resolved (${row.state})`);
    const res = this.db
      .prepare(`UPDATE ${tbl} SET deposit_txid=? WHERE id=? AND deposit_txid IS NULL`)
      .run(txid, id);
    this.audit(id, "deposit_reported", { kind, txid, applied: res.changes > 0 });
    return res.changes > 0;
  }

  // ---- public reads -------------------------------------------------------
  private orderView(o: any): any {
    return {
      orderId: o.id,
      giveChain: o.give_chain,
      giveAsset: o.give_asset,
      giveRemaining: o.give_remaining,
      giveTotal: o.give_total,
      wantChain: o.want_chain,
      wantAsset: o.want_asset,
      wantTotal: o.want_total,
      rate: o.want_total + "/" + o.give_total,
      expiry: o.expiry,
      secsLeft: Math.max(0, o.expiry - this.now()),
      state: o.state,
    };
  }

  /** Open orders giving [giveAsset]@[giveChain] for [wantAsset]@[wantChain] — i.e.
   *  what a user wanting to swap wantAsset→giveAsset can take. */
  book(q: { giveChain: string; giveAsset: string; wantChain: string; wantAsset: string }): any[] {
    const rows = this.db
      .prepare(
        `SELECT * FROM orders WHERE state='open' AND give_remaining != '0'
           AND give_chain=? AND give_asset=? AND want_chain=? AND want_asset=? AND expiry > ?
         ORDER BY created ASC`,
      )
      .all(q.giveChain, q.giveAsset, q.wantChain, q.wantAsset, this.now()) as any[];
    return rows.map((o) => this.orderView(o));
  }

  /** All currently-open orders (browse) with their timers, newest first. */
  all(limit = 200): any[] {
    const rows = this.db
      .prepare("SELECT * FROM orders WHERE state='open' AND give_remaining != '0' AND expiry > ? ORDER BY created DESC LIMIT ?")
      .all(this.now(), limit) as any[];
    return rows.map((o) => this.orderView(o));
  }

  orderStatus(orderId: string): any {
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(orderId) as any;
    if (!o) return null;
    const fills = this.db.prepare("SELECT * FROM fills WHERE order_id=? ORDER BY created").all(orderId) as any[];
    return {
      ...this.orderView(o),
      maker: o.maker,
      depositAddress: o.deposit_address,
      memo: o.memo ?? undefined,
      depositConfirmed: !!o.deposit_confirmed,
      fills: fills.map((f) => ({
        fillId: f.id,
        giveAmount: f.give_amount,
        wantAmount: f.want_amount,
        state: f.state,
        secsLeft: Math.max(0, f.expiry - this.now()),
      })),
    };
  }

  // ---- watcher ------------------------------------------------------------
  async tick(): Promise<void> {
    const orders = this.db
      .prepare("SELECT id FROM orders WHERE state IN ('pending_deposit','open','expiring')")
      .all() as { id: string }[];
    for (const { id } of orders) {
      try {
        await this.tickOrder(id);
      } catch (e) {
        this.audit(id, "order_tick_error", String((e as Error).message ?? e));
      }
    }
    const fills = this.db
      .prepare("SELECT id FROM fills WHERE state IN ('pending_deposit','settling')")
      .all() as { id: string }[];
    for (const { id } of fills) {
      try {
        await this.tickFill(id);
      } catch (e) {
        this.audit(id, "fill_tick_error", String((e as Error).message ?? e));
      }
    }
  }

  private async confirmDeposit(
    chain: string,
    row: { deposit_address: string; memo?: string | null; deposit_txid?: string | null; asset: string; amount: string; created: number; id: string; table: "orders" | "fills" },
  ): Promise<boolean> {
    // Txids already claimed at this hot address (addresses are per-chain, so
    // matching by address alone is sufficient to dedup across orders + fills).
    const exclude = (
      this.db
        .prepare(
          `SELECT deposit_txid AS t FROM orders WHERE deposit_address=? AND deposit_txid IS NOT NULL AND id!=?
           UNION SELECT deposit_txid AS t FROM fills WHERE deposit_address=? AND deposit_txid IS NOT NULL AND id!=?`,
        )
        .all(row.deposit_address, row.id, row.deposit_address, row.id) as { t: string }[]
    ).map((r) => r.t);
    const st = await this.ops.depositStatus(chain, {
      address: row.deposit_address,
      memo: row.memo ?? undefined,
      txid: row.deposit_txid ?? undefined,
      asset: row.asset,
      amountExpected: row.amount,
      sinceTs: row.created,
      excludeTxids: exclude,
    });
    const need = this.cfg.chains[chain]?.confirmations ?? Number.MAX_SAFE_INTEGER;
    const enough = st.confirmations >= need && BigInt(st.amountBaseUnits) >= BigInt(row.amount);
    const tbl = row.table;
    if (enough) {
      const matched = row.deposit_txid ?? st.txid ?? null;
      this.db.prepare(`UPDATE ${tbl} SET deposit_confirmed=1, deposit_txid=? WHERE id=?`).run(matched, row.id);
      return true;
    }
    if (!row.deposit_txid && st.txid && st.confirmations >= 1) {
      this.db.prepare(`UPDATE ${tbl} SET deposit_txid=? WHERE id=?`).run(st.txid, row.id);
    }
    return false;
  }

  private async tickOrder(orderId: string): Promise<void> {
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(orderId) as any;
    if (!o) return;
    const now = this.now();

    if (o.state === "pending_deposit") {
      const ok = await this.confirmDeposit(o.give_chain, {
        deposit_address: o.deposit_address, memo: o.memo, deposit_txid: o.deposit_txid,
        asset: o.give_asset, amount: o.give_total, created: o.created, id: o.id, table: "orders",
      });
      if (ok) {
        this.db.prepare("UPDATE orders SET state='open' WHERE id=?").run(orderId);
        this.audit(orderId, "order_open");
      } else if (now >= Math.min(o.created + this.cfg.depositDeadlineSec, o.expiry)) {
        this.db.prepare("UPDATE orders SET state='cancelled' WHERE id=?").run(orderId);
        this.audit(orderId, "order_cancelled_no_deposit");
      }
      return;
    }

    // open/expiring → once past expiry, refund the unreserved remainder to the
    // maker (minus gas, NO fee). In-flight fills settle/expire on their own.
    if (now >= o.expiry) {
      if (o.state === "open") {
        this.db.prepare("UPDATE orders SET state='expiring' WHERE id=?").run(orderId);
      }
      const remaining = BigInt(o.give_remaining);
      if (remaining > 0n) {
        const refunded = await this.refundGive(orderId, `orefund:${orderId}:main`, o.give_chain, o.give_asset, remaining, o.refund_to);
        if (refunded) {
          this.db.prepare("UPDATE orders SET give_remaining='0' WHERE id=?").run(orderId);
          o.give_remaining = "0";
        }
      }
      // Done when nothing is reserved and no fill is still pending.
      const pending = this.db
        .prepare("SELECT COUNT(*) c FROM fills WHERE order_id=? AND state IN ('pending_deposit','settling')")
        .get(orderId) as { c: number };
      if (BigInt(o.give_remaining) === 0n && pending.c === 0) {
        this.db.prepare("UPDATE orders SET state='refunded' WHERE id=?").run(orderId);
        this.audit(orderId, "order_closed");
      }
    }
  }

  private async tickFill(fillId: string): Promise<void> {
    const f = this.db.prepare("SELECT * FROM fills WHERE id=?").get(fillId) as any;
    if (!f) return;
    const o = this.db.prepare("SELECT * FROM orders WHERE id=?").get(f.order_id) as any;
    if (!o) return;
    const now = this.now();

    if (f.state === "pending_deposit") {
      const ok = await this.confirmDeposit(o.want_chain, {
        deposit_address: f.deposit_address, memo: f.memo, deposit_txid: f.deposit_txid,
        asset: o.want_asset, amount: f.want_amount, created: f.created, id: f.id, table: "fills",
      });
      if (ok) {
        this.db.prepare("UPDATE fills SET state='settling' WHERE id=?").run(fillId);
        f.state = "settling";
      } else if (now >= f.expiry) {
        // Taker never paid → release the reservation back to the order (or, if the
        // order already expired, refund that slice to the maker).
        this.releaseReservation(o, f);
        this.db.prepare("UPDATE fills SET state='expired' WHERE id=?").run(fillId);
        this.audit(f.order_id, "fill_expired", { fillId });
        return;
      }
    }

    if (f.state === "settling") {
      // Pay the taker the give slice, and the maker the want — each minus fee+gas,
      // with the fee swept to treasury. Idempotent per leg.
      const paidTaker = await this.payLeg(`ofill:${fillId}:taker`, o.give_chain, o.give_asset, BigInt(f.give_amount), f.receive_to, f.order_id);
      const paidMaker = await this.payLeg(`ofill:${fillId}:maker`, o.want_chain, o.want_asset, BigInt(f.want_amount), o.receive_to, f.order_id);
      if (paidTaker && paidMaker) {
        this.db.prepare("UPDATE fills SET state='done' WHERE id=?").run(fillId);
        this.audit(f.order_id, "fill_settled", { fillId });
        // Close the order if fully consumed and nothing else is pending.
        const o2 = this.db.prepare("SELECT * FROM orders WHERE id=?").get(f.order_id) as any;
        const pending = this.db
          .prepare("SELECT COUNT(*) c FROM fills WHERE order_id=? AND state IN ('pending_deposit','settling')")
          .get(f.order_id) as { c: number };
        if (BigInt(o2.give_remaining) === 0n && pending.c === 0 && o2.state !== "pending_deposit") {
          this.db.prepare("UPDATE orders SET state='done' WHERE id=?").run(f.order_id);
          this.audit(f.order_id, "order_filled");
        }
      }
    }
  }

  /** Release a never-paid fill's reserved give: back to the order if it's still
   *  open, else refund that slice to the maker (the order already refunded its
   *  remainder, so this slice must be returned separately). */
  private async releaseReservation(o: any, f: any): Promise<void> {
    const slice = BigInt(f.give_amount);
    if (o.state === "open") {
      this.db.prepare("UPDATE orders SET give_remaining=? WHERE id=?").run((BigInt(o.give_remaining) + slice).toString(), o.id);
    } else {
      await this.refundGive(o.id, `orefund:${o.id}:fill:${f.id}`, o.give_chain, o.give_asset, slice, o.refund_to);
    }
  }

  /** Pay [gross] of [asset] on [chain] to [to], minus fee+gas; sweep fee to
   *  treasury. Idempotent via [ledgerId]. Returns true once the payout is sent. */
  private async payLeg(ledgerId: string, chain: string, asset: string, gross: bigint, to: string, ref: string): Promise<boolean> {
    if (this.handled(ledgerId)) {
      const row = this.db.prepare("SELECT state FROM ledger WHERE id=?").get(ledgerId) as { state: string };
      return row.state === "sent";
    }
    const policy = this.cfg.chains[chain];
    if (!mayMoveFunds(this.cfg, chain) || !policy) {
      this.audit(ref, "payleg_blocked", { chain });
      return false;
    }
    const treasury = this.cfg.treasury[chain];
    const gasCost = (await this.ops.estimateGasCost?.(chain)) ?? policy.gasCostBaseUnits;
    let bd;
    try {
      bd = computePayout({ depositedBaseUnits: gross.toString(), feeBps: this.cfg.feeBps, gasCostBaseUnits: gasCost, gasMarginX: this.cfg.gasMarginX, numSends: this.cfg.feeBps > 0 ? 2 : 1 });
    } catch (e) {
      this.audit(ref, "payleg_unpayable", { chain, error: String((e as Error).message) });
      return false;
    }
    if (bd.fee > 0n && !treasury) {
      this.audit(ref, "payleg_no_treasury", { chain });
      return false;
    }
    if (!this.reserveDaily(chain, bd.net + bd.fee)) {
      this.audit(ref, "payleg_capped", { chain });
      return false;
    }
    const now = this.now();
    this.db
      .prepare(`INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated) VALUES (?,?,?,?,?,?,?,?,?,'pending',?,?)`)
      .run(ledgerId, ref, "payout", chain, asset, bd.net.toString(), bd.fee.toString(), bd.gas.toString(), to, now, now);
    const res = await this.ops.send({ chain, to, asset, amountBaseUnits: bd.net.toString() });
    this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(res.txid, this.now(), ledgerId);
    this.audit(ref, "payleg_sent", { chain, net: bd.net.toString(), txid: res.txid });
    if (bd.fee > 0n && treasury) {
      const feeId = `${ledgerId}:fee`;
      if (!this.handled(feeId)) {
        const t = this.now();
        this.db
          .prepare(`INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated) VALUES (?,?,?,?,?,?,'0','0',?,'pending',?,?)`)
          .run(feeId, ref, "fee", chain, asset, bd.fee.toString(), treasury, t, t);
        const fres = await this.ops.send({ chain, to: treasury, asset, amountBaseUnits: bd.fee.toString() });
        this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(fres.txid, this.now(), feeId);
        this.audit(ref, "payleg_fee_swept", { chain, fee: bd.fee.toString(), txid: fres.txid });
      }
    }
    return true;
  }

  /** Refund [amount] of give (minus gas, NO fee) to the maker. Idempotent. */
  private async refundGive(ref: string, ledgerId: string, chain: string, asset: string, amount: bigint, to: string): Promise<boolean> {
    if (this.handled(ledgerId)) {
      const row = this.db.prepare("SELECT state FROM ledger WHERE id=?").get(ledgerId) as { state: string };
      return row.state === "sent";
    }
    const policy = this.cfg.chains[chain];
    if (!mayMoveFunds(this.cfg, chain) || !policy) return false;
    const gasCost = (await this.ops.estimateGasCost?.(chain)) ?? policy.gasCostBaseUnits;
    const marginMilli = BigInt(Math.round(this.cfg.gasMarginX * 10000));
    const gas = (BigInt(gasCost) * marginMilli + 9999n) / 10000n;
    const net = amount - gas;
    if (net <= 0n) {
      this.audit(ref, "refund_unpayable", { chain });
      return false;
    }
    if (!this.reserveDaily(chain, net)) return false;
    const now = this.now();
    this.db
      .prepare(`INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated) VALUES (?,?,?,?,?,?,'0',?,?,'pending',?,?)`)
      .run(ledgerId, ref, "refund", chain, asset, net.toString(), gas.toString(), to, now, now);
    const res = await this.ops.send({ chain, to, asset, amountBaseUnits: net.toString() });
    this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(res.txid, this.now(), ledgerId);
    this.audit(ref, "refund_sent", { chain, net: net.toString(), txid: res.txid });
    return true;
  }
}
