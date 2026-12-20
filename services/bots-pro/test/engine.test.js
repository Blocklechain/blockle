import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store } from '../src/store.js';
import { FixtureAdapter } from '../src/exchanges/base.js';
import binanceMeta from '../src/exchanges/binance.js';
import { stepBot, killBot, openOrdersFor } from '../src/engine/engine.js';

function freshStore() { return new Store(fs.mkdtempSync(path.join(os.tmpdir(), 'eng-'))); }
const adapter = () => new FixtureAdapter(binanceMeta, {});
const deps = (store, now = () => 1_700_000_000_000) => ({ store, adapter: adapter(), config: {}, notify: { send: async () => {} }, now });

test('DCA paper: market order fills immediately, position + fill recorded', async () => {
  const store = freshStore();
  const bot = { id: 'b1', uid: 'u1', type: 'dca', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', quoteAmount: 600, intervalSec: 3600, paperQuote: 10000 }, guards: {}, state: { running: true } };
  await store.put('bots', 'b1', bot);
  const r = await stepBot(store.get('bots', 'b1'), deps(store));
  assert.ok(r.ok);
  assert.equal(store.filter('fills', (f) => f.botId === 'b1').length, 1);
  assert.ok(store.get('bots', 'b1').state.positionBase > 0);
});

test('idempotent placement: re-running the same interval does not double-place', async () => {
  const store = freshStore();
  const bot = { id: 'b2', uid: 'u1', type: 'dca', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', quoteAmount: 600, intervalSec: 3600, paperQuote: 10000 }, guards: {}, state: { running: true } };
  await store.put('bots', 'b2', bot);
  await stepBot(store.get('bots', 'b2'), deps(store));
  await stepBot(store.get('bots', 'b2'), deps(store)); // same bucket -> strategy yields nothing
  assert.equal(store.filter('orders', (o) => o.botId === 'b2').length, 1);
});

test('grid paper: places one resting order per slot; re-step is idempotent', async () => {
  const store = freshStore();
  const bot = { id: 'b3', uid: 'u1', type: 'grid', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 5, quotePerGrid: 100, paperQuote: 100000 }, guards: { maxOpenOrders: 20 }, state: { running: true } };
  await store.put('bots', 'b3', bot);
  await stepBot(store.get('bots', 'b3'), deps(store));
  const n1 = store.filter('orders', (o) => o.botId === 'b3').length;
  assert.ok(n1 >= 2 && n1 <= 5);
  await stepBot(store.get('bots', 'b3'), deps(store));
  assert.equal(store.filter('orders', (o) => o.botId === 'b3').length, n1); // no duplicates
});

test('kill switch cancels all open orders and pauses', async () => {
  const store = freshStore();
  const bot = { id: 'b4', uid: 'u1', type: 'grid', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 5, quotePerGrid: 100, paperQuote: 100000 }, guards: { maxOpenOrders: 20 }, state: { running: true } };
  await store.put('bots', 'b4', bot);
  await stepBot(store.get('bots', 'b4'), deps(store));
  assert.ok(openOrdersFor(store, 'b4').length > 0);
  await killBot(store, adapter(), store.get('bots', 'b4'));
  assert.equal(openOrdersFor(store, 'b4').length, 0);
  assert.equal(store.get('bots', 'b4').state.killed, true);
});

test('daily loss limit trips -> pause + cancel all', async () => {
  const store = freshStore();
  const now = () => 1_700_000_000_000;
  const dayBucket = Math.floor(now() / (24 * 3600e3));
  const bot = { id: 'b5', uid: 'u1', type: 'grid', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 4, quotePerGrid: 100, paperQuote: 100000 }, guards: { dailyLossLimit: 500, maxOpenOrders: 20 }, state: { running: true, dayBucket, dayStartEquity: 10000, quoteBalance: 9000, positionBase: 0 } };
  await store.put('bots', 'b5', bot);
  // seed an open order to ensure it gets cancelled
  await store.put('orders', 'bp_seed', { id: 'bp_seed', botId: 'b5', uid: 'u1', status: 'open', symbol: 'BTC/USDT', mode: 'paper', type: 'limit', side: 'buy', price: 1, amount: 1 });
  const r = await stepBot(store.get('bots', 'b5'), deps(store, now));
  assert.equal(r.guardTripped, 'daily_loss_limit');
  assert.equal(store.get('bots', 'b5').state.paused, true);
  assert.equal(openOrdersFor(store, 'b5').length, 0);
});

test('live bot cannot OPEN new positions when entitlement is lapsed (grace, canOpenNew=false)', async () => {
  const store = freshStore();
  const now = () => 1_700_000_000_000;
  await store.put('entitlements', 'u1', { uid: 'u1', plan: 'starter', status: 'grace', graceUntil: now() + 3600e3 });
  const bot = { id: 'b6', uid: 'u1', type: 'dca', exchange: 'binance', mode: 'live', connectionId: null, config: { symbol: 'BTC/USDT', quoteAmount: 600, intervalSec: 3600 }, guards: {}, state: { running: true } };
  await store.put('bots', 'b6', bot);
  const r = await stepBot(store.get('bots', 'b6'), deps(store, now));
  assert.ok(r.ok);
  assert.equal(store.filter('orders', (o) => o.botId === 'b6').length, 0); // opening buy blocked
});
