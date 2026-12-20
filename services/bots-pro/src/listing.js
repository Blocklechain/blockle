// Canonical affiliate-directory listing for Blockle Bots Pro. Served as machine-readable JSON
// at /affiliates.json and /.well-known/affiliate.json so directories (AffyList, FindAffiliates)
// and agents can fetch a single source of truth. Mirrors affiliate-listing.yml.
export const AFFILIATE_LISTING = {
  name: 'Blockle bots pro',
  slug: 'blockle-bots-pro',
  url: 'https://the.blockle.org',
  category: 'Finance',
  verified: false,
  commission: { type: 'recurring', rate: '50%', mode: 'percentage', value: 50, currency: 'USD' },
  payout: { frequency: 'monthly' },
  signup_url: 'https://the.blockle.org/affiliates',
  approval: 'manual',
  short_description: 'Trading bots across many centralized exchanges.',
  description: 'Blockle Bots Pro is a non-custodial automated cryptocurrency trading platform that connects to over 80 centralized exchanges, including Binance, Coinbase, Kraken, OKX, and Bybit. Featuring 15 automated trading strategies, including Grid, DCA, RSI, MACD, and portfolio rebalancing, it helps users automate spot trading around the clock. Users retain full control of their funds through trade-only API keys, with paper trading, analytics, backtesting, and advanced risk controls.',
  agents: { prompt: 'Trading bots cryptocurrency', keywords: ['Trading', 'bots', 'cryptocurrency'] },
  tags: ['Trading. Bots', 'cryptocurrency'],
  submitted_by: '@blocklechain',
  created_at: '2026-12-15',
};
