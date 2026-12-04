// Curated, vetted trusted-dApp directory — the server-maintained seed that powers the in-app
// browser homepage (#129). Third-party entries are well-known, audited, non-custodial protocols
// only, so the directory is a SAFE default pairing with the mandatory connect-time security
// screening (#127).
//
// FIRST-PARTY ENTRIES ARE HELD TO THE SAME CUSTODY RULE, NOT THE SAME TRACK RECORD. A Blockle
// property may be listed before it is old enough or large enough to be "well known" — but only if
// it is non-custodial in the same sense the rest of this list is. It does not get a higher
// `popularity` for being ours: ranking above an audited protocol on the strength of ownership is
// how a curated directory becomes an advert, and the whole value of this list to a user is that
// it is not one.
//
// ONE DECLARED EXCEPTION TO BOTH HALVES OF THAT RULE: `blockle-exchange`.
//
// It is CUSTODIAL — the venue holds customer balances, which every other entry on this list,
// first-party included, does not — and it is ranked FIRST, above audited protocols, on the
// operator's instruction rather than on merit. Both deviations are recorded here instead of being
// quietly absorbed, because the rule above is the only thing that makes the rest of the list
// trustworthy, and an undocumented exception to it is indistinguishable from the rule having been
// abandoned.
//
// What follows from it, and what the client must therefore do: a custodial venue is NOT covered by
// the reasoning that makes this directory a safe default. Connect-time screening (#127) checks the
// origin, not the custody model, so it cannot tell a user that their funds sit on someone else's
// balance sheet once deposited. If the tile is going to be first, the user deserves to know that
// much from the tile itself — see `custodial: true` below, which the browser homepage should
// surface rather than ignore.
//
// Each entry:
//   id         stable slug (the key the open-counter increments; the GET handler only accepts
//              /open ids that exist in THIS list, so the pseudonymous counter can't be polluted)
//   name       display name
//   url        canonical https origin of the dApp
//   chains[]   the chain(s) the dApp operates on (matches the wallet's chain ids/families)
//   icon       emoji/short glyph fallback for the tile (the client may swap in its own asset set)
//   popularity curated BASE rank (higher = featured sooner). Live per-dapp open counts are OVERLAID
//              on top of this base in the GET handler, so the order is the curated one when counts
//              are sparse and becomes user-popularity-driven once opens accrue.
//
// Ordering here is the curated default (most-featured first). Keep it stable — the GET handler's
// tiebreak falls back to this array order when two dApps have the same effective score.
export const CURATED_DAPPS = [
  // First by instruction, not by rank. Custodial — see the declared exception above.
  { id: 'blockle-exchange', name: 'Blockle Exchange', url: 'https://exchange.blockle.org',
    chains: ['block', 'bitcoin', 'ethereum', 'solana', 'tron'], icon: '🏛️', popularity: 101,
    custodial: true },
  { id: 'uniswap',     name: 'Uniswap',     url: 'https://app.uniswap.org',   chains: ['ethereum', 'evm'],   icon: '🦄', popularity: 100 },
  { id: 'jupiter',     name: 'Jupiter',     url: 'https://jup.ag',            chains: ['solana'],            icon: '🪐', popularity: 96 },
  { id: 'aave',        name: 'Aave',        url: 'https://app.aave.com',      chains: ['ethereum', 'evm'],   icon: '👻', popularity: 94 },
  { id: 'raydium',     name: 'Raydium',     url: 'https://raydium.io',        chains: ['solana'],            icon: '⚡', popularity: 92 },
  { id: 'pancakeswap', name: 'PancakeSwap', url: 'https://pancakeswap.finance', chains: ['bnb', 'evm'],      icon: '🥞', popularity: 90 },
  { id: 'curve',       name: 'Curve',       url: 'https://curve.finance',     chains: ['ethereum', 'evm'],   icon: '🌀', popularity: 86 },
  { id: 'lido',        name: 'Lido',        url: 'https://stake.lido.fi',     chains: ['ethereum', 'evm'],   icon: '🛡️', popularity: 84 },
  { id: 'orca',        name: 'Orca',        url: 'https://www.orca.so',       chains: ['solana'],            icon: '🐋', popularity: 82 },
  { id: 'stonfi',      name: 'STON.fi',     url: 'https://app.ston.fi',       chains: ['ton'],               icon: '💎', popularity: 78 },
  { id: 'sunswap',     name: 'SunSwap',     url: 'https://sun.io',            chains: ['tron'],              icon: '☀️', popularity: 76 },
  // First-party. Non-custodial on the same terms as the rest of this list: the upload fee and
  // subscriptions go to a receive-only treasury, tips go wallet-to-wallet and never touch an
  // address song.money controls, and a listener needs no wallet at all. Ranked below every
  // audited protocol above it on purpose — see the note at the top of this file.
  { id: 'songmoney',   name: 'song.money',  url: 'https://song.money',        chains: ['solana'],            icon: '🎧', popularity: 74 },
];

// Fast lookup used by the /open handler to reject ids that aren't in the vetted set.
export const CURATED_DAPP_IDS = new Set(CURATED_DAPPS.map((d) => d.id));
