//
//  MealPiecesTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopAlgorithm
import LoopCore
import LoopKit
import XCTest
@testable import Loop

@MainActor
final class MealPiecesTests: XCTestCase {
    private let times: DefaultAbsorptionTimes = (fast: .minutes(30), medium: .hours(3), slow: .hours(5))

    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int, second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: minute, second: second))!
    }

    // MARK: Speeds

    func testAFoodThatStandsForASpeedFollowsTheTime() {
        XCTAssertEqual(MealSpeed.nearest(to: .minutes(30), in: times), .fast)
        XCTAssertEqual(MealSpeed.nearest(to: .hours(2.5), in: times), .medium)
        XCTAssertEqual(MealSpeed.nearest(to: .hours(8), in: times), .slow)
        XCTAssertTrue(MealSpeed.isStandIn("🌮"))
        XCTAssertFalse(MealSpeed.isStandIn("🍔"))
    }

    // MARK: The curve

    /// Checked against the model the algorithm itself uses.
    func testTheCurveIsLoopsAbsorptionModel() {
        let model = CarbAbsorptionModel.piecewiseLinear.model
        for share in stride(from: 0.0, through: 1.2, by: 0.05) {
            XCTAssertEqual(MealModel.absorbed(share), model.percentAbsorptionAtPercentTime(share), accuracy: 0.0001)
        }
        XCTAssertEqual(MealModel.absorbed(MealModel.half), 0.5, accuracy: 0.0001)
    }

    func testEarlierCarbsAreReadBetweenTheirValues() {
        let start = date(1, 18, 0)
        let earlier = CarbsTimeline([0.0, 300, 600, 900].enumerated().map { TimedValue(date: start.addingTimeInterval($1), value: [10, 5, 0.2, 0][$0]) })
        XCTAssertEqual(earlier.grams(at: start.addingTimeInterval(150)), 7.5, accuracy: 0.001)
        XCTAssertEqual(earlier.grams(at: start.addingTimeInterval(300)), 5, accuracy: 0.001)
        XCTAssertEqual(earlier.grams(at: start.addingTimeInterval(-1)), 0)
        XCTAssertEqual(earlier.grams(at: start.addingTimeInterval(901)), 0)
        XCTAssertEqual(earlier.gone(after: start), start.addingTimeInterval(600))
        XCTAssertEqual(CarbsTimeline().grams(at: start), 0)
        XCTAssertEqual(earlier.most(from: start.addingTimeInterval(-3600), to: start.addingTimeInterval(3600)), 10)
        XCTAssertEqual(earlier.most(from: start.addingTimeInterval(450), to: start.addingTimeInterval(3600)), 2.6, accuracy: 0.001)
    }

    // MARK: The time of day

    /// Opened just after midnight, so 23:10 on the wheel is yesterday's.
    func testATimeBeforeMidnightIsYesterdays() {
        let now = date(2, 0, 20)
        let range = now.addingTimeInterval(.hours(-12))...now.addingTimeInterval(.hours(1))
        XCTAssertEqual(MealWords.moment(at: date(2, 23, 10), within: range, keeping: now, calendar: calendar), date(1, 23, 10))
        XCTAssertEqual(MealWords.moment(at: date(2, 0, 50), within: range, keeping: now, calendar: calendar), date(2, 0, 50))
    }

    /// Opened just before midnight, so 00:15 is tomorrow's.
    func testATimeAfterMidnightIsTomorrows() {
        let now = date(1, 23, 40)
        let range = now.addingTimeInterval(.hours(-12))...now.addingTimeInterval(.hours(1))
        XCTAssertEqual(MealWords.moment(at: date(1, 0, 15), within: range, keeping: now, calendar: calendar), date(2, 0, 15))
    }

    func testATimeOutsideTheRangeGoesToTheNearerEnd() {
        let now = date(1, 18, 30, second: 20)
        let range = now.addingTimeInterval(.hours(-12))...now.addingTimeInterval(.hours(1))
        XCTAssertEqual(MealWords.moment(at: date(1, 20, 0), within: range, keeping: now, calendar: calendar), range.upperBound)
        XCTAssertEqual(MealWords.moment(at: date(1, 5, 0), within: range, keeping: now, calendar: calendar), range.lowerBound)
        // The same minute as the start of the range, a few seconds before it.
        XCTAssertEqual(MealWords.moment(at: date(1, 6, 30), within: range, keeping: now, calendar: calendar), range.lowerBound)
    }

    /// 01:30 happens twice when the clocks go back. Just after, it means the later one. A meal from before the change stays there.
    func testARepeatedTimeStaysOnItsSideOfTheChange() {
        let second = calendar.date(from: DateComponents(timeZone: .gmt, year: 2027, month: 10, day: 31, hour: 1, minute: 30))!
        let first = second.addingTimeInterval(.hours(-1))
        let now = second.addingTimeInterval(.minutes(30))
        let range = now.addingTimeInterval(.hours(-12))...now.addingTimeInterval(.hours(1))
        for time in [first, second] {
            XCTAssertEqual(MealWords.moment(at: time, within: range, keeping: now, calendar: calendar), second)
            XCTAssertEqual(MealWords.moment(at: time, within: range, keeping: first.addingTimeInterval(.minutes(-10)), calendar: calendar), first)
        }
        // Each says which it is.
        XCTAssertNotEqual(MealWords.clock(first, calendar: calendar), MealWords.clock(second, calendar: calendar))
        XCTAssertEqual(MealWords.clock(now, calendar: calendar), LoopFormat.time(now))
    }

    func testEatenReadsTheWayItWasChosen() {
        let now = date(2, 0, 20)
        func eaten(_ date: Date, _ minutesAgo: Int? = nil) -> String {
            let words = MealWords.eaten(date, minutesAgo: minutesAgo, now: now, calendar: calendar)
            return "\(words.lead) \(words.value)"
        }
        XCTAssertEqual(eaten(now, 0), "Eaten now")
        XCTAssertEqual(eaten(date(1, 23, 50), 30), "Eaten 30 min ago")
        XCTAssertTrue(eaten(date(1, 23, 10)).hasSuffix("yesterday"))
        XCTAssertTrue(eaten(date(2, 0, 50)).hasPrefix("Eating at"))
        XCTAssertFalse(eaten(date(2, 0, 5)).hasSuffix("yesterday"))
    }

    func testTheSameMinuteIgnoresItsSeconds() {
        XCTAssertTrue(MealWords.isSameMinute(date(1, 12, 34, second: 45), date(1, 12, 34)))
        XCTAssertFalse(MealWords.isSameMinute(date(1, 12, 34, second: 59), date(1, 12, 35)))
        XCTAssertFalse(MealWords.isSameMinute(date(1, 12, 34), date(1, 13, 34)))
    }

    func testDurations() {
        XCTAssertEqual(MealWords.duration(.minutes(30)), "30 minutes")
        XCTAssertEqual(MealWords.duration(.hours(1)), "1 hour")
        XCTAssertEqual(MealWords.duration(.hours(4.5)), "4.5 hours")
        XCTAssertEqual(MealWords.duration(.minutes(140)), LoopFormat.duration(.minutes(140)))
    }

    // MARK: The amount

    func testTheAmountTakesThreeDigitsAndOneDecimalPlace() {
        for text in ["", "4", "45", "250", "12.5", "100.5", ".5", "3."] {
            XCTAssertTrue(CarbAmountText.allows(text, separator: "."), text)
        }
        for text in ["1000", "12.55", "1.2.3", "4a", "-4", "4,5"] {
            XCTAssertFalse(CarbAmountText.allows(text, separator: "."), text)
        }
        XCTAssertTrue(CarbAmountText.allows("4,5", separator: ","))
    }

    func testDigitsReplaceAnAmountThatWasFilledIn() {
        func typing(_ key: String, after text: String, filledIn: Bool, separator: String = ".") -> String? {
            CarbAmountText.typing(key, in: NSRange(location: text.count, length: 0), of: text as NSString, wasFilledIn: filledIn, separator: separator)
        }
        XCTAssertEqual(typing("5", after: "12", filledIn: true), "5")
        XCTAssertEqual(typing("5", after: "12", filledIn: false), "125")
        XCTAssertNil(typing("5", after: "125", filledIn: false))
        // Backspace edits what's there either way.
        XCTAssertEqual(CarbAmountText.typing("", in: NSRange(location: 1, length: 1), of: "12", wasFilledIn: true, separator: "."), "1")
        // The other decimal mark counts as this one.
        XCTAssertEqual(typing(".", after: "3", filledIn: false, separator: ","), "3,")
        XCTAssertEqual(typing(",", after: "3", filledIn: false), "3.")
        XCTAssertNil(typing(",", after: "3.5", filledIn: false))
    }

    func testAnAmountFromALinkIsOneTheFieldCouldHold() {
        XCTAssertEqual(CarbAmountText.entered(45.04), 45)
        XCTAssertEqual(CarbAmountText.entered(999.94), 999.9)
        for grams in [-5, 0, 0.04, 999.99, 1000, 1e300, .infinity, .nan] {
            XCTAssertNil(CarbAmountText.entered(grams), "\(grams)")
        }
    }

    func testAnAmountReadsBackAsItWasTyped() {
        for grams in [0.5, 12, 45, 100.5] {
            XCTAssertEqual(CarbAmountText.grams(in: CarbAmountText.text(for: grams)), grams)
        }
        XCTAssertEqual(CarbAmountText.text(for: 0), "")
        XCTAssertEqual(CarbAmountText.text(for: nil), "")
    }
}
