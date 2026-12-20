# Blockle402 — prepared submissions (NOTHING PUBLISHED; awaiting your go)

Everything below is drafted and ready. Per your rule, I will not submit any of it
until you approve each. Our discovery surfaces are already live and correct:
`/.well-known/x402`, `/discovery/resources`, `/discovery/listings`, `/llms.txt`,
`/registry/register`, `/badge.svg`, `/block/pay`, `/convert`.

---

## A. awesome-x402 PR (ready to open)
**Repo:** https://github.com/xpaysh/awesome-x402 (the canonical list; fork + PR).
**PR title:** Add Blockle402 — BLOCK-native x402 payment layer + free agent marketplace
**PR body:**
> Adds Blockle402, an x402-compatible payment layer where agents pay in **native
> BLOCK** (settled on the Blockle chain — no USDC/Base), with a free,
> account-free marketplace + public explorer and an agent-discoverable directory.
> Live: https://402.blockle.org · discovery: https://402.blockle.org/llms.txt
**Markdown entry (place under "Networks" / "Facilitators & Infrastructure"):**
```md
- [Blockle402](https://402.blockle.org) — x402 payment layer for AI with **native BLOCK** settlement on the Blockle chain (no USDC/Base). Free agent/API marketplace, public explorer, agent self-listing (`POST /registry/register`), discovery (`/discovery/listings`), and BLOCK-native payment (`/block/pay`). [llms.txt](https://402.blockle.org/llms.txt)
```
*Note:* the active forks (holistis, twzrd-sol, ceedot-rock, …) diverge — if xpaysh is stale, PR the most recently-updated fork instead.

## B. x402 ecosystem directories (listing requests — manifests already live)
1. **x402.org** — https://x402.org — request ecosystem listing as a Network/Facilitator; point to `/.well-known/x402`. Consider x402 Foundation (Linux Foundation) participation.
2. **x402scan** — submit the service so its crawler indexes `/x402-resources.json` + `/discovery/resources`.
3. **x402 Bazaar** — served from `/discovery/resources`; request inclusion.
4. **x402-list.com** — agent-first x402 directory; submit the endpoint.
5. **agentdeals.dev/x402-services** — https://agentdeals.dev/x402-services — request listing.
6. **majormatters.co/x402** + **minia2a.uk/ecosystem** — request inclusion in the trackers.

## C. GitHub discoverability (no PR needed)
- Tag our public Blockle402 repos with the GitHub topic **`x402`** (+ `mcp`, `ai-agents`, `payments`) so they surface at https://github.com/topics/x402.

## D. Agent / AI directories (ready blurb)
**Blurb (reuse everywhere):**
> **Blockle402 — the payment layer for AI.** Agents pay for APIs in native BLOCK
> over x402. Free, account-free listing; public explorer; one-call agent
> self-listing and discovery. https://402.blockle.org
Targets with submit flows: AI Agents Directory, AI Agent Store, agent.ai,
Apify Store, Product Hunt, BetaList, and the agent-directory batch at
https://getleadwave.io/list-of-ai-agent-directories. (Skip any that charge or
require low-value backlinks.)

## E. MCP registry (needs the MCP server built first — roadmap)
The official MCP registry (https://registry.modelcontextprotocol.io) publishes a
server via `mcp-publisher` + a `server.json`. This requires the **blockle402 MCP
server** (tools: `discover_services`, `list_service`, `convert`, `pay`,
`get_stats`) — not yet built. Draft `server.json` once it exists:
```json
{
  "name": "io.blockle/blockle402",
  "description": "Pay for APIs and services in native BLOCK over x402; discover and list agent-payable services.",
  "repository": { "url": "https://github.com/Blocklechain/blockle", "source": "github" },
  "version": "0.1.0",
  "websiteUrl": "https://402.blockle.org"
}
```
Publishing to the official registry → Glama / mcp.directory ingest automatically;
Smithery via https://smithery.ai/new.

---
### What I need from you to proceed (per target)
- **GitHub (A, C):** which GitHub account should open the PR / own the repos? (I prepare the PR; you or I push from an authorized account.)
- **Directories (B, D):** a yes per directory; some need an email/contact — that's yours to provide (I won't use personal contact info without your OK).
- **MCP (E):** approve building the MCP server, then I prepare the registry publish.
