// controllers/order_tracker_controller.dart — drives the live customer order
// tracker. It polls GET /api/market/order/<id> on an interval and STOPS the
// moment the order reaches a terminal state (delivered / picked_up / cancelled
// / refunded), so a finished order never keeps the network (or the battery)
// busy.
//
// Polling is split from the timer on purpose: [pollNow] does one fetch and all
// the state transitions, and the periodic [Timer] only calls it. That makes the
// whole state machine — including "stop on terminal" — unit-testable with a
// mocked service and no real clock.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/order.dart';
import '../services/order_service.dart';

class OrderTrackerController extends ChangeNotifier {
  OrderTrackerController({
    required this.orderId,
    required this.token,
    OrderService? service,
    this.interval = const Duration(seconds: 5),
  }) : _service = service ?? OrderService();

  final String orderId;
  final String token;
  final OrderService _service;

  /// How often the periodic timer fires. Tests drive [pollNow] directly and
  /// ignore this.
  final Duration interval;

  Timer? _timer;
  bool _disposed = false;

  // ---- state ----
  OrderView? view;
  bool loading = false;
  String? error;

  /// True once polling has stopped — either a terminal status was reached or
  /// [stop] was called. The timer will not fire again until [start] is called.
  bool stopped = false;

  int pollCount = 0;

  bool get isTerminal => view != null && view!.isTerminal;

  /// Begin (or resume) polling: fetch once now, then on [interval] until the
  /// order is terminal. Safe to call repeatedly — it will not stack timers.
  void start() {
    if (_disposed) return;
    stopped = false;
    _timer?.cancel();
    // Do not start the clock for an already-terminal order.
    if (isTerminal) {
      stopped = true;
      return;
    }
    _timer = Timer.periodic(interval, (_) => pollNow());
    // Kick an immediate poll so the UI is not blank for a whole interval.
    pollNow();
  }

  /// Stop polling without clearing the last view.
  void stop() {
    _timer?.cancel();
    _timer = null;
    stopped = true;
  }

  /// One fetch + state update. Public so the UI (pull-to-refresh) and tests can
  /// call it directly. Terminal results auto-stop the timer.
  Future<void> pollNow() async {
    if (_disposed) return;
    loading = true;
    _safeNotify();
    final res = await _service.getOrder(orderId, token);
    pollCount++;
    if (_disposed) return;
    loading = false;
    if (res.ok && res.data != null) {
      view = res.data;
      error = null;
      if (view!.isTerminal) stop();
    } else {
      // Keep the last good view on a transient failure; only surface the error.
      error = res.message ?? 'Could not refresh the order.';
    }
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }
}
