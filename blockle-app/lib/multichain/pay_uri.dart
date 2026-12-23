// pay_uri.dart — the "Blockle Pay" payment-request codec.
//
// ONE portable string that encodes "pay me <amount> <asset> on <chain> to
// <address>", for a QR a merchant can show on screen OR print on paper, and for
// a deep link shared wallet-to-wallet. A Blockle wallet that scans/opens it
// pre-fills the Send flow and asks the payer to sign — the request never carries
// a signature, a key, or a price, so it is safe to print and share publicly.
//
// WHY NO PRICE IS ENCODED. A fiat figure baked into the QR would be stale the
// moment it is printed and is attacker-controllable. The payer's wallet instead
// resolves the LIVE price of (asset × amount) at scan time through the hardened
// PriceService and shows it before they sign. The request carries only WHAT is
// owed (asset + amount), never WHAT IT IS WORTH.
//
// PURE: no Flutter, no network, no clock — just parse/format. Fully unit-tested.
//
// Scheme (query form, URI-escaped values):
//   blockle:pay?v=1&chain=<id>&to=<address>&sym=<SYMBOL>
//             [&token=<contract>&dec=<n>][&amount=<human-decimal>]
//             [&label=<text>][&memo=<text>]
//
// - `chain`  required — the chain id (block, kaspa, zkas, ethereum, …).
// - `to`     required — the recipient address, verbatim.
// - `sym`    required — the asset ticker shown to the payer (BLOCK, KAS, USDC…).
// - `token`  present ⇒ this is a TOKEN request (BLOCK-20 / ERC-20 …); its value
//            is the contract address and `dec` its decimals. Absent ⇒ native coin.
// - `amount` optional — the requested amount as a HUMAN decimal ("1.5"), never
//            base units (base units need decimals to read and vary by asset). A
//            request with no amount is an open "pay me" — the payer types it.
// - `label`  optional — who/what is being paid ("Blue Bottle Coffee").
// - `memo`   optional — a destination tag / memo for chains that carry one.

import 'chains/chain_adapter.dart' show AssetRef;

/// A decoded Blockle Pay request. Immutable; [amount] is a human-decimal string
/// (not base units) or null for an open request.
class PayRequest {
  final String chain;
  final String to;
  final String symbol;

  /// Token contract address when this is a token request; null for the native coin.
  final String? token;

  /// Token decimals (only meaningful when [token] != null).
  final int? decimals;

  /// Requested amount as a human decimal string, or null for an open request.
  final String? amount;

  final String? label;
  final String? memo;

  const PayRequest({
    required this.chain,
    required this.to,
    required this.symbol,
    this.token,
    this.decimals,
    this.amount,
    this.label,
    this.memo,
  });

  bool get isToken => token != null && token!.isNotEmpty;
  bool get hasAmount => amount != null && amount!.isNotEmpty;

  /// The asset this request is for, in the wallet's canonical [AssetRef] shape,
  /// so the Send flow and the price lookup treat it exactly like any other asset.
  AssetRef get asset => AssetRef(
        chain: chain,
        kind: isToken ? _tokenKind(chain) : 'native',
        symbol: symbol,
        decimals: decimals ?? _nativeDecimals(chain),
        address: isToken ? token : null,
      );

  PayRequest copyWith({String? amount}) => PayRequest(
        chain: chain,
        to: to,
        symbol: symbol,
        token: token,
        decimals: decimals,
        amount: amount ?? this.amount,
        label: label,
        memo: memo,
      );

  @override
  String toString() => PayUri.encode(this);
}

/// Thrown when a string is not a valid Blockle Pay request.
class PayUriException implements Exception {
  final String message;
  const PayUriException(this.message);
  @override
  String toString() => 'PayUriException: $message';
}

/// Encoder/decoder for Blockle Pay requests.
class PayUri {
  static const String scheme = 'blockle';
  static const String action = 'pay';
  static const String version = '1';

  /// True if [s] looks like a Blockle Pay request (cheap prefix check, so a
  /// scanner can tell our QR from someone else's before a full parse).
  static bool looksLike(String s) {
    final t = s.trim().toLowerCase();
    return t.startsWith('$scheme:$action?') || t.startsWith('$scheme://$action?');
  }

  /// Build the portable request string for [r]. Deterministic key order so the
  /// same request always produces the same QR (stable for printing/caching).
  static String encode(PayRequest r) {
    if (r.chain.trim().isEmpty) throw const PayUriException('missing chain');
    if (r.to.trim().isEmpty) throw const PayUriException('missing recipient address');
    if (r.symbol.trim().isEmpty) throw const PayUriException('missing asset symbol');
    if (r.hasAmount && !_validAmount(r.amount!)) {
      throw PayUriException('invalid amount "${r.amount}"');
    }
    final q = <String, String>{
      'v': version,
      'chain': r.chain.trim(),
      'to': r.to.trim(),
      'sym': r.symbol.trim().toUpperCase(),
    };
    if (r.isToken) {
      q['token'] = r.token!.trim();
      if (r.decimals != null) q['dec'] = '${r.decimals}';
    }
    if (r.hasAmount) q['amount'] = _normalizeAmount(r.amount!);
    if (r.label != null && r.label!.trim().isNotEmpty) q['label'] = r.label!.trim();
    if (r.memo != null && r.memo!.trim().isNotEmpty) q['memo'] = r.memo!.trim();
    final query = q.entries
        .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    return '$scheme:$action?$query';
  }

  /// Parse [s] into a [PayRequest]. Throws [PayUriException] on anything that is
  /// not a well-formed request — a scanner shows the message rather than guessing.
  static PayRequest decode(String s) {
    final raw = s.trim();
    if (!looksLike(raw)) {
      throw const PayUriException('not a Blockle Pay request');
    }
    // Normalize both `blockle:pay?…` and `blockle://pay?…` to a parseable URI.
    final qIndex = raw.indexOf('?');
    if (qIndex < 0) throw const PayUriException('no request parameters');
    final query = raw.substring(qIndex + 1);
    final params = Uri.splitQueryString(query);

    final v = params['v'] ?? '';
    if (v.isNotEmpty && v != version) {
      throw PayUriException('unsupported request version "$v"');
    }
    final chain = (params['chain'] ?? '').trim();
    final to = (params['to'] ?? '').trim();
    final sym = (params['sym'] ?? '').trim();
    if (chain.isEmpty) throw const PayUriException('missing chain');
    if (to.isEmpty) throw const PayUriException('missing recipient address');
    if (sym.isEmpty) throw const PayUriException('missing asset symbol');

    final token = (params['token'] ?? '').trim();
    int? dec;
    if (params['dec'] != null && params['dec']!.trim().isNotEmpty) {
      dec = int.tryParse(params['dec']!.trim());
      if (dec == null || dec < 0 || dec > 36) {
        throw PayUriException('invalid token decimals "${params['dec']}"');
      }
    }
    String? amount = params['amount']?.trim();
    if (amount != null && amount.isNotEmpty) {
      if (!_validAmount(amount)) throw PayUriException('invalid amount "$amount"');
      amount = _normalizeAmount(amount);
    } else {
      amount = null;
    }

    return PayRequest(
      chain: chain,
      to: to,
      symbol: sym.toUpperCase(),
      token: token.isEmpty ? null : token,
      decimals: token.isEmpty ? null : dec,
      amount: amount,
      label: _blankToNull(params['label']),
      memo: _blankToNull(params['memo']),
    );
  }

  /// Decode, returning null instead of throwing — for a scanner loop that simply
  /// ignores anything that isn't one of our requests.
  static PayRequest? tryDecode(String s) {
    try {
      return decode(s);
    } catch (_) {
      return null;
    }
  }

  // ---- helpers --------------------------------------------------------------

  static String? _blankToNull(String? s) {
    final t = s?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  /// A plain positive decimal: digits, at most one dot, no sign/exponent. We do
  /// NOT bound the fractional length here (that depends on the asset's decimals,
  /// enforced at send time) — only the shape.
  static bool _validAmount(String s) {
    final t = s.trim();
    if (!RegExp(r'^\d*\.?\d*$').hasMatch(t)) return false;
    if (t.isEmpty || t == '.') return false;
    if ('.'.allMatches(t).length > 1) return false;
    return double.tryParse(t) != null && double.parse(t) > 0;
  }

  /// Canonical form of a human amount: strip a leading "+", drop leading zeros
  /// before the dot (keep one), drop trailing zeros after the dot and a bare dot.
  static String _normalizeAmount(String s) {
    var t = s.trim();
    if (t.startsWith('+')) t = t.substring(1);
    if (!t.contains('.')) {
      t = t.replaceFirst(RegExp(r'^0+(?=\d)'), '');
      return t.isEmpty ? '0' : t;
    }
    final parts = t.split('.');
    var whole = parts[0].replaceFirst(RegExp(r'^0+(?=\d)'), '');
    if (whole.isEmpty) whole = '0';
    var frac = parts[1].replaceFirst(RegExp(r'0+$'), '');
    return frac.isEmpty ? whole : '$whole.$frac';
  }
}

String _tokenKind(String chain) {
  if (chain == 'block') return 'block20';
  return 'erc20';
}

int _nativeDecimals(String chain) {
  switch (chain) {
    case 'block':
    case 'kaspa':
    case 'zkas':
    case 'bitcoin':
    case 'litecoin':
    case 'dogecoin':
    case 'bitcoincash':
    case 'zcash':
      return 8;
    case 'solana':
      return 9;
    case 'tron':
      return 6;
    case 'xrp':
      return 6;
    case 'stellar':
      return 7;
    default:
      return 18; // EVM family + sane default
  }
}
