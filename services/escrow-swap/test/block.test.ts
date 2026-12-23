import { test } from "node:test";
import assert from "node:assert/strict";
import * as path from "node:path";
import * as fs from "node:fs";
import {
  matchDeposit,
  BlockHotSigner,
  blockChainEnv,
  parseBlockHotKey,
  BLOCK_DEFAULT_FEE,
  type AddressTx,
  type BlockNode,
  type BlockWallet,
} from "../src/chains/block";

// ---- stubs (no live node is ever contacted) --------------------------------

class StubNode implements BlockNode {
  constructor(
    public tip: number,
    public history: AddressTx[],
    public addr: string,
  ) {}
  async getHeight(): Promise<number> {
    return this.tip;
  }
  async getAddressInfo(address: string): Promise<{ history?: AddressTx[] }> {
    // model a real node: only the hot address carries this history.
    return { history: address === this.addr ? this.history : [] };
  }
}

class StubWallet implements BlockWallet {
  readonly sends: Array<{ to: string; amount: bigint; fee: bigint }> = [];
  constructor(private addr: string) {}
  address(): string {
    return this.addr;
  }
  async send(to: string, amount: bigint, fee: bigint): Promise<{ txid: string }> {
    this.sends.push({ to, amount, fee });
    return { txid: `blocktx:${this.sends.length}` };
  }
}

const HOT = "block1relayerhotaddressxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

function signer(history: AddressTx[], tip = 100, sendFee?: bigint) {
  const wallet = new StubWallet(HOT);
  const node = new StubNode(tip, history, HOT);
  const s = new BlockHotSigner({ node, wallet, sendFee, now: () => 1000 });
  return { s, wallet, node };
}

// ---- pure address-scan matcher ---------------------------------------------

test("matchDeposit: matches a received tx paying >= amountExpected, after sinceTs", () => {
  const hist: AddressTx[] = [
    { txid: "a", net: 500000, time: 2000, height: 90 },
    { txid: "b", net: 1000000, time: 2100, height: 95 },
  ];
  const m = matchDeposit(hist, { amountExpected: 1000000n, sinceTs: 1000 });
  assert.ok(m);
  assert.equal(m!.txid, "b");
  assert.equal(m!.amountBaseUnits, "1000000");
  assert.equal(m!.height, 95);
});

test("matchDeposit: skips too-small, too-old, excluded, and non-credit txs", () => {
  const hist: AddressTx[] = [
    { txid: "small", net: 999999, time: 2000, height: 90 }, // below expected
    { txid: "old", net: 2000000, time: 500, height: 80 }, // before sinceTs
    { txid: "spend", net: -3000000, time: 2000, height: 88 }, // outgoing
    { txid: "dupe", net: 2000000, time: 2000, height: 89 }, // excluded
    { txid: "good", net: 1000000, time: 2050, height: 91 },
  ];
  const m = matchDeposit(hist, {
    amountExpected: 1000000n,
    sinceTs: 1000,
    excludeTxids: ["dupe"],
  });
  assert.ok(m);
  assert.equal(m!.txid, "good");
});

test("matchDeposit: the earliest qualifying deposit wins (stable, order-independent)", () => {
  const hist: AddressTx[] = [
    { txid: "later", net: 1000000, time: 2200, height: 97 },
    { txid: "earlier", net: 1000000, time: 2100, height: 95 },
    { txid: "earliest", net: 5000000, time: 2000, height: 93 },
  ];
  const m = matchDeposit(hist, { amountExpected: 1000000n, sinceTs: 0 });
  assert.equal(m!.txid, "earliest");
});

test("matchDeposit: returns null when nothing qualifies", () => {
  const hist: AddressTx[] = [{ txid: "a", net: 10, time: 2000, height: 90 }];
  assert.equal(matchDeposit(hist, { amountExpected: 1000000n, sinceTs: 0 }), null);
  assert.equal(matchDeposit([], { amountExpected: 1n, sinceTs: 0 }), null);
});

test("matchDeposit: string net values parse exactly (BigInt, no float loss)", () => {
  const big = "900000000000000000"; // 0.9 BLOCK-sized, beyond 2^53
  const hist: AddressTx[] = [{ txid: "big", net: big, time: 2000, height: 90 }];
  const m = matchDeposit(hist, { amountExpected: BigInt(big), sinceTs: 0 });
  assert.equal(m!.amountBaseUnits, big);
});

// ---- BlockHotSigner: deposit address (single shared ML-DSA hot address) -----

test("depositAddress: ONE shared hot address for every swap/side, memo carries the key", async () => {
  const { s } = signer([]);
  const a0 = await s.depositAddress("s1", 0);
  const a1 = await s.depositAddress("s1", 1);
  const b0 = await s.depositAddress("s2", 0);
  assert.equal(a0.address, HOT);
  assert.equal(a1.address, HOT);
  assert.equal(b0.address, HOT); // no HD derivation — same address across swaps
  assert.equal(a0.memo, "s1:0");
  assert.equal(a1.memo, "s1:1");
  assert.equal(b0.memo, "s2:0");
});

// ---- BlockHotSigner: deposit address-scan + confirmation math ---------------

test("depositStatus: scans the hot address and returns confirmations + amount", async () => {
  const hist: AddressTx[] = [{ txid: "dep", net: 2000000, time: 1500, height: 95 }];
  const { s } = signer(hist, 100);
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(st.amountBaseUnits, "2000000");
  assert.equal(st.confirmations, 6); // tip 100 - height 95 + 1
});

test("depositStatus: a deposit below the expected amount is NOT credited (fail-closed)", async () => {
  const hist: AddressTx[] = [{ txid: "dep", net: 1999999, time: 1500, height: 95 }];
  const { s } = signer(hist, 100);
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(st.confirmations, 0);
  assert.equal(st.amountBaseUnits, "0");
});

test("depositStatus: a mempool deposit (height 0) reads 0 confirmations but the amount is seen", async () => {
  const hist: AddressTx[] = [{ txid: "dep", net: 2000000, time: 1500, height: 0 }];
  const { s } = signer(hist, 100);
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(st.confirmations, 0);
  assert.equal(st.amountBaseUnits, "2000000");
});

test("depositStatus: a query for a different address never sees a deposit", async () => {
  const hist: AddressTx[] = [{ txid: "dep", net: 2000000, time: 1500, height: 95 }];
  const { s } = signer(hist, 100);
  const st = await s.depositStatus({ address: "block1someoneelse", amountExpected: "1", sinceTs: 0 });
  assert.equal(st.confirmations, 0);
  assert.equal(st.amountBaseUnits, "0");
});

test("depositStatus: two swaps sharing the ONE address never both claim one deposit", async () => {
  // A single incoming 2,000,000 deposit; two swap sides both expect >= that.
  const hist: AddressTx[] = [{ txid: "only", net: 2000000, time: 1500, height: 95 }];
  const { s } = signer(hist, 100);
  const a = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(a.amountBaseUnits, "2000000"); // side s1:0 claims it
  const b = await s.depositStatus({ address: HOT, memo: "s2:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(b.confirmations, 0, "side s2:0 cannot be credited the same tx");
  assert.equal(b.amountBaseUnits, "0");
  // s1:0 re-reading still owns its tx (sticky attribution, idempotent).
  const a2 = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000", sinceTs: 1000 });
  assert.equal(a2.amountBaseUnits, "2000000");
});

test("depositStatus: honors a party-reported txid hint in either orientation", async () => {
  const raw = "aa".repeat(32); // 64-hex
  const display = raw
    .match(/../g)!
    .reverse()
    .join(""); // reversed form the explorer would show
  const hist: AddressTx[] = [
    { txid: "noise", net: 10, time: 1500, height: 90 },
    { txid: display, net: 777, time: 1500, height: 98 },
  ];
  const { s } = signer(hist, 100);
  // Party reports the RAW txid; history has the DISPLAY form — must still match.
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", txid: raw, amountExpected: "1000000", sinceTs: 0 });
  assert.equal(st.amountBaseUnits, "777");
  assert.equal(st.confirmations, 3);
});

test("depositStatus: falls back to the sinceTs recorded at depositAddress time", async () => {
  // No sinceTs in the query → uses the time the address was handed out (1000).
  const hist: AddressTx[] = [
    { txid: "pre", net: 2000000, time: 500, height: 90 }, // before address issued
    { txid: "post", net: 2000000, time: 1500, height: 95 }, // after
  ];
  const { s } = signer(hist, 100);
  await s.depositAddress("s1", 0); // records sinceTs = now() = 1000 for "s1:0"
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "2000000" });
  assert.equal(st.amountBaseUnits, "2000000");
  assert.equal(st.confirmations, 6); // matched "post" (height 95), not "pre"
});

test("depositStatus: a node error reads as unseen, never a spurious credit", async () => {
  const wallet = new StubWallet(HOT);
  const node: BlockNode = {
    async getHeight() {
      throw new Error("node down");
    },
    async getAddressInfo() {
      return { history: [] };
    },
  };
  const s = new BlockHotSigner({ node, wallet });
  const st = await s.depositStatus({ address: HOT, memo: "s1:0", amountExpected: "1", sinceTs: 0 });
  assert.equal(st.confirmations, 0);
  assert.equal(st.amountBaseUnits, "0");
});

// ---- BlockHotSigner: send shaping ------------------------------------------

test("send: shapes a BLOCK transfer (to, bigint amount, fee) and returns the txid", async () => {
  const { s, wallet } = signer([], 100, 2500n);
  const res = await s.send({ chain: "block", to: "block1payee", asset: "BLOCK", amountBaseUnits: "1989000" });
  assert.equal(res.txid, "blocktx:1");
  assert.equal(wallet.sends.length, 1);
  assert.equal(wallet.sends[0].to, "block1payee");
  assert.equal(wallet.sends[0].amount, 1989000n);
  assert.equal(wallet.sends[0].fee, 2500n);
});

test("send: default fee is the SDK transfer fee when none is configured", async () => {
  const { s, wallet } = signer([]);
  await s.send({ chain: "block", to: "block1payee", asset: "BLOCK", amountBaseUnits: "100" });
  assert.equal(wallet.sends[0].fee, BLOCK_DEFAULT_FEE);
});

test("send: fail-closed on wrong chain, missing destination, or non-positive/invalid amount", async () => {
  const { s, wallet } = signer([]);
  await assert.rejects(
    () => s.send({ chain: "ethereum", to: "0xabc", asset: "ETH", amountBaseUnits: "1" }),
    /fail-closed/,
  );
  await assert.rejects(
    () => s.send({ chain: "block", to: "", asset: "BLOCK", amountBaseUnits: "1" }),
    /fail-closed/,
  );
  await assert.rejects(
    () => s.send({ chain: "block", to: "block1x", asset: "BLOCK", amountBaseUnits: "0" }),
    /fail-closed/,
  );
  await assert.rejects(
    () => s.send({ chain: "block", to: "block1x", asset: "BLOCK", amountBaseUnits: "-5" }),
    /fail-closed/,
  );
  await assert.rejects(
    () => s.send({ chain: "block", to: "block1x", asset: "BLOCK", amountBaseUnits: "notanumber" }),
    /fail-closed/,
  );
  assert.equal(wallet.sends.length, 0, "nothing was ever sent");
});

// ---- env gating (fail-closed) ----------------------------------------------

test("parseBlockHotKey: accepts JSON, colon, and secret+pubEnv forms; rejects partials", () => {
  assert.deepEqual(parseBlockHotKey('{"secret":"aa","public":"bb"}'), { secretHex: "aa", publicHex: "bb" });
  assert.deepEqual(parseBlockHotKey("aa:bb"), { secretHex: "aa", publicHex: "bb" });
  assert.deepEqual(parseBlockHotKey("aa", "bb"), { secretHex: "aa", publicHex: "bb" });
  assert.equal(parseBlockHotKey(""), null);
  assert.equal(parseBlockHotKey("aa"), null); // secret only, no public → unusable
  assert.equal(parseBlockHotKey('{"secret":"aa"}'), null);
});

test("blockChainEnv: LIVE only when BOTH a usable key pair and the node URL are set", () => {
  assert.equal(blockChainEnv({} as NodeJS.ProcessEnv), null);
  assert.equal(
    blockChainEnv({ ESCROW_HOTKEY_BLOCK: "aa:bb" } as unknown as NodeJS.ProcessEnv),
    null,
    "no node URL → fail-closed",
  );
  assert.equal(
    blockChainEnv({ ESCROW_NODE_BLOCK: "http://127.0.0.1:8445" } as unknown as NodeJS.ProcessEnv),
    null,
    "no key → fail-closed",
  );
  const live = blockChainEnv({
    ESCROW_HOTKEY_BLOCK: "aa:bb",
    ESCROW_NODE_BLOCK: "http://127.0.0.1:8445",
  } as unknown as NodeJS.ProcessEnv);
  assert.deepEqual(live, { secretHex: "aa", publicHex: "bb", nodeUrl: "http://127.0.0.1:8445" });
});

// ---- address derivation against a known vector (needs the built SDK) --------

test("address derived from a known public-key vector matches the golden address", (t) => {
  const vec = JSON.parse(
    fs.readFileSync(path.join(__dirname, "..", "..", "test", "fixtures", "block-key-vector.json"), "utf8"),
  ) as { publicKey: string; address: string };

  // The SDK's BlockSigner.import derives the address purely from the PUBLIC key
  // (wasm.address_from_pubkey) — no secret is needed to verify derivation, so
  // none is committed. Load the in-repo SDK if it's been built; skip otherwise.
  let BlockSigner: any;
  try {
    let dir = __dirname;
    let entry: string | null = null;
    for (let i = 0; i < 8 && !entry; i++) {
      const cand = path.join(dir, "sdk", "dist", "src", "signer.js");
      if (fs.existsSync(cand)) entry = cand;
      const parent = path.dirname(dir);
      if (parent === dir) break;
      dir = parent;
    }
    if (!entry) {
      t.skip("@blockle/agent-sdk not built (run `cd sdk && npm install && npm run build`)");
      return;
    }
    BlockSigner = require(entry).BlockSigner;
  } catch (e) {
    t.skip(`SDK not loadable: ${String((e as Error).message)}`);
    return;
  }

  // A placeholder secret is fine: import() derives the address from the public
  // key alone. Nothing sensitive is used or committed.
  const derived = BlockSigner.import("00", vec.publicKey).address();
  assert.equal(derived, vec.address);
});
