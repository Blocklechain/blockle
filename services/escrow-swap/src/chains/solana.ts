// SolanaHotSigner — the relayer hot wallet on Solana. NATIVE SOL ONLY (no SPL
// tokens). Signing uses @solana/web3.js (audited). One shared hot address;
// deposits matched by a reported signature or by address-scan.
import {
  Connection,
  Keypair,
  PublicKey,
  SystemProgram,
  Transaction,
  sendAndConfirmTransaction,
} from "@solana/web3.js";
import type { ChainSigner, DepositInstruction, DepositQuery, DepositStatus, SendRequest, SendResult } from "../chainops";

export interface SolanaSignerOpts {
  rpcUrl: string;
  privateKeyHex: string; // 32-byte seed or 64-byte secret key, hex
}

function keypairFromHex(hex: string): Keypair {
  const clean = hex.startsWith("0x") ? hex.slice(2) : hex;
  const bytes = Buffer.from(clean, "hex");
  if (bytes.length === 64) return Keypair.fromSecretKey(Uint8Array.from(bytes));
  if (bytes.length === 32) return Keypair.fromSeed(Uint8Array.from(bytes));
  throw new Error(`solana: hot key must be 32- or 64-byte hex (got ${bytes.length})`);
}

export class SolanaHotSigner implements ChainSigner {
  private conn: Connection;
  private kp: Keypair;
  readonly address: string;

  constructor(o: SolanaSignerOpts) {
    if (!o.rpcUrl) throw new Error("solana: rpcUrl required");
    this.conn = new Connection(o.rpcUrl, "confirmed");
    this.kp = keypairFromHex(o.privateKeyHex);
    this.address = this.kp.publicKey.toBase58();
  }

  async depositAddress(): Promise<DepositInstruction> {
    return { address: this.address };
  }

  /** Native lamports credited to our hot wallet in [tx] (0 if none). */
  private _creditIn(tx: any): bigint {
    const keys = tx.transaction.message.accountKeys.map((k: any) => k.pubkey.toBase58());
    const i = keys.indexOf(this.address);
    if (i < 0) return 0n;
    const delta = BigInt(tx.meta.postBalances[i] ?? 0) - BigInt(tx.meta.preBalances[i] ?? 0);
    return delta > 0n ? delta : 0n;
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    if (!where.txid && !where.amountExpected) return { confirmations: 0, amountBaseUnits: "0" };
    const slotNow = await this.conn.getSlot("finalized").catch(() => 0);
    if (where.txid) {
      const tx = await this.conn
        .getParsedTransaction(where.txid, { maxSupportedTransactionVersion: 0, commitment: "finalized" })
        .catch(() => null);
      if (!tx || !tx.meta || tx.meta.err) return { confirmations: 0, amountBaseUnits: "0" };
      const confirmations = Math.max(0, (slotNow || tx.slot) - tx.slot);
      return { confirmations, amountBaseUnits: this._creditIn(tx).toString(), txid: where.txid };
    }
    if (!where.amountExpected) return { confirmations: 0, amountBaseUnits: "0" };
    try {
      const want = BigInt(where.amountExpected);
      const exclude = new Set(where.excludeTxids ?? []);
      const sigs = await this.conn.getSignaturesForAddress(this.kp.publicKey, { limit: 25 });
      let pending: DepositStatus | null = null;
      for (const si of [...sigs].reverse()) {
        if (si.err || exclude.has(si.signature)) continue;
        if (where.sinceTs && si.blockTime && si.blockTime < where.sinceTs) continue;
        const tx = await this.conn
          .getParsedTransaction(si.signature, { maxSupportedTransactionVersion: 0, commitment: "finalized" })
          .catch(() => null);
        if (!tx || !tx.meta || tx.meta.err) continue;
        const got = this._creditIn(tx);
        if (got < want) continue;
        const confs = Math.max(0, (slotNow || tx.slot) - tx.slot);
        if (confs >= 1) return { confirmations: confs, amountBaseUnits: got.toString(), txid: si.signature };
        pending ??= { confirmations: 0, amountBaseUnits: got.toString(), txid: si.signature };
      }
      return pending ?? { confirmations: 0, amountBaseUnits: "0" };
    } catch {
      return { confirmations: 0, amountBaseUnits: "0" };
    }
  }

  async estimateGasCost(): Promise<string | null> {
    return "5000"; // base signature fee in lamports
  }

  async send(req: SendRequest): Promise<SendResult> {
    const to = new PublicKey(req.to);
    const tx = new Transaction().add(
      SystemProgram.transfer({
        fromPubkey: this.kp.publicKey,
        toPubkey: to,
        lamports: BigInt(req.amountBaseUnits),
      }),
    );
    const sig = await sendAndConfirmTransaction(this.conn, tx, [this.kp], { commitment: "confirmed" });
    return { txid: sig };
  }
}
