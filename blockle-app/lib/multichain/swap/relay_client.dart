// relay_client.dart — thin client for the custodial, relayer-settled swap relay
// (exchange/server). Speaks the HTTP contract in exchange/server/AGENTS.md:
// signature auth → order book → the /swaps/:id/step FSM. Built on the app's
// injectable [HttpSend] seam so tests stub it offline.
//
// Auth is signature-only and single-identity: the wallet authenticates once with
// ONE chain identity (EVM / Solana / BLOCK — the chains the relay verifies) and
// uses that session token for every swap, regardless of which chains a swap
// touches. Signing is injected via [AuthSigner] so this client never holds keys.
import 'dart:convert';

import '../../services/transports.dart';

/// Signs the relay's auth nonce. Returns the signature + (for BLOCK) the public
/// key the relay needs to verify an address that is a hash. Implemented by the
/// wiring layer against the crypto utilities; never embedded here.
typedef AuthSigner = Future<AuthSignature> Function(String chain, String address, String nonce);

class AuthSignature {
  const AuthSignature({required this.signature, this.publicKey});
  final String signature;
  final String? publicKey;
}

/// One instruction from the swap FSM.
class SwapStep {
  const SwapStep({required this.action, this.chain, this.payload, this.raw});

  /// "lock" | "withdraw" | "refund" | "wait" | "done".
  final String action;
  final String? chain;
  final Map<String, dynamic>? payload;
  final Map<String, dynamic>? raw;

  String? get hashlock => payload?['hashlock'] as String?;
  int? get timelock => (payload?['timelock'] as num?)?.toInt();
  String? get timelockKind => payload?['timelockKind'] as String?;
  String? get lockRef => payload?['lockRef'] as String?;
  String? get preimage => payload?['preimage'] as String?;
  String? get htlcAddress => payload?['htlcAddress'] as String?;
}

class RelayException implements Exception {
  RelayException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => 'RelayException($status): $message';
}

class RelayClient {
  RelayClient({
    required this.baseUrl,
    required this.authChain,
    required this.authAddress,
    required this.signer,
    HttpSend send = httpSend,
  }) : _send = send;

  final String baseUrl; // e.g. https://exchange.blockle.org
  final String authChain; // "ethereum" | "solana" | "block"
  final String authAddress;
  final AuthSigner signer;
  final HttpSend _send;

  String? _token;

  Map<String, String> _headers({bool auth = false}) => {
        'content-type': 'application/json',
        if (auth && _token != null) 'authorization': 'Bearer $_token',
      };

  Future<dynamic> _json(HttpReq req) async {
    final r = await _send(req);
    if (r.status >= 400) {
      String msg = r.body;
      try {
        final j = jsonDecode(r.body);
        if (j is Map && j['error'] != null) msg = j['error'].toString();
      } catch (_) {}
      throw RelayException(r.status, msg);
    }
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  String _u(String path) => '$baseUrl$path';

  /// Authenticate and cache the session token. Idempotent.
  Future<String> authenticate({bool force = false}) async {
    if (_token != null && !force) return _token!;
    final nonceResp = await _json(HttpReq('POST', _u('/auth/nonce'),
        headers: _headers(),
        body: jsonEncode({'address': authAddress, 'chain': authChain})));
    final nonce = (nonceResp as Map)['nonce'] as String;
    final sig = await signer(authChain, authAddress, nonce);
    final verify = await _json(HttpReq('POST', _u('/auth/verify'),
        headers: _headers(),
        body: jsonEncode({
          'address': authAddress,
          'chain': authChain,
          'signature': sig.signature,
          if (sig.publicKey != null) 'publicKey': sig.publicKey,
        })));
    _token = (verify as Map)['token'] as String;
    return _token!;
  }

  /// Re-auth once on a 401, then retry [fn]. Keeps the session self-healing.
  Future<T> _withAuth<T>(Future<T> Function() fn) async {
    await authenticate();
    try {
      return await fn();
    } on RelayException catch (e) {
      if (e.status == 401) {
        await authenticate(force: true);
        return await fn();
      }
      rethrow;
    }
  }

  Future<List<Map<String, dynamic>>> markets() async {
    final j = await _json(HttpReq('GET', _u('/markets'), headers: _headers()));
    return (j as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
  }

  Future<Map<String, dynamic>> book(String market) async {
    final j = await _json(
        HttpReq('GET', _u('/book/${Uri.encodeComponent(market)}'), headers: _headers()));
    return (j as Map).cast<String, dynamic>();
  }

  /// Post a signed swap intent. [intent] is the canonical order object; [signature]
  /// is over its canonical JSON (the wiring layer signs).
  Future<Map<String, dynamic>> createOrder(
    Map<String, dynamic> intent,
    String signature,
  ) =>
      _withAuth(() async {
        final j = await _json(HttpReq('POST', _u('/orders'),
            headers: _headers(auth: true),
            body: jsonEncode({...intent, 'intent': intent, 'signature': signature})));
        return (j as Map).cast<String, dynamic>();
      });

  Future<List<Map<String, dynamic>>> mySwaps() => _withAuth(() async {
        final j = await _json(HttpReq('GET', _u('/swaps/mine'), headers: _headers(auth: true)));
        return (j as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
      });

  /// Advance the swap FSM. action "poll" asks what to do next; "locked" /
  /// "withdrawn" / "refunded" report a completed on-chain leg (payload carries
  /// the lockRef / receipt).
  Future<SwapStep> step(String swapId, String action, {Map<String, dynamic>? payload}) =>
      _withAuth(() async {
        final j = await _json(HttpReq('POST', _u('/swaps/${Uri.encodeComponent(swapId)}/step'),
            headers: _headers(auth: true),
            body: jsonEncode({'action': action, if (payload != null) 'payload': payload})));
        final m = (j as Map).cast<String, dynamic>();
        return SwapStep(
          action: m['action'] as String? ?? 'wait',
          chain: m['chain'] as String?,
          payload: (m['payload'] as Map?)?.cast<String, dynamic>(),
          raw: m,
        );
      });
}
