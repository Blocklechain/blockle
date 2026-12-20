// The x402 payment-rail HTTP service — the agent payment rail for the whole
// Blockle super-exchange. Three priced resources (buy / list / pay) plus
// discovery (manifest + Bazaar extension). Every priced path is:
//
//   no X-PAYMENT        -> 402 with payment requirements (official SDK shape)
//   X-PAYMENT present   -> decode -> verify -> KYC/geo screen -> settle USDC
//                          via the facilitator -> perform action -> receipt
//
// Idempotent + crash-safe: every payment is written to the ledger BEFORE
// settlement and only marked released after the action succeeds; a replay of
// the same X-PAYMENT returns the stored result instead of paying twice.
//
// Keys NEVER live here: USDC settlement is done by the facilitator against the
// client's signed authorization; BLOCK release shells the reserve wallet CLI
// (which holds the reserve key). Receipts are HMAC-signed with a shared secret.

"use strict";

const express = require("express");

const {
  loadServiceConfig,
  loadBuyConfig,
  loadTreasury,
  treasuryPayTo,
  assertMoneyAllowed,
  facilitatorFor,
} = require("./config");
const { Ledger, paymentIdFromHeader } = require("./ledger");
const { Registry } = require("./registry");
const bf = require("./block_facilitator");
const { quoteConvert } = require("./convert");
const { loadKyc } = require("./kyc");
const { quoteBuy, blockToBaseUnits, usdToMicroUsdc, microUsdcToUsd, isKnownCurve, reserveSourceFor } = require("./curve");
const { readReserveUsd } = require("./reserve");
const { releaseBlock } = require("./release");
const { signReceipt } = require("./receipts");
const { buildRequirements, buildChallengeV2, verifyAndSettle } = require("./x402");
const { buildManifest, buildDiscoveryList } = require("./discovery");
const { buildOpenApi } = require("./openapi");

const BLOCK_ADDR = /^block1[0-9a-z]+$/i;

function createApp(overrides = {}) {
  const cfg = overrides.cfg || loadServiceConfig();
  const buyCfg = overrides.buyCfg || loadBuyConfig(cfg);
  const treasury = overrides.treasury || loadTreasury(cfg);
  const ledger = overrides.ledger || new Ledger(cfg.ledgerPath);
  // Blockle402 marketplace registry (free, public). Shares the service DB file
  // (own `listings` table alongside `payments`).
  const registry = overrides.registry || new Registry(cfg.registryPath || cfg.ledgerPath);
  const kyc = overrides.kyc || loadKyc(cfg);

  const reservePayTo = () => (buyCfg.usdc && buyCfg.usdc.reserveAddr) || "";
  // mainnet networks draw the treasury from the mainnet bucket; testnets
  // (base-sepolia, etc.) from the testnet bucket.
  const MAINNET_NETS = new Set(["base", "ethereum", "polygon", "avalanche"]);
  const treasuryAddr = () => treasuryPayTo(treasury, cfg.network, MAINNET_NETS.has(cfg.network));

  const app = express();
  app.use(express.json({ limit: "256kb" }));

  // Set the x402 v2 402 response headers (PAYMENT-REQUIRED carries the base64
  // challenge; Link points crawlers at the OpenAPI; CORS exposes the header).
  function set402Headers(res, header) {
    res.set("PAYMENT-REQUIRED", header);
    res.set("Access-Control-Expose-Headers", "PAYMENT-REQUIRED");
    res.set("Access-Control-Allow-Origin", "*");
    res.set("Link", '</openapi.json>; rel="service-desc"; type="application/vnd.oai.openapi+json"');
  }

  // paywall-first: advertise a 402 challenge BEFORE input validation so x402
  // crawlers (x402scan.com) can discover the price without supplying params.
  function send402(res, { payTo, usdcMicro, resource, description, method }) {
    // compliance gate still wins over the paywall: a gated mainnet path must
    // return 503 (not advertise a 402 challenge) until legal review is recorded.
    try {
      assertMoneyAllowed(cfg, cfg.network);
    } catch (e) {
      return res.status(503).json({ error: String(e.message) });
    }
    const ch = buildChallengeV2({
      network: cfg.network,
      payTo: payTo || "0x0000000000000000000000000000000000000000",
      amountAtomic: usdcMicro,
      resource,
      method,
      description,
      maxTimeoutSeconds: cfg.maxTimeoutSeconds,
    });
    set402Headers(res, ch.header);
    return res.status(402).json(ch.body);
  }

  // ---- core priced-request handler (402 → verify → screen → settle → act) --
  async function handlePriced(req, res, spec) {
    // spec: { kind, resource, path, description, inputSchema, outputSchema,
    //         payTo, usdcMicro, amountUsd, recipient, perform }
    try {
      assertMoneyAllowed(cfg, cfg.network);
    } catch (e) {
      return res.status(503).json({ error: String(e.message) });
    }

    if (!spec.payTo) {
      return res
        .status(503)
        .json({ error: `no payTo address configured for ${spec.kind} on network ${cfg.network}` });
    }

    const requirements = [
      buildRequirements({
        network: cfg.network,
        payTo: spec.payTo,
        maxAmountRequired: spec.usdcMicro,
        resource: spec.resource,
        description: spec.description,
        inputSchema: spec.inputSchema,
        outputSchema: spec.outputSchema,
        maxTimeoutSeconds: cfg.maxTimeoutSeconds,
      }),
    ];

    const xPayment = req.header("X-PAYMENT");
    if (!xPayment) {
      const ch = buildChallengeV2({
        network: cfg.network, payTo: spec.payTo, amountAtomic: spec.usdcMicro,
        resource: spec.resource, method: req.method, description: spec.description,
        maxTimeoutSeconds: cfg.maxTimeoutSeconds,
      });
      set402Headers(res, ch.header);
      return res.status(402).json(ch.body);
    }

    const id = paymentIdFromHeader(xPayment);
    const existing = ledger.get(id);

    // idempotent replay of a completed payment → return the stored receipt
    if (existing && existing.status === "released" && existing.receipt_json) {
      return res.status(200).json({ ...JSON.parse(existing.receipt_json), idempotentReplay: true });
    }

    let settleTxHash;
    let payer;

    if (existing && existing.status === "settled") {
      // crash-resume: USDC already settled, only the action is outstanding.
      settleTxHash = existing.settle_txhash;
      payer = existing.payer;
    } else {
      // daily cap (configurable) — enforced on fresh settlements only
      const cap = BigInt(Math.round(cfg.dailyCapUsd * 1e6));
      if (ledger.todayMicro() + BigInt(spec.usdcMicro) > cap) {
        return res.status(429).json({ error: `daily settlement cap of $${cfg.dailyCapUsd} reached` });
      }

      ledger.begin({
        id,
        kind: spec.kind,
        network: cfg.network,
        usdcMicro: spec.usdcMicro,
        payTo: spec.payTo,
        request: spec.request || {},
      });

      let vs;
      try {
        vs = await verifyAndSettle({
          facilitatorUrl: facilitatorFor(cfg),
          xPaymentHeader: xPayment,
          requirements,
          beforeSettle: async ({ payer: p }) => {
            const screen = await kyc.screen({
              payer: p,
              recipient: spec.recipient,
              network: cfg.network,
              kind: spec.kind,
              amountUsd: spec.amountUsd,
            });
            return screen;
          },
        });
      } catch (e) {
        ledger.markFailed(id, e.message);
        return res.status(502).json({ error: `facilitator error: ${e.message}` });
      }

      if (!vs.ok) {
        ledger.markFailed(id, vs.reason);
        if (vs.denied) return res.status(403).json({ error: vs.reason });
        // payment invalid/unsettled → re-challenge so the client can pay again
        {
          const ch = buildChallengeV2({
            network: cfg.network, payTo: spec.payTo, amountAtomic: spec.usdcMicro,
            resource: spec.resource, method: req.method, description: spec.description,
            maxTimeoutSeconds: cfg.maxTimeoutSeconds,
          });
          set402Headers(res, ch.header);
          return res.status(402).json(ch.body);
        }
      }

      ledger.markSettled(id, { payer: vs.payer, settleTxhash: vs.txHash });
      if (vs.responseHeader) res.set("X-PAYMENT-RESPONSE", vs.responseHeader);
      settleTxHash = vs.txHash;
      payer = vs.payer;
    }

    // perform the action (release BLOCK / issue receipt)
    let result;
    try {
      result = await spec.perform({ id, settleTxHash, payer });
    } catch (e) {
      ledger.markFailed(id, `action failed after settlement: ${e.message}`);
      return res.status(500).json({
        error: `payment settled but action failed — recorded for operator retry: ${e.message}`,
        paymentId: id,
        settleTxHash,
      });
    }

    ledger.markReleased(id, {
      resultTxid: result.txid || null,
      receipt: result.body,
      // BLOCK base units delivered by a buy (absent for list/pay) → real volume.
      blockOut: result.body && result.body.blockOut,
    });
    return res.status(200).json(result.body);
  }

  // ---- (a) /x402/buy — buy BLOCK on the sqrt curve -------------------------
  async function buyHandler(req, res) {
    const src = req.method === "GET" ? req.query : req.body || {};
    const to = String(src.to || src.recipient || "").trim();
    const usdc = src.usdc;
    if (!req.header("X-PAYMENT")) {
      return send402(res, {
        payTo: reservePayTo(),
        usdcMicro: Number(usdc) > 0 ? usdToMicroUsdc(Number(usdc)) : 1_000_000,
        resource: `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/buy`,
        description: "Buy BLOCK on the sqrt primary-sale curve (USDC over x402).",
        method: req.method,
      });
    }
    if (!BLOCK_ADDR.test(to)) {
      return res.status(400).json({ error: "invalid or missing `to` (expected a block1… address)" });
    }
    const usdNum = Number(usdc);
    if (!(usdNum > 0)) {
      return res.status(400).json({ error: "invalid or missing `usdc` (expected a positive dollar amount)" });
    }
    // Optional curve selector. Empty → the main 210k/$2M curve; a named curve
    // (e.g. "avg1-20k", the $1-average 20k-BLOCK premine curve) prices the buy
    // along that dedicated curve instead. BLOCK is still dispensed from the
    // premine via releaseBlock (gated: dryRun on testnet, mainnet money path
    // asserted elsewhere) — selecting a curve changes pricing, not gating.
    const curveName = String(src.curve || "").trim() || undefined;
    if (!isKnownCurve(buyCfg, curveName)) {
      return res.status(400).json({ error: `unknown curve: ${curveName}` });
    }
    let usdcMicro;
    try {
      usdcMicro = usdToMicroUsdc(usdNum);
    } catch (e) {
      return res.status(400).json({ error: String(e.message) });
    }

    const resource = `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/buy`;
    return handlePriced(req, res, {
      kind: "buy",
      resource,
      description: "Buy BLOCK on the sqrt primary-sale curve (USDC over x402).",
      inputSchema: { type: "http", queryParams: { to: "block1…", usdc: "USDC dollars" } },
      outputSchema: { blockOut: "base units", blockTxid: "hex" },
      payTo: reservePayTo(),
      usdcMicro,
      amountUsd: usdNum,
      recipient: to,
      request: { to, usdc: usdNum, curve: curveName || "main" },
      perform: async ({ id, settleTxHash, payer }) => {
        // price against the LIVE curve at settlement time (reserve read now).
        // A dedicated curve prices against its own reserve source (R=0 → floor
        // when it has no configured reserve); the main curve reads Base.
        const R = await readReserveUsd(reserveSourceFor(buyCfg, curveName));
        const q = quoteBuy(buyCfg, usdNum, R, curveName);
        const blockBase = blockToBaseUnits(q.blockOut);
        const rel = await releaseBlock(cfg, to, blockBase, { idempotencyKey: id });
        return {
          txid: rel.txid,
          body: {
            kind: "buy",
            recipient: to,
            usdcIn: usdcMicro,
            usdIn: usdNum,
            blockOut: blockBase.toString(),
            blockOutDisplay: rel.amount,
            blockTxid: rel.txid,
            avgPrice: q.avgPrice,
            spotPrice: q.spotPrice,
            curve: q.curve,
            reserveUsd: R,
            network: cfg.network,
            payer,
            settleTxHash,
            receipt: id,
            dryRun: rel.dryRun,
          },
        };
      },
    });
  }
  app.get("/x402/buy", buyHandler);
  app.post("/x402/buy", buyHandler);

  // GET probes for the POST-only resources: x402scan discovers by probing with
  // GET, so a GET must return the 402 challenge (not 404). The real action is
  // still POST (below). base URL for the resource field:
  const BASE = cfg.publicBaseUrl.replace(/\/+$/, "");
  app.get("/x402/list", (req, res) =>
    send402(res, {
      payTo: treasuryAddr(),
      usdcMicro: usdToMicroUsdc(cfg.listingFeeUsd),
      resource: `${BASE}/x402/list`,
      description: `Self-serve listing fee ($${cfg.listingFeeUsd} + $${cfg.perPairFeeUsd}/extra pair).`,
      method: "GET",
    }),
  );
  app.get("/x402/pay", (req, res) =>
    send402(res, {
      payTo: treasuryAddr(),
      usdcMicro: 1_000_000,
      resource: `${BASE}/x402/pay`,
      description: "Generic priced action over x402.",
      method: "GET",
    }),
  );

  // ---- (b) /x402/list — listing fee → signed 'listing-paid' receipt --------
  app.post("/x402/list", async (req, res) => {
    const body = req.body || {};
    const asset = body.asset;
    const extraPairs = Array.isArray(body.extraPairs) ? body.extraPairs : [];
    if (!req.header("X-PAYMENT")) {
      return send402(res, {
        payTo: treasuryAddr(),
        usdcMicro: usdToMicroUsdc(cfg.listingFeeUsd + cfg.perPairFeeUsd * extraPairs.length),
        resource: `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/list`,
        description: `Self-serve listing fee ($${cfg.listingFeeUsd} + $${cfg.perPairFeeUsd}/extra pair).`,
      });
    }
    if (!asset || !asset.symbol || !asset.chain || !asset.kind) {
      return res
        .status(400)
        .json({ error: "listing requires asset {symbol, chain, kind, decimals, addr?}" });
    }
    const totalUsd = cfg.listingFeeUsd + cfg.perPairFeeUsd * extraPairs.length;
    // mandatory BLOCK pair is always first and non-removable
    const markets = [`BLOCK/${asset.symbol}`, ...extraPairs.map((p) => `${asset.symbol}/${p}`)];
    const usdcMicro = usdToMicroUsdc(totalUsd);
    const resource = `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/list`;

    return handlePriced(req, res, {
      kind: "list",
      resource,
      description: `Self-serve listing fee ($${cfg.listingFeeUsd} + $${cfg.perPairFeeUsd}/extra pair).`,
      inputSchema: { type: "http", bodyFields: { asset: "AssetSpec", extraPairs: "string[]" } },
      outputSchema: { kind: "listing-paid", receipt: "object", signature: "hex" },
      payTo: treasuryAddr(),
      usdcMicro,
      amountUsd: totalUsd,
      recipient: treasuryAddr(),
      request: { asset, extraPairs, totalUsd },
      perform: async ({ id, settleTxHash, payer }) => {
        const signed = signReceipt(cfg, {
          kind: "listing-paid",
          asset,
          extraPairs,
          markets,
          totalUsd,
          breakdown: [
            { item: `asset ${asset.symbol} + BLOCK/${asset.symbol} pair`, usd: cfg.listingFeeUsd },
            ...extraPairs.map((p) => ({ item: `pair ${asset.symbol}/${p}`, usd: cfg.perPairFeeUsd })),
          ],
          payTo: treasuryAddr(),
          network: cfg.network,
          usdcMicro,
          settleTxHash,
          payer,
          x402PaymentId: id,
        });
        return {
          txid: settleTxHash,
          body: { kind: "listing-paid", ...signed, markets },
        };
      },
    });
  });

  // ---- (c) /x402/pay — generic priced action -------------------------------
  app.post("/x402/pay", async (req, res) => {
    const body = req.body || {};
    const actionId = String(body.actionId || "").trim();
    const usd = Number(body.usd);
    if (!req.header("X-PAYMENT")) {
      return send402(res, {
        payTo: treasuryAddr(),
        usdcMicro: usd > 0 ? usdToMicroUsdc(usd) : 1_000_000,
        resource: `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/pay`,
        description: "Generic priced action over x402.",
      });
    }
    if (!actionId) return res.status(400).json({ error: "missing actionId" });
    if (!(usd > 0)) return res.status(400).json({ error: "invalid or missing usd amount" });
    const usdcMicro = usdToMicroUsdc(usd);
    const resource = `${cfg.publicBaseUrl.replace(/\/+$/, "")}/x402/pay`;

    return handlePriced(req, res, {
      kind: "pay",
      resource,
      description: "Generic priced action over x402.",
      inputSchema: { type: "http", bodyFields: { actionId: "string", usd: "number" } },
      outputSchema: { kind: "action-paid", receipt: "object", signature: "hex" },
      payTo: treasuryAddr(),
      usdcMicro,
      amountUsd: usd,
      recipient: treasuryAddr(),
      request: { actionId, usd },
      perform: async ({ id, settleTxHash, payer }) => {
        const signed = signReceipt(cfg, {
          kind: "action-paid",
          actionId,
          usd,
          payTo: treasuryAddr(),
          network: cfg.network,
          usdcMicro,
          settleTxHash,
          payer,
          x402PaymentId: id,
        });
        return { txid: settleTxHash, body: { kind: "action-paid", ...signed } };
      },
    });
  });

  // ---- discovery -----------------------------------------------------------
  // OpenAPI spec — the discovery document x402scan.com reads. Paid ops carry
  // the x402 security scheme; free ops carry security:[] (not payment-probed).
  app.get("/openapi.json", (_req, res) => res.json(buildOpenApi(cfg)));
  app.get("/.well-known/x402", (_req, res) => res.json(buildOpenApi(cfg)));
  app.get("/x402-resources.json", (_req, res) => res.json(buildManifest(cfg)));
  app.get("/discovery/resources", (_req, res) =>
    res.json(buildDiscoveryList(cfg, { treasuryPayTo: treasuryAddr(), reservePayTo: reservePayTo() })),
  );

  // ---- ops -----------------------------------------------------------------
  app.get("/healthz", (_req, res) =>
    res.json({
      ok: true,
      network: cfg.network,
      mainnetEnabled: cfg.mainnetEnabled && cfg.legalReviewCompleted,
      facilitator: (() => {
        try {
          return facilitatorFor(cfg);
        } catch (e) {
          return `unavailable: ${e.message}`;
        }
      })(),
      reserveConfigured: !!reservePayTo(),
      treasuryConfigured: !!treasuryAddr(),
      releaseDryRun: cfg.release.dryRun,
    }),
  );
  app.get("/ledger/recent", (req, res) => {
    res.set("Access-Control-Allow-Origin", "*");
    const statuses = typeof req.query.status === "string" && req.query.status
      ? req.query.status.split(",").map((s) => s.trim()).filter(Boolean)
      : undefined;
    const limit = Math.max(1, Math.min(Number(req.query.limit) || 100, 200));
    res.json(ledger.recent(limit, { statuses }));
  });

  // ---- Blockle402 dashboard + marketplace (public, account-free) -----------
  // CORS-open reads: these carry no PII and power 402.blockle.org. All figures
  // are REAL (summed from the ledger/registry) — zeros on a fresh install, never
  // estimated.
  const pub = (res) => res.set("Access-Control-Allow-Origin", "*");

  // Combined dashboard snapshot: x402 payment volume/count + registry counts.
  // (Chain height/supply come from the node explorer, fetched separately by the
  // page from blockle.org/api/explorer/stats.)
  app.get("/stats", (_req, res) => {
    pub(res).json({ x402: ledger.stats(), registry: registry.stats(), network: cfg.network });
  });

  // Marketplace registry — FREE registration, public listing. No account.
  app.get("/registry/stats", (_req, res) => pub(res).json(registry.stats()));
  app.get("/registry/listings", (req, res) => {
    const kind = typeof req.query.kind === "string" ? req.query.kind : undefined;
    pub(res).json({ listings: registry.list({ kind, limit: req.query.limit }) });
  });
  app.get("/registry/listing/:id", (req, res) => {
    const l = registry.get(req.params.id);
    if (!l) return pub(res).status(404).json({ error: "not found" });
    return pub(res).json(l);
  });
  // Self-documenting GET so an AI agent that probes the endpoint learns exactly
  // how to list itself — one free, no-auth POST. (Writes stay POST-only.)
  app.get("/registry/register", (_req, res) => {
    pub(res).json({
      description: "List an AI agent, API, or merchant on Blockle402. Free, no account, no auth.",
      method: "POST",
      url: (cfg.publicBaseUrl ? "" : "") + "/registry/register",
      contentType: "application/json",
      required: ["kind", "name"],
      fields: {
        kind: "agent | api | merchant",
        name: "string (<=120)",
        description: "string (<=1000), optional",
        url: "https URL, optional",
        endpoint: "https x402 endpoint, optional",
        blockAddress: "block1… address you receive at, optional",
        tags: "array of short strings, optional",
      },
      example: {
        kind: "api", name: "My Weather API", description: "Forecasts, paid per call in BLOCK",
        url: "https://weather.example.com", endpoint: "https://weather.example.com/x402/forecast", tags: ["weather"],
      },
      returns: "{ ok:true, listing:{ id, kind, name, verified:false, badge:'/badge/<id>.svg', … } }",
      discovery: "GET /discovery/listings returns all payable listings for agents.",
    });
  });
  // Preflight for the free registration POST.
  app.options("/registry/register", (_req, res) => {
    pub(res).set("Access-Control-Allow-Methods", "POST, OPTIONS");
    res.set("Access-Control-Allow-Headers", "content-type");
    res.status(204).end();
  });
  app.post("/registry/register", (req, res) => {
    try {
      const listing = registry.register(req.body || {});
      listing.badge = "/badge/" + listing.id + ".svg"; // ready-to-embed badge path
      return pub(res).json({ ok: true, listing });
    } catch (e) {
      return pub(res).status(400).json({ ok: false, error: String(e.message || e) });
    }
  });

  // Agent-facing discovery: the payable listings (agents/APIs with an endpoint),
  // lean + machine-readable, so an autonomous agent can find services to pay.
  app.get("/discovery/listings", (_req, res) => {
    const items = registry
      .list({ limit: 500 })
      .filter((l) => l.endpoint || l.url)
      .map((l) => ({
        id: l.id, kind: l.kind, name: l.name, endpoint: l.endpoint || null,
        url: l.url || null, blockAddress: l.blockAddress || null, tags: l.tags,
        verified: l.verified, badge: `/badge/${l.id}.svg`,
      }));
    pub(res).json({ network: "blockle", rail: "x402", count: items.length, listings: items });
  });

  // Embeddable "Accepts BLOCK · x402" badge (the advertise-you-accept-BLOCK
  // flywheel). Per-listing badge reflects verified state; /badge.svg is generic.
  function badgeSvg(right, color) {
    const left = "accepts";
    const cw = 6.6; // approx char width at 11px
    const lw = 54, rw = Math.max(74, Math.round(right.length * cw) + 24), h = 20, w = lw + rw;
    const e = (s) => String(s).replace(/[&<>]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" }[c]));
    return `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}" role="img" aria-label="accepts ${e(right)}">
  <rect rx="3" width="${w}" height="${h}" fill="#1b1e24"/>
  <rect rx="3" x="${lw}" width="${rw}" height="${h}" fill="${color}"/>
  <rect rx="3" width="${w}" height="${h}" fill="#fff" fill-opacity="0.05"/>
  <g font-family="Verdana,DejaVu Sans,Geneva,sans-serif" font-size="11">
    <text x="${lw / 2}" y="14" fill="#cdd3db" text-anchor="middle">${left}</text>
    <text x="${lw + rw / 2}" y="14" fill="#05251a" text-anchor="middle" font-weight="bold">${e(right)}</text>
  </g></svg>`;
  }
  function sendSvg(res, svg) {
    res.set("Content-Type", "image/svg+xml; charset=utf-8");
    res.set("Cache-Control", "public, max-age=300");
    res.set("Access-Control-Allow-Origin", "*");
    return res.send(svg);
  }
  app.get("/badge.svg", (_req, res) => sendSvg(res, badgeSvg("BLOCK · x402", "#22e39a")));
  app.get("/badge/:id.svg", (req, res) => {
    const id = String(req.params.id || "").replace(/\.svg$/i, "");
    const l = registry.get(id);
    if (!l) return sendSvg(res, badgeSvg("BLOCK · x402", "#22e39a"));
    return sendSvg(res, l.verified ? badgeSvg("BLOCK · active", "#22e39a") : badgeSvg("BLOCK · x402", "#5b8cff"));
  });

  // ---- BLOCK-NATIVE settlement (Blockle402: pay in BLOCK, no USDC/Base) -----
  // Verified on the Blockle chain against the node explorer. The agent pays BLOCK
  // to our receive address and proves it with the txid; if it has no BLOCK it
  // first converts a listed asset -> BLOCK via Blockle liquidity (see /convert
  // and the SDK AMM swap). No key here — verification is read-only.
  // Operator-controlled BLOCK receive address (where agents' BLOCK payments land).
  // X402_BLOCK_PAYTO wins; else the treasury's BLOCK address. Change it anytime.
  const blockPayTo = () => (overrides.blockPayTo || process.env.X402_BLOCK_PAYTO || (treasury && treasury.block) || "").trim();
  const BLOCK_CONFIRMATIONS = Number(process.env.X402_BLOCK_CONFIRMATIONS || 2);
  const BLOCK_EXPLORER = (process.env.X402_BLOCK_EXPLORER || "https://blockle.org/api/explorer").replace(/\/+$/, "");
  // Normalized on-chain tx reader (injectable for tests via overrides.blockGetTx).
  const blockGetTx = overrides.blockGetTx || (async (txid) => {
    const r = await fetch(`${BLOCK_EXPLORER}/tx/${encodeURIComponent(txid)}`);
    if (!r.ok) return null;
    const j = await r.json();
    const tx = j.tx || j.transaction || j;
    const outputs = (tx.outputs || []).map((o) => ({ address: o.recipient || o.address || o.to, amount: o.amount }));
    let confirmations = Number(j.confirmations ?? tx.confirmations ?? NaN);
    if (!Number.isFinite(confirmations)) {
      const h = Number(j.height ?? tx.height ?? j.block_height ?? NaN);
      if (Number.isFinite(h)) {
        try { const s = await (await fetch(`${BLOCK_EXPLORER}/stats`)).json(); confirmations = Math.max(0, Number(s.height) - h + 1); }
        catch (_) { confirmations = 0; }
      } else confirmations = 0;
    }
    const from = (tx.inputs && tx.inputs[0] && (tx.inputs[0].address || tx.inputs[0].recipient)) || null;
    return { outputs, confirmations, from };
  });

  async function blockPayHandler(req, res) {
    res.set("Access-Control-Allow-Origin", "*");
    const src = req.method === "GET" ? req.query : req.body || {};
    const payTo = blockPayTo();
    const resource = `${(cfg.publicBaseUrl || "").replace(/\/+$/, "")}/block/pay`;
    if (!bf.BLOCK_ADDR.test(payTo)) return res.status(503).json({ error: "BLOCK receive address not configured" });
    let amountBase;
    try { amountBase = bf.toBaseUnits(src.block != null ? src.block : (src.amount != null ? src.amount : "0.01")); }
    catch (e) { return res.status(400).json({ error: "invalid BLOCK amount" }); }
    if (amountBase <= 0n) return res.status(400).json({ error: "amount must be positive" });

    const xp = req.header("X-PAYMENT");
    if (!xp) {
      const ch = bf.buildBlockChallenge({
        payTo, amountBaseUnits: amountBase.toString(), resource,
        description: String(src.description || "Blockle402 BLOCK-native payment"),
        network: "blockle", maxTimeoutSeconds: cfg.maxTimeoutSeconds,
      });
      res.set("PAYMENT-REQUIRED", ch.header);
      res.set("Access-Control-Expose-Headers", "PAYMENT-REQUIRED");
      return res.status(402).json(ch.body);
    }
    const pay = bf.parseBlockPayment(xp);
    if (!pay || !pay.txid) return res.status(400).json({ error: "bad X-PAYMENT (expected a BLOCK txid)" });
    const id = "blockpay:" + pay.txid;
    const existing = ledger.get(id);
    if (existing && existing.status === "released") {
      return res.json({ ok: true, replay: true, txid: pay.txid, paidBaseUnits: existing.block_out, receipt: id });
    }
    ledger.begin({ id, kind: "blockpay", network: "blockle", payTo, request: { resource, amount: amountBase.toString() } });
    const v = await bf.verifyBlockPayment(blockGetTx, {
      txid: pay.txid, payTo, minAmountBaseUnits: amountBase.toString(), confirmations: BLOCK_CONFIRMATIONS,
    });
    if (!v.ok) return res.status(402).json({ error: `payment not verified: ${v.reason}`, paymentId: id, retryable: true });
    ledger.markSettled(id, { payer: v.from || pay.from || null, settleTxhash: pay.txid });
    ledger.markReleased(id, {
      resultTxid: pay.txid, blockOut: v.amountBaseUnits,
      receipt: { kind: "blockpay", resource, paidBaseUnits: v.amountBaseUnits, txid: pay.txid, confirmations: v.confirmations },
    });
    return res.json({
      ok: true, kind: "blockpay", resource, payTo, txid: pay.txid,
      paidBaseUnits: v.amountBaseUnits, paidBlock: Number(v.amountBaseUnits) / 1e8,
      confirmations: v.confirmations, receipt: id,
    });
  }
  app.get("/block/pay", blockPayHandler);
  app.post("/block/pay", blockPayHandler);

  // ---- /convert — agent "I have no BLOCK" path (quote + route, non-custodial) -
  const DEX_BASE = (process.env.X402_BLOCK_DEX || "https://blockle.org/api/dex").replace(/\/+$/, "");
  let _poolCache = { at: 0, pools: [] };
  const getPools = overrides.getPools || (async () => {
    if (Date.now() - _poolCache.at < 15000) return _poolCache.pools;
    const r = await fetch(`${DEX_BASE}/pools`);
    if (!r.ok) throw new Error(`dex pools ${r.status}`);
    const j = await r.json();
    _poolCache = { at: Date.now(), pools: j.pools || [] };
    return _poolCache.pools;
  });
  app.get("/convert", async (req, res) => {
    res.set("Access-Control-Allow-Origin", "*");
    const from = typeof req.query.from === "string" ? req.query.from : "";
    if (!from) {
      return res.json({
        description: "Convert a listed asset into BLOCK via Blockle's own liquidity, then pay at /block/pay. Non-custodial: you sign + submit the swap yourself.",
        usage: "GET /convert?from=<symbol|token|poolId>&amount=<decimal or base units>[&slippageBps=100]",
        notes: "Native BLOCK<->token pools quote instantly (0.30% fee). Assets with no native pool are routed to the cross-chain swap. BLOCK in = no conversion needed.",
        then: "Pay the service in BLOCK at POST /block/pay with the BLOCK you receive.",
        buyWithUsdc: "Or buy BLOCK directly over the sqrt curve: GET/POST /x402/buy?to=<block1…>&usdc=<amount> (USDC over x402 -> BLOCK). Funding only; payments settle in native BLOCK.",
      });
    }
    try {
      const q = await quoteConvert(getPools, {
        from,
        amount: req.query.amount,
        slippageBps: Number(req.query.slippageBps || 100),
      });
      if (q && (q.ok === false || q.supported === false)) {
        q.buyWithUsdc = "No native BLOCK pool for this asset — you can instead buy BLOCK over the sqrt curve: GET/POST /x402/buy?to=<block1…>&usdc=<amount> (USDC over x402 -> BLOCK), then pay at /block/pay.";
      }
      return res.json(q);
    } catch (e) {
      return res.status(400).json({ ok: false, error: String(e.message || e) });
    }
  });

  app.get("/", (_req, res) =>
    res.json({
      service: "blockle-x402-buy",
      resources: ["/x402/buy", "/x402/list", "/x402/pay", "/block/pay"],
      blockNative: { endpoint: "/block/pay", asset: "BLOCK", network: "blockle", payTo: blockPayTo() || null },
      discovery: ["/x402-resources.json", "/discovery/resources", "/discovery/listings"],
      blockle402: ["/stats", "/registry/stats", "/registry/listings", "/registry/register", "/badge.svg", "/block/pay", "/convert"],
    }),
  );

  return { app, cfg, buyCfg, treasury, ledger, registry };
}

module.exports = { createApp };
