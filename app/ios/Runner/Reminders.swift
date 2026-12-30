import Flutter
import UIKit
import UserNotifications

/// Reminders for documents that expire, for
/// `lib/src/features/reminders/reminder_service.dart`. What `Expiry.kt` is on
/// Android, without the widget.
///
/// iOS doesn't run an app every day, so it gets the reminders ahead of time and
/// keeps them itself, not encrypted. That is why it gets nothing but the days
/// to remind on, and the same text for all of them: not which document, how
/// many, or how many days are left.
@MainActor
final class Reminders: NSObject, UNUserNotificationCenterDelegate {
  private let channel: FlutterMethodChannel
  private let center = UNUserNotificationCenter.current()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/reminders", binaryMessenger: messenger)
    super.init()
    center.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "isAllowed":
      center.getNotificationSettings { settings in
        let allowed = settings.authorizationStatus == .authorized
        DispatchQueue.main.async { result(allowed) }
      }
    case "request":
      // Asks only once. After a refusal it says no at once.
      center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
        DispatchQueue.main.async { result(allowed) }
      }
    case "openSettings":
      var link = UIApplication.openSettingsURLString
      if #available(iOS 16.0, *) { link = UIApplication.openNotificationSettingsURLString }
      if let url = URL(string: link) { UIApplication.shared.open(url) }
      result(nil)
    case "update":
      let arguments = call.arguments as? [String: Any]
      let daysBefore = arguments?["daysBefore"] as? [Int] ?? []
      update(daysBefore: daysBefore, documents: arguments?["days"] as? [Int] ?? [])
      result(nil)
    case "clear":
      clear()
      result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  /// Replaces what is planned. The notification center does these in order.
  private func update(daysBefore: [Int], documents: [Int]) {
    if daysBefore.isEmpty { return clear() }
    center.removeAllPendingNotificationRequests()
    for day in ReminderPlan.days(daysBefore: daysBefore, documents: documents, now: Date()) {
      let content = UNMutableNotificationContent()
      content.title = "Check your documents"
      content.body = "One or more expire soon or today. Open Documents in the app to see more."
      content.sound = .default
      let trigger = UNCalendarNotificationTrigger(
        dateMatching: ReminderPlan.time(on: day), repeats: false)
      // If it fails, the next unlock tries again.
      center.add(
        UNNotificationRequest(
          identifier: UUID().uuidString, content: content, trigger: trigger))
    }
  }

  private func clear() {
    center.removeAllPendingNotificationRequests()
    center.removeAllDeliveredNotifications()
  }

  /// Also while the app is open. iOS would drop it otherwise.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    done([.banner, .list, .sound])
  }
}

/// When to remind. Days are counted from 1970-01-01, on the user's calendar.
/// Only logic, and the time is always passed in: `ReminderPlanTests` tests it.
enum ReminderPlan {
  /// iOS keeps no more. Later ones are planned at a later unlock.
  static let limit = 64
  static let hour = 9

  /// The days to remind on, soonest first. Never says for how many documents.
  /// One that would have been earlier today isn't made up for: the user has just
  /// opened the vault, where Documents shows what expires soon.
  static func days(
    daysBefore: [Int], documents: [Int], now: Date, zone: TimeZone = .current
  ) -> [Int] {
    let local = Int(floor(now.timeIntervalSince1970)) + zone.secondsFromGMT(for: now)
    let today = Int((Double(local) / 86400).rounded(.down))
    let first = local - today * 86400 < hour * 3600 ? today : today + 1
    let days = Set(documents.flatMap { day in daysBefore.map { day - $0 } })
    return Array(days.filter { $0 >= first }.sorted().prefix(limit))
  }

  /// In the morning of `day`, wherever the phone is then. It is without a time
  /// zone or calendar, since a calendar brings its time zone along. So it counts
  /// the way the phone does, such as in Buddhist years.
  static func time(on day: Int, as phone: Calendar.Identifier = Calendar.current.identifier)
    -> DateComponents
  {
    var calendar = Calendar(identifier: phone)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = Date(timeIntervalSince1970: Double(day) * 86400)
    let parts = calendar.dateComponents([.era, .year, .month, .day], from: date)
    return DateComponents(
      era: parts.era, year: parts.year, month: parts.month, day: parts.day, hour: hour)
  }
}
