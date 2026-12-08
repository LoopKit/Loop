//
//  TherapySettingsTextFormatterTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import XCTest

@testable import Loop

final class TherapySettingsTextFormatterTests: XCTestCase {
    private let locale = Locale(identifier: "en_GB")

    func testExportsConfiguredSchedulesAndDeliveryLimits() {
        let formatter = TherapySettingsTextFormatter(glucoseUnit: .milligramsPerDeciliter)
        let text = formatter.string(from: .mockTherapySettings, locale: locale)

        // The mock settings also have an active 80–90 mg/dL override.
        XCTAssertTrue(text.contains("00:00  100–110 mg/dL"))
        XCTAssertTrue(text.contains("08:00  105–115 mg/dL"))
        XCTAssertTrue(text.contains("00:00  10 g/U"))
        XCTAssertTrue(text.contains("15:00  0.85 U/hr"))
        XCTAssertTrue(text.contains("09:00  55 mg/dL/U"))
        XCTAssertTrue(text.contains("\(DeliveryLimits.Setting.maximumBasalRate.title): 5 U/hr"))
        XCTAssertTrue(text.contains("\(DeliveryLimits.Setting.maximumBolus.title): 10 U"))
    }

    func testConvertsGlucoseValuesToDisplayUnits() {
        let formatter = TherapySettingsTextFormatter(glucoseUnit: .millimolesPerLiter)
        let text = formatter.string(from: .mockTherapySettings, locale: locale)

        XCTAssertTrue(text.contains("\(TherapySetting.suspendThreshold.title)\n4.2 mmol/L"))
        XCTAssertTrue(text.contains("\(TherapySetting.preMealCorrectionRangeOverride.title)\n4.4–5.0 mmol/L"))
        XCTAssertTrue(text.contains("00:00  5.6–6.1 mmol/L"))
        XCTAssertTrue(text.contains("00:00  2.5 mmol/L/U"))
    }

    func testDistinguishesMissingValuesFromConfiguredZero() {
        let formatter = TherapySettingsTextFormatter(glucoseUnit: .milligramsPerDeciliter)
        let text = formatter.string(from: TherapySettings(maximumBasalRatePerHour: 0), locale: locale)
        let unset = NSLocalizedString("Not Set", comment: "An unconfigured value in shared therapy settings")

        XCTAssertTrue(text.contains("\(TherapySetting.glucoseTargetRange.title)\n\(unset)"))
        XCTAssertTrue(text.contains("\(TherapySetting.preMealCorrectionRangeOverride.title)\n\(unset)"))
        XCTAssertTrue(text.contains("\(DeliveryLimits.Setting.maximumBasalRate.title): 0 U/hr"))
        XCTAssertTrue(text.contains("\(DeliveryLimits.Setting.maximumBolus.title): \(unset)"))
    }
}
