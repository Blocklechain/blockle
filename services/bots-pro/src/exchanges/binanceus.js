export default {
  id: 'binanceus', name: 'Binance.US', ccxtId: 'binanceus',
  countries: ['US'], needsPassphrase: false, exposesPermissions: true, ratePerSec: 8,
  features: { ws: true, trade: true, spot: true },
  async probePermissions(ex) { return ex.sapiGetAccountApiRestrictions ? ex.sapiGetAccountApiRestrictions() : null; },
};
