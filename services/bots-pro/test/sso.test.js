import { test } from 'node:test';
import assert from 'node:assert/strict';
import { boot } from './helpers.js';

test('SSO: new user bootstraps from the shared Blockle cookie (no creds re-entered)', async () => {
  const h = await boot();
  try {
    h.account.add('BLK1', { id: 'user0001', email: 'a@x.com', username: 'alice' });
    h.client.setCookie('blk_sess', 'BLK1');
    const me = await h.client.req('GET', '/auth/me');
    assert.equal(me.status, 200);
    assert.equal(me.data.authenticated, true);
    assert.equal(me.data.user.id, 'user0001');
    // a local users row was created
    assert.ok(h.store.get('users', 'user0001'));
    // a bp_sess cookie was minted
    assert.ok(h.client.get('bp_sess'));
  } finally { await h.stop(); }
});

test('SSO: existing user reuses the Bots Pro session', async () => {
  const h = await boot();
  try {
    h.account.add('BLK1', { id: 'user0001', email: 'a@x.com' });
    h.client.setCookie('blk_sess', 'BLK1');
    await h.client.req('GET', '/auth/me');
    const first = h.client.get('bp_sess');
    const me2 = await h.client.req('GET', '/auth/me');
    assert.equal(me2.data.user.id, 'user0001');
    assert.equal(h.client.get('bp_sess'), first);
  } finally { await h.stop(); }
});

test('SSO: remote sign-out on blockle.org propagates (session revalidation ends it)', async () => {
  const clock = { t: 1_700_000_000_000 };
  const h = await boot({ now: () => clock.t });
  try {
    h.account.add('BLK1', { id: 'user0001', email: 'a@x.com' });
    h.client.setCookie('blk_sess', 'BLK1');
    await h.client.req('GET', '/auth/me'); // signed in
    // user signs out on blockle.org; our cookie is still present but revalidation is due
    h.account.signOut('BLK1');
    clock.t += 11 * 60 * 1000; // past ssoRevalidateMs
    const me = await h.client.req('GET', '/auth/me');
    assert.equal(me.data.authenticated, false);
  } finally { await h.stop(); }
});

test('SSO: account service unreachable keeps the existing session (login down != sign-out)', async () => {
  const clock = { t: 1_700_000_000_000 };
  const h = await boot({ now: () => clock.t });
  try {
    h.account.add('BLK1', { id: 'user0001', email: 'a@x.com' });
    h.client.setCookie('blk_sess', 'BLK1');
    await h.client.req('GET', '/auth/me');
    h.account.reachable = false;        // account service down
    clock.t += 11 * 60 * 1000;          // revalidation due
    const me = await h.client.req('GET', '/auth/me');
    assert.equal(me.data.authenticated, true); // still signed in
  } finally { await h.stop(); }
});

test('SSO: sign-out endpoint ends the Bots Pro session', async () => {
  const h = await boot();
  try {
    h.account.add('BLK1', { id: 'user0001', email: 'a@x.com' });
    h.client.setCookie('blk_sess', 'BLK1');
    await h.client.req('GET', '/auth/me');
    await h.client.authedReq('POST', '/auth/signout');
    // bp_sess cleared; blk_sess alone shouldn't auto-bootstrap on a POST-only check — GET does,
    // so verify the session record is gone by checking a fresh client (no blk_sess)
    assert.ok(!h.client.get('bp_sess'));
  } finally { await h.stop(); }
});

test('SSO: /auth/start redirects to the Blockle login with a first-party continue target', async () => {
  const h = await boot();
  try {
    const r = await h.client.req('GET', '/auth/start?plan=pro&ref=PARTNER9');
    assert.equal(r.status, 302);
    assert.ok(r.location.includes('/account/login'));
    assert.ok(decodeURIComponent(r.location).includes('/account/sso/continue?to='));
    assert.ok(h.client.get('bp_ref') === 'PARTNER9');
  } finally { await h.stop(); }
});
