export default {
  id: 'kucoin', name: 'KuCoin', ccxtId: 'kucoin',
  countries: 'all', blocked: ['US'], needsPassphrase: true, exposesPermissions: true, ratePerSec: 8,
  features: { ws: true, trade: true, spot: true },
};
