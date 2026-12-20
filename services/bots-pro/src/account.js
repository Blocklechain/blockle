// AccountClient — the ONE shared dependency. Validates a Blockle session server-side via the
// account service's auth interface (GET /account/api/me), forwarding the inbound blk_sess
// cookie. Never imports main-app code; never touches its database. `fetchImpl` is injectable
// for tests (and to fault-inject "account service unreachable").
//
// Distinguishes two failure modes that the SSO/session logic depends on:
//   - { ok:false, reason:'unauthenticated' }  -> the session is invalid/expired (end our session)
//   - { ok:false, reason:'unreachable' }       -> the account service is down (keep running bots)

export const BLOCKLE_SESSION_COOKIE = 'blk_sess';

export class AccountClient {
  constructor(config, fetchImpl = globalThis.fetch) {
    this.config = config;
    this.fetch = fetchImpl;
  }

  // Resolve the inbound request's shared Blockle cookie to an identity.
  async whoamiFromCookie(blkSessValue) {
    if (!blkSessValue) return { ok: false, reason: 'unauthenticated' };
    return this.whoami(`${BLOCKLE_SESSION_COOKIE}=${blkSessValue}`);
  }

  async whoami(cookieHeader) {
    const url = `${this.config.accountApiBase}/account/api/me`;
    let resp;
    try {
      resp = await this.fetch(url, {
        method: 'GET',
        headers: { Accept: 'application/json', Cookie: cookieHeader, 'X-Blockle-Client': 'bots-pro' },
        redirect: 'manual',
      });
    } catch {
      return { ok: false, reason: 'unreachable' };
    }
    if (resp.status === 401 || resp.status === 403) return { ok: false, reason: 'unauthenticated' };
    if (!resp.ok) return { ok: false, reason: 'unreachable', status: resp.status };
    let body;
    try { body = await resp.json(); } catch { return { ok: false, reason: 'unreachable' }; }
    const u = body && body.user;
    if (!u || !u.id) return { ok: false, reason: 'unauthenticated' };
    return {
      ok: true,
      user: {
        id: String(u.id), email: u.email || null, username: u.username || null,
        verified: !!u.verified, role: u.role || 'user', totpEnabled: !!u.totpEnabled,
        sub: u.sub || null,
      },
    };
  }

  // Step-up: confirm the live Blockle session is still valid AND the account has 2FA, for
  // sensitive actions (add/delete exchange key, change payout). We don't re-implement TOTP;
  // the account app owns the second factor. Returns {ok} / {ok:false, reason, needs2fa}.
  async stepUp(blkSessValue) {
    const who = await this.whoamiFromCookie(blkSessValue);
    if (!who.ok) return who;
    if (!who.user.totpEnabled) return { ok: false, reason: 'twofactor_required', needs2fa: true, user: who.user };
    return { ok: true, user: who.user };
  }

  // Build the login redirect that returns the user to Bots Pro after auth. The main app's
  // login honors a same-origin ?next=, so we point next at the additive /account/sso/continue
  // bounce route, which validates `to` as first-party and 302s back to our callback.
  loginRedirect(callbackUrl) {
    const to = encodeURIComponent(callbackUrl);
    const next = encodeURIComponent(`/account/sso/continue?to=${to}`);
    return `${this.config.accountOrigin}/account/login?next=${next}`;
  }

  registerRedirect(callbackUrl) {
    const to = encodeURIComponent(callbackUrl);
    const next = encodeURIComponent(`/account/sso/continue?to=${to}`);
    return `${this.config.accountOrigin}/account/register?next=${next}`;
  }
}
