import Flutter
import UIKit
import workmanager

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    // Background ZKas balance sync. The headless isolate needs the other plugins
    // (secure storage, path_provider, http, notifications) registered too.
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // BGTaskScheduler identifier — MUST match kZkasBgTaskId in
    // background_sync.dart and the entry in Info.plist's
    // BGTaskSchedulerPermittedIdentifiers.
    WorkmanagerPlugin.registerTask(withIdentifier: "org.blockle.bg.zkasSync")
    if #available(iOS 13.0, *) {
      // Opportunistic refresh cadence for the legacy fetch path (a hint — iOS
      // ultimately decides when to run background work).
      UIApplication.shared.setMinimumBackgroundFetchInterval(TimeInterval(15 * 60))
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
