// Partners glue (Dub). Owns our side of affiliate marketing: capture signup leads and
// verified sales, and reconcile refunds to clawbacks. Everything else (rates, holds,
// payouts, tax forms, fraud, dashboards) lives in the Dub dashboard. We keep a `dub_events`
// idempotency/audit log so a retry (or a duplicate webhook) never double-reports.
import { randomToken, safeNow } from './crypto.js';

export class Partners {
  constructor(store, dub, now = safeNow) { this.store = store; this.dub = dub; this.now = now; }

  async _record(kind, key, uid, resp, extra = {}) {
    const id = `${kind}:${key}`;
    await this.store.put('dub_events', id, {
      id, kind, key, uid, at: this.now(),
      status: resp.skipped ? 'skipped' : (resp.ok ? 'sent' : 'error'),
      resp: resp.ok ? (resp.data || true) : (resp.error || 'error'), ...extra,
    });
    return id;
  }

  _seen(kind, key) { return this.store.get('dub_events', `${kind}:${key}`); }

  // Fire once per account, at first SSO sign-in. Idempotent on uid.
  async onSignup({ uid, dubClickId, email }) {
    if (this._seen('lead', uid)) return { ok: true, deduped: true };
    const resp = await this.dub.trackLead({
      clickId: dubClickId, eventName: 'Sign up', customerExternalId: uid, customerEmail: email || undefined,
    });
    await this._record('lead', uid, uid, resp, { dubClickId: dubClickId || null });
    return { ok: resp.ok || !!resp.skipped, resp };
  }

  // Fire on each signature-verified payment. Idempotent on invoiceId (also Dub's own key).
  async onPayment({ uid, invoiceId, amountCents, currency }) {
    if (this._seen('sale', invoiceId)) return { ok: true, deduped: true };
    const resp = await this.dub.trackSale({ customerExternalId: uid, amountCents, currency, invoiceId });
    await this._record('sale', invoiceId, uid, resp, { invoiceId });
    return { ok: resp.ok || !!resp.skipped, resp };
  }

  // Fire on refund/chargeback. Looks up the commission by invoiceId and marks it refunded.
  // Partial => reduce the sale amount instead of a full refund.
  async onRefund({ uid, invoiceId, partialCents }) {
    const refKey = partialCents ? `${invoiceId}:p${partialCents}` : invoiceId;
    if (this._seen('refund', refKey)) return { ok: true, deduped: true };
    const found = await this.dub.findCommissionByInvoice(invoiceId);
    if (!found.ok || !found.data) {
      await this._record('refund', refKey, uid, { ok: false, error: 'commission_not_found' }, { invoiceId });
      return { ok: false, error: 'commission_not_found' };
    }
    const patch = partialCents ? { modifySaleAmount: -Math.abs(Math.round(partialCents)) } : { status: 'refunded' };
    const resp = await this.dub.updateCommission(found.data.id, patch);
    await this._record('refund', refKey, uid, resp, { invoiceId, commissionId: found.data.id });
    return { ok: resp.ok || !!resp.skipped, resp };
  }

  // Embed token for the in-app partner dashboard (/affiliates/app). Degrades to the hosted
  // Dub portal if embedding isn't available (disabled, wrong plan, or an API error) — so the
  // partner always has a working destination.
  async embedFor(uid, email, applyUrl) {
    const r = await this.dub.embedToken({ tenantId: uid, email });
    const token = r.ok && r.data && (r.data.publicToken || r.data.token);
    if (!token) return { ok: false, fallbackUrl: applyUrl, reason: r.error || r.skipped ? 'unavailable' : 'error' };
    return { ok: true, iframeUrl: `https://app.dub.co/embed/referrals?token=${encodeURIComponent(token)}`, publicToken: token };
  }
}
