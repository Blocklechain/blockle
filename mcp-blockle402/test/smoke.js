// Read-only smoke test of the MCP tool logic against LIVE Blockle402.
// Exercises discover/convert/stats/pay-challenge (no writes: skips list_service
// and submit_block_payment so it never mutates the production registry/ledger).
"use strict";
const t = require("../src/tools");

(async () => {
  console.log("base:", t.BASE);
  const stats = await t.getStats();
  console.log("get_stats:", JSON.stringify(stats).slice(0, 160));
  const disc = await t.discoverServices({});
  console.log("discover_services count:", (disc && disc.listings ? disc.listings.length : "?"));
  const q = await t.convertQuote({ from: "WORLD", amount: "1000" });
  console.log("convert_quote WORLD:", q.route, "blockOut", q.blockOut, "fee", q.feeBps);
  const ch = await t.getPayChallenge({ block: "0.01" });
  console.log("get_pay_challenge:", ch.httpStatus, "payTo", ch.challenge && ch.challenge.accepts && ch.challenge.accepts[0] && ch.challenge.accepts[0].payTo);
  console.log("OK (read-only; list/submit skipped)");
})().catch((e) => { console.error("FAIL:", e); process.exit(1); });
