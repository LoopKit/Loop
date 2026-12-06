import Foundation
import LoopKit

public struct CarbEntryLimits: Equatable {
    // Match the precision and width of the meal carb entry field.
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

    public func requiresConfirmation(grams: Double, confirmedWarningGrams: Double?) -> Bool {
        grams > warningGrams && !(confirmedWarningGrams.map { $0.isFinite && $0 >= 0.1 && $0 <= warningGrams } ?? false)
    }
}
