// EvmHotSigner — one relayer hot wallet on an EVM chain (ethereum/base/arbitrum/
// optimism/polygon/bnb/avalanche/hyperevm). One instance per chain; they differ
// only by rpcUrl + the chain's native symbol + its ERC-20 token map. Signing uses
// ethers v6 (audited) — we never hand-roll RLP/secp256k1 for money.
//
// Custody model: ONE hot address per chain (the key's address). Deposits are
// disambiguated by the deposit TXID the user reports (markDeposited → the watcher
// passes it here), so a single shared address is safe — each deposit tx is unique
// and verified for to-address + asset + amount. Payouts/refunds are sent from the
// same hot wallet, which holds whatever has flowed through (no pre-funded float
// required for the matched-P2P model; a float only enables instant single-user).
import { ethers } from "ethers";
import type { ChainSigner, DepositInstruction, DepositStatus, SendRequest, SendResult } from "../chainops";

export interface Erc20 {
  address: string;
  decimals: number;
}

export interface EvmSignerOpts {
  chain: string;
  rpcUrl: string;
  nativeSymbol: string; // e.g. ETH, MATIC, BNB, AVAX
  privateKeyHex: string; // 0x-prefixed or bare hex; the relayer hot key
  tokens?: Record<string, Erc20>; // symbol (upper) → ERC-20 contract + decimals
}

const ERC20_ABI = [
  "function transfer(address to, uint256 amount) returns (bool)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
];

export class EvmHotSigner implements ChainSigner {
  private provider: ethers.JsonRpcProvider;
  private wallet: ethers.Wallet;
  private tokens: Record<string, Erc20>;
  readonly address: string;
  private iface = new ethers.Interface(ERC20_ABI);

  constructor(private o: EvmSignerOpts) {
    if (!o.rpcUrl) throw new Error(`evm(${o.chain}): rpcUrl required`);
    if (!o.privateKeyHex) throw new Error(`evm(${o.chain}): privateKeyHex required`);
    this.provider = new ethers.JsonRpcProvider(o.rpcUrl);
    const key = o.privateKeyHex.startsWith("0x") ? o.privateKeyHex : `0x${o.privateKeyHex}`;
    this.wallet = new ethers.Wallet(key, this.provider);
    this.address = this.wallet.address;
    this.tokens = {};
    for (const [k, v] of Object.entries(o.tokens ?? {})) {
      this.tokens[k.toUpperCase()] = { address: ethers.getAddress(v.address), decimals: v.decimals };
    }
  }

  async depositAddress(): Promise<DepositInstruction> {
    // One shared hot address; the deposit txid disambiguates (EVM has no memo).
    return { address: this.address };
  }

  async depositStatus(where: { txid?: string; asset?: string }): Promise<DepositStatus> {
    if (!where.txid) return { confirmations: 0, amountBaseUnits: "0" };
    const txid = where.txid.startsWith("0x") ? where.txid : `0x${where.txid}`;
    const [tx, receipt, tip] = await Promise.all([
      this.provider.getTransaction(txid).catch(() => null),
      this.provider.getTransactionReceipt(txid).catch(() => null),
      this.provider.getBlockNumber().catch(() => 0),
    ]);
    if (!tx || !receipt || receipt.blockNumber == null) return { confirmations: 0, amountBaseUnits: "0" };
    if (receipt.status === 0) return { confirmations: 0, amountBaseUnits: "0" }; // reverted
    const confirmations = Math.max(0, tip - receipt.blockNumber + 1);

    const asset = (where.asset ?? this.o.nativeSymbol).toUpperCase();
    const me = this.address.toLowerCase();
    if (asset === this.o.nativeSymbol.toUpperCase()) {
      // Native transfer: the tx must pay our hot address.
      if ((tx.to ?? "").toLowerCase() !== me) return { confirmations, amountBaseUnits: "0" };
      return { confirmations, amountBaseUnits: tx.value.toString() };
    }
    // ERC-20: sum Transfer(->us) logs from the token contract in this receipt.
    const tok = this.tokens[asset];
    if (!tok) return { confirmations, amountBaseUnits: "0" }; // unknown token → credit 0 (fail-closed)
    let got = 0n;
    for (const log of receipt.logs) {
      if (log.address.toLowerCase() !== tok.address.toLowerCase()) continue;
      let parsed: ethers.LogDescription | null = null;
      try {
        parsed = this.iface.parseLog({ topics: [...log.topics], data: log.data });
      } catch {
        parsed = null;
      }
      if (parsed?.name === "Transfer" && String(parsed.args.to).toLowerCase() === me) {
        got += BigInt(parsed.args.value.toString());
      }
    }
    return { confirmations, amountBaseUnits: got.toString() };
  }

  async estimateGasCost(): Promise<string | null> {
    try {
      const fd = await this.provider.getFeeData();
      // Prefer maxFeePerGas (EIP-1559); fall back to gasPrice. 21000 gas for a
      // native send is the floor; token sends cost more but gas is a pass-through
      // margin, not an exact charge, and gasMarginX covers the slack.
      const per = fd.maxFeePerGas ?? fd.gasPrice ?? 0n;
      if (per === 0n) return null;
      return (per * 21000n).toString();
    } catch {
      return null;
    }
  }

  async send(req: SendRequest): Promise<SendResult> {
    const asset = req.asset.toUpperCase();
    if (asset === this.o.nativeSymbol.toUpperCase()) {
      const tx = await this.wallet.sendTransaction({
        to: ethers.getAddress(req.to),
        value: BigInt(req.amountBaseUnits),
      });
      return { txid: tx.hash };
    }
    const tok = this.tokens[asset];
    if (!tok) throw new Error(`evm(${this.o.chain}): no ERC-20 config for ${asset} — refusing to send`);
    const c = new ethers.Contract(tok.address, ERC20_ABI, this.wallet);
    const tx = await c.transfer(ethers.getAddress(req.to), BigInt(req.amountBaseUnits));
    return { txid: tx.hash };
  }
}
