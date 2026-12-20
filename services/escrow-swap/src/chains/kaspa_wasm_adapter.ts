// kaspa_wasm_adapter — wraps the OFFICIAL kaspa-wasm SDK (canonical rusty-kaspa)
// to give KaspaHotSigner a { address(), send(to, sompi) } hot wallet. All
// fund-critical work (consensus sighash, mass-based fee, Schnorr signing, tx
// serialization) is the SDK's — NEVER hand-rolled here.
//
// kaspa-wasm is an OPTIONAL dependency, loaded lazily: if it isn't installed the
// require throws, makeKaspaHotSigner's loadKaspaWasm() catches it, and KAS stays
// fail-closed (never runs key-less). Deposit SCANNING uses the REST indexer (see
// chains/kaspa.ts); this adapter is only the build+sign+submit path.
//
// ⚠️ VALIDATE BEFORE FUNDING KAS. The createTransactions / sign / submit API is
// version-sensitive (confirmed in the kaspa-wasm docs — check the installed
// version's kaspa.d.ts). Pin kaspa-wasm, then do ONE small live test-send to an
// address you control and confirm (a) mainnet acceptance and (b) change returns
// to the hot address, BEFORE funding the KAS hot wallet. The signer is fail-
// closed until this adapter loads AND the env is set, so nothing moves meanwhile.

/* eslint-disable @typescript-eslint/no-explicit-any */

let _sdk: any = null;
function sdk(): any {
  if (_sdk) return _sdk;
  // Node entry of the official SDK. Lazy so `npm install` doesn't require it
  // until KAS is enabled.
  _sdk = require("kaspa-wasm");
  if (typeof _sdk.initConsolePanicHook === "function") {
    try {
      _sdk.initConsolePanicHook();
    } catch {
      /* non-fatal */
    }
  }
  return _sdk;
}

export interface KaspaHotWallet {
  address(): string;
  send(to: string, amountSompi: bigint): Promise<{ txid: string }>;
}

/**
 * Build a kaspa-wasm-backed hot wallet from a 32-byte secp256k1 secret (hex).
 * `_rest` (the REST indexer adapter used for deposit scanning) is accepted for a
 * uniform factory signature but unused here — the SDK's own RpcClient (wRPC) does
 * UTXO fetch + submit (the canonical path). Set ESCROW_WRPC_KASPA to a wRPC URL,
 * else the SDK's built-in public Resolver is used. ESCROW_KASPA_NETWORK defaults
 * to "mainnet".
 */
export function makeHotWallet(secretHex: string, _rest?: unknown): KaspaHotWallet {
  const k = sdk();
  const networkId = (process.env.ESCROW_KASPA_NETWORK || "mainnet").trim();
  const priv = new k.PrivateKey(secretHex);
  // Address from the key (x-only Schnorr P2PK). The exact accessor name can vary
  // by version (toKeypair().toAddress(network) vs toAddress(network)); try both.
  const address = deriveAddress(k, priv, networkId);

  async function withRpc<T>(fn: (rpc: any) => Promise<T>): Promise<T> {
    const url = (process.env.ESCROW_WRPC_KASPA || "").trim();
    const rpc = url
      ? new k.RpcClient({ url, networkId })
      : new k.RpcClient({ resolver: new k.Resolver(), networkId });
    await rpc.connect();
    try {
      return await fn(rpc);
    } finally {
      try {
        await rpc.disconnect();
      } catch {
        /* ignore */
      }
    }
  }

  return {
    address: () => address,
    async send(to: string, amountSompi: bigint): Promise<{ txid: string }> {
      return withRpc(async (rpc) => {
        const utxos = await rpc.getUtxosByAddresses([address]);
        const entries = utxos.entries ?? utxos; // some versions return {entries}
        const pending = await k.createTransactions({
          entries,
          outputs: [{ address: to, amount: amountSompi }],
          changeAddress: address,
          priorityFee: 0n,
          networkId,
        });
        const txs = pending.transactions ?? pending; // {transactions,summary} | []
        let lastTxid = "";
        for (const tx of txs) {
          tx.sign([priv]);
          lastTxid = `${await tx.submit(rpc)}`;
        }
        if (!lastTxid) throw new Error("kaspa-wasm produced no transaction");
        return { txid: lastTxid };
      });
    },
  };
}

function deriveAddress(k: any, priv: any, networkId: string): string {
  // Version-tolerant: prefer keypair→address, fall back to priv.toAddress.
  try {
    if (typeof priv.toKeypair === "function") {
      return priv.toKeypair().toAddress(networkId).toString();
    }
  } catch {
    /* fall through */
  }
  if (typeof priv.toAddress === "function") return priv.toAddress(networkId).toString();
  if (typeof k.createAddress === "function") {
    return k.createAddress(priv.toPublicKey().toString(), networkId).toString();
  }
  throw new Error("kaspa-wasm: cannot derive address (API mismatch — check kaspa.d.ts)");
}
