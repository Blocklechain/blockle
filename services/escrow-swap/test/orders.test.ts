import { test } from "node:test";
import assert from "node:assert/strict";
import { openDb } from "../src/db";
import { EscrowEngine } from "../src/escrow";
import { OrderBook } from "../src/orders";
import { StubChainOps } from "../src/chainops";
import { loadConfig } from "../src/config";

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

test("order book: post → fund → advertise → fill → settle both legs", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const engine = new EscrowEngine(db, ops, cfg(), () => now);
  const book = new OrderBook(db, ops, cfg(), engine, () => now);

  // Maker gives 1,000,000 ASSETA@chaina, wants 2,000,000 ASSETB@chainb.
  const ord = await book.createOrder({
    maker: "MAKER",
    fromChain: "chaina", fromAsset: "ASSETA", giveAmount: "1000000",
    toChain: "chainb", toAsset: "ASSETB", wantAmount: "2000000",
    receiveTo: "maker-on-chainb", refundTo: "maker-on-chaina",
    expirySec: 3600,
  });
  assert.match(ord.orderId, /^ord_/);

  // Unfunded → not advertised.
  assert.equal(book.ordersAll().length, 0);

  // Maker deposits → tick confirms funding → advertised, and discoverable by a
  // taker swapping ASSETB→ASSETA (they give what the order wants).
  ops.setDeposit(ord.depositAddress, 5, "1000000");
  await book.tick();
  assert.equal(book.ordersAll().length, 1);
  const forTaker = book.ordersFor({ fromChain: "chainb", fromAsset: "ASSETB", toChain: "chaina", toAsset: "ASSETA" });
  assert.equal(forTaker.length, 1);
  assert.equal(forTaker[0].orderId, ord.orderId);
  // Not matched by the wrong direction.
  assert.equal(book.ordersFor({ fromChain: "chaina", fromAsset: "ASSETA", toChain: "chainb", toAsset: "ASSETB" }).length, 0);

  // Taker fills: gives exactly wantAmount (2,000,000 ASSETB), receives the give.
  const fill = await book.fillOrder(ord.orderId, {
    taker: "TAKER",
    giveAmount: "2000000",
    receiveTo: "taker-on-chaina",
    refundTo: "taker-on-chainb",
  });
  assert.equal(fill.depositAsset, "ASSETB");
  assert.equal(fill.depositAmount, "2000000");
  assert.equal(fill.receiveAsset, "ASSETA");
  assert.equal(fill.receiveAmount, "1000000");
  // Filled → no longer advertised.
  assert.equal(book.ordersAll().length, 0);

  // Taker deposits → engine settles both legs.
  ops.setDeposit(fill.depositAddress, 5, "2000000");
  await engine.tick();

  // Maker was paid ASSETB on chainb; taker was paid ASSETA on chaina.
  const payouts = ops.sends.filter((s) => s.to === "maker-on-chainb" || s.to === "taker-on-chaina");
  assert.equal(payouts.length, 2);
  const makerPay = ops.sends.find((s) => s.to === "maker-on-chainb")!;
  const takerPay = ops.sends.find((s) => s.to === "taker-on-chaina")!;
  assert.equal(makerPay.chain, "chainb");
  assert.equal(makerPay.asset, "ASSETB");
  assert.equal(takerPay.chain, "chaina");
  assert.equal(takerPay.asset, "ASSETA");
  // Each payout is the counterparty deposit minus fee+gas (strictly less).
  assert.ok(BigInt(makerPay.amountBaseUnits) < 2000000n);
  assert.ok(BigInt(takerPay.amountBaseUnits) < 1000000n);

  assert.equal(book.orderStatus(ord.orderId).state, "matched");
  db.close();
});

test("order book: funded order with no taker is refunded to the maker at expiry", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const engine = new EscrowEngine(db, ops, cfg(), () => now);
  const book = new OrderBook(db, ops, cfg(), engine, () => now);

  const ord = await book.createOrder({
    maker: "MAKER",
    fromChain: "chaina", fromAsset: "ASSETA", giveAmount: "1000000",
    toChain: "chainb", toAsset: "ASSETB", wantAmount: "2000000",
    receiveTo: "maker-on-chainb", refundTo: "maker-on-chaina",
    expirySec: 3600,
  });
  ops.setDeposit(ord.depositAddress, 5, "1000000");
  await book.tick(); // funds it

  // Jump past expiry with no fill → maker is refunded on chaina (deposit − gas).
  now = 1000 + 3600 + 1;
  await book.tick();
  const refund = ops.sends.find((s) => s.to === "maker-on-chaina");
  assert.ok(refund, "maker must be refunded");
  assert.equal(refund!.chain, "chaina");
  assert.equal(refund!.asset, "ASSETA");
  assert.ok(BigInt(refund!.amountBaseUnits) < 1000000n); // minus gas
  assert.equal(book.orderStatus(ord.orderId).state, "refunded");
  db.close();
});

test("order book: cannot fill an unfunded order, and full-fill amount is enforced", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const now = 1000;
  const engine = new EscrowEngine(db, ops, cfg(), () => now);
  const book = new OrderBook(db, ops, cfg(), engine, () => now);

  const ord = await book.createOrder({
    maker: "MAKER",
    fromChain: "chaina", fromAsset: "ASSETA", giveAmount: "1000000",
    toChain: "chainb", toAsset: "ASSETB", wantAmount: "2000000",
    receiveTo: "maker-on-chainb", refundTo: "maker-on-chaina",
    expirySec: 3600,
  });

  // Unfunded → fill refused.
  await assert.rejects(
    book.fillOrder(ord.orderId, { taker: "T", giveAmount: "2000000", receiveTo: "x", refundTo: "y" }),
    /not funded/,
  );

  ops.setDeposit(ord.depositAddress, 5, "1000000");
  await book.tick();

  // Partial fill refused (v1 is full-fill only).
  await assert.rejects(
    book.fillOrder(ord.orderId, { taker: "T", giveAmount: "1000000", receiveTo: "x", refundTo: "y" }),
    /partial fills not supported/,
  );
  // Nothing moved.
  assert.equal(ops.sends.length, 0);
  db.close();
});
