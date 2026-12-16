// BTC + Sui legs wired into the swap state machine. The engine stays generic
// (chain is a string), but the lock instruction must carry the per-chain HTLC
// semantics each leg needs. CRITICAL invariant: EVERY leg locks against the ONE
// canonical sha256 hashlock H = sha256(s). The counterparty building the second
// leg only ever learns H (never the secret s), so it could not compute any other
// hash of s (e.g. hash160) — a differently-hashed leg would be unbuildable and
// the swap non-atomic. Bitcoin's committed builder uses OP_SHA256 <H> OP_EQUAL for
// exactly this reason. (Regression: legHints once returned hash160 for BTC — a bug.)

import { test } from "node:test";
import assert from "node:assert/strict";
import * as crypto from "crypto";

import { loadConfig } from "../src/config";
import { openDb } from "../src/db";
import { SwapEngine, legHints } from "../src/swaps";

function engine() {
  const cfg = loadConfig({ dbPath: ":memory:" });
  return new SwapEngine(openDb(cfg.dbPath));
}

test("legHints: BTC locks against the canonical sha256 hashlock (NOT hash160) + unix CLTV", () => {
  const sha = "b".repeat(64);
  const h = legHints("bitcoin", sha);
  assert.equal(h.hashAlgo, "sha256");
  assert.equal(h.hashlock, sha, "BTC leg uses the same sha256 H as every other leg");
  assert.equal(h.timelockKind, "unixTime");
});

test("legHints: Bitcoin-Script forks (ltc/doge/bch) also use sha256", () => {
  const sha = "c".repeat(64);
  for (const chain of ["litecoin", "dogecoin", "bitcoincash", "bch", "ltc", "doge"]) {
    const h = legHints(chain, sha);
    assert.equal(h.hashAlgo, "sha256", `${chain} hashAlgo`);
    assert.equal(h.hashlock, sha, `${chain} hashlock`);
  }
});

test("legHints: Kaspa uses sha256 with a block-height timelock", () => {
  const sha = "d".repeat(64);
  const h = legHints("kaspa", sha);
  assert.equal(h.hashAlgo, "sha256");
  assert.equal(h.hashlock, sha);
  assert.equal(h.timelockKind, "blockHeight", "Kaspa script CLTV is height-based");
});

test("legHints: Sui uses the canonical sha256 hashlock", () => {
  const sha = "a".repeat(64);
  const h = legHints("sui", sha);
  assert.equal(h.hashAlgo, "sha256");
  assert.equal(h.hashlock, sha);
  assert.equal(h.timelockKind, "unixTime");
});

test("BTC->SUI swap: both lock steps carry the SAME sha256 hashlock", () => {
  const e = engine();
  const MAKER = "bc1qmaker";
  const TAKER = "0xsuitaker";
  const swap = e.create({
    market: "BTC/SUI",
    maker: MAKER,
    taker: TAKER,
    makerLeg: { chain: "bitcoin", amount: "100000", recipient: TAKER },
    takerLeg: { chain: "sui", amount: "1000000000", recipient: MAKER },
    feeBps: 10,
  });

  // maker (BTC) lock instruction: sha256 algo, canonical hashlock
  const mStep = e.step(swap.swapId, MAKER, "poll");
  assert.equal(mStep.action, "lock");
  assert.equal(mStep.chain, "bitcoin");
  assert.equal(mStep.payload!.hashAlgo, "sha256");
  assert.equal(mStep.payload!.hashlock, swap.hashlock, "BTC leg locks against the canonical sha256 H");
  assert.equal(mStep.payload!.timelockKind, "unixTime");

  e.step(swap.swapId, MAKER, "locked", { lockRef: "btctx" });

  // taker (Sui) lock instruction: sha256 algo, SAME canonical hashlock
  const tStep = e.step(swap.swapId, TAKER, "poll");
  assert.equal(tStep.action, "lock");
  assert.equal(tStep.chain, "sui");
  assert.equal(tStep.payload!.hashAlgo, "sha256");
  assert.equal(tStep.payload!.hashlock, swap.hashlock);

  // both legs committed to the identical H — the taker could build its leg purely
  // from the published H, which is the whole point.
  assert.equal(mStep.payload!.hashlock, tStep.payload!.hashlock, "both legs share one sha256 hashlock");

  // the single preimage, revealed on withdraw, satisfies BOTH legs (sha256(s) == H)
  e.step(swap.swapId, TAKER, "locked", { lockRef: "suiobj" });
  const w = e.step(swap.swapId, MAKER, "poll");
  assert.equal(w.action, "withdraw");
  const preimage = w.payload!.preimage as string;
  const sha = crypto.createHash("sha256").update(Buffer.from(preimage, "hex")).digest("hex");
  assert.equal(sha, swap.hashlock, "revealed preimage hashes (sha256) to the canonical hashlock");
});
