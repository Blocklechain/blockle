// The escrow engine: the custodial swap FSM + settlement. Given a MATCHED swap
// (two sides, agreed amounts, each party's signed receive+refund address), it
// escrows both deposits, then on both-confirmed pays each party the OTHER's
// deposit minus the 0.4% fee + gas pass-through; if one side no-shows by the
// deadline it refunds the side that did deposit. Every money movement is written
// PENDING to the ledger before any send and deduped by a deterministic id, so a
// crash/retry can NEVER double-pay. Daily caps + mainnet gate are enforced here.
import type { DB } from "./db";
import type { ChainOps } from "./chainops";
import { computePayout } from "./payout";
import { computeQuote } from "./quote";
import { type EscrowConfig, mayMoveFunds } from "./config";

/** Price source for instant-swap quotes: micro-numeraire (e.g. micro-USD) per 1
 *  whole unit of an asset. Returns null when unknown (→ the swap is refused). */
export interface PriceFeed {
  priceMicro(asset: string): Promise<bigint | null>;
}

export interface InstantRequest {
  swapId: string;
  party: string;
  fromChain: string;
  fromAsset: string;
  fromDecimals: number;
  depositAmount: string; // base units the user will deposit
  toChain: string;
  toAsset: string;
  toDecimals: number;
  receiveTo: string; // user's address on toChain
  refundTo: string; // user's address on fromChain
}

export interface InstantQuote {
  swapId: string;
  depositChain: string;
  depositAsset: string;
  depositAmount: string;
  depositAddress: string;
  memo?: string;
  receiveAsset: string;
  receiveChain: string;
  quotedNet: string; // what the user gets
  quotedFee: string; // relayer profit (taken ONLY on success)
  deadline: number;
}

export interface MatchedSide {
  party: string; // depositor identity (their address on the deposit chain)
  depositChain: string;
  depositAsset: string;
  depositAmount: string; // base units this side must deposit
  payoutTo: string; // this party's receive address (on the OTHER chain)
  refundTo: string; // this party's refund address (on THEIR deposit chain)
}

export interface MatchedSwap {
  swapId: string;
  a: MatchedSide;
  b: MatchedSide;
}

export type NowFn = () => number; // unix seconds

export class EscrowEngine {
  constructor(
    private db: DB,
    private ops: ChainOps,
    private cfg: EscrowConfig,
    private now: NowFn = () => Math.floor(Date.now() / 1000),
    private prices?: PriceFeed,
  ) {}

  private audit(swapId: string | null, event: string, detail?: unknown): void {
    this.db
      .prepare("INSERT INTO audit (ts, swap_id, event, detail) VALUES (?,?,?,?)")
      .run(this.now(), swapId, event, detail === undefined ? null : JSON.stringify(detail));
  }

  /** Create a matched swap and generate each side's deposit instruction. The
   *  payout chain/asset of a side is the OTHER side's deposit chain/asset. */
  async create(m: MatchedSwap): Promise<{ swapId: string; deadline: number }> {
    const existing = this.db.prepare("SELECT id FROM swaps WHERE id=?").get(m.swapId);
    if (existing) throw new Error(`swap ${m.swapId} already exists`);
    // Fail-closed on any chain we have no policy for (or mainnet w/o review).
    for (const s of [m.a, m.b]) {
      if (!mayMoveFunds(this.cfg, s.depositChain)) {
        throw new Error(`chain not permitted: ${s.depositChain}`);
      }
    }
    const created = this.now();
    const deadline = created + this.cfg.depositDeadlineSec;
    const depA = await this.ops.depositAddress(m.a.depositChain, m.swapId, 0);
    const depB = await this.ops.depositAddress(m.b.depositChain, m.swapId, 1);
    const tx = this.db.transaction(() => {
      this.db
        .prepare("INSERT INTO swaps (id, state, created, deadline) VALUES (?,?,?,?)")
        .run(m.swapId, "awaiting_deposits", created, deadline);
      const ins = this.db.prepare(
        `INSERT INTO swap_sides
         (swap_id, idx, party, deposit_chain, deposit_asset, deposit_amount,
          deposit_address, memo, payout_chain, payout_asset, payout_to, refund_to)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
      );
      // side 0 pays out side 1's deposit asset; side 1 pays out side 0's.
      ins.run(m.swapId, 0, m.a.party, m.a.depositChain, m.a.depositAsset, m.a.depositAmount,
        depA.address, depA.memo ?? null, m.b.depositChain, m.b.depositAsset, m.a.payoutTo, m.a.refundTo);
      ins.run(m.swapId, 1, m.b.party, m.b.depositChain, m.b.depositAsset, m.b.depositAmount,
        depB.address, depB.memo ?? null, m.a.depositChain, m.a.depositAsset, m.b.payoutTo, m.b.refundTo);
    });
    tx();
    this.audit(m.swapId, "created", { deadline });
    return { swapId: m.swapId, deadline };
  }

  /** Instant swap (relayer fills from float): quote the user's deposit into the
   *  `to` asset (price − 0.40% fee − gas), create a one-sided swap, and return the
   *  deposit instruction + the quoted receive. The fee is only taken when the
   *  payout succeeds (see tickOne's instant branch). */
  async requestInstant(r: InstantRequest): Promise<InstantQuote> {
    if (this.db.prepare("SELECT id FROM swaps WHERE id=?").get(r.swapId)) {
      throw new Error(`swap ${r.swapId} already exists`);
    }
    if (!mayMoveFunds(this.cfg, r.fromChain)) throw new Error(`chain not permitted: ${r.fromChain}`);
    if (!mayMoveFunds(this.cfg, r.toChain)) throw new Error(`chain not permitted: ${r.toChain}`);
    if (this.cfg.feeBps > 0 && !this.cfg.treasury[r.toChain]) {
      throw new Error(`no treasury for ${r.toChain}`); // need a fee-sweep target
    }
    if (!this.prices) throw new Error("no price feed configured");
    const pf = await this.prices.priceMicro(r.fromAsset);
    const pt = await this.prices.priceMicro(r.toAsset);
    if (pf == null || pt == null) throw new Error("price unavailable for one of the assets");
    const policy = this.cfg.chains[r.toChain]!;
    const gasCost = (await this.ops.estimateGasCost?.(r.toChain)) ?? policy.gasCostBaseUnits;
    const q = computeQuote({
      depositFromBaseUnits: r.depositAmount,
      decFrom: r.fromDecimals,
      priceFromMicro: pf,
      decTo: r.toDecimals,
      priceToMicro: pt,
      feeBps: this.cfg.feeBps,
      gasCostBaseUnits: gasCost,
      gasMarginX: this.cfg.gasMarginX,
    });
    const created = this.now();
    const deadline = created + this.cfg.depositDeadlineSec;
    const dep = await this.ops.depositAddress(r.fromChain, r.swapId, 0);
    const tx = this.db.transaction(() => {
      this.db.prepare("INSERT INTO swaps (id, state, created, deadline, instant) VALUES (?,?,?,?,1)")
        .run(r.swapId, "awaiting_deposits", created, deadline);
      this.db.prepare(
        `INSERT INTO swap_sides
         (swap_id, idx, party, deposit_chain, deposit_asset, deposit_amount, deposit_address, memo,
          payout_chain, payout_asset, payout_to, refund_to, quoted_net, quoted_fee)
         VALUES (?,0,?,?,?,?,?,?,?,?,?,?,?,?)`,
      ).run(r.swapId, r.party, r.fromChain, r.fromAsset, r.depositAmount, dep.address, dep.memo ?? null,
        r.toChain, r.toAsset, r.receiveTo, r.refundTo, q.net.toString(), q.fee.toString());
    });
    tx();
    this.audit(r.swapId, "instant_created", { net: q.net.toString(), fee: q.fee.toString() });
    return {
      swapId: r.swapId,
      depositChain: r.fromChain,
      depositAsset: r.fromAsset,
      depositAmount: r.depositAmount,
      depositAddress: dep.address,
      memo: dep.memo,
      receiveAsset: r.toAsset,
      receiveChain: r.toChain,
      quotedNet: q.net.toString(),
      quotedFee: q.fee.toString(),
      deadline,
    };
  }

  /** A party reports it broadcast its deposit (hint for the watcher). */
  markDeposited(swapId: string, party: string, txid: string): void {
    const side = this.db
      .prepare("SELECT idx FROM swap_sides WHERE swap_id=? AND party=?")
      .get(swapId, party) as { idx: number } | undefined;
    if (!side) throw new Error("no such side");
    this.db
      .prepare("UPDATE swap_sides SET deposit_txid=? WHERE swap_id=? AND idx=?")
      .run(txid, swapId, side.idx);
    this.audit(swapId, "deposited_hint", { party, txid, idx: side.idx });
  }

  status(swapId: string): any {
    const swap = this.db.prepare("SELECT * FROM swaps WHERE id=?").get(swapId) as any;
    if (!swap) return null;
    const sides = this.db.prepare("SELECT * FROM swap_sides WHERE swap_id=? ORDER BY idx").all(swapId) as any[];
    const ledger = this.db.prepare("SELECT * FROM ledger WHERE swap_id=?").all(swapId) as any[];
    return { swap, sides, ledger };
  }

  /** The chains the relayer can actually SETTLE on right now: a chain is live
   *  only when it has a registered hot-key signer AND its policy permits moving
   *  funds (known policy + mainnet gate via [mayMoveFunds]). This is exactly the
   *  set the app's `GET /chains` returns and gates swap pairs on — a chain
   *  missing either half is fail-closed, so the app must not offer it. */
  liveChains(): string[] {
    const ops = this.ops as { configuredChains?: () => string[] };
    const signed = typeof ops.configuredChains === "function" ? ops.configuredChains() : [];
    return signed.filter((c) => mayMoveFunds(this.cfg, c)).sort();
  }

  // ---- the watcher loop ----------------------------------------------------

  /** Advance every non-terminal swap: update deposit confirmations, settle when
   *  both are in, refund on deadline. Safe + idempotent to call on a timer. */
  async tick(): Promise<void> {
    const rows = this.db
      .prepare("SELECT id FROM swaps WHERE state IN ('awaiting_deposits','paying_out','refunding')")
      .all() as { id: string }[];
    for (const r of rows) {
      try {
        await this.tickOne(r.id);
      } catch (e) {
        this.audit(r.id, "tick_error", String((e as Error).message ?? e));
      }
    }
  }

  private async tickOne(swapId: string): Promise<void> {
    const swap = this.db.prepare("SELECT * FROM swaps WHERE id=?").get(swapId) as any;
    if (!swap) return;
    const sides = this.db.prepare("SELECT * FROM swap_sides WHERE swap_id=? ORDER BY idx").all(swapId) as any[];

    // 1) refresh deposit confirmations.
    for (const s of sides) {
      if (s.deposit_confirmed) continue;
      const st = await this.ops.depositStatus(s.deposit_chain, {
        address: s.deposit_address,
        memo: s.memo ?? undefined,
        txid: s.deposit_txid ?? undefined,
        // Hints for a shared-address signer (e.g. BLOCK) to address-scan for the
        // right incoming tx. Ignored by signers that key off a unique address.
        amountExpected: s.deposit_amount,
        sinceTs: swap.created,
      });
      const need = this.cfg.chains[s.deposit_chain]?.confirmations ?? Number.MAX_SAFE_INTEGER;
      const enough =
        st.confirmations >= need && BigInt(st.amountBaseUnits) >= BigInt(s.deposit_amount);
      if (enough) {
        this.db
          .prepare("UPDATE swap_sides SET deposit_confirmed=1 WHERE swap_id=? AND idx=?")
          .run(swapId, s.idx);
        s.deposit_confirmed = 1;
        this.audit(swapId, "deposit_confirmed", { idx: s.idx, confirmations: st.confirmations });
      }
    }

    const nowSec = this.now();

    // Instant swap (relayer fills from float): one user deposit → pay the quoted
    // net from float, then (only on success) sweep the fee. No fee if it expires.
    if (swap.instant) {
      const side = sides[0];
      if (side.deposit_confirmed) {
        if (swap.state === "awaiting_deposits") {
          this.db.prepare("UPDATE swaps SET state='paying_out' WHERE id=?").run(swapId);
        }
        await this.payoutInstant(swapId, side);
        const sent = this.db
          .prepare("SELECT COUNT(*) c FROM ledger WHERE swap_id=? AND kind='payout' AND state='sent'")
          .get(swapId) as { c: number };
        if (sent.c >= 1) {
          this.db.prepare("UPDATE swaps SET state='done' WHERE id=?").run(swapId);
          this.audit(swapId, "settled_instant");
        }
      } else if (nowSec >= swap.deadline && !side.deposit_txid) {
        // User never deposited → expire. Nothing was taken (no fee on failure).
        this.db.prepare("UPDATE swaps SET state='expired' WHERE id=?").run(swapId);
        this.audit(swapId, "expired");
      }
      return;
    }

    const bothIn = sides.every((s) => s.deposit_confirmed);

    // 2) both deposits in → settle (pay each party the other's deposit).
    if (bothIn) {
      if (swap.state === "awaiting_deposits") {
        this.db.prepare("UPDATE swaps SET state='paying_out' WHERE id=?").run(swapId);
      }
      await this.payout(swapId, sides[0], sides[1]); // side 0 receives side 1's deposit
      await this.payout(swapId, sides[1], sides[0]); // side 1 receives side 0's deposit
      const done = this.db
        .prepare("SELECT COUNT(*) c FROM ledger WHERE swap_id=? AND kind='payout' AND state='sent'")
        .get(swapId) as { c: number };
      if (done.c >= 2) {
        this.db.prepare("UPDATE swaps SET state='done' WHERE id=?").run(swapId);
        this.audit(swapId, "settled");
      }
      return;
    }

    // 3) deadline passed, not both in → refund whoever DID deposit.
    if (nowSec >= swap.deadline) {
      if (swap.state === "awaiting_deposits") {
        this.db.prepare("UPDATE swaps SET state='refunding' WHERE id=?").run(swapId);
      }
      for (const s of sides) {
        if (s.deposit_confirmed) await this.refund(swapId, s);
      }
      const refunded = this.db
        .prepare("SELECT COUNT(*) c FROM swap_sides WHERE swap_id=? AND deposit_confirmed=1")
        .get(swapId) as { c: number };
      const sent = this.db
        .prepare("SELECT COUNT(*) c FROM ledger WHERE swap_id=? AND kind='refund' AND state='sent'")
        .get(swapId) as { c: number };
      if (sent.c >= refunded.c) {
        this.db.prepare("UPDATE swaps SET state='refunded' WHERE id=?").run(swapId);
        this.audit(swapId, "refunded");
      }
    }
  }

  /** Pay [recipientSide] the amount [depositorSide] deposited, minus fee + gas,
   *  on recipientSide.payout_chain. Idempotent via the ledger id. */
  private async payout(swapId: string, recipientSide: any, depositorSide: any): Promise<void> {
    const ledgerId = `payout:${swapId}:${recipientSide.idx}`;
    if (this.alreadyHandled(ledgerId)) return;

    const chain = recipientSide.payout_chain; // = depositorSide.deposit_chain
    const asset = recipientSide.payout_asset; // = depositorSide.deposit_asset
    const policy = this.cfg.chains[chain];
    if (!mayMoveFunds(this.cfg, chain) || !policy) {
      this.audit(swapId, "payout_blocked", { idx: recipientSide.idx, chain });
      return;
    }
    // "Never hold the fee": settlement sweeps the fee to the chain's treasury, so
    // the hot wallet keeps nothing. No treasury address → fail-closed (do NOT pay
    // the recipient and silently keep the fee). Operator provides treasury later.
    const treasury = this.cfg.treasury[chain];
    const gasCost = (await this.ops.estimateGasCost?.(chain)) ?? policy.gasCostBaseUnits;
    let bd;
    try {
      bd = computePayout({
        depositedBaseUnits: depositorSide.deposit_amount,
        feeBps: this.cfg.feeBps,
        gasCostBaseUnits: gasCost,
        gasMarginX: this.cfg.gasMarginX,
        numSends: this.cfg.feeBps > 0 ? 2 : 1, // payout + fee sweep
      });
    } catch (e) {
      this.audit(swapId, "payout_unpayable", { idx: recipientSide.idx, error: String((e as Error).message) });
      return; // deposit can't cover fee+gas → leave for refund/manual
    }
    if (bd.fee > 0n && !treasury) {
      this.audit(swapId, "payout_no_treasury", { idx: recipientSide.idx, chain });
      return; // fail-closed: won't settle until a treasury address is configured
    }
    // Daily cap on everything leaving the relayer this leg (net + fee).
    if (!this.reserveDaily(chain, bd.net + bd.fee)) {
      this.audit(swapId, "payout_capped", { idx: recipientSide.idx, chain, net: bd.net.toString() });
      return; // retried next tick / next UTC day
    }
    // WRITE-BEFORE-SEND (never double-pays: a pending row on restart is not resent).
    const now = this.now();
    this.db
      .prepare(
        `INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated)
         VALUES (?,?,?,?,?,?,?,?,?,'pending',?,?)`,
      )
      .run(ledgerId, swapId, "payout", chain, asset, bd.net.toString(), bd.fee.toString(),
        bd.gas.toString(), recipientSide.payout_to, now, now);
    const res = await this.ops.send({ chain, to: recipientSide.payout_to, asset, amountBaseUnits: bd.net.toString() });
    this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(res.txid, this.now(), ledgerId);
    this.audit(swapId, "payout_sent", { idx: recipientSide.idx, chain, net: bd.net.toString(), txid: res.txid });

    // Sweep the fee to treasury (own idempotent ledger id).
    if (bd.fee > 0n && treasury) {
      const feeId = `fee:${swapId}:${recipientSide.idx}`;
      if (!this.alreadyHandled(feeId)) {
        const t = this.now();
        this.db
          .prepare(
            `INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated)
             VALUES (?,?,?,?,?,?,'0','0',?,'pending',?,?)`,
          )
          .run(feeId, swapId, "fee", chain, asset, bd.fee.toString(), treasury, t, t);
        const fres = await this.ops.send({ chain, to: treasury, asset, amountBaseUnits: bd.fee.toString() });
        this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(fres.txid, this.now(), feeId);
        this.audit(swapId, "fee_swept", { idx: recipientSide.idx, chain, fee: bd.fee.toString(), to: treasury, txid: fres.txid });
      }
    }
  }

  /** Refund a STANDALONE deposit that never became a two-sided swap — e.g. an
   *  order-book maker whose order expired with no taker. Reuses the exact same
   *  gas math, daily cap, and write-before-send dedup as a swap-side refund, so
   *  there is only one money-movement code path. Idempotent by [id]
   *  (ledger id `refund:<id>:0`). */
  async refundStandalone(
    id: string,
    r: { chain: string; asset: string; depositAmount: string; refundTo: string },
  ): Promise<void> {
    await this.refund(id, {
      idx: 0,
      deposit_chain: r.chain,
      deposit_asset: r.asset,
      deposit_amount: r.depositAmount,
      refund_to: r.refundTo,
    });
  }

  private async refund(swapId: string, side: any): Promise<void> {
    const ledgerId = `refund:${swapId}:${side.idx}`;
    if (this.alreadyHandled(ledgerId)) return;
    const chain = side.deposit_chain;
    const policy = this.cfg.chains[chain];
    if (!mayMoveFunds(this.cfg, chain) || !policy) return;
    const gasCost = (await this.ops.estimateGasCost?.(chain)) ?? policy.gasCostBaseUnits;
    // Refund = deposit minus gas only (NO protocol fee on a failed swap).
    const marginMilli = BigInt(Math.round(this.cfg.gasMarginX * 10000));
    const gas = (BigInt(gasCost) * marginMilli + 9999n) / 10000n;
    const amount = BigInt(side.deposit_amount) - gas;
    if (amount <= 0n) {
      this.audit(swapId, "refund_unpayable", { idx: side.idx });
      return;
    }
    if (!this.reserveDaily(chain, amount)) return;
    const now = this.now();
    this.db
      .prepare(
        `INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated)
         VALUES (?,?,?,?,?,?,'0',?,?,'pending',?,?)`,
      )
      .run(ledgerId, swapId, "refund", chain, side.deposit_asset, amount.toString(),
        gas.toString(), side.refund_to, now, now);
    const res = await this.ops.send({
      chain, to: side.refund_to, asset: side.deposit_asset, amountBaseUnits: amount.toString(),
    });
    this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?")
      .run(res.txid, this.now(), ledgerId);
    this.audit(swapId, "refund_sent", { idx: side.idx, chain, amount: amount.toString(), txid: res.txid });
  }

  /** Instant settlement: pay the quoted net to the user from float, then — ONLY
   *  after that send succeeds — sweep the quoted fee to treasury. So the fee is
   *  never taken unless the user's payout actually went out. Idempotent. */
  private async payoutInstant(swapId: string, side: any): Promise<void> {
    const ledgerId = `payout:${swapId}:0`;
    if (this.alreadyHandled(ledgerId)) return;
    const chain = side.payout_chain;
    const asset = side.payout_asset;
    const policy = this.cfg.chains[chain];
    if (!mayMoveFunds(this.cfg, chain) || !policy) {
      this.audit(swapId, "payout_blocked", { chain });
      return;
    }
    const net = BigInt(side.quoted_net ?? "0");
    const fee = BigInt(side.quoted_fee ?? "0");
    const treasury = this.cfg.treasury[chain];
    if (fee > 0n && !treasury) {
      this.audit(swapId, "payout_no_treasury", { chain });
      return;
    }
    if (!this.reserveDaily(chain, net + fee)) {
      this.audit(swapId, "payout_capped", { chain });
      return;
    }
    const now = this.now();
    this.db
      .prepare(
        `INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated)
         VALUES (?,?,?,?,?,?,?,'0',?,'pending',?,?)`,
      )
      .run(ledgerId, swapId, "payout", chain, asset, net.toString(), fee.toString(), side.payout_to, now, now);
    const res = await this.ops.send({ chain, to: side.payout_to, asset, amountBaseUnits: net.toString() });
    this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(res.txid, this.now(), ledgerId);
    this.audit(swapId, "payout_sent", { chain, net: net.toString(), txid: res.txid });

    // Fee sweep — reached ONLY because the user payout above succeeded.
    if (fee > 0n && treasury) {
      const feeId = `fee:${swapId}:0`;
      if (!this.alreadyHandled(feeId)) {
        const t = this.now();
        this.db
          .prepare(
            `INSERT INTO ledger (id, swap_id, kind, chain, asset, amount, fee, gas, to_addr, state, created, updated)
             VALUES (?,?,?,?,?,?,'0','0',?,'pending',?,?)`,
          )
          .run(feeId, swapId, "fee", chain, asset, fee.toString(), treasury, t, t);
        const fres = await this.ops.send({ chain, to: treasury, asset, amountBaseUnits: fee.toString() });
        this.db.prepare("UPDATE ledger SET state='sent', txid=?, updated=? WHERE id=?").run(fres.txid, this.now(), feeId);
        this.audit(swapId, "fee_swept", { chain, fee: fee.toString(), txid: fres.txid });
      }
    }
  }

  /** A ledger id already exists → it was attempted; do NOT act again (anti
   *  double-pay). A pending row stays pending for manual reconciliation. */
  private alreadyHandled(ledgerId: string): boolean {
    return !!this.db.prepare("SELECT id FROM ledger WHERE id=?").get(ledgerId);
  }

  /** Reserve [amount] against today's cap for [chain]; false if it would exceed. */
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
}
