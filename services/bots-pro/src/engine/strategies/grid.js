// Grid — place resting limit orders across a price range: buys below the current price,
// sells above. Arithmetic or geometric spacing. Pure decider. Each level+side has a stable
// intentKey, so the engine places exactly one order per slot and re-running is idempotent
// (it won't duplicate a slot that already has a live order).
//
// config: { symbol, lower, upper, gridCount, mode:'arithmetic'|'geometric', quotePerGrid }
export function gridLevels(c) {
  const n = Math.max(2, c.gridCount | 0);
  const levels = [];
  if (c.mode === 'geometric') {
    const ratio = Math.pow(c.upper / c.lower, 1 / (n - 1));
    for (let i = 0; i < n; i++) levels.push(+(c.lower * Math.pow(ratio, i)).toFixed(8));
  } else {
    const stepv = (c.upper - c.lower) / (n - 1);
    for (let i = 0; i < n; i++) levels.push(+(c.lower + stepv * i).toFixed(8));
  }
  return levels;
}

export function decide(ctx) {
  const { bot, price, openOrders = [] } = ctx;
  const c = bot.config;
  const levels = gridLevels(c);
  const liveKeys = new Set(openOrders.map((o) => o.intentKey));
  const intents = [];
  for (let i = 0; i < levels.length; i++) {
    const lvl = levels[i];
    const side = lvl < price ? 'buy' : (lvl > price ? 'sell' : null);
    if (!side) continue;
    const intentKey = `grid:${i}:${side}`;
    if (liveKeys.has(intentKey)) continue; // slot already has a resting order
    const amount = c.quotePerGrid / lvl;
    intents.push({ kind: 'place', symbol: c.symbol, side, type: 'limit', price: lvl, amount, intentKey });
  }
  return intents;
}
