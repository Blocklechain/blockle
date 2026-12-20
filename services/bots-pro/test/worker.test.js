// Worker: after the grace window expires, a live bot's open orders are cancelled and it is
// paused — and holdings are never sold automatically. Also the durable kill queue drains.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store } from '../src/store.js';
import { Worker } from '../src/engine/worker.js';
import { Queue } from '../src/engine/queue.js';
import { Connections } from '../src/connections.js';
import { openOrdersFor } from '../src/engine/engine.js';

function freshStore() { return new Store(fs.mkdtempSync(path.join(os.tmpdir(), 'wk-'))); }
const cfg = { paperOnly: true, botStepMs: 9e9, reconcileMs: 9e9, kmsMasterKey: Buffer.alloc(32, 7).toString('base64'), kmsMasterKeyPrev: '', kmsKeyId: 'k1' };
const notify = () => ({ sent: [], send: async function (uid, type) { this.sent.push({ uid, type }); } });

test('grace expiry: live bot is paused and its open orders cancelled (no auto-sell)', async () => {
  const store = freshStore();
  const now = () => 2_000_000_000_000;
  // entitlement lapsed, grace already expired
  await store.put('entitlements', 'u1', { uid: 'u1', plan: 'starter', status: 'lapsed', graceUntil: now() - 1000 });
  const bot = { id: 'b1', uid: 'u1', type: 'grid', exchange: 'binance', mode: 'live', connectionId: null, config: { symbol: 'BTC/USDT', lower: 1, upper: 2, gridCount: 3, quotePerGrid: 10 }, guards: {}, state: { running: true } };
  await store.put('bots', 'b1', bot);
  await store.put('orders', 'o1', { id: 'o1', botId: 'b1', uid: 'u1', status: 'open', symbol: 'BTC/USDT', mode: 'live', side: 'buy', type: 'limit', price: 1, amount: 1 });
  const n = notify();
  const w = new Worker({ store, config: cfg, notify: n, connections: new Connections({ store, config: cfg, now }), queue: new Queue(store, now), now });
  await w.stepAll();
  assert.equal(store.get('bots', 'b1').state.paused, true);
  assert.equal(store.get('bots', 'b1').state.pausedReason, 'subscription_lapsed');
  assert.equal(openOrdersFor(store, 'b1').length, 0);
  // never a sell injected by the system
  assert.ok(!store.all('orders').some((o) => o.side === 'sell' && o.botId === 'b1' && o.status !== 'canceled'));
});

test('durable kill queue drains: kill_bot cancels + kills', async () => {
  const store = freshStore();
  const now = () => 2_000_000_000_000;
  const bot = { id: 'b2', uid: 'u1', type: 'grid', exchange: 'binance', mode: 'paper', config: { symbol: 'BTC/USDT', lower: 1, upper: 2, gridCount: 3, quotePerGrid: 10 }, guards: {}, state: { running: true } };
  await store.put('bots', 'b2', bot);
  await store.put('orders', 'o2', { id: 'o2', botId: 'b2', uid: 'u1', status: 'open', symbol: 'BTC/USDT', mode: 'paper', side: 'buy', type: 'limit', price: 1, amount: 1 });
  const q = new Queue(store, now); await q.enqueue('kill_bot', { botId: 'b2' });
  const w = new Worker({ store, config: cfg, notify: notify(), connections: new Connections({ store, config: cfg, now }), queue: q, now });
  await w.drainQueue();
  assert.equal(store.get('bots', 'b2').state.killed, true);
  assert.equal(openOrdersFor(store, 'b2').length, 0);
} );
