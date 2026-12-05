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

    func testDelayedRequestUsesPhoneReceiptTime() {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime + 60))
        XCTAssertThrowsError(try CarbEntryTimeError.validate(meal, now: now))
        XCTAssertNoThrow(try CarbEntryTimeError.validate(meal, now: now.addingTimeInterval(60)))
    }

    func testRecommendationMessagePreservesOutOfRangeDateForRejection() throws {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime + 1))
        let request = GetBolusRecommendationUserInfo(carbEntry: meal)
        let decoded = try XCTUnwrap(GetBolusRecommendationUserInfo(rawValue: request.rawValue))
        XCTAssertThrowsError(try CarbEntryTimeError.validate(decoded.carbEntry, now: now))
    }

    func testSaveAndBolusMessagePreservesOutOfRangeDateForRejection() throws {
        let meal = entry(at: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime + 1))
        let request = SetBolusUserInfo(value: 1, startDate: now, contextDate: nil,
                                       carbEntry: meal, activationType: .manualRecommendationAccepted)
        let decoded = try XCTUnwrap(SetBolusUserInfo(rawValue: request.rawValue))
        XCTAssertThrowsError(try CarbEntryTimeError.validate(decoded.carbEntry, now: now))
    }

    func testNonFiniteFutureDateIsRejected() {
        XCTAssertThrowsError(try CarbEntryTimeError.validate(entry(at: Date(timeIntervalSince1970: .infinity)), now: now))
    }
}
