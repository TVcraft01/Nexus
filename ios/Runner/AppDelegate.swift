import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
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
    // The reminder's second half on iOS: the same channel Android answers with
    // AlarmManager, answered here with the notification centre, so a reminder
    // rings with Nexus closed. Written in this file rather than a new one on
    // purpose — a new Swift file needs an entry in Runner.xcodeproj, and that
    // file cannot be built or checked on the machine this was written on.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ReminderBridge") {
      ReminderBridge.register(with: registrar)
    }
  }
}

/// Reminders on the iPhone: scheduled with the system, not with a timer.
///
/// The Dart engine only ticks while Nexus is open, so every pending reminder is
/// also handed here and scheduled by iOS itself. The notification centre posts
/// it with the app closed; Dart marks the reminder spent on its next run.
///
/// The trigger is built from calendar components, never a fixed number of
/// seconds: iOS then compares them in whatever time zone and daylight-saving
/// offset the phone is in when the moment comes. A reminder set for 08:00 still
/// rings at 08:00 after a clock change, and this file does no arithmetic to make
/// that true.
///
/// Channel: `dev.nexus.nexus/reminders` — see `lib/core/reminder_alarms.dart`.
/// Must match its name and arguments exactly; the Android half is
/// `ReminderAlarms.kt`.
final class ReminderBridge: NSObject, FlutterPlugin {
  static let channelName = "dev.nexus.nexus/reminders"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(ReminderBridge(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]

    switch call.method {
    case "scheduleReminder":
      schedule(arguments)
      result(nil)

    case "cancelReminder":
      cancel(arguments)
      result(nil)

    case "showReminderNotification":
      showNow(arguments)
      result(nil)

    // Async, and answered once: iOS only reports the status on a callback.
    case "reminderPermission":
      UNUserNotificationCenter.current().getNotificationSettings { settings in
        let word = Self.word(for: settings.authorizationStatus)
        DispatchQueue.main.async { result(word) }
      }

    case "requestReminderPermission":
      UNUserNotificationCenter.current().requestAuthorization(
        options: [.alert, .sound]
      ) { granted, error in
        if let error = error {
          NSLog("Nexus reminders: the permission ask failed: %@", error.localizedDescription)
        }
        DispatchQueue.main.async { result(granted) }
      }

    case "openNotificationSettings":
      openSettings()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Scheduling

  /// One notification, asked for by name, so cancelling is the same name.
  ///
  /// A due time in the past fires at once, which is right: the reminder is due
  /// and the person asked to hear it.
  private func schedule(_ arguments: [String: Any]) {
    guard
      let id = arguments["id"] as? String, !id.isEmpty,
      let text = arguments["text"] as? String, !text.isEmpty,
      let millis = (arguments["triggerAtMillis"] as? NSNumber)?.doubleValue,
      millis > 0
    else { return }

    let due = Date(timeIntervalSince1970: millis / 1000)
    let parts = Calendar.current.dateComponents(
      [.year, .month, .day, .hour, .minute, .second],
      from: due
    )

    // Wall-clock components with no time zone attached: iOS reads them in the
    // phone's current zone when the moment arrives, which is what keeps 08:00
    // at 08:00 across a clock change.
    var components = DateComponents()
    components.year = parts.year
    components.month = parts.month
    components.day = parts.day
    components.hour = parts.hour
    components.minute = parts.minute
    components.second = parts.second
    components.timeZone = nil

    let content = UNMutableNotificationContent()
    content.title = "Reminder"
    content.body = text
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: id,
      content: content,
      trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    )

    UNUserNotificationCenter.current().add(request) { error in
      if let error = error {
        NSLog("Nexus reminders: schedule failed: %@", error.localizedDescription)
      }
    }
  }

  private func cancel(_ arguments: [String: Any]) {
    var names: [String] = []
    if let id = arguments["id"] as? String, !id.isEmpty {
      names.append(id)
    }
    if let number = arguments["notificationId"] as? NSNumber {
      names.append(number.stringValue)
    }
    guard !names.isEmpty else { return }

    let centre = UNUserNotificationCenter.current()
    centre.removePendingNotificationRequests(withIdentifiers: names)
    centre.removeDeliveredNotifications(withIdentifiers: names)
  }

  /// The in-app fire: the engine said it in the thread, and the notification
  /// says it too, under the same name the scheduled one would have used.
  private func showNow(_ arguments: [String: Any]) {
    guard
      let id = arguments["id"] as? String, !id.isEmpty,
      let text = arguments["text"] as? String, !text.isEmpty
    else { return }

    let content = UNMutableNotificationContent()
    content.title = "Reminder"
    content.body = text
    content.sound = .default

    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
      if let error = error {
        NSLog("Nexus reminders: notify failed: %@", error.localizedDescription)
      }
    }
  }

  // MARK: - Permission

  /// The four answers Dart understands, in its words.
  private static func word(for status: UNAuthorizationStatus) -> String {
    switch status {
    case .authorized, .provisional, .ephemeral:
      return "granted"
    case .denied:
      return "denied"
    case .notDetermined:
      return "notDetermined"
    @unknown default:
      return "unknown"
    }
  }

  /// The Nexus page in Settings, where the notification switch lives. iOS never
  /// shows its own question twice, so this is the only way back after a "no".
  private func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    DispatchQueue.main.async {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
  }
}
