import { test } from 'node:test';
import assert from 'node:assert/strict';
import { runBacktest } from '../src/engine/backtest.js';
import { FixtureAdapter } from '../src/exchanges/base.js';
import binanceMeta from '../src/exchanges/binance.js';

test('backtest: labeled hypothetical, includes fees, returns a P&L figure', async () => {
  const adapter = new FixtureAdapter(binanceMeta, {});
  const candles = await adapter.candles('BTC/USDT', '1h', Date.now() - 200 * 3.6e6, 200);
  const r = await runBacktest(
    { type: 'grid', config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 8, quotePerGrid: 100 } },
    candles, { feeBps: 10, slippageBps: 5, startQuote: 10000 },
  );
  assert.equal(r.hypothetical, true);
  assert.match(r.disclaimer, /[Hh]ypothetical/);
  assert.equal(typeof r.pnl, 'number');
  assert.ok(r.totalFees >= 0);
  assert.equal(r.feeBps, 10);
});
