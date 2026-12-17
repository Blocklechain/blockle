// SolanaHotSigner — the relayer hot wallet on Solana. SOL via SystemProgram,
// SPL tokens (USDC/USDT) via @solana/spl-token. Signing uses @solana/web3.js
// (audited). One shared hot address; deposits disambiguated by the reported txid.
import {
  Connection,
  Keypair,
  PublicKey,
  SystemProgram,
  Transaction,
  sendAndConfirmTransaction,
} from "@solana/web3.js";
import {
  createAssociatedTokenAccountInstruction,
  createTransferInstruction,
  getAssociatedTokenAddress,
} from "@solana/spl-token";
import type { ChainSigner, DepositInstruction, DepositStatus, SendRequest, SendResult } from "../chainops";

export interface SplToken {
  mint: string;
  decimals: number;
}

export interface SolanaSignerOpts {
  rpcUrl: string;
  privateKeyHex: string; // 32-byte seed or 64-byte secret key, hex
  nativeSymbol?: string; // default SOL
  tokens?: Record<string, SplToken>; // symbol (upper) → SPL mint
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
  private nativeSymbol: string;
  private tokens: Record<string, SplToken>;
  readonly address: string;

  constructor(private o: SolanaSignerOpts) {
    if (!o.rpcUrl) throw new Error("solana: rpcUrl required");
    this.conn = new Connection(o.rpcUrl, "confirmed");
    this.kp = keypairFromHex(o.privateKeyHex);
    this.address = this.kp.publicKey.toBase58();
    this.nativeSymbol = (o.nativeSymbol ?? "SOL").toUpperCase();
    this.tokens = {};
    for (const [k, v] of Object.entries(o.tokens ?? {})) this.tokens[k.toUpperCase()] = v;
  }

  async depositAddress(): Promise<DepositInstruction> {
    return { address: this.address };
  }

  async depositStatus(where: { txid?: string; asset?: string }): Promise<DepositStatus> {
    if (!where.txid) return { confirmations: 0, amountBaseUnits: "0" };
    const tx = await this.conn
      .getParsedTransaction(where.txid, { maxSupportedTransactionVersion: 0, commitment: "finalized" })
      .catch(() => null);
    if (!tx || !tx.meta || tx.meta.err) return { confirmations: 0, amountBaseUnits: "0" };
    const slot = await this.conn.getSlot("finalized").catch(() => tx.slot);
    const confirmations = Math.max(0, slot - tx.slot); // slot delta ≈ confirmations

    const asset = (where.asset ?? this.nativeSymbol).toUpperCase();
    const keys = tx.transaction.message.accountKeys.map((k) => k.pubkey.toBase58());
    if (asset === this.nativeSymbol) {
      const i = keys.indexOf(this.address);
      if (i < 0) return { confirmations, amountBaseUnits: "0" };
      const delta = BigInt(tx.meta.postBalances[i] ?? 0) - BigInt(tx.meta.preBalances[i] ?? 0);
      return { confirmations, amountBaseUnits: (delta > 0n ? delta : 0n).toString() };
    }
    // SPL: our owner's token balance delta for this mint.
    const tok = this.tokens[asset];
    if (!tok) return { confirmations, amountBaseUnits: "0" };
    const pre = (tx.meta.preTokenBalances ?? []).filter(
      (b) => b.owner === this.address && b.mint === tok.mint,
    );
    const post = (tx.meta.postTokenBalances ?? []).filter(
      (b) => b.owner === this.address && b.mint === tok.mint,
    );
    const sum = (arr: typeof pre) => arr.reduce((a, b) => a + BigInt(b.uiTokenAmount.amount), 0n);
    const delta = sum(post) - sum(pre);
    return { confirmations, amountBaseUnits: (delta > 0n ? delta : 0n).toString() };
  }

  async estimateGasCost(): Promise<string | null> {
    return "5000"; // base signature fee in lamports; margin covers ATA rent slack
  }

  async send(req: SendRequest): Promise<SendResult> {
    const to = new PublicKey(req.to);
    const asset = req.asset.toUpperCase();
    const tx = new Transaction();
    if (asset === this.nativeSymbol) {
      tx.add(
        SystemProgram.transfer({
          fromPubkey: this.kp.publicKey,
          toPubkey: to,
          lamports: BigInt(req.amountBaseUnits),
        }),
      );
    } else {
      const tok = this.tokens[asset];
      if (!tok) throw new Error(`solana: no SPL config for ${asset} — refusing to send`);
      const mint = new PublicKey(tok.mint);
      const fromAta = await getAssociatedTokenAddress(mint, this.kp.publicKey);
      const toAta = await getAssociatedTokenAddress(mint, to);
      const toInfo = await this.conn.getAccountInfo(toAta);
      if (!toInfo) {
        tx.add(createAssociatedTokenAccountInstruction(this.kp.publicKey, toAta, to, mint));
      }
      tx.add(createTransferInstruction(fromAta, toAta, this.kp.publicKey, BigInt(req.amountBaseUnits)));
    }
    const sig = await sendAndConfirmTransaction(this.conn, tx, [this.kp], {
      commitment: "confirmed",
    });
    return { txid: sig };
  }
}
