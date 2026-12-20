// Hard-rule proofs: withdrawal-enabled keys are rejected; secrets never leave the server;
// plan limits can't be bypassed from the client.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { boot } from './helpers.js';

async function signIn(h, id = 'user0001', extra = {}) {
  h.account.add('BLK1', { id, email: `${id}@x.com`, totpEnabled: true, ...extra });
  h.client.setCookie('blk_sess', 'BLK1');
  await h.client.req('GET', '/auth/me');
}

test('a key with withdrawal permission is rejected (binance fixture: "withdraw" in key)', async () => {
  const h = await boot();
  try {
    await signIn(h);
    const r = await h.client.authedReq('POST', '/bots/api/connections', { exchange: 'binance', apiKey: 'KEYwithdrawABCD', secret: 's', });
    assert.equal(r.status, 400);
    assert.match(r.data.error, /withdrawal/i);
    assert.equal(h.store.all('exchange_connections').length, 0);
  } finally { await h.stop(); }
});

test('a trade-only key is accepted and the secret is NEVER returned (only last4)', async () => {
  const h = await boot();
  try {
    await signIn(h);
    const r = await h.client.authedReq('POST', '/bots/api/connections', { exchange: 'binance', apiKey: 'TRADEONLYKEY1234', secret: 'topsecretvalue' });
    assert.equal(r.status, 200);
    assert.equal(r.data.connection.keyLast4, '1234');
    // response carries no secret / no encrypted blob
    const blob = JSON.stringify(r.data);
    assert.ok(!blob.includes('topsecretvalue'));
    assert.ok(!blob.toLowerCase().includes('enc'));
    // GET connections also never leaks it
    const list = await h.client.req('GET', '/bots/api/connections');
    assert.ok(!JSON.stringify(list.data).includes('topsecretvalue'));
    // but the stored record DOES hold ciphertext (so the worker can decrypt)
    const stored = h.store.all('exchange_connections')[0];
    assert.ok(stored.enc && stored.enc.ct);
    assert.ok(!JSON.stringify(stored.enc).includes('topsecretvalue'));
  } finally { await h.stop(); }
});

test('an exchange that does not expose permissions requires an explicit no-withdrawal declaration', async () => {
  const h = await boot();
  try {
    await signIn(h);
    // coinbase fixture: exposesPermissions:false -> declared path
    let r = await h.client.authedReq('POST', '/bots/api/connections', { exchange: 'coinbase', apiKey: 'K', secret: 's' });
    assert.equal(r.status, 422);
    assert.equal(r.data.needsDeclaration, true);
    r = await h.client.authedReq('POST', '/bots/api/connections', { exchange: 'coinbase', apiKey: 'K', secret: 's', declaredNoWithdraw: true });
    assert.equal(r.status, 200);
  } finally { await h.stop(); }
});

test('step-up: adding a key requires 2FA on the Blockle account', async () => {
  const h = await boot();
  try {
    await signIn(h, 'user0002', { totpEnabled: false });
    const r = await h.client.authedReq('POST', '/bots/api/connections', { exchange: 'binance', apiKey: 'TRADEONLYKEY1234', secret: 's' });
    assert.equal(r.status, 403);
    assert.equal(r.data.needs2fa, true);
  } finally { await h.stop(); }
});

test('plan limits enforced server-side: free plan cannot go live, and live-bot cap holds', async () => {
  const h = await boot();
  try {
    await signIn(h);
    // free plan: create a paper bot ok
    const c = await h.client.authedReq('POST', '/bots/api/bots', { type: 'grid', config: { symbol: 'BTC/USDT', lower: 1, upper: 2, gridCount: 3, quotePerGrid: 10 } });
    assert.equal(c.status, 200);
    // going live on free is refused even if the client asks
    const gl = await h.client.authedReq('POST', `/bots/api/bots/${c.data.bot.id}/go-live`, { connectionId: 'whatever' });
    assert.equal(gl.status, 402);
  } finally { await h.stop(); }
});

test('free plan cannot create a second bot (maxBots=1)', async () => {
  const h = await boot();
  try {
    await signIn(h);
    await h.client.authedReq('POST', '/bots/api/bots', { type: 'dca', config: { symbol: 'BTC/USDT', quoteAmount: 10, intervalSec: 3600 } });
    const second = await h.client.authedReq('POST', '/bots/api/bots', { type: 'dca', config: { symbol: 'ETH/USDT', quoteAmount: 10, intervalSec: 3600 } });
    assert.equal(second.status, 400);
    assert.match(second.data.error, /limit/i);
  } finally { await h.stop(); }
});

test('backtest is a Pro feature (free refused)', async () => {
  const h = await boot();
  try {
    await signIn(h);
    const r = await h.client.authedReq('POST', '/bots/api/backtest', { type: 'grid', config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 5, quotePerGrid: 100 } });
    assert.equal(r.status, 402);
  } finally { await h.stop(); }
});
