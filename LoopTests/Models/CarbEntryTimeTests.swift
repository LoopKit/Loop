import XCTest
import LoopKit
import LoopCore

final class CarbEntryTimeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(at date: Date) -> NewCarbEntry {
        NewCarbEntry(syncIdentifier: UUID().uuidString,
                     quantity: LoopQuantity(unit: .gram, doubleValue: 30), startDate: date,
                     foodType: nil, absorptionTime: nil)
    }

    func testEntryAtFutureLimitIsAccepted() {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime))
        XCTAssertNoThrow(try CarbEntryTimeError.validate(meal, now: now))
    }

    func testEntryBeyondFutureLimitIsRejected() {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime + 1))
        XCTAssertThrowsError(try CarbEntryTimeError.validate(meal, now: now)) {
            XCTAssertEqual($0 as? CarbEntryTimeError, .tooFarInFuture)
        }
    }

    func testPastEntryRemainsAccepted() {
        XCTAssertNoThrow(try CarbEntryTimeError.validate(entry(at: now.addingTimeInterval(-3600)), now: now))
    }

    func testManualBolusWithoutCarbsHasNoMealTimeRestriction() {
        XCTAssertNoThrow(try CarbEntryTimeError.validate(nil, now: now))
    }

    func testFutureBoundaryMovesForwardWithPhoneReceiptTime() {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime + 60))
        XCTAssertThrowsError(try CarbEntryTimeError.validate(meal, now: now))
        XCTAssertNoThrow(try CarbEntryTimeError.validate(meal, now: now.addingTimeInterval(60)))
    }

    func testNonFiniteFutureDateIsRejected() {
        XCTAssertThrowsError(try CarbEntryTimeError.validate(entry(at: Date(timeIntervalSince1970: .infinity)), now: now))
    }
}
