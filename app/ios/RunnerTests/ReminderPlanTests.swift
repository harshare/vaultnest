import UserNotifications
import XCTest

@testable import Runner

final class ReminderPlanTests: XCTestCase {
  private let zone = TimeZone(identifier: "Europe/London")!

  private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

  /// 2027-01-01.
  private let newYear = 20819

  private func plan(_ before: [Int], _ documents: [Int], at now: String, _ zone: TimeZone? = nil)
    -> [Int]
  {
    ReminderPlan.days(
      daysBefore: before, documents: documents, now: at(now), zone: zone ?? self.zone)
  }

  func testOneForEachDayHoweverManyDocuments() {
    XCTAssertEqual(
      plan([30, 0], [newYear + 40, newYear + 40, newYear + 10], at: "2027-01-01T08:00:00Z"),
      [newYear + 10, newYear + 40])
    // 30 days before the one is the day the other expires.
    XCTAssertEqual(
      plan([30, 0], [newYear + 40, newYear + 70], at: "2027-01-01T08:00:00Z"),
      [newYear + 10, newYear + 40, newYear + 70])
  }

  func testTodayOnlyBeforeNine() {
    XCTAssertEqual(plan([0], [newYear], at: "2027-01-01T08:59:59Z"), [newYear])
    XCTAssertEqual(plan([0], [newYear], at: "2027-01-01T09:00:00Z"), [])
  }

  func testTheDayIsTheOneOnTheWall() {
    let auckland = TimeZone(identifier: "Pacific/Auckland")!
    // Already 2 January there, 5 in the morning.
    XCTAssertEqual(
      plan([0], [newYear, newYear + 1], at: "2027-01-01T16:00:00Z", auckland), [newYear + 1])
    let honolulu = TimeZone(identifier: "Pacific/Honolulu")!
    // Still 31 December there, in the evening.
    XCTAssertEqual(plan([0], [newYear - 1, newYear], at: "2027-01-01T05:00:00Z", honolulu), [newYear])
  }

  func testTheSoonestIfThereAreTooMany() {
    let days = plan([0], Array((newYear + 1...newYear + 100).reversed()), at: "2027-01-01T12:00:00Z")
    XCTAssertEqual(days, Array(newYear + 1...newYear + 64))
  }

  func testNothingWithoutDaysOrDocuments() {
    XCTAssertEqual(plan([], [newYear + 9], at: "2027-01-01T08:00:00Z"), [])
    XCTAssertEqual(plan([30], [], at: "2027-01-01T08:00:00Z"), [])
  }

  func testNineInTheMorningWhereverThePhoneIs() throws {
    let time = ReminderPlan.time(on: 40000)  // 2079-07-08
    XCTAssertNil(time.timeZone)
    XCTAssertNil(time.calendar)
    let trigger = UNCalendarNotificationTrigger(dateMatching: time, repeats: false)
    let date = try XCTUnwrap(trigger.nextTriggerDate())
    var here = Calendar(identifier: .gregorian)
    here.timeZone = .current
    XCTAssertEqual(
      here.dateComponents([.year, .month, .day, .hour, .minute], from: date),
      DateComponents(year: 2079, month: 7, day: 8, hour: 9, minute: 0))
  }

  func testInTheCalendarOfThePhone() {
    let buddhist = ReminderPlan.time(on: newYear, as: .buddhist)
    XCTAssertEqual([buddhist.year, buddhist.month, buddhist.day], [2570, 1, 1])
    for identifier in [Calendar.Identifier.gregorian, .japanese, .buddhist, .islamicUmmAlQura] {
      var calendar = Calendar(identifier: identifier)
      calendar.timeZone = zone
      XCTAssertEqual(
        calendar.date(from: ReminderPlan.time(on: newYear, as: identifier)),
        at("2027-01-01T09:00:00Z"))
    }
  }
}
