// widgets/chain_icon.dart — REAL brand logos for every supported chain + token.
//
// Task #136: every native coin and every default/known token renders a real
// brand MARK (inline SVG, drawn fully OFFLINE by the shared AppIcons SVG engine
// — no bundled image files, no remote fetch, CSP-safe), NOT a generated
// initial-disc. BLOCK + every BLOCK-20 token keep the Blockle mark. The colored
// monogram survives ONLY as the fallback for genuinely-unknown imported tokens.
//
// Resolution order (resolve(asset)):
//   • native coin  → kChainLogos[canonicalChainId]            (brand SVG)
//   • known token  → kTokenLogos['chain:ADDR' | 'chain:SYM' | '*:SYM']
//                    → block chain tokens default to the Blockle BLOCK-20 mark
//   • token w/ logoURI → runtime NetworkImage (graceful monogram fallback)
//   • otherwise    → colored monogram (never a broken icon)
//
// Keys match the other three wallets (extension logos.js canonical, web vendor,
// Qt logos.py): canonical chain id for natives; chain+symbol / chain+contract
// for tokens.
import 'package:flutter/material.dart';

import '../ui/app_icons.dart';

/// Brand identity for one chain: disc color, glyph text color, and the short
/// glyph. Retained for the monogram fallback color + legacy callers; the real
/// marks live in [kChainLogos].
class ChainBrand {
  const ChainBrand(this.color, this.glyph, {this.fg = Colors.white});
  final Color color;
  final String glyph;
  final Color fg;
}

/// Legacy brand-color table (keyed by registry chain id). Still the source of
/// the fallback monogram color and used by [chainBrand].
const Map<String, ChainBrand> kChainBrands = {
  'bitcoin': ChainBrand(Color(0xFFF7931A), '₿'),
  'litecoin': ChainBrand(Color(0xFF345D9D), 'Ł'),
  'dogecoin': ChainBrand(Color(0xFFC2A633), 'Ð', fg: Color(0xFF3B2F0B)),
  'bitcoincash': ChainBrand(Color(0xFF0AC18E), '₿'),
  'solana': ChainBrand(Color(0xFF9945FF), 'S'),
  'tron': ChainBrand(Color(0xFFEC0623), 'T'),
  'ton': ChainBrand(Color(0xFF0098EA), 'T'),
  'xrp': ChainBrand(Color(0xFF23292F), 'X'),
  'stellar': ChainBrand(Color(0xFF1B1B2A), '✦'),
  'tezos': ChainBrand(Color(0xFF2C7DF7), 'ꜩ'),
  'cardano': ChainBrand(Color(0xFF0033AD), '₳'),
  'ethereum': ChainBrand(Color(0xFF627EEA), '⧫'),
  'base': ChainBrand(Color(0xFF0052FF), 'B'),
  'arbitrum': ChainBrand(Color(0xFF28A0F0), 'A'),
  'optimism': ChainBrand(Color(0xFFFF0420), 'O'),
  'polygon': ChainBrand(Color(0xFF8247E5), 'P'),
  'bnb': ChainBrand(Color(0xFFF3BA2F), 'B', fg: Color(0xFF2B2300)),
  'avalanche': ChainBrand(Color(0xFFE84142), 'A'),
  'hyperliquid': ChainBrand(Color(0xFF50D2C1), 'H', fg: Color(0xFF06312C)),
  'block': ChainBrand(Color(0xFF7C5CFF), '◈'),
  // The listed small PoW coins. Colours are ours, for legibility and to keep
  // these five apart from each other — not official brand colours.
  'raptoreum': ChainBrand(Color(0xFF2B3A67), 'R'),
  'pepecoin': ChainBrand(Color(0xFF3FA635), 'P'),
  'neoxa': ChainBrand(Color(0xFF1D7A8C), 'N'),
  // Deliberately NOT Dogecoin's gold: Dingocoin shares DOGE's address bytes,
  // so a wallet that makes them look similar invites a lost send.
  'dingocoin': ChainBrand(Color(0xFFB05C2E), 'D'),
  'meowcoin': ChainBrand(Color(0xFF7A3E9D), 'M'),
  'perbug': ChainBrand(Color(0xFF5A4AE3), 'P'),
  // Kaspa — its brand teal. ZKas is shielded Kaspa, so it sits in the same
  // family but a shade deeper to stay distinct from KAS at a glance.
  'kaspa': ChainBrand(Color(0xFF70C7BA), 'K', fg: Color(0xFF06312C)),
  'zkas': ChainBrand(Color(0xFF0B1312), 'Z', fg: Color(0xFF3EE0C6)),
  'xeris': ChainBrand(Color(0xFF0019A5), 'X'),
  // Zcash — its brand gold with a dark "Z". ZKas (above) is a deep near-black
  // teal, so the two "Z" coins never read alike in a list.
  'zcash': ChainBrand(Color(0xFFF4B728), 'Z', fg: Color(0xFF2B2300)),
};

/// The brand-color for [chainId], or null for an unknown / custom network.
ChainBrand? chainBrand(String chainId) => kChainBrands[canonChain(chainId, null)];

// ===========================================================================
// REAL BRAND MARKS — inline SVG (0 0 24 24): a brand-colored disc + a white (or
// brand-fg) vector mark. Rendered by AppIcons.rawSvg (the shared SVG engine).
// ===========================================================================

/// One brand logo: a stable cache [key] + its inline-SVG [svg] body.
class BrandMark {
  const BrandMark(this.key, this.svg);
  final String key;
  final String svg;
}

String _disc(String hex, String body) =>
    '<circle cx="12" cy="12" r="12" fill="$hex"/>$body';

// ---- native-coin marks ----------------------------------------------------
const String _mBtc =
    '<path d="M9 6.8h4.3a2.7 2.7 0 010 5.4H9zM9 12.1h4.7a2.7 2.7 0 010 5.4H9z" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linejoin="round"/>'
    '<path d="M9 6.8v10.7" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round"/>'
    '<path d="M10.8 5.2v1.6M10.8 17.5v1.6M12.8 5.2v1.6M12.8 17.5v1.6" fill="none" stroke="#ffffff" stroke-width="1.4" stroke-linecap="round"/>';
const String _mLtc =
    '<path d="M12.9 6l-2 7" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round"/>'
    '<path d="M10.4 13.1l-1 3.9h5.5" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M8.6 12.5l4-1.5" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round"/>';
const String _mDoge =
    '<path d="M8.6 6.5h3.2a5.5 5.5 0 010 11H8.6z" fill="none" stroke="#2b2300" stroke-width="1.7" stroke-linejoin="round"/>'
    '<path d="M6.8 12h4.6" fill="none" stroke="#2b2300" stroke-width="1.7" stroke-linecap="round"/>';
/*
 * THE BLOCKLE-LISTED SMALL PoW COINS.
 *
 * DRAWN, NOT COPIED. Like the Dogecoin "Ð" and Litecoin "Ł" marks above, these
 * are letterform glyphs we draw in a brand-adjacent colour — not reproductions
 * of each project's logo artwork. That keeps the set visually consistent, keeps
 * the icons offline and CSP-safe like every other mark here, and avoids
 * shipping somebody else's trademarked artwork inside our app.
 *
 * The colours are chosen for legibility and to keep the five distinguishable
 * from each other and from the existing chains. They are NOT claimed to be
 * official brand colours.
 */
// Raptoreum — "R".
const String _mRtm =
    '<path d="M9 17.5V6.5h3.4a3.1 3.1 0 010 6.2H9" fill="none" stroke="#ffffff" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M11.9 12.7l3.3 4.8" fill="none" stroke="#ffffff" stroke-width="1.7" stroke-linecap="round"/>';
// Pepecoin — "P".
const String _mPep =
    '<path d="M9.2 17.5V6.5h3.5a3.2 3.2 0 010 6.4H9.2" fill="none" stroke="#ffffff" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>';
// Neoxa — "N". Its addresses start with G, but the coin is NEOX; the mark
// follows the ticker, as every other mark here does.
const String _mNeox =
    '<path d="M9 17.5V6.5l6 11V6.5" fill="none" stroke="#ffffff" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>';
// Dingocoin — "D". Deliberately NOT the Dogecoin mark: these two share address
// bytes, so making them look alike in a wallet would be actively dangerous.
const String _mDingo =
    '<path d="M9.3 6.5h2.6a5.5 5.5 0 010 11H9.3z" fill="none" stroke="#ffffff" stroke-width="1.8" stroke-linejoin="round"/>';
// Meowcoin — "M".
const String _mMewc =
    '<path d="M8.6 17.5V6.5l3.4 6 3.4-6v11" fill="none" stroke="#ffffff" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>';
// Perbug — ours. A "P" with a bar, to read as a coin mark rather than a letter
// and to sit apart from Pepecoin's plain P.
const String _mPerbug =
    '<path d="M9.6 17.5V6.5h3.3a3.1 3.1 0 010 6.2H9.6" fill="none" stroke="#ffffff" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M7.9 9.3h2.4M7.9 14.1h2.4" fill="none" stroke="#ffffff" stroke-width="1.4" stroke-linecap="round"/>';
const String _mSol =
    '<path d="M8.4 8h8l-1.7 1.7h-8z" fill="#ffffff"/>'
    '<path d="M6.4 11h8l1.7 1.7h-8z" fill="#ffffff"/>'
    '<path d="M8.4 14h8l-1.7 1.7h-8z" fill="#ffffff"/>';
const String _mTron =
    '<path d="M5.5 7.5l9 1.4 2.9 3.1-7.8 6z" fill="none" stroke="#ffffff" stroke-width="1.3" stroke-linejoin="round"/>'
    '<path d="M5.5 7.5l4.1 10.5M14.5 8.9l-4.9 9.1" fill="none" stroke="#ffffff" stroke-width="1.1" stroke-linejoin="round"/>';
const String _mTon =
    '<path d="M6.3 8.8h11.4l-5.7 8.4z" fill="#ffffff"/>'
    '<path d="M12 8.8v8.4M9 8.8l3 8.4 3-8.4" fill="none" stroke="#0098ea" stroke-width="1.1" stroke-linejoin="round"/>';
const String _mXrp =
    '<path d="M6.5 7.5l3.8 3.9a2.4 2.4 0 003.4 0l3.8-3.9" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M6.5 16.5l3.8-3.9a2.4 2.4 0 013.4 0l3.8 3.9" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>';
const String _mXlm =
    '<path d="M12 5c2.2 1.6 3.4 4.1 3.4 7L12 14.6 8.6 12C8.6 9.1 9.8 6.6 12 5z" fill="#ffffff"/>'
    '<circle cx="12" cy="10.2" r="1.2" fill="#1b1b2a"/>'
    '<path d="M9.2 13.6L7.7 17M14.8 13.6L16.3 17" fill="none" stroke="#ffffff" stroke-width="1.3" stroke-linecap="round"/>';
const String _mXtz =
    '<path d="M9.2 9.3h5.6M12 6v9.2a1.9 1.9 0 002 1.9" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M10 6.2h4" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round"/>';
const String _mAda =
    '<circle cx="12" cy="12" r="2" fill="#ffffff"/>'
    '<circle cx="12" cy="6.4" r="1.1" fill="#ffffff"/><circle cx="12" cy="17.6" r="1.1" fill="#ffffff"/>'
    '<circle cx="7.1" cy="9.2" r="1.1" fill="#ffffff"/><circle cx="16.9" cy="9.2" r="1.1" fill="#ffffff"/>'
    '<circle cx="7.1" cy="14.8" r="1.1" fill="#ffffff"/><circle cx="16.9" cy="14.8" r="1.1" fill="#ffffff"/>';
const String _mEth =
    '<path d="M12 3.2l5 8.4-5 2.9-5-2.9z" fill="#ffffff"/>'
    '<path d="M7 12.6l5 2.9 5-2.9-5 8.3z" fill="#ffffff" opacity="0.65"/>';
const String _mPolygon =
    '<path d="M12 5l6.1 3.5v7L12 19l-6.1-3.5v-7z" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linejoin="round"/>'
    '<path d="M12 9l3 1.7v3.6L12 16l-3-1.7v-3.6z" fill="#ffffff"/>';
const String _mAvax =
    '<path d="M12 6l-4.6 11h2.6l1-2.6h2l1 2.6h2.6z" fill="#ffffff"/>'
    '<path d="M11.2 12.3h1.6l-.8-2.1z" fill="#e84142"/>';
const String _mBnb =
    '<path d="M12 6.6l1.9 1.9L12 10.4 10.1 8.5z" fill="#2b2300"/>'
    '<path d="M8.2 10.4l1.9 1.9-1.9 1.9-1.9-1.9z" fill="#2b2300"/>'
    '<path d="M15.8 10.4l1.9 1.9-1.9 1.9-1.9-1.9z" fill="#2b2300"/>'
    '<path d="M12 13.6l1.9 1.9L12 17.4l-1.9-1.9z" fill="#2b2300"/>'
    '<path d="M12 10.3l1.7 1.7L12 13.7 10.3 12z" fill="#2b2300"/>';
const String _mHype =
    '<path d="M8.5 7v10M15.5 7v10" fill="none" stroke="#06312c" stroke-width="1.8" stroke-linecap="round"/>'
    '<path d="M8.5 12.2c2-2.4 5-2.4 7 0" fill="none" stroke="#06312c" stroke-width="1.8" stroke-linecap="round"/>';
// Kaspa — the OFFICIAL Kaspa symbol: the white "K" starburst on the brand teal
// disc. The glyph is Kaspa's own logo polygon (kaspa.org/kaspa-logo.svg),
// transformed from its native 291.78×133.6 artboard into this 0–24 disc.
const String _mKaspa =
    '<path d="M15.46 5.33 L12.98 5.70 L13.69 10.50 L8.49 6.50 L6.97 8.50 '
    'L11.52 12.01 L6.97 15.51 L8.50 17.51 L13.69 13.51 L12.98 18.31 '
    'L15.46 18.68 L16.45 12.01 Z" fill="#ffffff"/>';
// ZKas — the OFFICIAL ZKas coin (zkas.info/logo-192.png): a dark medallion with
// a teal inner ring and the "ZK" monogram — a teal Z with a white K laid over
// its right side. Recreated with this renderer's primitives (no gradients); the
// "ZKAS" wordmark under the monogram is dropped at badge size. The disc itself
// is the dark coin (see kChainLogos), so this body is ring + Z + K only.
const String _mZkas =
    '<circle cx="12" cy="12" r="10.1" fill="none" stroke="#2fd9c2" stroke-width="0.7"/>'
    '<path d="M7 7.6 L12.8 7.6 L7 15.4 L12.8 15.4" fill="none" stroke="#3ee0c6" '
    'stroke-width="2.3" stroke-linejoin="miter"/>'
    '<path d="M13.7 6.9 L13.7 17.3" fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="square"/>'
    '<path d="M13.7 12 L18.2 6.9" fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="square"/>'
    '<path d="M13.7 12 L18.2 17.3" fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="square"/>';
// Xeris (XRS) — the OFFICIAL Xeris mark (xerisweb.com/logos/LogoDark.png): a
// radial burst of rounded strokes — a central X crossed by four cardinal ticks.
// Recreated here with this renderer's primitives on the Xeris-blue disc.
const String _mXeris =
    '<path d="M7.5 7.5L16.5 16.5M16.5 7.5L7.5 16.5" fill="none" stroke="#eef2ff" stroke-width="2" stroke-linecap="round"/>'
    '<path d="M12 2.9v3.5M12 17.6v3.5M2.9 12h3.5M17.6 12h3.5" fill="none" stroke="#eef2ff" stroke-width="2" stroke-linecap="round"/>';
// Zcash — a drawn "Z" letterform (a Z with top/bottom centre ticks), in the
// brand-dark colour on the gold disc. Like the other marks here it is drawn, not
// a reproduction of Zcash's logo artwork, keeping the icon offline + CSP-safe.
const String _mZec =
    '<path d="M7.8 7.6h8.4l-8.4 8.8h8.4" fill="none" stroke="#2b2300" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M12 5.4v2.2M12 16.4v2.2" fill="none" stroke="#2b2300" stroke-width="1.7" stroke-linecap="round"/>';
// The Blockle mark (native BLOCK + every BLOCK-20 token).
const String _mBlock =
    '<path d="M12 5.2l6.5 3.65v7.3L12 19.8l-6.5-3.65v-7.3z" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linejoin="round"/>'
    '<path d="M12 12.4l6.5-3.9M12 12.4v7.3M12 12.4L5.5 8.5" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linejoin="round"/>';

/// Native-coin brand marks, keyed by canonical chain id. EVM L2s reuse the ETH
/// diamond on their own brand disc so they are distinguishable at a glance.
final Map<String, BrandMark> kChainLogos = {
  'bitcoin': BrandMark('brand:bitcoin', _disc('#f7931a', _mBtc)),
  'litecoin': BrandMark('brand:litecoin', _disc('#345d9d', _mLtc)),
  'dogecoin': BrandMark('brand:dogecoin', _disc('#c2a633', _mDoge)),
  'bitcoincash': BrandMark('brand:bitcoincash', _disc('#0ac18e', _mBtc)),
  'zcash': BrandMark('brand:zcash', _disc('#f4b728', _mZec)),
  'raptoreum': BrandMark('brand:raptoreum', _disc('#2b3a67', _mRtm)),
  'pepecoin': BrandMark('brand:pepecoin', _disc('#3fa635', _mPep)),
  'neoxa': BrandMark('brand:neoxa', _disc('#1d7a8c', _mNeox)),
  'dingocoin': BrandMark('brand:dingocoin', _disc('#b05c2e', _mDingo)),
  'meowcoin': BrandMark('brand:meowcoin', _disc('#7a3e9d', _mMewc)),
  'perbug': BrandMark('brand:perbug', _disc('#5a4ae3', _mPerbug)),
  'kaspa': BrandMark('brand:kaspa', _disc('#70c7ba', _mKaspa)),
  'zkas': BrandMark('brand:zkas', _disc('#0b1312', _mZkas)),
  'xeris': BrandMark('brand:xeris', _disc('#0019a5', _mXeris)),
  'solana': BrandMark('brand:solana', _disc('#9945ff', _mSol)),
  'tron': BrandMark('brand:tron', _disc('#ef0027', _mTron)),
  'ton': BrandMark('brand:ton', _disc('#0098ea', _mTon)),
  'xrp': BrandMark('brand:xrp', _disc('#23292f', _mXrp)),
  'stellar': BrandMark('brand:stellar', _disc('#1b1b2a', _mXlm)),
  'tezos': BrandMark('brand:tezos', _disc('#2c7df7', _mXtz)),
  'cardano': BrandMark('brand:cardano', _disc('#0033ad', _mAda)),
  'ethereum': BrandMark('brand:ethereum', _disc('#627eea', _mEth)),
  'base': BrandMark('brand:base', _disc('#0052ff', _mEth)),
  'arbitrum': BrandMark('brand:arbitrum', _disc('#28a0f0', _mEth)),
  'optimism': BrandMark('brand:optimism', _disc('#ff0420', _mEth)),
  'polygon': BrandMark('brand:polygon', _disc('#8247e5', _mPolygon)),
  'bnb': BrandMark('brand:bnb', _disc('#f3ba2f', _mBnb)),
  'avalanche': BrandMark('brand:avalanche', _disc('#e84142', _mAvax)),
  'hyperliquid': BrandMark('brand:hyperliquid', _disc('#50d2c1', _mHype)),
  'block': BrandMark('brand:block', _disc('#7c5cff', _mBlock)),
};

// ---- token marks -----------------------------------------------------------
const String _mUsdt =
    '<path d="M7.5 8.2h9" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round"/>'
    '<path d="M12 8.2v2.2" fill="none" stroke="#ffffff" stroke-width="1.5"/>'
    '<ellipse cx="12" cy="11.6" rx="3.6" ry="1.5" fill="none" stroke="#ffffff" stroke-width="1.3"/>'
    '<path d="M12 11.9v4.9" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linecap="round"/>';
const String _mUsdc =
    '<circle cx="12" cy="12" r="5.6" fill="none" stroke="#ffffff" stroke-width="1.3"/>'
    '<path d="M12 8v8" fill="none" stroke="#ffffff" stroke-width="1.2" stroke-linecap="round"/>'
    '<path d="M13.6 9.8c-.4-.7-1-1-1.8-1-1 0-1.8.6-1.8 1.5 0 2 3.6 1 3.6 3 0 .9-.8 1.5-1.8 1.5-.8 0-1.5-.3-1.9-1" fill="none" stroke="#ffffff" stroke-width="1.2" stroke-linecap="round" stroke-linejoin="round"/>';
const String _mLink =
    '<path d="M12 6.4l4.4 2.55v5.1L12 16.6l-4.4-2.55v-5.1z" fill="none" stroke="#ffffff" stroke-width="1.6" stroke-linejoin="round"/>';
const String _mDai =
    '<path d="M8.4 6.5h3.4a5.5 5.5 0 010 11H8.4z" fill="none" stroke="#6b4e00" stroke-width="1.7" stroke-linejoin="round"/>'
    '<path d="M6.6 12h5" fill="none" stroke="#6b4e00" stroke-width="1.7" stroke-linecap="round"/>';
const String _mXaut =
    '<path d="M6.5 14.5l1.4-3.2h8.2l1.4 3.2z" fill="#ffffff"/>'
    '<path d="M9.3 11.3l-.8 3.2M14.7 11.3l.8 3.2M11.2 11.3l-.3 3.2M12.8 11.3l.3 3.2" fill="none" stroke="#d4af37" stroke-width="0.8"/>';
const String _mUsdb =
    '<path d="M12 6.5v11" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round"/>'
    '<path d="M14.4 8.6c-.5-.9-1.4-1.3-2.4-1.3-1.3 0-2.4.8-2.4 2 0 2.6 4.9 1.4 4.9 4 0 1.2-1.1 2-2.5 2-1.1 0-2-.5-2.5-1.4" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>';
const String _mWorld =
    '<circle cx="12" cy="12" r="5.6" fill="none" stroke="#ffffff" stroke-width="1.3"/>'
    '<path d="M6.4 12h11.2M12 6.4c2 2.2 2 9 0 11.2M12 6.4c-2 2.2-2 9 0 11.2" fill="none" stroke="#ffffff" stroke-width="1.2"/>';

/// Known-token brand marks. Keyed `chain:SYMBOL` / `chain:0xADDR` (contract
/// specific) and `*:SYMBOL` (any chain). BLOCK-chain tokens without a specific
/// mark fall through to the Blockle BLOCK-20 mark (`block:*`).
final Map<String, BrandMark> kTokenLogos = {
  // real-oracle stables + known ERC-20s — same brand mark on every chain.
  '*:USDT': BrandMark('token:usdt', _disc('#26a17b', _mUsdt)),
  '*:USDC': BrandMark('token:usdc', _disc('#2775ca', _mUsdc)),
  '*:USDC.E': BrandMark('token:usdc', _disc('#2775ca', _mUsdc)),
  '*:USDBC': BrandMark('token:usdc', _disc('#2775ca', _mUsdc)),
  '*:DAI': BrandMark('token:dai', _disc('#f4b731', _mDai)),
  '*:LINK': BrandMark('token:link', _disc('#2a5ada', _mLink)),
  '*:XAUT': BrandMark('token:xaut', _disc('#d4af37', _mXaut)),
  '*:POL': BrandMark('token:pol', _disc('#8247e5', _mPolygon)),
  '*:MATIC': BrandMark('token:pol', _disc('#8247e5', _mPolygon)),
  // Blockle-chain tokens keep the Blockle marks (never a BLOCK-derived $).
  'block:USDB': BrandMark('token:usdb', _disc('#7c5cff', _mUsdb)),
  'block:WORLD': BrandMark('token:world', _disc('#7c5cff', _mWorld)),
  'block:*': BrandMark('brand:block', _disc('#7c5cff', _mBlock)),
  // WBLOCK (Solana wrap) + bare BLOCK keep the Blockle mark on any chain.
  '*:WBLOCK': BrandMark('brand:block', _disc('#7c5cff', _mBlock)),
  '*:BLOCK': BrandMark('brand:block', _disc('#7c5cff', _mBlock)),
};

/// Canonical chain id for [chainId] (a registry id or an adapter id/ticker),
/// optionally disambiguated by a native [symbol]. Mirrors the JS CHAIN_ALIAS.
String canonChain(String chainId, String? symbol) {
  final c = chainId.toLowerCase();
  if (kChainLogos.containsKey(c)) return c;
  const alias = {
    'btc': 'bitcoin', 'xbt': 'bitcoin',
    'ltc': 'litecoin',
    'doge': 'dogecoin',
    'bch': 'bitcoincash', 'bitcoin-cash': 'bitcoincash',
    'zec': 'zcash',
    'sol': 'solana',
    'trx': 'tron',
    'xlm': 'stellar',
    'xtz': 'tezos',
    'ada': 'cardano',
    'eth': 'ethereum',
    'matic': 'polygon', 'pol': 'polygon',
    'avax': 'avalanche',
    'bsc': 'bnb', 'binance': 'bnb',
    'hype': 'hyperliquid', 'hyperevm': 'hyperliquid',
    'rtm': 'raptoreum',
    'pep': 'pepecoin',
    'neox': 'neoxa',
    'dingo': 'dingocoin',
    'mewc': 'meowcoin',
    'kas': 'kaspa',
    'xrs': 'xeris',
    // ZKAS is both the chain id and the ticker, like PERBUG below — no alias.
    // PERBUG is both the chain id and the ticker, so no alias is needed — it
    // is listed here only so the next reader does not go looking for one.
  };
  return alias[c] ?? alias[(symbol ?? '').toLowerCase()] ?? c;
}

/// The SPECIFIC known-token brand mark for a token on [chain] (canonical) with
/// [symbol] and optional contract [address], or null when the token has no
/// specific mark. The generic BLOCK-20 Blockle fallback (`block:*`) is applied
/// by [AssetIcon] only AFTER a runtime logoURI, so custom BLOCK-20 logos survive.
BrandMark? tokenMark(String chain, String symbol, {String? address}) {
  final s = symbol.toUpperCase();
  if (address != null && address.isNotEmpty) {
    final byAddr = kTokenLogos['$chain:${address.toLowerCase()}'];
    if (byAddr != null) return byAddr;
  }
  return kTokenLogos['$chain:$s'] ?? kTokenLogos['*:$s'];
}

/// Deterministic, pleasant fallback color for a token (or unknown chain) with
/// no logo — derived from its symbol so the same token always gets the same
/// color across the UI.
Color monogramColor(String seed) {
  var h = 0;
  for (final cu in seed.toUpperCase().codeUnits) {
    h = (h * 31 + cu) & 0x7fffffff;
  }
  const palette = [
    Color(0xFF7C5CFF),
    Color(0xFF37E0C8),
    Color(0xFF4ADE80),
    Color(0xFFFB7185),
    Color(0xFFF7931A),
    Color(0xFF627EEA),
    Color(0xFFF3BA2F),
    Color(0xFF9945FF),
  ];
  return palette[h % palette.length];
}

String _initial(String s) => s.trim().isNotEmpty ? s.trim()[0].toUpperCase() : '?';

Widget _monogram(String label, double radius, {FontWeight weight = FontWeight.w800}) =>
    CircleAvatar(
      radius: radius,
      backgroundColor: monogramColor(label),
      child: Text(_initial(label),
          style: TextStyle(
              color: Colors.white, fontWeight: weight, fontSize: radius * 0.9)),
    );

/// The icon for a CHAIN (native asset). A real brand mark for every supported
/// chain, rendered fully offline; an unknown / custom network falls back to a
/// colored monogram of the chain symbol/id.
class ChainIcon extends StatelessWidget {
  const ChainIcon(this.chainId, {super.key, this.symbol, this.radius = 14});
  final String chainId;
  final String? symbol;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final mark = kChainLogos[canonChain(chainId, symbol)];
    if (mark != null) {
      return AppIcons.rawSvg(mark.key, mark.svg, size: radius * 2);
    }
    return _monogram(symbol ?? chainId, radius);
  }
}

/// The icon for an ASSET — a native chain coin or a token. A known token renders
/// its real brand mark; otherwise a token with a [logoUri] renders it at runtime
/// (NetworkImage) with a graceful colored-monogram fallback; a genuinely-unknown
/// token with no logo falls back to a monogram. Never a broken/placeholder icon.
class AssetIcon extends StatelessWidget {
  const AssetIcon({
    super.key,
    required this.chainId,
    required this.symbol,
    this.isToken = false,
    this.logoUri,
    this.address,
    this.radius = 14,
  });

  final String chainId;
  final String symbol;
  final bool isToken;
  final String? logoUri;
  final String? address;
  final double radius;

  @override
  Widget build(BuildContext context) {
    if (!isToken) {
      return ChainIcon(chainId, symbol: symbol, radius: radius);
    }
    final canon = canonChain(chainId, symbol);
    final mark = tokenMark(canon, symbol, address: address);
    if (mark != null) {
      return AppIcons.rawSvg(mark.key, mark.svg, size: radius * 2);
    }
    final uri = logoUri;
    if (uri == null || uri.isEmpty) {
      // BLOCK-20 tokens with no logo + no specific mark keep the Blockle mark
      // (they are Blockle-chain assets); other unknown tokens get a monogram.
      if (canon == 'block') {
        final b = kTokenLogos['block:*']!;
        return AppIcons.rawSvg(b.key, b.svg, size: radius * 2);
      }
      return _monogram(symbol, radius, weight: FontWeight.w700);
    }
    return CircleAvatar(
      radius: radius,
      backgroundColor: monogramColor(symbol),
      // foregroundImage draws over the monogram; on load error it is simply not
      // shown, leaving the monogram fallback visible (never a broken icon).
      foregroundImage: NetworkImage(uri),
      child: Text(_initial(symbol),
          style: TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              fontSize: radius * 0.85)),
    );
  }
}
