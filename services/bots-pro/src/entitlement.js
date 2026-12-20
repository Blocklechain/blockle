// Entitlement = the single source of truth for what a user may do, derived ONLY from
// webhook-driven subscription state (never from a client redirect). Folds the 3-day grace
// window into an effective plan. Also signs the service-to-service entitlement token that
// the main Blockle backend / mobile apps read via GET /api/v1/entitlement/{id}.
import { signToken, verifyToken, safeNow } from './crypto.js';

// status values on a subscription: 'active' | 'grace' | 'lapsed' | 'cancelled' | 'none'
export function effectiveEntitlement(entRow, now = safeNow()) {
  if (!entRow) return { plan: 'free', status: 'none', expiry: null, canOpenNew: false, inGrace: false };
  const { plan, status, expiry, graceUntil } = entRow;
  // `trial` = in the $0 free-trial window (a card is on file; the first charge clears it).
  // Feature access is identical to paid Pro; the flag only drives UI copy ("N days left").
  if (status === 'active') return { plan, status: 'active', expiry: expiry || null, trial: !!entRow.trial, canOpenNew: true, inGrace: false };
  // Lapsed but within grace: keep the plan's feature set, but stop opening NEW positions.
  if ((status === 'grace' || status === 'lapsed') && graceUntil && now < graceUntil) {
    return { plan, status: 'grace', expiry: expiry || null, graceUntil, canOpenNew: false, inGrace: true };
  }
  // Grace expired (or cancelled/none) -> free.
  return { plan: 'free', status: status === 'cancelled' ? 'cancelled' : 'lapsed', expiry: expiry || null, canOpenNew: false, inGrace: false };
}

// The public (service-to-service) view — no secrets, no exchange data.
export function entitlementView(uid, entRow, now = safeNow()) {
  const e = effectiveEntitlement(entRow, now);
  return { blockleAccountId: uid, plan: e.plan, status: e.status, expiry: e.expiry || null, inGrace: e.inGrace, asOf: now };
}

export function signEntitlement(view, config) {
  return signToken({ ent: view }, config.entitlementSecret, config.entitlementTokenTtlMs);
}
export function verifyEntitlement(token, config) {
  const body = verifyToken(token, config.entitlementSecret);
  return body ? body.ent : null;
}
