//
//  TherapySettingsTextFormatter.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit

struct TherapySettingsTextFormatter {
    static var title: String {
        NSLocalizedString("Therapy Settings", comment: "Title of the shared therapy settings")
    }

    let glucoseUnit: LoopUnit

    func string(from settings: TherapySettings, locale: Locale = .current) -> String {
        let unset = NSLocalizedString("Not Set", comment: "An unconfigured value in shared therapy settings")
        let timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.timeStyle = .short
        // Schedule start times are offsets from midnight in the schedule's time zone.
        timeFormatter.timeZone = .gmt
        let midnight = Date(timeIntervalSinceReferenceDate: 0)

        func scheduleRows<Value>(
            _ items: [RepeatingScheduleValue<Value>],
            formatValue: (Value) -> String
        ) -> [String] {
            items.map { item in
                let time = timeFormatter.string(from: midnight.addingTimeInterval(item.startTime))
                return "\(time)  \(formatValue(item.value))"
            }
        }

        func section(_ setting: TherapySetting, rows: [String]?) -> String {
            ([setting.title] + (rows ?? [unset])).joined(separator: "\n")
        }

        func makeFormatter(for unit: LoopUnit) -> QuantityFormatter {
            let formatter = QuantityFormatter(for: unit)
            formatter.locale = locale
            formatter.avoidLineBreaking = false
            return formatter
        }

        let glucoseFormatter = makeFormatter(for: glucoseUnit)
        let basalFormatter = makeFormatter(for: .internationalUnitsPerHour)
        let carbRatioFormatter = makeFormatter(for: .gramsPerUnit)
        let bolusFormatter = makeFormatter(for: .internationalUnit)
        let sensitivityUnit = glucoseUnit.unitDivided(by: .internationalUnit)
        let sensitivityFormatter = makeFormatter(for: sensitivityUnit)

        func rangeText(_ range: ClosedRange<LoopQuantity>) -> String {
            guard let lower = glucoseFormatter.string(from: range.lowerBound, includeUnit: false),
                  let upper = glucoseFormatter.string(from: range.upperBound)
            else {
                return unset
            }
            return "\(lower)–\(upper)"
        }

        let safetyLimit = settings.suspendThreshold.flatMap { glucoseFormatter.string(from: $0.quantity) }
        let correctionRange = settings.glucoseTargetRangeSchedule.map { schedule in
            scheduleRows(schedule.quantityRanges, formatValue: rangeText)
        }
        let preMealRange = settings.correctionRangeOverrides?.preMeal.map(rangeText)
        let carbRatios = settings.carbRatioSchedule.map { schedule in
            scheduleRows(schedule.items) { value in
                carbRatioFormatter.string(from: LoopQuantity(unit: .gramsPerUnit, doubleValue: value)) ?? unset
            }
        }
        let basalRates = settings.basalRateSchedule.map { schedule in
            scheduleRows(schedule.items) { value in
                basalFormatter.string(from: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: value)) ?? unset
            }
        }
        let maxBasal = settings.maximumBasalRatePerHour.flatMap { value in
            basalFormatter.string(from: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: value))
        }
        let maxBolus = settings.maximumBolus.flatMap { value in
            bolusFormatter.string(from: LoopQuantity(unit: .internationalUnit, doubleValue: value))
        }
        let insulinSensitivities = settings.insulinSensitivitySchedule?.schedule(for: glucoseUnit).map { schedule in
            scheduleRows(schedule.items) { value in
                let sensitivity = LoopQuantity(unit: sensitivityUnit, doubleValue: value)
                return sensitivityFormatter.string(from: sensitivity) ?? unset
            }
        }

        return [
            Self.title,
            section(.suspendThreshold, rows: safetyLimit.map { [$0] }),
            section(.glucoseTargetRange, rows: correctionRange),
            section(.preMealCorrectionRangeOverride, rows: preMealRange.map { [$0] }),
            section(.carbRatio, rows: carbRatios),
            section(.basalRate, rows: basalRates),
            section(.deliveryLimits, rows: [
                "\(DeliveryLimits.Setting.maximumBasalRate.title): \(maxBasal ?? unset)",
                "\(DeliveryLimits.Setting.maximumBolus.title): \(maxBolus ?? unset)"
            ]),
            section(.insulinSensitivity, rows: insulinSensitivities)
        ].joined(separator: "\n\n")
    }
}
