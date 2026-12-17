// ChainOps — the ONLY place the escrow service touches a chain. Kept behind an
// interface so the custody-sensitive signing/broadcasting (relayer hot wallets)
// is pluggable: production wires a real per-chain signer (reusing exchange/custody
// rails), tests use StubChainOps. The escrow engine never holds a key directly.

export interface DepositInstruction {
  address: string;
  memo?: string;
}

export interface DepositStatus {
  /** Confirmations the matching deposit currently has (0 if not seen). */
  confirmations: number;
  /** Amount observed at the deposit, base units (0 if not seen). */
  amountBaseUnits: string;
  /** The specific deposit tx that was matched (when found by address-scan). The
   *  engine pins + records it so the same incoming tx can't be credited twice. */
  txid?: string;
}

/** How the watcher asks a signer about a side's deposit. With a [txid] the signer
 *  verifies that exact tx. Without one, it ADDRESS-SCANS: find an incoming tx to
 *  [address] paying ≥ [amountExpected] of [asset], at/after [sinceTs], whose txid
 *  is not in [excludeTxids] (already claimed by another side/swap). */
export interface DepositQuery {
  address: string;
  memo?: string;
  txid?: string;
  asset?: string;
  amountExpected?: string; // base units; required to enable address-scan
  sinceTs?: number; // unix seconds; ignore deposits older than the swap
  excludeTxids?: string[]; // txids already credited elsewhere
}

export interface SendRequest {
  chain: string;
  to: string;
  asset: string;
  amountBaseUnits: string;
  memo?: string;
  /** DIRECT-ESCROW fund source (EVM per-swap HD custody). The index of the derived
   *  key the send must be signed FROM: the counterparty's deposit index for a
   *  payout/fee-sweep, the side/order's OWN index for a refund. null/undefined →
   *  the chain's primary/float key (index 0): relayer-float instant payouts and
   *  legacy NULL-index swaps. Ignored by signers that use one shared hot address
   *  per chain (Solana/UTXO), where it is harmless. */
  fromIndex?: number | null;
}

export interface SendResult {
  txid: string;
}

export interface ChainOps {
  /** A relayer deposit address (+ memo where the chain supports one) for this
   *  swap side. Must be stable for the swap so a redeposit lands correctly. */
  depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction>;

  /** Observe the deposit for a side: confirmations + amount seen. Best-effort;
   *  the engine only credits at/above the configured confirmation depth. [asset]
   *  lets a signer verify the RIGHT asset landed (native vs a specific token). */
  depositStatus(chain: string, where: DepositQuery): Promise<DepositStatus>;

  /** Estimate the network cost of a payout send, base units. Null → use config. */
  estimateGasCost?(chain: string): Promise<string | null>;

  /** Sign + broadcast a payout/refund from the relayer wallet. The engine has
   *  ALREADY written a pending ledger row before calling this (write-before-send),
   *  so this must be safe to call at-most-once per ledger id. */
  send(req: SendRequest): Promise<SendResult>;

  /** Chains with a live relayer signer (both a hot key and an endpoint). Used to
   *  refuse a swap on a fail-closed chain at CREATE — so a party is never handed
   *  an `UNCONFIGURED:` string as a deposit target. Optional: a backend that
   *  doesn't implement it (e.g. the test stub) is treated as "every chain live". */
  configuredChains?(): string[];

  /** Whether [chain] has a live relayer signer. See [configuredChains]. */
  isLive?(chain: string): boolean;
}

/** One chain's relayer signer, keyed by that chain's HOT KEY. The operator
 *  implements one per chain (real tx build + sign + broadcast); the escrow engine
 *  only ever sees the [ChainOps] facade over the registry, never a key. */
export interface ChainSigner {
  depositAddress(swapId: string, idx: number): Promise<DepositInstruction>;
  depositStatus(where: DepositQuery): Promise<DepositStatus>;
  estimateGasCost?(): Promise<string | null>;
  send(req: SendRequest): Promise<SendResult>;
}

/** Read a chain's relayer HOT KEY (hex) from the environment
 *  (`ESCROW_HOTKEY_<CHAIN>`, upper-cased). Never logged. Returns '' when absent
 *  so the caller fails closed rather than running key-less. */
export function loadHotKeyHex(chain: string): string {
  return (process.env[`ESCROW_HOTKEY_${chain.toUpperCase()}`] ?? "").trim();
}

/** ChainOps backed by a per-chain [ChainSigner] registry (the hot-keys-per-chain
 *  model). A chain with no registered signer is FAIL-CLOSED: deposits read as
 *  unseen and any send throws, so an unconfigured chain can never move funds. */
export class HotKeyChainOps implements ChainOps {
  constructor(private signers: Map<string, ChainSigner>) {}

  /** Chains with a registered hot-key signer (the rest are fail-closed). */
  configuredChains(): string[] {
    return [...this.signers.keys()];
  }

  isLive(chain: string): boolean {
    return this.signers.has(chain);
  }

  private sig(chain: string): ChainSigner | undefined {
    return this.signers.get(chain);
  }
  async depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction> {
    const s = this.sig(chain);
    if (!s) return { address: `UNCONFIGURED:${chain}:${swapId}:${idx}` };
    return s.depositAddress(swapId, idx);
  }
  async depositStatus(chain: string, where: DepositQuery): Promise<DepositStatus> {
    const s = this.sig(chain);
    if (!s) return { confirmations: 0, amountBaseUnits: "0" };
    return s.depositStatus(where);
  }
  async estimateGasCost(chain: string): Promise<string | null> {
    return (await this.sig(chain)?.estimateGasCost?.()) ?? null;
  }
  async send(req: SendRequest): Promise<SendResult> {
    const s = this.sig(req.chain);
    if (!s) throw new Error(`escrow: no hot-key signer for ${req.chain} — refusing to send (fail-closed)`);
    return s.send(req);
  }
}

/** The safe production default until a real relayer signer is wired: it reports
 *  no deposits and REFUSES to send, so the service is fail-closed (nothing ever
 *  settles) rather than silently moving — or pretending to move — funds. An
 *  operator replaces this with a real per-chain signer (exchange/custody rails). */
export class UnconfiguredChainOps implements ChainOps {
  configuredChains(): string[] {
    return [];
  }
  isLive(): boolean {
    return false;
  }
  async depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction> {
    return { address: `UNCONFIGURED:${chain}:${swapId}:${idx}` };
  }
  async depositStatus(): Promise<DepositStatus> {
    return { confirmations: 0, amountBaseUnits: "0" };
  }
  async send(): Promise<SendResult> {
    throw new Error("escrow: no relayer signer configured — refusing to send (fail-closed)");
  }
}

/** In-memory stub for tests: deterministic deposit addresses, scriptable deposit
 *  status, and fake-but-unique payout txids. Records every send for assertions. */
export class StubChainOps implements ChainOps {
  /** Set deposit status per deposit address (test drives these). */
  readonly deposits = new Map<string, DepositStatus>();
  readonly sends: SendRequest[] = [];
  private _n = 0;

  setDeposit(address: string, confirmations: number, amountBaseUnits: string, txid?: string): void {
    this.deposits.set(address, { confirmations, amountBaseUnits, txid: txid ?? `deptx:${address}` });
  }

  async depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction> {
    return { address: `relayer:${chain}:${swapId}:${idx}`, memo: `${swapId}:${idx}` };
  }
  async depositStatus(_chain: string, where: DepositQuery): Promise<DepositStatus> {
    const d = this.deposits.get(where.address);
    if (!d) return { confirmations: 0, amountBaseUnits: "0" };
    // Simulate address-scan dedup: a tx already claimed elsewhere is not re-matched.
    if (!where.txid && d.txid && (where.excludeTxids ?? []).includes(d.txid)) {
      return { confirmations: 0, amountBaseUnits: "0" };
    }
    return d;
  }
  async send(req: SendRequest): Promise<SendResult> {
    this.sends.push(req);
    return { txid: `stubtx:${req.chain}:${++this._n}` };
  }
}
