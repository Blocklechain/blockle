// Blockle Bots Pro portal — own vanilla ES-module bundle (zero deps, baked in). Talks to the
// JSON API with the bp_sess cookie + CSRF. Tabbed views, progress graphs (inline SVG), and a
// stats-dense dashboard. No earnings language anywhere.
const $ = (s, r = document) => r.querySelector(s);
const el = (t, p = {}, kids = []) => { const e = document.createElement(t); for (const k in p) { if (k === 'class') e.className = p[k]; else if (k === 'html') e.innerHTML = p[k]; else if (k.startsWith('on')) e[k] = p[k]; else if (p[k] != null) e.setAttribute(k, p[k]); } for (const c of [].concat(kids)) if (c != null) e.append(c.nodeType ? c : document.createTextNode(String(c))); return e; };
const fmt = (n, d = 2) => (n == null || !isFinite(n) ? '—' : Number(n).toLocaleString(undefined, { maximumFractionDigits: d }));
const money = (n, d = 2) => (n == null || !isFinite(n) ? '—' : (n < 0 ? '-$' : '$') + Math.abs(n).toLocaleString(undefined, { minimumFractionDigits: d, maximumFractionDigits: d }));
const pct = (n, d = 1) => (n == null || !isFinite(n) ? '—' : (n * 100).toFixed(d) + '%');
const signed = (n) => (n == null || !isFinite(n) ? '—' : (n >= 0 ? '+' : '') + money(n));
const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);
const fmtVol = (n) => (n == null ? '' : n >= 1e9 ? (n / 1e9).toFixed(1) + 'B' : n >= 1e6 ? (n / 1e6).toFixed(1) + 'M' : n >= 1e3 ? (n / 1e3).toFixed(0) + 'K' : String(Math.round(n)));
const ago = (t) => { const s = (Date.now() - t) / 1000; if (s < 60) return 'just now'; if (s < 3600) return Math.floor(s / 60) + 'm ago'; if (s < 86400) return Math.floor(s / 3600) + 'h ago'; return Math.floor(s / 86400) + 'd ago'; };
let CSRF = '', ME = null;

async function api(method, path, body) {
  const r = await fetch(path, { method, credentials: 'include', headers: { 'Content-Type': 'application/json', ...(method !== 'GET' ? { 'X-CSRF-Token': CSRF } : {}) }, body: body ? JSON.stringify(body) : undefined });
  let data = {}; try { data = await r.json(); } catch {}
  return { status: r.status, data };
}

function toast(msg, kind = '') { const t = el('div', { class: 'toast ' + kind }, msg); const box = $('#toasts') || document.body.appendChild(el('div', { id: 'toasts' })); box.append(t); setTimeout(() => t.classList.add('in'), 10); setTimeout(() => { t.classList.remove('in'); setTimeout(() => t.remove(), 300); }, 3200); }

async function boot() {
  const me = await api('GET', '/auth/me');
  if (!me.data.authenticated) { location.href = me.data.loginUrl || '/auth/start'; return null; }
  CSRF = me.data.csrf; ME = me.data;
  const ent = ME.entitlement;
  const chip = $('#plan-chip'); if (chip) { chip.textContent = cap(ent.plan); chip.className = 'chip' + (ent.plan === 'pro' ? ' pro' : ent.plan === 'starter' ? ' starter' : '') + (ent.inGrace ? ' grace' : ''); }
  const acct = $('#acct'); if (acct) acct.textContent = (ME.user.username || ME.user.email || '?')[0].toUpperCase();
  const so = $('#signout'); if (so) so.onclick = async () => { await api('POST', '/auth/signout'); location.href = '/'; };
  const ka = $('#kill-all'); if (ka) ka.onclick = async () => { if (confirm('Kill ALL your bots and cancel every open order? Holdings are never sold.')) { await api('POST', '/bots/api/kill-all'); toast('Kill-all queued.', 'warn'); setTimeout(() => location.reload(), 700); } };
  const mb = $('#menu-btn'); if (mb) mb.onclick = () => document.body.classList.toggle('nav-open');
  if (ME.user.role !== 'admin') { const a = document.querySelector('[data-nav="admin"]'); if (a) a.remove(); }
  wireNotifications();
  return me.data;
}

function wireNotifications() {
  const btn = $('#notif-btn'), panel = $('#notif-panel'), badge = $('#notif-badge');
  if (!btn || !panel) return;
  async function load() {
    const r = await api('GET', '/bots/api/notifications'); const list = r.data.notifications || []; const unread = r.data.unread || 0;
    if (badge) { if (unread) { badge.hidden = false; badge.textContent = unread > 9 ? '9+' : String(unread); } else badge.hidden = true; }
    panel.innerHTML = '';
    panel.append(el('div', { class: 'np-head' }, [el('b', {}, 'Notifications'), el('button', { class: 'linkbtn', onclick: async () => { await api('POST', '/bots/api/notifications/read-all'); load(); } }, 'Mark all read')]));
    if (!list.length) panel.append(el('div', { class: 'np-empty' }, 'No notifications yet.'));
    list.slice(0, 20).forEach((n) => panel.append(el('div', { class: 'np-item' + (n.read ? '' : ' unread') }, [el('div', { class: 'np-sub' }, n.subject), el('div', { class: 'np-body' }, n.body), el('div', { class: 'np-time' }, ago(n.at))])));
  }
  btn.onclick = (e) => { e.stopPropagation(); panel.hidden = !panel.hidden; if (!panel.hidden) load(); };
  document.addEventListener('click', (e) => { if (!panel.hidden && !panel.contains(e.target) && !btn.contains(e.target)) panel.hidden = true; });
  load();
}
const field = (label, input) => el('div', { class: 'field' }, [el('label', {}, label), input]);

function setTitle(t) { const e = $('#tb-title'); if (e) e.textContent = t; }

// ---------- primitives ----------
function stat(k, n, { sub, tone, big } = {}) {
  const cls = 'n' + (tone === 'pos' ? ' pos' : tone === 'neg' ? ' neg' : '') + (big ? ' big' : '');
  return el('div', { class: 'stat' }, [el('div', { class: 'k' }, k), el('div', { class: cls }, n), sub ? el('div', { class: 'sub' }, sub) : null]);
}
function tabs(defs, initial) {
  let active = initial || defs[0].id;
  const bar = el('div', { class: 'tabbar' });
  const panel = el('div', { class: 'tabpanel' });
  const draw = () => { panel.innerHTML = ''; const d = defs.find((x) => x.id === active); bar.querySelectorAll('.tab').forEach((t) => t.classList.toggle('on', t.dataset.id === active)); d && d.render(panel); };
  defs.forEach((d) => bar.append(el('button', { class: 'tab', 'data-id': d.id, onclick: () => { active = d.id; draw(); } }, d.label)));
  const wrap = el('div', {}, [bar, panel]); draw(); return wrap;
}

// inline SVG graphs (theme-aware via CSS vars)
function sparkline(points, { w = 640, h = 140, color = 'var(--accent)' } = {}) {
  if (!points || points.length < 2) return `<div class="chart empty-chart">Not enough data yet — run a bot to build your curve.</div>`;
  const xs = points.map((p) => p.x), ys = points.map((p) => p.y);
  const minX = Math.min(...xs), maxX = Math.max(...xs), minY = Math.min(...ys), maxY = Math.max(...ys);
  const pad = 10, iw = w - pad * 2, ih = h - pad * 2;
  const sx = (x) => pad + (maxX === minX ? iw / 2 : ((x - minX) / (maxX - minX)) * iw);
  const sy = (y) => pad + (maxY === minY ? ih / 2 : ih - ((y - minY) / (maxY - minY)) * ih);
  const d = points.map((p, i) => (i ? 'L' : 'M') + sx(p.x).toFixed(1) + ',' + sy(p.y).toFixed(1)).join(' ');
  const zeroY = (minY < 0 && maxY > 0) ? sy(0) : null;
  const area = `${d} L${sx(maxX).toFixed(1)},${(h - pad).toFixed(1)} L${sx(minX).toFixed(1)},${(h - pad).toFixed(1)} Z`;
  return `<svg class="chart" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none" role="img">
    <defs><linearGradient id="g1" x1="0" x2="0" y1="0" y2="1"><stop offset="0" stop-color="${color}" stop-opacity=".28"/><stop offset="1" stop-color="${color}" stop-opacity="0"/></linearGradient></defs>
    ${zeroY != null ? `<line x1="${pad}" x2="${w - pad}" y1="${zeroY.toFixed(1)}" y2="${zeroY.toFixed(1)}" class="axis0"/>` : ''}
    <path d="${area}" fill="url(#g1)"/><path d="${d}" fill="none" stroke="${color}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>
    <circle cx="${sx(xs[xs.length - 1]).toFixed(1)}" cy="${sy(ys[ys.length - 1]).toFixed(1)}" r="3.5" fill="${color}"/>
  </svg>`;
}
function bars(values, { w = 640, h = 130 } = {}) {
  if (!values || !values.length) return `<div class="chart empty-chart">No activity yet.</div>`;
  const max = Math.max(1, ...values.map((v) => v.v));
  const n = values.length, gap = 2, bw = (w / n) - gap;
  let out = '';
  values.forEach((v, i) => { const bh = (v.v / max) * (h - 16); const x = i * (w / n); out += `<rect x="${x.toFixed(1)}" y="${(h - bh).toFixed(1)}" width="${bw.toFixed(1)}" height="${bh.toFixed(1)}" rx="2" class="bar"><title>${v.label}: ${v.v}</title></rect>`; });
  return `<svg class="chart" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none" role="img">${out}</svg>`;
}
function donut(segments, { size = 150 } = {}) {
  const total = segments.reduce((s, x) => s + x.v, 0);
  if (!total) return `<div class="chart empty-chart">No allocation yet.</div>`;
  const cx = size / 2, cy = size / 2, r = size / 2 - 10, C = 2 * Math.PI * r;
  const COLORS = ['var(--accent)', 'var(--accent2)', '#ffcf5c', '#ff8f6b', '#5cc8ff', '#b06bff', '#6bffb0'];
  let off = 0, out = '';
  segments.forEach((s, i) => { const frac = s.v / total; const len = frac * C; out += `<circle cx="${cx}" cy="${cy}" r="${r}" fill="none" stroke="${COLORS[i % COLORS.length]}" stroke-width="14" stroke-dasharray="${len.toFixed(2)} ${(C - len).toFixed(2)}" stroke-dashoffset="${(-off).toFixed(2)}" transform="rotate(-90 ${cx} ${cy})"><title>${s.label}: ${(frac * 100).toFixed(0)}%</title></circle>`; off += len; });
  return `<svg class="chart donut" viewBox="0 0 ${size} ${size}" width="${size}" height="${size}">${out}<text x="${cx}" y="${cy}" class="donut-c" text-anchor="middle" dominant-baseline="central">${segments.length}</text></svg>`;
}
function progressRow(label, value, max, { tone, right } = {}) {
  const w = max > 0 ? Math.max(2, Math.min(100, (Math.abs(value) / max) * 100)) : 0;
  return el('div', { class: 'prog' }, [
    el('div', { class: 'prog-top' }, [el('span', {}, label), el('span', { class: 'prog-val ' + (tone || '') }, right)]),
    el('div', { class: 'prog-track' }, [el('div', { class: 'prog-fill ' + (tone || '') })]),
  ]);
}

// ---------- dashboard (tabs + progress graphs) ----------
async function viewDashboard(root) {
  setTitle('Dashboard');
  root.innerHTML = '<div class="loading">Loading analytics…</div>';
  const [statsR, botsR] = await Promise.all([api('GET', '/bots/api/stats'), api('GET', '/bots/api/bots')]);
  const S = statsR.data || {}; const T = S.totals || {}; const bots = (botsR.data.bots) || [];
  const ent = ME.entitlement;
  root.innerHTML = '';

  if (ent.inGrace) root.append(el('div', { class: 'banner warn' }, `Your subscription lapsed — ${Math.max(0, Math.ceil((ent.graceUntil - Date.now()) / 86400000))} day(s) of grace left. New positions are paused; open orders are cancelled when grace ends. Holdings are never sold automatically.`));
  else if (ent.plan === 'free') root.append(el('div', { class: 'banner' }, ['Free plan — paper trading only. ', el('a', { href: '/app/billing' }, 'Upgrade'), ' to run live bots on real exchanges.']));

  // headline stat tiles — PAPER and LIVE kept separate (equity only applies to paper)
  const P = S.paper || {}; const L = S.live || {};
  const grp = (title, badge) => el('div', { class: 'statgroup-h' }, [el('span', { class: 'sg-title' }, title), badge]);
  const paperTone = P.pnl > 0 ? 'pos' : P.pnl < 0 ? 'neg' : '';
  root.append(grp('Paper trading', el('span', { class: 'chip off' }, `${P.bots || 0} bots · ${P.running || 0} running`)));
  root.append(el('div', { class: 'stats' }, [
    stat('Paper P&L', signed(P.pnl), { sub: P.pnlPct != null ? pct(P.pnlPct) + ' return' : 'simulated', tone: paperTone, big: true }),
    stat('Paper equity', money(P.equity), { sub: 'from ' + money(P.startEquity) }),
    stat('Win rate', P.winRate != null ? pct(P.winRate) : '—', { sub: `${P.wins || 0}/${P.trades || 0} trades` }),
    stat('Fills', fmt(P.fills, 0), { sub: money(P.volume) + ' volume' }),
    stat('Open orders', fmt(T.openOrders, 0), { sub: money(P.fees) + ' fees' }),
  ]));
  if ((L.bots || 0) > 0) {
    const liveTone = L.pnl > 0 ? 'pos' : L.pnl < 0 ? 'neg' : '';
    root.append(grp('Live trading', el('span', { class: 'chip live' }, `${L.bots} bots · ${L.running} running`)));
    root.append(el('div', { class: 'stats' }, [
      stat('Live P&L', signed(L.pnl), { sub: 'realized + unrealized', tone: liveTone, big: true }),
      stat('Realized', signed(L.realizedPnl), { tone: L.realizedPnl >= 0 ? 'pos' : 'neg' }),
      stat('Win rate', L.winRate != null ? pct(L.winRate) : '—', { sub: `${L.wins || 0}/${L.trades || 0} trades` }),
      stat('Fills', fmt(L.fills, 0), { sub: money(L.volume) + ' volume' }),
      stat('Live bots', fmt(L.bots, 0), { sub: 'balance held on exchange' }),
    ]));
  }

  root.append(tabs([
    { id: 'overview', label: 'Overview', render: (p) => renderOverview(p, S, bots) },
    { id: 'bots', label: `Bots (${bots.length})`, render: (p) => renderBots(p, S, bots) },
    { id: 'analytics', label: 'Analytics', render: (p) => renderAnalytics(p, S) },
    { id: 'activity', label: 'Activity', render: (p) => renderActivity(p, S) },
  ], (location.hash || '').replace('#', '') || 'overview'));
}

function renderOverview(p, S, bots) {
  const T = S.totals || {};
  const curve = (S.equityCurve || []).map((e, i) => ({ x: e.t || i, y: e.cum }));
  if (curve.length) curve.unshift({ x: curve[0].x - 1, y: 0 });
  p.append(el('div', { class: 'card chart-card' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, 'Realized P&L curve'), el('span', { class: 'chip ghost' }, signed(T.realizedPnl))]),
    el('div', { class: 'chart-wrap', html: sparkline(curve.map((c) => ({ x: c.x, y: c.y })), { color: (T.realizedPnl >= 0 ? 'var(--accent)' : 'var(--danger)') }) }),
  ]));
  const days = (S.fillsByDay || []).map((d) => ({ v: d.count, label: new Date(d.day).toLocaleDateString(undefined, { month: 'short', day: 'numeric' }) }));
  p.append(el('div', { class: 'grid-2' }, [
    el('div', { class: 'card chart-card' }, [el('h3', {}, 'Fills · last 30 days'), el('div', { class: 'chart-wrap', html: bars(days) })]),
    el('div', { class: 'card chart-card' }, [el('h3', {}, 'Allocation by exchange'),
      el('div', { class: 'donut-wrap' }, [
        el('div', { html: donut((S.byExchange || []).map((e) => ({ label: e.key, v: Math.max(e.fills, 1) }))) }),
        el('div', { class: 'legend' }, (S.byExchange || []).slice(0, 7).map((e, i) => el('div', { class: 'leg' }, [el('span', { class: 'dot d' + i }), `${e.key} · ${e.fills}`]))),
      ])]),
  ]));
  // top movers
  const top = (S.perBot || []).slice(0, 5);
  if (top.length) {
    const max = Math.max(1, ...top.map((b) => Math.abs(b.pnl)));
    p.append(el('div', { class: 'card' }, [el('h3', {}, 'Top bots by P&L'),
      ...top.map((b) => { const row = progressRow(`${cap(b.type)} · ${b.symbol}`, b.pnl, max, { tone: b.pnl >= 0 ? 'pos' : 'neg', right: signed(b.pnl) }); const f = row.querySelector('.prog-fill'); f.style.width = Math.max(2, (Math.abs(b.pnl) / max) * 100) + '%'; return row; })]));
  }
}

function renderBots(p, S, bots) {
  // builder (multi-pair) — async (loads the exchange's pairs)
  const slot = el('div', { class: 'card create' }, [el('div', { class: 'loading' }, 'Loading bot builder…')]);
  p.append(slot);
  createBotCard().then((c) => slot.replaceWith(c)).catch(() => slot.replaceWith(el('div', { class: 'card' }, 'Could not load the bot builder.')));

  if (!bots.length) { p.append(el('div', { class: 'empty' }, 'No bots yet. Pick a strategy and one or more pairs above — they start in paper mode so you can watch them risk-free.')); return; }

  const perBot = new Map((S.perBot || []).map((b) => [b.id, b]));
  const live = bots.filter((b) => b.mode === 'live').length;
  const running = bots.filter((b) => b.running && !b.paused && !b.killed).length;
  const totalPnl = (S.perBot || []).reduce((s, b) => s + (b.pnl || 0), 0);

  let filter = 'all';
  const grid = el('div', { class: 'botgrid' });
  const chips = el('div', { class: 'chips-row' });
  const statusOf = (b) => (b.killed ? 'killed' : b.paused ? 'paused' : b.running ? 'running' : 'stopped');
  const matches = (b) => filter === 'all' || (filter === 'running' && statusOf(b) === 'running') || (filter === 'live' && b.mode === 'live') || (filter === 'paper' && b.mode === 'paper');
  function draw() {
    grid.innerHTML = '';
    const rows = bots.filter(matches);
    rows.forEach((b) => grid.append(bigBotCard(b, perBot.get(b.id) || {})));
    if (!rows.length) grid.append(el('div', { class: 'empty' }, 'No bots match this filter.'));
    chips.querySelectorAll('.chip').forEach((c) => c.classList.toggle('on', c.dataset.f === filter));
  }
  [['all', 'All ' + bots.length], ['running', 'Running ' + running], ['live', 'Live ' + live], ['paper', 'Paper ' + (bots.length - live)]]
    .forEach(([f, label]) => chips.append(el('button', { type: 'button', class: 'chip sel', 'data-f': f, onclick: () => { filter = f; draw(); } }, label)));

  p.append(el('div', { class: 'card' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, 'Your bots'), el('span', { class: 'chip ' + (totalPnl >= 0 ? 'ok' : 'grace') }, signed(totalPnl) + ' total P&L')]),
    chips, grid,
  ]));
  draw();
}

function bigBotCard(b, s) {
  const status = b.killed ? 'killed' : b.paused ? 'paused' : b.running ? 'running' : 'stopped';
  const pcls = status === 'running' ? 'ok' : status === 'paused' ? 'paused' : 'off';
  const pnl = s.pnl || 0;
  const metric = (k, v, cls) => el('div', { class: 'bm' }, [el('div', { class: 'bm-k' }, k), el('div', { class: 'bm-v ' + (cls || '') }, v)]);
  const card = el('div', { class: 'card botbig' });
  card.append(
    el('div', { class: 'botbig-h' }, [
      el('div', { class: 'botbig-id' }, [el('div', { class: 'bsym' }, b.symbol || '—'), el('div', { class: 'bstrat' }, (ME.botLabels[b.type] || b.type).split(' —')[0] + ' · ' + (b.exchange || 'paper'))]),
      el('div', { class: 'botbig-pills' }, [el('span', { class: 'pill ' + (b.mode === 'live' ? 'live' : 'off') }, b.mode), el('span', { class: 'pill ' + pcls }, status)]),
    ]),
    el('div', { class: 'bmetrics' }, [
      metric('Net P&L', signed(pnl), pnl > 0 ? 'pos' : pnl < 0 ? 'neg' : ''),
      metric('Win rate', s.winRate != null ? pct(s.winRate) : '—'),
      metric('Fills', fmt(s.fills != null ? s.fills : b.stats.fills, 0)),
      metric('Trades', fmt(s.trades || 0, 0)),
      metric('Position', fmt(b.stats.positionBase, 6)),
      metric('Open orders', fmt(b.stats.openOrders, 0)),
    ]),
    el('div', { class: 'botbig-foot' }, [
      el('button', { onclick: async () => { await api('POST', `/bots/api/bots/${b.id}/${b.paused || !b.running ? 'start' : 'pause'}`); location.reload(); } }, b.paused || !b.running ? '▶ Start' : '⏸ Pause'),
      b.mode === 'paper' ? el('button', { class: 'cta mini', onclick: () => goLive(b) }, 'Go live') : null,
      el('button', { class: 'mini', onclick: async () => { const r = await api('POST', `/bots/api/bots/${b.id}/clone`); if (r.status === 200) { toast('Cloned (paper).', 'ok'); setTimeout(() => location.reload(), 500); } else toast(r.data.error || 'Error', 'warn'); } }, 'Clone'),
      el('button', { class: 'danger mini', onclick: async () => { if (confirm('Remove this bot? Its open orders are cancelled first; holdings are never sold.')) { const r = await api('DELETE', `/bots/api/bots/${b.id}`); if (r.status === 200) { toast('Bot removed.', 'ok'); card.remove(); } else toast(r.data.error || 'Error', 'warn'); } } }, 'Remove'),
    ]),
  );
  return card;
}

function renderAnalytics(p, S) {
  const T = S.totals || {};
  if (ME.plans[ME.entitlement.plan].csvExport) p.append(el('div', { class: 'row', style: 'margin-bottom:6px' }, [el('a', { class: 'ghost', href: '/bots/api/export/fills.csv' }, 'Export fills CSV'), el('a', { class: 'ghost', href: '/bots/api/export/orders.csv' }, 'Export orders CSV')]));
  p.append(el('div', { class: 'stats small' }, [
    stat('Realized', signed(T.realizedPnl), { tone: T.realizedPnl >= 0 ? 'pos' : 'neg' }),
    stat('Unrealized', signed(T.unrealizedPnl), { tone: T.unrealizedPnl >= 0 ? 'pos' : 'neg' }),
    stat('Volume', money(T.volume)),
    stat('Fees', money(T.fees)),
    stat('Trades', fmt(T.trades, 0), { sub: `${T.wins || 0}W / ${T.losses || 0}L` }),
    stat('Avg / trade', T.trades ? signed(T.realizedPnl / T.trades) : '—'),
  ]));
  const byStrat = S.byStrategy || [];
  if (byStrat.length) {
    const max = Math.max(1, ...byStrat.map((x) => x.fills));
    p.append(el('div', { class: 'card' }, [el('h3', {}, 'By strategy'),
      ...byStrat.map((x) => { const row = progressRow(`${cap(x.key)} · ${x.bots} bot${x.bots > 1 ? 's' : ''}`, x.fills, max, { right: `${x.fills} fills · ${signed(x.pnl)}`, tone: x.pnl >= 0 ? 'pos' : 'neg' }); row.querySelector('.prog-fill').style.width = Math.max(2, (x.fills / max) * 100) + '%'; return row; })]));
  }
  const byEx = S.byExchange || [];
  if (byEx.length) {
    const max = Math.max(1, ...byEx.map((x) => x.volume));
    p.append(el('div', { class: 'card' }, [el('h3', {}, 'By exchange'),
      ...byEx.map((x) => { const row = progressRow(x.key, x.volume, max, { right: `${money(x.volume)} · ${x.fills} fills` }); row.querySelector('.prog-fill').style.width = Math.max(2, (x.volume / max) * 100) + '%'; return row; })]));
  }
  if (ME.entitlement.plan === 'pro') p.append(backtestCard());
  else p.append(el('div', { class: 'card upsell' }, [el('h3', {}, 'Backtesting'), el('p', { class: 'muted' }, 'Simulate a strategy over historical candles with fees + slippage before you go live.'), el('a', { class: 'cta', href: '/app/billing' }, 'Upgrade to Pro')]));
}

function renderActivity(p, S) {
  const fills = S.recentFills || [];
  if (!fills.length) { p.append(el('div', { class: 'empty' }, 'No fills yet. Your paper bots record activity here as they trade.')); return; }
  const feed = el('div', { class: 'feed' });
  fills.forEach((f) => feed.append(el('div', { class: 'feed-row' }, [
    el('span', { class: 'fb ' + (f.side === 'buy' ? 'buy' : 'sell') }, f.side),
    el('span', { class: 'mono' }, f.symbol),
    el('span', { class: 'muted' }, cap(f.botType)),
    el('span', { class: 'r num' }, `${fmt(f.amount, 6)} @ ${money(f.price)}`),
    el('span', { class: 'r num' }, money(f.value)),
    el('span', { class: 'r muted sm' }, ago(f.at)),
  ])));
  p.append(el('div', { class: 'card' }, [el('h3', {}, 'Recent fills'), feed]));
}

async function goLive(b) {
  const conns = (await api('GET', '/bots/api/connections')).data.connections || [];
  if (!conns.length) { toast('Connect a trade-only exchange key first.', 'warn'); location.href = '/app/connect'; return; }
  const cid = conns.length === 1 ? conns[0].id : prompt('Connection id:\n' + conns.map((c) => `${c.id} (${c.exchange} ••${c.keyLast4})`).join('\n'), conns[0].id);
  if (!cid) return;
  const r = await api('POST', `/bots/api/bots/${b.id}/go-live`, { connectionId: cid });
  if (r.status !== 200) toast(r.data.error || 'Could not go live.', 'warn'); else { toast('Bot is live.', 'ok'); setTimeout(() => location.reload(), 600); }
}

const MAJORS = ['BTC', 'ETH', 'SOL', 'BNB', 'XRP', 'ADA', 'DOGE', 'AVAX', 'LINK', 'MATIC', 'DOT', 'LTC', 'TRX', 'TON'];

async function createBotCard() {
  const plan = ME.plans[ME.entitlement.plan];
  const types = plan.botTypes;
  const wrap = el('div', { class: 'card create' });

  const [exR, connR, botsR] = await Promise.all([api('GET', '/bots/api/exchanges'), api('GET', '/bots/api/connections'), api('GET', '/bots/api/bots')]);
  const exList = exR.data.exchanges || [];
  const conns = connR.data.connections || [];
  const existing = (botsR.data.bots || []).length;
  const maxBots = plan.maxBots === null || plan.maxBots > 1e6 ? 100 : plan.maxBots;
  const budget = Math.max(1, maxBots - existing);
  const defaultEx = (conns[0] && conns[0].exchange) || (exList.find((e) => e.live) || exList[0] || { id: 'binance' }).id;

  wrap.append(el('div', { class: 'card-h' }, [el('h3', {}, 'New bots'), el('span', { class: 'chip ghost' }, cap(ME.entitlement.plan) + ` · up to ${budget} more`)]));
  wrap.append(el('p', { class: 'muted' }, 'Pick a strategy and one or more pairs — one bot is created per pair, so a strategy can trade across many markets at once. Bots start in paper mode.'));

  const type = el('select', {}, types.map((t) => el('option', { value: t }, ME.botLabels[t] || t)));
  const exSel = el('select', {}, exList.map((e) => el('option', { value: e.id, ...(e.id === defaultEx ? { selected: 'selected' } : {}) }, e.name + (e.live ? '' : ' · paper'))));

  const selected = new Map(); // symbol -> {symbol, volume}
  const selBox = el('div', { class: 'selchips' });
  const selCount = el('span', { class: 'fine' });
  const presetRow = el('div', { class: 'chips-row' });
  const pairSearch = el('input', { placeholder: 'Search pairs…', class: 'search' });
  const pairList = el('div', { class: 'pairlist' });
  const countLbl = el('span', { class: 'fine' });
  let st = { quote: '', q: '', sort: 'volume' }, reachable = true;

  function renderSelected() {
    selBox.innerHTML = '';
    if (!selected.size) selBox.append(el('span', { class: 'muted sm' }, 'No pairs selected yet.'));
    for (const sym of selected.keys()) selBox.append(el('span', { class: 'selchip' }, [sym, el('button', { type: 'button', title: 'Remove', onclick: () => { selected.delete(sym); renderSelected(); paintRows(); } }, '×')]));
    selCount.textContent = `${selected.size} selected${selected.size >= budget ? ` (plan max ${budget})` : ''}`;
  }
  function addSyms(syms) {
    let added = 0, capped = false;
    for (const s of syms) { if (selected.has(s.symbol || s)) continue; if (selected.size >= budget) { capped = true; break; } const sym = s.symbol || s; selected.set(sym, { symbol: sym, volume: s.volume }); added++; }
    renderSelected(); paintRows();
    if (capped) toast(`Reached your plan limit of ${budget} bots.`, 'warn');
    else if (added) toast(`Added ${added} pair${added > 1 ? 's' : ''}.`, 'ok');
  }
  function paintRows() { pairList.querySelectorAll('.pairrow').forEach((r) => r.classList.toggle('on', selected.has(r.dataset.sym))); }

  async function fetchPairs(params) {
    const u = `/bots/api/exchanges/${encodeURIComponent(exSel.value)}/markets?sort=${params.sort || 'volume'}&limit=${params.limit || 500}` + (params.quote ? `&quote=${params.quote}` : '') + (params.q ? `&q=${encodeURIComponent(params.q)}` : '');
    const r = await api('GET', u); return r.data || {};
  }
  let loadToken = 0;
  async function load() {
    const mine = ++loadToken; countLbl.textContent = 'loading pairs…';
    const d = await fetchPairs(st); if (mine !== loadToken) return;
    reachable = d.reachable !== false;
    const pairs = d.pairs || [];
    pairList.innerHTML = '';
    pairs.forEach((p) => pairList.append(el('div', { class: 'pairrow', 'data-sym': p.symbol, onclick: () => { if (selected.has(p.symbol)) selected.delete(p.symbol); else { if (selected.size >= budget) { toast(`Plan max ${budget} bots.`, 'warn'); return; } selected.set(p.symbol, { symbol: p.symbol, volume: p.volume }); } renderSelected(); paintRows(); } }, [
      el('span', { class: 'pr-sym mono' }, p.symbol),
      el('span', { class: 'pr-vol mono' }, p.volume != null ? fmtVol(p.volume) : ''),
    ])));
    if (!pairs.length) pairList.append(el('div', { class: 'muted sm', style: 'padding:10px' }, 'No pairs found.'));
    paintRows();
    countLbl.textContent = d.reachable === false ? 'Not reachable live — common pairs shown (paper).' : `${d.total || pairs.length} pairs${d.hasVolume ? ' · by 24h volume' : ''}`;
    countLbl.className = 'fine' + (d.reachable === false ? ' warn-note' : '');
    drawPresets(d.quotes);
  }
  function drawPresets(quotes) {
    presetRow.innerHTML = '';
    const chip = (label, fn) => presetRow.append(el('button', { type: 'button', class: 'chip sel', onclick: fn }, label));
    chip('⭐ Top 10 volume', async () => { const d = await fetchPairs({ sort: 'volume', limit: 10 }); addSyms(d.pairs || []); });
    chip('Top 25', async () => { const d = await fetchPairs({ sort: 'volume', limit: 25 }); addSyms(d.pairs || []); });
    chip('Majors', async () => { const d = await fetchPairs({ sort: 'volume', limit: 500 }); addSyms((d.pairs || []).filter((p) => MAJORS.includes(p.base))); });
    for (const qc of (quotes || []).slice(0, 3)) chip(`All ${qc}`, async () => { const d = await fetchPairs({ quote: qc, sort: 'volume', limit: budget }); addSyms(d.pairs || []); });
    chip('Clear', () => { selected.clear(); renderSelected(); paintRows(); });
  }
  exSel.onchange = () => { selected.clear(); st = { quote: '', q: '', sort: 'volume' }; pairSearch.value = ''; renderSelected(); load(); };
  pairSearch.oninput = () => { st.q = pairSearch.value.trim(); clearTimeout(pairSearch._t); pairSearch._t = setTimeout(load, 280); };

  const dyn = el('div', { class: 'grid2' });
  const help = el('p', { class: 'fine' });
  const msg = el('div', { class: 'msg' });
  const proOnly = ME.entitlement.plan === 'pro';
  // risk guards + schedule
  const gTP = el('input', { type: 'number', placeholder: 'off' }), gSL = el('input', { type: 'number', placeholder: 'off' });
  const gTrail = el('input', { type: 'number', placeholder: proOnly ? 'off' : 'Pro' }), gDD = el('input', { type: 'number', placeholder: proOnly ? 'off' : 'Pro' });
  const gDaily = el('input', { type: 'number', value: '500' }), gMaxOpen = el('input', { type: 'number', value: '20' });
  if (!proOnly) { gTrail.disabled = true; gDD.disabled = true; }
  const schDays = [0, 1, 2, 3, 4, 5, 6].map(() => el('input', { type: 'checkbox', checked: 'checked' }));
  const schStart = el('input', { type: 'number', placeholder: '0' }), schEnd = el('input', { type: 'number', placeholder: '24' }), schedOn = el('input', { type: 'checkbox' });
  function buildGuards() { const g = { maxOpenOrders: +gMaxOpen.value || 20, maxAllocation: 5000 }; if (+gDaily.value) g.dailyLossLimit = +gDaily.value; if (+gTP.value) g.takeProfitPct = +gTP.value; if (+gSL.value) g.stopLossPct = +gSL.value; if (proOnly && +gTrail.value) g.trailingStopPct = +gTrail.value; if (proOnly && +gDD.value) g.maxDrawdownPct = +gDD.value; return g; }
  function buildSchedule() { if (!(proOnly && schedOn.checked)) return undefined; const days = schDays.map((b, i) => (b.checked ? i : -1)).filter((i) => i >= 0); const sch = {}; if (days.length && days.length < 7) sch.days = days; if (schStart.value !== '') sch.startHour = +schStart.value; if (schEnd.value !== '') sch.endHour = +schEnd.value; return Object.keys(sch).length ? sch : undefined; }
  const riskBox = el('details', { class: 'risk-sec' }, [el('summary', {}, 'Risk guards & schedule'),
    el('div', { class: 'grid2' }, [field('Take-profit %', gTP), field('Stop-loss %', gSL), field('Trailing stop %' + (proOnly ? '' : ' · Pro'), gTrail), field('Max drawdown %' + (proOnly ? '' : ' · Pro'), gDD), field('Daily loss limit (quote)', gDaily), field('Max open orders', gMaxOpen)]),
    proOnly ? el('div', { class: 'sched' }, [el('label', { class: 'check' }, [schedOn, ' Only trade on a schedule (UTC)']), el('div', { class: 'daysrow' }, ['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa'].map((lbl, i) => el('label', { class: 'dchk' }, [schDays[i], lbl]))), el('div', { class: 'grid2' }, [field('Start hour 0–23', schStart), field('End hour 1–24', schEnd)])]) : el('p', { class: 'fine' }, 'Trailing stop, max-drawdown circuit breaker and scheduling are Pro.')]);

  const iv = (init, k, d) => (init && init[k] != null ? String(init[k]) : d);
  function fields(init) {
    const t = type.value;
    help.textContent = (ME.paramHelp && ME.paramHelp[t]) || '';
    dyn.innerHTML = '';
    const add = (label, input) => { dyn.append(el('div', { class: 'field' }, [el('label', {}, label), input])); return input; };
    if (t === 'grid') { const lo = add('Lower', el('input', { value: iv(init, 'lower', '58000') })), up = add('Upper', el('input', { value: iv(init, 'upper', '62000') })), g = add('Grids', el('input', { value: iv(init, 'gridCount', '6') })), q = add('Quote / grid', el('input', { value: iv(init, 'quotePerGrid', '100') })); dyn._build = (symbol) => ({ symbol, lower: +lo.value, upper: +up.value, gridCount: +g.value, quotePerGrid: +q.value, mode: 'arithmetic', paperQuote: 10000 });
      add('Auto', el('button', { type: 'button', class: 'ghost mini', onclick: async () => { const symbol = [...selected.keys()][0]; if (!symbol) { toast('Select a pair first.', 'warn'); return; } const r = await api('GET', `/bots/api/prices?exchange=${encodeURIComponent(exSel.value)}&symbol=${encodeURIComponent(symbol)}`); const sp = (r.data && r.data.spark) || []; if (sp.length < 2) { toast('No price data.', 'warn'); return; } lo.value = +Math.min(...sp).toPrecision(6); up.value = +Math.max(...sp).toPrecision(6); toast('Range set to 30-day low/high.', 'ok'); } }, 'Auto-range 30d')); }
    else if (t === 'dca') { const a = add('Buy amount (quote)', el('input', { value: iv(init, 'quoteAmount', '50') })), n = add('Interval (sec)', el('input', { value: iv(init, 'intervalSec', '3600') })); dyn._build = (symbol) => ({ symbol, quoteAmount: +a.value, intervalSec: +n.value, paperQuote: 10000 }); }
    else if (t === 'rebalance') { const tp = add('Target % in base', el('input', { value: '50' })), dr = add('Drift % trigger', el('input', { value: iv(init, 'thresholdPct', '10') })); dyn._build = (symbol) => { const [base, quote] = symbol.split('/'); return { symbol, quote, targets: { [base]: +tp.value / 100, [quote]: 1 - +tp.value / 100 }, thresholdPct: +dr.value, paperQuote: 10000 }; }; }
    else if (t === 'signal') { const a = add('Default order (quote)', el('input', { value: iv(init, 'defaultQuoteAmount', '100') })); dyn._build = (symbol) => ({ symbol, defaultQuoteAmount: +a.value, paperQuote: 10000 }); }
    else { const bud = add('Budget (quote)', el('input', { value: iv(init, 'budget', '1000') })); dyn._build = (symbol) => ({ symbol, budget: +bud.value, paperQuote: 10000 }); }
  }
  type.onchange = () => fields();

  // Pro tools: backtest the current setup, and autofill the best 30-day setup.
  const btOut = el('div', { class: 'bt-out' });
  async function backtestCurrent() {
    const symbol = [...selected.keys()][0];
    if (!symbol) { btOut.innerHTML = ''; btOut.append(el('div', { class: 'msg' }, 'Select a pair to backtest.')); return; }
    btOut.innerHTML = ''; btOut.append(el('div', { class: 'loading' }, `Backtesting ${type.value} on ${symbol}…`));
    const r = await api('POST', '/bots/api/backtest', { type: type.value, exchange: exSel.value, config: dyn._build(symbol), tf: '1h', limit: 500 });
    btOut.innerHTML = '';
    if (r.status !== 200) { btOut.append(el('div', { class: 'msg' }, r.data.error || 'Error')); return; }
    const res = r.data.result || {};
    btOut.append(el('p', { class: 'fine' }, `${res.live ? 'Real history' : 'Simulated'} · ${res.candles || 0} candles · hypothetical — past performance is not indicative of future results.`));
    btOut.append(el('div', { class: 'stats small' }, [
      stat('Return', pct((res.returnPct || 0) / 100), { tone: (res.returnPct || 0) >= 0 ? 'pos' : 'neg' }),
      stat('Trades', fmt(res.trades, 0)),
      stat('Max DD', pct((res.maxDrawdownPct || 0) / 100), { tone: 'neg' }),
      stat('End equity', money(res.endEquity)),
    ]));
  }
  async function applySetup(s) {
    type.value = s.type; fields(s.config);
    if (exSel.value !== s.exchange && exList.some((e) => e.id === s.exchange)) exSel.value = s.exchange;
    selected.clear(); await load();
    selected.set(s.symbol, { symbol: s.symbol }); renderSelected(); paintRows();
    toast(`Loaded best setup: ${cap(s.type)} · ${s.symbol} · ${s.exchange}.`, 'ok');
    btOut.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  }
  function lbCard(s) {
    const up = (s.returnPct || 0) >= 0;
    const color = up ? 'var(--accent)' : 'var(--danger)';
    const chart = el('div', { class: 'lb-chart' });
    const draw = (spark) => { if (!spark || spark.length < 2) { chart.innerHTML = '<div class="mini-empty">no price data</div>'; return; } chart.innerHTML = sparkline(spark.map((y, i) => ({ x: i, y })), { w: 520, h: 56, color }); };
    if (Array.isArray(s.spark) && s.spark.length) draw(s.spark);
    else { chart.innerHTML = '<div class="mini-empty">loading price…</div>'; api('GET', `/bots/api/prices?exchange=${encodeURIComponent(s.exchange)}&symbol=${encodeURIComponent(s.symbol)}`).then((r) => draw(r.data && r.data.spark)).catch(() => draw(null)); }
    return el('div', { class: 'lb-card' }, [
      el('div', { class: 'lb-top' }, [
        el('div', {}, [el('span', { class: 'mono bsym' }, s.symbol), el('div', { class: 'sm muted' }, `${cap(s.type)} · ${s.exchange}${s.volume != null ? ' · ' + fmtVol(s.volume) + ' 24h' : ''}`)]),
        el('div', { class: 'lb-ret' }, [el('div', { class: 'num ' + (up ? 'pos' : 'neg') }, (up ? '+' : '') + (s.returnPct || 0).toFixed(1) + '%'), el('div', { class: 'sm muted' }, `30d · DD ${(s.maxDrawdownPct || 0).toFixed(0)}% · score ${((s.returnPct || 0) / Math.max(5, Math.abs(s.maxDrawdownPct || 0))).toFixed(1)}`)]),
        el('button', { class: 'cta mini', onclick: () => applySetup(s) }, 'Use'),
      ]),
      chart,
    ]);
  }
  async function showDiscover() {
    btOut.innerHTML = ''; btOut.append(el('div', { class: 'loading' }, 'Loading the most profitable 30-day setups…'));
    const r = await api('GET', '/bots/api/discover');
    btOut.innerHTML = '';
    if (r.status !== 200) { btOut.append(el('div', { class: 'msg' }, r.data.error || 'Pro only.')); return; }
    const d = r.data;
    if (d.pending || !(d.setups || []).length) { btOut.append(el('div', { class: 'muted' }, 'The daily scan hasn\'t produced results yet — check back soon.')); return; }
    btOut.append(el('p', { class: 'fine' }, `Ranked by 30-day backtest return across ${d.universe.scanned} combinations on ${d.universe.exchangeCount || (d.universe.exchanges || []).length} exchanges · computed ${ago(d.computedAt)} · hypothetical, not a recommendation.`));
    const sp = d.scanProgress;
    if (sp && !sp.finished && sp.total) btOut.append(el('p', { class: 'fine warn-note' }, `A fresh scan is running: ${sp.done}/${sp.total} exchanges${sp.skipped ? ` · ${sp.skipped} time-capped` : ''} · ${sp.combos} combos so far — this board updates when it finishes.`));
    const deployN = el('select', {}, [5, 10, 25, 50].map((n) => el('option', { value: n }, 'top ' + n)));
    const deployBtn = el('button', { class: 'cta mini', onclick: async () => { if (!confirm(`Create paper bots for the ${deployN.value} best setups across their pairs/exchanges?`)) return; const rr = await api('POST', '/bots/api/discover/deploy', { n: +deployN.value }); if (rr.status !== 200) { toast(rr.data.error || 'Error', 'warn'); return; } toast(`Deployed ${rr.data.created} bots.`, 'ok'); setTimeout(() => location.reload(), 800); } }, 'Deploy');
    btOut.append(el('div', { class: 'lb-deploy' }, [el('span', { class: 'sm muted' }, 'One-click portfolio across pairs & exchanges:'), deployN, deployBtn]));
    const grid = el('div', { class: 'lb-grid' });
    (d.setups || []).slice(0, 18).forEach((s) => grid.append(lbCard(s)));
    btOut.append(grid);
  }
  async function optimizeCurrent() {
    const symbol = [...selected.keys()][0]; if (!symbol) { btOut.innerHTML = ''; btOut.append(el('div', { class: 'msg' }, 'Select a pair to optimize.')); return; }
    btOut.innerHTML = ''; btOut.append(el('div', { class: 'loading' }, `Optimizing ${type.value} on ${symbol}…`));
    const r = await api('POST', '/bots/api/backtest/optimize', { type: type.value, exchange: exSel.value, symbol });
    btOut.innerHTML = '';
    if (r.status !== 200) { btOut.append(el('div', { class: 'msg' }, r.data.error || 'Error')); return; }
    const res = r.data; btOut.append(el('p', { class: 'fine' }, `${res.live ? 'Real history' : 'Simulated'} · ${res.candles || 0} candles · best params by risk-adjusted score (hypothetical).`));
    const tbl = el('div', { class: 'table' });
    (res.results || []).slice(0, 10).forEach((x) => tbl.append(el('div', { class: 'tr' }, [
      el('span', { class: 'sm mono' }, JSON.stringify(x.config).replace(/[{}"]/g, '').replace(/symbol:[^,]+,?/, '').slice(0, 52)),
      el('span', { class: 'r num ' + (x.returnPct >= 0 ? 'pos' : 'neg') }, (x.returnPct >= 0 ? '+' : '') + (x.returnPct || 0).toFixed(1) + '%'),
      el('span', { class: 'r sm muted' }, `DD${(x.maxDrawdownPct || 0).toFixed(0)}% · ${x.score}`),
      el('span', { class: 'rowacts' }, [el('button', { class: 'cta mini', onclick: () => { fields(x.config); toast('Applied best params.', 'ok'); } }, 'Use')]),
    ])));
    btOut.append(tbl);
  }
  async function saveCurrentTemplate() {
    const symbol = [...selected.keys()][0] || 'BTC/USDT';
    const name = prompt('Template name:', `${type.value} ${symbol}`); if (!name) return;
    const r = await api('POST', '/bots/api/templates', { name, type: type.value, exchange: exSel.value, config: dyn._build(symbol), guards: buildGuards() });
    toast(r.status === 200 ? 'Template saved.' : (r.data.error || 'Error'), r.status === 200 ? 'ok' : 'warn');
  }
  const toolBtns = [];
  if (proOnly) toolBtns.push(el('button', { type: 'button', class: 'ghost', onclick: backtestCurrent }, 'Backtest this setup'), el('button', { type: 'button', class: 'ghost', onclick: optimizeCurrent }, 'Optimize params'), el('button', { type: 'button', class: 'ghost', onclick: showDiscover }, '★ Most profitable (30d)'));
  if (ME.plans[ME.entitlement.plan].templates) toolBtns.push(el('button', { type: 'button', class: 'ghost', onclick: saveCurrentTemplate }, 'Save as template'));
  const proTools = toolBtns.length ? el('div', { class: 'protools' }, toolBtns) : el('div', { class: 'fine' }, ['Backtesting, the optimizer and the most-profitable finder are ', el('a', { href: '/app/billing' }, 'Pro'), ' features.']);

  const mk = el('button', { class: 'cta', onclick: async () => {
    msg.textContent = '';
    if (!selected.size) { msg.textContent = 'Select at least one pair.'; return; }
    const sched = buildSchedule();
    const items = [...selected.keys()].map((symbol) => ({ symbol, config: { ...dyn._build(symbol), ...(sched ? { schedule: sched } : {}) } }));
    const r = await api('POST', '/bots/api/bots/bulk', { type: type.value, exchange: exSel.value, items, guards: buildGuards() });
    if (r.status !== 200) { msg.textContent = r.data.error || 'Error'; return; }
    const errs = (r.data.errors || []).length;
    toast(`Created ${r.data.created} bot${r.data.created === 1 ? '' : 's'}${errs ? ` · ${errs} skipped` : ''}.`, 'ok');
    setTimeout(() => location.reload(), 650);
  } }, 'Create bots');

  wrap.append(el('div', { class: 'form col wide' }, [
    el('div', { class: 'grid2' }, [el('div', { class: 'field' }, [el('label', {}, 'Strategy'), type]), el('div', { class: 'field' }, [el('label', {}, 'Exchange'), exSel])]),
    el('div', { class: 'field' }, [el('label', {}, 'Pairs to trade'), presetRow, pairSearch, pairList, countLbl]),
    el('div', { class: 'field' }, [el('label', {}, 'Selected'), selBox, selCount]),
    dyn, help, riskBox, proTools, btOut, mk, msg,
  ]));
  // saved templates quick-list
  if (ME.plans[ME.entitlement.plan].templates) (async () => {
    const tpls = (await api('GET', '/bots/api/templates')).data.templates || []; if (!tpls.length) return;
    const box = el('div', { class: 'tpl-list' }, [el('span', { class: 'fine' }, 'Saved templates:')]);
    tpls.forEach((t) => box.append(el('span', { class: 'tpl-chip' }, [t.name,
      el('button', { title: 'Create a bot from this', onclick: async () => { const r = await api('POST', `/bots/api/templates/${t.id}/create`); if (r.status === 200) { toast('Bot created from template.', 'ok'); setTimeout(() => location.reload(), 500); } else toast(r.data.error || 'Error', 'warn'); } }, '+'),
      el('button', { title: 'Delete', onclick: async () => { await api('DELETE', `/bots/api/templates/${t.id}`); box.remove(); } }, '×')])));
    wrap.append(box);
  })();
  renderSelected(); fields();
  await load();
  return wrap;
}

function backtestCard() {
  const wrap = el('div', { class: 'card' });
  wrap.append(el('h3', {}, 'Backtest (Pro)'));
  const type = el('select', {}, ME.plans.pro.botTypes.map((t) => el('option', { value: t }, ME.botLabels[t] || t)));
  const sym = el('input', { value: 'BTC/USDT' });
  const out = el('div', { class: 'bt-out' });
  const run = el('button', { class: 'cta', onclick: async () => {
    out.innerHTML = '<div class="loading">Running…</div>';
    const cfg = type.value === 'grid' ? { symbol: sym.value, lower: 58000, upper: 62000, gridCount: 6, quotePerGrid: 100 } : { symbol: sym.value, budget: 1000, quoteAmount: 50, intervalSec: 3600, defaultQuoteAmount: 100 };
    const r = await api('POST', '/bots/api/backtest', { type: type.value, exchange: 'binance', config: cfg, tf: '1h', limit: 200 });
    if (r.status !== 200) { out.innerHTML = ''; out.append(el('div', { class: 'msg' }, r.data.error || 'Error')); return; }
    const res = r.data.result || {};
    out.innerHTML = '';
    out.append(el('p', { class: 'fine' }, `${res.live ? 'Real history' : 'Simulated'} · ${res.candles || 0} candles · hypothetical — past performance does not indicate future results.`));
    out.append(el('div', { class: 'stats small' }, [stat('Return', res.returnPct != null ? pct(res.returnPct / 100) : '—', { tone: (res.returnPct || 0) >= 0 ? 'pos' : 'neg' }), stat('Trades', fmt(res.trades, 0)), stat('Max DD', res.maxDrawdownPct != null ? pct(res.maxDrawdownPct / 100) : '—', { tone: 'neg' }), stat('End equity', money(res.endEquity))]));
  } }, 'Run backtest');
  wrap.append(el('div', { class: 'form' }, [el('div', { class: 'field' }, [el('label', {}, 'Strategy'), type]), el('div', { class: 'field' }, [el('label', {}, 'Symbol'), sym]), run]));
  wrap.append(out);
  return wrap;
}

// ---------- connect / exchanges (search) ----------
async function viewConnect(root) {
  setTitle('Exchanges');
  root.innerHTML = '<div class="loading">Loading exchanges…</div>';
  const [ex, existing] = await Promise.all([api('GET', '/bots/api/exchanges'), api('GET', '/bots/api/connections')]);
  const all = ex.data.exchanges || [];
  root.innerHTML = '';
  root.append(el('div', { class: 'stats small' }, [stat('Exchanges', fmt(all.length, 0), { sub: (ex.data.liveCount != null ? ex.data.liveCount + ' live · ' : '') + (ex.data.country ? 'in ' + ex.data.country : 'worldwide') }), stat('Connected', fmt((existing.data.connections || []).length, 0)), stat('Mode', 'Trade-only', { sub: 'withdrawals rejected' })]));

  // connect form
  const sel = el('select', {}, all.map((e) => el('option', { value: e.id }, e.name + (e.needsPassphrase ? ' · passphrase' : '') + (e.live ? '' : ' · paper only'))));
  const key = el('input', { placeholder: 'API key' });
  const secret = el('input', { placeholder: 'API secret', type: 'password' });
  const pass = el('input', { placeholder: 'Passphrase (if required)' });
  const declare = el('input', { type: 'checkbox' });
  const msg = el('div', { class: 'msg' });
  const submit = el('button', { class: 'cta', onclick: async () => {
    msg.textContent = '';
    const r = await api('POST', '/bots/api/connections', { exchange: sel.value, apiKey: key.value, secret: secret.value, passphrase: pass.value, declaredNoWithdraw: declare.checked });
    if (r.status === 403 && r.data.needs2fa) msg.textContent = 'Enable 2FA on your Blockle account first.';
    else if (r.status === 422 && r.data.needsDeclaration) msg.textContent = (r.data.instructions || 'This exchange does not expose key scopes.') + ' Tick the box below to confirm.';
    else if (r.status !== 200) msg.textContent = r.data.error || 'Could not connect.';
    else { toast('Exchange connected.', 'ok'); location.href = '/app'; }
  } }, 'Validate & connect');
  root.append(el('div', { class: 'card form col wide' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, 'Connect an exchange'), el('span', { class: 'chip ghost' }, 'trade-only')]),
    el('p', { class: 'muted' }, 'Use a TRADE-ONLY key (withdrawals disabled). We re-check and reject any key that can withdraw.'),
    (ex.data.egressIps && ex.data.egressIps.length) ? el('p', { class: 'fine' }, `Optional IP allowlist: ${ex.data.egressIps.join(', ')}`) : null,
    el('div', { class: 'grid2' }, [el('div', { class: 'field' }, [el('label', {}, 'Exchange'), sel]), el('div', { class: 'field' }, [el('label', {}, 'API key'), key])]),
    el('div', { class: 'grid2' }, [el('div', { class: 'field' }, [el('label', {}, 'API secret'), secret]), el('div', { class: 'field' }, [el('label', {}, 'Passphrase'), pass])]),
    el('label', { class: 'muted check' }, [declare, ' I confirm this key has withdrawals disabled (trade-only).']),
    submit, msg,
  ]));

  // connected list
  const list = existing.data.connections || [];
  if (list.length) {
    const c = el('div', { class: 'card' }, [el('h3', {}, 'Connected keys')]);
    list.forEach((x) => {
      const bals = x.balances ? Object.entries(x.balances).sort((a, b) => (b[1].total || 0) - (a[1].total || 0)).slice(0, 5).map(([a, v]) => `${fmt(v.free ?? v.total, 6)} ${a}`).join(' · ') : '';
      c.append(el('div', { class: 'conn-row' }, [
        el('span', {}, [el('b', {}, x.exchange), ` ••${x.keyLast4}`, bals ? el('div', { class: 'sm muted mono' }, bals) : el('div', { class: 'sm muted' }, 'balance unavailable')]),
        el('span', { class: 'pill ' + (x.status === 'ok' || x.status === 'active' ? 'ok' : 'paused') }, x.status),
        el('button', { class: 'danger mini', onclick: async () => { if (confirm('Remove this key?')) { await api('DELETE', `/bots/api/connections/${x.id}`); location.reload(); } } }, 'Remove'),
      ]));
    });
    root.append(c);
  }

  // searchable catalog
  const search = el('input', { placeholder: `Search ${all.length} exchanges…`, class: 'search' });
  const grid = el('div', { class: 'ex-grid' });
  const draw = () => { const q = search.value.toLowerCase(); grid.innerHTML = ''; all.filter((e) => e.name.toLowerCase().includes(q) || e.id.includes(q)).forEach((e) => grid.append(el('button', { class: 'ex-card' + (e.live ? '' : ' paperonly'), onclick: () => { sel.value = e.id; window.scrollTo({ top: 0, behavior: 'smooth' }); } }, [el('span', { class: 'ex-mark' }, e.name[0]), el('span', { class: 'ex-name' }, e.name), el('span', { class: 'ex-tag' }, e.live ? (e.needsPassphrase ? 'passphrase' : 'live') : 'paper only')]))); };
  search.oninput = draw; draw();
  root.append(el('div', { class: 'card' }, [el('div', { class: 'card-h' }, [el('h3', {}, 'All supported exchanges'), search]), grid]));
}

// ---------- billing (monthly/yearly toggle + affiliate coupon) ----------
let COUPON = null; // {code, percent} once applied
async function viewBilling(root) {
  setTitle('Billing');
  const u = new URL(location.href);
  let justReturnedSub = null;
  if (u.searchParams.get('return') === '1') { justReturnedSub = u.searchParams.get('subscription_id'); await api('GET', '/bots/api/billing/return' + (justReturnedSub ? `?subscription_id=${justReturnedSub}` : '')); u.searchParams.delete('return'); u.searchParams.delete('subscription_id'); history.replaceState({}, '', u); toast('Thanks! Your plan activates once PayPal confirms.', 'ok'); }
  root.innerHTML = '<div class="loading">Loading…</div>';
  const { data } = await api('GET', '/bots/api/billing');
  const ent = data.entitlement; const offer = data.offerable || {};
  // GoAffPro conversion (Step 2): fire once on the PayPal return, keyed by subscription id.
  if (justReturnedSub && data.subscription) {
    const sp = data.plans[data.subscription.plan]; const cyc = data.subscription.cycle || 'monthly';
    const total = sp ? (cyc === 'yearly' ? sp.priceYearly : sp.priceMonthly) : 0;
    try { window.goaffpro_order = { number: data.subscription.paypalSubId, total }; if (typeof window.goaffproTrackConversion !== 'undefined') window.goaffproTrackConversion(window.goaffpro_order); } catch {}
  }
  root.innerHTML = '';
  const trialDaysLeft = ent.trial && ent.expiry ? Math.max(0, Math.ceil((ent.expiry - Date.now()) / 86400000)) : null;
  root.append(el('div', { class: 'card' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, `Current plan: ${cap(ent.plan)}${ent.trial ? ' (free trial)' : ''}`), ent.status && ent.status !== 'none' ? el('span', { class: 'chip ' + (ent.inGrace ? 'grace' : 'pro') }, ent.trial ? 'trial' : ent.status) : null]),
    ent.trial ? el('p', { class: 'banner ok' }, `Free trial${trialDaysLeft != null ? ` — ${trialDaysLeft} day${trialDaysLeft === 1 ? '' : 's'} left` : ''}. Renews at $${(data.plans.pro || {}).priceMonthly || 49}/mo${ent.expiry ? ' on ' + new Date(ent.expiry).toLocaleDateString() : ''} unless you cancel before then.`) : null,
    data.subscription ? el('p', { class: 'muted' }, `Subscription ${data.subscription.paypalSubId} · ${data.subscription.cycle || ''} · ${data.subscription.status}`) : el('p', { class: 'muted' }, 'No active subscription — you are on the free paper plan.'),
    (data.subscription && (data.subscription.status === 'active' || data.subscription.status === 'pending')) ? el('button', { class: 'danger', onclick: async () => { if (confirm('Cancel subscription? A 3-day grace period applies; holdings are never sold.')) { await api('POST', '/bots/api/billing/cancel'); location.reload(); } } }, 'Cancel subscription') : null,
  ]));

  let cycle = 'monthly';
  const toggle = el('div', { class: 'seg' }, [el('button', { class: 'on', onclick: () => setCycle('monthly') }, 'Monthly'), el('button', { onclick: () => setCycle('yearly') }, ['Yearly ', el('span', { class: 'save' }, 'save ~17%')])]);
  const planWrap = el('div', { class: 'plans app' });
  // affiliate coupon
  const couponIn = el('input', { placeholder: 'Affiliate coupon (e.g. ' + (ME.coupon ? ME.coupon.code : 'AFF25') + ')', value: COUPON ? COUPON.code : '' });
  const couponMsg = el('div', { class: 'msg' });
  const applyBtn = el('button', { class: 'ghost', onclick: async () => {
    const code = couponIn.value.trim(); if (!code) { COUPON = null; couponMsg.textContent = ''; couponMsg.className = 'msg'; drawPlans(); return; }
    const r = await api('POST', '/bots/api/billing/coupon', { coupon: code });
    if (r.data.ok) { COUPON = { code: code.toUpperCase(), percent: r.data.percent }; couponMsg.textContent = `✓ ${r.data.percent}% off applied`; couponMsg.className = 'msg ok-msg'; }
    else { COUPON = null; couponMsg.textContent = 'That coupon is not valid.'; couponMsg.className = 'msg'; }
    drawPlans();
  } }, 'Apply');
  function setCycle(c) { cycle = c; toggle.querySelectorAll('button').forEach((b, i) => b.classList.toggle('on', (i === 0) === (c === 'monthly'))); drawPlans(); }
  function drawPlans() {
    planWrap.innerHTML = '';
    const disc = COUPON ? (1 - COUPON.percent / 100) : 1;
    for (const id of ['starter', 'pro']) {
      const pplan = data.plans[id];
      const base = cycle === 'yearly' ? pplan.priceYearly : pplan.priceMonthly;
      const price = Math.round(base * disc * 100) / 100;
      const available = offer[id] && (COUPON ? (offer[id][cycle === 'yearly' ? 'affYearly' : 'affMonthly'] || offer[id][cycle]) : offer[id][cycle]);
      planWrap.append(el('div', { class: 'plan ' + (id === 'pro' ? 'featured' : '') }, [
        id === 'pro' ? el('div', { class: 'ribbon' }, 'Most powerful') : null,
        el('h3', {}, pplan.name),
        el('div', { class: 'price' }, [COUPON ? el('span', { class: 'was' }, '$' + base + ' ') : null, `$${price}`, el('small', {}, cycle === 'yearly' ? '/yr' : '/mo')]),
        COUPON ? el('div', { class: 'price-yr' }, `${COUPON.percent}% affiliate discount`) : null,
        el('p', {}, pplan.blurb),
        el('ul', {}, [el('li', {}, pplan.maxLiveBots + ' live bots'), el('li', {}, pplan.maxExchanges === null || pplan.maxExchanges > 1e6 ? 'Unlimited exchanges' : pplan.maxExchanges + ' exchange'), el('li', {}, id === 'pro' ? 'All strategies + backtesting + signals' : 'Grid & DCA')]),
        (() => {
          if (ent.plan === id) return el('button', { class: 'cta', disabled: 'disabled' }, 'Current plan');
          const trialOk = id === 'pro' && data.trialEligible && offer.pro && offer.pro.trial;
          if (trialOk) {
            return el('div', { class: 'cta-wrap' }, [
              el('button', { class: 'cta', onclick: () => subscribe('pro', 'monthly', { trial: true }) }, `Start ${data.trialDays || 7}-day free trial`),
              el('div', { class: 'fine' }, `Then $${pplan.priceMonthly}/mo. Cancel anytime. A payment method is required — you won't be charged until the trial ends.`),
              el('button', { class: 'ghost sm', onclick: () => subscribe(id, cycle), ...(available ? {} : { disabled: 'disabled' }) }, available ? `Or subscribe ${cycle} now` : 'Unavailable'),
            ]);
          }
          return el('button', { class: 'cta', onclick: () => subscribe(id, cycle), ...(available ? {} : { disabled: 'disabled' }) }, available ? `Subscribe ${cycle}` : 'Unavailable');
        })(),
      ]));
    }
  }
  setCycle('monthly');
  root.append(el('div', { class: 'card' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, 'Plans'), toggle]),
    el('p', { class: 'fine' }, 'USD subscription via PayPal, billed by Alienbeing LLC. Cancel anytime; 3-day grace on lapse — holdings are never sold automatically.'),
    el('div', { class: 'coupon-row' }, [couponIn, applyBtn, couponMsg]),
    planWrap,
  ]));

  if (data.payments && data.payments.length) { const c = el('div', { class: 'card' }, [el('h3', {}, 'Payment history')]); const t = el('div', { class: 'table' }); data.payments.forEach((p) => t.append(el('div', { class: 'tr' }, [el('span', {}, new Date(p.at).toLocaleDateString()), el('span', { class: 'mono' }, (p.currency || '').toUpperCase() + ' ' + fmt(p.gross)), el('span', {}, el('span', { class: 'pill ' + (p.status === 'completed' ? 'ok' : 'paused') }, p.status))]))); c.append(t); root.append(c); }

  async function subscribe(plan, c, opts = {}) {
    const r = await api('POST', '/bots/api/billing/subscribe', { plan, cycle: c, trial: !!opts.trial, coupon: COUPON ? COUPON.code : undefined });
    if (r.status !== 200) { toast(r.data.error || 'Error', 'warn'); return; }
    // Requested a trial but it was declined (already used) → it's a normal paid sub.
    if (opts.trial && !r.data.trial) toast('Your free trial was already used — continuing at the regular price.', 'warn');
    if (r.data.approveUrl) location.href = r.data.approveUrl;
  }
}

// ---------- affiliates (GoAffPro portal) ----------
async function viewAffiliates(root) {
  setTitle('Affiliates');
  root.innerHTML = '<div class="loading">Loading…</div>';
  const r = await api('GET', '/bots/api/partners/embed');
  const portal = (r.data && r.data.portalUrl) || ME.affiliatePortalUrl || 'https://the.goaffpro.com';
  const coupon = ME.coupon || { code: 'AFF25', percent: 25 };
  root.innerHTML = '';
  root.append(el('div', { class: 'card' }, [
    el('div', { class: 'card-h' }, [el('h3', {}, 'Affiliate program'), el('span', { class: 'chip ghost' }, 'GoAffPro')]),
    el('p', { class: 'muted' }, 'Earn recurring commissions for every trader you refer. Share your referral link and the coupon below — GoAffPro tracks clicks, conversions, commissions and payouts.'),
    el('div', { class: 'coupon-chip' }, [el('span', { class: 'muted' }, 'Your audience saves'), el('b', {}, coupon.percent + '%'), el('span', { class: 'muted' }, 'with code'), el('code', {}, coupon.code)]),
    el('div', { class: 'row' }, [
      el('a', { class: 'cta', href: portal + '/create-account', target: '_blank', rel: 'noopener' }, 'Become an affiliate'),
      el('a', { class: 'ghost', href: portal + '/login', target: '_blank', rel: 'noopener' }, 'Affiliate login'),
      el('a', { class: 'ghost', href: portal, target: '_blank', rel: 'noopener' }, 'Open portal'),
    ]),
  ]));
  root.append(el('p', { class: 'fine' }, 'Follow the Affiliate Agreement: no earnings claims, disclose the paid relationship (FTC), no paid-search bidding on the Blockle/Alienbeing brand, no spam.'));
}

// ---------- admin (tabs: metrics / users / audit) ----------
async function viewAdmin(root) {
  setTitle('Admin');
  root.innerHTML = '<div class="loading">Loading…</div>';
  const ov = await api('GET', '/bots/api/admin/overview');
  if (ov.status !== 200) { root.innerHTML = ''; root.append(el('div', { class: 'empty' }, 'Not authorized.')); return; }
  root.innerHTML = '';
  root.append(tabs([
    { id: 'metrics', label: 'Metrics', render: async (p) => {
      const m = (await api('GET', '/bots/api/admin/metrics')).data || {};
      p.append(el('div', { class: 'stats' }, [stat('Users', fmt(ov.data.users, 0)), stat('Bots', fmt(ov.data.bots, 0)), stat('Live bots', fmt(ov.data.liveBots, 0)), stat('Active subs', fmt(ov.data.subscriptions, 0)), stat('Connections', fmt(ov.data.connections, 0)), stat('Err rate', pct(m.errorRate || 0), { tone: (m.errorRate || 0) > 0.05 ? 'neg' : '' })]));
      p.append(el('div', { class: 'stats small' }, [stat('Orders', fmt(m.orders, 0)), stat('Rejected', fmt(m.rejected, 0), { tone: m.rejected ? 'neg' : '' }), stat('Fills', fmt(m.fills, 0)), stat('Dead jobs', fmt(m.deadJobs, 0), { tone: m.deadJobs ? 'neg' : '' }), stat('Failing keys', fmt(m.failingConnections, 0), { tone: m.failingConnections ? 'neg' : '' })]));
      const exIn = el('input', { placeholder: 'exchange id (e.g. binance)' });
      p.append(el('div', { class: 'card' }, [el('h3', {}, 'Kill switch — per exchange'), el('div', { class: 'form' }, [exIn, el('button', { class: 'danger', onclick: async () => { if (confirm('Kill all bots on ' + exIn.value + '?')) { await api('POST', '/bots/api/admin/kill-exchange', { exchange: exIn.value }); toast('Queued.', 'warn'); } } }, 'Kill exchange')])]));
    } },
    { id: 'users', label: 'Users', render: async (p) => {
      const d = (await api('GET', '/bots/api/admin/users')).data || {};
      const t = el('div', { class: 'table users-table' });
      t.append(el('div', { class: 'tr th' }, [el('span', {}, 'User'), el('span', {}, 'Plan'), el('span', { class: 'r' }, 'Bots'), el('span', { class: 'r' }, 'Live'), el('span', {}, 'Grant')]));
      (d.users || []).forEach((u) => {
        const sel = el('select', {}, ['free', 'starter', 'pro'].map((pl) => el('option', { value: pl, ...(pl === u.plan ? { selected: 'selected' } : {}) }, cap(pl))));
        t.append(el('div', { class: 'tr' }, [
          el('span', {}, [el('b', {}, u.username || u.email || u.id), el('div', { class: 'sm muted mono' }, u.id)]),
          el('span', {}, [el('span', { class: 'pill ' + (u.plan === 'pro' ? 'live' : u.plan === 'starter' ? 'ok' : 'off') }, u.plan), u.comp ? el('span', { class: 'pill paused' }, 'comp') : null, u.role === 'admin' ? el('span', { class: 'pill ok' }, 'admin') : null]),
          el('span', { class: 'r num' }, fmt(u.bots, 0)),
          el('span', { class: 'r num' }, fmt(u.liveBots, 0)),
          el('span', { class: 'rowacts' }, [sel, el('button', { class: 'cta mini', onclick: async () => { const r = await api('POST', '/bots/api/admin/grant', { uid: u.id, plan: sel.value }); if (r.status === 200) { toast(`Set ${u.username || u.id} → ${sel.value}.`, 'ok'); } else toast(r.data.error || 'Error', 'warn'); } }, 'Set')]),
        ]));
      });
      p.append(el('div', { class: 'card' }, [el('h3', {}, `Users (${(d.users || []).length})`), t]));
    } },
    { id: 'audit', label: 'Audit', render: async (p) => {
      const d = (await api('GET', '/bots/api/admin/audit')).data || {};
      const t = el('div', { class: 'table' });
      (d.audit || []).slice(0, 100).forEach((a) => t.append(el('div', { class: 'tr' }, [el('span', { class: 'sm muted' }, new Date(a.at).toLocaleString()), el('span', {}, el('b', {}, a.action)), el('span', { class: 'mono sm' }, a.target || ''), el('span', { class: 'sm muted mono' }, a.actor || '')])));
      p.append(el('div', { class: 'card' }, [el('h3', {}, 'Audit log'), (d.audit || []).length ? t : el('div', { class: 'empty' }, 'No events yet.')]));
    } },
  ]));
}

export async function loadExchanges() {
  const box = $('#exchange-list'); if (!box) return;
  const d = await (await fetch('/bots/api/exchanges', { credentials: 'include' })).json();
  const all = d.exchanges || [];
  const count = $('#exchange-count'); if (count) count.textContent = all.length;
  const search = $('#exchange-search');
  const draw = () => { const q = (search ? search.value : '').toLowerCase(); box.innerHTML = ''; all.filter((e) => e.name.toLowerCase().includes(q) || e.id.includes(q)).forEach((e) => box.append(el('div', { class: 'ex-chip' }, [el('span', { class: 'ex-mark sm' }, e.name[0]), e.name + (e.needsPassphrase ? ' 🔑' : '')]))); };
  if (search) search.oninput = draw;
  draw();
}

// ---------- settings (alerts / API key / auto-deploy) ----------
async function viewSettings(root) {
  setTitle('Settings');
  root.innerHTML = '<div class="loading">Loading…</div>';
  const P = ME.plans[ME.entitlement.plan];
  root.innerHTML = '';
  const upsell = (what) => el('div', {}, [el('p', { class: 'muted' }, `${what} is a Pro feature.`), el('a', { class: 'cta', href: '/app/billing' }, 'Upgrade to Pro')]);

  // Alert channels
  const chan = el('div', { class: 'card' }, [el('h3', {}, 'Alerts')]);
  chan.append(el('p', { class: 'muted' }, 'Email + in-app alerts are included on paid plans. Telegram, Discord and webhook channels are Pro.'));
  if (!P.alertChannels) chan.append(upsell('Alert channels'));
  else {
    const prefs = (await api('GET', '/bots/api/notify-prefs')).data.prefs || {};
    const discord = el('input', { placeholder: 'Discord webhook URL' + (prefs.discord ? ' (currently set)' : '') });
    const tgTok = el('input', { placeholder: 'Telegram bot token' + (prefs.telegram ? ' (set)' : '') });
    const tgChat = el('input', { placeholder: 'Telegram chat id' });
    const hook = el('input', { placeholder: 'Generic webhook URL' + (prefs.webhook ? ' (set)' : '') });
    const msg = el('div', { class: 'msg' });
    chan.append(el('div', { class: 'form col wide' }, [field('Discord webhook', discord), field('Telegram bot token', tgTok), field('Telegram chat id', tgChat), field('Generic webhook', hook),
      el('div', { class: 'row' }, [
        el('button', { class: 'cta', onclick: async () => { const r = await api('PUT', '/bots/api/notify-prefs', { discordWebhook: discord.value, telegramToken: tgTok.value, telegramChatId: tgChat.value, webhookUrl: hook.value }); msg.textContent = r.status === 200 ? 'Saved.' : (r.data.error || 'Error'); msg.className = 'msg' + (r.status === 200 ? ' ok-msg' : ''); } }, 'Save channels'),
        el('button', { class: 'ghost', onclick: async () => { await api('POST', '/bots/api/notify-prefs/test'); toast('Test alert sent.', 'ok'); } }, 'Send test'),
      ]), msg]));
  }
  root.append(chan);

  // Read-only API key
  const apiCard = el('div', { class: 'card' }, [el('h3', {}, 'Read-only API key')]);
  apiCard.append(el('p', { class: 'muted' }, 'Pull your bots and stats programmatically — GET /api/v1/me/bots and /api/v1/me/stats with a Bearer token. Read-only: it can never place or change anything.'));
  if (!P.apiAccess) apiCard.append(upsell('API access'));
  else {
    const info = (await api('GET', '/bots/api/apikey')).data; const out = el('div', {});
    const render = () => { out.innerHTML = ''; if (info.exists) out.append(el('p', { class: 'fine' }, `A key exists (••${info.last4}). Regenerating revokes the old one.`));
      out.append(el('div', { class: 'row' }, [
        el('button', { class: 'cta', onclick: async () => { const r = await api('POST', '/bots/api/apikey', {}); if (r.data.token) { info.exists = true; info.last4 = r.data.token.slice(-4); render(); out.append(el('div', { class: 'card tok' }, [el('p', { class: 'fine' }, 'Copy now — shown once:'), el('code', { class: 'tokbox' }, r.data.token)])); } } }, info.exists ? 'Regenerate' : 'Generate key'),
        info.exists ? el('button', { class: 'danger', onclick: async () => { await api('DELETE', '/bots/api/apikey'); info.exists = false; render(); toast('Revoked.', 'ok'); } }, 'Revoke') : null,
      ])); };
    render(); apiCard.append(out);
  }
  root.append(apiCard);

  // Auto-deploy
  const ad = el('div', { class: 'card' }, [el('h3', {}, 'Auto-deploy the daily leaderboard')]);
  ad.append(el('p', { class: 'muted' }, 'After each daily scan, automatically create paper bots for the top risk-ranked setups across pairs and exchanges (tops up to your chosen count, never duplicates). They start in paper — you decide what goes live.'));
  if (!P.autoDeploy) ad.append(upsell('Auto-deploy'));
  else {
    const cfg = (await api('GET', '/bots/api/autodeploy')).data || { enabled: false, n: 5 };
    const on = el('input', { type: 'checkbox', ...(cfg.enabled ? { checked: 'checked' } : {}) });
    const nsel = el('select', {}, [3, 5, 10, 25].map((n) => el('option', { value: n, ...(n === (cfg.n || 5) ? { selected: 'selected' } : {}) }, 'top ' + n)));
    ad.append(el('label', { class: 'check' }, [on, ' Enabled']), el('div', { class: 'row', style: 'margin-top:10px' }, [nsel, el('button', { class: 'cta', onclick: async () => { await api('PUT', '/bots/api/autodeploy', { enabled: on.checked, n: +nsel.value }); toast('Saved.', 'ok'); } }, 'Save')]));
  }
  root.append(ad);
}

const VIEWS = { dashboard: viewDashboard, connect: viewConnect, billing: viewBilling, settings: viewSettings, affil: viewAffiliates, admin: viewAdmin };
(async function () {
  const root = $('#app-root');
  if (!root) return;
  const me = await boot(); if (!me) return;
  (VIEWS[root.dataset.view] || viewDashboard)(root);
})();
