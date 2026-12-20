// Backtesting (Pro). Replays a bot config against historical candles, modeling fees and
// slippage. Results are explicitly labeled HYPOTHETICAL and carry no earnings claim. Uses
// the same pure strategy deciders as live trading, over an in-memory simulated order book.
import { STRATEGIES } from './engine.js';

export async function runBacktest({ type, config, guards }, candles, { feeBps = 10, slippageBps = 5, startQuote = 10000 } = {}) {
  const decider = STRATEGIES[type];
  if (!decider) throw new Error('unknown strategy');
  const sym = config.symbol || 'BTC/USDT';
  let quote = startQuote, base = 0, avgEntry = 0;
  const orders = []; // simulated resting limit orders {price, side, amount, intentKey}
  const fills = [];
  const bot = { id: 'bt', uid: 'bt', type, config, guards: guards || {}, mode: 'paper', state: {} };

  const fee = (notional) => notional * (feeBps / 10000);
  const slip = (price, side) => price * (1 + (side === 'buy' ? 1 : -1) * slippageBps / 10000);

  let peakEq = startQuote, maxDD = 0;
  for (const [t, o, h, l, c] of candles) {
    const price = c;
    // fill resting limit orders the candle range crossed
    for (const ord of orders) {
      if (ord.filled) continue;
      const cross = (ord.side === 'buy' && l <= ord.price) || (ord.side === 'sell' && h >= ord.price);
      if (!cross) continue;
      const px = ord.price; const notional = px * ord.amount;
      if (ord.side === 'buy') { const f = fee(notional); if (quote >= notional + f) { const nb = base + ord.amount; avgEntry = nb > 0 ? (avgEntry * base + px * ord.amount) / nb : 0; base = nb; quote -= notional + f; ord.filled = true; fills.push({ t, side: 'buy', px, amount: ord.amount, fee: f }); } }
      else { const f = fee(notional); base = Math.max(0, base - ord.amount); quote += notional - f; if (base === 0) avgEntry = 0; ord.filled = true; fills.push({ t, side: 'sell', px, amount: ord.amount, fee: f }); }
    }
    const openOrders = orders.filter((x) => !x.filled).map((x) => ({ intentKey: x.intentKey }));
    bot.state.quoteBalance = quote; bot.state.positionBase = base; bot.state.avgEntry = avgEntry;
    const intents = decider.decide({ bot, price, ticker: { last: price }, openOrders, balances: {}, now: t });
    for (const it of intents) {
      if (it.kind !== 'place') { if (it.effects) Object.assign(bot.state, it.effects); continue; }
      if (it.type === 'limit') { if (!orders.find((x) => x.intentKey === it.intentKey && !x.filled)) orders.push({ price: it.price, side: it.side, amount: it.amount, intentKey: it.intentKey, filled: false }); }
      else { // market, immediate at slipped price
        const px = slip(price, it.side); const notional = px * it.amount; const f = fee(notional);
        if (it.side === 'buy' && quote >= notional + f) { const nb = base + it.amount; avgEntry = nb > 0 ? (avgEntry * base + px * it.amount) / nb : 0; base = nb; quote -= notional + f; fills.push({ t, side: 'buy', px, amount: it.amount, fee: f }); }
        else if (it.side === 'sell' && base >= it.amount) { base -= it.amount; quote += notional - f; if (base === 0) avgEntry = 0; fills.push({ t, side: 'sell', px, amount: it.amount, fee: f }); }
        if (it.effects) Object.assign(bot.state, it.effects);
      }
    }
    const eq = quote + base * price;
    if (eq > peakEq) peakEq = eq;
    const dd = peakEq > 0 ? (peakEq - eq) / peakEq : 0;
    if (dd > maxDD) maxDD = dd;
  }
  const lastPrice = candles.length ? candles[candles.length - 1][4] : 0;
  const endEquity = quote + base * lastPrice;
  const totalFees = fills.reduce((s, f) => s + f.fee, 0);
  return {
    hypothetical: true,
    disclaimer: 'Hypothetical backtest. Past/simulated performance is not indicative of future results. Not financial advice.',
    startQuote, endEquity: +endEquity.toFixed(2), pnl: +(endEquity - startQuote).toFixed(2),
    pnlPct: +(((endEquity - startQuote) / startQuote) * 100).toFixed(2),
    returnPct: +(((endEquity - startQuote) / startQuote) * 100).toFixed(2),
    maxDrawdownPct: +(maxDD * 100).toFixed(2),
    trades: fills.length, totalFees: +totalFees.toFixed(2), feeBps, slippageBps,
    endPosition: { base: +base.toFixed(8), quote: +quote.toFixed(2) }, fills: fills.slice(-200),
  };
}
