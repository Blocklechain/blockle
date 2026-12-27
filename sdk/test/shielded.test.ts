// Unit tests for the SDK's shielded-send reach (sdk/src/shielded.ts).
//
// These pin the address + memo framing to consensus (byte-identical to the
// Rust node CLI and blockle-node::shielded) and prove the fail-closed gating:
// a shielded send with no prover must throw, never silently become public.
//
// Pure TS — no wasm needed — so it runs with `node --test` after tsc.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  ZADDR_PREFIX,
  KEM_EK_LEN,
  KEM_CT_LEN,
  KEM_DK_LEN,
  MEMO_LEN,
  parseShieldedAddress,
  isShieldedAddress,
  resolveShieldedSend,
  ShieldedProverUnavailableError,
  type ShieldedProver,
  type ShieldedSendRequest,
} from "../src/shielded";

// A valid 1184-byte (2368 hex char) ML-KEM-768 encapsulation-key payload.
const EK_HEX = "ab".repeat(KEM_EK_LEN);
const ZADDR = ZADDR_PREFIX + EK_HEX;

test("KEM/memo sizes match consensus (SPEC §6)", () => {
  assert.equal(KEM_EK_LEN, 1184);
  assert.equal(KEM_CT_LEN, 1088);
  assert.equal(KEM_DK_LEN, 2400);
  assert.equal(MEMO_LEN, 1088 + 8 + 32); // kem_ct || enc(value) || tag
});

test("parseShieldedAddress accepts a well-formed zblockpk address", () => {
  const z = parseShieldedAddress(ZADDR);
  assert.equal(z.address, ZADDR);
  assert.equal(z.ekHex, EK_HEX);
  assert.ok(isShieldedAddress(ZADDR));
});

test("parseShieldedAddress rejects malformed addresses", () => {
  // wrong prefix (a transparent block1… address)
  assert.throws(() => parseShieldedAddress("block1" + EK_HEX), /must start with/);
  // non-hex payload
  assert.throws(() => parseShieldedAddress(ZADDR_PREFIX + "zz".repeat(KEM_EK_LEN)), /valid hex/);
  // wrong length (truncated)
  assert.throws(() => parseShieldedAddress(ZADDR_PREFIX + "ab".repeat(100)), /expected 1184/);
  // empty payload
  assert.throws(() => parseShieldedAddress(ZADDR_PREFIX), /expected 1184/);
  // not a string-ish address
  assert.ok(!isShieldedAddress("nope"));
  assert.ok(!isShieldedAddress(""));
});

test("resolveShieldedSend FAILS CLOSED when no prover is configured", () => {
  const req: ShieldedSendRequest = { to: ZADDR, amount: 100_000_000n, fee: 1000n };
  assert.throws(() => resolveShieldedSend(null, req), ShieldedProverUnavailableError);
  assert.throws(() => resolveShieldedSend(undefined, req), ShieldedProverUnavailableError);
});

test("resolveShieldedSend validates the request before reaching a prover", () => {
  const prover: ShieldedProver = {
    async buildShieldedSend() {
      throw new Error("prover should not be called on invalid input");
    },
  };
  // bad recipient address is rejected even with a prover present
  assert.throws(
    () => resolveShieldedSend(prover, { to: "block1abc", amount: 1n, fee: 0n }),
    /must start with/,
  );
  // non-positive amount
  assert.throws(
    () => resolveShieldedSend(prover, { to: ZADDR, amount: 0n, fee: 0n }),
    /amount must be positive/,
  );
  // negative fee
  assert.throws(
    () => resolveShieldedSend(prover, { to: ZADDR, amount: 1n, fee: -1n }),
    /fee must be non-negative/,
  );
});

test("resolveShieldedSend returns the prover for a valid shielded request", () => {
  const prover: ShieldedProver = {
    async buildShieldedSend() {
      return { txid: "deadbeef", raw: "00", fee: 1000n };
    },
  };
  const got = resolveShieldedSend(prover, { to: ZADDR, amount: 5n, fee: 1000n });
  assert.equal(got, prover);
});
