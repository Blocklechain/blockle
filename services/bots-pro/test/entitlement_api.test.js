import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { boot } from './helpers.js';
import { verifyEntitlement } from '../src/entitlement.js';

test('entitlement API: requires a service token, returns a signed view', async () => {
  const h = await boot();
  try {
    await h.store.put('entitlements', 'user0001', { uid: 'user0001', plan: 'pro', status: 'active', expiry: null });
    // no token -> 401
    const no = await h.client.req('GET', '/api/v1/entitlement/user0001');
    assert.equal(no.status, 401);
    // correct service token
    const tok = crypto.createHmac('sha256', 'test-ent-secret').update('ent:user0001').digest('base64url');
    const ok = await h.client.req('GET', '/api/v1/entitlement/user0001', null, { Authorization: `Bearer ${tok}` });
    assert.equal(ok.status, 200);
    assert.equal(ok.data.entitlement.plan, 'pro');
    assert.equal(ok.data.entitlement.blockleAccountId, 'user0001');
    // the signed token verifies with the shared secret and carries no secrets
    const v = verifyEntitlement(ok.data.signed, { entitlementSecret: 'test-ent-secret' });
    assert.equal(v.plan, 'pro');
    assert.ok(!JSON.stringify(ok.data).toLowerCase().includes('secret'));
  } finally { await h.stop(); }
});
