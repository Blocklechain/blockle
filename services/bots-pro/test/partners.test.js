import { test } from 'node:test';
import assert from 'node:assert/strict';
import { boot } from './helpers.js';

test('Dub lead fires exactly once at signup, with the dub_id click and account id', async () => {
  const h = await boot();
  try {
    h.account.add('BLK1', { id: 'user0007', email: 'ref@x.com' });
    h.client.setCookie('blk_sess', 'BLK1');
    h.client.setCookie('dub_id', 'click_abc'); // set by Dub's analytics script on .blockle.org
    await h.client.req('GET', '/auth/me'); // first sign-in -> lead
    const leads = h.dubCalls.filter((c) => c.url.includes('/track/lead'));
    assert.equal(leads.length, 1);
    assert.equal(leads[0].body.clickId, 'click_abc');
    assert.equal(leads[0].body.customerExternalId, 'user0007');
    assert.equal(leads[0].body.eventName, 'Sign up');
    // a second /auth/me does NOT fire another lead (idempotent)
    await h.client.req('GET', '/auth/me');
    assert.equal(h.dubCalls.filter((c) => c.url.includes('/track/lead')).length, 1);
  } finally { await h.stop(); }
});
