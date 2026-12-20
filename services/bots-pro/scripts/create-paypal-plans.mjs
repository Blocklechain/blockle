#!/usr/bin/env node
// Create the Blockle Bots Pro PayPal product + subscription plans, including the Pro plan
// with a 7-day $0 FREE-TRIAL lead-in cycle. Idempotent-ish: it always creates fresh plans
// and prints the ids to paste into the service env — PayPal plans are immutable once used,
// so "editing" a plan means creating a new one and repointing the env var.
//
// Usage:
//   PAYPAL_ENV=sandbox PAYPAL_CLIENT_ID=... PAYPAL_SECRET=... \
//     node scripts/create-paypal-plans.mjs            # all 5 plans (4 standard + Pro trial)
//   ... node scripts/create-paypal-plans.mjs --trial-only   # just the Pro free-trial plan
//
// Prices + trial length come from the service's own source of truth so the dashboard and the
// billing UI never drift: PLANS (src/plans.js) and BOTS_TRIAL_DAYS (default 7).
import { PLANS } from '../src/plans.js';

const ENV = process.env.PAYPAL_ENV || 'sandbox';
const BASE = ENV === 'live' ? 'https://api-m.paypal.com' : 'https://api-m.sandbox.paypal.com';
const CID = process.env.PAYPAL_CLIENT_ID || '';
const SECRET = process.env.PAYPAL_SECRET || process.env.PAYPAL_CLIENT_SECRET || '';
const TRIAL_DAYS = +(process.env.BOTS_TRIAL_DAYS || 7);
const CURRENCY = process.env.PAYPAL_CURRENCY || 'USD';
const trialOnly = process.argv.includes('--trial-only');

if (ENV === 'stub' || !CID || !SECRET) {
  console.error('Set PAYPAL_ENV=sandbox|live, PAYPAL_CLIENT_ID and PAYPAL_SECRET. (stub is not a real PayPal env.)');
  process.exit(2);
}

async function token() {
  const r = await fetch(`${BASE}/v1/oauth2/token`, {
    method: 'POST',
    headers: {
      Authorization: 'Basic ' + Buffer.from(`${CID}:${SECRET}`).toString('base64'),
      'Content-Type': 'application/x-www-form-urlencoded',
    },
    body: 'grant_type=client_credentials',
  });
  if (!r.ok) throw new Error(`oauth ${r.status}: ${await r.text()}`);
  return (await r.json()).access_token;
}

async function api(tok, method, path, body) {
  const r = await fetch(`${BASE}${path}`, {
    method,
    headers: { Authorization: `Bearer ${tok}`, 'Content-Type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${method} ${path} ${r.status}: ${text}`);
  return text ? JSON.parse(text) : {};
}

function regularCycle(intervalUnit, amount, seq) {
  return {
    frequency: { interval_unit: intervalUnit, interval_count: 1 },
    tenure_type: 'REGULAR',
    sequence: seq,
    total_cycles: 0, // infinite
    pricing_scheme: { fixed_price: { value: String(amount), currency_code: CURRENCY } },
  };
}

function trialCycle(days, seq) {
  return {
    frequency: { interval_unit: 'DAY', interval_count: days },
    tenure_type: 'TRIAL',
    sequence: seq,
    total_cycles: 1,
    pricing_scheme: { fixed_price: { value: '0', currency_code: CURRENCY } },
  };
}

const paymentPreferences = {
  auto_bill_outstanding: true,
  setup_fee: { value: '0', currency_code: CURRENCY },
  setup_fee_failure_action: 'CONTINUE',
  payment_failure_threshold: 2,
};

async function createPlan(tok, productId, name, description, billingCycles) {
  const plan = await api(tok, 'POST', '/v1/billing/plans', {
    product_id: productId,
    name,
    description,
    status: 'ACTIVE',
    billing_cycles: billingCycles,
    payment_preferences: paymentPreferences,
  });
  return plan.id;
}

(async () => {
  const tok = await token();
  // Reuse an existing product (so the trial plan sits beside the live Starter/Pro plans in
  // the same catalog) when PAYPAL_PRODUCT_ID is given; otherwise create one.
  let productId = process.env.PAYPAL_PRODUCT_ID;
  if (productId) {
    console.error(`product: ${productId} (reusing)`);
  } else {
    const product = await api(tok, 'POST', '/v1/catalogs/products', {
      name: 'Blockle Bots Pro',
      description: 'Automated crypto trading bots (subscription).',
      type: 'SERVICE',
      category: 'SOFTWARE',
    });
    productId = product.id;
    console.error(`product: ${productId} (created)`);
  }

  const out = {};
  const pro = PLANS.pro, st = PLANS.starter;

  // The headline: Pro monthly with a 7-day $0 free trial, then $pro/mo.
  out.PAYPAL_PLAN_PRO_TRIAL = await createPlan(
    tok, productId,
    `Pro — ${TRIAL_DAYS}-day free trial`,
    `${TRIAL_DAYS}-day free trial, then $${pro.priceMonthly}/mo.`,
    [trialCycle(TRIAL_DAYS, 1), regularCycle('MONTH', pro.priceMonthly, 2)],
  );
  console.error(`Pro trial plan: ${out.PAYPAL_PLAN_PRO_TRIAL}`);

  if (!trialOnly) {
    out.PAYPAL_PLAN_PRO_MONTHLY = await createPlan(tok, productId, 'Pro — monthly', `$${pro.priceMonthly}/mo`, [regularCycle('MONTH', pro.priceMonthly, 1)]);
    out.PAYPAL_PLAN_PRO_YEARLY = await createPlan(tok, productId, 'Pro — yearly', `$${pro.priceYearly}/yr`, [regularCycle('YEAR', pro.priceYearly, 1)]);
    out.PAYPAL_PLAN_STARTER_MONTHLY = await createPlan(tok, productId, 'Starter — monthly', `$${st.priceMonthly}/mo`, [regularCycle('MONTH', st.priceMonthly, 1)]);
    out.PAYPAL_PLAN_STARTER_YEARLY = await createPlan(tok, productId, 'Starter — yearly', `$${st.priceYearly}/yr`, [regularCycle('YEAR', st.priceYearly, 1)]);
  }

  console.log(`\n# Paste into the Bots Pro env (PAYPAL_ENV=${ENV}):`);
  for (const [k, v] of Object.entries(out)) console.log(`${k}=${v}`);
})().catch((e) => { console.error(String(e.message || e)); process.exit(1); });
