// prices.js resolver: ZKAS and KAS (the ZKas-network coins) resolve to a
// server-side USD spot price through the same proxy the wallet and the
// blockle.org merchant portal use. Stablecoins pin to $1; BLOCK is never priced.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { makePrices } from '../src/prices.js';

// A fetch stub that answers the CoinGecko simple/price call with a fixed USD for
// the `zkas` and `kaspa` ids, and fails the DeFiLlama batch (so we exercise the
// CoinGecko fallback path the same way a real cold cache would).
function stubFetch(map) {
  return async (url) => {
    if (url.includes('coins.llama.fi')) return { ok: false, status: 502, json: async () => ({}) };
    if (url.includes('api.coingecko.com/api/v3/simple/price')) {
      const out = {};
      for (const [id, usd] of Object.entries(map)) out[id] = { usd };
      return { ok: true, status: 200, json: async () => out };
    }
    return { ok: true, status: 200, json: async () => ({}) };
  };
}

test('ZKAS and KAS resolve server-side to a USD price', async () => {
  const prices = makePrices({ fetchFn: stubFetch({ zkas: 0.0123, kaspa: 0.085 }) });
  const out = await prices.resolve([
    { chain: 'zkas', symbol: 'ZKAS', kind: 'native' },
    { chain: 'kaspa', symbol: 'KAS', kind: 'native' },
  ]);
  assert.equal(out['zkas:native:ZKAS'], 0.0123, 'ZKAS priced');
  assert.equal(out['kaspa:native:KAS'], 0.085, 'KAS priced');
});

test('BLOCK is never priced (no oracle) and bad prices are dropped', async () => {
  const prices = makePrices({ fetchFn: stubFetch({ zkas: 0 /* non-positive -> dropped */ }) });
  const out = await prices.resolve([
    { chain: 'block', symbol: 'BLOCK', kind: 'native' },
    { chain: 'zkas', symbol: 'ZKAS', kind: 'native' },
  ]);
  assert.ok(!('block:native:BLOCK' in out), 'BLOCK absent — never fabricated');
  assert.ok(!('zkas:native:ZKAS' in out), 'a non-positive upstream price is dropped, not stored as 0');
});

test('USDC/USDT pin to $1 without any upstream call', async () => {
  let called = false;
  const prices = makePrices({ fetchFn: async () => { called = true; return { ok: true, status: 200, json: async () => ({}) }; } });
  const out = await prices.resolve([{ chain: 'ethereum', symbol: 'USDC', kind: 'native' }]);
  assert.equal(out['ethereum:native:USDC'], 1);
  assert.equal(called, false, 'stablecoins resolved locally');
});
