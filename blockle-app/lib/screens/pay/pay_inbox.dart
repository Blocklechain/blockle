// pay_inbox.dart — a one-slot hand-off for an incoming `blockle:pay?…` deep
// link. main.dart's app-links listener drops the raw request string here and
// switches to the Pay tab; the Pay screen consumes it, decodes it, and clears
// the slot. Kept tiny and global so the deep-link router need not reach into the
// widget tree. It carries only the opaque request STRING — never a key, never a
// price (the request itself never holds one; see pay_uri.dart).

import 'package:flutter/foundation.dart';

class PayInbox {
  PayInbox._();
  static final PayInbox instance = PayInbox._();

  /// The pending raw Blockle Pay request string, or null when nothing is
  /// waiting. The Pay screen listens, loads it, then sets it back to null.
  final ValueNotifier<String?> pending = ValueNotifier<String?>(null);

  void deliver(String raw) => pending.value = raw;

  void clear() => pending.value = null;
}
