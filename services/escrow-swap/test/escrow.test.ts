import { test } from "node:test";
import assert from "node:assert/strict";
import { openDb } from "../src/db";
import { EscrowEngine, type MatchedSwap, type PriceFeed } from "../src/escrow";
import { StubChainOps } from "../src/chainops";
import { loadConfig, mayMoveFunds } from "../src/config";
import { computePayout } from "../src/payout";
import { computeQuote } from "../src/quote";

class StubPrices implements PriceFeed {
  constructor(private m: Record<string, bigint>) {}
  async priceMicro(asset: string): Promise<bigint | null> {
    return this.m[asset] ?? null;
  }
}

function cfg(over: any = {}) {
  return loadConfig({
    dbPath: ":memory:",
    feeBps: 40,
    gasMarginX: 1.5,
    depositDeadlineSec: 3600,
    mainnetEnabled: false,
    chains: {
      chaina: { confirmations: 1, dailyCapBaseUnits: "1000000000", gasCostBaseUnits: "1000" },
      chainb: { confirmations: 1, dailyCapBaseUnits: "1000000000", gasCostBaseUnits: "1000" },
    },
    treasury: { chaina: "t-a", chainb: "t-b" },
    ...over,
  });
}

const swap: MatchedSwap = {
  swapId: "s1",
  a: { party: "A", depositChain: "chaina", depositAsset: "ASSETA", depositAmount: "1000000", payoutTo: "a-recv", refundTo: "a-refund" },
  b: { party: "B", depositChain: "chainb", depositAsset: "ASSETB", depositAmount: "2000000", payoutTo: "b-recv", refundTo: "b-refund" },
};

test("computePayout: fee + gas pass-through (2 sends: payout + fee sweep) + net", () => {
  const bd = computePayout({ depositedBaseUnits: "1000000", feeBps: 40, gasCostBaseUnits: "1000", gasMarginX: 1.5 });
  assert.equal(bd.fee.toString(), "4000"); // 0.40%
  assert.equal(bd.gas.toString(), "3000"); // 2 × ceil(1000 * 1.5)
  assert.equal(bd.net.toString(), "993000");
  // A refund is a single send, no fee sweep.
  const one = computePayout({ depositedBaseUnits: "1000000", feeBps: 40, gasCostBaseUnits: "1000", gasMarginX: 1.5, numSends: 1 });
  assert.equal(one.gas.toString(), "1500");
  assert.equal(one.net.toString(), "994500");
});

test("computePayout: refuses a deposit that can't cover fee+gas", () => {
  assert.throws(() => computePayout({ depositedBaseUnits: "100", feeBps: 40, gasCostBaseUnits: "1000", gasMarginX: 1.5 }));
});

test("settle: both deposits confirmed → each party paid the other's deposit minus fee+gas", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const e = new EscrowEngine(db, ops, cfg(), () => 1000);
  await e.create(swap);
  // Fund both relayer deposit addresses at/above the required amount + confs.
  ops.setDeposit("relayer:chaina:s1:1", 1, "1000000"); // A's per-swap HD deposit (chaina idx 1)
  ops.setDeposit("relayer:chainb:s1:1", 1, "2000000"); // B's per-swap HD deposit (chainb idx 1)
  await e.tick();

  // Side A (idx0) receives B's 2,000,000 ASSETB on chainb: 2_000_000 − 8000 − 3000.
  // Side B (idx1) receives A's 1,000,000 ASSETA on chaina: 1_000_000 − 4000 − 3000.
  const toA = ops.sends.find((s) => s.to === "a-recv")!;
  const toB = ops.sends.find((s) => s.to === "b-recv")!;
  assert.equal(toA.chain, "chainb");
  assert.equal(toA.amountBaseUnits, "1989000");
  assert.equal(toB.chain, "chaina");
  assert.equal(toB.amountBaseUnits, "993000");
  const st = e.status("s1");
  assert.equal(st.swap.state, "done");
  // The fee is SWEPT to the treasury (never held by the hot wallet).
  const feeToB = ops.sends.find((s) => s.to === "t-b"); // B's deposit asset fee, chainb
  const feeToA = ops.sends.find((s) => s.to === "t-a"); // A's deposit asset fee, chaina
  assert.equal(feeToB!.amountBaseUnits, "8000");
  assert.equal(feeToA!.amountBaseUnits, "4000");
  assert.equal(ops.sends.length, 4); // 2 payouts + 2 fee sweeps
});

test("idempotent: ticking again never double-pays", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const e = new EscrowEngine(db, ops, cfg(), () => 1000);
  await e.create(swap);
  ops.setDeposit("relayer:chaina:s1:1", 1, "1000000");
  ops.setDeposit("relayer:chainb:s1:1", 1, "2000000");
  await e.tick();
  await e.tick();
  await e.tick();
  assert.equal(ops.sends.length, 4, "2 payouts + 2 fee sweeps, ever (no double-send)");
});

test("daily cap: a payout over the cap is held, not sent", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  // chainb cap below A's payout (1,990,500) → A's payout held; B's (on chaina) still goes.
  const e = new EscrowEngine(db, ops,
    cfg({ chains: {
      chaina: { confirmations: 1, dailyCapBaseUnits: "1000000000", gasCostBaseUnits: "1000" },
      chainb: { confirmations: 1, dailyCapBaseUnits: "100", gasCostBaseUnits: "1000" },
    } }), () => 1000);
  await e.create(swap);
  ops.setDeposit("relayer:chaina:s1:1", 1, "1000000");
  ops.setDeposit("relayer:chainb:s1:1", 1, "2000000");
  await e.tick();
  assert.ok(!ops.sends.some((s) => s.to === "a-recv"), "capped payout not sent");
  assert.ok(ops.sends.some((s) => s.to === "b-recv"), "uncapped payout sent");
  assert.notEqual(e.status("s1").swap.state, "done");
});

test("refund: a lone deposit past the deadline is refunded (minus gas, no fee)", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const e = new EscrowEngine(db, ops, cfg(), () => now);
  await e.create(swap);
  ops.setDeposit("relayer:chaina:s1:1", 1, "1000000"); // only A deposits
  await e.tick(); // A confirmed, B missing → nothing settles yet
  assert.equal(ops.sends.length, 0);
  now = 1000 + 3601; // past the 1h deadline
  await e.tick();
  const refund = ops.sends.find((s) => s.to === "a-refund")!;
  assert.ok(refund, "A refunded");
  assert.equal(refund.amountBaseUnits, "998500"); // 1,000,000 − ceil(1000*1.5)
  assert.equal(e.status("s1").swap.state, "refunded");
});

test("deposit detection by address-scan (no reported txid) settles the swap", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const e = new EscrowEngine(db, ops, cfg(), () => 1000);
  await e.create(swap);
  // No txid reported — the stub returns a matched deposit (with its own txid) for
  // each relayer address, exactly as an address-scan would.
  ops.setDeposit("relayer:chaina:s1:1", 1, "1000000");
  ops.setDeposit("relayer:chainb:s1:1", 1, "2000000");
  await e.tick();
  assert.equal(e.status("s1").swap.state, "done");
  // The matched txid was pinned on each side.
  const sides = e.status("s1").sides;
  assert.ok(sides[0].deposit_txid && sides[1].deposit_txid, "both sides recorded a deposit txid");
});

test("no double-credit: a deposit tx already claimed by one side can't be reused", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const e = new EscrowEngine(db, ops, cfg(), () => 1000);
  await e.create(swap);
  // Same chain + same shared address + same txid for both sides (worst case): the
  // first side to confirm claims the tx; the second must NOT also be credited.
  await db.prepare("UPDATE swap_sides SET deposit_chain='chaina', deposit_address='shared', payout_chain='chaina' WHERE swap_id='s1'").run();
  ops.setDeposit("shared", 1, "2000000", "dup-tx");
  await e.tick();
  const credited = db.prepare("SELECT COUNT(*) c FROM swap_sides WHERE swap_id='s1' AND deposit_confirmed=1").get() as { c: number };
  assert.equal(credited.c, 1, "only one side credited for the single deposit tx");
});

test("fail-closed: unknown chain refused at create", async () => {
  const db = openDb(":memory:");
  const e = new EscrowEngine(db, new StubChainOps(), cfg(), () => 1000);
  const bad: MatchedSwap = { ...swap, swapId: "s2", a: { ...swap.a, depositChain: "nope" } };
  await assert.rejects(() => e.create(bad), /not permitted/);
});

test("fail-closed: mainnet without a recorded legal review refuses to move funds", () => {
  const c = cfg({ mainnetEnabled: true, legalReview: { completed: false } });
  assert.equal(mayMoveFunds(c, "chaina"), false);
  const c2 = cfg({ mainnetEnabled: true, legalReview: { completed: true } });
  assert.equal(mayMoveFunds(c2, "chaina"), true);
});

test("computeQuote: price conversion − fee − gas (BigInt-exact)", () => {
  // 1,000,000 of a $1 asset (6dp) → a $2 asset (6dp): gross = 500,000 (= $1).
  const q = computeQuote({
    depositFromBaseUnits: "1000000", decFrom: 6, priceFromMicro: "1000000",
    decTo: 6, priceToMicro: "2000000", feeBps: 40, gasCostBaseUnits: "0", gasMarginX: 1.5,
  });
  assert.equal(q.grossTo.toString(), "500000");
  assert.equal(q.fee.toString(), "2000");   // 0.40% of gross
  assert.equal(q.net.toString(), "498000");
});

test("instant swap: user deposit → relayer pays quoted net from float + sweeps fee (on success only)", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const prices = new StubPrices({ ASSETA: 1000000n, ASSETB: 1000000n }); // both $1
  const e = new EscrowEngine(db, ops,
    cfg({ treasury: { chainb: "t-b" }, chains: {
      chaina: { confirmations: 1, dailyCapBaseUnits: "1000000000", gasCostBaseUnits: "0" },
      chainb: { confirmations: 1, dailyCapBaseUnits: "1000000000", gasCostBaseUnits: "1000" },
    } }), () => 1000, prices);
  const q = await e.requestInstant({
    swapId: "i1", party: "U", fromChain: "chaina", fromAsset: "ASSETA", fromDecimals: 6,
    depositAmount: "1000000", toChain: "chainb", toAsset: "ASSETB", toDecimals: 6,
    receiveTo: "u-recv", refundTo: "u-refund",
  });
  // gross 1,000,000 − fee 4000 − gas ceil(1000*1.5)=1500 = 994500.
  assert.equal(q.quotedNet, "994500");
  assert.equal(q.quotedFee, "4000");
  ops.setDeposit("relayer:chaina:i1:1", 1, "1000000");
  await e.tick();
  const toUser = ops.sends.find((s) => s.to === "u-recv")!;
  const toTreasury = ops.sends.find((s) => s.to === "t-b")!;
  assert.equal(toUser.chain, "chainb");
  assert.equal(toUser.amountBaseUnits, "994500");
  assert.equal(toTreasury.amountBaseUnits, "4000");
  assert.equal(e.status("i1").swap.state, "done");
});

test("instant swap: no deposit by deadline → expired, NO fee taken, nothing sent", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const prices = new StubPrices({ ASSETA: 1000000n, ASSETB: 1000000n });
  let now = 1000;
  const e = new EscrowEngine(db, ops, cfg({ treasury: { chainb: "t-b" } }), () => now, prices);
  await e.requestInstant({
    swapId: "i2", party: "U", fromChain: "chaina", fromAsset: "ASSETA", fromDecimals: 6,
    depositAmount: "1000000", toChain: "chainb", toAsset: "ASSETB", toDecimals: 6,
    receiveTo: "u-recv", refundTo: "u-refund",
  });
  now = 1000 + 3601;
  await e.tick();
  assert.equal(ops.sends.length, 0, "nothing paid, no fee taken");
  assert.equal(e.status("i2").swap.state, "expired");
});
