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

/// One open order in the P2P book: it GIVES [giveRemaining] of [giveAsset]@
/// [giveChain] and WANTS [wantAsset]@[wantChain] at the rate wantTotal/giveTotal.
/// A taker swapping wantAsset→giveAsset fills it. [secsLeft] is the time on its
/// timer at fetch; the UI counts down locally from there.
class OrderBookEntry {
  const OrderBookEntry({
    required this.orderId,
    required this.giveChain,
    required this.giveAsset,
    required this.giveRemaining,
    required this.giveTotal,
    required this.wantChain,
    required this.wantAsset,
    required this.wantTotal,
    required this.secsLeft,
    required this.fetchedAtMs,
  });
  final String orderId, giveChain, giveAsset, giveRemaining, giveTotal, wantChain, wantAsset, wantTotal;
  final int secsLeft, fetchedAtMs;

  static OrderBookEntry fromJson(Map<String, dynamic> j) => OrderBookEntry(
        orderId: j['orderId'] as String,
        giveChain: j['giveChain'] as String,
        giveAsset: j['giveAsset'] as String,
        giveRemaining: '${j['giveRemaining']}',
        giveTotal: '${j['giveTotal']}',
        wantChain: j['wantChain'] as String,
        wantAsset: j['wantAsset'] as String,
        wantTotal: '${j['wantTotal']}',
        secsLeft: (j['secsLeft'] as num?)?.toInt() ?? 0,
        fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

  /// Live seconds remaining (counts down from the fetched value).
  int get liveSecsLeft {
    final elapsed = (DateTime.now().millisecondsSinceEpoch - fetchedAtMs) ~/ 1000;
    final v = secsLeft - elapsed;
    return v < 0 ? 0 : v;
  }
}

/// The maker's deposit instruction after posting an order.
class OrderDeposit {
  const OrderDeposit({
    required this.orderId,
    required this.depositAddress,
    required this.giveAmount,
    required this.wantAmount,
    required this.expiryUnix,
    this.memo,
  });
  final String orderId, depositAddress, giveAmount, wantAmount;
  final int expiryUnix;
  final String? memo;
  static OrderDeposit fromJson(Map<String, dynamic> j) => OrderDeposit(
        orderId: j['orderId'] as String,
        depositAddress: j['depositAddress'] as String,
        giveAmount: '${j['giveAmount']}',
        wantAmount: '${j['wantAmount']}',
        expiryUnix: (j['expiry'] as num).toInt(),
        memo: j['memo'] as String?,
      );
}

/// The taker's deposit instruction after opening a fill.
class FillDeposit {
  const FillDeposit({
    required this.fillId,
    required this.depositAddress,
    required this.depositAmount,
    required this.depositAsset,
    required this.receiveAmount,
    required this.receiveAsset,
    required this.expiryUnix,
    this.memo,
  });
  final String fillId, depositAddress, depositAmount, depositAsset, receiveAmount, receiveAsset;
  final int expiryUnix;
  final String? memo;
  static FillDeposit fromJson(Map<String, dynamic> j) => FillDeposit(
        fillId: j['fillId'] as String,
        depositAddress: j['depositAddress'] as String,
        depositAmount: '${j['depositAmount']}',
        depositAsset: j['depositAsset'] as String,
        receiveAmount: '${j['receiveAmount']}',
        receiveAsset: j['receiveAsset'] as String,
        expiryUnix: (j['expiry'] as num).toInt(),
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

  // ===== P2P ORDER BOOK (wait-for-counterparty) =====
  // All unauthenticated: the on-chain deposit is the commitment.

  /// Maker: post an order giving [fromAsset] (deposited) for [toAsset] at the
  /// maker's rate, live for [expirySec] (1h..7d). Returns the deposit instruction.
  Future<OrderDeposit> createOrder({
    required String maker,
    required String fromChain,
    required String fromAsset,
    required String giveAmount,
    required String toChain,
    required String toAsset,
    required String wantAmount,
    required String receiveTo,
    required String refundTo,
    required int expirySec,
  }) async {
    final j = await _json(HttpReq('POST', _u('/orders'),
        headers: _headers(),
        body: jsonEncode({
          'maker': maker,
          'fromChain': fromChain,
          'fromAsset': fromAsset,
          'giveAmount': giveAmount,
          'toChain': toChain,
          'toAsset': toAsset,
          'wantAmount': wantAmount,
          'receiveTo': receiveTo,
          'refundTo': refundTo,
          'expirySec': expirySec,
        })));
    return OrderDeposit.fromJson((j as Map).cast<String, dynamic>());
  }

  /// Taker: fill [orderId] for [giveAmount] of its give asset (partial allowed).
  /// Returns the taker's deposit instruction (deposit the want asset).
  Future<FillDeposit> fillOrder({
    required String orderId,
    required String taker,
    required String giveAmount,
    required String receiveTo,
    required String refundTo,
  }) async {
    final j = await _json(HttpReq('POST', _u('/orders/${Uri.encodeComponent(orderId)}/fill'),
        headers: _headers(),
        body: jsonEncode({
          'taker': taker,
          'giveAmount': giveAmount,
          'receiveTo': receiveTo,
          'refundTo': refundTo,
        })));
    return FillDeposit.fromJson((j as Map).cast<String, dynamic>());
  }

  /// The open orders a user swapping [fromAsset]→[toAsset] can take.
  Future<List<OrderBookEntry>> ordersFor({
    required String fromChain,
    required String fromAsset,
    required String toChain,
    required String toAsset,
  }) async {
    final qs = Uri(queryParameters: {
      'fromChain': fromChain,
      'fromAsset': fromAsset,
      'toChain': toChain,
      'toAsset': toAsset,
    }).query;
    final j = await _json(HttpReq('GET', _u('/orders/for?$qs'), headers: _headers()));
    return _orders(j);
  }

  /// Browse ALL open orders (with timers).
  Future<List<OrderBookEntry>> ordersAll({int limit = 200}) async {
    final j = await _json(HttpReq('GET', _u('/orders/all?limit=$limit'), headers: _headers()));
    return _orders(j);
  }

  List<OrderBookEntry> _orders(dynamic j) {
    final list = (j as Map)['orders'] as List? ?? const [];
    return list.map((e) => OrderBookEntry.fromJson((e as Map).cast<String, dynamic>())).toList();
  }

  /// The chains the relayer can actually settle on right now (both legs of a swap
  /// need a live signer). The app offers ONLY these as swap pairs — anything else
  /// is fail-closed server-side (no deposit address is issued), so showing it
  /// would be a dead end / a bad address. Empty list on error → the UI falls back
  /// to showing all chains rather than blocking swaps entirely.
  Future<List<String>> chains() async {
    final j = await _json(HttpReq('GET', _u('/chains'), headers: _headers()));
    final list = (j is Map) ? (j['chains'] as List? ?? const []) : const [];
    return list.map((e) => '$e').toList();
  }

  Future<Map<String, dynamic>?> orderStatus(String orderId) async {
    final j = await _json(HttpReq('GET', _u('/orders/${Uri.encodeComponent(orderId)}'), headers: _headers()));
    return j == null ? null : (j as Map).cast<String, dynamic>();
  }

  /// Report the txid of a deposit the app broadcast (lets plain-RPC chains like
  /// EVM settle without an indexer). The service re-verifies it on-chain.
  Future<bool> reportOrderDeposit(String orderId, String txid) async {
    final j = await _json(HttpReq('POST', _u('/orders/${Uri.encodeComponent(orderId)}/deposited'),
        headers: _headers(), body: jsonEncode({'txid': txid})));
    return (j is Map) && j['applied'] == true;
  }

  Future<bool> reportFillDeposit(String fillId, String txid) async {
    final j = await _json(HttpReq('POST', _u('/fills/${Uri.encodeComponent(fillId)}/deposited'),
        headers: _headers(), body: jsonEncode({'txid': txid})));
    return (j is Map) && j['applied'] == true;
  }
}
