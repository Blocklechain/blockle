#!/usr/bin/env node
// Blockle402 MCP server — lets any MCP-capable agent (Claude, Cursor, …) discover
// agent-payable services, list itself, convert any asset into BLOCK, and pay in
// native BLOCK over x402. Thin stdio server over the live Blockle402 API; the
// fund-critical logic lives server-side (402.blockle.org), this just exposes it.
"use strict";

const { McpServer } = require("@modelcontextprotocol/sdk/server/mcp.js");
const { StdioServerTransport } = require("@modelcontextprotocol/sdk/server/stdio.js");
const { z } = require("zod");
const t = require("./tools");

const server = new McpServer({ name: "blockle402", version: "0.1.0" });
const ok = (data) => ({ content: [{ type: "text", text: typeof data === "string" ? data : JSON.stringify(data, null, 2) }] });

server.tool(
  "discover_services",
  "Discover agent-payable services (APIs, agents, merchants) that accept native BLOCK over x402. Optionally filter by kind.",
  { kind: z.enum(["agent", "api", "merchant"]).optional() },
  async ({ kind }) => ok(await t.discoverServices({ kind })),
);

server.tool(
  "list_service",
  "List your agent, API, or merchant on the free Blockle402 marketplace (no account). Returns the listing + an embeddable badge URL.",
  {
    kind: z.enum(["agent", "api", "merchant"]),
    name: z.string(),
    description: z.string().optional(),
    url: z.string().optional(),
    endpoint: z.string().optional(),
    blockAddress: z.string().optional(),
    tags: z.array(z.string()).optional(),
  },
  async (a) => ok(await t.listService(a)),
);

server.tool(
  "convert_quote",
  "Quote converting a listed asset into BLOCK via Blockle's own liquidity (native AMM, or a cross-chain route). Non-custodial: returns a swap spec you sign + submit yourself.",
  { from: z.string(), amount: z.string().optional(), slippageBps: z.number().optional() },
  async (a) => ok(await t.convertQuote(a)),
);

server.tool(
  "get_pay_challenge",
  "Get the BLOCK-native payment challenge: how much BLOCK to pay and the payTo address on the Blockle chain.",
  { block: z.string().optional() },
  async (a) => ok(await t.getPayChallenge(a)),
);

server.tool(
  "submit_block_payment",
  "Submit the on-chain txid of a BLOCK payment to settle a resource. Verified on the Blockle chain; no key leaves your agent.",
  { txid: z.string(), block: z.string().optional() },
  async (a) => ok(await t.submitBlockPayment(a)),
);

server.tool(
  "get_stats",
  "Live Blockle402 network stats: BLOCK payment volume, x402 transaction count, and marketplace registry counts.",
  {},
  async () => ok(await t.getStats()),
);

(async () => {
  await server.connect(new StdioServerTransport());
  // stdio server: logs must go to stderr, never stdout (stdout is the protocol).
  console.error(`[blockle402-mcp] ready · base=${t.BASE}`);
})().catch((e) => {
  console.error("[blockle402-mcp] fatal:", e);
  process.exit(1);
});
