import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as dca from '../src/engine/strategies/dca.js';
import * as grid from '../src/engine/strategies/grid.js';
import * as rebalance from '../src/engine/strategies/rebalance.js';
import * as signal from '../src/engine/strategies/signal.js';

test('DCA: one buy per interval bucket; skips the same bucket', () => {
  const bot = { config: { symbol: 'BTC/USDT', quoteAmount: 100, intervalSec: 3600 }, state: {} };
  const t = 3600_000 * 5 + 10;
  const i1 = dca.decide({ bot, price: 50000, now: t });
  assert.equal(i1.length, 1);
  assert.equal(i1[0].side, 'buy');
  assert.ok(Math.abs(i1[0].amount - 100 / 50000) < 1e-9);
  const bot2 = { ...bot, state: { lastDcaBucket: i1[0].effects.lastDcaBucket } };
  assert.equal(dca.decide({ bot: bot2, price: 50000, now: t + 5 }).length, 0);
});

test('DCA: dip multiplier increases size after a drop', () => {
  const bot = { config: { symbol: 'BTC/USDT', quoteAmount: 100, intervalSec: 3600, dipPct: 5, dipMultiplier: 2 }, state: { lastBuyPrice: 100 } };
  const i = dca.decide({ bot, price: 90, now: 3600_000 * 9 });
  assert.ok(Math.abs(i[0].amount - (100 * 2) / 90) < 1e-9);
});

test('grid: levels, buys below / sells above, idempotent on live slots', () => {
  const c = { symbol: 'BTC/USDT', lower: 100, upper: 200, gridCount: 6, quotePerGrid: 50, mode: 'arithmetic' };
  const levels = grid.gridLevels(c);
  assert.equal(levels.length, 6);
  assert.equal(levels[0], 100); assert.equal(levels[5], 200);
  const intents = grid.decide({ bot: { config: c }, price: 150, openOrders: [] });
  assert.ok(intents.every((i) => (i.price < 150 ? i.side === 'buy' : i.side === 'sell')));
  // a slot already resting is not re-placed
  const live = [{ intentKey: intents[0].intentKey }];
  const again = grid.decide({ bot: { config: c }, price: 150, openOrders: live });
  assert.ok(!again.find((i) => i.intentKey === intents[0].intentKey));
});

test('grid geometric spacing', () => {
  const levels = grid.gridLevels({ lower: 100, upper: 400, gridCount: 3, mode: 'geometric' });
  assert.equal(levels[0], 100); assert.equal(levels[2], 400);
  assert.ok(Math.abs(levels[1] - 200) < 1); // geometric midpoint
});

test('rebalance: triggers on drift past threshold, moves toward target', () => {
  const bot = { config: { quote: 'USDT', targets: { BTC: 0.5, USDT: 0.5 }, thresholdPct: 5 }, state: {} };
  // 80% BTC / 20% USDT -> 30% drift -> should sell BTC
  const balances = { BTC: { total: 0.8 }, USDT: { total: 2000 } };
  const prices = { BTC: 10000 };
  const intents = rebalance.decide({ bot, now: 0, balances, prices });
  assert.ok(intents.length >= 1);
  assert.equal(intents[0].side, 'sell');
  assert.equal(intents[0].symbol, 'BTC/USDT');
});

test('rebalance: no action when within threshold and interval not elapsed', () => {
  const bot = { config: { quote: 'USDT', targets: { BTC: 0.5, USDT: 0.5 }, thresholdPct: 5, intervalSec: 86400 }, state: { lastRebalanceBucket: 0 } };
  const balances = { BTC: { total: 0.5 }, USDT: { total: 5000 } };
  const prices = { BTC: 10000 }; // 50/50 exactly
  assert.equal(rebalance.decide({ bot, now: 10, balances, prices }).length, 0);
});

test('signal: consumes each signal once (idempotent on id)', () => {
  const bot = { config: { symbol: 'BTC/USDT', defaultQuoteAmount: 100 }, state: { pendingSignals: [{ id: 's1', action: 'buy' }] } };
  const intents = signal.decide({ bot, price: 100 });
  assert.ok(intents.find((i) => i.kind === 'place' && i.side === 'buy'));
  const noop = intents.find((i) => i.kind === 'noop');
  assert.ok(noop.effects.consumedSignalIds.includes('s1'));
  // re-running with it already consumed yields nothing
  const bot2 = { ...bot, state: { pendingSignals: [{ id: 's1', action: 'buy' }], consumedSignalIds: ['s1'] } };
  assert.equal(signal.decide({ bot: bot2, price: 100 }).filter((i) => i.kind === 'place').length, 0);
});
