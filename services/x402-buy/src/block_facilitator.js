// BLOCK-native settlement for Blockle402 — pay in BLOCK, verified on the Blockle
// chain. NO USDC, NO Base, NO external facilitator: the agent pays BLOCK to a
// receive address on the Blockle chain and proves it with the txid; we verify
// the payment directly against the node explorer. x402-wire-shaped so any x402
// client can speak it, but the asset is BLOCK and settlement is native.
//
// Flow:
//   no X-PAYMENT    -> 402 with a BLOCK payment requirement
//                      { scheme:"blocknative", network:"blockle", asset:"BLOCK",
//                        payTo:"block1…", maxAmountRequired:"<base units>" }
//   X-PAYMENT (txid)-> look up the tx on-chain, confirm an output pays payTo >=
//                      amount with >= N confirmations, dedupe by txid, done.
//
// No key lives here: verification is read-only against the node; the agent signs
// + broadcasts its own BLOCK payment (e.g. via the Blockle wallet/SDK, or by
// first converting another listed asset -> BLOCK through Blockle liquidity).

"use strict";

const BLOCK_DECIMALS = 100000000n; // 1 BLOCK = 1e8 base units
const BLOCK_ADDR = /^block1[0-9a-z]+$/i;

function toBaseUnits(v) {
  // Accept a base-unit integer string/number, or a BLOCK decimal string.
  if (typeof v === "bigint") return v;
  const s = String(v == null ? "" : v).trim();
  if (/^\d+$/.test(s)) return BigInt(s); // already base units
  if (/^\d+\.\d+$/.test(s)) {
    const [whole, frac] = s.split(".");
    const fracPad = (frac + "00000000").slice(0, 8);
    return BigInt(whole) * BLOCK_DECIMALS + BigInt(fracPad);
  }
  throw new Error("invalid BLOCK amount");
}

/** The 402 challenge body + header for a BLOCK-native payment. */
function buildBlockChallenge({ payTo, amountBaseUnits, resource, description, network, maxTimeoutSeconds }) {
  const body = {
    x402Version: 1,
    accepts: [
      {
        scheme: "blocknative",
        network: network || "blockle",
        asset: "BLOCK",
        maxAmountRequired: String(amountBaseUnits),
        payTo,
        resource,
        description: description || "Pay in native BLOCK on the Blockle chain.",
        maxTimeoutSeconds: maxTimeoutSeconds || 1200,
        extra: { decimals: 8, chain: "blockle", convert: "Need BLOCK? Convert any listed asset via Blockle liquidity." },
      },
    ],
  };
  const header = Buffer.from(JSON.stringify(body), "utf8").toString("base64");
  return { body, header };
}

/** Decode an X-PAYMENT header for the BLOCK scheme → { scheme, txid, from? }. */
function parseBlockPayment(xPaymentHeader) {
  const raw = String(xPaymentHeader || "").trim();
  if (!raw) return null;
  let obj = null;
  try {
    obj = JSON.parse(Buffer.from(raw, "base64").toString("utf8"));
  } catch {
    try { obj = JSON.parse(raw); } catch { obj = null; }
  }
  if (!obj) {
    // tolerate a bare txid string
    if (/^[0-9a-fA-F]{64}$/.test(raw)) return { scheme: "blocknative", txid: raw.toLowerCase() };
    return null;
  }
  const txid = obj.txid || obj.txId || obj.hash || (obj.payload && obj.payload.txid);
  if (!txid) return null;
  return { scheme: obj.scheme || "blocknative", txid: String(txid).toLowerCase(), from: obj.from || null };
}

/**
 * Verify a BLOCK payment on-chain. `getTx(txid)` returns a NORMALIZED tx:
 *   { outputs:[{address, amount}], confirmations }   (amount = base units)
 * or null if the tx isn't found. Pure + injectable (tests pass a stub; prod
 * wires it to the node explorer). Returns { ok, amountBaseUnits, from, confirmations }
 * or { ok:false, reason }.
 */
async function verifyBlockPayment(getTx, { txid, payTo, minAmountBaseUnits, confirmations = 1 }) {
  if (!txid || !/^[0-9a-f]{64}$/i.test(txid)) return { ok: false, reason: "bad txid" };
  if (!BLOCK_ADDR.test(payTo || "")) return { ok: false, reason: "bad payTo" };
  let tx;
  try {
    tx = await getTx(txid.toLowerCase());
  } catch (e) {
    return { ok: false, reason: `node lookup failed: ${e.message}` };
  }
  if (!tx) return { ok: false, reason: "tx not found (not yet seen on-chain)" };
  const outs = Array.isArray(tx.outputs) ? tx.outputs : [];
  let paid = 0n;
  for (const o of outs) {
    const addr = o && (o.address || o.recipient || o.to);
    if (addr === payTo) {
      try { paid += BigInt(String(o.amount)); } catch (_) {}
    }
  }
  const need = BigInt(String(minAmountBaseUnits));
  if (paid < need) return { ok: false, reason: `underpaid: ${paid} < ${need} to ${payTo}` };
  const conf = Number(tx.confirmations ?? 0);
  if (conf < confirmations) return { ok: false, reason: `unconfirmed: ${conf}/${confirmations}` };
  return { ok: true, amountBaseUnits: paid.toString(), from: tx.from || null, confirmations: conf };
}

module.exports = { buildBlockChallenge, parseBlockPayment, verifyBlockPayment, toBaseUnits, BLOCK_ADDR };
