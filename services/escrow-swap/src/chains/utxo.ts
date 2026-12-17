// UtxoHotSigner — the relayer hot wallet for the Bitcoin family (bitcoin,
// litecoin: native segwit P2WPKH; dogecoin: legacy P2PKH). Transaction building
// and signing use bitcoinjs-lib + ecpair (audited); chain I/O is an Esplora-
// compatible REST API (per-chain base URL). One shared hot address; deposits
// disambiguated by the reported txid.
import * as bitcoin from "bitcoinjs-lib";
import { ECPairFactory } from "ecpair";
import * as ecc from "@bitcoinerlab/secp256k1";
import type { ChainSigner, DepositInstruction, DepositQuery, DepositStatus, SendRequest, SendResult } from "../chainops";

bitcoin.initEccLib(ecc);
const ECPair = ECPairFactory(ecc);

const LITECOIN: bitcoin.networks.Network = {
  messagePrefix: "\x19Litecoin Signed Message:\n",
  bech32: "ltc",
  bip32: { public: 0x019da462, private: 0x019d9cfe },
  pubKeyHash: 0x30,
  scriptHash: 0x32,
  wif: 0xb0,
};
const DOGECOIN: bitcoin.networks.Network = {
  messagePrefix: "\x19Dogecoin Signed Message:\n",
  bech32: "", // no segwit
  bip32: { public: 0x02facafd, private: 0x02fac398 },
  pubKeyHash: 0x1e,
  scriptHash: 0x16,
  wif: 0x9e,
};

function networkFor(chain: string): { net: bitcoin.networks.Network; segwit: boolean } {
  switch (chain) {
    case "bitcoin":
      return { net: bitcoin.networks.bitcoin, segwit: true };
    case "litecoin":
      return { net: LITECOIN, segwit: true };
    case "dogecoin":
      return { net: DOGECOIN, segwit: false };
    default:
      throw new Error(`utxo: unsupported chain ${chain}`);
  }
}

interface Utxo {
  txid: string;
  vout: number;
  value: number;
  status: { confirmed: boolean; block_height?: number };
}

export interface UtxoSignerOpts {
  chain: string; // bitcoin | litecoin | dogecoin
  apiUrl: string; // Esplora-compatible base, e.g. https://blockstream.info/api
  privateKeyHex: string; // 32-byte ECDSA key, hex
  nativeSymbol: string; // BTC | LTC | DOGE
  feeRateSatPerVByte?: number; // fallback when the API has no estimate
}

export class UtxoHotSigner implements ChainSigner {
  private net: bitcoin.networks.Network;
  private segwit: boolean;
  private keyPair: ReturnType<typeof ECPair.fromPrivateKey>;
  readonly address: string;
  private payment: bitcoin.payments.Payment;

  constructor(private o: UtxoSignerOpts) {
    if (!o.apiUrl) throw new Error(`utxo(${o.chain}): apiUrl required`);
    const { net, segwit } = networkFor(o.chain);
    this.net = net;
    this.segwit = segwit;
    const clean = o.privateKeyHex.startsWith("0x") ? o.privateKeyHex.slice(2) : o.privateKeyHex;
    const buf = Buffer.from(clean, "hex");
    if (buf.length !== 32) throw new Error(`utxo(${o.chain}): key must be 32-byte hex`);
    this.keyPair = ECPair.fromPrivateKey(buf, { network: net });
    const pubkey = Buffer.from(this.keyPair.publicKey);
    this.payment = segwit
      ? bitcoin.payments.p2wpkh({ pubkey, network: net })
      : bitcoin.payments.p2pkh({ pubkey, network: net });
    if (!this.payment.address) throw new Error(`utxo(${o.chain}): could not derive address`);
    this.address = this.payment.address;
  }

  private async api<T>(path: string): Promise<T> {
    const r = await fetch(`${this.o.apiUrl}${path}`);
    if (!r.ok) throw new Error(`utxo(${this.o.chain}) GET ${path}: ${r.status}`);
    return (await r.json()) as T;
  }
  private async apiText(path: string): Promise<string> {
    const r = await fetch(`${this.o.apiUrl}${path}`);
    if (!r.ok) throw new Error(`utxo(${this.o.chain}) GET ${path}: ${r.status}`);
    return await r.text();
  }

  async depositAddress(): Promise<DepositInstruction> {
    return { address: this.address };
  }

  private _toMe(tx: any): bigint {
    let got = 0n;
    for (const vout of tx.vout ?? []) {
      if (vout.scriptpubkey_address === this.address) got += BigInt(vout.value);
    }
    return got;
  }
  private _confs(tx: any, tip: number): number {
    const h = tx.status?.block_height;
    return tx.status?.confirmed && h ? Math.max(0, tip - h + 1) : 0;
  }

  async depositStatus(where: DepositQuery): Promise<DepositStatus> {
    try {
      const tip = await this.apiText(`/blocks/tip/height`).then((t) => parseInt(t, 10));
      // Pinned/reported tx: verify that exact one.
      if (where.txid) {
        const tx = await this.api<any>(`/tx/${where.txid}`);
        return { confirmations: this._confs(tx, tip), amountBaseUnits: this._toMe(tx).toString(), txid: where.txid };
      }
      // Address-scan: find an incoming tx paying ≥ expected, since the swap began,
      // not already claimed. Prefer the oldest confirmed match; else report the
      // best unconfirmed one (so the engine can reserve it once it lands).
      if (!where.amountExpected) return { confirmations: 0, amountBaseUnits: "0" };
      const want = BigInt(where.amountExpected);
      const exclude = new Set(where.excludeTxids ?? []);
      const txs = await this.api<any[]>(`/address/${this.address}/txs`);
      let pending: DepositStatus | null = null;
      for (const tx of [...txs].reverse()) {
        if (exclude.has(tx.txid)) continue;
        const bt = tx.status?.block_time;
        if (where.sinceTs && tx.status?.confirmed && bt && bt < where.sinceTs) continue;
        const got = this._toMe(tx);
        if (got < want) continue;
        const confs = this._confs(tx, tip);
        if (confs >= 1) return { confirmations: confs, amountBaseUnits: got.toString(), txid: tx.txid };
        pending ??= { confirmations: 0, amountBaseUnits: got.toString(), txid: tx.txid };
      }
      return pending ?? { confirmations: 0, amountBaseUnits: "0" };
    } catch {
      return { confirmations: 0, amountBaseUnits: "0" };
    }
  }

  async estimateGasCost(): Promise<string | null> {
    // Cost of a typical 1-in/2-out send at the API's 6-block fee rate.
    const rate = await this.feeRate();
    const vbytes = this.segwit ? 141 : 226;
    return Math.ceil(rate * vbytes).toString();
  }

  private async feeRate(): Promise<number> {
    try {
      const est = await this.api<Record<string, number>>(`/fee-estimates`);
      const r = est["6"] ?? est["3"] ?? est["1"];
      if (r && r > 0) return r;
    } catch {
      /* fall through */
    }
    return this.o.feeRateSatPerVByte ?? (this.o.chain === "dogecoin" ? 1000 : 10);
  }

  async send(req: SendRequest): Promise<SendResult> {
    const target = BigInt(req.amountBaseUnits);
    if (target <= 0n) throw new Error(`utxo(${this.o.chain}): non-positive amount`);
    const utxos = (await this.api<Utxo[]>(`/address/${this.address}/utxo`))
      .filter((u) => u.status.confirmed)
      .sort((a, b) => b.value - a.value);
    const rate = await this.feeRate();

    // Greedy coin selection covering target + fee; fee grows with input count.
    const vbytes = (ins: number, outs: number) =>
      this.segwit ? ins * 68 + outs * 31 + 11 : ins * 148 + outs * 34 + 10;
    const chosen: Utxo[] = [];
    let sum = 0n;
    for (const u of utxos) {
      chosen.push(u);
      sum += BigInt(u.value);
      const fee = BigInt(Math.ceil(rate * vbytes(chosen.length, 2)));
      if (sum >= target + fee) break;
    }
    const feeFinal = BigInt(Math.ceil(rate * vbytes(chosen.length, 2)));
    if (sum < target + feeFinal) throw new Error(`utxo(${this.o.chain}): insufficient funds in hot wallet`);

    const psbt = new bitcoin.Psbt({ network: this.net });
    for (const u of chosen) {
      if (this.segwit) {
        psbt.addInput({
          hash: u.txid,
          index: u.vout,
          witnessUtxo: { script: this.payment.output!, value: u.value },
        });
      } else {
        const rawHex = await this.apiText(`/tx/${u.txid}/hex`);
        psbt.addInput({ hash: u.txid, index: u.vout, nonWitnessUtxo: Buffer.from(rawHex, "hex") });
      }
    }
    psbt.addOutput({ address: req.to, value: Number(target) });
    const change = sum - target - feeFinal;
    const dust = this.segwit ? 294n : 546n;
    if (change > dust) psbt.addOutput({ address: this.address, value: Number(change) });

    const signer = {
      publicKey: Buffer.from(this.keyPair.publicKey),
      sign: (hash: Buffer) => Buffer.from(this.keyPair.sign(hash)),
    };
    for (let i = 0; i < chosen.length; i++) psbt.signInput(i, signer);
    psbt.finalizeAllInputs();
    const hex = psbt.extractTransaction().toHex();

    const r = await fetch(`${this.o.apiUrl}/tx`, { method: "POST", body: hex });
    if (!r.ok) throw new Error(`utxo(${this.o.chain}) broadcast failed: ${r.status} ${await r.text()}`);
    const txid = (await r.text()).trim();
    return { txid };
  }
}
