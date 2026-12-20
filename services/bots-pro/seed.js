// Seed script: creates the plan reference, a demo user (keyed by a fake Blockle account id),
// a paper-mode grid bot, and a free entitlement — so a fresh dev install has something to
// look at. Affiliates are NOT seeded here (they live in Dub Partners). Idempotent.
import { Store } from './src/store.js';
import { config, resolveSecrets } from './src/config.js';
import { PLANS } from './src/plans.js';
import { randomToken } from './src/crypto.js';

const cfg = resolveSecrets({ ...config });
const store = new Store(cfg.dataDir);
const now = Date.now();

const DEMO_UID = 'demoacct01';
if (!store.get('users', DEMO_UID)) {
  await store.put('users', DEMO_UID, { id: DEMO_UID, email: 'demo@blockle.org', username: 'demo', role: 'user', plan: 'free', refCode: null, createdAt: now, flags: ['seed'] });
}
await store.put('entitlements', DEMO_UID, { uid: DEMO_UID, plan: 'free', status: 'none', expiry: null, updatedAt: now });

const DEMO_BOT = 'bot_demoGRID';
if (!store.get('bots', DEMO_BOT)) {
  await store.put('bots', DEMO_BOT, {
    id: DEMO_BOT, uid: DEMO_UID, type: 'grid', exchange: 'binance', connectionId: null, mode: 'paper',
    config: { symbol: 'BTC/USDT', lower: 58000, upper: 62000, gridCount: 6, quotePerGrid: 100, mode: 'arithmetic', paperQuote: 10000 },
    guards: { maxOpenOrders: 20, dailyLossLimit: 500, maxAllocation: 5000 },
    state: { running: true, paused: false }, createdAt: now,
  });
}

await store.drain();
console.log('Seeded Bots Pro demo data into', cfg.dataDir);
console.log('\nPlans:');
for (const p of Object.values(PLANS)) {
  console.log(`  ${p.name.padEnd(8)} $${p.priceMonthly}/mo · live:${p.maxLiveBots} · exchanges:${p.maxExchanges === Infinity ? '∞' : p.maxExchanges} · types:${p.botTypes.join('/')}`);
}
console.log('\nDemo user:', DEMO_UID, '(free plan)  Demo bot:', DEMO_BOT, '(paper grid, running)');
console.log('Affiliates: configured in the Dub dashboard, not seeded here.');
