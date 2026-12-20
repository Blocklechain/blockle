// Signal — execute authenticated TradingView webhooks (Pro). The webhook endpoint validates
// a per-bot secret and appends {action, amount, price?, at, id} to bot.state.pendingSignals.
// This pure decider drains the queue into order intents; the engine clears consumed signals
// via the returned effects. Idempotent on each signal's id.
//
// config: { symbol, defaultQuoteAmount? }  signal: { id, action:'buy'|'sell', amount?, type? }
export function decide(ctx) {
  const { bot, price } = ctx;
  const c = bot.config;
  const pending = (bot.state?.pendingSignals || []);
  if (!pending.length) return [];
  const consumedIds = new Set(bot.state?.consumedSignalIds || []);
  const intents = [];
  const newlyConsumed = [];
  for (const sig of pending) {
    if (!sig || !sig.id || consumedIds.has(sig.id)) continue;
    if (sig.action !== 'buy' && sig.action !== 'sell') continue;
    const quoteAmount = sig.amount || c.defaultQuoteAmount || 0;
    if (quoteAmount <= 0) { newlyConsumed.push(sig.id); continue; }
    const amount = quoteAmount / price;
    intents.push({ kind: 'place', symbol: c.symbol, side: sig.action, type: sig.type === 'limit' && sig.price ? 'limit' : 'market', price: sig.price, amount, intentKey: `sig:${sig.id}` });
    newlyConsumed.push(sig.id);
  }
  if (newlyConsumed.length) {
    intents.push({ kind: 'noop', effects: {
      consumedSignalIds: [...consumedIds, ...newlyConsumed].slice(-500),
      pendingSignals: pending.filter((s) => !newlyConsumed.includes(s.id)),
    } });
  }
  return intents;
}
