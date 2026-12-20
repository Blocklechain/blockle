// OKX requires a passphrase alongside key+secret.
export default {
  id: 'okx', name: 'OKX', ccxtId: 'okx',
  countries: 'all', blocked: ['US'], needsPassphrase: true, exposesPermissions: true, ratePerSec: 8,
  features: { ws: true, trade: true, spot: true },
};
