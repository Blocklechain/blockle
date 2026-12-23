// screens/market/order_pay_route.dart — routes an order's server-resolved
// payment instruction into the EXISTING Blockle Pay/Send flow. It does NOT
// build a new payment path: for a native-coin asset it hands a standard Blockle
// Pay request to the Pay tab (which decodes it and opens the normal Send review
// where the payer signs); for a token asset the order payload carries no chain
// or contract, so it honestly surfaces a copy-the-address instruction and opens
// Pay for a manual send.
//
// Nothing is auto-sent — the payer always reviews and signs in the Send flow.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/order.dart';
import '../../multichain/pay_uri.dart';
import '../../state/app_state.dart';
import '../../ui/components.dart';
import '../pay/pay_inbox.dart';

/// Hands [pay] (for order [orderId]) to the Blockle Pay tab. Returns true when
/// a pre-filled Pay request was delivered (routable native coin), false when it
/// fell back to the manual copy-and-pay instruction.
bool routeOrderPayment(
  BuildContext context,
  OrderPay pay, {
  String? orderId,
  String? storeName,
}) {
  final app = context.read<AppState>();
  final inst = orderPayInstruction(pay);
  final label = _payLabel(storeName, orderId);

  if (inst.routable) {
    try {
      final req = PayRequest(
        chain: inst.chain!,
        to: inst.address,
        symbol: inst.asset,
        amount: inst.hasAmount ? inst.amount : null,
        label: label,
      );
      final encoded = PayUri.encode(req);
      // Drop it into the one-slot Pay inbox the Pay screen already consumes,
      // then switch to the Pay tab — exactly the deep-link path.
      PayInbox.instance.deliver(encoded);
      app.setTab(AppState.payTabIndex);
      bkSnack(
        context,
        'Opening Blockle Pay',
        tone: BkTone.brand,
        fix: inst.hasAmount
            ? 'Review and sign to send ${inst.amount} ${inst.asset}. '
                'We’ll confirm your payment once it lands.'
            : 'Enter the amount, then review and sign. We’ll confirm it once it lands.',
      );
      return true;
    } catch (_) {
      // Fall through to the manual instruction on any encode failure.
    }
  }

  // Token / unresolved-chain asset: copy the address and open Pay for a manual
  // send. Honest — we do not pretend to pre-fill a token send we cannot address.
  Clipboard.setData(ClipboardData(text: inst.address));
  app.setTab(AppState.payTabIndex);
  bkSnack(
    context,
    'Address copied — pay in Blockle Pay',
    tone: BkTone.info,
    fix: inst.hasAmount
        ? 'Send ${inst.amount} ${inst.asset} to the copied address, then we’ll confirm it.'
        : 'Send ${inst.asset} to the copied address, then we’ll confirm it.',
  );
  return false;
}

String _payLabel(String? storeName, String? orderId) {
  final store = (storeName ?? '').trim();
  final idTail = (orderId ?? '').trim();
  final shortId = idTail.length > 6 ? idTail.substring(idTail.length - 6) : idTail;
  if (store.isNotEmpty && shortId.isNotEmpty) return '$store · Order $shortId';
  if (store.isNotEmpty) return store;
  if (shortId.isNotEmpty) return 'Order $shortId';
  return 'Blockle order';
}
