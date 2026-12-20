// Config from env with safe defaults. Every secret (session secret, KMS master key, PayPal,
// Dub, entitlement signing) comes from the environment ONLY — never the repo. Missing secrets
// fail closed at startup in prod (see resolveSecrets). This service is standalone: it shares
// nothing with the main Blockle app except the account auth interface (ACCOUNT_API_BASE).
import crypto from 'node:crypto';

const env = process.env;
const bool = (v, d) => (v == null ? d : /^(1|true|yes|on)$/i.test(v));

export const config = {
  port: +(env.BOTS_PORT || 8940),
  host: env.BOTS_HOST || '127.0.0.1',
  dataDir: env.BOTS_DATA || '/opt/blockle/bots-pro-data',
  prod: bool(env.BOTS_PROD, false),

  // Public origin of THIS app (the product website/app), the referral link domain (the
  // Dub short-link domain partners share), and the main Blockle app we authenticate against.
  // the.blockle.org = the site; bots.blockle.org = Dub referral links that set the shared
  // .blockle.org dub_id cookie and redirect here.
  publicOrigin: env.BOTS_ORIGIN || 'https://the.blockle.org',
  referralDomain: env.BOTS_REFERRAL_DOMAIN || 'bots.blockle.org',
  accountOrigin: env.BOTS_ACCOUNT_ORIGIN || 'https://blockle.org',
  accountApiBase: env.BOTS_ACCOUNT_API || env.BOTS_ACCOUNT_ORIGIN || 'https://blockle.org',
  // Reuse the existing Blockle help center (do not build a second one). Pro = priority queue.
  supportUrl: env.BOTS_SUPPORT_URL || 'https://blockle.org/support',

  // Cookies: our own host-only session cookie (bp_sess). The SHARED Blockle cookie
  // (blk_sess, Domain=.blockle.org) is read only to bootstrap SSO.
  cookieSecure: bool(env.BOTS_COOKIE_SECURE, bool(env.BOTS_PROD, false)),
  sessionIdleMs: +(env.BOTS_SESSION_IDLE_MS || 14 * 24 * 60 * 60 * 1000),
  sessionAbsoluteMs: +(env.BOTS_SESSION_ABS_MS || 90 * 24 * 60 * 60 * 1000),
  // How often a live Bots Pro session re-validates against /account/api/me so a sign-out
  // on blockle.org propagates here. On failure WHEN the account service is reachable, we
  // end the local session; if the account service itself is unreachable we keep the
  // session (running bots must not drop because login is down).
  ssoRevalidateMs: +(env.BOTS_SSO_REVALIDATE_MS || 10 * 60 * 1000),
  // Only these hosts may be a post-login redirect target or CORS origin.
  firstPartyApex: env.BOTS_FIRST_PARTY_APEX || 'blockle.org',

  // Envelope encryption for exchange secrets. 32-byte base64 master key(s). PREV accepted
  // for decrypt only, to allow rotation. In prod these MUST be present.
  kmsMasterKey: env.BOTS_KMS_MASTER_KEY || '',
  kmsMasterKeyPrev: env.BOTS_KMS_MASTER_KEY_PREV || '',
  kmsKeyId: env.BOTS_KMS_KEY_ID || 'k1',

  // Entitlement API (service-to-service): other Blockle backends/mobile read a signed
  // entitlement. HMAC key shared with those callers; tokens are short-lived + signed.
  entitlementSecret: env.BOTS_ENTITLEMENT_SECRET || '',
  entitlementTokenTtlMs: +(env.BOTS_ENTITLEMENT_TTL_MS || 5 * 60 * 1000),

  // PayPal Subscriptions.
  paypalEnv: env.PAYPAL_ENV || 'sandbox', // sandbox | live | stub(dev/tests only)
  paypalClientId: env.PAYPAL_CLIENT_ID || '',
  paypalSecret: env.PAYPAL_SECRET || '',
  paypalWebhookId: env.PAYPAL_WEBHOOK_ID || '',
  // Plan ids per (plan, cycle). Absent => that plan can't be subscribed (hidden).
  paypalPlanStarterMonthly: env.PAYPAL_PLAN_STARTER_MONTHLY || '',
  paypalPlanStarterYearly: env.PAYPAL_PLAN_STARTER_YEARLY || '',
  paypalPlanProMonthly: env.PAYPAL_PLAN_PRO_MONTHLY || '',
  paypalPlanProYearly: env.PAYPAL_PLAN_PRO_YEARLY || '',
  // Pro monthly WITH a 7-day $0 free-trial cycle (PayPal captures a payment method at
  // approval and auto-charges $49/mo when the trial ends). A SEPARATE plan from the plain
  // monthly so repeat users can be routed to the no-trial plan (one trial per account).
  paypalPlanProTrial: env.PAYPAL_PLAN_PRO_TRIAL || '',
  // Free-trial length, surfaced in copy; the real length lives in the PayPal plan's trial
  // cycle. Keep the two in sync (the creation script uses this value).
  trialDays: +(env.BOTS_TRIAL_DAYS || 7),
  graceDays: +(env.BOTS_GRACE_DAYS || 3),

  // Affiliate marketing: GoAffPro (client-side SDK). The shop token is PUBLIC — it ships in
  // the page loader and attributes referrals via GoAffPro's own cookie; conversions are fired
  // client-side on the billing return. We store nothing server-side and there is no secret.
  goaffproEnabled: bool(env.GOAFFPRO_ENABLED, true),
  goaffproShop: env.GOAFFPRO_SHOP || 'ezizpwlcto',
  goaffproApiBase: env.GOAFFPRO_API_BASE || 'https://api.goaffpro.com',
  goaffproPortalUrl: env.GOAFFPRO_PORTAL_URL || 'https://the.goaffpro.com',

  // Affiliate coupon: referred visitors get this % off via a discounted PayPal plan variant.
  // The code is validated server-side; the matching 25%-off PayPal plan ids are below.
  affiliateCouponCode: (env.AFFILIATE_COUPON_CODE || 'AFF25').toUpperCase(),
  affiliateCouponPercent: +(env.AFFILIATE_COUPON_PERCENT || 25),
  paypalPlanStarterMonthlyAff: env.PAYPAL_PLAN_STARTER_MONTHLY_AFF || '',
  paypalPlanStarterYearlyAff: env.PAYPAL_PLAN_STARTER_YEARLY_AFF || '',
  paypalPlanProMonthlyAff: env.PAYPAL_PLAN_PRO_MONTHLY_AFF || '',
  paypalPlanProYearlyAff: env.PAYPAL_PLAN_PRO_YEARLY_AFF || '',

  // Dub Partners (legacy; disabled now that affiliates run on GoAffPro). Kept for a clean
  // rollback path. When dubEnabled is false every Dub call is a no-op.
  dubApiBase: env.DUB_API_BASE || 'https://api.dub.co',
  dubApiKey: env.DUB_API_KEY || '',
  dubEnabled: bool(env.DUB_ENABLED, false),
  dubPartnersApplyUrl: env.DUB_PARTNERS_APPLY_URL || 'https://partners.dub.co',

  // Exchange engine.
  paperOnly: bool(env.BOTS_PAPER_ONLY, false), // force fixture/paper (no ccxt network)
  // Static egress IPs to show users for optional exchange IP-allowlisting.
  egressIps: (env.BOTS_EGRESS_IPS || '').split(',').map((s) => s.trim()).filter(Boolean),
  botStepMs: +(env.BOTS_STEP_MS || 15 * 1000),
  reconcileMs: +(env.BOTS_RECONCILE_MS || 60 * 1000),

  // Email + event webhook (notifications). Transport 'stub' in dev/tests.
  mailFrom: env.BOTS_MAIL_FROM || 'Blockle Bots <support@blockle.org>',
  mailTransport: env.BOTS_MAIL_TRANSPORT || 'stub',
  smtpHost: env.BOTS_SMTP_HOST || '127.0.0.1',
  smtpPort: +(env.BOTS_SMTP_PORT || 25),
  // Push/event webhook so the mobile app can mirror events as notifications.
  eventWebhookUrl: env.BOTS_EVENT_WEBHOOK_URL || '',
  eventWebhookSecret: env.BOTS_EVENT_WEBHOOK_SECRET || '',

  // Abuse controls.
  rateWindowMs: +(env.BOTS_RATE_WINDOW_MS || 60 * 1000),
  maxReqPerWindow: +(env.BOTS_MAX_REQ || 120),

  // Admins: comma-separated Blockle account ids granted the admin role inside Bots Pro.
  adminAccountIds: (env.BOTS_ADMIN_IDS || '').split(',').map((s) => s.trim()).filter(Boolean),

  // Shared secret for the loopback service-to-service overview the blockle.org accounts admin
  // console reads (Bots Pro is on a different origin — the.blockle.org — so the accounts
  // BACKEND fetches it over loopback with this secret, never the browser). Empty => disabled.
  svcSecret: env.BOTS_SVC_SECRET || '',

  sessionSecret: env.BOTS_SESSION_SECRET || '',
  killed: bool(env.BOTS_KILL, false),
};

export function resolveSecrets(c = config) {
  if (!c.sessionSecret) {
    if (c.prod) throw new Error('BOTS_SESSION_SECRET is required in prod');
    c.sessionSecret = crypto.randomBytes(32).toString('hex');
  }
  if (!c.kmsMasterKey) {
    if (c.prod) throw new Error('BOTS_KMS_MASTER_KEY is required in prod');
    c.kmsMasterKey = crypto.randomBytes(32).toString('base64'); // dev only, ephemeral
  }
  if (!c.entitlementSecret) {
    if (c.prod) throw new Error('BOTS_ENTITLEMENT_SECRET is required in prod');
    c.entitlementSecret = crypto.randomBytes(32).toString('hex');
  }
  if (c.prod && c.paypalEnv === 'stub') {
    throw new Error('PAYPAL_ENV=stub is not allowed in prod');
  }
  if (c.prod && c.dubEnabled && !c.dubApiKey) {
    throw new Error('DUB_ENABLED=1 requires DUB_API_KEY');
  }
  return c;
}

// Plans that are actually offerable = those whose PayPal plan id is configured. In stub/dev
// all are offerable so the full flow is testable without live PayPal plans.
export function offerablePlanIds(c = config) {
  const configured = c.paypalEnv === 'stub' || !c.prod;
  const stub = (v, s) => (configured ? (v || s) : v);
  return {
    starter: {
      monthly: stub(c.paypalPlanStarterMonthly, 'P-STARTER-M-STUB'),
      yearly: stub(c.paypalPlanStarterYearly, 'P-STARTER-Y-STUB'),
      affMonthly: stub(c.paypalPlanStarterMonthlyAff, 'P-STARTER-M-AFF-STUB'),
      affYearly: stub(c.paypalPlanStarterYearlyAff, 'P-STARTER-Y-AFF-STUB'),
    },
    pro: {
      monthly: stub(c.paypalPlanProMonthly, 'P-PRO-M-STUB'),
      yearly: stub(c.paypalPlanProYearly, 'P-PRO-Y-STUB'),
      affMonthly: stub(c.paypalPlanProMonthlyAff, 'P-PRO-M-AFF-STUB'),
      affYearly: stub(c.paypalPlanProYearlyAff, 'P-PRO-Y-AFF-STUB'),
      trial: stub(c.paypalPlanProTrial, 'P-PRO-TRIAL-STUB'),
    },
  };
}
