// services/background_sync.dart — background refresh of the shielded ZKas
// balance.
//
// Every other chain's balance is a one-shot public RPC read, but a ZKas balance
// can only be found by trial-decrypting the chain with a key. So a background
// task resume-scans it WATCH-ONLY: it uses the stored 96-byte full viewing key
// (see ZkasAdapter / zkas_ffi.dart), which can see the balance but cannot spend,
// and the resume checkpoint means it ingests only the new segments — small
// enough to finish inside a background window. The spending seed is never
// touched here.
//
// Scheduling: Android WorkManager (periodic, 15-min floor) and iOS
// BGTaskScheduler (opportunistic — the OS decides when, so this is "eventually",
// not "exactly every 15 min"). Both run [zkasBackgroundDispatcher] in a fresh
// headless isolate. Everything here is FAIL-SOFT: a background runner must never
// crash, and the foreground app is the source of truth regardless.
//
// iOS also needs, in ios/Runner/Info.plist:
//   • UIBackgroundModes: fetch + processing
//   • BGTaskSchedulerPermittedIdentifiers: [kZkasBgTaskId]
// and in ios/Runner/AppDelegate.swift, before super application(...):
//   WorkmanagerPlugin.registerTask(withIdentifier: "org.blockle.bg.zkasSync")

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:workmanager/workmanager.dart';

import '../multichain/chains/zkas.dart';

/// Background task identifier. On iOS this string MUST appear in Info.plist's
/// `BGTaskSchedulerPermittedIdentifiers` and be registered in AppDelegate; the
/// Dart registration below must use the same value.
const String kZkasBgTaskId = 'org.blockle.bg.zkasSync';

/// Headless entry point run by the platform scheduler in its own isolate. MUST
/// be top-level + `@pragma('vm:entry-point')` so tree-shaking keeps it and the
/// engine can resolve it as a Flutter entry point.
@pragma('vm:entry-point')
void zkasBackgroundDispatcher() {
  // Required before any plugin (secure storage, path_provider, notifications)
  // is used in a background isolate.
  WidgetsFlutterBinding.ensureInitialized();
  Workmanager().executeTask((task, inputData) async {
    try {
      final result = await ZkasAdapter.backgroundSync();
      if (result != null && result.changed) {
        await _notifyBalanceChanged();
      }
    } catch (_) {
      // A background runner must never throw — the foreground app re-syncs.
    }
    return Future.value(true);
  });
}

/// Register the periodic watch-only sync. Idempotent and fail-soft; call once
/// from `main()`. On a platform/OS that refuses it, this silently no-ops and the
/// app simply syncs in the foreground as before.
Future<void> initZkasBackgroundSync() async {
  try {
    await Workmanager().initialize(zkasBackgroundDispatcher);
    await Workmanager().registerPeriodicTask(
      kZkasBgTaskId,
      kZkasBgTaskId,
      frequency: const Duration(minutes: 15),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      constraints: Constraints(networkType: NetworkType.connected),
    );
  } catch (_) {
    // Not supported / not permitted (e.g. background refresh disabled): skip.
  }
}

/// Fire an OS banner that the balance changed. PRIVACY: the amount is NEVER put
/// on the banner — a lock-screen must not reveal a balance — only that a sync
/// happened. Uses a fresh plugin instance (the UI isolate's is not shared here).
Future<void> _notifyBalanceChanged() async {
  try {
    final plugin = FlutterLocalNotificationsPlugin();
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    await plugin.initialize(const InitializationSettings(
        android: android, iOS: darwin, macOS: darwin));
    const details = NotificationDetails(
      android: AndroidNotificationDetails(
        'blockle_bots', 'Trading bots',
        channelDescription: 'Wallet alerts.',
        importance: Importance.high, priority: Priority.high,
      ),
      iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
      macOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
    );
    await plugin.show(
      0x2ca5, // stable id so repeat syncs replace rather than stack
      'ZKas balance updated',
      'Your shielded balance synced in the background. Tap to view.',
      details,
    );
  } catch (_) {
    // Notifications unavailable / permission denied: the sync still happened.
  }
}
