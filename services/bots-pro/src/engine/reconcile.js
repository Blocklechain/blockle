// Reconciliation: on worker startup and on a schedule, re-sync each live bot's open orders
// against the exchange so a missed fill or an out-of-band cancel is corrected. Also the
// source of the "reconciliation drift" metric. Paper bots need no exchange reconcile.
import { openOrdersFor } from './engine.js';

export async function reconcileBot(bot, { store, adapter, now = () => Date.now() }) {
  if (bot.mode !== 'live') return { drift: 0 };
  const open = openOrdersFor(store, bot.id);
  let drift = 0;
  for (const o of open) {
    if (!o.exchOrderId) continue;
    let st;
    try { st = await adapter.orderStatus(o.exchOrderId, o.symbol); } catch { continue; }
    if (!st) continue;
    if (st.status && st.status !== o.status) {
      drift++;
      await store.update('orders', o.id, (x) => ({ ...x, status: st.status, filled: st.filled ?? x.filled }));
      if ((st.status === 'closed' || (st.filled || 0) > (o.filled || 0))) {
        const addFilled = (st.filled || 0) - (o.filled || 0);
        if (addFilled > 0) {
          const id = `${o.id}:rec:${now()}`;
          await store.put('fills', id, { id, orderId: o.id, botId: bot.id, uid: bot.uid, price: st.price || o.price, amount: addFilled, fee: 0, side: o.side, at: now(), reconciled: true });
        }
      }
    }
  }
  return { drift };
}
