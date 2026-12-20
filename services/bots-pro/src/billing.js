// Billing state machine. Entitlements are driven ONLY by signature-verified PayPal webhooks
// (never a client redirect). Handlers are idempotent on the PayPal event id. On lapse we set
// a grace window; the trading worker reads entitlement each step and stops opening new
// positions immediately, leaves open orders for the grace period, then pauses bots + cancels
// open orders (worker side). Holdings are NEVER sold automatically.
import { resolvePaypalPlan } from './plans.js';
import { offerablePlanIds } from './config.js';
import { safeNow } from './crypto.js';

export class Billing {
  constructor({ store, paypal, partners, notify, config, now = safeNow }) {
    this.store = store; this.paypal = paypal; this.partners = partners;
    this.notify = notify; this.config = config; this.now = now;
  }

  _ent(uid) { return this.store.get('entitlements', uid); }

  async _setEnt(uid, patch) {
    await this.store.update('entitlements', uid, (row) => ({ ...(row || { uid }), ...patch, uid, updatedAt: this.now() }));
  }

  // Link a PayPal subscription to a user and record its plan/cycle (called from the
  // return handler AND re-asserted by the ACTIVATED webhook).
  async linkSubscription(uid, { paypalSubId, plan, cycle, trial = false }) {
    const id = paypalSubId;
    await this.store.put('subscriptions', id, {
      id, uid, provider: 'paypal', paypalSubId, plan, cycle, trial: !!trial, status: 'pending', createdAt: this.now(),
    });
    return id;
  }

  // Has this user ever completed a (non-refunded) payment? Used to tell a still-in-trial
  // subscription from a converted one, and to decide trial eligibility.
  _hasPaid(uid) {
    return this.store.filter('payments', (p) => p.uid === uid && p.status === 'completed').length > 0;
  }

  // One free trial per account: ineligible once they've used a trial, paid, or already hold a
  // live (non-cancelled) subscription. Enforced server-side — the client only hints the UI.
  trialEligible(uid) {
    if (this.store.get('trials', uid)) return false;
    if (this._hasPaid(uid)) return false;
    return !this.store.find('subscriptions', (s) => s.uid === uid && s.status !== 'cancelled');
  }

  async _markTrialUsed(uid, subId) {
    if (this.store.get('trials', uid)) return;
    await this.store.put('trials', uid, { uid, usedAt: this.now(), subId });
  }

  // Idempotency: returns true if this event id was already processed.
  _alreadyProcessed(eventId) { const r = this.store.get('webhook_events', eventId); return !!(r && r.processedAt); }

  async _recordEvent(eventId, type, verified, raw) {
    await this.store.put('webhook_events', eventId, {
      id: eventId, provider: 'paypal', type, verified, raw: raw && raw.resource ? { id: raw.resource.id } : null, processedAt: this.now(),
    });
  }

  // Main entry: a raw webhook body already verified by the caller.
  async handleWebhook(event) {
    const eventId = event.id;
    if (!eventId) return { ok: false, error: 'no event id' };
    if (this._alreadyProcessed(eventId)) return { ok: true, deduped: true };

    const type = event.event_type;
    const res = event.resource || {};
    const offerable = offerablePlanIds(this.config);

    switch (type) {
      case 'BILLING.SUBSCRIPTION.ACTIVATED':
      case 'BILLING.SUBSCRIPTION.UPDATED': {
        const subId = res.id;
        const sub = this.store.get('subscriptions', subId) || await this._adoptSub(subId, res, offerable);
        if (sub) {
          // In trial while the sub is a trial AND no payment has landed yet. The $0 trial
          // cycle still activates the subscription, so entitlement is granted immediately
          // and `expiry` tracks next_billing_time = the trial end / first charge date.
          const inTrial = !!sub.trial && !this._hasPaid(sub.uid);
          await this.store.update('subscriptions', subId, (s) => ({ ...(s || {}), status: 'active', currentPeriodEnd: periodEnd(res), graceUntil: undefined }));
          await this._setEnt(sub.uid, { plan: sub.plan, status: 'active', expiry: periodEnd(res), graceUntil: undefined, trial: inTrial });
          if (sub.trial) await this._markTrialUsed(sub.uid, subId); // consume the one-per-account trial
          await this.notify.send(sub.uid, inTrial ? 'trial_started' : 'subscription_active', { plan: sub.plan, trialDays: this.config.trialDays });
        }
        break;
      }
      case 'PAYMENT.SALE.COMPLETED': {
        // A recurring payment succeeded. Record it + report the sale to Dub (idempotent).
        const subId = res.billing_agreement_id;
        const sub = subId ? this.store.get('subscriptions', subId) : null;
        const uid = sub ? sub.uid : (res.custom_id || null);
        const amount = parseFloat(res.amount && res.amount.total || '0');
        const currency = (res.amount && res.amount.currency || 'USD').toLowerCase();
        const saleId = res.id;
        if (uid && saleId) {
          await this.store.put('payments', saleId, {
            id: saleId, uid, subId: subId || null, paypalSaleId: saleId,
            gross: amount, currency, status: 'completed', at: this.now(),
          });
          await this.partners.onPayment({ uid, invoiceId: saleId, amountCents: Math.round(amount * 100), currency });
          await this._setEnt(uid, { trial: false }); // first real charge → no longer a trial
          await this.notify.send(uid, 'payment_completed', { amount, currency });
        }
        break;
      }
      case 'PAYMENT.SALE.DENIED':
      case 'PAYMENT.SALE.FAILED': {
        const subId = res.billing_agreement_id;
        const sub = subId ? this.store.get('subscriptions', subId) : null;
        if (sub) await this.notify.send(sub.uid, 'payment_failed', {});
        break;
      }
      case 'BILLING.SUBSCRIPTION.CANCELLED':
      case 'BILLING.SUBSCRIPTION.SUSPENDED':
      case 'BILLING.SUBSCRIPTION.EXPIRED': {
        const subId = res.id;
        const sub = this.store.get('subscriptions', subId);
        if (sub) {
          const graceUntil = this.now() + this.config.graceDays * 24 * 60 * 60 * 1000;
          const newStatus = type === 'BILLING.SUBSCRIPTION.CANCELLED' ? 'cancelled' : 'lapsed';
          await this.store.update('subscriptions', subId, (s) => ({ ...(s || {}), status: newStatus, graceUntil }));
          await this._setEnt(sub.uid, { plan: sub.plan, status: 'grace', graceUntil });
          await this.notify.send(sub.uid, 'subscription_ending', { graceUntil, graceDays: this.config.graceDays });
        }
        break;
      }
      case 'PAYMENT.SALE.REFUNDED':
      case 'PAYMENT.SALE.REVERSED': {
        // Claw back the Dub commission tied to this sale (the sale id is the invoiceId).
        const saleId = res.sale_id || res.id;
        const pay = saleId ? this.store.get('payments', saleId) : null;
        const uid = pay ? pay.uid : (res.custom_id || null);
        if (saleId) {
          await this.store.update('payments', saleId, (p) => ({ ...(p || { id: saleId, uid }), status: 'refunded', refundedAt: this.now() }));
          if (uid) await this.partners.onRefund({ uid, invoiceId: saleId });
        }
        break;
      }
      default: break;
    }
    await this._recordEvent(eventId, type, true, event);
    return { ok: true, type };
  }

  // If a subscription webhook arrives for a sub we never linked (e.g. activation before the
  // return handler ran), adopt it from PayPal's custom_id + plan_id.
  async _adoptSub(subId, res, offerable) {
    const uid = res.custom_id;
    const planId = res.plan_id;
    const resolved = resolvePaypalPlan(offerable, planId);
    if (!uid || !resolved) return null;
    await this.store.put('subscriptions', subId, {
      id: subId, uid, provider: 'paypal', paypalSubId: subId, plan: resolved.plan, cycle: resolved.cycle,
      trial: !!resolved.trial, status: 'pending', createdAt: this.now(),
    });
    return this.store.get('subscriptions', subId);
  }
}

function periodEnd(res) {
  const n = res.billing_info && res.billing_info.next_billing_time;
  return n ? Date.parse(n) : null;
}
