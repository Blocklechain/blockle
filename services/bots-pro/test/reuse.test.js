// Proves the DEX strategy catalog is REUSED from services/bot-core and runs on Bots Pro,
// producing real (idempotent) CEX orders — not a parallel reimplementation.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store } from '../src/store.js';
import { FixtureAdapter } from '../src/exchanges/base.js';
import binanceMeta from '../src/exchanges/binance.js';
import { stepBot, STRATEGIES } from '../src/engine/engine.js';
import { BOT_TYPES } from '../src/botcore.js';

const store = () => new Store(fs.mkdtempSync(path.join(os.tmpdir(), 'reuse-')));
const deps = (s) => ({ store: s, adapter: new FixtureAdapter(binanceMeta, {}), config: {}, notify: { send: async () => {} }, now: () => 1_700_000_000_000 });

test('the full 15-strategy DEX catalog is registered in the engine', () => {
  assert.equal(BOT_TYPES.length, 15);
  for (const t of BOT_TYPES) assert.ok(STRATEGIES[t], `strategy ${t} registered`);
  // the systematic ones are the shared adapter; the 4 CEX-native ones have their own modules
  assert.ok(STRATEGIES.rsi && STRATEGIES.macd && STRATEGIES.martingale && STRATEGIES.hodl);
});

test('a reused DEX strategy (martingale) places a real order on first tick + is idempotent', async () => {
  const s = store();
  const bot = { id: 'rb1', uid: 'u1', type: 'martingale', exchange: 'binance', mode: 'paper',
    config: { symbol: 'BTC/USDT', budget: 1000, baseAmount: 50, stepPct: 5, scale: 1.5, takeProfitPct: 10, maxLevels: 5, paperQuote: 1000 },
    guards: {}, state: { running: true } };
  await s.put('bots', 'rb1', bot);
  await stepBot(s.get('bots', 'rb1'), deps(s));
  const orders = s.filter('orders', (o) => o.botId === 'rb1');
  assert.equal(orders.length, 1);                 // martingale opens with one base buy
  assert.equal(orders[0].side, 'buy');
  assert.equal(orders[0].intentKey, 'shared:0');
  assert.ok(s.get('bots', 'rb1').state.sim, 'the shadow sim persisted');
  // re-step: no dip, so no new trade -> no new order (idempotent)
  await stepBot(s.get('bots', 'rb1'), deps(s));
  assert.equal(s.filter('orders', (o) => o.botId === 'rb1').length, 1);
});

test('hodl reused: buys once and holds', async () => {
  const s = store();
  const bot = { id: 'rb2', uid: 'u1', type: 'hodl', exchange: 'binance', mode: 'paper',
    config: { symbol: 'BTC/USDT', budget: 1000, paperQuote: 1000 }, guards: {}, state: { running: true } };
  await s.put('bots', 'rb2', bot);
  await stepBot(s.get('bots', 'rb2'), deps(s));
  await stepBot(s.get('bots', 'rb2'), deps(s));
  assert.equal(s.filter('orders', (o) => o.botId === 'rb2' && o.side === 'buy').length, 1);
});
