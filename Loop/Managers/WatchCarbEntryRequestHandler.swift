import Foundation
import LoopKit
import LoopCore

/// Decodes and validates Watch carb requests before invoking their effects.
@MainActor
struct WatchCarbEntryRequestHandler {
    var now: () -> Date = Date.init
    let lastManualBolusDate: () -> Date?
    let recommend: (NewCarbEntry?) async -> [String: Any]
    let saveAndBolus: (SetBolusUserInfo) async throws -> [String: Any]

    func handle(_ message: [String: Any]) async throws -> [String: Any] {
        let receiptDate = now()
        switch message["name"] as? String {
        case GetBolusRecommendationUserInfo.name?:
            guard let request = GetBolusRecommendationUserInfo(rawValue: message) else {
                return [:]
            }
            try CarbEntryTimeError.validate(request.carbEntry, now: receiptDate)
            return await recommend(request.carbEntry)
        case SetBolusUserInfo.name?:
            guard let request = SetBolusUserInfo(rawValue: message) else {
                throw WatchDataManagerError.decodingError
            }
            guard request.startDate.timeIntervalSince(receiptDate) > -30 else {
                throw WatchDataManagerError.expiredBolusRecommendation
            }
            if request.value > 0, let contextDate = request.contextDate,
               let lastBolusDate = lastManualBolusDate(), lastBolusDate > contextDate {
                throw WatchDataManagerError.bolusSinceRecommendation
            }
            try CarbEntryTimeError.validate(request.carbEntry, now: receiptDate)
            return try await saveAndBolus(request)
        default:
            throw WatchDataManagerError.decodingError
        }
    }
}
