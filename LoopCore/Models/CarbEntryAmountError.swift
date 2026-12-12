import Foundation

public enum CarbEntryAmountError: String, Error, Identifiable {
    case maximumExceeded
    case confirmationRequired

    public var id: Self { self }
}
