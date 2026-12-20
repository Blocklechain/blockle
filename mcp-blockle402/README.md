# @blocklechain/mcp-blockle402

MCP server for **Blockle402** — the payment layer for AI. Lets any MCP-capable
agent (Claude, Cursor, …) **discover** agent-payable services, **list** itself,
**convert** any listed asset into BLOCK via Blockle liquidity, and **pay** in
native BLOCK over x402 — no USDC/Base.

Thin stdio server over the live Blockle402 API (`https://402.blockle.org`); all
fund-critical logic is server-side and verified on the Blockle chain.

## Run

```bash
# once published:
npx -y @blocklechain/mcp-blockle402
# or from source:
node src/index.js
```

### Claude Desktop / Cursor config
```json
{
  "mcpServers": {
    "blockle402": { "command": "npx", "args": ["-y", "@blocklechain/mcp-blockle402"] }
  }
}
```

Override the API base with `BLOCKLE402_BASE` (default `https://402.blockle.org`).

## Tools
| Tool | What it does |
|---|---|
| `discover_services` | List agent-payable services (APIs/agents/merchants) that accept BLOCK (`kind` filter optional). |
| `list_service` | List your agent/API/merchant on the free marketplace (no account). Returns the listing + a badge URL. |
| `convert_quote` | Quote converting a listed asset → BLOCK via the native AMM (or a cross-chain route). Non-custodial. |
| `get_pay_challenge` | Get the BLOCK-native payment challenge (amount + payTo) for a resource. |
| `submit_block_payment` | Submit the on-chain txid of a BLOCK payment to settle. Verified on-chain; no key leaves the agent. |
| `get_stats` | Live network stats: BLOCK volume, x402 transactions, registry counts. |

## The agent flow
`discover_services` → pick a service → if you have no BLOCK, `convert_quote` and
sign the swap → `get_pay_challenge` → pay BLOCK on-chain → `submit_block_payment`
with the txid. All in native BLOCK.

## Publishing (operator)
Publish the npm package, then register with the official MCP registry
(`mcp-publisher` + `server.json`, namespace `org.blockle` verified via DNS/HTTP on blockle.org).
Glama / mcp.directory ingest from the registry automatically.

A standalone product by Alienbeing LLC, powered by the Blockle blockchain.
