// A tiny durable job queue backed by the Store. The worker drains it; the web API enqueues
// side-effectful jobs (e.g. cancel-all on kill) so they survive a restart and run exactly
// once. In-process scheduling of per-bot steps is done by the worker's timer, not the queue.
import { randomToken, safeNow } from '../crypto.js';

export class Queue {
  constructor(store, now = safeNow) { this.store = store; this.now = now; }

  async enqueue(type, payload, { dedupeKey } = {}) {
    if (dedupeKey) {
      const existing = this.store.find('jobs', (j) => j.dedupeKey === dedupeKey && j.status === 'pending');
      if (existing) return existing.id;
    }
    const id = `job_${randomToken(8)}`;
    await this.store.put('jobs', id, { id, type, payload, status: 'pending', dedupeKey: dedupeKey || null, enqueuedAt: this.now(), attempts: 0 });
    return id;
  }

  pending() { return this.store.filter('jobs', (j) => j.status === 'pending').sort((a, b) => a.enqueuedAt - b.enqueuedAt); }

  async claim(id) { await this.store.update('jobs', id, (j) => (j ? { ...j, status: 'running', attempts: (j.attempts || 0) + 1, startedAt: this.now() } : j)); }
  async done(id) { await this.store.update('jobs', id, (j) => (j ? { ...j, status: 'done', finishedAt: this.now() } : j)); }
  async fail(id, err) { await this.store.update('jobs', id, (j) => (j ? { ...j, status: (j.attempts || 0) >= 5 ? 'dead' : 'pending', lastError: String(err).slice(0, 300) } : j)); }
}
