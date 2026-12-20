// Portfolio analytics, derived purely from the store (fills/orders/bots). Pure + testable:
// computeStats(store, uid, now) returns everything the dashboard's stat tiles, tabs and
// progress graphs render. Realized P&L uses a FIFO lot walk per bot; unrealized marks the
// open position at the last fill price. Paper and live are reported the same way (paper fills
// model a 0.1% taker fee in the engine). No earnings language — these are the user's own
// bot results, hypothetical for paper bots.
import { effectiveEntitlement } from './entitlement.js';

const DAY = 86400000;

// FIFO realized P&L + win/loss trade counts for a single bot's fills (sorted asc by time).
function fifo(fills) {
  const lots = []; // {price, qty}
  let realized = 0, fees = 0, wins = 0, losses = 0, trades = 0, volume = 0;
  const curve = []; // {t, realized} after each closing (sell) fill
  for (const f of fills) {
    fees += f.fee || 0;
    volume += (f.price || 0) * (f.amount || 0);
    if (f.side === 'buy') {
      lots.push({ price: f.price, qty: f.amount });
    } else {
      let qty = f.amount, pnl = 0;
      while (qty > 1e-12 && lots.length) {
        const lot = lots[0];
        const take = Math.min(qty, lot.qty);
        pnl += (f.price - lot.price) * take;
        lot.qty -= take; qty -= take;
        if (lot.qty <= 1e-12) lots.shift();
      }
      pnl -= (f.fee || 0);
      realized += pnl; trades++;
      if (pnl >= 0) wins++; else losses++;
      curve.push({ t: f.at, realized });
    }
  }
  const openQty = lots.reduce((s, l) => s + l.qty, 0);
  const openCost = lots.reduce((s, l) => s + l.qty * l.price, 0);
  return { realized, fees, wins, losses, trades, volume, openQty, openCost, curve };
}

export function computeStats(store, uid, now = Date.now()) {
  const bots = store.filter('bots', (b) => b.uid === uid && !b.state?.deleted);
  const botById = new Map(bots.map((b) => [b.id, b]));
  const allFills = store.filter('fills', (f) => f.uid === uid).sort((a, b) => a.at - b.at);
  const ent = effectiveEntitlement(store.get('entitlements', uid), now);

  // last fill price per symbol (a simple mark)
  const markBySym = new Map();
  for (const f of allFills) {
    const b = botById.get(f.botId); const sym = b?.config?.symbol || f.symbol || '?';
    markBySym.set(sym, f.price);
  }

  let realized = 0, unrealized = 0, fees = 0, volume = 0, wins = 0, losses = 0, trades = 0;
  let startEquity = 0, equity = 0;
  const perBot = [];
  const byExchange = new Map();
  const byStrategy = new Map();
  // Paper and live are accounted SEPARATELY — paper has a simulated equity baseline; live P&L
  // is realized+unrealized only (we don't hold the real account's full equity).
  const blank = () => ({ realized: 0, unrealized: 0, fees: 0, volume: 0, wins: 0, losses: 0, trades: 0, fills: 0, startEquity: 0, equity: 0, bots: 0, running: 0 });
  const bk = { paper: blank(), live: blank() };

  for (const b of bots) {
    const fills = allFills.filter((f) => f.botId === b.id);
    const r = fifo(fills);
    const sym = b.config?.symbol || '?';
    const mark = markBySym.get(sym) || b.state?.avgEntry || 0;
    const posBase = b.state?.positionBase || 0;
    const avg = b.state?.avgEntry || 0;
    const unreal = posBase > 0 && mark ? (mark - avg) * posBase : 0;
    const start = b.config?.paperQuote ?? 10000;
    const quoteBal = b.state?.quoteBalance ?? start;
    const botEquity = quoteBal + posBase * mark;

    realized += r.realized; unrealized += unreal; fees += r.fees; volume += r.volume;
    wins += r.wins; losses += r.losses; trades += r.trades;
    if (b.mode === 'paper') { startEquity += start; equity += botEquity; }

    const k = b.mode === 'live' ? 'live' : 'paper';
    const g = bk[k];
    g.realized += r.realized; g.unrealized += unreal; g.fees += r.fees; g.volume += r.volume;
    g.wins += r.wins; g.losses += r.losses; g.trades += r.trades; g.fills += fills.length; g.bots += 1;
    if (b.state?.running && !b.state?.paused && !b.state?.killed) g.running += 1;
    if (k === 'paper') { g.startEquity += start; g.equity += botEquity; }

    const status = b.state?.killed ? 'killed' : b.state?.paused ? 'paused' : b.state?.running ? 'running' : 'stopped';
    perBot.push({
      id: b.id, type: b.type, symbol: sym, exchange: b.exchange || '—', mode: b.mode, status,
      fills: fills.length, trades: r.trades, wins: r.wins, winRate: r.trades ? r.wins / r.trades : null,
      positionBase: posBase, avgEntry: avg, mark, quoteBalance: quoteBal,
      realizedPnl: r.realized, unrealizedPnl: unreal, pnl: r.realized + unreal, volume: r.volume,
      createdAt: b.createdAt,
    });

    const exk = b.exchange || '—';
    const ex = byExchange.get(exk) || { key: exk, fills: 0, volume: 0, pnl: 0, bots: 0 };
    ex.fills += fills.length; ex.volume += r.volume; ex.pnl += r.realized + unreal; ex.bots += 1; byExchange.set(exk, ex);

    const st = byStrategy.get(b.type) || { key: b.type, fills: 0, volume: 0, pnl: 0, bots: 0 };
    st.fills += fills.length; st.volume += r.volume; st.pnl += r.realized + unreal; st.bots += 1; byStrategy.set(b.type, st);
  }

  // global realized equity curve (cumulative over every sell across bots)
  const closing = allFills.filter((f) => f.side === 'sell').sort((a, b) => a.at - b.at);
  let cum = 0; const equityCurve = [];
  // recompute realized per close using a combined FIFO per symbol so the curve is coherent
  {
    const lotsBy = new Map();
    for (const f of allFills) {
      const b = botById.get(f.botId); const key = b?.id + '|' + (b?.config?.symbol || '?');
      const lots = lotsBy.get(key) || []; lotsBy.set(key, lots);
      if (f.side === 'buy') lots.push({ price: f.price, qty: f.amount });
      else {
        let qty = f.amount, pnl = 0;
        while (qty > 1e-12 && lots.length) { const lot = lots[0]; const take = Math.min(qty, lot.qty); pnl += (f.price - lot.price) * take; lot.qty -= take; qty -= take; if (lot.qty <= 1e-12) lots.shift(); }
        pnl -= f.fee || 0; cum += pnl;
        equityCurve.push({ t: f.at, cum });
      }
    }
  }

  // fills per day for the last 30 days (dense: one bucket per day)
  const days = 30;
  const todayStart = Math.floor(now / DAY) * DAY;
  const buckets = [];
  for (let i = days - 1; i >= 0; i--) {
    const start = todayStart - i * DAY;
    buckets.push({ day: start, count: 0, volume: 0, pnl: 0 });
  }
  const idxOf = (t) => Math.round((Math.floor(t / DAY) * DAY - (todayStart - (days - 1) * DAY)) / DAY);
  for (const f of allFills) {
    const i = idxOf(f.at);
    if (i >= 0 && i < buckets.length) { buckets[i].count++; buckets[i].volume += (f.price || 0) * (f.amount || 0); }
  }

  const running = bots.filter((b) => b.state?.running && !b.state?.paused && !b.state?.killed).length;
  const liveBots = bots.filter((b) => b.mode === 'live' && b.state?.running && !b.state?.killed).length;
  const pnl = realized + unrealized;

  // Finalize the paper/live buckets with derived fields.
  const finalize = (g, isPaper) => ({
    bots: g.bots, running: g.running, fills: g.fills, trades: g.trades, wins: g.wins, losses: g.losses,
    winRate: g.trades ? g.wins / g.trades : null, volume: g.volume, fees: g.fees,
    realizedPnl: g.realized, unrealizedPnl: g.unrealized, pnl: g.realized + g.unrealized,
    // Equity only means something for paper (simulated balance). Live shows P&L, not equity.
    equity: isPaper ? g.equity : null, startEquity: isPaper ? g.startEquity : null,
    pnlPct: isPaper && g.startEquity > 0 ? (g.equity - g.startEquity) / g.startEquity : null,
  });

  return {
    asOf: now,
    plan: ent.plan, planStatus: ent.status, inGrace: ent.inGrace, canOpenNew: ent.canOpenNew,
    paper: finalize(bk.paper, true),
    live: finalize(bk.live, false),
    totals: {
      bots: bots.length, running, liveBots, paperBots: bots.length - liveBots,
      fills: allFills.length, trades, wins, losses, winRate: trades ? wins / trades : null,
      volume, fees, realizedPnl: realized, unrealizedPnl: unrealized, pnl,
      startEquity, equity, pnlPct: startEquity > 0 ? (equity - startEquity) / startEquity : null,
      openOrders: store.filter('orders', (o) => o.uid === uid && (o.status === 'open' || o.status === 'pending')).length,
    },
    equityCurve: equityCurve.slice(-200),
    fillsByDay: buckets,
    byExchange: [...byExchange.values()].sort((a, b) => b.fills - a.fills),
    byStrategy: [...byStrategy.values()].sort((a, b) => b.fills - a.fills),
    perBot: perBot.sort((a, b) => b.pnl - a.pnl),
    recentFills: allFills.slice(-24).reverse().map((f) => {
      const b = botById.get(f.botId);
      return { at: f.at, side: f.side, price: f.price, amount: f.amount, symbol: b?.config?.symbol || '?', botType: b?.type || '?', mode: b?.mode || 'paper', value: (f.price || 0) * (f.amount || 0) };
    }),
  };
}
