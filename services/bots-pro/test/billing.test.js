import { test } from 'node:test';
import assert from 'node:assert/strict';
import { boot } from './helpers.js';

async function signIn(h, id = 'user0001') {
  h.account.add('BLK1', { id, email: `${id}@x.com`, totpEnabled: true });
  h.client.setCookie('blk_sess', 'BLK1');
  await h.client.req('GET', '/auth/me');
}
function webhook(h, event, { stub = true } = {}) {
  return h.client.req('POST', '/bots/api/billing/webhook', event, stub ? { 'x-bp-stub-secret': 'test-session-secret' } : {});
}

test('full lifecycle: subscribe (stub) -> activate -> payment (fires Dub sale) -> cancel -> grace', async () => {
  const h = await boot();
  try {
    await signIn(h);
    // subscribe
    const sub = await h.client.authedReq('POST', '/bots/api/billing/subscribe', { plan: 'pro', cycle: 'monthly' });
    assert.equal(sub.status, 200);
    assert.ok(sub.data.stub);
    const subId = sub.data.subscriptionId;
    // approve (stub return activates)
    const ret = await h.client.authedReq('GET', `/bots/api/billing/return?subscription_id=${subId}`);
    assert.equal(ret.status, 200);
    const bill = await h.client.req('GET', '/bots/api/billing');
    assert.equal(bill.data.entitlement.plan, 'pro');
    assert.equal(bill.data.entitlement.status, 'active');

    // recurring payment webhook -> records payment + reports sale to Dub
    const pay = await webhook(h, { id: 'evt_pay_1', event_type: 'PAYMENT.SALE.COMPLETED', resource: { id: 'SALE1', billing_agreement_id: subId, amount: { total: '49.00', currency: 'USD' } } });
    assert.equal(pay.status, 200);
    const sale = h.dubCalls.find((c) => c.url.includes('/track/sale'));
    assert.ok(sale, 'a Dub sale was tracked');
    assert.equal(sale.body.amount, 4900);        // cents
    assert.equal(sale.body.invoiceId, 'SALE1');
    assert.equal(sale.body.paymentProcessor, 'custom');

    // idempotent: same event id again is deduped (no second payment row)
    await webhook(h, { id: 'evt_pay_1', event_type: 'PAYMENT.SALE.COMPLETED', resource: { id: 'SALE1', billing_agreement_id: subId, amount: { total: '49.00', currency: 'USD' } } });
    assert.equal(h.store.filter('payments', (p) => p.id === 'SALE1').length, 1);

    // cancel -> grace
    const cancel = await h.client.authedReq('POST', '/bots/api/billing/cancel');
    assert.equal(cancel.status, 200);
    const after = await h.client.req('GET', '/bots/api/billing');
    assert.equal(after.data.entitlement.status, 'grace');
    assert.ok(after.data.entitlement.graceUntil > 0);
  } finally { await h.stop(); }
});

test('webhook signature is required (forged event rejected)', async () => {
  const h = await boot();
  try {
    const r = await webhook(h, { id: 'evt_forged', event_type: 'BILLING.SUBSCRIPTION.ACTIVATED', resource: { id: 'x' } }, { stub: false });
    assert.equal(r.status, 400);
  } finally { await h.stop(); }
});

test('refund webhook claws back the Dub commission', async () => {
  const h = await boot({ dubCanned: {
    'commissions?invoiceId': { status: 200, json: { commissions: [{ id: 'cm_123' }] } },
    'commissions/cm': { status: 200, json: { id: 'cm_123', status: 'refunded' } },
  } });
  try {
    await signIn(h);
    // seed a payment
    await h.store.put('payments', 'SALE9', { id: 'SALE9', uid: 'user0001', status: 'completed', at: 1 });
    const r = await webhook(h, { id: 'evt_refund_1', event_type: 'PAYMENT.SALE.REFUNDED', resource: { sale_id: 'SALE9' } });
    assert.equal(r.status, 200);
    const patch = h.dubCalls.find((c) => c.method === 'PATCH' && c.url.includes('/commissions/cm_123'));
    assert.ok(patch, 'commission was PATCHed');
    assert.equal(patch.body.status, 'refunded');
    assert.equal(h.store.get('payments', 'SALE9').status, 'refunded');
  } finally { await h.stop(); }
});
