//
//  PredictionInputEffect.swift
//  Loop
//
//  Created by Nate Racklyeft on 9/4/16.
//  Copyright © 2016 Nathan Racklyeft. All rights reserved.
//

import Foundation
import LoopKit
import LoopAlgorithm

struct PredictionInputEffect: OptionSet {
    let rawValue: Int

    static let carbs            = PredictionInputEffect(rawValue: 1 << 0)
    static let insulin          = PredictionInputEffect(rawValue: 1 << 1)
    static let momentum         = PredictionInputEffect(rawValue: 1 << 2)
    static let retrospection    = PredictionInputEffect(rawValue: 1 << 3)
    static let suspend          = PredictionInputEffect(rawValue: 1 << 4)
    static let guardAndRunway   = PredictionInputEffect(rawValue: 1 << 5)
    static let slowRetrospectiveCorrection = PredictionInputEffect(rawValue: 1 << 6)

    static let all: PredictionInputEffect = [.carbs, .insulin, .momentum, .retrospection, .guardAndRunway, .slowRetrospectiveCorrection]

    var localizedTitle: String? {
        switch self {
        case [.carbs]:
            return NSLocalizedString("Carbohydrates", comment: "Title of the prediction input effect for carbohydrates")
        case [.insulin]:
            return NSLocalizedString("Insulin", comment: "Title of the prediction input effect for insulin")
        case [.momentum]:
            return NSLocalizedString("Glucose Momentum", comment: "Title of the prediction input effect for glucose momentum")
        case [.retrospection]:
            return NSLocalizedString("Retrospective Correction", comment: "Title of the prediction input effect for retrospective correction")
        case [.suspend]:
            return NSLocalizedString("Suspension of Insulin Delivery", comment: "Title of the prediction input effect for suspension of insulin delivery")
        case [.guardAndRunway]:
            return NSLocalizedString("Guard + Runway v2", comment: "Title of the prediction input effect for the guard and runway experiment, second version")
        case [.slowRetrospectiveCorrection]:
            return NSLocalizedString("Slow Retrospective Correction", comment: "Title of the prediction input effect for the slow retrospective correction experiment")
        default:
            return nil
        }
    }

    func localizedDescription(forGlucoseUnit unit: LoopUnit) -> String? {
        switch self {
        case [.carbs]:
            return String(format: NSLocalizedString("Carbs Absorbed (g) ÷ Carb Ratio (g/U) × Insulin Sensitivity (%1$@/U)", comment: "Description of the prediction input effect for carbohydrates. (1: The glucose unit string)"), unit.localizedShortUnitString)
        case [.insulin]:
            return String(format: NSLocalizedString("Insulin Absorbed (U) × Insulin Sensitivity (%1$@/U)", comment: "Description of the prediction input effect for insulin"), unit.localizedShortUnitString)
        case [.momentum]:
            return NSLocalizedString("15 min glucose regression coefficient (b₁), continued with decay over 30 min", comment: "Description of the prediction input effect for glucose momentum")
        case [.retrospection]:
            return NSLocalizedString("30 min comparison of glucose prediction vs actual, continued with decay over 60 min", comment: "Description of the prediction input effect for retrospective correction")
        case [.suspend]:
             return NSLocalizedString("Glucose effect of suspending insulin delivery", comment: "Description of the prediction input effect for suspension of insulin delivery")
        case [.guardAndRunway]:
            return NSLocalizedString("The low guard checks the forecast lowered by recent glucose volatility over the next 2 hours (dotted line), and the automatic dosing target is lowered when there is room above the suspend threshold", comment: "Description of the prediction input effect for the guard and runway experiment, second version")
        case [.slowRetrospectiveCorrection]:
            return NSLocalizedString("Insulin sensitivity adjusted for glucose change your settings did not explain over the last 3 days", comment: "Description of the prediction input effect for the slow retrospective correction experiment")
        default:
            return nil
        }
    }
}

extension PredictionInputEffect {
    var algorithmEffectOptions: AlgorithmEffectsOptions {
        var rval = [AlgorithmEffectsOptions]()
        if self.contains(.carbs) {
            rval.append(.carbs)
        }
        if self.contains(.insulin) {
            rval.append(.insulin)
        }
        if self.contains(.momentum) {
            rval.append(.momentum)
        }
        if self.contains(.retrospection) {
            rval.append(.retrospection)
        }
        return AlgorithmEffectsOptions(rval)
    }
}

/// What Loop worked out for an input on its last run, in words. The classic and redesigned prediction screens both show it.
struct PredictionInputDetails {
    let glucoseUnit: LoopUnit
    var latestGlucose: LoopQuantity?
    /// How far glucose ended from where Loop had predicted it, over the last 30 minutes.
    var lastDiscrepancy: LoopQuantity?
    var totalRetrospectiveCorrection: LoopQuantity?
    var guardAndRunway: GuardAndRunwayOutput?
    var slowRetrospectiveCorrection: SlowRetrospectiveCorrectionOutput?

    /// The prediction retrospective correction compared with the actual glucose, and what it made of the difference.
    var retrospection: String? {
        guard let lastDiscrepancy, let latestGlucose else { return nil }
        let formatter = QuantityFormatter(for: glucoseUnit)
        let predicted = LoopQuantity(unit: glucoseUnit, doubleValue: latestGlucose.doubleValue(for: glucoseUnit) - lastDiscrepancy.doubleValue(for: glucoseUnit))
        var values = [predicted, latestGlucose].map { formatter.string(from: $0) ?? "?" }
        formatter.numberFormatter.positivePrefix = formatter.numberFormatter.plusSign
        values.append(formatter.string(from: lastDiscrepancy) ?? "?")

        var text = String(
            format: NSLocalizedString("Predicted: %1$@\nActual: %2$@ (%3$@)", comment: "Format string describing retrospective glucose prediction comparison. (1: Predicted glucose)(2: Actual glucose)(3: difference)"),
            values[0], values[1], values[2]
        )

        if UserDefaults.standard.integralRetrospectiveCorrectionEnabled {
            var integralEffectDisplay = "?"
            var totalEffectDisplay = "?"
            if let totalEffect = totalRetrospectiveCorrection {
                let integralEffectValue = totalEffect.doubleValue(for: glucoseUnit) - lastDiscrepancy.doubleValue(for: glucoseUnit)
                integralEffectDisplay = formatter.string(from: LoopQuantity(unit: glucoseUnit, doubleValue: integralEffectValue)) ?? "?"
                totalEffectDisplay = formatter.string(from: totalEffect) ?? "?"
            }
            text += "\n" + String(
                format: NSLocalizedString("prediction-description-integral-retrospective-correction", comment: "Format string describing integral retrospective correction. (1: Integral glucose effect)(2: Total glucose effect)"),
                integralEffectDisplay, totalEffectDisplay
            )
        }

        if guardAndRunway?.postLowRiseCutActive == true {
            text += "\n" + NSLocalizedString("Rises reduced to 30% after a recent low (Guard + Runway)", comment: "Shown under retrospective correction while the guard and runway post-low rise cut is active")
        }
        return text
    }

    var guardAndRunwayText: String? {
        guard let guardAndRunway else { return nil }
        let formatter = QuantityFormatter(for: glucoseUnit)
        func display(_ milligramsPerDeciliter: Double) -> String {
            formatter.string(from: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: milligramsPerDeciliter)) ?? "?"
        }
        let guardText = guardAndRunway.bandApplied
            ? String(format: NSLocalizedString("Low guard checks the forecast lowered up to %1$@ (dotted line, recent volatility %2$@)", comment: "Guard and runway band description. (1: The most the forecast the low guard checks is lowered)(2: Recent glucose volatility)"),
                     display(guardAndRunway.bandDepth), display(guardAndRunway.volatility))
            : NSLocalizedString("Low guard checks the forecast unchanged while carbs are active", comment: "Guard and runway band description when active carbs keep it off")
        let runwayText = guardAndRunway.runwayShift > 0
            ? String(format: NSLocalizedString("Automatic dosing target lowered %1$@", comment: "Guard and runway runway description. (1: How far the automatic dosing target is lowered)"),
                     display(guardAndRunway.runwayShift))
            : NSLocalizedString("Automatic dosing target not lowered", comment: "Guard and runway runway description when the target is not lowered")
        return "\(guardText)\n\(runwayText)"
    }

    var slowRetrospectiveCorrectionText: String? {
        guard let slowRetrospectiveCorrection else { return nil }
        let formatter = QuantityFormatter(for: glucoseUnit)
        formatter.numberFormatter.positivePrefix = formatter.numberFormatter.plusSign
        let fractionDigits = glucoseUnit == .milligramsPerDeciliter ? 1 : 2
        formatter.numberFormatter.minimumFractionDigits = fractionDigits
        formatter.numberFormatter.maximumFractionDigits = fractionDigits
        let level = formatter.string(from: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: slowRetrospectiveCorrection.level)) ?? "?"
        let multiplier = slowRetrospectiveCorrection.multiplier.formatted(.number.precision(.fractionLength(2)))
        return String(
            format: NSLocalizedString("Insulin sensitivity × %1$@\nUnexplained change %2$@ per 5 min, weighted over about a day", comment: "Slow retrospective correction description. (1: The multiplier applied to insulin sensitivity)(2: The unexplained glucose change per 5 minutes)"),
            multiplier, level)
    }
}
