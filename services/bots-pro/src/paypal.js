// PayPal Subscriptions client + webhook signature verification. Three environments:
//   live    -> api-m.paypal.com, real webhook verify
//   sandbox -> api-m.sandbox.paypal.com, real webhook verify
//   stub    -> no network; verifySignature() trusts a shared test secret header. DEV/TESTS
//              ONLY — resolveSecrets() refuses stub in prod (it would grant free entitlement).
// `fetchImpl` is injectable for tests.
const HOSTS = { live: 'https://api-m.paypal.com', sandbox: 'https://api-m.sandbox.paypal.com' };

export class PayPal {
  constructor(config, fetchImpl = globalThis.fetch) {
    this.config = config; this.fetch = fetchImpl;
    this.env = config.paypalEnv; this.host = HOSTS[this.env] || HOSTS.sandbox;
    this._token = null; this._tokenExp = 0;
  }

  get isStub() { return this.env === 'stub'; }

  async _accessToken() {
    if (this.isStub) return 'stub-token';
    if (this._token && Date.now() < this._tokenExp) return this._token;
    const auth = Buffer.from(`${this.config.paypalClientId}:${this.config.paypalSecret}`).toString('base64');
    const resp = await this.fetch(`${this.host}/v1/oauth2/token`, {
      method: 'POST',
      headers: { Authorization: `Basic ${auth}`, 'Content-Type': 'application/x-www-form-urlencoded' },
      body: 'grant_type=client_credentials',
    });
    if (!resp.ok) throw new Error(`paypal oauth ${resp.status}`);
    const j = await resp.json();
    this._token = j.access_token; this._tokenExp = Date.now() + (j.expires_in - 60) * 1000;
    return this._token;
  }

  async _api(method, path, body) {
    const token = await this._accessToken();
    const resp = await this.fetch(`${this.host}${path}`, {
      method, headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: body ? JSON.stringify(body) : undefined,
    });
    const j = await resp.json().catch(() => ({}));
    if (!resp.ok) { const e = new Error(`paypal ${method} ${path} ${resp.status}`); e.detail = j; throw e; }
    return j;
  }

  // Create a subscription (returns approve link for the client to redirect to). In stub, we
  // synthesize an approval URL that points back to our own return handler.
  async createSubscription({ paypalPlanId, returnUrl, cancelUrl, custom }) {
    if (this.isStub) {
      const subId = `I-STUB${Math.abs(hashStr(paypalPlanId + custom)).toString(36).toUpperCase()}`;
      return { id: subId, status: 'APPROVAL_PENDING',
        links: [{ rel: 'approve', href: `${returnUrl}${returnUrl.includes('?') ? '&' : '?'}subscription_id=${subId}&stub=1` }] };
    }
    const sub = await this._api('POST', '/v1/billing/subscriptions', {
      plan_id: paypalPlanId,
      custom_id: custom,
      application_context: {
        brand_name: 'Blockle Bots Pro', user_action: 'SUBSCRIBE_NOW',
        return_url: returnUrl, cancel_url: cancelUrl,
      },
    });
    return sub;
  }

  async getSubscription(subId) {
    if (this.isStub) return { id: subId, status: 'ACTIVE' };
    return this._api('GET', `/v1/billing/subscriptions/${encodeURIComponent(subId)}`);
  }

  async cancelSubscription(subId, reason = 'user requested') {
    if (this.isStub) return { ok: true };
    await this._api('POST', `/v1/billing/subscriptions/${encodeURIComponent(subId)}/cancel`, { reason });
    return { ok: true };
  }

  // Verify a webhook signature. In live/sandbox this calls PayPal's verify-webhook-signature.
  // In stub, a request is "verified" iff header x-bp-stub-secret matches the session secret
  // (tests set this) — so forged events can't grant entitlement.
  async verifyWebhook({ headers, rawBody }) {
    if (this.isStub) {
      return headers['x-bp-stub-secret'] && headers['x-bp-stub-secret'] === this.config.sessionSecret;
    }
    const body = {
      auth_algo: headers['paypal-auth-algo'],
      cert_url: headers['paypal-cert-url'],
      transmission_id: headers['paypal-transmission-id'],
      transmission_sig: headers['paypal-transmission-sig'],
      transmission_time: headers['paypal-transmission-time'],
      webhook_id: this.config.paypalWebhookId,
      webhook_event: JSON.parse(rawBody),
    };
    try {
      const r = await this._api('POST', '/v1/notifications/verify-webhook-signature', body);
      return r.verification_status === 'SUCCESS';
    } catch { return false; }
  }
}

function hashStr(s) { let h = 0; for (let i = 0; i < String(s).length; i++) { h = (h * 31 + String(s).charCodeAt(i)) | 0; } return h; }
