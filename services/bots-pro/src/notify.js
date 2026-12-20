// Notifications: email + in-app + an outbound event webhook so the mobile app can mirror
// events as push. Secrets are redacted; this module never receives an API secret. Transport
// 'stub' records to the store (dev/tests). In-app notifications live in the `notifications`
// collection, read by the dashboard.
import crypto from 'node:crypto';
import { randomToken, safeNow } from './crypto.js';

const TEMPLATES = {
  key_connected: (d) => ['Exchange connected', `Your ${d.exchange} API key is connected and validated.`],
  key_failing: (d) => ['Exchange key failing', `We're getting auth errors from ${d.exchange}. Your bots on it are paused. Re-connect the key.`],
  bot_started: (d) => ['Bot started', `Bot ${d.botId} is running (${d.mode}).`],
  bot_paused: (d) => ['Bot paused', `Bot ${d.botId} was paused.`],
  bot_stopped: (d) => ['Bot stopped', `Bot ${d.botId} was stopped.`],
  stop_loss_hit: (d) => ['Stop-loss hit', `Bot ${d.botId} hit its stop-loss and was paused; open orders were cancelled.`],
  take_profit_hit: (d) => ['Take-profit hit', `Bot ${d.botId} hit its take-profit target and was paused; open orders were cancelled.`],
  trailing_stop_hit: (d) => ['Trailing stop hit', `Bot ${d.botId} hit its trailing stop and was paused; open orders were cancelled.`],
  circuit_breaker_hit: (d) => ['Circuit breaker tripped', `Bot ${d.botId} hit its max-drawdown circuit breaker and was paused.`],
  daily_loss_hit: (d) => ['Daily loss limit hit', `Bot ${d.botId} hit its daily loss limit and was paused.`],
  plan_granted: (d) => ['Plan updated', `Your plan is now ${d.plan}.`],
  fill: (d) => ['Order filled', `${d.side} ${d.amount} ${d.symbol} @ ${d.price} on ${d.exchange || 'paper'}.`],
  payment_completed: (d) => ['Payment received', `We received your ${d.currency?.toUpperCase?.() || ''} ${d.amount} subscription payment.`],
  payment_failed: () => ['Payment failed', `A subscription payment failed. Update your payment method to keep Bots Pro active.`],
  subscription_active: (d) => ['Subscription active', `Your ${d.plan} plan is active.`],
  subscription_ending: (d) => ['Subscription ending', `Your plan lapsed. You have a ${d.graceDays}-day grace period; new positions are paused and open orders will be cancelled after it. Holdings are never sold automatically.`],
};

export class Notify {
  constructor({ store, config, mailImpl = null, fetchImpl = globalThis.fetch, now = safeNow }) {
    this.store = store; this.config = config; this.mail = mailImpl; this.fetch = fetchImpl; this.now = now;
  }

  async send(uid, type, data = {}) {
    const tpl = TEMPLATES[type];
    const [subject, body] = tpl ? tpl(data) : [type, JSON.stringify(data)];
    const id = `n_${randomToken(8)}`;
    const rec = { id, uid, type, subject, body, read: false, at: this.now() };
    await this.store.put('notifications', id, rec);

    // email (stub transport just records; real transport would send via SMTP)
    if (this.config.mailTransport !== 'stub' && this.mail) {
      try { await this.mail({ to: uid, from: this.config.mailFrom, subject, body }); } catch { /* non-fatal */ }
    }
    // outbound event webhook (mobile push bridge), signed.
    if (this.config.eventWebhookUrl) {
      const payload = JSON.stringify({ uid, type, subject, body, at: rec.at });
      const sig = crypto.createHmac('sha256', this.config.eventWebhookSecret || '').update(payload).digest('hex');
      try { await this.fetch(this.config.eventWebhookUrl, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Bots-Signature': sig }, body: payload }); } catch { /* non-fatal */ }
    }
    // per-user alert channels (Pro): Discord / Telegram / generic webhook. Non-fatal.
    const prefs = this.store.get('notify_prefs', uid);
    if (prefs) await this._channels(prefs, subject, body, { uid, type, at: rec.at }).catch(() => {});
    return rec;
  }

  async _channels(prefs, subject, body, meta) {
    const text = `${subject}\n${body}`;
    const jobs = [];
    if (prefs.discordWebhook) jobs.push(this.fetch(prefs.discordWebhook, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ content: `**${subject}**\n${body}` }) }));
    if (prefs.telegramToken && prefs.telegramChatId) jobs.push(this.fetch(`https://api.telegram.org/bot${prefs.telegramToken}/sendMessage`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ chat_id: prefs.telegramChatId, text }) }));
    if (prefs.webhookUrl) jobs.push(this.fetch(prefs.webhookUrl, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ ...meta, subject, body }) }));
    await Promise.allSettled(jobs);
  }

  list(uid, { unreadOnly = false } = {}) {
    return this.store.filter('notifications', (n) => n.uid === uid && (!unreadOnly || !n.read)).sort((a, b) => b.at - a.at);
  }
  async markRead(uid, id) { await this.store.update('notifications', id, (n) => (n && n.uid === uid ? { ...n, read: true } : n)); }
}
