import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Place reminders: the location manager has to exist before Flutter does,
    // because iOS relaunches the app in the background to deliver an arrival.
    // Creating it only when the engine attaches would miss that first entry.
    LocationReminders.startAtLaunch()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // The eyes on iOS: Apple's Vision framework, answering the same channel
    // that ML Kit answers on Android. Registered here rather than through a pub
    // package because there is nothing to pull in — Vision is part of the
    // system, and the ML Kit pods (which is what the app used before) require
    // iOS 15.5, above the 15.0 this project targets.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VisionBridge") {
      VisionBridge.register(with: registrar)
    }
    // Place reminders: CoreLocation's region monitoring, answering the same
    // location channel Android answers with proximity alerts. It lives here
    // rather than in a pub package because region monitoring is part of the
    // system and needs no iOS floor above the 15.0 this app targets.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LocationReminders") {
      LocationReminders.register(with: registrar)
    }
  }
}
