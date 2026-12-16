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
    // BGTaskScheduler periodic (app-refresh) task. The identifier MUST match
    // kZkasBgTaskId (background_sync.dart) and Info.plist's
    // BGTaskSchedulerPermittedIdentifiers. (workmanager 0.6 replaced the old
    // registerTask with registerPeriodicTask; and because BGTaskScheduler is in
    // use, the legacy setMinimumBackgroundFetchInterval path is disabled by iOS.)
    WorkmanagerPlugin.registerPeriodicTask(
      withIdentifier: "org.blockle.bg.zkasSync",
      frequency: NSNumber(value: 15 * 60))

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
