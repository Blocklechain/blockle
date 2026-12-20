// Kaspa (KAS) relayer hot-wallet signer for the custodial escrow service.
//
// Kaspa is transparent BIP32 secp256k1 with BIP-340 Schnorr P2PK. The relayer
// holds ONE shared hot address (a single derived key), so — exactly like BLOCK —
// deposits can't be told apart by address and are matched by an ADDRESS-SCAN
// over the hot address's history (incoming >= amount owed, seen since the swap
// was created, not already attributed). We reuse BLOCK's matchDeposit for that.
//
// FUND-CRITICAL SIGNING IS NOT HAND-ROLLED HERE. Kaspa's consensus sighash and
// mass-based fee are not reproducible from app/JS code; the only correct source
// is the canonical rusty-kaspa implementation. The production factory therefore
// drives the official `kaspa-wasm` SDK (Generator/createTransactions → Schnorr
// sign → serialize) behind the injected [KaspaWallet.send]. This module owns
// only orchestration (deposit scan, fail-closed guards); tests inject a stub
// node + wallet. Confirmations use the Kaspa DAA score (not block height).

import type {
  ChainSigner,
  DepositInstruction,
  DepositQuery,
  DepositStatus,
  SendRequest,
  SendResult,
} from "../chainops";
import { matchDeposit, type AddressTx, type DepositMatch } from "./block";

/** Narrow chain reader the signer needs — a Kaspa REST indexer adapter. */
export interface KaspaNode {
  /** Current network DAA score (for confirmation math). */
  getTipDaa(): Promise<number>;
  /** Incoming/outgoing history for an address, normalized to AddressTx where
   *  `height` carries the tx's block DAA score and `net` the sompi received. */
  getAddressHistory(address: string): Promise<AddressTx[]>;
}

/** The relayer's Kaspa hot wallet — build+sign+broadcast is the canonical SDK's
 *  job (production wraps kaspa-wasm); the signer only asks it to send. */
export interface KaspaWallet {
  /** The relayer's single shared `kaspa:` hot address. */
  address(): string;
  /** Build + sign (Schnorr over the consensus sighash) + broadcast a payment of
   *  `amountSompi` to `to`; returns the transaction id. */
  send(to: string, amountSompi: bigint): Promise<{ txid: string }>;
}

export interface KaspaHotSignerDeps {
  node: KaspaNode;
  wallet: KaspaWallet;
  /** Confirmations required (mirrors the chain policy; the engine also gates on
   *  its own policy, this is a local floor). */
  now?: () => number;
}

export class KaspaHotSigner implements ChainSigner {
  private readonly hotAddress: string;
  private readonly now: () => number;
  // One shared address → the same cross-swap attribution BLOCK uses: a txid
  // claimed by one swap-side is excluded for every other side.
  private readonly claimed = new Map<string, string>();
  private readonly sinceByKey = new Map<string, number>();

  constructor(private deps: KaspaHotSignerDeps) {
    this.hotAddress = deps.wallet.address();
    this.now = deps.now ?? (() => Math.floor(Date.now() / 1000));
  }

  address(): string {
    return this.hotAddress;
  }

  async depositAddress(swapId: string, idx: number): Promise<DepositInstruction> {
    const memo = `${swapId}:${idx}`;
    if (!this.sinceByKey.has(memo)) this.sinceByKey.set(memo, this.now());
    return { address: this.hotAddress, memo };
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    if (where.address && where.address !== this.hotAddress) {
      return { confirmations: 0, amountBaseUnits: "0" };
    }
    const key = where.memo || where.address || this.hotAddress;

    let tipDaa: number;
    let history: AddressTx[];
    try {
      const [tip, h] = await Promise.all([
        this.deps.node.getTipDaa(),
        this.deps.node.getAddressHistory(this.hotAddress),
      ]);
      tipDaa = Number(tip ?? 0);
      history = h ?? [];
    } catch {
      return { confirmations: 0, amountBaseUnits: "0" }; // node unreachable → unseen
    }

    const amountExpected = safeBig(where.amountExpected);
    const sinceTs = where.sinceTs ?? this.sinceByKey.get(key) ?? 0;
    const exclude = new Set<string>();
    for (const [txid, owner] of this.claimed) if (owner !== key) exclude.add(txid);
    for (const t of where.excludeTxids ?? []) exclude.add(t);

    const match: DepositMatch | null = matchDeposit(history, { amountExpected, sinceTs, excludeTxids: exclude });
    if (!match) return { confirmations: 0, amountBaseUnits: "0" };

    this.claimed.set(match.txid, key);
    // match.height carries the tx's block DAA score; confirmations = tip − daa + 1.
    const confirmations = match.height > 0 ? Math.max(0, tipDaa - match.height + 1) : 0;
    return { confirmations, amountBaseUnits: match.amountBaseUnits, txid: match.txid };
  }

  async send(req: SendRequest): Promise<SendResult> {
    if (req.chain && req.chain !== "kaspa") {
      throw new Error(`kaspa signer refusing a ${req.chain} send (fail-closed)`);
    }
    if (!req.to) throw new Error("kaspa send: missing destination (fail-closed)");
    let amount: bigint;
    try {
      amount = BigInt(req.amountBaseUnits);
    } catch {
      throw new Error("kaspa send: invalid amount (fail-closed)");
    }
    if (amount <= 0n) throw new Error("kaspa send: non-positive amount (fail-closed)");
    const res = await this.deps.wallet.send(req.to, amount);
    if (!res || !res.txid) throw new Error("kaspa send: wallet returned no txid (fail-closed)");
    return { txid: res.txid };
  }
}

function safeBig(v: string | undefined): bigint {
  if (!v) return 0n;
  try {
    return BigInt(v);
  } catch {
    return 0n;
  }
}

// ---- env gating + production factory ---------------------------------------

export interface KaspaChainEnv {
  /** 32-byte secp256k1 hot private key (hex). */
  secretHex: string;
  /** Kaspa REST indexer base, e.g. https://api.kaspa.org . */
  restUrl: string;
}

/** LIVE only when both ESCROW_HOTKEY_KASPA (a 32-byte secp256k1 key) and
 *  ESCROW_NODE_KASPA (a REST indexer URL) are set; else null → fail-closed. The
 *  key is read here and NEVER logged. */
export function kaspaChainEnv(env: NodeJS.ProcessEnv = process.env): KaspaChainEnv | null {
  const secretHex = (env.ESCROW_HOTKEY_KASPA ?? "").trim();
  const restUrl = (env.ESCROW_NODE_KASPA ?? "").trim();
  if (!secretHex || !restUrl) return null;
  if (!/^[0-9a-fA-F]{64}$/.test(secretHex)) return null; // 32 bytes hex
  return { secretHex, restUrl };
}

/**
 * Build the production Kaspa signer. `opts.deps` injects a stub in tests. The
 * real wiring loads the official `kaspa-wasm` SDK for address + build/sign/
 * broadcast and a thin REST adapter for history/tip. It throws (→ caller fails
 * closed) when kaspa-wasm isn't installed, so a missing dep never runs key-less.
 *
 * The SDK binding is intentionally thin and is validated against a live node at
 * go-live — the consensus sighash/mass math is the SDK's, never reconstructed
 * here.
 */
export function makeKaspaHotSigner(
  cfg: KaspaChainEnv,
  opts: { deps?: KaspaHotSignerDeps } = {},
): KaspaHotSigner {
  if (opts.deps) return new KaspaHotSigner(opts.deps);
  // Production path: wire kaspa-wasm + REST. Kept lazy so the service installs
  // without the wasm dep until KAS is actually enabled.
  const kaspa = loadKaspaWasm();
  const rest = makeKaspaRest(cfg.restUrl);
  const wallet = kaspa.makeHotWallet(cfg.secretHex, rest); // {address(), send(to, sompi)}
  const node: KaspaNode = {
    getTipDaa: () => rest.getTipDaa(),
    getAddressHistory: (address: string) => rest.getAddressHistory(address),
  };
  return new KaspaHotSigner({ node, wallet });
}

/** Load the kaspa-wasm adapter. Separated so the require only runs when KAS is
 *  enabled; throws a clear message (→ fail-closed) when it isn't installed. */
function loadKaspaWasm(): any {
  try {
    // The adapter lives alongside the service once KAS is enabled; it wraps the
    // official kaspa-wasm SDK (Generator/createTransactions + Schnorr signing).
    return require("./kaspa_wasm_adapter");
  } catch (e) {
    throw new Error(
      "kaspa signer: kaspa-wasm adapter not available — add kaspa-wasm and " +
        "src/chains/kaspa_wasm_adapter.(ts|js) before enabling KAS. Leaving KAS fail-closed. " +
        `(${String((e as Error)?.message ?? e)})`,
    );
  }
}

function makeKaspaRest(base: string) {
  const b = base.replace(/\/+$/, "");
  const j = async (path: string, init?: any) => {
    const r = await fetch(`${b}${path}`, init);
    if (!r.ok) throw new Error(`kaspa rest ${path}: ${r.status}`);
    return r.json();
  };
  return {
    async getTipDaa(): Promise<number> {
      const info = (await j("/info/virtual-chain-blue-score").catch(() => null)) as any;
      if (info && typeof info.blueScore !== "undefined") return Number(info.blueScore);
      const ni = (await j("/info/network")) as any;
      return Number(ni?.virtualDaaScore ?? ni?.blueScore ?? 0);
    },
    async getAddressHistory(address: string): Promise<AddressTx[]> {
      const rows = (await j(
        `/addresses/${encodeURIComponent(address)}/full-transactions?limit=100&resolve_previous_outpoints=light`,
      )) as any[];
      const out: AddressTx[] = [];
      for (const t of rows ?? []) {
        let net = 0n;
        for (const o of t.outputs ?? []) {
          const addr = o.script_public_key_address ?? o.address;
          if (addr === address) net += BigInt(Math.trunc(Number(o.amount ?? 0)));
        }
        if (net <= 0n) continue;
        out.push({
          txid: `${t.transaction_id ?? t.txid}`,
          net: net.toString(),
          time: Math.floor(Number(t.block_time ?? 0) / 1000),
          height: Number(t.accepting_block_blue_score ?? t.block_daa_score ?? 0),
        });
      }
      return out;
    },
    getTipDaaRaw: () => j("/info/network"),
    base: b,
  };
}
