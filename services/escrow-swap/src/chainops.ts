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
}

export interface SendRequest {
  chain: string;
  to: string;
  asset: string;
  amountBaseUnits: string;
  memo?: string;
}

export interface SendResult {
  txid: string;
}

export interface ChainOps {
  /** A relayer deposit address (+ memo where the chain supports one) for this
   *  swap side. Must be stable for the swap so a redeposit lands correctly. */
  depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction>;

  /** Observe the deposit for a side: confirmations + amount seen. Best-effort;
   *  the engine only credits at/above the configured confirmation depth. */
  depositStatus(
    chain: string,
    where: { address: string; memo?: string; txid?: string },
  ): Promise<DepositStatus>;

  /** Estimate the network cost of a payout send, base units. Null → use config. */
  estimateGasCost?(chain: string): Promise<string | null>;

  /** Sign + broadcast a payout/refund from the relayer wallet. The engine has
   *  ALREADY written a pending ledger row before calling this (write-before-send),
   *  so this must be safe to call at-most-once per ledger id. */
  send(req: SendRequest): Promise<SendResult>;
}

/** The safe production default until a real relayer signer is wired: it reports
 *  no deposits and REFUSES to send, so the service is fail-closed (nothing ever
 *  settles) rather than silently moving — or pretending to move — funds. An
 *  operator replaces this with a real per-chain signer (exchange/custody rails). */
export class UnconfiguredChainOps implements ChainOps {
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

  setDeposit(address: string, confirmations: number, amountBaseUnits: string): void {
    this.deposits.set(address, { confirmations, amountBaseUnits });
  }

  async depositAddress(chain: string, swapId: string, idx: number): Promise<DepositInstruction> {
    return { address: `relayer:${chain}:${swapId}:${idx}`, memo: `${swapId}:${idx}` };
  }
  async depositStatus(chain: string, where: { address: string }): Promise<DepositStatus> {
    return this.deposits.get(where.address) ?? { confirmations: 0, amountBaseUnits: "0" };
  }
  async send(req: SendRequest): Promise<SendResult> {
    this.sends.push(req);
    return { txid: `stubtx:${req.chain}:${++this._n}` };
  }
}
