import { test } from "node:test";
import assert from "node:assert/strict";
import { KaspaHotSigner, kaspaChainEnv, type KaspaHotSignerDeps } from "../src/chains/kaspa";
import { ZkasHotSigner, zkasChainEnv, type ZkasHotSignerDeps } from "../src/chains/zkas";
import type { AddressTx } from "../src/chains/block";

// ---- Kaspa -----------------------------------------------------------------

function kaspaDeps(history: AddressTx[], tipDaa: number, sends: any[]): KaspaHotSignerDeps {
  return {
    now: () => 1000,
    node: {
      getTipDaa: async () => tipDaa,
      getAddressHistory: async () => history,
    },
    wallet: {
      address: () => "kaspa:hot",
      send: async (to, amt) => {
        sends.push({ to, amt });
        return { txid: `ktx:${sends.length}` };
      },
    },
  };
}

test("kaspa signer: deposit scan matches by amount+time, confirmations from DAA", async () => {
  const sends: any[] = [];
  const history: AddressTx[] = [
    { txid: "k1", net: "500000", time: 2000, height: 100 }, // too small
    { txid: "k2", net: "2000000", time: 2000, height: 90 }, // qualifies
  ];
  const s = new KaspaHotSigner(kaspaDeps(history, 100, sends));
  const inst = await s.depositAddress("swapX", 1);
  assert.equal(inst.address, "kaspa:hot");
  assert.equal(inst.memo, "swapX:1");

  const st = await s.depositStatus({ address: "kaspa:hot", memo: "swapX:1", amountExpected: "2000000", sinceTs: 1500 });
  assert.equal(st.amountBaseUnits, "2000000");
  assert.equal(st.confirmations, 100 - 90 + 1);

  // A query for a different address can never see the hot deposit.
  const other = await s.depositStatus({ address: "kaspa:someoneelse", amountExpected: "2000000" });
  assert.equal(other.confirmations, 0);
});

test("kaspa signer: send is fail-closed on bad input, else returns a txid", async () => {
  const sends: any[] = [];
  const s = new KaspaHotSigner(kaspaDeps([], 0, sends));
  await assert.rejects(s.send({ chain: "block", to: "x", asset: "KAS", amountBaseUnits: "1" }), /refusing a block/);
  await assert.rejects(s.send({ chain: "kaspa", to: "", asset: "KAS", amountBaseUnits: "1" }), /missing destination/);
  await assert.rejects(s.send({ chain: "kaspa", to: "kaspa:dst", asset: "KAS", amountBaseUnits: "0" }), /non-positive/);
  const r = await s.send({ chain: "kaspa", to: "kaspa:dst", asset: "KAS", amountBaseUnits: "123" });
  assert.equal(r.txid, "ktx:1");
  assert.deepEqual(sends[0], { to: "kaspa:dst", amt: 123n });
});

test("kaspaChainEnv: gated on a 32-byte key + REST url", () => {
  assert.equal(kaspaChainEnv({} as any), null);
  assert.equal(kaspaChainEnv({ ESCROW_HOTKEY_KASPA: "abcd", ESCROW_NODE_KASPA: "http://x" } as any), null); // short key
  const ok = kaspaChainEnv({ ESCROW_HOTKEY_KASPA: "ab".repeat(32), ESCROW_NODE_KASPA: "http://x" } as any);
  assert.ok(ok && ok.restUrl === "http://x");
});

// ---- ZKAS ------------------------------------------------------------------

function zkasDeps(notes: AddressTx[], tip: number, sends: any[]): ZkasHotSignerDeps {
  return {
    now: () => 1000,
    wallet: {
      address: async () => "zkas:hot",
      tipHeight: async () => tip,
      receivedNotes: async () => notes,
      send: async (to, amt) => {
        sends.push({ to, amt });
        return { txid: `ztx:${sends.length}` };
      },
    },
  };
}

test("zkas signer: received-note scan + confirmations, fail-closed send", async () => {
  const sends: any[] = [];
  const notes: AddressTx[] = [{ txid: "z1", net: "700000", time: 2000, height: 50 }];
  const s = new ZkasHotSigner(zkasDeps(notes, 55, sends));
  const inst = await s.depositAddress("swapZ", 0);
  assert.equal(inst.address, "zkas:hot");

  const st = await s.depositStatus({ address: "zkas:hot", memo: "swapZ:0", amountExpected: "700000", sinceTs: 1500 });
  assert.equal(st.amountBaseUnits, "700000");
  assert.equal(st.confirmations, 55 - 50 + 1);

  await assert.rejects(s.send({ chain: "zkas", to: "", asset: "ZKAS", amountBaseUnits: "1" }), /missing destination/);
  const r = await s.send({ chain: "zkas", to: "zkas:dst", asset: "ZKAS", amountBaseUnits: "500000" });
  assert.equal(r.txid, "ztx:1");
  assert.deepEqual(sends[0], { to: "zkas:dst", amt: 500000n });
});

test("zkasChainEnv: gated on a walletd URL (no seed in this process)", () => {
  assert.equal(zkasChainEnv({} as any), null);
  const ok = zkasChainEnv({ ESCROW_WALLETD_ZKAS: "http://127.0.0.1:8501" } as any);
  assert.ok(ok && ok.walletdUrl === "http://127.0.0.1:8501");
});
