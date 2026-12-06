import XCTest
import LoopCore

final class WatchCarbEntryDateBoundsTests: XCTestCase {
    private let initialDate = Date(timeIntervalSince1970: 1_800_000_000)

    func testWatchDateButtonsUseEightHourPastAndOneHourFutureBounds() {
        let bounds = WatchCarbEntryDateBounds(initialDate: initialDate)
        XCTAssertEqual(bounds.dates.lowerBound, initialDate.addingTimeInterval(-28800))
        XCTAssertEqual(bounds.dates.upperBound, initialDate.addingTimeInterval(3600))
    }

    func testWatchCrownAllowsSixtyFutureMinutes() {
        let bounds = WatchCarbEntryDateBounds(initialDate: initialDate)
        XCTAssertEqual(bounds.minuteOffsets, -480...60)
    }

    func testHandoffBeyondLimitIsClampedToOneHour() {
        let bounds = WatchCarbEntryDateBounds(initialDate: initialDate)
        XCTAssertEqual(bounds.clampingFutureDate(initialDate.addingTimeInterval(14400)), initialDate.addingTimeInterval(3600))
    }

    func testHandoffWithinLimitKeepsOriginalTime() {
        let bounds = WatchCarbEntryDateBounds(initialDate: initialDate)
        let mealTime = initialDate.addingTimeInterval(1800)
        XCTAssertEqual(bounds.clampingFutureDate(mealTime), mealTime)
    }
}
