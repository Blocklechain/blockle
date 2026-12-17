import { test } from "node:test";
import assert from "node:assert/strict";
import { HotKeyChainOps, type ChainSigner } from "../src/chainops";

const fakeSigner: ChainSigner = {
  async depositAddress(swapId, idx) {
    return { address: `eth:${swapId}:${idx}` };
  },
  async depositStatus() {
    return { confirmations: 9, amountBaseUnits: "123" };
  },
  async send(req) {
    return { txid: `ethtx:${req.to}` };
  },
};

test("HotKeyChainOps dispatches to the registered per-chain signer", async () => {
  const ops = new HotKeyChainOps(new Map([["ethereum", fakeSigner]]));
  assert.deepEqual(ops.configuredChains(), ["ethereum"]);
  const st = await ops.depositStatus("ethereum", { address: "x" });
  assert.equal(st.confirmations, 9);
  const r = await ops.send({ chain: "ethereum", to: "0xabc", asset: "ETH", amountBaseUnits: "1" });
  assert.equal(r.txid, "ethtx:0xabc");
});

test("HotKeyChainOps is fail-closed for an unregistered chain", async () => {
  const ops = new HotKeyChainOps(new Map());
  // No signer → deposit reads as unseen, and any send throws (never moves funds).
  const st = await ops.depositStatus("solana", { address: "x" });
  assert.equal(st.confirmations, 0);
  await assert.rejects(
    () => ops.send({ chain: "solana", to: "s", asset: "SOL", amountBaseUnits: "1" }),
    /no hot-key signer/,
  );
});
