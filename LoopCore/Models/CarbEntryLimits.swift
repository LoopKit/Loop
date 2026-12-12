import Foundation
import LoopKit

public struct CarbEntryLimits: Equatable {
    // Limits use the same tenth-gram precision as saved carb entries.
    private static let supportedGrams = 0.1...999.9
    public static let defaults = CarbEntryLimits(
        warningGrams: LoopConstants.warningCarbEntryQuantity.doubleValue(for: .gram),
        maximumGrams: LoopConstants.maxCarbEntryQuantity.doubleValue(for: .gram)
    )!

    public let warningGrams: Double
    public let maximumGrams: Double

    public init?(warningGrams: Double, maximumGrams: Double) {
        guard Self.supportedGrams.contains(warningGrams),
              Self.supportedGrams.contains(maximumGrams),
              LoopUnit.gram.round(value: warningGrams, fractionDigits: 1) == warningGrams,
              LoopUnit.gram.round(value: maximumGrams, fractionDigits: 1) == maximumGrams,
              warningGrams < maximumGrams else {
            return nil
        }
        self.warningGrams = warningGrams
        self.maximumGrams = maximumGrams
    }

    public var warningQuantity: LoopQuantity {
        LoopQuantity(unit: .gram, doubleValue: warningGrams)
    }

    public var maximumQuantity: LoopQuantity {
        LoopQuantity(unit: .gram, doubleValue: maximumGrams)
    }

    public init?(rawValue: [String: Double]) {
        guard let warning = rawValue["warningGrams"], let maximum = rawValue["maximumGrams"] else { return nil }
        self.init(warningGrams: warning, maximumGrams: maximum)
    }

    public var rawValue: [String: Double] {
        ["warningGrams": warningGrams, "maximumGrams": maximumGrams]
    }

    public var maximumWholeGrams: Int { Int(maximumGrams.rounded(.down)) }

    public static func hasPositiveSavedAmount(enteredGrams: Double?, originalGrams: Double?) -> Bool {
        guard let enteredGrams, enteredGrams.isFinite, enteredGrams > 0 else { return false }
        // A changed amount below 0.05 g rounds to zero. An unchanged amount keeps its precision.
        return enteredGrams >= 0.05 || enteredGrams == originalGrams
    }

    public func quantityForSaving(
        enteredGrams: Double,
        originalGrams: Double?,
        warnForLargeAmounts: Bool
    ) throws(CarbEntryAmountError) -> LoopQuantity? {
        guard Self.hasPositiveSavedAmount(enteredGrams: enteredGrams, originalGrams: originalGrams) else { return nil }
        guard enteredGrams <= maximumGrams else { throw .maximumExceeded }
        if warnForLargeAmounts, enteredGrams > warningGrams {
            throw .confirmationRequired
        }

        let savedGrams = enteredGrams == originalGrams
            ? enteredGrams
            : LoopUnit.gram.round(value: enteredGrams, fractionDigits: 1)
        return LoopQuantity(unit: .gram, doubleValue: savedGrams)
    }

    public func requiresConfirmation(grams: Double, confirmedWarningGrams: Double?) -> Bool {
        grams > warningGrams && !(confirmedWarningGrams.map { $0.isFinite && $0 >= 0.1 && $0 <= warningGrams } ?? false)
    }
}
