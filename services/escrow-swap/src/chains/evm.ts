// EvmHotSigner — one relayer hot wallet on an EVM chain (ethereum/base/arbitrum/
// optimism/polygon/bnb/avalanche/hyperevm). NATIVE COIN ONLY (ETH/POL/BNB/AVAX/…)
// — no ERC-20 tokens; a swap moves the chain's own coin. Signing uses ethers v6
// (audited) — we never hand-roll RLP/secp256k1 for money.
//
// Custody model: ONE hot address per chain (the key's address). Deposits are
// matched either by a reported txid or by ADDRESS-SCAN (alchemy_getAssetTransfers,
// when the RPC supports it). Payouts/refunds are sent from the same hot wallet.
import { ethers } from "ethers";
import type { ChainSigner, DepositInstruction, DepositQuery, DepositStatus, SendRequest, SendResult } from "../chainops";

export interface EvmSignerOpts {
  chain: string;
  rpcUrl: string;
  nativeSymbol: string; // e.g. ETH, POL, BNB, AVAX
  privateKeyHex: string; // 0x-prefixed or bare hex; the relayer hot key
}

export class EvmHotSigner implements ChainSigner {
  private provider: ethers.JsonRpcProvider;
  private wallet: ethers.Wallet;
  readonly address: string;

  constructor(private o: EvmSignerOpts) {
    if (!o.rpcUrl) throw new Error(`evm(${o.chain}): rpcUrl required`);
    if (!o.privateKeyHex) throw new Error(`evm(${o.chain}): privateKeyHex required`);
    this.provider = new ethers.JsonRpcProvider(o.rpcUrl);
    const key = o.privateKeyHex.startsWith("0x") ? o.privateKeyHex : `0x${o.privateKeyHex}`;
    this.wallet = new ethers.Wallet(key, this.provider);
    this.address = this.wallet.address;
  }

  async depositAddress(): Promise<DepositInstruction> {
    return { address: this.address };
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    if (where.txid) return this._byTxid(where.txid);
    // Address-scan requires an indexer (native EVM transfers aren't listable over
    // plain JSON-RPC). We use alchemy_getAssetTransfers when the RPC supports it;
    // otherwise this returns unseen and the deposit must be matched by a reported
    // txid. See DEPLOY.md: use an Alchemy RPC to enable scanning.
    if (!where.amountExpected) return { confirmations: 0, amountBaseUnits: "0" };
    return this._scan(where).catch(() => ({ confirmations: 0, amountBaseUnits: "0" }));
  }

  private async _byTxid(rawTxid: string): Promise<DepositStatus> {
    const txid = rawTxid.startsWith("0x") ? rawTxid : `0x${rawTxid}`;
    const [tx, receipt, tip] = await Promise.all([
      this.provider.getTransaction(txid).catch(() => null),
      this.provider.getTransactionReceipt(txid).catch(() => null),
      this.provider.getBlockNumber().catch(() => 0),
    ]);
    if (!tx || !receipt || receipt.blockNumber == null) return { confirmations: 0, amountBaseUnits: "0" };
    if (receipt.status === 0) return { confirmations: 0, amountBaseUnits: "0" }; // reverted
    const confirmations = Math.max(0, tip - receipt.blockNumber + 1);
    if ((tx.to ?? "").toLowerCase() !== this.address.toLowerCase()) return { confirmations, amountBaseUnits: "0" };
    return { confirmations, amountBaseUnits: tx.value.toString(), txid };
  }

  private async _scan(where: DepositQuery): Promise<DepositStatus> {
    const params: Record<string, unknown> = {
      toAddress: this.address,
      category: ["external"], // native coin transfers in
      withMetadata: true,
      excludeZeroValue: true,
      order: "desc",
      maxCount: "0x19", // 25
    };
    const res = (await this.provider.send("alchemy_getAssetTransfers", [params])) as {
      transfers?: Array<{ hash: string; blockNum: string; rawContract?: { value?: string }; metadata?: { blockTimestamp?: string } }>;
    };
    const tip = await this.provider.getBlockNumber().catch(() => 0);
    const want = BigInt(where.amountExpected!);
    const exclude = new Set((where.excludeTxids ?? []).map((t) => t.toLowerCase()));
    let pending: DepositStatus | null = null;
    for (const t of [...(res?.transfers ?? [])].reverse()) {
      const hash = (t.hash ?? "").toLowerCase();
      if (!hash || exclude.has(hash)) continue;
      const ts = t.metadata?.blockTimestamp ? Math.floor(Date.parse(t.metadata.blockTimestamp) / 1000) : undefined;
      if (where.sinceTs && ts && ts < where.sinceTs) continue;
      const raw = t.rawContract?.value;
      if (!raw) continue;
      const amt = BigInt(raw);
      if (amt < want) continue;
      const bn = parseInt(t.blockNum, 16);
      const confs = Number.isFinite(bn) ? Math.max(0, tip - bn + 1) : 0;
      if (confs >= 1) return { confirmations: confs, amountBaseUnits: amt.toString(), txid: t.hash };
      pending ??= { confirmations: 0, amountBaseUnits: amt.toString(), txid: t.hash };
    }
    return pending ?? { confirmations: 0, amountBaseUnits: "0" };
  }

  async estimateGasCost(): Promise<string | null> {
    try {
      const fd = await this.provider.getFeeData();
      const per = fd.maxFeePerGas ?? fd.gasPrice ?? 0n;
      if (per === 0n) return null;
      return (per * 21000n).toString(); // native send = 21000 gas
    } catch {
      return null;
    }
  }

  async send(req: SendRequest): Promise<SendResult> {
    // Native coin only.
    const tx = await this.wallet.sendTransaction({
      to: ethers.getAddress(req.to),
      value: BigInt(req.amountBaseUnits),
    });
    return { txid: tx.hash };
  }
}
