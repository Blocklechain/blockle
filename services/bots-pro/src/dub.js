// DubClient — thin wrapper over the Dub (dub.co) Partners API. Auth: Bearer DUB_API_KEY.
// We only ever call three surfaces: track a lead (signup), track a sale (verified payment),
// and update a commission (refund/clawback). Conversion tracking needs a Dub Business plan.
// `fetchImpl` is injectable for tests. All methods return {ok, data|error} and NEVER throw.
export class DubClient {
  constructor(config, fetchImpl = globalThis.fetch) {
    this.config = config;
    this.fetch = fetchImpl;
    this.base = config.dubApiBase || 'https://api.dub.co';
  }

  get enabled() { return !!(this.config.dubEnabled && this.config.dubApiKey); }

  async _call(method, path, body) {
    if (!this.enabled) return { ok: false, error: 'dub_disabled', skipped: true };
    let resp;
    try {
      resp = await this.fetch(`${this.base}${path}`, {
        method,
        headers: {
          Authorization: `Bearer ${this.config.dubApiKey}`,
          'Content-Type': 'application/json', Accept: 'application/json',
        },
        body: body ? JSON.stringify(body) : undefined,
      });
    } catch (e) { return { ok: false, error: 'network', detail: String(e && e.message || e) }; }
    let data = null;
    try { data = await resp.json(); } catch { /* some 2xx may be empty */ }
    if (!resp.ok) return { ok: false, status: resp.status, error: (data && data.error) || 'http_error' };
    return { ok: true, data };
  }

  // POST /track/lead — fired once per account at signup. clickId from the dub_id cookie.
  trackLead({ clickId, eventName, customerExternalId, customerEmail, metadata }) {
    return this._call('POST', '/track/lead', {
      clickId: clickId || '', eventName, customerExternalId,
      ...(customerEmail ? { customerEmail } : {}),
      ...(metadata ? { metadata } : {}),
    });
  }

  // POST /track/sale — fired on each verified payment. amount in CENTS. invoiceId is the
  // per-sale idempotency key on Dub's side.
  trackSale({ customerExternalId, amountCents, currency = 'usd', eventName = 'Subscription payment', invoiceId, metadata }) {
    return this._call('POST', '/track/sale', {
      customerExternalId, amount: Math.round(amountCents), currency,
      eventName, paymentProcessor: 'custom', // Dub has no 'paypal' enum value
      ...(invoiceId ? { invoiceId } : {}),
      ...(metadata ? { metadata } : {}),
    });
  }

  // GET /commissions?invoiceId= — find the commission created for a sale, so we can refund it.
  async findCommissionByInvoice(invoiceId) {
    const r = await this._call('GET', `/commissions?invoiceId=${encodeURIComponent(invoiceId)}`);
    if (!r.ok) return r;
    const list = Array.isArray(r.data) ? r.data : (r.data && r.data.commissions) || [];
    return { ok: true, data: list[0] || null };
  }

  // PATCH /commissions/{id} — mark refunded (full) or reduce saleAmount (partial clawback).
  updateCommission(id, patch) { return this._call('PATCH', `/commissions/${encodeURIComponent(id)}`, patch); }

  // POST /tokens/embed/referrals — upsert the partner (by tenantId = Blockle account id) and
  // return a short-lived publicToken for the embedded referral dashboard. Needs a Dub
  // Advanced plan; on any failure the caller falls back to the hosted partners portal.
  embedToken({ tenantId, email }) {
    return this._call('POST', '/tokens/embed/referrals', {
      tenantId, partner: { tenantId, ...(email ? { email } : {}) },
    });
  }
}
