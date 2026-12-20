// Blockle402 MCP tool logic — thin HTTP client over the live Blockle402 API.
// No wasm/SDK coupling: every tool is a fetch against https://402.blockle.org
// (override with BLOCKLE402_BASE). Factored out of the MCP wiring so it's unit-
// testable against production. Agents use these to discover payable services,
// list themselves, convert any asset -> BLOCK, and pay in native BLOCK.

"use strict";

const BASE = (process.env.BLOCKLE402_BASE || "https://402.blockle.org").replace(/\/+$/, "");

async function j(path, init) {
  const r = await fetch(`${BASE}${path}`, init);
  const text = await r.text();
  let body;
  try { body = JSON.parse(text); } catch { body = text; }
  if (!r.ok && typeof body === "object") body = { httpStatus: r.status, ...body };
  else if (!r.ok) body = { httpStatus: r.status, raw: body };
  return body;
}

/** Discover agent-payable services (APIs/agents/merchants) that accept BLOCK. */
async function discoverServices({ kind } = {}) {
  const q = kind ? `/registry/listings?kind=${encodeURIComponent(kind)}` : `/discovery/listings`;
  return j(q);
}

/** List an agent, API, or merchant on the free marketplace (no account). */
async function listService(input) {
  return j("/registry/register", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(input || {}),
  });
}

/** Quote converting a listed asset into BLOCK via Blockle liquidity (native AMM
 *  or cross-chain route). Non-custodial: returns a swap spec the agent signs. */
async function convertQuote({ from, amount, slippageBps } = {}) {
  const p = new URLSearchParams();
  if (from) p.set("from", from);
  if (amount != null) p.set("amount", String(amount));
  if (slippageBps != null) p.set("slippageBps", String(slippageBps));
  return j(`/convert?${p.toString()}`);
}

/** Get the BLOCK-native payment challenge for a resource: where to pay and how
 *  much (in BLOCK). The agent then pays on-chain and calls submitBlockPayment. */
async function getPayChallenge({ block } = {}) {
  const p = new URLSearchParams();
  if (block != null) p.set("block", String(block));
  const r = await fetch(`${BASE}/block/pay?${p.toString()}`);
  const header = r.headers.get("payment-required");
  const body = await r.json().catch(() => ({}));
  return { httpStatus: r.status, paymentRequiredHeader: header, challenge: body };
}

/** Submit proof of a BLOCK payment (the on-chain txid) to settle. Verified on
 *  the Blockle chain; no key leaves the agent. */
async function submitBlockPayment({ txid, block } = {}) {
  const p = new URLSearchParams();
  if (block != null) p.set("block", String(block));
  const xpayment = Buffer.from(JSON.stringify({ scheme: "blocknative", txid })).toString("base64");
  return j(`/block/pay?${p.toString()}`, { headers: { "X-PAYMENT": xpayment } });
}

/** Live network stats: BLOCK volume, x402 transactions, registry counts. */
async function getStats() {
  return j("/stats");
}

module.exports = {
  BASE,
  discoverServices,
  listService,
  convertQuote,
  getPayChallenge,
  submitBlockPayment,
  getStats,
};
