// Health, country-filtered exchanges, Dub embed token, admin metrics, bot_runs lifecycle.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { boot, cookieJar } from './helpers.js';

async function signIn(h, id = 'user0001', admin = false) {
  h.account.add('BLK1', { id, email: `${id}@x.com`, totpEnabled: true });
  h.client.setCookie('blk_sess', 'BLK1');
  await h.client.req('GET', '/auth/me');
}

test('healthz reports the service up (no auth)', async () => {
  const h = await boot();
  try {
    const r = await h.client.req('GET', '/healthz');
    assert.equal(r.status, 200);
    assert.equal(r.data.ok, true);
    assert.equal(r.data.service, 'bots-pro-web');
  } finally { await h.stop(); }
});

test('exchanges are filtered by country (US excludes global Binance/OKX, includes Binance.US)', async () => {
  const h = await boot();
  try {
    const all = await h.client.req('GET', '/bots/api/exchanges');
    const allIds = all.data.exchanges.map((e) => e.id);
    assert.ok(allIds.includes('binance') && allIds.includes('okx'));
    // country via header (as an edge/CDN would set it)
    const us = await h.client.req('GET', '/bots/api/exchanges', null, { 'x-country': 'US' });
    const usIds = us.data.exchanges.map((e) => e.id);
    assert.equal(us.data.country, 'US');
    assert.ok(usIds.includes('binanceus') && usIds.includes('coinbase') && usIds.includes('kraken'));
    assert.ok(!usIds.includes('binance') && !usIds.includes('okx') && !usIds.includes('bybit'));
  } finally { await h.stop(); }
});

test('partner embed: returns the Dub iframe url when Dub yields a token', async () => {
  const h = await boot({ dubCanned: { 'tokens/embed/referrals': { status: 200, json: { publicToken: 'pk_test123' } } } });
  try {
    await signIn(h);
    const r = await h.client.req('GET', '/bots/api/partners/embed');
    assert.equal(r.data.ok, true);
    assert.ok(r.data.iframeUrl.startsWith('https://app.dub.co/embed/referrals?token=pk_test123'));
  } finally { await h.stop(); }
});

test('partner embed: falls back to the hosted portal when Dub has no token', async () => {
  const h = await boot({ dubCanned: { 'tokens/embed/referrals': { status: 403, json: { error: { message: 'plan' } } } } });
  try {
    await signIn(h);
    const r = await h.client.req('GET', '/bots/api/partners/embed');
    assert.equal(r.data.ok, false);
    assert.ok(r.data.applyUrl.includes('dub.co'));
  } finally { await h.stop(); }
});

test('admin metrics require admin and expose error rate + drift', async () => {
  const h = await boot();
  try {
    await signIn(h, 'user0001'); // not admin
    const denied = await h.client.req('GET', '/bots/api/admin/metrics');
    assert.equal(denied.status, 404); // admin surface is a 404 to non-admins
    // admin0001 is in adminAccountIds — use a FRESH client (own cookie jar), not the signed-in one
    h.account.add('BLKADMIN', { id: 'admin0001', email: 'a@x.com', totpEnabled: true });
    const admin = cookieJar(h.base); admin.setCookie('blk_sess', 'BLKADMIN');
    await admin.req('GET', '/auth/me'); // bootstrap the admin's bp_sess
    const m = await admin.req('GET', '/bots/api/admin/metrics');
    assert.equal(m.status, 200);
    assert.ok('errorRate' in m.data && 'reconciliationDrift' in m.data);
  } finally { await h.stop(); }
});

test('bot_runs: a run opens on start and closes on pause', async () => {
  const h = await boot();
  try {
    await signIn(h);
    const c = await h.client.authedReq('POST', '/bots/api/bots', { type: 'grid', config: { symbol: 'BTC/USDT', lower: 1, upper: 2, gridCount: 3, quotePerGrid: 10 } });
    const id = c.data.bot.id;
    await h.client.authedReq('POST', `/bots/api/bots/${id}/start`);
    let runs = h.store.filter('bot_runs', (r) => r.botId === id);
    assert.equal(runs.length, 1);
    assert.equal(runs[0].stoppedAt, null);
    await h.client.authedReq('POST', `/bots/api/bots/${id}/pause`);
    runs = h.store.filter('bot_runs', (r) => r.botId === id);
    assert.ok(runs[0].stoppedAt > 0);
    assert.equal(runs[0].reason, 'pause');
  } finally { await h.stop(); }
});
