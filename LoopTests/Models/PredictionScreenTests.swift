//
//  PredictionScreenTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
@testable import LoopCore
import LoopAlgorithm
@testable import Loop

/// Runs the real algorithm, because the claim under test is about it: that the pushes shown add up to its prediction.
final class PredictionBreakdownTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2027-01-01T12:00:00Z")!
    private let inputs: [PredictionInputEffect] = [.carbs, .insulin, .retrospection, .momentum]

    /// Lunch and its bolus 45 minutes ago, with glucose climbing faster than the two explain: every input has something to say.
    private var input: StoredDataAlgorithmInput {
        let start = now.addingTimeInterval(-24 * 3600), end = now.addingTimeInterval(24 * 3600)
        func always(_ value: Double) -> [LoopAlgorithm.AbsoluteScheduleValue<Double>] { [.init(startDate: start, endDate: end, value: value)] }
        return StoredDataAlgorithmInput(
            glucoseHistory: (0...24).map { index in
                StoredGlucoseSample(startDate: now.addingTimeInterval(Double(index - 24) * 300),
                                    quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 110 + max(0, Double(index - 12)) * 6))
            },
            doses: [SimpleInsulinDose(deliveryType: .bolus, automatic: false, startDate: now.addingTimeInterval(-45 * 60), endDate: now.addingTimeInterval(-44 * 60), volume: 3,
                                      insulinModel: LoopAlgorithm.ExponentialInsulinModelPreset.rapidActingAdult)],
            carbEntries: [StoredCarbEntry(startDate: now.addingTimeInterval(-45 * 60), quantity: LoopQuantity(unit: .gram, doubleValue: 40), absorptionTime: 3 * 3600)],
            predictionStart: now, basal: always(1), sensitivityMgdlPerUnit: always(45), carbRatio: always(10), targetMgdl: [],
            suspendThresholdMgdl: nil, maxBolus: 5, maxBasalRate: 5, useIntegralRetrospectiveCorrection: false, includePositiveVelocityAndRC: true,
            carbAbsorptionModel: .piecewiseLinear, recommendationInsulinModel: LoopAlgorithm.ExponentialInsulinModelPreset.rapidActingAdult,
            recommendationType: .manualBolus, automaticBolusApplicationFactor: nil)
    }

    private func eventual(_ selected: PredictionInputEffect) throws -> Double? {
        try input.predictGlucose(effectsOptions: selected.algorithmEffectOptions).last?.mgdl
    }

    private func breakdown(_ selected: PredictionInputEffect) throws -> PredictionBreakdown {
        try XCTUnwrap(PredictionBreakdown(available: inputs, selected: selected, eventual: eventual))
    }

    func testPushesAddUpToLoopsPrediction() throws {
        let breakdown = try breakdown(.all)
        let loop = try XCTUnwrap(eventual(.all))

        XCTAssertEqual(breakdown.now, 182, accuracy: 0.01)
        XCTAssertEqual(breakdown.now + breakdown.steps.reduce(0) { $0 + $1.change }, loop, accuracy: 0.01)
        let push = Dictionary(uniqueKeysWithValues: breakdown.steps.map { ($0.input.rawValue, $0.change) })
        XCTAssertGreaterThan(push[PredictionInputEffect.carbs.rawValue]!, 10)
        XCTAssertLessThan(push[PredictionInputEffect.insulin.rawValue]!, -10)
        for step in breakdown.steps { XCTAssertGreaterThan(abs(step.change), 0.5, "\(step.input) should matter in this scenario") }
    }

    func testLeavingAnInputOutReachesThePredictionWithoutIt() throws {
        let breakdown = try breakdown([.carbs, .retrospection, .momentum])
        XCTAssertEqual(breakdown.eventual, try XCTUnwrap(eventual([.carbs, .retrospection, .momentum])), accuracy: 0.01)

        let insulin = try XCTUnwrap(breakdown.steps.first { $0.input == .insulin })
        XCTAssertFalse(insulin.included)
        XCTAssertLessThan(insulin.change, -10, "it still says what it would do")
    }

    /// 7.5 + 6.2 − 4.1 has to read 9.6, whatever the digits behind them.
    func testFiguresShownAddUpInEitherUnit() throws {
        let levels: [Int: Double] = [0: 135.3, 1: 246.9, 3: 172.7, 11: 168.1, 15: 171.9]
        let breakdown = try XCTUnwrap(PredictionBreakdown(available: inputs, selected: .all) { levels[$0.rawValue] })
        for unit in [GlucoseUnitStyle(isMmol: true), GlucoseUnitStyle(isMmol: false)] {
            func shown(_ text: String) -> Decimal { Decimal(string: text.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: ",", with: "."))! }
            let pushes = breakdown.steps.map { shown($0.changeText(in: unit)) }
            XCTAssertEqual(pushes.reduce(shown(unit.format(breakdown.now)), +), shown(unit.format(breakdown.eventual)))
        }
    }

    func testNoReadingMeansNoBreakdown() {
        XCTAssertNil(PredictionBreakdown(available: inputs, selected: .all) { _ in nil })
    }
}
