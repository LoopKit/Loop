import XCTest
import Testing
import LoopKit
import LoopCore

final class CarbEntryLimitsTests: XCTestCase {
    func testSharedDefaultsMatchHistoricalLimits() {
        XCTAssertEqual(CarbEntryLimits.defaults.warningGrams, 99)
        XCTAssertEqual(CarbEntryLimits.defaults.maximumGrams, 250)
    }

    func testInvalidPrecisionAndOrderingAreRejected() {
        XCTAssertNil(CarbEntryLimits(warningGrams: 1.01, maximumGrams: 2))
        XCTAssertNil(CarbEntryLimits(warningGrams: 10, maximumGrams: 10))
        XCTAssertNil(CarbEntryLimits(warningGrams: 10, maximumGrams: .infinity))
        XCTAssertNil(CarbEntryLimits(warningGrams: .nan, maximumGrams: 20))
    }

    func testWatchIntegerCeilingFloorsFractionalMaximum() throws {
        let limits = try XCTUnwrap(CarbEntryLimits(warningGrams: 30, maximumGrams: 60.9))
        XCTAssertEqual(limits.maximumWholeGrams, 60)
    }

    func testSubgramMaximumLeavesNoPositiveWatchAmount() throws {
        let limits = try XCTUnwrap(CarbEntryLimits(warningGrams: 0.1, maximumGrams: 0.9))
        XCTAssertEqual(limits.maximumWholeGrams, 0)
    }

    func testLimitsPersistInCachedWatchContext() throws {
        let context = WatchContext()
        let limits = try XCTUnwrap(CarbEntryLimits(warningGrams: 30, maximumGrams: 60.9))
        context.carbEntryLimits = limits
        // The Watch persists this raw representation between launches.
        let restored = try XCTUnwrap(WatchContext(rawValue: context.rawValue))
        XCTAssertEqual(restored.effectiveCarbEntryLimits, limits)
        XCTAssertEqual(restored.effectiveCarbEntryLimits.maximumQuantity.doubleValue(for: .gram), 60.9)
    }

    func testOlderWatchContextFallsBackToDefaultLimits() throws {
        let oldContext = WatchContext().rawValue
        XCTAssertNil(oldContext["carbEntryLimits"])
        let restored = try XCTUnwrap(WatchContext(rawValue: oldContext))
        XCTAssertEqual(restored.effectiveCarbEntryLimits.warningGrams, 99)
        XCTAssertEqual(restored.effectiveCarbEntryLimits.maximumGrams, 250)
    }

    func testDelayedContextCannotRestoreOldLimitsForTheSameGlucoseSample() throws {
        let glucoseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let older = WatchContext(creationDate: glucoseDate.addingTimeInterval(1), glucoseDate: glucoseDate)
        older.carbEntryLimits = .defaults
        let newer = WatchContext(creationDate: glucoseDate.addingTimeInterval(2), glucoseDate: glucoseDate)
        newer.carbEntryLimits = try XCTUnwrap(CarbEntryLimits(warningGrams: 30, maximumGrams: 60))

        XCTAssertTrue(newer.shouldReplace(older))
        XCTAssertFalse(older.shouldReplace(newer))
    }

    func testInvalidContextLimitsFallBackToDefaults() throws {
        var rawContext = WatchContext().rawValue
        rawContext["carbEntryLimits"] = ["warningGrams": 100.0, "maximumGrams": 50.0]
        let restored = try XCTUnwrap(WatchContext(rawValue: rawContext))
        XCTAssertEqual(restored.effectiveCarbEntryLimits, .defaults)
    }

    func testRecommendationConfirmationRoundTripsAndIsOptionalForOlderWatch() throws {
        let confirmed = GetBolusRecommendationUserInfo(carbEntry: nil, confirmedCarbWarningGrams: 30)
        XCTAssertEqual(GetBolusRecommendationUserInfo(rawValue: confirmed.rawValue)?.confirmedCarbWarningGrams, 30)
        let older = GetBolusRecommendationUserInfo(carbEntry: nil).rawValue
        XCTAssertNil(try XCTUnwrap(GetBolusRecommendationUserInfo(rawValue: older)).confirmedCarbWarningGrams)
    }

    func testSaveConfirmationRoundTripsAndIsOptionalForOlderWatch() throws {
        let request = SetBolusUserInfo(value: 1, startDate: Date(timeIntervalSince1970: 1800000000), contextDate: nil, carbEntry: nil, activationType: .manualRecommendationAccepted, confirmedCarbWarningGrams: 30)
        XCTAssertEqual(SetBolusUserInfo(rawValue: request.rawValue)?.confirmedCarbWarningGrams, 30)
        var older = request.rawValue
        older["cw"] = nil
        XCTAssertNil(try XCTUnwrap(SetBolusUserInfo(rawValue: older)).confirmedCarbWarningGrams)
    }
}

struct CarbEntrySaveAmountTests {
    @Test(arguments: [true, false])
    func rawMaximumAppliesRegardlessOfWarningPolicy(warnForLargeAmounts: Bool) throws {
        let limits = try #require(CarbEntryLimits(warningGrams: 30.1, maximumGrams: 60.4))

        #expect(throws: CarbEntryAmountError.maximumExceeded) {
            try limits.quantityForSaving(enteredGrams: 60.41, originalGrams: nil, warnForLargeAmounts: warnForLargeAmounts)
        }
    }
}
