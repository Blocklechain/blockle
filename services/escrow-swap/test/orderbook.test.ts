import { test } from "node:test";
import assert from "node:assert/strict";
import { openDb } from "../src/db";
import { OrderBook, wantForGive, clampExpiry, MIN_EXPIRY_SEC, MAX_EXPIRY_SEC } from "../src/orderbook";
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
      btc: { confirmations: 1, dailyCapBaseUnits: "100000000000", gasCostBaseUnits: "1000" },
      eth: { confirmations: 1, dailyCapBaseUnits: "100000000000000000000", gasCostBaseUnits: "1000" },
    },
    treasury: { btc: "tr-btc", eth: "tr-eth" },
    ...over,
  });
}

// Maker: give 1,000,000 btc (sats) wanting 15,000,000 eth-units → rate 15:1.
async function openOrder(book: OrderBook, ops: StubChainOps, expirySec = 3600) {
  const o = await book.createOrder({
    orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000",
    receiveTo: "m-eth", refundTo: "m-btc", expirySec,
  });
  ops.setDeposit(o.depositAddress, 1, "1000000"); // maker funds the give
  await book.tick(); // → open
  return o;
}

test("wantForGive rounds up (taker never underpays the maker)", () => {
  assert.equal(wantForGive(333333n, 1000000n, 15000000n).toString(), "4999995"); // 333333*15000000/1000000, exact
  assert.equal(wantForGive(1000000n, 1000000n, 15000000n).toString(), "15000000");
});

test("clampExpiry enforces 1h..7d", () => {
  assert.equal(clampExpiry(60), MIN_EXPIRY_SEC);
  assert.equal(clampExpiry(99 * 86400), MAX_EXPIRY_SEC);
  assert.equal(clampExpiry(3 * 86400), 3 * 86400);
});

test("order goes open only after the maker deposit confirms", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  const o = await book.createOrder({
    orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "m-eth", refundTo: "m-btc", expirySec: 3600,
  });
  await book.tick();
  assert.equal(book.orderStatus("o1").state, "pending_deposit");
  assert.equal(book.book({ giveChain: "btc", giveAsset: "BTC", wantChain: "eth", wantAsset: "ETH" }).length, 0);
  ops.setDeposit(o.depositAddress, 1, "1000000");
  await book.tick();
  assert.equal(book.orderStatus("o1").state, "open");
  assert.equal(book.all().length, 1);
});

test("full fill: taker paid the give, maker paid the want, fees swept, order done", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops);
  const f = await book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "1000000", receiveTo: "t-btc", refundTo: "t-eth" });
  assert.equal(f.depositAmount, "15000000"); // taker deposits the want
  ops.setDeposit(f.depositAddress, 1, "15000000");
  await book.tick();

  const toTaker = ops.sends.find((s) => s.to === "t-btc")!; // give slice, on btc
  const toMaker = ops.sends.find((s) => s.to === "m-eth")!; // want, on eth
  assert.equal(toTaker.chain, "btc");
  assert.equal(toTaker.amountBaseUnits, "993000"); // 1,000,000 − 0.4%(4000) − gas 2×ceil(1000*1.5)=3000
  assert.equal(toMaker.chain, "eth");
  assert.equal(toMaker.amountBaseUnits, "14937000"); // 15,000,000 − 60000 − 3000
  // Fees swept to each chain's treasury (give leg on btc, want leg on eth).
  assert.ok(ops.sends.find((s) => s.to === "tr-btc" && s.amountBaseUnits === "4000"), "btc fee swept");
  assert.ok(ops.sends.find((s) => s.to === "tr-eth" && s.amountBaseUnits === "60000"), "eth fee swept");
  assert.equal(book.orderStatus("o1").state, "done");
});

test("partial fills: two takers, remaining tracked, order closes when consumed", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops);
  const f1 = await book.fillOrder("o1", { fillId: "f1", taker: "T1", giveAmount: "400000", receiveTo: "t1-btc", refundTo: "t1-eth" });
  assert.equal(book.orderStatus("o1").giveRemaining, "600000"); // reserved immediately
  assert.equal(f1.depositAmount, "6000000"); // 400000 * 15
  ops.setDeposit(f1.depositAddress, 1, "6000000");
  await book.tick();
  assert.equal(ops.sends.find((s) => s.to === "t1-btc")!.amountBaseUnits, "395400"); // 400000-1600-3000

  const f2 = await book.fillOrder("o1", { fillId: "f2", taker: "T2", giveAmount: "600000", receiveTo: "t2-btc", refundTo: "t2-eth" });
  assert.equal(book.orderStatus("o1").giveRemaining, "0");
  ops.setDeposit(f2.depositAddress, 1, "9000000");
  await book.tick();
  assert.equal(book.orderStatus("o1").state, "done");
});

test("over-fill refused", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops);
  await book.fillOrder("o1", { fillId: "f1", taker: "T1", giveAmount: "700000", receiveTo: "a", refundTo: "b" });
  await assert.rejects(
    () => book.fillOrder("o1", { fillId: "f2", taker: "T2", giveAmount: "400000", receiveTo: "c", refundTo: "d" }),
    /exceeds remaining/,
  );
});

test("unpaid fill releases its reservation back to the order", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const book = new OrderBook(db, ops, cfg(), () => now);
  await openOrder(book, ops, 7 * 86400); // long-lived order so only the FILL expires
  await book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "400000", receiveTo: "x", refundTo: "y" });
  assert.equal(book.orderStatus("o1").giveRemaining, "600000");
  now = 1000 + 3601; // fill deposit window (1h) passed, taker never paid; order still open
  await book.tick();
  assert.equal(book.orderStatus("o1").giveRemaining, "1000000"); // released back to the order
  assert.equal(ops.sends.length, 0); // nothing moved
});

test("expiry refunds the unfilled remainder to the maker (minus gas, no fee)", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const book = new OrderBook(db, ops, cfg(), () => now);
  await openOrder(book, ops);
  now = 1000 + 3601; // order expired, never filled
  await book.tick();
  const refund = ops.sends.find((s) => s.to === "m-btc")!;
  assert.ok(refund, "maker refunded the give");
  assert.equal(refund.amountBaseUnits, "998500"); // 1,000,000 − ceil(1000*1.5), NO fee
  assert.equal(book.orderStatus("o1").state, "refunded");
});

test("idempotent: ticking a settled fill repeatedly never double-pays", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops);
  const f = await book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "1000000", receiveTo: "t-btc", refundTo: "t-eth" });
  ops.setDeposit(f.depositAddress, 1, "15000000");
  await book.tick();
  await book.tick();
  await book.tick();
  assert.equal(ops.sends.length, 4); // taker payout + maker payout + 2 fee sweeps
});

test("reportDeposit: write-once txid lets a plain-RPC deposit confirm", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  const o = await book.createOrder({
    orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "m-eth", refundTo: "m-btc", expirySec: 3600,
  });
  assert.equal(book.reportDeposit("order", "o1", "rawtx-1"), true);
  assert.equal(book.reportDeposit("order", "o1", "rawtx-2"), false); // write-once: not overwritten
  assert.equal(book.orderStatus("o1").state, "pending_deposit");
  // The watcher verifies the deposit on-chain regardless of the reported txid.
  ops.setDeposit(o.depositAddress, 1, "1000000", "rawtx-1");
  await book.tick();
  assert.equal(book.orderStatus("o1").state, "open");
});

test("reportDeposit: refused once the deposit is resolved / unknown id", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops); // deposits + opens o1
  assert.throws(() => book.reportDeposit("order", "o1", "late"), /already resolved/);
  assert.throws(() => book.reportDeposit("order", "nope", "x"), /not found/);
});

test("fail-closed: create refused when a chain isn't permitted", async () => {
  const db = openDb(":memory:");
  const book = new OrderBook(db, new StubChainOps(), cfg({ mainnetEnabled: true, legalReview: { completed: false } }), () => 1000);
  await assert.rejects(
    () => book.createOrder({ orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1", wantChain: "eth", wantAsset: "ETH", wantAmount: "1", receiveTo: "a", refundTo: "b", expirySec: 3600 }),
    /not permitted/,
  );
});

// A ChainOps that is live only for an explicit allow-set (mirrors HotKeyChainOps,
// where a chain is live only with a hot key + endpoint). Everything else is
// fail-closed and must be refused at CREATE — never handed a bad deposit address.
class PartialOps extends StubChainOps {
  constructor(private readonly liveSet: Set<string>) { super(); }
  configuredChains(): string[] { return [...this.liveSet]; }
  isLive(chain: string): boolean { return this.liveSet.has(chain); }
}

test("fail-closed: create refused (no bad address) when a chain has no live signer", async () => {
  const db = openDb(":memory:");
  const ops = new PartialOps(new Set(["btc"])); // eth has no signer
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  assert.deepEqual(book.liveChains(), ["btc"]);
  await assert.rejects(
    () => book.createOrder({ orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1", wantChain: "eth", wantAsset: "ETH", wantAmount: "1", receiveTo: "a", refundTo: "b", expirySec: 3600 }),
    /not available/,
  );
  // No row was written, so nothing can later be handed a bad deposit address.
  assert.equal(book.all().length, 0);
});

test("deposit dedup is CHAIN-SCOPED: a txid claimed on one chain doesn't block the same shared address on another", async () => {
  const db = openDb(":memory:");
  // A signer whose deposit address is the SAME string on every chain — exactly the
  // EVM float key (index 0), which derives one identical 0x address across all EVM
  // chains. Dedup matching by address ALONE would leak a txid across chains.
  class SharedAddrOps extends StubChainOps {
    async depositAddress(_chain: string, _swapId: string, _idx: number) {
      return { address: "0xFLOAT" };
    }
  }
  const ops = new SharedAddrOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  // Order A gives btc; order B gives eth. Both land on the shared 0xFLOAT address.
  const a = await book.createOrder({
    orderId: "oA", maker: "A", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "a-eth", refundTo: "a-btc", expirySec: 3600,
  });
  const b = await book.createOrder({
    orderId: "oB", maker: "B", giveChain: "eth", giveAsset: "ETH", giveAmount: "500000",
    wantChain: "btc", wantAsset: "BTC", wantAmount: "50000", receiveTo: "b-btc", refundTo: "b-eth", expirySec: 3600,
  });
  assert.equal(a.depositAddress, "0xFLOAT");
  assert.equal(b.depositAddress, "0xFLOAT");

  // A's btc deposit confirms carrying a txid.
  ops.setDeposit("0xFLOAT", 1, "1000000", "SHARED_TX");
  await book.tick();
  assert.equal(book.orderStatus("oA").state, "open");

  // B's eth deposit sits at the same address string but on a DIFFERENT chain. The
  // stub reports the same "SHARED_TX"; chain-scoped dedup must NOT exclude it for
  // B (eth), so B confirms. Address-only dedup would wrongly strand B forever.
  await book.tick();
  assert.equal(book.orderStatus("oB").state, "open", "eth order must not be blocked by a btc txid at the same address");
});

test("fill refused when a leg's signer is gone (both legs must be live)", async () => {
  const db = openDb(":memory:");
  const ops = new PartialOps(new Set(["btc", "eth"]));
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  const o = await openOrder(book, ops); // o1 open, both legs live
  // eth signer disappears — a taker who would deposit eth + be paid btc is refused.
  (ops as any).liveSet = new Set(["btc"]);
  await assert.rejects(
    () => book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "500000", receiveTo: "t-btc", refundTo: "t-eth" }),
    /not available/,
  );
  // No fill row was created and the order's remaining is untouched (the reservation
  // happens after the guard, in the same transaction, so a refusal reserves nothing).
  const st = book.orderStatus("o1");
  assert.equal(st.fills.length, 0);
  assert.equal(st.giveRemaining, "1000000");
  void o;
});
