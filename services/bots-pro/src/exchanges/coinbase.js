// Coinbase Advanced Trade (CCXT id 'coinbase'). Key+secret; no passphrase on Advanced keys.
export default {
  id: 'coinbase', name: 'Coinbase Advanced', ccxtId: 'coinbase',
  countries: 'all', needsPassphrase: false, exposesPermissions: false, ratePerSec: 8,
  features: { ws: true, trade: true, spot: true },
};
