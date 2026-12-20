export default {
  id: 'bybit', name: 'Bybit', ccxtId: 'bybit',
  countries: 'all', blocked: ['US'], needsPassphrase: false, exposesPermissions: true, ratePerSec: 8,
  features: { ws: true, trade: true, spot: true },
  async probePermissions(ex) { return ex.privateGetV5UserQueryApi ? ex.privateGetV5UserQueryApi() : null; },
};
