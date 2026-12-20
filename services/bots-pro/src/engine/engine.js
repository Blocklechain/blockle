// The trading engine core. Turns a bot + an exchange adapter into idempotent orders, fills,
// and state. Used by the worker (live) AND directly by tests. Pure of process concerns: it
// takes injected { store, adapter, config, notify, now } and operates on one bot per step.
//
// Idempotency: every place-intent maps to a deterministic clientOrderId (clientOrderId(botId,
// intentKey)); before placing we check the orders collection, so a retry/crash-replay never
// double-places. Live opening orders are blocked when entitlement.canOpenNew is false (grace
// or lapsed) — but cancels and protective sells still run. Holdings are never auto-sold except
// by an explicit stop-loss/take-profit guard the user configured.
import * as dca from './strategies/dca.js';
import * as grid from './strategies/grid.js';
import * as rebalance from './strategies/rebalance.js';
import * as signal from './strategies/signal.js';
import { makeDecider } from './strategies/shared.js';
import { BOT_TYPES } from '../botcore.js';
import { checkGuards, withinOpenOrderCap, withinAllocation, estimateEquity, withinSchedule } from './guards.js';
import { clientOrderId, randomToken, safeNow } from '../crypto.js';
import { effectiveEntitlement } from '../entitlement.js';

// dca/grid/rebalance/signal keep CEX-native implementations (resting limit grids, idempotent
// client-order-ids). Every OTHER DEX strategy is reused directly from the shared engine via
// the shared adapter — so the full DEX bot catalog is available on centralized exchanges.
const NATIVE = { dca, grid, rebalance, signal };
// Map a tripped guard to its notification template.
const GUARD_NOTIFY = { daily_loss_limit: 'daily_loss_hit', stop_loss: 'stop_loss_hit', take_profit: 'take_profit_hit', trailing_stop: 'trailing_stop_hit', circuit_breaker: 'circuit_breaker_hit' };
export const STRATEGIES = { ...NATIVE };
for (const t of BOT_TYPES) if (!STRATEGIES[t]) STRATEGIES[t] = { decide: makeDecider(t) };

export function openOrdersFor(store, botId) {
  return store.filter('orders', (o) => o.botId === botId && (o.status === 'open' || o.status === 'pending'));
}

// One scheduling tick for a single bot.
export async function stepBot(bot, { store, adapter, config, notify, now = safeNow } = {}) {
  if (!bot || bot.state?.paused || bot.state?.killed) return { skipped: true, reason: bot?.state?.killed ? 'killed' : 'paused' };
  const t = now();
  // Scheduled bots: skip ticks outside the configured window (no trading, no error).
  if (bot.config?.schedule && !withinSchedule(bot.config.schedule, t)) return { skipped: true, reason: 'off_schedule' };
  const sym = bot.config.symbol || (bot.config.targets ? null : 'BTC/USDT');

  // Price context.
  let ticker = null, price = null, prices = {};
  try {
    if (sym) { ticker = await adapter.ticker(sym); price = ticker.last; }
    if (bot.type === 'rebalance') {
      const quote = bot.config.quote || 'USDT';
      for (const a of Object.keys(bot.config.targets || {})) if (a !== quote) { try { prices[a] = (await adapter.ticker(`${a}/${quote}`)).last; } catch { prices[a] = 0; } }
    }
  } catch (e) {
    return { ok: false, error: 'price_fetch', detail: String(e && e.message || e) };
  }

  // Entitlement gate for LIVE bots.
  let canOpenNew = true;
  if (bot.mode === 'live') {
    const ent = effectiveEntitlement(store.get('entitlements', bot.uid), t);
    canOpenNew = ent.canOpenNew;
  }

  // Paper fills first: fill any resting paper limit order the price has crossed.
  if (bot.mode === 'paper' && price != null) await paperFillPass(store, bot, price, t);

  const openOrders = openOrdersFor(store, bot.id);
  const balances = bot.mode === 'paper' ? paperBalances(bot) : await adapter.balance().catch(() => ({}));

  // Guards (may force a protective action).
  const guard = checkGuards({ bot, price, openOrders, now: t });
  if (guard.trip) {
    await cancelAll(store, adapter, bot);
    await applyState(store, bot, { paused: true, lastGuardTrip: { reason: guard.reason, at: t } });
    if (notify) await notify.send(bot.uid, GUARD_NOTIFY[guard.reason] || 'bot_paused', { botId: bot.id, reason: guard.reason });
    return { ok: true, guardTripped: guard.reason };
  }
  // keep the day-equity baseline + peaks fresh (trailing-stop / circuit-breaker references)
  await applyState(store, bot, { dayBucket: guard.dayBucket, dayStartEquity: guard.dayStartEquity, peakEquity: guard.peakEquity, peakPrice: guard.peakPrice });

  // Decide.
  const decider = STRATEGIES[bot.type];
  if (!decider) return { ok: false, error: 'unknown_strategy' };
  const freshBot = store.get('bots', bot.id);
  const intents = decider.decide({ bot: freshBot, price, ticker, openOrders, balances, prices, now: t });

  const placed = [];
  for (const intent of intents) {
    if (intent.kind === 'noop') { if (intent.effects) await applyState(store, bot, intent.effects); continue; }
    if (intent.kind === 'cancel') { await cancelAll(store, adapter, bot); continue; }
    if (intent.kind !== 'place') continue;

    // Opening orders blocked outside entitlement (grace/lapsed). A protective sell is allowed.
    const isOpening = intent.side === 'buy';
    if (bot.mode === 'live' && isOpening && !canOpenNew) continue;

    if (!withinOpenOrderCap(freshBot, openOrders)) break;
    const quoteCost = (intent.price || price) * intent.amount;
    if (!withinAllocation(freshBot, quoteCost)) continue;

    const coid = clientOrderId(bot.id, intent.intentKey);
    // Idempotency: already have a non-dead order for this clientOrderId?
    const existing = store.get('orders', coid);
    if (existing && existing.status !== 'canceled' && existing.status !== 'rejected') continue;

    const orderRec = {
      id: coid, clientOrderId: coid, botId: bot.id, uid: bot.uid, exchange: bot.exchange,
      symbol: intent.symbol, side: intent.side, type: intent.type, price: intent.price || null,
      amount: intent.amount, status: 'pending', mode: bot.mode, at: t, intentKey: intent.intentKey,
    };
    await store.put('orders', coid, orderRec);
    try {
      let res;
      if (bot.mode === 'paper') res = paperPlace(intent, price);
      else res = await adapter.placeOrder({ clientOrderId: coid, symbol: intent.symbol, side: intent.side, type: intent.type, price: intent.price, amount: intent.amount });
      await store.update('orders', coid, (o) => ({ ...o, status: res.status, exchOrderId: res.exchOrderId, filled: res.filled || 0, price: res.price ?? o.price }));
      if ((res.status === 'closed' || res.filled > 0)) await recordFill(store, bot, coid, res.price ?? intent.price ?? price, res.filled || intent.amount, intent.side, t, config);
      if (intent.effects) await applyState(store, bot, intent.effects);
      // track allocation
      await applyState(store, bot, { allocatedQuote: (store.get('bots', bot.id).state?.allocatedQuote || 0) + quoteCost });
      placed.push(coid);
    } catch (e) {
      await store.update('orders', coid, (o) => ({ ...o, status: 'rejected', error: String(e && e.message || e) }));
      // Repeated auth failures -> pause + notify (handled by worker's failure counter).
      if (/auth|permission|invalid key|signature/i.test(String(e && e.message))) {
        return { ok: false, error: 'auth_failure', detail: String(e.message), placed };
      }
    }
  }
  await applyState(store, bot, { lastRunAt: t });
  return { ok: true, placed };
}

// --- paper trading helpers -----------------------------------------------------------------
function paperBalances(bot) {
  const st = bot.state || {};
  const quote = bot.config.quote || 'USDT';
  const base = (bot.config.symbol || 'BTC/USDT').split('/')[0];
  return { [quote]: { free: st.quoteBalance ?? bot.config.paperQuote ?? 10000, used: 0, total: st.quoteBalance ?? bot.config.paperQuote ?? 10000 },
           [base]: { free: st.positionBase ?? 0, used: 0, total: st.positionBase ?? 0 } };
}
function paperPlace(intent, price) {
  if (intent.type === 'market') return { exchOrderId: `pp_${randomToken(4)}`, status: 'closed', filled: intent.amount, price: intent.type === 'market' ? price : intent.price };
  return { exchOrderId: `pp_${randomToken(4)}`, status: 'open', filled: 0, price: intent.price };
}
async function paperFillPass(store, bot, price, t) {
  const open = store.filter('orders', (o) => o.botId === bot.id && o.status === 'open' && o.mode === 'paper' && o.type === 'limit');
  for (const o of open) {
    const cross = (o.side === 'buy' && price <= o.price) || (o.side === 'sell' && price >= o.price);
    if (!cross) continue;
    await store.update('orders', o.id, (x) => ({ ...x, status: 'closed', filled: x.amount }));
    await recordFill(store, bot, o.id, o.price, o.amount, o.side, t);
  }
}
async function recordFill(store, bot, orderId, price, amount, side, t, config) {
  const fee = amount * price * 0.001; // model 0.1% taker for paper P&L
  const id = `${orderId}:${t}`;
  await store.put('fills', id, { id, orderId, botId: bot.id, uid: bot.uid, price, amount, fee, side, at: t });
  // update paper position + avg entry
  await store.update('bots', bot.id, (b) => {
    const st = b.state || {};
    let positionBase = st.positionBase || 0;
    let quoteBalance = st.quoteBalance ?? (b.config.paperQuote ?? 10000);
    let avgEntry = st.avgEntry || 0;
    if (side === 'buy') {
      const newBase = positionBase + amount;
      avgEntry = newBase > 0 ? ((avgEntry * positionBase) + price * amount) / newBase : 0;
      positionBase = newBase; quoteBalance -= price * amount + fee;
    } else {
      positionBase = Math.max(0, positionBase - amount); quoteBalance += price * amount - fee;
      if (positionBase === 0) avgEntry = 0;
    }
    return { ...b, state: { ...st, positionBase, quoteBalance, avgEntry } };
  });
}

// --- shared ops ----------------------------------------------------------------------------
export async function cancelAll(store, adapter, bot) {
  const open = openOrdersFor(store, bot.id);
  for (const o of open) {
    try { if (bot.mode === 'live' && o.exchOrderId) await adapter.cancelOrder(o.exchOrderId, o.symbol); } catch { /* best effort */ }
    await store.update('orders', o.id, (x) => ({ ...x, status: 'canceled' }));
  }
  return open.length;
}

export async function applyState(store, bot, patch) {
  await store.update('bots', bot.id, (b) => (b ? { ...b, state: { ...(b.state || {}), ...patch } } : b));
}

// Kill switch (one-tap): cancel all open orders + pause. Works at bot, user, or exchange scope.
export async function killBot(store, adapter, bot) {
  await cancelAll(store, adapter, bot);
  await applyState(store, bot, { paused: true, killed: true, killedAt: safeNow() });
}
