// EVM per-swap HD deposit signer — the DIRECT-ESCROW model for EVM chains.
//
// Older swaps shared ONE hot address per chain and told deposits apart by txid;
// on plain JSON-RPC an EVM node can't scan native deposits by txid at all. This
// signer instead derives a UNIQUE deposit address per swap side at
// m/44'/60'/0'/0/<index> (BIP32, secp256k1) from the chain's hot SEED, detects
// the deposit by reading eth_getBalance of that address at a SETTLED block tag
// (finalized / safe / tip−N — reorg-safe, no indexer), and pays out / refunds by
// signing a transaction FROM that address's own derived key. So the funds a party
// deposits never commingle with others' and leave only from the address that
// received them.
//
// Native coins only (BLOCK/ETH on EVM-style chains) — no ERC-20 token transfers.
//
// A WRONG derivation sends funds from (or detects them at) the wrong address and
// is unrecoverable, so the derivation is pinned by tests against BIP32 spec
// vectors, an independent BIP32 library (@scure/bip32), and known privkey→address
// vectors; the tx signer is pinned against the EIP-155 reference transaction.
import { secp256k1 } from "@noble/curves/secp256k1";
import { hmac } from "@noble/hashes/hmac";
import { sha512 } from "@noble/hashes/sha512";
import { keccak_256 } from "@noble/hashes/sha3";
import type { ChainSigner, DepositInstruction, DepositStatus, SendRequest, SendResult } from "../chainops";

const SECP_N = secp256k1.CURVE.n;
const HARDENED = 0x80000000;
// Fixed EVM account path prefix: m/44'/60'/0'/0 ; the per-swap index is appended.
const EVM_PATH_PREFIX = [44 + HARDENED, 60 + HARDENED, 0 + HARDENED, 0];

// ---- byte helpers ----------------------------------------------------------

function hexToBytes(hex: string): Uint8Array {
  const h = hex.startsWith("0x") || hex.startsWith("0X") ? hex.slice(2) : hex;
  if (h.length % 2 !== 0) throw new Error("odd-length hex");
  const out = new Uint8Array(h.length / 2);
  for (let i = 0; i < out.length; i++) {
    const byte = Number.parseInt(h.slice(i * 2, i * 2 + 2), 16);
    if (Number.isNaN(byte)) throw new Error("bad hex");
    out[i] = byte;
  }
  return out;
}
function bytesToHex(b: Uint8Array): string {
  let s = "";
  for (const x of b) s += x.toString(16).padStart(2, "0");
  return s;
}
function ser256(x: bigint): Uint8Array {
  if (x < 0n) throw new Error("negative");
  return hexToBytes(x.toString(16).padStart(64, "0"));
}
function ser32(i: number): Uint8Array {
  const b = new Uint8Array(4);
  b[0] = (i >>> 24) & 0xff;
  b[1] = (i >>> 16) & 0xff;
  b[2] = (i >>> 8) & 0xff;
  b[3] = i & 0xff;
  return b;
}
function concat(...parts: Uint8Array[]): Uint8Array {
  const n = parts.reduce((a, p) => a + p.length, 0);
  const out = new Uint8Array(n);
  let o = 0;
  for (const p of parts) {
    out.set(p, o);
    o += p.length;
  }
  return out;
}
function beToBig(b: Uint8Array): bigint {
  let x = 0n;
  for (const byte of b) x = (x << 8n) | BigInt(byte);
  return x;
}

// ---- BIP32 (secp256k1) private derivation ----------------------------------

export interface Bip32Node {
  k: bigint; // private key scalar
  c: Uint8Array; // chain code (32 bytes)
}

/** BIP32 master node from a seed (HMAC-SHA512 "Bitcoin seed"). */
export function bip32Master(seed: Uint8Array): Bip32Node {
  const I = hmac(sha512, new TextEncoder().encode("Bitcoin seed"), seed);
  const k = beToBig(I.slice(0, 32));
  if (k === 0n || k >= SECP_N) throw new Error("invalid master key (retry seed)");
  return { k, c: I.slice(32) };
}

/** BIP32 CKDpriv: child private node at `index` (>= 0x80000000 is hardened). */
export function bip32CkdPriv(parent: Bip32Node, index: number): Bip32Node {
  const idx = index >>> 0;
  let data: Uint8Array;
  if (idx >= HARDENED) {
    // hardened: 0x00 || ser256(kpar) || ser32(i)
    data = concat(new Uint8Array([0]), ser256(parent.k), ser32(idx));
  } else {
    // normal: serP(point(kpar)) || ser32(i)  (compressed public key, 33 bytes)
    const pub = secp256k1.getPublicKey(ser256(parent.k), true);
    data = concat(pub, ser32(idx));
  }
  const I = hmac(sha512, parent.c, data);
  const IL = beToBig(I.slice(0, 32));
  if (IL >= SECP_N) throw new Error("invalid child (IL >= n) — skip index");
  const ki = (IL + parent.k) % SECP_N;
  if (ki === 0n) throw new Error("invalid child (ki == 0) — skip index");
  return { k: ki, c: I.slice(32) };
}

/** Derive down a path of (already-offset) segments from a seed. */
export function bip32Derive(seed: Uint8Array, segments: number[]): Bip32Node {
  let node = bip32Master(seed);
  for (const seg of segments) node = bip32CkdPriv(node, seg);
  return node;
}

// ---- EVM address -----------------------------------------------------------

/** Lower-case 0x EVM address from a private scalar: keccak256(uncompressed
 *  pubkey X||Y)[-20:]. */
export function evmAddressFromPriv(k: bigint): string {
  const pub = secp256k1.getPublicKey(ser256(k), false); // 65 bytes: 0x04 || X || Y
  const h = keccak_256(pub.slice(1));
  return "0x" + bytesToHex(h.slice(-20));
}

export interface DerivedKey {
  index: number;
  privateKeyHex: string; // 0x-prefixed, 32 bytes
  address: string; // 0x lower-case
}

/** Derive the EVM key at m/44'/60'/0'/0/<index> from a hot SEED (hex). */
export function deriveEvmKey(seedHex: string, index: number): DerivedKey {
  if (!Number.isInteger(index) || index < 0 || index >= HARDENED) {
    throw new Error(`deposit index out of range: ${index}`);
  }
  const seed = hexToBytes(seedHex);
  if (seed.length < 16) throw new Error("hot seed too short (>=16 bytes required)");
  const node = bip32Derive(seed, [...EVM_PATH_PREFIX, index]);
  return { index, privateKeyHex: "0x" + bytesToHex(ser256(node.k)), address: evmAddressFromPriv(node.k) };
}

// ---- RLP + legacy (EIP-155) transaction signing ----------------------------

/** Minimal big-endian, no leading zeros. 0 → empty string. */
function bnBytes(x: bigint): Uint8Array {
  if (x < 0n) throw new Error("negative");
  if (x === 0n) return new Uint8Array(0);
  let h = x.toString(16);
  if (h.length % 2) h = "0" + h;
  return hexToBytes(h);
}
function rlpLenPrefix(len: number, offset: number): Uint8Array {
  if (len < 56) return new Uint8Array([offset + len]);
  const lb = bnBytes(BigInt(len));
  return concat(new Uint8Array([offset + 55 + lb.length]), lb);
}
type RlpItem = Uint8Array | RlpItem[];
export function rlpEncode(item: RlpItem): Uint8Array {
  if (Array.isArray(item)) {
    const payload = concat(...item.map(rlpEncode));
    return concat(rlpLenPrefix(payload.length, 0xc0), payload);
  }
  if (item.length === 1 && item[0] < 0x80) return item;
  return concat(rlpLenPrefix(item.length, 0x80), item);
}

export interface LegacyTx {
  nonce: bigint;
  gasPrice: bigint;
  gasLimit: bigint;
  to: string; // 0x address
  value: bigint;
  data?: Uint8Array;
  chainId: bigint;
}

/** Sign a legacy (type-0, EIP-155) transaction; returns the 0x raw tx. Verified
 *  byte-for-byte against the EIP-155 reference transaction in the tests. */
export function signLegacyTx(tx: LegacyTx, privateKeyHex: string): string {
  const priv = hexToBytes(privateKeyHex);
  const to = hexToBytes(tx.to);
  const data = tx.data ?? new Uint8Array(0);
  const E = bnBytes;
  const sigPayload: RlpItem = [
    E(tx.nonce), E(tx.gasPrice), E(tx.gasLimit), to, E(tx.value), data, E(tx.chainId), new Uint8Array(0), new Uint8Array(0),
  ];
  const sighash = keccak_256(rlpEncode(sigPayload));
  const sig = secp256k1.sign(sighash, priv); // deterministic (RFC6979), low-s
  const v = BigInt(sig.recovery) + tx.chainId * 2n + 35n;
  const raw: RlpItem = [E(tx.nonce), E(tx.gasPrice), E(tx.gasLimit), to, E(tx.value), data, E(v), bnBytes(sig.r), bnBytes(sig.s)];
  return "0x" + bytesToHex(rlpEncode(raw));
}

/** Recover the signer's 0x address from a legacy (EIP-155) raw tx. Used by the
 *  tests to PROVE a signed payout spends from the intended derived address. */
export function recoverLegacySender(rawHex: string): string {
  const raw = hexToBytes(rawHex);
  const fields = rlpDecodeList(raw);
  if (fields.length !== 9) throw new Error("not a legacy tx");
  const [nonce, gasPrice, gasLimit, to, value, data, vB, rB, sB] = fields;
  const v = beToBig(vB);
  const chainId = (v - 35n) / 2n;
  const recovery = Number((v - 35n) % 2n);
  const sigPayload: RlpItem = [nonce, gasPrice, gasLimit, to, value, data, bnBytes(chainId), new Uint8Array(0), new Uint8Array(0)];
  const sighash = keccak_256(rlpEncode(sigPayload));
  const sig = new secp256k1.Signature(beToBig(rB), beToBig(sB)).addRecoveryBit(recovery);
  const pub = sig.recoverPublicKey(sighash).toRawBytes(false); // 65 bytes
  const h = keccak_256(pub.slice(1));
  return "0x" + bytesToHex(h.slice(-20));
}

/** The nonce of a signed legacy tx (first RLP field). Exposed for tests that
 *  assert nonce allocation across back-to-back sends from one address. */
export function legacyTxNonce(rawHex: string): bigint {
  const fields = rlpDecodeList(hexToBytes(rawHex));
  if (fields.length !== 9) throw new Error("not a legacy tx");
  return beToBig(fields[0]);
}

/** Decode one RLP list into its top-level byte-string fields (sufficient for a
 *  legacy tx, whose fields are all byte strings). */
function rlpDecodeList(buf: Uint8Array): Uint8Array[] {
  let p = 0;
  const first = buf[p];
  if (first < 0xc0) throw new Error("not an rlp list");
  let listLen: number;
  if (first <= 0xf7) {
    listLen = first - 0xc0;
    p += 1;
  } else {
    const n = first - 0xf7;
    listLen = Number(beToBig(buf.slice(p + 1, p + 1 + n)));
    p += 1 + n;
  }
  const end = p + listLen;
  const out: Uint8Array[] = [];
  while (p < end) {
    const b = buf[p];
    if (b < 0x80) {
      out.push(buf.slice(p, p + 1));
      p += 1;
    } else if (b <= 0xb7) {
      const len = b - 0x80;
      out.push(buf.slice(p + 1, p + 1 + len));
      p += 1 + len;
    } else if (b <= 0xbf) {
      const n = b - 0xb7;
      const len = Number(beToBig(buf.slice(p + 1, p + 1 + n)));
      out.push(buf.slice(p + 1 + n, p + 1 + n + len));
      p += 1 + n + len;
    } else {
      throw new Error("nested lists not supported");
    }
  }
  return out;
}

// ---- JSON-RPC + the signer --------------------------------------------------

/** Minimal EVM JSON-RPC transport (stubbable in tests). */
export interface EvmRpc {
  call(method: string, params: unknown[]): Promise<any>;
}

/** HTTP JSON-RPC over fetch (loopback / operator-provided endpoint). */
export class HttpEvmRpc implements EvmRpc {
  private id = 0;
  constructor(private url: string) {}
  async call(method: string, params: unknown[]): Promise<any> {
    const res = await fetch(this.url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++this.id, method, params }),
    });
    if (!res.ok) throw new Error(`rpc ${method} http ${res.status}`);
    const j = (await res.json()) as { result?: any; error?: { message?: string } };
    if (j.error) throw new Error(`rpc ${method}: ${j.error.message ?? "error"}`);
    return j.result;
  }
}

export type SettledTag = "finalized" | "safe" | { tipMinus: number };

export interface EvmHotSignerOpts {
  /** Chain hot SEED (hex). Treated as a BIP32 seed; never logged. */
  seedHex: string;
  rpc: EvmRpc;
  /** Which block is considered reorg-safe for crediting a deposit. Post-merge
   *  chains support 'finalized'/'safe'; others use tip−N. Default 'finalized'. */
  settled?: SettledTag;
  /** Native transfer gas limit (21000 for a plain send). */
  gasLimit?: bigint;
}

/** A per-chain EVM relayer signer in the DIRECT-ESCROW (per-swap HD address)
 *  model. Register one in the registry with that chain's hot seed. */
export class EvmHotSigner implements ChainSigner {
  private readonly settled: SettledTag;
  private readonly gasLimit: bigint;
  // Local next-nonce per sender address. A settlement sends TWICE from the same
  // address back-to-back (payout then fee sweep); `eth_sendRawTransaction`
  // returns once the node accepts the tx into its mempool, but a load-balanced or
  // lagging public RPC can still answer the next `eth_getTransactionCount(…,
  // "pending")` with the pre-broadcast count — so both sends would sign the same
  // nonce and the second is rejected ("replacement transaction underpriced" /
  // "nonce too low") or silently dropped. We remember the nonce we just used and
  // never hand out one at or below it for the same address again this process.
  private readonly nextNonce = new Map<string, bigint>();
  // Per-address serialization: the query→sign→broadcast→increment sequence must
  // be atomic across `await`s so two concurrent sends from one address can't read
  // the same tracked nonce. Keyed by address → the tail of a promise chain.
  private readonly sendChain = new Map<string, Promise<unknown>>();
  constructor(private opts: EvmHotSignerOpts) {
    if (!opts.seedHex) throw new Error("EvmHotSigner: empty hot seed (fail-closed)");
    // Fail fast on an unusable seed rather than at first money movement.
    deriveEvmKey(opts.seedHex, 0);
    this.settled = opts.settled ?? "finalized";
    this.gasLimit = opts.gasLimit ?? 21000n;
  }

  /** Run `fn` while holding a per-address lock, so nonce allocation for a given
   *  sender is strictly serialized even if callers overlap. */
  private withAddressLock<T>(address: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.sendChain.get(address) ?? Promise.resolve();
    const run = prev.catch(() => {}).then(fn);
    // Keep the chain alive regardless of this run's outcome; prune when it's the tail.
    this.sendChain.set(address, run);
    void run.catch(() => {}).finally(() => {
      if (this.sendChain.get(address) === run) this.sendChain.delete(address);
    });
    return run;
  }

  /** Unique deposit address for this swap side, derived at the per-swap index. */
  async depositAddress(_swapId: string, index: number): Promise<DepositInstruction> {
    return { address: deriveEvmKey(this.opts.seedHex, index).address };
  }

  /** Detect a native deposit by reading the address balance at a SETTLED block
   *  (finalized / safe / tip−N). The reported `confirmations` is the depth of
   *  that settled block below the tip — a conservative lower bound on the
   *  deposit's confirmations — so the engine's reorg-safe gate holds without any
   *  tx indexing. Balance under the expected amount reads as not-yet-enough; the
   *  engine only credits at/above both the confirmation depth and the amount. */
  async depositStatus(where: { address: string }): Promise<DepositStatus> {
    const tip = await this.blockNumber();
    const settledNum = await this.settledBlock(tip);
    if (settledNum < 0) return { confirmations: 0, amountBaseUnits: "0" }; // settled tag unavailable → fail closed
    const bal = BigInt(await this.opts.rpc.call("eth_getBalance", [where.address, toHexQuantity(settledNum)]));
    if (bal <= 0n) return { confirmations: 0, amountBaseUnits: "0" };
    const confirmations = Math.max(0, tip - settledNum);
    return { confirmations, amountBaseUnits: bal.toString() };
  }

  /** Sign + broadcast a native transfer FROM the derived key at `fromIndex`
   *  (null/undefined → the chain's primary/float key at index 0: used for
   *  relayer-float instant payouts and legacy NULL-index swaps). */
  async send(req: SendRequest): Promise<SendResult> {
    const fromIndex = req.fromIndex ?? 0;
    const key = deriveEvmKey(this.opts.seedHex, fromIndex);
    return this.withAddressLock(key.address, async () => {
      const [nonceHex, gasPriceHex, chainIdHex] = await Promise.all([
        this.opts.rpc.call("eth_getTransactionCount", [key.address, "pending"]),
        this.opts.rpc.call("eth_gasPrice", []),
        this.opts.rpc.call("eth_chainId", []),
      ]);
      // Use the chain's pending count, but never below a nonce we already used
      // for this address in-process (guards the RPC lag described on nextNonce).
      const chainNonce = BigInt(nonceHex);
      const tracked = this.nextNonce.get(key.address);
      const nonce = tracked != null && tracked > chainNonce ? tracked : chainNonce;
      const raw = signLegacyTx(
        {
          nonce,
          gasPrice: BigInt(gasPriceHex),
          gasLimit: this.gasLimit,
          to: req.to,
          value: BigInt(req.amountBaseUnits),
          chainId: BigInt(chainIdHex),
        },
        key.privateKeyHex,
      );
      const txid = await this.opts.rpc.call("eth_sendRawTransaction", [raw]);
      // Only advance the local counter after the node accepts the tx — a throw
      // above leaves the nonce reusable so the retried send doesn't skip a slot.
      this.nextNonce.set(key.address, nonce + 1n);
      return { txid: String(txid) };
    });
  }

  private async blockNumber(): Promise<number> {
    return Number(BigInt(await this.opts.rpc.call("eth_blockNumber", [])));
  }
  private async settledBlock(tip: number): Promise<number> {
    if (typeof this.settled === "object") return Math.max(0, tip - this.settled.tipMinus);
    const blk = await this.opts.rpc.call("eth_getBlockByNumber", [this.settled, false]);
    if (!blk || blk.number == null) {
      // RPC doesn't support the tag → fail closed (no credit) rather than crediting unsafely.
      return -1;
    }
    return Number(BigInt(blk.number));
  }
}

function toHexQuantity(n: number): string {
  if (n < 0) return "0x0";
  return "0x" + n.toString(16);
}
