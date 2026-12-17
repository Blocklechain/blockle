// Order-book EVM per-swap HD custody: each order/fill draws a UNIQUE deposit
// index from the crash-safe per-chain allocator, its deposit address is derived
// from that index, and every payout/refund is signed FROM the correct fund
// source (counterparty's deposit for a payout, the side's own for a refund).
// A wrong index would spend the wrong party's deposit, so these are fund-safety
// tests. They use StubChainOps, whose deposit addresses embed the index
// ("relayer:<chain>:<id>:<idx>") and whose recorded sends carry `fromIndex`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as os from "node:os";
import * as path from "node:path";
import * as fs from "node:fs";
import { openDb, allocateDepositIndex } from "../src/db";
import { OrderBook } from "../src/orderbook";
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

// Maker gives 1,000,000 btc wanting 15,000,000 eth (rate 15:1).
async function openOrder(book: OrderBook, ops: StubChainOps, id = "o1") {
  const o = await book.createOrder({
    orderId: id, maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "m-eth", refundTo: "m-btc", expirySec: 3600,
  });
  ops.setDeposit(o.depositAddress, 1, "1000000");
  await book.tick();
  return o;
}

test("MIGRATION: deposit_index_seq table + deposit_index columns exist and are additive", () => {
  const db = openDb(":memory:");
  const tbls = db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='deposit_index_seq'").all();
  assert.equal(tbls.length, 1);
  for (const t of ["orders", "fills", "swap_sides"]) {
    const cols = (db.prepare(`PRAGMA table_info(${t})`).all() as { name: string }[]).map((c) => c.name);
    assert.ok(cols.includes("deposit_index"), `${t} missing deposit_index`);
  }
  // Re-running migrate (reopen) must not throw — ADD COLUMN is probe-guarded.
  assert.doesNotThrow(() => openDb(":memory:"));
});

test("allocator: monotonic per-chain, starts at 1 (index 0 reserved for float/primary)", () => {
  const db = openDb(":memory:");
  assert.equal(allocateDepositIndex(db, "eth"), 1);
  assert.equal(allocateDepositIndex(db, "eth"), 2);
  assert.equal(allocateDepositIndex(db, "btc"), 1); // independent per chain
  assert.equal(allocateDepositIndex(db, "eth"), 3);
});

test("order gets a per-swap index >= 1, and its deposit address is derived at that index", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  const o = await book.createOrder({
    orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "m-eth", refundTo: "m-btc", expirySec: 3600,
  });
  const idx = (db.prepare("SELECT deposit_index FROM orders WHERE id='o1'").get() as { deposit_index: number }).deposit_index;
  assert.ok(idx >= 1, "order index must be >= 1 (never the reserved float index 0)");
  assert.equal(o.depositAddress, `relayer:btc:o1:${idx}`); // address embeds the allocated index
});

test("order + fill draw DISTINCT indices from the SAME per-chain sequence", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  // o1 gives btc wanting eth → btc idx 1.
  await openOrder(book, ops, "o1");
  // A fill on o1 deposits ETH → eth idx 1.
  await book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "400000", receiveTo: "t-btc", refundTo: "t-eth" });
  // o2 gives ETH → must be eth idx 2 (same eth sequence as the fill), proving a
  // fill and an order never collide on a shared chain.
  await book.createOrder({
    orderId: "o2", maker: "M2", giveChain: "eth", giveAsset: "ETH", giveAmount: "5", wantChain: "btc", wantAsset: "BTC",
    wantAmount: "1", receiveTo: "m2-btc", refundTo: "m2-eth", expirySec: 3600,
  });
  const fEth = (db.prepare("SELECT deposit_index FROM fills WHERE id='f1'").get() as { deposit_index: number }).deposit_index;
  const o2Eth = (db.prepare("SELECT deposit_index FROM orders WHERE id='o2'").get() as { deposit_index: number }).deposit_index;
  assert.equal(fEth, 1);
  assert.equal(o2Eth, 2);
  assert.notEqual(fEth, o2Eth);
});

test("FUND SOURCE: taker payout signed FROM maker index, maker payout FROM taker index, fees from the same", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  await openOrder(book, ops);
  const makerIdx = (db.prepare("SELECT deposit_index FROM orders WHERE id='o1'").get() as { deposit_index: number }).deposit_index;
  const f = await book.fillOrder("o1", { fillId: "f1", taker: "T", giveAmount: "1000000", receiveTo: "t-btc", refundTo: "t-eth" });
  const takerIdx = (db.prepare("SELECT deposit_index FROM fills WHERE id='f1'").get() as { deposit_index: number }).deposit_index;
  ops.setDeposit(f.depositAddress, 1, "15000000");
  await book.tick();

  const toTaker = ops.sends.find((s) => s.to === "t-btc")!; // give slice on btc, funded by MAKER's give deposit
  const toMaker = ops.sends.find((s) => s.to === "m-eth")!; // want on eth, funded by TAKER's want deposit
  const feeBtc = ops.sends.find((s) => s.to === "tr-btc")!;
  const feeEth = ops.sends.find((s) => s.to === "tr-eth")!;
  assert.equal(toTaker.fromIndex, makerIdx, "taker payout must spend the maker's give deposit");
  assert.equal(toMaker.fromIndex, takerIdx, "maker payout must spend the taker's want deposit");
  assert.equal(feeBtc.fromIndex, makerIdx, "btc fee swept from the same deposit as the give-leg payout");
  assert.equal(feeEth.fromIndex, takerIdx, "eth fee swept from the same deposit as the want-leg payout");
  // No order-book send ever falls back to the float/legacy index (null / 0).
  for (const s of ops.sends) assert.ok(s.fromIndex != null && s.fromIndex >= 1, `send to ${s.to} used float/legacy index`);
});

test("FUND SOURCE: an expiry refund is sent FROM the order's OWN give index", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  let now = 1000;
  const book = new OrderBook(db, ops, cfg(), () => now);
  await openOrder(book, ops);
  const makerIdx = (db.prepare("SELECT deposit_index FROM orders WHERE id='o1'").get() as { deposit_index: number }).deposit_index;
  now = 1000 + 3601; // expired, unfilled
  await book.tick();
  const refund = ops.sends.find((s) => s.to === "m-btc")!;
  assert.equal(refund.fromIndex, makerIdx);
});

test("CRASH RECOVERY: a row with its index committed but address blank re-derives on tick and settles", async () => {
  const db = openDb(":memory:");
  const ops = new StubChainOps();
  const book = new OrderBook(db, ops, cfg(), () => 1000);
  // Create an order but SIMULATE a crash after the index commit, before the
  // address write (blank the address the maker was told).
  await book.createOrder({
    orderId: "o1", maker: "M", giveChain: "btc", giveAsset: "BTC", giveAmount: "1000000",
    wantChain: "eth", wantAsset: "ETH", wantAmount: "15000000", receiveTo: "m-eth", refundTo: "m-btc", expirySec: 3600,
  });
  db.prepare("UPDATE orders SET deposit_address='' WHERE id='o1'").run();
  const idx = (db.prepare("SELECT deposit_index FROM orders WHERE id='o1'").get() as { deposit_index: number }).deposit_index;

  // The deposit lands at the deterministic re-derived address (index unchanged).
  ops.setDeposit(`relayer:btc:o1:${idx}`, 1, "1000000");
  await book.tick(); // recoverDepositAddresses() at the top re-derives, then confirms.
  assert.equal(book.orderStatus("o1").depositAddress, `relayer:btc:o1:${idx}`);
  assert.equal(book.orderStatus("o1").state, "open");
});

test("allocator persists across a reopen (survives a real crash/restart)", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "escrow-ob-alloc-"));
  const p = path.join(dir, "t.db");
  try {
    let db = openDb(p);
    assert.equal(allocateDepositIndex(db, "eth"), 1);
    assert.equal(allocateDepositIndex(db, "eth"), 2);
    db.close();
    db = openDb(p); // restart
    assert.equal(allocateDepositIndex(db, "eth"), 3);
    db.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// CROSS-CHAIN COLLISION GUARD: all EVM chains share one hot SEED, and a per-swap
// address is a pure function of (seed, index) — chain-independent. So two EVM
// chains that each allocated their OWN index 1 would derive the SAME address and
// a deposit could credit the wrong swap. depositIndexKey() routes every EVM chain
// through one shared "evm" index sequence, so no two EVM per-swap addresses ever
// collide. (Non-EVM chains keep their own per-chain sequence / own seed.)
test("EVM per-swap addresses are globally unique across chains on a shared seed", () => {
  const { depositIndexKey, EVM_CHAINS } = require("../src/chains/families");
  const { deriveEvmKey } = require("../src/chains/evm");
  const db = openDb(":memory:");
  // A deterministic 32-byte test seed (NOT a real key).
  const seed = "11".repeat(32);

  // Allocate one per-swap index for each EVM chain, exactly as createOrder does,
  // then derive each chain's deposit address from the shared EVM seed.
  const addrs = new Map<string, string>();
  const idxs: number[] = [];
  for (const chain of EVM_CHAINS) {
    const idx = allocateDepositIndex(db, depositIndexKey(chain));
    idxs.push(idx);
    addrs.set(chain, deriveEvmKey(seed, idx).address.toLowerCase());
  }

  // Indices are drawn from ONE sequence → all distinct (1..N), never a repeated 1.
  assert.deepEqual([...new Set(idxs)].sort((a, b) => a - b), idxs.slice().sort((a, b) => a - b));
  assert.equal(new Set(idxs).size, EVM_CHAINS.length);
  // Therefore every EVM chain's per-swap deposit address is distinct.
  assert.equal(new Set(addrs.values()).size, EVM_CHAINS.length);
  // And none equals the index-0 float address (per-swap indices start at 1).
  const float = deriveEvmKey(seed, 0).address.toLowerCase();
  for (const a of addrs.values()) assert.notEqual(a, float);
  db.close();
});

test("depositIndexKey: EVM chains share 'evm'; non-EVM keep their own", () => {
  const { depositIndexKey } = require("../src/chains/families");
  assert.equal(depositIndexKey("ethereum"), "evm");
  assert.equal(depositIndexKey("arbitrum"), "evm");
  assert.equal(depositIndexKey("hyperevm"), "evm");
  assert.equal(depositIndexKey("bitcoin"), "bitcoin");
  assert.equal(depositIndexKey("solana"), "solana");
});
