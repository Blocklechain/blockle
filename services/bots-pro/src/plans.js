// Plan definitions + limits. Config, NOT hardcoded at call sites — every limit is enforced
// server-side through planLimit()/assertWithinLimit(). Prices are display-only; the real
// amount lives in the PayPal plan. Bot types are the SHARED catalog reused from the DEX bots.
import { BOT_TYPES } from './botcore.js';

export const PLANS = {
  free: {
    id: 'free', name: 'Free', priceMonthly: 0, priceYearly: 0,
    maxBots: 1, maxLiveBots: 0, maxExchanges: 1,
    botTypes: ['dca', 'grid', 'rebalance'], paperOnly: true,
    backtesting: false, backtestMaxCandles: 0, webhooks: false, prioritySupport: false,
    alerts: false, alertChannels: false, csvExport: false, templates: false, clone: true,
    optimizer: false, autoDeploy: false, scheduled: false, apiAccess: false,
    trailingStop: false, circuitBreaker: false,
    blurb: 'CEX paper trading with 1 bot. (DEX bots stay free in the main Blockle app.)',
  },
  starter: {
    id: 'starter', name: 'Starter', priceMonthly: 19, priceYearly: 190,
    maxBots: 15, maxLiveBots: 5, maxExchanges: 3,
    botTypes: ['dca', 'grid', 'rebalance', 'signal'], paperOnly: false,
    backtesting: true, backtestMaxCandles: 200, webhooks: false, prioritySupport: false,
    alerts: true, alertChannels: false, csvExport: false, templates: true, clone: true,
    optimizer: false, autoDeploy: false, scheduled: false, apiAccess: false,
    trailingStop: false, circuitBreaker: false,
    blurb: '3 exchanges, 5 live bots, grid/DCA/rebalance/signal, take-profit & stop-loss, email + in-app alerts, limited backtesting, bot templates.',
  },
  pro: {
    id: 'pro', name: 'Pro', priceMonthly: 49, priceYearly: 490,
    maxBots: 100, maxLiveBots: 20, maxExchanges: Infinity,
    // The full DEX catalog (reused from services/bot-core) runs on CEX for Pro.
    botTypes: BOT_TYPES, paperOnly: false,
    backtesting: true, backtestMaxCandles: 1000, webhooks: true, prioritySupport: true,
    alerts: true, alertChannels: true, csvExport: true, templates: true, clone: true,
    optimizer: true, autoDeploy: true, scheduled: true, apiAccess: true,
    trailingStop: true, circuitBreaker: true,
    blurb: 'Unlimited exchanges, 20 live bots, every strategy, full backtesting + optimizer, the daily most-profitable finder with one-click deploy, TradingView signals, Telegram/Discord alerts, trailing stops, drawdown circuit breaker, scheduled bots, CSV/tax export, read-only API, priority support.',
  },
};

// Capability flags gate features server-side. planHas(planId, 'optimizer') etc.
export function planHas(planId, feature) { const p = PLANS[planId] || PLANS.free; return !!p[feature]; }

export const PAID_PLANS = ['starter', 'pro'];
export const CYCLES = ['monthly', 'yearly'];

export function planOf(user) { return PLANS[(user && user.plan) || 'free'] || PLANS.free; }

export function planLimit(planId, key) {
  const p = PLANS[planId] || PLANS.free;
  return p[key];
}

// Server-side gate. Returns {ok} or {ok:false, error}. `counts` = current usage.
export function assertWithinLimit(planId, action, ctx = {}) {
  const p = PLANS[planId] || PLANS.free;
  switch (action) {
    case 'createBot':
      if ((ctx.botCount ?? 0) >= p.maxBots) return { ok: false, error: `Bot limit reached for the ${p.name} plan (${p.maxBots}).` };
      return { ok: true };
    case 'useBotType':
      if (!p.botTypes.includes(ctx.type)) return { ok: false, error: `The ${p.name} plan doesn't include ${ctx.type} bots.` };
      return { ok: true };
    case 'goLive':
      if (p.paperOnly) return { ok: false, error: `The ${p.name} plan is paper-trading only. Upgrade to run live.` };
      if ((ctx.liveCount ?? 0) >= p.maxLiveBots) return { ok: false, error: `Live-bot limit reached for the ${p.name} plan (${p.maxLiveBots}).` };
      return { ok: true };
    case 'addExchange':
      if ((ctx.exchangeCount ?? 0) >= p.maxExchanges) return { ok: false, error: `Exchange limit reached for the ${p.name} plan.` };
      return { ok: true };
    case 'backtest':
      if (!p.backtesting) return { ok: false, error: `Backtesting is a Pro feature.` };
      return { ok: true };
    case 'webhook':
      if (!p.webhooks) return { ok: false, error: `TradingView webhooks are a Pro feature.` };
      return { ok: true };
    default:
      return { ok: true };
  }
}

// Map a PayPal plan id back to our (plan, cycle, aff?). offerable = config.offerablePlanIds().
// Recognizes both full-price and affiliate (25%-off) plan ids so webhooks resolve either.
export function resolvePaypalPlan(offerable, paypalPlanId) {
  for (const plan of PAID_PLANS) {
    const o = offerable[plan] || {};
    // The free-trial plan is a Pro monthly with a 7-day $0 lead-in cycle.
    if (o.trial && o.trial === paypalPlanId) {
      return { plan, cycle: 'monthly', aff: false, trial: true };
    }
    for (const cycle of CYCLES) {
      if (o[cycle] && o[cycle] === paypalPlanId) return { plan, cycle, aff: false };
      const affKey = cycle === 'yearly' ? 'affYearly' : 'affMonthly';
      if (o[affKey] && o[affKey] === paypalPlanId) return { plan, cycle, aff: true };
    }
  }
  return null;
}

// Pick the PayPal plan id for a (plan, cycle), using the affiliate-discounted variant when a
// valid coupon is applied and that variant is configured (else fall back to full price).
export function pickPaypalPlanId(offerable, plan, cycle, { aff = false, trial = false } = {}) {
  const o = offerable[plan] || {};
  // A free trial is a Pro-monthly lead-in; it takes precedence over the affiliate discount
  // (there is no discounted-trial variant — the post-trial price is full Pro monthly).
  if (trial && plan === 'pro' && o.trial) return { id: o.trial, aff: false, trial: true };
  if (aff) { const id = cycle === 'yearly' ? o.affYearly : o.affMonthly; if (id) return { id, aff: true }; }
  const id = cycle === 'yearly' ? o.yearly : o.monthly;
  return id ? { id, aff: false } : null;
}
