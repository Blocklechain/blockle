// OpenAPI 3.1 discovery document for the x402 payment rail, in the exact shape
// x402scan.com consumes: paid operations carry `x-payment-info` (price +
// protocols) and a `responses.402`, and `info.x-guidance` gives agent-friendly
// guidance. Only the three x402-paid resources are advertised; free endpoints
// are omitted so the crawler never probes them. The runtime 402 is x402 v2
// (see src/x402.js — x402Version:2, CAIP-2 network, PAYMENT-REQUIRED header).
"use strict";

function buildOpenApi(cfg) {
  const base = cfg.publicBaseUrl.replace(/\/+$/, "");
  const x402 = (priceInfo) => ({ price: priceInfo, protocols: [{ x402: {} }] });
  const r402 = { description: "Payment Required" };
  const r200 = (d) => ({ description: d, content: { "application/json": { schema: { type: "object" } } } });

  const guidance =
    "Blockle402 — the x402 payment layer for AI, settled in native BLOCK (no USDC/Base in the path):\n" +
    "- GET/POST /block/pay — receive an x402 402 challenge priced in native BLOCK (scheme blocknative, network blockle, payTo block1…). Pay that BLOCK on the Blockle chain, then retry with X-PAYMENT: base64({scheme:'blocknative',txid:'<your-tx>'}). Verified on-chain.\n" +
    "- GET /convert?from=<asset>&amount=<n> — quote converting any listed asset into BLOCK via Blockle liquidity (native AMM or cross-chain); returns a non-custodial swap spec you sign yourself, then pay at /block/pay.\n" +
    "- GET/POST /x402/buy?to=<block1…>&usdc=<amount> — FUND: buy BLOCK on the sqrt curve, paying USDC over x402; BLOCK is delivered to your address. Funding only.\n" +
    "- GET /discovery/listings — machine-readable feed of payable agents/APIs (name, endpoint, blockAddress, tags).\n" +
    "- POST /registry/register — list your agent/API/merchant for free, no account.\n" +
    "Payments settle in native BLOCK; funding may use USDC via the buy curve. Non-custodial; keys never leave the agent.";

  return {
    openapi: "3.1.0",
    info: {
      title: "Blockle402 — x402 payment layer for AI (native BLOCK)",
      description:
        "Pay for APIs and services in native BLOCK over x402 — discover, list, convert-to-BLOCK, " +
        "and settle on the Blockle chain. No USDC/Base.",
      version: "1.0.0",
      "x-guidance": guidance,
      contact: { name: "Blockle402", email: "alex@blockle.org", url: "https://402.blockle.org" },
    },
    servers: [{ url: base }],
    paths: {
      "/block/pay": {
        get: { operationId: "blockPayChallenge", summary: "Get a native-BLOCK x402 payment challenge (scheme blocknative).", tags: ["block"], responses: { 402: r402, 200: r200("402 challenge priced in native BLOCK (payTo block1…).") } },
        post: { operationId: "blockPaySettle", summary: "Submit the on-chain BLOCK txid (X-PAYMENT) to settle.", tags: ["block"], responses: { 402: r402, 200: r200("Verified on-chain; action performed / signed receipt.") } },
      },
      "/convert": {
        get: { operationId: "convertToBlock", summary: "Quote converting a listed asset into BLOCK (non-custodial swap spec).", tags: ["block"], parameters: [ { name: "from", in: "query", required: true, schema: { type: "string" }, example: "USDC" }, { name: "amount", in: "query", required: true, schema: { type: "string" }, example: "5.0" } ], responses: { 200: r200("Convert quote + non-custodial swap spec; then pay at /block/pay.") } },
      },
      "/x402/buy": {
        get: {
          operationId: "buyBlockGet",
          summary: "Buy BLOCK on the sqrt primary-sale curve (USDC over x402).",
          tags: ["x402"],
          "x-payment-info": x402({ mode: "dynamic", currency: "USD", min: "0.10", max: "100000" }),
          parameters: [
            { name: "to", in: "query", required: true, schema: { type: "string", pattern: "^block1[0-9a-z]+$" }, example: "block1qexampleexampleexampleexampleexampleexampleq", description: "BLOCK recipient address (block1…)." },
            { name: "usdc", in: "query", required: true, schema: { type: "string" }, example: "1.00", description: "USDC amount to spend (dollars)." },
          ],
          responses: { 402: r402, 200: r200("BLOCK released; delivery txid + amounts.") },
        },
        post: {
          operationId: "buyBlockPost",
          summary: "Buy BLOCK (POST body form).",
          tags: ["x402"],
          "x-payment-info": x402({ mode: "dynamic", currency: "USD", min: "0.10", max: "100000" }),
          requestBody: {
            required: true,
            content: { "application/json": { schema: {
              type: "object", required: ["to", "usdc"],
              properties: { to: { type: "string", example: "block1qexampleexampleexampleexampleexampleexampleq" }, usdc: { type: "string", example: "1.00" } },
            } } },
          },
          responses: { 402: r402, 200: r200("BLOCK released; delivery txid + amounts.") },
        },
      },
      "/x402/list": {
        post: {
          operationId: "payListingFee",
          summary: `Self-serve listing fee ($${cfg.listingFeeUsd} + $${cfg.perPairFeeUsd}/extra pair).`,
          tags: ["x402"],
          "x-payment-info": x402({ mode: "dynamic", currency: "USD", min: String(cfg.listingFeeUsd), max: String(cfg.listingFeeUsd + cfg.perPairFeeUsd * 20) }),
          requestBody: {
            required: true,
            content: { "application/json": {
              schema: {
                type: "object", required: ["asset"],
                properties: {
                  asset: { type: "object", required: ["symbol", "chain", "kind"], properties: {
                    symbol: { type: "string", example: "DEMO" }, chain: { type: "string", example: "block" },
                    kind: { type: "string", example: "block20" }, addr: { type: "string" },
                    decimals: { type: "integer", example: 8 }, logo: { type: "string" },
                  } },
                  extraPairs: { type: "array", items: { type: "string" }, example: ["USDC"] },
                },
              },
              example: { asset: { symbol: "DEMO", chain: "block", kind: "block20", decimals: 8 }, extraPairs: ["USDC"] },
            } },
          },
          responses: { 402: r402, 200: r200("Signed 'listing-paid' receipt + markets.") },
        },
      },
      "/x402/pay": {
        post: {
          operationId: "payAction",
          summary: "Generic priced action over x402.",
          tags: ["x402"],
          "x-payment-info": x402({ mode: "dynamic", currency: "USD", min: "0.01", max: "100000" }),
          requestBody: {
            required: true,
            content: { "application/json": {
              schema: { type: "object", required: ["actionId", "usd"], properties: { actionId: { type: "string", example: "demo-action" }, usd: { type: "number", example: 1 } } },
              example: { actionId: "demo-action", usd: 1 },
            } },
          },
          responses: { 402: r402, 200: r200("Signed 'action-paid' receipt.") },
        },
      },
    },
  };
}

module.exports = { buildOpenApi };
