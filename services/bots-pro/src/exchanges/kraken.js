export default {
  id: 'kraken', name: 'Kraken', ccxtId: 'kraken',
  countries: 'all', needsPassphrase: false, exposesPermissions: true, ratePerSec: 6,
  features: { ws: true, trade: true, spot: true },
  // Kraken key permissions aren't cleanly queryable via a single CCXT call; we validate by a
  // balance read and require the user to declare withdrawals are disabled (source:'declared').
};
