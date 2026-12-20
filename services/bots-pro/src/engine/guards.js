// Risk guards every bot carries. Pure checks over a bot's state + current price. The engine
// calls checkGuards BEFORE running the strategy; a tripped guard returns a protective action
// (pause + cancel-all) so a bot can't keep trading past its limits.
//
// guards: { maxAllocation, stopLossPct, takeProfitPct, trailingStopPct, maxDrawdownPct,
//           dailyLossLimit, maxOpenOrders }
export function checkGuards(ctx) {
  const { bot, price, now } = ctx;
  const g = bot.guards || {};
  const st = bot.state || {};

  const dayMs = 24 * 60 * 60 * 1000;
  const dayBucket = Math.floor(now / dayMs);
  const dayStartEquity = (st.dayBucket === dayBucket ? st.dayStartEquity : undefined);
  const equity = estimateEquity(bot, price);
  // Peaks we must persist so trailing-stop / circuit-breaker have a reference high.
  const peakEquity = Math.max(st.peakEquity || equity, equity);
  const peakPrice = st.positionBase > 0 ? Math.max(st.peakPrice || price || 0, price || 0) : (price || 0);
  const base = { dayBucket, dayStartEquity: dayStartEquity ?? equity, peakEquity, peakPrice };

  // daily loss limit (quote).
  if (g.dailyLossLimit && dayStartEquity != null) {
    if (dayStartEquity - equity >= g.dailyLossLimit) return { trip: true, reason: 'daily_loss_limit', action: 'pause_cancel', ...base };
  }
  // drawdown circuit breaker: overall equity drop from its peak.
  if (g.maxDrawdownPct && peakEquity > 0) {
    if ((peakEquity - equity) / peakEquity >= Math.abs(g.maxDrawdownPct) / 100) return { trip: true, reason: 'circuit_breaker', action: 'pause_cancel', ...base };
  }
  // position-level stop-loss / take-profit / trailing-stop vs entry & peak.
  if (st.avgEntry && st.positionBase > 0) {
    const change = (price - st.avgEntry) / st.avgEntry;
    if (g.stopLossPct && change <= -Math.abs(g.stopLossPct) / 100) return { trip: true, reason: 'stop_loss', action: 'pause_cancel_sell', ...base };
    if (g.takeProfitPct && change >= Math.abs(g.takeProfitPct) / 100) return { trip: true, reason: 'take_profit', action: 'pause_cancel_sell', ...base };
    if (g.trailingStopPct && peakPrice > 0 && (peakPrice - price) / peakPrice >= Math.abs(g.trailingStopPct) / 100) return { trip: true, reason: 'trailing_stop', action: 'pause_cancel_sell', ...base };
  }
  return { trip: false, ...base };
}

// Is this bot allowed to run right now, per an optional schedule (UTC)?
// schedule: { days:[0..6 (Sun..Sat)], startHour:0..23, endHour:0..24 }. Missing fields => any.
export function withinSchedule(schedule, t) {
  if (!schedule) return true;
  const d = new Date(t);
  const day = d.getUTCDay(); const hour = d.getUTCHours();
  if (Array.isArray(schedule.days) && schedule.days.length && !schedule.days.includes(day)) return false;
  const s = schedule.startHour, e = schedule.endHour;
  if (s != null && e != null) {
    if (s <= e) { if (hour < s || hour >= e) return false; } // same-day window
    else if (hour < s && hour >= e) return false;            // overnight window
  }
  return true;
}

// Cap concurrent open orders.
export function withinOpenOrderCap(bot, openOrders) {
  const cap = bot.guards?.maxOpenOrders;
  if (!cap) return true;
  return openOrders.length < cap;
}

// Cap total quote allocation deployed by this bot.
export function withinAllocation(bot, addQuote) {
  const cap = bot.guards?.maxAllocation;
  if (!cap) return true;
  const used = bot.state?.allocatedQuote || 0;
  return used + addQuote <= cap;
}

export function estimateEquity(bot, price) {
  const st = bot.state || {};
  const quote = st.quoteBalance || 0;
  const base = st.positionBase || 0;
  return quote + base * price;
}
