import CoreLocation
import Flutter
import UIKit
import UserNotifications

/// Place reminders on iOS: the region fence behind "remind me when I arrive".
///
/// Dart saves the reminder and hands the coordinates here; every pending fence
/// becomes a monitored `CLCircularRegion`, which iOS wakes for even when Nexus
/// was not running. The system relaunches the app in the background to deliver
/// an entry, so this class must exist before Flutter's engine is built — see
/// `startAtLaunch()`, called from `AppDelegate`. That is also why the fence
/// payloads (title, place, note) live in `UserDefaults`: the entering event can
/// arrive before any Dart isolate is listening.
///
/// iOS will not monitor more than 20 regions for one app. The first 20 are
/// armed and the rest are logged; a user with more than 20 reminders is told so
/// in the app rather than left with silent ones.
///
/// Channels (must match lib/core/location_reminders.dart):
/// `dev.nexus.nexus/location`
/// - `syncLocationGeofences {fences: [{id, notificationId, lat, lng, radiusM,
///   title, placeName, note}]}` — arms every fence, replaces same-id ones, and
///   stops fences whose reminder is gone
/// - `removeLocationGeofences {ids}` — stops and forgets those fences
/// - `takeFiredLocationIds` → `[id]`, clearing the recorded set so each entry
///   is collected exactly once
/// - `currentLocation` → `{ok, lat, lon}` from the last fix, or null; never
///   asks for permission and never waits for a fix
///
/// `dev.nexus.nexus/device` (Android answers these on the same channel)
/// - `requestReminderLocation` → `{ok, permanentlyDenied}` — the one "Always"
///   ask, made when the user adds their first reminder
/// - `openAppSettings` — this app's page in Settings, where a refusal is undone
///
/// Nothing here resolves a place name or talks to a server: the place and its
/// coordinates are typed in the app and never leave the phone.
final class LocationReminders: NSObject, FlutterPlugin, CLLocationManagerDelegate {
  static let locationChannelName = "dev.nexus.nexus/location"
  static let deviceChannelName = "dev.nexus.nexus/device"

  /// One instance for the whole process: the app lifetime outlives any engine
  /// that happens to be attached, and a region handed to a second manager would
  /// leave the first one deaf.
  static let shared = LocationReminders()

  /// Fence payloads, keyed by region identifier, so a relaunch can still name
  /// the reminder it entered.
  private static let payloadsKey = "nexus_location_fence_payloads"

  /// Ids entered since Dart last collected them.
  private static let firedKey = "nexus_location_fired_ids"

  /// iOS's own ceiling for monitored regions.
  private static let maxRegions = 20

  /// Apple's guidance is that very small radii are unreliable, because a region
  /// boundary is decided from cell and Wi-Fi fixes as well as GPS. A fence
  /// smaller than this would miss the arrival it exists for.
  private static let minRadiusM: Double = 50

  private let manager = CLLocationManager()

  /// The permission answer owed to Dart, held across the one system dialog.
  private var pendingPermission: FlutterResult?

  /// Whether the notification permission was asked for this run. The ask
  /// belongs in the foreground: iOS ignores it from a background relaunch,
  /// where the arrival itself may be delivered.
  private var askedForNotifications = false

  override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
  }

  /// Creates the manager at launch so an entry that relaunches the app is
  /// heard even before Flutter asks anything.
  static func startAtLaunch() {
    _ = shared
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = shared
    let location = FlutterMethodChannel(
      name: locationChannelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: location)

    let device = FlutterMethodChannel(
      name: deviceChannelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: device)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "syncLocationGeofences":
      let arguments = call.arguments as? [String: Any]
      let fences = arguments?["fences"] as? [[String: Any]] ?? []
      sync(fences)
      result(nil)

    case "removeLocationGeofences":
      let arguments = call.arguments as? [String: Any]
      let ids = arguments?["ids"] as? [String] ?? []
      remove(ids)
      result(nil)

    case "takeFiredLocationIds":
      result(takeFired())

    case "currentLocation":
      result(currentFix())

    case "requestReminderLocation":
      requestAlways(result)

    case "openAppSettings":
      openAppSettings()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Fences

  private func sync(_ fences: [[String: Any]]) {
    askForNotificationsOnce()
    var payloads = storedPayloads()
    var desired: [String: [String: Any]] = [:]
    for fence in fences {
      guard
        let id = fence["id"] as? String,
        !id.isEmpty,
        let lat = (fence["lat"] as? NSNumber)?.doubleValue,
        let lng = (fence["lng"] as? NSNumber)?.doubleValue
      else {
        // No centre, no fence: a region without coordinates would be a
        // reminder that never rings, which is worse than a missing one.
        continue
      }
      var copy = fence
      copy["lat"] = lat
      copy["lng"] = lng
      desired[id] = copy
    }

    // A reminder that was deleted or spent is no longer in the list. iOS keeps
    // monitoring across launches, so leaving its region alone would ring it on
    // every arrival forever.
    for region in manager.monitoredRegions where desired[region.identifier] == nil {
      manager.stopMonitoring(for: region)
      payloads.removeValue(forKey: region.identifier)
    }

    var armed = manager.monitoredRegions.count
    for (id, fence) in desired {
      let monitored = manager.monitoredRegions.first { $0.identifier == id }
      // A fence that did not move is left alone on purpose: re-arming it would
      // make iOS forget it is already inside, and a repeat reminder would then
      // wait for the person to leave and come back before it fired again.
      if let monitored = monitored, sameCircle(monitored, fence) {
        payloads[id] = fence
        continue
      }
      // Replacing a region means stopping it first: starting a region whose
      // identifier is already monitored is ignored, so a moved or resized
      // fence would keep its old centre otherwise.
      if let monitored = monitored {
        manager.stopMonitoring(for: monitored)
      } else {
        guard armed < Self.maxRegions else {
          NSLog("Nexus location: region limit reached, \(id) not armed")
          continue
        }
        armed += 1
      }
      guard
        let lat = (fence["lat"] as? NSNumber)?.doubleValue,
        let lng = (fence["lng"] as? NSNumber)?.doubleValue
      else { continue }
      let region = CLCircularRegion(
        center: CLLocationCoordinate2D(latitude: lat, longitude: lng),
        radius: radiusOf(fence),
        identifier: id
      )
      // Entry is the reminder. Exit is what re-arms a repeating one: iOS only
      // delivers the next entry after it has seen the exit.
      region.notifyOnEntry = true
      region.notifyOnExit = true
      manager.startMonitoring(for: region)
      payloads[id] = fence
    }

    // Forget payloads of reminders that are no longer armed, or a relaunch
    // would post a notification for a fence the user deleted.
    payloads = payloads.filter { desired[$0.key] != nil }
    storePayloads(payloads)
  }

  private func remove(_ ids: [String]) {
    guard !ids.isEmpty else { return }
    var payloads = storedPayloads()
    for id in ids {
      if let region = manager.monitoredRegions.first(where: { $0.identifier == id }) {
        manager.stopMonitoring(for: region)
      }
      payloads.removeValue(forKey: id)
    }
    storePayloads(payloads)
  }

  /// Re-arms the stored fences after the permission arrives. Regions started
  /// before "Always" was granted are accepted but never delivered, so the list
  /// has to be handed to the manager again once it is allowed to work.
  private func rearmStoredFences() {
    let fences = storedPayloads().map { $0.value }
    guard !fences.isEmpty else { return }
    sync(fences)
  }

  /// Whether the monitored circle already sits where the fence asks. Titles
  /// and notes may change without moving anything, and that must not re-arm.
  private func sameCircle(_ region: CLRegion, _ fence: [String: Any]) -> Bool {
    guard let circle = region as? CLCircularRegion,
      let lat = (fence["lat"] as? NSNumber)?.doubleValue,
      let lng = (fence["lng"] as? NSNumber)?.doubleValue
    else { return false }
    let sameCentre =
      abs(circle.center.latitude - lat) < 0.0000001
      && abs(circle.center.longitude - lng) < 0.0000001
    return sameCentre && abs(circle.radius - radiusOf(fence)) < 0.5
  }

  private func radiusOf(_ fence: [String: Any]) -> Double {
    let asked = (fence["radiusM"] as? NSNumber)?.doubleValue
      ?? LocationDefaults.radiusM
    return max(Self.minRadiusM, asked)
  }

  private func askForNotificationsOnce() {
    guard !askedForNotifications else { return }
    // A region entry can relaunch the app into the background. iOS does not
    // show the permission dialog there, so the flag is left unset and the ask
    // happens on the next launch the person can see.
    guard UIApplication.shared.applicationState == .active else { return }
    askedForNotifications = true
    UNUserNotificationCenter.current().requestAuthorization(
      options: [.alert, .sound]
    ) { _, _ in }
  }

  // MARK: - Fired entries

  /// The region was entered. Post the notification and remember the id for
  /// Dart, which marks the reminder done in the app.
  func locationManager(
    _ manager: CLLocationManager,
    didEnterRegion region: CLRegion
  ) {
    let id = region.identifier
    guard !id.isEmpty else { return }
    postNotification(for: id)
    recordFired(id)
  }

  /// Leaving is deliberately silent: a reminder is about arriving. For a
  /// repeating reminder the exit is still what lets the next entry arrive.
  func locationManager(
    _ manager: CLLocationManager,
    didExitRegion region: CLRegion
  ) {}

  private func postNotification(for id: String) {
    let payload = storedPayloads()[id] ?? [:]
    let title = (payload["title"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let place = (payload["placeName"] as? String) ?? ""
    let note = (payload["note"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // Dart sends the one line the reminder should say: "You need to buy
    // milk." for a task, "You arrived at <place>." for a place. The fallback
    // below is for a fence armed by an older build.
    let message = (payload["message"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let arrival = place.isEmpty
      ? "You have arrived."
      : "You have arrived at \(place)."

    let content = UNMutableNotificationContent()
    content.title = title.isEmpty ? "Reminder" : title
    let line = message.isEmpty ? arrival : message
    content.body = note.isEmpty ? line : "\(note)\n\(line)"
    content.sound = .default

    // The platform's own identifier, so a repeat reminder replaces its old
    // notice instead of stacking one per arrival.
    let identifier = (payload["notificationId"] as? NSNumber).map { "\($0)" } ?? id
    let request = UNNotificationRequest(
      identifier: identifier,
      content: content,
      trigger: nil
    )

    // Handed over without a permission check: the one ask happens while the
    // app is in front (see sync), and iOS simply drops the notice when the
    // person never allowed notifications. The arrival is still recorded, so
    // the reminder is still marked done in the app.
    UNUserNotificationCenter.current().add(request)
  }

  private func recordFired(_ id: String) {
    var fired = UserDefaults.standard.stringArray(forKey: Self.firedKey) ?? []
    if !fired.contains(id) {
      fired.append(id)
      UserDefaults.standard.set(fired, forKey: Self.firedKey)
    }
  }

  private func takeFired() -> [String] {
    let defaults = UserDefaults.standard
    let fired = defaults.stringArray(forKey: Self.firedKey) ?? []
    if !fired.isEmpty {
      defaults.removeObject(forKey: Self.firedKey)
    }
    return fired
  }

  // MARK: - Permission

  private func requestAlways(_ result: @escaping FlutterResult) {
    switch manager.authorizationStatus {
    case .authorizedAlways:
      result(["ok": true, "permanentlyDenied": false])
    case .authorizedWhenInUse:
      // Nexus needs arrivals with the app closed; "While Using" cannot see
      // them. This is a refusal the user can undo in Settings, not a ban.
      result(["ok": false, "permanentlyDenied": false])
    case .denied, .restricted:
      result(["ok": false, "permanentlyDenied": true])
    case .notDetermined:
      // The OS owns the dialog. Answer when the delegate reports a decision,
      // so Dart does not report an answer the person has not given.
      pendingPermission = result
      manager.requestAlwaysAuthorization()
    @unknown default:
      result(["ok": false, "permanentlyDenied": true])
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let status = manager.authorizationStatus
    guard status != .notDetermined else { return }
    if status == .authorizedAlways || status == .authorizedWhenInUse {
      rearmStoredFences()
    }
    guard let result = pendingPermission else { return }
    pendingPermission = nil
    switch status {
    case .authorizedAlways:
      result(["ok": true, "permanentlyDenied": false])
    case .authorizedWhenInUse:
      result(["ok": false, "permanentlyDenied": false])
    default:
      result(["ok": false, "permanentlyDenied": true])
    }
  }

  private func openAppSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else {
      return
    }
    UIApplication.shared.open(url)
  }

  // MARK: - The last fix

  /// The last location this app was given, never a new request: this call only
  /// lets the app check a reminder the user just saved, where waiting for a
  /// fix would leave the screen hanging. Null means "not known yet".
  private func currentFix() -> [String: Any]? {
    guard let location = manager.location else { return nil }
    // A negative horizontal accuracy is a cached fix of unknown quality; it
    // would put the check in the wrong circle.
    guard location.horizontalAccuracy >= 0 else { return nil }
    return [
      "ok": true,
      "lat": location.coordinate.latitude,
      "lon": location.coordinate.longitude,
    ]
  }

  // MARK: - Storage

  private func storedPayloads() -> [String: [String: Any]] {
    let raw = UserDefaults.standard.dictionary(forKey: Self.payloadsKey) ?? [:]
    var payloads: [String: [String: Any]] = [:]
    for (id, value) in raw {
      if let fence = value as? [String: Any] {
        payloads[id] = fence
      }
    }
    return payloads
  }

  private func storePayloads(_ payloads: [String: [String: Any]]) {
    UserDefaults.standard.set(payloads, forKey: Self.payloadsKey)
  }
}

/// The one value this bridge shares with Dart by hand: the radius a reminder
/// gets when the caller names none. Kept here rather than read from a channel,
/// because a fence without one must never be armed at radius zero.
private enum LocationDefaults {
  static let radiusM: Double = 150
}
