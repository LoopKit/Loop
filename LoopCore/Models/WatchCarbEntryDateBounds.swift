import Foundation

/// Date bounds for Watch meal controls, relative to the start of the interaction.
public struct WatchCarbEntryDateBounds {
    public let initialDate: Date

    public init(initialDate: Date) {
        self.initialDate = initialDate
    }

    public var dates: ClosedRange<Date> {
        initialDate.addingTimeInterval(-8 * 3600)...initialDate.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime)
    }

    public var minuteOffsets: ClosedRange<Int> {
        -8 * 60...Int(LoopConstants.maxCarbEntryFutureTime / 60)
    }

    public func clampingFutureDate(_ date: Date) -> Date {
        min(date, dates.upperBound)
    }
}
