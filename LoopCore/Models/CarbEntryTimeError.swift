import Foundation
import LoopKit

public enum CarbEntryTimeError: Error {
    case tooFarInFuture

    /// Validate when the phone receives the request, rather than trusting the Watch's clock.
    public static func validate(_ entry: NewCarbEntry?, now: Date = Date()) throws {
        guard let entry else { return }
        guard entry.startDate.timeIntervalSince(now) <= LoopConstants.maxCarbEntryFutureTime else {
            throw Self.tooFarInFuture
        }
    }
}
