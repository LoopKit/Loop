//
//  CarbsAndPredictionTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
@testable import LoopCore
import LoopAlgorithm
@testable import Loop

// MARK: - Prediction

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

// MARK: - Carbs on board

final class MealAbsorptionTests: XCTestCase {
    private let eaten = ISO8601DateFormatter().date(from: "2027-01-01T12:00:00Z")!

    /// A 40 g, 3-hour meal at 4 mg/dL per gram, after glucose has risen `rise` mg/dL every five minutes for `minutes`.
    private func meal(minutes: Int, rise: Double) throws -> MealAbsorption {
        let entry = StoredCarbEntry(startDate: eaten, quantity: LoopQuantity(unit: .gram, doubleValue: 40), absorptionTime: 3 * 3600)
        let velocities = stride(from: 0, to: minutes, by: 5).map { minute in
            LoopAlgorithm.GlucoseEffectVelocity(startDate: eaten.addingTimeInterval(Double(minute) * 60), endDate: eaten.addingTimeInterval(Double(minute + 5) * 60), mgdlPerSecond: rise / 300)
        }
        func always(_ value: Double) -> [LoopAlgorithm.AbsoluteScheduleValue<Double>] {
            [.init(startDate: eaten.addingTimeInterval(-3600), endDate: eaten.addingTimeInterval(24 * 3600), value: value)]
        }
        let status = try XCTUnwrap([entry].map(to: velocities, carbRatio: always(10), insulinSensitivityMgdlPerUnit: always(40)).first)
        return MealAbsorption(entry: status.entry, absorption: try XCTUnwrap(status.absorption))
    }

    func testPaceWhileAbsorbing() throws {
        // 90 minutes in, less 10 before carbs act, a 3-hour meal should be a little over half absorbed.
        let expected = 21.9
        for (rise, pace) in [(2.0, MealAbsorption.Pace.slower), (4.8, .asExpected), (8.0, .faster)] {
            let meal = try meal(minutes: 90, rise: rise)
            XCTAssertTrue(meal.isAbsorbing)
            XCTAssertEqual(meal.absorbed, rise * 18 / 4, accuracy: 0.01)
            XCTAssertEqual(meal.expected, expected, accuracy: 0.1)
            XCTAssertEqual(meal.pace, pace)
        }
    }

    func testTooEarlyToSayAnything() throws {
        XCTAssertEqual(try meal(minutes: 20, rise: 1).pace, .tooEarly)
        // An early surge is worth saying, though.
        XCTAssertEqual(try meal(minutes: 20, rise: 8).pace, .faster)
    }

    func testPaceOnceFinished() throws {
        // Loop waits half as long again as entered, then stops counting on the rest.
        let gaveUp = try meal(minutes: 300, rise: 1)
        XCTAssertFalse(gaveUp.isAbsorbing)
        XCTAssertEqual(gaveUp.pace, .lessThanEntered)

        XCTAssertEqual(try meal(minutes: 300, rise: 8).pace, .moreThanEntered)
        XCTAssertEqual(try meal(minutes: 300, rise: 3.0).pace, .slower)
    }

    func testEntriesPastTheEntryWindowCanOnlyBeDeleted() {
        let entry = StoredCarbEntry(startDate: eaten, quantity: LoopQuantity(unit: .gram, doubleValue: 40))
        XCTAssertTrue(entry.isInEntryWindow(at: eaten.addingTimeInterval(12 * 3600)))
        XCTAssertFalse(entry.isInEntryWindow(at: eaten.addingTimeInterval(12 * 3600 + 1)))
    }

    func testCarbEffectsAreChangePerFiveMinutes() {
        func at(_ minutes: Double) -> Date { eaten.addingTimeInterval(minutes * 60) }
        let totals = [(0.0, 0.0), (5, 3), (10, 9), (15, 9)].map {
            LoopKit.GlucoseEffect(startDate: at($0.0), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: $0.1))
        }
        // A missed reading: one velocity over ten minutes is still shown per five.
        let velocity = LoopKit.GlucoseEffectVelocity(startDate: at(0), endDate: at(10), quantity: LoopQuantity(unit: .milligramsPerDeciliterPerSecond, doubleValue: 12.0 / 600))
        let effects = CarbEffects(velocities: [velocity], carbEffects: totals, in: DateInterval(start: at(0), end: at(10)))

        XCTAssertEqual(effects.observed.map(\.change), [6], accuracy: 0.001)
        XCTAssertEqual(effects.fromCarbs.map(\.change), [3, 6], accuracy: 0.001)
    }
}

// MARK: - Favourite foods

final class MealOutcomeTests: XCTestCase {
    private let eaten = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func readings(_ values: [(minutes: Double, mgdl: Double)]) -> [GlucosePoint] {
        values.map { GlucosePoint(date: eaten.addingTimeInterval($0.minutes * 60), mgdl: $0.mgdl) }
    }

    /// The highest counts only while the meal could be behind it: after eating, before the next meal, and for half as
    /// long again as its absorption time.
    func testHighestIsTheMealsOwn() throws {
        let day = readings([(-60, 400), (-3, 110), (60, 180), (90, 200), (200, 250), (280, 300)])
        func outcome(nextMeal: Date?) throws -> MealOutcome {
            try XCTUnwrap(MealOutcome(readings: day, eaten: eaten, absorptionTime: 3 * 3600, nextMeal: nextMeal))
        }
        XCTAssertEqual(try outcome(nextMeal: nil).before.mgdl, 110)
        XCTAssertEqual(try outcome(nextMeal: nil).highest.mgdl, 250)
        XCTAssertEqual(try outcome(nextMeal: eaten.addingTimeInterval(3 * 3600)).highest.mgdl, 200)
    }

    func testNeedsAReadingAtTheMeal() {
        XCTAssertNil(MealOutcome(readings: readings([(-40, 110), (60, 180)]), eaten: eaten, absorptionTime: 3 * 3600, nextMeal: nil))
    }
}

private func XCTAssertEqual(_ values: [Double], _ expected: [Double], accuracy: Double, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(values.count, expected.count, file: file, line: line)
    for (value, expected) in zip(values, expected) { XCTAssertEqual(value, expected, accuracy: accuracy, file: file, line: line) }
}
