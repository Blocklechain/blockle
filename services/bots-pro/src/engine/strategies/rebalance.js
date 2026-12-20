// Rebalance — hold a target portfolio by weight, correcting when drift crosses a threshold
// or an interval elapses. Pure decider. Produces market orders (spot) to move each asset
// toward its target weight. Idempotent per trigger bucket.
//
// config: { quote, targets:{ASSET:weight,...}, thresholdPct?, intervalSec?, prices:{ASSET:px} }
// ctx provides `prices` (per-asset quote price) and `balances` (per-asset total).
export function decide(ctx) {
  const { bot, now, balances = {}, prices = {} } = ctx;
  const c = bot.config;
  const quote = c.quote || 'USDT';

  // trigger?
  const intervalMs = (c.intervalSec || 86400) * 1000;
  const bucket = Math.floor(now / intervalMs);
  const lastBucket = bot.state?.lastRebalanceBucket ?? -1;

  // compute current values + total
  const assets = Object.keys(c.targets);
  const val = {}; let total = 0;
  for (const a of assets) {
    const px = a === quote ? 1 : (prices[a] || 0);
    const amt = (balances[a] && balances[a].total) || 0;
    val[a] = amt * px; total += val[a];
  }
  if (total <= 0) return [];

  // max drift
  let maxDrift = 0;
  for (const a of assets) { const cur = val[a] / total; maxDrift = Math.max(maxDrift, Math.abs(cur - c.targets[a])); }
  const thresholdHit = c.thresholdPct != null && maxDrift * 100 >= c.thresholdPct;
  const intervalHit = bucket !== lastBucket;
  if (!thresholdHit && !intervalHit) return [];

  const intents = [];
  for (const a of assets) {
    if (a === quote) continue;
    const px = prices[a] || 0; if (px <= 0) continue;
    const targetVal = c.targets[a] * total;
    const deltaVal = targetVal - val[a];
    if (Math.abs(deltaVal) / total < 0.005) continue; // ignore <0.5% noise
    const side = deltaVal > 0 ? 'buy' : 'sell';
    const amount = Math.abs(deltaVal) / px;
    intents.push({ kind: 'place', symbol: `${a}/${quote}`, side, type: 'market', amount, intentKey: `rebal:${bucket}:${a}` });
  }
  if (intents.length) intents[intents.length - 1].effects = { lastRebalanceBucket: bucket };
  return intents;
}
