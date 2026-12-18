// asset_links.dart — the per-chain "Links" registry.
//
// A small, const, PURE-Dart map (no Flutter imports, so it is trivially unit
// testable) of the canonical off-wallet references for every supported chain:
//   • [officialSite] — the coin / network's own home page,
//   • [explorerHome]  — the block explorer's landing page (the same explorer
//     family this wallet already deep-links transactions into, so the two never
//     disagree),
//   • [coingecko]     — the asset's CoinGecko page, ONLY for coins that have a
//     fiat price (never for BLOCK-denominated assets, which have no USD oracle,
//     and omitted where no stable CoinGecko slug is known rather than guessed).
//
// The asset detail screen turns these into tappable tiles. Every URL here is a
// plain https:// origin; the screen still runs each through [isSafeHttpUrl]
// before it opens anything, so a bad entry is dropped, never launched.

/// The external references for one chain.
class ChainLinks {
  const ChainLinks({
    required this.officialSite,
    required this.explorerHome,
    this.coingecko,
  });

  /// The coin / network's own website.
  final String officialSite;

  /// The block explorer's home page (same explorer the tx deep-links use).
  final String explorerHome;

  /// The CoinGecko page for the priced coin, or null when the asset is not
  /// USD-priced (BLOCK) or no stable slug is known (ZKas).
  final String? coingecko;
}

/// Canonical links per chain id (matching [kDisplayChains]). Keys are the
/// lowercase chain ids the registry uses. Native coins only — a token inherits
/// its network's site/explorer and never its own entry here.
const Map<String, ChainLinks> kChainLinks = {
  // Blockle family. BLOCK is BLOCK-denominated: it has no CoinGecko page because
  // there is no BLOCK/USD oracle, which this registry honours by leaving it off.
  'block': ChainLinks(
    officialSite: 'https://blockle.org',
    explorerHome: 'https://blockle.org/explorer',
  ),
  // ZKas is priced via the proxy, but no stable CoinGecko slug is known, so it
  // is omitted rather than guessed.
  'zkas': ChainLinks(
    officialSite: 'https://zkas.info',
    explorerHome: 'https://zkas.info',
  ),
  'kaspa': ChainLinks(
    officialSite: 'https://kaspa.org',
    explorerHome: 'https://explorer.kaspa.org',
    coingecko: 'https://www.coingecko.com/en/coins/kaspa',
  ),

  // EVM networks. The ETH-native L2s point CoinGecko at ether.
  'ethereum': ChainLinks(
    officialSite: 'https://ethereum.org',
    explorerHome: 'https://etherscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/ethereum',
  ),
  'base': ChainLinks(
    officialSite: 'https://base.org',
    explorerHome: 'https://basescan.org',
    coingecko: 'https://www.coingecko.com/en/coins/ethereum',
  ),
  'arbitrum': ChainLinks(
    officialSite: 'https://arbitrum.io',
    explorerHome: 'https://arbiscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/ethereum',
  ),
  'optimism': ChainLinks(
    officialSite: 'https://www.optimism.io',
    explorerHome: 'https://optimistic.etherscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/ethereum',
  ),
  'polygon': ChainLinks(
    officialSite: 'https://polygon.technology',
    explorerHome: 'https://polygonscan.com',
    coingecko: 'https://www.coingecko.com/en/coins/polygon-ecosystem-token',
  ),
  'bnb': ChainLinks(
    officialSite: 'https://www.bnbchain.org',
    explorerHome: 'https://bscscan.com',
    coingecko: 'https://www.coingecko.com/en/coins/binancecoin',
  ),
  'avalanche': ChainLinks(
    officialSite: 'https://www.avax.network',
    explorerHome: 'https://snowtrace.io',
    coingecko: 'https://www.coingecko.com/en/coins/avalanche-2',
  ),
  'hyperevm': ChainLinks(
    officialSite: 'https://hyperliquid.xyz',
    explorerHome: 'https://hyperevmscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/hyperliquid',
  ),

  // UTXO coins.
  'bitcoin': ChainLinks(
    officialSite: 'https://bitcoin.org',
    explorerHome: 'https://mempool.space',
    coingecko: 'https://www.coingecko.com/en/coins/bitcoin',
  ),
  'litecoin': ChainLinks(
    officialSite: 'https://litecoin.org',
    explorerHome: 'https://blockchair.com/litecoin',
    coingecko: 'https://www.coingecko.com/en/coins/litecoin',
  ),
  'dogecoin': ChainLinks(
    officialSite: 'https://dogecoin.com',
    explorerHome: 'https://blockchair.com/dogecoin',
    coingecko: 'https://www.coingecko.com/en/coins/dogecoin',
  ),
  'bitcoincash': ChainLinks(
    officialSite: 'https://bitcoincash.org',
    explorerHome: 'https://blockchair.com/bitcoin-cash',
    coingecko: 'https://www.coingecko.com/en/coins/bitcoin-cash',
  ),
  'zcash': ChainLinks(
    officialSite: 'https://z.cash',
    explorerHome: 'https://mainnet.zcashexplorer.app',
    coingecko: 'https://www.coingecko.com/en/coins/zcash',
  ),

  // Account-model chains.
  'solana': ChainLinks(
    officialSite: 'https://solana.com',
    explorerHome: 'https://solscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/solana',
  ),
  'tron': ChainLinks(
    officialSite: 'https://tron.network',
    explorerHome: 'https://tronscan.org',
    coingecko: 'https://www.coingecko.com/en/coins/tron',
  ),
  'ton': ChainLinks(
    officialSite: 'https://ton.org',
    explorerHome: 'https://tonviewer.com',
    coingecko: 'https://www.coingecko.com/en/coins/the-open-network',
  ),
  'xrp': ChainLinks(
    officialSite: 'https://xrpl.org',
    explorerHome: 'https://xrpscan.com',
    coingecko: 'https://www.coingecko.com/en/coins/ripple',
  ),
  'stellar': ChainLinks(
    officialSite: 'https://stellar.org',
    explorerHome: 'https://stellar.expert/explorer/public',
    coingecko: 'https://www.coingecko.com/en/coins/stellar',
  ),
  'tezos': ChainLinks(
    officialSite: 'https://tezos.com',
    explorerHome: 'https://tzkt.io',
    coingecko: 'https://www.coingecko.com/en/coins/tezos',
  ),
  'cardano': ChainLinks(
    officialSite: 'https://cardano.org',
    explorerHome: 'https://cardanoscan.io',
    coingecko: 'https://www.coingecko.com/en/coins/cardano',
  ),
};

/// Links for [chain], or null when the chain has no registry entry (e.g. a
/// user-added custom EVM network — its explorer comes from its own config, and
/// the detail screen falls back to the per-address explorer link alone).
ChainLinks? chainLinksFor(String chain) => kChainLinks[chain.toLowerCase()];

/// True for a well-formed absolute http(s) URL with a host. Everything the
/// Links section opens is checked here first — only http/https, never a
/// `javascript:` / `data:` / scheme-relative string.
bool isSafeHttpUrl(String? url) {
  if (url == null || url.isEmpty) return false;
  final u = Uri.tryParse(url.trim());
  if (u == null) return false;
  if (!u.isAbsolute) return false;
  if (u.scheme != 'http' && u.scheme != 'https') return false;
  return u.host.isNotEmpty;
}
