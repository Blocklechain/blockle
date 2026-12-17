// escrow_client.dart — client for the SEPARATE custodial escrow swap service
// (not the relay; the relay is non-custodial and forbids custody). The escrow
// service runs per-chain hot wallets, watches for both parties' deposits, pays
// out on both, and refunds a lone deposit after the deadline. This client only
// asks it where to deposit and reports status; the service owns the funds.
//
// Trust note: this path is CUSTODIAL. The UI must disclose it. Built on the same
// injected [HttpSend] + [AuthSigner] auth as the relay.
import 'dart:convert';

import '../../services/transports.dart';
import 'relay_client.dart' show AuthSigner, AuthSignature, RelayException;

/// The deposit instruction the service returns for an escrow swap.
class EscrowInstruction {
  const EscrowInstruction({
    required this.swapId,
    required this.depositAddress,
    required this.asset,
    required this.amount,
    required this.deadlineUnix,
    this.memo,
  });

  final String swapId;
  final String depositAddress;
  final String asset; // symbol
  final String amount; // base units
  final int deadlineUnix; // after this, a lone deposit is refunded
  final String? memo;

  static EscrowInstruction fromJson(Map<String, dynamic> j) => EscrowInstruction(
        swapId: j['swapId'] as String,
        depositAddress: j['depositAddress'] as String,
        asset: j['asset'] as String,
        amount: j['amount'] as String,
        deadlineUnix: (j['deadlineUnix'] as num).toInt(),
        memo: j['memo'] as String?,
      );
}

/// Service-side status of an escrow swap.
class EscrowSwapStatus {
  const EscrowSwapStatus({
    required this.swapId,
    required this.state,
    required this.ourDepositConfirmed,
    required this.theirDepositConfirmed,
    this.payoutTxid,
    this.refundTxid,
  });

  /// "awaiting_deposits" | "paying_out" | "done" | "refunding" | "refunded" | "failed".
  final String state;
  final String swapId;
  final bool ourDepositConfirmed;
  final bool theirDepositConfirmed;
  final String? payoutTxid;
  final String? refundTxid;

  static EscrowSwapStatus fromJson(Map<String, dynamic> j) => EscrowSwapStatus(
        swapId: j['swapId'] as String,
        state: j['state'] as String? ?? 'awaiting_deposits',
        ourDepositConfirmed: j['ourDepositConfirmed'] as bool? ?? false,
        theirDepositConfirmed: j['theirDepositConfirmed'] as bool? ?? false,
        payoutTxid: j['payoutTxid'] as String?,
        refundTxid: j['refundTxid'] as String?,
      );

  bool get isTerminal => state == 'done' || state == 'refunded' || state == 'failed';
}

/// An instant-swap quote + deposit instruction from the escrow service.
class InstantQuote {
  const InstantQuote({
    required this.swapId,
    required this.depositChain,
    required this.depositAsset,
    required this.depositAmount,
    required this.depositAddress,
    required this.receiveChain,
    required this.receiveAsset,
    required this.quotedNet,
    required this.quotedFee,
    required this.deadlineUnix,
    this.memo,
  });
  final String swapId;
  final String depositChain, depositAsset, depositAmount, depositAddress;
  final String receiveChain, receiveAsset, quotedNet, quotedFee;
  final int deadlineUnix;
  final String? memo;

  static InstantQuote fromJson(Map<String, dynamic> j) => InstantQuote(
        swapId: j['swapId'] as String,
        depositChain: j['depositChain'] as String,
        depositAsset: j['depositAsset'] as String,
        depositAmount: j['depositAmount'] as String,
        depositAddress: j['depositAddress'] as String,
        receiveChain: j['receiveChain'] as String,
        receiveAsset: j['receiveAsset'] as String,
        quotedNet: j['quotedNet'] as String,
        quotedFee: j['quotedFee'] as String,
        deadlineUnix: (j['deadline'] as num).toInt(),
        memo: j['memo'] as String?,
      );
}

class EscrowClient {
  EscrowClient({
    required this.baseUrl,
    required this.authChain,
    required this.authAddress,
    required this.signer,
    HttpSend send = httpSend,
  }) : _send = send;

  final String baseUrl; // e.g. https://the.blockle.org/escrow (TBD)
  final String authChain;
  final String authAddress;
  final AuthSigner signer;
  final HttpSend _send;
  String? _token;

  Map<String, String> _headers({bool auth = false}) => {
        'content-type': 'application/json',
        if (auth && _token != null) 'authorization': 'Bearer $_token',
      };

  String _u(String p) => '$baseUrl$p';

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

  Future<String> authenticate({bool force = false}) async {
    if (_token != null && !force) return _token!;
    final nonce = ((await _json(HttpReq('POST', _u('/auth/nonce'),
            headers: _headers(),
            body: jsonEncode({'address': authAddress, 'chain': authChain}))) as Map)['nonce'])
        as String;
    final AuthSignature sig = await signer(authChain, authAddress, nonce);
    _token = ((await _json(HttpReq('POST', _u('/auth/verify'),
            headers: _headers(),
            body: jsonEncode({
              'address': authAddress,
              'chain': authChain,
              'signature': sig.signature,
              if (sig.publicKey != null) 'publicKey': sig.publicKey,
            }))) as Map)['token']) as String;
    return _token!;
  }

  /// Create or take an escrow swap; returns our deposit instruction. [refundTo]
  /// and [receiveTo] are our own signed addresses for the refund and payout.
  Future<EscrowInstruction> open({
    required String market,
    required String side,
    required String amount,
    required String refundTo,
    required String receiveTo,
    String? orderId,
  }) async {
    await authenticate();
    final j = await _json(HttpReq('POST', _u('/swaps'),
        headers: _headers(auth: true),
        body: jsonEncode({
          'market': market,
          'side': side,
          'amount': amount,
          'refundTo': refundTo,
          'receiveTo': receiveTo,
          if (orderId != null) 'orderId': orderId,
        })));
    return EscrowInstruction.fromJson((j as Map).cast<String, dynamic>());
  }

  /// Instant swap: request a quote + deposit instruction (relayer fills from
  /// float). No auth — the deposit is the user's commitment; nothing moves until
  /// it confirms on-chain.
  Future<InstantQuote> requestInstant({
    required String party,
    required String fromChain,
    required String fromAsset,
    required int fromDecimals,
    required String depositAmount,
    required String toChain,
    required String toAsset,
    required int toDecimals,
    required String receiveTo,
    required String refundTo,
  }) async {
    final j = await _json(HttpReq('POST', _u('/swaps/request'),
        headers: _headers(),
        body: jsonEncode({
          'party': party,
          'fromChain': fromChain,
          'fromAsset': fromAsset,
          'fromDecimals': fromDecimals,
          'depositAmount': depositAmount,
          'toChain': toChain,
          'toAsset': toAsset,
          'toDecimals': toDecimals,
          'receiveTo': receiveTo,
          'refundTo': refundTo,
        })));
    return InstantQuote.fromJson((j as Map).cast<String, dynamic>());
  }

  /// Tell the service a deposit was broadcast (so it can watch for it).
  Future<void> notifyDeposited(String swapId, String txid) async {
    await authenticate();
    await _json(HttpReq('POST', _u('/swaps/${Uri.encodeComponent(swapId)}/deposited'),
        headers: _headers(auth: true), body: jsonEncode({'txid': txid})));
  }

  Future<EscrowSwapStatus> status(String swapId) async {
    await authenticate();
    final j = await _json(HttpReq('GET', _u('/swaps/${Uri.encodeComponent(swapId)}'),
        headers: _headers(auth: true)));
    return EscrowSwapStatus.fromJson((j as Map).cast<String, dynamic>());
  }
}
