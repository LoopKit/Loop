import XCTest
import LoopKit
import LoopCore
@testable import Loop

@MainActor
final class WatchCarbEntryRequestHandlerTests: XCTestCase {
    private let receiptDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func meal(at date: Date) -> NewCarbEntry {
        NewCarbEntry(syncIdentifier: "watch-meal", quantity: LoopQuantity(unit: .gram, doubleValue: 30),
                     startDate: date, foodType: nil, absorptionTime: nil)
    }

    private func bolusMessage(meal: NewCarbEntry?, sentAt date: Date) -> [String: Any] {
        SetBolusUserInfo(value: 1.5, startDate: date, contextDate: date.addingTimeInterval(-5),
                         carbEntry: meal, activationType: .manualRecommendationAccepted).rawValue
    }

    func testRejectedRecommendationInvokesNeitherEffect() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)
        let message = GetBolusRecommendationUserInfo(carbEntry: meal(at: receiptDate.addingTimeInterval(3601))).rawValue

        do {
            _ = try await handler.handle(message)
            XCTFail("A meal beyond one hour must be rejected")
        } catch {
            XCTAssertEqual(error as? CarbEntryTimeError, .tooFarInFuture)
        }
        XCTAssertEqual(effects.recommendations.count, 0)
        XCTAssertEqual(effects.saves.count, 0)
    }

    func testRejectedSaveAndBolusInvokesNeitherEffect() async {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)
        let message = bolusMessage(meal: meal(at: receiptDate.addingTimeInterval(3601)), sentAt: receiptDate)

        do {
            _ = try await handler.handle(message)
            XCTFail("A meal beyond one hour must not be saved or bolused")
        } catch {
            XCTAssertEqual(error as? CarbEntryTimeError, .tooFarInFuture)
        }
        XCTAssertEqual(effects.recommendations.count, 0)
        XCTAssertEqual(effects.saves.count, 0)
    }

    func testBoundaryRecommendationForwardsEntryAndReturnsResponse() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)
        let entry = meal(at: receiptDate.addingTimeInterval(3600))

        let response = try await handler.handle(GetBolusRecommendationUserInfo(carbEntry: entry).rawValue)

        XCTAssertEqual(effects.recommendations.count, 1)
        let forwarded = try XCTUnwrap(effects.recommendations.first)
        XCTAssertEqual(forwarded, entry)
        XCTAssertTrue(effects.saves.isEmpty)
        XCTAssertEqual(response["source"] as? String, "recommendation")
    }

    func testBoundarySaveAndBolusForwardsAllFieldsAndReturnsResponse() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate)
        let entry = meal(at: receiptDate.addingTimeInterval(3600))
        let message = bolusMessage(meal: entry, sentAt: receiptDate)

        let response = try await handler.handle(message)

        let saved = try XCTUnwrap(effects.saves.first)
        XCTAssertEqual(effects.saves.count, 1)
        XCTAssertTrue(effects.recommendations.isEmpty)
        XCTAssertEqual(saved.carbEntry, entry)
        XCTAssertEqual(saved.value, 1.5)
        XCTAssertEqual(saved.startDate, receiptDate)
        XCTAssertEqual(saved.contextDate, receiptDate.addingTimeInterval(-5))
        XCTAssertEqual(saved.activationType, .manualRecommendationAccepted)
        XCTAssertEqual(response["source"] as? String, "saveAndBolus")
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

    func testBolusGivenAfterTheRecommendationRejectsTheSave() async {
        let effects = Effects()
        effects.lastManualBolusDate = receiptDate.addingTimeInterval(-2)
        let handler = effects.handler(now: receiptDate)

        do {
            _ = try await handler.handle(bolusMessage(meal: meal(at: receiptDate), sentAt: receiptDate))
            XCTFail("A recommendation that predates a bolus must not be delivered")
        } catch {
            XCTAssertEqual(error as? WatchDataManagerError, .bolusSinceRecommendation)
        }
        XCTAssertTrue(effects.saves.isEmpty)
    }

    func testBolusGivenBeforeTheRecommendationAllowsTheSave() async throws {
        let effects = Effects()
        effects.lastManualBolusDate = receiptDate.addingTimeInterval(-6)
        let handler = effects.handler(now: receiptDate)

        _ = try await handler.handle(bolusMessage(meal: nil, sentAt: receiptDate))

        XCTAssertEqual(effects.saves.count, 1)
    }

    func testCarbsWithoutBolusAreSavedAfterANewerBolus() async throws {
        let effects = Effects()
        effects.lastManualBolusDate = receiptDate.addingTimeInterval(-2)
        let handler = effects.handler(now: receiptDate)
        let message = SetBolusUserInfo(value: 0, startDate: receiptDate, contextDate: receiptDate.addingTimeInterval(-5),
                                       carbEntry: meal(at: receiptDate), activationType: .manualNoRecommendation).rawValue

        _ = try await handler.handle(message)

        XCTAssertEqual(effects.saves.count, 1)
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

    func testRecommendationUsesPhoneReceiptClock() async throws {
        let effects = Effects()
        let handler = effects.handler(now: receiptDate.addingTimeInterval(60))
        let entry = meal(at: receiptDate.addingTimeInterval(3660))

        _ = try await handler.handle(GetBolusRecommendationUserInfo(carbEntry: entry).rawValue)

        XCTAssertEqual(effects.recommendations.count, 1)
        let forwarded = try XCTUnwrap(effects.recommendations.first)
        XCTAssertEqual(forwarded, entry)
        XCTAssertTrue(effects.saves.isEmpty)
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

    @MainActor
    private final class Effects {
        var recommendations: [NewCarbEntry?] = []
        var saves: [SetBolusUserInfo] = []
        var lastManualBolusDate: Date?

        func handler(now: Date) -> WatchCarbEntryRequestHandler {
            WatchCarbEntryRequestHandler(now: { now }, lastManualBolusDate: { self.lastManualBolusDate }, recommend: { entry in
                self.recommendations.append(entry)
                return ["source": "recommendation"]
            }, saveAndBolus: { request in
                self.saves.append(request)
                return ["source": "saveAndBolus"]
            })
        }
    }
}
