import Foundation
import LoopKit
import LoopCore

/// Decodes and validates Watch carb requests before invoking their effects.
@MainActor
struct WatchCarbEntryRequestHandler {
    var now: () -> Date = Date.init
    var limits: () -> CarbEntryLimits = { UserDefaults.standard.carbEntryLimits }
    let recommend: (NewCarbEntry?) async -> [String: Any]
    let saveAndBolus: (SetBolusUserInfo) async throws -> [String: Any]

    private func validateAmount(_ entry: NewCarbEntry?, confirmation: Double?, limits: CarbEntryLimits) throws {
        guard let entry else { return }
        let grams = entry.quantity.doubleValue(for: .gram)
        guard grams.isFinite, grams > 0, grams <= limits.maximumGrams else {
            throw CarbEntryAmountError.maximumExceeded
        }
        guard !limits.requiresConfirmation(grams: grams, confirmedWarningGrams: confirmation) else {
            throw CarbEntryAmountError.confirmationRequired
        }
    }

    func handle(_ message: [String: Any]) async throws -> [String: Any] {
        let receiptDate = now()
        switch message["name"] as? String {
        case GetBolusRecommendationUserInfo.name?:
            guard let request = GetBolusRecommendationUserInfo(rawValue: message) else {
                return [:]
            }
            try validateAmount(request.carbEntry, confirmation: request.confirmedCarbWarningGrams, limits: limits())
            let response = await recommend(request.carbEntry)
            // A settings edit during calculation must not return an obsolete recommendation.
            try validateAmount(request.carbEntry, confirmation: request.confirmedCarbWarningGrams, limits: limits())
            return response
        case SetBolusUserInfo.name?:
            guard let request = SetBolusUserInfo(rawValue: message) else {
                throw WatchDataManagerError.decodingError
            }
            guard request.startDate.timeIntervalSince(receiptDate) > -30 else {
                throw WatchDataManagerError.expiredBolusRecommendation
            }
            // Accept save and bolus as one transaction. Later settings edits govern
            // subsequent transactions; rejecting after saving would risk duplicate carbs.
            try validateAmount(request.carbEntry, confirmation: request.confirmedCarbWarningGrams, limits: limits())
            return try await saveAndBolus(request)
        default:
            throw WatchDataManagerError.decodingError
        }
    }
}
