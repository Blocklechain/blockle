// Binance (global). Exposes key permissions via SAPI, so we can enforce the no-withdrawal
// rule from the API (source:'api'), not just a user declaration.
export default {
  id: 'binance', name: 'Binance', ccxtId: 'binance',
  countries: 'all', blocked: ['US'], // US users use Binance.US
  needsPassphrase: false, exposesPermissions: true, ratePerSec: 10,
  features: { ws: true, trade: true, spot: true },
  async probePermissions(ex) { return ex.sapiGetAccountApiRestrictions(); },
};
