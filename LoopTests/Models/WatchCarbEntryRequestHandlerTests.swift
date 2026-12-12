import XCTest
import LoopKit
import LoopCore
@testable import Loop

@MainActor
final class WatchCarbEntryRequestHandlerTests: XCTestCase {
    private let receiptDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func meal(at date: Date, grams: Double = 30) -> NewCarbEntry {
        NewCarbEntry(syncIdentifier: "watch-meal", quantity: LoopQuantity(unit: .gram, doubleValue: grams),
                     startDate: date, foodType: nil, absorptionTime: nil)
    }

    private func bolusMessage(meal: NewCarbEntry?, sentAt date: Date) -> [String: Any] {
        SetBolusUserInfo(value: 1.5, startDate: date, contextDate: date.addingTimeInterval(-5),
                         carbEntry: meal, activationType: .manualRecommendationAccepted).rawValue
    }

    func testThirtySecondOldSaveIsRejectedBeforeEffects() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)
        let message = bolusMessage(meal: meal(at: receiptDate), sentAt: receiptDate.addingTimeInterval(-30))

        do {
            _ = try await handler.handle(message)
            XCTFail("A stale save must be rejected")
        } catch {
            XCTAssertEqual(error as? WatchDataManagerError, .expiredBolusRecommendation)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testManualBolusWithoutCarbsStillReachesSaveEffect() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)

        let response = try await handler.handle(bolusMessage(meal: nil, sentAt: receiptDate))

        let saved = try XCTUnwrap(effects.saves.first)
        XCTAssertNil(saved.carbEntry)
        XCTAssertEqual(saved.value, 1.5)
        XCTAssertEqual(effects.saves.count, 1)
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertEqual(response["source"] as? String, "saveAndBolus")
    }

    func testMalformedSaveInvokesNeitherEffect() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)

        do {
            _ = try await handler.handle(["name": SetBolusUserInfo.name])
            XCTFail("An undecodable save must be rejected")
        } catch {
            XCTAssertEqual(error as? WatchDataManagerError, .decodingError)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testMalformedRecommendationInvokesNeitherEffect() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)

        let response = try await handler.handle(["name": GetBolusRecommendationUserInfo.name])

        XCTAssertTrue(response.isEmpty)
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testMaximumRejectionStopsRecommendationBeforeAnyEffect() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate, limits: CarbEntryLimits(warningGrams: 20, maximumGrams: 30)!)
        let message = GetBolusRecommendationUserInfo(carbEntry: meal(at: receiptDate, grams: 31), confirmedCarbWarningGrams: 20).rawValue
        do {
            _ = try await handler.handle(message)
            XCTFail("Above-maximum carbs must not be recommended")
        } catch {
            XCTAssertEqual(error as? CarbEntryAmountError, .maximumExceeded)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testMaximumRejectionStopsSaveAndBolusBeforeAnyEffect() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate, limits: CarbEntryLimits(warningGrams: 20, maximumGrams: 30)!)
        let message = bolusMessage(meal: meal(at: receiptDate, grams: 31), sentAt: receiptDate)
        do {
            _ = try await handler.handle(message)
            XCTFail("Above-maximum carbs must not be saved or bolused")
        } catch {
            XCTAssertEqual(error as? CarbEntryAmountError, .maximumExceeded)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testLoweredWarningRequiresFreshConfirmationBeforeSave() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate, limits: CarbEntryLimits(warningGrams: 20, maximumGrams: 60)!)
        let message = SetBolusUserInfo(value: 1, startDate: receiptDate, contextDate: nil, carbEntry: meal(at: receiptDate), activationType: .manualRecommendationAccepted, confirmedCarbWarningGrams: 25).rawValue
        do {
            _ = try await handler.handle(message)
            XCTFail("Confirmation of an older, higher threshold must be renewed")
        } catch {
            XCTAssertEqual(error as? CarbEntryAmountError, .confirmationRequired)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testLargeMealWithoutConfirmationDoesNotReachRecommendation() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate, limits: CarbEntryLimits(warningGrams: 20, maximumGrams: 60)!)
        do {
            _ = try await handler.handle(GetBolusRecommendationUserInfo(carbEntry: meal(at: receiptDate)).rawValue)
            XCTFail("Large meals require confirmation")
        } catch {
            XCTAssertEqual(error as? CarbEntryAmountError, .confirmationRequired)
        }
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testConfirmedLargeMealForwardsConfirmationAndResponse() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate, limits: CarbEntryLimits(warningGrams: 20, maximumGrams: 60)!)
        let entry = meal(at: receiptDate, grams: 60)
        let message = SetBolusUserInfo(value: 1, startDate: receiptDate, contextDate: nil, carbEntry: entry, activationType: .manualRecommendationAccepted, confirmedCarbWarningGrams: 20).rawValue
        let response = try await handler.handle(message)
        let saved = try XCTUnwrap(effects.saves.first)
        XCTAssertEqual(effects.saves.count, 1)
        XCTAssertEqual(saved.carbEntry, entry)
        XCTAssertEqual(saved.confirmedCarbWarningGrams, 20)
        XCTAssertEqual(response["source"] as? String, "saveAndBolus")
        XCTAssertTrue(effects.recommendations.isEmpty)
    }

    func testChangedMaximumDuringRecommendationRejectsObsoleteResponse() async {
        var current = CarbEntryLimits(warningGrams: 40, maximumGrams: 60)!
        var saves = 0
        let handler = WatchCarbEntryRequestHandler(now: { self.receiptDate }, limits: { current }, recommend: { _ in
            current = CarbEntryLimits(warningGrams: 10, maximumGrams: 20)!
            return ["source": "obsolete"]
        }, saveAndBolus: { _ in saves += 1; return [:] })
        do {
            _ = try await handler.handle(GetBolusRecommendationUserInfo(carbEntry: meal(at: receiptDate)).rawValue)
            XCTFail("A response exceeding the latest maximum must not be returned")
        } catch {
            XCTAssertEqual(error as? CarbEntryAmountError, .maximumExceeded)
        }
        XCTAssertEqual(saves, 0)
    }

    func testAcceptedSaveUsesOneSettingsSnapshotThroughCompletion() async throws {
        var current = CarbEntryLimits(warningGrams: 40, maximumGrams: 60)!
        var saves = 0
        let handler = WatchCarbEntryRequestHandler(now: { self.receiptDate }, limits: { current }, recommend: { _ in [:] }, saveAndBolus: { _ in
            saves += 1
            current = CarbEntryLimits(warningGrams: 10, maximumGrams: 20)!
            return ["source": "accepted"]
        })
        let response = try await handler.handle(bolusMessage(meal: meal(at: receiptDate), sentAt: receiptDate))
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(response["source"] as? String, "accepted")
    }

    @MainActor
    private final class Effects {
        var recommendations: [NewCarbEntry?] = []
        var saves: [SetBolusUserInfo] = []

        func handler(now: Date, limits: CarbEntryLimits = .defaults) -> WatchCarbEntryRequestHandler {
            WatchCarbEntryRequestHandler(now: { now }, limits: { limits }, recommend: { entry in
                self.recommendations.append(entry)
                return ["source": "recommendation"]
            }, saveAndBolus: { request in
                self.saves.append(request)
                return ["source": "saveAndBolus"]
            })
        }
    }
}
