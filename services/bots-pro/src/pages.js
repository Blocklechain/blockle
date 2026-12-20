// Server-rendered HTML. Marketing shell (landing/pricing/exchanges/affiliates/legal) + a slick
// app shell (sidebar + topbar + tabs) for the signed-in portal. Brand-matched to Blockle
// (deep navy, teal + violet, Space Grotesk / Inter / JetBrains Mono). Bots Pro's OWN bundle.
//
// SEO is baked in: per-page <title>/description/canonical, Open Graph + Twitter cards, and
// JSON-LD structured data (Organization, SoftwareApplication, FAQPage, BreadcrumbList) so the
// site is discoverable and earns rich results. robots.txt + sitemap.xml are served by the API.
import fs from 'node:fs';
import path from 'node:path';

const LEGAL_DIR = path.join(path.dirname(new URL(import.meta.url).pathname), '..', 'legal');
function legal(name) { try { return fs.readFileSync(path.join(LEGAL_DIR, `${name}.txt`), 'utf8'); } catch { return 'Document pending.'; } }
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const jsonld = (obj) => `<script type="application/ld+json">${JSON.stringify(obj).replace(/</g, '\\u003c')}</script>`;

// GoAffPro affiliate SDK loader — Step 1: on every page before </head>. The shop token is
// public. The loader reads ?ref=/coupon, sets its own attribution cookie, and exposes
// window.goaffproTrackConversion for the billing return (Step 2, fired from app.js).
function affLoader(config) {
  return config.goaffproEnabled && config.goaffproShop
    ? `<script type="text/javascript" src="${config.goaffproApiBase}/loader.js?shop=${encodeURIComponent(config.goaffproShop)}"></script>`
    : '';
}
const ICON = {
  dash: 'M3 13h8V3H3v10zm0 8h8v-6H3v6zm10 0h8V11h-8v10zm0-18v6h8V3h-8z',
  connect: 'M9 7H7a5 5 0 000 10h2m6-10h2a5 5 0 010 10h-2M8 12h8',
  billing: 'M3 6h18v12H3zM3 10h18',
  affil: 'M12 2l3 7h7l-5.5 4 2 7L12 16l-6.5 4 2-7L2 9h7z',
  admin: 'M12 2l8 4v6c0 5-3.5 8-8 10-4.5-2-8-5-8-10V6z',
  support: 'M12 2a10 10 0 100 20 10 10 0 000-20zm0 15v.01M12 7a3 3 0 013 3c0 2-3 2-3 4',
  bot: 'M9 3h6v3h3v4h-2v8H8v-8H6V6h3zM9 13h.01M15 13h.01',
  chart: 'M4 20V10M10 20V4M16 20v-7M20 20H3',
  shield: 'M12 2l8 4v6c0 5-3.5 8-8 10-4.5-2-8-5-8-10V6z',
  bell: 'M18 8a6 6 0 00-12 0c0 7-3 9-3 9h18s-3-2-3-9M13.73 21a2 2 0 01-3.46 0',
  gear: 'M12 15a3 3 0 100-6 3 3 0 000 6zM19.4 15a1.65 1.65 0 00.33 1.82l.06.06a2 2 0 11-2.83 2.83l-.06-.06a1.65 1.65 0 00-1.82-.33 1.65 1.65 0 00-1 1.51V21a2 2 0 11-4 0v-.09A1.65 1.65 0 009 19.4a1.65 1.65 0 00-1.82.33l-.06.06a2 2 0 11-2.83-2.83l.06-.06a1.65 1.65 0 00.33-1.82 1.65 1.65 0 00-1.51-1H3a2 2 0 110-4h.09A1.65 1.65 0 004.6 9a1.65 1.65 0 00-.33-1.82l-.06-.06a2 2 0 112.83-2.83l.06.06a1.65 1.65 0 001.82.33H9a1.65 1.65 0 001-1.51V3a2 2 0 114 0v.09a1.65 1.65 0 001 1.51 1.65 1.65 0 001.82-.33l.06-.06a2 2 0 112.83 2.83l-.06.06a1.65 1.65 0 00-.33 1.82V9a1.65 1.65 0 001.51 1H21a2 2 0 110 4h-.09a1.65 1.65 0 00-1.51 1z',
};
function svg(d) { return `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="${d}"/></svg>`; }

const KW = 'crypto trading bots, automated trading, CEX trading bot, DCA bot, grid bot, Binance bot, Coinbase bot, Kraken bot, OKX bot, Bybit bot, non-custodial trading bot, spot trading automation, TradingView signal bot, rebalancing bot';

// Full <head> with SEO. meta = { title, desc, path, extra?, jsonld? }
function head(meta, { config }) {
  const origin = config.publicOrigin;
  const url = origin + (meta.path || '/');
  const title = meta.title ? `${meta.title} · Blockle Bots Pro` : 'Blockle Bots Pro — Automated CEX Trading Bots';
  const desc = meta.desc || 'Non-custodial automated crypto trading bots for 80+ centralized exchanges. Grid, DCA, rebalancing and TradingView-signal bots with trade-only keys — you hold your funds. Spot only.';
  const og = origin + '/og.svg';
  const org = {
    '@context': 'https://schema.org', '@type': 'Organization', name: 'Blockle Bots Pro',
    url: origin, logo: og, sameAs: ['https://blockle.org', 'https://bots.blockle.org'],
    parentOrganization: { '@type': 'Organization', name: 'Alienbeing LLC' },
  };
  const extraLd = meta.jsonld ? (Array.isArray(meta.jsonld) ? meta.jsonld : [meta.jsonld]) : [];
  return `<!doctype html><html lang="en" data-theme="dark"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>${esc(title)}</title>
<meta name="description" content="${esc(desc)}">
<meta name="keywords" content="${esc(KW)}">
<meta name="robots" content="index,follow,max-image-preview:large">
<meta name="author" content="Alienbeing LLC">
<meta name="theme-color" content="#070b16">
<link rel="canonical" href="${esc(url)}">
<meta property="og:type" content="website"><meta property="og:site_name" content="Blockle Bots Pro">
<meta property="og:title" content="${esc(title)}"><meta property="og:description" content="${esc(desc)}">
<meta property="og:url" content="${esc(url)}"><meta property="og:image" content="${esc(og)}">
<meta name="twitter:card" content="summary_large_image"><meta name="twitter:title" content="${esc(title)}">
<meta name="twitter:description" content="${esc(desc)}"><meta name="twitter:image" content="${esc(og)}">
<link rel="icon" href="${esc(og)}" type="image/svg+xml">
<link rel="stylesheet" href="/styles.css">
${affLoader(config)}${jsonld(org)}${extraLd.map(jsonld).join('')}${meta.extra || ''}
</head>`;
}

function crumbs(config, items) {
  return { '@context': 'https://schema.org', '@type': 'BreadcrumbList', itemListElement: items.map((it, i) => ({ '@type': 'ListItem', position: i + 1, name: it.name, item: config.publicOrigin + it.path })) };
}

function marketingShell(meta, body, { config }) {
  return `${head(meta, { config })}<body class="marketing">
<header class="nav">
  <a class="brand" href="/"><span class="logo"></span>Blockle <b>Bots&nbsp;Pro</b></a>
  <nav>
    <a href="/pricing">Pricing</a><a href="/exchanges">Exchanges</a>
    <a href="/affiliates">Affiliates</a>
    <a href="${esc(config.goaffproPortalUrl)}" target="_blank" rel="noopener">Affiliate Portal</a>
    <a href="${esc(config.supportUrl)}">Support</a>
    <a class="cta" href="/auth/start">Sign in</a>
  </nav>
</header>
<main class="market">${body}</main>
<footer class="foot">
  <div class="links">
    <a href="/">Home</a><a href="/pricing">Pricing</a><a href="/exchanges">Exchanges</a><a href="/affiliates">Affiliates</a>
    <a href="${esc(config.goaffproPortalUrl)}" target="_blank" rel="noopener">Affiliate Portal</a>
    <a href="${esc(config.goaffproPortalUrl)}/login" target="_blank" rel="noopener">Affiliate Login</a>
    <a href="/legal/terms">Terms</a><a href="/legal/risk">Risk Disclosure</a>
    <a href="/legal/refund">Refunds</a><a href="/legal/privacy">Privacy</a>
    <a href="/legal/affiliate">Affiliate Agreement</a><a href="${esc(config.supportUrl)}">Help Center</a>
  </div>
  <p class="risk">Trading involves risk of loss. Blockle does not provide financial advice and does not hold customer funds. Spot markets only. Non-custodial: connect a trade-only API key; we can never withdraw. Operated by Alienbeing LLC.</p>
  <div class="badges"><a href="https://affylist.com/products/the-blockle" title="Listed on AffyList" target="_blank" rel="noopener"><img src="https://affylist.com/badge/affylist-v1-dark.svg" alt="Listed on AffyList" width="200" height="54"></a></div>
</footer></body></html>`;
}

function appShell(meta, active, { config }) {
  const nav = (key, href, label, icon) =>
    `<a class="side-link ${key === active ? 'on' : ''}" href="${href}" data-nav="${key}"><i>${svg(icon)}</i><span>${label}</span></a>`;
  // app pages are not indexed (private portal)
  const m = { ...meta, extra: `<meta name="robots" content="noindex,nofollow">` };
  return `${head(m, { config })}<body class="app">
<aside class="sidebar">
  <a class="brand" href="/app"><span class="logo"></span><span>Bots&nbsp;Pro</span></a>
  <nav>
    ${nav('dash', '/app', 'Dashboard', ICON.dash)}
    ${nav('connect', '/app/connect', 'Exchanges', ICON.connect)}
    ${nav('billing', '/app/billing', 'Billing', ICON.billing)}
    ${nav('settings', '/app/settings', 'Settings', ICON.gear)}
    ${nav('affil', '/affiliates/app', 'Affiliates', ICON.affil)}
    ${nav('admin', '/admin', 'Admin', ICON.admin)}
  </nav>
  <div class="side-foot">
    <a class="side-link" href="${esc(config.supportUrl)}"><i>${svg(ICON.support)}</i><span>Support</span></a>
    <button id="signout" class="side-link ghostbtn"><span>Sign out</span></button>
  </div>
</aside>
<div class="app-main">
  <header class="topbar">
    <button id="menu-btn" class="menu-btn" aria-label="Menu">${svg('M4 6h16M4 12h16M4 18h16')}</button>
    <div class="tb-title" id="tb-title">${esc(meta.title || '')}</div>
    <div class="tb-right">
      <span id="plan-chip" class="chip">—</span>
      <div class="notif-wrap"><button id="notif-btn" class="iconbtn" aria-label="Notifications">${svg(ICON.bell)}<span id="notif-badge" class="notif-badge" hidden></span></button><div id="notif-panel" class="notif-panel" hidden></div></div>
      <button id="kill-all" class="kill">Kill switch</button>
      <span id="acct" class="acct"></span>
    </div>
  </header>
  <main id="app-root" data-view="${active === 'dash' ? 'dashboard' : active}" class="content"><div class="loading">Loading…</div></main>
</div>
<script src="/app.js" type="module"></script></body></html>`;
}

export function renderPage(page, { config, plans }) {
  const P = plans;
  const planCard = (id) => {
    const p = P[id];
    const types = Array.isArray(p.botTypes) ? p.botTypes.length : 0;
    return `<div class="plan ${id === 'pro' ? 'featured' : ''}">
      ${id === 'pro' ? '<div class="ribbon">Most powerful</div>' : ''}
      <h3>${p.name}</h3>
      <div class="price">${p.priceMonthly ? '$' + p.priceMonthly + '<small>/mo</small>' : 'Free'}</div>
      ${p.priceYearly ? `<div class="price-yr">or $${p.priceYearly}/yr · save ${Math.round((1 - p.priceYearly / (p.priceMonthly * 12)) * 100)}%</div>` : '<div class="price-yr">no card required</div>'}
      <p>${esc(p.blurb)}</p>
      <ul>
        <li>${p.maxLiveBots === 0 ? 'Paper trading only' : p.maxLiveBots + ' live bots'}</li>
        <li>${p.maxExchanges === Infinity ? 'Unlimited exchanges' : p.maxExchanges + ' exchange' + (p.maxExchanges > 1 ? 's' : '')}</li>
        <li>${id === 'pro' ? 'All ' + types + ' strategies' : p.botTypes.join(', ')}</li>
        ${p.backtesting ? '<li>Backtesting</li>' : ''}${p.webhooks ? '<li>TradingView signals</li>' : ''}
      </ul>
      <a class="cta" href="/auth/start?plan=${id}">${id === 'free' ? 'Start free' : 'Choose ' + p.name}</a>
    </div>`;
  };

  const FAQ = [
    ['Are Blockle Bots Pro trading bots non-custodial?', 'Yes. You connect a trade-only API key to your own exchange account. Bots Pro places spot orders on your behalf but can never deposit or withdraw — any key with withdrawal permission is rejected automatically. You always hold your funds.'],
    ['Which crypto exchanges are supported?', 'Over 80 centralized exchanges, including Binance, Binance.US, Coinbase Advanced, Kraken, OKX, Bybit, KuCoin, Gate, Bitget, MEXC and Crypto.com, plus a long tail of regional and low-KYC venues. Availability depends on your country.'],
    ['What trading strategies can the bots run?', 'Grid, DCA (dollar-cost averaging), rebalancing and TradingView-signal bots, plus systematic strategies reused from Blockle\'s DEX engine: RSI, MACD, Bollinger, breakout, EMA-cross, momentum, mean-reversion, scalp, HODL and more.'],
    ['Does Blockle take a share of my profits?', 'No. Bots Pro is a flat USD subscription billed via PayPal. There is no profit share and no performance fee. Trading can lose money; we make no earnings claims.'],
    ['Can I test without risking real money?', 'Yes. Every bot starts in paper-trading mode with simulated fills and full analytics, so you can watch a strategy before connecting a live key.'],
    ['How do I create a trade-only API key?', 'In your exchange, create an API key with spot trading enabled and withdrawals disabled, then paste it into Bots Pro. We re-check the key\'s permissions and reject any key that can withdraw.'],
  ];
  const faqHtml = `<section class="faq-sec"><h2>Frequently asked questions</h2><div class="faq">${FAQ.map(([q, a]) => `<details><summary>${esc(q)}</summary><p>${esc(a)}</p></details>`).join('')}</div></section>`;
  const faqLd = { '@context': 'https://schema.org', '@type': 'FAQPage', mainEntity: FAQ.map(([q, a]) => ({ '@type': 'Question', name: q, acceptedAnswer: { '@type': 'Answer', text: a } })) };

  const appLd = {
    '@context': 'https://schema.org', '@type': 'SoftwareApplication', name: 'Blockle Bots Pro',
    applicationCategory: 'FinanceApplication', operatingSystem: 'Web',
    description: 'Non-custodial automated crypto trading bots for 80+ centralized exchanges.',
    offers: [
      { '@type': 'Offer', name: 'Free', price: '0', priceCurrency: 'USD' },
      { '@type': 'Offer', name: 'Starter', price: String(P.starter.priceMonthly), priceCurrency: 'USD' },
      { '@type': 'Offer', name: 'Pro', price: String(P.pro.priceMonthly), priceCurrency: 'USD' },
    ],
    featureList: 'Grid bot, DCA bot, Rebalancing bot, TradingView signal bot, Backtesting, Kill switch, Trade-only API keys',
  };

  switch (page) {
    case 'landing':
      return marketingShell(
        { title: 'We Backtest Every Pair on Every Exchange, Daily', path: '/', desc: 'Blockle Bots Pro backtests every pair on every exchange across every strategy, every day, and surfaces the most profitable setups — one tap turns the winner into a non-custodial bot on your own keys. Spot only. Start free with paper trading.', jsonld: [appLd, faqLd, crumbs(config, [{ name: 'Home', path: '/' }])] },
        `
        <section class="hero">
          <div class="eyebrow">Scanned daily · every pair × every exchange × every strategy</div>
          <h1>Every pair. Every exchange.<br><span class="grad">Every strategy — backtested daily.</span></h1>
          <p class="sub">Bots Pro backtests <strong>every pair on every exchange across every strategy</strong>, over the last 30 days, <strong>every day</strong> — then surfaces the most profitable setups. One tap turns the winner into a live bot on <strong>your</strong> Binance.US, Coinbase, Kraken, OKX or KuCoin account, non-custodial, spot only.</p>
          <div class="row">
            <a class="cta big" href="/auth/start?plan=free">Start free — paper trading</a>
            <a class="ghost big" href="/pricing">See plans</a>
          </div>
          <div class="trust"><span class="counter" id="ex-trust">80+</span> exchanges · trade-only keys · withdrawals rejected · one-tap kill switch · no profit share</div>
          <p class="fine">Rankings are hypothetical backtests of past data — past performance is not indicative of future results, and trading can lose money.</p>
        </section>
        <section class="lead-scan">
          <div class="scan-stat"><div class="n">Every</div><div class="l">pair, backtested daily</div></div>
          <div class="scan-stat"><div class="n">Every</div><div class="l">supported exchange</div></div>
          <div class="scan-stat"><div class="n">Every</div><div class="l">strategy</div></div>
          <div class="scan-stat"><div class="n">30d</div><div class="l">of real candles each</div></div>
        </section>
        <section class="grid3">
          <div class="feat"><i>${svg(ICON.shield)}</i><h3>Non-custodial by design</h3><p>Connect a trade-only API key. Any key with withdrawal permission is rejected automatically, and secrets are envelope-encrypted and never shown again.</p></div>
          <div class="feat"><i>${svg(ICON.bot)}</i><h3>15 strategies</h3><p>DCA, grid, rebalance, signal, RSI, MACD, Bollinger, breakout, EMA-cross, momentum, mean-reversion, scalp, HODL, martingale.</p></div>
          <div class="feat"><i>${svg(ICON.chart)}</i><h3>Stats, tabs & graphs</h3><p>A dashboard with P&amp;L curves, win-rate, per-strategy and per-exchange breakdowns, paper-trading analytics and backtesting on Pro.</p></div>
        </section>
        <section class="seo">
          <h2>Automated crypto trading on the exchanges you already use</h2>
          <p>Blockle Bots Pro connects to <strong>80+ centralized exchanges</strong> and automates spot trading with battle-tested strategies. Run a <strong>grid bot</strong> to trade a range, a <strong>DCA bot</strong> to dollar-cost average on a schedule, a <strong>rebalancing bot</strong> to hold target weights, or a <strong>TradingView-signal bot</strong> driven by your own alerts — all with guardrails like stop-loss, take-profit, daily-loss limits, max allocation, and a one-tap kill switch that cancels every open order.</p>
          <h2>You stay in control of your funds</h2>
          <p>Unlike custodial platforms, Bots Pro never holds your crypto. You create a <strong>trade-only API key</strong> on your exchange with withdrawals disabled; we validate it, reject anything that can withdraw, and only ever place spot orders. DEX trading bots stay free in the main Blockle app — Bots Pro adds centralized exchanges.</p>
        </section>
        ${faqHtml}
        <section class="strip"><p>No earnings claims — trading can lose money. Paper-trading results are hypothetical. DEX trading bots stay free in the main Blockle app.</p></section>`,
        { config });

    case 'pricing':
      return marketingShell(
        { title: 'Pricing', path: '/pricing', desc: 'Simple flat USD pricing for automated crypto trading bots — Free paper trading, Starter $19/mo, Pro $49/mo. No profit share, no performance fees. Cancel anytime.', jsonld: [appLd, crumbs(config, [{ name: 'Home', path: '/' }, { name: 'Pricing', path: '/pricing' }])] },
        `
        <section class="pricing">
          <h1>Simple plans. No profit share.</h1>
          <p class="sub">USD subscription via PayPal, billed by Alienbeing LLC. Cancel anytime; a 3-day grace period applies on lapse — holdings are never sold automatically.</p>
          <div class="plans">${planCard('free')}${planCard('starter')}${planCard('pro')}</div>
          <p class="fine">Prices are indicative; the charged amount is set in the PayPal plan. Pro includes priority support via the <a href="${esc(config.supportUrl)}">Blockle Help Center</a>.</p>
        </section>
        ${faqHtml}`,
        { config });

    case 'exchanges':
      return marketingShell(
        { title: 'Supported Exchanges', path: '/exchanges', desc: 'Connect automated trading bots to 80+ crypto exchanges — Binance, Coinbase, Kraken, OKX, Bybit, KuCoin, Gate, Bitget, MEXC, Crypto.com, NonKYC and more. Trade-only keys, spot only.', jsonld: crumbs(config, [{ name: 'Home', path: '/' }, { name: 'Exchanges', path: '/exchanges' }]) },
        `
        <section>
          <h1>Supported exchanges</h1>
          <p class="sub">Connect bots to <strong id="exchange-count">80+</strong> centralized exchanges with a <strong>trade-only</strong> API key (withdrawals disabled). You're responsible for complying with your exchange's terms and local regulations. Availability depends on your country.</p>
          <div class="ex-tools"><input id="exchange-search" class="search" placeholder="Search exchanges…"></div>
          <div id="exchange-list" class="exchanges">Loading…</div>
          <h2>Creating a trade-only key</h2>
          <ol class="guide">
            <li>In your exchange, create a new API key.</li>
            <li>Enable <strong>Spot trading</strong> only. Leave <strong>Withdrawals/Transfers disabled</strong>.</li>
            <li>Optionally restrict the key to our egress IPs (shown in the connect wizard).</li>
            <li>Paste the key and secret into Bots Pro. We re-check permissions and reject any key that can withdraw.</li>
          </ol>
        </section>
        ${faqHtml}
        <script type="module">import {loadExchanges} from '/app.js'; loadExchanges && loadExchanges();</script>`,
        { config });

    case 'affiliates':
      return marketingShell(
        { title: 'Affiliate Program', path: '/affiliates', desc: 'Earn recurring commissions referring traders to Blockle Bots Pro. Powered by GoAffPro — share your link, give a 25% coupon, get paid. Tracking, commissions and payouts handled for you.', jsonld: crumbs(config, [{ name: 'Home', path: '/' }, { name: 'Affiliates', path: '/affiliates' }]) },
        `
        <section class="hero sm">
          <div class="eyebrow">Powered by GoAffPro</div>
          <h1>Refer. Earn recurring.</h1>
          <p class="sub">Share your affiliate link and a <strong>25% off</strong> coupon your audience can use at checkout. GoAffPro handles tracking, commissions and payouts — you just bring the traders.</p>
          <div class="row">
            <a class="cta big" href="${esc(config.goaffproPortalUrl)}/create-account" target="_blank" rel="noopener">Become an affiliate</a>
            <a class="ghost big" href="${esc(config.goaffproPortalUrl)}/login" target="_blank" rel="noopener">Affiliate login</a>
          </div>
          <div class="grid3">
            <div class="feat"><i>${svg(ICON.affil)}</i><h3>Your link + coupon</h3><p>Share your referral link and the <code>${esc(config.affiliateCouponCode)}</code> coupon for ${config.affiliateCouponPercent}% off. Both attribute the sale to you.</p></div>
            <div class="feat"><i>${svg(ICON.chart)}</i><h3>Live dashboard</h3><p>Track clicks, referrals, conversions and commissions in the GoAffPro portal.</p></div>
            <div class="feat"><i>${svg(ICON.billing)}</i><h3>Automatic payouts</h3><p>Commissions and payouts (PayPal) are managed for you in GoAffPro.</p></div>
          </div>
          <p class="fine">By joining you accept the <a href="/legal/affiliate">Affiliate Agreement</a>: no earnings claims, no paid-search bidding on the Blockle/Alienbeing brand, no spam, and you must disclose the paid relationship (FTC).</p>
        </section>`,
        { config });

    // ---- app shell pages ----
    case 'app': return appShell({ title: 'Dashboard', path: '/app' }, 'dash', { config });
    case 'connect': return appShell({ title: 'Exchanges', path: '/app/connect' }, 'connect', { config });
    case 'billing': return appShell({ title: 'Billing', path: '/app/billing' }, 'billing', { config });
    case 'settings': return appShell({ title: 'Settings', path: '/app/settings' }, 'settings', { config });
    case 'affiliatesApp': return appShell({ title: 'Affiliates', path: '/affiliates/app' }, 'affil', { config });
    case 'admin': return appShell({ title: 'Admin', path: '/admin' }, 'admin', { config });

    case 'legalTerms': return marketingShell({ title: 'Terms of Service', path: '/legal/terms' }, `<section class="legal"><h1>Terms of Service</h1><pre>${esc(legal('terms'))}</pre></section>`, { config });
    case 'legalRisk': return marketingShell({ title: 'Risk Disclosure', path: '/legal/risk' }, `<section class="legal"><h1>Risk Disclosure</h1><pre>${esc(legal('risk'))}</pre></section>`, { config });
    case 'legalRefund': return marketingShell({ title: 'Refund Policy', path: '/legal/refund' }, `<section class="legal"><h1>Refund Policy</h1><pre>${esc(legal('refund'))}</pre></section>`, { config });
    case 'legalPrivacy': return marketingShell({ title: 'Privacy Policy', path: '/legal/privacy' }, `<section class="legal"><h1>Privacy Policy</h1><pre>${esc(legal('privacy'))}</pre></section>`, { config });
    case 'legalAffiliate': return marketingShell({ title: 'Affiliate Agreement', path: '/legal/affiliate' }, `<section class="legal"><h1>Affiliate Agreement</h1><pre>${esc(legal('affiliate'))}</pre></section>`, { config });

    case 'notfound': return marketingShell({ title: 'Not found', path: '/404', extra: '<meta name="robots" content="noindex">' }, `<section class="hero"><h1>404</h1><p class="sub">That page doesn't exist. <a href="/">Go home</a>.</p></section>`, { config });
    default: return marketingShell({ title: 'Blockle Bots Pro', path: '/' }, `<section><p>Coming soon.</p></section>`, { config });
  }
}

// 1200×630 Open Graph card, generated as SVG (served at /og.svg).
export function ogImage() {
  return `<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#37e0c8"/><stop offset="1" stop-color="#7c6cff"/></linearGradient>
<radialGradient id="bg" cx="80%" cy="0%" r="90%"><stop offset="0" stop-color="#121a33"/><stop offset="1" stop-color="#070b16"/></radialGradient></defs>
<rect width="1200" height="630" fill="url(#bg)"/>
<rect x="72" y="92" width="64" height="64" rx="18" fill="url(#g)"/>
<text x="156" y="138" font-family="'Space Grotesk',Arial,sans-serif" font-size="40" font-weight="700" fill="#eaf0fb">Blockle Bots Pro</text>
<text x="72" y="300" font-family="'Space Grotesk',Arial,sans-serif" font-size="92" font-weight="700" fill="#eaf0fb">Automated CEX</text>
<text x="72" y="400" font-family="'Space Grotesk',Arial,sans-serif" font-size="92" font-weight="700" fill="url(#g)">trading bots.</text>
<text x="72" y="486" font-family="Arial,sans-serif" font-size="34" fill="#aebad6">80+ exchanges · non-custodial · trade-only keys · spot only</text>
<text x="72" y="556" font-family="Arial,sans-serif" font-size="26" fill="#7c89a8">the.blockle.org · grid · DCA · rebalance · signal · backtesting</text>
</svg>`;
}
