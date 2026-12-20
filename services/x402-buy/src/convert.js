// /convert — the agent "I have no BLOCK" path. Quote (and route) a swap of a
// listed asset -> BLOCK over Blockle's OWN liquidity: the native in-consensus
// AMM (BLOCK<->BLOCK-20 token pools) for listed tokens, and the cross-chain
// swap infra for everything else. NON-CUSTODIAL: we quote + hand back a
// ready-to-sign swap spec; the agent signs+submits the swap itself (keys never
// come here), then pays via /block/pay. No USDC/Base — BLOCK is acquired from
// Blockle liquidity.
//
// Pool shape (from the node /api/dex/pools):
//   { poolId, symbol, token, decimals, blockReserve, tokenReserve, lpTotal, ... }
// Quote math is Uniswap-v2 constant-product with the protocol 0.30% swap fee.

"use strict";

const SWAP_FEE_BPS = 30n; // 0.30% — matches consensus SWAP_FEE_BPS
const BLOCK_DECIMALS = 100000000n; // 1 BLOCK = 1e8

// Parse a DECIMAL token amount (whole tokens the agent is converting, e.g.
// "1000" = 1000 tokens) into base units at the pool's decimals. Always decimal
// — an agent thinks in tokens, not base units.
function toBaseUnits(v, decimals) {
  const d = Number(decimals == null ? 8 : decimals);
  const s = String(v == null ? "" : v).trim();
  if (!/^\d+(\.\d+)?$/.test(s)) throw new Error("invalid amount");
  const [w, f = ""] = s.split(".");
  const fp = (f + "0".repeat(d)).slice(0, d);
  return BigInt(w) * 10n ** BigInt(d) + BigInt(fp || "0");
}

/** Constant-product output of BLOCK for selling `amountInBase` of the pool's
 *  token into it, net of the 0.30% fee. Pure; integer math (no rounding up). */
function quoteTokenToBlock(pool, amountInBase) {
  const br = BigInt(pool.blockReserve);
  const tr = BigInt(pool.tokenReserve);
  const amt = BigInt(amountInBase);
  if (amt <= 0n) throw new Error("amount must be positive");
  if (br <= 0n || tr <= 0n) throw new Error("pool has no liquidity");
  const amtWithFee = amt * (10000n - SWAP_FEE_BPS);
  const numerator = br * amtWithFee;
  const denominator = tr * 10000n + amtWithFee;
  return numerator / denominator; // BLOCK base units out
}

/** Find a pool by symbol (case-insensitive), token id, or poolId. */
function findPool(pools, from) {
  const q = String(from || "").trim();
  if (!q) return null;
  const lc = q.toLowerCase();
  return (
    pools.find((p) => String(p.symbol || "").toLowerCase() === lc) ||
    pools.find((p) => String(p.token || "").toLowerCase() === lc) ||
    pools.find((p) => String(p.poolId || "").toLowerCase() === lc) ||
    null
  );
}

/**
 * Build a conversion quote. `getPools()` returns the live pool list. Returns a
 * JSON-able quote with a non-custodial execute spec, or an honest cross-chain
 * route when there's no native BLOCK pool for the asset.
 */
async function quoteConvert(getPools, { from, amount, slippageBps = 100 }) {
  if (!from) throw new Error("from is required (asset symbol / token id / poolId)");
  if (String(from).toLowerCase() === "block") {
    return { ok: true, from: "BLOCK", note: "Already BLOCK — no conversion needed; pay directly at /block/pay." };
  }
  let pools = [];
  try {
    pools = (await getPools()) || [];
  } catch (e) {
    throw new Error("could not read liquidity pools: " + e.message);
  }
  const pool = findPool(pools, from);
  if (!pool) {
    return {
      ok: false,
      from,
      supported: false,
      route: "cross-chain-swap",
      swap: "https://the.blockle.org/escrow",
      note: "No native BLOCK liquidity pool for this asset. Convert into BLOCK via Blockle's cross-chain swap, then pay at /block/pay.",
    };
  }
  const amountIn = toBaseUnits(amount == null ? "1" : amount, pool.decimals);
  const blockOut = quoteTokenToBlock(pool, amountIn);
  const minOut = (blockOut * BigInt(10000 - Math.max(0, Math.min(5000, slippageBps)))) / 10000n;
  const dec = BigInt(pool.decimals == null ? 8 : pool.decimals);
  // spot price: BLOCK per 1 token (display), from reserves.
  const spot = Number(BigInt(pool.blockReserve)) / Number(BigInt(pool.tokenReserve)) * Number(10n ** dec) / Number(BLOCK_DECIMALS);
  return {
    ok: true,
    route: "native-amm",
    from: { symbol: pool.symbol, token: pool.token, poolId: pool.poolId, decimals: Number(dec) },
    amountInBase: amountIn.toString(),
    blockOutBase: blockOut.toString(),
    blockOut: Number(blockOut) / Number(BLOCK_DECIMALS),
    minBlockOutBase: minOut.toString(),
    spotBlockPerToken: isFinite(spot) ? spot : null,
    feeBps: Number(SWAP_FEE_BPS),
    execute: {
      method: "native AMM swap (sell token for BLOCK)",
      sdk: "build_pool_swap_sell",
      poolId: pool.poolId,
      tokenInBase: amountIn.toString(),
      minBlockOutBase: minOut.toString(),
      note: "Sign + submit this swap yourself (keys never leave the agent), e.g. via @blockle/agent-sdk build_pool_swap_sell; then pay /block/pay with the BLOCK you receive.",
    },
  };
}

module.exports = { quoteConvert, quoteTokenToBlock, findPool, toBaseUnits, SWAP_FEE_BPS };
