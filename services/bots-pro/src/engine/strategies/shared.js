// Shared-strategy adapter: runs the REUSED DEX engine (services/bot-core) as the decision
// source and translates its simulated trades into real, idempotent CEX order intents. This is
// how the full DEX strategy catalog (rsi, macd, bollinger, breakout, emacross, momentum,
// meanrev, scalp, hodl, martingale, smarttrade, …) runs on a centralized exchange unchanged.
//
// A shadow sim bot lives in bot.state.sim; each tick we step it on the live price and emit a
// market-order intent for every NEW trade the engine produced since last tick. intentKey is
// the trade index, so a replay/crash never double-places (engine idempotency).
import { newBot, step } from '../../botcore.js';

export function makeDecider(type) {
  return function decide(ctx) {
    const { bot, price, now } = ctx;
    if (price == null) return [];
    // Initialize / restore the shadow sim from persisted state.
    let sim = bot.state?.sim;
    if (!sim || sim.type !== type) {
      sim = newBot({
        id: `${bot.id}:sim`, uid: bot.uid, type,
        pair: bot.config.symbol || 'BTC/USDT',
        params: { ...bot.config, budget: bot.config.budget ?? bot.config.paperQuote ?? 1000 },
        now: now || Date.now(),
      });
    }
    const before = sim.state.trades.length;
    step(sim, price);                       // reuse the DEX decision logic verbatim
    const newTrades = sim.state.trades.slice(before);

    const base = bot.state?.simTradeBase || 0;
    const intents = [];
    newTrades.forEach((tr, i) => {
      intents.push({
        kind: 'place', symbol: bot.config.symbol, side: tr.side, type: 'market',
        amount: tr.qty, intentKey: `shared:${base + i}`,
      });
    });
    // Persist the sim + the running trade counter so the next tick resumes exactly.
    intents.push({ kind: 'noop', effects: { sim, simTradeBase: base + newTrades.length } });
    return intents;
  };
}
