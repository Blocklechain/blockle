// BLOCK relayer hot-wallet signer for the custodial escrow service.
//
// BLOCK is single-key ML-DSA — there is NO HD derivation (deriving a child key
// would mean deriving a spend key), so the relayer has exactly ONE shared hot
// address for every swap and every side. Deposits to that address therefore
// cannot be told apart by address; we disambiguate them with an ADDRESS-SCAN:
// match an incoming tx that pays >= the amount this side owes, seen since the
// swap was created, and not already attributed to another side. This mirrors a
// UTXO signer's depositStatus, adapted to a shared address.
//
// Signing + tx encoding go through the in-repo SDK (@blockle/agent-sdk), which
// wraps the audited blockle-wasm ML-DSA engine. This module NEVER hand-rolls
// ML-DSA or tx bytes, and NEVER logs key material. The secret key lives inside
// the SDK's BlockSigner (this process); nothing here ever prints it.

import type {
  ChainSigner,
  DepositInstruction,
  DepositQuery,
  DepositStatus,
  SendRequest,
  SendResult,
} from "../chainops";

/** One row of an address's on-chain history, as the node's
 *  GET /explorer/address/{addr} returns it (`net` > 0 = received). */
export interface AddressTx {
  txid: string;
  /** net base units to the scanned address (positive = received). */
  net: number | string;
  /** unix seconds the tx was first seen / mined. */
  time: number;
  /** block height; <= 0 / missing = still in the mempool (0 confirmations). */
  height: number;
}

export interface DepositScan {
  /** the deposit must pay at least this many base units to count. */
  amountExpected: bigint;
  /** ignore anything seen strictly before this unix-seconds time. */
  sinceTs: number;
  /** txids already attributed elsewhere — never matched again. */
  excludeTxids?: Iterable<string>;
}

export interface DepositMatch {
  txid: string;
  /** the net this tx paid the address, base units (string). */
  amountBaseUnits: string;
  time: number;
  height: number;
}

function toBig(v: number | string | undefined): bigint {
  if (v === undefined || v === null) return 0n;
  if (typeof v === "number") return BigInt(Math.trunc(v));
  try {
    return BigInt(v);
  } catch {
    return 0n;
  }
}

/**
 * Pure address-scan matcher. Over an address's history, pick the deposit that
 * pays >= `amountExpected`, was seen at/after `sinceTs`, and is not excluded.
 * The EARLIEST qualifying deposit wins (stable tiebreak on txid) so attribution
 * is deterministic and independent of history ordering. Returns null when none
 * qualifies — the caller then reads the deposit as unseen (fail-closed).
 */
export function matchDeposit(history: readonly AddressTx[], scan: DepositScan): DepositMatch | null {
  const exclude = new Set<string>();
  for (const t of scan.excludeTxids ?? []) exclude.add(t);

  let best: { tx: AddressTx; net: bigint; time: number } | null = null;
  for (const tx of history ?? []) {
    if (!tx || typeof tx.txid !== "string") continue;
    if (exclude.has(tx.txid)) continue;
    const net = toBig(tx.net);
    if (net <= 0n || net < scan.amountExpected) continue;
    const time = Number(tx.time ?? 0);
    if (time < scan.sinceTs) continue;
    if (
      !best ||
      time < best.time ||
      (time === best.time && tx.txid < best.tx.txid)
    ) {
      best = { tx, net, time };
    }
  }
  if (!best) return null;
  return {
    txid: best.tx.txid,
    amountBaseUnits: best.net.toString(),
    time: best.time,
    height: Number(best.tx.height ?? 0),
  };
}

/** raw <-> display txid: reverse a 32-byte (64-hex) value, else return as-is. */
function reverseHex(hex: string): string {
  const clean = hex.startsWith("0x") ? hex.slice(2) : hex;
  if (clean.length !== 64 || /[^0-9a-fA-F]/.test(clean)) return hex;
  let out = "";
  for (let i = clean.length - 2; i >= 0; i -= 2) out += clean.slice(i, i + 2);
  return out;
}

/** A party-reported txid may be in raw OR display (reversed) form; try both. */
function txidCandidates(txid: string): string[] {
  const r = reverseHex(txid);
  return r === txid ? [txid] : [txid, r];
}

function matchByTxid(
  history: readonly AddressTx[],
  candidates: string[],
  exclude: Set<string>,
): DepositMatch | null {
  const want = new Set(candidates);
  for (const tx of history ?? []) {
    if (!tx || typeof tx.txid !== "string") continue;
    if (exclude.has(tx.txid)) continue;
    if (!want.has(tx.txid)) continue;
    const net = toBig(tx.net);
    if (net <= 0n) continue; // a hint that isn't actually a credit is ignored
    return { txid: tx.txid, amountBaseUnits: net.toString(), time: Number(tx.time ?? 0), height: Number(tx.height ?? 0) };
  }
  return null;
}

// ---- the chain reader + wallet the signer needs (injected) -----------------
// Kept as a narrow interface so the signer is testable against a stub node and
// so this service never compile- or install-couples to the wasm build. The
// production wiring (makeBlockHotSigner) adapts an @blockle/agent-sdk
// BlockleAgent to these two methods.

export interface BlockNode {
  /** chain tip height (for confirmation math). */
  getHeight(): Promise<number>;
  /** the address's received/sent history. */
  getAddressInfo(address: string): Promise<{ history?: AddressTx[] }>;
}

export interface BlockWallet {
  /** the relayer's single shared hot address. */
  address(): string;
  /** build + sign + broadcast a BLOCK transfer; returns the raw-hex txid. */
  send(to: string, amountBaseUnits: bigint, fee: bigint): Promise<{ txid: string }>;
}

export interface BlockHotSignerDeps {
  node: BlockNode;
  wallet: BlockWallet;
  /** flat fee (base units) for a relayer BLOCK transfer. Default 1000. The
   *  payout math uses the per-chain config gas cost (>= this), so the relayer is
   *  never out of pocket. */
  sendFee?: bigint;
  now?: () => number;
}

/** SDK default transfer fee (see agent.send). */
export const BLOCK_DEFAULT_FEE = 1000n;

/**
 * ChainSigner for BLOCK over a single shared ML-DSA hot address. Fail-closed:
 * a deposit it can't positively match reads as unseen (0 confirmations), and a
 * malformed/empty send throws rather than moving funds.
 */
export class BlockHotSigner implements ChainSigner {
  private readonly hotAddress: string;
  private readonly sendFee: bigint;
  private readonly now: () => number;
  // Cross-swap attribution for the ONE shared address: txid -> the swap-side key
  // that first claimed it. A txid claimed by one side is excluded for every
  // other side, so two swaps sharing the hot address can never both be credited
  // the same incoming deposit.
  private readonly claimed = new Map<string, string>();
  // sinceTs fallback per key, recorded when a deposit address is handed out (in
  // case the caller does not thread the swap's creation time).
  private readonly sinceByKey = new Map<string, number>();

  constructor(private deps: BlockHotSignerDeps) {
    this.hotAddress = deps.wallet.address();
    this.sendFee = deps.sendFee ?? BLOCK_DEFAULT_FEE;
    this.now = deps.now ?? (() => Math.floor(Date.now() / 1000));
  }

  /** The relayer's address. */
  address(): string {
    return this.hotAddress;
  }

  /**
   * The deposit instruction for a swap side. BLOCK has no HD derivation, so this
   * is the ONE shared hot address for every side; the memo carries the swap-side
   * key (`<swapId>:<idx>`) so the scanner keeps per-side attribution stable.
   */
  async depositAddress(swapId: string, idx: number): Promise<DepositInstruction> {
    const memo = `${swapId}:${idx}`;
    if (!this.sinceByKey.has(memo)) this.sinceByKey.set(memo, this.now());
    return { address: this.hotAddress, memo };
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    // A query for any address other than our hot address can never see a deposit.
    if (where.address && where.address !== this.hotAddress) {
      return { confirmations: 0, amountBaseUnits: "0" };
    }
    const key = where.memo || where.address || this.hotAddress;

    let tip: number;
    let history: AddressTx[];
    try {
      const [h, info] = await Promise.all([
        this.deps.node.getHeight(),
        this.deps.node.getAddressInfo(this.hotAddress),
      ]);
      tip = Number(h ?? 0);
      history = (info?.history ?? []) as AddressTx[];
    } catch {
      // node unreachable → treat as unseen (fail-closed; never credit on error).
      return { confirmations: 0, amountBaseUnits: "0" };
    }

    const amountExpected = toBig(where.amountExpected);
    const sinceTs = where.sinceTs ?? this.sinceByKey.get(key) ?? 0;

    // txids claimed by OTHER keys are off-limits for this side.
    const exclude = new Set<string>();
    for (const [txid, owner] of this.claimed) if (owner !== key) exclude.add(txid);
    for (const t of where.excludeTxids ?? []) exclude.add(t);

    // Hint path: a party reported a deposit txid. Honor it (either orientation);
    // fall back to the amount-scan when the hint isn't (yet) in history.
    let match: DepositMatch | null = null;
    if (where.txid) match = matchByTxid(history, txidCandidates(where.txid), exclude);
    if (!match) {
      match = matchDeposit(history, { amountExpected, sinceTs, excludeTxids: exclude });
    }
    if (!match) return { confirmations: 0, amountBaseUnits: "0" };

    this.claimed.set(match.txid, key); // sticky: this side owns this tx from now on
    const confirmations = match.height > 0 ? Math.max(0, tip - match.height + 1) : 0;
    return { confirmations, amountBaseUnits: match.amountBaseUnits, txid: match.txid };
  }

  async send(req: SendRequest): Promise<SendResult> {
    // Fail-closed on anything unexpected: a wrong chain, no destination, or a
    // non-positive / unparseable amount must throw, never move funds.
    if (req.chain && req.chain !== "block") {
      throw new Error(`block signer refusing a ${req.chain} send (fail-closed)`);
    }
    if (!req.to) throw new Error("block send: missing destination (fail-closed)");
    let amount: bigint;
    try {
      amount = BigInt(req.amountBaseUnits);
    } catch {
      throw new Error("block send: invalid amount (fail-closed)");
    }
    if (amount <= 0n) throw new Error("block send: non-positive amount (fail-closed)");
    const res = await this.deps.wallet.send(req.to, amount, this.sendFee);
    if (!res || !res.txid) throw new Error("block send: wallet returned no txid (fail-closed)");
    return { txid: res.txid };
  }
}

// ---- env gating + production factory ---------------------------------------

export interface BlockChainEnv {
  secretHex: string;
  publicHex: string;
  nodeUrl: string;
}

/**
 * Parse the BLOCK relayer hot key. BLOCK is ML-DSA: signing needs BOTH the
 * secret and the public key (the public key is large and NOT derivable from the
 * secret via the wasm engine), so the hot key must carry both. Accepted forms:
 *   - JSON  {"secret":"<hex>","public":"<hex>"}
 *   - "<secretHex>:<publicHex>"
 *   - "<secretHex>"  with the public key in `pubEnv` (ESCROW_PUBKEY_BLOCK)
 * Returns null when a usable pair is not present (→ fail-closed). Never logs.
 */
export function parseBlockHotKey(raw: string, pubEnv = ""): { secretHex: string; publicHex: string } | null {
  const s = (raw ?? "").trim();
  if (!s) return null;
  if (s.startsWith("{")) {
    try {
      const o = JSON.parse(s) as { secret?: unknown; public?: unknown };
      if (o && typeof o.secret === "string" && typeof o.public === "string" && o.secret && o.public) {
        return { secretHex: o.secret, publicHex: o.public };
      }
    } catch {
      /* fall through to null */
    }
    return null;
  }
  if (s.includes(":")) {
    const i = s.indexOf(":");
    const secretHex = s.slice(0, i).trim();
    const publicHex = s.slice(i + 1).trim();
    return secretHex && publicHex ? { secretHex, publicHex } : null;
  }
  const pub = (pubEnv ?? "").trim();
  return pub ? { secretHex: s, publicHex: pub } : null;
}

/**
 * The BLOCK leg is LIVE only when BOTH ESCROW_HOTKEY_BLOCK (carrying a usable
 * key pair) and ESCROW_NODE_BLOCK are set; otherwise this returns null and the
 * registry leaves `block` out (fail-closed). The key is read straight from the
 * env here and NEVER logged.
 */
export function blockChainEnv(env: NodeJS.ProcessEnv = process.env): BlockChainEnv | null {
  const raw = (env.ESCROW_HOTKEY_BLOCK ?? "").trim();
  const nodeUrl = (env.ESCROW_NODE_BLOCK ?? "").trim();
  if (!raw || !nodeUrl) return null;
  const keys = parseBlockHotKey(raw, (env.ESCROW_PUBKEY_BLOCK ?? "").trim());
  if (!keys) return null;
  return { secretHex: keys.secretHex, publicHex: keys.publicHex, nodeUrl };
}

/** Locate the in-repo SDK entry without a package.json dependency (which would
 *  couple this service's install to the wasm build). */
function resolveSdkEntry(): string | null {
  const fs = require("fs") as typeof import("fs");
  const path = require("path") as typeof import("path");
  let dir = __dirname;
  for (let i = 0; i < 8; i++) {
    const cand = path.join(dir, "sdk", "dist", "src", "index.js");
    if (fs.existsSync(cand)) return cand;
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return null;
}

function loadSdk(): any {
  const candidates = ["@blockle/agent-sdk", resolveSdkEntry()].filter(Boolean) as string[];
  let lastErr: unknown;
  for (const c of candidates) {
    try {
      return require(c);
    } catch (e) {
      lastErr = e;
    }
  }
  throw new Error(
    "block signer: @blockle/agent-sdk is not built — run `cd sdk && npm install && npm run build` " +
      `(and build blockle-wasm first). Leaving BLOCK fail-closed. (${String((lastErr as Error)?.message ?? lastErr)})`,
  );
}

/**
 * Build the production BLOCK signer by wrapping an @blockle/agent-sdk
 * BlockleAgent (which holds the ML-DSA hot key and does all signing). Pass
 * `opts.deps` in tests to inject a stub node/wallet instead. Throws (→ caller
 * fails closed) when the SDK isn't built.
 */
export function makeBlockHotSigner(
  cfg: BlockChainEnv,
  opts: { siteUrl?: string; sendFee?: bigint; deps?: BlockHotSignerDeps } = {},
): BlockHotSigner {
  if (opts.deps) return new BlockHotSigner(opts.deps);
  const sdk = loadSdk();
  const agent = new sdk.BlockleAgent({ nodeUrl: cfg.nodeUrl, siteUrl: opts.siteUrl || cfg.nodeUrl });
  // Keys live inside the SDK signer, in this process, and are never logged.
  agent.importWallet(cfg.secretHex, cfg.publicHex);
  const deps: BlockHotSignerDeps = {
    sendFee: opts.sendFee,
    wallet: {
      address: () => agent.address(),
      send: async (to: string, amount: bigint, fee: bigint) => {
        const r = await agent.send(to, amount, fee);
        return { txid: r.txid };
      },
    },
    node: {
      getHeight: () => agent.node.getHeight(),
      getAddressInfo: (address: string) => agent.node.getAddress(address),
    },
  };
  return new BlockHotSigner(deps);
}
