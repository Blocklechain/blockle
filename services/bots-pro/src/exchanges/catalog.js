// Long-tail exchange catalog. Each entry is a plain descriptor consumed by the registry and
// driven by the shared CCXT-backed base adapter (spot only). The 11 curated exchanges in
// index.js (with custom permission probes) take precedence; this adds breadth — major and
// small CEXes alike. Keep it data-only: adding a venue = one line here.
//
// Fields: id, name, ccxtId, needsPassphrase?, blocked? (ISO-2 list), usOnly?, exposesPermissions?
// Defaults: exposesPermissions:false (=> the user confirms withdrawals are disabled, the
// safe path), countries:'all' unless `blocked`/`usOnly` says otherwise. DERIVATIVES-ONLY
// venues are deliberately excluded (hard rule: spot markets only).
//
// US availability is conservative: non-US venues are blocked:['US'] by default; only venues
// known to serve US retail spot are left open (usOk:true).
const G = { ws: true, trade: true, spot: true };

export const CATALOG = [
  // ---- US-available spot venues (no US block) ----
  { id: 'coinbaseexchange', name: 'Coinbase Exchange', ccxtId: 'coinbaseexchange', needsPassphrase: true, usOk: true },
  { id: 'gemini', name: 'Gemini', ccxtId: 'gemini', usOk: true },
  { id: 'bitstamp', name: 'Bitstamp', ccxtId: 'bitstamp', usOk: true },
  { id: 'okcoin', name: 'OKCoin', ccxtId: 'okcoin', needsPassphrase: true, usOk: true },

  // ---- major global spot CEXes ----
  { id: 'htx', name: 'HTX (Huobi)', ccxtId: 'htx' },
  { id: 'bingx', name: 'BingX', ccxtId: 'bingx' },
  { id: 'bitmart', name: 'BitMart', ccxtId: 'bitmart' },
  { id: 'bitfinex', name: 'Bitfinex', ccxtId: 'bitfinex' },
  { id: 'poloniex', name: 'Poloniex', ccxtId: 'poloniex' },
  { id: 'hitbtc', name: 'HitBTC', ccxtId: 'hitbtc' },
  { id: 'woo', name: 'WOO X', ccxtId: 'woo' },
  { id: 'whitebit', name: 'WhiteBIT', ccxtId: 'whitebit' },
  { id: 'phemex', name: 'Phemex', ccxtId: 'phemex' },
  { id: 'ascendex', name: 'AscendEX', ccxtId: 'ascendex' },
  { id: 'xt', name: 'XT.COM', ccxtId: 'xt' },
  { id: 'coinex', name: 'CoinEx', ccxtId: 'coinex' },
  { id: 'lbank', name: 'LBank', ccxtId: 'lbank' },
  { id: 'digifinex', name: 'DigiFinex', ccxtId: 'digifinex' },
  { id: 'bitrue', name: 'Bitrue', ccxtId: 'bitrue' },
  { id: 'probit', name: 'ProBit', ccxtId: 'probit' },
  { id: 'latoken', name: 'LATOKEN', ccxtId: 'latoken' },
  { id: 'bitvavo', name: 'Bitvavo', ccxtId: 'bitvavo', countries: ['EU', 'NL', 'GB', 'DE', 'FR', 'ES', 'IT'] },
  { id: 'cex', name: 'CEX.IO', ccxtId: 'cex' },
  { id: 'exmo', name: 'EXMO', ccxtId: 'exmo' },
  { id: 'coinmetro', name: 'CoinMetro', ccxtId: 'coinmetro' },
  { id: 'hollaex', name: 'HollaEx', ccxtId: 'hollaex' },
  { id: 'p2b', name: 'P2B', ccxtId: 'p2b' },
  { id: 'novadax', name: 'NovaDAX', ccxtId: 'novadax' },
  { id: 'oceanex', name: 'OceanEx', ccxtId: 'oceanex' },
  { id: 'timex', name: 'TimeX', ccxtId: 'timex' },
  { id: 'fmfwio', name: 'FMFW.io', ccxtId: 'fmfwio' },
  { id: 'cryptomus', name: 'Cryptomus', ccxtId: 'cryptomus' },
  { id: 'hashkey', name: 'HashKey', ccxtId: 'hashkey' },
  { id: 'tradeogre', name: 'TradeOgre', ccxtId: 'tradeogre' },
  { id: 'blofin', name: 'BloFin', ccxtId: 'blofin', needsPassphrase: true },
  { id: 'bit2c', name: 'Bit2C', ccxtId: 'bit2c' },
  { id: 'bitbns', name: 'BitBNS', ccxtId: 'bitbns' },
  { id: 'bitteam', name: 'BIT.TEAM', ccxtId: 'bitteam' },
  { id: 'oxfun', name: 'OX.FUN', ccxtId: 'oxfun' },
  { id: 'onetrading', name: 'One Trading', ccxtId: 'onetrading' },
  { id: 'bitopro', name: 'BitoPro', ccxtId: 'bitopro' },
  { id: 'coinmate', name: 'CoinMate', ccxtId: 'coinmate' },
  // No-KYC / low-KYC spot venues (explicitly requested). ccxtId may be absent from the
  // installed ccxt build; when so, makeAdapter() falls back to the paper FixtureAdapter and a
  // custom REST adapter is needed before live trading. Listed so users can connect + paper.
  { id: 'nonkyc', name: 'NonKYC', ccxtId: 'nonkyc' },
  { id: 'xeggex', name: 'XeggeX', ccxtId: 'xeggex' },
  { id: 'xendris', name: 'Xendris', ccxtId: 'xendris' },

  // ---- regional spot CEXes (by country) ----
  { id: 'upbit', name: 'Upbit', ccxtId: 'upbit', countries: ['KR'] },
  { id: 'bithumb', name: 'Bithumb', ccxtId: 'bithumb', countries: ['KR'] },
  { id: 'coinone', name: 'Coinone', ccxtId: 'coinone', countries: ['KR'] },
  { id: 'bitflyer', name: 'bitFlyer', ccxtId: 'bitflyer', countries: ['JP'] },
  { id: 'bitbank', name: 'bitbank', ccxtId: 'bitbank', countries: ['JP'] },
  { id: 'coincheck', name: 'Coincheck', ccxtId: 'coincheck', countries: ['JP'] },
  { id: 'zaif', name: 'Zaif', ccxtId: 'zaif', countries: ['JP'] },
  { id: 'btcbox', name: 'BtcBox', ccxtId: 'btcbox', countries: ['JP'] },
  { id: 'coinsph', name: 'Coins.ph', ccxtId: 'coinsph', countries: ['PH'] },
  { id: 'indodax', name: 'INDODAX', ccxtId: 'indodax', countries: ['ID'] },
  { id: 'tokocrypto', name: 'Tokocrypto', ccxtId: 'tokocrypto', countries: ['ID'] },
  { id: 'luno', name: 'Luno', ccxtId: 'luno', countries: ['ZA', 'GB', 'MY', 'NG', 'ID'] },
  { id: 'independentreserve', name: 'Independent Reserve', ccxtId: 'independentreserve', countries: ['AU', 'NZ', 'SG'] },
  { id: 'coinspot', name: 'CoinSpot', ccxtId: 'coinspot', countries: ['AU'] },
  { id: 'btcmarkets', name: 'BTC Markets', ccxtId: 'btcmarkets', countries: ['AU'] },
  { id: 'ndax', name: 'NDAX', ccxtId: 'ndax', countries: ['CA'] },
  { id: 'bitso', name: 'Bitso', ccxtId: 'bitso', countries: ['MX', 'AR', 'CO', 'BR'] },
  { id: 'mercado', name: 'Mercado Bitcoin', ccxtId: 'mercado', countries: ['BR'] },
  { id: 'paymium', name: 'Paymium', ccxtId: 'paymium', countries: ['FR', 'EU'] },
  { id: 'zonda', name: 'Zonda', ccxtId: 'zonda', countries: ['PL', 'EU'] },
  { id: 'wavesexchange', name: 'Waves.Exchange', ccxtId: 'wavesexchange' },
  { id: 'yobit', name: 'YoBit', ccxtId: 'yobit' },
  { id: 'bigone', name: 'BigONE', ccxtId: 'bigone' },
  { id: 'coincatch', name: 'CoinCatch', ccxtId: 'coincatch' },
  { id: 'defx', name: 'DefX', ccxtId: 'defx' },
  { id: 'derive', name: 'Derive', ccxtId: 'derive' },
  { id: 'foxbit', name: 'Foxbit', ccxtId: 'foxbit', countries: ['BR'] },
];

// Normalize a catalog descriptor into a full registry meta.
export function toMeta(d) {
  const blocked = d.usOk ? (d.blocked || []) : (d.blocked || (d.countries ? undefined : ['US']));
  return {
    id: d.id, name: d.name, ccxtId: d.ccxtId,
    countries: d.countries || 'all',
    blocked: d.countries ? undefined : blocked, // a country-whitelist venue needs no blocklist
    needsPassphrase: !!d.needsPassphrase,
    exposesPermissions: d.exposesPermissions ?? false, // long-tail => declared no-withdraw path
    ratePerSec: d.ratePerSec || 6,
    features: d.features || G,
    catalog: true,
  };
}
