import { test } from "node:test";
import assert from "node:assert/strict";
import { HDKey } from "@scure/bip32";
import {
  bip32Master,
  bip32CkdPriv,
  deriveEvmKey,
  evmAddressFromPriv,
  signLegacyTx,
  recoverLegacySender,
  legacyTxNonce,
  EvmHotSigner,
  type EvmRpc,
} from "../src/chains/evm";

const SEED = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";

// ---- FUND-SAFETY: derivation cross-check against an INDEPENDENT library ------
// A wrong derivation would send/detect funds at the wrong address and lose them,
// so we pin our hand-rolled BIP32 (@noble primitives) against @scure/bip32 — a
// separate, audited BIP32 implementation — for many indices, private key AND
// address. If these ever diverge, the build fails before any funds can move.
test("FUND SAFETY: EVM derivation matches @scure/bip32 (private key + address) for many indices", () => {
  const hd = HDKey.fromMasterSeed(Buffer.from(SEED, "hex"));
  for (const idx of [0, 1, 2, 3, 5, 17, 100, 1000, 65535, 1_000_000]) {
    const mine = deriveEvmKey(SEED, idx);
    const child = hd.derive(`m/44'/60'/0'/0/${idx}`);
    const theirPriv = "0x" + Buffer.from(child.privateKey!).toString("hex");
    assert.equal(mine.privateKeyHex, theirPriv, `priv mismatch at index ${idx}`);
    // Independent address path: @scure pubkey → keccak, via our address fn fed
    // the @scure private key, must equal our fully-derived address.
    const theirAddr = evmAddressFromPriv(BigInt(theirPriv));
    assert.equal(mine.address, theirAddr, `address mismatch at index ${idx}`);
  }
});

// ---- FUND-SAFETY: distinct id → distinct address, same id → same address -----
test("FUND SAFETY: each deposit index derives a UNIQUE, STABLE address", () => {
  const seen = new Map<string, number>();
  for (let idx = 1; idx <= 2000; idx++) {
    const a = deriveEvmKey(SEED, idx).address;
    assert.ok(!seen.has(a), `address collision at index ${idx} (also index ${seen.get(a)})`);
    seen.set(a, idx);
    // deterministic: re-deriving the same index gives the same address (recovery).
    assert.equal(deriveEvmKey(SEED, idx).address, a);
  }
  // index 0 (the float/primary) is distinct from every per-swap index.
  assert.ok(!seen.has(deriveEvmKey(SEED, 0).address));
});

test("BIP32 spec Test Vector 1: m/0' private key", () => {
  // Published BIP-0032 vector (seed 000102…0f), chain m/0'.
  const master = bip32Master(Buffer.from("000102030405060708090a0b0c0d0e0f", "hex"));
  const child = bip32CkdPriv(master, 0x80000000); // 0'
  const hex = child.k.toString(16).padStart(64, "0");
  assert.equal(hex, "edb2e14f9ee77d26dd93b4ecede8d16ed408ce149b6cd80b0715a2d911a0afea");
});

test("evmAddressFromPriv matches known private-key→address vectors", () => {
  // privkey 1 and the EIP-155 example key — both well-known.
  assert.equal(evmAddressFromPriv(1n), "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf");
  assert.equal(
    evmAddressFromPriv(BigInt("0x4646464646464646464646464646464646464646464646464646464646464646")),
    "0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f",
  );
});

test("signLegacyTx reproduces the EIP-155 reference transaction byte-for-byte", () => {
  // The exact example from EIP-155 (nonce 9, 20 gwei, 21000 gas, 1 ETH, chainId 1).
  const raw = signLegacyTx(
    {
      nonce: 9n,
      gasPrice: 20000000000n,
      gasLimit: 21000n,
      to: "0x3535353535353535353535353535353535353535",
      value: 1000000000000000000n,
      chainId: 1n,
    },
    "0x4646464646464646464646464646464646464646464646464646464646464646",
  );
  assert.equal(
    raw,
    "0xf86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a7640000" +
      "8025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276" +
      "a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83",
  );
  // And the signature recovers to that key's address (proves WHO can spend it).
  assert.equal(recoverLegacySender(raw), "0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f");
});

// A scriptable EVM JSON-RPC stub: a per-(address,block) balance model + a
// recorded eth_sendRawTransaction.
class StubEvmRpc implements EvmRpc {
  tip = 100;
  finalized = 90;
  nonce = 3n;
  gasPrice = 1_000_000_000n;
  chainId = 8453n; // Base
  readonly sent: string[] = [];
  private bal = new Map<string, bigint>(); // `${addr}@${blockNum}` → wei
  setBalanceAt(addr: string, blockNum: number, wei: bigint): void {
    this.bal.set(`${addr.toLowerCase()}@${blockNum}`, wei);
  }
  async call(method: string, params: unknown[]): Promise<any> {
    switch (method) {
      case "eth_blockNumber":
        return "0x" + this.tip.toString(16);
      case "eth_getBlockByNumber":
        return { number: "0x" + this.finalized.toString(16) };
      case "eth_getBalance": {
        const [addr, tag] = params as [string, string];
        const bn = Number.parseInt(tag, 16);
        return "0x" + (this.bal.get(`${addr.toLowerCase()}@${bn}`) ?? 0n).toString(16);
      }
      case "eth_getTransactionCount":
        return "0x" + this.nonce.toString(16);
      case "eth_gasPrice":
        return "0x" + this.gasPrice.toString(16);
      case "eth_chainId":
        return "0x" + this.chainId.toString(16);
      case "eth_sendRawTransaction": {
        this.sent.push((params as string[])[0]);
        return "0xfeedface";
      }
      default:
        throw new Error("unexpected rpc " + method);
    }
  }
}

test("depositStatus: balance detection via eth_getBalance at the settled block", async () => {
  const rpc = new StubEvmRpc();
  const signer = new EvmHotSigner({ seedHex: SEED, rpc, settled: "finalized" });
  const addr = (await signer.depositAddress("swap", 7)).address;

  // (a) nothing anywhere → unseen.
  assert.deepEqual(await signer.depositStatus({ address: addr }), { confirmations: 0, amountBaseUnits: "0" });

  // (b) funds present ONLY at the tip, not yet at the settled block → unconfirmed.
  rpc.setBalanceAt(addr, rpc.tip, 10n);
  assert.deepEqual(await signer.depositStatus({ address: addr }), { confirmations: 0, amountBaseUnits: "0" });

  // (c) an UNDER-deposit at the settled block is reported honestly; the engine's
  //     amount gate (>= deposit_amount) is what rejects it.
  rpc.setBalanceAt(addr, rpc.finalized, 5n);
  let st = await signer.depositStatus({ address: addr });
  assert.equal(st.amountBaseUnits, "5");
  assert.equal(st.confirmations, rpc.tip - rpc.finalized); // 10 (depth of settled block)

  // (d) exact/over at the settled block → full amount, confirmed depth.
  rpc.setBalanceAt(addr, rpc.finalized, 1_000_000n);
  st = await signer.depositStatus({ address: addr });
  assert.equal(st.amountBaseUnits, "1000000");
  assert.equal(st.confirmations, 10);
});

test("depositStatus: fail-closed when the settled tag is unavailable", async () => {
  const rpc = new StubEvmRpc();
  // Simulate an RPC without 'finalized' support.
  rpc.call = async (m: string, _p: unknown[]) => {
    if (m === "eth_blockNumber") return "0x64";
    if (m === "eth_getBlockByNumber") return null;
    if (m === "eth_getBalance") return "0xde0b6b3a7640000"; // 1 ETH, would look funded
    throw new Error(m);
  };
  const signer = new EvmHotSigner({ seedHex: SEED, rpc, settled: "finalized" });
  assert.deepEqual(await signer.depositStatus({ address: "0xabc" }), { confirmations: 0, amountBaseUnits: "0" });
});

test("depositStatus: tip−N settled tag (chains without finalized/safe)", async () => {
  const rpc = new StubEvmRpc();
  const signer = new EvmHotSigner({ seedHex: SEED, rpc, settled: { tipMinus: 12 } });
  const addr = (await signer.depositAddress("swap", 3)).address;
  rpc.setBalanceAt(addr, rpc.tip - 12, 777n);
  const st = await signer.depositStatus({ address: addr });
  assert.equal(st.amountBaseUnits, "777");
  assert.equal(st.confirmations, 12);
});

test("send: payout is signed FROM the derived key at fromIndex (direct escrow)", async () => {
  const rpc = new StubEvmRpc();
  const signer = new EvmHotSigner({ seedHex: SEED, rpc });
  const to = deriveEvmKey(SEED, 999).address;

  // fromIndex 42 → the broadcast tx must be signed by the key at index 42.
  const r = await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "123456", fromIndex: 42 });
  assert.equal(r.txid, "0xfeedface");
  assert.equal(recoverLegacySender(rpc.sent[0]), deriveEvmKey(SEED, 42).address);

  // fromIndex null (legacy / float) → the primary key at index 0.
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "1", fromIndex: null });
  assert.equal(recoverLegacySender(rpc.sent[1]), deriveEvmKey(SEED, 0).address);
});

test("send: back-to-back sends from ONE address get sequential nonces (RPC pending lag)", async () => {
  const rpc = new StubEvmRpc();
  rpc.nonce = 3n; // the node's pending count never advances in this stub (lag model)
  const signer = new EvmHotSigner({ seedHex: SEED, rpc });
  const to = deriveEvmKey(SEED, 999).address;

  // A settlement's payout + fee sweep both spend fromIndex 7. The node keeps
  // answering pending=3; the signer must still hand out 3 then 4, not 3 then 3.
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "100", fromIndex: 7 });
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "40", fromIndex: 7 });
  assert.equal(legacyTxNonce(rpc.sent[0]), 3n, "payout nonce");
  assert.equal(legacyTxNonce(rpc.sent[1]), 4n, "fee-sweep nonce must not collide with the payout");

  // A DIFFERENT address is tracked independently → starts from the chain's count.
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "5", fromIndex: 8 });
  assert.equal(legacyTxNonce(rpc.sent[2]), 3n, "a fresh address uses the chain pending count");

  // When the chain's pending count overtakes the local tracker (restart / external
  // tx), the signer follows the chain rather than reusing a stale low nonce.
  rpc.nonce = 9n;
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "1", fromIndex: 7 });
  assert.equal(legacyTxNonce(rpc.sent[3]), 9n, "chain pending wins when it is ahead");
});

test("send: a broadcast failure does NOT burn the nonce (retry reuses it)", async () => {
  const rpc = new StubEvmRpc();
  rpc.nonce = 5n;
  let failNext = true;
  const base = rpc.call.bind(rpc);
  rpc.call = async (m: string, p: unknown[]) => {
    if (m === "eth_sendRawTransaction" && failNext) {
      failNext = false;
      throw new Error("replacement transaction underpriced");
    }
    return base(m, p);
  };
  const signer = new EvmHotSigner({ seedHex: SEED, rpc });
  const to = deriveEvmKey(SEED, 999).address;
  await assert.rejects(() => signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "1", fromIndex: 2 }));
  // The retry must reuse nonce 5 (the failed send never advanced the counter).
  await signer.send({ chain: "base", to, asset: "ETH", amountBaseUnits: "1", fromIndex: 2 });
  assert.equal(legacyTxNonce(rpc.sent[0]), 5n);
});

test("deriveEvmKey rejects out-of-range / hardened indices and tiny seeds", () => {
  assert.throws(() => deriveEvmKey(SEED, -1));
  assert.throws(() => deriveEvmKey(SEED, 0x80000000));
  assert.throws(() => deriveEvmKey("00", 0)); // seed too short
});
