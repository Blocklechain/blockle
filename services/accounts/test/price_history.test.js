// price_history.test.js — the server-side CoinGecko market_chart proxy the
// wallet's asset-detail chart now fetches through (so phones never hit the
// keyless public API directly and 429 the chart to blank). Covers: native +
// token URL shaping, the short TTL cache (one upstream hit per id+range), and
// stale-while-error (a 429 blip must not blank a chart loaded minutes ago).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { makePrices } from '../src/prices.js';

function fakeFetch(handler) {
  const calls = [];
  const fn = async (url) => {
    calls.push(url);
    return handler(url, calls.length);
  };
  fn.calls = calls;
  return fn;
}

const ok = (prices) => ({ ok: true, status: 200, json: async () => ({ prices }) });

test('native history proxies coins/<id>/market_chart and returns the prices array', async () => {
  const fetchFn = fakeFetch((url) => {
    assert.match(url, /\/coins\/kaspa\/market_chart\?vs_currency=usd&days=1$/);
    return ok([[1, 0.02], [2, 0.021]]);
  });
  const p = makePrices({ fetchFn });
  const j = await p.history({ id: 'kaspa', days: '1' });
  assert.deepEqual(j.prices, [[1, 0.02], [2, 0.021]]);
  assert.equal(fetchFn.calls.length, 1);
});

test('token history proxies the contract market_chart endpoint', async () => {
  const fetchFn = fakeFetch((url) => {
    assert.match(url, /\/coins\/ethereum\/contract\/0xabc\/market_chart\?vs_currency=usd&days=7$/);
    return ok([[1, 1.0], [2, 1.0]]);
  });
  const p = makePrices({ fetchFn });
  const j = await p.history({ platform: 'ethereum', contract: '0xabc', days: '7' });
  assert.equal(j.prices.length, 2);
});

test('a second call inside the TTL is served from cache (one upstream hit)', async () => {
  const fetchFn = fakeFetch(() => ok([[1, 0.02], [2, 0.021]]));
  const p = makePrices({ fetchFn });
  await p.history({ id: 'zkas', days: '1' });
  await p.history({ id: 'zkas', days: '1' });
  assert.equal(fetchFn.calls.length, 1);
});

test('stale-while-error: an upstream failure serves the last-known series', async () => {
  let n = 0;
  const fetchFn = fakeFetch(() => {
    n += 1;
    if (n === 1) return ok([[1, 0.02], [2, 0.021]]);
    return { ok: false, status: 429, json: async () => ({}) };
  });
  // Tiny TTL so the second call is past-TTL and actually hits the upstream (which 429s).
  const p = makePrices({ fetchFn, ttlMs: 0 });
  const first = await p.history({ id: 'kaspa', days: '1' });
  assert.equal(first.prices.length, 2);
  const second = await p.history({ id: 'kaspa', days: '1' }); // upstream 429 → stale fallback
  assert.deepEqual(second.prices, first.prices);
});

test('a hard failure with no prior cache throws (client falls back to direct)', async () => {
  const fetchFn = fakeFetch(() => ({ ok: false, status: 502, json: async () => ({}) }));
  const p = makePrices({ fetchFn });
  await assert.rejects(() => p.history({ id: 'kaspa', days: '1' }));
});

test('missing id and contract is rejected', async () => {
  const p = makePrices({ fetchFn: fakeFetch(() => ok([])) });
  await assert.rejects(() => p.history({ days: '1' }));
});
