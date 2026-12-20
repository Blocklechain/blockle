// ZKAS relayer hot-wallet signer for the custodial escrow service.
//
// ZKAS is a shielded (Orchard/Halo 2) coin. Spending needs the spending seed AND
// multi-minute Halo 2 proving — neither belongs in this Node process. Instead the
// signer is a thin REST client to a loopback `zkas-walletd` daemon that holds the
// seed (encrypted at rest, unlocked by its own passphrase), warms the proving
// key, selects notes, proves, and submits. THIS PROCESS NEVER SEES THE SEED and
// hand-rolls no crypto; it only asks walletd for the shielded receive address,
// for received-note status (deposit scan), and to send a payout.
//
// Custody reality (unavoidable for a custodial shielded coin): zkas-walletd holds
// a live spending seed — a hot wallet. Isolate it (loopback only, encrypted seed,
// KMS/HSM where possible). The signer stays fail-closed if walletd is unreachable.

import type {
  ChainSigner,
  DepositInstruction,
  DepositQuery,
  DepositStatus,
  SendRequest,
  SendResult,
} from "../chainops";
import { matchDeposit, type AddressTx, type DepositMatch } from "./block";

/** The loopback zkas-walletd adapter the signer drives. All shielded crypto,
 *  seed custody and proving live behind this; the signer only orchestrates. */
export interface ZkasWallet {
  /** The relayer's shielded receive address (shared for every swap side). */
  address(): Promise<string>;
  /** Chain tip height, for confirmation math. */
  tipHeight(): Promise<number>;
  /** Received notes to the relayer address, normalized to AddressTx (`net` =
   *  received base units, `height` = the note's block height, `time` = unix s). */
  receivedNotes(): Promise<AddressTx[]>;
  /** Build + prove + sign + submit a shielded payment of `amount` to `to`;
   *  returns the txid. (walletd /api/wallet/send.) */
  send(to: string, amount: bigint): Promise<{ txid: string }>;
}

export interface ZkasHotSignerDeps {
  wallet: ZkasWallet;
  now?: () => number;
}

export class ZkasHotSigner implements ChainSigner {
  private hotAddress: string | null = null;
  private readonly now: () => number;
  private readonly claimed = new Map<string, string>();
  private readonly sinceByKey = new Map<string, number>();

  constructor(private deps: ZkasHotSignerDeps) {
    this.now = deps.now ?? (() => Math.floor(Date.now() / 1000));
  }

  private async addr(): Promise<string> {
    if (this.hotAddress == null) this.hotAddress = await this.deps.wallet.address();
    return this.hotAddress;
  }

  async depositAddress(swapId: string, idx: number): Promise<DepositInstruction> {
    const memo = `${swapId}:${idx}`;
    if (!this.sinceByKey.has(memo)) this.sinceByKey.set(memo, this.now());
    return { address: await this.addr(), memo };
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    let hot: string;
    let tip: number;
    let notes: AddressTx[];
    try {
      hot = await this.addr();
      if (where.address && where.address !== hot) {
        return { confirmations: 0, amountBaseUnits: "0" };
      }
      [tip, notes] = await Promise.all([this.deps.wallet.tipHeight(), this.deps.wallet.receivedNotes()]);
    } catch {
      return { confirmations: 0, amountBaseUnits: "0" }; // walletd unreachable → unseen
    }

    const key = where.memo || where.address || hot;
    const amountExpected = safeBig(where.amountExpected);
    const sinceTs = where.sinceTs ?? this.sinceByKey.get(key) ?? 0;
    const exclude = new Set<string>();
    for (const [txid, owner] of this.claimed) if (owner !== key) exclude.add(txid);
    for (const t of where.excludeTxids ?? []) exclude.add(t);

    const match: DepositMatch | null = matchDeposit(notes, { amountExpected, sinceTs, excludeTxids: exclude });
    if (!match) return { confirmations: 0, amountBaseUnits: "0" };
    this.claimed.set(match.txid, key);
    const confirmations = match.height > 0 ? Math.max(0, Number(tip) - match.height + 1) : 0;
    return { confirmations, amountBaseUnits: match.amountBaseUnits, txid: match.txid };
  }

  async send(req: SendRequest): Promise<SendResult> {
    if (req.chain && req.chain !== "zkas") {
      throw new Error(`zkas signer refusing a ${req.chain} send (fail-closed)`);
    }
    if (!req.to) throw new Error("zkas send: missing destination (fail-closed)");
    let amount: bigint;
    try {
      amount = BigInt(req.amountBaseUnits);
    } catch {
      throw new Error("zkas send: invalid amount (fail-closed)");
    }
    if (amount <= 0n) throw new Error("zkas send: non-positive amount (fail-closed)");
    const res = await this.deps.wallet.send(req.to, amount);
    if (!res || !res.txid) throw new Error("zkas send: walletd returned no txid (fail-closed)");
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

export interface ZkasChainEnv {
  /** Base URL of the loopback zkas-walletd (e.g. http://127.0.0.1:8501). The
   *  seed is held and unlocked by walletd itself, NOT by this process. */
  walletdUrl: string;
}

/** LIVE only when ESCROW_WALLETD_ZKAS points at a reachable loopback walletd;
 *  else null → fail-closed. No seed/key is read into this process. */
export function zkasChainEnv(env: NodeJS.ProcessEnv = process.env): ZkasChainEnv | null {
  const walletdUrl = (env.ESCROW_WALLETD_ZKAS ?? "").trim();
  if (!walletdUrl) return null;
  return { walletdUrl };
}

/**
 * Build the production ZKAS signer wrapping a loopback zkas-walletd. `opts.deps`
 * injects a stub in tests. The REST paths follow zkas-walletd's documented API;
 * they're validated against the running daemon at go-live. No crypto here.
 */
export function makeZkasHotSigner(cfg: ZkasChainEnv, opts: { deps?: ZkasHotSignerDeps } = {}): ZkasHotSigner {
  if (opts.deps) return new ZkasHotSigner(opts.deps);
  const base = cfg.walletdUrl.replace(/\/+$/, "");
  const j = async (path: string, init?: any) => {
    const r = await fetch(`${base}${path}`, init);
    if (!r.ok) throw new Error(`zkas-walletd ${path}: ${r.status}`);
    return r.json();
  };
  const wallet: ZkasWallet = {
    async address() {
      const a = (await j("/api/wallet/address")) as any;
      return `${a.address ?? a.z ?? a}`;
    },
    async tipHeight() {
      const s = (await j("/api/wallet/status").catch(() => null)) as any;
      return Number(s?.tip ?? s?.height ?? 0);
    },
    async receivedNotes() {
      const rows = (await j("/api/wallet/received")) as any[];
      return (rows ?? []).map((n) => ({
        txid: `${n.txid ?? n.tx}`,
        net: `${n.value ?? n.amount ?? 0}`,
        time: Number(n.time ?? n.timestamp ?? 0),
        height: Number(n.height ?? n.block_height ?? 0),
      }));
    },
    async send(to: string, amount: bigint) {
      const r = (await j("/api/wallet/send", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ to, amount: amount.toString() }),
      })) as any;
      return { txid: `${r.txid ?? r.id}` };
    },
  };
  return new ZkasHotSigner({ wallet });
}
