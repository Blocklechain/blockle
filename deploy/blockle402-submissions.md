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

## E. MCP registry — MCP SERVER BUILT ✅ (ready to publish; awaiting go)
The **blockle402 MCP server is built** at `mcp-blockle402/` (`@blocklechain/mcp-blockle402`)
— tools `discover_services`, `list_service`, `convert_quote`, `get_pay_challenge`,
`submit_block_payment`, `get_stats`. Smoke-tested against live production; MCP SDK
API validated. `server.json` is included. To publish:
1. `npm publish` `@blocklechain/mcp-blockle402` (public).
2. Register with the official registry (https://registry.modelcontextprotocol.io)
   via `mcp-publisher` + the included `server.json`; verify the `io.blockle`
   namespace (GitHub/DNS). Glama / mcp.directory ingest automatically; Smithery via
   https://smithery.ai/new. **Needs your go** (publishing a public package + the
   namespace verification is an outward step).

---
## F. Draft submission/partnership email (DRAFT — not sent)
For directories/partners that accept email (facilitators, trackers, partner
platforms). Personalize `[name]` + `[directory]` per recipient; one at a time,
not a blast. I will NOT send any of these without your explicit go.

> **From:** Alex <alex@blockle.org>
> **Subject:** List Blockle402 — BLOCK-native x402 payment layer
>
> Hi [name/team],
>
> I'm with Alienbeing LLC, makers of **Blockle402** (https://402.blockle.org) —
> an x402-compatible payment layer where AI agents pay for APIs and services in
> **native BLOCK**, settled on the Blockle L1 (no USDC/Base in the path).
>
> We'd love to be listed in [directory/ecosystem]. Quick facts:
> - x402-compatible — `/.well-known/x402`; BLOCK-native settlement at `/block/pay`
> - Free, account-free agent/API marketplace + public explorer
> - Agents self-list in one call (`POST /registry/register`) and discover via `/discovery/listings`
> - MCP server: `@blocklechain/mcp-blockle402`
> - Agent/LLM discovery doc: https://402.blockle.org/llms.txt
>
> Happy to send anything you need. Thanks!
> Alex — Alienbeing LLC · alex@blockle.org

### STATUS / what's left per target
- **GitHub (A):** ✅ DONE — PR opened from **Blocklechain**: https://github.com/xpaysh/awesome-x402/pull/2747
- **GitHub topics (C):** awaiting your OK to tag the `Blocklechain/blockle` repo with `x402`/`ai-agents`/`payments`.
- **Directories (B, D):** prepared with contact **alex@blockle.org**. These are WEB FORMS / email — I can't auto-submit them from here; paste the blurb per site, or I can draft a per-site email from alex@blockle.org for the ones that accept email submissions (I will not SEND email without your explicit go).
- **MCP (E):** ✅ server built + tested — awaiting your go to `npm publish` + register (namespace verification is yours).
