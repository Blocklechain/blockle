// DCA — buy a fixed QUOTE amount on a schedule, with an optional dip multiplier. Pure
// decider: decide(ctx) -> intents[]. The engine makes intents idempotent via a per-interval
// client-order-id key, so re-running the same interval never double-buys.
//
// config: { symbol, quoteAmount, intervalSec, dipPct?, dipMultiplier?, side? }
export function decide(ctx) {
  const { bot, price, now } = ctx;
  const c = bot.config;
  const intervalMs = Math.max(60, c.intervalSec || 3600) * 1000;
  const bucket = Math.floor(now / intervalMs); // one buy per interval bucket
  const lastBucket = bot.state?.lastDcaBucket ?? -1;
  if (bucket === lastBucket) return [];

  let amount = c.quoteAmount / price; // base units for a fixed quote spend
  // Dip multiplier: if price fell dipPct since the last recorded buy price, buy more.
  if (c.dipPct && c.dipMultiplier && bot.state?.lastBuyPrice) {
    const drop = (bot.state.lastBuyPrice - price) / bot.state.lastBuyPrice;
    if (drop >= c.dipPct / 100) amount *= c.dipMultiplier;
  }
  return [{
    kind: 'place', symbol: c.symbol, side: c.side || 'buy', type: 'market',
    amount, intentKey: `dca:${bucket}`,
    effects: { lastDcaBucket: bucket, lastBuyPrice: price },
  }];
}
